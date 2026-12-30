#!/usr/bin/env python3
"""Exercise the portable Linux to native SwiftData handoff, offline."""
import json
import subprocess
import sys
import tempfile
import uuid
import wave
from pathlib import Path


def uid():
    return str(uuid.uuid4()).upper()


def run(*args, fail=False):
    result = subprocess.run([sys.argv[1], *args, "--json"], capture_output=True, timeout=120)
    assert (result.returncode != 0) == fail, (args, result.returncode, result.stdout, result.stderr)
    if not fail:
        return json.loads(result.stdout)


def project(title):
    return {
        "src/index.ts": "import {registerRoot} from 'remotion'; import {Root} from './Root'; registerRoot(Root);",
        "src/Root.tsx": "import {Composition} from 'remotion'; import {Card} from './Composition';"
                        "export const Root = () => <Composition id='Main' component={Card} durationInFrames={15} "
                        "fps={30} width={320} height={180}/>;",
        "src/Composition.tsx": "import {AbsoluteFill} from 'remotion';"
                               "export const Card = () => <AbsoluteFill>" + title + "</AbsoluteFill>;",
    }


def track(kind, item):
    source = dict(id=item["kind"] + ":" + item["id"], displayName=item["name"], kind=item["mediaKind"])
    clip = dict(id=uid(), source=source, start=0, duration=0.5, inPoint=0)
    if kind == "audio":
        clip.update(isReversed=True, playbackRate=1.5, volume=0.6)
    if kind == "caption":
        clip.update(captions=dict(languages=["", "fr"], stripsPunctuation=True))
    return dict(id=uid(), name=kind, kind=kind, clips=[clip], isMuted=False)


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    film, seq = uid(), uid()
    portable = root / "Portable.rxfilmstudio"
    native = root / "Native.rxfilmstudio"
    imported = portable / "Media" / "Imported"
    imported.mkdir(parents=True)
    audio = dict(id=uid(), name="Voice", kind="imported", mediaKind="audio", extension=".wav",
                 durationSeconds=1, hasAudio=True)
    caption = dict(id=uid(), name="Titles", kind="caption", mediaKind="captions",
                   segments=[dict(segmentID=uid(), startMs=0, endMs=500, text="Hello", translations={"fr": "Salut"})])
    motion = dict(id=uid(), name="Graphic", kind="remotion", mediaKind="video",
                  projects={"": project("Title"), "fr": project("Titre")})
    tracks = [track("caption", caption), track("video", motion), track("audio", audio)]
    timeline = dict(id=uid(), width=320, height=180, fps=30, backgroundHex="#123456", tracks=tracks)
    document = dict(id=film, formatVersion=3, mode="video", storage="filmstudio-portable-v1")
    library = dict(revision=1, footage={item["id"]: item for item in (audio, caption, motion)},
                   sequences={seq: dict(id=seq, name="My cut", timeline=timeline)})
    (portable / "Document.json").write_text(json.dumps(document))
    (portable / "Portable.json").write_text(json.dumps(library))
    args = ("film", "import-portable-sequence", "--source", portable, "--sequence-id", seq, "--film", native)
    sound = root / "sound.wav"
    with wave.open(str(sound), "wb") as wav:
        wav.setparams((1, 2, 48000, 48000, "NONE", ""))
        wav.writeframes(bytes(96000))
    media = imported / (audio["id"] + ".wav")
    media.symlink_to(sound)
    run(*args, fail=True)
    assert not native.exists() and not list(root.glob(".film-import-*"))
    media.unlink()
    sound.rename(media)
    info = run(*args)
    assert info["sourceFilmID"] == film and info["filmID"] != film and info["sequenceID"] != seq
    assert info["formatVersion"] == 2 and (native / "Library.store").stat().st_size
    assert not (native / "Portable.json").exists()
    run(*args, fail=True)
    assert (portable / "Portable.json").read_text() == json.dumps(library)
    portable.rename(root / "Moved.rxfilmstudio")
    target = ("--sequence-id", info["sequenceID"], "--film", native, "--language", "fr")
    preview = run("sequence", "preview-snapshot", *target)
    cut = preview["timeline"]
    assert cut["backgroundHex"] == "#123456" and cut["id"] != timeline["id"]
    assert len(cut["tracks"]) == len(tracks)
    for original, imported in zip(tracks, cut["tracks"]):
        old, new = original["clips"][0], imported["clips"][0]
        assert imported["id"] == original["id"] and new["id"] == old["id"]
        assert new["source"]["id"] == info["sourceIDs"][old["source"]["id"]] != old["source"]["id"]
    assert cut["tracks"][0]["clips"][0]["captions"]["languages"] == ["", "fr"]
    clip = cut["tracks"][2]["clips"][0]
    assert clip["isReversed"] and clip["playbackRate"] == 1.5 and abs(clip["volume"] - 0.6) < 0.001
    sources = preview["sources"]
    assert "Titre" in sources[info["sourceIDs"]["remotion:" + motion["id"]]]["files"]["src/Composition.tsx"]
    assert sources[info["sourceIDs"]["caption:" + caption["id"]]]["cues"][0]["text"] == "Salut"
    movie = run("sequence", "render", *target, "--captions",
                '{"savesFiles":true,"fileLanguages":["","fr"],"burnInLanguage":"fr"}')
    assert Path(movie["path"]).stat().st_size > 0
    texts = [Path(file).read_text() for file in movie["captionFiles"]]
    assert len(texts) == 2 and any("Hello" in text for text in texts) and any("Salut" in text for text in texts)
    print("Portable import, native reopen, rendering and failure cleanup passed")
