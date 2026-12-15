#!/usr/bin/perl
#
# run_cmd() must not leak its sanitized child environment into the GUI process.
#
# Regression test for the one-way PATH/LD_LIBRARY_PATH change that used to make
# later connection launches fail with "client: not found".

use strict;
use warnings;
use FindBin qw($Bin);
use File::Spec;

use Test::More;

if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACUtils initializes Gtk3)';
}
unshift @INC, map { File::Spec->catdir($Bin, '..', '..', $_) } qw(lib lib/ex lib/method);
use File::Temp ();
$ENV{ASBRU_CFG} ||= File::Temp::tempdir('asbrux-unittest-XXXX', TMPDIR => 1, CLEANUP => 1);
require PACUtils;

my $path_before = $ENV{PATH};
my $ld_before   = $ENV{LD_LIBRARY_PATH};

{
    local $ENV{LD_LIBRARY_PATH} = '/tmp/asbru-unit-test-lib';
    my ($out, $err, $code) = PACUtils::run_cmd({
        argv => ['sh', '-c', 'printf %s "$PATH"'],
        env  => {},
    });

    is($code, 0, 'helper command succeeded');
    is($out, '/usr/bin:/bin', 'child gets the sanitized PATH');
    is($ENV{PATH}, $path_before, 'parent PATH restored after run_cmd');
    is($ENV{LD_LIBRARY_PATH}, '/tmp/asbru-unit-test-lib',
       'parent LD_LIBRARY_PATH restored after run_cmd');
}

is($ENV{LD_LIBRARY_PATH}, $ld_before, 'LD_LIBRARY_PATH unchanged outside scope');

{
    my ($out, $err, $code) = PACUtils::run_cmd({
        argv => ['sh', '-c', 'printf %s "$PATH"'],
        env  => { PATH => '/opt/custom/bin:/usr/bin:/bin' },
    });
    is($code, 0, 'helper command with explicit PATH succeeded');
    is($out, '/opt/custom/bin:/usr/bin:/bin', 'caller-supplied PATH is used');
    is($ENV{PATH}, $path_before, 'parent PATH still restored');
}

done_testing();
