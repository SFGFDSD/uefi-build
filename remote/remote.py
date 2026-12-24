"""Drive the browser in QEMU from commands on the remote-cmd branch; publish screenshots to remote-shots."""
import array, base64, json, os, socket, subprocess, time, wave

repo = os.environ['GITHUB_REPOSITORY']
os.chdir('bundle')
command = ['qemu-system-x86_64', '-machine', 'q35', '-accel', 'kvm', '-m', '4096', '-smp', '4',
    '-drive', 'if=pflash,format=raw,readonly=on,file=OVMF_CODE_4M.fd',
    '-drive', 'if=pflash,format=raw,file=OVMF_VARS_4M.fd',
    '-drive', 'format=raw,file=profile-disk.img',
    '-device', 'virtio-mouse-pci', '-device', 'virtio-rng-pci',
    '-netdev', 'user,id=network', '-device', 'virtio-net-pci,netdev=network,romfile=',
    '-fw_cfg', 'name=etc/edk2/https/cacerts,file=cacerts.esl',
    '-audiodev', 'wav,id=audio,path=audio.wav', '-device', 'AC97,audiodev=audio',
    '-display', 'none', '-serial', 'file:serial.log', '-no-reboot',
    '-qmp', 'unix:/tmp/qmp,server=on,wait=off']
process = stream = None
position = [0, 0]
audio_offset = 44

def qmp(name, **arguments):
    stream.write((json.dumps({'execute': name, 'arguments': arguments}) + '\n').encode())
    while True:
        reply = json.loads(stream.readline())
        if 'error' in reply:
            raise RuntimeError(reply['error'])
        if 'return' in reply:
            return reply['return']

def serial():
    return open('serial.log', errors='replace').read() if os.path.exists('serial.log') else ''

def events(*items):
    qmp('input-send-event', events=list(items))
    time.sleep(0.06)

def rel(dx, dy):
    events({'type': 'rel', 'data': {'axis': 'x', 'value': dx}}, {'type': 'rel', 'data': {'axis': 'y', 'value': dy}})

def move(x, y):
    # Pin the pointer to the top left corner first so the position is exact.
    for _ in range(16):
        rel(-100, -100)
    position[:] = [0, 0]
    while position != [x, y]:
        dx = max(-100, min(100, x - position[0]))
        dy = max(-100, min(100, y - position[1]))
        rel(dx, dy)
        position[0] += dx
        position[1] += dy

def button(name):
    for down in (True, False):
        events({'type': 'btn', 'data': {'button': name, 'down': down}})

def boot():
    global process, stream, audio_offset
    if process:
        process.kill(); process.wait()
    for name in ('serial.log', 'audio.wav', '/tmp/qmp'):
        if os.path.exists(name):
            os.remove(name)
    process = subprocess.Popen(command)
    control = socket.socket(socket.AF_UNIX)
    for _ in range(100):
        try:
            control.connect('/tmp/qmp'); break
        except OSError:
            time.sleep(0.1)
    stream = control.makefile('rwb', buffering=0)
    stream.readline()
    qmp('qmp_capabilities')
    audio_offset = 44
    deadline = time.monotonic() + 180
    while 'first raster frame copied to GOP' not in serial() and time.monotonic() < deadline:
        time.sleep(1)
    time.sleep(4)

KEYS = {' ': 'spc', '.': 'dot', '/': 'slash', '-': 'minus', '=': 'equal', ';': 'semicolon', ',': 'comma',
        "'": 'apostrophe', '[': 'bracket_left', ']': 'bracket_right', '\\': 'backslash'}
SHIFTED = {':': 'semicolon', '?': 'slash', '&': '7', '_': 'minus', '#': '3', '%': '5', '+': 'equal', '!': '1', '@': '2'}

def key(names):
    qmp('send-key', keys=[{'type': 'qcode', 'data': n} for n in names])
    time.sleep(0.08)

def type_text(text):
    for c in text:
        if c.isupper():
            key(['shift', c.lower()])
        elif c.isalnum():
            key([c])
        elif c in SHIFTED:
            key(['shift', SHIFTED[c]])
        else:
            key([KEYS[c]])

def publish(path, data, message):
    body = json.dumps({'message': message, 'branch': 'remote-shots', 'content': base64.b64encode(data).decode()})
    subprocess.run(['gh', 'api', '-X', 'PUT', f'repos/{repo}/contents/{path}', '--input', '-'],
                   input=body, text=True, stdout=subprocess.DEVNULL)

def audio_report():
    global audio_offset
    if not os.path.exists('audio.wav'):
        return 'no audio file'
    data = open('audio.wav', 'rb').read()[audio_offset:]
    audio_offset += len(data) // 4 * 4
    samples = array.array('h', data[:len(data) // 2 * 2])
    loud = sum(1 for s in samples if abs(s) > 200)
    return f'new_seconds={len(samples) / 88200:.1f} audible_seconds={loud / 88200:.1f} peak={max(map(abs, samples), default=0)}'

def act(seq, step, report):
    kind, value = next(iter(step.items()))
    if kind == 'key':
        key(value)
    elif kind == 'type':
        type_text(value)
    elif kind == 'url':
        key(['ctrl', 'l']); time.sleep(0.5); key(['ctrl', 'a']); type_text(value); key(['ret'])
    elif kind in ('click', 'dblclick'):
        move(*value); button('left')
        if kind == 'dblclick':
            button('left')
    elif kind == 'rclick':
        move(*value); button('right')
    elif kind == 'move':
        move(*value)
    elif kind == 'wheel':
        for _ in range(abs(value)):
            button('wheel-down' if value > 0 else 'wheel-up'); time.sleep(0.15)
    elif kind == 'sleep':
        time.sleep(value)
    elif kind == 'reboot':
        boot()
    elif kind == 'audio':
        report.append('audio ' + value + ': ' + audio_report())
    elif kind == 'shot':
        qmp('screendump', filename=os.path.abspath('shot.png'), format='png')
        publish(f'{seq:03d}-{value}.png', open('shot.png', 'rb').read(), value)

boot()
done, started = 0, time.monotonic()
publish('ready-' + os.environ['GITHUB_RUN_ID'], b'ready', 'ready')
while time.monotonic() - started < 3 * 3600:
    out = subprocess.run(['gh', 'api', '-H', 'Accept: application/vnd.github.raw',
                          f'repos/{repo}/contents/cmd.json?ref=remote-cmd'], capture_output=True, text=True).stdout
    try:
        batch = json.loads(out)
        seq, steps = batch['seq'], batch['steps']
    except (ValueError, KeyError):
        seq, steps = 0, []
    if seq <= done:
        time.sleep(5); continue
    done = seq
    if steps == ['quit']:
        break
    report = []
    for step in steps:
        try:
            act(seq, step, report)
        except Exception as error:
            report.append(f'error in {step}: {error}')
    report.append('qemu_exit=' + str(process.poll()))
    report.append('--- serial tail ---')
    report += serial().splitlines()[-60:]
    publish(f'{seq:03d}-report.txt', '\n'.join(report).encode(), 'report')
process.kill()
