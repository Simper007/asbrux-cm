#!/usr/bin/perl
#
# PACKeePass must spawn keepassxc-cli with an argument list and must keep the
# database master password out of %ENV.
#
# Regression tests for:
#   SEC-01: open3/open2 used to build a single command string, so a database
#           path or an entry name containing shell metacharacters (possible in
#           imported profiles) was executed by /bin/sh. Everything must now
#           reach the CLI as discrete argv elements and no shell may run.
#   SEC-08: the master password used to be exported as $ENV{KPXC_MP} and
#           inherited by every child process. It must live in memory only; a
#           KPXC_MP inherited from the environment must be dropped at load.
#   #9: the in-memory master password ($KPXC_MP) is seeded ONLY from the
#       plaintext config password - callers must decrypt the KeePass defaults
#       before constructing a PACKeePass object. The runtime checks below cover
#       the PACKeePass side (the seed comes from the cfg fixture, never from
#       %ENV); the caller-side decrypt-before-seed order is pinned for
#       PACConfig::_initGUI, PACTerminal and PACEdit 'Get Command line' by
#       t/lib/test_lazy_crypt_wiring.pl - the latter now feeds asbru_conn a
#       decrypted temp snapshot (t/lib/test_pacedit_getcmd.pl), so the old
#       'known gap' no longer applies.
#
# A stub keepassxc-cli records the exact argv of every invocation plus whether
# the child environment carries KPXC_MP, and checks the master password read
# from stdin. No real keepassxc-cli, no GUI dialog and no user program is
# involved (AGENTS.md: tests never launch real user-facing programs).
# PACKeePass loads Gtk3, so a display is required.

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use File::Temp qw(tempdir);
use Test::More;

if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACKeePass initializes Gtk3)';
}

unshift @INC, map { File::Spec->catdir($Bin, '..', '..', $_) } qw(lib lib/ex lib/method);

my $dir = tempdir('kpargv_XXXXXX', TMPDIR => 1, CLEANUP => 1);
$ENV{ASBRU_CFG} ||= File::Temp::tempdir('asbrux-unittest-XXXX', TMPDIR => 1, CLEANUP => 1);

# The injected command in the malicious paths below is a bare 'touch PWNED_*'
# (a file name cannot contain '/'), so run the child processes with the temp
# dir as CWD and check for the artefacts there.
require Cwd;
my $orig_cwd = Cwd::getcwd();
chdir $dir or die "chdir $dir: $!";
END { chdir $orig_cwd if defined $orig_cwd; }

my $dump      = File::Spec->catfile($dir, 'argv.dump');
my $expect_mp = 'Correct-Horse-9';

# --- SEC-08: a KPXC_MP inherited from the environment must not survive load --
$ENV{KPXC_MP} = 'inherited-legacy-secret';
require PACKeePass;
is($ENV{KPXC_MP}, undef, 'inherited KPXC_MP is dropped when the module loads');

my $probe = PACKeePass->new(0, { use_keepass => 0 });
is($probe->hasMasterPassword(), 0, 'no master password cached (legacy env value ignored)');

# --- crypt review #9: the master password is seeded from the cfg, not %ENV ----
# KPXC_MP was dropped from the environment at load (above). Even with a KPXC_MP
# present in %ENV, the seed must come from the cfg fixture: a config without a
# password leaves the in-memory master password empty, and a plaintext config
# password seeds it. The seed never comes from, or writes to, %ENV. (Built like
# the probe above: no CLI is spawned.)
{
    local $ENV{KPXC_MP} = 'env-value-must-not-seed';
    my $kp_nocfg = PACKeePass->new(0, { use_keepass => 0 });
    is($kp_nocfg->hasMasterPassword(), 0, '#9: no config password - %ENV KPXC_MP is not used as the seed');
    my $kp_seed = PACKeePass->new(0, { use_keepass => 0, password => $expect_mp });
    is($kp_seed->hasMasterPassword(), 1, '#9: plaintext config password seeds the in-memory master password');
    is($ENV{KPXC_MP}, 'env-value-must-not-seed', '#9: seeding leaves %ENV KPXC_MP untouched');
    $kp_seed->setMasterPassword('');  # restore the empty state for the seeding checks below
}

# --- stub keepassxc-cli -------------------------------------------------------
sub make_stub {
    my ($path, $version) = @_;
    my $src = <<'PERL';
#!/usr/bin/perl
use strict;
use warnings;
my $dump   = '__DUMP__';
my $expect = '__EXPECT__';

# Probe invocations (-v / -h) are answered without dumping.
if (@ARGV == 1 && $ARGV[0] eq '-v') {
    print "__VERSION__\n";
    exit 0;
}
if (@ARGV >= 1 && $ARGV[0] eq '-h') {
    print "Usage: keepassxc-cli [options]\n  --key-file <file>\n  --show-protected\n";
    exit 0;
}

my $sub = $ARGV[0] // '';
unless ($sub eq 'show' || $sub eq 'search' || $sub eq 'locate') {
    print STDERR "stub: unknown invocation\n";
    exit 1;
}

open(my $d, '>>', $dump) or die "dump: $!";
my $envmp = exists $ENV{KPXC_MP} ? 1 : 0;
print $d join("\x1f", 'CMD', $envmp, @ARGV) . "\n";

my $mp = <STDIN>;
$mp //= '';
chomp $mp;
print $d join("\x1f", 'MP_MATCH', ($mp eq $expect ? 1 : 0)) . "\n";
if ($mp ne $expect) {
    print STDERR "error: could not find credential\n";
    exit 1;
}

if ($sub eq 'show') {
    print "Username: stubuser\n";
    print "Password: stubpass42\n";
    print "Title: Stub Entry\n";
    exit 0;
}
print "Stub Entry One\n";
print "Stub Entry Two\n";
exit 0;
PERL
    $src =~ s/__DUMP__/$dump/;
    $src =~ s/__EXPECT__/$expect_mp/;
    $src =~ s/__VERSION__/$version/;
    open(my $fh, '>', $path) or die "stub: $!";
    print $fh $src;
    close $fh;
    chmod 0700, $path;
    return $path;
}

sub write_file {
    my ($path, $content) = @_;
    open(my $fh, '>', $path) or die "write $path: $!";
    print $fh $content;
    close $fh;
}

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or return '';
    local $/;
    my $s = <$fh>;
    close $fh;
    return $s // '';
}

sub dump_rows {
    my @rows;
    for my $line (split /\n/, slurp($dump)) {
        next unless length $line;
        push @rows, [split /\x1f/, $line, -1];
    }
    return @rows;
}

my $stub_new = make_stub(File::Spec->catfile($dir, 'kpxc-cli-279'), '2.7.9');
my $stub_old = make_stub(File::Spec->catfile($dir, 'kpxc-cli-266'), '2.6.6');

# Database path and entry name carrying shell metacharacters: with the old
# string-form open3 these would have been executed by /bin/sh.
my $evil_db  = File::Spec->catfile($dir, "db';touch PWNED_DB;'.kdbx");
my $evil_uid = "Stub Entry';touch PWNED_UID;'";
my $keyfile  = File::Spec->catfile($dir, 'user.key');
write_file($evil_db, 'fake-kdbx');
write_file($keyfile, 'fake-key');

my $cfg = {
    use_keepass => 1,
    database    => $evil_db,
    pathcli     => $stub_new,
    keyfile     => $keyfile,
    password    => $expect_mp,
};
my $kp = PACKeePass->new(0, $cfg);
ok($kp->hasMasterPassword(), 'master password cached from config');
is($ENV{KPXC_MP}, undef, 'config password is never exported to %ENV');

# --- SEC-01: show via argv ----------------------------------------------------
my ($val, $ok) = $kp->getFieldValue('password', $evil_uid);
is($val, 'stubpass42', 'field value retrieved through argv-form invocation');
ok($ok, 'getFieldValue reports success');
ok(!-e "$dir/PWNED_DB", 'database path was not executed by a shell');
ok(!-e "$dir/PWNED_UID", 'entry name was not executed by a shell');

my ($show_cmd) = grep { $_->[0] eq 'CMD' && $_->[2] eq 'show' } dump_rows();
ok($show_cmd, 'show invocation was recorded');
is($show_cmd->[1], 0, 'child environment carries no KPXC_MP');
is($show_cmd->[2], 'show', 'subcommand is show');
is($show_cmd->[3], '--show-protected', 'show-protected flag is a discrete argument');
is($show_cmd->[4], '--key-file', 'key-file flag is a discrete argument');
is($show_cmd->[5], $keyfile, 'key file path arrives as one argument');
is($show_cmd->[6], $evil_db, 'malicious database path arrives as one argument');
is($show_cmd->[7], $evil_uid, 'malicious entry name arrives as one argument');

my ($show_mp) = grep { $_->[0] eq 'MP_MATCH' } dump_rows();
is($show_mp->[1], 1, 'master password reached the CLI on stdin');
ok(index(slurp($dump), $expect_mp) < 0, 'master password never appears in argv');

# --- testMasterKey (also argv-form) ------------------------------------------
my ($tmsg, $tflg) = $kp->testMasterKey('a', 'ASBRUKeePassXCTEST');
ok($tflg, 'testMasterKey succeeds with the cached password');

# --- _locateEntries: search branch (>= 2.7.0) --------------------------------
my @list = PACKeePass::_locateEntries($kp, 'Stub');
is(scalar(@list), 2, 'search returns both database entries');
my ($search_cmd) = grep { $_->[0] eq 'CMD' && $_->[2] eq 'search' } dump_rows();
ok($search_cmd, 'search invocation was recorded');
is($search_cmd->[1], 0, 'search child environment carries no KPXC_MP');
is($search_cmd->[3], '--key-file', 'search key-file flag is a discrete argument');
is($search_cmd->[4], $keyfile, 'search key file path arrives as one argument');
is($search_cmd->[5], $evil_db, 'search database path arrives as one argument');
is($search_cmd->[6], '', 'empty search term is passed as an empty argument');

# --- _locateEntries: locate branch (< 2.7.0) ---------------------------------
my $evil_db2 = File::Spec->catfile($dir, "db2';touch PWNED_DB2;'.kdbx");
write_file($evil_db2, 'fake-kdbx');
my $kp_old = PACKeePass->new(0, {
    use_keepass => 1,
    database    => $evil_db2,
    pathcli     => $stub_old,
    password    => $expect_mp,
});
my @list2 = PACKeePass::_locateEntries($kp_old, 'Stub');
is(scalar(@list2), 2, 'locate branch returns both database entries');
ok(!-e "$dir/PWNED_DB2", 'second database path was not executed by a shell');
my ($locate_cmd) = grep { $_->[0] eq 'CMD' && $_->[2] eq 'locate' } dump_rows();
ok($locate_cmd, 'locate invocation was recorded');
is($locate_cmd->[3], $evil_db2, 'locate database path arrives as one argument');
is($locate_cmd->[4], '/', 'locate term is passed verbatim');

# --- accessors -----------------------------------------------------------------
$kp->setMasterPassword('');
is($kp->hasMasterPassword(), 0, 'setMasterPassword("") clears the cached password');
$kp->setMasterPassword($expect_mp);
is($kp->hasMasterPassword(), 1, 'setMasterPassword caches the password again');

is($ENV{KPXC_MP}, undef, 'KPXC_MP still absent from %ENV after all operations');

done_testing();