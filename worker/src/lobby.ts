import { DurableObject } from "cloudflare:workers";
import * as edgegap from "./edgegap";

// One Lobby Durable Object for the whole game: it holds the queue, groups
// players into matches, asks Edgegap for a match server placed for all of
// them, and stores results. The match itself never touches Cloudflare: game
// clients connect straight to the Edgegap server over UDP (Godot ENet).

export interface Env extends edgegap.EdgegapEnv {
  LOBBY: DurableObjectNamespace<Lobby>;
  MATCH_MIN_PLAYERS: string;
  MATCH_MAX_PLAYERS: string;
  FILL_WAIT_SECONDS: string;
}

export interface Player {
  name: string;
  ip: string | null; // public IPv4 from CF-Connecting-IP
  lat: number | null; // Cloudflare's geolocation, used when the IP is IPv6
  lon: number | null;
}

const TICKET_TTL_MS = 30_000; // a ticket nobody polls for 30 s is dropped
const TICK_MS = 2_000;
const WEBHOOK_GRACE_MS = 20_000; // poll status only if the ready webhook is late
const DEPLOY_TIMEOUT_MS = 180_000;
const MATCH_MAX_AGE_MS = 60 * 60_000;
const MAX_DEPLOY_ATTEMPTS = 4;

type TicketRow = {
  id: string; secret: string; name: string; ip: string | null; lat: number | null; lon: number | null;
  status: string; match_id: string | null; join_token: string | null; created_at: number; last_seen: number;
};
type MatchRow = {
  id: string; status: string; request_id: string | null; hook_token: string; results_token: string;
  fqdn: string | null; ip: string | null; port: number | null; location: string | null; error: string | null;
  attempts: number; public_url: string | null; created_at: number; ready_at: number | null; ended_at: number | null;
};

function token(bytes = 16): string {
  const b = crypto.getRandomValues(new Uint8Array(bytes));
  return Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
}

function shortId(): string {
  return token(5);
}

export class Lobby extends DurableObject<Env> {
  private sql: SqlStorage;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS tickets (
        id TEXT PRIMARY KEY, secret TEXT NOT NULL, name TEXT NOT NULL, ip TEXT, lat REAL, lon REAL,
        status TEXT NOT NULL, match_id TEXT, join_token TEXT, created_at INTEGER NOT NULL, last_seen INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS matches (
        id TEXT PRIMARY KEY, status TEXT NOT NULL, request_id TEXT, hook_token TEXT NOT NULL, results_token TEXT NOT NULL,
        fqdn TEXT, ip TEXT, port INTEGER, location TEXT, error TEXT, attempts INTEGER NOT NULL DEFAULT 0,
        public_url TEXT, created_at INTEGER NOT NULL, ready_at INTEGER, ended_at INTEGER);
      CREATE TABLE IF NOT EXISTS scores (
        match_id TEXT NOT NULL, name TEXT NOT NULL, score INTEGER NOT NULL, won INTEGER NOT NULL,
        PRIMARY KEY (match_id, name));
    `);
  }

  // ---- RPC methods called by the Worker -----------------------------------

  async enqueue(player: Player, publicUrl: string): Promise<{ ticket_id: string; ticket_secret: string }> {
    const now = Date.now();
    const id = shortId();
    const secret = token();
    this.sql.exec(
      "INSERT INTO tickets (id, secret, name, ip, lat, lon, status, created_at, last_seen) VALUES (?, ?, ?, ?, ?, ?, 'queued', ?, ?)",
      id, secret, player.name, player.ip, player.lat, player.lon, now, now,
    );
    await this.ctx.storage.put("public_url", publicUrl);
    await this.formMatches();
    await this.ensureAlarm();
    return { ticket_id: id, ticket_secret: secret };
  }

  async ticket(id: string, secret: string): Promise<Record<string, unknown> | null> {
    const t = this.one<TicketRow>("SELECT * FROM tickets WHERE id = ?", id);
    if (!t || t.secret !== secret) return null;
    this.sql.exec("UPDATE tickets SET last_seen = ? WHERE id = ?", Date.now(), id);
    const out: Record<string, unknown> = { ticket_id: t.id, status: t.status };
    if (t.status === "queued") {
      out.queued = this.one<{ n: number }>("SELECT COUNT(*) AS n FROM tickets WHERE status = 'queued'")?.n ?? 0;
    }
    if (t.match_id) {
      const m = this.one<MatchRow>("SELECT * FROM matches WHERE id = ?", t.match_id)!;
      out.match_id = m.id;
      if (m.status === "ready") {
        // Only now does the player learn where the server is and how to prove they belong there.
        out.server = { host: m.fqdn, ip: m.ip, port: m.port, location: m.location, request_id: m.request_id };
        out.join_token = t.join_token;
      }
      if (m.status === "failed") out.error = m.error;
    }
    return out;
  }

  async cancel(id: string, secret: string): Promise<boolean> {
    const t = this.one<TicketRow>("SELECT * FROM tickets WHERE id = ?", id);
    if (!t || t.secret !== secret || t.status !== "queued") return false;
    this.sql.exec("UPDATE tickets SET status = 'cancelled' WHERE id = ?", id);
    return true;
  }

  // Edgegap webhooks. Not signed and not retried: the per-match hook token in the
  // URL proves the caller, the request_id must match, and we always answer 200.
  async webhook(matchId: string, hookToken: string, kind: string, payload: Record<string, any>): Promise<void> {
    const m = this.one<MatchRow>("SELECT * FROM matches WHERE id = ?", matchId);
    if (!m || m.hook_token !== hookToken) return;
    if (m.request_id && payload.request_id && m.request_id !== payload.request_id) return;
    if (kind === "ready" && m.status === "deploying") this.markReady(m.id, edgegap.toInfo(payload), "webhook");
    if (kind === "error" && m.status === "deploying") this.markFailed(m.id, "edgegap deployment error");
    if (kind === "terminated") this.markEnded(m.id, "terminated webhook");
  }

  async results(matchId: string, resultsToken: string, body: { scores?: { name: string; score: number }[] }): Promise<boolean> {
    const m = this.one<MatchRow>("SELECT * FROM matches WHERE id = ?", matchId);
    if (!m || m.results_token !== resultsToken || !Array.isArray(body.scores)) return false;
    const best = Math.max(...body.scores.map((s) => Number(s.score) || 0));
    for (const s of body.scores.slice(0, 8)) {
      const score = Math.max(0, Math.floor(Number(s.score) || 0));
      this.sql.exec(
        "INSERT OR REPLACE INTO scores (match_id, name, score, won) VALUES (?, ?, ?, ?)",
        matchId, String(s.name).slice(0, 24), score, score === best && best > 0 ? 1 : 0,
      );
    }
    console.log(`match ${matchId} results ${JSON.stringify(body.scores)}`);
    return true;
  }

  async leaderboard(): Promise<unknown> {
    const top = this.sql
      .exec("SELECT name, SUM(won) AS wins, SUM(score) AS embers, COUNT(*) AS matches FROM scores GROUP BY name ORDER BY wins DESC, embers DESC LIMIT 10")
      .toArray();
    const recent = this.sql
      .exec("SELECT id, status, location, created_at, ready_at, ended_at FROM matches ORDER BY created_at DESC LIMIT 10")
      .toArray();
    return { top, recent };
  }

  // ---- Match making and the Edgegap lifecycle -----------------------------

  async alarm(): Promise<void> {
    const now = Date.now();
    this.sql.exec("UPDATE tickets SET status = 'expired' WHERE status = 'queued' AND last_seen < ?", now - TICKET_TTL_MS);
    await this.formMatches();

    for (const m of this.sql.exec<MatchRow>("SELECT * FROM matches WHERE status = 'deploying'").toArray()) {
      if (!m.request_id) {
        await this.startDeployment(m);
      } else if (now - m.created_at > DEPLOY_TIMEOUT_MS) {
        await edgegap.stop(this.env, m.request_id);
        this.markFailed(m.id, "server not ready in time");
      } else if (!m.public_url || now - m.created_at > WEBHOOK_GRACE_MS) {
        const s = await edgegap.status(this.env, m.request_id);
        if (s.running && s.info) this.markReady(m.id, s.info, "status poll");
        else if (s.error) this.markFailed(m.id, s.detail || "edgegap error");
      }
    }
    // Backstop: the server stops itself, and the app version's max duration ends anything left.
    this.sql.exec("UPDATE matches SET status = 'ended', ended_at = ? WHERE status = 'ready' AND created_at < ?", now, now - MATCH_MAX_AGE_MS);
    await this.ensureAlarm();
  }

  private async formMatches(): Promise<void> {
    const min = Number(this.env.MATCH_MIN_PLAYERS) || 2;
    const max = Number(this.env.MATCH_MAX_PLAYERS) || 4;
    const wait = (Number(this.env.FILL_WAIT_SECONDS) || 10) * 1000;
    for (;;) {
      const queued = this.sql.exec<TicketRow>("SELECT * FROM tickets WHERE status = 'queued' ORDER BY created_at LIMIT ?", max).toArray();
      const full = queued.length >= max;
      const filledEnough = queued.length >= min && Date.now() - queued[0].created_at >= wait;
      if (!full && !filledEnough) return;
      const m: MatchRow = {
        id: shortId(), status: "deploying", request_id: null, hook_token: token(), results_token: token(),
        fqdn: null, ip: null, port: null, location: null, error: null, attempts: 0,
        public_url: (await this.ctx.storage.get<string>("public_url")) ?? null,
        created_at: Date.now(), ready_at: null, ended_at: null,
      };
      if (m.public_url && /\/\/(localhost|127\.0\.0\.1)/.test(m.public_url)) m.public_url = null; // no webhooks in wrangler dev
      this.sql.exec(
        "INSERT INTO matches (id, status, hook_token, results_token, public_url, attempts, created_at) VALUES (?, 'deploying', ?, ?, ?, 0, ?)",
        m.id, m.hook_token, m.results_token, m.public_url, m.created_at,
      );
      for (const t of queued) {
        this.sql.exec("UPDATE tickets SET status = 'matched', match_id = ?, join_token = ? WHERE id = ?", m.id, token(), t.id);
      }
      console.log(`match ${m.id} formed players=${queued.map((t) => t.name).join(",")}`);
      await this.startDeployment(m);
    }
  }

  private async startDeployment(m: MatchRow): Promise<void> {
    const tickets = this.sql.exec<TicketRow>("SELECT * FROM tickets WHERE match_id = ?", m.id).toArray();
    const tag = `match-${m.id}`;
    if (m.attempts > 0) {
      // The last call may have started a deployment before failing: never deploy twice.
      const existing = await edgegap.findByTag(this.env, tag);
      if (existing) {
        this.sql.exec("UPDATE matches SET request_id = ? WHERE id = ?", existing, m.id);
        return;
      }
    }
    const resultsUrl = `${m.public_url ?? "http://localhost"}/api/matches/${m.id}/results`;
    const outcome = await edgegap.deploy(this.env, {
      // Every player's location: Edgegap picks the site with the best, fairest ping for the group.
      users: tickets.map((t): edgegap.EdgegapUser =>
        t.ip
          ? { user_type: "ip_address", user_data: { ip_address: t.ip } }
          : { user_type: "geo_coordinates", user_data: { latitude: t.lat ?? 0, longitude: t.lon ?? 0 } },
      ),
      env: [
        { key: "MATCH_ID", value: m.id, hidden: false },
        { key: "EDGEGAP_START_GRACE", value: "20", hidden: false },
        { key: "JOIN_TOKENS", value: JSON.stringify(tickets.map((t) => ({ t: t.join_token, n: t.name }))), hidden: true },
        { key: "RESULTS_URL", value: m.public_url ? resultsUrl : "", hidden: false },
        { key: "RESULTS_TOKEN", value: m.results_token, hidden: true },
      ],
      tags: [tag, "cloudflare-lobby"],
      webhookBase: m.public_url ? `${m.public_url}/edgegap/${m.id}/${m.hook_token}` : undefined,
    });
    if (outcome.kind === "accepted") {
      this.sql.exec("UPDATE matches SET request_id = ?, attempts = attempts + 1 WHERE id = ?", outcome.requestId, m.id);
      console.log(`match ${m.id} deploying request_id=${outcome.requestId}`);
    } else if (outcome.kind === "retry" && m.attempts + 1 < MAX_DEPLOY_ATTEMPTS) {
      this.sql.exec("UPDATE matches SET attempts = attempts + 1 WHERE id = ?", m.id);
      console.log(`match ${m.id} deploy retry status=${outcome.status} ${outcome.message}`);
    } else {
      this.markFailed(m.id, `deploy failed (${outcome.status}): ${outcome.message}`);
    }
  }

  private markReady(id: string, info: edgegap.DeploymentInfo, via: string): void {
    this.sql.exec(
      "UPDATE matches SET status = 'ready', fqdn = ?, ip = ?, port = ?, location = ?, ready_at = ? WHERE id = ?",
      info.fqdn, info.public_ip, info.port, info.location, Date.now(), id,
    );
    this.sql.exec("UPDATE tickets SET status = 'ready' WHERE match_id = ?", id);
    console.log(`match ${id} ready via ${via} at ${info.fqdn}:${info.port} (${info.location})`);
  }

  private markFailed(id: string, error: string): void {
    this.sql.exec("UPDATE matches SET status = 'failed', error = ?, ended_at = ? WHERE id = ?", error, Date.now(), id);
    this.sql.exec("UPDATE tickets SET status = 'failed' WHERE match_id = ?", id);
    console.log(`match ${id} failed: ${error}`);
  }

  private markEnded(id: string, why: string): void {
    this.sql.exec("UPDATE matches SET status = 'ended', ended_at = ? WHERE id = ? AND status != 'failed'", Date.now(), id);
    console.log(`match ${id} ended (${why})`);
  }

  private async ensureAlarm(): Promise<void> {
    const busy =
      (this.one<{ n: number }>(
        "SELECT (SELECT COUNT(*) FROM tickets WHERE status = 'queued') + (SELECT COUNT(*) FROM matches WHERE status IN ('deploying', 'ready')) AS n",
      )?.n ?? 0) > 0;
    if (busy && (await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(Date.now() + TICK_MS);
  }

  private one<T extends Record<string, SqlStorageValue>>(query: string, ...args: unknown[]): T | undefined {
    return this.sql.exec<T>(query, ...args).toArray()[0];
  }
}
