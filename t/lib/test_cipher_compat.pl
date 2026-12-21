#!/usr/bin/perl
#
# Compatibility tests between the legacy crypto path (PACUtils' $CIPHER,
# i.e. _cipherCFG/_decipherCFG) and PACCryptStore.
#
# Both paths must use the same key and migration mode, otherwise configs
# written by one would be unreadable by the other.  Byte-identical
# ciphertexts are impossible to compare (the salt is random per field), so
# the tests compare plaintexts recovered through the opposite path:
#   - legacy-encrypted ciphertext -> PACCryptStore decryption;
#   - PACCryptStore-encrypted ciphertext -> legacy-style decryption.
#
# This guards against configuration drift (key, -migration, salt handling)
# if either path is ever changed.
#
# NOTE on the expect/variables asymmetry: those fields are encrypted with
# encode('UTF-8', $v) but decrypted WITHOUT the matching decode, so a value
# that has already been deciphered (raw UTF-8 bytes) gets double-encoded when
# re-encrypted.  That is a pre-existing legacy quirk, reproduced on purpose.
# To keep this test about crypto compatibility (not about that quirk), the
# "store -> legacy" direction starts from fresh plaintext character strings,
# exactly like a user typing a password into a blank field.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use lib File::Spec->catdir($Bin, '..', '..', 'lib');
use Test::More;
use Encode qw(encode decode);

use PACCryptoCompat;
use PACCryptStore qw(
    looks_cipher mark_all pending_count cipher_pending strip
    decrypt_env decrypt_all
);

# Exactly how PACUtils.pm configures $CIPHER (line 827 + 3668-3669).
my $LEGACY_KEY = 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)';
my $legacy = PACCryptoCompat->new(-key => $LEGACY_KEY, -migration => 1)
    or die "cannot init legacy cipher";
$legacy->salt(pack('Q', '12345678')) unless $legacy->salt();

# Legacy-style helpers, mirroring _cipherCFG/_decipherCFG byte for byte.
sub legacy_enc {
    my ($plain) = @_;
    return $legacy->encrypt_hex(encode('UTF-8', $plain));
}
sub legacy_dec_decoded {
    my ($v) = @_;
    return decode('UTF-8', $legacy->decrypt_hex($v));
}
sub legacy_dec_raw {
    my ($v) = @_;
    return $legacy->decrypt_hex(encode('UTF-8', $v));
}

# ---------------------------------------------------------------------------
# Direction 1: legacy ciphertext -> PACCryptStore
# ---------------------------------------------------------------------------

my $cfg = {
    defaults => {
        'sudo password'    => legacy_enc('sudo-пароль'),
        'keepass'          => { password => legacy_enc('мастер-пароль') },
        'global variables' => {
            var1 => { hidden => '1', value => legacy_enc('глобал') },
        },
    },
    environments => {
        uuid1 => {
            name       => 'Conn1',
            pass       => legacy_enc('пароль'),
            passphrase => legacy_enc('фраза'),
            expect     => [ { hidden => '1', send => legacy_enc('секрет') } ],
            variables  => [ { hide => '1', txt => legacy_enc('локал') } ],
        },
    },
};

is(mark_all($cfg), 7, 'PACCryptStore marks all 7 legacy-encrypted fields');
ok(looks_cipher($cfg->{environments}{uuid1}{pass}),
    'legacy ciphertext passes the looks_cipher heuristic');

decrypt_all($cfg);
is($cfg->{defaults}{'sudo password'}, 'sudo-пароль', 'sudo via PACCryptStore');
is($cfg->{defaults}{keepass}{password}, 'мастер-пароль', 'keepass via PACCryptStore');
is($cfg->{defaults}{'global variables'}{var1}{value}, 'глобал', 'global variable via PACCryptStore');
is($cfg->{environments}{uuid1}{pass}, 'пароль', 'pass via PACCryptStore');
is($cfg->{environments}{uuid1}{passphrase}, 'фраза', 'passphrase via PACCryptStore');
is($cfg->{environments}{uuid1}{expect}[0]{send}, encode('UTF-8', 'секрет'),
    'expect send via PACCryptStore (raw, legacy asymmetry)');
is($cfg->{environments}{uuid1}{variables}[0]{txt}, encode('UTF-8', 'локал'),
    'variables txt via PACCryptStore (raw, legacy asymmetry)');

# ---------------------------------------------------------------------------
# Direction 2: PACCryptStore ciphertext -> legacy-style decryption
# Started from fresh plaintext (a user typing into blank fields), so the
# expect/variables double-encoding quirk does not interfere.
# ---------------------------------------------------------------------------

my $fresh = {
    defaults => {
        'sudo password'    => 'sudo-пароль',
        'keepass'          => { password => 'мастер-пароль' },
        'global variables' => {
            var1 => { hidden => '1', value => 'глобал' },
        },
    },
    environments => {
        uuid1 => {
            name       => 'Conn1',
            pass       => 'пароль',
            passphrase => 'фраза',
            expect     => [ { hidden => '1', send => 'секрет' } ],
            variables  => [ { hide => '1', txt => 'локал' } ],
        },
    },
};

my $enc = cipher_pending($fresh);
is($enc, 7, 'cipher_pending encrypted all 7 plaintext fields');
is(pending_count($fresh), 0, 'nothing pending after cipher_pending');

# The decoded fields must be readable with the exact legacy decode call.
is(legacy_dec_decoded($fresh->{defaults}{'sudo password'}), 'sudo-пароль',
    'sudo readable by legacy decrypt');
is(legacy_dec_decoded($fresh->{defaults}{keepass}{password}), 'мастер-пароль',
    'keepass readable by legacy decrypt');
is(legacy_dec_decoded($fresh->{defaults}{'global variables'}{var1}{value}), 'глобал',
    'global variable readable by legacy decrypt');
is(legacy_dec_decoded($fresh->{environments}{uuid1}{pass}), 'пароль',
    'pass readable by legacy decrypt');
is(legacy_dec_decoded($fresh->{environments}{uuid1}{passphrase}), 'фраза',
    'passphrase readable by legacy decrypt');
# The raw fields come back as the UTF-8 bytes that were encrypted.
is(legacy_dec_raw($fresh->{environments}{uuid1}{expect}[0]{send}),
    encode('UTF-8', 'секрет'),
    'expect send readable by legacy raw decrypt');
is(legacy_dec_raw($fresh->{environments}{uuid1}{variables}[0]{txt}),
    encode('UTF-8', 'локал'),
    'variables txt readable by legacy raw decrypt');

# ---------------------------------------------------------------------------
# Direction 3: the new save sequence (cipher_pending -> strip -> mark_all)
# keeps the on-disk ciphertext legacy-decryptable and restores the invariant.
# ---------------------------------------------------------------------------

cipher_pending($fresh);          # no-op: everything already marked
strip($fresh);
mark_all($fresh);
is(legacy_dec_decoded($fresh->{environments}{uuid1}{pass}), 'пароль',
    'pass still legacy-readable after strip+mark_all cycle');
ok(exists $fresh->{environments}{uuid1}{_crypt}{pass},
    'mark_all restored the marker after strip (invariant kept)');

done_testing();
