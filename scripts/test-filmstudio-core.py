#!/usr/bin/env python3
"""Exercise the embedded executable against disposable films, with no network or paid jobs."""
import argparse
from contextlib import ExitStack
import fcntl
import json
import os
from pathlib import Path
import select
import shutil
import signal
import socket
import stat
import subprocess
import tempfile
import uuid


def send(stream, method, params=None, request_id=None):
    packet = dict(jsonrpc="2.0", method=method, params=params or {})
    if request_id is not None:
        packet["id"] = request_id
    stream.write((json.dumps(packet) + "\n").encode())
    stream.flush()


# FilmRPCClient allows 60 seconds for a fresh daemon to initialize. A signed
# helper on the shared release runner can take longer than a warm local launch.
STARTUP_TIMEOUT = 60


def read(stream, timeout=STARTUP_TIMEOUT):
    assert select.select([stream], [], [], timeout)[0], f"No JSON line after {timeout}s"
    line = stream.readline()
    assert line, "Unexpected EOF"
    return json.loads(line)


def verify_flush(film):
    wal = film / "Library.store-wal"
    assert not wal.exists() or wal.stat().st_size == 0, "WAL was not checkpointed"


def edit_pass(root, launch, invoke, render):
    """Exercise SwiftData and editing after real process boundaries."""
    movie = Path(__file__).with_name("fixtures") / "blank.mov"
    film = root / "Refinement.rxfilmstudio"
    film_id = str(uuid.uuid4()).upper()
    created = invoke("film", "create", "--film", film, "--film-id", film_id)
    assert created["filmID"] == film_id
    assert json.loads((film / "Document.json").read_text())["formatVersion"] == 2
    assert (film / "Library.store").stat().st_size > 0
    source = invoke("footage", "import", "--film", film, "--path", movie)
    cue = [{"startMs": 0, "endMs": 800, "text": "Edit me"}]
    caption = invoke("footage", "create", "--film", film, "--kind", "caption",
                     "--name", "Subtitles", "--segments", json.dumps(cue))
    caption_args = ["--film", film, "--caption-id", caption["id"]]
    segments = invoke("caption", "list-segments", *caption_args)["segments"]
    assert len(segments) == 1 and segments[0]["text"] == "Edit me"
    invoke("caption", "update-segment", *caption_args, "--segment-id", segments[0]["segmentID"],
           "--text", "Ready for release")
    subtitle = root / "captions.srt"
    invoke("caption", "export", *caption_args, "--path", subtitle)
    assert "Ready for release" in subtitle.read_text() and "00:00:00,800" in subtitle.read_text()
    print("Import, caption edit and SRT export passed", flush=True)
    sequence = invoke("sequence", "create", "--film", film, "--name", "Final",
                      "--width", "320", "--height", "180", "--fps", "24")
    sequence_id = sequence["sequenceID"]
    seq_args = ["--film", film, "--sequence-id", sequence_id]
    serve = ["serve", "--stdio", "--film", film]
    with launch(*serve) as process:
        events = []

        def call(method, params=None, expected_error=None, on_event=None):
            request = str(uuid.uuid4())
            send(process.stdin, method, params, request)
            while True:
                packet = read(process.stdout, 90)
                if "method" in packet:
                    events.append(packet)
                    if on_event:
                        on_event(request, packet)
                    continue
                assert packet["id"] == request, packet
                if expected_error is not None:
                    assert packet["error"]["code"] == expected_error, packet
                    return packet["error"]
                assert "result" in packet, packet
                return packet["result"]

        session = call("initialize", {"auth": {"mode": "host"}})
        opened = invoke("film", "open", "--film", film)
        assert opened["sessionID"] == session["sessionID"]
        snapshot = call("document.snapshot")
        assert snapshot["filmID"] == film_id
        assert {source["id"], caption["id"], sequence_id} <= snapshot["records"].keys()
        call("workspace.save", {"layout": {"effectsBrowserVisible": True}})
        assert call("workspace.load") == {"effectsBrowserVisible": True}
        assert call("document.snapshot") == snapshot and events == []
        row = snapshot["records"][source["id"]]
        row["fields"]["name"] = "Renamed"
        edit = dict(changes={"updated": {source["id"]: row}, "deleted": []},
                    expectedRevision=snapshot["revision"], mutationID=str(uuid.uuid4()))
        saved = call("document.applyChanges", edit)
        assert call("document.applyChanges", edit) == saved
        call("document.applyChanges", dict(edit, mutationID=str(uuid.uuid4())), -32020)
        assert call("document.snapshot", {"entityIDs": [source["id"]]})["records"][source["id"]]["fields"]["name"] == "Renamed"
        assert len(events) == 1 and events[0]["params"]["originClientID"] == session["clientID"]
        events.clear()
        clip = invoke("sequence", "add-clip", *seq_args, "--source-id", source["sourceID"], "--start", "1")
        gaps = invoke("sequence", "find-gaps", *seq_args)["gaps"]
        assert any(gap["trackID"] == clip["trackID"] and gap["start"] == 0 and gap["end"] == 1 for gap in gaps), gaps
        closed = invoke("sequence", "close-gap", *seq_args, "--track-id", clip["trackID"], "--start", "0")
        record = call("sequence.get", {"sequenceID": sequence_id})
        assert record["timeline"] == closed["timeline"]
        assert len(events) == 2 and all(e["params"]["originClientID"] != session["clientID"] for e in events)
        assert all(sequence_id in e["params"]["affectedSequenceIDs"] for e in events)
        events.clear()
        draft = record["timeline"]
        draft["width"] = 352
        params = dict(sequenceID=sequence_id, mutationID=str(uuid.uuid4()),
                      expectedSequenceRevision=record["sequenceRevision"], timeline=draft)
        accepted = call("sequence.applyEdit", params)
        assert accepted["sequenceRevision"] == record["sequenceRevision"] + 1
        assert call("sequence.applyEdit", params) == accepted
        conflict = call("sequence.applyEdit", dict(params, mutationID=str(uuid.uuid4())), -32020)
        assert conflict["data"]["timeline"] == accepted["timeline"]
        assert len(events) == 1 and events[0]["params"]["mutationID"] == params["mutationID"]
        preview = call("sequence.previewSnapshot", {"sequenceID": sequence_id})
        assert preview["timeline"] == accepted["timeline"]
        assert Path(preview["sources"][source["sourceID"]]["path"]).is_file()
        print("Workspace, document revisions, live gap edits, deduplication, conflicts and preview passed", flush=True)

        if render:
            destination = root / "cancelled"
            cancelled = False

            def cancel(request, packet):
                nonlocal cancelled
                if not cancelled and packet["method"] == "render.progress":
                    assert packet["params"]["requestID"] == request
                    send(process.stdin, "$/cancelRequest", {"id": request})
                    cancelled = True

            call("sequence.render", {"sequenceID": sequence_id, "outputDir": str(destination)}, -32800, cancel)
            assert cancelled and not list(destination.rglob("*.mp4"))
            assert not list(destination.glob(".export-*"))
            events.clear()
            rendered = call("sequence.render", {"sequenceID": sequence_id, "includeAudio": False})
            assert Path(rendered["path"]).read_bytes()[4:8] == b"ftyp" and rendered["version"] == 1
            assert any(e["method"] == "render.progress" for e in events)
            print("Render cancellation, cleanup, MP4 export and version registration passed", flush=True)
            with launch("mcp", "--film", film) as mcp:
                send(mcp.stdin, "initialize", {}, 1)
                assert "serverInfo" in read(mcp.stdout)["result"]
                send(mcp.stdin, "tools/call", {
                    "name": "sequence_render", "_meta": {"progressToken": "test-render"},
                    "arguments": {"sequenceID": sequence_id, "outputDir": str(root), "includeAudio": False}
                }, 2)
                progress = []
                while True:
                    message = read(mcp.stdout, 90)
                    if message.get("id") == 2:
                        assert not message["result"]["isError"], message
                        break
                    assert message["method"] == "notifications/progress", message
                    assert message["params"]["progressToken"] == "test-render"
                    progress.append(message["params"]["progress"])
                assert progress == sorted(progress) and progress[0] == 0 and progress[-1] == 1, progress
                mcp.stdin.close()
                assert mcp.wait(timeout=5) == 0
            print("MCP render and correlated progress passed", flush=True)
            item = call("footage.create", {"kind": "remotion", "name": "Title"})
            screenshot = call("remotion.screenshot", {"footageID": item["id"], "frame": 0, "outputDir": str(root)})
            assert Path(screenshot["path"]).read_bytes().startswith(b"\x89PNG")
            print("Remotion screenshot passed", flush=True)

            # Split a composition into files. A file that doesn't compile is kept and repaired in place.
            target = {"footageID": item["id"]}
            listed = call("remotion.readFiles", target)["files"]
            assert {"src/Composition.tsx", "src/Root.tsx", "src/index.ts"} <= {f["path"] for f in listed}, listed
            entry = next(f["source"] for f in listed if f["path"] == "src/Composition.tsx")
            head = entry[:entry.index("export const MyComposition")]
            files = [
                {"path": "src/theme.ts", "source": "export const accent = '#ff0000';\n"},
                {"path": "src/scenes/City.tsx", "source": "import {AbsoluteFill} from 'remotion';\nimport {accent} from '../theme';\n"
                 "const scale = 1;\nexport const City = () => <AbsoluteFill style={{backgroundColor: accent, opacity: scale}}>;\n"},
                {"path": "src/Composition.tsx", "source": "import {City} from './scenes/City';\n" + head
                 + "const scale = 2;\nexport const MyComposition = () => scale === 2 ? <City /> : null;\n"},
            ]
            before = call("document.snapshot")["revision"]
            assert call("remotion.writeFiles", dict(target, files=files))["paths"] == [f["path"] for f in files]
            shot = dict(target, frame=0, outputDir=str(root))
            failure = call("remotion.screenshot", shot, -32603)
            assert "City.tsx" in failure["message"], failure
            assert call("remotion.readFiles", dict(target, paths=["src/scenes/City.tsx"]))["files"] == [files[1]]
            call("remotion.editFiles", dict(target, edits=[
                {"path": "src/theme.ts", "oldString": "#ff0000", "newString": "#00ff00"},
                {"path": "src/scenes/City.tsx", "oldString": "missing", "newString": ""}]), -32602)
            assert call("remotion.readFiles", dict(target, paths=["src/theme.ts"]))["files"] == [files[0]]
            invoke("remotion", "edit-files", "--film", film, "--footage-id", item["id"], "--edits", json.dumps([
                {"path": "src/scenes/City.tsx", "oldString": "scale}}>;", "newString": "scale}} />;"}]))
            assert Path(call("remotion.screenshot", shot)["path"]).read_bytes().startswith(b"\x89PNG")
            row = call("document.snapshot")
            assert row["revision"] > before and row["records"][item["id"]]["fields"]["compositionSource"] == files[2]["source"]
            call("remotion.writeFiles", dict(target, files=[], deletePaths=["src/Composition.tsx"]), -32602)
            print("Multiple composition files, failed compile, repair and atomic edits passed", flush=True)

        final = call("document.snapshot")
        call("session.disconnect")
        assert process.wait(timeout=5) == 0
    verify_flush(film)
    copy = root / "Copy.rxfilmstudio"
    shutil.copytree(film, copy, ignore=shutil.ignore_patterns("*.store-wal", "*.store-shm"))
    restored = invoke("document", "snapshot", "--film", copy)
    assert restored["records"] == final["records"]
    assert invoke("sequence", "get", "--film", copy, "--sequence-id", sequence_id)["timeline"] == accepted["timeline"]
    verify_flush(copy)
    print("Copied film reopens with identical records and timeline without WAL", flush=True)


def run(binary, root, render):
    def invoke(*args, status=0):
        result = subprocess.run([binary, *args, "--json"], capture_output=True, timeout=90, check=False)
        assert result.returncode == status, (args, result.returncode, result.stdout, result.stderr)
        assert len(result.stdout.splitlines()) == 1, result.stdout
        return json.loads(result.stdout)

    def launch(*args):
        return subprocess.Popen([binary, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)

    schema = invoke("schema")
    assert "sequence.closeGap" in {m["name"] for m in schema["methods"]}
    film = root / "First Film.rxfilmstudio"
    other = root / "Second Film.rxfilmstudio"
    invoke("mcp", status=2)
    invoke("film", "create", "--film", film, "--path", other, status=2)
    invoke("film", "create", "--film", film, "--mode", "invalid", status=2)
    invoke("film", "create", "--film", film, "--max-credits", "-1", status=2)
    assert not film.exists() and not other.exists()
    invoke("film", "create", "--film", film)
    invoke("film", "create", "--film", other)
    # The executable name alone must also work in a script using PATH.
    via_path = subprocess.run([binary.name, "film", "info", "--film", film.resolve(), "--json"],
                              env=dict(os.environ, PATH=str(binary.parent) + os.pathsep + os.defpath),
                              cwd=root, capture_output=True, timeout=90, check=True)
    assert Path(json.loads(via_path.stdout)["path"]).samefile(film)
    verify_flush(film)
    serve = ["serve", "--stdio", "--film", film]
    with launch(*serve) as process:
        process.stdin.write(b'{"broken"\n')
        assert read(process.stdout)["error"]["code"] == -32700
        send(process.stdin, "initialize", {"auth": {"mode": 123}}, 0)
        assert read(process.stdout)["error"]["code"] == -32602
        send(process.stdin, "initialize", {"protocolVersion": "2.0.0"}, 1)
        assert read(process.stdout)["error"]["message"] == "protocol.incompatible"
        send(process.stdin, "initialize", {"protocolVersion": "1.0.0"}, "a")
        welcome = read(process.stdout)["result"]
        assert welcome["schemaHash"] == schema["schemaHash"]
        send(process.stdin, "document.snapshot", {"entityIDs": [123]}, 2**53 + 1)
        invalid = read(process.stdout)
        assert invalid["id"] == 2**53 + 1 and invalid["error"]["code"] == -32602
        send(process.stdin, "generate.video", {"footageID": str(uuid.uuid4()), "estimate": "true"}, 23)
        assert read(process.stdout)["error"]["code"] == -32602
        metadata = json.loads((film / ".core.lock").read_text())
        assert metadata["pid"] == process.pid
        update_lock = Path.home() / "Library/Application Support/com.rxlab.film-workflow/filmstudio-update.lock"
        with update_lock.open("rb") as lease:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError("An update could replace the executable while it owns a film")
        endpoint = Path(metadata["socketPath"])
        assert stat.S_IMODE(endpoint.parent.stat().st_mode) == 0o700
        locked = invoke(*serve, "--no-attach", status=3)
        assert locked["error"]["message"] == "film.locked"
        assert locked["error"]["data"]["pid"] == process.pid
        invoke("film", "info", "--film", film, "--no-attach", status=3)
        invoke("film", "info", "--film", other)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.connect(str(endpoint))
            with sock.makefile("rwb", buffering=0) as transport:
                send(transport, "initialize", {"auth": {"mode": "host"}}, "b")
                attached = read(transport)["result"]
                assert attached["clientID"] != welcome["clientID"]
                invoke("footage", "create", "--film", film, "--name", "Sample", "--kind", "image")
                event = read(process.stdout)
                assert event["method"] == "document.changed"
                assert read(transport) == event
                process.stdin.close()
                send(transport, "film.info", {}, 2)
                assert "result" in read(transport)
                assert process.poll() is None
                send(transport, "session.disconnect", {}, 3)
                assert read(transport)["method"] == "session.closing"
                assert read(transport)["id"] == 3
        assert process.wait(timeout=5) == 0
    verify_flush(film)
    assert not endpoint.exists()

    with launch("serve", "--stdio", "--film", other) as second:
        send(second.stdin, "initialize", {}, 1)
        second_id = read(second.stdout)["result"]["sessionID"]
        with launch(*serve, "--no-attach") as process:
            send(process.stdin, "initialize", {}, 1)
            first_id = read(process.stdout)["result"]["sessionID"]
            assert first_id != second_id
            owner = invoke("film", "info", "--film", film, status=3)
            assert owner["error"]["data"]["pid"] == process.pid
            process.kill()
            process.wait(timeout=5)
        assert invoke("film", "info", "--film", film)["sessionID"] != first_id
        assert invoke("film", "info", "--film", other)["sessionID"] == second_id
        second.stdin.close()
        assert second.wait(timeout=5) == 0
    verify_flush(other)
    with launch(*serve) as process:
        send(process.stdin, "initialize", {}, 1)
        assert "result" in read(process.stdout)
        process.send_signal(signal.SIGTERM)
        assert read(process.stdout)["method"] == "session.closing"
        assert process.wait(timeout=5) == 0
    verify_flush(film)

    # All callers race to start ownership before any helper is listening.
    with ExitStack() as stack:
        clients = [stack.enter_context(launch("mcp", "--film", film)) for _ in range(3)]
        sessions = set()
        for client in clients:
            send(client.stdin, "initialize", {}, 1)
            assert "serverInfo" in read(client.stdout)["result"]
            send(client.stdin, "tools/call", {"name": "film_info", "arguments": {}}, 2)
            result = read(client.stdout)["result"]
            sessions.add(json.loads(result["content"][0]["text"])["sessionID"])
        assert len(sessions) == 1
        for client in clients:
            client.stdin.close()
        for client in clients:
            assert client.wait(timeout=5) == 0
    verify_flush(film)
    with subprocess.Popen([binary, "mcp", "--film", film], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as process:
        send(process.stdin, "initialize", {}, 1)
        assert read(process.stdout)["result"]["serverInfo"]["name"] == "filmstudio-core"
        send(process.stdin, "tools/list", {}, 2)
        tools = read(process.stdout)["result"]["tools"]
        assert "sequence_close_gap" in {tool["name"] for tool in tools}
        assert "document_apply_changes" not in {tool["name"] for tool in tools}
        video = next(tool for tool in tools if tool["name"] == "generate_video")
        assert video["inputSchema"]["additionalProperties"] is False
        send(process.stdin, "tools/call", {
            "name": "generate_video", "arguments": {"footageID": str(uuid.uuid4()), "max_credits": 0}
        }, 7)
        failed = read(process.stdout)["result"]
        assert failed["isError"] and "max_credits" in failed["content"][0]["text"], failed
        send(process.stdin, "tools/call", {"name": "document_apply_changes", "arguments": {}}, 8)
        assert read(process.stdout)["error"]["code"] == -32602
        send(process.stdin, "tools/call", {"name": "film_info", "arguments": {}}, 3)
        assert not read(process.stdout)["result"]["isError"]
        with launch("mcp", "--film", film) as second:
            send(second.stdin, "initialize", {}, 1)
            assert "serverInfo" in read(second.stdout)["result"]
            # A daemon still serving the other host must release all pipes
            # belonging to the first. communicate() waits for EOF on both.
            process.communicate(timeout=5)
            assert process.returncode == 0
            send(second.stdin, "tools/call", {"name": "film_info", "arguments": {}}, 2)
            assert not read(second.stdout)["result"]["isError"]
            second.stdin.close()
            assert second.wait(timeout=5) == 0

    with subprocess.Popen(["/bin/sleep", str(STARTUP_TIMEOUT + 10)]) as parent:
        with launch(*serve, "--parent-pid", str(parent.pid)) as process:
            send(process.stdin, "initialize", {}, 1)
            assert "result" in read(process.stdout)
            parent.kill()
            parent.wait(timeout=5)
            assert process.wait(timeout=5) == 0
    verify_flush(film)
    with launch("serve", "--stdio") as process:
        send(process.stdin, "initialize", {}, 1)
        assert "result" in read(process.stdout)
        send(process.stdin, "film.open", {"path": str(film)}, 2)
        assert read(process.stdout)["result"]["formatVersion"] == 2
        process.stdin.close()
        assert process.wait(timeout=5) == 0
    verify_flush(film)
    print("CLI, framing, attachment, locking, lifetime, stale recovery, signals and MCP checks passed", flush=True)
    edit_pass(root, launch, invoke, render)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--scratch", type=Path)
    parser.add_argument("--render", action="store_true", help="Also test MotionSwift, MP4 export and cancellation")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="filmstudio-core-", dir=args.scratch) as directory:
        run(args.binary.resolve(), Path(directory), args.render)
