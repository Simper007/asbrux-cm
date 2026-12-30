#!/usr/bin/perl
#
# Source-inspection guard + behavioural regression for the B10 fix in
# lib/asbru_conn: the SSH proxy command must work on systems that have ncat
# but no nc (the owner's ALT Linux 11 WSL), must quote proxy credentials
# safely for the two-level sh/ssh ProxyCommand parse, and must never leak
# the proxy password into logs or status messages.
#
# asbru_conn cannot be loaded headless (Gtk3 '-init' at compile time plus
# the Expect runtime), so this test inspects the source text and exercises
# the extracted proxy helpers in a sandbox package - no GTK, no display, no
# user-facing processes. Same pattern as test_asbru_conn_ssh_destination.pl.
#
# %-escaping contract (verified on OpenSSH 9.6p1 in the owner's WSL):
# ssh expands %-specifiers in ProxyCommand BEFORE handing the value to
# sh -c; an unknown %x aborts ssh before the command runs, and %% yields a
# literal %. Hence _proxy_cmd_token doubles every % before shell-quoting.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use Test::More;

my $conn = File::Spec->catfile($Bin, '..', '..', 'lib', 'asbru_conn');
ok(-f $conn, "asbru_conn source found") or BAIL_OUT("missing $conn");

open my $fh, '<', $conn or BAIL_OUT("cannot read $conn: $!");
my $src = do { local $/; <$fh> };
close $fh;

# 1. Slice out the proxy helper block (it runs from _shquote_single up to
#    _setProxy) and load it into a sandbox package with stubbed helpers, so
#    the real sub bodies are exercised instead of pinned blind.
my $start = index($src, 'sub _shquote_single {');
my $end   = index($src, 'sub _setProxy {');
ok($start >= 0 && $end > $start, "proxy helper block located between markers")
    or BAIL_OUT("cannot locate the proxy helper block");
my $slice = substr($src, $start, $end - $start);

for my $sub (qw(_shquote_single _proxy_cmd_token _proxy_cmd_token_body _mask_proxy_secrets _getProxyCmd)) {
    like($slice, qr/sub \Q$sub\E \{/, "helper $sub present in the slice");
}

my $code = <<'PRE';
package ProxyCmdTest;
use strict;
use warnings;
our $proxy_pass = '';
our $EXP = undef;
our $UUID = 'TESTUUID';
sub ctrl { return 1; }
sub _hardClose { return 0; }
{
    package PACUtils;
    our %STUB_WHICH;
    sub which_cached { return $STUB_WHICH{$_[0]} // ''; }
}
{
    package PACLogger;
    sub log_error { return 1; }
}
PRE
$code .= $slice . "\n1;";
my $ok = eval $code;
ok($ok, "extracted proxy helpers compile in the sandbox") or BAIL_OUT("eval failed: $@");

# 2. _shquote_single: literal expectations, shell-independent.
is(ProxyCmdTest::_shquote_single('plain'),      "'plain'",     "plain token wrapped in single quotes");
is(ProxyCmdTest::_shquote_single('with space'), "'with space'", "spaces survive inside quotes");
is(ProxyCmdTest::_shquote_single("pa'ss"),      "'pa'\\''ss'", "embedded ' uses the '\\'' idiom");
is(ProxyCmdTest::_shquote_single(''),           "''",          "empty string -> empty quotes");
is(ProxyCmdTest::_shquote_single(undef),        "''",          "undef -> empty quotes");

# 3. _proxy_cmd_token: % doubling BEFORE shell quoting (ssh expands
#    %-specifiers before sh parses the ProxyCommand value; an unknown %x
#    aborts ssh, so a raw % in a password breaks the whole connection).
is(ProxyCmdTest::_proxy_cmd_token('p%ss'),  "'p%%ss'",       "single % doubled");
is(ProxyCmdTest::_proxy_cmd_token('100%'), "'100%%'",       "trailing % doubled");
is(ProxyCmdTest::_proxy_cmd_token("a%'b"), "'a%%'\\''b'",   "% doubled and ' escaped");
is(ProxyCmdTest::_proxy_cmd_token('%h'),   "'%%h'",         "%h inside a token stays data, not a specifier");

# 4. _getProxyCmd list context: raw argv - the IPC::Open3 caller in
#    _openSocksTunnel must not see quotes or % doubling.
{
    local %PACUtils::STUB_WHICH = (ncat => '/usr/bin/ncat', nc => '/usr/bin/nc');
    my @argv = ProxyCmdTest::_getProxyCmd('socks5', '10.0.0.1', '1080', 'user', 'p ss');
    is_deeply(\@argv,
        ['ncat', '--proxy', '10.0.0.1:1080', '--proxy-type', 'socks5', '--proxy-auth', 'user:p ss'],
        "list context stays raw (Open3 callers must not see quotes)");
}
{
    local %PACUtils::STUB_WHICH = (nc => '/usr/bin/nc');
    my %expect_nc = (socks5 => '5', socks4 => '4', http => 'connect');
    for my $type (qw(socks5 socks4 http)) {
        my @argv = ProxyCmdTest::_getProxyCmd($type, '10.0.0.1', '1080', '', undef);
        is_deeply(\@argv,
            ['nc', '-X', $expect_nc{$type}, '-x', '10.0.0.1:1080'],
            "nc fallback maps $type explicitly (B10: no more bare nc -x)");
    }
}
{
    local %PACUtils::STUB_WHICH = (ncat => '/usr/bin/ncat');
    for my $type (qw(socks5 socks4 http)) {
        my @argv = ProxyCmdTest::_getProxyCmd($type, '10.0.0.1', '1080', '', undef);
        is_deeply(\@argv,
            ['ncat', '--proxy', '10.0.0.1:1080', '--proxy-type', $type],
            "ncat without proxy user carries no --proxy-auth ($type)");
    }
}

# 5. _getProxyCmd scalar context: every token quoted, % doubled, %h %p tail.
{
    local %PACUtils::STUB_WHICH = (ncat => '/usr/bin/ncat');
    my $cmd = ProxyCmdTest::_getProxyCmd('socks5', '10.0.0.1', '1080', 'user', 'p%ss');
    is($cmd,
        "'ncat' '--proxy' '10.0.0.1:1080' '--proxy-type' 'socks5' '--proxy-auth' 'user:p%%ss' '%h' '%p'",
        "scalar contract: quoted tokens, %% for ssh expansion, quoted %h %p tail");
}

# 6. _mask_proxy_secrets: marker replacement, no-op without a password.
{
    local $ProxyCmdTest::proxy_pass = 'MARKPASS123';
    is(ProxyCmdTest::_mask_proxy_secrets("cmd '... MARKPASS123 ... MARKPASS123'"),
        "cmd '... <<hidden_password>> ... <<hidden_password>>'",
        "every occurrence replaced");
    is(ProxyCmdTest::_mask_proxy_secrets('unrelated text'), 'unrelated text',
        "text without the password untouched");
}
{
    local $ProxyCmdTest::proxy_pass = '';
    is(ProxyCmdTest::_mask_proxy_secrets("plain MARKPASS123 text"), "plain MARKPASS123 text",
        "no proxy password -> no-op (masking must not fire vacuously)");
}

# 6b. Rendered-form masking (B10 review): a scalar _getProxyCmd token carries
#     the password with % doubled for ssh and ' escaped for the inner sh;
#     _mask_proxy_secrets must mask that form too, longest-first, or the
#     rendered password leaks at every mask point.
{
    local %PACUtils::STUB_WHICH = (ncat => '/usr/bin/ncat');
    local $ProxyCmdTest::proxy_pass = "p%ss'q";
    my $cmd = ProxyCmdTest::_getProxyCmd('socks5', '10.0.0.1', '1080', 'user', "p%ss'q");
    my $masked = ProxyCmdTest::_mask_proxy_secrets($cmd);
    is($masked,
        "'ncat' '--proxy' '10.0.0.1:1080' '--proxy-type' 'socks5' '--proxy-auth' 'user:<<hidden_password>>' '%h' '%p'",
        "scalar command: only the rendered password is masked");
    unlike($masked, qr/\Qp%ss'q\E/, "raw password form absent");
    unlike($masked, qr/p%%ss/, "rendered password form absent");
}
{
    # Longest form first: a one-char password must not leave a % residue
    # when its rendered form (%%) is what actually appears in the text.
    local $ProxyCmdTest::proxy_pass = '%';
    is(ProxyCmdTest::_mask_proxy_secrets("x%%y and x%y"),
        'x<<hidden_password>>y and x<<hidden_password>>y',
        "rendered %% masked before raw % (no residue)");
}
{
    # No % or ' in the password -> rendered form identical to raw -> masked once.
    local $ProxyCmdTest::proxy_pass = 's3cr3t$X`y';
    is(ProxyCmdTest::_mask_proxy_secrets('cmd --flag=s3cr3t$X`y end'),
        'cmd --flag=<<hidden_password>> end',
        '$ and backtick passwords masked (rendered form identical to raw)');
}

# 7. Abort branches (source inspection only - they exit the process): B6
#    idiom, and the messages must never interpolate $proxy_pass.
like($slice, qr/Proxy authentication requires ncat[^{}]*?_hardClose\(\$EXP, \$UUID\);\s*\n\s*exit 1;/s,
    "missing-ncat abort pairs CLOSE with hardClose+exit");
like($slice, qr/no proxy helper is installed[^{}]*?_hardClose\(\$EXP, \$UUID\);\s*\n\s*exit 1;/s,
    "missing-helper abort pairs CLOSE with hardClose+exit");
unlike($slice, qr/(?:log_error|ctrl\("CLOSE:)"[^"]*\$proxy_pass/,
    "abort messages never interpolate \$proxy_pass");
unlike($src, qr/ncat is required if using proxy user\/password/,
    "old print+die path removed");

# 8. Call sites: both ProxyCommand embeds use the new wrapping, and the
#    old naive quoting / hardcoded nc argv / unquoted scalar are gone.
my $wrap = () = $src =~ /\$CONNECT_OPTS \.= " -o ProxyCommand=" \. _shquote_single\(\$proxy_cmd\);/g;
is($wrap, 2, "both proxy branches wrap the scalar contract with _shquote_single");
unlike($src, qr/-o ProxyCommand='\$proxy_cmd\s+%h %p'/, "old naive ProxyCommand quoting removed");
unlike($src, qr/\@argv = \('nc','-x',"\$proxy_ip:\$proxy_port"\);/, "old hardcoded nc -x argv removed");
unlike($src, qr/return wantarray \? \@argv : join\(' ', \@argv\);/, "old unquoted scalar contract removed");
like($src, qr/return wantarray \? \@argv : join\(' ', map \{ _proxy_cmd_token\(\$_\) \} \@argv\) \. " '%h' '%p'";/,
    "scalar contract quotes every token and appends the %h %p tail");

# 9. Masking pinned at each of the eleven log/status points (B10, plus the
#    two GETCMD output points added by the B10 review), and no stray masks
#    elsewhere - the count must stay exact (_out/msg must NOT be masked or
#    legitimate terminal output would be damaged).
my @mask_points = (
    qr/CONNECT_OPTS raw: '" \. _mask_proxy_secrets\(\$CONNECT_OPTS\)/,
    qr/CONNECT_OPTS filtered: '" \. _mask_proxy_secrets\(\$CONNECT_OPTS\)/,
    qr/Converted options: '" \. _mask_proxy_secrets\(\$CONNECT_OPTS\)/,
    qr/Final RDP command: " \. _mask_proxy_secrets\(\$connection_txt\)/,
    qr/_out\(Glib::Markup::escape_text\(_mask_proxy_secrets\(\$connection_cmd\)\)\);/,
    qr/--proxy-auth \$proxy_user:.{0,12}_mask_proxy_secrets\(\$proxy_pass\)/,
    qr/ctrl\("SPAWNING:" \. _mask_proxy_secrets\(\$connection_txt\)\)/,
    qr/aborting: " \. _mask_proxy_secrets\(\$diag\)/,
    qr/missing destination: " \. _mask_proxy_secrets\(\$connection_cmd\)/,
    qr/Cannot spawn '" \. _mask_proxy_secrets\(\$connection_cmd\)/,
    qr/SPAWNED:'" \. _mask_proxy_secrets\(\$connection_txt\) \. "' \(PID:\$\$\)/,
);
my $i = 0;
for my $re (@mask_points) {
    $i++;
    like($src, $re, "proxy password masked at log/status point $i");
}
my $masks = () = $src =~ /_mask_proxy_secrets\(/g;
is($masks, 11, "exactly eleven _mask_proxy_secrets call sites");
unlike($src, qr/--proxy-auth \$proxy_user:.{0,12}\$proxy_pass\b/,
    "GETCMD hint no longer interpolates the raw proxy password");

# 10. Optional sh round-trip: the quoting must survive a real POSIX shell
#     parse. Skipped where no POSIX shell is available (Windows).
SKIP: {
    skip "no POSIX shell on this platform", 7 if $^O eq 'MSWin32';
    for my $tok ('plain', 'with spaces', "pa'ss", '100%', 'a"b', 'semi;colon', 'dollar$var') {
        my $q = ProxyCmdTest::_shquote_single($tok);
        my $out = qx{printf '[%s]' $q};
        is($out, "[$tok]", "sh round-trip keeps $tok intact");
    }
}

done_testing();
