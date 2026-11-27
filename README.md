# chromium-arm64-vaapi-build

Cross-builds official-style **Chromium for Linux `arm64`** with **VA-API hardware video decoding** enabled, packaged as a `.deb` targeting **Ubuntu 24.04 (glibc 2.39+)**.

Key properties of the built binary:
- `use_vaapi = true`, `proprietary_codecs = true`, `ffmpeg_branding = "Chrome"`
- `libdrm.so.2` and `libgbm.so.1` remain **dynamically linked** and `libva.so.2` is **dlopened**, allowing a custom VA/DRM graphics stack to be interposed at runtime (verified automatically via `readelf` / `strings` before packaging).
- Uses Chromium's official **lite source tarball** (no `depot_tools` / `gclient` / huge git checkout required) and **auto-detects** Node.js, Go, Debian sysroot, and Ubuntu `libdrm` versions for future Chromium releases.

---

## Quick Start (Native x86_64 Linux Host)

Install host build prerequisites:

```bash
sudo apt update
sudo apt install -y python3 curl tar xz-utils gzip ninja-build pkg-config dpkg-dev binutils
```

Run the build:

```bash
# Build the default pinned version (151.0.7922.137)
./build-chromium-arm64-vaapi.sh

# Build the latest Linux Stable release from ChromiumDash
./build-chromium-arm64-vaapi.sh latest

# Build a specific future version
./build-chromium-arm64-vaapi.sh 152.0.7999.42

# Preview resolved settings without downloading or building
./build-chromium-arm64-vaapi.sh --dry-run latest
```

The build produces:
- `chromium-build/chromium-vaapi_<VER>_arm64.deb`
- `chromium-build/chromium-vaapi_<VER>_arm64.deb.sha256`

### Resuming & Upgrading Versions

The script keeps `$ROOT/src` so interrupted builds resume where Ninja left off.

If `$ROOT/src` already contains a different Chromium version than the one requested, the script aborts with a mismatch error rather than silently rebuilding the old version. To switch versions, either:
- Pass `--clean` (`./build-chromium-arm64-vaapi.sh --clean latest`), or
- Point `ROOT` to a separate workspace (`ROOT=$PWD/chromium-build-152 ./build-chromium-arm64-vaapi.sh 152.0.xxxx.yy`).

---

## Building with Docker

Build the reusable builder image once:

```bash
docker build -t chromium-arm64-builder .
```

Run a build (persisting sources and `.deb` output in `./chromium-build`):

```bash
docker run --rm \
  -v "$PWD/chromium-build:/build" \
  -e JOBS="$(nproc)" \
  -e LTO=1 \
  -e PGO=1 \
  chromium-arm64-builder latest
```

On machines with limited RAM (< 24 GB), disable ThinLTO (`-e LTO=0`) or limit link concurrency via `JOBS`.

---

## Configuration Reference

All settings can be overridden via environment variables:

| Variable | Default | Description |
|---|---|---|
| `VER` | `151.0.7922.137` | Chromium version (`MAJOR.MINOR.BUILD.PATCH`) or `latest` (also accepted as positional arg or `--version`) |
| `NODE_VER` | *auto-detected* | Node.js version parsed from `third_party/node/update_node_binaries` |
| `GO_VER` | *auto-detected* | Go version parsed from `third_party/dawn/DEPS` (`dawn_go_version`) |
| `LIBDRM` | *auto-resolved* | Ubuntu `libdrm2`/`libdrm-dev` version resolved from `$UBUNTU_SUITE-updates` (falls back to `2.4.125-1ubuntu0.1~24.04.2`) |
| `UBUNTU_SUITE` | `noble` | Ubuntu suite queried for `libdrm` packages |
| `ROOT` | `$PWD/chromium-build` | Workspace directory for `src/`, `pkg/`, and output `.deb` |
| `JOBS` | `$(nproc)` | Parallel Ninja build jobs |
| `LTO` | `1` | `1` enables ThinLTO (~1.5 GB RAM per link job), `0` disables it |
| `PGO` | `1` | `1` uses the bundled PGO profile (`chrome/build/linux.pgo.txt`), `0` disables PGO |
| `PKG_REV` | `1` | Debian package revision suffix (`<VER>-<PKG_REV>`) |
| `GOOGLE_API_KEY` | *(unset)* | Optional Google API key baked into `args.gn` (along with `GOOGLE_DEFAULT_CLIENT_ID` / `GOOGLE_DEFAULT_CLIENT_SECRET`) |

---

## Installing on Target ARM64 Device (Ubuntu 24.04+)

```bash
sudo apt install ./chromium-vaapi_<VER>_arm64.deb
```

The `/usr/bin/chromium` wrapper launches Chromium with:
- `--enable-features=AcceleratedVideoDecodeLinux,AcceleratedVideoDecodeLinuxGL,VaapiIgnoreDriverChecks`
- `--ignore-gpu-blocklist`

In environments without a usable setuid sandbox (e.g., `proot` or unprivileged containers):

```bash
CHROMIUM_NO_SANDBOX=1 chromium
```

---

## GitHub Actions

[`.github/workflows/build-chromium.yml`](.github/workflows/build-chromium.yml) supports:
- **Manual builds** (`workflow_dispatch`) with selectable Chromium version (`latest` or explicit), `LTO`, `PGO`, and GitHub Release publishing.
- **Weekly scheduled builds** (Mondays at 04:00 UTC) that automatically resolve the latest Linux Stable version and skip if `v<VER>` is already released.

> **Runner sizing note:** Chromium cross-compilation needs ~70–100 GB of free disk space and at least 16 GB RAM (more with `LTO=1`). Standard `ubuntu-latest` GitHub-hosted runners may run out of disk or RAM; configure a repository variable `BUILD_RUNNER` (e.g., `self-hosted` or a larger GitHub-hosted runner label) for reliable CI builds.

---

## Notes for Future Major Chromium Upgrades

The script auto-adapts Node.js, Go, Debian sysroot path, and Ubuntu `libdrm`, but occasional upstream Chromium changes may still require a small tweak:
- **VA-API feature flags:** Verify `AcceleratedVideoDecodeLinux`, `AcceleratedVideoDecodeLinuxGL`, and `VaapiIgnoreDriverChecks` against `media/base/media_switches.cc`.
- **GN args:** Upstream periodically renames or removes GN flags (e.g. `use_qt5`, `enable_vr`). `gn gen` will fail fast if a flag is removed.
- **Linker flag patch:** The script verifies that `-Wl,--allow-shlib-undefined` was injected into `build/config/compiler/BUILD.gn` and fails immediately if the anchor changes.
- **Debian sysroot upgrade:** If a future Chromium release upgrades its sysroot to a Debian release that already includes `drmSyncobjEventfd` (`libdrm >= 2.4.114`), the script automatically skips replacing `libdrm` in the sysroot.
