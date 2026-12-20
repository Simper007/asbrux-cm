#!/usr/bin/perl
#
# Regression guard for the NO_AT_BRIDGE BEGIN block in asbru_conn.
#
# The block must stay above every module import that can pull in Gtk3:
# PACLogger pulls in PACUtils, which runs `use Gtk3 '-init'` at compile time,
# and atk-bridge reads NO_AT_BRIDGE during that init.  If a future edit slips
# an import above the BEGIN block, the accessibility-bus dbind-WARNING quietly
# returns into the user's terminal and no other test would notice.
# Pure source inspection - no GTK, no display, no spawned processes.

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

# Locate the specific BEGIN block (the one opening with the capture line),
# anchored at line start, so a commented "BEGIN {" or an unrelated block
# above cannot shift the anchor.
my ($head) = $src =~ /\A(.*?)^BEGIN\s*\{[^}]*\$ORIG_NO_AT_BRIDGE\s*=/ms;
ok(defined $head, "NO_AT_BRIDGE BEGIN block located")
    or BAIL_OUT("the NO_AT_BRIDGE BEGIN block was not found");

like($src, qr/BEGIN\s*\{.*?\$ENV\{NO_AT_BRIDGE\}\s*=\s*'1'\s+unless\s+defined/s,
    "NO_AT_BRIDGE is set to '1' unless already defined");

# Everything above the block must be inert: comments, blank lines, the
# shebang, core pragmas and the capture declaration.  Any use/require/do/eval
# there (quoted or not) could load Gtk3 before the block runs.
my @bad = grep {
    !/^\s*$/
      && !/^\s*#/
      && !/^use\s+(?:strict|warnings|utf8|bytes|constant)\s*;\s*$/
      && !/^our\s+\$ORIG_NO_AT_BRIDGE\s*;\s*$/
} split /\n/, $head;
is_deeply(\@bad, [], "only inert lines above the NO_AT_BRIDGE BEGIN block");

# Everything below is searched after the head, so text inside comments above
# the block cannot produce a false match.
my $rest = substr($src, length($head));
my $cap_pos   = index($rest, '$ORIG_NO_AT_BRIDGE = $ENV{NO_AT_BRIDGE}');
my $set_pos   = index($rest, "\$ENV{NO_AT_BRIDGE} = '1' unless defined");
my $loc_pos   = index($rest, 'local $ENV{NO_AT_BRIDGE}');
my $spawn_pos = index($rest, '$EXP->spawn');
ok($cap_pos >= 0 && $set_pos >= 0 && $loc_pos >= 0 && $spawn_pos >= 0,
    "capture, override, restore and spawn all present");
ok($cap_pos < $set_pos, "capture precedes the override");
ok($loc_pos < $spawn_pos, "restore precedes the spawn");

# The restore must reproduce both branches exactly: the captured value when
# it was set, and removal of the variable when it was not (an empty-string
# fallback would regress the portability fix).
my $between = substr($rest, $loc_pos, $spawn_pos - $loc_pos);
like($between,
    qr/if\s*\(\s*defined\s+\$ORIG_NO_AT_BRIDGE\s*\)\s*\{[^}]*\$ENV\{NO_AT_BRIDGE\}\s*=\s*\$ORIG_NO_AT_BRIDGE\s*;/s,
    "restores the captured value when it was set");
like($between,
    qr/else\s*\{\s*delete\s+\$ENV\{NO_AT_BRIDGE\}\s*;?\s*\}/s,
    "removes the variable when it was not set");
unlike($between, qr/=\s*(?:""|'')/, "no empty-string fallback");

# The spawn must stay inside the localized block: scan the text between the
# restore and the spawn (variable subscripts such as $ENV{...} removed, they
# are not block braces) and require the brace depth to stay >= 1, so neither
# a plain close nor a close-and-reopen before the spawn can slip through.
(my $scan = $between) =~ s/\$\w+\{[^{}]*\}//g;
my $depth = 1;
my $min_depth = 1;
for my $ch (split //, $scan) {
    if    ($ch eq '{') { $depth++ }
    elsif ($ch eq '}') { $depth-- }
    $min_depth = $depth if $depth < $min_depth;
}
ok($min_depth >= 1, "spawn is still inside the localized block");

done_testing();
