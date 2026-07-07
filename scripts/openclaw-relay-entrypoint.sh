#!/usr/bin/env bash
# ─── OpenClaw Relay Gateway + Agent-Browser Entrypoint ───────────
# Starts everything from the standalone entrypoint PLUS enables the
# Chrome Browser Relay extension bridge on port 18792.
#
# This image supports TWO browser profiles:
#   1. "openclaw" profile — managed Chrome inside the container (stealth,
#      passes Google OAuth). Launched directly, not through Playwright.
#   2. "chrome" profile — Chrome Extension Relay. Your LOCAL Chrome
#      (already logged into Gmail, etc.) connects via the MV3 extension
#      to the relay WebSocket on port 18792.
#
# The gateway auto-starts the relay server when it detects extension-driver
# profiles. We just need to configure openclaw.json properly.
#
# Architecture:
#   1. Xvfb provides virtual display (for managed Chrome)
#   2. Chrome Stable launched directly (stealth — no --enable-automation)
#   3. Agent-browser daemon connects to managed Chrome via CDP
#   4. StreamServer delivers live viewport frames (port 9223)
#   5. Gateway starts with relay enabled:
#      - Browser control server on port 18791
#      - Extension relay server on port 18792
#      - Managed Chrome CDP on port 18800
#
# Environment variables:
#   AGENT_BROWSER_STREAM_PORT       — StreamServer port (default: 9223)
#   AGENT_BROWSER_DAEMON_PORT       — Daemon TCP port (default: 9224)
#   AGENT_BROWSER_CDP_PORT          — CDP port on Chrome (default: 18800)
#   AGENT_BROWSER_NO_SANDBOX        — Disable Chromium sandbox (default: 1)
#   AGENT_BROWSER_VIEWPORT_W        — Default viewport width (default: 1280)
#   AGENT_BROWSER_VIEWPORT_H        — Default viewport height (default: 720)
#   AGENT_BROWSER_SESSION            — Session name (default: "default")
#   AGENT_BROWSER_DEBUG              — Enable debug logging (default: 0)
#   OPENCLAW_GATEWAY_ARGS            — Extra args for gateway (default: "--allow-unconfigured")
#   OPENCLAW_GATEWAY_TOKEN           — Gateway auth token (required for relay)
#   OPENCLAW_BROWSER_DEFAULT_PROFILE — Default browser profile (default: "chrome")
#   OPENCLAW_RELAY_PORT              — Extension relay port (default: 18792, derived from gateway port)
#
set -euo pipefail

export DISPLAY=:1
export HOME="${HOME:-/home/node}"
export XDG_CONFIG_HOME="${HOME}/.config"
export XDG_CACHE_HOME="${HOME}/.cache"

STREAM_PORT="${AGENT_BROWSER_STREAM_PORT:-9223}"
DAEMON_PORT="${AGENT_BROWSER_DAEMON_PORT:-9224}"
VIEWPORT_W="${AGENT_BROWSER_VIEWPORT_W:-1280}"
VIEWPORT_H="${AGENT_BROWSER_VIEWPORT_H:-720}"
CDP_PORT="${AGENT_BROWSER_CDP_PORT:-18800}"
GATEWAY_ARGS="${OPENCLAW_GATEWAY_ARGS:---allow-unconfigured}"
DEFAULT_PROFILE="${OPENCLAW_BROWSER_DEFAULT_PROFILE:-chrome}"
GATEWAY_TOKEN="${OPENCLAW_GATEWAY_TOKEN:-}"

# Persistent Chrome profile — survives browser restarts, preserves login sessions
CHROME_PROFILE="${AGENT_BROWSER_CHROME_PROFILE:-${HOME}/.config/chrome-profile}"

# Ensure dirs exist
mkdir -p "${HOME}/.agent-browser" "${XDG_CONFIG_HOME}" "${XDG_CACHE_HOME}" "${CHROME_PROFILE}" "${HOME}/.openclaw"

# ── 0. Configure gateway for relay mode ──────────────────────────
# Write openclaw.json with browser relay enabled.
# The gateway reads this at startup and auto-starts the extension relay
# server for any profile with driver: "extension".
OPENCLAW_CONFIG="${HOME}/.openclaw/openclaw.json"
if [ ! -f "${OPENCLAW_CONFIG}" ]; then
  echo "[relay] Writing initial gateway config (defaultProfile=${DEFAULT_PROFILE})..."

  # Generate a random token if none provided
  if [ -z "${GATEWAY_TOKEN}" ]; then
    GATEWAY_TOKEN=$(node -e "console.log(require('crypto').randomBytes(32).toString('hex'))")
    export OPENCLAW_GATEWAY_TOKEN="${GATEWAY_TOKEN}"
    echo "[relay] Generated gateway token: ${GATEWAY_TOKEN:0:8}..."
  fi

  cat > "${OPENCLAW_CONFIG}" <<JSONEOF
{
  "gateway": {
    "port": 18789,
    "auth": {
      "token": "${GATEWAY_TOKEN}"
    }
  },
  "browser": {
    "enabled": true,
    "defaultProfile": "${DEFAULT_PROFILE}",
    "profiles": {
      "openclaw": {
        "cdpPort": ${CDP_PORT},
        "color": "#FF4500"
      }
    }
  }
}
JSONEOF
  echo "[relay] Config written to ${OPENCLAW_CONFIG}"
else
  echo "[relay] Existing config found at ${OPENCLAW_CONFIG}, skipping generation."
  # Ensure OPENCLAW_GATEWAY_TOKEN is set from config if not in env
  if [ -z "${GATEWAY_TOKEN}" ]; then
    GATEWAY_TOKEN=$(node -e "
try {
  const cfg = JSON.parse(require('fs').readFileSync('${OPENCLAW_CONFIG}', 'utf8'));
  const t = cfg?.gateway?.auth?.token;
  if (t) process.stdout.write(t);
} catch {}
" 2>/dev/null || true)
    if [ -n "${GATEWAY_TOKEN}" ]; then
      export OPENCLAW_GATEWAY_TOKEN="${GATEWAY_TOKEN}"
      echo "[relay] Read gateway token from config: ${GATEWAY_TOKEN:0:8}..."
    fi
  fi
fi

# ── 1. Start Xvfb (virtual framebuffer) ─────────────────────────
echo "[relay] Starting Xvfb on display :1..."
Xvfb :1 -screen 0 "${VIEWPORT_W}x${VIEWPORT_H}x24" -ac -nolisten tcp &
XVFB_PID=$!
sleep 0.5

# ── 2. Find Chrome binary ────────────────────────────────────────
# PRIORITY: Use real Google Chrome Stable (not Playwright's Chromium).
# Google fingerprints Playwright's patched Chromium build and blocks OAuth.
# Real Chrome has a recognized stable version and passes all detection.
CHROME_BIN=""

# Strategy 1: Real Google Chrome (preferred — passes Google OAuth)
for candidate in /usr/bin/google-chrome-stable /usr/bin/google-chrome /opt/google/chrome/google-chrome; do
  if [ -x "${candidate}" ]; then
    CHROME_BIN="${candidate}"
    break
  fi
done

# Strategy 2: System Chromium (fallback)
if [ -z "${CHROME_BIN}" ]; then
  for candidate in /usr/bin/chromium /usr/bin/chromium-browser; do
    if [ -x "${candidate}" ]; then
      CHROME_BIN="${candidate}"
      break
    fi
  done
fi

# Strategy 3: Playwright's Chromium (last resort — may fail Google OAuth)
if [ -z "${CHROME_BIN}" ]; then
  export PLAYWRIGHT_BROWSERS_PATH="${PLAYWRIGHT_BROWSERS_PATH:-/home/node/.cache/ms-playwright}"
  if [ -d "${PLAYWRIGHT_BROWSERS_PATH}" ]; then
    CHROME_BIN=$(find "${PLAYWRIGHT_BROWSERS_PATH}" -name "chrome" -type f -executable 2>/dev/null | head -1)
  fi
fi

if [ -z "${CHROME_BIN}" ]; then
  echo "[relay] ERROR: Chromium binary not found. Cannot start browser."
  exit 1
fi
echo "[relay] Using Chrome: ${CHROME_BIN}"

# ── 3. Launch Chrome directly (stealth — no Playwright markers) ──
echo "[relay] Launching Chrome directly (stealth mode)..."
echo "[relay]   CDP port: ${CDP_PORT}"
echo "[relay]   Profile: ${CHROME_PROFILE}"
echo "[relay]   Viewport: ${VIEWPORT_W}x${VIEWPORT_H}"

"${CHROME_BIN}" \
  --remote-debugging-port="${CDP_PORT}" \
  --remote-debugging-address=127.0.0.1 \
  --user-data-dir="${CHROME_PROFILE}" \
  --disable-blink-features=AutomationControlled \
  --disable-infobars \
  --no-first-run \
  --no-default-browser-check \
  --disable-background-networking \
  --disable-sync \
  --disable-translate \
  --metrics-recording-only \
  --no-sandbox \
  --disable-setuid-sandbox \
  --disable-dev-shm-usage \
  --use-gl=angle \
  --use-angle=swiftshader \
  --enable-unsafe-swiftshader \
  --window-size="${VIEWPORT_W},${VIEWPORT_H}" \
  --window-position=0,0 \
  about:blank &
CHROME_PID=$!

# Wait for Chrome CDP to be ready
echo "[relay] Waiting for Chrome CDP on port ${CDP_PORT}..."
for i in $(seq 1 30); do
  if curl -sf "http://127.0.0.1:${CDP_PORT}/json/version" >/dev/null 2>&1; then
    echo "[relay] Chrome CDP ready on port ${CDP_PORT}."
    break
  fi
  sleep 0.5
done

if ! curl -sf "http://127.0.0.1:${CDP_PORT}/json/version" >/dev/null 2>&1; then
  echo "[relay] Warning: Chrome CDP not responding after 15s. Continuing anyway..."
fi

# ── 3b. Inject stealth scripts via CDP ───────────────────────────
echo "[relay] Injecting stealth scripts into Chrome via CDP..."
STEALTH_SCRIPT='
// 1. navigator.webdriver → undefined
Object.defineProperty(Navigator.prototype, "webdriver", { get: () => undefined, configurable: true });
// 2. navigator.languages
Object.defineProperty(Navigator.prototype, "languages", { get: () => ["en-US", "en"] });
// 3. navigator.plugins — inject realistic plugin array
Object.defineProperty(Navigator.prototype, "plugins", { get: () => {
  const p = { 0: { type: "application/x-google-chrome-pdf", suffixes: "pdf", description: "Portable Document Format", enabledPlugin: null },
              1: { type: "application/pdf", suffixes: "pdf", description: "Portable Document Format", enabledPlugin: null },
              length: 5, item: (i) => p[i], namedItem: (n) => p[n], refresh: () => {} };
  p[0] = { name: "Chrome PDF Plugin", filename: "internal-pdf-viewer", description: "Portable Document Format", length: 1, item: () => p[0][0], namedItem: () => null, [0]: p[0] };
  p[1] = { name: "Chrome PDF Viewer", filename: "mhjfbmdgcfjbbpaeojofohoefgiehjai", description: "", length: 1, item: () => p[1][0], namedItem: () => null, [0]: p[1] };
  p[2] = { name: "Native Client", filename: "internal-nacl-plugin", description: "", length: 2, item: (i) => p[2][i], namedItem: () => null };
  p[3] = { name: "Chromium PDF Plugin", filename: "internal-pdf-viewer", description: "", length: 1, item: () => p[3][0], namedItem: () => null };
  p[4] = { name: "Chromium PDF Viewer", filename: "internal-pdf-viewer", description: "", length: 1, item: () => p[4][0], namedItem: () => null };
  return p;
}});
// 4. window.chrome runtime
if (!window.chrome) { window.chrome = {}; }
if (!window.chrome.runtime) { window.chrome.runtime = { connect: () => {}, sendMessage: () => {}, id: undefined }; }
// 5. Notification.permission
if (typeof Notification !== "undefined") {
  Object.defineProperty(Notification, "permission", { get: () => "default", configurable: true });
}
// 6. navigator.permissions.query override
const origQuery = navigator.permissions.query.bind(navigator.permissions);
navigator.permissions.query = (params) => params.name === "notifications" ?
  Promise.resolve({ state: Notification.permission }) : origQuery(params);
// 7. Remove Playwright globals
delete window.__playwright; delete window.__pw_manual; delete window.__pw_d;
for (const k of Object.keys(window)) { if (k.startsWith("__pw_")) delete window[k]; }
// 8. Function.prototype.toString cloaking
const origToString = Function.prototype.toString;
Function.prototype.toString = function() {
  if (this === navigator.permissions.query) return "function query() { [native code] }";
  if (this === Function.prototype.toString) return "function toString() { [native code] }";
  return origToString.call(this);
};
'

PAGE_WS_URLS=$(curl -sf "http://127.0.0.1:${CDP_PORT}/json" 2>/dev/null | python3 -c "
import sys, json
targets = json.load(sys.stdin)
for t in targets:
    if t.get('type') == 'page' and 'webSocketDebuggerUrl' in t:
        print(t['webSocketDebuggerUrl'])
" 2>/dev/null || true)

if [ -n "${PAGE_WS_URLS}" ]; then
  ESCAPED_SCRIPT=$(echo "${STEALTH_SCRIPT}" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read()))")
  
  for ws_url in ${PAGE_WS_URLS}; do
    node -e "
const ws = new (require('ws'))('${ws_url}');
let id = 0;
ws.on('open', () => {
  ws.send(JSON.stringify({id: ++id, method: 'Page.enable'}));
  ws.send(JSON.stringify({id: ++id, method: 'Page.addScriptToEvaluateOnNewDocument', params: {source: ${ESCAPED_SCRIPT}}}));
  ws.send(JSON.stringify({id: ++id, method: 'Runtime.enable'}));
  ws.send(JSON.stringify({id: ++id, method: 'Runtime.evaluate', params: {expression: ${ESCAPED_SCRIPT}}}));
});
let done = 0;
ws.on('message', (m) => { done++; if (done >= 4) { ws.close(); process.exit(0); } });
setTimeout(() => process.exit(0), 5000);
" 2>/dev/null && echo "[relay] Stealth injected on page: ${ws_url}" || true
  done
  echo "[relay] Stealth scripts injected on all pages."
else
  echo "[relay] Warning: No page targets found for stealth injection."
fi

# ── 4. Start agent-browser daemon ───────────────────────────────
echo "[relay] Starting agent-browser daemon..."
echo "[relay]   Stream port: ${STREAM_PORT}"
echo "[relay]   Daemon port: ${DAEMON_PORT}"

export AGENT_BROWSER_STREAM_PORT="${STREAM_PORT}"
export AGENT_BROWSER_DAEMON=1
export AGENT_BROWSER_HEADED=1
export AGENT_BROWSER_SESSION="${AGENT_BROWSER_SESSION:-default}"

DAEMON_JS="$(find /opt/agent-browser/node_modules/agent-browser -name daemon.js -path '*/dist/*' | head -1)"
if [ -z "${DAEMON_JS}" ]; then
  echo "[relay] agent-browser daemon.js not found, using CLI auto-daemon..."
  npx --prefix /opt/agent-browser agent-browser open about:blank --headless &
  DAEMON_PID=$!
else
  echo "[relay] Starting daemon from ${DAEMON_JS}..."
  node "${DAEMON_JS}" &
  DAEMON_PID=$!
fi

# Wait for daemon socket
echo "[relay] Waiting for agent-browser daemon socket..."
for i in $(seq 1 60); do
  if [ -S "${HOME}/.agent-browser/${AGENT_BROWSER_SESSION}.sock" ] 2>/dev/null; then
    echo "[relay] Agent-browser daemon socket ready."
    break
  fi
  sleep 0.5
done

if [ ! -S "${HOME}/.agent-browser/${AGENT_BROWSER_SESSION}.sock" ] 2>/dev/null; then
  echo "[relay] Warning: Agent-browser daemon socket not found after 30s. Continuing anyway..."
fi

# ── 5. Connect daemon to Chrome via CDP ──────────────────────────
SOCK="${HOME}/.agent-browser/${AGENT_BROWSER_SESSION}.sock"
if [ -S "${SOCK}" ]; then
  echo "[relay] Connecting daemon to Chrome via CDP port ${CDP_PORT}..."
  CONNECT_CMD="{\"id\":\"auto-connect\",\"action\":\"launch\",\"cdpPort\":${CDP_PORT}}"
  RESP=$(echo "${CONNECT_CMD}" | socat -t10 - UNIX-CONNECT:"${SOCK}" 2>/dev/null || echo '{"error":"socat failed"}')
  if echo "${RESP}" | grep -q '"success":true'; then
    echo "[relay] Daemon connected to Chrome via CDP successfully."
  else
    echo "[relay] CDP connect response: ${RESP}"
    echo "[relay] Retrying with CDP URL..."
    CONNECT_CMD2="{\"id\":\"auto-connect2\",\"action\":\"launch\",\"cdpUrl\":\"http://127.0.0.1:${CDP_PORT}\"}"
    RESP2=$(echo "${CONNECT_CMD2}" | socat -t10 - UNIX-CONNECT:"${SOCK}" 2>/dev/null || echo '{"error":"socat failed"}')
    if echo "${RESP2}" | grep -q '"success":true'; then
      echo "[relay] Daemon connected to Chrome via CDP URL."
    else
      echo "[relay] Warning: Failed to connect daemon to Chrome: ${RESP2}"
    fi
  fi
fi

echo "[relay] Agent-browser sidecar ready (PID: ${DAEMON_PID}, Chrome PID: ${CHROME_PID})."

# ── 6. Print relay connection info ───────────────────────────────
# Derive the relay auth token (HMAC-SHA256 of gateway token + port).
# This is the token users configure in the Chrome extension — NOT the
# gateway token. Users switch gateways by changing the domain only.
RELAY_PORT="${OPENCLAW_RELAY_PORT:-18792}"
RELAY_AUTH_TOKEN=""
if [ -n "${GATEWAY_TOKEN}" ]; then
  RELAY_AUTH_TOKEN=$(node -e "
const {createHmac} = require('crypto');
const token = createHmac('sha256', '${GATEWAY_TOKEN}')
  .update('openclaw-extension-relay-v1:${RELAY_PORT}')
  .digest('hex');
process.stdout.write(token);
" 2>/dev/null || true)
fi

echo ""
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║  OpenClaw Gateway + Chrome Browser Relay                    ║"
echo "╠══════════════════════════════════════════════════════════════╣"
echo "║                                                            ║"
echo "║  Gateway:       http://0.0.0.0:18789                      ║"
echo "║  Browser Ctrl:  http://127.0.0.1:18791                    ║"
echo "║  Relay (ext):   ws://0.0.0.0:${RELAY_PORT}                       ║"
echo "║  Stream:        ws://0.0.0.0:${STREAM_PORT}                       ║"
echo "║  CDP (managed): http://127.0.0.1:${CDP_PORT}                    ║"
echo "║                                                            ║"
echo "║  Default profile: ${DEFAULT_PROFILE}                              ║"
echo "║                                                            ║"
echo "║  Chrome Extension Setup:                                   ║"
echo "║  1. Install extension: openclaw browser extension install  ║"
echo "║  2. Load in Chrome: chrome://extensions → Load unpacked    ║"
echo "║  3. Set relay URL + token in extension options             ║"
echo "║  4. Click extension icon on any tab → badge shows ON       ║"
echo "║                                                            ║"
if [ -n "${RELAY_AUTH_TOKEN}" ]; then
echo "║  Relay token (use this in the extension, NOT gateway token)║"
echo "║  ${RELAY_AUTH_TOKEN}  ║"
fi
echo "╚══════════════════════════════════════════════════════════════╝"
echo ""

# ── 7. Start OpenClaw gateway (foreground) ───────────────────────
echo "[relay] Starting OpenClaw gateway..."
# shellcheck disable=SC2086
exec node /app/openclaw.mjs gateway ${GATEWAY_ARGS}
