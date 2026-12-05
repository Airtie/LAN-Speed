# LAN Speed

Local network speed, latency, jitter and loss for macOS 15+ (Swift 6, SwiftUI).

**Status:** the macOS app has not been built or run. It was written on Linux, where Xcode is not available. See "What was checked".

## Quick install

Install Xcode and open it once. Then in Terminal type `bash ` (with the space), drag `Install LAN Speed.command` into the window and press Return. It builds for this Mac's processor only and installs the app. This script has not been run on a real Mac. The sections below are for development and for building a DMG.

## 1. Create the project

Needs Xcode 16 or later. For a universal build with Xcode 27, keep the deployment target below 27.0.

**Quick way (XcodeGen, this config is also untested):**

    brew install xcodegen
    cd LANSpeed && xcodegen generate && open LANSpeed.xcodeproj

**Manual way:**

1. Xcode > New > Project > macOS > App. Name `LANSpeed`, interface SwiftUI, language Swift, storage None. Save it somewhere temporary.
2. Delete the generated `LANSpeed/` source folder contents and copy this package's `LANSpeed/` files in (including `Assets.xcassets`).
3. Copy `Config/` and `scripts/` next to `LANSpeed.xcodeproj`.
4. Target > Build Settings:

| Setting | Value |
|---|---|
| macOS Deployment Target | 15.0 |
| Swift Language Version | 6 |
| Strict Concurrency Checking | Complete |
| Default Actor Isolation (if shown) | nonisolated |
| Approachable Concurrency (if shown) | No |
| Generate Info.plist File | No |
| Info.plist File | Config/Info.plist |
| Code Signing Entitlements | Config/LANSpeed.entitlements |
| Architectures | arm64 x86_64 |

5. Set the bundle identifier (default `com.example.LANSpeed`) to your own reverse-DNS name with at least three parts. The uninstaller refuses shorter ones.

## 2. Capabilities and permissions

**Recommended (default): no App Sandbox.** In Signing & Capabilities, remove App Sandbox. Keep Hardened Runtime and tick Location under Resource Access.

**Sandboxed variant:** add App Sandbox with Incoming Connections (Server), Outgoing Connections (Client), Location, and User Selected File (Read/Write), or point Code Signing Entitlements at `Config/LANSpeed-Sandbox.entitlements` (and edit `ENTITLEMENTS` in the build script). In this variant the uninstaller refuses to run, and ICMP behaviour is untested.

`Info.plist` keys (already in `Config/Info.plist`):

| Key | Why |
|---|---|
| NSLocalNetworkUsageDescription | Required for local network access on macOS 15 |
| NSBonjourServices = `_lanspeed._tcp` | Advertising and finding other Macs |
| NSLocationUsageDescription, NSLocationWhenInUseUsageDescription | Wi-Fi network name only. The link rate should not need it |

macOS may also ask to allow incoming connections if the firewall is on.

Ad-hoc signed builds can confuse the Local Network permission between rebuilds. Apple advises signing with a real identity ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)).

## 3. Build the DMG

    ./scripts/build_dmg.sh

Output: `dist/LANSpeed.dmg`. The script header shows Developer ID signing and notarisation.

An ad-hoc DMG downloaded from the web will be blocked by Gatekeeper. The user has to allow it in System Settings > Privacy & Security > Open Anyway. For other people, use Developer ID and notarisation.

## What the numbers mean

| Target | Mbps | Latency probe | Loss |
|---|---|---|---|
| Router | None. Shows offered UDP load (capped at 100 Mbps) | ICMP, or TCP connect if ping is ignored | Probes with no reply |
| Another Mac | 6 TCP streams, 2 s warm-up, 8 s measured. Upload counts bytes the receiver confirms | UDP echo | True datagram loss |
| Phone browser | 4 down, 3 up streams | WebSocket echo | Probes over 2 s. TCP hides real loss |

- A "Custom IP:Port" target must be a Mac running LAN Speed with hosting on.
- IPv4 only. With a VPN as the primary interface, the header shows the VPN.
- The Swift engine may not saturate 10GbE. Compare with `iperf3` before trusting results above 2.5 Gbps.
- Phone results stay on the phone. They are not saved to the Mac's history.
- Hosting has no password. Anyone on the network can run tests while it is on. Leave it off on public Wi-Fi.
- The router test sends traffic at the router. Only run it on a network you are allowed to test.

## Uninstaller

**LAN Speed menu > Uninstall App…** stops the server, moves the app to the Trash, then deletes its Application Support, Caches, Saved State, HTTPStorages, Logs and Preferences entries.

It trashes the app first, so a failure there leaves your history intact. SwiftData has no explicit "close", so the app stops writing, deletes the files and exits.

"Zero residue" is not fully possible. macOS keeps its own records: Local Network and Location permission entries, system logs, the Launch Services registration, and any firewall rule. CSV files you exported stay too.

## What was checked

| Area | Check |
|---|---|
| Stats, parsing, CSV, WebSocket framing, raw transfers, HTTP limits | Compiled and tested on Linux (`Tests/run.sh`) |
| Phone web page | Full run in headless Chromium against the real server session code over loopback, not on a phone |
| Probes, engine, server listener | Type-checked on Linux against hand-written stand-ins for Apple frameworks |
| UI, history, network info, QR, uninstaller | Syntax check and manual review only |
| `build_dmg.sh` | `bash -n` only |

Expect some compile errors on first build.

## First test on your Mac

1. Build and run. Allow Local Network.
2. Header: compare IP, router and link rate with System Settings.
3. Router test: compare idle ping with `ping <router IP>`.
4. Hosting on, scan the QR code with a phone.
5. Two Macs: run both directions and compare with `iperf3`.
6. Build the DMG, copy to Applications, run a test, uninstall, then check `~/Library` for the bundle identifier.
