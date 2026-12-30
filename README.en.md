# Launcher

[日本語](README.md)

Launcher is a macOS app launcher that shows your applications on the display under the pointer.

## Usage

- Press F4 or pinch inward with four fingers on the trackpad to open Launcher.
- Press F4 or Esc, click an empty area, or spread four fingers to close it.
- Swipe horizontally, drag, use the arrow keys, or click a page dot to switch pages.
- Press Tab to toggle the gesture tuning panel.
- Each time Launcher opens, it checks the app list in the background and applies changes once the current interaction ends.

Grant Launcher Accessibility permission in System Settings to suppress macOS desktop-switching gestures and clicks at the top edge of the display while Launcher is visible.

## Display troubleshooting logs

If the Launcher window fails to appear, Launcher records the window state and retry result in `~/Library/Logs/Launcher/Launcher.log`. The release build creates this file on the first failure. To find it, press `⌘⇧G` in Finder and enter `~/Library/Logs/Launcher`. Before the log exceeds 512 KiB, Launcher saves the previous log as `Launcher.previous.log`.

## Requirements and building

- An Apple Silicon Mac running macOS 26.0 or later.
- Open `Launcher.xcodeproj` in a compatible version of Xcode and select the `Launcher` scheme.
- To run from Xcode, select your own team in Signing & Capabilities. You can also set `DEVELOPMENT_TEAM = YOUR_TEAM_ID` in a local `LocalSigning.xcconfig` file.
- Four-finger gestures use a private macOS framework and may behave differently across OS versions.
