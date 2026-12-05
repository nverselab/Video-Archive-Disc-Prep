#!/bin/bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "$0")" && pwd -P)
APP_BUNDLE=${1:-"$SCRIPT_DIR/Video Archive Disc Prep.app"}

if [[ -e "$APP_BUNDLE" ]]; then
  existing_identifier=""
  if [[ -f "$APP_BUNDLE/Contents/Info.plist" ]]; then
    existing_identifier=$(plutil -extract CFBundleIdentifier raw -o - "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || true)
  fi
  if [[ "$existing_identifier" != "local.video-archive-disc-prep" ]]; then
    printf 'Refusing to replace an unrelated item at the app output path: %s\n' "$APP_BUNDLE" >&2
    exit 1
  fi
fi

APP_PARENT=$(dirname "$APP_BUNDLE")
mkdir -p "$APP_PARENT"
BUILD_DIR=$(mktemp -d "$APP_PARENT/.video-archive-app.XXXXXX")
trap 'rm -rf "$BUILD_DIR"' EXIT

mkdir -p "$BUILD_DIR/Contents/MacOS" "$BUILD_DIR/Contents/Resources"
swiftc -O "$SCRIPT_DIR/video_archiving_app.swift" \
  -o "$BUILD_DIR/Contents/MacOS/VideoArchiveDiscPrep"
cp "$SCRIPT_DIR/video_archiving_app-Info.plist" "$BUILD_DIR/Contents/Info.plist"
cp "$SCRIPT_DIR/video_archiving.sh" "$BUILD_DIR/Contents/Resources/video_archiving.sh"
chmod +x "$BUILD_DIR/Contents/MacOS/VideoArchiveDiscPrep"
if [[ -e "$APP_BUNDLE" ]]; then
  rm -rf -- "$APP_BUNDLE"
fi
mv "$BUILD_DIR" "$APP_BUNDLE"
trap - EXIT

printf 'Built app: %s\n' "$APP_BUNDLE"
