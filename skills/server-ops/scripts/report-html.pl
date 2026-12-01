#!/usr/bin/env perl
# report-html.pl: builds report.sh's HTML page from the collected outputs (item 89).
#
#   perl report-html.pl <work dir> <host> <as-of> <plugin version> [only domain]  > report.html
#
# Reads: <work>/inventory (SERVIO_* machine lines, item 90), <work>/health and <work>/security
# (the PASS / WARN / FAIL / NOT ASSESSED lines), <work>/history-<domain> (SERVIO_DEPLOY and
# SERVIO_RELEASE), <work>/backups (kind|domain|count|newest|bytes|total).
# Every value that came from a server is escaped (esc) before it goes into the page.
use strict;
use warnings;
use Time::Local qw(timegm);

my ($work, $host, $asof, $version, $only) = @ARGV;
$only //= '';

sub slurp { my ($f) = @_; open my $fh, '<', $f or return ''; local $/; my $s = <$fh>; close $fh; return $s // '' }
sub esc { my ($s) = @_; $s //= ''; $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g; $s =~ s/>/&gt;/g; $s =~ s/"/&quot;/g; $s =~ s/'/&#39;/g; return $s }
sub rc_of { my $r = slurp("$work/$_[0].rc"); $r =~ s/\s+//g; return $r eq '' ? '?' : $r }

# ---- inventory: server, sites, problems ----------------------------------------------------
my (%server, @sites, %site, @inv_problems, $cur);
for my $line (split /\n/, slurp("$work/inventory")) {
    next unless $line =~ /^SERVIO_([A-Z_]+)=(.*)$/;
    my ($k, $v) = ($1, $2);
    if ($k eq 'SITE') { $cur = $v; push @sites, $v; $site{$v} = {}; next }
    if ($k =~ /^SITE_(.+)$/ && defined $cur) { $site{$cur}{$1} = $v; next }
    if ($k eq 'PROBLEM') { push @inv_problems, $v; next }
    $server{$k} = $v;
}
my @managed = grep { ($site{$_}{MANAGED} // '') eq 'yes' } @sites;
@managed = grep { $_ eq $only } @managed if $only ne '';

# ---- check lines (health, security) -------------------------------------------------------
sub checks {
    my ($text) = @_;
    my @c;
    for (split /\n/, $text) {
        next unless /^\s{2}(PASS|WARN|FAIL|NOT ASSESSED)\s+(.*)$/;
        my ($st, $rest) = ($1, $2);
        my ($name, $detail) = $rest =~ /^(.*?)(?::\s(.*))?$/;
        push @c, [$st, $name, $detail // ''];
    }
    return @c;
}
my $health_text = slurp("$work/health");
my @health = checks($health_text);
my @likely = map { /^\s+-\s+(.*)$/ ? $1 : () } (($health_text =~ /^Likely cause:\n((?:\s+-.*\n?)*)/m) ? split(/\n/, $1) : ());
my @security = checks(slurp("$work/security"));

# ---- backups on this laptop ----------------------------------------------------------------
my %backup;   # domain -> kind -> {count, newest, bytes, total}
for (split /\n/, slurp("$work/backups")) {
    my ($kind, $d, $count, $newest, $bytes, $total) = split /\|/, $_, -1;
    next unless defined $total;
    $backup{$d}{$kind} = { count => $count, newest => $newest, bytes => $bytes, total => $total };
}
sub human { my $b = shift // 0; return $b >= 1048576 ? sprintf('%.1f MB', $b / 1048576) : $b >= 1024 ? sprintf('%.0f KB', $b / 1024) : "$b B" }
my $now = time;
sub days_since_name { my ($n) = @_; return undef unless ($n // '') =~ /-(\d{4})(\d\d)(\d\d)-\d{6}\./; return int(($now - timegm(0, 0, 0, $3, $2 - 1, $1)) / 86400) }
sub days_until { my ($d) = @_; return undef unless ($d // '') =~ /^(\d{4})-(\d\d)-(\d\d)$/; return int((timegm(0, 0, 0, $3, $2 - 1, $1) - $now) / 86400) }

# ---- problems, each with what to say to Claude ----------------------------------------------
my @problems;   # [severity, text, say]
for my $p (@inv_problems) {
    my ($d) = $p =~ /^([a-z0-9.-]+\.[a-z]{2,}):/;
    my $say = "Help me fix this on $host: $p";
    if ($p =~ /certificate (EXPIRED|expires)/ && $d) { $say = "Give $d HTTPS on $host" }
    elsif ($p =~ /pool is configured but NOT running/ && $d) { $say = "Why is $d down on $host?" }
    elsif ($p =~ /never deployed/ && $d) { $say = "Deploy $d on $host" }
    elsif ($p =~ /suspended/ && $d) { $say = "Resume $d on $host" }
    elsif ($p =~ /without \.env/ && $d) { $say = "Create a MySQL database for $d on $host" }
    elsif ($p =~ /failed services|disk .* full/) { $say = "Check the health of $host" }
    elsif ($p =~ /ondrej\/php PPA/) { $say = "Provision $host again with its PHP versions (dry run first)" }
    elsif ($p =~ /provision/) { $say = "Why did the last provision of $host fail?" }
    push @problems, [($p =~ /EXPIRED|NOT running|failed|full/ ? 'bad' : 'warn'), $p, $say];
}
for my $c (grep { $_->[0] eq 'FAIL' || $_->[0] eq 'WARN' } @health) {
    push @problems, [($c->[0] eq 'FAIL' ? 'bad' : 'warn'), "health: $c->[1]" . ($c->[2] ne '' ? " ($c->[2])" : ''), "Check the health of $host"];
}
for my $c (grep { $_->[0] eq 'FAIL' } @security) {
    push @problems, ['bad', "security: $c->[1]" . ($c->[2] ne '' ? " ($c->[2])" : ''), "Run a security check of $host and explain the FAILs"];
}
for my $d (@managed) {
    next if ($site{$d}{COMMIT} // '') eq 'not deployed' || ($site{$d}{LARAVEL} // '') !~ /^\d/;
    my $b = $backup{$d}{db};
    if (!$b || !$b->{count}) { push @problems, ['warn', "$d: no database backup on this laptop", "Back up the database of $d on $host"]; next }
    my $age = days_since_name($b->{newest});
    push @problems, ['warn', "$d: the newest database backup is $age days old", "Back up the database of $d on $host"] if defined $age && $age > 7;
}
for my $f ('health', 'security') {
    my $r = rc_of($f);
    push @problems, ['warn', "the $f report didn't finish (exit $r): its section may be incomplete", "Run the $f check of $host"] if $r ne '0' && $r ne '?';
}

# ---- the page ------------------------------------------------------------------------------
my $title = "Servio Report $host";
my %badge = (PASS => 'ok', WARN => 'warn', FAIL => 'bad', 'NOT ASSESSED' => 'na');
sub row { return '<tr>' . join('', map { "<td>$_</td>" } @_) . "</tr>\n" }
sub kv { my ($k, $v) = @_; return '<tr><th>' . esc($k) . '</th><td>' . esc($v // '') . "</td></tr>\n" }
sub say_block { my ($s) = @_; return '<div class="say"><span>Say to Claude:</span> <code>' . esc($s) . '</code><button type="button" class="copy" data-copy="' . esc($s) . '">Copy</button></div>' }
sub checks_table {
    my @c = @_;
    return '<p class="muted">No results (the check didn\'t run).</p>' unless @c;
    my $h = "<table><thead><tr><th>Result</th><th>Check</th><th>Detail</th></tr></thead><tbody>\n";
    $h .= row('<span class="badge ' . $badge{$_->[0]} . '">' . esc($_->[0]) . '</span>', esc($_->[1]), esc($_->[2])) for @c;
    return "$h</tbody></table>";
}
my %count = (PASS => 0, WARN => 0, FAIL => 0, 'NOT ASSESSED' => 0);
$count{$_->[0]}++ for @health, @security;

print <<"HTML";
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${\ esc($title)}</title>
<style>
:root { --bg:#f6f7f9; --card:#fff; --text:#1d232b; --muted:#5c6672; --line:#e2e6eb; --accent:#2f6fde; --accent-soft:#e8f0fd;
  --ok:#1f8a4c; --ok-soft:#e6f4ec; --warn:#9a6700; --warn-soft:#fff4d6; --bad:#b42318; --bad-soft:#fde8e7; --code:#f0f2f5; color-scheme: light dark; }
\@media (prefers-color-scheme: dark) { :root { --bg:#14171b; --card:#1c2026; --text:#e6e9ed; --muted:#9aa4b0; --line:#2c323a; --accent:#6ea1ff; --accent-soft:#1f2a3d;
  --ok:#4cc184; --ok-soft:#1b2e24; --warn:#e3b341; --warn-soft:#2e2716; --bad:#f47067; --bad-soft:#321b1a; --code:#262b33; } }
* { box-sizing: border-box; }
body { margin:0; background:var(--bg); color:var(--text); font:15px/1.55 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif; }
.wrap { max-width:1100px; margin:0 auto; padding:22px 16px 60px; }
h1 { margin:0; font-size:1.7rem; } h2 { margin:0 0 10px; font-size:1.2rem; } h3 { margin:16px 0 6px; font-size:1rem; }
.muted { color:var(--muted); }
section { background:var(--card); border:1px solid var(--line); border-radius:14px; padding:18px 20px; margin-top:18px; overflow-x:auto; }
table { width:100%; border-collapse:collapse; font-size:.92rem; }
th, td { text-align:left; padding:7px 9px; border-bottom:1px solid var(--line); vertical-align:top; overflow-wrap:anywhere; }
th { color:var(--muted); font-weight:600; font-size:.84rem; }
code { font:.86em ui-monospace,SFMono-Regular,Consolas,monospace; background:var(--code); padding:1px 5px; border-radius:5px; overflow-wrap:anywhere; }
.badge { display:inline-block; font-size:.75rem; font-weight:650; padding:1px 8px; border-radius:99px; white-space:nowrap; }
.badge.ok { color:var(--ok); background:var(--ok-soft); } .badge.warn { color:var(--warn); background:var(--warn-soft); }
.badge.bad { color:var(--bad); background:var(--bad-soft); } .badge.na { color:var(--muted); background:var(--code); }
.problem { border-left:4px solid var(--warn); background:var(--warn-soft); border-radius:8px; padding:10px 14px; margin:10px 0; }
.problem.bad { border-color:var(--bad); background:var(--bad-soft); }
.say { margin-top:6px; font-size:.88rem; } .say span { color:var(--muted); }
.copy { margin-left:8px; font:inherit; font-size:.75rem; padding:2px 9px; border-radius:6px; border:1px solid var(--line); background:var(--card); color:var(--text); cursor:pointer; }
.sites { display:grid; grid-template-columns:repeat(auto-fill,minmax(300px,1fr)); gap:14px; }
.site { border:1px solid var(--line); border-radius:12px; padding:12px 14px; }
.site h3 { margin:0 0 6px; } .site table th { width:38%; }
.summary { display:flex; gap:10px; flex-wrap:wrap; margin-top:10px; }
.good { color:var(--ok); font-weight:600; }
</style>
</head>
<body>
<div class="wrap">
<h1>${\ esc($host)}${\ ($only ne '' ? ' / ' . esc($only) : '')}</h1>
<p class="muted">Report as of <strong>${\ esc($asof)}</strong> (a snapshot, not live) · servio-agent ${\ esc($version)} · made with <code>report.sh</code> from read-only checks; it shows only what they show (no secrets).</p>
<div class="summary">
  <span class="badge bad">${\ scalar(grep { $_->[0] eq 'bad' } @problems)} serious</span>
  <span class="badge warn">${\ scalar(grep { $_->[0] eq 'warn' } @problems)} to look at</span>
  <span class="badge ok">$count{PASS} checks passed</span>
</div>
HTML

print "<section><h2>Problems</h2>\n";
if (@problems) {
    for my $p (sort { ($a->[0] eq 'bad' ? 0 : 1) <=> ($b->[0] eq 'bad' ? 0 : 1) } @problems) {
        print '<div class="problem ' . ($p->[0] eq 'bad' ? 'bad' : '') . '">' . esc($p->[1]) . say_block($p->[2]) . "</div>\n";
    }
} else {
    print "<p class=\"good\">None found.</p>\n";
}
print "</section>\n";

print "<section><h2>Server</h2><table><tbody>\n";
print kv('Ubuntu', $server{OS}), kv('Hostname', $server{HOSTNAME}), kv('Up', $server{UPTIME}),
      kv('Disk /', ($server{DISK} // '') . (defined $server{DISK_PCT} && $server{DISK_PCT} ne '' ? " ($server{DISK_PCT}%)" : '')),
      kv('Memory', $server{MEMORY}), kv('nginx', $server{NGINX}), kv('PHP', $server{PHP}), kv('MySQL', $server{MYSQL}),
      kv('Redis / Valkey', $server{REDIS}), kv('Certbot', $server{CERTBOT}), kv('Firewall', $server{FIREWALL});
print "</tbody></table></section>\n";

print "<section><h2>Sites</h2>\n";
if (@managed) {
    print "<div class=\"sites\">\n";
    for my $d (@managed) {
        my $s = $site{$d};
        my $left = days_until($s->{CERT_EXPIRES});
        my $https = ($s->{HTTPS} // '') eq 'yes' ? 'yes, certificate until ' . ($s->{CERT_EXPIRES} // '?') . (defined $left ? " ($left days)" : '') : 'no (HTTP only)';
        my $state = ($s->{SUSPENDED} // '') eq 'yes' ? '<span class="badge warn">suspended</span>' : ($s->{POOL} // '') eq 'down' ? '<span class="badge bad">PHP down</span>' : '<span class="badge ok">serving</span>';
        print "<div class=\"site\"><h3>" . esc($d) . " $state</h3><table><tbody>\n";
        print kv('PHP', ($s->{PHP} // '') . ' (pool ' . ($s->{POOL} // '?') . ')'), kv('HTTPS', $https),
              kv('Also serves', $s->{ALIASES} || '-'), kv('www', $s->{WWW} ? "$s->{WWW} → $d" : '-'),
              kv('Live commit', ($s->{COMMIT} // '') . ($s->{BRANCH} ? " ($s->{BRANCH})" : '')), kv('Release', $s->{RELEASE} || '-'),
              kv('Laravel', $s->{LARAVEL}), kv('.env', $s->{ENV}), kv('Workers', $s->{WORKERS} || 'none'), kv('Scheduler', $s->{SCHEDULER});
        print "</tbody></table></div>\n";
    }
    print "</div>\n";
} else {
    print "<p class=\"muted\">No Servio sites on this server yet.</p>\n";
}
my @other = grep { ($site{$_}{MANAGED} // '') ne 'yes' } @sites;
print '<p class="muted">Not managed by Servio: ' . esc(join(', ', @other)) . "</p>\n" if @other && $only eq '';
print "</section>\n";

print "<section><h2>Backups on this laptop</h2>\n";
if (@managed) {
    print "<table><thead><tr><th>Site</th><th>Kind</th><th>How many</th><th>Newest</th><th>Its size</th><th>All together</th></tr></thead><tbody>\n";
    for my $d (@managed) {
        for my $kind ('db', 'files') {
            my $b = $backup{$d}{$kind} // { count => 0 };
            my $age = days_since_name($b->{newest});
            print row(esc($d), ($kind eq 'db' ? 'database' : 'uploads'), esc($b->{count} || 0),
                      $b->{count} ? esc($b->{newest}) . (defined $age ? " <span class=\"muted\">($age days ago)</span>" : '') : '<span class="muted">none</span>',
                      $b->{count} ? esc(human($b->{bytes})) : '-', $b->{count} ? esc(human($b->{total})) : '-');
        }
    }
    print "</tbody></table><p class=\"muted\">Backups live only on laptops (~/ServioBackups), never on the server.</p>\n";
} else {
    print "<p class=\"muted\">No sites.</p>\n";
}
print "</section>\n";

print "<section><h2>Health</h2>\n" . checks_table(@health);
print '<h3>Likely cause</h3><ul>' . join('', map { '<li>' . esc($_) . '</li>' } @likely) . "</ul>\n" if @likely;
print "</section>\n";

print "<section><h2>Security check</h2>\n" . checks_table(@security) . "</section>\n";

print "<section><h2>Deploy history</h2>\n";
for my $d (@managed) {
    my (@deploys, @releases);
    for (split /\n/, slurp("$work/history-$d")) {
        push @deploys, [split /\|/, $1, -1] if /^SERVIO_DEPLOY=(.*)$/;
        push @releases, [split /\|/, $1, -1] if /^SERVIO_RELEASE=(.*)$/;
    }
    print '<h3>' . esc($d) . "</h3>\n";
    if (@deploys) {
        print "<table><thead><tr><th>When (UTC)</th><th>What</th><th>By</th><th>Result</th><th>Took</th><th>Commit</th></tr></thead><tbody>\n";
        for my $x (reverse @deploys) {
            my ($t, $kind, $by, $res, $dur) = @$x;
            # The release a deploy made is named after its START (= the log time minus the duration).
            my $commit = '?';
            # (Each match into its own list: a later regex would overwrite $1, $2...)
            my @when = ($t // '') =~ /^(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)Z$/;
            if (@when && ($kind // '') eq 'deploy') {
                my ($secs) = ($dur // '') =~ /^(\d+)s$/;
                my $start = timegm($when[5], $when[4], $when[3], $when[2], $when[1] - 1, $when[0]) - ($secs // 0);
                for my $r (@releases) {
                    my @rw = ($r->[1] // '') =~ /^(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)(\d\d)-/ or next;
                    my $rt = timegm($rw[5], $rw[4], $rw[3], $rw[2], $rw[1] - 1, $rw[0]);
                    if (abs($rt - $start) <= 60) { $commit = $r->[2]; last }
                }
            }
            my $badge = ($res // '') eq 'ok' ? 'ok' : 'bad';
            print row(esc($t), esc($kind), esc($by), "<span class=\"badge $badge\">" . esc($res) . '</span>', esc($dur), '<code>' . esc($commit) . '</code>');
        }
        print "</tbody></table>\n";
    } else {
        print "<p class=\"muted\">No deploys through servio-agent yet.</p>\n";
    }
    my ($live) = grep { $_->[0] eq 'live' } @releases;
    print '<p class="muted">Live: <code>' . esc($live->[1]) . '</code> (' . esc($live->[2]) . '), ' . scalar(@releases) . " release(s) kept for rollback.</p>\n" if $live;
}
print "<p class=\"muted\">No sites.</p>\n" unless @managed;
print "</section>\n";

print <<'HTML';
<p class="muted" style="margin-top:22px">A snapshot. For a fresh one, ask Claude: "make a report of this server". Changes are never made from this page: say them to Claude.</p>
</div>
<script>
document.querySelectorAll(".copy").forEach(function (b) {
  b.addEventListener("click", function () {
    var t = b.getAttribute("data-copy");
    function done() { b.textContent = "Copied"; setTimeout(function () { b.textContent = "Copy"; }, 1300); }
    if (navigator.clipboard && navigator.clipboard.writeText) navigator.clipboard.writeText(t).then(done, function () {});
  });
});
</script>
</body>
</html>
HTML
