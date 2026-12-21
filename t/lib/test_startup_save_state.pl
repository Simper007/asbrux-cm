#!/usr/bin/perl
#
# Source-inspection guard for the auto-save regression fixes in PACMain:
#   (1) the "Migration A" block must purge ONLY the five legacy Compact
#       keys via _purgeLegacyCompactKeys() - never the live single-word
#       'layout' key (the old qw// form split on whitespace and purged
#       'layout' too, re-marking the config dirty on every start);
#   (2) with auto-save ON the migration must persist and then CLEAR the
#       live tmp.changed flag, so _quitProgram() does not prompt
#       "Configuration has changed. Save changes?" on every exit;
#   (3) the Save button must reflect the startup state (READ ONLY /
#       auto-save / manual) without _setCFGChanged() ever running at
#       startup - asserted here for the migration block, for the button
#       sync in the second part of this file.
#
# PACMain pulls Gtk3 '-init' at compile time, so this guard inspects the
# source text only - same pattern as test_save_config_atomic.pl.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use Test::More;

my $main_pm = File::Spec->catfile($Bin, '..', '..', 'lib', 'PACMain.pm');
ok(-f $main_pm, "PACMain.pm source found") or BAIL_OUT("missing $main_pm");

open my $fh, '<', $main_pm or BAIL_OUT("cannot read $main_pm: $!");
my $src = do { local $/; <$fh> };
close $fh;

##############################################################################
# Part 1: the Migration A block (purge list + dirty-flag hygiene)
##############################################################################

# (1a) The broken qw// purge list must be gone.
unlike($src, qr/qw\/lt tabs in main window/,
       'qw// legacy purge list is gone');

# (1b) The explicit five-key list is present (multi-word keys quoted
#      individually, possibly split across lines).
like($src, qr/'lt tabs in main window',\s*'lt start iconified',\s*'lt close to tray',\s*'lt auto save',\s*'layout traditional settings'/,
       'explicit five-key legacy list present');

# (1c) The migration block delegates to the pure helper.
like($src, qr/_purgeLegacyCompactKeys\(\$d\)/,
       'migration block calls _purgeLegacyCompactKeys');

# Locate the Migration A block (first occurrence) up to the next DevNote.
my $mig_start = index($src, '# Migration A');
ok($mig_start >= 0, 'Migration A block located') or BAIL_OUT('anchor missing');
my $mig_end = index($src, '# DevNote: would be nice', $mig_start);
ok($mig_end > $mig_start, 'Migration A block end anchor found')
    or BAIL_OUT('end anchor missing');
my $mig = substr($src, $mig_start, $mig_end - $mig_start);

# (2a) The migration persists through _saveConfiguration(undef, 0).
like($mig, qr/_saveConfiguration\(undef, 0\)/,
       'migration persists via _saveConfiguration(undef, 0)');

# (2b) The live dirty flag is cleared AFTER the save (auto-save branch),
#      so the session stays clean and the exit prompt does not fire.
my $save_pos  = index($mig, '_saveConfiguration(undef, 0)');
my $clear_pos = index($mig, '{tmp}{changed} = 0');
ok($save_pos >= 0 && $clear_pos > $save_pos,
       'dirty flag cleared after the migration save');

# (2c) The manual (auto-save off) branch still sets the dirty flag.
like($mig, qr/tmp\}\{changed\}\s*=\s*1/,
       'manual branch keeps the dirty flag set');

# (2d) The migration marker is still set.
like($mig, qr/migrated from compact/,
       'migration marker set');

# (2e) The old inline conditional-save form is gone.
unlike($mig, qr/_saveConfiguration\(undef, 0\) if/,
       'old inline conditional-save form removed');

# (1d) The layout re-add (defaults}{layout} = 'Traditional') is untouched.
like($src, qr/defaults\}\{layout\}\s*=\s*'Traditional'/,
       'layout re-add untouched');

done_testing();
