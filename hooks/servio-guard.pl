#!/usr/bin/env perl
# servio-guard.pl: the PreToolUse hook for Claude Code's shell tools: Bash, PowerShell and the
# desktop app's terminal tools (items 39, 43; FINDING 14).
#
# It does NOT try to catch every bad command (a 4,300-line classifier elsewhere still had 27
# bypass advisories in a year). It only ALLOWS what it can PROVE, and otherwise asks or denies:
#
#   1. secrets backstop          a private key anywhere, or a .env file in a command that reaches
#                                a server  ->  DENY. The command is read twice: as written, and with
#                                backslashes and quotes removed (r\m, ".e"nv). A wildcard near a
#                                secret (.e*, id_*, .ssh/*) counts too.
#   2. the plugin's own run.sh,  bash <THIS plugin's run.sh> <alias> <script> [args]
#      in its exact form         - a read-only script, or any script with --dry-run  ->  ALLOW
#                                - a change script  ->  ASK (naming the server and the site)
#   3. run.sh in any other form  (chained, piped, another path)  ->  ASK
#   4. other commands that reach a server (ssh, scp, sftp, rsync, mosh)  ->  ASK with a warning
#   5. anything else             no decision: Claude Code's normal permission rules apply
#
# No settings: built for a small team (2-3 servers), where every change simply asks.
#
# Output: Claude Code's JSON ({"hookSpecificOutput": {"permissionDecision": ...}}), exit 0.
# If the input can't be read, it asks (never a silent allow).
use strict;
use warnings;
use JSON::PP;
use File::Basename qw(dirname);
use File::Spec;

my @READ_ONLY = qw(inventory.sh server-ip.sh health.sh logs.sh traffic.sh site-details.sh site-files.sh security-check.sh php-sizing.sh project-check.sh deploy-history.sh job-status.sh);
my @CHANGES   = qw(provision-server.sh create-site.sh deploy-site.sh rollback-site.sh workers.sh artisan.sh restart-service.sh domains.sh suspend-site.sh database.sh restore-db.sh pool-size.sh change-php.sh updates.sh harden.sh reboot.sh alerts.sh issue-certificate.sh delete-site.sh fix-permissions.sh job-stop.sh);
my $MAX_LEN   = 20000;   # longer commands aren't checked: asked instead (and no slow regexes)

my $tool = '';
sub decide {
    my ($decision, $reason) = @_;
    # Only the Bash tool is trusted to run run.sh as written: in PowerShell, `bash` may be WSL's
    # bash (another system, another ssh), and a terminal tool runs in the user's own shell.
    if ($decision eq 'allow' && $tool ne 'Bash') {
        ($decision, $reason) = ('ask', "this would be allowed through the Bash tool, not $tool (in PowerShell, `bash` may be WSL's). $reason");
    }
    print encode_json({ hookSpecificOutput => {
        hookEventName => 'PreToolUse',
        permissionDecision => $decision,
        permissionDecisionReason => "servio-agent: $reason",
    } }), "\n";
    exit 0;
}

# ---- read the tool call -------------------------------------------------------------------
my $raw = do { local $/; <STDIN> } // '';
my $input = eval { decode_json($raw) };
decide('ask', "couldn't read this command to check it.") unless ref $input eq 'HASH';
# Every tool that runs a shell command is checked, not only Bash: on Windows, Claude Code also has
# a PowerShell tool, and the desktop app can run commands in the user's terminal. A raw `ssh` sent
# through one of those skipped the guard entirely (FINDING 14).
$tool = $input->{tool_name} // '';

# ---- 0. file tools: secret files on THIS laptop -------------------------------------------
# Read, Grep, Edit and Write open files directly, without a shell, so the command checks below
# never see them. A server's .env can't be reached this way (file tools are local), but this
# laptop's secrets can: private keys, the age key that opens every backup, the Cloudflare token,
# the alerts webhook, and env-edit.sh's kept copies of a site's .env. Denied for every file tool
# (reading leaks them; writing could replace a key). A project's own local .env is NOT blocked.
my %FILE_TOOLS = map { $_ => 1 } qw(Read Grep Glob Edit MultiEdit Write NotebookEdit NotebookRead);
if ($FILE_TOOLS{$tool}) {
    my $ti = ref $input->{tool_input} eq 'HASH' ? $input->{tool_input} : {};
    for my $field (qw(file_path path notebook_path pattern glob)) {
        my $p = $ti->{$field};
        next unless defined $p && !ref $p && length $p;
        # Glob/Grep patterns only list or search names when they're a pattern, but a path is a path.
        next if $field eq 'pattern' && $tool eq 'Grep';
        (my $n = $p) =~ s{\\}{/}g;
        if (my $why = secret_path($n)) {
            decide('deny', "$tool on $why ($p). Secrets on this laptop are never read or changed by Claude: the scripts use them without showing them.");
        }
    }
    exit 0;
}

# secret_path <path with / separators>: a short reason if it's one of the secret files, else ''.
sub secret_path {
    my ($p) = @_;
    my $base = ($p =~ m{([^/]+)$})[0] // '';
    return 'a private SSH key' if $base =~ /^id_(?:rsa|dsa|ecdsa|ecdsa_sk|ed25519|ed25519_sk)(?:[*?\[].*)?$/;
    return 'a private key' if $base =~ /^(?:privkey[0-9]*\.pem|ssh_host_[a-z0-9]+_key|[A-Za-z0-9_.-]+\.key|deploy_key)$/;
    return 'the .ssh folder (private keys)' if $p =~ m{(?:^|/)\.ssh(?:/(?![^/]*\.pub$|config$|known_hosts(?:\.old)?$|authorized_keys$)|/?$)};
    return "servio's age key (it opens every backup)" if $p =~ m{(?:^|/)\.config/servio/age-key[^/]*$};
    return 'the Cloudflare API token' if $p =~ m{(?:^|/)\.config/servio/cloudflare-token[^/]*$};
    return 'the alerts webhook URL' if $p =~ m{(?:^|/)\.config/servio/alert-webhook[^/]*$};
    return "env-edit.sh's kept copy of a site's .env" if $p =~ m{(?:^|/)\.config/servio/env-edit(?:/|$)};
    return "servio's secrets folder" if $p =~ m{(?:^|/)\.config/servio/?(?:[*?\[].*)?$};
    return '';
}

exit 0 unless $tool eq 'Bash' || $tool eq 'PowerShell' || $tool =~ /^mcp__.*terminal/;
my $cmd = $input->{tool_input}{command};
# A terminal tool with no command (list or read a tab) runs nothing.
exit 0 if !defined $cmd && $tool =~ /^mcp__/;
decide('ask', "couldn't read this command to check it.") unless defined $cmd && !ref $cmd;
decide('ask', 'this command is too long to check; please review it yourself.') if length($cmd) > $MAX_LEN;

# ---- 1. secrets backstop ------------------------------------------------------------------
# Reading 2: backslashes and quotes removed, so r\m, ".e"nv and '.env' read as rm, .env, .env.
(my $flat = $cmd) =~ s/[\\'"]//g;
# A command word: at the start, or after a space ; & | ( ` a quote or / (/usr/bin/ssh), and
# followed by a space or the end. So `ssh web1 …` counts, `ls ~/.ssh` does not.
my $remote_re = qr{(?:^|[\s;&|(`'"/])(?:ssh|scp|sftp|rsync|mosh|run\.sh)(?=[\s;&|)`'"]|$)};
my $remote = ($cmd =~ $remote_re || $flat =~ $remote_re);

for my $text ($cmd, $flat) {
    # Private keys, anywhere. Whole file names, so id_ed25519.pub doesn't match.
    while ($text =~ /(?:^|[^A-Za-z0-9_])((?:id_(?:rsa|dsa|ecdsa|ecdsa_sk|ed25519|ed25519_sk)|deploy_[a-z0-9.-]+[a-z]|privkey[0-9]*\.pem|ssh_host_[a-z0-9]+_key|[A-Za-z0-9_-]+\.key)(?:\.pub)?)(?![A-Za-z0-9_.])/g) {
        decide('deny', "this command mentions a private key file ($1). Keys are never read, printed or copied.")
            unless $1 =~ /\.pub$/;
    }
    decide('deny', 'this command mentions a .pem file in .ssh or letsencrypt.')
        if $text =~ m{(?:\.ssh|letsencrypt)/\S*\.pem};
    # A wildcard where a key would be: id_*, id_ed*, privkey*, .ssh/*
    decide('deny', 'this command uses a wildcard where private keys live (id_*, privkey*, .ssh/*).')
        if $text =~ m{(?:^|[^A-Za-z0-9_])id_[a-z0-9_]*[*?\[]|privkey[0-9]*[*?\[]|\.ssh/[^\s]*[*?\[]};
    # Servio's own secrets on this laptop: the age key (opens every backup), the Cloudflare token,
    # the alerts webhook, env-edit.sh's kept copies. The scripts read them; a typed command never.
    decide('deny', "this command touches servio's secrets on this laptop ($1). The scripts use them without showing them; never read, copy or decrypt with them by hand.")
        if $text =~ m{(\.config[\\/]+servio[\\/]+(?:age-key|cloudflare-token|alert-webhook|env-edit)[^\s;&|)'"]*)};
    # The .env tools that carry secrets (item 86): only the user runs them, in their own terminal.
    # RUNNING them (the script followed by arguments: a host): reading or checking the code isn't.
    decide('deny', "$1 carries secrets: only the user runs it, in their own terminal. Give them the command instead.")
        if $text =~ /(?:^|[^A-Za-z0-9_-])(env-(?:secret|edit)\.sh)(?![A-Za-z0-9_.-])["']?\s+[A-Za-z0-9_]/;
    decide('deny', "env.sh $1 carries the .env's secrets: only env-secret.sh / env-edit.sh send it, run by the user. Claude may use show, set and app-key.")
        if $text =~ /(?:^|[^A-Za-z0-9_-])env\.sh(?![A-Za-z0-9_.-])[^;&|\n]*?\s(get|put|secret)(?=\s|$)/;
    if ($remote) {
        # .env files on a server (the templates .env.example / .sample / .dist are fine)
        while ($text =~ /(?:^|[^A-Za-z0-9_])\.env(\.[A-Za-z0-9_-]+)?(?![A-Za-z0-9_.-])/g) {
            my $suffix = $1 // '';
            next if $suffix =~ /^\.(?:example|sample|dist)$/;
            decide('deny', 'this command touches a .env file on a server. .env files are never read, printed or edited; inventory.sh shows whether one exists.');
        }
        decide('deny', 'this command uses a wildcard that could match a .env file on a server (.e*, .env*).')
            if $text =~ /(?:^|[^A-Za-z0-9_])\.e(?:n|nv)?[*?\[]/;
    }
}

# ---- 2. the plugin's own run.sh, in its exact form ---------------------------------------
# Where THIS plugin's run.sh is. Only that file is trusted: a run.sh written anywhere else (for
# example by a prompt-injected agent) is never auto-allowed.
my $plugin_root = $ENV{CLAUDE_PLUGIN_ROOT} // File::Spec->catdir(dirname(File::Spec->rel2abs(__FILE__)), '..');
my $windows = ($^O =~ /^(MSWin32|msys|cygwin)$/);
sub norm_path {
    my ($p) = @_;
    $p =~ s{\\}{/}g;                                     # C:\x -> C:/x
    $p =~ s{^([A-Za-z]):/}{'/' . lc($1) . '/'}e;         # C:/x -> /c/x (Git Bash style)
    $p =~ s{/\./}{/}g; $p =~ s{/+}{/}g;
    1 while $p =~ s{/[^/]+/\.\./}{/};                    # a/b/../c -> a/c
    $p = lc $p if $windows;                              # Windows paths ignore case
    return $p;
}
my $our_run = norm_path("$plugin_root/skills/server-ops/scripts/run.sh");

sub parse_exact_run {
    my ($c) = @_;
    # Nothing the shell would treat specially: no chaining, pipes, redirects, substitutions,
    # variables, newlines. (A real path may contain spaces or backslashes: only inside quotes.)
    return undef if $c =~ /[;&|<>`\$(){}\n\r]/;
    my @w;
    while ($c =~ /\G\s*(?:"([^"]*)"|'([^']*)'|([^\s"'\\]+))/gc) {
        push @w, defined $1 ? $1 : defined $2 ? $2 : $3;
    }
    return undef unless ($c =~ /\G\s*$/gc);             # leftovers (a stray quote or backslash)
    return undef unless @w >= 4 && $w[0] eq 'bash';
    return undef unless norm_path($w[1]) eq $our_run;
    return { host => $w[2], script => $w[3], args => [@w[4 .. $#w]] };
}

# report.sh (item 89): runs only read-only scripts through run.sh and writes a file on the laptop.
# In its exact form, `bash <this plugin's report.sh> <host> [domain]`, it needs no prompt.
my $our_report = norm_path("$plugin_root/skills/server-ops/scripts/report.sh");
if ($cmd !~ /[;&|<>`\$(){}\n\r]/) {
    my @w;
    while ($cmd =~ /\G\s*(?:"([^"]*)"|'([^']*)'|([^\s"'\\]+))/gc) { push @w, defined $1 ? $1 : defined $2 ? $2 : $3; }
    if (($cmd =~ /\G\s*$/gc) && @w >= 3 && @w <= 4 && $w[0] eq 'bash' && norm_path($w[1]) eq $our_report) {
        decide('ask', "unusual host alias '$w[2]'.") unless $w[2] =~ /^[A-Za-z0-9_][A-Za-z0-9._-]{0,62}$/;
        decide('ask', 'unusual domain.') if @w == 4 && $w[3] !~ /^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/;
        decide('allow', "read-only: a report of $w[2] (read-only scripts only; an HTML file on this laptop).");
    }
}

if (my $r = parse_exact_run($cmd)) {
    my ($host, $script, @args) = ($r->{host}, $r->{script}, @{ $r->{args} });
    # The same checks run.sh makes; run.sh would refuse anyway, but then don't pre-approve it.
    decide('ask', "unusual host alias '$host'.") unless $host =~ /^[A-Za-z0-9_][A-Za-z0-9._-]*(?:@[A-Za-z0-9_][A-Za-z0-9._-]*)?$/;
    for my $a (@args) {
        decide('ask', 'unusual characters in the arguments.') unless $a =~ m{^[A-Za-z0-9._:/@+-]+$};
    }
    my $dry = grep { $_ eq '--dry-run' } @args;
    # The site (most scripts take the domain first), so the prompt says exactly what changes.
    my ($site) = grep { /^[a-z0-9.-]+\.[a-z]{2,}$/ } @args;
    my $where = $site ? "$site on $host" : $host;
    # env.sh: show is read-only (names, and values of plain settings only); set and app-key change
    # the .env; the secret-carrying actions were denied above.
    if ($script eq 'env.sh') {
        my $action = $args[1] // '';
        decide('allow', "read-only: env.sh show for $where (key names; values of plain settings only).") if $action eq 'show';
        if ($action eq 'set' || $action eq 'app-key') {
            decide('allow', "dry run of env.sh $action for $where: nothing is changed.") if $dry;
            decide('ask', "env.sh $action CHANGES the .env of $where (then optimize and a worker restart). Approve only if you saw its dry run.");
        }
        decide('ask', "unknown env.sh action '$action'.");
    }
    if (grep { $_ eq $script } @READ_ONLY) {
        decide('allow', "read-only: $script on $host.");
    }
    if (grep { $_ eq $script } @CHANGES) {
        decide('allow', "dry run of $script for $where: nothing is changed.") if $dry;
        decide('ask', "$script CHANGES $where. Approve only if you saw its dry run and it's the right server and site.");
    }
    decide('ask', "unknown script '$script' for run.sh.");
}

# ---- 3. run.sh in any other form ----------------------------------------------------------
decide('ask', 'run.sh is used in an unexpected form (chained, piped, or not the plugin\'s own run.sh). Review the whole command.')
    if $cmd =~ /(?:run|report)\.sh/ || $flat =~ /(?:run|report)\.sh/;

# ---- 4. other commands that reach a server ------------------------------------------------
if ($remote) {
    decide('ask', 'this command reaches a server WITHOUT the reviewed scripts (ssh/scp/sftp/rsync). Check exactly what it does before approving.');
}

# ---- 5. anything else: no decision ---------------------------------------------------------
exit 0;
