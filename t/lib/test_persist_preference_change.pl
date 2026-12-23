#!/usr/bin/perl
#
# Headless regression tests for the double "Saving configuration" dialog
# shown when a quick preference (icon theme, emoji UI, ...) is changed in
# Preferences.  The five PACConfig preference handlers used to run
#
#   _setCFGChanged(1); _saveConfiguration($CFG, 0);
#
# in one breath: in auto-save mode _setCFGChanged() already saves, so the
# pair performed TWO full save passes per preference change.  On builds
# without the save sync-back (no ciphertext mirrored back into the live
# config) both passes saw the same >20 pending secrets and showed the
# "Saving configuration" window twice in a row.  The handlers now call
# PACMain::_persistPreferenceChange(), which:
#
#   - saves exactly once in both modes (auto-save via _setCFGChanged,
#     manual via one explicit _saveConfiguration);
#   - never writes on a READ ONLY instance;
#   - clears tmp.changed after a successful manual-mode save ($normal=1).
#
# PACMain is loaded headless like t/lib/test_save_progress_dialog.pl:
# FindBin is redirected to the repo root and ASBRU_CFG points into a temp
# dir BEFORE the module computes $CFG_DIR / $CFG_FILE_NFREEZE at load time.
# Every GUI touchpoint is stubbed and atomic_nstore is a call counter, so
# no fixture data ever reaches disk.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use File::Path qw(make_path);
use Cwd qw(abs_path);

my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    require File::Temp;
    $tmp = File::Temp::tempdir('asbru_prefchg_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

# Deterministic diagnostics: the save timing lines must not leak into the
# captured STDERR of the tested paths.
delete local $ENV{ASBRU_CRYPT_PROFILE};

# Hard require on purpose: a silent skip would mask regressions in the very
# code path this test guards (same reasoning as test_wprogress_reentrancy.pl).
require PACMain;
require PACCryptStore;

# _purgeUnusedOrMissingScreenshots() opens $CFG_DIR/screenshots and dies when
# the directory is missing.
make_path("$tmp/screenshots");

# A configuration with $n plaintext secret fields (one 'pass' per env), as
# in test_save_progress_dialog.pl: pending_count() counts each unmarked
# non-empty secret, so the dialog threshold (>20) is crossed deterministically.
sub fixture_cfg {
    my ($n, %opt) = @_;
    my %envs;
    for my $i (1 .. $n) {
        $envs{"u$i"} = {
            name => "C$i", method => 'ssh', ip => '10.0.0.1',
            pass => "secret-$i",
            screenshots => [], expect => [], variables => [],
        };
    }
    return {
        defaults => {
            'auto save' => exists $opt{auto} ? $opt{auto} : 1,
            # Marked ciphertext: _cfgSanityCheck() would otherwise inject a
            # plaintext '<<ASK_PASS>>' sudo password that pending_count()
            # counts, shifting the dialog threshold by one field.
            'sudo password' => 'deadbeef' x 8,
            _crypt => { 'sudo password' => 1 },
        },
        environments => \%envs,
        tmp => { changed => exists $opt{changed} ? $opt{changed} : 1 },
    };
}

# A PACMain stand-in with just the state the save path touches: no GUI
# widgets, so _saveTreeExpanded() takes its early-migration exit and the
# statistics dump is skipped.
sub fixture_self {
    my ($cfg, %opt) = @_;
    my $self = bless { _CFG => $cfg, _GUI => {}, _VERBOSE => 0 }, 'PACMain';
    $$self{_READONLY} = 1 if $opt{readonly};
    return $self;
}

# Install the standard stub set for one preference-change run and call
# _persistPreferenceChange() inside it.  Counters returned:
#   nstore            atomic_nstore calls (full save passes)
#   opens / closes    _wProgress open / close cycles (dialog shown)
#   changed_at_write  tmp.changed as seen by the first atomic_nstore call
#   died / ret        eval result of the helper call
# $cipher_stub replaces PACMain::_cipherCFG and receives the save copy;
# write_ok => 0 makes atomic_nstore fail with (0, 'boom').
sub run_persist {
    my ($self, $cipher_stub, %opt) = @_;
    my %c = (nstore => 0, opens => 0, closes => 0);
    my $visible = 0;

    # local *Pkg::sub = ... glob assignments trip the 'once' warning when a
    # symbol is stubbed only here (the other stub sites repeat the name).
    no warnings 'once';
    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    # Mirror the real _wProgress lifecycle: the opening call carries a
    # defined progress value, the closing call carries none.
    local *PACMain::_wProgress = sub {
        my ($win, $title, $msg, $progress, $label) = @_;
        if (defined $progress) { $c{opens}++ unless $visible; $visible = 1; }
        else                   { $visible = 0; $c{closes}++; }
        return 1;
    };
    local *PACSafe::atomic_nstore = sub {
        $c{nstore}++;
        $c{changed_at_write} = $$self{_CFG}{tmp}{changed}
            unless exists $c{changed_at_write};
        # Default is a successful write; write_ok => 0 fails it with an
        # error tuple, like a real disk/crypto failure would.
        return ($opt{write_ok} // 1) ? (1, undef) : (0, 'boom');
    };
    local *PACMain::_cipherCFG = $cipher_stub;

    my $ret = eval { $self->_persistPreferenceChange() };
    $c{died} = $@;
    $c{ret}  = $ret;
    return \%c;
}

#####################################################################
# 1. Auto-save, >20 pending secrets, cipher frozen (values stay
#    plaintext - the state a build without the save sync-back ends up
#    in): ONE write and ONE dialog cycle per preference change.  This is
#    the case the old double-call failed even on current master (two
#    full save passes) and the one that showed two dialogs in a row on
#    pre-sync-back builds.
#####################################################################
{
    my $cfg = fixture_cfg(25);
    my $self = fixture_self($cfg);
    my $c = run_persist($self, sub { return 1; });

    is($c->{died}, '', 'auto-save: the helper runs without dying');
    is($c->{ret}, 1, 'auto-save: the helper returns 1');
    is($c->{nstore}, 1, 'auto-save: exactly one atomic_nstore pass');
    is($c->{opens}, 1, 'auto-save: exactly one dialog-open cycle');
    is($c->{closes}, 1, 'auto-save: exactly one dialog-close cycle');
    is($$self{_SAVING}, 0, 'auto-save: the save re-entrancy guard is released');
}

#####################################################################
# 2. Manual mode: _setCFGChanged() only flags the change, so the helper
#    performs the single explicit save itself; on success ($normal=1)
#    the dirty flag is cleared afterwards - no bogus "configuration has
#    changed" prompt on exit after an already-saved theme change.  On a
#    failed save the tail never runs, so the flag would stay set (the
#    write-failure branch of _saveConfigurationLocked).
#####################################################################
{
    my $cfg = fixture_cfg(25, auto => 0, changed => 0);
    my $self = fixture_self($cfg);
    my $c = run_persist($self, sub { return 1; });

    is($c->{died}, '', 'manual mode: the helper runs without dying');
    is($c->{nstore}, 1, 'manual mode: exactly one atomic_nstore pass');
    is($c->{opens}, 1, 'manual mode: exactly one dialog-open cycle');
    is($c->{changed_at_write}, 1, 'manual mode: the dirty flag is set before the write');
    is($$self{_CFG}{tmp}{changed}, 0, 'manual mode: a successful save clears the dirty flag');
    is($$self{_SAVING}, 0, 'manual mode: the save re-entrancy guard is released');
}

#####################################################################
# 2b. Manual mode, failed write: the write is attempted exactly once,
#     the dirty flag stays set (the tail that clears it never runs on
#     the failure branches), the failed-pass flag is raised and the
#     re-entrancy guard is released.
#####################################################################
{
    my $cfg = fixture_cfg(25, auto => 0, changed => 0);
    my $self = fixture_self($cfg);
    my $c = run_persist($self, sub { return 1; }, write_ok => 0);

    is($c->{died}, '', 'manual failure: the helper does not die');
    is($c->{ret}, 1, 'manual failure: the helper still returns 1');
    is($c->{nstore}, 1, 'manual failure: the write is attempted exactly once');
    is($c->{changed_at_write}, 1, 'manual failure: the dirty flag is set at write time');
    is($$self{_CFG}{tmp}{changed}, 1, 'manual failure: the dirty flag stays set');
    is($$self{_SAVE_FAILED}, 1, 'manual failure: the failed-pass flag is set');
    is($$self{_SAVING}, 0, 'manual failure: the save re-entrancy guard is released');
}

#####################################################################
# 3. READ ONLY instance: the old explicit call wrote the config even
#    under --read-only (the one place that did); the helper never
#    writes and never touches tmp.changed.
#####################################################################
{
    my $cfg = fixture_cfg(25, changed => 0);
    my $self = fixture_self($cfg, readonly => 1);
    my $c = run_persist($self, sub { return 1; });

    is($c->{died}, '', 'read-only: the helper runs without dying');
    is($c->{nstore}, 0, 'read-only: nothing is written');
    is($c->{opens}, 0, 'read-only: no dialog');
    is($$self{_CFG}{tmp}{changed}, 0, 'read-only: tmp.changed untouched');
}

#####################################################################
# 4. Steady state: the cipher stub encrypts every env password in the
#    save copy (96 hex chars pass looks_cipher()), so the real sync-back
#    mirrors the ciphertext into the live config; after the first
#    preference change no secret is pending any more and the SECOND
#    change saves silently - no dialog, ever.
#####################################################################
{
    my $cfg = fixture_cfg(25);
    my $self = fixture_self($cfg);
    my $c = run_persist($self, sub {
        my ($copy) = @_;
        my $envs = $copy->{'environments'};
        foreach my $uuid (keys %$envs) {
            next unless ref $envs->{$uuid} eq 'HASH';
            $envs->{$uuid}{'pass'} = 'a1b2c3d4' x 12;
        }
        return 1;
    });
    is($c->{died}, '', 'steady state: the helper runs without dying');
    is($c->{nstore}, 1, 'steady state: first change writes once');
    is($c->{opens}, 1, 'steady state: first change shows one dialog');
    is(PACCryptStore::pending_count($cfg), 0,
        'steady state: no plaintext secret is pending after the save');
    ok(PACCryptStore::looks_cipher($cfg->{'environments'}{u1}{pass}),
        'steady state: the live password was synced back as ciphertext');
    is($cfg->{'environments'}{u1}{_crypt}{pass}, 1,
        'steady state: the synced-back field carries its encryption marker');

    # Second preference change: everything is already ciphertext, so the
    # save must not show the dialog again.
    my $c2 = run_persist($self, sub { return 1; });
    is($c2->{died}, '', 'steady state: the second change runs without dying');
    is($c2->{nstore}, 1, 'steady state: the second change writes once more');
    is($c2->{opens}, 0, 'steady state: the second change shows no dialog');
}

#####################################################################
# 5. Source guard: the double-save one-liner is gone from PACConfig, no
#    handler talks to the main save directly any more, and the five
#    quick-preference handlers each call the helper inside their eval
#    block - the nearest widget-signal anchor before each call is that
#    handler's own connect().
#####################################################################
{
    my $src = do {
        open my $fh, '<', "$FindBin::RealBin/lib/PACConfig.pm"
            or die "cannot read PACConfig.pm: $!";
        local $/; <$fh>;
    };

    # The old double-save one-liner contained a direct save call, so this
    # single guard covers both the pattern and any re-introduction of it.
    unlike($src,
        qr/\$PACMain::FUNCS\{_MAIN\}->_saveConfiguration/,
        'no PACConfig handler saves through PACMain directly (the old double-save one-liner is gone)');

    my $call = qr/eval \{ \$PACMain::FUNCS\{_MAIN\}->_persistPreferenceChange\(\); \};/;
    my @pos;
    while ($src =~ /$call/g) { push @pos, $-[0]; }
    is(scalar @pos, 5, 'five eval-wrapped helper calls remain');

    # Each call must sit in its own handler: the nearest signal_connect()
    # before the call has to belong to that handler - matched either by
    # its receiver widget ($recv->signal_connect) or by a widget id named
    # right before the connect (dynamic widgets connect through a local).
    my @handlers = (
        { id => 'cbCfgUIEmojis',        name => 'the emoji UI toggle handler' },
        { recv => '$combo_theme',       name => 'the theme combo handler' },
        { id => 'cbForceInternalIcons', name => 'the force-internal-icons handler' },
        { recv => '$combo_sys',         name => 'the system icon theme combo handler' },
        { recv => '$btn_prev',          name => 'the Preview button handler' },
    );
    for my $i (0 .. $#pos) {
        my $cpos = rindex($src, 'signal_connect', $pos[$i]);
        ok($cpos >= 0, 'helper call ' . ($i + 1) . ' follows a signal_connect');
        next if $cpos < 0;
        my $ok;
        if (exists $handlers[$i]{recv}) {
            my $recv = $handlers[$i]{recv};
            $ok = $cpos >= 2 + length($recv)
                && substr($src, $cpos - 2 - length($recv), length($recv)) eq $recv
                && substr($src, $cpos - 2, 2) eq '->';
        } else {
            my $id = $handlers[$i]{id};
            my $from = $cpos > 300 ? $cpos - 300 : 0;
            my $at = index($src, $id, $from);
            $ok = $at >= 0 && $at < $cpos;
        }
        ok($ok, 'helper call ' . ($i + 1) . ' sits in ' . $handlers[$i]{name});
    }
}

#####################################################################
# 6. Source guard: the helper exists, flags the change first, and saves
#    explicitly with $normal=1 only outside READ ONLY / auto-save -
#    never unconditionally, never twice.
#####################################################################
{
    my $src = do {
        open my $fh, '<', "$FindBin::RealBin/lib/PACMain.pm"
            or die "cannot read PACMain.pm: $!";
        local $/; <$fh>;
    };
    my ($body) = $src =~ /sub _persistPreferenceChange\s*\{(.*?)\n\}/s;
    ok(defined $body, 'the helper sub is extracted')
        or BAIL_OUT("cannot extract _persistPreferenceChange");

    like($body, qr/\$self->_setCFGChanged\(1\);/,
        'the helper flags the change first');
    like($body, qr/\$self->_saveConfiguration\(undef, 1\)\s+(?:unless|if)\b/,
        'the explicit save is a guarded call, not an unconditional one');
    like($body, qr/_READONLY/, 'the guard accounts for READ ONLY');
    like($body, qr/auto save/, 'the guard accounts for auto-save');
    my @sc = $body =~ /_saveConfiguration\(/g;
    is(scalar @sc, 1, 'the helper never saves a second time');
}

done_testing();