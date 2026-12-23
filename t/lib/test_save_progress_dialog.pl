#!/usr/bin/perl
#
# Headless tests for the save progress dialog (the "Saving configuration"
# window shown while large profiles are encrypted):
#
# 1. _saveConfigurationLocked() shows the shared _wProgress() dialog only
#    above the 20-pending-fields threshold (strict '>': exactly 20 shows
#    nothing, 21 shows the dialog), with a plain translated title
#    (_wProgress() prefixes the app name and version itself - the old
#    sprintf double-prefixed it) and an explicit "<b>Saving
#    configuration...</b>" headline, and drives _cipherCFG with chunk => 1
#    so the bar moves per field.
# 2. The dialog is best effort: a dismissed dialog (user hits Cancel, also
#    mid-ciphering) stops the GUI updates but the ciphering still runs to
#    completion and the save still commits; a dialog that dies inside its
#    eval - at the opening call or mid-ciphering - falls back to the plain
#    _cipherCFG path.
# 3. Below the threshold no dialog is shown at all.
#
# PACMain is loaded headless like t/lib/test_wprogress_reentrancy.pl:
# FindBin is redirected to the repo root and ASBRU_CFG points into a temp
# dir BEFORE the module computes $CFG_DIR / $CFG_FILE_NFREEZE at load time.
# Every GUI touchpoint is stubbed and the atomic_nstore primitive is
# replaced by a call counter, so no fixture data ever reaches disk.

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
    $tmp = File::Temp::tempdir('asbru_savedlg_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

# Deterministic diagnostics: the save timing lines must not leak into the
# captured STDERR of the tested paths.
delete local $ENV{ASBRU_CRYPT_PROFILE};

# Hard require on purpose: a silent skip would mask regressions in the very
# code path this test guards (same reasoning as test_wprogress_reentrancy.pl).
require PACMain;

# _purgeUnusedOrMissingScreenshots() opens $CFG_DIR/screenshots and dies when
# the directory is missing.
make_path("$tmp/screenshots");

# A configuration with $n plaintext secret fields (one 'pass' per env):
# pending_count() counts each unmarked non-empty secret, so the dialog
# threshold can be crossed deterministically.
sub fixture_cfg {
    my ($n) = @_;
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
            'auto save' => 1,
            # Marked ciphertext: _cfgSanityCheck() would otherwise inject a
            # plaintext '<<ASK_PASS>>' sudo password that pending_count()
            # counts, shifting the threshold by one field.
            'sudo password' => 'deadbeef' x 8,
            _crypt => { 'sudo password' => 1 },
        },
        environments => \%envs,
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

# The translated strings the dialog must carry (computed through the same
# _t() the production code uses, so the assertions hold under any locale).
my $T_TITLE = PACUtils::_t('Saving configuration');
my $T_MSG   = PACUtils::_t('Encrypting connection secrets...');
my $T_LABEL = PACUtils::_t('<b>Saving configuration...</b>');

#####################################################################
# Above the threshold: the dialog is opened with the explicit headline,
# updated per chunk and closed; the ciphering is driven with chunk => 1
#####################################################################
{
    my $cfg = fixture_cfg(25);
    my $self = fixture_self($cfg);
    my @dlg;            # every _wProgress() call: [title, msg, progress, label]
    my $nstore = 0;
    my $cipher_opts;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub {
        my ($win, $title, $msg, $progress, $label) = @_;
        push @dlg, [$title, $msg, $progress, $label];
        return 1;
    };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    # Drive the progress callback the way cipher_pending() does: one tick
    # per chunk, plus the final (total, total) call only when the last
    # chunk tick did not already report the total (the dedup rule of
    # _cipher_pending_body()).
    local *PACMain::_cipherCFG = sub {
        my ($c, %opt) = @_;
        $cipher_opts = \%opt;
        my $total = 25;
        my $chunk = $opt{chunk} // 25;
        my $done  = 0;
        for my $d (1 .. $total) {
            $done = $d;
            $opt{progress}->($d, $total) if $d % $chunk == 0;
        }
        $opt{progress}->($total, $total)
            if !($done == $total && $total % $chunk == 0);
        return 1;
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }

    # open + one tick per field (chunk => 1) + closing call
    is(scalar @dlg, 27, 'the dialog is opened, ticked per field and closed');
    is($dlg[0][0], $T_TITLE,
        'the title is the plain translated msgid (no app-name prefix)');
    is($dlg[0][1], $T_MSG,
        'the bar message is the translated encrypting-secrets string');
    is($dlg[0][2], '0/25', 'the opening call carries the initial count');
    is($dlg[0][3], $T_LABEL,
        'the opening call passes the explicit headline label');
    is($dlg[1][2], '1/25',
        'the first chunk tick is per-field (chunk => 1 really streams)');
    is($dlg[1][3], $T_LABEL,
        'every chunk update keeps the explicit headline label');
    is($dlg[25][2], '25/25', 'the last field tick reports 100%');
    is($dlg[-1][2], undef, 'the closing call carries no progress (hide)');
    is($dlg[-1][3], undef, 'the closing call carries no label');
    is($cipher_opts->{chunk}, 1,
        'the ciphering is driven with chunk => 1 (per-field updates)');
    is($nstore, 1, 'the save commits exactly once');
}

#####################################################################
# Below the threshold: no dialog at all (plain cipher path)
#####################################################################
{
    my $cfg = fixture_cfg(3);
    my $self = fixture_self($cfg);
    my $nstore = 0;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub {
        die "the progress dialog must not be shown below the threshold\n";
    };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    local *PACMain::_cipherCFG = sub { return 1; };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    is($nstore, 1, 'the small save commits without any dialog');
}

#####################################################################
# Threshold boundary: the dialog opens only ABOVE 20 pending fields -
# exactly 20 shows nothing, 21 shows the dialog (guards the strict '>')
#####################################################################
for my $case ([20, 0], [21, 1]) {
    my ($n, $expect_dialog) = @$case;
    my $cfg = fixture_cfg($n);
    my $self = fixture_self($cfg);
    my $dlg_calls = 0;
    my $nstore = 0;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub { $dlg_calls++; return 1; };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    local *PACMain::_cipherCFG = sub { return 1; };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    is($nstore, 1, "pending == $n: the save commits");
    if ($expect_dialog) {
        ok($dlg_calls >= 1,
            "pending == $n: the dialog is shown above the threshold");
    } else {
        is($dlg_calls, 0,
            "pending == $n: no dialog at the threshold itself");
    }
}

#####################################################################
# Dismissed dialog: the GUI updates stop, but the ciphering still runs
# to completion and the save still commits
#####################################################################
{
    my $cfg = fixture_cfg(25);
    my $self = fixture_self($cfg);
    my $dlg_calls = 0;
    my $nstore = 0;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    # The user hits Cancel on the opening call: _wProgress() returns 0.
    local *PACMain::_wProgress = sub { $dlg_calls++; return 0; };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    local *PACMain::_cipherCFG = sub {
        my ($c, %opt) = @_;
        # The progress callback must stay quiet after the dismissal.
        $opt{progress}->(5, 25);
        $opt{progress}->(25, 25);
        return 1;
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    is($dlg_calls, 1, 'only the opening call ran before the dismissal');
    is($nstore, 1, 'the save still commits after the dismissal');
}

#####################################################################
# Cancel DURING ciphering (first chunk tick): the remaining updates are
# skipped, but the ciphering runs to completion and the save commits
#####################################################################
{
    my $cfg = fixture_cfg(25);
    my $self = fixture_self($cfg);
    my $dlg_calls = 0;
    my $nstore = 0;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    # The opening call succeeds; the next _wProgress() call is the Cancel
    # (returns 0), so $sc_dismissed is set from the progress callback and
    # every later update takes its early-return path.
    local *PACMain::_wProgress = sub {
        $dlg_calls++;
        return $dlg_calls == 1 ? 1 : 0;
    };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    local *PACMain::_cipherCFG = sub {
        my ($c, %opt) = @_;
        # The ciphering keeps going no matter what the dialog does.
        $opt{progress}->($_, 25) for (1 .. 25);
        return 1;
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    is($dlg_calls, 2,
        'the opening call and the Cancel tick ran; later updates were skipped');
    is($nstore, 1, 'the save still commits after a mid-ciphering cancel');
}

#####################################################################
# A dying dialog eval falls back to the plain cipher path
#####################################################################
{
    my $cfg = fixture_cfg(25);
    my $self = fixture_self($cfg);
    my $plain_calls = 0;
    my $nstore = 0;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub { die "gtk exploded\n"; };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    local *PACMain::_cipherCFG = sub {
        # The eval dies at the opening _wProgress() call, so the only call
        # that reaches the cipher is the plain fallback below.
        $plain_calls++;
        return 1;
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    is($plain_calls, 1, 'the plain _cipherCFG fallback ran exactly once');
    is($nstore, 1, 'the save commits after the dialog failure');
    like($stderr, qr/save progress dialog failed/,
        'the dialog failure is reported on STDERR');
}

#####################################################################
# The dialog dies MID-ciphering (after the opening call, on the first
# chunk tick): the eval catches it and the plain _cipherCFG fallback
# still commits the save
#####################################################################
{
    my $cfg = fixture_cfg(25);
    my $self = fixture_self($cfg);
    my $dlg_calls = 0;
    my $cipher_calls = 0;
    my $nstore = 0;

    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACMain::_wProgress = sub {
        $dlg_calls++;
        die "gtk died mid-save\n" if $dlg_calls > 1;
        return 1;
    };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    local *PACMain::_cipherCFG = sub {
        $cipher_calls++;
        my ($c, %opt) = @_;
        $opt{progress}->(5, 25) if $opt{progress};
        return 1;
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    is($dlg_calls, 2, 'the dialog opened and died on the first chunk tick');
    is($cipher_calls, 2,
        'the dialog cipher pass and the plain fallback both ran');
    is($nstore, 1, 'the save commits after a mid-ciphering dialog failure');
    like($stderr, qr/save progress dialog failed/,
        'the mid-save dialog failure is reported on STDERR');
}

done_testing();
