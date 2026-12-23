#!/usr/bin/perl
#
# End-to-end smoke test for the lazy-crypt flow (stages K1-K4) against the
# real PACCryptoCompat cipher.  It walks the complete lifecycle that
# PACMain/PACConfig/PACEdit/PACTerminal now follow:
#
#   plaintext -> cipher_pending + strip   (save: only the pending fields)
#             -> Storable round trip     (disk: ciphertext, no markers)
#             -> mark_all                (load: tagging without any crypto)
#             -> decrypt_env             (consumer: on-demand plaintext)
#             -> edit -> save -> ...     (cycle stays stable)
#
# plus the invariants the consumers rely on:
#   - the export-copy pattern (dclone -> cipher_pending -> strip on the
#     copy) leaves the live lazy configuration untouched;
#   - no '_crypt' marker ever reaches disk (nfreeze or YAML), and the
#     ciphertext survives both formats so re-import keeps working;
#   - the progress-callback contract PACMain::_saveConfiguration's dialog
#     depends on: one tick per chunk plus a final 100% call.
#
# NOTE: the real PBKDF2 cipher makes this slower than the pure-store tests
# (t/lib/test_crypt_lazy.pl); the field count is kept small on purpose.
# ASCII secrets only: the YAML round-trip below dumps the raw ciphertext
# strings, and the Cyrillic/raw-asymmetry edge cases are covered by
# test_crypt_lazy.pl / test_cipher_compat.pl.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Temp qw(tempdir);
use Storable qw(nstore retrieve dclone);
use Encode qw(encode);

use PACCryptoCompat;
use PACCryptStore qw(
    mark_all pending_count cipher_pending strip
    decrypt_env
);
use PACConfigData qw(load_yaml_config save_yaml_config);

my $cipher = PACCryptoCompat->new(
    -key       => 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)',
    -migration => 1,
) or die "cannot init cipher";
$cipher->salt(pack('Q', '12345678')) unless $cipher->salt();

sub enc {
    my ($plain) = @_;
    return $cipher->encrypt_hex(encode('UTF-8', $plain));
}

# Deep-scan for leftover '_crypt' markers (they must never reach disk).
sub find_markers {
    my ($node, $path, $hits) = @_;
    $hits //= [];
    $path //= '';
    return $hits unless ref $node;
    if (ref $node eq 'HASH') {
        foreach my $key (keys %$node) {
            push @$hits, "$path/$key" if $key eq '_crypt';
            find_markers($node->{$key}, "$path/$key", $hits);
        }
    } elsif (ref $node eq 'ARRAY') {
        for my $i (0 .. $#$node) {
            find_markers($node->[$i], "$path/[$i]", $hits);
        }
    }
    return $hits;
}

# A fully plaintext configuration as the user would leave it after typing
# secrets into the editor: 8 secret fields in total (3 in the defaults,
# 4 in uuid1, 1 in uuid2 - an empty passphrase is never encrypted).
sub make_plain_cfg {
    return {
        defaults => {
            'sudo password'    => 'sudo-p',
            'keepass'          => { password => 'kp-p' },
            'global variables' => {
                g1 => { hidden => '1', value => 'g-val' },
            },
        },
        environments => {
            uuid1 => {
                name       => 'Conn1',
                pass       => 'parol-1',
                passphrase => 'fraza-1',
                expect     => [ { hidden => '1', send => 'send-1', expect => 'password:' } ],
                variables  => [ { hide => '1', txt => 'var-1' } ],
            },
            uuid2 => {
                name       => 'Conn2',
                pass       => 'parol-2',
                passphrase => '',
                expect     => [],
                variables  => [],
            },
        },
    };
}

my $tmp = tempdir('asbru_lazy_smoke_XXXXXX', TMPDIR => 1, CLEANUP => 1);

# ---------------------------------------------------------------------------
# 1. First save: plaintext in, ciphertext on disk, no markers anywhere
# ---------------------------------------------------------------------------
my $live = make_plain_cfg();
my $disk = dclone($live);    # _saveConfiguration() works on a deep copy

is(cipher_pending($disk), 8, 'the first save encrypts every secret field');
strip($disk);
is_deeply(find_markers($disk), [], 'the save path strips every _crypt marker');
is($live->{'environments'}{'uuid1'}{'pass'}, 'parol-1',
    'the live configuration is untouched by the save pass (still plaintext)');

my $nfreeze = "$tmp/asbru.nfreeze";
ok(nstore($disk, $nfreeze), 'the ciphered copy is stored');
my $reloaded = retrieve($nfreeze);
is_deeply(find_markers($reloaded), [], 'no _crypt marker survives to disk');
mark_all($reloaded);
is(pending_count($reloaded), 0,
    'the reloaded disk state is fully marked: nothing left to encrypt');
like($reloaded->{'environments'}{'uuid2'}{'pass'}, qr/^[0-9a-f]+$/i,
    'the stored password is ciphertext (hex), not plaintext');

# ---------------------------------------------------------------------------
# 2. Consumer edit + second save: only the decrypted connection re-encrypts
# ---------------------------------------------------------------------------
decrypt_env($reloaded, 'uuid1');
is($reloaded->{'environments'}{'uuid1'}{'pass'}, 'parol-1',
    'decrypt_env() hands the editor plaintext');
$reloaded->{'environments'}{'uuid1'}{'pass'} = 'new-pass';

my $disk2 = dclone($reloaded);
is(cipher_pending($disk2), 4,
    'the second save re-encrypts only the decrypted connection (4 fields)');
strip($disk2);
my $nfreeze2 = "$tmp/asbru2.nfreeze";
ok(nstore($disk2, $nfreeze2), 'the second save is stored');

my $re2 = retrieve($nfreeze2);
mark_all($re2);
is(pending_count($re2), 0, 'the second save leaves nothing pending');
decrypt_env($re2, 'uuid1');
is($re2->{'environments'}{'uuid1'}{'pass'}, 'new-pass',
    'the edited password survives the save cycle');
is($re2->{'environments'}{'uuid1'}{'passphrase'}, 'fraza-1',
    'the untouched passphrase of the same connection round-trips');
decrypt_env($re2, 'uuid2');
is($re2->{'environments'}{'uuid2'}{'pass'}, 'parol-2',
    'the other connection still decrypts to its original plaintext');

# ---------------------------------------------------------------------------
# 3. Export-copy pattern: the dump copy is ciphered+stripped, the live cfg
#    keeps its lazy state (markers + ciphertext)
# ---------------------------------------------------------------------------
my $lazy = retrieve($nfreeze2);    # fresh load, as after _readConfiguration
mark_all($lazy);
my $export_copy = dclone($lazy);   # PACConfig::_exporter() dumps a copy
is(cipher_pending($export_copy), 0,
    'cipher_pending on the marked export copy is a no-op');
strip($export_copy);
is_deeply(find_markers($export_copy), [], 'the export copy carries no markers');
ok(scalar @{ find_markers($lazy) } > 0,
    'the live lazy configuration keeps its markers');
like($lazy->{'environments'}{'uuid2'}{'pass'}, qr/^[0-9a-f]+$/i,
    'the live lazy configuration still holds ciphertext');

# ---------------------------------------------------------------------------
# 4. YAML export: no markers in the file, ciphertext preserved, re-importable
# ---------------------------------------------------------------------------
my $yaml = "$tmp/asbru_export.yml";
ok(save_yaml_config($export_copy, $yaml), 'the stripped copy dumps to YAML');
open my $fh, '<', $yaml or BAIL_OUT("cannot read $yaml: $!");
my $yaml_text = do { local $/; <$fh> };
close $fh;
unlike($yaml_text, qr/_crypt/, 'the YAML file contains no _crypt marker');

my $yaml_cfg = load_yaml_config($yaml);
ok($yaml_cfg, 'the YAML file reloads');
mark_all($yaml_cfg);
decrypt_env($yaml_cfg, 'uuid2');
is($yaml_cfg->{'environments'}{'uuid2'}{'pass'}, 'parol-2',
    'the re-imported YAML connection decrypts to the original plaintext');

# ---------------------------------------------------------------------------
# 5. Progress-callback contract (PACMain::_saveConfiguration's dialog):
#    one tick per chunk; the final 100% call fires only when the last chunk
#    tick did not already report the total (no duplicate full refresh)
# ---------------------------------------------------------------------------
my $prog_cfg = {
    environments => {
        u1 => {
            pass       => 'p',
            passphrase => 'ph',
            expect     => [ { hidden => '1', send => 's' } ],
            variables  => [ { hide => '1', txt => 'v' } ],
        },
    },
};
is(pending_count($prog_cfg), 4, 'the progress fixture has 4 pending fields');
my ($ticks, $last) = (0, undef);
my $done = cipher_pending($prog_cfg, chunk => 2, progress => sub {
    my ($d, $t) = @_;
    $ticks++;
    $last = [ $d, $t ];
});
is($done, 4, 'cipher_pending reports how many fields it encrypted');
is($ticks, 2, 'chunked ticks at 2 and 4; the final call is not duplicated');
is_deeply($last, [ 4, 4 ], 'the last progress call reports 100%');

# A chunk that does not divide the total: the last chunk tick stops before
# the end, so the final 100% call is still required.
my $prog_cfg3 = {
    environments => {
        u1 => {
            pass       => 'p',
            passphrase => 'ph',
            expect     => [ { hidden => '1', send => 's' } ],
            variables  => [ { hide => '1', txt => 'v' } ],
        },
    },
};
my ($ticks3, $last3) = (0, undef);
cipher_pending($prog_cfg3, chunk => 3, progress => sub {
    my ($d, $t) = @_;
    $ticks3++;
    $last3 = [ $d, $t ];
});
is($ticks3, 2, 'chunk 3 ticks at 3, then the final call reports the total');
is_deeply($last3, [ 4, 4 ], 'the final call reports 100% for chunk 3');

# chunk => 1 (the save path): one tick per field, no duplicated final call.
my $prog_cfg1 = {
    environments => {
        u1 => {
            pass       => 'p',
            passphrase => 'ph',
            expect     => [ { hidden => '1', send => 's' } ],
            variables  => [ { hide => '1', txt => 'v' } ],
        },
    },
};
my @ticks1;
cipher_pending($prog_cfg1, chunk => 1, progress => sub {
    my ($d, $t) = @_;
    push @ticks1, "$d/$t";
});
is_deeply(\@ticks1, [ '1/4', '2/4', '3/4', '4/4' ],
    'chunk 1 ticks once per field and ends at 100% exactly once');

done_testing();