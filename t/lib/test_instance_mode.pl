#!/usr/bin/env perl
#
# Unit tests for the single-instance enforcement helpers in PACMain:
#   - _peekAllowMoreInstances()  (reads the persisted config before _CFG loads)
#   - _remoteCommandForOpts()    (maps CLI options to GApplication messages)
#
# Usage:
#   perl t/lib/test_instance_mode.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use File::Temp qw(tempdir);
use Storable qw(nstore);
use Cwd qw(abs_path);

# PACEdit/PACMethod resolve lib/method modules through FindBin's $RealBin,
# which would otherwise point at this test's directory (t/lib) instead of
# the repo root.  Override the FindBin globals before PACMain is compiled.
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
}

# Hard require on purpose: wrapping this in eval + skip_all would silently
# skip the whole file whenever PACMain fails to load, masking real
# regressions instead of reporting them.
require PACMain;

my $tmp = tempdir(CLEANUP => 1);

sub write_cfg {
    my ($name, $cfg) = @_;
    my $path = "$tmp/$name";
    nstore($cfg, $path) or die "cannot write $path: $!";
    return $path;
}

###################################################################
# _peekAllowMoreInstances
###################################################################

my $p_on  = write_cfg('on.nfreeze',  { defaults => { 'allow more instances' => 1 } });
my $p_off = write_cfg('off.nfreeze', { defaults => { 'allow more instances' => 0 } });
my $p_nod = write_cfg('nod.nfreeze', { defaults => { 'theme' => 'asbru-dark' } });
my $p_emp = write_cfg('emp.nfreeze', {});

is(PACMain::_peekAllowMoreInstances($p_on),  1, 'flag=1 -> 1');
is(PACMain::_peekAllowMoreInstances($p_off), 0, 'flag=0 -> 0');
is(PACMain::_peekAllowMoreInstances($p_nod), 0, 'missing key -> 0 (default off)');
is(PACMain::_peekAllowMoreInstances($p_emp), 0, 'empty config -> 0');
is(PACMain::_peekAllowMoreInstances("$tmp/missing.nfreeze"), 0, 'missing file -> 0');

my $p_bad = "$tmp/bad.nfreeze";
open(my $fh, '>', $p_bad) or die "cannot create $p_bad: $!";
print $fh "this is not a Storable file\n";
close $fh;
is(PACMain::_peekAllowMoreInstances($p_bad), 0, 'corrupt file -> 0 (safe default)');

###################################################################
# _remoteCommandForOpts
###################################################################

my $cmd = sub { return [ PACMain::_remoteCommandForOpts(@_) ] };

is_deeply($cmd->([]), ['show-conn', ''], 'no options -> show-conn');
is_deeply($cmd->(['--no-splash']), ['show-conn', ''], 'non-actionable option -> show-conn');
is_deeply($cmd->(['--start-shell']), ['start-shell', ''], '--start-shell');
is_deeply($cmd->(['--quick-conn']),  ['quick-conn', ''],  '--quick-conn');
is_deeply($cmd->(['--preferences']), ['preferences', ''], '--preferences');
is_deeply($cmd->(['--scripts']),     ['scripts', ''],     '--scripts');
is_deeply($cmd->(['--start-script=my.pl']), ['start-script', 'my.pl'], '--start-script=path');
is_deeply($cmd->(['--edit-uuid=abc-123']),  ['edit-uuid', 'abc-123'],  '--edit-uuid=uuid');
is_deeply($cmd->(['--start-uuid=abc-123']), ['start-uuid', 'abc-123'], '--start-uuid=uuid');
is_deeply($cmd->(['--start-uuid=abc-123:clu']), ['start-uuid', 'abc-123:clu'],
           '--start-uuid=uuid:cluster keeps the cluster part');

# First actionable option wins, regardless of position
is_deeply($cmd->(['--no-splash', '--start-shell']), ['start-shell', ''], 'actionable option found after noise');
is_deeply($cmd->(['--preferences', '--start-uuid=x']), ['preferences', ''], 'first actionable option wins');

# --password must never be forwarded to the running instance
is_deeply($cmd->(['--password=secret123']), ['show-conn', ''],
          '--password alone is not actionable and its value is not forwarded');

# Defensive: non-array argument
is_deeply($cmd->(undef), ['show-conn', ''], 'undef argument -> show-conn');
is_deeply($cmd->('start-shell'), ['show-conn', ''], 'non-array reference -> show-conn');

###################################################################
# _isHeadlessDiagnosticOpts
#
# Headless diagnostics must bypass the early remote exit so they keep
# working while an instance is running.  Patterns mirror the handlers:
# --dump-uuid needs a value, --list-uuids is exact.
###################################################################

ok( PACMain::_isHeadlessDiagnosticOpts(['--dump-uuid=abc-123']),
    '--dump-uuid=uuid is headless' );
ok( PACMain::_isHeadlessDiagnosticOpts(['--list-uuids']),
    '--list-uuids is headless' );
ok( PACMain::_isHeadlessDiagnosticOpts(['--no-splash', '--dump-uuid=x']),
    'headless option found after noise' );
ok( !PACMain::_isHeadlessDiagnosticOpts(['--start-shell']),
    '--start-shell is not headless' );
ok( !PACMain::_isHeadlessDiagnosticOpts(['--edit-uuid=abc']),
    '--edit-uuid is not headless' );
ok( !PACMain::_isHeadlessDiagnosticOpts([]),
    'no options -> not headless' );
ok( !PACMain::_isHeadlessDiagnosticOpts(undef),
    'undef argument -> not headless' );
ok( !PACMain::_isHeadlessDiagnosticOpts('--list-uuids'),
    'scalar argument -> not headless' );
ok( !PACMain::_isHeadlessDiagnosticOpts(['--dump-uuid=']),
    '--dump-uuid= with empty value is not headless (handler requires non-empty)' );
ok( !PACMain::_isHeadlessDiagnosticOpts(['--dump-uuid']),
    '--dump-uuid without value is not headless (handler requires =uuid)' );
ok( !PACMain::_isHeadlessDiagnosticOpts(['--list-uuids=x']),
    '--list-uuids=x is not headless (handler is exact match)' );

###################################################################
# _appId
#
# The D-Bus id must stay fork-specific: upstream asbru-cm owns
# 'org.asbru-cm.main', and reusing it made AsbruX exit with
# "AsbruX is already running." whenever upstream was running.
###################################################################

is(PACMain::_appId(0), 'org.asbrux-cm.main', 'base id is fork-specific');
isnt(PACMain::_appId(0), 'org.asbru-cm.main', 'does not share the upstream id');
like(PACMain::_appId(0), qr/^[A-Za-z_][A-Za-z0-9_-]*(\.[A-Za-z_][A-Za-z0-9_-]*)+$/,
     'base id is a valid D-Bus bus name');
like(PACMain::_appId(1), qr/^org\.asbrux-cm\.main\.p\d+$/, 'allow-more suffix is per-PID');
is(PACMain::_appId(undef), 'org.asbrux-cm.main', 'undef means single-instance id');

done_testing();
