#!/usr/bin/perl
#
# Unit tests for PACSafe (shell quoting, atomic writes, name sanitizers).
#
# Pure module: no Gtk3 and no DISPLAY required.
#
# Usage:
#   prove -Ilib t/lib/test_pacsafe.pl
#

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use File::Spec;
use Storable qw(retrieve);
use lib "$Bin/../../lib";

use PACSafe;

sub file_mode {
    my ($path) = @_;
    return sprintf('%o', (lstat($path))[2] & 07777);
}

sub slurp {
    my ($path) = @_;
    open(my $fh, '<:utf8', $path) or die "open '$path': $!";
    local $/;
    my $data = <$fh>;
    close($fh);
    return $data;
}

###############################################################################
# sh_quote()
###############################################################################

is(PACSafe::sh_quote('plain'), "'plain'", 'plain word is single-quoted');
is(PACSafe::sh_quote('two words'), "'two words'", 'spaces stay inside the quotes');
is(PACSafe::sh_quote(''), "''", 'empty word becomes an empty quoted string');
is(PACSafe::sh_quote(undef), "''", 'undef word becomes an empty quoted string');
is(PACSafe::sh_quote("it's"), "'it'\\''s'", 'embedded single quote is escaped');
is(PACSafe::sh_quote('a;b'), "'a;b'", 'semicolons are not special inside quotes');
is(PACSafe::sh_quote('$(touch /tmp/x)'), "'\$(touch /tmp/x)'", '$() stays literal');
is(PACSafe::sh_quote('`id`'), "'\`id\`'", 'backticks stay literal');
is(PACSafe::sh_quote('$HOME'), "'\$HOME'", 'variable expansion stays literal');
is(PACSafe::sh_quote("a\nb"), "'a\nb'", 'newline stays literal (still one argument)');

# The quote must survive a real shell round-trip: every test word comes back
# byte-identical as one argv element.
{
    my @words = ('plain', 'two words', '', "it's", 'a;b', '$(echo hi)',
                 '`echo hi`', '$HOME', '*', '?', '"dq"', "sq'q");
    for my $w (@words) {
        my $quoted = PACSafe::sh_quote($w);
        my $out = qx(/bin/sh -c 'printf %s "\$1"' sh $quoted 2>/dev/null);
        is($out, $w, "shell round-trip keeps '$w' intact");
    }
}

###############################################################################
# atomic_write()
###############################################################################

{
    my $dir = tempdir(CLEANUP => 1);
    my $path = File::Spec->catfile($dir, 'out.txt');

    my ($ok, $err) = PACSafe::atomic_write($path, "hello\n");
    is($ok, 1, 'atomic_write succeeds') or diag $err;
    is(slurp($path), "hello\n", 'content written correctly');
    is(file_mode($path), '600', 'new file has mode 0600');

    # No temporary files left behind.
    my @left = grep { $_ =~ m/\Apacsafe_/ } glob(File::Spec->catfile($dir, '*'));
    is(scalar @left, 0, 'no temporary files left behind');

    # Overwrite keeps atomicity and the mode.
    ($ok, $err) = PACSafe::atomic_write($path, "second\n");
    is($ok, 1, 'overwrite succeeds') or diag $err;
    is(slurp($path), "second\n", 'overwritten content is correct');
    is(file_mode($path), '600', 'mode stays 0600 after overwrite');

    # UTF-8 content with the default :utf8 layer.
    ($ok, $err) = PACSafe::atomic_write($path, "привет\n");
    is($ok, 1, 'utf8 write succeeds') or diag $err;
    is(slurp($path), "привет\n", 'utf8 content round-trips');

    # Raw layer for binary-ish content.
    ($ok, $err) = PACSafe::atomic_write($path, "raw\n", layer => ':raw');
    is($ok, 1, 'raw-layer write succeeds') or diag $err;
    is(slurp($path), "raw\n", 'raw content round-trips');

    # Failure: missing target directory -> error, no crash, nothing created.
    ($ok, $err) = PACSafe::atomic_write(File::Spec->catfile($dir, 'no', 'dir', 'x.txt'), 'x');
    is($ok, 0, 'write into a missing directory fails');
    like($err, qr/tempfile|Cannot create a temporary file/, 'error reports the temp file problem');

    # Failure: no path.
    ($ok, $err) = PACSafe::atomic_write(undef, 'x');
    is($ok, 0, 'write without a path fails');
}

###############################################################################
# atomic_nstore()
###############################################################################

{
    my $dir = tempdir(CLEANUP => 1);
    my $path = File::Spec->catfile($dir, 'store.nfreeze');
    my $data = { a => 1, b => [qw(x y)], c => { deep => 'value' } };

    my ($ok, $err) = PACSafe::atomic_nstore($data, $path);
    is($ok, 1, 'atomic_nstore succeeds') or diag $err;
    is(file_mode($path), '600', 'stored file has mode 0600');
    is_deeply(retrieve($path), $data, 'Storable round-trip is identical');

    my @left = grep { $_ =~ m/\Apacsafe_/ } glob(File::Spec->catfile($dir, '*'));
    is(scalar @left, 0, 'no temporary files left behind after nstore');

    # Failure: missing directory.
    ($ok, $err) = PACSafe::atomic_nstore($data, File::Spec->catfile($dir, 'no', 'x'));
    is($ok, 0, 'nstore into a missing directory fails');
    like($err, qr/tempfile|Cannot create a temporary file/, 'nstore error is reported');

    # Failure: no data / no path.
    ($ok, $err) = PACSafe::atomic_nstore(undef, $path);
    is($ok, 0, 'nstore without data fails');
    ($ok, $err) = PACSafe::atomic_nstore($data, undef);
    is($ok, 0, 'nstore without a path fails');
}

###############################################################################
# log_relpath_clean()
###############################################################################

is(PACSafe::log_relpath_clean('session.log'), 'session.log', 'plain file name passes');
is(PACSafe::log_relpath_clean('sub/dir/name.log'), 'sub/dir/name.log', 'subdirectories are allowed');
is(PACSafe::log_relpath_clean('./name.log'), 'name.log', 'harmless ./ prefix is stripped');
is(PACSafe::log_relpath_clean(undef), undef, 'undef is rejected');
is(PACSafe::log_relpath_clean(''), undef, 'empty name is rejected');
is(PACSafe::log_relpath_clean('/etc/passwd'), undef, 'absolute path is rejected');
is(PACSafe::log_relpath_clean('../../.bashrc'), undef, '.. component is rejected');
is(PACSafe::log_relpath_clean('sub/../../x'), undef, '.. in the middle is rejected');
is(PACSafe::log_relpath_clean(".."), undef, 'a lone .. is rejected');
is(PACSafe::log_relpath_clean("name\0.log"), undef, 'NUL byte is rejected');
is(PACSafe::log_relpath_clean("name\n.log"), undef, 'newline is rejected');

###############################################################################
# valid_script_name()
###############################################################################

is(PACSafe::valid_script_name('myscript'), 'myscript', 'plain name passes');
is(PACSafe::valid_script_name('my-script_1'), 'my-script_1', 'dash and underscore pass');
is(PACSafe::valid_script_name('myscript.pl'), 'myscript', 'trailing .pl is stripped');
is(PACSafe::valid_script_name('script.PL'), undef, 'uppercase .PL is not stripped, the dot is rejected');
is(PACSafe::valid_script_name(undef), undef, 'undef is rejected');
is(PACSafe::valid_script_name(''), undef, 'empty name is rejected');
is(PACSafe::valid_script_name('.pl'), undef, 'only the extension is rejected');
is(PACSafe::valid_script_name('../../etc/x'), undef, 'path traversal is rejected');
is(PACSafe::valid_script_name('a/b'), undef, 'separator is rejected');
is(PACSafe::valid_script_name('/abs/path'), undef, 'absolute path is rejected');
is(PACSafe::valid_script_name('.hidden'), undef, 'leading dot is rejected');
is(PACSafe::valid_script_name('-option'), undef, 'leading dash is rejected');
is(PACSafe::valid_script_name('has space'), undef, 'space is rejected');
is(PACSafe::valid_script_name('cyрилл'), undef, 'non-ASCII is rejected');

done_testing();
