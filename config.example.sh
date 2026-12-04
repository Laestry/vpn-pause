# vpn-pause settings. Copy to config.sh (or run `./vpn-pause learn`) and edit.

# Apps to pause when the VPN is down.
#   "Name.app" -> every process running from that app bundle (e.g. Claude.app)
#   "name"     -> processes with exactly that name (e.g. the `claude` CLI)
# Child processes (helpers, MCP servers, shell commands) are paused too.
APPS=(
  "Claude.app"
  "Antigravity.app"
  # "ChatGPT.app"
  # "Telegram.app"
  # "claude"
)

# Public IPs your VPN gives you. Apps run only while your IP matches one.
#   "203.0.113.7"   -> exact address
#   "203.0.113."    -> any address starting with this (end with a dot)
# `./vpn-pause learn` appends your current IP below.
ALLOWED=(
)

# Seconds between checks.
INTERVAL=2

# Seconds per IP-lookup request before trying the next service.
TIMEOUT=2

# Quit the apps if the VPN is not back after this many seconds. 0 = never, just stay paused.
KILL_AFTER=0

# macOS notifications on pause/resume. 1 = on, 0 = off.
NOTIFY=1
