import { Lobby, type Env, type Player } from "./lobby";

export { Lobby };

// HTTP API for game clients, the game server and Edgegap webhooks.
//   POST   /api/queue                         {name}            -> {ticket_id, ticket_secret}
//   GET    /api/tickets/:id      X-Ticket-Secret                 -> status, then server + join_token
//   DELETE /api/tickets/:id      X-Ticket-Secret                 -> cancel while queued
//   POST   /api/matches/:id/results  Authorization: Bearer <results token>   (game server only)
//   GET    /api/leaderboard
//   POST   /edgegap/:match/:hookToken/(ready|error|terminated)  (Edgegap webhooks)

const IPV4 = /^\d{1,3}(\.\d{1,3}){3}$/;
const PRIVATE_IPV4 = /^(10\.|127\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.)/;

function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), { status, headers: { "Content-Type": "application/json" } });
}

function lobby(env: Env) {
  return env.LOBBY.get(env.LOBBY.idFromName("global"));
}

function playerFrom(request: Request, name: string): Player {
  const ip = request.headers.get("CF-Connecting-IP");
  const cf = request.cf as { latitude?: string; longitude?: string } | undefined;
  return {
    name,
    // Public IPv4 when there is one; otherwise (IPv6, or wrangler dev's loopback) Cloudflare's geolocation.
    ip: ip && IPV4.test(ip) && !PRIVATE_IPV4.test(ip) ? ip : null,
    lat: cf?.latitude ? Number(cf.latitude) : null,
    lon: cf?.longitude ? Number(cf.longitude) : null,
  };
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    const parts = url.pathname.split("/").filter(Boolean);
    const method = request.method;

    if (method === "POST" && url.pathname === "/api/queue") {
      const body = (await request.json().catch(() => ({}))) as { name?: string };
      const name = String(body.name ?? "").replace(/[^\w \-]/g, "").trim().slice(0, 16) || "Player";
      const player = playerFrom(request, name);
      if (!player.ip && player.lat === null) return json({ error: "no client location" }, 400);
      return json(await lobby(env).enqueue(player, url.origin), 201);
    }

    if (parts[0] === "api" && parts[1] === "tickets" && parts.length === 3) {
      const secret = request.headers.get("X-Ticket-Secret") ?? "";
      if (method === "GET") {
        const t = await lobby(env).ticket(parts[2], secret);
        return t ? json(t) : json({ error: "unknown ticket" }, 404);
      }
      if (method === "DELETE") {
        return (await lobby(env).cancel(parts[2], secret)) ? new Response(null, { status: 204 }) : json({ error: "cannot cancel" }, 409);
      }
    }

    if (method === "POST" && parts[0] === "api" && parts[1] === "matches" && parts[3] === "results") {
      const auth = request.headers.get("Authorization") ?? "";
      const ok = await lobby(env).results(parts[2], auth.replace(/^Bearer /, ""), (await request.json().catch(() => ({}))) as { scores?: { name: string; score: number }[] });
      return ok ? json({ ok: true }) : json({ error: "rejected" }, 403);
    }

    if (method === "GET" && url.pathname === "/api/leaderboard") {
      return json(await lobby(env).leaderboard());
    }

    if (method === "POST" && parts[0] === "edgegap" && parts.length === 4) {
      const payload = (await request.json().catch(() => ({}))) as Record<string, unknown>;
      await lobby(env).webhook(parts[1], parts[2], parts[3], payload);
      return json({ ok: true }); // always 2xx: Edgegap does not retry webhooks
    }

    if (url.pathname === "/") {
      return json({ game: "Ember Rush", lobby: "Cloudflare Workers + Durable Objects", match_servers: "Edgegap" });
    }
    return json({ error: "not found" }, 404);
  },
} satisfies ExportedHandler<Env>;
