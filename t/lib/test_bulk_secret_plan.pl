#!/usr/bin/perl
#
# Headless tests for the targeted bulk-edit decryption (T4):
#
# 1. PACCryptStore::decrypt_env_field() / decrypt_expect_send() decrypt ONE
#    marked field and clear its marker - a no-op (0) when the field is
#    unmarked, and a kept ciphertext + marker when decryption fails.
# 2. PACCryptStore::clear_env_marker() clears a marker WITHOUT any crypto -
#    the invariant behind literal bulk overwrites: the old ciphertext is
#    discarded, but leaving the marker would make _needs_cipher() skip
#    encrypting a hex-looking replacement value at save time (plaintext on
#    disk).  Sub-hash and _crypt cleanup mirror decrypt_env().
# 3. PACMain::_prepareBulkSecrets() builds the plan _substCFG() needs:
#    regexp changes decrypt (s/// runs on the CURRENT value), literal
#    changes only clear markers, '__delete_hidden_fields__' clears the
#    hidden expect markers (even when EXPECT:send only failed to decrypt
#    them), 'EXPECT:expect' alone needs no crypto at all, secret-less
#    records are not mutated at all, and untouched marked fields pay ZERO
#    PBKDF2 calls.  The env expansion (group/root -> children) matches the
#    _substCFG() loop.
#
# PACMain is loaded headless like t/lib/test_save_sync_back.pl: FindBin is
# redirected to the repo root and ASBRU_CFG points into a temp dir BEFORE
# the module computes $CFG_DIR / $CFG_FILE_NFREEZE at load time.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use Storable qw(dclone);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);
use Encode qw(encode);

my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    $tmp = tempdir('asbru_bulkplan_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

# Deterministic diagnostics unless a block opts in explicitly.
delete local $ENV{ASBRU_CRYPT_PROFILE};

require PACCryptoCompat;
require PACMain;

make_path("$tmp/screenshots");

# Same key/migration as PACCryptStore::_cipher() (and PACUtils' $CIPHER), so
# the ciphertexts below are the ones the on-demand decryptors expect.
my $KEY = 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)';
my $cipher = PACCryptoCompat->new(-key => $KEY, -migration => 1);
$cipher->salt(pack('Q', '12345678')) unless $cipher->salt();

sub enc {
    my ($plain) = @_;
    return $cipher->encrypt_hex(encode('UTF-8', $plain));
}

# One env with every marked secret class, a second env with just a pass,
# and a group.  mark_all() turns the ciphertext values into markers.
sub bulk_cfg {
    my $cfg = {
        environments => {
            u1 => {
                name => 'C1',
                pass => enc('pass1'),
                passphrase => enc('phrase1'),
                expect => [
                    { hidden => '1', send => enc('send1'), expect => 'password:' },
                ],
                variables => [
                    { hide => '1', txt => enc('var1') },
                ],
            },
            u2 => {
                name => 'C2',
                pass => enc('pass2'),
            },
            g1 => { _is_group => 1, name => 'G1' },
        },
    };
    PACCryptStore::mark_all($cfg);
    return $cfg;
}

# ---------------------------------------------------------------------------
# 1. decrypt_env_field() / decrypt_expect_send() - one field, one PBKDF2 call
# ---------------------------------------------------------------------------

{
    my $cfg = bulk_cfg();

    is(PACCryptStore::decrypt_env_field($cfg, 'u1', 'pass'), 1,
        'decrypt_env_field() decrypts the marked pass');
    is($cfg->{environments}{u1}{pass}, 'pass1',
        'the pass is plaintext now (decode mode round-trip)');
    ok(!exists $cfg->{environments}{u1}{_crypt}{pass},
        'the pass marker is cleared');
    is($cfg->{environments}{u1}{_crypt}{passphrase}, 1,
        'the untouched passphrase keeps its marker');

    is(PACCryptStore::decrypt_env_field($cfg, 'u1', 'pass'), 0,
        'a second call is a no-op on the plaintext');
    is($cfg->{environments}{u1}{pass}, 'pass1',
        'the plaintext value is not touched again');

    is(PACCryptStore::decrypt_env_field($cfg, 'u1', 'passphrase'), 1,
        'decrypt_env_field() handles the passphrase too');
    is($cfg->{environments}{u1}{passphrase}, 'phrase1',
        'the passphrase round-trips');

    is(PACCryptStore::decrypt_env_field($cfg, 'u1', 'send'), 0,
        'a non pass/passphrase field name is refused');
    is(PACCryptStore::decrypt_env_field($cfg, 'nope', 'pass'), 0,
        'a missing env is a no-op');
    is(PACCryptStore::decrypt_env_field(undef, 'u1', 'pass'), 0,
        'undef cfg is a no-op');
    is(PACCryptStore::decrypt_env_field($cfg, 'u1'), 0,
        'a missing field is a no-op');

    # The last marker of the env gone -> the _crypt subtree goes with it.
    my $cfg2 = bulk_cfg();
    PACCryptStore::decrypt_env_field($cfg2, 'u2', 'pass');
    ok(!exists $cfg2->{environments}{u2}{_crypt},
        'the emptied _crypt subtree is dropped');
}

{
    # A marked value that no longer decrypts: the ciphertext AND the marker
    # are kept (fail-closed, same as decrypt_env()), with an ERROR line.
    my $cfg = bulk_cfg();
    $cfg->{environments}{u1}{pass} = 'nothex';
    my $stderr = '';
    my $rc;
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        $rc = PACCryptStore::decrypt_env_field($cfg, 'u1', 'pass');
    }
    is($rc, 0, 'a failed decryption returns 0');
    is($cfg->{environments}{u1}{pass}, 'nothex',
        'the undecryptable value is kept');
    is($cfg->{environments}{u1}{_crypt}{pass}, 1,
        'the marker is kept (the field stays marked ciphertext)');
    like($stderr, qr/could not decrypt/,
        'the failure is reported on STDERR');
}

{
    my $cfg = bulk_cfg();

    is(PACCryptStore::decrypt_expect_send($cfg, 'u1', 0), 1,
        'decrypt_expect_send() decrypts the marked hidden send');
    is($cfg->{environments}{u1}{expect}[0]{send}, 'send1',
        'the send is plaintext now (raw mode, ASCII round-trip)');
    is($cfg->{environments}{u1}{expect}[0]{expect}, 'password:',
        'the non-secret expect pattern is untouched');
    ok(!exists $cfg->{environments}{u1}{_crypt}{expect},
        'the emptied expect marker sub-hash is dropped');
    is(PACCryptStore::decrypt_expect_send($cfg, 'u1', 0), 0,
        'a second call is a no-op');

    is(PACCryptStore::decrypt_expect_send($cfg, 'u1', 5), 0,
        'a stale index is a no-op');
    is(PACCryptStore::decrypt_expect_send($cfg, 'nope', 0), 0,
        'a missing env is a no-op');
    is(PACCryptStore::decrypt_expect_send(undef, 'u1', 0), 0,
        'undef cfg is a no-op');

    # Marked but no longer hidden: decrypt_env() skips it, so does this.
    my $cfg2 = bulk_cfg();
    $cfg2->{environments}{u1}{expect}[0]{hidden} = '0';
    is(PACCryptStore::decrypt_expect_send($cfg2, 'u1', 0), 0,
        'an un-hidden marked entry is skipped');
    ok(PACCryptStore::looks_cipher($cfg2->{environments}{u1}{expect}[0]{send}),
        'its ciphertext is kept');
    is($cfg2->{environments}{u1}{_crypt}{expect}{0}, 1,
        'its marker is kept');

    # A marked value that no longer decrypts: ciphertext + marker kept.
    my $cfg3 = bulk_cfg();
    $cfg3->{environments}{u1}{expect}[0]{send} = 'nothex';
    my $stderr = '';
    my $rc;
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        $rc = PACCryptStore::decrypt_expect_send($cfg3, 'u1', 0);
    }
    is($rc, 0, 'a failed send decryption returns 0');
    is($cfg3->{environments}{u1}{expect}[0]{send}, 'nothex',
        'the undecryptable send is kept');
    is($cfg3->{environments}{u1}{_crypt}{expect}{0}, 1,
        'its marker is kept (fail-closed)');
    like($stderr, qr/could not decrypt/,
        'the failure is reported on STDERR');

    # A marker left over from a removed expect array: no death, no-op.
    my $cfg4 = bulk_cfg();
    delete $cfg4->{environments}{u1}{expect};
    is(PACCryptStore::decrypt_expect_send($cfg4, 'u1', 0), 0,
        'a missing expect array is a no-op');
    ok(!exists $cfg4->{environments}{u1}{expect},
        'the missing array is not autovivified');
}

# ---------------------------------------------------------------------------
# 2. clear_env_marker() - markers without crypto
# ---------------------------------------------------------------------------

{
    my $cfg = bulk_cfg();
    my $pass_ct = $cfg->{environments}{u1}{pass};

    is(PACCryptStore::clear_env_marker($cfg, 'u1', 'pass'), 1,
        'clear_env_marker() removes the pass marker');
    is($cfg->{environments}{u1}{pass}, $pass_ct,
        'the value is untouched (no decryption happened)');
    ok(!exists $cfg->{environments}{u1}{_crypt}{pass},
        'the marker is gone');

    is(PACCryptStore::clear_env_marker($cfg, 'u1', 'pass'), 0,
        'clearing an absent marker returns 0');
    is(PACCryptStore::clear_env_marker($cfg, 'nope', 'pass'), 0,
        'a missing env is a no-op');
    is(PACCryptStore::clear_env_marker(undef, 'u1', 'pass'), 0,
        'undef cfg is a no-op');
    is(PACCryptStore::clear_env_marker($cfg, 'u1'), 0,
        'an empty marker path is a no-op');
}

{
    # The expect sub-hash is pruned entry by entry, like decrypt_env().
    my $cfg = bulk_cfg();
    $cfg->{environments}{u1}{expect}[1] = { hidden => '1', send => enc('send2') };
    PACCryptStore::mark_all($cfg);

    is(PACCryptStore::clear_env_marker($cfg, 'u1', 'expect', 0), 1,
        'the first expect marker is cleared');
    is($cfg->{environments}{u1}{_crypt}{expect}{1}, 1,
        'the second expect marker survives');
    is(PACCryptStore::clear_env_marker($cfg, 'u1', 'expect', 1), 1,
        'the second expect marker is cleared');
    ok(!exists $cfg->{environments}{u1}{_crypt}{expect},
        'the emptied expect sub-hash is dropped');
}

{
    # The save-path invariant that justifies clear_env_marker(): an
    # UNMARKED hex-looking value stays pending and gets encrypted at save
    # time, while the SAME value with a stale marker would be skipped by
    # _needs_cipher() and reach the disk as plaintext.
    my $hexlike = 'aabbccdd' x 12;
    my $cfg = bulk_cfg();
    PACCryptStore::clear_env_marker($cfg, 'u1', 'pass');
    $cfg->{environments}{u1}{pass} = $hexlike;
    ok(PACCryptStore::looks_cipher($hexlike),
        'the fixture replacement value looks like ciphertext');
    is(PACCryptStore::pending_count($cfg), 1,
        'the unmarked replacement stays pending for the save');

    my $cfg2 = bulk_cfg();
    $cfg2->{environments}{u1}{pass} = $hexlike;   # marker deliberately kept
    is(PACCryptStore::pending_count($cfg2), 0,
        'a MARKED hex-looking value would wrongly skip re-encryption');
}

# ---------------------------------------------------------------------------
# 3. PACMain::_prepareBulkSecrets() - the bulk-edit plan
# ---------------------------------------------------------------------------

{
    package FakeTree;
    sub new {
        my ($class, $children) = @_;
        return bless { children => $children // {} }, $class;
    }
    sub _getChildren {
        my ($self, $uuid, $level, $all) = @_;
        $self->{last_call} = [ $uuid, $level, $all ];
        return @{ $self->{children}{$uuid} // [] };
    }
}

sub bulk_self {
    my ($cfg, $children) = @_;
    my $self = bless { _CFG => $cfg, _GUI => {}, _VERBOSE => 0 }, 'PACMain';
    $self->{_GUI}{treeConnections} = FakeTree->new($children);
    return $self;
}

sub list_entry {
    my (%a) = @_;
    return {
        change => $a{change} // 0,
        match  => $a{match}  // '',
        value  => $a{value}  // '',
        regexp => $a{regexp} // 0,
    };
}

# Count the PBKDF2-paid decryption calls the plan makes.
my $decrypt_calls = 0;
my $orig_decrypt_field = \&PACCryptStore::_decrypt_field;
sub run_plan {
    my ($self, $sel, $list, $all) = @_;
    local *PACCryptStore::_decrypt_field = sub {
        $decrypt_calls++;
        return $orig_decrypt_field->(@_);
    };
    PACMain::_prepareBulkSecrets($self, $sel, $list, $all);
    return;
}

{
    # Literal change: NO crypto, marker cleared, ciphertext kept for _substCFG
    # to discard.  Untouched fields keep their markers.
    my $cfg = bulk_cfg();
    my $self = bulk_self($cfg);
    $decrypt_calls = 0;
    run_plan($self, ['u1'], { pass => list_entry(change => 1, value => 'NEW') }, 0);

    is($decrypt_calls, 0, 'a literal pass change pays no PBKDF2 call');
    ok(!exists $cfg->{environments}{u1}{_crypt}{pass},
        'the pass marker is cleared');
    ok(PACCryptStore::looks_cipher($cfg->{environments}{u1}{pass}),
        'the pass value is still ciphertext (discarded by _substCFG)');
    is($cfg->{environments}{u1}{_crypt}{passphrase}, 1,
        'the untouched passphrase keeps its marker');
    is($cfg->{environments}{u1}{_crypt}{expect}{0}, 1,
        'the untouched expect marker is kept');
    is($cfg->{environments}{u1}{_crypt}{variables}{0}, 1,
        'the untouched variable marker is kept (bulk edit never touches it)');
    is($cfg->{environments}{u2}{_crypt}{pass}, 1,
        'the unselected env is untouched');
}

{
    # Regexp change: s/// runs on the CURRENT value, so it must be plaintext.
    my $cfg = bulk_cfg();
    my $self = bulk_self($cfg);
    $decrypt_calls = 0;
    run_plan($self, ['u1'],
        { pass => list_entry(change => 1, regexp => 1, match => 'p', value => 'X') }, 0);

    is($decrypt_calls, 1, 'a regexp pass change costs exactly one decryption');
    is($cfg->{environments}{u1}{pass}, 'pass1',
        'the pass is plaintext for the s///');
    ok(!exists $cfg->{environments}{u1}{_crypt}{pass},
        'the decryption cleared the marker');
}

{
    # An unmarked (plaintext) env: literal and regexp changes are no-ops.
    my $cfg = bulk_cfg();
    $cfg->{environments}{u1}{pass} = 'plain';
    PACCryptStore::mark_all($cfg);   # stale marker cleared by content
    my $self = bulk_self($cfg);
    $decrypt_calls = 0;
    run_plan($self, ['u1'], { pass => list_entry(change => 1, regexp => 1, value => 'X') }, 0);
    is($decrypt_calls, 0, 'an unmarked field pays no PBKDF2 call even for a regexp');
    is($cfg->{environments}{u1}{pass}, 'plain', 'the plaintext is untouched');
}

{
    # A group selection prepares its children only (the _substCFG loop's
    # expansion), each exactly once.
    my $cfg = bulk_cfg();
    my $self = bulk_self($cfg, { g1 => [ 'u1', 'u2' ] });
    $decrypt_calls = 0;
    run_plan($self, ['g1'], { pass => list_entry(change => 1, value => 'X') }, 0);

    is($decrypt_calls, 0, 'the group plan pays no PBKDF2 call');
    ok(!exists $cfg->{environments}{u1}{_crypt}{pass},
        'child u1 marker cleared');
    ok(!exists $cfg->{environments}{u2}{_crypt}{pass},
        'child u2 marker cleared');
    ok(PACCryptStore::looks_cipher($cfg->{environments}{u1}{pass}),
        'u1 value kept as ciphertext');
    ok(PACCryptStore::looks_cipher($cfg->{environments}{u2}{pass}),
        'u2 value kept as ciphertext');
}

{
    # '__delete_hidden_fields__' alone: the hidden expect entries are
    # overwritten with '' - markers cleared without decrypting.
    my $cfg = bulk_cfg();
    my $send_ct = $cfg->{environments}{u1}{expect}[0]{send};
    my $self = bulk_self($cfg);
    $decrypt_calls = 0;
    run_plan($self, ['u1'], { '__delete_hidden_fields__' => 1 }, 0);

    is($decrypt_calls, 0, 'the hidden-field deletion pays no PBKDF2 call');
    ok(!exists $cfg->{environments}{u1}{_crypt}{expect},
        'the hidden expect marker is cleared');
    is($cfg->{environments}{u1}{expect}[0]{send}, $send_ct,
        'the send value is untouched (the plan only unmarks it)');
}

{
    # 'EXPECT:expect' alone overwrites the NON-secret 'expect' pattern:
    # nothing at all may happen.
    my $cfg = bulk_cfg();
    my $before = dclone($cfg);
    my $self = bulk_self($cfg);
    $decrypt_calls = 0;
    run_plan($self, ['u1'],
        { 'EXPECT:expect' => list_entry(change => 1, value => 'X') }, 0);

    is($decrypt_calls, 0, 'EXPECT:expect alone pays no PBKDF2 call');
    is_deeply($cfg, $before, 'EXPECT:expect alone changes nothing');
}

{
    # Regexp EXPECT:send decrypts the marked hidden entries; a stale index
    # (entry removed while marked) is skipped without dying.
    my $cfg = bulk_cfg();
    $cfg->{environments}{u1}{_crypt}{expect}{7} = 1;
    my $self = bulk_self($cfg);
    $decrypt_calls = 0;
    run_plan($self, ['u1'],
        { 'EXPECT:send' => list_entry(change => 1, regexp => 1, match => 's', value => 'X') }, 0);

    is($decrypt_calls, 1, 'the regexp send change costs exactly one decryption');
    is($cfg->{environments}{u1}{expect}[0]{send}, 'send1',
        'the marked send is plaintext for the s///');
    ok(!exists $cfg->{environments}{u1}{_crypt}{expect}{0},
        'its marker is cleared');
    is($cfg->{environments}{u1}{_crypt}{expect}{7}, 1,
        'the stale index keeps its marker (nothing overwrote it)');
}

{
    # Literal EXPECT:send: markers cleared, values kept.
    my $cfg = bulk_cfg();
    my $self = bulk_self($cfg);
    my $send_ct = $cfg->{environments}{u1}{expect}[0]{send};
    $decrypt_calls = 0;
    run_plan($self, ['u1'],
        { 'EXPECT:send' => list_entry(change => 1, value => 'X') }, 0);

    is($decrypt_calls, 0, 'the literal send change pays no PBKDF2 call');
    ok(!exists $cfg->{environments}{u1}{_crypt}{expect},
        'the expect marker is cleared');
    is($cfg->{environments}{u1}{expect}[0]{send}, $send_ct,
        'the send value is still ciphertext (discarded by _substCFG)');
}

{
    # Combined list: each secret field is handled by its own branch, and the
    # untouched fields keep their markers.
    my $cfg = bulk_cfg();
    my $self = bulk_self($cfg);
    my $phrase_ct = $cfg->{environments}{u1}{passphrase};
    $decrypt_calls = 0;
    run_plan($self, ['u1'], {
        pass                    => list_entry(change => 1, regexp => 1, match => 'p', value => 'X'),
        passphrase              => list_entry(change => 1, value => 'Y'),
        'EXPECT:send'           => list_entry(change => 1, value => 'Z'),
        '__delete_hidden_fields__' => 1,
    }, 0);

    is($decrypt_calls, 1, 'only the regexp pass field is decrypted');
    is($cfg->{environments}{u1}{pass}, 'pass1', 'the pass is plaintext');
    ok(!exists $cfg->{environments}{u1}{_crypt}{pass}, 'the pass marker is gone');
    ok(!exists $cfg->{environments}{u1}{_crypt}{passphrase},
        'the passphrase marker is cleared (literal overwrite)');
    is($cfg->{environments}{u1}{passphrase}, $phrase_ct,
        'the passphrase value is kept as ciphertext');
    ok(!exists $cfg->{environments}{u1}{_crypt}{expect},
        'the expect marker is cleared');
    is($cfg->{environments}{u1}{_crypt}{variables}{0}, 1,
        'the variable marker survives (not in the plan)');
}

{
    # Root selection: the direct children are prepared (the _substCFG loop
    # with $all=0 does not descend into nested groups).
    my $cfg = bulk_cfg();
    my $self = bulk_self($cfg,
        { __PAC__ROOT__ => [ 'u1', 'u2', 'g1' ] });
    $decrypt_calls = 0;
    run_plan($self, ['__PAC__ROOT__'],
        { pass => list_entry(change => 1, value => 'X') }, 0);

    is($decrypt_calls, 0, 'the root plan pays no PBKDF2 call');
    ok(!exists $cfg->{environments}{u1}{_crypt}{pass},
        'root child u1 prepared');
    ok(!exists $cfg->{environments}{u2}{_crypt}{pass},
        'root child u2 prepared');
}

{
    # The group expansion must pass the same arguments as the _substCFG
    # loop: ($uuid, 0, $all).
    my $cfg = bulk_cfg();
    my $self = bulk_self($cfg, { g1 => [ 'u1', 'u2' ] });
    run_plan($self, ['g1'], { pass => list_entry(change => 1, value => 'X') }, 1);
    is_deeply($self->{_GUI}{treeConnections}{last_call}, ['g1', 0, 1],
        '_getChildren is called with (uuid, 0, all-levels)');
}

{
    # A record without secrets must come out byte-identical: the plan's
    # _crypt lookups stay one level at a time and must not autovivify an
    # empty _crypt on it (review MINOR).
    my $cfg = {
        environments => {
            u3 => { name => 'C3', pass => 'plain', expect => [], variables => [] },
        },
    };
    my $before = dclone($cfg);
    my $self = bulk_self($cfg);
    $decrypt_calls = 0;
    run_plan($self, ['u3'], {
        pass                       => list_entry(change => 1, value => 'X'),
        'EXPECT:send'              => list_entry(change => 1, value => 'Y'),
        '__delete_hidden_fields__' => 1,
    }, 0);
    is($decrypt_calls, 0, 'a secret-less record pays no PBKDF2 call');
    is_deeply($cfg, $before, 'the secret-less record is not mutated at all');
}

{
    # '__delete_hidden_fields__' only touches hidden entries (the _substCFG
    # branch it mirrors checks 'hidden' truthy): a marked entry that is no
    # longer hidden keeps its marker - its value survives the bulk edit.
    my $cfg = bulk_cfg();
    $cfg->{environments}{u1}{expect}[1] = { hidden => '0', send => enc('send2') };
    PACCryptStore::mark_all($cfg);                   # entry 1 stays unmarked
    $cfg->{environments}{u1}{_crypt}{expect}{1} = 1; # artificial stale marker
    my $self = bulk_self($cfg);
    $decrypt_calls = 0;
    run_plan($self, ['u1'], { '__delete_hidden_fields__' => 1 }, 0);

    ok(!exists $cfg->{environments}{u1}{_crypt}{expect}{0},
        'the hidden entry marker is cleared');
    is($cfg->{environments}{u1}{_crypt}{expect}{1}, 1,
        'the un-hidden marked entry keeps its marker');
    is($decrypt_calls, 0, 'the deletion pays no PBKDF2 call');
}

{
    # Review MINOR: EXPECT:send (regexp) + '__delete_hidden_fields__' with
    # an undecryptable send - the failed decryption keeps marker + value
    # (fail-closed), but the deletion overwrite must still clear the marker.
    my $cfg = bulk_cfg();
    $cfg->{environments}{u1}{expect}[0]{send} = 'nothex';
    my $self = bulk_self($cfg);
    $decrypt_calls = 0;
    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        run_plan($self, ['u1'], {
            'EXPECT:send' => list_entry(change => 1, regexp => 1,
                                        match => 'x', value => 'Z'),
            '__delete_hidden_fields__' => 1,
        }, 0);
    }
    is($decrypt_calls, 1, 'the regexp attempt costs one (failed) decryption');
    ok(!exists $cfg->{environments}{u1}{_crypt}{expect},
        'the deletion still clears the marker the failed decryption kept');
    is($cfg->{environments}{u1}{expect}[0]{send}, 'nothex',
        'the value is untouched by the plan');
}

{
    # The central invariant end to end: a literal bulk overwrite leaves the
    # NEW value unmarked (pending -> encrypted at save time) while every
    # untouched secret keeps its marked ciphertext.  The new value is
    # hex-like on purpose: a marker surviving the overwrite would make
    # _needs_cipher() skip the field at save time (plaintext on disk) and
    # the pending_count assertion below would then return 0 instead of 1.
    my $cfg = bulk_cfg();
    my $hexlike = 'aabbccdd' x 12;
    my $list = { pass => list_entry(change => 1, value => $hexlike) };
    my $self = bulk_self($cfg);
    run_plan($self, ['u1'], $list, 0);
    PACUtils::_substCFG($cfg->{environments}{u1}, $list);

    is($cfg->{environments}{u1}{pass}, $hexlike,
        '_substCFG writes the new literal pass');
    ok(!exists $cfg->{environments}{u1}{_crypt}{pass},
        'no marker survives on the overwritten field');
    is(PACCryptStore::pending_count($cfg), 1,
        'exactly the new pass is pending (the rest stay marked ciphertext)');
    is($cfg->{environments}{u1}{_crypt}{passphrase}, 1,
        'the untouched passphrase stays marked');
}

done_testing();