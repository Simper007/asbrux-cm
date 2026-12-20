#!/usr/bin/perl
#
# Regression tests for _subst() (BUG-03).
#
# The old implementation looped "while (s///g)" over every token family and
# interpolated user values straight into the replacement, so:
#   - a value containing its own token (e.g. a password with '<PASS>') looped
#     forever and hung the GUI / connection process,
#   - repeated tokens re-opened a dialog / re-ran a command per occurrence,
#   - unquoted '<CTRL_...>', '<TEE:...>', '<PIPE:...>' removal patterns treated
#     captured text as a regex (metacharacters matched the wrong token, or an
#     unbalanced '(' killed the pattern at runtime),
#   - cyclic '<GV:...>'/'<V:...>'/'<ENV:...>' chains never terminated.
#
# The fixed implementation uses single /ge passes with memoisation for the
# interactive families, \Q...\E for token matching and a per-family pass limit
# for the transitive ones. Every _subst() call below is alarm-guarded: a
# regression to an unbounded loop must fail the test, not hang prove.
#
# Usage:
#   DISPLAY=:0 prove -Ilib t/lib/test_subst_regression.pl
#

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
use Storable qw(dclone);

my $UUID = 'TESTUUID';

my $CFG = {
    defaults => {
        'global variables' => {
            GV1      => { value => 'gv-one' },
            CHAIN_A  => { value => 'chain-<GV:CHAIN_B>' },
            CHAIN_B  => { value => 'chain-b-final' },
            SELF_GV  => { value => 'loop-<GV:SELF_GV>' },
            'A.B'    => { value => 'dot-gv' },
            'WE(IRD' => { value => 'paren-gv' },
        },
        keepass => { use_keepass => 0 },
    },
    environments => {
        $UUID => {
            name       => 'TestConn',
            title      => 'Test Title',
            ip         => '10.0.0.1',
            port       => '22',
            user       => 'testuser',
            pass       => 'testpass',
            'auth type' => 'password',
            'method'   => 'ssh',
            'connection options' => {},
            variables  => [
                { txt => 'var-zero' },
                { txt => 'self-<V:1>' },
            ],
        },
    },
};

########################################################################
# helpers
########################################################################

my (@ask_queue, @ask_log, @cmd_queue, @cmd_log);

sub reset_mocks {
    @ask_queue = ();
    @ask_log   = ();
    @cmd_queue = ();
    @cmd_log   = ();
}

# Alarm-guarded _subst() so a substitution-loop regression fails instead of
# hanging the suite. $want_list selects the call context (list vs scalar).
sub call_subst {
    my ($want_list, @args) = @_;
    my @res;
    my $ok = eval {
        local $SIG{ALRM} = sub {
            die "TIMEOUT: _subst() did not return within 5s"
              . " (BUG-03 regression: unbounded substitution loop?)\n";
        };
        alarm 5;
        if ($want_list) {
            @res = PACUtils::_subst(@args);
        } else {
            $res[0] = PACUtils::_subst(@args);
        }
        1;
    };
    alarm 0;
    die $@ unless $ok;
    return $want_list ? @res : $res[0];
}

# Run $code with STDERR captured in memory; returns ($stderr, @result).
sub capture_stderr {
    my ($code) = @_;
    my $stderr = '';
    my @ret;
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        @ret = $code->();
    }
    return ($stderr, @ret);
}

########################################################################
# mocked dialogs / commands for the duration of the suite
########################################################################
{
    no warnings 'redefine';
    no warnings 'once';    # local *Pkg::sub = ... glob assignment

    # _wEnterValue(parent, lblup, lbldown, default, ...) -> list: (val, pos),
    # scalar: val; cancel: (undef, -1). Responses come from @ask_queue; an
    # empty queue means "cancel".
    local *PACUtils::_wEnterValue = sub {
        my ($parent, $lblup, $lbldown, $default) = @_;
        push @ask_log, { lblup => $lblup, lbldown => $lbldown, default => $default };
        my $resp = shift @ask_queue;
        $resp = { val => undef, pos => -1 } unless defined $resp;
        return wantarray ? ($resp->{val}, $resp->{pos}) : $resp->{val};
    };

    # run_cmd({argv => [...]}) -> ($out, $err, $code). Outputs come from
    # @cmd_queue; an empty queue yields ''.
    local *PACUtils::run_cmd = sub {
        my ($args) = @_;
        push @cmd_log, [ @{ $args->{argv} } ];
        my $out = shift @cmd_queue;
        $out = '' unless defined $out;
        return ($out, '', 0);
    };

    ############################################################
    # local variables (<NAME>, <PASS>, ...)
    ############################################################
    subtest 'local vars: basic, repeats, self-reference' => sub {
        my ($ret) = call_subst(1,
            '<NAME> <IP> <PORT> <USER> <PASS> / <NAME> <PASS>', $CFG, $UUID);
        is($ret, 'TestConn 10.0.0.1 22 testuser testpass / TestConn testpass',
            'local vars substituted, repeats replaced');

        my $cfg_self = dclone($CFG);
        $cfg_self->{environments}{$UUID}{pass} = 'p<PASS>ss';
        ($ret) = call_subst(1, 'pass=<PASS>', $cfg_self, $UUID);
        is($ret, 'pass=p<PASS>ss',
            'self-referencing <PASS> terminates, value inserted verbatim');
    };

    ############################################################
    # global variables (<GV:...>)
    ############################################################
    subtest 'GV: basic, chain, unknown, metachars, self-reference' => sub {
        my ($ret) = call_subst(1, '<GV:GV1>', $CFG, $UUID);
        is($ret, 'gv-one', 'GV basic substitution');

        ($ret) = call_subst(1, 'a<GV:CHAIN_A>b', $CFG, $UUID);
        is($ret, 'achain-chain-b-finalb',
            'GV chain resolves transitively');

        ($ret) = call_subst(1, '<GV:UNKNOWN_GV>', $CFG, $UUID);
        is($ret, '<GV:UNKNOWN_GV>', 'unknown GV token left intact');

        ($ret) = call_subst(1, '<GV:A.B> vs <GV:AXB>', $CFG, $UUID);
        is($ret, 'dot-gv vs <GV:AXB>',
            'GV name with regex metachars matches literally');

        ($ret) = call_subst(1, '<GV:WE(IRD>', $CFG, $UUID);
        is($ret, 'paren-gv',
            'GV name with unbalanced paren does not break the pattern');

        my ($err, $ret2) = capture_stderr(
            sub { call_subst(1, '<GV:SELF_GV>', $CFG, $UUID) });
        like($err, qr/WARN/,
            'GV self-reference hits the pass limit and warns');
        like($ret2, qr/<GV:SELF_GV>/,
            'GV self-reference terminates with the token left unresolved');
    };

    ############################################################
    # connection variables (<V:#>)
    ############################################################
    subtest 'V: basic, unknown, self-reference' => sub {
        my ($ret) = call_subst(1, '<V:0>', $CFG, $UUID);
        is($ret, 'var-zero', 'V basic substitution');

        ($ret) = call_subst(1, '<V:99>', $CFG, $UUID);
        is($ret, '<V:99>', 'unknown V token left intact');

        my ($err, $ret2) = capture_stderr(
            sub { call_subst(1, '<V:1>', $CFG, $UUID) });
        like($err, qr/WARN/,
            'V self-reference hits the pass limit and warns');
        like($ret2, qr/<V:1>/,
            'V self-reference terminates with the token left unresolved');
    };

    ############################################################
    # environment variables (<ENV:...>)
    ############################################################
    subtest 'ENV: basic, unknown, metachars, self-reference' => sub {
        local $ENV{TEST_ENV_VAR} = 'envval';
        local $ENV{'A.B'}        = 'dotenv';
        local $ENV{SELF_ENV}     = '<ENV:SELF_ENV>';

        my ($ret) = call_subst(1, '<ENV:TEST_ENV_VAR>', $CFG, $UUID);
        is($ret, 'envval', 'ENV basic substitution');

        ($ret) = call_subst(1, '<ENV:DEFINITELY_NOT_SET_XYZ>', $CFG, $UUID);
        is($ret, '<ENV:DEFINITELY_NOT_SET_XYZ>',
            'unknown ENV token left intact');

        ($ret) = call_subst(1, '<ENV:A.B> vs <ENV:AXB>', $CFG, $UUID);
        is($ret, 'dotenv vs <ENV:AXB>',
            'ENV name with regex metachars matches literally');

        my ($err, $ret2) = capture_stderr(
            sub { call_subst(1, '<ENV:SELF_ENV>', $CFG, $UUID) });
        like($err, qr/WARN/,
            'ENV self-reference hits the pass limit and warns');
        like($ret2, qr/<ENV:SELF_ENV>/,
            'ENV self-reference terminates with the token left unresolved');
    };

    ############################################################
    # <ASK:#> — numeric prompt
    ############################################################
    subtest 'ASK:#: memoisation, verbatim insert, cancel' => sub {
        reset_mocks();
        @ask_queue = ({ val => 'zero-val', pos => 0 },
                      { val => 'SHOULD-NOT-BE-USED', pos => 0 });
        my ($ret) = call_subst(1, 'x<ASK:0>y<ASK:0>z', $CFG, $UUID);
        is($ret, 'xzero-valyzero-valz', 'ASK:# repeats substituted');
        is(scalar @ask_log, 1, 'ASK:# memoised: one dialog per unique token');
        ok(defined $ask_log[0]{lblup}, 'ASK:# dialog got a label');

        # A value containing its own token terminates: the ASK:# block is a
        # single pass, so the inserted token is not rescanned there. A later
        # block (ASK:*) may still match it once — bounded by the block
        # structure, never an infinite loop (the old while-loop hung here).
        reset_mocks();
        @ask_queue = ({ val => 'echo<ASK:0>', pos => 0 },
                      { val => 'echo<ASK:0>', pos => 0 });
        ($ret) = call_subst(1, '<ASK:0>', $CFG, $UUID);
        is($ret, 'echoecho<ASK:0>',
            'ASK:# self-referencing value terminates, inserted verbatim');
        is(scalar @ask_log, 2,
            'ASK:# self-reference: bounded dialogs (one per matching block)');

        reset_mocks();
        @ask_queue = ({ val => 'v0', pos => 0 }, { val => 'v1', pos => 0 });
        ($ret) = call_subst(1, '<ASK:0>-<ASK:1>', $CFG, $UUID);
        is($ret, 'v0-v1', 'distinct ASK:# tokens each get a dialog');
        is(scalar @ask_log, 2, 'two dialogs for two tokens');

        reset_mocks();
        @ask_queue = ({ val => undef, pos => -1 });
        ($ret) = call_subst(1, 'a<ASK:0>b', $CFG, $UUID);
        is($ret, undef, 'ASK:# cancel aborts _subst with undef');
    };

    ############################################################
    # <ASK:description|opt1|...> — choice prompt
    ############################################################
    subtest 'ASK:desc|opt: per-occurrence dialog, options, pos' => sub {
        reset_mocks();
        @ask_queue = ({ val => 'beta', pos => 42 });
        my ($ret, $out) = call_subst(1, 'pick <ASK:pick one|alpha|beta> now',
            $CFG, $UUID);
        is($ret, 'pick beta now', 'ASK:desc|opt substituted');
        is($out->{pos}, 42, 'pos recorded from the dialog');
        is(scalar @ask_log, 1, 'one dialog for one token');
        is_deeply($ask_log[0]{default}, ['alpha', 'beta'],
            'options passed to the dialog as a list');

        reset_mocks();
        @ask_queue = ({ val => 'x', pos => 1 }, { val => 'y', pos => 2 });
        ($ret, $out) = call_subst(1, '<ASK:d1|a|b> <ASK:d2|c|d>', $CFG, $UUID);
        is($ret, 'x y', 'each occurrence gets its own dialog (no memoisation)');
        is(scalar @ask_log, 2, 'two dialogs for two occurrences');
        is($out->{pos}, 2, 'pos from the last dialog');

        reset_mocks();
        @ask_queue = ({ val => undef, pos => -1 });
        ($ret, $out) = call_subst(1, '[<ASK:d|a|b>]', $CFG, $UUID);
        is($ret, '[]', 'cancelled ASK:desc|opt becomes an empty string');
        is($out->{pos}, -1, 'pos is -1 on cancel');
    };

    ############################################################
    # <ASK:name> — named prompt
    ############################################################
    subtest 'ASK:*: memoisation, label, cancel' => sub {
        reset_mocks();
        @ask_queue = ({ val => 'host-val', pos => 0 },
                      { val => 'UNUSED', pos => 0 });
        my ($ret) = call_subst(1, 'a<ASK:hostname>b<ASK:hostname>c', $CFG, $UUID);
        is($ret, 'ahost-valbhost-valc', 'ASK:* repeats substituted');
        is(scalar @ask_log, 1, 'ASK:* memoised: one dialog per unique name');
        like($ask_log[0]{lbldown}, qr/hostname/,
            'ASK:* dialog label mentions the variable name');

        reset_mocks();
        @ask_queue = ({ val => undef, pos => -1 });
        ($ret) = call_subst(1, 'a<ASK:hostname>b', $CFG, $UUID);
        is($ret, undef, 'ASK:* cancel aborts _subst with undef');
    };

    ############################################################
    # <CMD:...> — command substitution
    ############################################################
    subtest 'CMD: memoisation, argv, multiline, chomp, verbatim' => sub {
        reset_mocks();
        @cmd_queue = ("line1\nline2", "UNUSED");
        my ($ret) = call_subst(1, '<CMD:date> and <CMD:date>', $CFG, $UUID);
        is($ret, "echo \"line1\nline2\" and echo \"line1\nline2\"",
            'multiline CMD output wrapped in echo "..."');
        is(scalar @cmd_log, 1, 'CMD memoised: one execution per unique command');
        is_deeply($cmd_log[0], ['/bin/sh', '-lc', 'date'],
            'CMD runs via /bin/sh -lc');

        reset_mocks();
        @cmd_queue = ("hello\n");
        ($ret) = call_subst(1, '<CMD:whoami>', $CFG, $UUID);
        is($ret, 'hello', 'CMD output is chomped');

        reset_mocks();
        @cmd_queue = ('cost: $5 @home');
        ($ret) = call_subst(1, '<CMD:price>', $CFG, $UUID);
        is($ret, 'cost: $5 @home',
            'CMD output inserted verbatim ($ and @ are not interpolated)');

        reset_mocks();
        @cmd_queue = ('<CMD:loop>');
        ($ret) = call_subst(1, '<CMD:loop>', $CFG, $UUID);
        is($ret, '<CMD:loop>',
            'CMD output containing its own token terminates');
        is(scalar @cmd_log, 1, 'CMD self-reference: still one execution');
    };

    ############################################################
    # <CTRL_...>, <TEE:...>, <PIPE:...> — removal with %out bookkeeping
    ############################################################
    subtest 'CTRL/TEE/PIPE: removal, %out, metachars' => sub {
        my ($ret, $out) = call_subst(1, '<CTRL_x:y>cmd text', $CFG, $UUID);
        is($ret, 'cmd text', 'CTRL token removed');
        is($out->{ctrl}{ctrl}, 'x', 'ctrl value recorded');
        is($out->{ctrl}{cmd},  'y', 'cmd value recorded');

        ($ret, $out) = call_subst(1, 'a<TEE:logfile>b', $CFG, $UUID);
        is($ret, 'ab', 'TEE token removed');
        is($out->{tee}, 'logfile', 'tee value recorded');

        ($ret, $out) = call_subst(1, '<PIPE:wc -l> text', $CFG, $UUID);
        is($ret, ' text', 'single-arg PIPE token removed');
        is_deeply($out->{pipe}, ['wc -l'], 'pipe value recorded');

        ($ret, $out) = call_subst(1, '<PIPE:cmd:prompt> text', $CFG, $UUID);
        is($ret, ' text', 'two-arg PIPE token removed');
        is_deeply($out->{pipe}, ['cmd'], 'pipe value recorded (two-arg)');
        is($out->{prompt}, 'prompt', 'prompt recorded');

        # regex metacharacters in the captured text must be matched literally:
        # an unbalanced '(' used to break the removal pattern at runtime.
        ($ret) = call_subst(1, '<CTRL_a(b:c> x', $CFG, $UUID);
        is($ret, ' x', 'CTRL with regex metachars removed literally');

        ($ret, $out) = call_subst(1, '<TEE:foo(> x', $CFG, $UUID);
        is($ret, ' x', 'TEE with regex metachars removed literally');
        is($out->{tee}, 'foo(', 'TEE metachar value recorded');

        ($ret) = call_subst(1, '<PIPE:foo(> end', $CFG, $UUID);
        is($ret, ' end', 'PIPE with regex metachars removed literally');
    };

    ############################################################
    # call contracts, asbru_conn path, unknown UUID
    ############################################################
    subtest 'contracts: list/scalar, asbru_conn, unknown UUID' => sub {
        my ($ret, $out) = call_subst(1, 'plain <NAME>', $CFG, $UUID);
        is($ret, 'plain TestConn', 'list context: substituted string');
        is(ref $out, 'HASH', 'list context: out hashref');
        is($out->{pos}, -1, 'pos defaults to -1 without a choice dialog');

        my $sret = call_subst(0, '<NAME>', $CFG, $UUID);
        is($sret, 'TestConn', 'scalar context: string only');

        ($ret) = call_subst(1, '<PASS> <NAME>', $CFG, 'NO_SUCH_UUID');
        is($ret, '<PASS> <NAME>', 'unknown UUID: string returned unchanged');

        local $ENV{GV_FROM_ENV} = 'env-gv';
        my ($aret, $aout) = call_subst(1,
            '<NAME> <GV:GV1> <GV:GV_FROM_ENV> <GV:MISSING_GV> <V:0>'
          . ' <ASK:0> <CMD:date> <TEE:t> <PIPE:p> <CTRL_c:d>',
            $CFG, $UUID, undef, 1);
        is($aret,
            'TestConn gv-one env-gv <GV:MISSING_GV> var-zero'
          . ' <ASK:0> <CMD:date> <TEE:t> <PIPE:p> <CTRL_c:d>',
            'asbru_conn: local/GV/V resolved, interactive tokens untouched');
        is($aout, undef, 'asbru_conn: early scalar return (no out hash)');
    };
}

done_testing();
