#!/usr/bin/env perl
#
# Tests for PACKeyring password storage (SEC-09):
#   - the password must never be written to a predictable /tmp tempfile
#     (an earlier version created /tmp/asbru_keyring_$$ and
#     /tmp/asbru_kwallet_$$ with default permissions; the names are
#     guessable and the window allowed symlink attacks / local reads)
#   - the password must still reach the keyring helper over stdin
#   - store_password keeps its 1/0 return contract
#
# The real secret-tool/kwalletcli/kwallet-query must NEVER run here (they
# talk to the user's real keyring), so PATH is pinned so that the stubs in
# a temp dir win for both PACUtils::which_cached (parent) and the child
# processes run_cmd spawns (via ASBRU_ENV_FOR_EXTERNAL, which run_cmd
# turns into the child PATH).
#
# Usage:
#   perl t/lib/test_keyring_store.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Temp qw(tempdir);

# ASBRU_CFG must point into a temp dir BEFORE PACUtils is loaded: the config
# file paths are lexicals computed from it at module load time (same pattern
# as test_dumper_config_load.pl). HOME stays inside the temp dir too so the
# test never touches the real user's ~/.config.
my $cfgtmp;
BEGIN {
    require File::Temp;
    $cfgtmp = File::Temp::tempdir('asbru_keyring_test_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $cfgtmp;
    $ENV{HOME}      = $cfgtmp;
}

use PACUtils;
use PACKeyring;

my $stubdir = tempdir(CLEANUP => 1);

###################################################################
# Stubs for the keyring helpers: record argv + stdin, exit 0
###################################################################

sub make_stub {
    my ($name, $argv_out, $stdin_out) = @_;
    open(my $fh, '>', "$stubdir/$name") or die "cannot write stub $name: $!";
    print {$fh} "#!/bin/sh\n";
    print {$fh} "printf '%s\\n' \"\$@\" > '$argv_out'\n";
    print {$fh} "cat > '$stdin_out'\n";
    print {$fh} "exit 0\n";
    close $fh;
    chmod 0755, "$stubdir/$name";
}

make_stub('secret-tool',   "$stubdir/argv_secret.txt", "$stubdir/stdin_secret.txt");
make_stub('kwalletcli',    "$stubdir/argv_kwc.txt",    "$stubdir/stdin_kwc.txt");
make_stub('kwallet-query', "$stubdir/argv_kwq.txt",    "$stubdir/stdin_kwq.txt");

# Stubs first on PATH for which_cached; run_cmd only keeps this PATH for
# its children when ASBRU_ENV_FOR_EXTERNAL carries it (otherwise it forces
# /usr/bin:/bin and the stubs would be bypassed).
$ENV{PATH} = "$stubdir:/usr/bin:/bin";
$ENV{ASBRU_ENV_FOR_EXTERNAL} = "PATH='$stubdir:/usr/bin:/bin'";

for my $bin (qw(secret-tool kwalletcli kwallet-query)) {
    my $found = PACUtils::which_cached($bin);
    unless (defined $found && $found eq "$stubdir/$bin") {
        plan skip_all => "cannot stub $bin on PATH (got: " . ($found // 'undef') . ')';
    }
}

###################################################################
# Predictable-tempfile tripwires: the old code opened
# /tmp/asbru_keyring_$$ / /tmp/asbru_kwallet_$$ for writing. Pre-create
# those names as symlinks to empty "victim" files: if a password lands in
# a victim file, the old behaviour is back.
###################################################################

my $victim_keyring = "$stubdir/victim_keyring.txt";
my $victim_kwallet = "$stubdir/victim_kwallet.txt";
for my $v ($victim_keyring, $victim_kwallet) {
    open(my $fh, '>', $v) or die "cannot create $v: $!";
    close $fh;
}

my $link_keyring = "/tmp/asbru_keyring_$$";
my $link_kwallet = "/tmp/asbru_kwallet_$$";
for my $pair ([$link_keyring, $victim_keyring], [$link_kwallet, $victim_kwallet]) {
    my ($link, $victim) = @$pair;
    if (-e $link || -l $link) {
        plan skip_all => "$link already exists; refusing to clobber it";
    }
    symlink($victim, $link) or die "cannot create symlink $link: $!";
}

END {
    unlink $link_keyring if defined $link_keyring && -l $link_keyring;
    unlink $link_kwallet if defined $link_kwallet && -l $link_kwallet;
}

sub slurp {
    my ($path) = @_;
    return undef unless -f $path;
    open(my $fh, '<', $path) or return undef;
    my $data = do { local $/; <$fh> };
    close $fh;
    return $data;
}

sub victim_clean {
    my ($victim) = @_;
    my $data = slurp($victim);
    return defined($data) && $data eq '';
}

###################################################################
# secret-service backend (public dispatch path)
###################################################################
{
    my $rc = PACKeyring::store_password('svc-a', 'alice', 'p@ss-w0rd', 'secret-service');
    is($rc, 1, 'store_password returns 1 for secret-service');
    my $argv = slurp("$stubdir/argv_secret.txt");
    ok(defined $argv, 'secret-tool stub was invoked');
    like($argv // '', qr/\bstore\b/, 'secret-tool received the store subcommand');
    like($argv // '', qr/svc-a/, 'secret-tool received the service value');
    is(slurp("$stubdir/stdin_secret.txt"), 'p@ss-w0rd', 'password arrived over stdin');
    ok(victim_clean($victim_keyring), 'password never touched the predictable /tmp tempfile');
}

###################################################################
# KDE backend via kwalletcli (preferred helper)
###################################################################
{
    my $rc = PACKeyring::store_password('svc-b', 'bob', 'kw-pw-2', 'kde');
    is($rc, 1, 'store_password returns 1 via kwalletcli');
    my $argv = slurp("$stubdir/argv_kwc.txt");
    ok(defined $argv, 'kwalletcli stub was invoked');
    is(slurp("$stubdir/stdin_kwc.txt"), 'kw-pw-2', 'password arrived over stdin');
    ok(victim_clean($victim_kwallet), 'password never touched the predictable /tmp tempfile');
}

###################################################################
# KDE backend via kwallet-query (fallback helper, called directly:
# the kwalletcli preference is cached by which_cached in this process)
###################################################################
{
    my $rc = PACKeyring::_store_kwallet_query('svc-c', 'carol', 'kw-pw-3');
    is($rc, 1, '_store_kwallet_query returns 1');
    my $argv = slurp("$stubdir/argv_kwq.txt");
    ok(defined $argv, 'kwallet-query stub was invoked');
    is(slurp("$stubdir/stdin_kwq.txt"), 'kw-pw-3', 'password arrived over stdin');
    ok(victim_clean($victim_kwallet), 'password never touched the predictable /tmp tempfile');
}

###################################################################
# The tripwire symlinks themselves must be untouched (the old code
# unlinked its tempfile, i.e. the symlink, after writing through it).
###################################################################
ok(-l $link_keyring, 'secret-service tripwire symlink untouched');
ok(-l $link_kwallet, 'kwallet tripwire symlink untouched');

done_testing();
