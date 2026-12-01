#!/usr/bin/env bash
# report.sh: a server report as ONE static HTML page on your laptop (item 89). READ-ONLY.
#
#   bash report.sh <host> [domain]
#
# Runs only read-only scripts through run.sh (inventory, health, security-check, and
# deploy-history per site), adds the backups on THIS laptop (~/ServioBackups), and writes
#   ~/ServioReports/<host>-<time>.html        (or $SERVIO_REPORT_DIR; mode 600, outside any repo)
# Problems first, each with the sentence to say to Claude. A snapshot: "as of <time>" at the top.
#
# Nothing the scripts don't already show (their output is masked on the server: no secrets). The
# page has no scripts from the web, no network calls and no storage; every value from a server is
# escaped before it goes into the HTML.
#
# The server's firewall limits new SSH connections (6 in 30 seconds), so the calls are spaced out
# ($SERVIO_REPORT_PAUSE, 6 seconds): a report of a server with 3 sites takes about a minute.
#
# Exit codes: 0 written, 2 wrong input, 6 couldn't connect (from run.sh), 1 anything else.
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_RE='^[A-Za-z0-9_][A-Za-z0-9._-]{0,62}$'
DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
OUT_DIR="${SERVIO_REPORT_DIR:-$HOME/ServioReports}"
BACKUP_DIR="${SERVIO_BACKUP_DIR:-$HOME/ServioBackups}"
PAUSE="${SERVIO_REPORT_PAUSE:-6}"
RUN="${SERVIO_REPORT_RUN:-$SCRIPTS_DIR/run.sh}"     # tests replace it with a fake

host="${1:-}" only="${2:-}"
[[ "$host" =~ $HOST_RE ]] && [ "$#" -le 2 ] || { echo "Usage: bash report.sh <host> [domain]" >&2; exit 2; }
[ -z "$only" ] || [[ "$only" =~ $DOMAIN_RE ]] || { echo "Invalid domain '$only'." >&2; exit 2; }
[[ "$PAUSE" =~ ^[0-9]{1,2}$ ]] || PAUSE=6

umask 077
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

calls=0
# fetch <name> <script> [args]: one read-only script's output into $work/<name>. Spaced out.
fetch() {
    local name="$1"; shift
    [ "$calls" -eq 0 ] || sleep "$PAUSE"
    calls=$((calls + 1))
    echo "  $*" >&2
    if bash "$RUN" "$host" "$@" > "$work/$name" 2>&1; then echo 0 > "$work/$name.rc"; else echo $? > "$work/$name.rc"; fi
}

echo "Collecting the report of $host (read-only, about ${PAUSE}s between calls)..." >&2
fetch inventory inventory.sh
rc="$(cat "$work/inventory.rc")"
if [ "$rc" != 0 ]; then
    cat "$work/inventory" >&2
    echo "Couldn't read the inventory of $host (exit $rc): no report written." >&2
    exit "$rc"
fi
fetch health health.sh
fetch security security-check.sh

# The sites to look into: Servio's own (SERVIO_SITE_MANAGED=yes), or just the one asked for.
sites="$(awk -F= '/^SERVIO_SITE=/ { s = $2 } /^SERVIO_SITE_MANAGED=yes$/ { print s }' "$work/inventory" | grep -E "$DOMAIN_RE" || true)"
[ -z "$only" ] || sites="$(printf '%s\n' "$sites" | grep -Fx "$only" || true)"
[ -z "$only" ] || [ -n "$sites" ] || { echo "$only isn't a Servio site on $host (inventory shows the sites)." >&2; exit 2; }
for d in $sites; do fetch "history-$d" deploy-history.sh "$d" 10; done

# Backups on THIS laptop: kind|domain|count|newest name|newest bytes|total bytes
for d in $sites; do
    for kind in db files; do
        dir="$BACKUP_DIR/$host/$d"
        list="$(ls -1 "$dir" 2>/dev/null | grep -E "^$(printf '%s' "$d" | sed 's/\./\\./g')-$kind-[0-9]{8}-[0-9]{6}\.(sql|tar)\.gz\.age$" | sort || true)"
        count="$(printf '%s' "$list" | grep -c . || true)"
        newest="$(printf '%s\n' "$list" | tail -n 1)"
        nbytes=0 total=0
        if [ -n "$newest" ]; then
            nbytes="$(wc -c < "$dir/$newest" | tr -d ' ')"
            for f in $list; do total=$((total + $(wc -c < "$dir/$f" | tr -d ' '))); done
        fi
        echo "$kind|$d|$count|$newest|$nbytes|$total"
    done
done > "$work/backups"

mkdir -p "$OUT_DIR"
stamp="$(date +%Y%m%d-%H%M%S)"
out="$OUT_DIR/$host-$stamp.html"
VERSION="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$SCRIPTS_DIR/../../../.claude-plugin/plugin.json" 2>/dev/null | head -n 1)"

perl "$SCRIPTS_DIR/report-html.pl" "$work" "$host" "$(date '+%Y-%m-%d %H:%M')" "${VERSION:-unknown}" "$only" > "$out"
chmod 600 "$out" 2>/dev/null || true
echo "Report written: $out"
case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) command -v cygpath >/dev/null 2>&1 && echo "  (in Windows: $(cygpath -w "$out"))" ;; esac
echo "SERVIO_REPORT=$out"
