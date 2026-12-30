#!/usr/bin/perl
#
# Regression guard for the M1/B8 GETCMD error-surfacing fix in
# lib/asbru_conn: under 'Get Command line' no PACMain socket is opened on
# purpose, so ctrl() used to swallow CLOSE: failure reasons and the editor
# could only show its generic error. ctrl() must duplicate every message to
# STDERR under GETCMD, and the early SSH destination validation must abort
# with exit 1 instead of falling through.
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

# 1. The early destination validation must abort: _hardClose followed by
#    exit 1 inside the same block (the B1 contract, applied to this block).
my ($dest_block) = $src =~ /(# Validate destination for SSH-like methods early.*?\n\})/s;
ok(defined $dest_block, "destination-validation block located")
    or BAIL_OUT("the destination-validation block was not found");
like($dest_block, qr/ctrl\("CLOSE:Destination host\/IP is empty/,
    "CLOSE reason is sent");
like($dest_block, qr/_hardClose\(\$EXP,\s*\$UUID\);\s*\n\s*exit\s+1;/,
    "_hardClose is followed by exit 1 (no fall-through)");

# 2. open_socket() must keep skipping the socket under GETCMD (the premise
#    of the fix: $SOCKET stays undef, so ctrl() takes the no-socket branch).
like($src, qr/sub open_socket\s*\{\s*if\s*\(\$GETCMD\)\s*\{\s*return\s+0;/,
    "open_socket still returns 0 under GETCMD");

# 3. ctrl()'s no-socket branch must duplicate messages to STDERR under GETCMD.
my ($ctrl_body) = $src =~ /sub ctrl\s*\{(.*?)\n\}/s;
ok(defined $ctrl_body, "ctrl body extracted")
    or BAIL_OUT("cannot extract ctrl body");
like($ctrl_body, qr/if\s*\(\$GETCMD\)\s*\{\s*print\s+STDERR\s+"\$msg\\n"\s*;\s*\}/,
    "GETCMD duplicates the message to STDERR");
# The duplication must sit INSIDE the !defined $SOCKET branch, before any
# socket send - otherwise a real-socket run would double-deliver.
my $nosock_pos = index($ctrl_body, 'if (!defined $SOCKET)');
my $stderr_pos = index($ctrl_body, 'print STDERR');
my $send_pos   = index($ctrl_body, '$SOCKET->send');
ok($nosock_pos >= 0 && $stderr_pos > $nosock_pos && ($send_pos < 0 || $stderr_pos < $send_pos),
    "STDERR duplication is inside the no-socket branch, before the socket send");
# The legacy test/headless STDOUT line must survive untouched.
like($ctrl_body, qr/ASBRU_TEST_VERBOSE.*?_out\("\$msg\\n"\)/s,
    "test-verbose STDOUT emission preserved");

done_testing();
