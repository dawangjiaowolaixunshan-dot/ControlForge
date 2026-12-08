#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

./scripts/build-app.sh

DEST_DIR="$HOME/Applications"
DEST_APP="$DEST_DIR/棱影.app"
LEGACY_APP="$DEST_DIR/控台.app"
mkdir -p "$DEST_DIR"

pkill -x ControlForge 2>/dev/null || true
sleep 0.4

rm -rf "$DEST_APP" "$LEGACY_APP"
cp -R "./target/棱影.app" "$DEST_APP"
codesign --verify --strict "$DEST_APP"

echo "已正式安装独立软件: $DEST_APP"
