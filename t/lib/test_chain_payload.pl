#!/usr/bin/perl
#
# Functional test for the crypt batch-2 MAJOR fix (review finding #3): the
# chain feature must send a DECRYPTED, marker-free copy of the configuration
# over the socket, show plaintext in the chain dialog, and paste the real
# password - while the live configuration keeps its lazy state (ciphertext +
# _crypt markers) untouched.
#
# PACTerminal is loaded headless like the functional PACMain tests: FindBin
# is redirected to the repo root and ASBRU_CFG points into a temp dir BEFORE
# the module computes $CFG_DIR at load time.  The environment side is made
# inert:
#   - PACTerminal::nstore_fd captures the payload (deep copy) instead of
#     serializing to a real socket;
#   - PACTerminal::_wMessage is stubbed to capture messages, so NO GTK
#     dialog can ever pop up during the test (incident 2026-12-22: an error
#     path opened a real modal dialog on the owner's screen);
#   - the SIGHUP handshake in _chain() targets the fixture's own PID with
#     SIGHUP set to IGNORE, so the real kill() succeeds harmlessly.
#     (CORE::GLOBAL::kill does NOT intercept kill() on this perl - verified
#     with a probe - so the signal must be made safe, not stubbed.);
#   - the fake socket records the '!!_PAC_CHAIN_[uuid]!!' banner.
# The fixture uses the real cipher (PACCryptStore::_cipher(), hardcoded key,
# headless-safe), so decrypt_all()/decrypt_env() reproduce genuine plaintext
# round-trips instead of stubbed ones.

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use Encode qw(encode);
use Storable qw(dclone);
use Cwd qw(abs_path);

# _chain() signals the terminal PID with SIGHUP before sending the payload.
# The fixture uses this process' own PID (see fixture_self), so the signal
# must be ignored or the test would terminate itself.
$SIG{HUP} = 'IGNORE';

my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    require File::Temp;
    $tmp = File::Temp::tempdir('asbru_chain_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

require PACCryptStore;
require PACTerminal;

# Capture every _wMessage() instead of showing a real GTK dialog.  Installed
# globally for the whole test file: no code path under test can reach the
# user's screen again, even through an unexpected error branch.
my @WMESSAGES;
{
    no warnings qw(redefine once);
    *PACTerminal::_wMessage = sub {
        push @WMESSAGES, defined $_[1] ? $_[1] : '';
        return 1;
    };
}

my $cipher = PACCryptStore::_cipher();
sub enc { return $cipher->encrypt_hex(encode('UTF-8', $_[0])); }

# Real ciphertexts for the fixture secrets (random salt/IV per call, so each
# value below is distinct ciphertext that decrypts back to its plaintext).
my $CT_SUDO = enc('chain-sudo');
my $CT_PASS = enc('chain-pass');
my $CT_PHRA = enc('chain-phrase');
my $CT_SEND = enc('chain-send');
my $CT_VAR  = enc('chain-var');
my $CT_KP   = enc('kp-mask-plain');

# The chained connection in its lazy on-disk shape: ciphertext secrets with
# _crypt markers (env pass/passphrase, hidden expect send, hidden variable
# txt, defaults sudo password), exactly the shape _mark_env() produces.
sub fixture_cfg {
    return {
        defaults => {
            'sudo password'          => $CT_SUDO,
            'skip first chain expect' => 0,
            'confirm chains'         => 0,
            'keepass'                => { use_keepass => 0 },
            _crypt                   => { 'sudo password' => 1 },
        },
        environments => {
            drop1 => {
                name       => 'ChainTarget',
                method     => 'ssh',
                ip         => '10.0.0.9',
                pass       => $CT_PASS,
                passphrase => $CT_PHRA,
                expect => [
                    {
                        expect => 'prompt1', send => $CT_SEND, hidden => '1',
                        active => 1, return => 1, on_match => -1,
                        on_fail => -1, time_out => -1,
                    },
                ],
                variables => [
                    { name => 'v1', hide => '1', txt => $CT_VAR },
                ],
                _crypt => {
                    pass       => 1,
                    passphrase => 1,
                    expect    => { 0 => 1 },
                    variables => { 0 => 1 },
                },
                children => {},
            },
            other => {
                name => 'Other', pass => '', passphrase => '',
                expect => [], variables => [],
            },
        },
        tmp => { changed => 0 },
    };
}

# ---------------------------------------------------------------------------
# Fake collaborators
# ---------------------------------------------------------------------------

package FakeSocket;
sub new {
    my ($cls) = @_;
    return bless { sent => [] }, $cls;
}
sub send {
    my ($self, $data) = @_;
    push @{ $self->{sent} }, $data;
    return length $data;
}
# PACTerminal::DESTROY calls close() on _SOCKET_CLIENT when the fixture
# goes out of scope.
sub close { return 1; }

package FakeToggle;
sub new {
    my ($cls, $v) = @_;
    return bless { v => $v }, $cls;
}
sub get_active { return $_[0]{v}; }

package FakeEntry;
sub new {
    my ($cls, $v) = @_;
    return bless { v => $v }, $cls;
}
sub get_chars { return $_[0]{v}; }

package FakeKeePass;
sub new        { return bless {}, shift; }
sub applyMask  { return 'kp-resolved'; }

package main;

sub fixture_self {
    my ($cfg) = @_;
    return bless {
        _CFG           => $cfg,
        # The chain handshake signals this PID with SIGHUP; the test process
        # ignores SIGHUP (see $SIG{HUP} above), so the real kill() succeeds
        # without any process being touched.
        _PID           => $$,
        _SOCKET_CLIENT => FakeSocket->new(),
        _PARENTWINDOW  => undef,
        _UUID          => 'drop1',
        _GUI           => { _VTE => 'fake-vte' },
    }, 'PACTerminal';
}

# %ppe stand-in for _chain(): treeview rows plus the three widgets _chain()
# reads.  $tv stays shared so a test can inspect the rows after the call.
sub fake_ppe {
    my ($rows, $cluster) = @_;
    my $tv = $rows // [];
    return (
        $tv,
        {
            window => {
                gui => {
                    treeview        => { data => $tv },
                    cbChangeTitle   => FakeToggle->new(0),
                    entrytitle      => FakeEntry->new('chained-title'),
                    cbExecInCluster => FakeToggle->new($cluster ? 1 : 0),
                },
            },
        },
    );
}

# True when the tree carries a '_crypt' marker anywhere.
sub find_crypt {
    my ($node) = @_;
    return 0 unless ref $node;
    if (ref $node eq 'HASH') {
        return 1 if exists $node->{_crypt};
        for my $k (keys %$node) {
            return 1 if find_crypt($node->{$k});
        }
    } elsif (ref $node eq 'ARRAY') {
        for my $e (@$node) {
            return 1 if find_crypt($e);
        }
    }
    return 0;
}

# True when the tree carries the exact scalar $value anywhere (a ciphertext
# must never survive into the payload).
sub contains_value {
    my ($node, $value) = @_;
    return 0 unless ref $node;
    if (ref $node eq 'HASH') {
        for my $k (keys %$node) {
            return 1 if !ref $node->{$k} && $node->{$k} eq $value;
            return 1 if contains_value($node->{$k}, $value);
        }
    } elsif (ref $node eq 'ARRAY') {
        for my $e (@$node) {
            return 1 if !ref $e && $e eq $value;
            return 1 if contains_value($e, $value);
        }
    }
    return 0;
}

# The plaintext expectations every chain payload must meet.
sub assert_payload_plaintext {
    my ($payload, $prefix) = @_;

    is($payload->{defaults}{'sudo password'}, 'chain-sudo',
        "$prefix: defaults sudo password arrives as plaintext");
    is($payload->{environments}{drop1}{pass}, 'chain-pass',
        "$prefix: chained node pass arrives as plaintext");
    is($payload->{environments}{drop1}{passphrase}, 'chain-phrase',
        "$prefix: chained node passphrase arrives as plaintext");
    is($payload->{environments}{drop1}{variables}[0]{txt}, encode('UTF-8', 'chain-var'),
        "$prefix: hidden variable txt arrives as plaintext (raw mode)");
    ok(!find_crypt($payload), "$prefix: no _crypt marker anywhere in the payload");
    for my $ct ($CT_SUDO, $CT_PASS, $CT_PHRA, $CT_SEND, $CT_VAR) {
        ok(!contains_value($payload, $ct), "$prefix: no ciphertext survives in the payload");
    }
}

#####################################################################
# Block A: _chain() - direct branch, payload decrypted and stripped
#####################################################################

subtest '_chain sends a plaintext marker-free payload and keeps the live cfg lazy' => sub {
    @WMESSAGES = ();
    my $cfg      = fixture_cfg();
    my $snapshot = dclone($cfg);
    my $self     = fixture_self($cfg);
    my ($tv, $ppe) = fake_ppe([
        [ 0, 1, 'prompt1', 'plain-send-1', '1', '', '', '' ],
    ]);

    my @payloads;
    {
        no warnings qw(redefine once);
        local *PACTerminal::nstore_fd = sub {
            my ($href) = @_;
            push @payloads, dclone($href);
            return 1;
        };

        # The real kill('HUP', $$) runs here and succeeds (SIGHUP ignored).
        is(PACTerminal::_chain($self, 'drop1', $ppe), 1, '_chain returns 1');
    }

    is(scalar @payloads, 1, 'exactly one payload was sent over the socket');
    is($self->{_SOCKET_CLIENT}{sent}[0], '!!_PAC_CHAIN_[drop1]!!',
        'the UUID banner precedes the payload');
    is_deeply(\@WMESSAGES, [], 'no error dialog was raised');

    my $payload = $payloads[0];
    assert_payload_plaintext($payload, 'payload');

    # The expect list is rebuilt from the dialog rows (plaintext commands).
    is($payload->{environments}{drop1}{expect}[0]{send}, 'plain-send-1',
        'rebuilt expect send comes from the dialog rows');
    is($payload->{environments}{drop1}{expect}[0]{hidden}, 0,
        'rebuilt expect entries are not hidden');

    # The tmp section carries the dialog title choices.
    is($payload->{tmp}{'set title'}, 0, 'tmp set title comes from the dialog');
    is($payload->{tmp}{title}, 'chained-title', 'tmp title comes from the dialog');

    # The live configuration is untouched: values AND markers.
    is_deeply($cfg, $snapshot, 'the live cfg is byte-identical after _chain');
    ok(exists $cfg->{environments}{drop1}{_crypt},
        'the live cfg still carries its _crypt markers');
    is($cfg->{environments}{drop1}{pass}, $CT_PASS,
        'the live pass is still ciphertext');
};

#####################################################################
# Block B: _chain() - cluster branch, same contract on the cluster socket
#####################################################################

subtest '_chain cluster branch sends the same plaintext payload' => sub {
    @WMESSAGES = ();
    my $cfg      = fixture_cfg();
    my $snapshot = dclone($cfg);
    my $cluster_sock = FakeSocket->new();
    my $self         = fixture_self($cfg);
    my ($tv, $ppe) = fake_ppe([
        [ 0, 1, 'prompt1', 'plain-send-1', '1', '', '', '' ],
    ], 1);

    my @payloads;
    {
        no warnings qw(redefine once);
        local %PACMain::RUNNING = (
            c1 => {
                terminal => {
                    _PID           => $$,    # ignored SIGHUP, see above
                    _SOCKET_CLIENT => $cluster_sock,
                },
            },
        );
        local *PACTerminal::nstore_fd = sub {
            my ($href) = @_;
            push @payloads, dclone($href);
            return 1;
        };

        is(PACTerminal::_chain($self, 'drop1', $ppe), 1,
            '_chain (cluster) returns 1');
    }

    is(scalar @payloads, 1, 'exactly one payload was sent to the cluster terminal');
    is($cluster_sock->{sent}[0], '!!_PAC_CHAIN_[drop1]!!',
        'the UUID banner went to the cluster socket');
    is_deeply(\@WMESSAGES, [], 'no error dialog was raised');
    assert_payload_plaintext($payloads[0], 'cluster payload');
    is_deeply($cfg, $snapshot, 'the live cfg is byte-identical after the cluster chain');
};

#####################################################################
# Block C: _wSelectChain() - the dialog shows plaintext, the payload
# rebuilt from the dialog rows is plaintext too (confirm chains off, so
# _chain runs inline and the whole flow is covered end to end).
#####################################################################

subtest '_wSelectChain displays and forwards plaintext expect commands' => sub {
    @WMESSAGES = ();
    my $cfg      = fixture_cfg();
    my $snapshot = dclone($cfg);
    my $self     = fixture_self($cfg);

    # _chainGUI stand-in: the treeview data array stays shared so the test
    # can inspect the rows the dialog was populated with.
    my $tv = [];
    {
        no warnings qw(redefine once);
        local *PACTerminal::_chainGUI = sub {
            return (
                window => {
                    gui => {
                        treeview        => { data => $tv },
                        cbChangeTitle   => FakeToggle->new(0),
                        entrytitle      => FakeEntry->new('t'),
                        cbExecInCluster => FakeToggle->new(0),
                    },
                },
            );
        };
        local *PACTerminal::nstore_fd = sub { return 1; };

        is(PACTerminal::_wSelectChain($self, 'drop1'), 1,
            '_wSelectChain returns 1');
    }

    is(scalar @$tv, 1, 'the dialog lists the chain expect entries');
    is($tv->[0][2], 'prompt1', 'the expect pattern is shown');
    is($tv->[0][3], 'chain-send',
        'the hidden expect send is shown as plaintext, not ciphertext');
    ok(!contains_value($tv, $CT_SEND), 'no ciphertext reaches the dialog rows');
    is_deeply(\@WMESSAGES, [], 'no error dialog was raised');

    # The live cfg still keeps its lazy state.
    is_deeply($cfg, $snapshot, 'the live cfg is byte-identical after the dialog');
    ok(exists $cfg->{environments}{drop1}{_crypt},
        'the live cfg still carries its _crypt markers');
};

#####################################################################
# Block D: _pasteConnectionPassword() - the terminal receives the
# plaintext, the KeePass mask check sees the real value.
#####################################################################

subtest '_pasteConnectionPassword feeds plaintext and keeps the live cfg lazy' => sub {
    # D1: encrypted passphrase wins over pass.
    {
        my $cfg      = fixture_cfg();
        my $snapshot = dclone($cfg);
        my $self     = fixture_self($cfg);
        my @fed;
        {
            no warnings qw(redefine once);
            local *PACTerminal::_vteFeedChild = sub {
                my ($widget, $data) = @_;
                push @fed, [ $widget, $data ];
            };
            PACTerminal::_pasteConnectionPassword($self);
        }
        is(scalar @fed, 1, 'exactly one feed to the terminal');
        is($fed[0][1], 'chain-phrase', 'the decrypted passphrase is fed');
        is_deeply($cfg, $snapshot, 'the live cfg is untouched');
    }

    # D2: empty passphrase falls back to the encrypted pass.
    {
        my $cfg = fixture_cfg();
        $cfg->{environments}{drop1}{passphrase} = '';
        delete $cfg->{environments}{drop1}{_crypt}{passphrase};
        my $self = fixture_self($cfg);
        my @fed;
        {
            no warnings qw(redefine once);
            local *PACTerminal::_vteFeedChild = sub {
                push @fed, $_[1];
            };
            PACTerminal::_pasteConnectionPassword($self);
        }
        is(scalar @fed, 1, 'exactly one feed to the terminal');
        is($fed[0], 'chain-pass', 'the decrypted pass is fed');
    }

    # D3: the KeePass mask check compares against the PLAINTEXT value and
    # the resolved mask is what reaches the terminal.
    {
        my $cfg = fixture_cfg();
        $cfg->{defaults}{keepass}{use_keepass} = 1;
        $cfg->{environments}{drop1}{passphrase} = $CT_KP;
        my $self = fixture_self($cfg);
        my @fed;
        my @mask_seen;
        {
            no warnings qw(redefine once);
            local %PACMain::FUNCS = ( _KEEPASS => FakeKeePass->new() );
            local *PACKeePass::isKeePassMask = sub {
                my ($cls, $p) = @_;
                push @mask_seen, $p;
                return $p eq 'kp-mask-plain';
            };
            local *PACTerminal::_vteFeedChild = sub {
                push @fed, $_[1];
            };
            PACTerminal::_pasteConnectionPassword($self);
        }
        is_deeply(\@mask_seen, [ 'kp-mask-plain' ],
            'the KeePass mask check receives the plaintext value');
        is(scalar @fed, 1, 'exactly one feed to the terminal');
        is($fed[0], 'kp-resolved', 'the resolved KeePass mask is fed');
    }
};

done_testing();