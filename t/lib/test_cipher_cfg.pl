#!/usr/bin/perl
#
# Contract tests for the lazy-crypt rewiring of PACUtils::_cipherCFG /
# _decipherCFG / _decipherDefaults (stage K2.1).
#
# These exercise the PACUtils adapters themselves (not PACCryptStore in
# isolation), covering the two worlds the adapters must serve:
#   - the classic eager world: a fully plaintext configuration is encrypted
#     wholesale by _cipherCFG and restored by _decipherCFG (round trip);
#   - the lazy world: a marked ciphertext configuration is preserved by
#     _cipherCFG (no double encryption) and stripped of markers;
#   - the single-uuid contract of _decipherCFG($cfg, $uuid);
#   - the failure mode: an undecryptable field keeps its ciphertext and logs
#     an ERROR instead of being wiped to ''.
#
# NOTE: loading PACUtils pulls in Gtk3, so this test needs a display (run it
# like the other PACUtils tests under DISPLAY=:0).

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use Storable qw(dclone);
use Encode qw(encode);

use PACCryptoCompat;
use PACCryptStore qw(mark_all);
use PACUtils;

my $cipher = PACCryptoCompat->new(
    -key       => 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)',
    -migration => 1,
) or die "cannot init cipher";
$cipher->salt(pack('Q', '12345678')) unless $cipher->salt();

sub enc {
    my ($plain) = @_;
    return $cipher->encrypt_hex(encode('UTF-8', $plain));
}

# A configuration whose secret fields are already ciphertext (as they sit on
# disk).  Callers mark_all() it to simulate the lazy-load state.
sub cipher_cfg {
    return {
        defaults => {
            'sudo password'    => enc('sudo-p'),
            'keepass'          => { password => enc('kp-p') },
            'global variables' => {
                g1 => { hidden => '1', value => enc('g-val') },
            },
        },
        environments => {
            u1 => {
                name => 'C1', pass => enc('p1'), passphrase => enc('ph1'),
                expect    => [ { hidden => '1', send => enc('s1') } ],
                variables => [ { hide => '1', txt => enc('v1') } ],
            },
            u2 => {
                name => 'C2', pass => enc('p2'), passphrase => '',
                expect => [], variables => [],
            },
        },
    };
}

# ---------------------------------------------------------------------------
# Eager world: plaintext -> _cipherCFG -> _decipherCFG round trip
# ---------------------------------------------------------------------------

subtest 'plaintext round trip through cipher+decipher' => sub {
    my $cfg = {
        defaults => {
            'sudo password'    => 'sudo-p',
            'keepass'          => { password => 'kp-p' },
            'global variables' => {
                g1 => { hidden => '1', value => 'g-val' },
                g2 => { hidden => '0', value => 'plain-g' },
            },
        },
        environments => {
            u1 => {
                name => 'C1', pass => 'p1', passphrase => 'ph1',
                expect    => [ { hidden => '1', send => 's1' } ],
                variables => [ { hide => '1', txt => 'v1' } ],
            },
        },
    };

    is(PACUtils::_cipherCFG($cfg), 1, '_cipherCFG returns 1');
    ok(PACCryptStore::looks_cipher($cfg->{environments}{u1}{pass}),
        'pass encrypted by _cipherCFG');
    ok(!exists $cfg->{environments}{u1}{_crypt},
        '_cipherCFG leaves no markers behind');

    is(PACUtils::_decipherCFG($cfg), 1, '_decipherCFG returns 1');
    is($cfg->{environments}{u1}{pass}, 'p1', 'pass round-trips');
    is($cfg->{environments}{u1}{passphrase}, 'ph1', 'passphrase round-trips');
    is($cfg->{defaults}{'sudo password'}, 'sudo-p', 'sudo round-trips');
    is($cfg->{defaults}{keepass}{password}, 'kp-p', 'keepass round-trips');
    is($cfg->{defaults}{'global variables'}{g1}{value}, 'g-val', 'global variable round-trips');
    is($cfg->{defaults}{'global variables'}{g2}{value}, 'plain-g', 'visible global variable untouched');
    is($cfg->{environments}{u1}{expect}[0]{send}, encode('UTF-8', 's1'),
        'expect send round-trips (raw, legacy asymmetry)');
    is($cfg->{environments}{u1}{variables}[0]{txt}, encode('UTF-8', 'v1'),
        'variables txt round-trips (raw, legacy asymmetry)');
};

# ---------------------------------------------------------------------------
# Lazy world: marked ciphertext is preserved by _cipherCFG, markers stripped
# ---------------------------------------------------------------------------

subtest 'marked ciphertext preserved and stripped by _cipherCFG' => sub {
    my $cfg = cipher_cfg();
    mark_all($cfg);
    my $u1_pass_before = $cfg->{environments}{u1}{pass};

    is(PACUtils::_cipherCFG($cfg), 1, '_cipherCFG returns 1');
    is($cfg->{environments}{u1}{pass}, $u1_pass_before,
        'marked ciphertext not re-encrypted (no double encryption)');
    ok(!exists $cfg->{environments}{u1}{_crypt}, 'env markers stripped');
    ok(!exists $cfg->{defaults}{_crypt}, 'defaults markers stripped');

    # The preserved ciphertext must still be readable.
    my $cfg2 = cipher_cfg();
    mark_all($cfg2);
    PACUtils::_decipherCFG($cfg2);
    is($cfg2->{environments}{u1}{pass}, 'p1', 'preserved ciphertext still decrypts');
};

# ---------------------------------------------------------------------------
# Single-uuid contract: only that uuid + defaults sudo/keepass are decrypted
# ---------------------------------------------------------------------------

subtest '_decipherCFG single-uuid scope' => sub {
    my $cfg = cipher_cfg();
    mark_all($cfg);
    my $u2_pass_before = $cfg->{environments}{u2}{pass};
    my $g1_before      = $cfg->{defaults}{'global variables'}{g1}{value};

    is(PACUtils::_decipherCFG($cfg, 'u1'), 1, '_decipherCFG(u1) returns 1');
    is($cfg->{environments}{u1}{pass}, 'p1', 'u1 pass decrypted');
    is($cfg->{environments}{u1}{passphrase}, 'ph1', 'u1 passphrase decrypted');
    is($cfg->{defaults}{'sudo password'}, 'sudo-p', 'defaults sudo decrypted');
    is($cfg->{defaults}{keepass}{password}, 'kp-p', 'defaults keepass decrypted');
    is($cfg->{environments}{u2}{pass}, $u2_pass_before,
        'other uuid left encrypted');
    is($cfg->{defaults}{'global variables'}{g1}{value}, $g1_before,
        'global variables left encrypted in single-uuid mode');
};

# ---------------------------------------------------------------------------
# Full decipher decrypts everything, including global variables
# ---------------------------------------------------------------------------

subtest '_decipherCFG full scope' => sub {
    my $cfg = cipher_cfg();
    mark_all($cfg);

    PACUtils::_decipherCFG($cfg);
    is($cfg->{environments}{u1}{pass}, 'p1', 'u1 pass decrypted');
    is($cfg->{environments}{u2}{pass}, 'p2', 'u2 pass decrypted');
    is($cfg->{defaults}{'global variables'}{g1}{value}, 'g-val',
        'global variable decrypted on full decipher');
    is($cfg->{defaults}{'sudo password'}, 'sudo-p', 'sudo decrypted');
};

# ---------------------------------------------------------------------------
# _decipherDefaults: sudo + keepass only
# ---------------------------------------------------------------------------

subtest '_decipherDefaults scope' => sub {
    my $cfg = cipher_cfg();
    my $u1_pass_before = $cfg->{environments}{u1}{pass};
    my $g1_before      = $cfg->{defaults}{'global variables'}{g1}{value};
    mark_all($cfg);

    is(PACUtils::_decipherDefaults($cfg), 1, '_decipherDefaults returns 1');
    is($cfg->{defaults}{'sudo password'}, 'sudo-p', 'sudo decrypted');
    is($cfg->{defaults}{keepass}{password}, 'kp-p', 'keepass decrypted');
    is($cfg->{defaults}{'global variables'}{g1}{value}, $g1_before,
        'global variables not decrypted by _decipherDefaults');
    is($cfg->{environments}{u1}{pass}, $u1_pass_before,
        'environments untouched by _decipherDefaults');
};

# ---------------------------------------------------------------------------
# Failure mode: undecryptable field keeps ciphertext + logs ERROR
# ---------------------------------------------------------------------------

subtest 'failed decryption keeps ciphertext and logs ERROR' => sub {
    my $bad = 'de' x 20;    # valid hex, above the floor, but not a ciphertext
    my $cfg = {
        defaults => {
            'sudo password' => '', 'keepass' => undef, 'global variables' => {},
        },
        environments => {
            u1 => {
                name => 'C1', pass => $bad, passphrase => '',
                expect => [], variables => [],
                _crypt => { pass => 1 },
            },
        },
    };

    my $stderr = '';
    {
        local *STDERR;
        open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
        PACUtils::_decipherCFG($cfg, 'u1');
    }
    is($cfg->{environments}{u1}{pass}, $bad, 'failed decrypt keeps the ciphertext');
    like($stderr, qr/ERROR: could not decrypt 'environments\/u1\/pass'/,
        'ERROR logged on failed decrypt');
};

# ---------------------------------------------------------------------------
# Failure mode (encryption): _cipherCFG returns 0 when a secret field cannot
# be encrypted, so the caller cancels the write instead of storing plaintext.
# The failed field stays plaintext with no marker; the healthy fields are
# still encrypted and every _crypt marker is stripped (strip() only removes
# markers, so it leaves the plaintext failures untouched).
# ---------------------------------------------------------------------------

subtest '_cipherCFG returns 0 and keeps plaintext when encryption fails' => sub {
    my $cfg = {
        defaults => {
            'sudo password'    => 'sudo-p',
            'keepass'          => { password => 'kp-p' },
            'global variables' => {},
        },
        environments => {
            u1 => {
                name => 'C1', pass => 'p1', passphrase => 'ph1',
                expect => [], variables => [],
            },
        },
    };

    my $enc;
    {
        no warnings 'redefine';
        local *PACCryptStore::_encrypt = sub {
            my ($v, $cipher) = @_;
            return undef if $v eq 'p1';    # only this one field fails
            return $cipher->encrypt_hex(encode('UTF-8', $v));
        };
        $enc = PACUtils::_cipherCFG($cfg);
    }

    is($enc, 0, '_cipherCFG returns 0 when a field fails to encrypt');
    is(PACCryptStore::cipher_error_count(), 1, 'the single failure is counted');

    # The failed field stays plaintext and gets no marker.
    is($cfg->{environments}{u1}{pass}, 'p1', 'failed field stays plaintext');

    # The healthy fields are still encrypted (ciphertext, not plaintext).
    ok(PACCryptStore::looks_cipher($cfg->{defaults}{'sudo password'}),
        'healthy sudo password still encrypted');
    ok(PACCryptStore::looks_cipher($cfg->{environments}{u1}{passphrase}),
        'healthy passphrase still encrypted');
    ok(PACCryptStore::looks_cipher($cfg->{defaults}{keepass}{password}),
        'healthy keepass password still encrypted');

    # strip() ran: no _crypt markers anywhere in the structure that would go
    # to disk, even though one field is still plaintext.
    ok(!exists $cfg->{environments}{u1}{_crypt}, 'no env markers left after strip');
    ok(!exists $cfg->{defaults}{_crypt}, 'no defaults markers left after strip');
};

done_testing();
