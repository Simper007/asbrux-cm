#!/usr/bin/perl
#
# Source-inspection guard + behavioural regression for the B1 fix in
# lib/asbru_conn: the SSH destination pre-check must accept valid commands
# whose final token follows a non-word character (e.g. the closing quote of
# a ProxyCommand, as produced by the PuTTY import), and the two pre-spawn
# abort blocks must abort instead of falling through to $EXP->spawn().
#
# B7 extension: postpend is appended as "$connection_cmd $POSTPEND_COMMAND "
# with a trailing space, and every destination alternative anchors on $ with
# a non-space final char, so the check probes a whitespace-stripped copy -
# otherwise an SSH connection with postpend enabled was always refused as
# "missing destination" and aborted.
#
# asbru_conn cannot be loaded headless (Gtk3 '-init' at compile time plus the
# Expect runtime), so this test inspects the source text only - no GTK, no
# display, no spawned processes. Same pattern as test_asbru_conn_cmd_file.pl.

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

# 1. The destination probe is pulled out of the source and exercised
#    behaviourally through the same whitespace-strip the production code
#    runs, so any tweak is tested rather than pinned blind.
my ($re_src) = $src =~ /my \$_dest_ok = \(\$dest_probe =~ (\/.*\/)\);/;
ok(defined $re_src, "destination-check regex located in the source")
    or BAIL_OUT("destination check not found");
# B7 guard: the probe must strip trailing whitespace before matching
# (postpend appends it). Without this line the $-anchored alternatives
# reject every postpend command again.
like($src, qr/\$dest_probe =~ s\/\\s\+\\z\/\/;/,
    "destination probe strips trailing whitespace (B7)");
# B7 guard: the probe works on a copy - $connection_cmd itself must stay
# untouched so the error log and the die() below still show the original
# command. An in-place strip would keep the other guards passing while
# silently changing what the diagnostics report.
like($src, qr/my \$dest_probe = \$connection_cmd;/,
    "destination probe is a copy, \$connection_cmd stays untouched (B7)");
# Re-quote the extracted body with qr// instead of eval of a bare /.../
# string literal, which does not hand back a usable pattern here: strip the
# two delimiters and re-quote.
my $re_body = substr($re_src, 1, -1);
my $re = eval { qr/$re_body/ };
ok(defined $re, "destination regex compiles") or BAIL_OUT("regex does not compile: $@");

# Replicate the production probe: strip trailing whitespace, then match.
sub dest_ok {
    my ($cmd) = @_;
    $cmd =~ s/\s+\z//;
    return $cmd =~ $re;
}

# The exact command the owner's PuTTY import produced (B1): valid, but the
# old regex rejected it because the leading \b could not match between the
# ProxyCommand closing quote and the space before the host.
ok(dest_ok("ssh -p 22 -o ProxyCommand='nc -x proxy:80 %h %p' aaa-as-1.oss.ur.rt.ru"),
    "imported PuTTY command with ProxyCommand counts as having a destination");
ok(dest_ok("ssh -p 22 host.example.com"), "plain host counts as a destination");
ok(dest_ok("ssh user\@host.example.com"), "user\@host counts as a destination");
ok(dest_ok("ssh -J user\@jump server"), "-J jump form counts as a destination");

ok(!dest_ok("ssh -p"), "option-only command still refused");
ok(!dest_ok("ssh"), "bare ssh still refused");

# B7: with postpend enabled the command carries a trailing space (and the
# whole tail when the postpend command is empty) - the check must not
# refuse those, but stripping must not weaken the refusals either.
ok(dest_ok("ssh user\@host.example.com tail -f /var/log/syslog "),
    "postpend tail with trailing space still counts as having a destination");
ok(dest_ok("ssh user\@host.example.com "),
    "empty postpend (trailing space only) still counts as having a destination");
ok(dest_ok("ssh host.example.com\t  "),
    "multiple trailing whitespace still counts as having a destination");
ok(dest_ok("ssh host.example.com\n"),
    "trailing newline still counts as having a destination (the strip uses \\z)");
# Two trailing spaces: the exact empty-postpend product shape
# ("$connection_cmd $POSTPEND_COMMAND " with an empty POSTPEND_COMMAND).
ok(!dest_ok("ssh -p  "), "option-only command with postpend spaces still refused");

# 2. The old word-boundary form must not come back: the alternatives start
#    with \s (or -J after a quote), where a leading \b misfires (B1).
#    The guard pins the literal source form (regex delimiter + \b(?:-J); an
#    "= /..." anchor would never occur on the "= ($dest_probe =~ " line
#    and would pass vacuously even if the \b came back).
unlike($src, qr{/\\b\(\?:-J}, "no leading \\b before the destination alternatives");

# 3. Both pre-spawn abort blocks must terminate the script after _hardClose;
#    falling through reached $EXP->spawn() on a dead handle (B1 cascade:
#    /dev/pts errors + Expect warnings). [^{}]*? keeps each guard inside its
#    own block - a lazy .*? could jump the closing brace and match the other
#    block's exit, hiding a removed exit. The abort must be exit 1 (non-zero)
#    so the parent can tell it apart from a clean exit.
like($src, qr/Unresolved placeholders in command[^{}]*?_hardClose\(\$EXP, \$UUID\);\s*\n\s*exit\s+1;/s,
    "placeholder preflight aborts after _hardClose");
like($src, qr/SSH command missing destination host[^{}]*?_hardClose\(\$EXP, \$UUID\);\s*\n\s*exit\s+1;/s,
    "destination check aborts after _hardClose");

done_testing();
