#!/usr/bin/env perl
#
# Test PACUtils::open_path() integration.
#
# open_path() hands the file to the desktop default handler via xdg-open.
# On a real desktop that pops up an editor or window, so the test puts a
# stub xdg-open early on PATH and only checks that open_path resolves and
# invokes it with the file path.
#
# Usage:
#   perl t/lib/test_open_integration.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Temp qw(tempdir);

use PACUtils;

my $stubdir = tempdir(CLEANUP => 1);
my $marker = "$stubdir/called.txt";

open my $stub, '>', "$stubdir/xdg-open" or die $!;
print {$stub} "#!/bin/sh\nprintf '%s\n' \"\$@\" > '$marker'\nexit 0\n";
close $stub;
chmod 0755, "$stubdir/xdg-open";

$ENV{PATH} = "$stubdir:$ENV{PATH}";
my $xdg = PACUtils::which_cached('xdg-open');
unless (defined $xdg && $xdg eq "$stubdir/xdg-open") {
    plan skip_all => 'cannot stub xdg-open on PATH (got: ' . ($xdg // 'undef') . ')';
}

my $tmp = "$stubdir/open_target.txt";
open my $fh, '>', $tmp or die $!;
print {$fh} "hello";
close $fh;

ok(PACUtils::open_path($tmp), 'open_path invokes the handler');

ok(-f $marker, 'the handler was actually invoked');
open my $m, '<', $marker or die $!;
my $called = do { local $/; <$m> };
close $m;
chomp $called;
is($called, $tmp, 'the handler received the file path');

done_testing();