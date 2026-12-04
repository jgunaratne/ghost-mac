# GhostMac

Native macOS & iOS remote control and autonomous AI agent for your Macs, powered by **Gemini 4 Neon** (`gemini-4-neon`) and hardware-accelerated H.264 streaming.

## Architecture

- **`GhostMacAgent`** (`Sources/GhostMacAgent`): Background macOS menu bar agent running on each controlled Mac (Mac Studio, Mac mini, etc.).
  - Streams live 20 fps hardware-encoded H.264 video (`ScreenCaptureKit` + `VideoToolbox`) over WebSocket (`/stream`) with JPEG snapshot fallback (`/screen`).
  - Runs an autonomous multi-step Gemini Neon agent loop with GUI (`CGEvent`) and shell tools, persistent Task Inbox, recurring Schedules, and human-in-the-loop approval guardrails (with optional Auto-Approve).
  - Secured with a shared bearer token (`~/.ghostmac-token`).
- **`GhostMac`** (`Sources/GhostMac`): Native macOS menu bar controller app.
  - Live H.264 mini display + expandable full-screen viewer window.
  - Direct click, double-click, right-click, live keyboard typing, and trackpad scroll forwarding.
  - Multi-Mac switcher (e.g., Work Mac / Home Mac), native notifications, menu bar attention badge, and QR code pairing for iOS.
- **`GhostMac` for iOS** (`iOS/GhostMac`): SwiftUI iOS 17+ companion app sharing `GhostMacShared`.
  - Live hardware-decoded H.264 display (`AVSampleBufferDisplayLayer`) with tap-to-click & fullscreen mode.
  - On-device voice prompts (`Speech`), Task Inbox, Recurring Schedules, Approval cards, and QR code pairing.

## Quick Start

### 1. Build & Deploy to a Mac on your LAN
```zsh
./scripts/deploy.sh your-mac.local
```
This compiles `GhostMac.app` (installed locally in `/Applications`) and `GhostMacAgent.app` (installed on `your-mac.local` via SSH), syncs a shared random bearer token to `~/.ghostmac-token` on both Macs, and bootstraps LaunchAgents.

### 2. Grant Permissions on the Controlled Mac
On the Mac running `GhostMacAgent.app`, open **System Settings → Privacy & Security** and enable `/Applications/GhostMacAgent.app` in:
1. **Screen & System Audio Recording** (for live video & Gemini vision)
2. **Device Control and Data Access** *(called **Accessibility** on older macOS)* (for mouse & keyboard control)

### 3. Configure Gemini API Key
Open **GhostMac** in your menu bar → **Settings** → enter your Google AI Studio Gemini API key → **Save & Push**.

### 4. Build the iOS Companion App
```zsh
cd iOS/GhostMac
# Optional: copy Resources/Defaults.example.json to Resources/Defaults.json to pre-populate your server & token
xcodegen generate
open GhostMaciOS.xcodeproj
```
Select your Apple Developer Team in Xcode and run on your iPhone/iPad. You can also pair instantly by scanning the QR code under **GhostMac (macOS) → Settings → Pair iOS**.

## Remote Access
Expose `http://127.0.0.1:7821` on your host Mac over HTTPS/WSS (e.g., via Cloudflare Tunnel `cloudflared`), then set **Server** in GhostMac Settings to `https://your-subdomain.example.com`. All HTTP and WebSocket traffic remains protected by TLS and your bearer token.
