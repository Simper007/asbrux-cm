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

# (2a) The migration persists through _saveConfiguration(undef, 0) and the
#      live dirty flag is cleared AFTER the save - but BOTH only inside the
#      auto-save branch: a regression that moved the save out of the branch
#      would make manual mode silently auto-save, and one that moved the
#      flag clear out would drop the exit prompt for manual mode.  Slice
#      the two branches apart and pin what belongs to each.
my $as_start = index($mig, "if (\$d->{'auto save'}) {");
ok($as_start >= 0, 'auto-save branch located')
    or BAIL_OUT('auto-save branch missing');
my $else_pos = index($mig, '} else {', $as_start);
ok($else_pos > $as_start, 'manual (else) branch located')
    or BAIL_OUT('else branch missing');
my $auto_body   = substr($mig, $as_start, $else_pos - $as_start);
my $manual_body = substr($mig, $else_pos);

like($auto_body, qr/_saveConfiguration\(undef, 0\)/,
     'auto-save branch persists the migration');
my $save_rel  = index($auto_body, '_saveConfiguration(undef, 0)');
my $clear_rel = index($auto_body, '{tmp}{changed} = 0');
ok($save_rel >= 0 && $clear_rel > $save_rel,
   'dirty flag cleared after the migration save (auto-save branch)');
unlike($auto_body, qr/tmp\}\{changed\}\s*=\s*1/,
       'auto-save branch does not set the dirty flag');

# (2c) The manual (auto-save off) branch keeps the dirty flag and never
#      auto-saves.
like($manual_body, qr/tmp\}\{changed\}\s*=\s*1/,
     'manual branch keeps the dirty flag set');
unlike($manual_body, qr/_saveConfiguration/,
       'manual branch never auto-saves');

# (2f) The tabs heuristic must read the legacy 'lt tabs in main window'
#      key BEFORE the purge removes it, otherwise re-enabling tabs would
#      never fire for Compact-era configs.
my $heur_pos  = index($mig, "exists \$d->{'lt tabs in main window'}");
my $purge_pos = index($mig, '_purgeLegacyCompactKeys($d)');
ok($heur_pos >= 0 && $purge_pos > $heur_pos,
   'tabs heuristic runs before the legacy-key purge');

# (2d) The migration marker is still set.
like($mig, qr/migrated from compact/,
       'migration marker set');

# (2e) The old inline conditional-save form is gone.
unlike($mig, qr/_saveConfiguration\(undef, 0\) if/,
       'old inline conditional-save form removed');

# (1d) The layout re-add (defaults}{layout} = 'Traditional') is untouched.
like($src, qr/defaults\}\{layout\}\s*=\s*'Traditional'/,
       'layout re-add untouched');

##############################################################################
# Part 2: Save-button startup state sync (_syncSaveButtonState)
##############################################################################

# (3a) The shared helper exists.
like($src, qr/sub _syncSaveButtonState/,
       '_syncSaveButtonState helper defined');

# Extract the helper body (up to its closing brace at column 0).
my ($sync_body) = $src =~ /sub _syncSaveButtonState\s*\{(.*?)\n\}/s;
ok(defined $sync_body, '_syncSaveButtonState body extracted')
    or BAIL_OUT('helper body not found');

# (3b) The helper is side-effect-free: no save, no tmp.changed write.
unlike($sync_body, qr/_saveConfiguration/,
       'helper never saves');
unlike($sync_body, qr/tmp\}\{changed\}\s*=/,
       'helper never writes the dirty flag');

# (3c) The helper covers all three states.
like($sync_body, qr/set_label\(_t\('READ ONLY INSTANCE'\)\)/,
       'helper sets READ ONLY label');
like($sync_body, qr/set_label\(_t\('Auto saving ACTIVE'\)\)/,
       'helper sets auto-save label');
like($sync_body, qr/set_label\(_t\('_Save'\)\)/,
       'helper sets manual _Save label');
like($sync_body, qr/tmp\}\{changed\}\s*\?\s*1\s*:\s*0/,
       'helper derives manual sensitivity from the dirty flag');

# (3c2) The READ ONLY and auto-save branches must DISABLE the button: a
#       clickable Save there would allow writes the instance forbids (and
#       in READ ONLY mode even attempts a write).  Slice the two branches
#       apart and pin set_sensitive(0) in each.
my $ro_start = index($sync_body, 'if ($$self{_READONLY}) {');
ok($ro_start >= 0, 'READ ONLY branch located')
    or BAIL_OUT('READ ONLY branch missing');
my $as_sync_start = index($sync_body,
    "} elsif (\$\$self{_CFG}{defaults}{'auto save'}) {", $ro_start);
ok($as_sync_start > $ro_start, 'auto-save branch located')
    or BAIL_OUT('auto-save branch missing');
my $ro_body = substr($sync_body, $ro_start, $as_sync_start - $ro_start);
my $as_body = substr($sync_body, $as_sync_start);
$as_body = substr($as_body, 0, index($as_body, '} else {'))
    if index($as_body, '} else {') >= 0;
like($ro_body, qr/set_sensitive\(0\)/,
       'READ ONLY branch disables the button');
like($as_body, qr/set_sensitive\(0\)/,
       'auto-save branch disables the button');

# (3d) The creation site in _initGUI syncs the button at startup.
my $btn_start = index($src, '# Create "Save" button');
my $btn_end   = index($src, '# Create "Lock/Unlock" button', $btn_start);
ok($btn_start >= 0 && $btn_end > $btn_start, 'Save button creation located')
    or BAIL_OUT('button creation anchors missing');
my $btn = substr($src, $btn_start, $btn_end - $btn_start);
like($btn, qr/_syncSaveButtonState\(\)/,
       'Save button synced at creation (startup state)');

# (3e) _setCFGChanged delegates to the helper but keeps its save + flag
#      semantics: the save stays (auto-save branch), the flag write stays
#      (manual branch).
my ($set_body) = $src =~ /sub _setCFGChanged\s*\{(.*?)\n\}/s;
ok(defined $set_body, '_setCFGChanged body extracted')
    or BAIL_OUT('_setCFGChanged body not found');
like($set_body, qr/_syncSaveButtonState/,
       '_setCFGChanged delegates the visible state to the helper');
like($set_body, qr/_saveConfiguration\(undef, 0\)/,
       '_setCFGChanged keeps the auto-save save');
like($set_body, qr/tmp\}\{changed\}\s*=\s*\$stat/,
       '_setCFGChanged keeps the manual flag write');

done_testing();
