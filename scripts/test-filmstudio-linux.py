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
import shutil
import struct
import subprocess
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
        assert len(members) == 1 and members[0].name == binary.name, members
        member = members[0]
        assert member.isfile() and member.mode & 0o111
        with bundle.extractfile(member) as source, binary.open("wb") as destination:
            shutil.copyfileobj(source, destination)
        binary.chmod(member.mode & 0o777)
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


def verify_flowcy(cli):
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
    assert 'unknown field "effects"' in rejected["error"]["message"]
    assert json.loads(library.read_bytes()) == incompatible
    library.write_bytes(original)
    clip["effects"] = [{"definitionID": "installed-effect"}]
    write_snapshot()
    unsupported = root / "Must not be created.rxfilmstudio"
    error = cli(*args, "--film", unsupported, status=2)
    assert "unsupported effects" in error["error"]["message"] and not unsupported.exists()


def verify_composition(root, cli, arch, video):
    project = root / "Motion project"
    launcher = project / "node_modules" / ".bin" / "motionswift"
    output = root / "motion.mp4"
    executable(launcher, '#!/bin/sh\nset -eu\n[ "$1 $2 $3" = "render src/index.ts Parity" ]\n'
               'test "$#" = 5\ngrep -q "hello" "${5#--props=}"\ncp "$FIXTURE_MEDIA" "$4"\n')
    args = ("composition", "render", "--project", project, "--entry", "src/index.ts",
            "--composition-id", "Parity", "--output", output, "--props", '{"title":"hello"}')
    if arch in ("amd64", "arm64"):
        env = dict(os.environ, FIXTURE_MEDIA=str(video))
        assert cli(*args, env=env)["renderer"] == "motionswift"
        assert output.read_bytes() == video.read_bytes()
        cli(*args, env=env, status=2)
    else:
        assert "amd64 and arm64" in cli(*args, status=2)["error"]["message"]
        assert not output.exists()


def verify(root, launch, arch, version):
    def cli(*args, status=0, env=None):
        run = subprocess.run([*launch, *args, "--json"], capture_output=True, timeout=90, env=env)
        assert run.returncode == status, (args, run.returncode, run.stdout, run.stderr)
        assert len(run.stdout.splitlines()) == 1, run.stdout
        return json.loads(run.stdout)

    installed = cli("--version")
    assert installed["coreVersion"] == version and installed["distribution"] == "standalone", installed
    assert installed["platform"] == "linux" and installed["architecture"] == TARGETS[arch][2], installed
    schema = cli("schema")
    assert schema["protocolVersion"] == installed["protocolVersion"]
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
    verify_composition(root, cli, arch, imported_path)
    verify_apple_host(root, launch)
    verify_flowcy(cli)
    verify_oauth(root, launch)
    with (film / ".portable.lock").open("r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert cli("sequence", "get", *native_params, status=3)["error"]["message"] == "film.locked"

    output = cli("sequence", "render", *native_params, "--container", "mp4")
    video = Path(output["path"])
    assert output["version"] == 1 and video.is_file(), output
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
    quiet = cli("sequence", "render", *native_params, "--container", "mov", "--output-dir", root,
                "--include-audio", "false", "--include-captions", "false")
    assert quiet["version"] == 2
    assert json.loads(media("ffprobe", "-v", "error", "-show_entries", "stream=codec_type", "-of", "json",
                            quiet["path"]))["streams"] == [{"codec_type": "video"}]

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
    assert not any(t["name"].startswith("auth_") for t in mcp[1]["result"]["tools"])
    assert any(t["name"] == "sequence_render" for t in mcp[1]["result"]["tools"])
    assert len(json.loads(mcp[2]["result"]["content"][0]["text"])["items"]) == 4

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
    print(f"{args.arch} archive, OAuth, CLI editing, MP4/MOV rendering, locking, RPC and MCP passed")


if __name__ == "__main__":
    main()
