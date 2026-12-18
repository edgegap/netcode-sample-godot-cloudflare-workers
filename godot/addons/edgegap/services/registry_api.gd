extends RefCounted

## Edgegap container registry on API v3:
##   GET    /v3/container-registry                          registry host + project (404 if none)
##   POST   /v3/container-registry                          create it (idempotent)
##   POST   /v3/container-registry/short-lived-credentials  24 h push credentials
##   DELETE /v3/container-registry/short-lived-credentials/{id}
## Every call runs on its own HTTPRequest node (child of `host`), so requests never collide.

const EdgegapConstants = preload("../constants.gd")
const EdgegapLogger = preload("logger.gd")

## ok, registry: {"registry_url": host, "project": project}, response body
signal registry_completed(ok: bool, response_code: int, registry: Dictionary, body: String)
## ok, credentials: {"id", "username", "token"}, response body
signal credentials_issued(ok: bool, response_code: int, credentials: Dictionary, body: String)
signal credentials_deleted(ok: bool, response_code: int, credentials_id: String)

var _host: Node
## Exact Authorization header value (includes the "token " scheme).
var _authorization := ""

func bind_host(host: Node) -> void:
	_host = host

func set_authorization(token: String) -> void:
	_authorization = token.strip_edges()

## Verifies the token and returns the registry; creates the registry when the org has none.
func fetch_registry(token: String) -> Error:
	_authorization = token.strip_edges()
	if _authorization.is_empty():
		registry_completed.emit(false, 0, {}, "API token is empty.")
		return ERR_INVALID_PARAMETER
	EdgegapLogger.info("Registry: GET v3/container-registry")
	return _send(HTTPClient.METHOD_GET, "/v3/container-registry", "", _on_registry_get)

func issue_credentials(label: String = "godot-plugin") -> Error:
	EdgegapLogger.info("Registry: POST v3/container-registry/short-lived-credentials")
	var body := JSON.stringify({"label": label})
	return _send(HTTPClient.METHOD_POST, "/v3/container-registry/short-lived-credentials", body, _on_issue)

func delete_credentials(credentials_id: String) -> Error:
	if credentials_id.is_empty():
		return ERR_INVALID_PARAMETER
	EdgegapLogger.info("Registry: DELETE v3/container-registry/short-lived-credentials/%s" % credentials_id)
	return _send(
		HTTPClient.METHOD_DELETE,
		"/v3/container-registry/short-lived-credentials/%s" % credentials_id.uri_encode(),
		"",
		_on_delete.bind(credentials_id)
	)

func _send(method: int, path: String, body: String, handler: Callable) -> Error:
	if _host == null or not is_instance_valid(_host):
		EdgegapLogger.error("Registry API: no host node bound.")
		return ERR_UNCONFIGURED
	var http := HTTPRequest.new()
	_host.add_child(http)
	http.request_completed.connect(
		func(result: int, code: int, _headers: PackedStringArray, bytes: PackedByteArray) -> void:
			http.queue_free()
			handler.call(result, code, bytes.get_string_from_utf8())
	)
	var headers := PackedStringArray([
		"Authorization: %s" % _authorization,
		"Accept: application/json",
	])
	if not body.is_empty():
		headers.append("Content-Type: application/json")
	var err := http.request(EdgegapConstants.API_BASE + path, headers, method, body)
	if err != OK:
		EdgegapLogger.error("Registry API request failed to start: %s" % error_string(err))
		http.queue_free()
	return err

func _parse_registry(text: String) -> Dictionary:
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {}
	var host := str(parsed.get("registry_host", ""))
	var project := str(parsed.get("project", ""))
	if host.is_empty() or project.is_empty():
		return {}
	return {"registry_url": host, "project": project}

func _on_registry_get(result: int, code: int, text: String) -> void:
	if result != HTTPRequest.RESULT_SUCCESS:
		EdgegapLogger.error("Registry HTTP transport error: result=%d" % result)
		registry_completed.emit(false, code, {}, text)
		return
	if code == 404:
		# The org has no registry yet: create it (POST is idempotent).
		EdgegapLogger.info("Registry: none yet, POST v3/container-registry")
		var err := _send(HTTPClient.METHOD_POST, "/v3/container-registry", "", _on_registry_post)
		if err != OK:
			registry_completed.emit(false, code, {}, text)
		return
	_emit_registry(code, text)

func _on_registry_post(result: int, code: int, text: String) -> void:
	if result != HTTPRequest.RESULT_SUCCESS:
		registry_completed.emit(false, code, {}, text)
		return
	_emit_registry(code, text)

func _emit_registry(code: int, text: String) -> void:
	var registry := {}
	var ok := code >= 200 and code < 300
	if ok:
		registry = _parse_registry(text)
		ok = not registry.is_empty()
		if ok:
			EdgegapLogger.info("Registry ready (host=%s, project=%s)." % [registry.registry_url, registry.project])
		else:
			EdgegapLogger.error("Registry response had no host/project.")
	else:
		EdgegapLogger.error("Registry request failed: HTTP %d %s" % [code, text])
	registry_completed.emit(ok, code, registry, text)

func _on_issue(result: int, code: int, text: String) -> void:
	var credentials := {}
	var ok := result == HTTPRequest.RESULT_SUCCESS and code >= 200 and code < 300
	if ok:
		var parsed: Variant = JSON.parse_string(text)
		if typeof(parsed) == TYPE_DICTIONARY:
			credentials = {
				"id": str(parsed.get("id", "")),
				"username": str(parsed.get("username", "")),
				"token": str(parsed.get("secret", "")),
			}
		if str(credentials.get("username", "")).is_empty() or str(credentials.get("token", "")).is_empty():
			ok = false
			credentials = {}
			EdgegapLogger.error("Short-lived credentials response incomplete.")
		else:
			EdgegapLogger.info("Short-lived registry credentials issued (id=%s)." % credentials.id)
	else:
		EdgegapLogger.error("Issuing registry credentials failed: HTTP %d %s" % [code, text])
	# Never log the response body on success: it holds the secret.
	credentials_issued.emit(ok, code, credentials, "" if ok else text)

func _on_delete(result: int, code: int, text: String, credentials_id: String) -> void:
	var ok := result == HTTPRequest.RESULT_SUCCESS and (code == 204 or code == 404)
	if ok:
		EdgegapLogger.info("Short-lived registry credentials deleted (id=%s)." % credentials_id)
	else:
		EdgegapLogger.warn("Deleting registry credentials failed: HTTP %d %s" % [code, text])
	credentials_deleted.emit(ok, code, credentials_id)

## ---- App + version (v1), so a push needs no dashboard step -----------------------
signal version_created(ok: bool, response_code: int, version_name: String, body: String)

## The API requires an app icon: a 1x1 PNG placeholder, replaceable in the dashboard.
const APP_ICON_PNG_BASE64 := "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="

## Creates the app (an existing one is kept) then POST /v1/app/{app}/version for the pushed image.
func create_app_version(app_name: String, version_name: String, registry_host: String, image_path: String, image_tag: String, port: int) -> Error:
	var app_body := JSON.stringify({"name": app_name, "is_active": true, "image": APP_ICON_PNG_BASE64})
	EdgegapLogger.info("Registry: POST v1/app (%s)" % app_name)
	var version_body := JSON.stringify({
		"name": version_name,
		"docker_repository": registry_host,
		# The version pulls with the organization's registry profile: no login is stored on it.
		"registry_profile": "Edgegap",
		"docker_image": image_path,
		"docker_tag": image_tag,
		"req_cpu": 1024,
		"req_memory": 1024,
		"req_video": 0,
		"ports": [{"port": port, "protocol": "UDP", "to_check": false, "tls_upgrade": false, "name": "game-port"}],
	})
	return _send(
		HTTPClient.METHOD_POST, "/v1/app", app_body,
		_on_app_created.bind(app_name, version_name, version_body)
	)

func _on_app_created(result: int, code: int, text: String, app_name: String, version_name: String, version_body: String) -> void:
	# 200/201 created; 409 (name taken) means the app already exists: both are fine.
	if result != HTTPRequest.RESULT_SUCCESS or not (code >= 200 and code < 300 or code == 409):
		EdgegapLogger.error("Creating app failed: HTTP %d %s" % [code, text])
		version_created.emit(false, code, version_name, text)
		return
	EdgegapLogger.info("Registry: POST v1/app/%s/version (%s)" % [app_name, version_name])
	var err := _send(
		HTTPClient.METHOD_POST, "/v1/app/%s/version" % app_name.uri_encode(), version_body,
		_on_version_created.bind(version_name)
	)
	if err != OK:
		version_created.emit(false, 0, version_name, "request failed to start")

func _on_version_created(result: int, code: int, text: String, version_name: String) -> void:
	var ok := result == HTTPRequest.RESULT_SUCCESS and code >= 200 and code < 300
	if ok:
		EdgegapLogger.info("App version created: %s" % version_name)
	else:
		EdgegapLogger.error("Creating app version failed: HTTP %d %s" % [code, text])
	version_created.emit(ok, code, version_name, text)
