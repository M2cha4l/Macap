#!/bin/bash
# Installs the latest Macap release (1.0.6 on macOS 14–25, the last one for them): checks the Mac, downloads the .dmg, verifies its SHA-256 against the
# release notes, and copies Macap.app to /Applications (or ~/Applications when /Applications is not writable).
# Needs no admin rights. MACAP_DEST=<dir> installs somewhere else (for a dry run).
set -euo pipefail

REPO="M2cha4l/Macap"
fail() { echo "ERROR: $*" >&2; exit 1; }

[[ "$(uname -m)" == "arm64" ]] || fail "Macap needs an Apple Silicon Mac (M1 or later). This Mac is $(uname -m)."
major=$(sw_vers -productVersion | cut -d. -f1)
(( major >= 14 )) || fail "Macap needs macOS 14 or later. This Mac runs $(sw_vers -productVersion)."
release="latest"
if (( major < 26 )); then
  release="tags/v1.0.6"
  echo "macOS $(sw_vers -productVersion): installing 1.0.6, the last version for macOS 14–25. Newer versions need macOS 26."
fi

work=$(mktemp -d)
mnt="$work/mnt"
cleanup() { hdiutil detach -quiet "$mnt" 2>/dev/null || true; rm -rf "$work"; }
trap cleanup EXIT

curl -fsSL "https://api.github.com/repos/$REPO/releases/$release" -o "$work/release.json" || fail "cannot reach GitHub"
# JSON through JavaScript for Automation: it ships with macOS, so no jq or python is needed.
read -r tag url sha < <(osascript -l JavaScript -e '
  function run(argv) {
    const r = JSON.parse($.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null).js);
    const dmg = r.assets.find(a => a.name.endsWith(".dmg"));
    const sha = ((r.body || "").match(/SHA-256:\s*`?([0-9a-f]{64})/) || [])[1] || "none";
    return [r.tag_name, dmg ? dmg.browser_download_url : "none", sha].join(" ");
  }' "$work/release.json")
[[ "$url" != "none" ]] || fail "release $tag has no .dmg"
echo "Release: $tag"

curl -fL --progress-bar "$url" -o "$work/Macap.dmg"
got=$(shasum -a 256 "$work/Macap.dmg" | cut -d' ' -f1)
if [[ "$sha" == "none" ]]; then
  echo "WARNING: the release notes list no SHA-256, so the download is not verified."
elif [[ "$got" != "$sha" ]]; then
  fail "SHA-256 mismatch: expected $sha, got $got. Do not install this file."
else
  echo "SHA-256 verified: $got"
fi

dest=${MACAP_DEST:-/Applications}
[[ -n "${MACAP_DEST:-}" || -w "$dest" ]] || dest="$HOME/Applications"
mkdir -p "$dest"
if [[ -z "${MACAP_DEST:-}" ]] && pgrep -f "Macap.app/Contents/MacOS/Macap" >/dev/null; then
  osascript -e 'tell application id "io.github.m2cha4l.macap" to quit' || true
  for _ in $(seq 1 20); do pgrep -f "Macap.app/Contents/MacOS/Macap" >/dev/null || break; sleep 0.5; done
fi

hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mnt" "$work/Macap.dmg"
rm -rf "$dest/Macap.app"
ditto "$mnt/Macap.app" "$dest/Macap.app"
echo "Installed $(defaults read "$dest/Macap.app/Contents/Info" CFBundleShortVersionString) to $dest/Macap.app"
