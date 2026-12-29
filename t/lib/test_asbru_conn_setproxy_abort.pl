#!/usr/bin/perl
#
# Source-inspection guard for the B6 fix in lib/asbru_conn: every validation
# block inside sub _setProxy that reports a CLOSE error and calls _hardClose
# must also abort with exit 1 - the same idiom as the B1 pre-spawn aborts and
# the unknown-method fatal path. Without it the script fell through to spawn
# with an empty proxy host / invalid port / empty jump HostName, so the user
# got the CLOSE message followed by a broken connection attempt.
#
# asbru_conn cannot be loaded headless (Gtk3 '-init' at compile time plus the
# Expect runtime), so this test inspects the source text only - no GTK, no
# display, no spawned processes. Same pattern as test_asbru_conn_ssh_destination.pl.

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

# 1. Slice out the _setProxy body (it runs up to the next sub) and take the
#    abort census: every _hardClose in it must be paired with an exit 1, and
#    no stray exits may appear (a new exit without hardClose means the pair
#    idiom drifted and needs a fresh look).
my $start = index($src, 'sub _setProxy {');
my $end   = index($src, 'sub _getSystemProxy {');
ok($start >= 0 && $end > $start, "_setProxy body located between markers")
    or BAIL_OUT("cannot locate the _setProxy body");
my $body = substr($src, $start, $end - $start);

my $hard = () = $body =~ /_hardClose\(\$EXP, \$UUID\);/g;
my $exit = () = $body =~ /exit\s+1;/g;
ok($hard == 7, "_setProxy has its 7 proxy/jump validation blocks (found $hard)")
    or BAIL_OUT("expected 7 _hardClose blocks, got $hard - review the census guard");
is($exit, $hard, "every _hardClose in _setProxy is paired with exit 1");
my $close = () = $body =~ /ctrl\("CLOSE:/g;
is($close, $hard, "every CLOSE notice in _setProxy has its hardClose+exit pair");

# 2. Per-block guards (matched against the _setProxy body, not the whole
#    file): each CLOSE message keeps its hardClose+exit pair.
#    [^{}]*? keeps each guard inside its own block, like the B1 test.
my @msgs = (
    "Proxy is enabled but host is empty",
    "Proxy is enabled but port is invalid",
    "Jump host is enabled but host is empty",
    "Jump host is enabled but port is invalid",
    "Global Jump is enabled but 'Jump IP' is empty",
    "Global Jump is enabled but 'Jump Port' is invalid",
    "Global Proxy is enabled but 'Proxy Port' is invalid",
);
for my $m (@msgs) {
    like($body, qr/\Q$m\E[^{}]*?_hardClose\(\$EXP, \$UUID\);\s*\n\s*exit\s+1;/s,
        "CLOSE block aborts after _hardClose: $m");
}

# 3. The one intentional non-abort in _setProxy: "Global Proxy selected, but
#    no system proxy detected" continues without a proxy (return 0). Pin the
#    contract so a future abort-everything pass cannot silently break the
#    global-proxy fallback. The text is pinned literally (the `if` modifier
#    between message and return contains braces, and a lazy .*? would jump
#    over to the sub's final return 0 and pass vacuously).
like($body, qr/no system proxy detected; continuing without proxy"\) if \$ENV\{ASBRU_DEBUG\};\s*\n\s*return 0;/,
    "missing system proxy keeps the clean return 0 path");

done_testing();
