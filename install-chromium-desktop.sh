#!/bin/bash
set -euo pipefail

template=$1
package_root=$2
desktop="$package_root/usr/share/applications/chromium.desktop"
staged=$(mktemp "$desktop.XXXXXX")
trap 'rm -f "$staged"' EXIT

sed \
  -e 's/@@MENUNAME/Chromium Web Browser/g' \
  -e 's/@@PACKAGE/chromium/g' \
  -e 's/@@usr_bin_symlink_name/chromium/g' \
  -e 's|@@desktop_exec|/usr/bin/chromium|g' \
  -e 's/@@desktop_icon/chromium/g' \
  -e 's/@@startup_wm_class/chromium/g' \
  -e 's/@@uri_scheme/x-scheme-handler\/chromium;/g' \
  -e '/@@extra_desktop_entries/d' \
  "$template" > "$staged"

if grep -nE '@@[[:alnum:]_]+' "$staged"; then
  echo 'ERROR: Chromium desktop entry contains unresolved placeholders' >&2
  exit 1
fi
if ! grep -Fxq 'Exec=/usr/bin/chromium %U' "$staged" ||
   ! grep -Fxq 'Icon=chromium' "$staged" ||
   [ ! -x "$package_root/usr/bin/chromium" ] ||
   [ ! -s "$package_root/usr/share/pixmaps/chromium.png" ]; then
  echo 'ERROR: Chromium desktop entry is missing its launcher or icon' >&2
  exit 1
fi

chmod 0644 "$staged"
mv "$staged" "$desktop"
