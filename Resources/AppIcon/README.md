# Stillnote icon

Edit `AppIcon.icon` in Xcode’s Icon Composer. Its two source files are:

- `Assets/StillnoteTemplate.svg`: the waveform S. Its 18 pt canvas is also the
  idle menu-bar template. The app icon scales that same vector to 720 pt.
- `icon.json`: the blue background, layer placement and materials.

Run `./scripts/build-icon.sh` to preview the compiled assets in `build/icon/`,
or `./scripts/build-app.sh debug` to rebuild the app. Xcode generates both the
layered icon and the macOS 15 fallback. Do not commit the generated files.

Finder, the Dock, About and meeting reminders use the bundle icon. The menu
bar uses the unmasked template so macOS can tint it; recording and alert
states keep their distinct system symbols.
