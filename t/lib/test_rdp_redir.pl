#!/usr/bin/perl
#
# Unit tests for PACRdpRedir (default RDP disk redirect helpers).
#
# Pure module: no Gtk3 and no DISPLAY required.
#
# Usage:
#   prove -Ilib t/lib/test_rdp_redir.pl
#

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use lib "$Bin/../../lib";

use PACRdpRedir;

###############################################################################
# default_redir()
###############################################################################

{
    local $ENV{HOME} = '/home/alice';
    local $ENV{USER} = 'alice';
    my ($share, $path) = PACRdpRedir::default_redir();
    is($share, 'alice', 'default share is USER');
    is($path, '/home/alice/RDP', 'default path is HOME/RDP');
}

{
    local $ENV{HOME} = '/home/alice/';
    local $ENV{USER} = 'alice';
    my ($share, $path) = PACRdpRedir::default_redir();
    is($path, '/home/alice/RDP', 'trailing slash in HOME is normalized');
}

# Positive whitelist cases: dots, dashes, @ and + are legal in home paths
# and must not disable the default record.
for my $good_home ('/home/user.name', '/home/user-1', '/home/user@domain',
                   '/home/user+1', '/home/a_b') {
    local $ENV{HOME} = $good_home;
    local $ENV{USER} = 'alice';
    my ($share, $path) = PACRdpRedir::default_redir();
    is($share, 'alice', "valid HOME '$good_home' accepted");
    is($path, "$good_home/RDP", "default path built from valid HOME '$good_home'");
}

for my $bad_home ('home/alice', '/home/a lis', '/home/a,b', '/home/a"b',
                  "/home/a'b", '/home/a=b', '/home/a\\b', '/', '') {
    local $ENV{HOME} = $bad_home;
    local $ENV{USER} = 'alice';
    my @r = PACRdpRedir::default_redir();
    is(scalar @r, 0, "unsafe/invalid HOME '$bad_home' rejected");
}

for my $bad_user ('', 'a lis', 'a/b', 'a=b', 'a"b', "a'b", 'a,b', 'a\\b',
                  'a$b', 'a`b', 'a;b', 'a&b', 'a|b', 'a<b', 'a>b', 'a(b',
                  'a)b', 'a*b', 'a?b', 'a%b', 'a#b', 'a!b') {
    local $ENV{HOME} = '/home/alice';
    local $ENV{USER} = $bad_user;
    my @r = PACRdpRedir::default_redir();
    is(scalar @r, 0, "unsafe/invalid USER '$bad_user' rejected");
}

# Shell metacharacters in HOME must not pass either: the path ends up in the
# option syntax, in a file:// URI and in the shell command line of asbru_conn.
for my $bad_home2 ('/home/a$b', '/home/a`b', '/home/a;b', '/home/a&b',
                   '/home/a|b', '/home/a<b', '/home/a>b', '/home/a(b',
                   '/home/a)b', '/home/a*b', '/home/a?b', '/home/a%b',
                   '/home/a#b', '/home/a!b') {
    local $ENV{HOME} = $bad_home2;
    local $ENV{USER} = 'alice';
    my @r = PACRdpRedir::default_redir();
    is(scalar @r, 0, "unsafe HOME '$bad_home2' rejected");
}

{
    # Share names are limited to 8 characters (FreeRDP); a longer USER is
    # truncated rather than producing an oversized share.
    local $ENV{HOME} = '/home/alice';
    local $ENV{USER} = 'konstantin';
    my ($share, $path) = PACRdpRedir::default_redir();
    is($share, 'konstant', 'long USER truncated to the 8-char share limit');
    is($path, '/home/alice/RDP', 'path unaffected by the share truncation');
}

{
    local $ENV{HOME};
    local $ENV{USER} = 'alice';
    my @r = PACRdpRedir::default_redir();
    is(scalar @r, 0, 'missing HOME rejected');
}
{
    local $ENV{HOME} = '/home/alice';
    local $ENV{USER};
    my @r = PACRdpRedir::default_redir();
    is(scalar @r, 0, 'missing USER rejected');
}

###############################################################################
# add_default()
###############################################################################

{
    local $ENV{HOME} = '/home/alice';
    local $ENV{USER} = 'alice';

    my $options = { bpp => 24 };
    is(PACRdpRedir::add_default($options, ''), 1, 'injects into empty options');
    is(scalar @{ $options->{redirDisk} }, 1, 'one record added');
    is($options->{redirDisk}[0]{redirDiskShare}, 'alice', 'record share is USER');
    is($options->{redirDisk}[0]{redirDiskPath}, '/home/alice/RDP', 'record path is HOME/RDP');

    # An existing explicit record wins; the list stays untouched.
    my $existing = { redirDisk => [ { redirDiskShare => 'other', redirDiskPath => '/srv/data' } ] };
    is(PACRdpRedir::add_default($existing, ''), 0, 'no injection over existing record');
    is(scalar @{ $existing->{redirDisk} }, 1, 'existing list untouched');
    is($existing->{redirDisk}[0]{redirDiskShare}, 'other', 'existing record not modified');

    # Raw cfg disk tokens block injection even when the hash looks empty
    # (protects redirects the parser could not map).
    is(PACRdpRedir::add_default({ bpp => 24 }, ' /drive:other,/srv/data'), 0,
        'cfg with /drive: blocks injection');
    is(PACRdpRedir::add_default({ bpp => 24 }, ' -r disk:other="/srv/data"'), 0,
        'cfg with -r disk: blocks injection');
    is(PACRdpRedir::add_default({ bpp => 24 }, ' /drives:other,/srv/data'), 0,
        'cfg with /drives: blocks injection');
    is(PACRdpRedir::add_default({ bpp => 24 }, '/drive:other,/srv/data'), 0,
        'leading /drive: without space blocks injection');

    # Unrelated options do not block injection.
    my $unrelated = { bpp => 24 };
    is(PACRdpRedir::add_default($unrelated, ' /foo:bar -x y'), 1,
        'unrelated cfg does not block injection');

    # undef cfg still injects (new connection).
    my $undef_cfg = { bpp => 24 };
    is(PACRdpRedir::add_default($undef_cfg, undef), 1, 'undef cfg still injects');

    # An empty redirDisk array counts as "no records" and still injects.
    my $empty_list = { bpp => 24, redirDisk => [] };
    is(PACRdpRedir::add_default($empty_list, ''), 1, 'empty redirDisk list still injects');
    is(scalar @{ $empty_list->{redirDisk} }, 1, 'empty list received the default record');

    # A corrupt (non-array) redirDisk must not die on the push.
    my $corrupt_scalar = { bpp => 24, redirDisk => 'oops' };
    my $rc_corrupt = eval { PACRdpRedir::add_default($corrupt_scalar, '') };
    is($@, '', 'corrupt scalar redirDisk does not die');
    is($rc_corrupt, 0, 'corrupt scalar redirDisk declines injection');
    is($corrupt_scalar->{redirDisk}, 'oops', 'corrupt value left untouched');
    my $corrupt_hash = { bpp => 24, redirDisk => {} };
    is(eval { PACRdpRedir::add_default($corrupt_hash, '') }, 0, 'corrupt hashref redirDisk declines injection');
    is($@, '', 'corrupt hashref redirDisk does not die');

    # Non-hashref inputs.
    is(PACRdpRedir::add_default(undef, ''), 0, 'undef options rejected');
    is(PACRdpRedir::add_default([], ''), 0, 'arrayref options rejected');
    is(PACRdpRedir::add_default('str', ''), 0, 'string options rejected');
}

{
    local $ENV{HOME} = '/home/alice';
    local $ENV{USER};
    my $options = { bpp => 24 };
    is(PACRdpRedir::add_default($options, ''), 0, 'no injection without USER');
    is($options->{redirDisk}, undef, 'no record created without USER');
}

###############################################################################
# next_share()
###############################################################################

is(PACRdpRedir::next_share('alice', []), 'alice', 'free base returned as is');
is(PACRdpRedir::next_share('alice', ['bob']), 'alice', 'base returned when only others taken');
is(PACRdpRedir::next_share('alice', ['alice']), 'alice2', 'suffix 2 when base taken');
is(PACRdpRedir::next_share('alice', ['alice', 'alice2']), 'alice3', 'suffix 3 when base+2 taken');
is(PACRdpRedir::next_share('alice', ['Alice']), 'alice2', 'taken comparison is case-insensitive');
is(PACRdpRedir::next_share('alice', ['ALICE2']), 'alice', 'taken comparison ignores base case');
is(PACRdpRedir::next_share('abcdefgh', ['abcdefgh']), 'abcdefg2', '8-char base truncated for suffix');
is(PACRdpRedir::next_share('abcdefgh', ['abcdefgh', 'abcdefg2']), 'abcdefg3', 'truncated suffix increments');
is(PACRdpRedir::next_share('abcdefgh',
        ['abcdefgh', (map { 'abcdefg' . $_ } 2 .. 9), (map { 'abcdef' . $_ } 2 .. 9)]),
    'abcdef10', 'two-digit suffix truncates to 6 chars');
is(PACRdpRedir::next_share('', ['alice']), undef, 'empty base returns undef');
is(PACRdpRedir::next_share(undef, []), undef, 'undef base returns undef');
is(PACRdpRedir::next_share('alice', undef), 'alice', 'undef taken list treated as empty');
is(PACRdpRedir::next_share('alice', [undef, '']), 'alice', 'undef/empty taken entries ignored');

# The 8-character FreeRDP limit applies to the plain base as well, not only
# to suffixed candidates.
is(PACRdpRedir::next_share('abcdefghij', []), 'abcdefgh', 'free base longer than 8 chars is truncated');
is(PACRdpRedir::next_share('abcdefghij', ['abcdefgh']), 'abcdefg2',
    'taken truncated base falls back to a suffixed name');
is(PACRdpRedir::next_share('konstantin', ['konstant']), 'konstan2',
    'long base with taken truncated name increments within the limit');
is(PACRdpRedir::next_share('konstantin', ['konstant', 'konstan2']), 'konstan3',
    'long base with taken suffixed names increments further');

###############################################################################
# share_base()
###############################################################################

{
    local $ENV{USER} = 'alice';
    is(PACRdpRedir::share_base(), 'alice', 'share_base returns a valid USER');
}
{
    local $ENV{USER};
    is(PACRdpRedir::share_base(), 'share', 'missing USER falls back to share');
}
{
    local $ENV{USER} = '';
    is(PACRdpRedir::share_base(), 'share', 'empty USER falls back to share');
}
for my $bad_user ('a lis', 'a"b', 'a$b', 'a;b', 'a,b', 'a\\b', 'a%b') {
    local $ENV{USER} = $bad_user;
    is(PACRdpRedir::share_base(), 'share', "unsafe USER '$bad_user' falls back to share");
}
{
    local $ENV{USER} = 'konstantin';
    is(PACRdpRedir::share_base(), 'konstant', 'share_base truncates to the 8-char limit');
}

###############################################################################
# safe_home()
###############################################################################

{
    local $ENV{HOME} = '/home/alice';
    is(PACRdpRedir::safe_home(), '/home/alice', 'safe_home returns a valid HOME');
}
{
    local $ENV{HOME} = '/home/alice///';
    is(PACRdpRedir::safe_home(), '/home/alice', 'safe_home strips trailing slashes');
}
{
    local $ENV{HOME};
    is(PACRdpRedir::safe_home(), undef, 'missing HOME returns undef');
}
{
    local $ENV{HOME} = '';
    is(PACRdpRedir::safe_home(), undef, 'empty HOME returns undef');
}
{
    # '/' alone fails the whitelist (it needs at least one character after
    # the leading slash), so it can never become the path of a record.
    local $ENV{HOME} = '/';
    is(PACRdpRedir::safe_home(), undef, 'filesystem root rejected');
}
for my $bad_home ('/home/a b', '/home/a"b', "/home/a'b", '/home/a=b',
                  '/home/a,b', '/home/a\\b', '/home/a$b', '/home/a;b',
                  '/home/a&b', '/home/a|b', 'relative/home') {
    local $ENV{HOME} = $bad_home;
    is(PACRdpRedir::safe_home(), undef, "unsafe HOME '$bad_home' returns undef");
}

###############################################################################
# ensure_dir()
###############################################################################

{
    my $tmp = tempdir(CLEANUP => 1);
    my $path = "$tmp/RDP";
    ok(!-d $path, 'path missing before ensure_dir');
    is(PACRdpRedir::ensure_dir($path), 1, 'ensure_dir creates the directory');
    ok(-d $path, 'directory exists after ensure_dir');
    is((stat $path)[2] & 0777, 0700, 'directory mode is 0700');
    is(PACRdpRedir::ensure_dir($path), 1, 'ensure_dir is idempotent');

    # Failure path: the parent is a regular file, so mkdir cannot succeed.
    my $file = "$tmp/notadir";
    open(my $fh, '>', $file) or die "open $file: $!";
    close $fh;
    my $stderr = '';
    my $rc;
    {
        local *STDERR;
        open STDERR, '>', \$stderr or die "reopen STDERR: $!";
        $rc = PACRdpRedir::ensure_dir("$file/sub");
    }
    is($rc, 0, 'ensure_dir returns 0 when creation fails');
    like($stderr, qr/WARN: Cannot create RDP share directory/, 'WARN printed on failure');
    # The real mkdir errno must survive the -d re-check (which would
    # otherwise overwrite $! with ENOENT).
    like($stderr, qr/Not a directory/, 'WARN reports the mkdir errno, not ENOENT');

    is(PACRdpRedir::ensure_dir(undef), 0, 'undef path rejected');
    is(PACRdpRedir::ensure_dir(''), 0, 'empty path rejected');
}

done_testing();