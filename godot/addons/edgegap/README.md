# Edgegap Godot plugin for Dedicated Servers quickstart

Editor plugin to export a Linux dedicated server, containerize it with Docker, upload to Edgegap, and deploy a quickstart server.

Supports **Godot 4.3.x** and newer on **Windows**, **macOS**, and **Linux**.

This plugin is intended to help you:

- get started quickly with Dedicated Servers on Edgegap,
- make your server build iteration as fast as possible,
- make multiplayer development 10x easier by removing the need to learn Linux, Docker, or Cloud concepts.

This plugin does not need to be included in your builds, as it's only a development tool and does not have any runtime features.

Video tutorial is coming soon, stay tuned for updates!

## Install

[Please refer to the official guide for installation instructions.](https://docs.edgegap.com/godot)

## Registry and app version through the API

The dock talks to Edgegap API v3 for the container registry, so a push needs no dashboard step:

1. Validating your API token calls `GET /v3/container-registry` (and `POST /v3/container-registry` when your organization has no registry yet).
2. **Upload** issues short-lived push credentials with `POST /v3/container-registry/short-lived-credentials`, logs in with `docker login --password-stdin`, pushes the image, then deletes the credentials with `DELETE /v3/container-registry/short-lived-credentials/{id}` and clears the local Docker login.
3. After the push the dock creates the application (`POST /v1/app`) and the app version (`POST /v1/app/{app}/version`, UDP port 7777) for the pushed tag, so it is ready to deploy.

The same flow by hand, with `EDGEGAP_API_TOKEN` set to `token <your API token>`:

```bash
curl -s -X POST https://api.edgegap.com/v3/container-registry -H "Authorization: $EDGEGAP_API_TOKEN"
# -> {"project":"<project>","registry_host":"registry.edgegap.com",...}

curl -s -X POST https://api.edgegap.com/v3/container-registry/short-lived-credentials \
  -H "Authorization: $EDGEGAP_API_TOKEN" -H "Content-Type: application/json" -d '{"label":"my-push"}'
# -> {"id":"<id>","username":"<user>","secret":"<secret>",...}

printf '%s' '<secret>' | docker login registry.edgegap.com -u '<user>' --password-stdin
docker tag my-server:TAG registry.edgegap.com/<project>/my-server:TAG
docker push registry.edgegap.com/<project>/my-server:TAG

curl -s -X DELETE https://api.edgegap.com/v3/container-registry/short-lived-credentials/<id> -H "Authorization: $EDGEGAP_API_TOKEN"
```

You can create your API token in the [Edgegap dashboard](https://app.edgegap.com/user-settings?tab=tokens).

## Other sources

The only other official distribution channels for this plugin are:
- [The official Godot Asset Store plugin.](https://store.godotengine.org/asset/edgegap-godot/dedicated-game-server-hosting-for-godot/)

## Next Steps

[Please refer to the official guide for Getting Started.](https://docs.edgegap.com/godot)
