extends Node2D

## Ember Rush: grab the most embers before the timer runs out.
## Server-authoritative. Clients send their move direction; the server
## simulates, sends snapshots at 20 Hz and decides the results. The same node
## (/root/Main/Arena) exists on both sides so the RPCs line up.

signal round_finished(results: Array)

const SIZE := Vector2(960, 600)
const PLAYER_RADIUS := 18.0
const EMBER_RADIUS := 8.0
const SPEED := 260.0
const EMBER_COUNT := 6
const SNAPSHOT_EVERY := 3 # physics frames (60 Hz / 3 = 20 Hz)
const COLORS := [Color("ff7a45"), Color("4cc9f0"), Color("b5e48c"), Color("f72585")]

enum Phase { WAITING, PLAYING, OVER }

# Server state
var players: Dictionary = {} # peer_id -> {name, pos, dir, score, color}
var embers: Array[Vector2] = []
var phase := Phase.WAITING
var time_left := 0.0
var _join_tokens: Dictionary = {} # join token -> player name (from the lobby)
var _used_tokens: Dictionary = {}
var _frame := 0
var _rng := RandomNumberGenerator.new()

# Client state
var my_id := 0
var bot := false
var _view: Dictionary = {}
var _status_text := ""


# ---- Server ---------------------------------------------------------------

func setup_server() -> void:
	var raw := OS.get_environment("JOIN_TOKENS")
	var parsed: Variant = JSON.parse_string(raw) if not raw.is_empty() else null
	if parsed is Array:
		for entry: Variant in parsed:
			if entry is Dictionary:
				_join_tokens[String(entry.get("t", ""))] = String(entry.get("n", "Player"))
	print("ARENA server join_tokens=%d round_seconds=%d" % [_join_tokens.size(), round_seconds()])
	multiplayer.peer_disconnected.connect(func(id: int) -> void: players.erase(id))
	for i in EMBER_COUNT:
		embers.append(_random_spot())
	set_physics_process(true)


func expected_players() -> int:
	return _join_tokens.size()


static func round_seconds() -> float:
	var v := OS.get_environment("EMBER_ROUND_SECONDS")
	return float(v) if v.is_valid_float() else 60.0


func start_round(_count: int = 0) -> void:
	phase = Phase.PLAYING
	time_left = round_seconds()
	for p: Dictionary in players.values():
		p.score = 0
	print("ARENA round_started players=%d" % players.size())


## First message from a client. Without join tokens (a local test server) anyone
## may join; on Edgegap only the players the lobby matched get in.
@rpc("any_peer", "call_remote", "reliable")
func hello(join_token: String, player_name: String) -> void:
	if not multiplayer.is_server():
		return
	var peer := multiplayer.get_remote_sender_id()
	if not _join_tokens.is_empty():
		if not _join_tokens.has(join_token) or _used_tokens.has(join_token):
			print("ARENA rejected peer=%d" % peer)
			multiplayer.multiplayer_peer.disconnect_peer(peer)
			return
		_used_tokens[join_token] = peer
		player_name = _join_tokens[join_token]
	var color: Color = COLORS[players.size() % COLORS.size()]
	players[peer] = {"name": player_name.left(16), "pos": _random_spot(), "dir": Vector2.ZERO, "score": 0, "color": color}
	print("ARENA joined peer=%d name=%s" % [peer, player_name])
	welcome.rpc_id(peer, peer)
	EdgegapServer.player_registered(peer)


@rpc("any_peer", "call_remote", "unreliable_ordered")
func move(dir: Vector2) -> void:
	var peer := multiplayer.get_remote_sender_id()
	if players.has(peer):
		players[peer].dir = dir.limit_length(1.0)


func _physics_process(delta: float) -> void:
	if multiplayer.multiplayer_peer == null or not multiplayer.is_server():
		_client_physics()
		return
	for p: Dictionary in players.values():
		p.pos = (p.pos + p.dir * SPEED * delta).clamp(Vector2(PLAYER_RADIUS, PLAYER_RADIUS), SIZE - Vector2(PLAYER_RADIUS, PLAYER_RADIUS))
		if phase == Phase.PLAYING:
			for i in embers.size():
				if p.pos.distance_to(embers[i]) < PLAYER_RADIUS + EMBER_RADIUS:
					p.score += 1
					embers[i] = _random_spot()
	if phase == Phase.PLAYING:
		time_left -= delta
		if time_left <= 0.0:
			_end_round()
	_frame += 1
	if _frame % SNAPSHOT_EVERY == 0 and not players.is_empty():
		# Only to players whose join token checked out, never to every connected peer.
		var snap := _snapshot()
		for id: int in players:
			snapshot.rpc_id(id, snap)


func _end_round() -> void:
	phase = Phase.OVER
	time_left = 0.0
	var results: Array = []
	for p: Dictionary in players.values():
		results.append({"name": p.name, "score": p.score})
	results.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return a.score > b.score)
	print("ARENA round_over results=%s" % JSON.stringify(results))
	for id: int in players:
		round_over.rpc_id(id, results)
	_post_results(results)
	EdgegapServer.match_ended()


## Reports the results to the Cloudflare lobby, which keeps the leaderboard.
## The URL and its token come from the lobby as deployment env vars.
func _post_results(results: Array) -> void:
	var url := OS.get_environment("RESULTS_URL")
	if url.is_empty():
		return
	var http := HTTPRequest.new()
	http.timeout = 10.0
	add_child(http)
	http.request_completed.connect(func(result: int, code: int, _h: PackedStringArray, _b: PackedByteArray) -> void:
		print("ARENA results_posted result=%d http=%d" % [result, code])
	)
	var headers := ["Content-Type: application/json", "Authorization: Bearer " + OS.get_environment("RESULTS_TOKEN")]
	http.request(url, headers, HTTPClient.METHOD_POST, JSON.stringify({"scores": results}))


func _snapshot() -> Dictionary:
	var p: Array = []
	for id: int in players:
		var pl: Dictionary = players[id]
		p.append([id, pl.pos, pl.score, pl.name, pl.color])
	return {"ph": phase, "t": time_left, "p": p, "e": embers}


func _random_spot() -> Vector2:
	return Vector2(_rng.randf_range(40, SIZE.x - 40), _rng.randf_range(60, SIZE.y - 40))


# ---- Client ---------------------------------------------------------------

@rpc("authority", "call_remote", "reliable")
func welcome(peer_id: int) -> void:
	my_id = peer_id
	print("ARENA welcome my_id=%d" % my_id)


@rpc("authority", "call_remote", "unreliable_ordered")
func snapshot(data: Dictionary) -> void:
	_view = data
	queue_redraw()


@rpc("authority", "call_remote", "reliable")
func round_over(results: Array) -> void:
	print("ARENA results %s" % JSON.stringify(results))
	round_finished.emit(results)


func set_status(text: String) -> void:
	_status_text = text
	queue_redraw()


func _client_physics() -> void:
	if my_id == 0 or multiplayer.multiplayer_peer == null:
		return
	var dir := Input.get_vector("ui_left", "ui_right", "ui_up", "ui_down")
	if bot:
		dir = _bot_direction()
	move.rpc_id(1, dir)


func _bot_direction() -> Vector2:
	var me := Vector2.ZERO
	for p: Array in _view.get("p", []):
		if p[0] == my_id:
			me = p[1]
	var best := Vector2.ZERO
	var best_d := INF
	for e: Vector2 in _view.get("e", []):
		var d := me.distance_to(e)
		if d < best_d:
			best_d = d
			best = e
	return (best - me).normalized() if best_d < INF else Vector2.ZERO


func _draw() -> void:
	draw_rect(Rect2(Vector2.ZERO, SIZE), Color("1b1b2f"))
	for e: Vector2 in _view.get("e", []):
		draw_circle(e, EMBER_RADIUS, Color("ffb703"))
	var font := ThemeDB.fallback_font
	for p: Array in _view.get("p", []):
		draw_circle(p[1], PLAYER_RADIUS, p[4])
		if p[0] == my_id:
			draw_arc(p[1], PLAYER_RADIUS + 4, 0, TAU, 32, Color.WHITE, 2)
		draw_string(font, p[1] + Vector2(-PLAYER_RADIUS, -PLAYER_RADIUS - 6), "%s %d" % [p[3], p[2]], HORIZONTAL_ALIGNMENT_LEFT, -1, 14)
	var header := _status_text
	if not _view.is_empty():
		match int(_view.get("ph", 0)):
			Phase.WAITING:
				header = "Waiting for the other players..."
			Phase.PLAYING:
				header = "Grab the embers!  %d s" % ceili(float(_view.get("t", 0)))
			Phase.OVER:
				header = "Round over"
	draw_string(font, Vector2(16, 30), header, HORIZONTAL_ALIGNMENT_LEFT, -1, 20)
