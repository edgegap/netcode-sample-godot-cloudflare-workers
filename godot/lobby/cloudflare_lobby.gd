class_name CloudflareLobby
extends Node

## Client for the Cloudflare Worker lobby (worker/ in this repo).
## find_match() queues the player, then polls the ticket until the Durable
## Object reports the Edgegap server as ready. The Worker sees the player's
## public IP itself, so the client sends only a display name. The client never
## holds the Edgegap API token: only a ticket secret and, once matched, a
## join token the game server checks.

signal status_changed(text: String)
signal match_found(server: Dictionary, join_token: String)
signal failed(reason: String)

## The Worker's URL, e.g. https://ember-rush-lobby.<account>.workers.dev
## Env EMBER_LOBBY_URL overrides it (local tests: http://127.0.0.1:8787).
const LOBBY_URL := ""
const POLL_SECONDS := 1.5
const SEARCH_TIMEOUT_SECONDS := 240.0

var ticket_id := ""
var _secret := ""
var _searching := false


static func base_url() -> String:
	var env := OS.get_environment("EMBER_LOBBY_URL").strip_edges()
	return (env if not env.is_empty() else LOBBY_URL).trim_suffix("/")


func is_searching() -> bool:
	return _searching


func find_match(player_name: String) -> void:
	if _searching:
		return
	if base_url().is_empty():
		failed.emit("Set LOBBY_URL in lobby/cloudflare_lobby.gd or EMBER_LOBBY_URL")
		return
	_searching = true
	status_changed.emit("Joining the queue...")
	var res := await _request(HTTPClient.METHOD_POST, "/api/queue", {"name": player_name})
	if res.code != 201:
		_fail("Queue refused (%d)" % res.code)
		return
	ticket_id = res.data.get("ticket_id", "")
	_secret = res.data.get("ticket_secret", "")
	print("LOBBY queued ticket=%s" % ticket_id)
	var started := Time.get_ticks_msec()
	var last_status := ""
	while _searching:
		await get_tree().create_timer(POLL_SECONDS).timeout
		if not _searching:
			return
		if Time.get_ticks_msec() - started > SEARCH_TIMEOUT_SECONDS * 1000.0:
			_fail("No match found")
			return
		var t := await _request(HTTPClient.METHOD_GET, "/api/tickets/" + ticket_id, null)
		if t.code != 200:
			_fail("Ticket lost (%d)" % t.code)
			return
		var status: String = t.data.get("status", "")
		if status != last_status:
			print("LOBBY ticket=%s status=%s" % [ticket_id, status])
			last_status = status
		match status:
			"queued":
				status_changed.emit("Searching... %d in queue" % int(t.data.get("queued", 1)))
			"matched":
				status_changed.emit("Match found, starting a server near all players...")
			"ready":
				_searching = false
				var server: Dictionary = t.data.get("server", {})
				print("LOBBY match=%s server=%s:%d location=%s" % [t.data.get("match_id", ""), server.get("ip", ""), int(server.get("port", 0)), server.get("location", "")])
				match_found.emit(server, String(t.data.get("join_token", "")))
				return
			"failed":
				_fail("Server failed: %s" % t.data.get("error", "unknown"))
				return
			_:
				_fail("Ticket %s" % status)
				return


func cancel() -> void:
	if not _searching:
		return
	_searching = false
	if not ticket_id.is_empty():
		await _request(HTTPClient.METHOD_DELETE, "/api/tickets/" + ticket_id, null)
	status_changed.emit("Cancelled")


func _fail(reason: String) -> void:
	_searching = false
	print("LOBBY failed: %s" % reason)
	failed.emit(reason)


func _request(method: int, path: String, body: Variant) -> Dictionary:
	var http := HTTPRequest.new()
	http.timeout = 10.0
	add_child(http)
	var headers := PackedStringArray(["Content-Type: application/json"])
	if not _secret.is_empty():
		headers.append("X-Ticket-Secret: " + _secret)
	var err := http.request(base_url() + path, headers, method, "" if body == null else JSON.stringify(body))
	if err != OK:
		http.queue_free()
		return {"code": 0, "data": {}}
	var result: Array = await http.request_completed
	http.queue_free()
	var code: int = result[1]
	var text: String = (result[3] as PackedByteArray).get_string_from_utf8()
	var parsed: Variant = JSON.parse_string(text) if not text.is_empty() else {}
	return {"code": code, "data": parsed if parsed is Dictionary else {}}
