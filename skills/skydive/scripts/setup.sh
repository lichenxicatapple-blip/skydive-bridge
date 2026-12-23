#!/bin/zsh
set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
NATIVE_DIR="$SKILL_DIR/native"
DEST_DIR="${SKYDIVE_BRIDGE_HOME:-$HOME/Library/Application Support/SkydiveBridge}"
MODE="${1:-all}"

mkdir -p "$DEST_DIR"
chmod 700 "$DEST_DIR"

build_bridge() {
  local app_dir="$DEST_DIR/SkydiveBridge.app"
  mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
  cp "$NATIVE_DIR/Info.plist" "$app_dir/Contents/Info.plist"
  /usr/bin/swiftc -O \
    -framework Cocoa \
    -framework ApplicationServices \
    -framework CoreGraphics \
    "$NATIVE_DIR/main.swift" \
    -o "$app_dir/Contents/MacOS/SkydiveBridge"
  /usr/bin/codesign --force --deep --sign - --identifier com.skydiveuser.bridge "$app_dir"
}

build_sink() {
  local app_dir="$DEST_DIR/SkydiveSink.app"
  mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
  cp "$NATIVE_DIR/SinkInfo.plist" "$app_dir/Contents/Info.plist"
  /usr/bin/swiftc -O \
    -framework Cocoa \
    "$NATIVE_DIR/sink.swift" \
    -o "$app_dir/Contents/MacOS/SkydiveSink"
  /usr/bin/codesign --force --deep --sign - --identifier com.skydiveuser.sink "$app_dir"
}

case "$MODE" in
  --bridge-only)
    build_bridge
    ;;
  --sink-only)
    build_sink
    ;;
  --force)
    build_bridge
    build_sink
    ;;
  *)
    # Preserve existing SkydiveBridge.app so macOS TCC Accessibility trust is never invalidated on skill updates
    if [[ ! -x "$DEST_DIR/SkydiveBridge.app/Contents/MacOS/SkydiveBridge" ]]; then
      build_bridge
    fi
    build_sink
    ;;
esac
