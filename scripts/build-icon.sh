#!/usr/bin/env bash
# Compile a single Icon Composer source for macOS 26 and the macOS 15 fallback.
set -euo pipefail
cd "$(dirname "$0")/.."
icon="$PWD/Resources/AppIcon/AppIcon.icon"
output="${1:-build/icon}"
mkdir -p "$output"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
xcrun actool "$icon" --app-icon AppIcon --compile "$work" \
  --platform macosx --target-device mac \
  --minimum-deployment-target "$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)" \
  --output-partial-info-plist "$work/Info.plist" --output-format human-readable-text --warnings --errors
# The menu bar needs the same mark without the background or system mask.
cp "$work/AppIcon.icns" "$work/Assets.car" "$icon/Assets/StillnoteTemplate.svg" "$output/"
