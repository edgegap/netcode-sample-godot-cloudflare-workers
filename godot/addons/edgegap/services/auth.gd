extends RefCounted

## Token verification on API v3: GET /v3/container-registry (creates the registry if the
## organization has none). Push credentials are short-lived and issued per upload.

const RegistryApiScript = preload("registry_api.gd")
const EdgegapSettings = preload("settings.gd")
const EdgegapLogger = preload("logger.gd")

signal verified(ok: bool, message: String)

var _registry
var _pending_token := ""
var _bound := false

func _init() -> void:
	_registry = RegistryApiScript.new()

func registry_api():
	return _registry

func bind_host(host: Node) -> void:
	_registry.bind_host(host)
	if not _bound:
		_registry.registry_completed.connect(_on_registry_completed)
		_bound = true

func validate_token(token: String) -> void:
	_pending_token = token.strip_edges()
	var err: Error = _registry.fetch_registry(_pending_token)
	if err != OK:
		verified.emit(false, "Failed to start token verification.")

func _on_registry_completed(ok: bool, response_code: int, registry: Dictionary, body: String) -> void:
	if ok:
		EdgegapSettings.set_token(_pending_token)
		EdgegapSettings.set_registry_info(registry)
		verified.emit(true, "Token verified. Registry ready.")
		EdgegapLogger.info("Edgegap API token verified successfully.")
		return
	if response_code == 0:
		verified.emit(false, "Could not reach Edgegap. Check your connection.")
		EdgegapLogger.error("Token verification failed: no response. %s" % body)
		return
	if response_code == 401 or response_code == 403:
		verified.emit(false, "Invalid token (HTTP %d)." % response_code)
		EdgegapLogger.error("Token verification failed: HTTP %d %s" % [response_code, body])
		return
	# Token accepted but the registry could not be read: keep the user signed in.
	EdgegapSettings.set_token(_pending_token)
	EdgegapSettings.clear_registry_info()
	verified.emit(true, "Token verified, but the registry could not be read (HTTP %d). Try again." % response_code)
	EdgegapLogger.error("Couldn't read the Edgegap registry.\n%s" % body)
