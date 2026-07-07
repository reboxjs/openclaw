#!/usr/bin/env bash
# ─── OpenClaw Standalone Gateway + Agent-Browser Entrypoint ──────
# Starts Xvfb, launches Chrome DIRECTLY (bypassing Playwright's
# --enable-automation flag), then connects the agent-browser daemon
# via CDP for a stealth browser that passes Google login.
#
# Architecture:
#   1. Xvfb provides virtual display
#   2. Chrome launched directly (no --enable-automation, no webdriver=true)
#   3. Agent-browser daemon starts and connects via CDP
#   4. StreamServer delivers live viewport frames to Screen page
#   5. Gateway browser tool connects via same CDP endpoint
#
# Environment variables:
#   AGENT_BROWSER_STREAM_PORT   — StreamServer port (default: 9223)
#   AGENT_BROWSER_DAEMON_PORT   — Daemon TCP port (default: 9224)
#   AGENT_BROWSER_CDP_PORT      — CDP port on Chrome (default: 18800)
#   AGENT_BROWSER_NO_SANDBOX    — Disable Chromium sandbox (default: 1)
#   AGENT_BROWSER_VIEWPORT_W    — Default viewport width (default: 1280)
#   AGENT_BROWSER_VIEWPORT_H   — Default viewport height (default: 720)
#   AGENT_BROWSER_SESSION       — Session name (default: "default")
#   AGENT_BROWSER_DEBUG         — Enable debug logging (default: 0)
#   OPENCLAW_GATEWAY_ARGS       — Extra args for gateway (default: "--allow-unconfigured")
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

# Persistent Chrome profile — survives browser restarts, preserves login sessions
CHROME_PROFILE="${AGENT_BROWSER_CHROME_PROFILE:-${HOME}/.config/chrome-profile}"

# Ensure dirs exist
mkdir -p "${HOME}/.agent-browser" "${XDG_CONFIG_HOME}" "${XDG_CACHE_HOME}" "${CHROME_PROFILE}"

# ── 1. Start Xvfb (virtual framebuffer) ─────────────────────────
echo "[standalone] Starting Xvfb on display :1..."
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
  echo "[standalone] ERROR: Chromium binary not found. Cannot start browser."
  exit 1
fi
echo "[standalone] Using Chromium: ${CHROME_BIN}"

# ── 3. Launch Chrome directly (stealth — no Playwright markers) ──
# Key: By launching Chrome ourselves instead of through Playwright,
# we avoid the --enable-automation flag that Playwright injects.
# This means:
#   - navigator.webdriver starts as FALSE (not true)
#   - No "Chrome is being controlled" infobar
#   - Google OAuth works because the browser looks genuine
#
# Anti-detection flags:
#   --disable-blink-features=AutomationControlled — extra webdriver protection
#   --disable-infobars — no automation banners
#   --user-data-dir — persistent profile (preserves login sessions)
echo "[standalone] Launching Chrome directly (stealth mode)..."
echo "[standalone]   CDP port: ${CDP_PORT}"
echo "[standalone]   Profile: ${CHROME_PROFILE}"
echo "[standalone]   Viewport: ${VIEWPORT_W}x${VIEWPORT_H}"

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
echo "[standalone] Waiting for Chrome CDP on port ${CDP_PORT}..."
for i in $(seq 1 30); do
  if curl -sf "http://127.0.0.1:${CDP_PORT}/json/version" >/dev/null 2>&1; then
    echo "[standalone] Chrome CDP ready on port ${CDP_PORT}."
    break
  fi
  sleep 0.5
done

if ! curl -sf "http://127.0.0.1:${CDP_PORT}/json/version" >/dev/null 2>&1; then
  echo "[standalone] Warning: Chrome CDP not responding after 15s. Continuing anyway..."
fi

# ── 3b. Inject stealth scripts via CDP ───────────────────────────
# Since Chrome is launched directly (not via Playwright), we inject
# stealth overrides via CDP's Page.addScriptToEvaluateOnNewDocument
# so every new page/tab gets the patches automatically.
echo "[standalone] Injecting stealth scripts into Chrome via CDP..."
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

# Get all page targets and inject stealth
PAGE_WS_URLS=$(curl -sf "http://127.0.0.1:${CDP_PORT}/json" 2>/dev/null | python3 -c "
import sys, json
targets = json.load(sys.stdin)
for t in targets:
    if t.get('type') == 'page' and 'webSocketDebuggerUrl' in t:
        print(t['webSocketDebuggerUrl'])
" 2>/dev/null || true)

if [ -n "${PAGE_WS_URLS}" ]; then
  # Use node to inject via CDP since we need WebSocket
  ESCAPED_SCRIPT=$(echo "${STEALTH_SCRIPT}" | python3 -c "import sys,json; print(json.dumps(sys.stdin.read()))")
  
  for ws_url in ${PAGE_WS_URLS}; do
    node -e "
const ws = new (require('ws'))('${ws_url}');
let id = 0;
ws.on('open', () => {
  // Enable page domain
  ws.send(JSON.stringify({id: ++id, method: 'Page.enable'}));
  // Add script to run on every new document
  ws.send(JSON.stringify({id: ++id, method: 'Page.addScriptToEvaluateOnNewDocument', params: {source: ${ESCAPED_SCRIPT}}}));
  // Also evaluate on current page
  ws.send(JSON.stringify({id: ++id, method: 'Runtime.enable'}));
  ws.send(JSON.stringify({id: ++id, method: 'Runtime.evaluate', params: {expression: ${ESCAPED_SCRIPT}}}));
});
let done = 0;
ws.on('message', (m) => { done++; if (done >= 4) { ws.close(); process.exit(0); } });
setTimeout(() => process.exit(0), 5000);
" 2>/dev/null && echo "[standalone] Stealth injected on page: ${ws_url}" || true
  done
  echo "[standalone] Stealth scripts injected on all pages."
else
  echo "[standalone] Warning: No page targets found for stealth injection."
fi

# ── 4. Start agent-browser daemon ───────────────────────────────
echo "[standalone] Starting agent-browser daemon..."
echo "[standalone]   Stream port: ${STREAM_PORT}"
echo "[standalone]   Daemon port: ${DAEMON_PORT}"

export AGENT_BROWSER_STREAM_PORT="${STREAM_PORT}"
export AGENT_BROWSER_DAEMON=1
# Headed mode on Xvfb — not headless
export AGENT_BROWSER_HEADED=1
export AGENT_BROWSER_SESSION="${AGENT_BROWSER_SESSION:-default}"

DAEMON_JS="$(find /opt/agent-browser/node_modules/agent-browser -name daemon.js -path '*/dist/*' | head -1)"
if [ -z "${DAEMON_JS}" ]; then
  echo "[standalone] agent-browser daemon.js not found, using CLI auto-daemon..."
  npx --prefix /opt/agent-browser agent-browser open about:blank --headless &
  DAEMON_PID=$!
else
  echo "[standalone] Starting daemon from ${DAEMON_JS}..."
  node "${DAEMON_JS}" &
  DAEMON_PID=$!
fi

# Wait for daemon socket
echo "[standalone] Waiting for agent-browser daemon socket..."
for i in $(seq 1 60); do
  if [ -S "${HOME}/.agent-browser/${AGENT_BROWSER_SESSION}.sock" ] 2>/dev/null; then
    echo "[standalone] Agent-browser daemon socket ready."
    break
  fi
  sleep 0.5
done

if [ ! -S "${HOME}/.agent-browser/${AGENT_BROWSER_SESSION}.sock" ] 2>/dev/null; then
  echo "[standalone] Warning: Agent-browser daemon socket not found after 30s. Continuing anyway..."
fi

# ── 5. Connect daemon to Chrome via CDP ──────────────────────────
# Instead of telling the daemon to "launch" a new browser (which would go
# through Playwright and inject --enable-automation), we tell it to CONNECT
# to the Chrome instance we already launched directly.
SOCK="${HOME}/.agent-browser/${AGENT_BROWSER_SESSION}.sock"
if [ -S "${SOCK}" ]; then
  echo "[standalone] Connecting daemon to Chrome via CDP port ${CDP_PORT}..."
  CONNECT_CMD="{\"id\":\"auto-connect\",\"action\":\"launch\",\"cdpPort\":${CDP_PORT}}"
  RESP=$(echo "${CONNECT_CMD}" | socat -t10 - UNIX-CONNECT:"${SOCK}" 2>/dev/null || echo '{"error":"socat failed"}')
  if echo "${RESP}" | grep -q '"success":true'; then
    echo "[standalone] Daemon connected to Chrome via CDP successfully."
  else
    echo "[standalone] CDP connect response: ${RESP}"
    # Fallback: try with full URL
    echo "[standalone] Retrying with CDP URL..."
    CONNECT_CMD2="{\"id\":\"auto-connect2\",\"action\":\"launch\",\"cdpUrl\":\"http://127.0.0.1:${CDP_PORT}\"}"
    RESP2=$(echo "${CONNECT_CMD2}" | socat -t10 - UNIX-CONNECT:"${SOCK}" 2>/dev/null || echo '{"error":"socat failed"}')
    if echo "${RESP2}" | grep -q '"success":true'; then
      echo "[standalone] Daemon connected to Chrome via CDP URL."
    else
      echo "[standalone] Warning: Failed to connect daemon to Chrome: ${RESP2}"
    fi
  fi
fi

echo "[standalone] Agent-browser sidecar ready (PID: ${DAEMON_PID}, Chrome PID: ${CHROME_PID})."

# ── 6. Start OpenClaw gateway (foreground) ───────────────────────
echo "[standalone] Starting OpenClaw gateway..."
# shellcheck disable=SC2086
exec node /app/openclaw.mjs gateway ${GATEWAY_ARGS}
