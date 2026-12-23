#!/usr/bin/env python3
"""Headless OVMF boot test: wait for serial markers, take screenshots, exit with F12."""
import argparse
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

BROWSER_MARKERS = [
    'POST complete',
    'BLINK: non-composited main frame created',
    'BLINK: main document load finished',
    'BLINK: main frame stopped loading',
    'BLINK: first raster frame copied to GOP',
]
BAD = ['FAIL:', 'Exception Type', 'RENDERER: stopped status=', 'Fatal process out of memory']

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--disk', required=True, type=Path)
parser.add_argument('--vars', required=True, type=Path)
parser.add_argument('--cacerts', required=True, type=Path)
parser.add_argument('--out', required=True, type=Path)
parser.add_argument('--code', default='/usr/share/OVMF/OVMF_CODE_4M.fd')
parser.add_argument('--memory', default='4096')
parser.add_argument('--timeout', type=int, default=900)
parser.add_argument('--marker', action='append', help='Replace the browser markers (for probe images).')
options = parser.parse_args()
options.out.mkdir(parents=True, exist_ok=True)
markers = options.marker or BROWSER_MARKERS
log = options.out / 'serial.log'
log.write_text('')

accel = 'kvm' if os.access('/dev/kvm', os.R_OK | os.W_OK) else 'tcg'
sockets = tempfile.TemporaryDirectory(dir='/tmp')
qmp_path = os.path.join(sockets.name, 'qmp')
# Same devices as windows/launch.bat, without a display window or host audio.
command = [
    'qemu-system-x86_64', '-name', 'UEFI BROWSER', '-machine', 'q35', '-accel', accel,
    '-m', options.memory, '-smp', '4',
    '-drive', f'if=pflash,format=raw,readonly=on,file={options.code}',
    '-drive', f'if=pflash,format=raw,file={options.vars}',
    '-drive', f'format=raw,file={options.disk}',
    '-device', 'virtio-mouse-pci', '-device', 'virtio-rng-pci',
    '-netdev', 'user,id=network', '-device', 'virtio-net-pci,netdev=network,romfile=',
    '-fw_cfg', f'name=etc/edk2/https/cacerts,file={options.cacerts}',
    '-audiodev', 'none,id=audio', '-device', 'AC97,audiodev=audio',
    '-display', 'none', '-serial', f'file:{log}', '-no-reboot',
    '-qmp', f'unix:{qmp_path},server=on,wait=off',
]
print('accel:', accel)
process = subprocess.Popen(command)


def serial():
    return log.read_text(errors='replace')


def wait(wanted, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        text = serial()
        if all(marker in text for marker in wanted):
            return
        found = [marker for marker in BAD if marker in text]
        if found or process.poll() is not None:
            raise RuntimeError(f'Boot failed ({found or process.returncode}):\n{text[-4000:]}')
        time.sleep(0.5)
    raise RuntimeError(f'Timeout waiting for {wanted}:\n{serial()[-4000:]}')


try:
    control = socket.socket(socket.AF_UNIX)
    for _ in range(100):
        try:
            control.connect(qmp_path)
            break
        except OSError:
            time.sleep(0.1)
    stream = control.makefile('rwb', buffering=0)
    stream.readline()

    def qmp(name, **arguments):
        stream.write((json.dumps({'execute': name, 'arguments': arguments}) + '\n').encode())
        while True:
            reply = json.loads(stream.readline())
            if 'error' in reply:
                raise RuntimeError(reply)
            if 'return' in reply:
                return reply['return']

    qmp('qmp_capabilities')
    started = time.monotonic()
    wait(markers, options.timeout)
    print(f'markers reached after {time.monotonic() - started:.1f}s')
    time.sleep(3)
    qmp('screendump', filename=str((options.out / 'screen.png').resolve()), format='png')
    if not options.marker:
        qmp('send-key', keys=[{'type': 'qcode', 'data': 'f12'}])
        wait(['Press any key'], 60)
        qmp('send-key', keys=[{'type': 'qcode', 'data': 'ret'}])
        wait(['PASS: EFI loader released payload, stack and TLS'], 60)
    (options.out / 'smoke-result.txt').write_text(
        f'PASS accel={accel}\n' + ''.join(marker + '\n' for marker in markers))
    print('SMOKE TEST PASS. Inspect', options.out / 'screen.png')
except Exception as error:
    print(error, file=sys.stderr)
    sys.exit(1)
finally:
    process.terminate()
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        process.kill()
    sockets.cleanup()
