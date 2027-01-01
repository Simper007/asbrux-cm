#!/usr/bin/perl
#
# Regression guard for the P1 preflight widening in lib/asbru_conn: the
# unresolved-placeholder scan must probe the ORIGINAL $connection_cmd as well
# as $do_connection_cmd, because on the cmd-file path $do_connection_cmd is
# only sh "$CMD_FILE" and the real text lives inside the written file.
#
# asbru_conn cannot be loaded headless (Gtk3 '-init' at compile time plus the
# Expect runtime), so this test inspects the source text only - no GTK, no
# display, no spawned processes. Same pattern as
# test_asbru_conn_no_at_bridge.pl.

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

# Locate the preflight block: from its comment anchor to the first column-0
# closing brace (the block body is indented, so that is the block end).
my ($block) = $src =~ /(# Preflight:.*?\n\})/s;
ok(defined $block, "preflight block located")
    or BAIL_OUT("the preflight block was not found");

# Every text pin below runs against the comment-stripped body: the
# explanatory comments inside the block mention tokens and regex forms,
# and a comment must never satisfy a pin (K2 M1 lesson, K4 review).
(my $code = $block) =~ s/^\s*#.*$//mg;

# 1. The scan must cover the ORIGINAL command text, not only the spawned one.
like($code, qr/\$preflight_probe\s*=\s*join\("\\n",\s*\$connection_cmd,\s*\$do_connection_cmd\)/,
    "preflight probes \$connection_cmd and \$do_connection_cmd together");
like($code, qr/\$preflight_probe\s*=~/,
    "the placeholder regexes run against the combined probe");

# 2. Both placeholder flavors are still scanned (named <GV:>-style
#    placeholders and <<proxy_/jump_>> substitutes) - pin the alternatives,
#    not just any match, so a weakened regex cannot pass.
like($code, qr/<\(\?:GV\|V\|ASK\|ENV\|CMD\|CTRL_\|TEE\|PIPE\):/,
    "named-placeholder alternative preserved");
like($code, qr/<<\(\?:proxy\|jump\)_\(\?:host\|port\|user\|pass\)>>/,
    "<<proxy_/jump_>> alternative preserved");

# 3. The diagnostic must come from the ORIGINAL text (newlines flattened,
#    secrets masked) - diagnosing sh "$CMD_FILE" would be useless.
like($code, qr/my\s+\$diag\s*=\s*\$connection_cmd;\s*\$diag\s*=~\s*s\/\\R\/\s\/g;/,
    "diagnostic flattens the original command text");
like($code, qr/_mask_proxy_secrets\(\$diag\)/,
    "diagnostic is masked before logging");

# 4. The B1 abort contract must survive: CLOSE to the UI, _hardClose, and
#    exit 1 (no fall-through to spawn on a dead handle).
like($code, qr/ctrl\("CLOSE:Unresolved placeholders/,
    "CLOSE message preserved");
like($code, qr/_hardClose\(\$EXP,\s*\$UUID\)/,
    "_hardClose preserved");
like($code, qr/exit\s+1;/,
    "exit 1 preserved");

# 5. The bare local tokens (<PASS>, <UUID>, ...) are scanned as well:
#    PACUtils::_subst() only replaces a token whose value is defined, so
#    an unfinished connection used to spawn with a literal token in the
#    command (TODO.md M1).  Pin the new disjunction AND guard it against
#    drift: the authoritative list is read from the PACUtils.pm source
#    (asbru_conn itself cannot be loaded headless), so a future local
#    variable cannot be added there and forgotten here.  The pin is
#    bound to the disjunction form (|| $preflight_probe =~ /.../), not
#    to the bare alternative text, so a comment cannot satisfy it and
#    an inverted operator (!~) fails; the drift capture below runs on
#    the comment-stripped body and matches ONLY this alternative - the
#    named family ends with ':' and the <<proxy_|jump_>> with '>>'.
my $utils = File::Spec->catfile($Bin, '..', '..', 'lib', 'PACUtils.pm');
ok(-f $utils, "PACUtils source found") or BAIL_OUT("missing $utils");
open my $u_fh, '<', $utils or BAIL_OUT("cannot read $utils: $!");
my $utils_src = do { local $/; <$u_fh> };
close $u_fh;
my ($local_vars_src) = $utils_src =~ /my\s+\@LOCAL_VARS\s*=\s*\((.*?)\);/s;
ok(defined $local_vars_src, "\@LOCAL_VARS list located in PACUtils.pm")
    or BAIL_OUT("the \@LOCAL_VARS list was not found");
my @local_vars = $local_vars_src =~ /'([A-Z0-9_]+)'/g;
ok(scalar(@local_vars) > 0, "\@LOCAL_VARS parsed")
    or BAIL_OUT("empty \@LOCAL_VARS parse");
like($code, qr/\|\|\s*\$preflight_probe\s*=~\s*\/<\(\?:UUID\|SOCKS5_PORT\|TIMESTAMP\|DATE_Y\|DATE_M\|DATE_D\|TIME_H\|TIME_M\|TIME_S\|NAME\|TITLE\|IP\|PORT\|USER\|PASS\)>\/\s*\|\|/,
    "bare local-token disjunction preserved in the ||-chain");
my ($local_alt) = $code =~ /<\(\?:([A-Z0-9_]+(?:\|[A-Z0-9_]+)+)\)>/;
ok(defined $local_alt, "local-token alternative located for the drift check")
    or BAIL_OUT("the local-token alternative was not found");
is_deeply([sort split(/\|/, $local_alt)], [sort @local_vars],
    "the local-token alternative mirrors \@LOCAL_VARS exactly (drift guard)");

# 6. <command prompt> is replaced only by asbru_conn::subst, on the
#    known-UUID path (an unknown UUID dies earlier at the config check),
#    so a literal <command prompt> surviving into the preflight means
#    the substitution chain left it unresolved - e.g. the prompt value
#    itself or a <GV:...> value contains the token.  The pin is bound to
#    the disjunction form, not to the bare token text: the explanatory
#    comment above the condition also mentions the token, and a comment
#    must not be able to satisfy the pin (K2 M1 lesson).
like($code, qr/\|\|\s*\$preflight_probe\s*=~\s*\/<command prompt>\/\)/,
    "literal <command prompt> disjunction preserved");

done_testing();
