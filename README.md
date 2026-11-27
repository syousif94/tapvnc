# TapVNC

An iPhone/iPad client for macOS Screen Sharing and any VNC server. The VNC engine is
[rootshellVNC](https://github.com/kitknox/rootshell-vnc) (MIT): RFB 3.3–3.8 plus Apple's extensions,
High Performance HEVC video and audio over UDP, Standard and Full Quality modes over TCP, Apple
SRP/ARD authentication, clipboard, file transfer, and touch/trackpad/keyboard input.

TapVNC adds the app around it: saved Macs, Bonjour discovery of `_rfb._tcp`, and passwords in the Keychain.

## Build

```sh
brew install xcodegen
xcodegen            # generates RemoteDesk.xcodeproj from project.yml (pulls rootshell-vnc via SPM)
open RemoteDesk.xcodeproj
```

Requires iOS 18 or later.

## Mac setup

System Settings → General → Sharing → **Screen Sharing** on. Sign in with a macOS account on that Mac.
High Performance mode needs an Apple-silicon Mac on a recent macOS and UDP reachability to the Mac.

## Layout

| Folder | What |
|---|---|
| `Models/` | Saved hosts, their rootshellVNC configuration, Keychain |
| `Networking/` | Bonjour discovery |
| `Session/` | `RootshellSession`: drives rootshellVNC and feeds frames, cursor and input to the UI |
| `Render/` | Metal renderer (YCbCr 4:4:4 / 4:2:0 and BGRA) |
| `Input/` | Keysyms, hardware/software keyboard capture |
| `Views/` | Host list and editor, session, canvas gestures, controls, key bar |
