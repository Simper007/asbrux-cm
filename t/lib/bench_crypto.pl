#!/usr/bin/perl
#
# Headless benchmark for the per-field crypto cost that _cipherCFG/_decipherCFG
# pay today: PACCrypto::derive_key runs PBKDF2-SHA256 with 100k iterations and
# a fresh Crypt::CBC object is built on every call (~0.14-0.17 s/field on a
# current x86 CPU).  That cost scales with the number of encrypted fields, so
# large connection profiles spent tens of seconds on every config load/save.
#
# Skipped by default so normal prove runs stay fast; run with ASBRU_BENCH=1
# (and optionally ASBRU_BENCH_N to change the sample size, default 5).
#
use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use lib File::Spec->catdir($Bin, '..', '..', 'lib');
use Test::More;
use Time::HiRes qw(time);

unless ($ENV{ASBRU_BENCH}) {
    plan skip_all => 'crypto benchmark: set ASBRU_BENCH=1 to run';
}

use PACCryptoCompat;

my $KEY = 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)';
my $n   = $ENV{ASBRU_BENCH_N} || 5;

my $cipher = PACCryptoCompat->new(-key => $KEY, -migration => 1);

my $t0 = time;
my $hex = $cipher->encrypt_hex('secret123');
my $t1 = time;
my $enc_ms = ($t1 - $t0) * 1000;

$t0 = time;
$cipher->decrypt_hex($hex) for 1 .. $n;
$t1 = time;
my $dec_ms = ($t1 - $t0) * 1000 / $n;

ok(length $hex, 'encrypt_hex produced ciphertext');
is($cipher->decrypt_hex($hex), 'secret123', 'round-trip through compat layer');

diag(sprintf 'crypto cost: encrypt %.1f ms/call, decrypt %.1f ms/call (n=%d)', $enc_ms, $dec_ms, $n);
diag(sprintf 'projection: 200 connections x 2 fields = %.1f s per full pass', 200 * 2 * $dec_ms / 1000);

done_testing();
