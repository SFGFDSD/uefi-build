#!/usr/bin/env python3
"""Collect the EFI image and every file run-qemu.sh needs into a Windows ZIP."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import zipfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--project', required=True, type=Path)
parser.add_argument('--kit', required=True, type=Path)
parser.add_argument('--output', required=True, type=Path)
parser.add_argument('--efi', required=True, type=Path)
parser.add_argument('--cacerts', required=True, type=Path)
parser.add_argument('--smoke', type=Path)
parser.add_argument('--ovmf', default='/usr/share/OVMF', type=Path)
options = parser.parse_args()
project = options.project.resolve()
efi = options.efi if options.efi.is_absolute() else project / options.efi
cacerts = options.cacerts if options.cacerts.is_absolute() else project / options.cacerts
bundle = options.output.resolve() / 'uefi-browser-win-bundle'
if bundle.exists():
    shutil.rmtree(bundle)
(bundle / 'esp/EFI/BOOT').mkdir(parents=True)


def output(*command):
    try:
        return subprocess.check_output(command, text=True, stderr=subprocess.DEVNULL).strip()
    except (OSError, subprocess.CalledProcessError):
        return 'unknown'


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as source:
        while block := source.read(1 << 20):
            value.update(block)
    return value.hexdigest()


shutil.copyfile(efi, bundle / 'BOOTX64.EFI')
shutil.copyfile(efi, bundle / 'esp/EFI/BOOT/BOOTX64.EFI')
# MBR + FAT16 raw disk, as created by the repository's own persistence tool.
subprocess.run(['python3', str(project / 'tests/fat-image.py'), str(bundle / 'profile-disk.img'),
                '--application', str(efi)], check=True)
shutil.copyfile(options.ovmf / 'OVMF_CODE_4M.fd', bundle / 'OVMF_CODE_4M.fd')
shutil.copyfile(options.ovmf / 'OVMF_VARS_4M.fd', bundle / 'OVMF_VARS_4M.fd')
shutil.copyfile(options.ovmf / 'OVMF_VARS_4M.fd', bundle / 'OVMF_VARS_4M.template.fd')
for name in ('OVMF_VARS_4M.fd', 'OVMF_VARS_4M.template.fd', 'OVMF_CODE_4M.fd'):
    (bundle / name).chmod(0o644)
# EFI_SIGNATURE_LIST form of trust/mozilla-ca.pem. A PEM file does not work here.
shutil.copyfile(cacerts, bundle / 'cacerts.esl')

# Windows batch files and text must use CRLF.
for source in sorted((options.kit / 'windows').rglob('*')):
    if source.is_file():
        target = bundle / source.relative_to(options.kit / 'windows')
        target.parent.mkdir(parents=True, exist_ok=True)
        text = source.read_text(encoding='utf-8').replace('\r\n', '\n')
        target.write_bytes(text.replace('\n', '\r\n').encode('utf-8'))

shutil.copytree(project / 'licenses', bundle / 'licenses')
for name in ('LICENSE', 'NOTICE.md', 'THIRD_PARTY_NOTICES.md', 'revisions.json'):
    shutil.copyfile(project / name, bundle / name)

lock = json.loads((project / 'revisions.json').read_text())
chromium = project.parents[1] / 'work/chromium-build/chromium'


def defines(path, pattern):
    return dict(re.findall(pattern, path.read_text())) if path.is_file() else {}


version = defines(chromium / 'chrome/VERSION', r'(\w+)=(\d+)')
v8 = defines(chromium / 'v8/include/v8-version.h', r'#define V8_(\w+) (\d+)')
skia = defines(chromium / 'third_party/skia/include/core/SkMilestone.h', r'#define SK_(MILESTONE) (\d+)')
lines = [
    'UEFI Browser build record',
    'Repository commit : ' + output('git', '-C', str(project), 'log', '-1', '--format=%H (%ci)'),
    'Chromium / Blink  : ' + '.'.join(version.get(k, '?') for k in ('MAJOR', 'MINOR', 'BUILD', 'PATCH'))
    + ' @ ' + lock['chromium'],
    'V8                : ' + '.'.join(v8.get(k, '?') for k in ('MAJOR_VERSION', 'MINOR_VERSION', 'BUILD_NUMBER', 'PATCH_LEVEL'))
    + ' @ ' + lock['v8'],
    'Skia              : m' + skia.get('MILESTONE', '?') + ' @ ' + lock['skia'],
    'EDK II drivers    : edk2-stable202608 @ ' + lock['edk2'] + ' (embedded in BOOTX64.EFI)',
    'OVMF firmware     : ' + output('dpkg-query', '-W', '-f', '${Version}', 'ovmf') + ' (Debian package)',
    'Clang             : ' + output('clang', '--version').split('\n')[0],
    'LLD               : ' + output('ld.lld', '--version').split('\n')[0],
    'Ninja             : ' + output('ninja', '--version'),
    'QEMU (build host) : ' + output('qemu-system-x86_64', '--version').split('\n')[0],
]
smoke = options.smoke
if smoke and (smoke / 'smoke-result.txt').is_file():
    lines.append('Headless boot     : ' + (smoke / 'smoke-result.txt').read_text().split('\n')[0])
    for name in ('serial.log', 'screen.png'):
        if (smoke / name).is_file():
            (bundle / 'build-evidence').mkdir(exist_ok=True)
            shutil.copyfile(smoke / name, bundle / 'build-evidence' / name)
else:
    lines.append('Headless boot     : NOT RUN')
(bundle / 'VERSIONS.txt').write_bytes(('\r\n'.join(lines) + '\r\n').encode())

files = sorted(path for path in bundle.rglob('*') if path.is_file())
(bundle / 'SHA256SUMS.txt').write_bytes(''.join(
    f'{digest(path)}  {path.relative_to(bundle).as_posix()}\r\n' for path in files).encode())
archive = bundle.parent / (bundle.name + '.zip')
with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED, compresslevel=6) as package:
    for path in sorted(bundle.rglob('*')):
        if path.is_file():
            package.write(path, Path(bundle.name) / path.relative_to(bundle))
(bundle.parent / 'SHA256SUMS.txt').write_text(
    f'{digest(archive)}  {archive.name}\n' + (bundle / 'SHA256SUMS.txt').read_text())
print('\n'.join(lines))
print(f'Bundle: {archive} ({archive.stat().st_size / 1e6:.1f} MB)')
