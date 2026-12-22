#!/usr/bin/env python3
"""Exercise the real CLI with a private loopback Flowcy fixture. Never submit to a live provider."""
import argparse
import base64
import io
import json
import os
from pathlib import Path
import select
import shutil
import socket
import subprocess
import tempfile
import threading
import uuid
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def audio_sample():
    data = io.BytesIO()
    with wave.open(data, "wb") as stream:
        stream.setparams((1, 2, 16000, 16000, "NONE", ""))
        stream.writeframes(bytes(32000))
    return data.getvalue()


class Flowcy(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def respond(self, value, status=200):
        data = value if isinstance(value, bytes) else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorize(self):
        token = self.headers.get("Authorization")
        if token == "Bearer expired":
            self.respond({"error": "expired"}, 401)
        elif token == "Bearer no-plan":
            self.respond({"code": "flowcy_subscription_required"}, 402)
        elif token == "Bearer low":
            self.respond({"available_points": 5, "required_points": 12}, 402)
        elif token == "Bearer fixture" and self.headers.get("X-Client-Device-Id"):
            return True
        else:
            self.respond({"error": "invalid test identity"}, 403)
        return False

    def do_GET(self):
        if self.path == "/video":
            return self.respond((Path(__file__).resolve().parents[1] /
                "Packages/RxVideoEditor/Sources/VideoEditorCore/Resources/blank.mov").read_bytes())
        if self.path == "/music":
            return self.respond(audio_sample())
        if not self.authorize():
            return
        if self.path == "/api/v1/transcriptions/models":
            return self.respond({"models": [dict(modelId="fixture", maxBytes=10000000,
                                                 provider="openai", prompt=True, diarization=False)]})
        if self.path == "/api/v1/models":
            return self.respond({"models": [
                dict(id=kind + "-fixture", provider="gemini", capability=kind, display_name=kind,
                     estimate=dict(unit=unit, points_per_unit=2), is_default=True)
                for kind, unit in [("image", "image"), ("video", "second"), ("music", "track"),
                                   ("speech", "request"), ("chat", "request")]] + [
                dict(id="azure-fixture", provider="azure", capability="speech", display_name="Azure",
                     estimate=dict(unit="request", points_per_unit=2), is_default=True)]})
        if self.path.startswith("/api/v1/jobs/"):
            kind = self.path.split("/")[-1]
            if kind == "video" and not self.server.finished:
                return self.respond(dict(id=kind, status="processing", progress_percent=50))
            if kind == "failed-music":
                return self.respond(dict(id=kind, status="failed", progress_percent=0,
                                         error=dict(code="failed", message="Provider failed")))
            if kind == "music" and self.server.interrupt_music:
                self.server.interrupt_music = False
                return self.respond({"error": "expired"}, 401)
            mime = "audio/wav" if kind == "music" else "video/quicktime"
            return self.respond(dict(id=kind, status="succeeded", progress_percent=100,
                                     result_url=self.server.endpoint + "/" + kind, result_meta={"mime_type": mime}))
        self.respond({}, 404)

    def do_POST(self):
        if not self.authorize():
            return
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/api/v1/transcriptions/uploads":
            assert body["sizeBytes"] > 0
            self.server.requested_upload = True
            return self.respond({"code": "flowcy_subscription_required"}, 402)
        key = self.headers.get("Idempotency-Key")
        if not key:
            return self.respond({"error": "Missing Idempotency-Key"}, 400)
        kind = self.path.split("/")[-1]
        if kind == "videos" and not self.server.paid:
            self.server.denied.append(key)
            return self.respond({"code": "flowcy_subscription_required"}, 402)
        if key == "azure:1" and key not in self.server.denied:
            self.server.denied.append(key)
            return self.respond({"available_points": 0, "required_points": 2}, 402)
        if kind == "completions":
            lines = json.loads(body["messages"][1]["content"])
            if lines[0] == "Test 30" and self.server.interrupt_translation:
                self.server.interrupt_translation = False
                self.server.denied.append(key)
                return self.respond({"available_points": 0, "required_points": 2}, 402)
        self.server.submissions.append(key)
        if kind in ("videos", "music"):
            job = "video" if kind == "videos" else "music"
            if key == "failed-music":
                job = key
            return self.respond(dict(job_id=job, status="processing", poll_url="/api/v1/jobs/" + job))
        if kind == "images" and body["model"] == "image-fixture":
            return self.respond(dict(images=[dict(mime_type="image/png", b64_json=(
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8"
                "/x8AAwMCAO+jRZkAAAAASUVORK5CYII="))]))
        if kind == "speech":
            return self.respond(dict(audio_base64=base64.b64encode(audio_sample()).decode(), mime_type="audio/wav"))
        if kind == "completions":
            return self.respond(dict(choices=[dict(message=dict(content=json.dumps(["Bonjour"] * len(lines))))]))
        self.respond({}, 404)


def run(binary, root, server):
    env = dict(os.environ, FLOWCY_BASE_URL=server.endpoint, FLOWCY_ACCESS_TOKEN="fixture")
    film = root / "Tests.rxfilmstudio"

    def cli(*args, status=0, token="fixture"):
        process = subprocess.run([binary, *args, "--json"], timeout=90, capture_output=True,
                                 env=dict(env, FLOWCY_ACCESS_TOKEN=token))
        assert process.returncode == status, (args, process.returncode, process.stdout, process.stderr)
        return json.loads(process.stdout)

    def send(method, params, ident):
        msg = json.dumps(dict(jsonrpc="2.0", method=method, id=ident, params=params))
        daemon.stdin.write((msg + "\n").encode())

    def read():
        assert select.select([daemon.stdout], [], [], 60)[0], "No Flowcy daemon response after 60s"
        return json.loads(daemon.stdout.readline())

    def call(method, ident, **params):
        send(method, params, ident)
        while True:
            packet = read()
            if packet.get("id") == ident:
                return packet

    def save_record(snapshot, record_id):
        changes = {"updated": {record_id: snapshot["records"][record_id]}, "deleted": []}
        cli("document", "apply-changes", "--film", film, "--expected-revision", str(snapshot["revision"]),
            "--mutation-id", str(uuid.uuid4()), "--changes", json.dumps(changes))

    assert cli("models", "list", token="expired", status=4)["error"]["code"] == -32010
    assert cli("models", "list", token="no-plan", status=5)["error"]["code"] == -32011
    assert cli("models", "list", token="low", status=5)["error"]["data"]["shortfall"] == 7
    assert len(cli("models", "list")["models"]) == 6
    cli("film", "create", "--film", film)
    ids = {kind: cli("footage", "create", "--film", film, "--kind", kind, "--name", kind,
                     "--params", json.dumps({"prompt": "Test prompt"}))["id"]
           for kind in ("video", "image", "narration", "music")}
    video = ["generate", "video", "--film", film, "--footage-id", ids["video"]]
    assert cli(*video, "--estimate")["credits"] == 16
    # A misspelled budget/estimate in raw JSON must never turn into a submission.
    for bad in ({"max_credits": 0}, {"estmate": True}):
        cli(*video, "--params", json.dumps(bad), "--idempotency-key", "bad", status=2)
    cli(*video, "--restart-local", "true", "--idempotency-key", "local", status=2)
    cli(*video, "--idempotency-key", "video-key", "--max-credits", "15", status=5)
    assert not server.submissions and not server.denied
    assert cli(*video, "--idempotency-key", "video-key", status=5)["error"]["message"] == "billing.required"
    assert server.denied == ["video-key"]
    server.paid = True

    with subprocess.Popen([binary, "serve", "--stdio", "--film", film, "--max-credits", "16"],
                          env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, bufsize=0) as daemon:
        try:
            send("initialize", {"max_credits": 0}, 0)
            assert read()["error"]["code"] == -32602
            send("initialize", {"auth": {"accessToken": "expired"}}, 0)
            assert read()["error"]["code"] == -32602
            send("initialize", {"auth": {"mode": "host"}, "flowcyBaseURL": server.endpoint,
                                "maxCredits": 100, "models": {"image": "image-fixture"}}, 1)
            assert "result" in read()
            # An attached script uses its own token. A lower-level socket
            # caller cannot borrow the original launcher's environment token.
            assert cli("models", "list", "--film", film, token="low", status=5)["error"]["data"]["shortfall"] == 7
            endpoint = json.loads((film / ".core.lock").read_text())["socketPath"]
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as attached:
                attached.settimeout(5)
                attached.connect(endpoint)
                with attached.makefile("rwb", buffering=0) as stream:
                    def request(method, ident, **params):
                        msg = json.dumps(dict(jsonrpc="2.0", method=method, id=ident, params=params))
                        stream.write((msg + "\n").encode())
                        return json.loads(stream.readline())
                    assert "result" in request("initialize", 1, auth={"mode": "env"}, flowcyBaseURL=server.endpoint)
                    assert request("models.list", 2)["error"]["code"] == -32010
            send("models.list", {}, 2)
            assert read()["error"]["code"] == -32010
            send("auth.setToken", {"accessToken": "fixture"}, 3)
            assert "result" in read()
            send("generate.video", {"footageID": ids["video"], "idempotencyKey": "video-key"}, 4)
            fractions = []
            while not fractions or fractions[-1] < .45:
                value = read()
                assert "error" not in value, value
                if value.get("method") == "job.progress":
                    fractions.append(value["params"]["fraction"])
            assert fractions == sorted(set(fractions)) and fractions[0] == 0
            # The in-flight video reserved the full session budget. A second
            # request cannot bypass it by asking for a higher per-call limit.
            send("generate.image", {"footageID": ids["image"], "idempotencyKey": "image-key",
                                    "maxCredits": 100}, 5)
            while True:
                value = read()
                if value.get("id") == 5:
                    assert value["error"]["code"] == -32011 and value["error"]["data"]["shortfall"] == 2, value
                    break
        finally:
            daemon.kill()
            daemon.wait(timeout=5)
    server.finished = True
    # Simulate the narrower crash window after the SQLite save but before
    # journaling the accepted video job. Both copies resume by the original key.
    interrupted = root / "Interrupted.rxfilmstudio"
    shutil.copytree(film, interrupted)
    file = interrupted / ".core-jobs.json"
    receipts = json.loads(file.read_text())
    assert receipts["video-key"].pop("videoJobID") == "video"
    receipts["video-key"]["submittingVideo"] = True
    file.write_text(json.dumps(receipts))
    recovered = cli("generate", "resume", "--film", interrupted, "--footage-id", ids["video"])
    assert recovered["takeID"] == receipts["video-key"]["takeID"]
    # The new-take preference must not redirect a retry to an on-device render.
    snapshot = cli("document", "snapshot", "--film", film)
    row = snapshot["records"][ids["video"]]
    row["fields"]["generationLocation"] = "local"
    save_record(snapshot, ids["video"])
    resumed = cli(*video, "--idempotency-key", "video-key")
    assert resumed["takeID"] == receipts["video-key"]["takeID"]
    assert cli("generate", "status", "--film", film, "--footage-id", ids["video"])["pendingJobID"] is None
    assert resumed["takeID"] == cli(*video, "--idempotency-key", "video-key")["takeID"]
    for kind in ("image", "narration"):
        args = ["generate", kind, "--film", film, "--footage-id", ids[kind], "--idempotency-key", kind + "-key"]
        assert cli(*args)["takeID"] == cli(*args)["takeID"]
    music = ["--film", film, "--footage-id", ids["music"]]
    for _ in range(2):
        cli("generate", "music", *music, "--idempotency-key", "failed-music", status=1)
    assert cli("generate", "status", *music)["pendingJobID"] is None
    assert cli("generate", "music", *music, "--idempotency-key", "music-key", status=4)["error"]["code"] == -32010
    assert cli("generate", "status", *music)["pendingJobID"] == "music"
    track = cli("generate", "resume", *music)
    assert cli("generate", "music", *music, "--idempotency-key", "music-key")["takeID"] == track["takeID"]
    assert server.submissions == ["video-key", "image-key", "narration-key", "failed-music", "music-key"]
    items = cli("footage", "list", "--film", film)["items"]
    assert len(items) == 4 and all(len(item["takes"]) == 1 for item in items), items
    audio = root / "fixture.wav"
    audio.write_bytes(audio_sample())
    captions = cli("footage", "create", "--film", film, "--name", "Subtitle", "--kind", "caption",
                   "--params", json.dumps({"path": str(audio), "segments": [dict(text="Hello", startMs=0, endMs=500)]}))
    transcription = ["caption", "transcribe", "--film", film, "--footage-id", captions["id"]]
    assert cli(*transcription, token="expired", status=4)["error"]["code"] == -32010
    assert cli(*transcription, status=5)["error"]["code"] == -32011 and server.requested_upload
    result = cli("caption", "translate", "--film", film, "--footage-id", captions["id"], "--language", "fr")
    assert result["translated"] == 1
    lines = [dict(text="Test " + str(i), startMs=i * 1000, endMs=i * 1000 + 900) for i in range(31)]
    large = cli("footage", "create", "--film", film, "--name", "Large", "--kind", "caption",
                "--segments", json.dumps(lines))
    translate = ["caption", "translate", "--film", film, "--footage-id", large["id"], "--language", "fr",
                 "--idempotency-key", "bulk"]
    assert cli(*translate, status=5)["error"]["code"] == -32011
    saved = cli("caption", "list-segments", "--film", film, "--caption-id", large["id"])["segments"]
    assert sum("fr" in segment["translations"] for segment in saved) == 30
    assert cli(*translate)["translated"] == 1
    assert cli(*translate)["translated"] == 0
    assert server.submissions[-1] == server.denied[-1]
    assert len([key for key in server.submissions if key.startswith("translate:bulk:")]) == 2

    # Partial Azure synthesis is already billable even if the next batch hits
    # a 402. Only the original key can reuse the full reservation on retry.
    snapshot = cli("document", "snapshot", "--film", film)
    row = snapshot["records"][ids["narration"]]
    fields = row["fields"]
    fields.update(provider="Azure", azureOutputFormat="wav", paragraphs=[
        dict(id=str(uuid.uuid4()), speakerId=fields["speakers"][0]["id"], emotion="", content=letter * 700)
        for letter in "AB"])
    save_record(snapshot, ids["narration"])
    with subprocess.Popen([binary, "serve", "--stdio", "--film", film, "--max-credits", "4"],
                          env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0) as daemon:
        try:
            assert "result" in call("initialize", 1)
            narration = dict(footageID=ids["narration"], idempotencyKey="azure")
            assert call("generate.narration", 2, **narration)["error"]["data"]["reason"] == "insufficient_credits"
            blocked = call("generate.image", 3, footageID=ids["image"], idempotencyKey="another-image")
            assert blocked["error"]["data"]["reason"] == "maxCredits", blocked
            assert "another-image" not in server.submissions
            assert "takeID" in call("generate.narration", 4, **narration)["result"]
            assert server.submissions[-3:] == ["azure:0", "azure:0", "azure:1"]
        finally:
            daemon.kill()
            daemon.wait(timeout=5)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--scratch", type=Path)
    args = parser.parse_args()
    with ThreadingHTTPServer(("127.0.0.1", 0), Flowcy) as server, tempfile.TemporaryDirectory(dir=args.scratch) as root:
        server.endpoint = "http://127.0.0.1:" + str(server.server_port)
        server.submissions, server.denied = [], []
        server.paid = server.finished = False
        server.interrupt_music = server.interrupt_translation = True
        server.requested_upload = False
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            run(args.binary.resolve(), Path(root), server)
        finally:
            server.shutdown()
    print("Flowcy loopback tests passed")
