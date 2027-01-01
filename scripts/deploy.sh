#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# --local-only: update GhostMac.app on this Mac and leave the remote agent alone.
LOCAL_ONLY=0
if [[ "${1:-}" == "--local-only" ]]; then
    LOCAL_ONLY=1
    shift
fi
REMOTE_HOST="${1:-studio.local}"
BUILD_DIR="$ROOT_DIR/build"
BIN_DIR="$ROOT_DIR/.build/release"
TOKEN_FILE="$HOME/.ghostmac-token"

echo "==> Building GhostMac release binaries..."
cd "$ROOT_DIR"
swift build -c release

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

create_app_bundle() {
    local app_name="$1"
    local bundle_id="$2"
    local binary_path="$3"
    local app_path="$BUILD_DIR/${app_name}.app"

    mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
    cp "$binary_path" "$app_path/Contents/MacOS/$app_name"
    chmod +x "$app_path/Contents/MacOS/$app_name"
    if [[ -f "$ROOT_DIR/assets/AppIcon.icns" ]]; then
        cp "$ROOT_DIR/assets/AppIcon.icns" "$app_path/Contents/Resources/AppIcon.icns"
    fi

    local extra_plist=""
    if [[ "$app_name" == "GhostMacAgent" ]]; then
        extra_plist="    <key>NSScreenCaptureUsageDescription</key>
    <string>${app_name} captures the screen so you can view a live display and let Gemini Neon see the screen.</string>"
    fi

    cat > "$app_path/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${app_name}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${bundle_id}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${app_name}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>${app_name} communicates with your remote Macs over your local network.</string>
${extra_plist}
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

    codesign --force --deep --sign "$SIGN_IDENTITY" "$app_path"
}

echo "==> Resolving code-signing identity..."
if [[ -z "${GHOSTMAC_SIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}')"
    if [[ -z "$SIGN_IDENTITY" ]]; then
        SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $2; exit}')"
    fi
    SIGN_IDENTITY="${SIGN_IDENTITY:--}"
else
    SIGN_IDENTITY="$GHOSTMAC_SIGN_IDENTITY"
fi
echo "    Using signing identity: $SIGN_IDENTITY"

echo "==> Packaging .app bundles..."
create_app_bundle "GhostMac" "com.ghostmac.controller" "$BIN_DIR/GhostMac"
create_app_bundle "GhostMacAgent" "com.ghostmac.agent" "$BIN_DIR/GhostMacAgent"

echo "==> Ensuring shared auth token..."
if [[ ! -f "$TOKEN_FILE" ]]; then
    if [[ -f "$HOME/.studio-control-token" ]]; then
        cp "$HOME/.studio-control-token" "$TOKEN_FILE"
    else
        openssl rand -hex 24 > "$TOKEN_FILE"
    fi
    chmod 600 "$TOKEN_FILE"
fi

echo "==> Installing GhostMac.app locally..."
UID_LOCAL="$(id -u)"
# Clean up legacy StudioController if present
launchctl bootout "gui/$UID_LOCAL/com.studiocontrol.controller" 2>/dev/null || true
pkill -x StudioController 2>/dev/null || true
rm -rf /Applications/StudioController.app "$HOME/Library/LaunchAgents/com.studiocontrol.controller.plist"

launchctl bootout "gui/$UID_LOCAL/com.ghostmac.controller" 2>/dev/null || true
pkill -x GhostMac 2>/dev/null || true
rm -rf /Applications/GhostMac.app
cp -R "$BUILD_DIR/GhostMac.app" /Applications/GhostMac.app

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$HOME/Library/LaunchAgents/com.ghostmac.controller.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.ghostmac.controller</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/GhostMac.app/Contents/MacOS/GhostMac</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
</dict>
</plist>
EOF

if [[ "$LOCAL_ONLY" == 1 ]]; then
    echo "==> Installing GhostMacAgent.app locally (for 'This Mac')..."
    AGENT_PLIST="$HOME/Library/LaunchAgents/com.ghostmac.agent.plist"
    if [[ -f "$AGENT_PLIST" ]]; then
        launchctl bootout "gui/$UID_LOCAL/com.ghostmac.agent" 2>/dev/null || true
    fi
    pkill -x GhostMacAgent 2>/dev/null || true
    rm -rf /Applications/GhostMacAgent.app
    cp -R "$BUILD_DIR/GhostMacAgent.app" /Applications/GhostMacAgent.app
    if [[ -f "$AGENT_PLIST" ]]; then
        launchctl bootstrap "gui/$UID_LOCAL" "$AGENT_PLIST"
    fi

    echo "==> Starting GhostMac.app locally via launchd..."
    launchctl bootstrap "gui/$UID_LOCAL" "$HOME/Library/LaunchAgents/com.ghostmac.controller.plist"
    echo "==> Done! Updated this Mac only."
    exit 0
fi

echo "==> Deploying GhostMacAgent.app and token to ${REMOTE_HOST}..."
scp -q "$TOKEN_FILE" "${REMOTE_HOST}:~/.ghostmac-token"
ssh "$REMOTE_HOST" '
chmod 600 ~/.ghostmac-token
# Migrate legacy ~/.studio-control config if present
if [[ -d ~/.studio-control && ! -f ~/.ghostmac/agent-config.json ]]; then
    mkdir -p ~/.ghostmac
    cp -n ~/.studio-control/*.json ~/.ghostmac/ 2>/dev/null || true
fi
UID_R=$(id -u)
# Clean up legacy StudioAgent if present
launchctl bootout "gui/$UID_R/com.studiocontrol.agent" 2>/dev/null || true
pkill -x StudioAgent 2>/dev/null || true
rm -rf /Applications/StudioAgent.app ~/Library/LaunchAgents/com.studiocontrol.agent.plist

launchctl bootout "gui/$UID_R/com.ghostmac.agent" 2>/dev/null || true
pkill -x GhostMacAgent 2>/dev/null || true
rm -rf /Applications/GhostMacAgent.app
'
scp -rq "$BUILD_DIR/GhostMacAgent.app" "${REMOTE_HOST}:/Applications/GhostMacAgent.app"

ssh "$REMOTE_HOST" 'mkdir -p ~/Library/LaunchAgents
cat > ~/Library/LaunchAgents/com.ghostmac.agent.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.ghostmac.agent</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/GhostMacAgent.app/Contents/MacOS/GhostMacAgent</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
</dict>
</plist>
EOF
UID_R=$(id -u)
launchctl bootstrap "gui/$UID_R" "$HOME/Library/LaunchAgents/com.ghostmac.agent.plist"
'

echo "==> Starting GhostMac.app locally via launchd..."
launchctl bootstrap "gui/$UID_LOCAL" "$HOME/Library/LaunchAgents/com.ghostmac.controller.plist"

echo "==> Done! Verifying GhostMacAgent health on ${REMOTE_HOST}..."
sleep 2
TOKEN="$(cat "$TOKEN_FILE")"
curl -sS -H "Authorization: Bearer $TOKEN" "http://${REMOTE_HOST}:7821/health" && echo ""
