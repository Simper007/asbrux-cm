#!/usr/bin/perl
#
# Headless tests for the crypt batch-3 MODERATE fix (#6): the script API
# ($COMMON{cfg} / $COMMON{subst}, now the named subs PACScripts::_scriptCfg /
# _scriptSubst) must hand user scripts PLAINTEXT secrets even though the live
# configuration keeps its lazy encrypted state.
#
#   cfg(0) - a dclone decrypted on the COPY: scripts see plaintext, the live
#            config keeps ciphertext + '_crypt' markers (lazy state intact).
#   cfg(1) - decrypt_all() on the LIVE config, then the reference: the
#            "scripts edit the config in real time" contract is kept.  Cost:
#            the live config leaves the lazy state; saving must stay safe,
#            so cipher_pending() has to count the decrypted plaintext fields
#            as pending again (they get re-encrypted on the next save - no
#            plaintext ever reaches disk).
#   subst  - _subst() deciphers on demand only the secret fields its tokens
#            insert (<GV:...> without a uuid), so the result never contains
#            ciphertext or markers, and untouched secrets stay encrypted.
#
# PACScripts loads headless like the other library tests ('use Gtk3 -init'
# only runs gtk_init; no window is built).  ASBRU_CFG points into a temp dir
# BEFORE the module computes $CFG_DIR at load time.  The fixture secrets are
# encrypted with the real PACCryptoCompat cipher (fixed key/salt, same pattern
# as test_crypt_lazy.pl) and marked with mark_all(), because decrypt_all()
# consumes markers instead of creating them.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use File::Temp;
use Cwd qw(abs_path);
use Encode qw(encode);
use Storable qw(dclone);

my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    $tmp = File::Temp::tempdir('asbru_scripts_cfg_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

require PACScripts;
require PACCryptStore;
require PACCryptoCompat;

my $KEY = 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)';
my $cipher = PACCryptoCompat->new(-key => $KEY, -migration => 1);
$cipher->salt(pack('Q', '12345678')) unless $cipher->salt();

sub enc {
    my ($plain) = @_;
    return $cipher->encrypt_hex(encode('UTF-8', $plain));
}

# Live-state fixture: every secret field is ciphertext; mark_all() adds the
# '_crypt' markers the decrypt_* functions are driven by.
sub fixture_cfg {
    return {
        defaults => {
            'sudo password' => enc('sudo-secret'),
            'global variables' => {
                gv1 => { hidden => '1', value => enc('gv-secret') },
                gv2 => { hidden => '0', value => 'plain-gv' },
            },
        },
        environments => {
            u1 => {
                name => 'C1', method => 'ssh', ip => '10.0.0.1',
                pass       => enc('pass-secret'),
                passphrase => enc('phrase-secret'),
                expect => [], variables => [],
            },
        },
    };
}

# Install the fixture as the live configuration and return it together with
# the captured ciphertexts (comparing against a fresh enc() call would be
# wrong: a new cipher run may produce different bytes).
sub install_fixture {
    my $cfg = fixture_cfg();
    PACCryptStore::mark_all($cfg);
    $PACMain::FUNCS{_MAIN}{_CFG} = $cfg;
    return ($cfg,
            $cfg->{defaults}{'sudo password'},
            $cfg->{environments}{u1}{pass});
}

#####################################################################
# cfg(0): a decrypted COPY; the live config keeps its lazy state
#####################################################################
{
    my ($cfg, $sudo_ct, $pass_ct) = install_fixture();

    my $copy = PACScripts::_scriptCfg(0);
    isnt($copy, $cfg, 'cfg(0) returns a copy, not the live reference');
    is($copy->{defaults}{'sudo password'}, 'sudo-secret',
        'cfg(0): the copy\'s sudo password is plaintext');
    is($copy->{defaults}{'global variables'}{gv1}{value}, 'gv-secret',
        'cfg(0): the copy\'s hidden global variable is plaintext');
    is($copy->{environments}{u1}{pass}, 'pass-secret',
        'cfg(0): the copy\'s connection password is plaintext');
    is($copy->{environments}{u1}{passphrase}, 'phrase-secret',
        'cfg(0): the copy\'s passphrase is plaintext');
    ok(!exists $copy->{defaults}{_crypt},
        'cfg(0): the decrypted copy carries no defaults markers');
    ok(!exists $copy->{environments}{u1}{_crypt},
        'cfg(0): the decrypted copy carries no env markers');

    # The live config must be byte-for-byte the lazy fixture afterwards.
    is($cfg->{defaults}{'sudo password'}, $sudo_ct,
        'cfg(0): the live sudo password stays ciphertext');
    is($cfg->{environments}{u1}{pass}, $pass_ct,
        'cfg(0): the live connection password stays ciphertext');
    ok(exists $cfg->{defaults}{_crypt}{'sudo password'},
        'cfg(0): the live defaults markers are intact');
    ok(exists $cfg->{defaults}{_crypt}{'global variables'}{gv1},
        'cfg(0): the live GV marker is intact');
    ok(exists $cfg->{environments}{u1}{_crypt}{pass},
        'cfg(0): the live env markers are intact');

    # No argument defaults to the copy form.
    my $auto = PACScripts::_scriptCfg();
    isnt($auto, $cfg, 'cfg() without arguments returns a copy too');
    is($auto->{defaults}{'sudo password'}, 'sudo-secret',
        'cfg(): the default form hands out plaintext');
}

#####################################################################
# cfg(1): the LIVE config is decrypted and returned by reference; the
# real-time edit contract survives and a later save re-encrypts
# everything (no plaintext on disk)
#####################################################################
{
    my ($cfg) = install_fixture();

    my $ref = PACScripts::_scriptCfg(1);
    is($ref, $cfg, 'cfg(1) returns the live reference');
    is($cfg->{defaults}{'sudo password'}, 'sudo-secret',
        'cfg(1): the live sudo password is plaintext');
    is($cfg->{defaults}{'global variables'}{gv1}{value}, 'gv-secret',
        'cfg(1): the live hidden global variable is plaintext');
    is($cfg->{environments}{u1}{pass}, 'pass-secret',
        'cfg(1): the live connection password is plaintext');
    ok(!exists $cfg->{defaults}{_crypt},
        'cfg(1): the live defaults markers are consumed');
    ok(!exists $cfg->{environments}{u1}{_crypt},
        'cfg(1): the live env markers are consumed');

    # "Scripts edit the config in real time": changes through the reference
    # are immediately visible in the live configuration.
    $ref->{environments}{u1}{pass} = 'edited-pass';
    is($PACMain::FUNCS{_MAIN}{_CFG}{environments}{u1}{pass}, 'edited-pass',
        'cfg(1): real-time edits through the reference reach the live config');

    # The documented cost is memory-only: cipher_pending() is name-driven and
    # counts every unmarked non-ciphertext secret field as pending, so the
    # next save re-encrypts the whole plaintext set (disk stays safe).
    my $snapshot = dclone($cfg);
    is(PACCryptStore::pending_count($snapshot), 4,
        'after cfg(1) all four plaintext secrets are pending again '
        . '(sudo password, hidden GV, pass, passphrase)');
}

#####################################################################
# subst: <GV:...> resolves to plaintext via the on-demand decipher; the
# result never contains ciphertext, and untouched secrets stay encrypted
#####################################################################
{
    my ($cfg, $sudo_ct) = install_fixture();

    my $out = PACScripts::_scriptSubst('connect <GV:gv1> now');
    is($out, 'connect gv-secret now',
        'subst resolves <GV:...> to the plaintext value');
    unlike($out, qr/[0-9a-f]{16,}/,
        'the substitution result contains no ciphertext');
    ok(!exists $cfg->{defaults}{_crypt}{'global variables'},
        'subst consumed the GV marker on the live config (on-demand)');
    ok(exists $cfg->{defaults}{_crypt}{'sudo password'},
        'subst left the untouched sudo password marker alone');
    is($cfg->{defaults}{'sudo password'}, $sudo_ct,
        'subst left the untouched sudo password ciphertext alone');

    # A string without secret tokens is returned verbatim and deciphers
    # nothing (on-demand, not eager).
    is(PACScripts::_scriptSubst('plain text'), 'plain text',
        'subst passes token-less strings through');
    ok(exists $cfg->{defaults}{_crypt}{'sudo password'},
        'a token-less subst still deciphers nothing');
}

#####################################################################
# undef live config: the edge behaviour matches the old closures -
# cfg(1) hands out undef (PACCryptStore::decrypt_all is undef-safe:
# it returns 0 for a non-HASH), cfg(0) dies in dclone exactly like
# the closure it replaced
#####################################################################
{
    my $saved = $PACMain::FUNCS{_MAIN}{_CFG};
    $PACMain::FUNCS{_MAIN}{_CFG} = undef;

    my $ref = PACScripts::_scriptCfg(1);
    ok(!defined $ref,
        'cfg(1) with no live config returns undef (old-closure behaviour)');

    my $copy = eval { PACScripts::_scriptCfg(0) };
    ok($@, 'cfg(0) with no live config dies in dclone (old-closure behaviour)');
    ok(!defined $copy,
        'cfg(0) with no live config yields nothing on death');

    $PACMain::FUNCS{_MAIN}{_CFG} = $saved;
}

done_testing();