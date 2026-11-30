#!/usr/bin/env bash
# env-edit.sh: edit a site's whole .env in YOUR editor. Runs on YOUR LAPTOP, in YOUR terminal:
# Claude only tells you the command (item 86). For one secret, env-secret.sh is simpler.
#
#   bash env-edit.sh <host> <domain>
#   bash env-edit.sh <host> <domain> --retry <folder>     upload an edited copy again (after a failure)
#
#   1. downloads shared/.env over YOUR SSH connection into a private temp folder on this laptop
#   2. opens it in your editor and waits until you CLOSE it (saving alone does nothing):
#      $VISUAL / $EDITOR, else VS Code (code --wait), else Notepad (Windows), TextEdit (macOS) or nano
#   3. cleans it: a BOM removed, Windows line endings (CRLF) made LF. Checks it: UTF-8, every line
#      KEY=value / a comment / empty, curly quotes (“ ” from TextEdit's smart quotes) warned about
#   4. shows which KEY NAMES were added, changed or removed (never a value) and asks before sending
#   5. uploads it; the server refuses if its .env changed meanwhile (nothing is overwritten), keeps
#      the old file as .env.bak-<time>, then optimize, workers restarted, health check (env.sh)
#   6. deletes the temp copy. If the upload failed, the copy is KEPT (it has your changes) and its
#      folder is printed, for --retry; delete it yourself if you give up.
set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_RE='^[A-Za-z0-9_][A-Za-z0-9._-]{0,62}$'
DOMAIN_RE='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'

sha256_file() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
is_windows() { case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) return 0 ;; esac; return 1; }
native_path() { if is_windows && command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

# open_editor <file>: returns when the editor is CLOSED.
open_editor() {
    local f="$1" ed="${VISUAL:-${EDITOR:-}}"
    if [ -n "$ed" ]; then
        echo "Opening it with $ed (from \$VISUAL / \$EDITOR)."
        # shellcheck disable=SC2086  (an editor setting may carry its own flags, like "code --wait")
        $ed "$f"
    elif command -v code >/dev/null 2>&1; then
        echo "Opening it in VS Code. Close the tab when you're done (saving alone doesn't send it)."
        code --wait "$(native_path "$f")"
    elif is_windows; then
        echo "Opening it in Notepad. Save, then CLOSE Notepad to continue."
        notepad.exe "$(native_path "$f")"
    elif [ "$(uname -s)" = Darwin ]; then
        echo "Opening it in TextEdit. Save, then QUIT TextEdit (Cmd+Q) to continue."
        open -W -t "$f"
    else
        nano "$f"
    fi
}

# clean_and_check <file>: fix what editors add; refuse what would break the app. 0 = fine.
clean_and_check() {
    local f="$1" bad
    # A BOM (Notepad, some editors) would break the first key's name; CRLF line endings would make
    # Laravel read "redis\r", not "redis". perl -i works the same on Linux, macOS and Git Bash.
    perl -i -pe 's/^\xEF\xBB\xBF// if $. == 1; s/\r$//' "$f"
    if ! perl -MEncode -e 'local $/; my $d = <STDIN>; Encode::decode("UTF-8", $d, Encode::FB_CROAK); 1' < "$f" 2>/dev/null; then
        echo "The file isn't saved as UTF-8 (some editors save in the Windows ANSI code page). Save it as UTF-8." >&2
        return 1
    fi
    bad="$(perl -ne 'print "$.\n" unless /^\s*$/ || /^\s*#/ || /^\s*(?:export\s+)?[A-Za-z_][A-Za-z0-9_.]*\s*=/' "$f" | head -n 5 | tr '\n' ' ')"
    if [ -n "$bad" ]; then
        echo "Line(s) $bad aren't KEY=value, a # comment or empty (a space in a key name? a value on its own line?)." >&2
        return 1
    fi
    # (A flag, not `exit 1` in the loop: perl's END block would replace that exit code.)
    if perl -CSD -ne '$curly = 1 if /[\x{201C}\x{201D}\x{2018}\x{2019}]/; END { exit($curly ? 1 : 0) }' < "$f" 2>/dev/null; then :; else
        echo "Curly quotes (“ ” or ‘ ’) are in the file: TextEdit's smart quotes, maybe. Laravel reads them as part of the value." >&2
        return 1
    fi
    return 0
}

# key_changes <old> <new>: Added / Changed / Removed key NAMES. Values are compared, never printed.
key_changes() {
    perl -e '
        sub keys_of { my %h; open my $fh, "<", $_[0] or return {}; while (<$fh>) {
            next unless /^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_.]*)\s*=\s*(.*?)\s*$/; $h{$1} = $2 } \%h }
        my ($o, $n) = (keys_of($ARGV[0]), keys_of($ARGV[1]));
        my @add = sort grep { !exists $o->{$_} } keys %$n;
        my @chg = sort grep { exists $o->{$_} && $o->{$_} ne $n->{$_} } keys %$n;
        my @del = sort grep { !exists $n->{$_} } keys %$o;
        printf "  Added:    %s\n", @add ? join(" ", @add) : "(none)";
        printf "  Changed:  %s\n", @chg ? join(" ", @chg) : "(none)";
        printf "  Removed:  %s\n", @del ? join(" ", @del) : "(none)";
        exit(@del ? 3 : 0);
    ' "$1" "$2"
}

usage() { echo "Usage: bash env-edit.sh <host> <domain> [--retry <folder>]" >&2; exit 2; }

main() {
    local answer="" removed rc
    host="${1:-}" domain="${2:-}" retry=""
    if [ "$#" -eq 4 ] && [ "$3" = "--retry" ]; then retry="$4"; elif [ "$#" -ne 2 ]; then usage; fi
    [[ "$host" =~ $HOST_RE && "$domain" =~ $DOMAIN_RE ]] || usage
    if [ ! -t 0 ] || [ ! -t 1 ]; then
        echo "Run this in your own terminal (not through Claude, not in a pipe): it opens the file in your editor." >&2
        exit 2
    fi

    if [ -n "$retry" ]; then
        work="$retry"
        [ -f "$work/env" ] && [ -f "$work/base.sha256" ] && [ -f "$work/original" ] || { echo "$retry isn't a folder env-edit.sh left behind." >&2; exit 2; }
    else
        work="$(mktemp -d)"
        chmod 700 "$work"
        trap 'rm -rf "$work"' EXIT
        echo "Downloading the .env of $domain from $host (into a private temp folder on this laptop)..."
        if ! SERVIO_STREAM_TO_FILE=1 bash "$SCRIPTS_DIR/run.sh" "$host" env.sh "$domain" get > "$work/original"; then
            echo "Couldn't download it (see above): nothing changed." >&2
            exit 1
        fi
        chmod 600 "$work/original"
        sha256_file "$work/original" > "$work/base.sha256"
        cp -p "$work/original" "$work/env"

        while :; do
            open_editor "$work/env"
            if clean_and_check "$work/env"; then break; fi
            printf 'Open it again to fix that? [Y/n] '
            read -r answer < /dev/tty || answer=n
            case "$answer" in n|N|no) echo "Nothing was sent."; exit 1 ;; esac
        done
        if cmp -s "$work/original" "$work/env"; then
            echo "No changes: nothing sent."
            exit 0
        fi
    fi

    echo "Your changes (key names only):"
    set +e; key_changes "$work/original" "$work/env"; removed=$?; set -e
    [ "$removed" -ne 3 ] || echo "  WARNING: removing a key the app uses (DB_PASSWORD, APP_KEY...) breaks it."
    printf 'Send this to %s on %s? [y/N] ' "$domain" "$host"
    read -r answer < /dev/tty || answer=n
    case "$answer" in
        y|Y|yes) ;;
        *) echo "Not sent: nothing changed."; exit 0 ;;
    esac

    set +e
    SERVIO_STREAM_FROM_FILE=1 bash "$SCRIPTS_DIR/run.sh" "$host" env.sh "$domain" put "$(cat "$work/base.sha256")" < "$work/env"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        trap - EXIT
        echo >&2
        echo "Not saved on the server (see above). Your edited copy is KEPT in: $work" >&2
        echo "Try again: bash env-edit.sh $host $domain --retry \"$work\"   (or delete that folder if you give up: it holds your secrets)" >&2
        exit "$rc"
    fi
    [ -z "$retry" ] || rm -rf "$retry"
    echo "Done. The temp copy on this laptop is deleted."
    is_windows && echo "(If Notepad remembers open tabs, the file is gone now: its tab can't reopen it.)"
    return 0
}

# Tests load the functions only.
[ "${ENV_EDIT_SOURCE_ONLY:-}" = 1 ] || main "$@"
