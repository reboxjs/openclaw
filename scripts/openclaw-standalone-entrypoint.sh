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

# ── 2. Find Chromium binary ─────────────────────────────────────
# Playwright installs Chromium under PLAYWRIGHT_BROWSERS_PATH.
# We launch it directly (NOT via Playwright) to avoid --enable-automation.
export PLAYWRIGHT_BROWSERS_PATH="${PLAYWRIGHT_BROWSERS_PATH:-/home/node/.cache/ms-playwright}"
CHROME_BIN=""

# Strategy 1: Find the chrome binary in Playwright's install dir
if [ -d "${PLAYWRIGHT_BROWSERS_PATH}" ]; then
  CHROME_BIN=$(find "${PLAYWRIGHT_BROWSERS_PATH}" -name "chrome" -type f -executable 2>/dev/null | head -1)
fi

# Strategy 2: Check common system paths
if [ -z "${CHROME_BIN}" ]; then
  for candidate in /usr/bin/chromium /usr/bin/chromium-browser /usr/bin/google-chrome; do
    if [ -x "${candidate}" ]; then
      CHROME_BIN="${candidate}"
      break
    fi
  done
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
