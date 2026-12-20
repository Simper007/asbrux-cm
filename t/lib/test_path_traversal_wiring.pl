#!/usr/bin/perl
#
# Wiring tests for the BUG-06/BUG-07 path-traversal fixes:
#   - PACUtils::_sessionLogPath() validates the substituted session log
#     pattern (PACSafe::log_relpath_clean does the name check; unit-level
#     coverage lives in test_pacsafe.pl) and falls back to '/dev/null'
#     with a STDERR warning when the pattern is unusable.
#   - PACTerminal builds _LOGFILE through _sessionLogPath() in both the
#     per-connection and the global-defaults branch, so a crafted pattern
#     (or a substituted value like the connection name) can no longer
#     write outside the configured logs folder.
#   - PACScripts validates the user-typed "New script" name with
#     PACSafe::valid_script_name() before joining it with $SCRIPTS_DIR.
#
# PACTerminal/PACScripts are GUI modules and cannot be loaded headlessly,
# so their call sites are pinned with source anchors (the pattern
# established by test_subst_regression.pl); _sessionLogPath() itself is
# exercised behaviourally, including the WARN + '/dev/null' fallback.
#
# Usage:
#   DISPLAY=:0 prove -Ilib t/lib/test_path_traversal_wiring.pl
#

use strict;
use warnings;
use utf8;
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

###############################################################################
# helpers
###############################################################################

# Run $code with STDERR redirected to a scalar; return what it printed.
sub capture_stderr (&) {
    my ($code) = @_;
    my $captured = '';
    open(my $cap, '>', \$captured) or die "cannot open the memory handle: $!";
    local *STDERR = $cap;
    $code->();
    close($cap);
    return $captured;
}

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or die "cannot read $path: $!";
    local $/;
    my $text = <$fh>;
    close($fh);
    return $text;
}

###############################################################################
# _sessionLogPath(): behaviour
###############################################################################

subtest 'session log path: valid patterns join with the folder' => sub {
    my $err = capture_stderr {
        is(PACUtils::_sessionLogPath('/var/log/asbru', 'session.log', 'test'),
            '/var/log/asbru/session.log',
            'a plain file name joins with the logs folder');
        is(PACUtils::_sessionLogPath('/var/log/asbru', 'sub/dir/session.log', 'test'),
            '/var/log/asbru/sub/dir/session.log',
            'harmless subdirectories are kept');
        is(PACUtils::_sessionLogPath('/var/log/asbru', './session.log', 'test'),
            '/var/log/asbru/session.log',
            'a leading ./ is stripped');
        is(PACUtils::_sessionLogPath('/var/log/asbru', 'my log 2026.txt', 'test'),
            '/var/log/asbru/my log 2026.txt',
            'spaces in the name are fine');
        # The default pattern after _subst() with well-formed values.
        is(PACUtils::_sessionLogPath($ENV{ASBRU_CFG} . '/session_logs',
                'TESTUUID_TestConn_20261220_101112.txt', 'test'),
            $ENV{ASBRU_CFG} . '/session_logs/TESTUUID_TestConn_20261220_101112.txt',
            'the substituted default pattern stays inside the folder');
    };
    is($err, '', 'no warning is printed for valid patterns');
};

subtest 'session log path: traversal patterns fall back to /dev/null + WARN' => sub {
    my @bad = (
        ['../../.bashrc',     '.. component escapes the folder'],
        ['sub/../../x.log',   '.. in the middle escapes the folder'],
        ['..',                'a lone .. is not a log name'],
        ['/etc/cron.d/x.log', 'an absolute path escapes the folder'],
        ['C:\\windows\\x.log', 'a Windows drive letter is rejected'],
        ['',                  'an empty pattern is unusable'],
        ["a\0b.log",          'a NUL byte is rejected'],
        ["a\nb.log",          'a newline is rejected'],
    );
    for my $case (@bad) {
        my ($pattern, $desc) = @$case;
        my $err = capture_stderr {
            is(PACUtils::_sessionLogPath('/var/log/asbru', $pattern, 'connection TESTUUID'),
                '/dev/null',
                "$desc -> '/dev/null'");
        };
        like($err, qr/Invalid session log pattern/, "$desc -> WARN on STDERR");
        like($err, qr/connection TESTUUID/, "$desc -> the warning names the scope");
    }
};

subtest 'session log path: undef pattern falls back too' => sub {
    my $err = capture_stderr {
        is(PACUtils::_sessionLogPath('/var/log/asbru', undef, 'the global defaults'),
            '/dev/null', 'undef -> /dev/null');
    };
    like($err, qr/Invalid session log pattern/, 'undef -> WARN on STDERR');
    like($err, qr/the global defaults/, 'undef -> the warning names the scope');
};

###############################################################################
# wiring anchors: the GUI call sites (source-pinned, see the header)
###############################################################################

subtest 'anchor: PACTerminal builds _LOGFILE through _sessionLogPath' => sub {
    my $pt = slurp(File::Spec->catfile($Bin, '..', '..', 'lib', 'PACTerminal.pm'));
    ok(defined $pt, 'PACTerminal source located');

    # Count assignments only: the constructor comment also mentions the
    # helper's name.
    my $calls = () = $pt =~ /= _sessionLogPath\(/g;
    is($calls, 2,
        'both the per-connection and the defaults branch call _sessionLogPath');

    unlike($pt, qr/\{\_LOGFILE\}\s*\.=\s*_subst\(/,
        'the old raw folder . "/" . _subst(pattern) concatenation is gone');

    # The fallback sentinel must stay the "no logging" default.
    like($pt, qr/\{\_LOGFILE\}\s*=\s*'\/dev\/null'/,
        'the no-logging default is still /dev/null');
};

subtest 'anchor: PACScripts validates the New-script name before use' => sub {
    my $ps = slurp(File::Spec->catfile($Bin, '..', '..', 'lib', 'PACScripts.pm'));
    ok(defined $ps, 'PACScripts source located');

    like($ps, qr/use PACSafe qw\(valid_script_name\);/,
        'PACScripts imports valid_script_name');

    my ($handler) = $ps =~ /btnadd\}->signal_connect\('clicked' => sub \{(.*?)\n    \}\);/s;
    ok(defined $handler, 'the btnadd handler source located');

    my $val_pos = index($handler, 'valid_script_name($name)');
    my $open_pos = index($handler, 'open(F,">:utf8","$SCRIPTS_DIR/$name.pl")');
    ok($val_pos >= 0, 'the handler validates the name with valid_script_name');
    ok($open_pos >= 0, 'the handler still opens "$SCRIPTS_DIR/$name.pl"');
    ok($val_pos < $open_pos,
        'validation runs before the file is opened');
    like($handler, qr/\$name = \$clean;/,
        'the cleaned name replaces the raw one for every later use');
    like($handler, qr/Invalid script name/,
        'an invalid name gets a user-facing error');
};

done_testing();
