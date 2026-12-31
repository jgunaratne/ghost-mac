# GhostMac

Native macOS & iOS remote control and autonomous AI agent for your Macs, powered by **Gemini** (`gemini-4-neon`) or local open-source models via **LM Studio** (such as `qwen4-35b-a3b`), with hardware-accelerated H.264 streaming.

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

To update only the controller app on the Mac you are using, without touching the remote agent, run `./scripts/deploy.sh --local-only`.

### 2. Grant Permissions on the Controlled Mac
On the Mac running `GhostMacAgent.app`, open **System Settings → Privacy & Security** and enable `/Applications/GhostMacAgent.app` in:
1. **Screen & System Audio Recording** (for live video & Gemini vision)
2. **Device Control and Data Access** *(called **Accessibility** on older macOS)* (for mouse & keyboard control)

### 3. Choose Your AI Model Provider
Open **GhostMac** in your menu bar → **Settings** (or the `GhostMacAgent` menu bar / iOS Settings) and choose a **Provider**:

- **Gemini:** Enter your model (default `gemini-4-neon`) and Google AI Studio Gemini API key, then click **Save & Push**.
- **LM Studio (open-source / local):** Install LM Studio on the controlled Mac and select **LM Studio** (the agent starts its local server and loads the model when needed, and an idle model unloads after 30 minutes), confirm the base URL (default `http://127.0.0.1:1234/v1`, also works with other OpenAI-compatible servers), and pick or enter a vision + tool-use model such as `qwen4-35b-a3b` or `gemma-4-26b-a4b-it-qat`. No API key is required for a local server. Click **Save & Push**.

### 4. Build the iOS Companion App
```zsh
cd iOS/GhostMac
# Optional: copy Resources/Defaults.example.json to Resources/Defaults.json to pre-populate your server & token
xcodegen generate
open GhostMaciOS.xcodeproj
```
Select your Apple Developer Team in Xcode and run on your iPhone/iPad. You can also pair instantly by scanning the QR code under **GhostMac (macOS) → Settings → Pair iOS**.

### 5. Control the iPhone itself (optional)
GhostMac can also do tasks on the phone it runs on. Choose **This iPhone** in the device menu, add a Gemini API key in Settings, and send a task. A second app, **GhostMac Helper**, looks at the screen and taps, types and swipes in any app. No Mac is needed while it works.

```zsh
DEVELOPMENT_TEAM=ABCDE12345 ./scripts/install-iphone.sh <device-id>   # IDs: xcrun devicectl list devices
```

- Needs Developer Mode, and a paid or personal Apple developer team. It uses Apple's UI testing system, so it can't go on the App Store.
- After the phone restarts, connect it once to a Mac with Xcode, or run the script again, to reload Apple's developer services.
- Opening GhostMac pauses a running task; leaving it resumes the task. Gemini is instructed to ask before sending, buying or deleting, but that depends on the model, so watch what it does.
- Screenshots of whatever is on the screen are sent to Gemini.

## Remote Access
Expose `http://127.0.0.1:7821` on your host Mac over HTTPS/WSS (e.g., via Cloudflare Tunnel `cloudflared`), then set **Server** in GhostMac Settings to `https://your-subdomain.example.com`. All HTTP and WebSocket traffic remains protected by TLS and your bearer token.

### Use another Mac's local model
A Mac without enough memory can use a model running on another Mac that has `GhostMacAgent`. Choose **LM Studio** and set the URL to `https://your-subdomain.example.com/llm/v1`, with the other Mac's GhostMac token as the API key. The other agent starts LM Studio and loads the model as needed, and LM Studio stays private to that Mac. Screenshots are sent to the other Mac.

## Agent Memory, Custom Skills & Blind Secrets Vault
On each controlled Mac, `GhostMacAgent` automatically loads three local files under `~/.ghostmac/`:

- **Persistent Memory (`~/.ghostmac/memory.md`):** Preferences and workflow notes injected into every task. The agent can also add notes via its `remember(fact)` tool.
- **Custom Skills (`~/.ghostmac/skills/<name>.md`):** Reusable Markdown playbooks (e.g. `check-bank.md`, `morning-briefing.md`). The agent discovers skill summaries automatically and loads full instructions on demand via `read_skill(name)` (or creates new ones via `save_skill(name, content)`).
- **Blind Secrets Vault (`~/.ghostmac/secrets.json`, `chmod 600`):** Key-value JSON for passwords, usernames, or tokens:
  ```json
  {
    "bank_user": "your-username",
    "bank_pass": "your-password"
  }
  ```
  Gemini **only** sees the key names (`bank_user`, `bank_pass`) — never the values. When it calls `type_secret(key, press_enter)`, `GhostMacAgent` types the secret locally into the focused field without ever sending the value to Gemini or logs.
