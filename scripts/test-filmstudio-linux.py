#!/usr/bin/env python3
"""Test the extracted Linux release binary end to end without accounts or credits."""

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import select
import shutil
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import urlopen
import uuid


TARGETS = {"386": (1, 3, "386"), "amd64": (2, 62, "amd64"),
           "armv7": (1, 40, "arm"), "arm64": (2, 183, "arm64")}


def extract_archive(archive, binary, arch):
    assert archive.name == f"filmstudio-core-linux-{arch}.tar.gz"
    with tarfile.open(archive, "r:gz") as bundle:
        members = bundle.getmembers()
        bundled = arch in ("arm64", "amd64")
        assert {Path(m.name).parts[0] for m in members} == (
            {binary.name, "MotionSwift"} if bundled else {binary.name})
        for member in members:
            assert not Path(member.name).is_absolute() and ".." not in Path(member.name).parts
            assert member.isfile() or member.isdir()
        bundle.extractall(binary.parent, filter="data")
        assert os.access(binary, os.X_OK)
        if bundled:
            runtime = binary.parent / "MotionSwift"
            assert (runtime / "LICENSE").is_file() and (runtime / "ThirdParty/ffmpeg-source").is_dir()
            assert os.access(runtime / "payload/motionswift", os.X_OK)
            assert json.loads((runtime / "package.json").read_text())["cpu"] == ["x64" if arch == "amd64" else arch]
    data = binary.read_bytes()
    elf_class, machine, _ = TARGETS[arch]
    assert data[:6] == b"\x7fELF" + bytes([elf_class, 1]), data[:24]
    assert struct.unpack_from("<H", data, 18)[0] == machine
    if elf_class == 1:
        offset, = struct.unpack_from("<I", data, 28)
        entry_size, entries = struct.unpack_from("<HH", data, 42)
    else:
        offset, = struct.unpack_from("<Q", data, 32)
        entry_size, entries = struct.unpack_from("<HH", data, 54)
    segment_types = [struct.unpack_from("<I", data, offset + i * entry_size)[0]
                     for i in range(entries)]
    assert 2 not in segment_types and 3 not in segment_types, "Expected a static executable"


def media(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=45).stdout


def verify_sessions(root, launch, cli, env):
    film = root / "Shared.rxfilmstudio"
    target = ["--film", film]
    cli("film", "create", *target)

    def start(*args):
        return subprocess.Popen([*launch, *args, *target], env=env,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)

    def read(stream):
        assert select.select([stream], [], [], 10)[0], "Timeout waiting for shared session"
        return json.loads(stream.readline())

    def call(stream, method, ident=1, **params):
        data = dict(jsonrpc="2.0", method=method, id=ident, params=params)
        writer = getattr(stream, "stdin", stream)
        writer.write((json.dumps(data) + "\n").encode())
        return read(getattr(stream, "stdout", stream))

    owner = start("serve", "--stdio")
    try:
        welcome = call(owner, "initialize")["result"]
        assert welcome["capabilities"]["attach"]
        session = welcome["sessionID"]
        lock = json.loads((film / ".core.lock").read_text())
        assert lock["pid"] == owner.pid and lock["sessionID"] == session
        path = Path(lock["socketPath"])
        assert path.parent.stat().st_mode & 0o777 == 0o700
        assert cli("film", "info", *target)["sessionID"] == session
        assert cli("film", "open", "--path", film)["sessionID"] == session
        assert cli("film", "info", *target, "--no-attach", status=3)["error"]["data"]["pid"] == owner.pid
        assert cli("serve", "--stdio", *target, status=3)["error"]["message"] == "film.locked"
        denied = cli("models", "list", *target, status=5, env=dict(env, FLOWCY_ACCESS_TOKEN="low"))
        assert denied["error"]["data"]["shortfall"] == 7
        assert len(call(owner, "models.list", 2)["result"]["models"]) == 2
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
            peer.settimeout(10)
            peer.connect(str(path))
            with peer.makefile("rwb", buffering=0) as channel:
                assert call(channel, "initialize", auth={"mode": "standalone"})["error"]["code"] == -32602
                attached = call(channel, "initialize", 2, auth={"mode": "env"},
                                flowcyBaseURL=env["FLOWCY_BASE_URL"])["result"]
                assert attached["clientID"] != welcome["clientID"] and attached["sessionID"] == session
                assert call(channel, "models.list", 3)["error"]["code"] == -32010
                assert call(channel, "film.open", 4, path=str(root))["error"]["code"] == -32602
                item = cli("footage", "create", *target, "--kind", "image", "--name", "Shared")
                event = read(owner.stdout)
                assert event == read(channel) and event["method"] == "document.changed"
                assert event["params"]["originClientID"] != welcome["clientID"]
                assert item["id"] in event["params"]["changedEntityIDs"]
                owner.stdin.close()
                assert call(channel, "film.info", 5)["result"]["sessionID"] == session
                assert call(channel, "session.disconnect", 6)["method"] == "session.closing"
                assert read(channel)["id"] == 6
        assert owner.wait(timeout=10) == 0 and not path.exists()
    finally:
        owner.kill()
        owner.wait(timeout=10)

    private = start("serve", "--stdio", "--no-attach")
    try:
        assert not call(private, "initialize")["result"]["capabilities"]["attach"]
        assert cli("film", "info", *target, status=3)["error"]["data"]["pid"] == private.pid
    finally:
        private.kill()
        private.wait(timeout=10)
    with start("serve", "--stdio") as signalled:
        assert "result" in call(signalled, "initialize")
        signalled.terminate()
        assert read(signalled.stdout)["method"] == "session.closing"
        assert signalled.wait(timeout=10) == 0
    with subprocess.Popen(["sleep", "20"]) as parent:
        with start("serve", "--stdio", "--parent-pid", str(parent.pid)) as watched:
            assert "result" in call(watched, "initialize")
            parent.kill()
            parent.wait(timeout=5)
            assert watched.wait(timeout=10) == 0
    # Race to acquire an abandoned lock. Each MCP client must see one owner.
    clients = [start("mcp") for _ in range(3)]
    try:
        sessions = set()
        for client in clients:
            assert "serverInfo" in call(client, "initialize")["result"]
            result = call(client, "tools/call", 2, name="film_info", arguments={})["result"]
            sessions.add(json.loads(result["content"][0]["text"])["sessionID"])
        assert len(sessions) == 1 and session not in sessions
        for client in clients:
            client.stdin.close()
        for client in clients:
            assert client.wait(timeout=10) == 0
    finally:
        for client in clients:
            client.kill()
            client.wait(timeout=10)


def verify_flowcy(cli, root, launch):
    class Catalog(BaseHTTPRequestHandler):
        requests = []

        def log_message(self, *_):
            pass

        def do_GET(self):
            self.requests.append(self.path)
            assert self.path == "/api/v1/models"
            assert self.headers["X-Client-Device-Id"] == "linux-parity"
            assert self.headers["X-Flowcy-Require-Subscription"] == "true"
            token = self.headers["Authorization"]
            if token == "Bearer link":
                self.send_response(302)
                self.send_header("Location", "/unexpected")
                self.end_headers()
                return
            if token == "Bearer expired":
                status, result = 401, {}
            elif token == "Bearer low":
                status, result = 402, {"available_points": 5, "required_points": 12}
            else:
                assert token == "Bearer fixture"
                status, result = 200, {"models": [
                    {"id": "one", "provider": "fixture", "capability": "video", "display_name": "Video",
                     "estimate": {"unit": "second", "points_per_unit": 2}, "is_default": True},
                    {"id": "two", "provider": "fixture", "capability": "image", "display_name": "Image"},
                ]}
            self.send_response(status)
            self.end_headers()
            self.wfile.write(json.dumps(result).encode())

    with ThreadingHTTPServer(("127.0.0.1", 0), Catalog) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            env = dict(os.environ, FLOWCY_BASE_URL=f"http://127.0.0.1:{server.server_port}",
                       FLOWCY_ACCESS_TOKEN="fixture", FILMSTUDIO_DEVICE_ID="linux-parity")
            assert cli("models", "list", "--capability", "video", env=env)["models"] == [{
                "id": "one", "provider": "fixture", "capability": "video", "displayName": "Video",
                "estimate": {"unit": "second", "pointsPerUnit": 2}, "isDefault": True,
            }]
            assert cli("models", "list", env=dict(env, FLOWCY_ACCESS_TOKEN=""), status=4)["error"]["message"] == "auth.required"
            assert cli("models", "list", env=dict(env, FLOWCY_ACCESS_TOKEN="expired"), status=4)["error"]["message"] == "auth.required"
            assert cli("models", "list", env=dict(env, FLOWCY_ACCESS_TOKEN="low"), status=5)["error"]["data"]["shortfall"] == 7
            cli("models", "list", env=dict(env, FLOWCY_ACCESS_TOKEN="link"), status=1)
            assert Catalog.requests == ["/api/v1/models"] * 4
            verify_sessions(root, launch, cli, env)
        finally:
            server.shutdown()
            thread.join()


def executable(path, script):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(script)
    path.chmod(0o755)


def verify_oauth(root, launch):
    """Exercise the shipped CLI across processes, without a browser or real credentials."""
    class Issuer(BaseHTTPRequestHandler):
        grants = []
        catalog = []
        reject = set()
        failure = None
        redirect = challenge = None

        def log_message(self, *_):
            pass

        def reply(self, status, result):
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(result).encode())

        def do_POST(self):
            assert self.path == "/api/oauth/token"
            form = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
            assert form["client_id"] == ["fixture-client"] and "client_secret" not in form
            if form["grant_type"] == ["authorization_code"]:
                assert form["code"] == ["fixture-code"] and form["redirect_uri"] == [self.redirect]
                digest = hashlib.sha256(form["code_verifier"][0].encode()).digest()
                assert base64.urlsafe_b64encode(digest).decode().rstrip("=") == self.challenge
                self.grants.append("login")
                self.reply(200, dict(access_token="access-1", refresh_token="refresh-1", expires_in=10))
                return
            assert form["grant_type"] == ["refresh_token"]
            self.grants.append(form["refresh_token"][0])
            if self.failure:
                self.reply(self.failure, dict(error="invalid_grant", error_description="sensitive-response"))
            elif self.grants[-1] == "refresh-1":
                self.reply(200, dict(access_token="access-2", refresh_token="refresh-2", expires_in=3600))
            else:
                assert self.grants[-1] == "refresh-2"
                self.reply(200, dict(access_token="access-3", expires_in=3600))

        def do_GET(self):
            assert self.path == "/api/v1/models"
            bearer = self.headers["Authorization"]
            self.catalog.append(bearer)
            self.reply(401 if bearer in self.reject else 200, {"models": []})

    with ThreadingHTTPServer(("127.0.0.1", 0), Issuer) as server:
        origin = f"http://127.0.0.1:{server.server_port}"
        config = root / "config"
        browser = root / "xdg-open"
        executable(browser, '#!/bin/sh\n[ -z "${FLOWCY_ACCESS_TOKEN+x}" ] || exit 1\nprintf "%s" "$1" > "$BROWSER_LOG"\n')
        browser_log = root / "opened"
        env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", BROWSER_LOG=str(browser_log),
                   XDG_CONFIG_HOME=str(config), HOME=str(root), FLOWCY_BASE_URL=origin,
                   AppAuthIssuer=origin, AppAuthClientID="fixture-client", AppAuthScopes="openid",
                   FLOWCY_ACCESS_TOKEN="")
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()

        def invoke(*args, status=0, overrides=None, stdin=None):
            run = subprocess.run([*launch, *args], input=stdin, text=True, capture_output=True,
                                 timeout=30, env={**env, **(overrides or {})})
            assert run.returncode == status, (args, run)
            for secret in ("access-", "refresh-", "sensitive-response", "fixture-code"):
                assert secret not in run.stdout + run.stderr
            return json.loads(run.stdout) if stdin is None else [json.loads(line) for line in run.stdout.splitlines()]

        def login(manual):
            browser_log.unlink(missing_ok=True)
            args = ["--no-browser"] if manual else []
            with subprocess.Popen([*launch, "auth", "login", *args], text=True, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, env=env) as process:
                try:
                    link = next(line.strip() for line in process.stderr if line.startswith(origin))
                    assert urlsplit(link).path == "/api/oauth/authorize"
                    query = parse_qs(urlsplit(link).query)
                    assert query["client_id"] == ["fixture-client"] and query["scope"] == ["openid"]
                    assert query["response_type"] == ["code"] and query["code_challenge_method"] == ["S256"]
                    Issuer.challenge = query["code_challenge"][0]
                    Issuer.redirect = callback = query["redirect_uri"][0]
                    assert callback == "http://127.0.0.1:53682/callback" and query["state"][0]
                    if not manual:
                        for _ in range(100):
                            if browser_log.exists() and browser_log.read_text() == link:
                                break
                            time.sleep(.02)
                        assert browser_log.read_text() == link
                    try:
                        urlopen(callback + "?state=wrong&code=bogus", timeout=5)
                        raise AssertionError("accepted wrong state")
                    except HTTPError as error:
                        assert error.code == 400
                    assert not Issuer.grants
                    result = {"error": "access_denied"} if manual else {"code": "fixture-code"}
                    try:
                        urlopen(callback + "?" + urlencode(dict(state=query["state"][0], **result)), timeout=5).close()
                        assert not manual
                    except HTTPError as error:
                        assert manual and error.code == 400
                    stdout, stderr = process.communicate(timeout=15)
                    assert not stderr
                    if manual:
                        assert not browser_log.exists() and process.returncode == 4
                        assert json.loads(stdout)["error"]["message"] == "auth.required"
                    else:
                        assert process.returncode == 0
                        assert json.loads(stdout) == {"ok": True, "mode": "standalone"}
                finally:
                    if process.poll() is None:
                        process.kill()

        try:
            models = ("models", "list", "--auth", "standalone")
            invoke("auth", "login", "--auth", "env", status=2)
            invoke(*models, overrides={"FLOWCY_ACCESS_TOKEN": "ignore-me"}, status=4)
            login(manual=True)
            login(manual=False)
            store = config / "filmstudio-core"
            credentials, = store.glob("credentials-*.json")
            assert store.stat().st_mode & 0o777 == 0o700
            assert credentials.stat().st_mode & 0o777 == 0o600
            assert Issuer.grants == ["login"]
            invoke("models", "list", status=4)
            for key in ("FLOWCY_BASE_URL", "AppAuthIssuer", "AppAuthClientID"):
                invoke(*models, overrides={key: origin + "/other"}, status=4)
            assert not Issuer.catalog
            # Both processes need a refresh. Only one can spend the rotating grant.
            with ThreadPoolExecutor(2) as pool:
                assert list(pool.map(lambda _: invoke(*models), range(2))) == [{"models": []}] * 2
            assert Issuer.grants == ["login", "refresh-1"]
            assert Issuer.catalog == ["Bearer access-2"] * 2
            Issuer.reject.add("Bearer access-2")
            invoke(*models)
            assert Issuer.catalog[-2:] == ["Bearer access-2", "Bearer access-3"]
            assert Issuer.grants[-1] == "refresh-2"
            # The issuer omitted refresh_token in its last successful response.
            saved = credentials.read_bytes()
            assert json.loads(saved)["refresh_token"] == "refresh-2"
            credentials.chmod(0o644)
            invoke(*models, status=1)
            credentials.chmod(0o600)
            private = store / "private"
            credentials.rename(private)
            credentials.symlink_to(private.name)
            invoke(*models, status=1)
            private.replace(credentials)
            store.chmod(0o755)
            invoke(*models, status=1)
            store.chmod(0o700)
            packets = [dict(id=1, method="initialize", params={"auth": {"mode": "standalone"}}),
                       dict(id=2, method="models.list")]
            stdin = "".join(json.dumps(dict(jsonrpc="2.0", **p)) + "\n" for p in packets)
            assert invoke("serve", "--stdio", stdin=stdin)[1]["result"] == {"models": []}
            assert invoke("serve", "--stdio", "--auth", "env", stdin=stdin)[0]["error"]["code"] == -32602
            packets[1] = dict(id=2, method="tools/call", params={"name": "models_list"})
            stdin = "".join(json.dumps(dict(jsonrpc="2.0", **p)) + "\n" for p in packets)
            result = invoke("mcp", "--film", root, "--auth", "standalone", stdin=stdin)
            assert not result[1]["result"]["isError"]
            Issuer.reject.add("Bearer access-3")
            before = len(Issuer.catalog)
            invoke(*models, status=4)
            assert len(Issuer.catalog) == before + 2
            saved = credentials.read_bytes()
            Issuer.failure = 503
            invoke(*models, status=1)
            assert credentials.read_bytes() == saved
            Issuer.failure = 400
            assert invoke(*models, status=4)["error"]["message"] == "auth.required"
            assert invoke("auth", "logout")["ok"] and not credentials.exists()
            invoke(*models, status=4)
            assert invoke("auth", "logout")["ok"]
        finally:
            server.shutdown()
            thread.join()


def verify_apple_host(root, launch):
    fake = root / "ssh"
    executable(fake, '#!/bin/sh\n[ "$1 $2 $3 $4 $5" = "-T -o BatchMode=yes -- apple-fixture" ] || exit 89\nexec /bin/sh -c "$6"\n')
    remote = root / "Apple's core"
    executable(remote, '#!/bin/sh\nprintf "%s\\n" "$@"\ncat\nexit 7\n')
    path = root / "unsafe"
    literal = f"a'b $(touch '{path}')"
    command = [*launch, "--apple-host", "apple-fixture", "sequence", "render", "--film", literal]
    result = subprocess.run(command, input="input from client\n", text=True, capture_output=True, timeout=20,
                            env=dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", FILMSTUDIO_APPLE_CLI=str(remote)))
    assert (result.returncode, result.stdout.splitlines()) == (7, ["sequence", "render", "--film", literal, "input from client"]), result
    assert not path.exists()


def verify_portable_cut(root, cli):
    # Start from local files only. Exercise the staged writer without a Mac,
    # Apple snapshot, renderer service, account, or project fixture.
    def uid():
        return str(uuid.uuid4()).upper()

    def stamp(file):
        stat = file.stat()
        return dict(bytes=stat.st_size, modified=stat.st_mtime - 978307200)

    def generate(name, color, duration=1):
        path = root / (name + ".mp4")
        media("ffmpeg", "-v", "error", "-f", "lavfi", "-i", f"color={color}:s=96x64:r=24:d={duration}",
              "-c:v", "libx264", "-threads", "1", path)
        return path

    film = root / "Standalone.rxfilmstudio"
    target = ("--film", film)
    cli("film", "create", *target)
    seq = uid()
    args = (*target, "--sequence-id", seq)
    records, files, clips = {}, [], []
    for index, color in enumerate(("red", "blue")):
        path = generate("Stage " + color, color)
        key = uid()
        relative = f"Media/Imported/{key}.mp4"
        records[key] = dict(kind="imported", fields=dict(name=color, relativePath=relative, kind="video"))
        files.append(dict(path=relative, source=path.as_uri(), staged=stamp(path)))
        clips.append(dict(id=uid(), source=dict(id="imported:" + key, kind="video", displayName=color),
                          start=index, duration=1, inPoint=0))
    timeline = dict(id=uid(), width=96, height=64, fps=24,
                    tracks=[dict(id=uid(), kind="video", name="V1", clips=clips)])
    records[seq] = dict(kind="sequence", fields=dict(name="Cut", timeline=timeline))
    stage = ("document", "apply-changes", *target, "--changes", json.dumps(dict(updated=records, deleted=[])),
             "--expected-revision", "0", "--mutation-id", uid(), "--files", json.dumps(files))
    assert cli(*stage) == cli(*stage) == {"revision": 1}
    for color in ("red", "blue"):
        (root / ("Stage " + color + ".mp4")).unlink()
    original = film / files[0]["path"]
    old = original.read_bytes()
    short = generate("Short", "green", 0.25)
    replacement = dict(path=files[0]["path"], source=short.as_uri(), previous=stamp(original), staged=stamp(short))
    update = ("document", "apply-changes", *target, "--expected-revision", "1", "--mutation-id", uid(),
              "--changes", '{"updated":{},"deleted":[]}', "--files")
    cli(*update, json.dumps([dict(replacement, path="../outside")]), status=2)
    cli(*update, json.dumps([dict(replacement, previous=None)]), status=1)
    cli(*update, json.dumps([dict(replacement, path="Media/extra.mp4", previous=None), replacement]), status=2)
    assert original.read_bytes() == old and not (film / "Media/extra.mp4").exists()
    assert cli("document", "snapshot", *target)["revision"] == 1
    assert not list(film.glob(".import-*"))
    rev = cli("sequence", "get", *args)["sequenceRevision"]

    def modifier(name, **parameters):
        return dict(id=uid(), definitionID="rx." + name, parameters=parameters, isEnabled=True)

    def edit(status=0):
        nonlocal rev
        result = cli("sequence", "apply-edit", *args, "--expected-sequence-revision", str(rev),
                     "--mutation-id", uid(), "--timeline", json.dumps(timeline), status=status)
        if not status:
            rev = result["sequenceRevision"]

    def render():
        movie = cli("sequence", "render", *args)
        raw = media("ffmpeg", "-v", "error", "-i", movie["path"], "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1")
        assert len(raw) == 96 * 64 * 3 * 48
        def pixel(frame, x=48, y=32):
            pos = ((frame * 64 + y) * 96 + x) * 3
            return tuple(raw[pos:pos+3])
        return pixel

    pair = dict(between=dict(outgoing=clips[0]["id"], incoming=clips[1]["id"]))
    join = dict(modifier("cross-dissolve", curve="Ease In Out"), duration=1, attachment=pair)
    timeline["transitions"] = [join]
    edit()
    pixel = render()
    assert pixel(2)[0] > 210 and pixel(45)[2] > 210
    assert 95 < pixel(24)[0] < 155 and 95 < pixel(24)[2] < 155, pixel(24)
    assert pixel(18)[0] > 195 and pixel(30)[2] > 195, (pixel(18), pixel(30))
    timeline["transitions"].append(dict(modifier("fade-color"), duration=.75,
                                         attachment=dict(start={"_0": clips[0]["id"]})))
    edit(status=2)
    assert cli("sequence", "get", *args)["sequenceRevision"] == rev
    timeline["transitions"] = [
        dict(modifier("cross-dissolve"), duration=.25, attachment=dict(start={"_0": clips[0]["id"]})),
        dict(modifier("directional-wipe", direction="Right"), duration=.5, attachment=pair),
        dict(modifier("fade-color", color="#00FF00"), duration=.5, attachment=dict(end={"_0": clips[1]["id"]}))]
    edit()
    pixel = render()
    assert max(pixel(0)) < 30 and pixel(10)[0] > 220
    assert pixel(24, 10)[2] > 220 and pixel(24, 86)[0] > 220
    assert pixel(47)[1] > 195 and pixel(47)[2] < 55, pixel(47)
    timeline["transitions"] = [dict(modifier("fade-color", color="#00FF00"), duration=.5, attachment=pair)]
    clips[0]["effects"] = [modifier("saturation", amount=0), modifier("gaussian-blur", radius=2)]
    clips[1]["effects"] = [modifier("brightness-contrast", brightness=.6, contrast=1)]
    edit()
    preview = cli("sequence", "preview-snapshot", *args)
    assert preview["timeline"]["transitions"] == timeline["transitions"]
    assert preview["timeline"]["tracks"][0]["clips"][0]["effects"] == clips[0]["effects"]
    pixel = render()
    assert max(pixel(2)) - min(pixel(2)) < 12 and min(pixel(2)) > 40, pixel(2)
    assert pixel(24)[1] > 220 and pixel(24)[0] < 40, pixel(24)
    assert min(pixel(44)) > 95, pixel(44)
    timeline["transitions"][0]["parameters"]["color"] = "bad,filter"
    edit(status=2)

    # Insert in the middle of a reversed clip. The old join must now
    # connect its new tail to the next picture, with distinct effect IDs.
    clips[0]["isReversed"] = True
    timeline["transitions"] = [dict(join, duration=5/24)]
    edit()
    insert = ("sequence", "add-clip", *args, "--source-id", clips[1]["source"]["id"],
              "--ripple", "--duration", "0.25", "--start")
    cli(*insert, "0.96", status=2)
    assert cli("sequence", "get", *args)["sequenceRevision"] == rev
    split = cli(*insert, "0.501")
    rev = split["sequenceRevision"]
    left, middle, right, last = split["timeline"]["tracks"][0]["clips"]
    assert [left["inPoint"], right["inPoint"], middle["start"], right["start"], last["start"]] == [.5, 0, .5, .75, 1.25]
    assert left["effects"][0]["id"] != right["effects"][0]["id"]
    assert split["timeline"]["transitions"][0]["attachment"]["between"]["outgoing"] == right["id"]

    # Moving the first clip also moves its linked audio. A ripple insert
    # that would displace only one member of the group must fail.
    group = uid()
    clips[0].update(start=.5, linkGroupID=group)
    clips[1]["start"] = 1.5
    sound = dict(id=uid(), start=.5, inPoint=0, duration=1, source=clips[0]["source"], linkGroupID=group.lower())
    timeline["tracks"].append(dict(id=uid(), kind="audio", name="A1", clips=[sound]))
    edit()
    cli(*insert, "0", status=2)
    moved = cli("sequence", "close-gap", *args, "--track-id", "V1", "--start", "0")
    picture, audio = moved["timeline"]["tracks"]
    assert [c["start"] for c in picture["clips"]] == [0, 1]
    assert audio["clips"][0]["start"] == 0

    # A source can end between frames. Appending the next clip must
    # neither leave a gap nor overlap the previous source.
    append = ("sequence", "add-clip", *args, "--source-id", clips[1]["source"]["id"], "--duration", "0.26")
    cli(*append)
    second = cli(*append)["timeline"]["tracks"][0]["clips"][-1]
    assert abs(second["start"] - 2.26) < 1e-6


def verify_retiming(root, cli):
    # Forward source starts red and silent, then changes to blue with a tone.
    media_path = root / "timing.mp4"
    media("ffmpeg", "-v", "error", "-f", "lavfi", "-i",
          "color=red:s=96x64:r=24:d=1[r];color=blue:s=96x64:r=24:d=1[b];[r][b]concat=n=2:v=1:a=0",
          "-f", "lavfi", "-i", "sine=frequency=440:duration=2,volume=enable='lt(t,1)':volume=0",
          "-c:v", "libx264", "-c:a", "aac", media_path)
    target = ("--film", root / "Timing.rxfilmstudio")
    cli("film", "create", *target)
    source = cli("footage", "import", *target, "--path", media_path)
    seq = cli("sequence", "create", *target, "--width", "96", "--height", "64", "--fps", "24")
    args = (*target, "--sequence-id", seq["sequenceID"])
    edit = cli("sequence", "add-clip", *args, "--duration", "2", "--source-id", source["sourceID"])
    clip = edit["timeline"]["tracks"][0]["clips"][0]
    apply = ("sequence", "apply-edit", *args, "--mutation-id", "timing",
             "--expected-sequence-revision", str(edit["sequenceRevision"]), "--timeline")
    clip.update(isReversed=True, playbackRate=2, duration=1.5)
    cli(*apply, json.dumps(edit["timeline"]), status=2)
    clip["duration"] = 1
    cli(*apply, json.dumps(edit["timeline"]))
    video = cli("sequence", "render", *args)["path"]
    for at, color in [("0.15", 2), ("0.75", 0)]:
        rgb = media("ffmpeg", "-v", "error", "-ss", at, "-i", video, "-vf", "scale=2:2",
                    "-frames:v", "1", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1")
        assert len(rgb) == 12 and rgb[color] > 200 and rgb[2 - color] < 45, rgb
        samples = media("ffmpeg", "-v", "error", "-ss", at, "-i", video, "-t", "0.1",
                        "-map", "0:a", "-ac", "1", "-f", "s16le", "pipe:1")
        peak = max(abs(x) for x, in struct.iter_unpack("<h", samples))
        assert (peak > 1000 if color == 2 else peak < 50), peak


def verify_apple_localizations(root, cli, arch):
    film = root / "Localized Apple.rxfilmstudio"
    film.mkdir()
    ids = [str(uuid.uuid4()).upper() for _ in range(6)]
    film_id, seq, caption, version, segment, project = ids
    (film / "Document.json").write_text(json.dumps(dict(id=film_id, formatVersion=2, mode="video")))
    (film / "Library.store").write_bytes(b"original")
    records = {
        caption: dict(kind="caption", fields=dict(activeVersionID=version, audioDurationMs=500,
                      versions=[dict(id=version, segmentCount=1)])),
        segment: dict(kind="segment", parentID=caption, fields=dict(versionID=version, startMs=0,
                      endMs=200, text="Hello", translations=[dict(languageCode="fr", text="Bonjour")])),
        project: dict(kind="remotion", fields=dict(translations=[dict(languageCode="fr")])),
    }
    tracks = []
    for kind, name, source, source_kind in [("caption", "C1", "caption:" + caption, "captions"),
                                            ("video", "V1", "remotion:" + project, "remotion")]:
        clip = dict(id=str(uuid.uuid4()), source=dict(id=source, kind=source_kind, displayName=kind),
                    start=0, duration=.5, inPoint=0, playbackRate=1, isReversed=kind == "caption")
        if kind == "caption":
            clip["text"] = {"bold": True}
            clip["captions"] = {"languages": ["", "fr"], "stripsPunctuation": True}
        tracks.append(dict(id=str(uuid.uuid4()), name=name, kind=kind, alias="Lane", isPinned=True, clips=[clip]))
    timeline = dict(id=seq, width=96, height=64, fps=24, tracks=tracks, transitions=[])
    data = base64.b64encode(json.dumps(dict(formatVersion=3, timeline=timeline)).encode()).decode()
    records[seq] = dict(kind="sequence", fields=dict(timelineData=data))
    for folder, title in [("", "Hello"), ("translations/fr", "Bonjour")]:
        src = film / "Remotion" / project / folder / "src"
        src.mkdir(parents=True)
        (src / "index.ts").write_text("import {registerRoot} from 'remotion'; import {Root} from './Root'; registerRoot(Root);")
        (src / "Root.tsx").write_text("import {Composition} from 'remotion'; import {Card} from './Composition';"
            "export const Root = () => <Composition id='Main' component={Card} durationInFrames={12} fps={24} width={96} height={64}/>;")
        (src / "Composition.tsx").write_text("import {AbsoluteFill} from 'remotion';"
            "export const Card = () => <AbsoluteFill style={{backgroundColor:'red'}}>" + title + "</AbsoluteFill>;")
    snapshot = root / "localized.json"
    args = ("film", "import-apple-sequence", "--source", film, "--snapshot", snapshot, "--sequence-id", seq)
    target = ("--film", root / "Localized.rxfilmstudio")
    snapshot.write_text(json.dumps(dict(filmID=film_id, records={k: v for k, v in records.items() if k != segment})))
    cli(*args, *target, status=2)
    assert not target[1].exists()
    snapshot.write_text(json.dumps(dict(filmID=film_id, records=records)))
    assert cli(*args, *target)["importedFootage"] == 2
    assert (film / "Library.store").read_bytes() == b"original"
    preview = cli("sequence", "preview-snapshot", *target, "--sequence-id", seq, "--language", "fr")
    lane = preview["timeline"]["tracks"][0]
    assert lane["alias"] == "Lane" and lane["isPinned"]
    assert lane["clips"][0]["captions"] == tracks[0]["clips"][0]["captions"]
    assert "Bonjour" in preview["sources"]["remotion:" + project]["files"]["src/Composition.tsx"]
    assert preview["sources"]["caption:" + caption]["cues"][0]["text"] == "Bonjour"
    cli("caption", "update-segment", *target, "--caption-id", caption, "--segment-id", segment, "--text", "Updated")
    if arch in ("amd64", "arm64"):
        result = cli("sequence", "render", *target, "--sequence-id", seq, "--language", "fr",
                     "--captions", '{"savesFiles":true,"fileLanguages":["","fr"]}')
        french, first = [Path(p).read_text() for p in result["captionFiles"]]
        assert "Updated" in first and "00:00:00,300 --> 00:00:00,500\nBonjour" in french


def verify_apple_copy(root, cli, imported_path, imported):
    film = root / "Apple original.rxfilmstudio"
    footprint = film / "Media" / "Imported" / "red.mp4"
    footprint.parent.mkdir(parents=True)
    shutil.copyfile(imported_path, footprint)
    source_id, sequence_id = imported["id"], str(uuid.uuid4()).upper()
    film_id = str(uuid.uuid4()).upper()
    (film / "Document.json").write_text(json.dumps(dict(id=film_id, formatVersion=2, mode="video",
        createdAt="2026-12-29T12:00:00Z", appVersion="1.0.0")))
    (film / "Library.store").write_bytes(b"Apple store fixture")
    clip = dict(id=str(uuid.uuid4()), source=dict(id="imported:" + source_id, kind="video",
                displayName="Red", capabilities={}), start=0, duration=1, inPoint=.25, opacity=.5, volume=0,
                transform=dict(fit="fit", offsetX=0, offsetY=0, scale=1), effects=[], playbackRate=1)
    timeline = dict(id=sequence_id, width=96, height=64, fps=24, backgroundHex="#00ff00", transitions=[],
                    tracks=[dict(id=str(uuid.uuid4()), name="V1", kind="video", clips=[clip], isPinned=True)])
    snapshot = root / "Apple snapshot.json"

    def write_snapshot():
        encoded = base64.b64encode(json.dumps(dict(formatVersion=3, timeline=timeline)).encode()).decode()
        snapshot.write_text(json.dumps(dict(filmID=film_id, records={
            sequence_id: dict(kind="sequence", fields=dict(name="Apple cut", timelineData=encoded)),
            source_id: dict(kind="imported", fields=dict(kind="video", name="Red", relativePath="Media/Imported/red.mp4")),
        })))

    args = ("film", "import-apple-sequence", "--source", film, "--snapshot", snapshot, "--sequence-id", sequence_id)
    target = root / "Portable copy.rxfilmstudio"
    write_snapshot()
    imported_film = cli(*args, "--film", target)
    assert imported_film["filmID"] != film_id and imported_film["importedFootage"] == 1
    assert (film / "Library.store").read_bytes() == b"Apple store fixture"
    assert not (target / "Library.store").exists()
    result = cli("sequence", "render", "--film", target, "--sequence-id", sequence_id)
    pixel = media("ffmpeg", "-v", "error", "-ss", "0.25", "-i", result["path"], "-vf", "scale=2:2",
                  "-frames:v", "1", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1")
    assert 105 < pixel[0] < 160 and 105 < pixel[1] < 160 and pixel[2] < 30, pixel
    audio = media("ffmpeg", "-v", "error", "-i", result["path"], "-map", "0:a", "-f", "s16le", "pipe:1")
    assert audio and not any(audio)
    cli(*args, "--film", target, status=1)
    library = target / "Portable.json"
    original = library.read_bytes()
    incompatible = json.loads(original)
    incompatible["sequences"][sequence_id]["timeline"]["tracks"][0]["clips"][0]["effects"] = [{"unrecognized": True}]
    library.write_text(json.dumps(incompatible))
    rejected = cli("sequence", "render", "--film", target, "--sequence-id", sequence_id, status=1)
    assert 'unknown field "unrecognized"' in rejected["error"]["message"]
    assert json.loads(library.read_bytes()) == incompatible
    library.write_bytes(original)
    clip["transform"] = dict(fit="stretch", offsetX=.25, offsetY=.25, scale=.5)
    clip["opacity"] = 1
    write_snapshot()
    shifted = root / "Shifted.rxfilmstudio"
    cli(*args, "--film", shifted)
    export = cli("sequence", "render", "--film", shifted, "--sequence-id", sequence_id)
    pixels = media("ffmpeg", "-v", "error", "-ss", "0.25", "-i", export["path"],
                   "-frames:v", "1", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1")
    for x, y, channel in [(72, 16, 0), (24, 16, 1), (72, 48, 1)]:
        offset = 3 * (y * 96 + x)
        assert pixels[offset + channel] > 200 and pixels[offset + 1 - channel] < 45
    clip["effects"] = [{"id": str(uuid.uuid4()), "definitionID": "installed-effect"}]
    write_snapshot()
    unsupported = root / "Must not be created.rxfilmstudio"
    error = cli(*args, "--film", unsupported, status=2)
    assert "Unsupported effect" in error["error"]["message"] and not unsupported.exists()


def verify_composition(root, cli, arch):
    project = root / "Motion project"
    (project / "src").mkdir(parents=True)
    (project / "src/index.tsx").write_text("""
import {AbsoluteFill, Composition, registerRoot} from 'remotion';
const Card = ({color}) => <AbsoluteFill style={{backgroundColor: color}} />;
registerRoot(() => <Composition id="Parity" component={Card} durationInFrames={6}
    fps={24} width={128} height={72} defaultProps={{color: '#0000ff'}} />);
""")
    output = root / "motion.mp4"
    args = ("composition", "render", "--project", project, "--entry", "src/index.tsx",
            "--composition-id", "Parity", "--output", output, "--props", '{"color":"#ff0000"}')
    if arch in ("amd64", "arm64"):
        assert cli(*args)["renderer"] == "motionswift"
        stream = json.loads(media("ffprobe", "-v", "error", "-count_frames", "-show_streams",
                                  "-of", "json", output))["streams"][0]
        assert (stream["codec_name"], stream["width"], stream["height"], stream["nb_read_frames"]) == (
            "h264", 128, 72, "6"), stream
        rgb = media("ffmpeg", "-v", "error", "-i", output, "-frames:v", "1", "-vf", "scale=1:1",
                    "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1")
        assert rgb[0] > 180 and max(rgb[1:]) < 40, rgb
        cli(*args, status=2)
    else:
        assert "amd64 and arm64" in cli(*args, status=2)["error"]["message"]
        assert not output.exists()



def verify_film_motion(root, cli, arch, video):
    film = root / "Motion.rxfilmstudio"
    target = ("--film", film)
    cli("film", "create", *target)
    imported = cli("recording", "import", *target, "--path", video)
    snapshot = cli("document", "snapshot", *target)
    row = snapshot["records"][imported["id"]]
    row["fields"]["name"] = "Renamed"
    args = ("document", "apply-changes", *target, "--expected-revision", str(snapshot["revision"]),
            "--changes", json.dumps(dict(updated={imported["id"]: row}, deleted=[])), "--mutation-id")
    change = (*args, str(uuid.uuid4()))
    accepted = cli(*change)
    assert cli(*change) == accepted
    assert cli(*args, str(uuid.uuid4()), status=1)["error"]["code"] == -32020
    assert cli("footage", "list", *target)["items"][0]["name"] == "Renamed"

    source = """
import {AbsoluteFill} from 'remotion';
import {color} from './color';
export const COMPOSITION_FPS = 24;
export const COMPOSITION_DURATION_IN_FRAMES = 12;
export const COMPOSITION_WIDTH = 128;
export const COMPOSITION_HEIGHT = 72;
export const MyComposition = () => <AbsoluteFill style={{backgroundColor:color}}/>;
"""
    item = cli("footage", "create", *target, "--name", "Card", "--kind", "remotion", "--source", source)
    project = (*target, "--footage-id", item["id"])
    file = dict(path="src/color.ts", source="export const color = '#ff0000';")
    cli("remotion", "write-files", *project, "--files", json.dumps([file]))
    edit = dict(path=file["path"], oldString="#ff0000", newString="#0000ff")
    cli("remotion", "edit-files", *project, "--edits", json.dumps([edit, edit]), status=2)
    assert cli("remotion", "read-files", *project, "--paths", '["src/color.ts"]')["files"] == [file]
    cli("remotion", "write-files", *project, "--files", '[{"path":"src/../../bad","source":"x"}]', status=2)
    cli("remotion", "edit-files", *project, "--edits", json.dumps([edit]))
    cli("remotion", "edit", *project, "--language", "fr", "--source", source.replace("color}}", "'#00ff00'}}"))
    cap = cli("footage", "create", *target, "--kind", "caption", "--name", "Captions",
              "--segments", '[{"startMs":0,"endMs":500,"text":"Hi"}]')
    seq = cli("sequence", "create", *target, "--width", "128", "--height", "72", "--fps", "24")
    timeline = (*target, "--sequence-id", seq["sequenceID"])
    for media_item in (cap, item):
        cli("sequence", "add-clip", *timeline, "--source-id", media_item["sourceID"], "--duration", "0.5")
    preview = ("sequence", "preview-snapshot", *timeline, "--language", "fr")
    first = cli(*preview)
    assert "#00ff00" in first["sources"][item["sourceID"]]["files"]["src/Composition.tsx"]
    delta = (*preview, "--known-source-versions", json.dumps(first["sourceVersions"]))
    assert cli(*delta)["sources"] == {}
    caption = (*target, "--caption-id", cap["id"])
    segment = cli("caption", "list-segments", *caption)["segments"][0]["segmentID"]
    cli("caption", "update-segment", *caption, "--segment-id", segment, "--text", "Salut", "--language", "fr")
    changed = cli(*delta)["sources"]
    assert list(changed) == [cap["sourceID"]]
    assert changed[cap["sourceID"]]["cues"][0]["translations"] == {"": "Hi", "fr": "Salut"}
    if arch not in ("amd64", "arm64"):
        cli("remotion", "screenshot", *project, status=2)
        return
    shot = cli("remotion", "screenshot", *project, "--frame", "1", "--output-dir", root)
    assert Path(shot["path"]).read_bytes().startswith(b"\x89PNG")
    assert Path(shot["path"]).name.startswith("frame-1-")
    cli("remotion", "screenshot", *project, "--output-dir", target[1] / "External", status=2)
    version = cli("remotion", "render", *project)
    assert not version["cached"] and Path(version["path"]).is_file()
    cached = cli("remotion", "render", *project)
    assert cached["cached"] and cached["renderID"] == version["renderID"]
    alpha = cli("remotion", "render", *project, "--preserve-alpha", "--width", "96", "--height", "64")
    stream = json.loads(media("ffprobe", "-v", "error", "-show_streams", "-of", "json", alpha["path"]))["streams"][0]
    assert stream["codec_name"] == "prores" and stream["width"] == 96
    movie = cli("sequence", "render", *timeline, "--language", "fr",
                "--options", '{"video":"h264","captions":"embedded"}',
                "--captions", '{"trackLanguages":["fr"],"savesFiles":true,"fileLanguages":["","fr"]}')
    assert [Path(path).read_text().splitlines()[2] for path in movie["captionFiles"]] == ["Salut", "Hi"]
    records = cli("document", "snapshot", *target)["records"]
    assert records[alpha["renderID"]]["parentID"] == item["id"] and movie["renderID"] in records
    saved = records[movie["renderID"]]["fields"]
    assert saved["languageCode"] == movie["language"] == "fr"
    assert [str(target[1] / p) for p in saved["captionFilePaths"]] == movie["captionFiles"]
    assert sum(row["kind"] == "remotionRender" for row in records.values()) == 2
    rgb = media("ffmpeg", "-v", "error", "-i", movie["path"], "-frames:v", "1", "-vf", "scale=1:1",
                "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1")
    assert rgb[1] > 180 and rgb[0] < 40 and rgb[2] < 40, rgb
    assert "Salut" in media("ffmpeg", "-v", "error", "-i", movie["path"], "-f", "srt", "-").decode()


def verify_jobs(root, cli, launch):
    # Reuse the Apple CLI's server responses. No credentials or network calls to a provider.
    import runpy
    fixture = runpy.run_path(str(Path(__file__).with_name("test-filmstudio-flowcy.py")))
    film = root / "Jobs.rxfilmstudio"
    target = ("--film", film)
    cli("film", "create", *target)
    with ThreadingHTTPServer(("127.0.0.1", 0), fixture["Flowcy"]) as server:
        server.endpoint = f"http://127.0.0.1:{server.server_port}"
        server.finished = server.paid = server.interrupt_music = server.interrupt_translation = True
        server.submissions, server.denied = [], []
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        env = dict(os.environ, FLOWCY_BASE_URL=server.endpoint, FLOWCY_ACCESS_TOKEN="fixture")
        try:
            packets = [("initialize", {"auth": {"mode": "host"}}), ("models.list", {}),
                       ("auth.setToken", {"accessToken": "fixture"}), ("models.list", {})]
            requests = "".join(json.dumps(dict(jsonrpc="2.0", method=m, params=p, id=i)) + "\n"
                               for i, (m, p) in enumerate(packets))
            rpc = subprocess.run([*launch, "serve", "--stdio"], input=requests, env=env, timeout=60,
                                 check=True, text=True, capture_output=True)
            replies = [json.loads(line) for line in rpc.stdout.splitlines()]
            assert replies[1]["error"]["code"] == -32010 and len(replies[3]["result"]["models"]) == 6
            for kind in ("video", "music", "image", "narration"):
                item = cli("footage", "create", *target, "--kind", kind, "--name", kind, "--prompt", "Fixture")
                media_item = (*target, "--footage-id", item["id"])
                args = ("generate", kind, *media_item, "--idempotency-key", kind)
                if kind == "video":
                    assert cli(*args, "--estimate", env=env)["credits"] == 16
                    cli(*args, "--max-credits", "15", env=env, status=5)
                    cli(*args, "--params", '{"max_credits":0}', env=env, status=2)
                    assert not server.submissions
                if kind == "music":
                    cli(*args, env=env, status=4)
                    assert cli("generate", "status", *media_item)["pendingJobID"] == kind
                    result = cli("generate", "resume", *media_item, env=env)
                else:
                    result = cli(*args, env=env)
                assert cli(*args, env=env)["takeID"] == result["takeID"]
            assert server.submissions == ["video", "music", "image", "narration"]
            audio = root / "clip.wav"
            audio.write_bytes(fixture["audio_sample"]())
            lines = [dict(startMs=i*100, endMs=i*100+80, text=f"Test {i}") for i in range(31)]
            cap = cli("footage", "create", *target, "--kind", "caption", "--name", "Speech",
                      "--path", audio, "--segments", json.dumps(lines))
            caption = (*target, "--footage-id", cap["id"])
            cli("caption", "transcribe", *caption, status=5, env=env)
            assert server.requested_upload
            translate = ("caption", "translate", *caption, "--language", "fr", "--idempotency-key", "bulk")
            cli(*translate, status=5, env=env)
            assert cli(*translate, env=env)["translated"] == 1
            assert cli(*translate, env=env)["translated"] == 0
            assert server.denied[-1] == server.submissions[-1]
        finally:
            server.shutdown()
            thread.join()


def verify(root, launch, arch, version):
    def cli(*args, status=0, env=None):
        run = subprocess.run([*launch, *args, "--json"], capture_output=True, timeout=90, env=env)
        assert run.returncode == status, (args, run.returncode, run.stdout, run.stderr)
        assert len(run.stdout.splitlines()) == 1, run.stdout
        return json.loads(run.stdout)

    installed = cli("--version")
    assert installed["coreVersion"] == version and installed["distribution"] == "standalone", installed
    assert installed["platform"] == "linux" and installed["architecture"] == TARGETS[arch][2], installed
    update_env = dict(os.environ, XDG_CONFIG_HOME=str(root / "update-settings"))
    for value in ("on", "off"):
        prefs = cli("update", "--auto", value, env=update_env)
        assert prefs["automatic"] == (value == "on") and prefs["coreVersion"] == version
    cli("update", "--auto", "invalid", status=2, env=update_env)
    cli("update", "--check", "--auto", "on", status=2, env=update_env)
    schema = cli("schema")
    assert schema["protocolVersion"] == installed["protocolVersion"]
    assert len(schema["methods"]) == 45
    assert {"auth.login", "auth.logout", "sequence.addClip", "sequence.render"} <= {m["name"] for m in schema["methods"]}

    video = root / "source red.mp4"
    image = root / "source blue.png"
    media("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=red:s=96x64:r=24:d=2",
          "-f", "lavfi", "-i", "sine=frequency=440:duration=2", "-c:v", "libx264", "-c:a", "aac", str(video))
    media("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:s=96x64",
          "-frames:v", "1", "-threads", "1", str(image))
    film = root / "A real cut.rxfilmstudio"
    target = ("--film", film)
    created = cli("film", "create", *target)
    assert cli("film", "open", "--path", film) == created
    assert cli("film", "info", *target) == created
    cli("film", "create", *target, status=1)
    assert not (film / "Library.store").exists()
    assert cli("workspace", "load", *target) == {}
    cli("workspace", "save", *target, "--layout", '{"visible":true}')
    assert cli("workspace", "load", *target) == {"visible": True}

    imported = cli("footage", "import", *target, "--path", video)
    still = cli("footage", "import", *target, "--path", image)
    video.unlink()
    image.unlink()
    cli("footage", "update", *target, "--id", imported["id"], "--name", "Opening shot")
    caption = cli("footage", "create", *target, "--name", "Captions", "--kind", "caption",
                  "--segments", '[{"startMs":100,"endMs":800,"text":"Draft"}]')
    caption_target = (*target, "--caption-id", caption["id"])
    segment = cli("caption", "list-segments", *caption_target)["segments"][0]
    cli("caption", "update-segment", *caption_target, "--segment-id", segment["segmentID"], "--text", "Opening")
    subtitle = root / "captions.srt"
    cli("caption", "export", *caption_target, "--path", subtitle)
    assert "00:00:00,100 --> 00:00:00,800\nOpening" in subtitle.read_text()
    cli("caption", "update-segment", *caption_target, "--segment-id", segment["segmentID"],
        "--text", "Salut <A> & B", "--language", "fr")
    cli("caption", "export", *caption_target, "--path", subtitle, "--language", "fr", status=1)
    assert "Opening" in subtitle.read_text()
    cli("caption", "export", *caption_target, "--path", root / "unknown.csv", status=2)
    for extension in ("txt", "json", "vtt"):
        cli("caption", "export", *caption_target, "--path", subtitle.with_suffix("." + extension), "--language", "fr")
    assert subtitle.with_suffix(".txt").read_text() == "Salut <A> & B\n"
    transcript = json.loads(subtitle.with_suffix(".json").read_text())
    assert transcript["translationLanguages"] == ["fr"] and transcript["segments"][0]["text"] == "Opening"
    vtt = subtitle.with_suffix(".vtt").read_text()
    assert vtt == "WEBVTT\n\n1\n00:00:00.100 --> 00:00:00.800\nSalut &lt;A&gt; &amp; B\n\n"

    sequence = cli("sequence", "create", *target, "--width", "96", "--height", "64", "--fps", "24")
    cli("sequence", "create", *target, "--width", "4294967297", status=2)
    native_params = (*target, "--sequence-id", sequence["sequenceID"])
    clip = cli("sequence", "add-clip", *native_params, "--source-id", imported["sourceID"],
               "--start", "0.5", "--in-point", "0.25", "--duration", "1")
    gaps = cli("sequence", "find-gaps", *native_params)["gaps"]
    assert any(g["trackID"] == clip["trackID"] and g["start"] == 0 and g["end"] == .5 for g in gaps), gaps
    cli("sequence", "close-gap", *native_params, "--track-id", clip["trackID"], "--start", "0")
    cli("sequence", "add-clip", *native_params, "--source-id", still["sourceID"], "--duration", "1")
    cli("sequence", "add-clip", *native_params, "--source-id", caption["sourceID"])
    cli("footage", "delete", *target, "--id", imported["id"], status=2)

    state = cli("sequence", "get", *native_params)
    state["timeline"]["width"] = 112
    caption_lane = next(t for t in state["timeline"]["tracks"] if t["kind"] == "caption")
    caption_lane["clips"][0]["text"] = dict(fontSize=.25, colorHex="#00ff00", verticalPosition=.5)
    apply = (*native_params, "--mutation-id", "fixture-edit", "--expected-sequence-revision",
             str(state["sequenceRevision"]), "--timeline", json.dumps(state["timeline"]))
    accepted = cli("sequence", "apply-edit", *apply)
    assert cli("sequence", "apply-edit", *apply) == accepted
    assert cli("sequence", "close-gap", *native_params, "--expected-sequence-revision", "0", status=1)["error"]["message"] == "sequence.conflict"
    assert cli("sequence", "get", *native_params) == accepted
    preview = cli("sequence", "preview-snapshot", *native_params)
    assert preview["timeline"] == accepted["timeline"]
    imported_path = Path(preview["sources"][imported["sourceID"]]["path"])
    assert imported_path.is_file()
    verify_apple_copy(root, cli, imported_path, imported)
    verify_apple_localizations(root, cli, arch)
    verify_retiming(root, cli)
    verify_portable_cut(root, cli)
    verify_composition(root, cli, arch)
    verify_film_motion(root, cli, arch, imported_path)
    verify_jobs(root, cli, launch)
    verify_apple_host(root, launch)
    verify_flowcy(cli, root, launch)
    verify_oauth(root, launch)
    with (film / ".portable.lock").open("r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert cli("sequence", "get", *native_params, status=3)["error"]["message"] == "film.locked"

    output = cli("sequence", "render", *native_params, "--container", "mp4",
                 "--options", '{"video":"h264","audio":"aac","captions":"embedded"}')
    video = Path(output["path"])
    assert output["version"] == 1 and video.is_file() and video.name == "v001.mp4", output
    saved = cli("document", "snapshot", *target)["records"][output["renderID"]]["fields"]
    assert saved["sequenceID"] == sequence["sequenceID"] and saved["versionNumber"] == 1
    assert film / saved["filePath"] == video and saved["captionFilePaths"] == []
    assert (saved["width"], saved["height"], saved["fps"]) == (112, 64, 24)
    assert saved["durationSeconds"] == 2 and saved["preset"] == "h264" and saved["createdAt"] > 0
    assert (film / saved["thumbnailFilePath"]).read_bytes().startswith(b"\xff\xd8")
    stored = (film / "Portable.json").read_bytes()
    streams = json.loads(media("ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", str(video)))
    assert {s["codec_type"] for s in streams["streams"]} == {"video", "audio", "subtitle"}
    assert streams["streams"][0]["width"] == 112 and streams["streams"][0]["height"] == 64
    assert abs(float(streams["format"]["duration"]) - 2) < .06
    for at, dominant in [("0.25", 0), ("1.50", 2)]:
        frame = media("ffmpeg", "-v", "error", "-ss", at, "-i", str(video), "-vf", "scale=2:2",
                      "-frames:v", "1", "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1")
        # FFmpeg's RGB conversion can shift brightness depending on the build.
        # Check every pixel for the expected saturated red or blue.
        assert len(frame) == 12 and all(
            channel >= 180 if i % 3 == dominant else channel < 40
            for i, channel in enumerate(frame)
        ), (at, frame)
    displaced = imported_path.rename(root / "displaced.mp4")
    failed_dir = root / "failed-export"
    try:
        cli("sequence", "render", *native_params, "--output-dir", failed_dir, status=1)
        assert list(failed_dir.iterdir()) == []
    finally:
        displaced.rename(imported_path)
    alias = root / "linked-film"
    alias.symlink_to(film, target_is_directory=True)
    for destination in (film / "Drafts", alias / "Drafts", root / "Other.RXFILMSTUDIO"):
        cli("sequence", "render", *native_params, "--output-dir", destination, status=2)
        assert not destination.exists()
    existing = root / "Sequence.mov"
    existing.write_bytes(b"keep")
    quiet = cli("sequence", "render", *native_params, "--container", "mov", "--output-dir", root,
                "--include-audio", "false", "--include-captions", "false")
    assert "version" not in quiet and "renderID" not in quiet
    assert Path(quiet["path"]) == root / "Sequence 2.mov" and existing.read_bytes() == b"keep"
    assert json.loads(media("ffprobe", "-v", "error", "-show_entries", "stream=codec_type", "-of", "json",
                            quiet["path"]))["streams"] == [{"codec_type": "video"}]

    burned = cli("sequence", "render", *native_params, "--output-dir", root / "caption's [output]",
                 "--captions", '{"burnInLanguage":"fr","burnInBilingual":true}')
    assert not media("ffprobe", "-v", "error", "-select_streams", "s", "-show_streams", burned["path"])
    for at, visible in [("0.4", True), ("0.92", False)]:
        frame = media("ffmpeg", "-v", "error", "-ss", at, "-i", burned["path"], "-frames:v", "1",
                      "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1")
        assert len(frame) == 112 * 64 * 3
        assert (max(frame[1::3]) > 135) == visible, (at, max(frame[1::3]))
    conflict = root / "Conflicting subtitle"
    conflict.mkdir()
    protected = conflict / "Sequence.fr.srt"
    protected.write_bytes(b"existing subtitles")
    cli("sequence", "render", *native_params, "--output-dir", conflict, "--options",
        '{"video":"h264","captions":"sidecar"}', "--captions", '{"trackLanguages":["","fr"]}', status=1)
    assert list(conflict.iterdir()) == [protected] and protected.read_bytes() == b"existing subtitles"
    assert (film / "Portable.json").read_bytes() == stored
    sidecar = cli("sequence", "render", *native_params, "--options", '{"video":"h264","captions":"sidecar"}',
                  "--captions", '{"trackLanguages":["fr","fr","ja"],"sidecarFormat":"vtt"}')
    assert sidecar["version"] == 2 and Path(sidecar["path"]).name == "v002.mp4"
    assert len(sidecar["captionFiles"]) == 1
    file = Path(sidecar["captionFiles"][0])
    assert file.name.endswith(".fr.vtt") and file.read_text() == vtt
    assert not media("ffprobe", "-v", "error", "-select_streams", "s", "-show_streams", sidecar["path"])

    soundtrack = cli("sequence", "render", *native_params, "--options", '{"audio":"aac"}')
    assert Path(soundtrack["path"]).suffix == ".m4a" and not soundtrack["captionFiles"]
    probe = json.loads(media("ffprobe", "-v", "error", "-show_streams", "-of", "json", soundtrack["path"]))
    assert [track["codec_name"] for track in probe["streams"]] == ["aac"]
    assert abs(float(probe["streams"][0]["duration"]) - 2) < .06
    sound_info = cli("document", "snapshot", *target)["records"][soundtrack["renderID"]]["fields"]
    assert sound_info["preset"] == "audio" and "thumbnailFilePath" not in sound_info
    assert (sound_info["width"], sound_info["height"], sound_info["fps"]) == (0, 0, 0)
    scaled = cli("sequence", "render", *native_params, "--options",
                 '{"video":"h264","resolution":"p480","captions":"none"}')
    probe = json.loads(media("ffprobe", "-v", "error", "-show_streams", "-of", "json", scaled["path"]))
    assert len(probe["streams"]) == 1
    assert (probe["streams"][0]["width"], probe["streams"][0]["height"]) == (854, 488)
    cli("sequence", "render", *native_params, "--options", '{"video":"h264","resolution":"invalid"}', status=2)
    cli("sequence", "render", *native_params, "--options", '{}', status=2)

    def exchange(mode, packets):
        requests = "\n".join(json.dumps(dict(jsonrpc="2.0", **request)) for request in packets) + "\n"
        result = subprocess.run([*launch, *mode, *target], input=requests, text=True, capture_output=True, timeout=30)
        assert result.returncode == 0, result
        return [json.loads(line) for line in result.stdout.splitlines()]

    rpc = exchange(["serve", "--stdio"], [dict(id=0, method="initialize"),
                   dict(id=2**53+1, method="document.snapshot"), dict(id=3, method="session.disconnect")])
    assert rpc[1]["id"] == 2**53+1 and imported["id"] in rpc[1]["result"]["records"]
    mcp = exchange(["mcp"], [dict(id=1, method="initialize"), dict(method="notifications/initialized"),
                   dict(id=2, method="tools/list"), dict(id=3, method="tools/call", params={"name": "footage_list"})])
    assert mcp[0]["result"]["protocolVersion"] == "2025-03-26"
    assert len(mcp[1]["result"]["tools"]) == 36
    assert not any(t["name"].startswith("auth_") for t in mcp[1]["result"]["tools"])
    assert any(t["name"] == "sequence_render" for t in mcp[1]["result"]["tools"])
    assert len(json.loads(mcp[2]["result"]["content"][0]["text"])["items"]) == 4

    assert rpc[0]["result"]["schemaHash"] == schema["schemaHash"]
    tracked = exchange(["mcp"], [dict(id=0, method="initialize"), dict(id=1, method="tools/call",
                       params=dict(name="sequence_render", arguments=dict(sequenceID=sequence["sequenceID"]),
                                   _meta=dict(progressToken="export")))])
    assert [e["params"]["progress"] for e in tracked if e.get("method") == "notifications/progress"] == [0, 1]
    assert not tracked[-1]["result"]["isError"]
    copied = root / "Copied.rxfilmstudio"
    shutil.copytree(film, copied, ignore=shutil.ignore_patterns(".portable.lock"))
    assert cli("sequence", "get", "--film", copied, "--sequence-id", sequence["sequenceID"])["timeline"] == accepted["timeline"]
    apple = root / "Apple.rxfilmstudio"
    apple.mkdir()
    (apple / "Document.json").write_text(json.dumps({"id": created["filmID"], "formatVersion": 2,
                                                    "createdAt": "2026-12-29T12:00:00Z", "appVersion": "1.0.0"}))
    (apple / "Library.store").write_bytes(b"existing fixture bytes")
    assert cli("film", "info", "--film", apple)["storage"] == "swiftdata"
    cli("sequence", "create", "--film", apple, status=2)
    assert sorted(p.name for p in apple.iterdir()) == ["Document.json", "Library.store"]
    assert (apple / "Library.store").read_bytes() == b"existing fixture bytes"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--arch", choices=TARGETS, required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--emulator", default="")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix=f"filmstudio-{args.arch}-") as directory:
        root = Path(directory)
        binary = root / "filmstudio-core"
        extract_archive(args.archive, binary, args.arch)
        launch = [args.emulator, binary] if args.emulator else [binary]
        verify(root, launch, args.arch, args.version)
        if not args.emulator:
            subprocess.run([sys.executable, Path(__file__).with_name("test-filmstudio-desktop-mcp.py"), binary],
                           check=True, timeout=90)
    print(f"{args.arch} archive, OAuth, Flowcy, editing, captions, rendering, locking, RPC and MCP passed")


if __name__ == "__main__":
    main()
