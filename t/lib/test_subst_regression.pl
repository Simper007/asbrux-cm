#!/usr/bin/perl
#
# Regression tests for _subst() (BUG-03), its connection-process
# counterpart asbru_conn::subst(), and the _wEnterValue() option-list
# contract those substitutions rely on (review follow-up on 47d0669).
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
    # empty queue means "cancel". The default argument may be an ARRAY
    # reference of options - the real _wEnterValue() supports this since
    # the review follow-up (it used to mistake any reference for its
    # legacy splash-image trigger, see _enterValueOptions() below).
    # NOTE: this mock exercises the in-process cancel contract
    # (val => undef). Over the real WENTER wire a cancel arrives as an
    # empty but defined response, so the subst() abort guards fire
    # in-process only - see the asbru_conn comment.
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

    ############################################################
    # _enterValueOptions() — classification of the _wEnterValue()
    # $default argument (review follow-up on 47d0669: <ASK:desc|opt>
    # passed an ARRAY reference that _wEnterValue() treated as its
    # legacy splash-image trigger). The f7636e1 one-pipe string trigger
    # was rolled back in the next follow-up: non-protocol callers pass
    # arbitrary user strings in this slot, so the string form keeps the
    # legacy two-or-more-pipe threshold; the WENTER wire list is
    # converted to an ARRAY reference by the PACTerminal handler.
    ############################################################
    subtest 'enter-value options: array ref, legacy pipe string, plain text' => sub {
        is_deeply([ PACUtils::_enterValueOptions(['alpha', 'beta']) ],
            ['alpha', 'beta'], 'ARRAY reference is taken as the option list');
        is_deeply([ PACUtils::_enterValueOptions([]) ], [],
            'empty ARRAY reference yields no options');
        is_deeply([ PACUtils::_enterValueOptions('alpha|beta') ], [],
            'single-pipe string is free text (non-protocol callers)');
        is_deeply([ PACUtils::_enterValueOptions('a|b|c') ], ['a', 'b', 'c'],
            'legacy two-or-more-pipe string splits into options');
        is_deeply([ PACUtils::_enterValueOptions('free text') ], [],
            'pipe-free string is a free-text entry, not a list');
        is_deeply([ PACUtils::_enterValueOptions(undef) ], [],
            'undef yields no options');
        is_deeply([ PACUtils::_enterValueOptions({ splash => 1 }) ], [],
            'non-ARRAY reference is not an option list');
    };

    ############################################################
    # _wEnterValue() wiring: the ARRAY option-list branch must run
    # before the legacy splash-image trigger; the string form keeps
    # the legacy two-or-more-pipe threshold (single-pipe strings are
    # free text); the WENTER wire form is converted to an ARRAY
    # reference in the PACTerminal handler. A real-dialog GUI test
    # lives in t/gui/; here the wiring is pinned headlessly.
    ############################################################
    subtest 'wEnterValue wiring: ARRAY before splash, wire list conversion' => sub {
        my $path = File::Spec->catfile($Bin, '..', '..', 'lib', 'PACUtils.pm');
        my $src = do {
            local $/;
            open my $fh, '<', $path or die "cannot read $path: $!";
            <$fh>;
        };
        my ($sub) = $src =~ /\nsub _wEnterValue \{(.*?)\n\}\n\nsub /s;
        ok(defined $sub, '_wEnterValue source located');
        my $array_pos  = index($sub, "ref(\$default) ne 'ARRAY'");
        my $splash_pos = index($sub, 'splash image');
        ok($array_pos >= 0,
            '_wEnterValue excludes ARRAY references from the ref branch');
        ok($splash_pos > $array_pos,
            'the ARRAY option-list branch precedes the legacy splash trigger');
        like($sub, qr/_enterValueOptions\(\$default\)/,
            '_wEnterValue builds the choice list through _enterValueOptions');
        ok(index($src, 'return () unless $default =~ /.+?\|.+?\|/;') >= 0,
            '_enterValueOptions keeps the legacy two-pipe string threshold');
        my $pt_path = File::Spec->catfile($Bin, '..', '..', 'lib',
            'PACTerminal.pm');
        my $pt = do {
            local $/;
            open my $fh2, '<', $pt_path or die "cannot read $pt_path: $!";
            <$fh2>;
        };
        ok(index($pt, '$default = [split /\|/, $default]') >= 0
               && index($pt, 'if defined $default && $default =~ /\|/;') >= 0,
            'PACTerminal WENTER handler converts pipe-bearing defaults '
                . 'to option lists explicitly');
    };

    ############################################################
    # asbru_conn::subst() — the connection-process counterpart of the
    # interactive token families (review follow-up on 47d0669: the
    # same unbounded-loop class survived in the forked connection
    # process). asbru_conn is a script with top-level code and cannot
    # be require'd, so sub subst is extracted from the source and
    # evaluated into a sandbox package with stubbed dialogs/run_cmd.
    ############################################################
    subtest 'asbru_conn subst: bounded loops, memoisation, cancel' => sub {
        my $conn = File::Spec->catfile($Bin, '..', '..', 'lib', 'asbru_conn');
        my $src = do {
            local $/;
            open my $fh, '<', $conn or die "cannot read $conn: $!";
            <$fh>;
        };
        my ($subst_src) =
            $src =~ /\n(sub subst \{.*?\n\})\n\nsub wEnterValue/s
            or die "cannot locate 'sub subst' in $conn (reformat it and this test needs a new anchor)";

        # Sandbox package: package variables + the stubs the extracted sub
        # resolves against. Block-scoped package; fully qualified access
        # from here on.
        {
            package AsbruConnSubst;
            our @DIALOG_QUEUE;    # {val =>,pos =>} responses for wEnterValue
            our @DIALOG_LOG;
            our @CMD_QUEUE;       # run_cmd stdout responses
            our @CMD_LOG;
            our $COMMAND_PROMPT = '';
            our $CFG = { environments => { CONNUUID => {} }, defaults => {} };
            our $UUID     = 'CONNUUID';
            our $TMP_UUID = 'TMPPUUID';
            our $kpxc     = undef;
            our $GETCMD   = 0;
            our $SOCKET   = undef;
            our $proxy_ip   = '';
            our $proxy_port = '';
            our $proxy_user = '';
            our $proxy_pass = '';

            sub wEnterValue {
                my ($lblup, $lbldown, $default, $visible) = @_;
                push @DIALOG_LOG,
                    { lblup => $lblup, lbldown => $lbldown, default => $default };
                my $resp = shift @DIALOG_QUEUE;
                $resp = { val => undef, pos => -1 } unless defined $resp;
                return wantarray ? ($resp->{val}, $resp->{pos}) : $resp->{val};
            }

            # Pass-through: the token families under test run after it, and
            # the asbru_conn flag makes the real _subst() skip interactive
            # tokens anyway.
            sub _subst { my ($s) = @_; return $s; }
        }

        # eval STRING inherits the caller's 'use strict', and the outer
        # block's 'our' declarations do NOT carry over into the eval's
        # compilation unit - declare the package variables inside it.
        my $eval_src = join '',
            "package AsbruConnSubst;\n",
            "use warnings;\n",
            (map { "our $_;\n" } qw(
                $GETCMD $SOCKET $proxy_ip $proxy_port $proxy_user $proxy_pass
                $COMMAND_PROMPT $CFG $UUID $TMP_UUID $kpxc
            )),
            $subst_src, "\n1";
        my $ok = eval $eval_src;
        die "cannot evaluate the extracted asbru_conn subst(): $@" unless $ok;

        # Alarm-guarded subst() so a loop regression fails instead of
        # hanging the suite.
        my $call = sub {
            my ($want_list, $str) = @_;
            my @res;
            my $ran = eval {
                local $SIG{ALRM} = sub {
                    die "TIMEOUT: asbru_conn subst() did not return within 5s"
                      . " (unbounded substitution loop regression?)\n";
                };
                alarm 5;
                if ($want_list) {
                    @res = AsbruConnSubst::subst($str);
                } else {
                    $res[0] = AsbruConnSubst::subst($str);
                }
                1;
            };
            alarm 0;
            die $@ unless $ran;
            return $want_list ? @res : $res[0];
        };

        no warnings 'redefine';
        local *PACUtils::run_cmd = sub {
            my ($args) = @_;
            push @AsbruConnSubst::CMD_LOG, [ @{ $args->{argv} } ];
            my $out = shift @AsbruConnSubst::CMD_QUEUE;
            $out = '' unless defined $out;
            return ($out, '', 0);
        };

        my $reset = sub {
            @AsbruConnSubst::DIALOG_QUEUE = ();
            @AsbruConnSubst::DIALOG_LOG   = ();
            @AsbruConnSubst::CMD_QUEUE    = ();
            @AsbruConnSubst::CMD_LOG      = ();
        };

        # harness sanity: the extracted sub really runs in the sandbox
        $reset->();
        is($call->(0, '<<proxy_host>>:<<proxy_port>>'), ':',
            'extracted subst runs in the sandbox (proxy tokens replaced)');

        # <ASK:#>: self-reference terminates, repeats are memoised. The
        # cascade is bounded, not silent: the ASK:* pass further below
        # matches the inserted value's own token and opens one more
        # dialog (the same pinned contract as PACUtils::_subst()), so the
        # queue needs a second answer - an empty queue means "cancel" and
        # aborts subst() with undef, which also proves termination.
        $reset->();
        @AsbruConnSubst::DIALOG_QUEUE = ({ val => 'echo<ASK:1>', pos => 0 },
                                         { val => 'echo<ASK:1>', pos => 0 });
        is($call->(0, 'x<ASK:1>y'), 'xechoecho<ASK:1>y',
            'ASK:# self-referencing value inserted verbatim, loop terminated');
        is(scalar @AsbruConnSubst::DIALOG_LOG, 2,
            'ASK:# self-reference: bounded two-dialog cascade');

        $reset->();
        @AsbruConnSubst::DIALOG_QUEUE = ({ val => 'v', pos => 0 },
                                         { val => 'UNUSED', pos => 0 });
        is($call->(0, 'a<ASK:2>b<ASK:2>c'), 'avbvc',
            'ASK:# repeats substituted');
        is(scalar @AsbruConnSubst::DIALOG_LOG, 1,
            'ASK:# memoised: one dialog per unique token');

        $reset->();
        @AsbruConnSubst::DIALOG_QUEUE = ({ val => undef, pos => -1 });
        is($call->(0, 'a<ASK:3>b'), undef,
            'ASK:# cancel aborts subst() with undef');

        # <ASK:desc|opt>: one dialog per occurrence, options on the wire
        $reset->();
        @AsbruConnSubst::DIALOG_QUEUE = ({ val => 'beta', pos => 1 });
        my ($ret, $pos2) = $call->(1, 'pick <ASK:pick one|alpha|beta> now');
        is($ret, 'pick beta now', 'ASK:desc|opt substituted with the choice');
        is($pos2, 1, 'pos returned from the choice dialog');
        is($AsbruConnSubst::DIALOG_LOG[0]{default}, 'alpha|beta',
            'options sent as the pipe-joined WENTER string');

        $reset->();
        @AsbruConnSubst::DIALOG_QUEUE = ({ val => 'x', pos => 1 },
                                         { val => 'y', pos => 2 });
        ($ret, $pos2) = $call->(1, '<ASK:d1|a|b> <ASK:d2|c|d>');
        is($ret, 'x y', 'each ASK:desc|opt occurrence gets its own dialog');
        is(scalar @AsbruConnSubst::DIALOG_LOG, 2,
            'two dialogs for two occurrences');
        is($pos2, 2, 'pos from the last dialog');

        # <ASK:name>: memoised like ASK:#
        $reset->();
        @AsbruConnSubst::DIALOG_QUEUE = ({ val => 'hv', pos => 0 },
                                         { val => 'UNUSED', pos => 0 });
        is($call->(0, 'a<ASK:hostname>b<ASK:hostname>c'), 'ahvbhvc',
            'ASK:* repeats substituted');
        is(scalar @AsbruConnSubst::DIALOG_LOG, 1,
            'ASK:* memoised: one dialog per unique name');

        # <CMD:...>: memoised, cyclic output never re-executes
        $reset->();
        @AsbruConnSubst::CMD_QUEUE = ('out1', 'UNUSED');
        is($call->(0, '<CMD:date> and <CMD:date>'), 'out1 and out1',
            'CMD repeats substituted from one execution');
        is(scalar @AsbruConnSubst::CMD_LOG, 1,
            'CMD memoised: one execution per unique command');
        is_deeply($AsbruConnSubst::CMD_LOG[0], ['date'],
            'CMD argv is the split command');

        $reset->();
        @AsbruConnSubst::CMD_QUEUE = ('<CMD:loop>');
        is($call->(0, '<CMD:loop>'), '<CMD:loop>',
            'CMD output containing its own token is inserted verbatim');
        is(scalar @AsbruConnSubst::CMD_LOG, 1,
            'CMD self-reference: still exactly one execution');

        # <command prompt>: a self-referencing prompt terminates
        $reset->();
        $AsbruConnSubst::COMMAND_PROMPT = 'ps1> <command prompt>';
        is($call->(0, 'run <command prompt> now'), 'ps1> <command prompt>',
            'self-referencing command prompt replaces once and terminates');
        $AsbruConnSubst::COMMAND_PROMPT = '';
    };
}

done_testing();
