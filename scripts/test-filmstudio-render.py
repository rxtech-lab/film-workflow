#!/usr/bin/env python3
"""Offline, disposable end-to-end check of the real embedded Film Studio executable."""
import argparse
import json
import math
import struct
import wave
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import uuid


SOURCE = """
import {AbsoluteFill} from 'remotion';
export const COMPOSITION_FPS = 30;
export const COMPOSITION_DURATION_IN_FRAMES = 15;
export const COMPOSITION_WIDTH = 320;
export const COMPOSITION_HEIGHT = 180;
export const MyComposition = () => <AbsoluteFill style={{backgroundColor:'#993344',fontFamily:'Arial'}}>
  <span style={{color:'white'}}>Fixture</span>
</AbsoluteFill>;
"""


def install_fixtures(root):
    """Create manifests in scratch without touching the user's marketplace."""
    font = root / 'font' / 'fixture-font'
    font.mkdir(parents=True)
    shutil.copyfile('/System/Library/Fonts/Supplemental/Arial.ttf', font / 'content.ttf')
    effect = root / 'effect' / 'fixture-effect'
    effect.mkdir(parents=True)
    (effect / 'content.json').write_text(json.dumps(dict(
        id='mp.fixture', name='Vignette', kind='effect', filter='CIVignette', parameters=[])))
    for folder, filename in [(font, 'content.ttf'), (effect, 'content.json')]:
        manifest = dict(itemID=folder.name, kind=folder.parent.name, contentRelativePath=filename,
                        version=1, title='Fixture', category='test', contentFilename=filename,
                        description='', metadata={}, installedAt='2026-01-01T00:00:00Z')
        (folder / 'manifest.json').write_text(json.dumps(manifest))


def run(binary, root):
    film = root / 'Demo Film.rxfilmstudio'
    marketplace = root / 'Marketplace'
    install_fixtures(marketplace)
    env = dict(os.environ, TMPDIR=str(root) + '/', FILMSTUDIO_MARKETPLACE_DIR=str(marketplace))

    def cli(*args, package=film):
        result = subprocess.run([binary, *args, '--film', package, '--json'], env=env,
                                capture_output=True, timeout=90)
        assert result.returncode == 0, (args, result.returncode, result.stdout, result.stderr)
        assert len(result.stdout.splitlines()) == 1, result.stdout
        return json.loads(result.stdout)

    info = cli('film', 'create')
    assert info['formatVersion'] == 2
    composition = cli('footage', 'create', '--kind', 'remotion', '--name', 'Graphic', '--source', SOURCE)
    shot = cli('remotion', 'screenshot', '--footage-id', composition['id'], '--frame', '2', '--output-dir', root)
    assert Path(shot['path']).read_bytes().startswith(b'\x89PNG\r\n\x1a\n')
    still = cli('footage', 'import', '--path', shot['path'])
    audio = root / 'Tone.wav'
    with wave.open(str(audio), 'wb') as stream:
        stream.setparams((1, 2, 48000, 48000, 'NONE', 'uncompressed'))
        stream.writeframes(b''.join(struct.pack('<h', int(8000 * math.sin(i * 2*math.pi*440/48000)))
                                    for i in range(48000)))
    tone = cli('footage', 'import', '--path', audio)
    sequence = cli('sequence', 'create', '--name', 'Preview', '--width', '320', '--height', '180', '--fps', '30')
    seq = sequence['sequenceID']
    print('Created film, took Remotion still and imported it.', flush=True)

    with subprocess.Popen([binary, 'serve', '--stdio', '--film', film], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, bufsize=0, env=env) as process:
        counter = 0
        progress = []

        def send(packet):
            process.stdin.write((json.dumps(dict(jsonrpc='2.0', **packet)) + '\n').encode())
            process.stdin.flush()

        def call(method, cancel=False, during_render=None, **params):
            nonlocal counter
            counter += 1
            if method.startswith('sequence.'):
                params['sequenceID'] = seq
            send(dict(id=counter, method=method, params=params))
            cancelled = False
            editing = False
            edited = False
            while True:
                assert select.select([process.stdout], [], [], 90)[0], method
                line = process.stdout.readline()
                assert line, f'Unexpected EOF during {method}'
                packet = json.loads(line)
                if 'method' in packet:
                    if packet['method'] == 'render.progress':
                        progress.append(packet['params']['fraction'])
                        if cancel and not cancelled:
                            send(dict(method='$/cancelRequest', params=dict(id=counter)))
                            cancelled = True
                        if during_render and not editing:
                            send(dict(id='concurrent-edit', **during_render))
                            editing = True
                    continue
                if packet['id'] == 'concurrent-edit':
                    assert 'result' in packet, packet
                    edited = True
                    continue
                assert packet['id'] == counter, packet
                assert not during_render or edited, 'The fixture edit must complete before export finishes'
                if cancel:
                    assert cancelled and packet.get('error', {}).get('code') == -32800, packet
                    return
                assert 'result' in packet, (method, packet)
                return packet['result']

        call('initialize', protocolVersion='1.0.0', auth={'mode': 'env'})
        call('sequence.addClip', sourceID=still['sourceID'], duration=0.5)
        call('sequence.addClip', sourceID=composition['sourceID'], start=1, duration=0.5)
        gaps = call('sequence.findGaps', trackID='V1')
        assert any(g['start'] == 0.5 and g['end'] == 1 for g in gaps['gaps']), gaps
        cli('sequence', 'close-gap', '--sequence-id', seq, '--track-id', 'V1', '--start', '0.5')
        assert not call('sequence.findGaps', trackID='V1')['gaps']

        call('sequence.addClip', sourceID=tone['sourceID'], trackID='A1', duration=1)
        caption = call('footage.create', name='Captions', kind='caption',
                       segments=[dict(startMs=0, endMs=900, text='Offline subtitle')])
        call('sequence.addClip', sourceID=caption['sourceID'], trackID='C1', duration=0.9)
        call('remotion.edit', footageID=composition['id'], language='fr', source=SOURCE.replace('Fixture', 'Titre'))
        composition_options = dict(footageID=composition['id'], width=320, height=180, fps=30,
                                   language='fr', preserveAlpha=True)
        version = call('remotion.render', **composition_options)
        cached = call('remotion.render', **composition_options)
        assert not version['cached'] and cached['cached'] and cached['renderID'] == version['renderID']
        assert Path(version['path']).suffix == '.mov' and Path(version['path']).is_file()
        progress.clear()
        preview = call('sequence.previewSnapshot', language='fr')
        sources = preview['sources']
        assert 'Titre' in sources[composition['sourceID']]['files']['src/Composition.tsx']
        assert sources[caption['sourceID']]['cues'][0]['text'] == 'Offline subtitle'
        assert Path(sources[still['sourceID']]['path']).is_file()
        assert set(preview['sourceVersions']) == set(sources)
        unchanged = call('sequence.previewSnapshot', language='fr', knownSourceVersions=preview['sourceVersions'])
        assert unchanged['sources'] == {} and unchanged['sourceVersions'] == preview['sourceVersions']
        segment = call('caption.listSegments', captionID=caption['id'])['segments'][0]['segmentID']
        cue = dict(captionID=caption['id'], segmentID=segment)
        call('caption.updateSegment', **cue, language='fr', text='Sous-titre')
        changed = call('sequence.previewSnapshot', language='fr', knownSourceVersions=preview['sourceVersions'])
        assert changed['previewRevision'] > preview['previewRevision']
        assert changed['sequenceRevision'] == preview['sequenceRevision']
        assert set(changed['sources']) == {caption['sourceID']}
        localized = changed['sources'][caption['sourceID']]['cues'][0]
        assert localized['text'] == 'Sous-titre'
        assert localized['translations'] == {'': 'Offline subtitle', 'fr': 'Sous-titre'}
        timeline = preview['timeline']
        track = next(t for t in timeline['tracks'] if t['name'] == 'V1')
        track['clips'][0]['effects'] = [dict(id=str(uuid.uuid4()), definitionID='mp.fixture', parameters={}, isEnabled=True)]
        sound = next(t for t in timeline['tracks'] if t['name'] == 'A1')
        sound['clips'][0]['isReversed'] = True
        canonical = call('sequence.applyEdit', timeline=timeline, mutationID=str(uuid.uuid4()),
                         expectedSequenceRevision=preview['sequenceRevision'])
        timeline = canonical['timeline']
        saved_track = next(t for t in timeline['tracks'] if t['name'] == 'V1')
        assert saved_track['clips'][0]['effects'][0]['definitionID'] == 'mp.fixture'
        updated = call('sequence.previewSnapshot', language='fr', knownSourceVersions=changed['sourceVersions'])
        assert set(updated['sources']) == {tone['sourceID']}
        sound_preview = updated['sources'][tone['sourceID']]
        assert Path(sound_preview['reversedAudioPath']).is_file()
        # Promote only a shared static file, without altering SwiftData. Both
        # the nested preview and the translated standalone movie must refresh.
        photo = dict(path=f"Remotion/{composition['id']}/public/Still.png",
                     source=Path(shot['path']).as_uri())
        call('document.applyChanges', expectedRevision=updated['revision'], mutationID=str(uuid.uuid4()),
             changes=dict(updated={}, deleted=[]), files=[photo])
        assets = call('sequence.previewSnapshot', language='fr', knownSourceVersions=updated['sourceVersions'])
        assert assets['sequenceRevision'] == updated['sequenceRevision']
        assert assets['previewRevision'] > updated['previewRevision']
        assert set(assets['sources']) == {composition['sourceID']}
        rerendered = call('remotion.render', **composition_options)
        assert not rerendered['cached'] and rerendered['version'] == version['version'] + 1
        print('Verified attach, gap editing, localized preview deltas, reverse audio and installed effect.', flush=True)

        cancelled = root / 'Cancelled'
        call('sequence.render', cancel=True, outputDir=str(cancelled))
        assert not list(cancelled.glob('*')), list(cancelled.glob('*'))
        progress.clear()
        render = call('sequence.render', language='fr', captions=dict(savesFiles=True, fileLanguages=['', 'fr']),
                      expectedSequenceRevision=canonical['sequenceRevision'],
                      during_render=dict(method='caption.updateSegment', params=dict(**cue, text='Later revision')))
        assert progress and progress == sorted(progress) and progress[0] == 0 and progress[-1] == 1, progress
        assert render['version'] == 1
        assert render['sequenceRevision'] == canonical['sequenceRevision']
        assert call('caption.listSegments', captionID=caption['id'])['segments'][0]['text'] == 'Later revision'
        subtitles = [Path(path).read_text() for path in render['captionFiles']]
        assert len(subtitles) == 2 and any('Offline subtitle' in s for s in subtitles), subtitles
        assert any('Sous-titre' in s for s in subtitles), subtitles
        assert all('Later revision' not in s for s in subtitles)
        movie = Path(render['path'])
        assert movie.is_file() and movie.read_bytes()[4:8] == b'ftyp'
        process.stdin.close()
        assert process.wait(timeout=5) == 0
        print('Verified cancellation, render progress, MP4 and pinned multilingual subtitles during an edit.', flush=True)

    wal = film / 'Library.store-wal'
    assert not wal.exists() or wal.stat().st_size == 0
    copy = root / 'Copy.rxfilmstudio'
    shutil.copytree(film, copy)
    snapshot = cli('document', 'snapshot', package=copy)
    assert version['renderID'] in snapshot['records']
    assert rerendered['renderID'] in snapshot['records']
    history = snapshot['records'][render['renderID']]['fields']
    assert history['sequenceID'] == seq and history['versionNumber'] == render['version']
    assert copy.joinpath(history['filePath']).is_file()
    assert all(copy.joinpath(path).is_file() for path in history['captionFilePaths'])
    assert cli('sequence', 'get', '--sequence-id', seq, package=copy)['timeline'] == timeline
    other = cli('sequence', 'render', '--sequence-id', seq, '--output-dir', root, '--container', 'mov',
                '--options', '{"video":"h264","container":"mov","captions":"embedded"}', package=copy)
    assert Path(other['path']).name == 'Preview.mov'
    assert 'renderID' not in other and 'version' not in other
    after = cli('document', 'snapshot', package=copy)
    assert after['revision'] == snapshot['revision'] and after['records'] == snapshot['records']
    if shutil.which('ffprobe'):
        def probe(path):
            result = subprocess.check_output(['ffprobe', '-v', 'error', '-of', 'json', '-show_streams', path])
            return json.loads(result)['streams']
        composition_stream = probe(version['path'])[0]
        assert composition_stream['codec_name'] == 'prores' and '4444' in composition_stream['profile']
        streams = probe(movie)
        video = next(s for s in streams if s['codec_type'] == 'video')
        audio = next(s for s in streams if s['codec_type'] == 'audio')
        assert audio['codec_name'] == 'aac' and abs(float(audio['duration']) - 1) < 0.04
        assert (video['codec_name'], video['width'], video['height'], int(video['nb_frames'])) == ('h264', 320, 180, 30)
        assert any(s['codec_type'] == 'subtitle' for s in probe(other['path']))
    before = cli('sequence', 'preview-snapshot', '--sequence-id', seq, package=copy)
    copied_path = Path(before['sources'][still['sourceID']]['path'])
    assert copy.resolve() in copied_path.resolve().parents
    copied_path.rename(root / 'Missing.png')
    missing = cli('sequence', 'preview-snapshot', '--sequence-id', seq, package=copy)
    assert missing['sources'][still['sourceID']]['failure'] == 'missing'
    assert Path(sources[still['sourceID']]['path']).is_file()
    print('Verified checkpoint, copied-film reopen, stored version, MOV export and missing-source reporting.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('--scratch', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='filmstudio-render-', dir=args.scratch) as directory:
        run(args.binary.resolve(), Path(directory))
