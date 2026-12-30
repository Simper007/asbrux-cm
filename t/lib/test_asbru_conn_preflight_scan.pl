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

# 1. The scan must cover the ORIGINAL command text, not only the spawned one.
like($block, qr/\$preflight_probe\s*=\s*join\("\\n",\s*\$connection_cmd,\s*\$do_connection_cmd\)/,
    "preflight probes \$connection_cmd and \$do_connection_cmd together");
like($block, qr/\$preflight_probe\s*=~/,
    "the placeholder regexes run against the combined probe");

# 2. Both placeholder flavors are still scanned (named <GV:>-style
#    placeholders and <<proxy_/jump_>> substitutes) - pin the alternatives,
#    not just any match, so a weakened regex cannot pass.
like($block, qr/<\(\?:GV\|V\|ASK\|ENV\|CMD\|CTRL_\|TEE\|PIPE\):/,
    "named-placeholder alternative preserved");
like($block, qr/<<\(\?:proxy\|jump\)_\(\?:host\|port\|user\|pass\)>>/,
    "<<proxy_/jump_>> alternative preserved");

# 3. The diagnostic must come from the ORIGINAL text (newlines flattened,
#    secrets masked) - diagnosing sh "$CMD_FILE" would be useless.
like($block, qr/my\s+\$diag\s*=\s*\$connection_cmd;\s*\$diag\s*=~\s*s\/\\R\/\s\/g;/,
    "diagnostic flattens the original command text");
like($block, qr/_mask_proxy_secrets\(\$diag\)/,
    "diagnostic is masked before logging");

# 4. The B1 abort contract must survive: CLOSE to the UI, _hardClose, and
#    exit 1 (no fall-through to spawn on a dead handle).
like($block, qr/ctrl\("CLOSE:Unresolved placeholders/,
    "CLOSE message preserved");
like($block, qr/_hardClose\(\$EXP,\s*\$UUID\)/,
    "_hardClose preserved");
like($block, qr/exit\s+1;/,
    "exit 1 preserved");

done_testing();
