#!/usr/bin/perl
#
# Targeted guard for the Add/Change to Cluster menu icons in
# lib/PACTerminal.pm (C5, 9805a84): the icon choice used to be a
# ternary, and the icon census test only checks name sets and
# occurrence counts, so a swap of add/edit between the two shapes (or
# a return to a ternary declaration) would stay green.  This test
# pins the literal declarations of BOTH shapes, in both builder
# blocks (terminal context and tab context).
#
# PACTerminal.pm cannot be loaded headless (Gtk3), so the source text
# is inspected only - no GTK, no display, no spawned processes. Same
# pattern as test_asbru_conn_preflight_scan.pl.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use Test::More;

my $term = File::Spec->catfile($Bin, '..', '..', 'lib', 'PACTerminal.pm');
ok(-f $term, "PACTerminal source found") or BAIL_OUT("missing $term");

open my $fh, '<', $term or BAIL_OUT("cannot read $term: $!");
my $src = do { local $/; <$fh> };
close $fh;

# 1. Both builder blocks (terminal context and tab context) are found
#    by their shared comment anchor - exactly two occurrences.
my @blocks = $src =~ /(# Add to cluster \/ change to another cluster.*?\n    \}\n)/sg;
is(scalar @blocks, 2, "both Add/Change to Cluster builder blocks found")
    or BAIL_OUT("expected 2 blocks, got " . scalar @blocks);

for my $i (0 .. $#blocks) {
    my $block = $blocks[$i];

    # 2. The 'Add to Cluster' shape declares add/gtk-add literally, in
    #    the SAME declaration as its label (adjacency-bound, so a swap
    #    cannot be masked by the other branch's declarations).
    like($block, qr/label => _t\('Add to Cluster'\),\s*logical_icon => 'add',\s*stockicon => 'gtk-add'/,
        "block $i: Add shape declares logical_icon 'add' and stockicon 'gtk-add'");

    # 3. The 'Change to Cluster' shape declares edit/gtk-edit literally.
    like($block, qr/label => _t\('Change to Cluster'\),\s*logical_icon => 'edit',\s*stockicon => 'gtk-edit'/,
        "block $i: Change shape declares logical_icon 'edit' and stockicon 'gtk-edit'");

    # 4. No ternary in the icon declarations: the literal form must
    #    survive a refactor (the census test cannot see a ternary).
    unlike($block, qr/logical_icon\s*=>[^,;]*\?/,
        "block $i: icon declarations are literals, not a ternary");
}

done_testing();
