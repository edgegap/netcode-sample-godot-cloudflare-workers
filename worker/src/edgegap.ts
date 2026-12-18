// Minimal Edgegap Deployments API client. The API token is a Worker secret:
// it never reaches the game client or the game server.

export interface EdgegapEnv {
  EDGEGAP_API_TOKEN: string;
  EDGEGAP_API_URL: string;
  EDGEGAP_APP: string;
  EDGEGAP_VERSION: string;
}

export type EdgegapUser =
  | { user_type: "ip_address"; user_data: { ip_address: string } }
  | { user_type: "geo_coordinates"; user_data: { latitude: number; longitude: number } };

export interface DeployRequest {
  users: EdgegapUser[];
  env: { key: string; value: string; hidden: boolean }[];
  tags: string[];
  webhookBase?: string; // omitted when the Worker has no public URL (wrangler dev)
}

export interface DeploymentInfo {
  request_id: string;
  fqdn: string;
  public_ip: string;
  port: number;
  location: string;
}

export type DeployOutcome =
  | { kind: "accepted"; requestId: string }
  | { kind: "retry"; status: number; message: string } // 422 no capacity, 429, 5xx, network
  | { kind: "fatal"; status: number; message: string }; // 400/401: fix the config

function headers(env: EdgegapEnv): HeadersInit {
  return { Authorization: `token ${env.EDGEGAP_API_TOKEN}`, "Content-Type": "application/json" };
}

export async function deploy(env: EdgegapEnv, req: DeployRequest): Promise<DeployOutcome> {
  const body: Record<string, unknown> = {
    application: env.EDGEGAP_APP,
    version: env.EDGEGAP_VERSION,
    users: req.users,
    environment_variables: req.env.map((e) => ({ key: e.key, value: e.value, is_hidden: e.hidden })),
    tags: req.tags.map((t) => t.slice(0, 40)),
  };
  if (req.webhookBase) {
    body.webhook_on_ready = { url: `${req.webhookBase}/ready` };
    body.webhook_on_error = { url: `${req.webhookBase}/error` };
    body.webhook_on_terminated = { url: `${req.webhookBase}/terminated` };
  }
  let res: Response;
  try {
    res = await fetch(`${env.EDGEGAP_API_URL}/v2/deployments`, {
      method: "POST",
      headers: headers(env),
      body: JSON.stringify(body),
    });
  } catch (e) {
    return { kind: "retry", status: 0, message: String(e) };
  }
  const text = await res.text();
  if (res.status === 202) {
    return { kind: "accepted", requestId: (JSON.parse(text) as { request_id: string }).request_id };
  }
  if (res.status === 422 || res.status === 429 || res.status >= 500) {
    return { kind: "retry", status: res.status, message: text.slice(0, 300) };
  }
  return { kind: "fatal", status: res.status, message: text.slice(0, 300) };
}

// Finds a deployment by tag: a deploy call that timed out may still have started one.
export async function findByTag(env: EdgegapEnv, tag: string): Promise<string | null> {
  const query = encodeURIComponent(JSON.stringify({ filters: [{ field: "tags", operator: "eq", value: tag }] }));
  const res = await fetch(`${env.EDGEGAP_API_URL}/v1/deployments?query=${query}`, { headers: headers(env) });
  if (!res.ok) return null;
  const data = (await res.json()) as { data?: { request_id: string }[] };
  return data.data?.[0]?.request_id ?? null;
}

// Fallback when no webhook arrived (webhooks are not retried). Rate limit: 20 req/s per org.
export async function status(
  env: EdgegapEnv,
  requestId: string,
): Promise<{ running: boolean; error: boolean; detail: string; info?: DeploymentInfo }> {
  const res = await fetch(`${env.EDGEGAP_API_URL}/v1/status/${requestId}`, { headers: headers(env) });
  if (!res.ok) return { running: false, error: res.status === 404 || res.status === 410, detail: `status ${res.status}` };
  const d = (await res.json()) as Record<string, any>;
  return {
    running: Boolean(d.running),
    error: Boolean(d.error),
    detail: String(d.error_detail ?? d.current_status ?? ""),
    info: d.running ? toInfo(d) : undefined,
  };
}

export function toInfo(d: Record<string, any>): DeploymentInfo {
  const port = d.ports?.gameport ?? Object.values(d.ports ?? {})[0];
  const loc = d.location ?? {};
  return {
    request_id: String(d.request_id),
    fqdn: String(d.fqdn ?? ""),
    public_ip: String(d.public_ip ?? ""),
    port: Number(port?.external ?? 0),
    location: [loc.city, loc.country].filter(Boolean).join(", "),
  };
}

export async function stop(env: EdgegapEnv, requestId: string): Promise<number> {
  const res = await fetch(`${env.EDGEGAP_API_URL}/v1/stop/${requestId}`, { method: "DELETE", headers: headers(env) });
  return res.status;
}
