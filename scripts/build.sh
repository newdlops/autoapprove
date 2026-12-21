#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
AUTOAPPROVE_BUILD="${AUTOAPPROVE_BUILD:-release}"
swift build --disable-sandbox --cache-path .build/cache -c "$AUTOAPPROVE_BUILD" --product AutoApproveApp
swift build --disable-sandbox --cache-path .build/cache -c "$AUTOAPPROVE_BUILD" --product autoapprove
if [[ "$AUTOAPPROVE_BUILD" == "release" ]]; then
  AUTOAPPROVE_CHECK_BUILD=.build/release node scripts/codex-account-resume-check.mjs
fi
mkdir -p dist
npm --prefix extensions/vscode ci
npm --prefix extensions/vscode run package
node scripts/package-app.mjs "$AUTOAPPROVE_BUILD"
if [[ "$AUTOAPPROVE_BUILD" == "release" ]]; then
  node scripts/package-update.mjs
fi
