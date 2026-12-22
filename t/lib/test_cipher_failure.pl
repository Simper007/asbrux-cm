#!/usr/bin/perl
#
# Failure-path tests for the lazy-crypt store (PACCryptStore): when
# _encrypt() fails, cipher_pending() must COUNT the failure so callers can
# cancel the disk write instead of storing plaintext (crypt review finding
# #1, batch 1).  Covered here:
#   - an all-fail attempt counts every pending field and leaves all values
#     as plaintext WITHOUT markers (retry-safe by construction);
#   - a partial fail isolates the broken field (the rest encrypt normally);
#   - a retry with a healthy cipher re-encrypts exactly the failed fields
#     and resets the counter;
#   - every cipher_pending() call starts from a clean counter (each call is
#     an independent attempt), including the early-return paths;
#   - a nested cipher_pending() (the cipher path re-entering mid-attempt) gets
#     its own counter slot and cannot reset the outer attempt's tally;
#   - the progress contract is unchanged: the final 100% tick still fires
#     even when every field failed.
#
# The save-side reaction (PACUtils::_cipherCFG returning 0, PACMain
# cancelling the write) is covered by test_cipher_cfg.pl and
# test_save_config_atomic.pl / test_save_cipher_failure.pl.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use lib File::Spec->catdir($Bin, '..', '..', 'lib');
use Test::More;
use Encode qw(encode);

use PACCryptStore qw(
    looks_cipher pending_count cipher_pending cipher_error_count
    decrypt_env decrypt_defaults decrypt_global_variables
);

# Seven plaintext secret fields: sudo password, keepass password, one hidden
# global variable, and one connection's pass/passphrase/expect/variables.
sub make_cfg {
    return {
        defaults => {
            'sudo password' => 'sudo-plain',
            'keepass'       => { password => 'kp-plain' },
            'global variables' => {
                var1 => { hidden => '1', value => 'gv-plain' },
            },
        },
        environments => {
            uuid1 => {
                name       => 'Conn1',
                pass       => 'pass-plain',
                passphrase => 'phrase-plain',
                expect     => [ { hidden => '1', send => 'expect-plain', expect => 'password:' } ],
                variables  => [ { hide => '1', txt => 'var-plain' } ],
            },
        },
    };
}

# Returns the accumulator ref (never bare void): callers deref the result
# under `use strict`, where @{ undef } is fatal.  A bare `return;` here would
# hand back undef and blow up the scalar @{...} at the call site.
sub find_crypt_keys {
    my ($node, $hits) = @_;
    return $hits unless ref $node;
    if (ref $node eq 'HASH') {
        push @$hits, 1 if exists $node->{_crypt};
        find_crypt_keys($_, $hits) for values %$node;
    } elsif (ref $node eq 'ARRAY') {
        find_crypt_keys($_, $hits) for @$node;
    }
    return $hits;
}

# ---------------------------------------------------------------------------
# Every field fails: all counted, nothing encrypted, no markers, progress
# contract intact (single final 100% tick).
# ---------------------------------------------------------------------------

my $cfg = make_cfg();
is(pending_count($cfg), 7, 'fixture has 7 pending secret fields');

my @ticks;
{
    no warnings 'redefine';
    local *PACCryptStore::_encrypt = sub { return undef; };
    my $enc = cipher_pending($cfg,
        progress => sub { push @ticks, "$_[0]/$_[1]"; });
    is($enc, 0, 'cipher_pending encrypted nothing when every field fails');
    is(cipher_error_count(), 7, 'all 7 failures counted');
}
is($cfg->{defaults}{'sudo password'}, 'sudo-plain', 'failed sudo password kept');
is($cfg->{defaults}{keepass}{password}, 'kp-plain', 'failed keepass password kept');
is($cfg->{defaults}{'global variables'}{var1}{value}, 'gv-plain', 'failed GV kept');
is($cfg->{environments}{uuid1}{pass}, 'pass-plain', 'failed pass kept');
is($cfg->{environments}{uuid1}{passphrase}, 'phrase-plain', 'failed passphrase kept');
is($cfg->{environments}{uuid1}{expect}[0]{send}, 'expect-plain', 'failed expect send kept');
is($cfg->{environments}{uuid1}{variables}[0]{txt}, 'var-plain', 'failed variables txt kept');
is(scalar @{ find_crypt_keys($cfg, []) }, 0, 'no _crypt markers set on failures');
is(pending_count($cfg), 7, 'failed fields stay pending (retry-safe by construction)');
is(scalar @ticks, 1, 'progress got exactly one tick');
is($ticks[0], '7/7', 'the final tick is the unconditional 100% call');

# ---------------------------------------------------------------------------
# The counter resets on entry: each call is an independent attempt, even the
# early-return paths.
# ---------------------------------------------------------------------------

is(cipher_pending({}), 0, 'cipher_pending on an empty cfg is a no-op');
is(cipher_error_count(), 0, 'counter reset on entry even without a HASH cfg');
is(cipher_pending(undef), 0, 'cipher_pending on undef is a no-op');
is(cipher_error_count(), 0, 'counter reset on entry for undef too');

# ---------------------------------------------------------------------------
# Partial failure: one field fails, the rest encrypt and get markers.
# ---------------------------------------------------------------------------

my $cfg2 = make_cfg();
{
    no warnings 'redefine';
    local *PACCryptStore::_encrypt = sub {
        my ($v, $cipher) = @_;
        return undef if $v eq 'pass-plain';
        return $cipher->encrypt_hex(encode('UTF-8', $v));
    };
    my $enc = cipher_pending($cfg2);
    is($enc, 6, 'the 6 healthy fields encrypted');
    is(cipher_error_count(), 1, 'the single failure counted');
}
is($cfg2->{environments}{uuid1}{pass}, 'pass-plain', 'broken field stays plaintext');
ok(!exists $cfg2->{environments}{uuid1}{_crypt}{pass}, 'broken field gets no marker');
ok(looks_cipher($cfg2->{environments}{uuid1}{passphrase}), 'healthy passphrase is ciphertext');
is($cfg2->{environments}{uuid1}{_crypt}{passphrase}, 1, 'healthy passphrase marked');
ok(looks_cipher($cfg2->{defaults}{'sudo password'}), 'sudo password is ciphertext');
is($cfg2->{defaults}{_crypt}{'sudo password'}, 1, 'sudo password marked');
ok(looks_cipher($cfg2->{defaults}{keepass}{password}), 'keepass password is ciphertext');
is($cfg2->{defaults}{_crypt}{'keepass password'}, 1, 'keepass password marked');
ok(looks_cipher($cfg2->{defaults}{'global variables'}{var1}{value}), 'GV is ciphertext');
is($cfg2->{defaults}{_crypt}{'global variables'}{var1}, 1, 'GV marked');
ok(looks_cipher($cfg2->{environments}{uuid1}{expect}[0]{send}), 'expect send is ciphertext');
is($cfg2->{environments}{uuid1}{_crypt}{expect}{0}, 1, 'expect send marked');
ok(looks_cipher($cfg2->{environments}{uuid1}{variables}[0]{txt}), 'variables txt is ciphertext');
is($cfg2->{environments}{uuid1}{_crypt}{variables}{0}, 1, 'variables txt marked');
is(pending_count($cfg2), 1, 'only the broken field is still pending');

# ---------------------------------------------------------------------------
# Retry with the real cipher: the broken field re-encrypts, the counter ends
# at 0 and the whole cfg round-trips.
# ---------------------------------------------------------------------------

my $enc_retry = cipher_pending($cfg2);
is($enc_retry, 1, 'retry encrypted exactly the 1 broken field');
is(cipher_error_count(), 0, 'counter is 0 after a clean attempt');
ok(looks_cipher($cfg2->{environments}{uuid1}{pass}), 'broken pass is ciphertext now');
is($cfg2->{environments}{uuid1}{_crypt}{pass}, 1, 'broken pass marked on retry');
is(pending_count($cfg2), 0, 'nothing pending after the retry');

decrypt_env($cfg2, 'uuid1');
is($cfg2->{environments}{uuid1}{pass}, 'pass-plain', 'retried pass round-trips');
is($cfg2->{environments}{uuid1}{passphrase}, 'phrase-plain', 'passphrase round-trips');
decrypt_defaults($cfg2);
decrypt_global_variables($cfg2);
my $d = $cfg2->{defaults};
is($d->{'sudo password'}, 'sudo-plain', 'sudo password round-trips');
is($d->{keepass}{password}, 'kp-plain', 'keepass password round-trips');
is($d->{'global variables'}{var1}{value}, 'gv-plain', 'GV round-trips');

# ---------------------------------------------------------------------------
# Re-entrancy: a nested cipher_pending() - the cipher path re-entering while an
# outer attempt is mid-flight, the way a nested save would - gets its own
# counter slot, so it cannot reset the outer attempt's tally.  The outer
# caller's cipher_error_count() still reports its own failures.
# ---------------------------------------------------------------------------

my $cfg_outer = make_cfg();
my $cfg_inner = make_cfg();
{
    no warnings 'redefine';
    my $nested = 0;
    local *PACCryptStore::_encrypt = sub {
        my ($v, $cipher) = @_;
        # The outer attempt's first field re-enters the cipher path with a
        # second, all-failing config; the nested call's own fields must not
        # recurse further.
        if (!$nested++) {
            cipher_pending($cfg_inner);
        }
        return undef;    # every field fails, outer and nested alike
    };
    my $enc = cipher_pending($cfg_outer);
    is($enc, 0, 'the outer attempt encrypted nothing');
    is(cipher_error_count(), 7,
        'the outer count survives the nested call (its slot was handed back)');
}
is(pending_count($cfg_outer), 7, 'outer fields stay pending after the nested call');
is(pending_count($cfg_inner), 7, 'nested fields stay pending too');

done_testing();
