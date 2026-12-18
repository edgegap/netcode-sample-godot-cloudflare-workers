class_name EdgegapGameSettings
extends RefCounted

## Edgegap settings for the server lifecycle (edgegap_server.gd).
## Edit the constants, or override them with environment variables at launch
## (handy for test builds and for the app version's env vars on Edgegap).
## This sample matches players in the Cloudflare lobby, not the Edgegap
## matchmaker, so only the transport, port and lifecycle settings are used.

enum Transport { ENET, WEBSOCKET }

## ENET = ENetMultiplayerPeer (UDP; app version port protocol UDP).
## WEBSOCKET = WebSocketMultiplayerPeer (TCP; app version port protocol WS,
## with TLS Upgrade on for web exports and any wss:// client).
const TRANSPORT := Transport.ENET
## Port the server binds inside the container. Must equal the app version's
## internal port. Env: EDGEGAP_PORT.
const PORT := 7777
## Port name on the app version.
const PORT_NAME := "gameport"
## WebSocket only: true when the app version's port has TLS Upgrade on.
const USE_TLS := true

## Server lifecycle (seconds). Env: EDGEGAP_START_GRACE, EDGEGAP_JOIN_TIMEOUT,
## EDGEGAP_EMPTY_GRACE, EDGEGAP_END_GRACE.
## Start short-handed this long after the first player joined.
const START_GRACE_SECONDS := 30.0
## Stop the deployment if nobody joins within this time.
const JOIN_TIMEOUT_SECONDS := 120.0
## Stop when every player has been gone this long.
const EMPTY_GRACE_SECONDS := 30.0
## After match_ended(), wait this long (results screen) before stopping.
const END_GRACE_SECONDS := 10.0


static func transport() -> Transport:
	match _env("EDGEGAP_TRANSPORT").to_lower():
		"enet", "udp":
			return Transport.ENET
		"websocket", "ws":
			return Transport.WEBSOCKET
	return TRANSPORT


static func port() -> int:
	var value := _env("EDGEGAP_PORT")
	return int(value) if value.is_valid_int() else PORT


static func seconds(key: String, fallback: float) -> float:
	var value := _env(key)
	return float(value) if value.is_valid_float() else fallback


static func _env(key: String) -> String:
	return OS.get_environment(key).strip_edges()
