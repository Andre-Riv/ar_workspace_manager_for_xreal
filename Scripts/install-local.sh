#!/bin/zsh
# Build this checkout and install it as /Applications/AR Workspace Manager.app.
#
# Usage:
#   Scripts/install-local.sh            # build + install what's checked out right now
#   Scripts/install-local.sh --pull     # first pull our fork (origin) and merge upstream's main
#
# Safe to re-run: quits the running app, swaps in the new bundle, and relaunches it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="AR Workspace Manager.app"
DEST="/Applications/$APP_NAME"

if [[ "${1:-}" == "--pull" ]]; then
  if [[ -n "$(git status --porcelain -uno -- . ':!Sources/VRDesktop/BuildInfo.swift')" ]]; then
    echo "✗ uncommitted changes — commit or stash them before pulling."; exit 1
  fi
  git checkout -- Sources/VRDesktop/BuildInfo.swift 2>/dev/null || true
  echo "==> pulling origin (our fork)"
  git pull --ff-only origin "$(git branch --show-current)"
  echo "==> merging upstream/main (original project)"
  git fetch upstream
  if ! git merge --no-edit upstream/main; then
    echo "✗ merge conflict with upstream — resolve it, commit, then re-run without --pull."; exit 1
  fi
fi

# One-time setup steps, skipped when already done.
[[ -d vendor/VLCKit/VLCKit.xcframework ]] || Scripts/fetch-vlckit.sh
security find-identity -p codesigning 2>/dev/null | grep -q "VRDesktop Self-Signed" \
  || Scripts/make-signing-cert.sh

Scripts/build-app.sh release

if pgrep -xq "AR Workspace Manager"; then
  echo "==> quitting running app"
  # Don't wait on the reply: if the app quits mid-event (e.g. while stopping AR), a waiting
  # AppleScript can relaunch it.
  osascript -e 'ignoring application responses' -e 'tell application "AR Workspace Manager" to quit' \
    -e 'end ignoring' 2>/dev/null || true
  for _ in {1..40}; do pgrep -xq "AR Workspace Manager" || break; sleep 0.5; done
fi

echo "==> installing to $DEST"
rm -rf "$DEST"
ditto "build/$APP_NAME" "$DEST"

echo "==> launching"
open "$DEST"
echo "Installed: $DEST"
