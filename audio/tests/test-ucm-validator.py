#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""Exercise the workflow validator against staged positive and negative fixtures."""
import pathlib
import shutil
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[2]
workflow = (root / '.github/workflows/audio-ci.yml').read_text()
script = workflow.split("          python3 - << 'EOF'\n", 1)[1].split('          EOF\n', 1)[0]
script = '\n'.join(line[10:] for line in script.splitlines())
script = script.replace('Path("/usr/share/alsa/ucm2")', 'Path("system")')
with tempfile.TemporaryDirectory() as temp:
    base = pathlib.Path(temp)
    shutil.copytree(root / 'audio', base / 'repo/audio')
    for codec in ('max98373', 'max98390', 'rt1011', 'rt1015', 'rt1015p', 'rt1019p', 'rt5682s'):
        for role in ('init', 'speaker', 'headset'):
            f = base / f'upstream/ucm2/codecs/{codec}/{role}.conf'
            f.parent.mkdir(parents=True, exist_ok=True)
            f.touch()
    for target in ('common/pcm/split.conf', 'codecs/hda/hdmi.conf'):
        f = base / 'system' / target
        f.parent.mkdir(parents=True, exist_ok=True)
        f.touch()
    profile = base / 'repo/audio/ucm/ucm2/conf.d/sof-rt5682/HiFi.conf'
    original = profile.read_text()
    def check(ok):
        result = subprocess.run(['python3', '-c', script], cwd=base, capture_output=True, text=True)
        if (result.returncode == 0) != ok:
            raise AssertionError(result.stdout + result.stderr)
    check(True)
    installer = base / 'repo/audio/install-audio.sh'
    manifest = installer.read_text()
    installer.write_text(manifest.replace('UCM_FILES=(', 'UCM_FILES=(\n\n    # installed files'))
    check(True)
    installer.write_text(manifest)
    for omitted in ('sof-rt5682.conf', 'HiFi.conf'):
        entry = f'    "conf.d/sof-rt5682/{omitted}"\n'
        if entry not in manifest:
            raise AssertionError(f'Missing fixture entry {entry}')
        installer.write_text(manifest.replace(entry, '', 1))
        check(False)
        installer.write_text(manifest)
        saved = profile.parent / omitted
        contents = saved.read_text()
        saved.unlink()
        check(False)
        saved.write_text(contents)
    platform = base / 'repo/audio/ucm/ucm2/platforms/intel-sof/platform.conf'
    saved_platform = platform.read_bytes()
    platform.write_bytes(saved_platform + b'\nDefine.hdmi missing\n')
    check(False)
    platform.write_bytes(saved_platform)
    guard = 'Empty "$${var:max98373}"'
    assert guard in original
    profile.write_text(original.replace(guard, 'Empty "$${var:max98357a}"'))
    check(False)
    profile.write_text(original + '\nComment "a#b" # Define.hdmi and Include\n')
    check(True)
    for addition in ('DefineRegex.max98373 { String "yes" Regex "^yes$" }',
                     'DefineRegex.hdmi { String "missing" Regex "^missing$" }',
                     'DefineRegex { hdmi { String "missing" Regex "^missing$" } }',
                     'Comment "a#b" Define.hdmi missing',
                     'Define.hdmi missing', 'Define.max98373 yes', 'Define\n{ rt5682s yes }',
                     'Include.extra.File "/missing.conf"', 'Include.extra {\n File "/missing.conf"\n}', 'Include { extra { File "/missing.conf" } }'):
        profile.write_text(original + '\n' + addition + '\n')
        check(False)
    extra = base / 'repo/audio/ucm/ucm2/extra.conf'
    extra.touch()
    profile.write_text(original + '\nInclude.extra.File "/extra.conf"\n')
    check(False)
    profile.write_text(original + '\nInclude.extra.File "/codecs/max98373/speaker.conf"\n')
    check(False)
    profile.write_text(original)
    other = base / 'repo/audio/ucm/ucm2/codecs/max98357a/speaker.conf'
    speaker = other.read_text()
    other.write_text(speaker + '\nInclude.hdmi.File "/codecs/hda/${var:hdmi}.conf"\n')
    check(False)
    other.write_text(speaker)
    other.unlink()
    check(False)
    other.write_text(speaker)
    codecs = base / 'repo/audio/ucm/ucm2/platforms/intel-sof/codecs.conf'
    codecs.write_text(codecs.read_text().replace('MX98373', 'MX98357A'))
    check(False)
print('UCM validator fixtures passed')
