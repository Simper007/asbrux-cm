#!/usr/bin/perl
#
# Headless tests for the lazy-crypt store (PACCryptStore).
#
# The module must keep the legacy PACUtils::_cipherCFG/_decipherCFG semantics
# byte for byte while tracking which secret fields are still ciphertext, so
# the expensive PBKDF2 work only happens on demand.  These tests cover:
#   - marking without any crypto (mark_all is content-driven);
#   - cipher_pending is a no-op on a fully marked configuration;
#   - decrypt_env() touches one connection only;
#   - mixed states (one env decrypted+edited, others still encrypted);
#   - plaintext values get encrypted on save, ciphertexts never twice;
#   - strip() removes every marker before anything reaches disk;
#   - a failed decryption keeps the ciphertext + marker and logs ERROR;
#   - legacy junk keys (HASH...) and group records are handled exactly like
#     the legacy _cipherCFG (deleted / stray pass removed, no crypto);
#   - load/save cycles stay stable for the decoded fields (cyrillic included).
#
# NOTE: 'expect'->send and 'variables'->txt are decrypted WITHOUT the matching
# UTF-8 decode (a pre-existing asymmetry in _decipherCFG that PACCryptStore
# reproduces on purpose).  Re-encrypting such a value a second time would
# double-encode it, so multi-cycle stability is only asserted for the decoded
# fields (pass/passphrase/sudo password/keepass/global variables).

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use lib File::Spec->catdir($Bin, '..', '..', 'lib');
use Test::More;
use Storable qw(dclone);
use Encode qw(encode decode);

use PACCryptoCompat;
use PACCryptStore qw(
    looks_cipher mark_all mark_env pending_count cipher_pending strip
    has_markers
    decrypt_env decrypt_defaults decrypt_global_variables decrypt_all
    clear_env_markers
);

my $KEY = 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)';
my $cipher = PACCryptoCompat->new(-key => $KEY, -migration => 1);
$cipher->salt(pack('Q', '12345678')) unless $cipher->salt();

sub enc {
    my ($plain) = @_;
    return $cipher->encrypt_hex(encode('UTF-8', $plain));
}

sub make_cfg {
    return {
        defaults => {
            'sudo password' => enc('sudo-пароль'),
            'keepass'       => { password => enc('мастер-пароль') },
            'global variables' => {
                var1 => { hidden => '1', value => enc('глобал-значение') },
                var2 => { hidden => '0', value => 'plain-global' },
            },
        },
        environments => {
            uuid1 => {
                name       => 'Conn1',
                pass       => enc('пароль1'),
                passphrase => enc('фраза1'),
                expect     => [ { hidden => '1', send => enc('секрет1'), expect => 'password:' } ],
                variables  => [ { hide => '1', txt => enc('локал1') } ],
            },
            uuid2 => {
                name       => 'Conn2',
                pass       => enc('пароль2'),
                passphrase => '',
                expect     => [],
                variables  => [],
            },
        },
    };
}

# ---------------------------------------------------------------------------
# looks_cipher
# ---------------------------------------------------------------------------

ok(looks_cipher(enc('abc')), 'encrypt_hex output looks like ciphertext');
ok(!looks_cipher(''), 'empty string is not ciphertext');
ok(!looks_cipher('plain-password'), 'plaintext is not ciphertext');
ok(!looks_cipher('deadbeef'), 'short hex below the floor is not ciphertext');
ok(!looks_cipher('a' x 14), '14-char hex below the 16 floor is not ciphertext');
ok(looks_cipher('a' x 16), '16-char hex meets the floor (legacy Blowfish block size)');
ok(!looks_cipher('z' x 40), 'non-hex 40 chars is not ciphertext');
ok(!looks_cipher('abc'), 'odd-length hex is not ciphertext');

# ---------------------------------------------------------------------------
# mark_all: content-driven, no crypto, clears stale markers
# ---------------------------------------------------------------------------

my $cfg = make_cfg();
my $before = dclone($cfg);

my $marked = mark_all($cfg);
is($marked, 8, 'mark_all tagged exactly the 8 secret fields');
is($cfg->{environments}{uuid1}{_crypt}{pass}, 1, 'uuid1 pass marked');
is($cfg->{environments}{uuid1}{_crypt}{passphrase}, 1, 'uuid1 passphrase marked');
is($cfg->{environments}{uuid1}{_crypt}{expect}{0}, 1, 'uuid1 expect[0] marked');
is($cfg->{environments}{uuid1}{_crypt}{variables}{0}, 1, 'uuid1 variables[0] marked');
is($cfg->{environments}{uuid2}{_crypt}{pass}, 1, 'uuid2 pass marked');
ok(!exists $cfg->{environments}{uuid2}{_crypt}{passphrase}, 'empty passphrase not marked');
is($cfg->{defaults}{_crypt}{'sudo password'}, 1, 'sudo password marked');
is($cfg->{defaults}{_crypt}{'keepass password'}, 1, 'keepass password marked');
is($cfg->{defaults}{_crypt}{'global variables'}{var1}, 1, 'hidden global variable marked');
ok(!exists $cfg->{defaults}{_crypt}{'global variables'}{var2}, 'visible global variable not marked');
is_deeply($cfg->{environments}{uuid1}{pass}, $before->{environments}{uuid1}{pass},
    'mark_all did not touch the values');

# stale marker on a field whose value is now plaintext is cleared
$cfg->{environments}{uuid2}{pass} = 'plain-now';
mark_all($cfg);
ok(!exists $cfg->{environments}{uuid2}{_crypt}{pass}, 'stale marker cleared on plaintext value');
$cfg->{environments}{uuid2}{pass} = $before->{environments}{uuid2}{pass};
mark_all($cfg);
is($cfg->{environments}{uuid2}{_crypt}{pass}, 1, 'marker re-applied to ciphertext value');

# ---------------------------------------------------------------------------
# cipher_pending is a no-op on a fully marked configuration
# ---------------------------------------------------------------------------

my $snapshot = dclone($cfg);
my $encrypted = cipher_pending($cfg);
is($encrypted, 0, 'cipher_pending encrypted nothing on a marked config');
is($cfg->{environments}{uuid1}{pass}, $snapshot->{environments}{uuid1}{pass},
    'ciphertext untouched by cipher_pending');
is($cfg->{defaults}{'sudo password'}, $snapshot->{defaults}{'sudo password'},
    'sudo password untouched by cipher_pending');

# ---------------------------------------------------------------------------
# pending_count
# ---------------------------------------------------------------------------

is(pending_count($cfg), 0, 'nothing pending after mark_all');
decrypt_env($cfg, 'uuid1');
is(pending_count($cfg), 4, 'uuid1 decrypted fields are pending (pass, passphrase, expect, variables)');

# ---------------------------------------------------------------------------
# decrypt_env touches one connection only
# ---------------------------------------------------------------------------

is($cfg->{environments}{uuid1}{pass}, 'пароль1', 'uuid1 pass decrypted');
is($cfg->{environments}{uuid1}{passphrase}, 'фраза1', 'uuid1 passphrase decrypted');
is($cfg->{environments}{uuid1}{expect}[0]{send}, encode('UTF-8', 'секрет1'),
    'uuid1 expect send decrypted (raw bytes, legacy asymmetry)');
is($cfg->{environments}{uuid1}{variables}[0]{txt}, encode('UTF-8', 'локал1'),
    'uuid1 variables txt decrypted (raw bytes, legacy asymmetry)');
ok(!exists $cfg->{environments}{uuid1}{_crypt}, 'uuid1 markers cleared');
is($cfg->{environments}{uuid2}{pass}, $snapshot->{environments}{uuid2}{pass},
    'uuid2 pass still ciphertext');
is($cfg->{environments}{uuid2}{_crypt}{pass}, 1, 'uuid2 markers intact');

# ---------------------------------------------------------------------------
# mixed state: cipher_pending re-encrypts only the decrypted/edited env,
# the untouched env stays byte-identical
# ---------------------------------------------------------------------------

$cfg->{environments}{uuid1}{pass} = 'новый-пароль';
my $uuid2_before = dclone($cfg->{environments}{uuid2});
my $n = cipher_pending($cfg);
is($n, 4, 'cipher_pending encrypted the 4 pending uuid1 fields');
is_deeply($cfg->{environments}{uuid2}, $uuid2_before, 'uuid2 byte-identical after cipher_pending');
ok(looks_cipher($cfg->{environments}{uuid1}{pass}), 'edited pass is ciphertext again');

decrypt_all($cfg);
is($cfg->{environments}{uuid1}{pass}, 'новый-пароль', 'edited pass round-trips');
is($cfg->{environments}{uuid2}{pass}, 'пароль2', 'uuid2 pass round-trips');
is($cfg->{environments}{uuid2}{passphrase}, '', 'empty passphrase stays empty');
is($cfg->{defaults}{'sudo password'}, 'sudo-пароль', 'sudo password round-trips');
is($cfg->{defaults}{keepass}{password}, 'мастер-пароль', 'keepass password round-trips');
is($cfg->{defaults}{'global variables'}{var1}{value}, 'глобал-значение', 'hidden global variable round-trips');
is($cfg->{defaults}{'global variables'}{var2}{value}, 'plain-global', 'visible global variable untouched');

# ---------------------------------------------------------------------------
# plaintext values (no marker) get encrypted on save
# ---------------------------------------------------------------------------

$cfg->{environments}{uuid3} = {
    name => 'Conn3',
    pass => 'plain-pass-3',
    passphrase => '',
    expect => [],
    variables => [],
};
mark_env($cfg, 'uuid3');
ok(!exists $cfg->{environments}{uuid3}{_crypt}, 'plaintext pass not marked by mark_env');
# Everything is plaintext again after the decrypt_all above, so the whole
# pending set (uuid3 included) gets encrypted here.
my $pending = pending_count($cfg);
ok($pending >= 1, 'uuid3 plaintext pass is part of the pending set');
my $enc3 = cipher_pending($cfg);
is($enc3, $pending, 'cipher_pending encrypted exactly the pending fields');
ok(looks_cipher($cfg->{environments}{uuid3}{pass}), 'plaintext pass became ciphertext');
decrypt_env($cfg, 'uuid3');
is($cfg->{environments}{uuid3}{pass}, 'plain-pass-3', 'plaintext pass round-trips through save');

# ---------------------------------------------------------------------------
# strip removes every marker before disk write
# ---------------------------------------------------------------------------

cipher_pending($cfg);
strip($cfg);

sub find_crypt_keys {
    my ($node, $hits) = @_;
    return unless ref $node;
    if (ref $node eq 'HASH') {
        push @$hits, 1 if exists $node->{_crypt};
        find_crypt_keys($_, $hits) for values %$node;
    } elsif (ref $node eq 'ARRAY') {
        find_crypt_keys($_, $hits) for @$node;
    }
    return;
}

my $leaks = find_crypt_keys($cfg, []);
is(scalar @$leaks, 0, 'strip() removed every _crypt marker');

# ---------------------------------------------------------------------------
# failed decryption keeps the ciphertext + marker and logs ERROR
# ---------------------------------------------------------------------------

# Valid hex (so pack('H*') is unambiguous) but not a real ciphertext.
my $bad_cipher = 'de' x 20;
$cfg->{environments}{uuid4} = {
    name => 'Conn4',
    pass => $bad_cipher,
    passphrase => '',
    expect => [],
    variables => [],
    _crypt => { pass => 1 },
};
my $stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    decrypt_env($cfg, 'uuid4');
}
like($stderr, qr/ERROR: could not decrypt 'environments\/uuid4\/pass'/, 'ERROR logged on failed decrypt');
is($cfg->{environments}{uuid4}{pass}, $bad_cipher, 'failed decrypt keeps the value');
is($cfg->{environments}{uuid4}{_crypt}{pass}, 1, 'failed decrypt keeps the marker');

# ---------------------------------------------------------------------------
# has_markers flags leftover ciphertext for fail-closed consumers
# ---------------------------------------------------------------------------

# Markers present before decryption (values are irrelevant - has_markers only
# looks for the '_crypt' key).
my $hm_cfg = {
    defaults => {
        'sudo password' => enc('sudo-hm'),
        keepass         => { password => enc('kp-hm') },
        _crypt => { 'sudo password' => 1, 'keepass password' => 1 },
    },
    environments => {
        uuidhm => {
            name       => 'HM',
            pass       => enc('pass-hm'),
            passphrase => '',
            expect     => [],
            variables  => [],
            _crypt => { pass => 1 },
        },
    },
};
is(has_markers($hm_cfg), 1, 'has_markers sees markers before decryption');

# Recursion reaches markers nested inside array elements.
my $hm_nested = {
    environments => {
        u => { variables => [ { txt => 'plain' }, { _crypt => { pass => 1 } } ] },
    },
};
is(has_markers($hm_nested), 1, 'has_markers recurses into array elements');

# The same key is used here and inside PACCryptStore, so decrypt_all() really
# decrypts the enc() ciphertext and drops every marker.
decrypt_all($hm_cfg);
is(has_markers($hm_cfg), 0, 'has_markers clear after a successful decrypt_all');
strip($hm_cfg);
is(has_markers($hm_cfg), 0, 'has_markers stays clear after strip');

# A failed decryption keeps the ciphertext + marker, so has_markers must still
# report it (this is what makes the PACEdit GetCMD snapshot fail closed).
my $hm_bad = { environments => { u => { pass => 'de' x 20, _crypt => { pass => 1 } } } };
{
    local *STDERR;
    open STDERR, '>', \my $devnull or die "cannot redirect STDERR: $!";
    decrypt_env($hm_bad, 'u');
}
is(has_markers($hm_bad), 1, 'has_markers flags a marker left by failed decryption');

is(has_markers(undef), 0, 'has_markers(undef) is false');
is(has_markers('scalar'), 0, 'has_markers(non-ref) is false');

# ---------------------------------------------------------------------------
# clear_env_markers drops only the requested fields
# ---------------------------------------------------------------------------

my $env = $cfg->{environments}{uuid1};
$env->{_crypt} = { pass => 1, passphrase => 1, expect => { 0 => 1 } };
my $cleared = clear_env_markers($env, 'pass', 'expect');
is($cleared, 2, 'clear_env_markers removed two marker groups');
ok(!exists $env->{_crypt}{pass}, 'pass marker cleared');
ok(!exists $env->{_crypt}{expect}, 'expect markers cleared');
is($env->{_crypt}{passphrase}, 1, 'passphrase marker kept');

# ---------------------------------------------------------------------------
# Legacy junk keys and group records (parity with _cipherCFG)
# ---------------------------------------------------------------------------

my $junk_cfg = {
    environments => {
        HASH000000001 => { name => 'junk', pass => enc('x') },
        uuidgroup     => { name => 'Group', _is_group => 1, pass => enc('stray') },
        uuidreal      => { name => 'Real', pass => enc('real') },
    },
};
is(mark_all($junk_cfg), 1, 'mark_all ignores HASH junk key and group record');
ok(!exists $junk_cfg->{environments}{HASH000000001}{_crypt}, 'junk key gets no marker');
ok(!exists $junk_cfg->{environments}{uuidgroup}{_crypt}, 'group record gets no marker');
is(pending_count($junk_cfg), 0, 'no pending work: junk and group excluded, rest marked');

my $junk_enc = cipher_pending($junk_cfg);
is($junk_enc, 0, 'cipher_pending encrypted nothing (only marked ciphertext present)');
ok(!exists $junk_cfg->{environments}{HASH000000001}, 'cipher_pending deletes legacy HASH junk key');
ok(!exists $junk_cfg->{environments}{uuidgroup}{pass}, 'cipher_pending deletes stray pass on group');
is($junk_cfg->{environments}{uuidgroup}{_is_group}, 1, 'group record itself untouched');

# ---------------------------------------------------------------------------
# load/save cycles stay stable for the decoded fields (3 rounds, cyrillic)
# ---------------------------------------------------------------------------

my $stable = make_cfg();
mark_all($stable);
my $expected = {
    pass       => 'пароль1',
    passphrase => 'фраза1',
    sudo       => 'sudo-пароль',
    keepass    => 'мастер-пароль',
    gvar       => 'глобал-значение',
};
for my $cycle (1 .. 3) {
    decrypt_all($stable);
    is($stable->{environments}{uuid1}{pass}, $expected->{pass}, "cycle $cycle: pass stable");
    is($stable->{environments}{uuid1}{passphrase}, $expected->{passphrase}, "cycle $cycle: passphrase stable");
    is($stable->{defaults}{'sudo password'}, $expected->{sudo}, "cycle $cycle: sudo stable");
    is($stable->{defaults}{keepass}{password}, $expected->{keepass}, "cycle $cycle: keepass stable");
    is($stable->{defaults}{'global variables'}{var1}{value}, $expected->{gvar}, "cycle $cycle: global variable stable");
    cipher_pending($stable);
    strip($stable);
    mark_all($stable);
}

done_testing();
