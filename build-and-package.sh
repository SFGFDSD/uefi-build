#!/usr/bin/env bash
# One-click build of TomoriLab/UEFI-Browser and packaging of a Windows QEMU bundle.
#
# Run as root inside a debian:sid container, for example on a cloud host:
#   docker run --rm -it -v "$PWD":/kit -v /data/uefi:/data debian:sid-20261005-slim \
#     bash -c 'WORKSPACE=/data/ws OUTPUT=/data/out /kit/build-and-package.sh'
#
# Stages (default: all): preflight deps sources prebuild hostdeps build smoke package
#   STAGES="smoke package" ./build-and-package.sh
set -euo pipefail

KIT=$(cd -- "$(dirname -- "$0")" && pwd)
WORKSPACE=${WORKSPACE:-$HOME/uefi-ws}
OUTPUT=${OUTPUT:-$WORKSPACE/dist}
REPO_URL=${REPO_URL:-https://github.com/TomoriLab/UEFI-Browser}
REPO_COMMIT=${REPO_COMMIT:-4a1a0006cd549c2a65c4dc57486247e9811e4bfa}
# Snapshot that carries the author's validated stack:
# Clang/LLD 23.1.3, Ninja 1.13.2, QEMU 11.1.2+ds-3, OVMF 2026.08+ds-2.
SNAPSHOT=${SNAPSHOT:-20261022T000000Z}
STAGES=${STAGES:-preflight deps sources prebuild hostdeps build smoke package}

# The repository hard-codes <workspace>/outputs/chromium-uefi in config/*.gn.
# Any other checkout path fails to find the musl/uapi headers.
PROJECT="$WORKSPACE/outputs/chromium-uefi"
WORK="$WORKSPACE/work"
CHROMIUM="$WORK/chromium-build/chromium"
LOGS="$WORKSPACE/logs"

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

mem_gib() { awk '/^(MemTotal|SwapTotal):/{s+=$2} END{printf "%d", s/1048576}' /proc/meminfo; }

# About 2 GiB of RAM+swap per compile job; two jobs are reserved for the system.
auto_jobs() {
  local cpus by_mem
  cpus=$(nproc)
  by_mem=$(( ($(mem_gib) - 4) / 2 ))
  (( by_mem < 1 )) && by_mem=1
  (( by_mem < cpus )) && echo "$by_mem" || echo "$cpus"
}
export JOBS=${JOBS:-$(auto_jobs)}
# Show Python progress immediately in piped CI logs.
export PYTHONUNBUFFERED=1
# Japanese input (Mozc) is optional upstream and needs a separate Bazel build.
export ENABLE_MOZC=${ENABLE_MOZC:-0}

stage_preflight() {
  say "Preflight"
  mkdir -p "$WORKSPACE" "$LOGS"
  local cpus mem disk
  cpus=$(nproc)
  mem=$(mem_gib)
  disk=$(df -BG --output=avail "$WORKSPACE" | tail -1 | tr -dc 0-9)
  printf 'CPUs=%s  RAM+Swap=%sGiB  FreeDisk=%sGB  JOBS=%s\n' "$cpus" "$mem" "$disk" "$JOBS"
  local bad=0
  (( cpus >= 4 )) || { echo "Need >= 4 CPUs (8+ recommended)."; bad=1; }
  (( mem >= 23 )) || { echo "Need >= 24 GB RAM+swap (16 GB RAM + 16 GB swap works as a floor)."; bad=1; }
  (( disk >= 80 )) || { echo "Need >= 80 GB free in $WORKSPACE."; bad=1; }
  if (( bad )) && [[ ${FORCE:-0} != 1 ]]; then die "Preflight failed. Use FORCE=1 to override."; fi
}

stage_deps() {
  say "Install pinned toolchain from snapshot.debian.org/$SNAPSHOT"
  [[ $(id -u) == 0 ]] || die "deps stage needs root. Use a debian:sid container (see header)."
  grep -q '^ID=debian' /etc/os-release || die "deps stage supports Debian sid containers only."
  rm -f /etc/apt/sources.list
  mkdir -p /etc/apt/sources.list.d
  cat > /etc/apt/sources.list.d/debian.sources <<EOF
Types: deb
URIs: http://snapshot.debian.org/archive/debian/$SNAPSHOT
Suites: sid
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.pgp
Check-Valid-Until: no
EOF
  echo 'Acquire::Retries "8";' > /etc/apt/apt.conf.d/80retries
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl git python3 xz-utils bzip2 zip unzip rsync patch file \
    build-essential gcc g++ make nasm uuid-dev pkg-config gperf bison flex \
    clang-23 clang-format-23 lld-23 llvm-23 libclang-rt-23-dev ninja-build linux-libc-dev \
    libglib2.0-dev libnss3-dev libdrm-dev libexpat1-dev zlib1g-dev \
    qemu-system-x86 ovmf \
    libpango1.0-dev libcairo2-dev libfontconfig-dev libfreetype-dev libharfbuzz-dev libxkbcommon-dev \
    libdbus-1-dev libgbm-dev libudev-dev libasound2-dev libpulse-dev libcups2-dev libpci-dev \
    libatk1.0-dev libatk-bridge2.0-dev libatspi2.0-dev libgtk-3-dev libx11-dev libx11-xcb-dev \
    libxcb1-dev libxcomposite-dev libxdamage-dev libxext-dev libxfixes-dev libxi-dev libxrandr-dev \
    libxrender-dev libxtst-dev libxshmfence-dev libva-dev libjpeg-dev libpng-dev libwebp-dev \
    libxml2-dev libxslt1-dev libffi-dev libelf-dev libssl-dev libkrb5-dev libevdev-dev libwayland-dev
  # A restored workspace is owned by the runner user, not by root in this container.
  git config --global --add safe.directory '*'
  # The scripts call unversioned names, and GN uses clang_base_path=/usr.
  local tool
  for tool in clang clang++ ld.lld lld-link llvm-ar llvm-ranlib llvm-nm \
              llvm-objdump llvm-objcopy llvm-readobj llvm-readelf llvm-strip; do
    ln -sfn "/usr/lib/llvm-23/bin/$tool" "/usr/bin/$tool"
  done
  clang --version | head -1
}

stage_sources() {
  say "Clone $REPO_URL @ $REPO_COMMIT into $PROJECT"
  mkdir -p "$WORKSPACE/outputs" "$WORK" "$LOGS"
  [[ -d "$PROJECT/.git" ]] || git clone "$REPO_URL" "$PROJECT"
  git -C "$PROJECT" checkout -q --detach "$REPO_COMMIT"
}

stage_prebuild() {
  cd "$PROJECT"
  mkdir -p build validation
  # build-blink.sh assumes three things that a clean clone does not have.
  say "prepare.py (downloads tools/gn, which prepare-blink.py expects)"
  python3 prepare.py 2>&1 | tee "$LOGS/prepare.log"
  # musl.libc.org is not always reachable; try mirrors, verify the pinned hash.
  local tarball="$WORK/chromium-build/musl-1.2.5.tar.gz" url
  local want=a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4
  for url in https://musl.libc.org/releases/musl-1.2.5.tar.gz \
             https://distfiles.macports.org/musl/musl-1.2.5.tar.gz \
             https://sources.openwrt.org/musl-1.2.5.tar.gz; do
    echo "$want  $tarball" | sha256sum -c --status 2>/dev/null && break
    curl -fL --connect-timeout 20 --max-time 120 -o "$tarball" "$url" || rm -f "$tarball"
  done
  echo "$want  $tarball" | sha256sum -c --quiet || die "Could not download musl 1.2.5."
  say "build-musl.sh baseline (generates musl headers used by Blink GN config)"
  JOBS="$JOBS" ./build-musl.sh 2>&1 | tee "$LOGS/musl-baseline.log"
  say "uapi header links (normally created only by build-v8-musl.sh)"
  mkdir -p build/musl/uapi
  ln -sfn /usr/include/linux build/musl/uapi/linux
  ln -sfn /usr/include/asm-generic build/musl/uapi/asm-generic
  ln -sfn /usr/include/x86_64-linux-gnu/asm build/musl/uapi/asm
}

# Download a pinned artifact and verify it. Hashes come from Chromium DEPS
# at the pinned revision (esbuild: computed from the pinned CIPD version).
fetch() {
  local url=$1 sha=$2 out=$3
  [[ -f $out ]] && echo "$sha  $out" | sha256sum -c --quiet 2>/dev/null && return 0
  curl -fL --retry 5 -o "$out" "$url"
  echo "$sha  $out" | sha256sum -c --quiet
}

stage_hostdeps() {
  cd "$PROJECT"
  say "Resolve Chromium sources (sparse checkout + pinned git dependencies)"
  # prepare-blink.py reads chrome/VERSION, which its sparse checkout omits.
  ./fetch-blink.sh
  mkdir -p "$CHROMIUM/chrome"
  git -C "$CHROMIUM" show HEAD:chrome/VERSION > "$CHROMIUM/chrome/VERSION"
  # The patches also touch directories outside the initial sparse checkout.
  cat patches/blink-build.patch patches/blink-devtools.patch patches/blink-opus-service.patch \
      patches/mozc-protobuf-build.patch patches/mozc-abseil-build.patch patches/mozc-entropy.patch |
    awk '/^--- a\//{sub("^a/","",$2); print $2}' | xargs -n1 dirname | grep -vx '\.' | sort -u |
    xargs git -C "$CHROMIUM" sparse-checkout add --skip-checks
  # prepare-blink.py also writes generated headers into these directories.
  git -C "$CHROMIUM" sparse-checkout add --skip-checks skia/ext gpu/webgpu
  # Fetch known inputs in one batch; discovering them one at a time takes hours.
  say "Preload Chromium directories"
  git -C "$CHROMIUM" sparse-checkout add --skip-checks \
    base \
    build \
    cc \
    chrome/common \
    chromeos/components/libsegmentation \
    components \
    content \
    crypto \
    device \
    extensions/buildflags \
    gin \
    google_apis \
    gpu \
    ipc \
    media \
    mojo \
    net \
    pdf \
    printing \
    remoting \
    sandbox \
    services \
    skia \
    sql \
    storage \
    testing \
    third_party/boringssl \
    third_party/brotli \
    third_party/ced \
    third_party/cld_3/src/src \
    third_party/closure_compiler \
    third_party/cpuinfo \
    third_party/crabbyavif \
    third_party/crc32c \
    third_party/d3 \
    third_party/dav1d \
    third_party/devtools-frontend/src \
    third_party/dragonbox \
    third_party/eigen3 \
    third_party/emoji-segmenter \
    third_party/farmhash \
    third_party/fast_float \
    third_party/fdlibm \
    third_party/federated_compute \
    third_party/ffmpeg \
    third_party/fft2d \
    third_party/flac \
    third_party/flatbuffers \
    third_party/fp16 \
    third_party/freetype \
    third_party/fxdiv \
    third_party/gemmlowp \
    third_party/harfbuzz \
    third_party/highway \
    third_party/iamf_tools \
    third_party/icu \
    third_party/inspector_protocol \
    third_party/ipcz/src \
    third_party/jinja2 \
    third_party/jni_zero \
    third_party/khronos \
    third_party/leveldatabase \
    third_party/libaom \
    third_party/libdrm \
    third_party/libgav1 \
    third_party/libjpeg_turbo \
    third_party/libphonenumber \
    third_party/libprotobuf-mutator \
    third_party/libsrtp \
    third_party/libsync \
    third_party/liburlpattern \
    third_party/libvpx \
    third_party/libwebm \
    third_party/libwebp \
    third_party/libxml \
    third_party/libxslt \
    third_party/libyuv \
    third_party/libzip \
    third_party/lit/v3_0 \
    third_party/litert \
    third_party/llvm-libc \
    third_party/lottie \
    third_party/markupsafe \
    third_party/material_color_utilities \
    third_party/mediapipe \
    third_party/metrics_proto \
    third_party/ml_dtypes \
    third_party/modp_b64 \
    third_party/nasm \
    third_party/neon_2_sse \
    third_party/node \
    third_party/oak \
    third_party/one_euro_filter \
    third_party/opus \
    third_party/ots \
    third_party/pdfium \
    third_party/perfetto/gn \
    third_party/pffft \
    third_party/ply \
    third_party/polymer/v3_0 \
    third_party/protobuf-javascript \
    third_party/pthreadpool \
    third_party/rapidhash \
    third_party/re2 \
    third_party/rnnoise \
    third_party/rust \
    third_party/rust-toolchain \
    third_party/ruy \
    third_party/search_engines_data \
    third_party/sframe \
    third_party/simdutf \
    third_party/skia/gn \
    third_party/smhasher \
    third_party/snappy \
    third_party/spirv-headers/src \
    third_party/spirv-tools/src \
    third_party/sqlite \
    third_party/tensorflow-text \
    third_party/tflite \
    third_party/tflite_support \
    third_party/typescript \
    third_party/utf \
    third_party/vulkan-headers/src \
    third_party/vulkan-loader/src \
    third_party/vulkan_memory_allocator \
    third_party/webrtc \
    third_party/webrtc_overrides \
    third_party/widevine/cdm \
    third_party/woff2 \
    third_party/wuffs \
    third_party/xnnpack \
    third_party/zlib/google \
    third_party/zstd \
    tools/code_coverage/js_source_maps/create_js_source_maps \
    tools/code_coverage/js_source_maps/merge_js_source_maps \
    tools/generate_stubs \
    tools/grit \
    tools/gritsettings \
    tools/ipc_fuzzer \
    tools/json_schema_compiler \
    tools/json_to_struct \
    tools/metrics \
    tools/polymer \
    tools/typescript \
    tools/v8_context_snapshot \
    ui \
    url \
    v8
  df -h "$CHROMIUM"
  sed -i 's/^for attempt in range(100):$/for attempt in range(1000):/' prepare-blink.py
  # The resolver stops after 100 missing inputs; a clean checkout may need another pass.
  local pass
  for pass in 1 2 3; do
    python3 prepare-blink.py --firmware --resolve-inputs 2>&1 | tee "$LOGS/prepare-blink.log" && break
    grep -q 'Dependency preparation limit reached' "$LOGS/prepare-blink.log" && (( pass < 3 )) ||
      die "prepare-blink.py failed; see $LOGS/prepare-blink.log"
  done

  # Node, node_modules and esbuild are GCS/CIPD dependencies. The repository's
  # resolver handles git submodules only, so fetch them here.
  say "Fetch Node, node_modules, esbuild"
  local cache="$WORK/hostdeps"
  mkdir -p "$cache"
  git -C "$CHROMIUM" sparse-checkout add --skip-checks third_party/node
  fetch https://storage.googleapis.com/chromium-nodejs/744e6926ffdd4a4fb2080ae2b9ce4575490261e7 \
    bdea62a6857735d62165ec97242d79a693564c72d551890c4d009d2355abf14c "$cache/node.tgz"
  mkdir -p "$CHROMIUM/third_party/node/linux"
  tar -xzf "$cache/node.tgz" -C "$CHROMIUM/third_party/node/linux"
  fetch https://storage.googleapis.com/chromium-nodejs/8b170cc9b6a9725b4082b7b2255ca797bc80ea5f \
    5b5e38c58094ee898b1eceb29df7d3a2a2e6b07add6a05b4c554eef0dfb56465 "$cache/node_modules.tgz"
  mkdir -p "$CHROMIUM/third_party/node/node_modules"
  tar -xzf "$cache/node_modules.tgz" -C "$CHROMIUM/third_party/node/node_modules"
  fetch 'https://chrome-infra-packages.appspot.com/dl/infra/3pp/tools/esbuild/linux-amd64/+/version:3@0.28.2.chromium.2' \
    784005c61a32e54c03514434e95e00816ad293fdaf88bd52f7b3bc916183bd08 "$cache/esbuild.zip"
  local devtools="$CHROMIUM/third_party/devtools-frontend/src"
  if [[ -d $devtools ]]; then
    mkdir -p "$devtools/third_party/esbuild"
    unzip -qo "$cache/esbuild.zip" esbuild -d "$devtools/third_party/esbuild"
    chmod +x "$devtools/third_party/esbuild/esbuild"
  else
    echo "WARNING: devtools-frontend not checked out yet; rerun STAGES='hostdeps build' if ninja asks for esbuild."
  fi
  mkdir -p "$CHROMIUM/third_party/gperf/cipd/bin"
  ln -sfn "$(command -v gperf)" "$CHROMIUM/third_party/gperf/cipd/bin/gperf"
  touch "$WORKSPACE/.hostdeps-done"
}

# GN only reports missing build files. Fetch every missing source file the
# ninja graph refers to in one pass, before compiling.
restore_sources() {
  say "Restore missing source inputs"
  # Prebuilt tools that DEPS ships through CIPD or GCS instead of git.
  local ts="$CHROMIUM/third_party/typescript/linux-amd64/src"
  mkdir -p "$WORK/hostdeps" "$ts" "$CHROMIUM/buildtools/linux64-format"
  fetch 'https://chrome-infra-packages.appspot.com/dl/chromium/third_party/typescript/linux-amd64/+/version:2@7.0.2' \
    848c8198d586273d0cd6f21c66d52510c27bdecd03954d9acc5a0c95894a0a71 "$WORK/hostdeps/typescript.zip"
  [[ -x $ts/lib/tsc ]] || { unzip -qo "$WORK/hostdeps/typescript.zip" -d "$ts"; chmod +x "$ts/lib/tsc"; }
  ln -sfn /usr/lib/llvm-23/bin/clang-format "$CHROMIUM/buildtools/linux64-format/clang-format"
  python3 prepare-blink.py --firmware --resolve-inputs > "$LOGS/prepare-again.log" 2>&1 ||
    { tail -40 "$LOGS/prepare-again.log"; die "prepare-blink.py failed"; }
  python3 - "$CHROMIUM" <<'PY'
import configparser, os, pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1])
build = root / 'out/uefi-blink-native'
def git(*args, cwd=root, **kw):
    return subprocess.run(['git', '-C', str(cwd), *args], **kw)
modules = configparser.ConfigParser()
modules.read(root / '.gitmodules')
urls = {modules[s]['path']: modules[s]['url'] for s in modules.sections()}
links, tracked = {}, set()
for entry in git('ls-tree', '-rz', 'HEAD', stdout=subprocess.PIPE, check=True).stdout.split(b'\0'):
    if not entry:
        continue
    meta, name = entry.split(b'\t', 1)
    name = name.decode()
    if meta.startswith(b'160000'):
        links[name] = meta.split()[2].decode()
    else:
        tracked.add(name)
inputs = subprocess.run(['ninja', '-C', str(build), '-t', 'inputs', 'third_party/blink/uefi:browser'],
                        stdout=subprocess.PIPE, text=True, check=True).stdout.split('\n')
missing = [os.path.normpath(p[6:]) for p in inputs if p.startswith('../../') and not (build / p).exists()]
deps, dirs, unknown = set(), set(), []
for name in missing:
    dep = next((d for d in links if name.startswith(d + '/')), None)
    if dep:
        deps.add(dep)
    elif name in tracked:
        parts = name.split('/')
        if parts[0] == 'third_party' and len(parts) > 2 and parts[1] != 'blink':
            dirs.add('/'.join(parts[:2]))
        elif len(parts) > 1:
            dirs.add('/'.join(parts[:-1]))
    else:
        unknown.append(name)
print(f'missing={len(missing)} dependencies={len(deps)} directories={len(dirs)}', flush=True)
if dirs:
    git('sparse-checkout', 'add', '--skip-checks', *sorted(dirs), check=True)
for dep in sorted(deps):
    target = root / dep
    if (target / '.git').exists() or dep not in urls:
        print('Not restorable here: ' + dep)
        continue
    print('Fetching ' + dep, flush=True)
    target.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, GIT_LFS_SKIP_SMUDGE='1')
    for args in (['init', '-q'], ['remote', 'add', 'origin', urls[dep]],
                 ['fetch', '-q', '--depth=1', 'origin', links[dep]], ['checkout', '-q', '--detach', 'FETCH_HEAD']):
        git(*args, cwd=target, env=env, check=True)
for name in unknown[:40]:
    print('Still unknown: ' + name)

# Header-only dependencies are never ninja inputs: collect every source path the
# compile commands mention (include directories) and restore those as well.
import re
dirs_tracked = set()
for name in list(tracked) + list(links):
    parts = name.split('/')
    for i in range(1, len(parts)):
        dirs_tracked.add('/'.join(parts[:i]))
refs = set()
proc = subprocess.Popen(['ninja', '-C', str(build), '-t', 'commands', 'third_party/blink/uefi:browser'],
                        stdout=subprocess.PIPE, text=True, errors='replace')
pattern = re.compile(r'\.\./\.\./([A-Za-z0-9_+./-]+)')
for line in proc.stdout:
    refs.update(pattern.findall(line))
proc.wait()
deps, dirs = set(), set()
for ref in {os.path.normpath(r) for r in refs}:
    dep = next((d for d in links if ref == d or ref.startswith(d + '/')), None)
    if dep:
        target = root / dep
        if dep in urls and not (target / '.git').exists() and not (target.exists() and any(target.iterdir())):
            deps.add(dep)
    elif ref in dirs_tracked and ref not in ('.', 'third_party', 'third_party/blink') and not (root / ref).exists():
        dirs.add(ref)
# Headers included by root-relative path, invisible to the two scans above.
for dep in ('third_party/googletest/src', 'third_party/lss', 'media/cdm/api'):
    if not (root / dep / '.git').exists():
        deps.add(dep)
# Also look for such includes next to the sources that will be compiled.
extra = set()
include = re.compile(rb'#include\s+["<](third_party/[^">]+)[">]')
folders = {os.path.dirname(os.path.normpath(p[6:])) for p in inputs
           if p.startswith('../../') and p.endswith(('.cc', '.cpp', '.c', '.h'))}
for folder in folders:
    if not (root / folder).is_dir():
        continue
    for entry in os.scandir(root / folder):
        if entry.is_file() and entry.name.endswith(('.cc', '.cpp', '.c', '.h')):
            for found in include.findall(pathlib.Path(entry.path).read_bytes()):
                header = found.decode(errors='replace')
                dep = next((d for d in links if header.startswith(d + '/')), None)
                if dep in urls and not (root / dep / '.git').exists():
                    extra.add(dep)
extra -= deps
print(f'referenced: dependencies={len(deps)} directories={len(dirs)}', flush=True)
if dirs:
    git('sparse-checkout', 'add', '--skip-checks', *sorted(dirs), check=True)
for dep in sorted(deps | extra):
    target = root / dep
    if (target / '.git').exists() or (target.exists() and any(target.iterdir())):
        continue
    print('Fetching ' + dep, flush=True)
    target.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, GIT_LFS_SKIP_SMUDGE='1')
    for args in (['init', '-q'], ['remote', 'add', 'origin', urls[dep]],
                 ['fetch', '-q', '--depth=1', 'origin', links[dep]], ['checkout', '-q', '--detach', 'FETCH_HEAD']):
        # Guessed includes may sit behind disabled features: never fail on those.
        if git(*args, cwd=target, env=env, check=dep in deps).returncode:
            subprocess.run(['rm', '-rf', str(target)])
            break
PY
  df -h "$CHROMIUM"
}

# For "'x/y.h' file not found": check out tracked Chromium directories that hold it.
heal_headers() {
  python3 - "$CHROMIUM" validation/blink-native-library-build.log <<'PY'
import pathlib, re, subprocess, sys
root = pathlib.Path(sys.argv[1])
wanted = set(re.findall(r"fatal error: '([^']+)' file not found", pathlib.Path(sys.argv[2]).read_text(errors='replace')))
if not wanted:
    raise SystemExit(1)
files = subprocess.check_output(['git', '-C', str(root), 'ls-tree', '-r', '--name-only', 'HEAD'], text=True, errors='replace').split('\n')
dirs = set()
for name in files:
    for header in wanted:
        if (name == header or name.endswith('/' + header)) and not (root / name).exists() and '/' in name:
            dirs.add(name.rsplit('/', 1)[0])
if not dirs or len(dirs) > 60:
    raise SystemExit(1)
print('Restoring header directories:', *sorted(dirs))
subprocess.run(['git', '-C', str(root), 'sparse-checkout', 'add', '--skip-checks', *sorted(dirs)], check=True)
PY
}

stage_build() {
  cd "$PROJECT"
  # Upstream bug: without --force, "patch --batch --reverse" succeeds on an
  # unpatched tree, so the Dawn, SwiftShader and ANGLE patches were never applied.
  sed -i "s/\['patch', '--batch', '--silent', '--dry-run', '--reverse',$/['patch', '--batch', '--force', '--silent', '--dry-run', '--reverse',/" prepare-blink.py
  restore_sources
  sed -i "s/^command = \['ninja', '-C', str(build), '-j'/command = ['ninja', '-C', str(build), '-k30', '-j'/" build-blink-libraries.py
  say "build-blink.sh with JOBS=$JOBS (hours; log: $LOGS/build-blink.log)"
  local attempt
  for attempt in 1 2 3 4; do
    JOBS="$JOBS" ./build-blink.sh 2>&1 | tee "$LOGS/build-blink.log" && break
    (( attempt < 4 )) && heal_headers && continue
    echo "---- compile errors ----"
    grep -E '^FAILED|error:' validation/blink-native-library-build.log | cut -c1-300 | head -80 || true
    echo "---- last lines of the native library log ----"
    tail -30 validation/blink-native-library-build.log | cut -c1-300 || true
    die "Build failed."
  done
  sha256sum build/blink/esp/EFI/BOOT/BOOTX64.EFI
}

stage_smoke() {
  cd "$PROJECT"
  say "Headless boot test of the packaged disk image (TCG unless /dev/kvm is usable)"
  local temp="$WORKSPACE/smoke"
  rm -rf "$temp"; mkdir -p "$temp"
  python3 tests/fat-image.py "$temp/disk.img" --application build/blink/esp/EFI/BOOT/BOOTX64.EFI
  cp /usr/share/OVMF/OVMF_VARS_4M.fd "$temp/vars.fd"
  python3 "$KIT/smoke_test.py" --disk "$temp/disk.img" --vars "$temp/vars.fd" \
    --cacerts build/ca.esl --out "$temp"
}

stage_package() {
  cd "$PROJECT"
  say "Package Windows bundle into $OUTPUT"
  python3 "$KIT/make_bundle.py" --project "$PROJECT" --kit "$KIT" --output "$OUTPUT" \
    --efi build/blink/esp/EFI/BOOT/BOOTX64.EFI --cacerts build/ca.esl \
    --smoke "$WORKSPACE/smoke"
}

for stage in $STAGES; do
  # A restored CI cache already holds the prepared sources; go straight to the build.
  if [[ $stage == prebuild || $stage == hostdeps ]] && [[ -f $WORKSPACE/.hostdeps-done ]]; then
    say "Skip $stage (restored workspace)"; continue
  fi
  "stage_$stage"
done
say "Done"
