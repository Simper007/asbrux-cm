#!/usr/bin/perl
#
# Regression tests for run_cmd() (BUG-02 deadlock + missing timeout, OPT-05).
#
# The old implementation slurped stdout to EOF first and only then read
# stderr, and wrote the whole stdin payload up front:
#   - a child that writes more than the pipe buffer (64 KiB) to stderr
#     while the parent is blocked reading stdout deadlocks forever,
#   - a large stdin payload can block the same way,
#   - a child that exits early and closes its stdin can kill the parent
#     with SIGPIPE (default disposition),
#   - a hung child hung the GUI: there was no timeout at all.
#
# The fixed implementation drains stdout/stderr concurrently via IO::Select,
# writes stdin from the same loop in chunks, ignores SIGPIPE after the fork,
# enforces an OPTIONAL timeout (SIGTERM -> grace -> SIGKILL, exit code 124)
# and caps captured output. The default stays "no timeout": long-lived
# callers (ssh -f tunnels, interactive sessions) must not be cut.
#
# Every child below is a tiny perl/sh program - no user-facing binaries are
# launched. Every run_cmd() call is alarm-guarded: a regression to a
# blocking read must fail the test, not hang prove.
#
# The last group of subtests covers the follow-up review findings: the
# orphan-drain select-set bug (closed fds must leave the select set),
# garbage-timeout normalization without warnings, the truncation-note line
# separator, and the remaining option surfaces (flat-list form, timeout
# combined with stdin, the stderr-side truncation note).
#
# Usage:
#   DISPLAY=:0 prove -Ilib t/lib/test_run_cmd_deadlock.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($Bin);
use File::Spec;
use Cwd ();
use Time::HiRes ();

use Test::More;

if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACUtils initializes Gtk3)';
}
unshift @INC, map { File::Spec->catdir($Bin, '..', '..', $_) } qw(lib lib/ex lib/method);
use File::Temp ();
$ENV{ASBRU_CFG} ||= File::Temp::tempdir('asbrux-unittest-XXXX', TMPDIR => 1, CLEANUP => 1);
require PACUtils;

# Alarm-guarded run_cmd(): $opt{_alarm} seconds before the test fails with
# "did not return" instead of hanging the suite.
my $run = sub {
    my (%opt) = @_;
    my $alarm = delete $opt{_alarm} // 20;
    my @res;
    my $fired;
    my $ran = eval {
        local $SIG{ALRM} = sub {
            $fired = 1;
            die "TIMEOUT: run_cmd did not return within ${alarm}s"
              . " (blocking-read regression?)\n";
        };
        alarm $alarm;
        @res = PACUtils::run_cmd(\%opt);
        1;
    };
    alarm 0;
    die $@ unless $ran;
    # If the alarm fired inside run_cmd() but an inner eval caught the die,
    # the call still "returned" normally - fail the test anyway instead of
    # passing with garbage results.
    die "TIMEOUT: run_cmd did not return within ${alarm}s"
      . " (blocking-read regression; alarm swallowed by an inner eval)\n"
        if $fired;
    return @res;
};

subtest 'stderr flood drains concurrently (the classic deadlock)' => sub {
    # 256 KiB on stderr exceeds the 64 KiB pipe buffer: the old code blocked
    # in <STDOUT> while the child blocked on the full stderr pipe. The flood
    # is generated inside the child - a single argv element over 128 KiB
    # would not even exec (Linux MAX_ARG_STRLEN).
    my $flood = 'E' x (256 * 1024);
    my ($out, $err, $code) = $run->(
        argv  => [$^X, '-e', q{print STDERR 'E' x (256 * 1024); print "done"}],
        env   => {},
        _alarm => 20,
    );
    is($code, 0, 'flood child exited cleanly');
    is($out, 'done', 'stdout captured alongside the flood');
    is(length($err), length($flood), 'full stderr flood captured');
    is($err, $flood, 'stderr bytes identical');
};

subtest 'stdin flood round-trips through the chunked writer' => sub {
    my $payload = join '', map { chr(ord('a') + ($_ % 26)) } 1 .. (192 * 1024);
    my ($out, $err, $code) = $run->(
        argv  => [$^X, '-e', 'local $/; my $d = <STDIN>; print $d;'],
        stdin => $payload,
        env   => {},
        _alarm => 20,
    );
    is($code, 0, 'echo child exited cleanly');
    is($out, $payload, 'large stdin echoed back byte-identical');
};

subtest 'child closing stdin early does not kill us (SIGPIPE)' => sub {
    # The child exits immediately; the parent still has 128 KiB queued on
    # the stdin pipe. With the default SIGPIPE disposition that would kill
    # the whole GUI process.
    my $payload = 'X' x (128 * 1024);
    my ($out, $err, $code) = $run->(
        argv  => [$^X, '-e', 'exit 0'],
        stdin => $payload,
        env   => {},
        _alarm => 15,
    );
    is($code, 0, 'run_cmd returned (parent survived SIGPIPE)');
    is($out, '', 'no stdout from the early-exiting child');
};

subtest 'timeout: SIGTERM path, code 124' => sub {
    my $t0 = Time::HiRes::time();
    my ($out, $err, $code) = $run->(
        argv    => [$^X, '-e', 'sleep 30'],
        env     => {},
        timeout => 1,
        _alarm  => 15,
    );
    my $elapsed = Time::HiRes::time() - $t0;
    is($code, 124, 'timed-out child reported as 124');
    like($err, qr/run_cmd: timeout after 1s/, 'timeout note in stderr');
    like($err, qr/SIGTERM/, 'note says SIGTERM was sent');
    cmp_ok($elapsed, '<', 10, 'returned promptly (no waiting for sleep 30)');
    cmp_ok($elapsed, '>=', 0.9, 'waited roughly the timeout');
};

subtest 'timeout: TERM-ignoring child gets SIGKILL after the grace' => sub {
    local $PACUtils::_RUN_CMD_KILL_GRACE = 1;
    my $t0 = Time::HiRes::time();
    my ($out, $err, $code) = $run->(
        argv    => [$^X, '-e', q{$SIG{TERM} = 'IGNORE'; sleep 30}],
        env     => {},
        timeout => 1,
        _alarm  => 15,
    );
    my $elapsed = Time::HiRes::time() - $t0;
    is($code, 124, 'killed child reported as 124');
    like($err, qr/SIGKILL/, 'note says SIGKILL was needed');
    cmp_ok($elapsed, '<', 10, 'returned within TERM + grace + margin');
    cmp_ok($elapsed, '>=', 1.5, 'grace period elapsed before SIGKILL');
};

subtest 'default is unlimited: a 2s child is NOT cut' => sub {
    # Guards the ssh -f / long-running-session callers: with no timeout
    # option the command must run to completion, however long it takes.
    my ($out, $err, $code) = $run->(
        argv   => [$^X, '-e', 'sleep 2; print "late"',],
        env    => {},
        _alarm => 15,
    );
    is($code, 0, 'long child completed');
    is($out, 'late', 'late output captured');
};

subtest 'output cap truncates and notes it' => sub {
    local $PACUtils::_RUN_CMD_MAX_BYTES = 1024;
    my ($out, $err, $code) = $run->(
        argv  => [$^X, '-e', 'print "O" x 4096'],
        env   => {},
        _alarm => 15,
    );
    is($code, 0, 'capped child exited cleanly (drain never stopped)');
    is(length($out), 1024, 'stdout capped at the limit');
    is($out, 'O' x 1024, 'cap keeps the first bytes');
    like($err, qr/run_cmd: output truncated after 1024 bytes/,
        'truncation note in stderr');
};

subtest 'regressions: basics, 127, cwd, signal death' => sub {
    # Well-formed, below-cap results must stay byte-identical to the old
    # implementation, including the ($out, $err, $code) order.
    my ($out, $err, $code) = $run->(
        argv => ['/bin/sh', '-c', 'printf hello'],
        env  => {},
    );
    is($out, 'hello', 'basic stdout byte-identical');
    is($err, '', 'basic stderr empty');
    is($code, 0, 'basic exit code 0');

    ($out, $err, $code) = $run->(
        argv => ['/bin/sh', '-c', 'printf "a\nb\n"; printf oops 1>&2; exit 3'],
        env  => {},
    );
    is($out, "a\nb\n", 'multiline stdout byte-identical');
    is($err, 'oops', 'stderr captured');
    is($code, 3, 'non-zero exit code preserved');

    # Empty argv: open3 dies before forking - 127 contract preserved.
    ($out, $err, $code) = $run->(argv => [], env => {});
    is($code, 127, 'empty argv still reports 127');
    is($out, '', 'empty argv: no output');
    like($err, qr/Failed to execute/, 'empty argv: failure note kept');

    # cwd option still honoured.
    my $dir = File::Temp::tempdir('asbrux-runcmd-cwd-XXXX', TMPDIR => 1, CLEANUP => 1);
    ($out, $err, $code) = $run->(
        argv => ['/bin/sh', '-c', 'pwd'],
        cwd  => $dir,
        env  => {},
    );
    chomp $out;
    is(Cwd::abs_path($out), Cwd::abs_path($dir), 'child ran in the requested cwd');

    # A child killed by a signal reports 128+signo (the old code reported
    # 0 because $?>>8 drops the signal bits).
    ($out, $err, $code) = $run->(
        argv => [$^X, '-e', 'kill "TERM", $$; sleep 1'],
        env  => {},
    );
    is($code, 143, 'signal death reported as 128+signo');
};

subtest 'orphan drain: closed fds leave the select set' => sub {
    # The timeout SIGTERM's the direct child while its forked holder keeps
    # the pipes, so the orphan phase runs. The holder closes its stdout
    # copy DURING the orphan window (stdout then EOFs there) and writes to
    # stderr a moment later while still holding that pipe. If the closed
    # stdout fd stayed in the select set, the next can_read() would run
    # select() on a bad descriptor - IO::Select 1.52 turns that into an
    # empty result with no warning, so the orphan drain would silently spin
    # to the end of its window and lose the buffered stderr data.
    # (Timing: TERM at 0.3s, holder closes stdout at ~0.45s, writes stderr
    # at ~0.52s - inside the 0.25s orphan window that starts at ~0.31s.)
    my ($out, $err, $code) = $run->(
        argv    => [$^X, '-e',
                    'my $pid = fork(); die "fork: $!" unless defined $pid;'
                  . 'if ($pid) { select(undef, undef, undef, 10); exit 0; }'
                  . 'select(undef, undef, undef, 0.45);'
                  . 'close STDOUT;'
                  . 'select(undef, undef, undef, 0.07);'
                  . 'print STDERR "holder\n";'
                  . 'select(undef, undef, undef, 0.2); exit 0;'],
        env     => {},
        timeout => 0.3,
        _alarm  => 15,
    );
    is($code, 124, 'timed-out child reported as 124');
    like($err, qr/\bholder\b/,
        'orphan-phase stderr from the surviving stream is captured');
    like($err, qr/run_cmd: timeout after/, 'timeout note appended');
    is($out, '', 'no stdout (the holder closed its copy)');
};

subtest 'timeout normalization: garbage means unlimited, no warnings' => sub {
    my @warns;
    local $SIG{__WARN__} = sub { push @warns, @_ };
    my @bad = (
        [undef,   'undef'],
        [0,       'zero'],
        [-3,      'negative'],
        ['abc',   'garbage'],
        ['12abc', 'half-numeric'],
        ['',      'empty string'],
        ['1e3',   'exponent notation'],
        ['1.2.3', 'two dots'],
    );
    for my $case (@bad) {
        my ($bad_t, $desc) = @$case;
        my ($out, $err, $code) = $run->(
            argv    => [$^X, '-e', 'print "normalized"'],
            env     => {},
            timeout => $bad_t,
            _alarm  => 15,
        );
        is($code, 0, "timeout => $desc: normal exit");
        is($out, 'normalized', "timeout => $desc: output intact");
        is($err, '', "timeout => $desc: no spurious note");
    }
    is_deeply(\@warns, [], q{no "isn't numeric" warnings leaked to STDERR});
};

subtest 'stderr cap truncates and notes it on its own line' => sub {
    local $PACUtils::_RUN_CMD_MAX_BYTES = 1024;
    my ($out, $err, $code) = $run->(
        argv  => [$^X, '-e', 'print STDERR "E" x 4096'],
        env   => {},
        _alarm => 15,
    );
    is($code, 0, 'capped child exited cleanly');
    is($out, '', 'stdout untouched');
    is(substr($err, 0, 1024), 'E' x 1024, 'cap keeps the first stderr bytes');
    like($err, qr/\nrun_cmd: stderr truncated after 1024 bytes\n\z/,
        'stderr truncation note appended on its own line');
};

subtest 'timeout together with stdin' => sub {
    my ($out, $err, $code) = $run->(
        argv    => [$^X, '-e', 'local $/; my $d = <STDIN>; print "got:$d"'],
        stdin   => "payload\n",
        env     => {},
        timeout => 5,
        _alarm  => 15,
    );
    is($code, 0, 'stdin echo child exited cleanly');
    is($out, "got:payload\n", 'stdin captured under an active timeout');
    is($err, '', 'no spurious stderr');
};

subtest 'flat-list option form' => sub {
    # run_cmd() accepts both {argv => [...], ...} and argv => [...], ...;
    # the child is trivial, so no alarm guard is needed here.
    my ($out, $err, $code) = PACUtils::run_cmd(
        argv    => [$^X, '-e', 'print "flat"'],
        env     => {},
        timeout => 5,
    );
    is($code, 0, 'flat-list form executed');
    is($out, 'flat', 'flat-list form captured stdout');
    is($err, '', 'flat-list form: clean stderr');
};

done_testing();
