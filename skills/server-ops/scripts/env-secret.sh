#!/usr/bin/env bash
# env-secret.sh: put ONE secret (an API key, a password) into a site's .env. Runs on YOUR LAPTOP,
# in YOUR terminal: Claude only tells you the command (item 86).
#
#   bash env-secret.sh <host> <domain> <KEY> [--dry-run]
#   bash env-secret.sh web1 shop.example.com STRIPE_SECRET
#
# You paste the value into a hidden prompt (nothing appears, like sudo's password prompt). You
# see only its length and last 4 characters, to check it's the right one. It goes over YOUR SSH
# connection, on the stream (never on a command line, never in a file, never in the chat), into
# shared/.env; the old file is kept, and the app is made to use the new value (optimize, workers
# restarted, health check). See env.sh.
#
# It refuses to run without a real terminal (a pipe, or Claude Code's ! prefix): there would be
# nothing to hide the input in, and it means an AI can never drive it.
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_RE='^[A-Za-z0-9_][A-Za-z0-9._-]{0,62}$'
DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
KEY_RE='^[A-Z][A-Z0-9_]{0,63}$'

DRY=0 ARGS=()
for a in "$@"; do [ "$a" = "--dry-run" ] && DRY=1 || ARGS+=("$a"); done
set -- "${ARGS[@]+"${ARGS[@]}"}"
host="${1:-}" domain="${2:-}" key="${3:-}"
if ! [[ "$host" =~ $HOST_RE && "$domain" =~ $DOMAIN_RE && "$key" =~ $KEY_RE ]] || [ "$#" -ne 3 ]; then
    echo "Usage: bash env-secret.sh <host> <domain> <KEY> [--dry-run]   (KEY in capitals, like STRIPE_SECRET)" >&2
    exit 2
fi
[ "$key" != APP_KEY ] || { echo "APP_KEY is made on the server, never pasted: ask Claude to \"set the APP_KEY of $domain\" (env.sh app-key)." >&2; exit 2; }

if [ "$DRY" -eq 1 ]; then
    exec bash "$SCRIPTS_DIR/run.sh" "$host" env.sh "$domain" secret "$key" --dry-run < /dev/null
fi

if [ ! -t 0 ] || [ ! -t 1 ]; then
    echo "Run this in your own terminal (not through Claude, not in a pipe): the value is typed into a hidden prompt." >&2
    exit 2
fi

echo "Setting $key for $domain on $host."
case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) echo "Paste with Shift+Insert or right-click > Paste (Ctrl+V doesn't paste in Git Bash)." ;;
esac
printf 'Value (hidden: nothing appears while you paste or type), then Enter: '
value=""
IFS= read -rs value || true
echo
# Copying often brings a trailing newline, a CR or spaces: they'd make the key "invalid".
value="${value//$'\r'/}"
value="${value#"${value%%[![:space:]]*}"}"
value="${value%"${value##*[![:space:]]}"}"
[ -n "$value" ] || { echo "Nothing was pasted: nothing changed." >&2; exit 2; }

len=${#value}
if [ "$len" -ge 12 ]; then hint="ends with ...${value: -4}"; else hint="too short to show its end safely"; fi
printf 'Received %d characters, %s. Send it to %s on %s? [y/N] ' "$len" "$hint" "$domain" "$host"
answer=""
read -r answer < /dev/tty || true
case "$answer" in
    y|Y|yes) ;;
    *) value=""; echo "Not sent: nothing changed."; exit 0 ;;
esac

set +e
printf '%s\n' "$value" | SERVIO_STREAM_FROM_FILE=1 bash "$SCRIPTS_DIR/run.sh" "$host" env.sh "$domain" secret "$key"
rc=$?
set -e
value=""
exit "$rc"
