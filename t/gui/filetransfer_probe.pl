#!/usr/bin/perl
###############################################################################
# filetransfer_probe.pl - runtime harness for the PACFileTransferUI smoke
# test (C22).
#
# Builds the REAL two-panel transfer window (t/gui/test_file_transfer_smoke.sh
# asserts on the markers below) against a stub config / stub main object and a
# MOCK transfer manager, so no sftp child, no keyring and no real configuration
# is ever touched.  The scenario covers the gaps the headless suite cannot
# see (TODO.md, F4 review "Пробелы тестов"):
#
#   A. creation: open_for -> _initGUI/_setupCallbacks, the initial control
#      sensitivity (everything live before the first _update_controls), the
#      pre-auth 'Connecting...' surface (MINOR-6), the pump timer and the
#      first browse, and the window actually being shown;
#   B. _apply_event transitions on the real widgets: phase -> status bar,
#      request_start/progress/request_done -> active + progress bar,
#      queued arithmetic, fatal -> remote_blocked + concrete status reason
#      (MINOR-7 guard), Refresh recovery, ls_done -> panel, cancelled;
#   C. lifecycle: idle close ('Closing...' + full grey-out + deferred
#      teardown), pump-source removal, auth wipe, idempotent _destroy,
#      busy close (confirm declined stays / confirmed cancels) and the
#      shutdown_all sweep.
#
# Machine-readable markers on STDOUT (flushed per line):
#
#   CHECK id=<name> result=ok|fail [detail=<text>]   one per assertion
#   PROBE_DONE rc=N                                   all checks ran (rc=fails)
#   PROBE_ERROR <msg>                                the probe died
#
# One run per process; NOT a Test::More test (the driver stays out of
# run_gui_tests.pl, same as the import wizard harness).
#
# Binding notes: Gtk3 is initialised explicitly here ('-init') even though
# PACUtils also runs gtk_init at load - the wizard probe does the same and
# the order is harmless.  TreeModel row counting goes through
# iter_n_children(undef): the binding has NO get_n_rows method.
###############################################################################

use strict;
use warnings;
use utf8;
$| = 1;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex", "$RealBin/../../lib/edit";
use Gtk3 '-init';
use POSIX qw(setlocale LC_ALL);
binmode STDOUT, ':utf8';
binmode STDERR, ':utf8';

# --- stubs first (BEGIN), then load the module under test ---------------------
BEGIN {
    # The mock manager: the UI never talks to a real PACFileTransfer here.
    package MockMgr;
    sub new {
        my ($class, %opts) = @_;
        return bless {
            phase      => $opts{phase} // 'init',
            auth       => $opts{auth},
            calls      => [],      # lifecycle calls, in order
            browse     => [],      # browse_ls targets, in order
            pump_count => 0,       # pump() invocations (proves the timer lives)
        }, $class;
    }
    sub phase        { return $_[0]{phase} }
    sub cancel       { push @{ $_[0]{calls} }, 'cancel' }
    sub shutdown     { push @{ $_[0]{calls} }, 'shutdown' }
    sub pump         { $_[0]{pump_count}++; return 1 }
    sub drain_events { return [] }
    sub browse_ls    { my ($s, $want) = @_; push @{ $s->{browse} }, $want; return 1 }

    # PACMain::FUNCS is read by _build_auth ($PACMain::FUNCS{_KEEPASS});
    # declare it so the access stays warning-free (wizard_probe pattern).
    package PACMain;
    our %FUNCS;
}

# Minimal key-press event stand-in for the C3 Escape-guard check: the
# handler only reads keyval (same shape as the headless FakeKey).  Block-
# scoped so the rest of the file stays in main::.
{
    package FakeKeyPress;
    sub keyval { return $_[0]{kv} }
}

require PACFileTransferUI;

# Pin translations to "none" exactly like the headless logic test: under the
# C locale with no LANGUAGE set, every _t() call returns its msgid unchanged,
# so the status/progress assertions below can pin the English strings
# regardless of the catalogs shipped in res/locale.
setlocale(LC_ALL, 'C');

###############################################################################
# Helpers
###############################################################################

my $FAIL = 0;

# chk($id, $code): $code dies on a failed assertion, returns an optional
# detail string.  Prints one machine-readable marker per call.
sub chk {
    my ($id, $code) = @_;
    my $detail = '';
    my $ok = eval { $detail = $code->() // ''; 1 };
    $detail =~ s/[\r\n]+/ /g if defined $detail && length $detail;
    if ($ok) {
        print "CHECK id=$id result=ok" . (length $detail ? " detail=$detail" : '') . "\n";
    } else {
        $FAIL++;
        my $e = $@;
        $e =~ s/\s+\z//;
        print "CHECK id=$id result=fail detail=$e\n";
    }
    return $ok;
}

# The thirteen controls whose sensitivity _update_controls owns (A.3 single
# writer).  progress/log are not sensitivity-managed and stay out of the maps.
# C3 ui review MINOR-1: the path Entries joined the surface - a focused bar
# could otherwise stay live (and navigable) through the close phase.
my @SENSITIVE_KEYS = qw(
    btn_local_up btn_local_refresh tree_local lbl_local_path
    btn_remote_up btn_remote_refresh tree_remote lbl_remote_path
    btn_upload btn_download btn_cancel btn_close chk_overwrite
);

sub sens_map {
    my ($g) = @_;
    return map { [ $_, $g->{$_}->get_sensitive() ? 1 : 0 ] } @SENSITIVE_KEYS;
}

sub sens_str {
    my (@pairs) = @_;
    return join(' ', map { $_->[0] . '=' . $_->[1] } @pairs);
}

sub status_of { return $_[0]{gui}{lbl_status}->get_text() }

# Run the main loop for ~$secs (or until $cond is true).  The C20 lesson:
# after Gtk3 '-init', bare iterations race the X events of WSLg - drain
# events_pending first, then step once, then breathe (the splash pattern of
# PACUtils, same loop the C21 probe used).
sub spin_until {
    my ($cond, $secs) = @_;
    my $dl = time() + $secs;
    while (time() < $dl) {
        return 1 if $cond->();
        while (Gtk3::events_pending()) { Gtk3::main_iteration(); }
        Gtk3::main_iteration();
        select(undef, undef, undef, 0.01);
    }
    return $cond->() ? 1 : 0;
}

sub spin_for {
    my ($secs) = @_;
    my $dl = time() + $secs;
    while (time() < $dl) {
        while (Gtk3::events_pending()) { Gtk3::main_iteration(); }
        Gtk3::main_iteration();
        select(undef, undef, undef, 0.01);
    }
}

###############################################################################
# Scenario
###############################################################################

my $rc = eval { run_scenario(); 1 };
if (!$rc) {
    my $e = $@;
    $e =~ s/\s+\z//;
    print "PROBE_ERROR $e\n";
    exit 2;
}
print "PROBE_DONE rc=" . ($FAIL ? 1 : 0) . "\n";
exit($FAIL ? 1 : 0);

sub run_scenario {
    my (@UUID, %env);
    for my $n (1 .. 4) {
        my $uuid = 'smoke-uuid-000000000000000000000' . $n;
        push @UUID, $uuid;
        $env{$uuid} = {
            name         => "Smoke connection $n",
            method       => 'SSH',
            'use proxy'  => 0,
            'auth type'  => 'password',
        };
    }
    my $cfg = { defaults => {}, environments => \%env };
    my $main = bless { _CFG => $cfg, _GUI => {} }, 'PACMainProbeStub';

    # --- stubs around the module ---------------------------------------------
    # Snapshots: the initial sensitivity (captured right after the first
    # _setupCallbacks) and the pre-auth surface (captured inside the
    # prepare_auth stub via the registry, which open_for fills BEFORE
    # _build_auth runs).
    my (@initial_snap, @preauth_snap, @auth_calls);
    my @confirm_queue;      # FIFO answers for _show_confirm
    my (@confirm_msgs, @message_msgs);

    # The stubs below are glob assignments (local *Pkg::sub = ...); each name
    # appears only once in this file, which trips the 'once' warning - the
    # same pattern t/lib/test_subst_regression.pl uses.
    no warnings 'once';

    my $orig_setup_cb = \&PACFileTransferUI::_setupCallbacks;
    local *PACFileTransferUI::_setupCallbacks = sub {
        my ($self) = @_;
        my $r = $orig_setup_cb->($self);
        # Only the first window: later ones would overwrite the snapshot.
        @initial_snap = sens_map($self->{gui}) if !@initial_snap;
        return $r;
    };

    local *PACFileTransferUI::prepare_auth = sub {
        my ($cfg_arg, $uuid, $keepass, $window) = @_;
        push @auth_calls, $uuid;
        my $w = $PACFileTransferUI::WINDOWS{$uuid};
        if (defined $w && !@preauth_snap) {
            @preauth_snap = (status_of($w), sens_map($w->{gui}));
        }
        # A fresh auth hash per call (the teardown wipes it; windows must not
        # share the secret container).
        return ({
            user      => 'tester',
            host      => 'host.example',
            port      => 22,
            auth_type => 'userpass',
            password  => 's3cr3t',
        }, []);
    };

    # new_transfer would bless a REAL PACFileTransfer whose first tick would
    # spawn an sftp child - the smoke test never goes there.
    local *PACFileTransfer::new_transfer = sub {
        my ($class, %opts) = @_;
        return MockMgr->new(auth => $opts{auth}, phase => 'init');
    };

    # Modal dialogs: recorded instead of shown (the happy paths must never
    # reach them; the busy-close test drives the confirm answers itself).
    local *PACFileTransferUI::_show_confirm = sub {
        my ($self, $msg) = @_;
        push @confirm_msgs, $msg;
        return @confirm_queue ? shift @confirm_queue : 1;
    };
    local *PACFileTransferUI::_show_message = sub {
        my ($self, $msg, $class) = @_;
        push @message_msgs, sprintf('[%s] %s', $class // '', $msg // '');
    };

    # =========================================================================
    # A. creation: open_for -> initial state
    # =========================================================================
    my $w1;
    chk('open_for_returns_live_window', sub {
        $w1 = PACFileTransferUI->open_for($main, $UUID[0]);
        die 'open_for returned undef'
            unless defined $w1 && ref($w1) eq 'PACFileTransferUI';
        die 'registry slot missing'
            unless ref($PACFileTransferUI::WINDOWS{$UUID[0]})
                && $PACFileTransferUI::WINDOWS{$UUID[0]} == $w1;
        return 'object blessed, registry slot present';
    });

    chk('initial_sensitivity_all_live', sub {
        die 'no snapshot captured (' . scalar(@initial_snap) . " of 13)"
            unless @initial_snap == 13;
        my @dead = grep { !$_->[1] } @initial_snap;
        die 'not all live: ' . sens_str(@initial_snap) if @dead;
        # The module never touches sensitivity at build time (single writer:
        # _update_controls), so GTK's default "everything sensitive" is the
        # contract this pins.
        return sens_str(@initial_snap);
    });

    chk('preauth_status_and_sensitivity', sub {
        die 'no pre-auth snapshot captured' unless @preauth_snap;
        my ($status, @pairs) = @preauth_snap;
        die "status=[$status] want [Connecting...]"
            unless $status eq 'Connecting...';
        my %s    = map { $_->[0] => $_->[1] } @pairs;
        my %want = (
            btn_local_up => 0, btn_local_refresh => 1, tree_local => 1,
            lbl_local_path => 1,
            btn_remote_up => 0, btn_remote_refresh => 0, tree_remote => 1,
            lbl_remote_path => 1,
            btn_upload => 0, btn_download => 0, btn_cancel => 0,
            btn_close => 1, chk_overwrite => 1,
        );
        for my $k (sort keys %want) {
            die "$k=$s{$k} want=$want{$k}" unless defined $s{$k} && $s{$k} == $want{$k};
        }
        return "status=$status " . sens_str(@pairs);
    });

    chk('pump_and_browse_started', sub {
        my $m = $w1->{manager};
        die 'no manager' unless defined $m && ref($m) eq 'MockMgr';
        die 'pump_source not installed' unless defined $w1->{pump_source};
        die 'browse_ls not called: [' . join(',', @{ $m->{browse} }) . ']'
            unless @{ $m->{browse} } == 1 && $m->{browse}[0] eq '/';
        die 'remote_inflight not set' unless $w1->{remote_inflight};
        die "remote_desired=[$w1->{remote_desired}] want [/]"
            unless defined $w1->{remote_desired} && $w1->{remote_desired} eq '/';
        die 'local_cwd not set' unless defined $w1->{local_cwd};
        my $conn = $w1->{gui}{lbl_connection}->get_text();
        die "conn label=[$conn]"
            unless $conn eq 'Connection: Smoke connection 1 tester@host.example:22';
        return 'manager+pump+ls /+conn label';
    });

    chk('pump_ticks_under_real_main_loop', sub {
        my $m = $w1->{manager};
        # The 50 ms Glib::Timeout must fire on the real main loop (this is
        # what headless widget-free tests cannot prove).
        my $ok = spin_until(sub { $m->{pump_count} >= 1 }, 3);
        die "pump never ticked (count=$m->{pump_count})" unless $ok;
        return "ticks=$m->{pump_count}";
    });

    chk('window_visible', sub {
        die 'window not visible (show_all missing?)'
            unless $w1->{window}->get_visible();
        return 'show_all done';
    });

    # =========================================================================
    # B. _apply_event transitions on the real widgets
    # =========================================================================
    chk('settled_sensitivity_after_ls', sub {
        my @dlg;
        $w1->_apply_event({ type => 'ls_done', path => '/', entries => [] }, \@dlg);
        die 'remote_inflight still set' if $w1->{remote_inflight};
        $w1->_update_controls();
        my %s = map { $_->[0] => $_->[1] } sens_map($w1->{gui});
        my %want = (
            # HOME is the hermetic test dir (never '/'), the listing settled
            # at '/', nothing selected, session idle.
            btn_local_up => 1, btn_local_refresh => 1, tree_local => 1,
            lbl_local_path => 1,
            btn_remote_up => 0, btn_remote_refresh => 1, tree_remote => 1,
            lbl_remote_path => 1,
            btn_upload => 0, btn_download => 0, btn_cancel => 0,
            btn_close => 1, chk_overwrite => 1,
        );
        for my $k (sort keys %want) {
            die "$k=$s{$k} want=$want{$k}" unless defined $s{$k} && $s{$k} == $want{$k};
        }
        return sens_str(map { [ $_, $s{$_} ] } @SENSITIVE_KEYS);
    });

    chk('phase_init_status', sub {
        my @dlg;
        $w1->_apply_event({ type => 'phase', phase => 'init' }, \@dlg);
        die "status=[" . status_of($w1) . "] want [Not connected]"
            unless status_of($w1) eq 'Not connected';
        return status_of($w1);
    });

    chk('phase_connecting_status', sub {
        my @dlg;
        $w1->_apply_event({ type => 'phase', phase => 'connecting' }, \@dlg);
        die "status=[" . status_of($w1) . "] want [Connecting to host.example...]"
            unless status_of($w1) eq 'Connecting to host.example...';
        return status_of($w1);
    });

    chk('phase_ready_status', sub {
        my @dlg;
        $w1->_apply_event({ type => 'phase', phase => 'ready' }, \@dlg);
        die "status=[" . status_of($w1) . "] want [Connected to host.example]"
            unless status_of($w1) eq 'Connected to host.example';
        return status_of($w1);
    });

    chk('request_start_activates', sub {
        my @dlg;
        $w1->_apply_event(
            { type => 'request_start', direction => 'download', remote_base => '/srv' },
            \@dlg);
        die 'active not set' unless $w1->{active};
        my $p = $w1->{gui}{progress};
        die "fraction=" . $p->get_fraction() unless abs($p->get_fraction()) < 1e-9;
        die "progress text=[" . $p->get_text() . "] want [Starting...]"
            unless $p->get_text() eq 'Starting...';
        my @started = grep { index($_, 'Download started: /srv -> ') == 0 } @{ $w1->{log} };
        die 'start log line missing' unless @started;
        $w1->_update_controls();
        die 'Cancel not live while busy'
            unless $w1->{gui}{btn_cancel}->get_sensitive();
        die 'Refresh not greyed while busy'
            if $w1->{gui}{btn_remote_refresh}->get_sensitive();
        die 'Close greyed out while busy'
            unless $w1->{gui}{btn_close}->get_sensitive();
        return 'active=1, Starting..., Cancel live, Refresh grey';
    });

    chk('phase_transferring_status', sub {
        my @dlg;
        $w1->_apply_event({ type => 'phase', phase => 'transferring' }, \@dlg);
        die "status=[" . status_of($w1) . "] want [Transferring...]"
            unless status_of($w1) eq 'Transferring...';
        return status_of($w1);
    });

    chk('progress_text_and_fraction', sub {
        my @dlg;
        $w1->_apply_event(
            { type => 'progress', n => 1, m => 2, name => 'f1', size => 2048 },
            \@dlg);
        my $p = $w1->{gui}{progress};
        die "fraction=" . $p->get_fraction()
            unless abs($p->get_fraction() - 0.5) < 1e-9;
        die "text=[" . $p->get_text() . "] want [1 of 2: f1 (2.0 KB)]"
            unless $p->get_text() eq '1 of 2: f1 (2.0 KB)';
        return 'fraction=0.5, 1 of 2: f1 (2.0 KB)';
    });

    chk('request_done_settles', sub {
        my @dlg;
        $w1->_apply_event(
            { type => 'request_done', n => 2, m => 2, skipped => 0, failed => 0 },
            \@dlg);
        die 'active still set' if $w1->{active};
        die "status=[" . status_of($w1) . "] want [Ready]"
            unless status_of($w1) eq 'Ready';
        my $p = $w1->{gui}{progress};
        die "fraction=" . $p->get_fraction()
            unless abs($p->get_fraction() - 1) < 1e-9;
        die "text=[" . $p->get_text() . "]"
            unless $p->get_text() eq 'Transferred 2 of 2 file(s), skipped 0, failed 0';
        my @done = grep { index($_, 'Transferred 2 of 2 file(s), skipped 0, failed 0') == 0 }
                   @{ $w1->{log} };
        die 'done log line missing' unless @done;
        $w1->_update_controls();
        die 'Cancel still live after drain'
            if $w1->{gui}{btn_cancel}->get_sensitive();
        die 'Refresh not restored after drain'
            unless $w1->{gui}{btn_remote_refresh}->get_sensitive();
        return 'active=0, Ready, progress full';
    });

    chk('request_done_reports_failures', sub {
        # BUG-2: n counts ATTEMPTS; the done line must subtract the failed
        # ones and report them instead of hiding them behind «Transferred».
        # Reachable combination: 3 planned ops, 1 failed, plus 1 existing-
        # target skip (skips never enter n/m).
        my @dlg;
        $w1->_apply_event(
            { type => 'request_done', n => 3, m => 3, skipped => 1, failed => 1 },
            \@dlg);
        my $p = $w1->{gui}{progress};
        die "text=[" . $p->get_text() . "]"
            unless $p->get_text() eq
                'Transferred 2 of 3 file(s), skipped 1, failed 1';
        my @done = grep {
            index($_, 'Transferred 2 of 3 file(s), skipped 1, failed 1') == 0
        } @{ $w1->{log} };
        die 'done log line missing' unless @done;
        # Defensive clamp: failed > n must not render a negative count (the
        # core never emits that shape; the branch still has to behave).
        $w1->_apply_event(
            { type => 'request_done', n => 1, m => 1, skipped => 0, failed => 2 },
            \@dlg);
        die "clamp text=[" . $p->get_text() . "]"
            unless $p->get_text() eq
                'Transferred 0 of 1 file(s), skipped 0, failed 2';
        return '2 of 3 + clamp 0 of 1';
    });

    chk('queued_counter_arithmetic', sub {
        # Direct state setup: the queued increment lives in the enqueue
        # handlers (covered headless); _apply_event owns the decrement and
        # the fatal/cancel resets pinned here.
        my @dlg;
        $w1->{queued} = 2;
        $w1->_apply_event(
            { type => 'request_start', direction => 'upload', remote_base => '/up' },
            \@dlg);
        die "queued=$w1->{queued} want 1" unless $w1->{queued} == 1;
        die 'active not set' unless $w1->{active};
        return 'queued 2->1 on request_start';
    });

    chk('fatal_blocks_and_keeps_reason', sub {
        my @dlg;
        $w1->_apply_event(
            { type => 'fatal', code => 'conn_lost', args => ['connection reset'] },
            \@dlg);
        die 'active not cleared' if $w1->{active};
        die 'queued not cleared' if $w1->{queued};
        die 'remote_blocked not set' unless $w1->{remote_blocked};
        die 'job_mirror not cleared' if @{ $w1->{job_mirror} };
        die "status=[" . status_of($w1) . "] want the concrete reason"
            unless status_of($w1) eq 'Connection lost: connection reset';
        die 'no w-error dialog queued'
            unless @dlg == 1 && ref($dlg[0]) eq 'HASH'
                && ($dlg[0]{class} // '') eq 'w-error';
        # MINOR-7: the trailing generic 'failed' phase must NOT overwrite the
        # concrete reason already on the status bar.
        my @dlg2;
        $w1->_apply_event({ type => 'phase', phase => 'failed' }, \@dlg2);
        die "generic overwrote the reason: [" . status_of($w1) . "]"
            unless status_of($w1) eq 'Connection lost: connection reset';
        $w1->_update_controls();
        die 'remote Up not dead after fatal'
            if $w1->{gui}{btn_remote_up}->get_sensitive();
        die 'Refresh not the recovery path after fatal'
            unless $w1->{gui}{btn_remote_refresh}->get_sensitive();
        die 'Cancel live after fatal' if $w1->{gui}{btn_cancel}->get_sensitive();
        return 'blocked=1, reason kept, Refresh is the way out';
    });

    chk('fatal_logs_technical_detail', sub {
        # BUG-3: the technical death text (PID/exit status) is log-only;
        # the status bar and the error dialog carry the friendly line.
        # The detail is indented and logged right after the friendly line.
        my @dlg;
        $w1->_apply_event(
            { type => 'fatal', code => 'connect_failed', args => [],
              detail => '3:Child PID 4242 exited with status 65280' },
            \@dlg);
        die "status=[" . status_of($w1) . "] want the friendly line"
            unless status_of($w1) eq 'Connection failed';
        die 'no w-error dialog with the friendly line'
            unless @dlg == 1 && ref($dlg[0]) eq 'HASH'
                && ($dlg[0]{class} // '') eq 'w-error'
                && ($dlg[0]{msg} // '') eq 'Connection failed';
        die 'indented technical detail not logged'
            unless grep { $_ eq '  3:Child PID 4242 exited with status 65280' }
                @{ $w1->{log} };
        die 'friendly line not logged'
            unless grep { $_ eq 'Connection failed' } @{ $w1->{log} };
        # Order (ui review NIT-2): the friendly line comes first, the
        # indented detail directly after it.
        my ($fi, $di) = (-1, -1);
        for my $i (0 .. $#{ $w1->{log} }) {
            $fi = $i if $fi < 0 && $w1->{log}[$i] eq 'Connection failed';
            $di = $i if $di < 0
                && $w1->{log}[$i] eq '  3:Child PID 4242 exited with status 65280';
        }
        die "log order: friendly=[$fi] detail=[$di]" unless $fi >= 0 && $di > $fi;
        $w1->_update_controls();

        # The session_exit variant: same friendly-only rendering, the raw
        # PID/status text stays in the log (ui review NIT-2).
        @dlg = ();
        $w1->_apply_event(
            { type => 'fatal', code => 'session_exit',
              args => ['3:Child PID 4242 exited with status 255'],
              detail => '3:Child PID 4242 exited with status 255' },
            \@dlg);
        die "status=[" . status_of($w1) . "] want the friendly exit line"
            unless status_of($w1) eq 'The sftp client exited unexpectedly';
        die 'no w-error dialog for the exit death'
            unless @dlg == 1 && ref($dlg[0]) eq 'HASH'
                && ($dlg[0]{class} // '') eq 'w-error'
                && ($dlg[0]{msg} // '') eq 'The sftp client exited unexpectedly';
        die 'exit detail not logged'
            unless grep { $_ eq '  3:Child PID 4242 exited with status 255' }
                @{ $w1->{log} };
        $w1->_update_controls();
        return 'friendly status/dialog, detail log-only (exit variant too)';
    });

    chk('fatal_resets_progress_and_shows_reason', sub {
        # K7: a fatal death ends the run - the progress bar resets (same as
        # 'cancelled') and the concrete reason lands on the remote panel's
        # error label, so the two-panel window keeps showing why the remote
        # side died after the transient dialog is closed.
        my $p = $w1->{gui}{progress};
        $p->set_fraction(0.67);
        $p->set_text('Transferred 2 of 3 file(s), skipped 0, failed 0');
        my @dlg;
        $w1->_apply_event(
            { type => 'fatal', code => 'conn_lost',
              args => ['connection reset'] }, \@dlg);
        die 'fraction not reset' unless $p->get_fraction() == 0;
        die "progress text=[" . $p->get_text() . "] want empty"
            unless $p->get_text() eq '';
        my $lbl = $w1->{gui}{lbl_remote_error};
        die "remote error label=[" . $lbl->get_text() . "]"
            unless $lbl->get_text() eq 'Connection lost: connection reset';
        die 'remote error label not visible' unless $lbl->get_visible();
        return 'progress reset, reason on the remote label';
    });

    chk('phase_init_clears_fatal_guard', sub {
        my @dlg;
        $w1->_apply_event({ type => 'phase', phase => 'init' }, \@dlg);
        die 'fatal_reason survived init' if defined $w1->{fatal_reason};
        die "status=[" . status_of($w1) . "] want [Not connected]"
            unless status_of($w1) eq 'Not connected';
        return 'guard cleared, status reset';
    });

    chk('refresh_clears_fatal_block', sub {
        my $m = $w1->{manager};
        my $before = scalar @{ $m->{browse} };
        $w1->_remote_refresh();
        die 'block not cleared' if $w1->{remote_blocked};
        die 'no re-list issued'
            unless scalar(@{ $m->{browse} }) == $before + 1;
        die "browse target=[$m->{browse}[-1]] want [/]"
            unless $m->{browse}[-1] eq '/';
        die 'remote_inflight not set' unless $w1->{remote_inflight};
        return 'blocked cleared, ls / re-issued';
    });

    chk('ls_done_fills_panel', sub {
        my @dlg;
        $w1->_apply_event({
            type => 'ls_done', path => '/', entries => [
                { name => 'docs',       type => 'dir' },
                { name => 'readme.txt', type => 'file', size => 10 },
            ],
        }, \@dlg);
        die 'remote_inflight still set' if $w1->{remote_inflight};
        die "remote_path=[$w1->{remote_path}]"
            unless defined $w1->{remote_path} && $w1->{remote_path} eq '/';
        die "label=[" . $w1->{gui}{lbl_remote_path}->get_text() . "]"
            unless $w1->{gui}{lbl_remote_path}->get_text() eq '/';
        my $rows = $w1->{gui}{store_remote}->iter_n_children(undef);
        die "rows=$rows want 2" unless $rows == 2;
        die 'empty label still shown'
            if $w1->{gui}{lbl_remote_empty}->get_visible();
        die 'scroller not shown'
            unless $w1->{gui}{sw_remote}->get_visible();
        return 'rows=2, label /, tree shown';
    });

    chk('ls_done_windows_names_no_unsafe_warning', sub {
        # BUG-4: a Windows drive listing arrives with the full-path entry
        # names reduced to one component; the panel must fill and NO
        # unsafe-names warning may surface (the owner's empty-panel case).
        my @dlg;
        $w1->_apply_event({
            type => 'ls_done', path => '/C:', entries => [
                { name => '$Recycle.Bin',  type => 'dir' },
                { name => 'Program Files', type => 'dir' },
                { name => 'Users',         type => 'dir' },
            ],
            warnings => [],
        }, \@dlg);
        my $store = $w1->{gui}{store_remote};
        my $rows = $store->iter_n_children(undef);
        die "rows=$rows want 3" unless $rows == 3;
        my @want = ('$Recycle.Bin', 'Program Files', 'Users');
        my @got;
        for my $i (0 .. $rows - 1) {
            push @got, $store->get_value($store->iter_nth_child(undef, $i), 1);
        }
        die 'store texts: [' . join('|', @got) . '] want [' . join('|', @want) . ']'
            unless "@got" eq "@want";
        die 'unsafe-names text leaked into the log'
            if grep { index($_, 'unsafe names') >= 0 } @{ $w1->{log} };
        return 'rows=3, names plain-text, no unsafe warning';
    });

    # =========================================================================
    # B2. C3: the editable path bars (Enter navigates, Escape reverts)
    # =========================================================================
    chk('path_bars_are_focusable_entries', sub {
        # C3 (R4/D8): both path bars are real Entries and JOIN the tab chain
        # (the old selectable-Label guard that kept them out is gone on
        # purpose - typing a path and pressing Enter is the owner's ask).
        for my $k (qw(lbl_local_path lbl_remote_path)) {
            my $w = $w1->{gui}{$k};
            die "$k is [" . ref($w) . "] want Gtk3::Entry"
                unless ref($w) eq 'Gtk3::Entry';
            die "$k not focusable" unless $w->get_can_focus();
        }
        return 'both bars: Gtk3::Entry, in the tab chain';
    });

    chk('local_enter_navigates_and_reverts', sub {
        # C3 (D7): Enter in the local bar navigates (the activate handler
        # hands the typed text to _local_goto); a failed navigation keeps
        # the cwd and puts the current path back on the bar.
        my $home = $w1->{local_cwd};
        my $sub  = $home . '/c3_sub';
        mkdir $sub or die "cannot mkdir $sub: $!";
        $w1->{gui}{lbl_local_path}->set_text($sub);
        $w1->_local_goto($sub);
        die "cwd=[$w1->{local_cwd}] want [$sub]"
            unless $w1->{local_cwd} eq $sub;
        die "bar=[$w1->{gui}{lbl_local_path}->get_text()] want [$sub]"
            unless $w1->{gui}{lbl_local_path}->get_text() eq $sub;
        # Failure: cwd untouched, bar reverts to the current dir.
        my $missing = $home . '/no_such_c3';
        $w1->{gui}{lbl_local_path}->set_text($missing);
        $w1->_local_goto($missing);
        die "cwd moved on failure: [$w1->{local_cwd}]"
            unless $w1->{local_cwd} eq $sub;
        die "bar=[$w1->{gui}{lbl_local_path}->get_text()] want [$sub]"
            unless $w1->{gui}{lbl_local_path}->get_text() eq $sub;
        # C3 ui review NIT-2: an EMPTY bar is a silent no-op - the cwd goes
        # back on the bar, nothing is navigated.
        $w1->{gui}{lbl_local_path}->set_text('');
        $w1->_local_entry_go();
        die "bar=[$w1->{gui}{lbl_local_path}->get_text()] want [$sub]"
            unless $w1->{gui}{lbl_local_path}->get_text() eq $sub;
        die "cwd moved on empty bar: [$w1->{local_cwd}]"
            unless $w1->{local_cwd} eq $sub;
        # Back home for the checks that follow.
        $w1->_local_goto($home);
        rmdir $sub or die "cannot rmdir $sub: $!";
        return 'success commits, failure reverts the bar';
    });

    chk('remote_enter_navigates_and_reverts', sub {
        # C3 (D7): Enter in the remote bar stores the typed path as the
        # revert anchor, FORCES the listing (dedup would swallow a typed
        # current directory) and ls_done commits it; ls_failed puts the
        # last good path back unless the user typed a newer one.
        my $m = $w1->{manager};
        my $before = scalar @{ $m->{browse} };
        $w1->{gui}{lbl_remote_path}->set_text('/srv/c3');
        $w1->_remote_entry_go();
        die 'no forced browse issued'
            unless @{ $m->{browse} } == $before + 1;
        die "browse target=[$m->{browse}[-1]] want [/srv/c3]"
            unless $m->{browse}[-1] eq '/srv/c3';
        die 'pending anchor not stored'
            unless ($w1->{remote_pending} // '') eq '/srv/c3';
        die 'remote_inflight not set' unless $w1->{remote_inflight};
        # ls_done COMMITS: the bar mirrors the listing, the anchor dies.
        my @dlg;
        $w1->_apply_event(
            { type => 'ls_done', path => '/srv/c3',
              entries => [{ name => 'c3.txt', type => 'file', size => 1 }] },
            \@dlg);
        die 'bar not committed'
            unless $w1->{gui}{lbl_remote_path}->get_text() eq '/srv/c3';
        die 'anchor survived ls_done' if exists $w1->{remote_pending};
        # ls_failed REVERTS to the last good path.
        $w1->{gui}{lbl_remote_path}->set_text('/srv/c3_gone');
        $w1->{remote_pending} = '/srv/c3_gone';
        $w1->_apply_event(
            { type => 'ls_failed', code => 'not_found',
              path => '/srv/c3_gone' }, \@dlg);
        die "bar=[$w1->{gui}{lbl_remote_path}->get_text()] want [/srv/c3]"
            unless $w1->{gui}{lbl_remote_path}->get_text() eq '/srv/c3';
        die 'anchor survived ls_failed' if exists $w1->{remote_pending};
        die "error label=[$w1->{gui}{lbl_remote_error}->get_text()]"
            unless $w1->{gui}{lbl_remote_error}->get_text()
                eq 'Directory not found: /srv/c3_gone';
        # C3 ui review NIT-2: an EMPTY bar is a silent no-op - no browse,
        # no anchor, the current directory goes back on the bar.
        my $b2 = scalar @{ $m->{browse} };
        $w1->{gui}{lbl_remote_path}->set_text('');
        $w1->_remote_entry_go();
        die 'empty bar issued a browse'
            unless @{ $m->{browse} } == $b2;
        die 'empty bar created an anchor' if exists $w1->{remote_pending};
        die "bar=[$w1->{gui}{lbl_remote_path}->get_text()] want [/srv/c3]"
            unless $w1->{gui}{lbl_remote_path}->get_text() eq '/srv/c3';
        return 'forced ls, commit + revert, empty no-op, anchor consumed';
    });

    chk('escape_reverts_focused_path_bars', sub {
        # C3 (D6): with a path bar focused, Escape reverts the bar and pulls
        # the focus out instead of closing the window.
        $w1->_update_controls();    # consistent state before grab_focus
        my $mk_ev = sub { return bless { kv => $_[0] }, 'FakeKeyPress'; };
        # Remote bar focused.
        my $re = $w1->{gui}{lbl_remote_path};
        $re->grab_focus();
        my $f = $w1->{gui}{window}->get_focus();
        die 'grab_focus on the remote bar did not take'
            unless defined $f && "$f" eq "$re";
        $re->set_text('/srv/typed_now');
        # C3 review MINOR-2: a navigation deferred while the session was busy
        # (anchor + target set by _remote_entry_go) must be consumed by the
        # Escape, not re-issued by the next free tick.
        $w1->{remote_pending} = '/srv/typed_now';
        $w1->{remote_desired} = '/srv/typed_now';
        $w1->_on_key_press($mk_ev->(65307));
        die 'window closing on Escape' if $w1->{closing};
        die "bar=[$re->get_text()] want [/srv/c3]"
            unless $re->get_text() eq '/srv/c3';
        die 'pending anchor survived Escape' if exists $w1->{remote_pending};
        die "deferred target=[$w1->{remote_desired}] want [/srv/c3]"
            unless ($w1->{remote_desired} // '') eq '/srv/c3';
        $f = $w1->{gui}{window}->get_focus();
        die 'focus still in the remote bar'
            unless defined $f && "$f" eq "$w1->{gui}{tree_remote}";
        # C3 ui review MINOR-2: an anchor-less deferred target (the Up
        # button's OQ-3 queue) is the user's, not the bar's - Escape reverts
        # the text but must NOT cancel it.
        $re->grab_focus();
        $re->set_text('/srv/typed_again');
        delete $w1->{remote_pending};
        $w1->{remote_desired} = '/srv/up_target';
        $w1->_on_key_press($mk_ev->(65307));
        die 'window closing on Escape' if $w1->{closing};
        die "bar=[$re->get_text()] want [/srv/c3]"
            unless $re->get_text() eq '/srv/c3';
        die "deferred target=[$w1->{remote_desired}] want [/srv/up_target]"
            unless ($w1->{remote_desired} // '') eq '/srv/up_target';
        # Restore the settled target for the checks that follow.
        $w1->{remote_desired} = '/srv/c3';
        # Local bar focused: same contract against local_cwd.
        my $le = $w1->{gui}{lbl_local_path};
        $le->grab_focus();
        $le->set_text('/tmp/typed_now');
        $w1->_on_key_press($mk_ev->(65307));
        die 'window closing on Escape' if $w1->{closing};
        die "local bar=[$le->get_text()] want [$w1->{local_cwd}]"
            unless $le->get_text() eq $w1->{local_cwd};
        $f = $w1->{gui}{window}->get_focus();
        die 'focus still in the local bar'
            unless defined $f && "$f" eq "$w1->{gui}{tree_local}";
        return 'both bars revert + focus out, no close';
    });

    chk('cancelled_event_status', sub {
        my @dlg;
        $w1->_apply_event({ type => 'cancelled' }, \@dlg);
        die 'active not cleared' if $w1->{active};
        die 'queued not cleared' if $w1->{queued};
        die "status=[" . status_of($w1) . "] want [Cancelled]"
            unless status_of($w1) eq 'Cancelled';
        my $p = $w1->{gui}{progress};
        die 'progress not reset'
            unless abs($p->get_fraction()) < 1e-9 && $p->get_text() eq '';
        my @c = grep { index($_, 'Transfer cancelled') == 0 } @{ $w1->{log} };
        die 'cancelled log line missing' unless @c;
        return 'Cancelled, progress reset';
    });

    # =========================================================================
    # C. lifecycle: close, destroy, shutdown_all
    # =========================================================================
    my $mgr1 = $w1->{manager};

    chk('idle_close_paints_and_destroys', sub {
        # Idle (no transfer, no listing): _on_close must NOT ask anything.
        die 'confirm dialogs leaked into the idle path: ['
            . join(' | ', @confirm_msgs) . ']' if @confirm_msgs;
        my $rc = $w1->_on_close();
        die "rc=$rc" unless $rc == 1;
        die 'closing not set' unless $w1->{closing};
        die "status=[" . status_of($w1) . "] want [Closing...]"
            unless status_of($w1) eq 'Closing...';
        # The synchronous grey-out surface (C20 MINOR-1): every control dead,
        # Close included - the checkbox must not stay the lone live widget.
        my @live = grep { $w1->{gui}{$_}->get_sensitive() } @SENSITIVE_KEYS;
        die "still live while closing: @live" if @live;
        # The deferred teardown runs from the idle callback on the main loop.
        my $ok = spin_until(sub { $w1->{destroyed} }, 8);
        die 'window not destroyed within 8s' unless $ok;
        die 'pump_source not removed' if defined $w1->{pump_source};
        die 'manager not dropped' if defined $w1->{manager};
        die 'registry slot survived' if exists $PACFileTransferUI::WINDOWS{$UUID[0]};
        die 'auth not wiped' if defined $mgr1->{auth};
        # Exact sequence: the idle callback shuts the manager down once and
        # _destroy shuts it down again (idempotent by design); no cancel, the
        # session was idle.
        my @calls = @{ $mgr1->{calls} };
        die 'unexpected calls: ' . join(',', @calls)
            unless @calls == 2 && $calls[0] eq 'shutdown' && $calls[1] eq 'shutdown';
        return 'Closing... + grey-out, idle teardown, calls: ' . join(',', @calls);
    });

    chk('pump_frozen_after_destroy', sub {
        # The timeout source is REMOVED on destroy, so no tick may reach the
        # (wiped) manager anymore.  Combined with the pump_source-undef check
        # above this is the strongest signal available from inside the probe.
        my $before = $mgr1->{pump_count};
        spin_for(0.3);
        my $after = $mgr1->{pump_count};
        die "pump ticks leaked after destroy: $before -> $after"
            unless $after == $before;
        return "ticks frozen at $after";
    });

    chk('destroy_is_idempotent', sub {
        # _destroy is the insurance against external WM destroys: a second
        # call (the 'destroy' signal re-entry path) must be a no-op.
        my $calls_before = join(',', @{ $mgr1->{calls} });
        eval { $w1->_destroy() };
        die "second _destroy died: $@" if $@;
        die 'lifecycle calls changed'
            unless join(',', @{ $mgr1->{calls} }) eq $calls_before;
        return 're-entry safe';
    });

    # --- busy close: confirm declined, then confirmed ------------------------
    my $w2;
    chk('busy_close_declined_stays_open', sub {
        $w2 = PACFileTransferUI->open_for($main, $UUID[1]);
        die 'w2 not opened' unless defined $w2;
        my @dlg;
        $w2->_apply_event(
            { type => 'request_start', direction => 'download', remote_base => '/srv' },
            \@dlg);
        die 'active not set' unless $w2->{active};
        @confirm_queue = (0);    # the user answers "no"
        my $rc = $w2->_on_close();
        die "rc=$rc" unless $rc == 1;
        die 'closing set on decline' if $w2->{closing};
        die 'destroyed on decline' if $w2->{destroyed};
        die 'lifecycle calls on decline: ' . join(',', @{ $w2->{manager}{calls} })
            if @{ $w2->{manager}{calls} };
        die 'confirm message not recorded' unless @confirm_msgs;
        die "confirm msg=[$confirm_msgs[-1]]"
            unless $confirm_msgs[-1]
                eq 'A transfer is in progress. Cancel it and close the window?';
        return 'declined: window stays, nothing cancelled';
    });

    chk('busy_close_confirmed_cancels', sub {
        my $m = $w2->{manager};
        @confirm_queue = (1);    # the user answers "yes"
        my $rc = $w2->_on_close();
        die "rc=$rc" unless $rc == 1;
        die 'closing not set' unless $w2->{closing};
        my $ok = spin_until(sub { $w2->{destroyed} }, 8);
        die 'not destroyed after confirm' unless $ok;
        my @calls = @{ $m->{calls} };
        # Exact sequence: the idle callback cancels the busy transfer and
        # shuts the manager down, _destroy shuts it down again (idempotent
        # by design).
        die 'unexpected calls: ' . join(',', @calls)
            unless @calls == 3
                && $calls[0] eq 'cancel'
                && $calls[1] eq 'shutdown'
                && $calls[2] eq 'shutdown';
        die 'pump_source survived' if defined $w2->{pump_source};
        return 'confirmed: ' . join(',', @calls);
    });

    # --- shutdown_all sweep ---------------------------------------------------
    chk('shutdown_all_sweeps_registry', sub {
        my $w3 = PACFileTransferUI->open_for($main, $UUID[2]);
        my $w4 = PACFileTransferUI->open_for($main, $UUID[3]);
        die 'w3/w4 not opened' unless defined $w3 && defined $w4;
        # Direct state setup for the cancel branch (queued>0); the increment
        # lives in the enqueue handlers, shutdown_all only reads the flag.
        $w3->{queued} = 2;
        my $m3 = $w3->{manager};
        my $m4 = $w4->{manager};
        my $rc = PACFileTransferUI->shutdown_all();
        die "rc=$rc" unless $rc == 1;
        die 'registry not empty: ' . join(',', keys %PACFileTransferUI::WINDOWS)
            if keys %PACFileTransferUI::WINDOWS;
        die 'w3 not destroyed' unless $w3->{destroyed};
        die 'w4 not destroyed' unless $w4->{destroyed};
        # Exact sequences: shutdown_all cancels a busy window first, then
        # _destroy shuts every manager down exactly once.
        my @c3 = @{ $m3->{calls} };
        die 'w3 unexpected calls (queued>0): ' . join(',', @c3)
            unless @c3 == 2 && $c3[0] eq 'cancel' && $c3[1] eq 'shutdown';
        my @c4 = @{ $m4->{calls} };
        die 'w4 unexpected calls (idle): ' . join(',', @c4)
            unless @c4 == 1 && $c4[0] eq 'shutdown';
        die 'w3 pump_source survived' if defined $w3->{pump_source};
        die 'w4 pump_source survived' if defined $w4->{pump_source};
        return 'registry empty, w3 cancel+shutdown, w4 shutdown only';
    });

    chk('no_modals_on_happy_paths', sub {
        die 'unexpected message dialogs: ' . join(' | ', @message_msgs)
            if @message_msgs;
        return 'no _show_message calls (only the 2 expected confirms)';
    });

    return 1;
}

__END__

=head1 AUTHOR

Artem Naumov <simper@outlook.com>

=head1 LICENSE

This program is free software: you can redistribute it and/or modify it under
the GNU General Public License version 3.

=cut