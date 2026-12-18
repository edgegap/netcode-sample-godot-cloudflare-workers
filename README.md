# Ember Rush: Godot dedicated servers on Edgegap, lobby on Cloudflare Workers

A small Godot 4 multiplayer game that splits the backend the way each platform is strongest:

- **Cloudflare Workers + one Durable Object** run the control plane: the queue, grouping players into matches, and the leaderboard.
- **Edgegap** runs the match: the headless Godot server build, started on demand near all the matched players.
- **Game traffic goes straight from the clients to the Edgegap server over UDP** (Godot ENet). It never passes through Cloudflare.

Keep your lobby on Cloudflare and run your engine's server build as is, with no port to JavaScript.

```mermaid
sequenceDiagram
    participant C as Godot clients
    participant W as Worker + Lobby DO (Cloudflare)
    participant E as Edgegap API
    participant S as Godot server (Edgegap)
    C->>W: POST /api/queue (name)
    Note over W: the Worker sees each player's IP
    W->>E: POST /v2/deployments (every player's IP, join tokens, webhooks)
    E->>S: start the server near all players
    E-->>W: webhook: ready (ip, port)
    C->>W: GET /api/tickets/:id
    W-->>C: server ip:port + join token
    C->>S: ENet over UDP, join token checked
    S->>W: POST /api/matches/:id/results
    S->>E: self-stop when the match ends
    E-->>W: webhook: terminated
```

## The game

2 to 4 players grab embers in a 60-second round; the most embers wins. It's server-authoritative: clients send their move direction, and the server simulates, sends snapshots at 20 Hz, decides the results and reports them to the lobby. The game draws everything with `_draw()`, so the project has no art assets.

## Same setup for Unity, Unreal, Defold and any other engine

Godot is just the example here. The Cloudflare side (`worker/`) and the Edgegap deploy flow know nothing about the engine. The lobby queues players, deploys an app version, waits for the webhook and hands out `ip:port` and a join token. Any game server that runs in a Linux container plugs into it.

Per engine, only two pieces change:

| | What it does | Unity | Unreal Engine | Defold | Any other (custom C++/Rust/Go, Node.js...) |
|---|---|---|---|---|---|
| **Match server** in the container | Reads `JOIN_TOKENS`, admits only peers with a matching token, posts results to `RESULTS_URL` with `RESULTS_TOKEN`, stops itself through `ARBITRIUM_DELETE_URL` | Linux Dedicated Server build ([Edgegap Unity plugin](https://github.com/edgegap/buildtool-unity-plugin)) | Linux server target ([Edgegap Unreal SDK](https://github.com/edgegap/sdk-unreal-engine)) | Headless Linux bundle (`dmengine_headless`) or the game's own server | Any Linux binary or script in a Docker image |
| **Client** lobby call | `POST /api/queue`, poll `GET /api/tickets/:id`, then connect to `server.ip:server.port` and send the join token first | `UnityWebRequest` | `FHttpModule` | `http.request` | Any HTTP client |

Transport is the game's choice:
- **Native clients** keep UDP: an app version port with protocol `UDP`, like this sample's ENet.
- **Browser clients** use WebSocket: a `WS` port with TLS Upgrade on, and the client connects to `wss://<server.host>:<server.port>`. The lobby already returns the deployment's `host` (FQDN) next to its IP.

Nothing in `worker/` changes either way. Set `EDGEGAP_APP` and `EDGEGAP_VERSION` in `wrangler.jsonc` to your app.

## What's in the repo

| Path | What it is |
|---|---|
| `worker/src/index.ts` | Worker routes: queue, ticket polling, results, leaderboard, Edgegap webhooks |
| `worker/src/lobby.ts` | `Lobby` Durable Object (SQLite): queue, match forming, Edgegap deploy, webhook and status fallback, results |
| `worker/src/edgegap.ts` | Edgegap Deployments API calls: deploy, find by tag, status, stop |
| `godot/edgegap/` | `EdgegapServer` autoload: starts the match when every matched player is in, then stops its own deployment |
| `godot/lobby/cloudflare_lobby.gd` | `CloudflareLobby`: Find Match against the Worker, polls the ticket |
| `godot/game/arena.gd` | The game: server simulation, join-token check, snapshots, results |
| `godot/main.gd` | Server or client launch, menu, connection retries |
| `godot/addons/edgegap/` | [Edgegap Godot plugin](https://github.com/edgegap/buildtool-godot-plugin) 1.1.0: server export, image build, push |

## How the pieces trust each other

| Secret | Who holds it | What it proves |
|---|---|---|
| Edgegap API token | Worker secret (`wrangler secret put`) only | The lobby may start servers. Never in the client or the game server. |
| Ticket secret | The client that queued | Only that client can read its ticket, and so its server address and join token. |
| Join token (one per player) | The player's client and the server (hidden env var `JOIN_TOKENS`) | Only matched players get in. The server sends nothing to a peer before its token checks out. |
| Results token | The server (hidden env var) | Only this match's server can post its results. |
| Webhook token | In the webhook URL | The webhook comes from the deployment this match started (Edgegap webhooks are not signed). |

Edgegap places each match using **every** player's location. The Worker passes each player's public IP from `CF-Connecting-IP`. When a player has only IPv6, it passes Cloudflare's geolocation (`request.cf.latitude/longitude`) instead.

## Run it yourself

Requirements: Godot 4.7 with its export templates, Docker, Node.js 22.19 or newer, a free [Edgegap account](https://app.edgegap.com/auth/register) and a [Cloudflare account](https://dash.cloudflare.com/sign-up). Workers Free covers the SQLite Durable Object. No Spectrum and no paid Cloudflare plan are needed, because match traffic goes to Edgegap.

### 1. Server build on Edgegap

With `EDGEGAP_API_TOKEN` set (dashboard → User Settings → Tokens), one script does the whole step:
- it exports the server and builds the image;
- it pushes with short-lived registry credentials and deletes them afterwards;
- it creates the app and version, reusing what already exists;
- it pins the version in `worker/wrangler.jsonc`.

```bash
GODOT=/path/to/godot python scripts/edgegap-setup.py --build
```

Or by hand: open `godot/` in Godot. In the **Edgegap** dock, paste your API token, then use **Export server**, **Containerize** (image tag: a UTC timestamp such as `20261218-1907`) and **Upload**. The same build from the command line:

```bash
cd godot
godot --headless --path . --import
godot --headless --path . --export-release "Edgegap Linux Server" build/edgegap-linux-server.x86_64
docker build --platform linux/amd64 -f addons/edgegap/defaults/Dockerfile \
  --build-arg SERVER_BUILD_PATH=build/edgegap-linux-server -t ember-rush:20261218-1907 .
```

Create an app `ember-rush` with an app version named after the tag:
- port `7777`, **UDP**, name `gameport`;
- 0.5 vCPU / 1 GB;
- restart policy `never`, because each server runs one match and stops itself;
- max duration 30 minutes.

### 2. Lobby on Cloudflare

```bash
cd worker
npm install
npx wrangler login
# set EDGEGAP_VERSION in wrangler.jsonc to your app version, then:
npx wrangler deploy
npx wrangler secret put EDGEGAP_API_TOKEN     # paste the Edgegap API token
```

Match settings are vars in `wrangler.jsonc`: `MATCH_MIN_PLAYERS` (2), `MATCH_MAX_PLAYERS` (4) and `FILL_WAIT_SECONDS` (10). A match starts as soon as 4 players are queued, or with 2 or 3 once the oldest has waited 10 seconds.

### 3. Clients

Set `LOBBY_URL` in `godot/lobby/cloudflare_lobby.gd` to your Worker's URL, then export the **Windows Client** preset (or add your platform). Players type a name and press **Find Match**.

Bots for a two-client test, from `godot/`:

```bash
export EMBER_LOBBY_URL=https://ember-rush-lobby.<your-subdomain>.workers.dev EMBER_BOT=1 EMBER_FIND_MATCH=1
EMBER_NAME=Ash    godot --headless --path . &
EMBER_NAME=Cinder godot --headless --path . &
npx wrangler tail          # in worker/: match formed, deploying, results
```

`curl <worker>/api/leaderboard` shows the stored results.

## Verified end to end

On 2026-12-18, two headless Godot 4.7.2 clients ran against the deployed Worker:
1. They queued and were matched.
2. The Durable Object deployed `ember-rush` on Edgegap with both players' IPs. The ready webhook arrived 4.7 s after the match formed, from a server in Toronto.
3. Both clients joined over ENet/UDP with their join tokens and played the 60-second round.
4. The server posted the results to the Durable Object and stopped its own deployment.
5. The terminated webhook closed the match.

A local container run also showed that a client with a wrong join token is disconnected and receives no game state.

## Local checks without the cloud

```bash
cd godot
EMBER_ROUND_SECONDS=8 EDGEGAP_QUIT_LOCALLY=1 godot --headless --path . -- --server &
EMBER_BOT=1 EMBER_CONNECT=127.0.0.1:7777 godot --headless --path . &
EMBER_BOT=1 EMBER_CONNECT=127.0.0.1:7777 godot --headless --path . &
```

`npx wrangler dev` runs the lobby locally against the real Edgegap API. Webhooks can't reach localhost, so the Durable Object falls back to polling the deployment status.

## Why the match doesn't run through Cloudflare

A Worker can receive UDP through Spectrum, but it can't open outbound UDP, so it can't forward packets to an engine server. Proxying over TCP would add a hop and lose what UDP is for. So the Worker is the control plane, and the clients connect directly to the Edgegap server. See Cloudflare's [connect handler docs](https://developers.cloudflare.com/workers/runtime-apis/handlers/connect/).

## License

MIT, see [LICENSE](LICENSE). The vendored Edgegap Godot plugin keeps its own license in `godot/addons/edgegap/LICENSE`.
