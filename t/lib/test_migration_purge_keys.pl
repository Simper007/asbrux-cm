#!/usr/bin/env perl
#
# Unit tests for PACMain::_purgeLegacyCompactKeys() - the pure helper used
# by the "Migration A" block in _initGUI() to remove the legacy Compact
# layout keys written by _ApplyLayout() (commit 30c7ecc).  Regression guard
# for the qw// bug: the old whitespace-split list also purged the live
# single-word 'layout' key, which re-marked the config dirty on every
# start ("Save changes?" prompt on every exit with auto-save enabled).
#
# Usage:
#   perl t/lib/test_migration_purge_keys.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use Cwd qw(abs_path);

# PACEdit/PACMethod resolve lib/method modules through FindBin's $RealBin,
# which would otherwise point at this test's directory (t/lib) instead of
# the repo root.  Override the FindBin globals before PACMain is compiled.
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
}

# Hard require on purpose: wrapping this in eval + skip_all would silently
# skip the whole file whenever PACMain fails to load, masking real
# regressions instead of reporting them.
require PACMain;

my @legacy = ('lt tabs in main window', 'lt start iconified',
              'lt close to tray', 'lt auto save', 'layout traditional settings');

# 1. Empty defaults: nothing to do.
my $h = {};
is(PACMain::_purgeLegacyCompactKeys($h), 0, 'empty hash -> 0 removed');
is_deeply($h, {}, 'empty hash untouched');

# 2. KEY REGRESSION CASE: a Traditional profile carries the live 'layout'
#    key and none of the legacy keys (the qw// form purged 'layout' here).
$h = { 'layout' => 'Traditional' };
is(PACMain::_purgeLegacyCompactKeys($h), 0,
   "live 'layout' only -> 0 removed (qw// regression guard)");
is($h->{'layout'}, 'Traditional', "live 'layout' survives the purge");

# 3. All five legacy keys present alongside 'layout': exactly the five go.
$h = { 'layout' => 'Traditional' };
$h->{$_} = 1 for @legacy;
is(PACMain::_purgeLegacyCompactKeys($h), 5, 'five legacy keys -> 5 removed');
ok(!exists $h->{$_}, "'$_' purged") for @legacy;
is($h->{'layout'}, 'Traditional', "live 'layout' survives a real migration");

# 4. 'layout' present with an undef value: the purge never touches it (the
#    caller re-adds it in _initGUI); it must still exist afterwards.
$h = { 'layout' => undef, 'lt auto save' => 1 };
is(PACMain::_purgeLegacyCompactKeys($h), 1,
   "undef-valued 'layout' + one legacy key -> 1 removed");
ok(exists $h->{'layout'}, "undef-valued 'layout' still exists after purge");
is($h->{'layout'}, undef, 'undef value preserved');

# 5. Live single-word lookalikes are NOT purged (over-purge guard).  The
#    qw// form matched these tokens; 'layout previous' is removed by its
#    own dedicated line in the migration block, not by this helper.
$h = {
    'layout previous'     => 'Compact',
    'tabs in main window' => 1,
    'start iconified'     => 0,
    'close to tray'       => 0,
    'auto save'           => 1,
    'save on exit'        => '',
};
is(PACMain::_purgeLegacyCompactKeys($h), 0, 'live-key lookalikes -> 0 removed');
is_deeply($h, {
    'layout previous'     => 'Compact',
    'tabs in main window' => 1,
    'start iconified'     => 0,
    'close to tray'       => 0,
    'auto save'           => 1,
    'save on exit'        => '',
}, 'live keys untouched');

# 6. Non-hash input: defensive, no die.
is(PACMain::_purgeLegacyCompactKeys(undef), 0, 'undef -> 0');
is(PACMain::_purgeLegacyCompactKeys('scalar'), 0, 'scalar -> 0');
is(PACMain::_purgeLegacyCompactKeys([]), 0, 'arrayref -> 0');

done_testing();
