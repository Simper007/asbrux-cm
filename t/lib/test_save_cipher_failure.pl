#!/usr/bin/perl
#
# Functional test for the crypt batch-1 CRITICAL fix (review finding #1):
# a save whose secret fields cannot all be encrypted must be CANCELLED
# before anything touches the disk - no plaintext in asbru.nfreeze, the
# changed flag stays set, the user is notified - and a retry with a healthy
# cipher must then persist ciphertext only.
#
# PACMain is loaded headless like t/lib/test_dumper_config_load.pl: FindBin
# is redirected to the repo root and ASBRU_CFG points into a temp dir BEFORE
# the module computes $CFG_DIR / $CFG_FILE_NFREEZE at load time.  The GUI
# touchpoints (_wMessage, _syncSaveButtonState) are stubbed; the fixture
# keeps the pending count below the progress-dialog threshold, so the plain
# _cipherCFG fallback path runs (the dialog path is covered by the
# source-inspection guards in test_save_config_atomic.pl).

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use File::Path qw(make_path);
use Storable qw(retrieve);
use Cwd qw(abs_path);

my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    require File::Temp;
    $tmp = File::Temp::tempdir('asbru_save_cipher_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

# Deterministic diagnostics: the save timing lines must not leak into the
# captured STDERR of the tested paths.
delete local $ENV{ASBRU_CRYPT_PROFILE};

# Hard require on purpose: a silent skip would mask regressions in the very
# code path this test guards (same reasoning as test_dumper_config_load.pl).
require PACMain;

# _purgeUnusedOrMissingScreenshots() opens $CFG_DIR/screenshots and dies when
# the directory is missing.
make_path("$tmp/screenshots");
my $NFREEZE = "$tmp/asbru.nfreeze";
unlink($NFREEZE);

sub slurp_raw {
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or die "cannot read $path: $!";
    my $data = do { local $/; <$fh> };
    close($fh);
    return $data;
}

# Minimal configuration with three secret fields (below the 20-field progress-
# dialog threshold) and the structures the save passes dereference.
sub fixture_cfg {
    return {
        defaults => {
            'auto save'     => 0,    # manual mode: _setCFGChanged writes the flag
            'sudo password' => 'sudo-secret',
        },
        environments => {
            u1 => {
                name => 'C1', method => 'ssh', ip => '10.0.0.1',
                pass => 'pass-secret', passphrase => 'phrase-secret',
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
# A cancelled save never creates the config file
#####################################################################
{
    my $cfg = fixture_cfg();
    my $self = fixture_self($cfg);
    my @messages;

    local *PACMain::_wMessage = sub { push(@messages, $_[1]); return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        # Every secret field fails to encrypt.
        local *PACCryptStore::_encrypt = sub { return undef; };
        PACMain::_saveConfiguration($self, $cfg);
    }

    ok(!-e $NFREEZE, 'no config file is created when encryption fails');
    is($cfg->{tmp}{changed}, 1,
        'the dirty flag stays set (the user is prompted again on exit)');
    is(scalar @messages, 1, 'the user is notified about the cancelled save');
    like($messages[0], qr/Could not encrypt all secrets/,
        'the dialog reports the encryption failure');
    unlike($messages[0], qr/pass-secret|phrase-secret|sudo-secret/,
        'the dialog carries no secret values');
    like($stderr, qr/ERROR: save cancelled - 3 secret field\(s\) could not be encrypted/,
        'STDERR names the failed-field count without values');
    is($cfg->{environments}{u1}{pass}, 'pass-secret',
        'the live config keeps its plaintext secret (the ciphered copy is dropped)');
    ok(!exists $cfg->{environments}{u1}{_crypt},
        'no _crypt markers are left on the live config');
}

#####################################################################
# A cancelled save leaves an existing file byte-for-byte untouched;
# the retry with a healthy cipher then persists ciphertext only
#####################################################################
{
    my $cfg = fixture_cfg();
    my $self = fixture_self($cfg);
    my @messages;

    local *PACMain::_wMessage = sub { push(@messages, $_[1]); return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };

    # A pre-existing config file must survive the cancelled save unchanged.
    my ($wrote) = PACSafe::atomic_nstore({ sentinel => 1 }, $NFREEZE);
    ok($wrote, 'the sentinel config is written');
    my $before = slurp_raw($NFREEZE);

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        local *PACCryptStore::_encrypt = sub { return undef; };
        PACMain::_saveConfiguration($self, $cfg);
    }
    is(slurp_raw($NFREEZE), $before,
        'the cancelled save leaves the existing file byte-for-byte untouched');
    is(scalar @messages, 1, 'the cancelled save notifies the user');

    # Retry on the same (still plaintext) config with a healthy cipher.
    PACMain::_saveConfiguration($self, $cfg);

    is(scalar @messages, 1, 'the successful retry does not re-notify');
    is($cfg->{tmp}{changed}, 0, 'the dirty flag is cleared after a successful save');

    my $stored = retrieve($NFREEZE);
    ok(PACCryptStore::looks_cipher($stored->{environments}{u1}{pass}),
        'the retried save stores the pass as ciphertext');
    ok(PACCryptStore::looks_cipher($stored->{environments}{u1}{passphrase}),
        'the retried save stores the passphrase as ciphertext');
    ok(PACCryptStore::looks_cipher($stored->{defaults}{'sudo password'}),
        'the retried save stores the sudo password as ciphertext');
    is($stored->{environments}{u1}{name}, 'C1', 'non-secret data survives the save');
    ok(!exists $stored->{environments}{u1}{_crypt},
        'no _crypt markers in the stored connection');
    ok(!exists $stored->{defaults}{_crypt},
        'no _crypt markers in the stored defaults');
    unlike(slurp_raw($NFREEZE), qr/pass-secret|phrase-secret|sudo-secret/,
        'no plaintext secret appears anywhere in the file bytes');
}

done_testing();