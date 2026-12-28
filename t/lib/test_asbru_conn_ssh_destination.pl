#!/usr/bin/perl
#
# Source-inspection guard + behavioural regression for the B1 fix in
# lib/asbru_conn: the SSH destination pre-check must accept valid commands
# whose final token follows a non-word character (e.g. the closing quote of
# a ProxyCommand, as produced by the PuTTY import), and the two pre-spawn
# abort blocks must abort instead of falling through to $EXP->spawn().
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

# 1. The destination regex is pulled out of the source and exercised
#    behaviourally, so any regex tweak is tested rather than pinned blind.
my ($re_src) = $src =~ /my \$_dest_ok = \(\$connection_cmd =~ (\/.*\/)\);/;
ok(defined $re_src, "destination-check regex located in the source")
    or BAIL_OUT("destination check not found");
# Re-quote the extracted body with qr// instead of eval of a bare /.../
# string literal, which does not hand back a usable pattern here: strip the
# two delimiters and re-quote.
my $re_body = substr($re_src, 1, -1);
my $re = eval { qr/$re_body/ };
ok(defined $re, "destination regex compiles") or BAIL_OUT("regex does not compile: $@");

# The exact command the owner's PuTTY import produced (B1): valid, but the
# old regex rejected it because the leading \b could not match between the
# ProxyCommand closing quote and the space before the host.
ok("ssh -p 22 -o ProxyCommand='nc -x proxy:80 %h %p' aaa-as-1.oss.ur.rt.ru" =~ $re,
    "imported PuTTY command with ProxyCommand counts as having a destination");
ok("ssh -p 22 host.example.com" =~ $re, "plain host counts as a destination");
ok("ssh user\@host.example.com" =~ $re, "user\@host counts as a destination");
ok("ssh -J user\@jump server" =~ $re, "-J jump form counts as a destination");

ok(!("ssh -p" =~ $re), "option-only command still refused");
ok(!("ssh" =~ $re), "bare ssh still refused");

# 2. The old word-boundary form must not come back: the alternatives start
#    with \s (or -J after a quote), where a leading \b misfires (B1).
#    The guard pins the literal source form (regex delimiter + \b(?:-J); an
#    "= /..." anchor would never occur on the "= ($connection_cmd =~ " line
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
