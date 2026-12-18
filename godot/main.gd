extends Node

## Server launch (Dedicated Server export, `-- --server`, or any Edgegap
## deployment): hosts the match with the EdgegapServer lifecycle.
## Client launch: Find Match → Cloudflare lobby → direct ENet (UDP) connection
## to the Edgegap server the lobby started.
##
## Test switches (env): EMBER_FIND_MATCH=1 presses Find Match at launch,
## EMBER_BOT=1 plays by itself and quits after the round, EMBER_NAME sets the
## name, EMBER_CONNECT=host:port skips the lobby (local server tests).

const ArenaScript := preload("res://game/arena.gd")
const CONNECT_RETRY_SECONDS := 60.0

var arena: Node2D
var lobby: CloudflareLobby
var _menu: Control
var _name_edit: LineEdit
var _button: Button
var _status: Label
var _join_token := ""
var _player_name := ""
var _reached_server := false


func _ready() -> void:
	arena = ArenaScript.new()
	arena.name = "Arena"
	add_child(arena)
	if EdgegapServer.is_server_launch():
		_start_server()
	else:
		_start_client()


# ---- Server ---------------------------------------------------------------

func _start_server() -> void:
	arena.setup_server()
	EdgegapServer.count_registered_only = true # a peer counts once its join token checks out
	if EdgegapServer.host(multiplayer, 8) == null:
		return
	EdgegapServer.expected_players = arena.expected_players() # start as soon as every matched player is in
	EdgegapServer.match_ready.connect(arena.start_round)


# ---- Client ---------------------------------------------------------------

func _start_client() -> void:
	arena.bot = OS.get_environment("EMBER_BOT") == "1"
	_player_name = OS.get_environment("EMBER_NAME")
	if _player_name.is_empty():
		_player_name = "Player%03d" % (randi() % 1000)
	_build_menu()
	lobby = CloudflareLobby.new()
	add_child(lobby)
	lobby.status_changed.connect(_set_status)
	lobby.failed.connect(func(reason: String) -> void:
		_set_status(reason)
		_button.text = "Find Match"
		if arena.bot:
			get_tree().quit(1)
	)
	lobby.match_found.connect(_on_match_found)
	arena.round_finished.connect(_on_round_finished)
	multiplayer.connected_to_server.connect(_on_connected)
	multiplayer.server_disconnected.connect(func() -> void: _set_status("Disconnected from the server"))

	var direct := OS.get_environment("EMBER_CONNECT")
	if not direct.is_empty():
		var parts := direct.split(":")
		_connect_to(parts[0], int(parts[1]), OS.get_environment("EMBER_JOIN_TOKEN"))
	elif OS.get_environment("EMBER_FIND_MATCH") == "1":
		_on_find_pressed()


func _on_find_pressed() -> void:
	if lobby.is_searching():
		lobby.cancel()
		_button.text = "Find Match"
		return
	_player_name = _name_edit.text.strip_edges() if not _name_edit.text.strip_edges().is_empty() else _player_name
	_button.text = "Cancel"
	lobby.find_match(_player_name)


func _on_match_found(server: Dictionary, join_token: String) -> void:
	_set_status("Connecting to %s (%s)..." % [server.get("location", "server"), server.get("ip", "")])
	_connect_to(String(server.get("ip", "")), int(server.get("port", 0)), join_token)


## Ready on Edgegap means the container started; the engine may still be
## loading, so keep trying for up to a minute.
func _connect_to(host: String, port: int, join_token: String) -> void:
	_join_token = join_token
	_reached_server = false
	_menu.visible = false
	var deadline := Time.get_ticks_msec() + CONNECT_RETRY_SECONDS * 1000.0
	# Retry only until the server answers once: a server that then drops us rejected the join token.
	while Time.get_ticks_msec() < deadline and not _reached_server:
		var peer := ENetMultiplayerPeer.new()
		if peer.create_client(host, port) == OK:
			multiplayer.multiplayer_peer = peer
			print("CLIENT connecting %s:%d" % [host, port])
			var waited := 0.0
			while waited < 5.0 and peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTING:
				await get_tree().create_timer(0.25).timeout
				waited += 0.25
			if peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED:
				return
			peer.close()
			multiplayer.multiplayer_peer = null
		await get_tree().create_timer(1.0).timeout
	_set_status("The server refused the join" if _reached_server else "Could not reach the server")
	_menu.visible = true
	if arena.bot:
		get_tree().quit(1)


func _on_connected() -> void:
	print("CLIENT connected")
	_reached_server = true
	_set_status("")
	arena.hello.rpc_id(1, _join_token, _player_name)


func _on_round_finished(results: Array) -> void:
	var lines := PackedStringArray()
	for r: Dictionary in results:
		lines.append("%s  %d" % [r.name, int(r.score)])
	_set_status("Results:  " + "   ".join(lines))
	await get_tree().create_timer(3.0).timeout
	multiplayer.multiplayer_peer = null
	if arena.bot:
		print("CLIENT done")
		get_tree().quit(0)
		return
	_menu.visible = true
	_button.text = "Find Match"


func _set_status(text: String) -> void:
	if _status:
		_status.text = text
	arena.set_status(text)


func _build_menu() -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	_menu = VBoxContainer.new()
	_menu.position = Vector2(330, 200)
	_menu.custom_minimum_size = Vector2(300, 0)
	layer.add_child(_menu)
	var title := Label.new()
	title.text = "Ember Rush"
	title.add_theme_font_size_override("font_size", 40)
	_menu.add_child(title)
	_name_edit = LineEdit.new()
	_name_edit.placeholder_text = _player_name
	_menu.add_child(_name_edit)
	_button = Button.new()
	_button.text = "Find Match"
	_button.pressed.connect(_on_find_pressed)
	_menu.add_child(_button)
	_status = Label.new()
	_status.autowrap_mode = TextServer.AUTOWRAP_WORD
	_menu.add_child(_status)
