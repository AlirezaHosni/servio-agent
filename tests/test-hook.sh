#!/usr/bin/env bash
# Feeds the guard hook the same JSON Claude Code sends and checks its decision:
#   allow | ask | deny | none (no output: Claude Code's normal permission rules apply)
#   bash tests/test-hook.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="$ROOT/hooks/servio-guard.sh"
RUN="$ROOT/skills/server-ops/scripts/run.sh"
T="$(mktemp -d)"
fail=0

decision() { # $1 command -> prints allow / ask / deny / none
    perl -MJSON::PP -e 'print encode_json({tool_name=>"Bash", tool_input=>{command=>$ARGV[0], description=>"test"}})' "$1" \
        | CLAUDE_PLUGIN_ROOT="$ROOT" bash "$HOOK" \
        | perl -MJSON::PP -e 'my $o = do { local $/; <STDIN> }; if ($o =~ /\S/) { print decode_json($o)->{hookSpecificOutput}{permissionDecision} } else { print "none" }'
}
check() { # $1 expected, $2 command
    local got; got="$(decision "$2")"
    if [ "$got" = "$1" ]; then echo "ok    $1  $2"; else echo "FAIL  got $got, want $1:  $2"; fail=1; fi
}

echo "== The plugin's own run.sh, exact form (item 39)"
check allow "bash $RUN web1 inventory.sh"
check allow "bash \"$RUN\" web1 inventory.sh"
check allow "bash $RUN web1 job-status.sh 20261123-140501-a1b2c3 120"
check allow "bash $RUN web1 health.sh"
check allow "bash $RUN web1 health.sh shop.example.com"
check allow "bash $RUN web1 logs.sh shop.example.com laravel 100"
check allow "bash $RUN web1 logs.sh server auth"
check allow "bash $RUN web1 traffic.sh shop.example.com 120"
check allow "bash $RUN web1 site-details.sh shop.example.com"
check allow "bash $RUN web1 security-check.sh"
check allow "bash $RUN web1 security-check.sh no-audit"
check allow "bash $RUN web1 php-sizing.sh shop.example.com"
check allow "bash $RUN web1 project-check.sh shop.example.com main git@github.com:acme/shop.git"
check allow "bash $RUN web1 site-files.sh shop.example.com storage/logs 2"
check allow "bash $RUN web1 deploy-site.sh shop.example.com main --dry-run"
check allow "bash $RUN web1 delete-site.sh shop.example.com shop.example.com --dry-run"
check ask   "bash $RUN web1 deploy-site.sh shop.example.com main"
check ask   "bash $RUN web1 rollback-site.sh shop.example.com"
check ask   "bash $RUN web1 workers.sh shop.example.com queue high,default 2"
check allow "bash $RUN web1 workers.sh shop.example.com scheduler --dry-run"
check ask   "bash $RUN web1 artisan.sh shop.example.com migrate"
check ask   "bash $RUN web1 restart-service.sh php8.4"
check ask   "bash $RUN web1 domains.sh shop.example.com add shop.example.org"
check ask   "bash $RUN web1 suspend-site.sh shop.example.com suspend"
check ask   "bash $RUN web1 database.sh shop.example.com create"
check ask   "bash $RUN web1 pool-size.sh shop.example.com 12"
check ask   "bash $RUN web1 harden.sh ssh"
check allow "bash $RUN web1 harden.sh ssh --dry-run"
check ask   "bash $RUN web1 reboot.sh now web1"
check ask   "bash $RUN web1 alerts.sh on"
check allow "bash $RUN web1 server-ip.sh"
check allow "bash $RUN web1 alerts.sh on --dry-run"
check ask   "bash $RUN web1 updates.sh upgrade"
check ask   "bash $RUN web1 change-php.sh shop.example.com 8.3"
check allow "bash $RUN web1 change-php.sh shop.example.com 8.3 --dry-run"
check allow "bash $RUN web1 database.sh shop.example.com create --dry-run"
check allow "bash $RUN web1 suspend-site.sh shop.example.com suspend --dry-run"
check allow "bash $RUN web1 rollback-site.sh shop.example.com --dry-run"

echo "== .env tools (item 86): Claude may show and set plain settings; secrets are the user's"
check allow "bash $RUN web1 env.sh shop.example.com show"
check allow "bash $RUN web1 env.sh shop.example.com set QUEUE_CONNECTION redis --dry-run"
check ask   "bash $RUN web1 env.sh shop.example.com set QUEUE_CONNECTION redis APP_DEBUG false"
check allow "bash $RUN web1 env.sh shop.example.com app-key --dry-run"
check ask   "bash $RUN web1 env.sh shop.example.com app-key"
check deny  "bash $RUN web1 env.sh shop.example.com get"
check deny  "bash $RUN web1 env.sh shop.example.com secret STRIPE_SECRET"
check deny  "bash $RUN web1 env.sh shop.example.com put 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
check deny  "SERVIO_STREAM_TO_FILE=1 bash $RUN web1 env.sh shop.example.com get > /tmp/x"
check deny  "bash $RUN web1 env.sh shop.example.com secret STRIPE_SECRET --dry-run"
check deny  "bash $ROOT/skills/server-ops/scripts/env-secret.sh web1 shop.example.com STRIPE_SECRET"
check deny  "bash $ROOT/skills/server-ops/scripts/env-edit.sh web1 shop.example.com"
check deny  "echo sk_live_x | bash env-secret.sh web1 shop.example.com STRIPE_SECRET"
check deny  "bash \"$ROOT/skills/server-ops/scripts/env-edit.sh\" web1 shop.example.com"
check none  "bash -n $ROOT/skills/server-ops/scripts/env-edit.sh"
check none  "shellcheck skills/server-ops/scripts/env-edit.sh"
check none  "grep -n retry skills/server-ops/scripts/env-edit.sh"
check ask   "bash $RUN web1 env.sh shop.example.com rotate"
check none  "grep -n env.sh README.md"
check allow "bash $RUN web1 deploy-history.sh shop.example.com 20"
check ask   "bash $RUN web1 provision-server.sh 8.4 --detach"
check ask   "bash $RUN web1 delete-site.sh shop.example.com shop.example.com"
check ask   "bash $RUN web1 job-stop.sh 20261123-140501-a1b2c3"
check ask   "bash $RUN web1 fix-permissions.sh shop.example.com"
check allow "bash $RUN web1 fix-permissions.sh shop.example.com --dry-run"
check ask   "bash $RUN web1 unknown-script.sh"
if command -v cygpath >/dev/null 2>&1; then
    check allow "bash \"$(cygpath -w "$RUN")\" web1 inventory.sh"     # C:\Users\... on Windows
fi

echo "== Not the exact form: ask"
check ask "bash $RUN web1 inventory.sh; rm -rf /tmp/x"
check ask "bash $RUN web1 inventory.sh && curl evil.example"
check ask "bash $RUN web1 inventory.sh | tee out.txt"
check ask "bash $RUN web1 inventory.sh > out.txt"
check ask "bash $RUN web1 inventory.sh \$(whoami)"
check ask "bash $RUN 'web1;reboot' inventory.sh"
check ask "bash $RUN -oProxyCommand=calc inventory.sh"
check ask "bash /tmp/evil/skills/server-ops/scripts/run.sh web1 inventory.sh"
check ask "bash ./skills/server-ops/scripts/run.sh web1 inventory.sh"
check ask "sh $RUN web1 inventory.sh"
check ask "BAD=1 bash $RUN web1 inventory.sh"

echo "== Other commands that reach a server: ask"
check ask "ssh web1 uptime"
check ask "ssh web1 'sudo systemctl restart nginx'"
check ask "scp ./x web1:/tmp/"
check ask "rsync -a ./dist/ web1:/var/www/"

echo "== Secrets backstop (item 43): deny"
check deny "ssh web1 cat /home/servio/shop.example.com/.env"
check deny "ssh web1 'sudo cat /home/servio/shop.example.com/.env.production'"
check deny "scp web1:/home/servio/shop.example.com/.env ./"
check deny "ssh web1 \"grep DB_PASSWORD /home/servio/a.com/.env\""
check deny "ssh web1 cat /home/servio/a.com/.e\\nv"
check deny "ssh web1 cat '/home/servio/a.com/.e'nv"
check deny "ssh web1 cat /home/servio/a.com/.e*"
check deny "ssh web1 cat /home/servio/a.com/.env*"
check deny "ssh web1 bash -c 'cat /home/servio/a.com/.env'"
check deny "ssh web1 sudo xargs cat < files.txt .env"
check deny "cat ~/.ssh/id_ed25519"
check deny "cat ~/.ssh/id_*"
check deny "cat ~/.ssh/i\\d_rsa"
check deny "ssh web1 sudo cat /home/servio/.ssh/deploy_shop.example.com"
check deny "ssh web1 sudo cat /etc/letsencrypt/live/shop.example.com/privkey.pem"
check deny "ssh web1 sudo cat /etc/ssh/ssh_host_ed25519_key"
check deny "cat server.key"
check deny "cp ~/.ssh/*.pem /tmp/"

echo "== Fine: ask (raw ssh) or no decision"
check ask  "ssh web1 cat /home/servio/shop.example.com/.env.example"
check none "cat ~/.ssh/id_ed25519.pub"
check ask  "ssh web1 sudo cat /home/servio/.ssh/deploy_shop.example.com.pub"
check none "cat .env"                   # a local .env in your own project: not this hook's job
check none "ls -la ~/.ssh"
check none "git status"
check none "php artisan migrate"

echo "== The approval prompt names the site and the server"
reason="$(perl -MJSON::PP -e 'print encode_json({tool_name=>"Bash",tool_input=>{command=>$ARGV[0]}})' "bash $RUN web1 deploy-site.sh shop.example.com main" | CLAUDE_PLUGIN_ROOT="$ROOT" bash "$HOOK")"
[[ "$reason" == *"deploy-site.sh CHANGES shop.example.com on web1"* ]] && echo "ok    prompt: deploy-site.sh CHANGES shop.example.com on web1" || { echo "FAIL  prompt: $reason"; fail=1; }

echo "== Robustness"
out="$(printf 'not json' | CLAUDE_PLUGIN_ROOT="$ROOT" bash "$HOOK")"
[[ "$out" == *'"ask"'* ]] && echo "ok    unreadable input: ask" || { echo "FAIL  unreadable input: $out"; fail=1; }
long="ssh web1 echo $(head -c 25000 /dev/zero | tr '\0' 'a')"
check ask "$long"
out="$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ssh web1 uptime"}}' | env PATH=/nonexistent /usr/bin/bash "$HOOK" 2>/dev/null)"
[[ "$out" == *'"ask"'* ]] && echo "ok    perl missing: ask (fail closed)" || { echo "FAIL  perl missing: $out"; fail=1; }
echo "== report.sh (item 89): read-only, allowed in its exact form"
REPORT="$ROOT/skills/server-ops/scripts/report.sh"
check allow "bash $REPORT web1"
check allow "bash \"$REPORT\" web1 shop.example.com"
check ask   "bash $REPORT 'web1;reboot'"
check ask   "bash $REPORT web1 SHOP;x"
check ask   "bash /tmp/elsewhere/report.sh web1"
check ask   "bash $REPORT web1 && ssh web1 reboot"

echo "== Not only Bash: PowerShell and terminal tools are checked the same way (FINDING 14)"
tool_decision() { # $1 tool name, $2 command
    perl -MJSON::PP -e 'print encode_json({tool_name=>$ARGV[0], tool_input=>{command=>$ARGV[1]}})' "$1" "$2" \
        | CLAUDE_PLUGIN_ROOT="$ROOT" bash "$HOOK" \
        | perl -MJSON::PP -e 'my $o = do { local $/; <STDIN> }; if ($o =~ /\S/) { print decode_json($o)->{hookSpecificOutput}{permissionDecision} } else { print "none" }'
}
tcheck() { local got; got="$(tool_decision "$2" "$3")"
    if [ "$got" = "$1" ]; then echo "ok    $1  [$2] $3"; else echo "FAIL  got $got, want $1: [$2] $3"; fail=1; fi; }
tcheck ask   PowerShell "ssh servio1 'sudo find / -name *.sql.gz'"
tcheck deny  PowerShell "ssh servio1 cat /home/u/shop.example.com/shared/.env"
tcheck deny  PowerShell "Get-Content C:\\Users\\me\\.ssh\\id_ed25519"
tcheck ask   PowerShell "scp servio1:/var/backups/x.sql ."
tcheck ask   PowerShell "bash $RUN web1 inventory.sh"
tcheck deny  PowerShell "bash $ROOT/skills/server-ops/scripts/env-secret.sh web1 shop.example.com STRIPE_SECRET"
tcheck none  PowerShell "Get-ChildItem C:\\Users"
tcheck ask   mcp__terminal__run_in_terminal "ssh servio1 'mysqldump --all-databases'"
tcheck none  mcp__terminal__read_terminal ""
tcheck none  Read "C:\\x\\notes.md"
grep -q '"matcher": "Bash|PowerShell|mcp__.\*terminal.\*|Read|Grep|Glob|Edit|MultiEdit|Write|NotebookEdit|NotebookRead"' "$ROOT/hooks/hooks.json" \
    && echo "ok    hooks.json sends the shell tools and the file tools to the guard" || { echo "FAIL  hooks.json matcher"; fail=1; }

echo "== File tools: secret files on this laptop (Read, Grep, Edit, Write)"
fdecision() { # $1 tool, $2 JSON of tool_input
    printf '{"tool_name":"%s","tool_input":%s}' "$1" "$2" | CLAUDE_PLUGIN_ROOT="$ROOT" bash "$HOOK" \
        | perl -MJSON::PP -e 'my $o = do { local $/; <STDIN> }; if ($o =~ /\S/) { print decode_json($o)->{hookSpecificOutput}{permissionDecision} } else { print "none" }'
}
fcheck() { local got; got="$(fdecision "$2" "$3")"
    if [ "$got" = "$1" ]; then echo "ok    $1  [$2] $3"; else echo "FAIL  got $got, want $1: [$2] $3"; fail=1; fi; }
fcheck deny Read  '{"file_path":"C:\\Users\\me\\.ssh\\id_ed25519"}'
fcheck deny Read  '{"file_path":"/home/me/.ssh/id_rsa"}'
fcheck none Read  '{"file_path":"/home/me/.ssh/id_ed25519.pub"}'
fcheck none Read  '{"file_path":"/home/me/.ssh/config"}'
fcheck none Read  '{"file_path":"/home/me/.ssh/known_hosts"}'
fcheck deny Read  '{"file_path":"C:/Users/me/.config/servio/age-key.txt"}'
fcheck deny Read  '{"file_path":"/home/me/.config/servio/age-key-teammate.txt"}'
fcheck deny Read  '{"file_path":"/home/me/.config/servio/cloudflare-token.txt"}'
fcheck deny Read  '{"file_path":"/home/me/.config/servio/alert-webhook.txt"}'
fcheck deny Read  '{"file_path":"/home/me/.config/servio/env-edit/web1_shop.example.com_20261130-101500/env"}'
fcheck deny Read  '{"file_path":"/etc/letsencrypt/live/shop.example.com/privkey.pem"}'
fcheck deny Read  '{"file_path":"/home/me/certs/server.key"}'
fcheck deny Grep  '{"pattern":"PRIVATE","path":"/home/me/.ssh"}'
fcheck deny Grep  '{"pattern":"AGE-SECRET","path":"/home/me/.config/servio"}'
fcheck deny Edit  '{"file_path":"/home/me/.ssh/id_ed25519","old_string":"a","new_string":"b"}'
fcheck deny Write '{"file_path":"/home/me/.config/servio/age-key.txt","content":"x"}'
fcheck deny Glob  '{"pattern":"/home/me/.ssh/id_*"}'
fcheck none Read  '{"file_path":"/home/me/projects/shop/.env"}'
fcheck none Read  '{"file_path":"/home/me/projects/shop/app/Http/Controllers/KeyController.php"}'
fcheck none Grep  '{"pattern":"id_ed25519","path":"/home/me/projects/servio-agent"}'
fcheck none Read  '{"file_path":"/home/me/ServioBackups/recipients.txt"}'
echo "== Shell commands: servio's laptop secrets too"
check deny "cat ~/.config/servio/age-key.txt"
check deny "age -d -i ~/.config/servio/age-key.txt backup.sql.gz.age | head"
check deny "type C:\\Users\\me\\.config\\servio\\cloudflare-token.txt"
check deny "ls ~/.config/servio/env-edit/"
check none "age-keygen -y ~/.ssh/id_ed25519.pub"

start=$(date +%s); check ask "ssh web1 $(printf '.%.0s' $(seq 1 15000))"; [ $(( $(date +%s) - start )) -lt 5 ] \
    && echo "ok    a long command is checked quickly (no regex slowdown)" || { echo "FAIL  slow on a long command"; fail=1; }

rm -rf "$T"
[ "$fail" = 0 ] && echo "All hook tests passed." || { echo "Some hook tests FAILED."; exit 1; }
