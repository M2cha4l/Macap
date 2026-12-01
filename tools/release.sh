#!/bin/zsh
# Package and publish a Macap release from the pushed main branch.
#
#   tools/release.sh 1.0.7            check everything, then build and verify the .dmg (no upload)
#   tools/release.sh 1.0.7 --publish  the same, then create GitHub release v1.0.7 with the .dmg
#
# Before you run it:
#   1. Set the version in build.sh (CFBundleShortVersionString and a higher CFBundleVersion).
#   2. Write docs/releases/v1.0.7.md (English, ---, Chinese). The script appends the SHA-256.
#   3. Commit, push, and wait for CI to pass on that commit.
#   4. If you keep a replay baseline (tools/golden.sh baseline), the script runs tools/golden.sh check before
#      packaging (about 45 s). When pictures changed it stops: open the page it prints, and if the new pictures are
#      as good or better, run tools/golden.sh accept and start the release again. Without a baseline it says so and
#      continues.
#   5. The .dmg is signed for the one-click update with the private key at ~/.config/macap/update-signing-key
#      (MACAP_SIGNING_KEY to use another path); the key must match Updater.publicKey in main.swift. Keep that key
#      backed up and out of the repository.
# The script changes no tracked file.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=${1:-}
PUBLISH=0
[[ "${2:-}" == "--publish" ]] && PUBLISH=1
REPO=M2cha4l/Macap
TAG="v$VERSION"
NOTES="docs/releases/$TAG.md"
DMG="dist/Macap-$TAG-macOS-arm64.dmg"

fail() { print -u2 "release: $*"; exit 1; }
step() { print "==> $*"; }

[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || fail "usage: tools/release.sh X.Y.Z [--publish]"

step "Preflight"
KEY=${MACAP_SIGNING_KEY:-$HOME/.config/macap/update-signing-key}
[[ -f "$KEY" ]] || fail "no update signing key at $KEY (create one with: swift tools/sign_update.swift genkey $KEY)"
PUB=$(sed -n 's/.*static let publicKey = "\([^"]*\)".*/\1/p' main.swift)
[[ -n "$PUB" ]] || fail "Updater.publicKey not found in main.swift"
SIGNER=dist/.sign_update
mkdir -p dist
if [[ ! -x $SIGNER || tools/sign_update.swift -nt $SIGNER ]]; then swiftc -O tools/sign_update.swift -o $SIGNER 2>/dev/null || fail "could not build tools/sign_update.swift"; fi
[[ "$($SIGNER public "$KEY")" == "$PUB" ]] || fail "the signing key at $KEY does not match Updater.publicKey in main.swift"
plist_version=$(sed -n 's|.*<key>CFBundleShortVersionString</key><string>\([^<]*\)</string>.*|\1|p' build.sh)
plist_build=$(sed -n 's|.*<key>CFBundleVersion</key><string>\([^<]*\)</string>.*|\1|p' build.sh)
[[ "$plist_version" == "$VERSION" ]] || fail "build.sh says $plist_version, not $VERSION"

git fetch --quiet --tags origin
[[ -z $(git tag -l "$TAG") ]] || fail "tag $TAG exists already"
last_tag=$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' | sort -V | tail -1)
if [[ -n "$last_tag" ]]; then
    [[ $(printf '%s\n%s\n' "${last_tag#v}" "$VERSION" | sort -V | tail -1) == "$VERSION" ]] || fail "$VERSION is not above $last_tag"
    last_build=$(git show "$last_tag:build.sh" | sed -n 's|.*<key>CFBundleVersion</key><string>\([^<]*\)</string>.*|\1|p')
    (( plist_build > last_build )) || fail "CFBundleVersion $plist_build must be above $last_build ($last_tag)"
fi

[[ -s "$NOTES" ]] || fail "write $NOTES first"
grep -q '^---$' "$NOTES" || fail "$NOTES needs the English part, a --- line, then the Chinese part"
! grep -q '^SHA-256:' "$NOTES" || fail "$NOTES must not carry a SHA-256 line; the script adds it"

[[ $(git rev-parse --abbrev-ref HEAD) == main ]] || fail "check out main"
[[ -z $(git status --porcelain --untracked-files=no) ]] || fail "commit or stash the changes to tracked files"
HEAD_SHA=$(git rev-parse HEAD)
[[ "$HEAD_SHA" == $(git rev-parse origin/main) ]] || fail "push main first (HEAD is not origin/main)"
git ls-files --error-unmatch "$NOTES" >/dev/null 2>&1 || fail "commit $NOTES"

ci=$(gh run list --repo "$REPO" --workflow ci.yml --commit "$HEAD_SHA" --json status,conclusion --jq '.[0] | "\(.status) \(.conclusion)"' 2>/dev/null || true)
[[ "$ci" == "completed success" ]] || fail "CI on ${HEAD_SHA[1,7]} is '${ci:-not run}', not a pass"

step "Build and full self-test (with GPU)"
./build.sh >/dev/null
./Macap.app/Contents/MacOS/Macap --selftest
python3 tools/i18n_check.py >/dev/null || fail "translations are incomplete: run python3 tools/i18n_check.py"

step "Replay regression test"
GOLDEN_BASE="${MACAP_GOLDEN:-$HOME/Library/Application Support/Macap/golden}/baseline/hashes.tsv"
if [[ -f "$GOLDEN_BASE" ]]; then
    tools/golden.sh check || fail "generated pictures changed or the check failed. Look at the page above; if the new pictures are as good or better, run tools/golden.sh accept and release again"
else
    print "no replay baseline ($GOLDEN_BASE); skipped. Create one with tools/golden.sh baseline"
fi

step "Package (clean-room build, privacy scans)"
rm -f "$DMG"
./tools/package_dmg.sh "$PWD/dist"
[[ -f "$DMG" ]] || fail "package_dmg.sh did not write $DMG"

step "Verify the app inside the .dmg"
MNT=$(hdiutil attach -readonly -nobrowse "$DMG" 2>/dev/null | awk -F'\t' '/\/Volumes\//{print $NF}')
[[ -n "$MNT" ]] || fail "could not mount $DMG"
trap 'hdiutil detach -quiet "$MNT" 2>/dev/null || true' EXIT
dmg_version=$(defaults read "$MNT/Macap.app/Contents/Info" CFBundleShortVersionString)
[[ "$dmg_version" == "$VERSION" ]] || fail "the .dmg holds $dmg_version"
"$MNT/Macap.app/Contents/MacOS/Macap" --selftest
codesign --verify --strict "$MNT/Macap.app" || fail "signature of the app in the .dmg is invalid"
hdiutil detach -quiet "$MNT"; trap - EXIT

SHA=$(shasum -a 256 "$DMG" | cut -d' ' -f1)
step "Sign the .dmg for the one-click update"
SIGFILE="$DMG.sig"
$SIGNER sign "$DMG" "$KEY" > "$SIGFILE"
$SIGNER verify "$DMG" "$(cat "$SIGFILE")" "$PUB" >/dev/null || fail "the new signature does not verify"
BODY="dist/release-body-$TAG.md"
{ cat "$NOTES"; print; print "SHA-256: \`$SHA\`"; } > "$BODY"
print "SHA-256 $SHA"

if (( ! PUBLISH )); then
    step "Ready. Nothing uploaded. Publish with: tools/release.sh $VERSION --publish"
    exit 0
fi

step "Publish $TAG at ${HEAD_SHA[1,7]}"
gh release create "$TAG" "$DMG" "$SIGFILE" --repo "$REPO" --target "$HEAD_SHA" --title "Macap $VERSION" --notes-file "$BODY"
latest=$(gh api "repos/$REPO/releases/latest" --jq '.tag_name + " " + ([.assets[] | select(.name | endswith(".dmg")) | .digest][0] // "")')
[[ "$latest" == "$TAG sha256:$SHA" ]] || fail "GitHub shows '$latest' as latest, expected $TAG with sha256:$SHA"
gh api "repos/$REPO/releases/latest" --jq '.assets[].name' | grep -qx "${DMG:t}.sig" || fail "the release has no ${DMG:t}.sig"
step "Published https://github.com/$REPO/releases/tag/$TAG"
