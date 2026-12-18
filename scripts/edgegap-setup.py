#!/usr/bin/env python3
"""Ember Rush: build and push the Godot server, create the Edgegap app and version.

Needs EDGEGAP_API_TOKEN in the environment (dashboard → User Settings → Tokens),
Docker running, and with --build the Godot 4.7 editor (GODOT env var or `godot`
on PATH) with its Linux export templates.

    python scripts/edgegap-setup.py --build            # export, build, push, app, version
    python scripts/edgegap-setup.py --tag 20261218-1907 # push an image you already built

It reuses what already exists (registry, app, version), pushes with short-lived
registry credentials it deletes afterwards, and writes the version into
worker/wrangler.jsonc as EDGEGAP_VERSION. The token is never printed or saved.
"""
import argparse
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GODOT_DIR = ROOT / "godot"
API = os.environ.get("EDGEGAP_API_URL", "https://api.edgegap.com")


def auth_header() -> str:
    token = os.environ.get("EDGEGAP_API_TOKEN", "").strip()
    if not token:
        sys.exit("Set EDGEGAP_API_TOKEN first.")
    return token if token.lower().startswith("token ") else "token " + token


def call(method: str, path: str, body=None):
    req = urllib.request.Request(
        API + path,
        method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": auth_header(), "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as res:
            text = res.read().decode()
            return res.status, json.loads(text) if text else {}
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()[:400]


def run(cmd, **kw):
    print("+", " ".join(cmd))
    subprocess.run(cmd, check=True, **kw)


def build(tag: str, image: str) -> None:
    godot = os.environ.get("GODOT") or shutil.which("godot") or shutil.which("godot4")
    if not godot:
        sys.exit("Set GODOT to the Godot 4.7 editor binary (the console build on Windows).")
    (GODOT_DIR / "build").mkdir(exist_ok=True)
    run([godot, "--headless", "--path", str(GODOT_DIR), "--import"])
    run([godot, "--headless", "--path", str(GODOT_DIR), "--export-release", "Edgegap Linux Server",
         "build/edgegap-linux-server.x86_64"])
    run(["docker", "build", "--platform", "linux/amd64", "-f", "addons/edgegap/defaults/Dockerfile",
         "--build-arg", "SERVER_BUILD_PATH=build/edgegap-linux-server", "-t", f"{image}:{tag}", "."], cwd=GODOT_DIR)


def push(tag: str, image: str) -> str:
    status, reg = call("GET", "/v3/container-registry")
    if status == 404:
        status, reg = call("POST", "/v3/container-registry")
    if status not in (200, 201):
        sys.exit(f"Container registry: {status} {reg}")
    host, project = reg.get("registry_host", "registry.edgegap.com"), reg["project"]
    status, cred = call("POST", "/v3/container-registry/short-lived-credentials", {"label": f"ember-rush setup {tag}"})
    if status not in (200, 201):
        sys.exit(f"Registry credentials: {status} {cred}")
    remote = f"{host}/{project}/{image}:{tag}"
    try:
        subprocess.run(["docker", "login", host, "-u", cred["username"], "--password-stdin"],
                       input=cred["secret"].encode(), check=True, capture_output=True)
        run(["docker", "tag", f"{image}:{tag}", remote])
        run(["docker", "push", remote])
    finally:
        subprocess.run(["docker", "logout", host], capture_output=True)
        call("DELETE", f"/v3/container-registry/short-lived-credentials/{cred['id']}")
    return f"{project}/{image}"


def ensure_app_and_version(app: str, tag: str, docker_image: str) -> None:
    status, _ = call("GET", f"/v1/app/{app}")
    if status == 404:
        status, body = call("POST", "/v1/app", {"name": app, "is_active": True, "image": ""})
        if status not in (200, 201):
            sys.exit(f"Create app: {status} {body}")
        print(f"created app {app}")
    status, _ = call("GET", f"/v1/app/{app}/version/{tag}")
    if status == 200:
        print(f"version {tag} already exists")
        return
    status, body = call("POST", f"/v1/app/{app}/version", {
        "name": tag,
        "docker_repository": "registry.edgegap.com",
        "docker_image": docker_image,
        "docker_tag": tag,
        "registry_profile": "Edgegap",  # pull with the organization's own registry login
        "req_cpu": 512,
        "req_memory": 1024,
        "max_duration": 30,
        "restart_policy": "never",  # one match per deployment; the server stops itself
        "verify_image": True,
        "ports": [{"port": 7777, "protocol": "UDP", "name": "gameport", "to_check": True}],
    })
    if status not in (200, 201):
        sys.exit(f"Create version: {status} {body}")
    print(f"created version {app}/{tag}")


def pin_worker(tag: str) -> None:
    cfg = ROOT / "worker" / "wrangler.jsonc"
    text = cfg.read_text(encoding="utf-8")
    cfg.write_text(re.sub(r'("EDGEGAP_VERSION":\s*)"[^"]*"', rf'\1"{tag}"', text), encoding="utf-8")
    print(f"worker/wrangler.jsonc: EDGEGAP_VERSION = {tag}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tag", default=datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d-%H%M"))
    parser.add_argument("--app", default="ember-rush")
    parser.add_argument("--image", default="ember-rush")
    parser.add_argument("--build", action="store_true", help="export the server and build the image first")
    args = parser.parse_args()
    if args.build:
        build(args.tag, args.image)
    docker_image = push(args.tag, args.image)
    ensure_app_and_version(args.app, args.tag, docker_image)
    pin_worker(args.tag)
    print("\nNext, in worker/: npx wrangler deploy, then npx wrangler secret put EDGEGAP_API_TOKEN")


if __name__ == "__main__":
    main()
