#!/usr/bin/perl
#
# Headless tests for the crypt batch-3 MODERATE fix (#5):
#
# 1. PACMain::_saveConfiguration() re-entrancy guard + pending-save
#    re-run.  The cipher progress dialog (_wProgress) pumps the GTK event
#    loop and every _wMessage() is modal, so callbacks can re-enter the
#    save while it is still in flight - the known path is auto-save
#    (_setCFGChanged -> _saveConfiguration).  A nested call is skipped
#    (INFO log, undef return) instead of running a second full cipher+write
#    that clobbered the shared %WINDOWPROGRESS singleton mid-flight; the
#    running save works on a dclone taken at entry, so a change arriving
#    during the window is marked pending and persisted by exactly one
#    bounded re-run after the save completes (changes arriving during that
#    re-run ride the next trigger - the chain can never spin).  The guard
#    flag must be released on every exit (exceptions included), the skip
#    path must never call _setCFGChanged(), and the dirty flag must
#    survive a pending change (manual mode).
#
# 2. PACUtils::_wProgress() exception safety.  The event pump may run a
#    dying callback; on exception the singleton window is destroyed and every
#    %WINDOWPROGRESS slot freed so the next call rebuilds cleanly, and the
#    exception is re-raised unchanged.  On normal exit the singleton is kept
#    and reused (one window across many calls, hidden not destroyed).
#
# PACMain is loaded headless like t/lib/test_save_cipher_failure.pl: FindBin
# is redirected to the repo root and ASBRU_CFG points into a temp dir BEFORE
# the module computes $CFG_DIR / $CFG_FILE_NFREEZE at load time.  The GUI
# touchpoints are stubbed and the atomic_nstore primitive is replaced by a
# call counter, so no fixture data ever reaches disk.  The _wProgress section
# swaps the Gtk3 widget constructors and the event-loop functions for
# counting fakes BEFORE calling the real PACUtils::_wProgress, so no window
# is ever shown on the user's display.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use File::Path qw(make_path);
use Cwd qw(abs_path);
use POSIX qw(setlocale LC_ALL);

my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    require File::Temp;
    $tmp = File::Temp::tempdir('asbru_wprogress_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

# Deterministic diagnostics: the save timing lines must not leak into the
# captured STDERR of the tested paths.
delete local $ENV{ASBRU_CRYPT_PROFILE};

# Hard require on purpose: a silent skip would mask regressions in the very
# code path this test guards (same reasoning as test_save_cipher_failure.pl).
require PACMain;

# Pin translations to "none" exactly like the headless logic tests: the
# PACMain load chain (Gtk3 -init and friends in PACUtils) resets LC_ALL from
# the ambient LANG, and the redirected RealBin points bindtextdomain at the
# repo's res/locale - under a login shell carrying LANG=ru_RU.UTF-8 dgettext
# would answer in Russian and break the assertions that pin the English
# msgids.  setlocale AFTER the require, because the load chain is what
# rewrites the locale (same pattern as t/gui/filetransfer_probe.pl).
setlocale(LC_ALL, 'C');

# _purgeUnusedOrMissingScreenshots() opens $CFG_DIR/screenshots and dies when
# the directory is missing.
make_path("$tmp/screenshots");

# 64 hex chars: looks_cipher() accepts it (even length, >= 16), so the field
# counts as already-encrypted ciphertext and cipher_pending() skips it.
my $ALREADY_CIPHER = 'deadbeef' x 8;

# Minimal configuration (same shape as test_save_cipher_failure.pl): one
# plaintext secret pair below the 20-field progress-dialog threshold, so the
# plain _cipherCFG path runs and no dialog is ever shown.
sub fixture_cfg {
    return {
        defaults => {
            'auto save'     => 1,    # auto-save: _setCFGChanged re-enters via _saveConfiguration(undef, 0)
            'sudo password' => 'sudo-secret',
        },
        environments => {
            u1 => {
                name => 'C1', method => 'ssh', ip => '10.0.0.1',
                pass       => $ALREADY_CIPHER,
                _crypt     => { pass => 1 },
                passphrase => 'phrase-secret',
                screenshots => [], expect => [], variables => [],
            },
        },
        tmp => { changed => 1 },
    };
}

# A PACMain stand-in with just the state _saveConfiguration() touches: no GUI
# widgets, so _saveTreeExpanded() takes its early-migration exit and the
# statistics dump is skipped.
sub fixture_self {
    my ($cfg) = @_;
    return bless { _CFG => $cfg, _GUI => {}, _VERBOSE => 0 }, 'PACMain';
}

#####################################################################
# A nested save (auto-save re-entry) is skipped and marked pending:
# the mid-save change is persisted by one bounded re-run, the skip is
# logged, and the guard flag is released afterwards
#####################################################################
{
    my $cfg = fixture_cfg();
    my $self = fixture_self($cfg);
    my @messages;
    my $nstore = 0;

    local *PACMain::_wMessage = sub { push(@messages, $_[1]); return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    # Never show the progress dialog headless (and never pump the real
    # event loop); the guard must hold even without the dialog.
    local *PACMain::_wProgress = sub { return 1; };
    # Count the disk writes without touching the filesystem.
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };

    # The cipher stub re-enters the save the way auto-save does from a
    # callback: _setCFGChanged(1) -> _saveConfiguration(undef, 0) while the
    # outer save is still running; its _SAVING flag must skip the nested
    # call and mark the save pending instead of starting a second full
    # cipher+write.  It fires once: the change it represents must reach
    # disk through the wrapper's single bounded re-run.
    my $reentered = 0;
    local *PACMain::_cipherCFG = sub {
        unless ($reentered++) {
            $self->_setCFGChanged(1);
        }
        return 1;
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }

    ok($reentered, 'the stubbed cipher re-entered via _setCFGChanged(1)');
    is($nstore, 2,
        'the nested save was skipped and the mid-save change persisted by exactly one re-run');
    is($$self{_SAVING}, 0, 'the guard flag is released after the save');
    is(scalar @messages, 0, 'the skipped nested save notifies nobody');
    is($cfg->{tmp}{changed}, 1,
        'auto-save mode leaves the live changed flag untouched');
    is($$self{_SAVE_PENDING}, 0,
        'the pending flag is consumed by the re-run');
    my @skips = $stderr =~ /configuration save skipped/g;
    is(scalar @skips, 1,
        'only the cipher-callback re-entry was skipped (the save tail no longer re-triggers)');
    my @reruns = $stderr =~ /configuration save re-run/g;
    is(scalar @reruns, 1, 'the re-run is logged');

    # After the outer save completed, the next change trigger must save
    # again - the skip must not wedge later saves (no infinite skip loop).
    my $stderr2 = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr2) or die "cannot capture STDERR: $!";
        $self->_setCFGChanged(1);
    }
    is($nstore, 3, 'a later trigger re-saves after the guard was released');
    my @skips2 = $stderr2 =~ /configuration save skipped/g;
    is(scalar @skips2, 0, 'the later save ran clean (the stub no longer re-enters)');
    is($$self{_SAVING}, 0, 'the guard flag is released again');
}

#####################################################################
# A save that keeps provoking changes cannot spin: at most one re-run
# per trigger, and the leftover change waits for the next one
#####################################################################
{
    my $cfg = fixture_cfg();
    my $self = fixture_self($cfg);
    my $nstore = 0;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub { return 1; };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    # Pathological cipher: every save schedules another change while it
    # runs - the re-run chain must stay bounded at one re-run.
    local *PACMain::_cipherCFG = sub {
        $self->_setCFGChanged(1);
        return 1;
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    is($nstore, 2, 'every trigger runs at most the save + one re-run');
    is($$self{_SAVING}, 0, 'the guard flag is released');
    is($$self{_SAVE_PENDING}, 1,
        'the change that arrived during the re-run stays pending');
    my @reruns = $stderr =~ /configuration save re-run/g;
    is(scalar @reruns, 1, 'exactly one re-run per trigger');

    # The next trigger consumes the stale pending flag and is bounded the
    # same way - no accumulating re-runs.
    $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        $self->_setCFGChanged(1);
    }
    is($nstore, 4, 'the next trigger is bounded too (no accumulating re-runs)');
    is($$self{_SAVE_PENDING}, 1, 'pending again, still bounded');
    is($$self{_SAVING}, 0, 'the guard flag is released again');
}

#####################################################################
# Manual mode: a change landing during the save window keeps the dirty
# flag (the tail must not clear work the running save never saw) and is
# persisted by the single re-run
#####################################################################
{
    my $cfg = fixture_cfg();
    delete $cfg->{defaults}{'auto save'};    # manual mode
    $cfg->{tmp}{changed} = 0;
    my $self = fixture_self($cfg);
    my @changed_at_write;
    my $nstore = 0;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub { return 1; };
    local *PACSafe::atomic_nstore = sub {
        push @changed_at_write, $$self{_CFG}{tmp}{changed};
        $nstore++;
        return (1, undef);
    };
    # The cipher callback edits the live config the way a user edit during
    # the modal cipher dialog would: manual mode writes no re-save, it only
    # raises the dirty flag (and, with the B1 marking, the pending flag).
    local *PACMain::_cipherCFG = sub {
        $self->_setCFGChanged(1);
        return 1;
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }

    is($nstore, 2, 'the mid-save edit is persisted by the single re-run');
    is(scalar @changed_at_write, 2, 'both writes ran');
    is($changed_at_write[0], 1,
        'the dirty flag was already set when the first write ran');
    is($$self{_CFG}{tmp}{changed}, 1,
        'the dirty flag survives: the change that arrived during the re-run is still unsaved');
    is($$self{_SAVE_PENDING}, 1,
        'that change stays pending for the next trigger');
    is($$self{_SAVING}, 0, 'the guard flag is released');
}

#####################################################################
# An exception inside the save body propagates AND releases the guard, so
# a later save is not wedged; the failed save wrote nothing
#####################################################################
{
    my $cfg = fixture_cfg();
    my $self = fixture_self($cfg);
    my $nstore = 0;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub { return 1; };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };

    # An exception anywhere inside the save body (here: the sanity check,
    # which runs before any ciphering or disk write) must propagate out of
    # _saveConfiguration() unchanged...
    my $ok = eval {
        local *PACMain::_cfgSanityCheck = sub { die "boom-sanity\n" };
        PACMain::_saveConfiguration($self, $cfg);
        1;
    };
    ok(!$ok, 'the exception propagates out of _saveConfiguration()');
    like($@, qr/boom-sanity/, 'the original exception is re-raised unchanged');
    is($nstore, 0, 'the failed save wrote nothing');
    is($$self{_SAVING}, 0,
        'the guard flag is released even when the save dies');

    # ...and must not wedge later saves: the sanity check is healthy again
    # (the local above is gone), so the next auto-save runs normally.
    $self->_setCFGChanged(1);
    is($nstore, 1, 'the next save after the failure runs normally');
    is($$self{_SAVING}, 0, 'the guard flag is released again');
}

#####################################################################
# A pass that FAILS after a change arrived (cipher failure) does not
# re-run: re-running would repeat the same error dialog instead of
# persisting anything, so the change stays pending and rides the next
# trigger (review pass, major - functional coverage of the guard)
#####################################################################
{
    my $cfg = fixture_cfg();
    my $self = fixture_self($cfg);
    my $nstore = 0;
    my @messages;    # every _wMessage() the pass shows, in order

    local *PACMain::_wMessage = sub { push @messages, $_[1]; return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub { return 1; };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    # A change arrives mid-save AND this pass fails to cipher it: the
    # wrapper must NOT re-run a failed pass.
    local *PACMain::_cipherCFG = sub {
        $self->_setCFGChanged(1);
        return 0;    # cipher failure
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    is($nstore, 0, 'the cipher failure wrote nothing');
    is(scalar @messages, 1, 'the user was told exactly once (no re-run dialog)');
    like($messages[0], qr/Could not encrypt all secrets/,
        'the single dialog is the encrypt-failure message');
    like($stderr, qr/save re-run skipped/,
        'the failed pass did not re-run the pending change');
    unlike($stderr, qr/save re-run - a change arrived/,
        'no actual re-run was attempted (it would repeat the error dialog)');
    is($$self{_SAVE_FAILED}, 1, 'the failure is recorded');
    is($$self{_SAVE_PENDING}, 1,
        'the change stays pending (it rides the next trigger)');
    is($$self{_SAVING}, 0, 'the guard flag is released');
}

#####################################################################
# The same skip applies when the WRITE itself fails (atomic_nstore
# returns 0): the pass messaged the user, so it is not re-run either
#####################################################################
{
    my $cfg = fixture_cfg();
    my $self = fixture_self($cfg);
    my $nstore = 0;
    my @messages;    # every _wMessage() the pass shows, in order

    local *PACMain::_wMessage = sub { push @messages, $_[1]; return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub { return 1; };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (0, 'disk on fire'); };
    # The cipher succeeds but a change arrives during it, then the write
    # fails: the wrapper must not re-run the failed write.
    local *PACMain::_cipherCFG = sub {
        $self->_setCFGChanged(1);
        return 1;    # cipher succeeds; the write is what fails
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    is($nstore, 1, 'the failing write was attempted exactly once');
    is(scalar @messages, 1, 'the user was told exactly once (no re-run dialog)');
    like($messages[0], qr/Could not save config file/,
        'the single dialog is the write-failure message');
    like($stderr, qr/save re-run skipped/,
        'the write failure did not re-run the pending change');
    unlike($stderr, qr/save re-run - a change arrived/,
        'no actual re-run was attempted');
    is($$self{_SAVE_FAILED}, 1, 'the failure is recorded');
    is($$self{_SAVE_PENDING}, 1,
        'the change stays pending (it rides the next trigger)');
    is($$self{_SAVING}, 0, 'the guard flag is released');
}

#####################################################################
# _wProgress(): the singleton window is reused on normal exit, and on an
# exception (a dying callback during the event pump) it is destroyed, all
# %WINDOWPROGRESS slots are freed and the next call rebuilds cleanly
#####################################################################
{
    my @constructed;    # every fake widget built, in order
    my $events_pending_calls = 0;
    my $die_in_pending = 0;
    my $cancel_via_handler = 0;   # fire the Cancel handler mid-pump
    my $destroy_dies = 0;         # destroy() dies during cleanup (NIT-1)

    # Counting fakes for the widgets _wProgress() builds, installed over
    # the real Gtk3 packages (PACUtils already loaded them via `use Gtk3
    # '-init'`).  Only the widget constructors/methods used by _wProgress()
    # and the two event-loop functions are swapped - nothing here shows a
    # window on the display.  The fakes are blessed into a neutral
    # WPFakeWidget package (no Gtk3 DESTROY/AUTOLOAD hooks), so their
    # global destruction cannot trip Glib's lazy loader.  The package
    # names are built as strings, hence the localized 'refs' relaxation;
    # 'redefine'/'once' silence the expected overwrite warnings.
    no strict 'refs';
    no warnings qw(redefine once);

    for my $m (qw(set_position set_icon_name set_size_request
                  set_resizable set_transient_for set_modal add
                  pack_start signal_connect set_title set_markup
                  set_text set_fraction set_show_text show_all hide destroy
                  set_image set_always_show_image get_visible)) {
        *{"WPFakeWidget::$m"} = sub {
            my ($self, @args) = @_;
            die "fake destroy died\n" if $m eq 'destroy' && $destroy_dies;
            $self->{_calls}{$m}++;
            $self->{_last}{$m} = [@args];
            $self->{_destroyed}++ if $m eq 'destroy';
            # visibility state, so _wProgress()'s show_all() guard behaves
            # like the real GTK3 widget (hidden window -> shown again)
            $self->{_visible} = 1 if $m eq 'show_all';
            $self->{_visible} = 0 if $m eq 'hide';
            return $self->{_visible} ? 1 : 0 if $m eq 'get_visible';
            # remember the handler so the pump fake can fire 'clicked'
            $self->{_handlers}{$args[0]} = $args[1] if $m eq 'signal_connect';
            return 1;
        };
    }

    for my $pkg (qw(Gtk3::Window Gtk3::VBox Gtk3::Label
                    Gtk3::ProgressBar Gtk3::HSeparator Gtk3::Button)) {
        *{"${pkg}::new"} = sub {
            my ($class) = @_;
            my $w = bless { _pkg => $class, _calls => {}, _destroyed => 0 },
                'WPFakeWidget';
            push @constructed, $w;
            return $w;
        };
    }
    *Gtk3::events_pending = sub {
        $events_pending_calls++;
        die "fake event-loop callback died\n" if $die_in_pending;
        if ($cancel_via_handler) {
            # the user hits Cancel while the dialog is up: the real handler
            # sets $WINDOWPROGRESS{_RET} = 0 and hides the window
            $cancel_via_handler = 0;
            my ($btn) = grep { $_->{_pkg} eq 'Gtk3::Button' } reverse @constructed;
            $btn->{_handlers}{clicked}->();
        }
        return 0;
    };
    *Gtk3::main_iteration = sub { return 1; };

    my $windows = sub {
        return grep { $_->{_pkg} eq 'Gtk3::Window' } @constructed;
    };

    # First call builds the singleton; a second call with progress reuses it.
    my $ret = PACUtils::_wProgress(undef, 'T1', 'm1', '1/2');
    is($ret, 1, '_wProgress returns the cancel flag (1 = not cancelled)');
    is(scalar $windows->(), 1, 'the first call builds one window');

    # The bar runs in text mode (set_show_text) and carries the message
    # plus the done/total counts; the label defaults to the generic
    # "Please, wait..." headline.  Captured from the FIRST call - the
    # singleton keeps only the latest values of each widget.
    my ($pb) = grep { $_->{_pkg} eq 'Gtk3::ProgressBar' } @constructed;
    my ($lbl) = grep { $_->{_pkg} eq 'Gtk3::Label' } @constructed;
    is($pb->{_calls}{set_show_text}, 1,
        'the progress bar is switched to text mode once at creation');
    is_deeply($pb->{_last}{set_text}, ['m1  1/2'],
        'the bar text is the message plus the done/total counts');
    is_deeply($pb->{_last}{set_fraction}, [0.5],
        'the bar fraction is partial/total');
    is_deeply($lbl->{_last}{set_markup},
        [PACUtils::_t('<b>Please, wait...</b>')],
        'the default label is the generic "Please, wait..." headline');

    PACUtils::_wProgress(undef, 'T2', 'm2', '2/2');
    is(scalar $windows->(), 1, 'the second call reuses the singleton window');
    my ($gui) = $windows->();
    is($gui->{_calls}{set_title}, 2,
        'each call with a new title updates the title');
    is($gui->{_calls}{show_all}, 1,
        'the window is shown once; later refreshes skip show_all');

    # Per-field refresh (chunk => 1) must not re-show the visible window
    # nor re-set an identical title - only the bar text/fraction move.
    my $show_before  = $gui->{_calls}{show_all};
    my $title_before = $gui->{_calls}{set_title};
    PACUtils::_wProgress(undef, 'T2', 'm2b', '2/2');
    is($gui->{_calls}{show_all}, $show_before,
        'a refresh of the visible window skips show_all');
    is($gui->{_calls}{set_title}, $title_before,
        'a refresh with the unchanged title skips set_title');
    is_deeply($pb->{_last}{set_text}, ['m2b  2/2'],
        'the refresh still updates the bar text');

    # An explicit label overrides the default headline (save path), and a
    # malformed 'k/0' progress string must not raise a division error.
    my $frac_before = $pb->{_calls}{set_fraction};
    my $ret_lbl = PACUtils::_wProgress(undef, 'TL', 'ml', '3/4',
                                       '<b>Custom label</b>');
    is($ret_lbl, 1, 'the explicit-label call returns the cancel flag');
    is_deeply($lbl->{_last}{set_markup}, ['<b>Custom label</b>'],
        'the explicit label replaces the default headline');
    is_deeply($pb->{_last}{set_text}, ['ml  3/4'],
        'the bar text keeps the message + counts with an explicit label');
    is_deeply($pb->{_last}{set_fraction}, [0.75],
        'the fraction is computed for the explicit-label call');
    is($pb->{_calls}{set_fraction} - $frac_before, 1,
        'the explicit-label call set the fraction exactly once');

    $ret_lbl = PACUtils::_wProgress(undef, 'TZ', 'mz', '1/0');
    is($ret_lbl, 1, 'a malformed k/0 progress string does not die');
    is($pb->{_calls}{set_fraction}, $frac_before + 1,
        'the malformed progress string skips set_fraction');

    # The closing call (no progress) hides the window; normal exit keeps the
    # singleton (no destroy) for the next operation.
    my $ret2 = PACUtils::_wProgress(undef, 'T3', 'm3');
    is($ret2, 1, 'the closing call returns the cancel flag');
    ok(($gui->{_calls}{hide} // 0) >= 1, 'the closing call hides the window');
    is($gui->{_destroyed}, 0, 'normal exit keeps the singleton (no destroy)');
    ok(!$gui->{_visible}, 'the window is hidden after the closing call');

    # A later run shows the hidden window again: the show_all() guard keys
    # off real visibility, so hide() re-arms it.
    my $show_before3 = $gui->{_calls}{show_all};
    PACUtils::_wProgress(undef, 'T3b', 'm3b', '1/1');
    is($gui->{_calls}{show_all}, $show_before3 + 1,
        'showing the hidden window calls show_all again');
    ok($gui->{_visible}, 'the window is visible again after the re-show');

    # Exception during the event pump: cleanup (destroy the window + free
    # every %WINDOWPROGRESS slot) and re-die unchanged.
    $die_in_pending = 1;
    my $ep_before = $events_pending_calls;
    my $died = eval { PACUtils::_wProgress(undef, 'T4', 'm4', '1/2'); 1 };
    ok(!$died, 'the exception from the event pump propagates');
    like($@, qr/fake event-loop callback died/,
        'the exception is re-raised unchanged');
    is($events_pending_calls - $ep_before, 1,
        'the event pump was attempted exactly once');
    is($gui->{_destroyed}, 1, 'the broken window is destroyed');

    # The next call rebuilds the window from scratch (all %WINDOWPROGRESS
    # slots were freed by the cleanup).
    $die_in_pending = 0;
    PACUtils::_wProgress(undef, 'T5', 'm5', '1/2');
    my @w2 = $windows->();
    is(scalar @w2, 2, 'the next call rebuilds the window from scratch');
    is($w2[1]{_destroyed}, 0, 'the rebuilt window is alive');
    ok(($w2[1]{_calls}{show_all} // 0) >= 1,
        'the rebuilt window is shown');
    is($gui->{_destroyed}, 1,
        'the old window stays destroyed (not reused)');

    # Cancelled run (review follow-up): the Cancel handler fires during the
    # event pump and the closing return is 0 - a SUCCESS with a falsy value.
    # The "; 1" sentinel must not mistake it for a failure: no cleanup runs,
    # the singleton survives and 0 reaches the caller.
    $cancel_via_handler = 1;
    my $ret_c = PACUtils::_wProgress(undef, 'T6', 'm6', '1/2');
    is($ret_c, 0, 'a cancelled run returns 0 (the cancel flag)');
    is($w2[1]{_destroyed}, 0,
        'the cancelled run does not destroy the singleton');
    PACUtils::_wProgress(undef, 'T7', 'm7');
    my @w3 = $windows->();
    is(scalar @w3, 2,
        'the next call still reuses the singleton (no spurious rebuild)');

    # A dying destroy() during cleanup must not mask the original death
    # (review follow-up, NIT-1): cleanup swallows the destroy() error with a
    # WARN line on STDERR; the original exception propagates unchanged.
    $die_in_pending = 1;
    $destroy_dies = 1;
    my $stderr3 = '';
    my $died3;
    {
        local *STDERR;
        open(STDERR, '>', \$stderr3) or die "cannot capture STDERR: $!";
        $died3 = eval { PACUtils::_wProgress(undef, 'T8', 'm8', '1/2'); 1 };
    }
    ok(!$died3, 'the original exception propagates even when destroy() dies');
    like($@, qr/fake event-loop callback died/,
        'the original exception is not masked by the destroy() error');
    unlike($@, qr/fake destroy died/,
        'the destroy() error does not replace the original exception');
    like($stderr3, qr/progress window cleanup failed/,
        'cleanup reports the destroy() failure on STDERR');
    $destroy_dies = 0;
    $die_in_pending = 0;

    # The slots were freed before destroy() ran, so the next call rebuilds.
    PACUtils::_wProgress(undef, 'T9', 'm9', '1/2');
    my @w4 = $windows->();
    is(scalar @w4, 3, 'the next call rebuilds after a dying destroy()');
    is($w4[2]{_destroyed}, 0, 'the rebuilt window is alive');
}

done_testing();
