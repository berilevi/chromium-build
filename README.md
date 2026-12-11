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
sudo apt install -y python3 curl tar xz-utils gzip unzip ninja-build pkg-config dpkg-dev binutils
```

Run the build:

```bash
# Build the default pinned version (159.0.8154.58)
./build-chromium-arm64-vaapi.sh

# Build the latest Linux Stable release from ChromiumDash
./build-chromium-arm64-vaapi.sh latest

# Build a specific version
./build-chromium-arm64-vaapi.sh 158.0.8127.107

# Preview resolved settings without downloading or building
./build-chromium-arm64-vaapi.sh --dry-run latest
```

The build produces:
- `chromium-build/chromium-vaapi_<VER>-<PKG_REV>_arm64.deb`
- `chromium-build/chromium-vaapi_<VER>-<PKG_REV>_arm64.deb.sha256`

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

On machines with limited RAM, use `-e LOW_MEMORY_LTO=1` to cap linker threads,
or use `-e LTO=0` to turn off ThinLTO.

---

## Configuration Reference

All settings can be overridden via environment variables:

| Variable | Default | Description |
|---|---|---|
| `VER` | `159.0.8154.58` | Chromium version (`MAJOR.MINOR.BUILD.PATCH`) or `latest` (also accepted as positional arg or `--version`) |
| `NODE_VER` | *auto-detected* | Node.js version parsed from `third_party/node/update_node_binaries` |
| `GO_VER` | *auto-detected* | Go version parsed from `third_party/dawn/DEPS` (`dawn_go_version`) |
| `LIBDRM` | *auto-resolved* | Ubuntu `libdrm2`/`libdrm-dev` version resolved from `$UBUNTU_SUITE-updates` (falls back to `2.4.125-1ubuntu0.1~24.04.2`) |
| `UBUNTU_SUITE` | `noble` | Ubuntu suite queried for `libdrm` packages |
| `ROOT` | `$PWD/chromium-build` | Workspace directory for `src/`, `pkg/`, and output `.deb` |
| `JOBS` | `$(nproc)` | Parallel Ninja build jobs |
| `LTO` | `1` | `1` enables ThinLTO, `0` disables it |
| `LOW_MEMORY_LTO` | `0` | `1` uses one ThinLTO backend and one linker thread per link |
| `PGO` | `1` | `1` uses the bundled PGO profile (`chrome/build/linux.pgo.txt`), `0` disables PGO |
| `PKG_REV` | `2` | Debian package revision suffix (`<VER>-<PKG_REV>`) |
| `GOOGLE_API_KEY` | *(unset)* | Optional Google API key baked into `args.gn` (along with `GOOGLE_DEFAULT_CLIENT_ID` / `GOOGLE_DEFAULT_CLIENT_SECRET`) |

---

## Installing on Target ARM64 Device (Ubuntu 24.04+)

```bash
sudo apt install ./chromium-vaapi_<VER>-<PKG_REV>_arm64.deb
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

Run **Build Chromium ARM64** from the Actions tab. Leave the version blank for
the repository pin, enter `latest` for Linux Stable, or enter a specific version.
Set the Debian revision to a higher value when publishing another build of the
same Chromium version. The revision defaults to `2` and appears in the package
version and filename.
The workflow uploads the `.deb` and SHA-256 checksum together as the
`chromium-vaapi-arm64` artifact. Packaging checks that the Chromium desktop
entry points to its installed launcher and icon. ThinLTO and PGO are enabled by
default. Clear **Enable ThinLTO** in the run form to disable it. For ThinLTO
builds on a standard hosted runner, the workflow limits Ninja to three jobs,
uses one linker thread and one ThinLTO backend, and adds 24 GiB of temporary swap.

The standard GitHub-hosted runner has a six hour job limit. The workflow can
resume Ninja across up to six jobs using temporary build artifacts. Expect a
full build to take many hours. For a single job, set the `BUILD_RUNNER`
repository variable to an x86-64 Ubuntu 24.04 runner with about 100 GiB free
and 32 GiB RAM for ThinLTO. A self-hosted runner needs the native prerequisites
listed above.

Select **Verify the ARM64 build configuration without compiling** to check the
upstream source, toolchain setup and generated Ninja graph on a standard hosted
runner before using the full build runner.

---

## Notes for Future Major Chromium Upgrades

The script auto-adapts Node.js, Go, Debian sysroot path, and Ubuntu `libdrm`, but occasional upstream Chromium changes may still require a small tweak:
- **VA-API feature flags:** Verify `AcceleratedVideoDecodeLinux`, `AcceleratedVideoDecodeLinuxGL`, and `VaapiIgnoreDriverChecks` against `media/base/media_switches.cc`.
- **GN args:** Upstream periodically renames or removes GN flags (e.g. `use_qt5`, `enable_vr`). `gn gen` will fail fast if a flag is removed.
- **Linker flag patch:** The script verifies that `-Wl,--allow-shlib-undefined` was injected into `build/config/compiler/BUILD.gn` and fails immediately if the anchor changes.
- **Debian sysroot upgrade:** If a future Chromium release upgrades its sysroot to a Debian release that already includes `drmSyncobjEventfd` (`libdrm >= 2.4.114`), the script automatically skips replacing `libdrm` in the sysroot.
