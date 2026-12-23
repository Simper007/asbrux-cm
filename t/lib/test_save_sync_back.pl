#!/usr/bin/perl
#
# Headless tests for the save sync-back:
#
# 1. PACCryptStore::pending_snapshot() mirrors pending_count() exactly -
#    same fields, same _needs_cipher() predicate, same skips (legacy junk
#    keys, groups) - and each entry carries the rpath/vpath/mpath locations
#    plus the plaintext snapshot.
# 2. PACCryptStore::apply_encrypted() syncs a committed save copy back into
#    the live configuration ONLY where the record still exists and is not a
#    group, the field's secrecy flag is still set, the live value still
#    equals the snapshot (not edited mid-save) and the saved value really
#    changed (encrypted this pass).  Mid-save edits, failed encryptions,
#    deleted records, foreign snapshots, toggled secrecy flags and records
#    turned into groups are skipped; malformed snapshot entries are no-ops;
#    a second apply is a no-op; after the sync pending_count() drops to 0
#    and mark_all() confirms the markers agree with the content.
# 3. The PACMain save path: after a successful save the live config holds
#    ciphertext + markers for the untouched fields, the disk copy carries no
#    _crypt markers, and a second save re-writes byte-identical ciphertext
#    (random-salt encrypt_hex() would produce different bytes on a re-run).
# 4. A field edited while the save runs is NOT clobbered by the stale
#    ciphertext - it keeps its new plaintext and stays pending for the next
#    save; a cancelled cipher pass - even a partially successful one -
#    syncs nothing back at all.
#
# PACMain is loaded headless like t/lib/test_save_progress_dialog.pl:
# FindBin is redirected to the repo root and ASBRU_CFG points into a temp
# dir BEFORE the module computes $CFG_DIR / $CFG_FILE_NFREEZE at load time.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use Storable qw(dclone);
use File::Path qw(make_path);
use Cwd qw(abs_path);

my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    require File::Temp;
    $tmp = File::Temp::tempdir('asbru_syncback_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

# Deterministic diagnostics unless a block opts in explicitly.
delete local $ENV{ASBRU_CRYPT_PROFILE};

require PACMain;

# _purgeUnusedOrMissingScreenshots() opens $CFG_DIR/screenshots and dies when
# the directory is missing.
make_path("$tmp/screenshots");

#####################################################################
# 1. pending_snapshot() - structure and parity with pending_count()
#####################################################################

# One of every field class: pending (unmarked plaintext), skipped (marked
# ciphertext, non-secret, group, legacy junk key), plus the two marker-layout
# exceptions (keepass: value nested one level under the defaults record;
# global variables: marker keyed by the variable name).
sub unit_cfg {
    return {
        defaults => {
            'sudo password' => 'plain-sudo',              # pending
            'keepass' => { password => 'aabb' x 12 },     # marked -> skip
            'global variables' => {
                'v1' => { hidden => 1, value => 'plain-gv' },  # pending
                'v2' => { hidden => 0, value => 'plain-v2' },  # not a secret
            },
            _crypt => { 'keepass password' => 1 },
        },
        environments => {
            'u1' => {
                name => 'C1',
                pass => 'plain-pass',                     # pending
                passphrase => 'ccdd' x 10,                # marked -> skip
                expect => [
                    { hidden => 1, send => 'plain-exp' },    # pending
                    { hidden => 0, send => 'plain-exp2' },   # not a secret
                ],
                variables => [
                    { hide => 1, txt => 'plain-var' },       # pending
                ],
                _crypt => { passphrase => 1 },
            },
            'g1' => { _is_group => 1, pass => 'group-pass' },  # group -> skip
            'HASH99junk' => { pass => 'junk' },              # junk key -> skip
        },
        tmp => { changed => 1 },
    };
}

# Find a snapshot entry by its joined rpath/vpath (NUL-joined so no field
# name can collide with the separator).
sub find_snap {
    my ($snap, $rpath, $vpath) = @_;
    my $rk = join("\0", @$rpath);
    my $vk = join("\0", map { defined $_ ? $_ : '' } @$vpath);
    for my $e (@$snap) {
        next unless join("\0", @{$e->{rpath}}) eq $rk;
        next unless join("\0", map { defined $_ ? $_ : '' } @{$e->{vpath}}) eq $vk;
        return $e;
    }
    return undef;
}

{
    my $snap = PACCryptStore::pending_snapshot(unit_cfg());
    is(scalar @$snap, 5, 'pending_snapshot() counts exactly the pending fields');
    is(scalar @$snap, PACCryptStore::pending_count(unit_cfg()),
        'the snapshot size equals pending_count()');

    my $e = find_snap($snap, ['defaults'], ['sudo password']);
    ok($e, 'the sudo password is snapshotted');
    is($e->{value}, 'plain-sudo', 'the snapshot carries the plaintext value');
    is_deeply($e->{mpath}, ['_crypt', 'sudo password'],
        'the sudo marker path is right');

    ok(!find_snap($snap, ['defaults'], ['keepass', 'password']),
        'marked keepass ciphertext is not snapshotted');

    $e = find_snap($snap, ['defaults'], ['global variables', 'v1', 'value']);
    ok($e && $e->{value} eq 'plain-gv',
        'the hidden global variable is snapshotted');
    is_deeply($e->{mpath}, ['_crypt', 'global variables', 'v1'],
        'the global-variable marker path is keyed by the variable name');

    ok(!find_snap($snap, ['defaults'], ['global variables', 'v2', 'value']),
        'a non-hidden global variable is not a secret');

    $e = find_snap($snap, ['environments', 'u1'], ['pass']);
    ok($e && $e->{value} eq 'plain-pass', 'the env pass is snapshotted');
    is_deeply($e->{rpath}, ['environments', 'u1'], 'the env record path is right');

    ok(!find_snap($snap, ['environments', 'u1'], ['passphrase']),
        'marked passphrase ciphertext is not snapshotted');

    $e = find_snap($snap, ['environments', 'u1'], ['expect', 0, 'send']);
    ok($e && $e->{value} eq 'plain-exp',
        'the hidden expect entry is snapshotted');
    is_deeply($e->{mpath}, ['_crypt', 'expect', 0],
        'the expect marker path uses the array index');

    ok(!find_snap($snap, ['environments', 'u1'], ['expect', 1, 'send']),
        'a non-hidden expect entry is not a secret');

    $e = find_snap($snap, ['environments', 'u1'], ['variables', 0, 'txt']);
    ok($e && $e->{value} eq 'plain-var',
        'the hidden variable entry is snapshotted');
    is_deeply($e->{mpath}, ['_crypt', 'variables', 0],
        'the variables marker path uses the array index');

    ok(!find_snap($snap, ['environments', 'g1'], ['pass']),
        'groups carry no secrets');
    ok(!find_snap($snap, ['environments', 'HASH99junk'], ['pass']),
        'legacy junk keys are skipped');

    # Degenerate inputs never die and never return undef.
    is_deeply(PACCryptStore::pending_snapshot(undef), [],
        'pending_snapshot(undef) returns an empty list');
    is_deeply(PACCryptStore::pending_snapshot({}), [],
        'pending_snapshot({}) returns an empty list');
}

{
    # Parity edge cases, field by field: empty values are never secrets,
    # keepass without a password contributes nothing, a MARKED value that
    # no longer looks like ciphertext is pending again (a consumer replaced
    # it without clearing the marker), and non-hash array elements are
    # skipped by both walks.
    my $cfg = {
        defaults => {
            'sudo password' => '',                        # empty -> skip
            'keepass' => {},                             # no password -> skip
            'global variables' => { 'v9' => { hidden => 1, value => '' } },
        },
        environments => {
            'u1' => {
                pass => 'nothex',                        # marked, not cipher
                passphrase => '',                        # empty -> skip
                expect => [ 'junk', { hidden => 0, send => 'p1' } ],
                variables => [ { hide => 1, txt => '' } ],  # empty -> skip
                _crypt => { pass => 1 },
            },
        },
    };
    my $snap = PACCryptStore::pending_snapshot($cfg);
    is(scalar @$snap, 1, 'only the marked-but-not-cipher pass is pending');
    is(PACCryptStore::pending_count($cfg), 1, 'pending_count() agrees');
    my $e = find_snap($snap, ['environments', 'u1'], ['pass']);
    ok($e, 'the marked-but-not-cipher field is snapshotted');
    is($e->{value}, 'nothex', 'carrying its current (replaced) value');
}

#####################################################################
# 2. apply_encrypted() - the sync-back decision table
#####################################################################

# Deterministic stand-in for encrypt_hex() output: satisfies looks_cipher()
# (even-length hex, >= 16 chars) so the marker invariant stays checkable.
my $CT = '9e' x 30;

# The saved copy holds the encrypted form with the markers ALREADY STRIPPED
# - the exact state _cipherCFG() leaves before the disk write.
sub saved_cipher {
    my ($saved) = @_;
    $saved->{'defaults'}{'sudo password'} = $CT;
    $saved->{'defaults'}{'global variables'}{'v1'}{value} = $CT;
    $saved->{'environments'}{'u1'}{pass} = $CT;
    $saved->{'environments'}{'u1'}{expect}[0]{send} = $CT;
    $saved->{'environments'}{'u1'}{variables}[0]{txt} = $CT;
    return $saved;
}

{
    my $live  = dclone(unit_cfg());
    my $saved = saved_cipher(dclone(unit_cfg()));
    my $snap  = PACCryptStore::pending_snapshot($live);

    is(PACCryptStore::apply_encrypted($live, $saved, $snap), 5,
        'apply_encrypted() syncs every untouched pending field');
    is($live->{'defaults'}{'sudo password'}, $CT,
        'the live sudo password is ciphertext now');
    is($live->{'defaults'}{_crypt}{'sudo password'}, 1,
        'the sudo marker is set');
    is($live->{'defaults'}{_crypt}{'global variables'}{v1}, 1,
        'the global-variable marker is nested under the variable name');
    is($live->{'environments'}{'u1'}{_crypt}{pass}, 1,
        'the env pass marker is set');
    is($live->{'environments'}{'u1'}{_crypt}{expect}{0}, 1,
        'the expect marker uses the array index');
    is($live->{'environments'}{'u1'}{_crypt}{variables}{0}, 1,
        'the variables marker uses the array index');
    is(PACCryptStore::pending_count($live), 0,
        'the live config is back to the marked-ciphertext steady state');

    # The markers agree with the content: mark_all() is content-driven, so
    # it must KEEP the synced markers (ciphertext) - a marker on plaintext
    # or ciphertext-less field would prove the sync wrote junk.
    PACCryptStore::mark_all($live);
    is(PACCryptStore::pending_count($live), 0,
        'mark_all() confirms the synced state stays clean');
    ok(PACCryptStore::has_markers($live),
        'the synced markers survived the content-driven mark_all()');

    # Idempotent: the live values are ciphertext now, no longer the snapshot
    # plaintext, so a second apply finds nothing to do.
    is(PACCryptStore::apply_encrypted($live, $saved, $snap), 0,
        'a second apply_encrypted() is a no-op');
}

{
    # A field edited while the save ran keeps its NEW plaintext: the stale
    # ciphertext of the dclone era must not clobber it.  The snapshot predates
    # the edit (PACMain takes it at save entry, on the dclone); the edit
    # lands in the live config while the ciphering runs.
    my $snap  = PACCryptStore::pending_snapshot(dclone(unit_cfg()));
    my $live  = dclone(unit_cfg());
    my $saved = saved_cipher(dclone(unit_cfg()));
    $live->{'environments'}{'u1'}{pass} = 'edited-mid-save';

    is(PACCryptStore::apply_encrypted($live, $saved, $snap), 4,
        'the edited field is skipped, the other four sync');
    is($live->{'environments'}{'u1'}{pass}, 'edited-mid-save',
        'the mid-save edit is NOT clobbered by the stale ciphertext');
    ok(!exists $live->{'environments'}{'u1'}{_crypt}{pass},
        'the edited field gets no marker');
    is(PACCryptStore::pending_count($live), 1,
        'the mid-save edit stays pending for the next save');
}

{
    # A field whose encryption failed (the saved copy kept the plaintext) is
    # skipped: it must stay pending so the retry re-encrypts it.
    my $live  = dclone(unit_cfg());
    my $saved = dclone(unit_cfg());
    $saved->{'defaults'}{'sudo password'} = $CT;
    $saved->{'defaults'}{'global variables'}{'v1'}{value} = $CT;
    $saved->{'environments'}{'u1'}{expect}[0]{send} = $CT;
    $saved->{'environments'}{'u1'}{variables}[0]{txt} = $CT;
    # u1/pass deliberately left as plaintext in the saved copy

    my $snap = PACCryptStore::pending_snapshot($live);
    is(PACCryptStore::apply_encrypted($live, $saved, $snap), 4,
        'the failed field is skipped, the other four sync');
    is($live->{'environments'}{'u1'}{pass}, 'plain-pass',
        'the failed field keeps its plaintext');
    ok(!exists $live->{'environments'}{'u1'}{_crypt}{pass},
        'the failed field gets no marker');
    is(PACCryptStore::pending_count($live), 1,
        'the failed field stays pending for the retry');
}

{
    # A record deleted while the save ran: its entries are skipped and the
    # record is NOT recreated; the defaults fields still sync.
    my $snap  = PACCryptStore::pending_snapshot(dclone(unit_cfg()));
    my $live  = dclone(unit_cfg());
    delete $live->{'environments'}{'u1'};
    my $saved = saved_cipher(dclone(unit_cfg()));

    is(scalar @$snap, 5, 'the snapshot predates the mid-save deletion');
    is(PACCryptStore::apply_encrypted($live, $saved, $snap), 2,
        'only the two defaults fields sync after the env was deleted');
    ok(!exists $live->{'environments'}{'u1'},
        'the deleted env is not recreated');
}

{
    # A snapshot taken from a different configuration syncs nothing.  $saved
    # is built explicitly: saved_cipher() would autovivify the unit_cfg keys
    # into it and the test would pass for the wrong reason.
    my $snap = PACCryptStore::pending_snapshot(dclone(unit_cfg()));
    my $live = { environments => { uX => { pass => 'plain-x' } } };
    my $saved = { environments => { uX => { pass => $CT } } };
    is(PACCryptStore::apply_encrypted($live, $saved, $snap), 0,
        'a foreign snapshot syncs nothing');
}

{
    # A secrecy flag toggled while the save ran (hidden/hide 1 -> 0) keeps
    # the field plaintext: the ciphertext of a field that no consumer
    # decrypts anymore would strand there as an opaque hex value (the next
    # save's mark_all() would even strip its marker and write it to disk).
    my $snap = PACCryptStore::pending_snapshot(dclone(unit_cfg()));
    my $live = dclone(unit_cfg());
    my $saved = saved_cipher(dclone(unit_cfg()));
    $live->{'environments'}{'u1'}{'expect'}[0]{'hidden'} = 0;
    $live->{'environments'}{'u1'}{'variables'}[0]{'hide'} = 0;
    $live->{'defaults'}{'global variables'}{v1}{'hidden'} = 0;

    is(PACCryptStore::apply_encrypted($live, $saved, $snap), 2,
        'only the two flagless fields (sudo password, env pass) still sync');
    is($live->{'environments'}{'u1'}{'expect'}[0]{'send'}, 'plain-exp',
        'the un-hidden expect entry keeps its plaintext');
    ok(!exists $live->{'environments'}{'u1'}{_crypt}{'expect'},
        'the un-hidden expect entry gets no marker');
    is($live->{'environments'}{'u1'}{'variables'}[0]{'txt'}, 'plain-var',
        'the un-hidden variable entry keeps its plaintext');
    ok(!exists $live->{'environments'}{'u1'}{_crypt}{'variables'},
        'the un-hidden variable entry gets no marker');
    is($live->{'defaults'}{'global variables'}{v1}{'value'}, 'plain-gv',
        'the un-hidden global variable keeps its plaintext');
    ok(!exists $live->{'defaults'}{_crypt}{'global variables'},
        'the un-hidden global variable gets no marker');
}

{
    # A record that turned into a group while the save ran keeps its
    # secrets untouched (groups carry no secrets).
    my $snap = PACCryptStore::pending_snapshot(dclone(unit_cfg()));
    my $live = dclone(unit_cfg());
    my $saved = saved_cipher(dclone(unit_cfg()));
    $live->{'environments'}{'u1'}{_is_group} = 1;

    is(PACCryptStore::apply_encrypted($live, $saved, $snap), 2,
        'only the two defaults fields sync after the env became a group');
    is($live->{'environments'}{'u1'}{pass}, 'plain-pass',
        'the group record keeps its plaintext');
    ok(!exists $live->{'environments'}{'u1'}{_crypt}{'pass'},
        'the group record gets no marker');
}

{
    # Structurally malformed snapshot entries are silent no-ops: the
    # function is exported, so its junk-input contract is part of its API.
    my $live  = dclone(unit_cfg());
    my $saved = saved_cipher(dclone(unit_cfg()));
    is(PACCryptStore::apply_encrypted($live, $saved,
            [ 'junk', {}, { rpath => 'defaults' },
              { rpath => ['defaults'], vpath => ['sudo password'],
                mpath => [] } ]),
        0, 'malformed snapshot entries sync nothing');
    is($live->{'defaults'}{'sudo password'}, 'plain-sudo',
        'the live config is untouched by malformed entries');
}

{
    # Junk inputs never die.
    is(PACCryptStore::apply_encrypted(undef, {}, []), 0,
        'apply_encrypted() tolerates a junk live config');
    is(PACCryptStore::apply_encrypted({}, unit_cfg(), undef), 0,
        'apply_encrypted() tolerates a junk snapshot');
    is(PACCryptStore::apply_encrypted({}, {}, []), 0,
        'an empty snapshot applies nothing');
}

#####################################################################
# 3./4. The PACMain save path - sync-back end to end
#####################################################################

# Two plaintext secrets (below the dialog threshold) + the marked sudo
# ciphertext, same fixture shape as t/lib/test_save_progress_dialog.pl.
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
            # plaintext '<<ASK_PASS>>' sudo password that shifts the pending
            # count by one field.
            'sudo password' => 'deadbeef' x 8,
            _crypt => { 'sudo password' => 1 },
        },
        environments => \%envs,
        tmp => { changed => 1 },
    };
}

sub fixture_self {
    my ($cfg) = @_;
    return bless { _CFG => $cfg, _GUI => {}, _VERBOSE => 0 }, 'PACMain';
}

{
    # Happy path: real ciphering, real sync-back.
    my $cfg = fixture_cfg(2);
    my $self = fixture_self($cfg);
    my @disk;
    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACSafe::atomic_nstore = sub {
        my ($c, $file) = @_;
        push @disk, dclone($c);
        return (1, undef);
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        local $ENV{ASBRU_CRYPT_PROFILE} = 1;
        PACMain::_saveConfiguration($self, $cfg);
    }

    is(scalar @disk, 1, 'the save wrote the configuration once');
    ok(!PACCryptStore::has_markers($disk[0]),
        'no _crypt marker reached the disk copy');
    ok(PACCryptStore::looks_cipher($disk[0]{'environments'}{u1}{pass}),
        'the disk copy carries real ciphertext');
    ok(PACCryptStore::looks_cipher($cfg->{'environments'}{u1}{pass}),
        'the live pass was synced back to ciphertext');
    is($cfg->{'environments'}{u1}{_crypt}{pass}, 1,
        'the live u1 pass marker is set');
    is($cfg->{'environments'}{u2}{_crypt}{pass}, 1,
        'the second env synced back too');
    is(PACCryptStore::pending_count($cfg), 0,
        'after the save nothing is pending in the live config');
    is($cfg->{'defaults'}{'sudo password'}, 'deadbeef' x 8,
        'the already-marked sudo ciphertext was left untouched');
    like($stderr, qr/save sync-back: 2 secret field/,
        'the sync-back count is reported under ASBRU_CRYPT_PROFILE');
}

{
    # Second save: nothing is pending, so the ciphertext on disk must come
    # out byte-identical - encrypt_hex() uses a random salt, so ANY
    # re-encryption would produce different bytes.
    my $cfg = fixture_cfg(2);
    my $self = fixture_self($cfg);
    my @disk;
    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACSafe::atomic_nstore = sub {
        push @disk, dclone($_[0]);
        return (1, undef);
    };

    PACMain::_saveConfiguration($self, $cfg);
    my $first_u1 = $disk[0]{'environments'}{u1}{pass};

    PACMain::_saveConfiguration($self, $cfg);
    is(scalar @disk, 2, 'the second save also wrote once');
    is($disk[1]{'environments'}{u1}{pass}, $first_u1,
        'the second save re-wrote the SAME ciphertext (no re-encryption)');
    is($disk[1]{'environments'}{u2}{pass},
        $disk[0]{'environments'}{u2}{pass},
        'the second env ciphertext is identical too');
    is(PACCryptStore::pending_count($cfg), 0,
        'the live config stayed clean across the second save');
}

{
    # A field edited while the ciphering runs (the progress dialog pumps the
    # event loop, so this is the real race): the edit must survive, and only
    # the untouched field syncs back.
    my $cfg = fixture_cfg(2);
    my $self = fixture_self($cfg);
    my @disk;
    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACSafe::atomic_nstore = sub {
        push @disk, dclone($_[0]);
        return (1, undef);
    };
    local *PACMain::_cipherCFG = sub {
        my ($c, %opt) = @_;
        # Simulate the user edit landing mid-pass; the dclone ($c) still
        # holds the old value, the live config gets the new plaintext.
        $cfg->{'environments'}{u2}{pass} = 'edited-mid-save';
        return PACUtils::_cipherCFG($c, %opt);
    };

    PACMain::_saveConfiguration($self, $cfg);

    is($cfg->{'environments'}{u2}{pass}, 'edited-mid-save',
        'the mid-save edit survives - NOT clobbered by the stale ciphertext');
    ok(!exists $cfg->{'environments'}{u2}{_crypt}{pass},
        'the edited field has no marker');
    is(PACCryptStore::pending_count($cfg), 1,
        'the edited field stays pending for the next save');
    ok(PACCryptStore::looks_cipher($cfg->{'environments'}{u1}{pass}),
        'the untouched u1 still synced back to ciphertext');
    is($cfg->{'environments'}{u1}{_crypt}{pass}, 1, 'the u1 marker is set');
    ok(PACCryptStore::looks_cipher($disk[0]{'environments'}{u2}{pass}),
        'the disk copy holds the pre-edit ciphertext (the edit rides the next save)');
}

{
    # A cipher pass that encrypted SOME fields but failed on one cancels the
    # save BEFORE the sync-back: nothing reaches disk, and even the
    # successfully encrypted fields stay plaintext in the live config (the
    # copy is discarded; the retry encrypts everything again).
    my $cfg = fixture_cfg(2);
    my $self = fixture_self($cfg);
    my $nstore = 0;
    local *PACMain::_wMessage = sub { return 1; };
    local *PACMain::_syncSaveButtonState = sub { return 1; };
    local *PACSafe::atomic_nstore = sub { $nstore++; return (1, undef); };
    local *PACMain::_cipherCFG = sub {
        my ($c) = @_;
        # u1 encrypts fine on the copy, u2 fails (the real cipher_pending
        # would keep u2's value and return 0 overall).
        $c->{'environments'}{u1}{pass} = $CT;
        return 0;
    };

    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        PACMain::_saveConfiguration($self, $cfg);
    }
    like($stderr, qr/save cancelled/,
        'the cancelled save reports itself on STDERR');

    is($nstore, 0, 'a partially failed cipher pass never reaches the disk');
    is($cfg->{'environments'}{u1}{pass}, 'secret-1',
        'even the successfully encrypted field stays plaintext in live');
    ok(!exists $cfg->{'environments'}{u1}{_crypt},
        'no marker subtree was synced back on the cancelled pass');
    is(PACCryptStore::pending_count($cfg), 2,
        'both fields stay pending for the retry');
}

done_testing();