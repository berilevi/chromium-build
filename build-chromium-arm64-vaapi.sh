#!/bin/bash
# Cross-build Chromium for arm64 with VA-API enabled, targeting Ubuntu 24.04 (glibc 2.39).
# Host: any x86_64 Linux with python3 curl tar xz-utils gzip unzip ninja-build pkg-config dpkg-dev binutils.
# Produces: $ROOT/chromium-vaapi_<ver>-<revision>_arm64.deb (plus .sha256)
#
#   sudo apt install -y python3 curl xz-utils gzip unzip ninja-build pkg-config dpkg-dev binutils
# Re-runnable: keeps $ROOT/src, so a failed run resumes where it stopped.
#   ./build-chromium-arm64-vaapi.sh                 # default pinned version
#   ./build-chromium-arm64-vaapi.sh latest          # latest Linux Stable release
#   ./build-chromium-arm64-vaapi.sh 152.0.xxxx.yy   # specific version
#   JOBS=$(nproc) LTO=0 ./build-chromium-arm64-vaapi.sh --clean latest
set -euo pipefail

DEFAULT_VER="159.0.8154.58"
FALLBACK_LIBDRM="2.4.125-1ubuntu0.1~24.04.2"  # noble-updates fallback if archive query fails

VER="${VER:-$DEFAULT_VER}"
NODE_VER="${NODE_VER:-}"                      # auto-detected from third_party/node/update_node_binaries
GO_VER="${GO_VER:-}"                          # auto-detected from third_party/dawn/DEPS
LIBDRM="${LIBDRM:-}"                          # auto-resolved from Ubuntu $UBUNTU_SUITE-updates
UBUNTU_SUITE="${UBUNTU_SUITE:-noble}"         # Ubuntu suite for libdrm packages
ROOT="${ROOT:-$PWD/chromium-build}"
JOBS="${JOBS:-$(nproc)}"
LTO="${LTO:-1}"
LOW_MEMORY_LTO="${LOW_MEMORY_LTO:-0}"
PGO="${PGO:-1}"                               # use the bundled profile (chrome/build/pgo_profiles)
PKG_REV="${PKG_REV:-1}"

CLEAN=0
DRY_RUN=0
CONFIGURE_ONLY=0
RESUME_BUILD=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS] [VERSION|latest]

Cross-build a Chromium arm64 .deb package with VA-API enabled and dynamic
libdrm/libgbm linkage for Ubuntu 24.04+.

Options:
  -v, --version <ver|latest>  Chromium version to build (default: $DEFAULT_VER)
      --clean                 Remove existing \$ROOT/src before downloading
      --dry-run               Resolve versions/settings and exit without building
      --configure-only        Prepare sources and check the Ninja build graph
      --resume-build          Compile and package a previously configured tree
  -h, --help                  Show this help message

Environment overrides:
  VER           Chromium version or "latest" (default: $DEFAULT_VER)
  NODE_VER      Node.js version, e.g. v24.12.0 (default: auto-detected from source)
  GO_VER        Go version, e.g. 1.25.0 (default: auto-detected from source)
  LIBDRM        Ubuntu libdrm package version (default: auto-resolved from $UBUNTU_SUITE-updates)
  UBUNTU_SUITE  Ubuntu release codename for libdrm lookup (default: noble)
  ROOT          Build workspace directory (default: \$PWD/chromium-build)
  JOBS          Parallel ninja jobs (default: \$(nproc))
  LTO           1=ThinLTO, 0=disable ThinLTO (default: 1)
  LOW_MEMORY_LTO 1=use one ThinLTO backend and linker thread (default: 0)
  PGO           1=use bundled PGO profile, 0=disable (default: 1)
  PKG_REV       Debian package revision suffix (default: 1)
  BUILD_TIMEOUT Optional GNU timeout duration for Ninja (e.g. 285m)
  GOOGLE_API_KEY / GOOGLE_DEFAULT_CLIENT_ID / GOOGLE_DEFAULT_CLIENT_SECRET
                Optional Google API credentials to bake into the build
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -v|--version)
      [ $# -ge 2 ] || { echo "ERROR: $1 requires an argument" >&2; exit 1; }
      VER="$2"
      shift 2
      ;;
    --clean)
      CLEAN=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --configure-only)
      CONFIGURE_ONLY=1
      shift
      ;;
    --resume-build)
      RESUME_BUILD=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "ERROR: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      VER="$1"
      shift
      ;;
  esac
done

resolve_latest_chromium_version() {
  local api="https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Linux&num=1"
  local ver
  ver=$(curl -fsSL --retry 3 "$api" | python3 -c '
import json, sys
data = json.load(sys.stdin)
if not data or "version" not in data[0]:
    sys.exit(1)
print(data[0]["version"])
')
  if ! [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: unexpected Chromium version from ChromiumDash: '$ver'" >&2
    exit 1
  fi
  echo "$ver"
}

read_src_version() {
  local vf="$1/chrome/VERSION"
  [ -f "$vf" ] || return 1
  awk -F= '
    /^MAJOR=/ { maj=$2 }
    /^MINOR=/ { min=$2 }
    /^BUILD=/ { bld=$2 }
    /^PATCH=/ { pat=$2 }
    END { if (maj != "" && bld != "") printf "%s.%s.%s.%s\n", maj, min, bld, pat }
  ' "$vf"
}

detect_node_version() {
  local v=""
  if [ -f third_party/node/update_node_binaries ]; then
    v=$(sed -n 's/^NODE_VERSION="\([^"]*\)".*/\1/p' third_party/node/update_node_binaries | head -n1)
  fi
  if [ -z "$v" ] && [ -f DEPS ]; then
    v=$(grep -oE 'node-v[0-9]+\.[0-9]+\.[0-9]+' DEPS | head -n1 | sed 's/^node-//' || true)
  fi
  echo "$v"
}

detect_go_version() {
  if [ -f third_party/dawn/DEPS ]; then
    python3 -c '
import re
text = open("third_party/dawn/DEPS").read()
m = re.search(r"[\"'\'']dawn_go_version[\"'\'']\s*:\s*[\"'\''][^\"'\'']*@([0-9]+\.[0-9]+(?:\.[0-9]+)?)[\"'\'']", text)
if m:
    print(m.group(1))
'
  fi
}

sysroot_dir_for_arch() {
  local arch="$1"
  python3 - "$arch" <<'PY'
import json, os, sys
arch = sys.argv[1]
with open("build/linux/sysroot_scripts/sysroots.json") as f:
    data = json.load(f)
candidates = [v["SysrootDir"] for k, v in data.items() if k.endswith("_" + arch)]
for d in candidates:
    p = os.path.join("build/linux", d)
    if os.path.isdir(p):
        print(p)
        sys.exit(0)
if candidates:
    print(os.path.join("build/linux", candidates[0]))
    sys.exit(0)
sys.exit(1)
PY
}

resolve_ubuntu_libdrm_version() {  # $1=deb arch  $2=mirror
  local arch="$1" mirror="$2" suite url ver=""
  for suite in "${UBUNTU_SUITE}-updates" "${UBUNTU_SUITE}-security" "${UBUNTU_SUITE}"; do
    url="$mirror/dists/$suite/main/binary-$arch/Packages.gz"
    ver=$(curl -fsSL --retry 3 "$url" 2>/dev/null | gzip -dc 2>/dev/null | awk '
      /^Package: libdrm2$/ { in_pkg=1; next }
      /^Package: /         { in_pkg=0 }
      in_pkg && /^Version: / { print $2; exit }
    ' || true)
    if [ -n "$ver" ]; then
      echo "$ver"
      return 0
    fi
  done
  return 1
}

if [ "$RESUME_BUILD" = 1 ]; then
  if [ "$CLEAN" = 1 ] || [ "$CONFIGURE_ONLY" = 1 ] || [ ! -f "$ROOT/src/out/arm64/build.ninja" ]; then
    echo 'ERROR: --resume-build requires a configured tree and runs without --clean or --configure-only.' >&2
    exit 1
  fi
  VER=$(read_src_version "$ROOT/src" || true)
elif [ "$VER" = "latest" ]; then
  echo "== resolving latest Linux Stable Chromium version =="
  VER=$(resolve_latest_chromium_version)
fi

if ! [[ "$VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: invalid Chromium version '$VER' (expected MAJOR.MINOR.BUILD.PATCH or 'latest')" >&2
  exit 1
fi
if ! [[ "$PKG_REV" =~ ^[a-zA-Z0-9.+~]+$ ]]; then
  echo "ERROR: invalid Debian package revision '$PKG_REV'" >&2
  exit 1
fi
DEB="$ROOT/chromium-vaapi_${VER}-${PKG_REV}_arm64.deb"

echo "== configuration =="
echo "  VER          = $VER"
echo "  ROOT         = $ROOT"
echo "  JOBS         = $JOBS"
echo "  LTO          = $LTO"
echo "  LOW_MEMORY_LTO = $LOW_MEMORY_LTO"
echo "  PGO          = $PGO"
echo "  PACKAGE      = $DEB"
echo "  NODE_VER     = ${NODE_VER:-auto-detect from source}"
echo "  GO_VER       = ${GO_VER:-auto-detect from source}"
echo "  LIBDRM       = ${LIBDRM:-auto-resolve from Ubuntu $UBUNTU_SUITE-updates}"

if [ "$DRY_RUN" = 1 ]; then
  if [ -d "$ROOT/src" ]; then
    EXISTING_VER=$(read_src_version "$ROOT/src" || echo "unknown")
    echo "  existing src = $EXISTING_VER ($ROOT/src)"
    if [ -f "$ROOT/src/third_party/node/update_node_binaries" ] && [ -z "$NODE_VER" ]; then
      echo "  detected NODE_VER = $(cd "$ROOT/src" && detect_node_version)"
    fi
    if [ -f "$ROOT/src/third_party/dawn/DEPS" ] && [ -z "$GO_VER" ]; then
      echo "  detected GO_VER   = $(cd "$ROOT/src" && detect_go_version)"
    fi
  fi
  echo "== dry-run complete =="
  exit 0
fi

# Verify required host tools early
for cmd in python3 curl tar xz gzip unzip ninja pkg-config dpkg-deb readelf strings; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "ERROR: missing required host tool: $cmd" >&2
    echo "Install with: sudo apt install -y python3 curl xz-utils gzip unzip ninja-build pkg-config dpkg-dev binutils" >&2
    exit 1
  }
done

mkdir -p "$ROOT"
cd "$ROOT"

# --- 1. source (lite tarball: no git checkout, no gclient) --------------------
if [ "$CLEAN" = 1 ] && [ -d src ]; then
  echo "== --clean: removing existing $ROOT/src =="
  rm -rf src
fi

if [ -d src ]; then
  EXISTING_VER=$(read_src_version src || echo "unknown")
  if [ "$EXISTING_VER" != "$VER" ]; then
    echo "ERROR: $ROOT/src contains Chromium $EXISTING_VER, but requested VER=$VER." >&2
    echo "Pass --clean to replace it, remove $ROOT/src, or set a different ROOT (e.g. ROOT=\$PWD/chromium-build-$VER)." >&2
    exit 1
  fi
  echo "== reusing existing source tree for Chromium $VER =="
else
  echo "== downloading chromium-$VER-lite.tar.xz =="
  curl -fL --retry 3 -o src.tar.xz \
    "https://commondatastorage.googleapis.com/chromium-browser-official/chromium-$VER-lite.tar.xz"
  tar -xf src.tar.xz && mv "chromium-$VER" src && rm src.tar.xz
fi
cd src

# --- 2. toolchains the lite tarball omits ------------------------------------
if [ "$RESUME_BUILD" = 0 ]; then
  python3 tools/clang/scripts/update.py
  python3 tools/rust/update_rust.py
  python3 build/linux/sysroot_scripts/install-sysroot.py --arch=arm64
  python3 build/linux/sysroot_scripts/install-sysroot.py --arch=amd64

  # Newer Chromium releases use their own CPython for GN and generated sources.
  if grep -q 'third_party/cpython3/host/bin/python3' .gn && [ ! -x third_party/cpython3/host/bin/python3 ]; then
    PYTHON_VERSION=$(sed -n "s/^[[:space:]]*'cpython3_version': '\([^']*\)'.*/\1/p" DEPS)
    : "${PYTHON_VERSION:?Could not find the CPython package version in Chromium DEPS}"
    echo "== installing CPython $PYTHON_VERSION =="
    curl -fsSL --retry 3 -o cpython3.zip \
      "https://chrome-infra-packages.appspot.com/dl/infra/3pp/tools/cpython3/linux-amd64/+/$PYTHON_VERSION"
    mkdir -p third_party/cpython3/host
    unzip -oq cpython3.zip -d third_party/cpython3/host
    rm cpython3.zip
    third_party/cpython3/host/bin/python3 --version
  fi

  # V8 metagen uses Chromium's pinned libclang library and Python bindings.
  if grep -Fq "'src/third_party/llvm-libclang'" DEPS && [ ! -f third_party/llvm-libclang/bindings/python/clang/cindex.py ]; then
    read -r LIBCLANG_OBJECT LIBCLANG_SHA256 < <(awk -F "'" '
      $2 == "src/third_party/llvm-libclang" { package = 1 }
      package && /^  },/ { exit }
      package && $2 == "object_name" && $4 ~ /^Linux_x64\// { object = $4 }
      object && $2 == "sha256sum" { print object, $4; exit }
    ' DEPS)
    echo "== installing $LIBCLANG_OBJECT =="
    curl -fsSL --retry 3 -o libclang.tar.xz \
      "https://commondatastorage.googleapis.com/chromium-browser-clang/$LIBCLANG_OBJECT"
    printf '%s  libclang.tar.xz\n' "$LIBCLANG_SHA256" | sha256sum --check
    mkdir -p third_party/llvm-libclang
    tar -xf libclang.tar.xz -C third_party/llvm-libclang
    rm libclang.tar.xz
  fi

  # node: blink/resource codegen shells out to it
  if [ -z "$NODE_VER" ]; then
    NODE_VER=$(detect_node_version)
    [ -n "$NODE_VER" ] || {
      echo "ERROR: could not auto-detect NODE_VER from source; set NODE_VER=vX.Y.Z explicitly." >&2
      exit 1
    }
  fi
  [[ "$NODE_VER" == v* ]] || NODE_VER="v$NODE_VER"
  echo "== using Node.js $NODE_VER =="

  NODE_BIN="third_party/node/linux/node-linux-x64/bin/node"
  if [ ! -x "$NODE_BIN" ] || [ "$("$NODE_BIN" -v 2>/dev/null || true)" != "$NODE_VER" ]; then
    rm -rf third_party/node/linux/node-linux-x64
    mkdir -p third_party/node/linux
    curl -fL --retry 3 "https://nodejs.org/dist/$NODE_VER/node-$NODE_VER-linux-x64.tar.xz" \
      | tar -xJ -C third_party/node/linux
    mv "third_party/node/linux/node-$NODE_VER-linux-x64" third_party/node/linux/node-linux-x64
  fi

  # go: dawn/tint generate-sources shells out to it
  if [ -z "$GO_VER" ]; then
    GO_VER=$(detect_go_version)
    [ -n "$GO_VER" ] || {
      echo "ERROR: could not auto-detect GO_VER from third_party/dawn/DEPS; set GO_VER=X.Y.Z explicitly." >&2
      exit 1
    }
  fi
  GO_VER="${GO_VER#go}"
  echo "== using Go $GO_VER =="

  GO_BIN="third_party/dawn/tools/golang/linux-amd64/bin/go"
  if [ ! -x "$GO_BIN" ] || ! "$GO_BIN" version 2>/dev/null | grep -q "go${GO_VER} "; then
    rm -rf third_party/dawn/tools/golang/linux-amd64
    mkdir -p third_party/dawn/tools/golang
    curl -fL --retry 3 "https://go.dev/dl/go$GO_VER.linux-amd64.tar.gz" \
      | tar -xz -C third_party/dawn/tools/golang
    mv third_party/dawn/tools/golang/go third_party/dawn/tools/golang/linux-amd64
  fi

  # --- 3. libdrm: keep it dynamic so it can be interposed ----------------------
  # Bundled //third_party/libdrm is a static_library and use_system_libdrm is
  # asserted chromeos-only, so use the unbundle shim instead. Older Debian sysroots
  # (e.g. bullseye's 2.4.104) predate drmSyncobjEventfd -> replace with Ubuntu's.
  drm_into_sysroot() {  # $1=deb arch  $2=multiarch triple  $3=mirror
    local arch="$1" triple="$2" mirror="$3"
    local sr
    sr=$(sysroot_dir_for_arch "$arch") || {
      echo "ERROR: could not locate sysroot directory for arch=$arch" >&2
      exit 1
    }

    # Skip re-downloading if LIBDRM wasn't explicitly overridden and the sysroot
    # already provides drmSyncobjEventfd (either from a prior run or newer sysroot).
    if [ -z "$LIBDRM" ] && grep -q 'drmSyncobjEventfd' "$sr/usr/include/xf86drm.h" 2>/dev/null; then
      echo "== $sr already provides drmSyncobjEventfd; skipping libdrm download =="
      return 0
    fi

    local libdrm_ver="$LIBDRM"
    if [ -z "$libdrm_ver" ]; then
      libdrm_ver=$(resolve_ubuntu_libdrm_version "$arch" "$mirror" || echo "$FALLBACK_LIBDRM")
    fi
    echo "== installing libdrm $libdrm_ver ($arch) into $sr =="

    local tmp; tmp=$(mktemp -d)
    for p in libdrm-dev libdrm2; do
      curl -fL --retry 3 -o "$tmp/$p.deb" "$mirror/pool/main/libd/libdrm/${p}_${libdrm_ver}_$arch.deb"
      dpkg-deb -x "$tmp/$p.deb" "$tmp/root"
    done
    cp -a "$tmp/root/usr/include/." "$sr/usr/include/"
    cp -a "$tmp/root/usr/lib/$triple"/libdrm.so* "$sr/usr/lib/$triple/"
    cp -a "$tmp/root/usr/lib/$triple/pkgconfig/libdrm.pc" "$sr/usr/lib/pkgconfig/libdrm.pc"
    rm -rf "$tmp"
  }

  # Replace libdrm in BOTH sysroots if needed: the arm64 target needs
  # drmSyncobjEventfd at runtime, and the amd64 host toolchain (v8 snapshot
  # generator pulls in ui/ozone/wayland) needs it at build time. Ubuntu's libdrm
  # may reference newer glibc symbols absent from an older link-time sysroot libc;
  # the -Wl,--allow-shlib-undefined patch below lets both target and host tools
  # link past them (they resolve against glibc 2.39 at runtime).
  drm_into_sysroot arm64 aarch64-linux-gnu http://ports.ubuntu.com/ubuntu-ports
  drm_into_sysroot amd64 x86_64-linux-gnu  http://archive.ubuntu.com/ubuntu

  python3 build/linux/unbundle/replace_gn_files.py --system-libraries libdrm

  # Don't let lld reject libdrm.so's undefined newer-glibc refs at link time.
  # Chromium has no extra_ldflags gn arg, so patch the shared ldflags config.
  if ! grep -q -- '--allow-shlib-undefined' build/config/compiler/BUILD.gn; then
    sed -i 's|\(\s*\)"-Wl,--as-needed",|\1"-Wl,--as-needed",\n\1"-Wl,--allow-shlib-undefined",|' \
      build/config/compiler/BUILD.gn
    grep -q -- '--allow-shlib-undefined' build/config/compiler/BUILD.gn || {
      echo "FAIL: could not patch -Wl,--allow-shlib-undefined into build/config/compiler/BUILD.gn" >&2
      exit 1
    }
  fi

  compiler_gn=build/config/compiler/BUILD.gn
  if [ "$LTO" = 1 ] && [ "$LOW_MEMORY_LTO" = 1 ]; then
    sed -i 's/"-Wl,--thinlto-jobs=all"/"-Wl,--thinlto-jobs=1", "-Wl,--threads=1"/' "$compiler_gn"
    grep -Fq -- '"-Wl,--thinlto-jobs=1", "-Wl,--threads=1"' "$compiler_gn" || {
      echo 'FAIL: could not limit Chromium ThinLTO linker threads' >&2
      exit 1
    }
  elif grep -Fq -- '"-Wl,--thinlto-jobs=1", "-Wl,--threads=1"' "$compiler_gn"; then
    sed -i 's/"-Wl,--thinlto-jobs=1", "-Wl,--threads=1"/"-Wl,--thinlto-jobs=all"/' "$compiler_gn"
  fi

  # tools/metrics:histograms_xml only exists in a git checkout
  if [ -f build/config/gclient_args.gni ]; then
    sed -i 's/^generate_location_tags = true/generate_location_tags = false/' build/config/gclient_args.gni
  fi

  # --- 4. configure -------------------------------------------------------------
  # PGO: chromium maps every is_linux build to chrome/build/linux.pgo.txt regardless
  # of target_cpu, and the lite tarball already ships the .profdata it names. Setting
  # pgo_data_path explicitly skips update_pgo_profiles.py, which would need depot_tools.
  if [ "$PGO" = 1 ]; then
    PGO_FILE=$(tr -d '[:space:]' < chrome/build/linux.pgo.txt)
    [ -f "chrome/build/pgo_profiles/$PGO_FILE" ] || { echo "FAIL: PGO profile missing: $PGO_FILE" >&2; exit 1; }
    PGO_ARGS="chrome_pgo_phase = 2
  pgo_data_path = \"//chrome/build/pgo_profiles/$PGO_FILE\""
  else
    PGO_ARGS="chrome_pgo_phase = 0"
  fi

  # Google API keys. There is no "enable sync" gn flag - sync is always compiled in;
  # it is the keys that gate sign-in. Baking them in is optional: api_key_cache.cc
  # honours $GOOGLE_API_KEY / $GOOGLE_DEFAULT_CLIENT_ID / $GOOGLE_DEFAULT_CLIENT_SECRET
  # at runtime for any build that isn't using official Chrome keys.
  # NB: Google restricted the Chrome Sync scope to official Chrome builds in 2021,
  # so keys from the chromium API-key registration will not sync bookmarks/passwords.
  KEY_ARGS=""
  if [ -n "${GOOGLE_API_KEY:-}" ]; then
    KEY_ARGS="google_api_key = \"$GOOGLE_API_KEY\"
  google_default_client_id = \"${GOOGLE_DEFAULT_CLIENT_ID:-}\"
  google_default_client_secret = \"${GOOGLE_DEFAULT_CLIENT_SECRET:-}\""
  fi

  mkdir -p out/arm64
  cat > out/arm64/args.gn <<GN
target_os = "linux"
target_cpu = "arm64"
use_sysroot = true              # Debian sysroot -> compatible with Ubuntu 24.04

is_official_build = true
is_debug = false
dcheck_always_on = false
use_thin_lto = $([ "$LTO" = 1 ] && echo true || echo false)
is_cfi = false                  # defaults true once LTO is on; costs runtime speed
arm_control_flow_integrity = "none"   # default "standard" (PAC+BTI) on linux arm64
$PGO_ARGS
symbol_level = 0
blink_symbol_level = 0
v8_symbol_level = 0
blink_enable_generated_code_formatting = false

# the point of this build
use_vaapi = true
proprietary_codecs = true
ffmpeg_branding = "Chrome"

# graphics stack stays dynamically linked so it can be interposed:
#   libdrm.so.2  via the unbundle shim above
#   libgbm.so.1  via use_system_minigbm (pkg_config)
#   libva.so.2   dlopened by media/gpu/vaapi va_stubs
use_system_minigbm = true

enable_vr = false
use_qt5 = false
use_qt6 = false
use_pulseaudio = true
link_pulseaudio = false         # dlopen, so no hard libpulse dep
rtc_use_pipewire = true
rtc_link_pipewire = false
disable_fieldtrial_testing_config = true
enable_hangout_services_extension = true
$KEY_ARGS
GN

  buildtools/linux64/gn gen --fail-on-unused-args out/arm64
fi
if [ "$CONFIGURE_ONLY" = 1 ]; then
  ninja -C out/arm64 -n chrome chrome_sandbox > /dev/null
  echo "== Chromium $VER configured; Ninja build graph verified =="
  exit 0
fi

build_command=(ninja -C out/arm64 -j"$JOBS" chrome chrome_sandbox)
if [ -n "${BUILD_TIMEOUT:-}" ]; then
  build_command=(timeout --kill-after=60s "$BUILD_TIMEOUT" "${build_command[@]}")
fi
"${build_command[@]}"

# --- 5. verify the linkage before packaging ----------------------------------
cd out/arm64
readelf -d chrome | grep -q "libdrm.so.2" || { echo "FAIL: libdrm statically linked" >&2; exit 1; }
readelf -d chrome | grep -q "libgbm.so.1" || { echo "FAIL: libgbm statically linked" >&2; exit 1; }
(strings -a chrome || true) | grep -q "libva.so." || { echo "FAIL: no VA-API in binary" >&2; exit 1; }
echo "linkage OK: libdrm.so.2 + libgbm.so.1 dynamic, libva.so.2 dlopened"
echo "glibc floor: $(readelf -sW --dyn-syms chrome | grep -oE 'GLIBC_2\.[0-9]+' | sort -uV | tail -1)"

# --- 6. package ---------------------------------------------------------------
PKG="$ROOT/pkg"
rm -rf "$PKG"
mkdir -p "$PKG/usr/lib/chromium" "$PKG/usr/bin" "$PKG/DEBIAN" \
         "$PKG/usr/share/applications" "$PKG/usr/share/pixmaps" \
         "$PKG/usr/share/icons/hicolor/scalable/apps"

for s in 16 24 32 48 64 128 256; do
  mkdir -p "$PKG/usr/share/icons/hicolor/${s}x${s}/apps"
done

for f in chrome chrome_crashpad_handler chrome_sandbox icudtl.dat \
         chrome_100_percent.pak chrome_200_percent.pak resources.pak \
         v8_context_snapshot.bin snapshot_blob.bin \
         libEGL.so libGLESv2.so libvulkan.so.1 libvk_swiftshader.so \
         vk_swiftshader_icd.json; do
  [ -e "$f" ] && cp -a "$f" "$PKG/usr/lib/chromium/"
done
cp -a locales "$PKG/usr/lib/chromium/" 2>/dev/null || true
[ -d resources ] && cp -a resources "$PKG/usr/lib/chromium/"

# Desktop file
sed \
  -e 's/@@MENUNAME/Chromium Web Browser/g' \
  -e 's/@@PACKAGE/chromium/g' \
  -e 's/@@usr_bin_symlink_name/chromium/g' \
  -e 's/@@startup_wm_class/chromium/g' \
  -e 's/@@uri_scheme/x-scheme-handler\/chromium;/g' \
  -e '/@@extra_desktop_entries/d' \
  "$ROOT/src/chrome/installer/linux/common/desktop.template" > "$PKG/usr/share/applications/chromium.desktop"

# Icons
THEME_DIR="$ROOT/src/chrome/app/theme"
cp -a "$THEME_DIR/default_100_percent/chromium/linux/product_logo_16.png" "$PKG/usr/share/icons/hicolor/16x16/apps/chromium.png"
cp -a "$THEME_DIR/chromium/linux/product_logo_24.png" "$PKG/usr/share/icons/hicolor/24x24/apps/chromium.png"
cp -a "$THEME_DIR/default_100_percent/chromium/linux/product_logo_32.png" "$PKG/usr/share/icons/hicolor/32x32/apps/chromium.png"
cp -a "$THEME_DIR/chromium/linux/product_logo_48.png" "$PKG/usr/share/icons/hicolor/48x48/apps/chromium.png"
cp -a "$THEME_DIR/chromium/linux/product_logo_64.png" "$PKG/usr/share/icons/hicolor/64x64/apps/chromium.png"
cp -a "$THEME_DIR/chromium/linux/product_logo_128.png" "$PKG/usr/share/icons/hicolor/128x128/apps/chromium.png"
cp -a "$THEME_DIR/chromium/linux/product_logo_256.png" "$PKG/usr/share/icons/hicolor/256x256/apps/chromium.png"
cp -a "$THEME_DIR/chromium/product_logo.svg" "$PKG/usr/share/icons/hicolor/scalable/apps/chromium.svg"
cp -a "$THEME_DIR/chromium/linux/product_logo_48.png" "$PKG/usr/share/pixmaps/chromium.png"

# chromium-browser icon aliases
for s in 16 24 32 48 64 128 256; do
  ln -s chromium.png "$PKG/usr/share/icons/hicolor/${s}x${s}/apps/chromium-browser.png"
done
ln -s chromium.svg "$PKG/usr/share/icons/hicolor/scalable/apps/chromium-browser.svg"
ln -s chromium.png "$PKG/usr/share/pixmaps/chromium-browser.png"

# cp -a preserves the build tree's umask (files land 600/700 here), which would
# ship a non-executable chrome and unreadable data. Normalise: dirs 755, data
# 644, then mark the actual executables/.so 755.
find "$PKG/usr" -type d -exec chmod 755 {} +
find "$PKG/usr" -type f -exec chmod 644 {} +
for f in chrome chrome_crashpad_handler chrome_sandbox \
         libEGL.so libGLESv2.so libvulkan.so.1 libvk_swiftshader.so; do
  [ -e "$PKG/usr/lib/chromium/$f" ] && chmod 755 "$PKG/usr/lib/chromium/$f"
done
mv "$PKG/usr/lib/chromium/chrome_sandbox" "$PKG/usr/lib/chromium/chrome-sandbox"
chmod 4755 "$PKG/usr/lib/chromium/chrome-sandbox"

cat > "$PKG/usr/bin/chromium" <<'WRAP'
#!/bin/sh
# Feature names (verify against media/base/media_switches.cc on major upgrades):
#   AcceleratedVideoDecodeLinuxGL  - GL-backed VA-API decode path (on by default)
#   AcceleratedVideoDecodeLinux    - the decoder itself
#   VaapiIgnoreDriverChecks        - off by default; a custom VA driver is not
#                                    on chromium's vendor-string allowlist
# Under proot there is no usable setuid sandbox: export CHROMIUM_NO_SANDBOX=1
exec /usr/lib/chromium/chrome \
  --enable-features=AcceleratedVideoDecodeLinux,AcceleratedVideoDecodeLinuxGL,VaapiIgnoreDriverChecks \
  --ignore-gpu-blocklist \
  ${CHROMIUM_NO_SANDBOX:+--no-sandbox} \
  "$@"
WRAP
chmod 755 "$PKG/usr/bin/chromium"
ln -s chromium "$PKG/usr/bin/chromium-browser"

cat > "$PKG/DEBIAN/control" <<CTL
Package: chromium-vaapi
Version: ${VER}-${PKG_REV}
Architecture: arm64
Maintainer: local build <root@localhost>
Installed-Size: $(du -sk "$PKG/usr" | cut -f1)
Provides: chromium, chromium-browser, www-browser, x-www-browser
Conflicts: chromium, chromium-common, chromium-sandbox, chromium-browser
Replaces: chromium, chromium-common, chromium-sandbox, chromium-browser
Depends: libc6 (>= 2.35), libdrm2 (>= 2.4.114), libgbm1, libglib2.0-0t64 | libglib2.0-0,
 libnss3, libnspr4, libdbus-1-3, libatk1.0-0t64 | libatk1.0-0,
 libatk-bridge2.0-0t64 | libatk-bridge2.0-0, libatspi2.0-0t64 | libatspi2.0-0,
 libcups2t64 | libcups2, libxcb1, libx11-6, libxext6, libxcomposite1, libxdamage1,
 libxfixes3, libxrandr2, libxkbcommon0, libpango-1.0-0, libcairo2, libexpat1,
 libudev1, libasound2t64 | libasound2, libfontconfig1, libfreetype6
Recommends: libva2, libva-drm2, fonts-liberation, xdg-utils
Section: web
Priority: optional
Description: Chromium $VER (arm64, VA-API enabled)
 Cross-built with use_vaapi=true. libdrm and libgbm are linked dynamically and
 libva is dlopened, so a custom VA/DRM stack can be interposed at runtime.
CTL

# dpkg-deb requires the control dir >=0755 and its files world-readable.
chmod 755 "$PKG/DEBIAN"
chmod 644 "$PKG/DEBIAN/control"

dpkg-deb --build --root-owner-group "$PKG" "$DEB"
( cd "$ROOT" && sha256sum "$(basename "$DEB")" > "$(basename "$DEB").sha256" )
echo "== built $DEB =="
cat "$DEB.sha256"
