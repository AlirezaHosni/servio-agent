#!/usr/bin/env bash
# env.sh: a site's shared/.env, changed without a secret ever passing through the chat (item 86).
#
#   bash run.sh <host> env.sh <domain> show                        key NAMES; values only of plain keys
#   bash run.sh <host> env.sh <domain> set KEY value [KEY value]..  plain settings (ENV_KEYS_SETTABLE)
#   bash run.sh <host> env.sh <domain> app-key                     APP_KEY made on the server, if missing
#   (env-secret.sh runs)  env.sh <domain> secret KEY               one value, read from the SSH stream
#   (env-edit.sh runs)    env.sh <domain> get                      the whole file, to a file on the laptop
#   (env-edit.sh runs)    env.sh <domain> put <sha256>             the whole file back, from the stream
#
# Claude may run show (read-only), set and app-key (a change: dry run, then your OK). secret, get
# and put carry secrets: only the laptop scripts YOU run send them (run.sh refuses them otherwise,
# and the guard denies them to Claude). A value is never on a command line and never printed.
#
# Every change: the old file is kept as shared/.env.bak-<time> (the newest 5), the new one is
# written next to it and renamed into place (owner the site user, 600). Then the app is made to
# USE it: `artisan optimize` (the config cache holds the old values until then), the workers,
# Horizon and Reverb restarted, and the site's health check. The file's content is never shown,
# not even in a dry run.

ENV_BACKUPS_KEPT=5
ENV_MAX_BYTES=65536

main() {
    local domain="${1:-}" action="${2:-}"
    [ -n "$domain" ] && [ -n "$action" ] || die_input "Usage: env.sh <domain> show|set|app-key|secret|get|put ..."
    validate_domain "$domain"
    shift 2
    case "$action" in
        show)    env_show "$domain" ;;
        set)     env_change "$domain" set "$@" ;;
        app-key) env_change "$domain" app-key ;;
        secret)  env_change "$domain" secret "$@" ;;
        put)     env_change "$domain" put "$@" ;;
        get)     env_get "$domain" ;;
        *) die_input "Unknown '$action': show, set, app-key (secret, get and put are for env-secret.sh and env-edit.sh)." ;;
    esac
}

# env_site <domain>: the checks every action needs; sets ENV_FILE and ENV_USER.
ENV_FILE="" ENV_USER=""
env_site() {
    require_root
    ENV_USER="$(site_user "$1")"
    id "$ENV_USER" >/dev/null 2>&1 || die_state "No site user for $1: create the site first."
    [ -d "$(site_shared "$1")" ] || die_state "$1 has no shared/ folder (create-site.sh adds it)."
    ENV_FILE="$(site_env "$1")"
    [ ! -L "$ENV_FILE" ] || die_refused "$ENV_FILE is a symlink: not touching it."
}

# env_lines <file>: "KEY<TAB>value" for every KEY=value line (the last one wins in Laravel, so
# all are listed in order); quotes around the value removed. Comments and blank lines skipped.
env_lines() {
    perl -ne '
        next unless /^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_.]*)\s*=\s*(.*?)\s*$/;
        my ($k, $v) = ($1, $2);
        if ($v =~ /^"(.*)"$/ || $v =~ /^'"'"'(.*)'"'"'$/) { $v = $1 } else { $v =~ s/\s+#.*$//; }
        print "$k\t$v\n";
    ' "$1"
}

# A plain key's value is shown only if it looks plain (run.sh's argument characters).
ENV_PLAIN_VALUE='^[A-Za-z0-9._:/@+-]{0,200}$'

env_show() {
    local domain="$1" key value names=0
    env_site "$domain"
    step "Keys in $domain's .env (values only for plain settings)"
    if [ ! -f "$ENV_FILE" ]; then echo "  No .env yet (database.sh creates it; or env-edit.sh)."; return 0; fi
    while IFS=$'\t' read -r key value; do
        names=$((names + 1))
        if env_settable "$key"; then
            [[ "$value" =~ $ENV_PLAIN_VALUE ]] && printf '  %-28s %s\n' "$key" "${value:-(empty)}" || printf '  %-28s %s\n' "$key" "(unusual value, not shown)"
        elif [ "$key" = APP_KEY ]; then
            printf '  %-28s %s\n' "$key" "$([ -n "$value" ] && echo "(set, not shown)" || echo "(EMPTY: env.sh $domain app-key)")"
        else
            printf '  %-28s %s\n' "$key" "$([ -n "$value" ] && echo "(secret or not a plain setting: not shown)" || echo "(empty)")"
        fi
    done < <(env_lines "$ENV_FILE" | awk -F'\t' '{ last[$1] = $0; if (!seen[$1]++) order[++n] = $1 } END { for (i = 1; i <= n; i++) print last[order[i]] }')
    echo "  $names key(s). Plain settings: env.sh $domain set KEY value. Secrets: env-secret.sh (you run it)."
}

# env_has KEY / env_value_of KEY: from ENV_FILE (the last line wins, as in Laravel).
env_has() { [ -f "$ENV_FILE" ] && env_lines "$ENV_FILE" | cut -f1 | grep -qx -- "$1"; }
env_value_of() { [ -f "$ENV_FILE" ] || return 0; env_lines "$ENV_FILE" | awk -F'\t' -v k="$1" '$1 == k { v = $2 } END { print v }'; }

env_settable() { case " $ENV_KEYS_SETTABLE " in *" $1 "*) return 0 ;; esac; return 1; }

# env_get: the whole file on stdout (run.sh lets only env-edit.sh read it, into a file).
env_get() {
    local domain="$1"
    env_site "$domain"
    if [ -f "$ENV_FILE" ]; then
        runuser -u "$ENV_USER" -- cat "$ENV_FILE"
    else
        say "No .env yet: starting from an empty file."
    fi
}

# env_quote <value>: the value as Laravel's .env needs it. Plain: as it is. Else in single quotes
# (taken literally: no escapes, no ${VAR}). With a single quote in it: double quotes, if nothing
# in it would be read specially there; else refused (use env-edit.sh).
env_quote() {
    local v="$1"
    if [[ "$v" =~ ^[A-Za-z0-9._:/@+=-]*$ ]]; then printf '%s' "$v"
    elif [[ "$v" != *"'"* ]]; then printf "'%s'" "$v"
    elif [[ "$v" != *'"'* && "$v" != *'$'* && "$v" != *'\'* ]]; then printf '"%s"' "$v"
    else return 1; fi
}

env_change() {
    local domain="$1" what="$2"; shift 2
    local lines="" key value old base new size bad
    begin_change "$domain" "$what" "$@"
    step "Checking the site"
    env_site "$domain"
    read_site_settings "$domain"
    lock_site "$domain"

    case "$what" in
        set)
            [ "$#" -ge 2 ] && [ $(( $# % 2 )) -eq 0 ] || die_input "Usage: env.sh <domain> set KEY value [KEY value]..."
            step "Plain settings"
            while [ "$#" -gt 0 ]; do
                key="$1" value="$2"; shift 2
                env_settable "$key" || die_refused "$key isn't a plain setting env.sh may set (a secret? the user runs env-secret.sh). Settable: $ENV_KEYS_SETTABLE"
                [[ "$value" =~ $ENV_PLAIN_VALUE ]] || die_input "Unusual characters in the value for $key."
                old="$(env_value_of "$key")"
                if ! env_has "$key"; then echo "  $key: added ($value)"
                elif [ "$old" = "$value" ]; then echo "  $key: already $value"
                else echo "  $key: $([[ "$old" =~ $ENV_PLAIN_VALUE ]] && echo "${old:-(empty)}" || echo "(unusual value)") -> $value"; fi
                lines="$lines$key=$value"$'\n'
            done ;;
        app-key)
            step "APP_KEY"
            if [ -n "$(env_value_of APP_KEY)" ]; then
                echo "APP_KEY is set already: not changed. A new key would log everyone out and make encrypted data unreadable."
                return 0
            fi
            dry_run || lines="APP_KEY=base64:$(head -c 32 /dev/urandom | base64 | tr -d '\n')"$'\n'
            echo "A new APP_KEY is made here, on the server (32 random bytes, like key:generate). It's never shown." ;;
        secret)
            key="${1:-}"
            [[ "$key" =~ ^[A-Z][A-Z0-9_]{0,63}$ ]] && [ "$#" -eq 1 ] || die_input "Usage: env.sh <domain> secret KEY (KEY in capitals, like STRIPE_SECRET)"
            [ "$key" != APP_KEY ] || die_refused "APP_KEY is made on the server: env.sh $domain app-key."
            step "$key"
            if env_has "$key"; then echo "  $key exists: it will be replaced."; else echo "  $key: added."; fi
            if ! dry_run; then
                IFS= read -r value || true
                value="${value%$'\r'}"
                [ -n "$value" ] || die_input "No value arrived for $key: nothing changed."
                # One line only: anything after it would be a second, unchecked line.
                if IFS= read -r bad; then die_input "More than one line arrived for $key: nothing changed (multi-line values: env-edit.sh)."; fi
                value="$(env_quote "$value")" || die_input "The value for $key has both kinds of quotes or a \$ or \\ with a single quote: use env-edit.sh."
                lines="$key=$value"$'\n'
                value=""
            fi ;;
        put)
            base="${1:-}"
            [[ "$base" =~ ^[0-9a-f]{64}$ ]] && [ "$#" -eq 1 ] || die_input "Usage: env.sh <domain> put <sha256 of the file you started from>"
            step "The edited file"
            # Someone else (or env.sh set) may have changed it since it was downloaded.
            old="$( { [ -f "$ENV_FILE" ] && cat "$ENV_FILE"; true; } | sha256sum | cut -d' ' -f1)"
            [ "$old" = "$base" ] || die_state "The .env on the server changed since you downloaded it: not overwriting that. Run env-edit.sh again (it starts from the new version)."
            if ! dry_run; then
                new="$(mktemp "$(site_shared "$domain")/.env.servio-new.XXXXXX")"
                add_exit_hook "rm -f '$new'"
                chmod 600 "$new"
                head -c "$((ENV_MAX_BYTES + 1))" > "$new"
                size="$(wc -c < "$new")"
                [ "$size" -le "$ENV_MAX_BYTES" ] || die_input "The file is over $ENV_MAX_BYTES bytes: nothing changed."
                [ "$size" -gt 0 ] || die_input "The file arrived empty: nothing changed."
                bad="$(perl -ne 'print "$.\n" unless /^\s*$/ || /^\s*#/ || /^\s*(?:export\s+)?[A-Za-z_][A-Za-z0-9_.]*\s*=/' "$new" | head -n 5 | tr '\n' ' ')"
                [ -z "$bad" ] || die_input "Not KEY=value on line(s) $bad: nothing changed."
                echo "  $(env_lines "$new" | cut -f1 | sort -u | wc -l) key(s), checked."
            fi ;;
        *) die "env_change: $what" ;;
    esac

    if dry_run; then
        echo "[dry-run] would keep the old file as .env.bak-<time>, write the new one (600, $ENV_USER), then optimize, restart the workers and check the site"
        step "Done (dry run): nothing was changed"
        return 0
    fi
    [ -n "$lines" ] || [ "$what" = put ] || { echo "Nothing to change."; return 0; }

    env_backup
    if [ "$what" = put ]; then
        chown "$ENV_USER:$ENV_USER" "$new"
        mv -f "$new" "$ENV_FILE"
    else
        printf '%s' "$lines" | env_set "$domain"
        lines=""
    fi
    echo "Saved (600, $ENV_USER)."
    env_reload "$domain"
    check_summary || die "The .env was saved, but the site doesn't answer as expected. To undo: the previous file is $ENV_LAST_BACKUP."
}

# env_backup: the current file as .env.bak-<time> (same owner and mode); keep the newest few.
ENV_LAST_BACKUP=""
env_backup() {
    local dir old
    [ -f "$ENV_FILE" ] || return 0
    dir="$(dirname "$ENV_FILE")"
    ENV_LAST_BACKUP="$ENV_FILE.bak-$(date -u +%Y%m%d-%H%M%S)"
    cp -p "$ENV_FILE" "$ENV_LAST_BACKUP"
    echo "Previous file kept: shared/$(basename "$ENV_LAST_BACKUP")"
    for old in $(ls -1A "$dir" | grep -E '^\.env\.bak-[0-9]{8}-[0-9]{6}$' | sort -r | tail -n +$((ENV_BACKUPS_KEPT + 1))); do
        rm -f -- "${dir:?}/$old"
    done
}

# env_reload: make the live app use the new values (they sit in the config cache until this).
env_reload() {
    local domain="$1" cur user
    cur="$(site_current "$domain")"; user="$(site_user "$domain")"
    step "Making the app use it"
    if [ ! -f "$cur/artisan" ]; then
        echo "Not deployed yet: the next deploy uses it."
        return 0
    fi
    if (cd "$cur" && runuser -u "$user" -- env HOME="$(site_home "$domain")" "php$SITE_PHP" artisan optimize >/dev/null 2>&1); then
        check_pass "config cached again (artisan optimize)"
    else
        check_fail "artisan optimize" "failed: logs.sh $domain laravel shows why"
    fi
    restart_workers "$domain"
    if health_check "$domain"; then check_pass "health check" "$HEALTH_DETAIL"; else check_fail "health check" "$HEALTH_DETAIL"; fi
}

# get writes the file to stdout; secret and put read their data after the script (run.sh).
case "${2:-}" in
    get)          servio_run_stream "$@" ;;
    secret|put)   servio_run_input "$@" ;;
    *)            servio_run "$@" ;;
esac
