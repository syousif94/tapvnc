# TapVNC

An iPhone/iPad client for macOS Screen Sharing, Linux desktops, and any VNC server. The VNC engine is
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

## Local and Tailscale

Give a computer a local address (or add it from Nearby, which remembers its Bonjour name) and,
optionally, a Tailscale address. TapVNC connects over the local network when the computer is on it
and over Tailscale otherwise, and switches when the network changes or the connection stalls.

## Linux

Choose **Linux** as the type. Any VNC server works (TigerVNC, x11vnc, wayvnc, GNOME or KDE remote
desktop). VeNCrypt/TLS servers with self-signed certificates are trusted on first use. ⌘ is sent as
Control by default, so Mac shortcuts work.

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
