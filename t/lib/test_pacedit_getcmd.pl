#!/usr/bin/perl

###############################################################################
# Functional test for PACEdit's 'Get Command line' path (crypt GetCMD fix).
#
# The editor must hand asbru_conn a short-lived DECRYPTED, marker-free temp
# snapshot instead of the raw on-disk asbru.nfreeze: asbru_conn never decrypts
# the cfg it is given, so the raw file made it see ciphertext (a misleading
# 'Unable to find entry' from the KeePass seed, and ciphertext secrets in the
# printed command line).
#
# Nothing here may touch the user's screen or spawn a real program:
# _wMessage and PACUtils::run_cmd are stubbed before the first call under test,
# the KeePass handler is faked through %PACMain::FUNCS{_KEEPASS} (with
# hasMasterPassword() == 1 the interactive seed block is never entered), and
# the object under test is a bless-only PACEdit - no GUI is built. Requiring
# PACEdit initializes Gtk3, so the test skips without a display, like
# test_rdp_redir_editor.pl.
###############################################################################

use strict;
use warnings;
use utf8;

use FindBin qw($Bin $RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use Encode qw(encode);
use Storable qw(fd_retrieve);
use Cwd qw(abs_path);

# Skip if no display (requiring PACEdit initializes Gtk3).
if (!$ENV{DISPLAY} && !$ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACEdit initializes Gtk3)';
}

my $tmp;
BEGIN {
    # PACEdit and PACMethod resolve their lib paths through FindBin's $RealBin
    # (PACMethod requires "$RealBin/lib/method/PACMethod_*.pm"); point it at
    # the repo root BEFORE they are required - same pattern as
    # test_chain_payload.pl - and give PACUtils/PACEdit their ASBRU_CFG.
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    require File::Temp;
    $tmp = File::Temp::tempdir('asbru_getcmd_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

require PACEdit;
require PACCryptStore;
require PACUtils;

# --- stubs: no dialogs, no real subprocess -----------------------------------

my @WMESSAGES;    # { msg, class } in call order
my @RUNS;         # argv lists in call order
my @SNAPSHOTS;    # snapshots read back from the temp file, in call order
my @SNAP_MODES;   # st_mode of the temp file, captured while it still exists
my $RUN_MODE = 'ok';       # 'ok' | 'die' | 'fail-ccode' | 'markup'
my $NSTORE_MODE = 'ok';    # 'ok' | 'partial-die'

{
    no warnings qw(redefine once);
    *PACEdit::_wMessage = sub {
        my ($win, $msg, $modal, $selectable, $class) = @_;
        push @WMESSAGES, { msg => defined $msg ? $msg : '', class => $class };
        return 1;
    };
    *PACUtils::run_cmd = sub {
        my ($args) = @_;
        push @RUNS, $args->{argv};
        die "stub run_cmd failure\n" if $RUN_MODE eq 'die';
        my $path = $args->{argv}[2];
        my @st = stat($path);
        push @SNAP_MODES, defined $st[2] ? $st[2] & 07777 : -1;
        # fail-ccode: asbru_conn ran but exited non-zero with stderr - the
        # handler must surface a generic error, not an empty info box.
        if ($RUN_MODE eq 'fail-ccode') {
            return ("", "stub asbru_conn: Unable to find entry\n", 1);
        }
        # markup: asbru_conn output carries markup-sensitive characters that
        # the handler must escape before the info dialog.
        if ($RUN_MODE eq 'markup') {
            return ('<b>&"cmd"</b>', '', 0);
        }
        open my $fh, '<', $path or die "cannot open snapshot $path: $!";
        my $snap = fd_retrieve($fh);
        close $fh;
        push @SNAPSHOTS, $snap;
        return ("COMMAND-LINE-FOR-$args->{argv}[3]", '', 0);
    };
    # nstore_fd is imported from Storable into PACEdit; stub it so a mid-store
    # failure (partial plaintext on disk) can be exercised without a real
    # Storable failure. 'ok' delegates to the real nstore_fd on the same handle.
    *PACEdit::nstore_fd = sub {
        my ($snap, $fh) = @_;
        if ($NSTORE_MODE eq 'partial-die') {
            print $fh 'partial-plaintext';
            die "stub nstore_fd: died mid-store\n";
        }
        return Storable::nstore_fd($snap, $fh);
    };
}

# Fake KeePass handler. hasMasterPassword() == 1 keeps _getCommandLine() out
# of the interactive seed block, so no real KeePass dialog can ever appear.
{
    package FakeKP;
    sub new              { my ($class) = @_; return bless {}, $class; }
    sub hasMasterPassword { 1 }
    sub hasKeePassField   { 0 }
    sub setMasterPassword { 1 }
}
{
    no warnings qw(once);
    $PACMain::FUNCS{_KEEPASS} = FakeKP->new();
}

# --- fixtures -----------------------------------------------------------------

my $cipher = PACCryptStore::_cipher();
sub enc { return $cipher->encrypt_hex(encode('UTF-8', $_[0])); }

# Real ciphertexts (random salt/IV per call, so every fixture value is
# distinct ciphertext that decrypts back to its plaintext).
my $CT_SUDO = enc('getcmd-sudo');
my $CT_PASS = enc('getcmd-pass');
my $CT_PHRA = enc('getcmd-phrase');
my $CT_KP   = enc('getcmd-kp');

# A connection in its lazy on-disk shape: ciphertext secrets with '_crypt'
# markers, plus a second (unrelated) profile the snapshot must NOT carry.
sub base_cfg {
    my ($uuid) = @_;
    return {
        defaults => {
            'sudo password' => $CT_SUDO,
            keepass         => { password => $CT_KP },
            _crypt          => { 'sudo password' => 1, 'keepass password' => 1 },
        },
        environments => {
            $uuid => {
                name       => 'GetCmdConn',
                pass       => $CT_PASS,
                passphrase => $CT_PHRA,
                expect     => [],
                variables  => [],
                _crypt     => { pass => 1, passphrase => 1 },
            },
            'other-uuid' => {
                name      => 'OtherConn',
                pass      => 'plain-other-pass',
                expect    => [],
                variables => [],
            },
        },
        tmp => {
            uuid          => $uuid,
            'log file'    => "$tmp/tmp/session.log",
            socket        => "$tmp/tmp/asbru.sock",
            'socket exec' => "$tmp/tmp/exec.pid",
            # session-shared fields the snapshot must NOT carry
            xid               => '0xdeadbeef',
            width             => 1024,
            height            => 768,
            randomSocksTunnel => 10505,
        },
    };
}

sub editor_for {
    my ($cfg, $uuid) = @_;
    return bless { _CFG => $cfg, _UUID => $uuid, _WINDOWEDIT => 'fake-window' },
        'PACEdit';
}

sub reset_captures {
    @WMESSAGES = (); @RUNS = (); @SNAPSHOTS = (); @SNAP_MODES = ();
    $RUN_MODE = 'ok';
    $NSTORE_MODE = 'ok';
}

# Entries left in $CFG_DIR/tmp (the directory may not exist yet).
sub tmp_entries {
    my $dir = "$tmp/tmp";
    return () unless -d $dir;
    opendir my $d, $dir or return ();
    my @e = grep { !/^\.\.?$/ } readdir $d;
    closedir $d;
    return @e;
}

# ---------------------------------------------------------------------------
# 1. missing $CFG_DIR/tmp: fail closed, nothing spawned, no partial file
# ---------------------------------------------------------------------------

reset_captures();
my $stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    is(editor_for(base_cfg('uuid-no-tmp'), 'uuid-no-tmp')->_getCommandLine(), 1,
        'missing tmp dir: handler returns 1');
}
is(scalar @RUNS, 0, 'missing tmp dir: asbru_conn was NOT spawned');
is(scalar @WMESSAGES, 1, 'missing tmp dir: one user message');
is($WMESSAGES[0]{class}, 'w-error', 'missing tmp dir: error class');
like($WMESSAGES[0]{msg}, qr/Could not prepare the connection configuration/,
    'missing tmp dir: generic user message');
like($stderr, qr/ERROR: Get Command line: cannot write temp cfg/,
    'missing tmp dir: details only on STDERR');
ok(!grep({ /^getcmd_/ } tmp_entries()), 'missing tmp dir: no temp file left behind');

mkdir("$tmp/tmp", 0700) unless -d "$tmp/tmp";
ok(-d "$tmp/tmp", 'the fixture $CFG_DIR/tmp exists for the remaining cases');

# ---------------------------------------------------------------------------
# 2. happy path: decrypted, marker-free snapshot; raw cfg never passed on
# ---------------------------------------------------------------------------

reset_captures();
my $cfg = base_cfg('uuid-happy');
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    is(editor_for($cfg, 'uuid-happy')->_getCommandLine(), 1, 'happy: handler returns 1');
}
unlike($stderr, qr/ERROR/, 'happy: nothing ERROR-ish on STDERR');

is(scalar @RUNS, 1, 'happy: asbru_conn spawned exactly once');
my $argv = $RUNS[0];
is($argv->[1], "$FindBin::RealBin/lib/asbru_conn",
    'happy: asbru_conn resolved from the repo root');
my $path = $argv->[2];
like($path, qr/^\Q$tmp\E\/tmp\/getcmd_/,
    'happy: temp path under $CFG_DIR/tmp with a random getcmd_ name');
isnt($path, "$tmp/asbru.nfreeze", 'happy: not the raw on-disk cfg');
is($argv->[3], 'uuid-happy', 'happy: connection uuid passed through');
is($argv->[4], '0', 'happy: first trailing flag');
is($argv->[5], '1', 'happy: second trailing flag');

ok(!-e $path, 'happy: temp snapshot removed after the synchronous run');
is(scalar tmp_entries(), 0, 'happy: no temp file left in $CFG_DIR/tmp');

is(scalar @SNAPSHOTS, 1, 'happy: one snapshot captured while the file existed');
is($SNAP_MODES[0], 0600, 'happy: temp snapshot was owner-only (0600)');
my $snap = $SNAPSHOTS[0];
ok(exists $snap->{environments}{'uuid-happy'},
    'happy: snapshot carries the edited connection');
ok(!exists $snap->{environments}{'other-uuid'},
    'happy: snapshot excludes other profiles');
ok(exists $snap->{tmp}, 'happy: snapshot carries tmp (asbru_conn reads it)');
is($snap->{tmp}{uuid}, 'uuid-happy', 'happy: tmp.uuid points at the connection');
ok(exists $snap->{tmp}{'log file'} && exists $snap->{tmp}{socket}
    && exists $snap->{tmp}{'socket exec'},
    'happy: asbru_conn-read tmp fields kept');
ok(!exists $snap->{tmp}{xid} && !exists $snap->{tmp}{width}
    && !exists $snap->{tmp}{height} && !exists $snap->{tmp}{randomSocksTunnel},
    'happy: session-shared tmp fields dropped from the snapshot');
ok(exists $cfg->{tmp}{xid} && exists $cfg->{tmp}{width}
    && exists $cfg->{tmp}{height} && exists $cfg->{tmp}{randomSocksTunnel},
    'happy: live tmp keeps the session-shared fields');
ok(!PACCryptStore::has_markers($snap), 'happy: snapshot has no _crypt markers');
is($snap->{environments}{'uuid-happy'}{pass}, 'getcmd-pass',
    'happy: pass decrypted in the snapshot');
is($snap->{environments}{'uuid-happy'}{passphrase}, 'getcmd-phrase',
    'happy: passphrase decrypted in the snapshot');
is($snap->{defaults}{'sudo password'}, 'getcmd-sudo',
    'happy: sudo password decrypted in the snapshot');
is($snap->{defaults}{keepass}{password}, 'getcmd-kp',
    'happy: keepass password decrypted in the snapshot');

# The live cfg keeps its lazy state for the edited connection (the snapshot
# work happened on a dclone). decrypt_defaults() on the live defaults is the
# pre-existing handler behaviour and stays.
is($cfg->{environments}{'uuid-happy'}{pass}, $CT_PASS,
    'happy: live env pass still ciphertext');
ok(exists $cfg->{environments}{'uuid-happy'}{_crypt}{pass},
    'happy: live env marker intact');
is($cfg->{defaults}{keepass}{password}, 'getcmd-kp',
    'happy: live defaults decrypted in place (pre-existing behaviour)');

is(scalar @WMESSAGES, 1, 'happy: one user message');
is($WMESSAGES[0]{class}, 'w-info', 'happy: info class');
is($WMESSAGES[0]{msg}, 'COMMAND-LINE-FOR-uuid-happy',
    'happy: asbru_conn output shown to the user');

# ---------------------------------------------------------------------------
# 3. undecryptable ciphertext: fail closed (no spawn, generic message)
# ---------------------------------------------------------------------------

reset_captures();
my $cfg_bad = base_cfg('uuid-bad');
$cfg_bad->{environments}{'uuid-bad'}{pass} = 'de' x 20;   # valid hex, not ciphertext
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    is(editor_for($cfg_bad, 'uuid-bad')->_getCommandLine(), 1,
        'bad cipher: handler returns 1');
}
is(scalar @RUNS, 0, 'bad cipher: asbru_conn NOT spawned (fail closed)');
is(scalar tmp_entries(), 0, 'bad cipher: no temp file created');
is(scalar @WMESSAGES, 1, 'bad cipher: one user message');
is($WMESSAGES[0]{class}, 'w-error', 'bad cipher: error class');
like($WMESSAGES[0]{msg}, qr/Could not decrypt the connection secrets/,
    'bad cipher: generic user message');
like($stderr, qr/ERROR: Get Command line: no decrypted snapshot for 'uuid-bad' \(decrypt\)/,
    'bad cipher: details only on STDERR');
is($cfg_bad->{environments}{'uuid-bad'}{pass}, 'de' x 20,
    'bad cipher: live cfg untouched');

# ---------------------------------------------------------------------------
# 4. connection missing from the cfg: fail closed (old code died 'Profile does
#    not exist' from asbru_conn reading the raw file)
# ---------------------------------------------------------------------------

reset_captures();
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    is(editor_for({ defaults => {}, environments => {}, tmp => {} }, 'uuid-gone')
            ->_getCommandLine(), 1,
        'missing env: handler returns 1');
}
is(scalar @RUNS, 0, 'missing env: asbru_conn NOT spawned');
is(scalar @WMESSAGES, 1, 'missing env: one user message');
is($WMESSAGES[0]{class}, 'w-error', 'missing env: error class');
like($WMESSAGES[0]{msg}, qr/Could not find the connection configuration/,
    'missing env: generic user message');
like($stderr, qr/ERROR: Get Command line: no decrypted snapshot for 'uuid-gone' \(missing_env\)/,
    'missing env: details only on STDERR');

# ---------------------------------------------------------------------------
# 5. run_cmd dies: temp snapshot still removed, generic error shown
# ---------------------------------------------------------------------------

reset_captures();
$RUN_MODE = 'die';
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    is(editor_for(base_cfg('uuid-run-die'), 'uuid-run-die')->_getCommandLine(), 1,
        'run_cmd die: handler returns 1');
}
is(scalar @RUNS, 1, 'run_cmd die: spawn was attempted');
my $dead_path = $RUNS[0][2];
ok(defined $dead_path && !-e $dead_path,
    'run_cmd die: temp snapshot removed even on failure');
is(scalar tmp_entries(), 0, 'run_cmd die: no temp file left in $CFG_DIR/tmp');
is(scalar @WMESSAGES, 1, 'run_cmd die: one user message');
is($WMESSAGES[0]{class}, 'w-error', 'run_cmd die: error class');
like($WMESSAGES[0]{msg}, qr/Could not get the command line/,
    'run_cmd die: generic user message');
like($stderr, qr/ERROR: Get Command line: run_cmd failed/,
    'run_cmd die: details only on STDERR');

# ---------------------------------------------------------------------------
# 6. plain (unencrypted) config: unchanged pass-through
# ---------------------------------------------------------------------------

reset_captures();
my $cfg_plain = {
    defaults => { 'sudo password' => '', keepass => { password => '' } },
    environments => {
        'uuid-plain' => {
            name => 'Plain', pass => 'plain-secret', passphrase => '',
            expect => [], variables => [],
        },
    },
    tmp => { uuid => 'uuid-plain', 'log file' => "$tmp/tmp/p.log",
             socket => "$tmp/tmp/p.sock", 'socket exec' => '' },
};
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    is(editor_for($cfg_plain, 'uuid-plain')->_getCommandLine(), 1,
        'plain: handler returns 1');
}
is(scalar @RUNS, 1, 'plain: asbru_conn spawned');
ok(!-e $RUNS[0][2], 'plain: temp snapshot removed');
my $psnap = $SNAPSHOTS[0];
ok(!PACCryptStore::has_markers($psnap), 'plain: no markers in the snapshot');
is($psnap->{environments}{'uuid-plain'}{pass}, 'plain-secret',
    'plain: value passes through unchanged');
is($WMESSAGES[0]{class}, 'w-info', 'plain: info class');
is($WMESSAGES[0]{msg}, 'COMMAND-LINE-FOR-uuid-plain', 'plain: output shown');

# ---------------------------------------------------------------------------
# 7. every run gets its own temp name (no reuse, no collision)
# ---------------------------------------------------------------------------

reset_captures();
is(editor_for(base_cfg('uuid-u1'), 'uuid-u1')->_getCommandLine(), 1,
    'unique: first call returns 1');
is(editor_for(base_cfg('uuid-u2'), 'uuid-u2')->_getCommandLine(), 1,
    'unique: second call returns 1');
is(scalar @RUNS, 2, 'unique: two spawns');
like($RUNS[0][2], qr/getcmd_/, 'unique: first temp name');
like($RUNS[1][2], qr/getcmd_/, 'unique: second temp name');
isnt($RUNS[0][2], $RUNS[1][2], 'unique: two different temp names');
ok(!-e $RUNS[0][2] && !-e $RUNS[1][2], 'unique: both temp snapshots removed');
is(scalar tmp_entries(), 0, 'unique: nothing left in $CFG_DIR/tmp');

# ---------------------------------------------------------------------------
# 8. asbru_conn exits non-zero: generic error (not an empty info box), its
#    stderr only on STDERR, temp snapshot still removed
# ---------------------------------------------------------------------------

reset_captures();
$RUN_MODE = 'fail-ccode';
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    is(editor_for(base_cfg('uuid-ccode'), 'uuid-ccode')->_getCommandLine(), 1,
        'non-zero exit: handler returns 1');
}
is(scalar @RUNS, 1, 'non-zero exit: asbru_conn was spawned');
my $cc_path = $RUNS[0][2];
ok(defined $cc_path && !-e $cc_path,
    'non-zero exit: temp snapshot removed after the failed run');
is(scalar tmp_entries(), 0, 'non-zero exit: no temp file left in $CFG_DIR/tmp');
is(scalar @WMESSAGES, 1, 'non-zero exit: one user message');
is($WMESSAGES[0]{class}, 'w-error', 'non-zero exit: error class (not empty info)');
like($WMESSAGES[0]{msg}, qr/Could not get the command line/,
    'non-zero exit: generic user message');
like($stderr, qr/ERROR: Get Command line: asbru_conn exited with code 1/,
    'non-zero exit: exit code logged to STDERR');
like($stderr, qr/Unable to find entry/,
    'non-zero exit: asbru_conn stderr logged to STDERR');
unlike($WMESSAGES[0]{msg}, qr/Unable to find entry/,
    'non-zero exit: asbru_conn stderr NOT leaked into the user dialog');

# ---------------------------------------------------------------------------
# 9. partial temp write (nstore_fd dies mid-store): the half-written plaintext
#    snapshot is removed, nothing spawned, generic error
# ---------------------------------------------------------------------------

reset_captures();
$NSTORE_MODE = 'partial-die';
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    is(editor_for(base_cfg('uuid-partial'), 'uuid-partial')->_getCommandLine(), 1,
        'partial write: handler returns 1');
}
is(scalar @RUNS, 0, 'partial write: asbru_conn NOT spawned');
is(scalar tmp_entries(), 0, 'partial write: partial temp file removed');
is(scalar @WMESSAGES, 1, 'partial write: one user message');
is($WMESSAGES[0]{class}, 'w-error', 'partial write: error class');
like($WMESSAGES[0]{msg}, qr/Could not prepare the connection configuration/,
    'partial write: generic user message');
like($stderr, qr/ERROR: Get Command line: cannot write temp cfg/,
    'partial write: details only on STDERR');

# ---------------------------------------------------------------------------
# 10. decrypt_all dies: the exception is logged to STDERR (text only, no field
#     values), fail closed with the generic decrypt error, nothing spawned
# ---------------------------------------------------------------------------

reset_captures();
my $cfg_died = base_cfg('uuid-die-all');
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    no warnings 'once';   # the real decrypt_all call lives in PACEdit.pm
    local *PACCryptStore::decrypt_all = sub { die "stub decrypt_all die\n" };
    is(editor_for($cfg_died, 'uuid-die-all')->_getCommandLine(), 1,
        'decrypt_all die: handler returns 1');
}
is(scalar @RUNS, 0, 'decrypt_all die: asbru_conn NOT spawned');
is(scalar tmp_entries(), 0, 'decrypt_all die: no temp file created');
is(scalar @WMESSAGES, 1, 'decrypt_all die: one user message');
is($WMESSAGES[0]{class}, 'w-error', 'decrypt_all die: error class');
like($WMESSAGES[0]{msg}, qr/Could not decrypt the connection secrets/,
    'decrypt_all die: generic user message');
like($stderr, qr/decrypt_all failed for 'uuid-die-all': <stub decrypt_all die>/,
    'decrypt_all die: exception text logged to STDERR');

# ---------------------------------------------------------------------------
# 11. snapshot copy dies (dclone): logged to STDERR, generic retry message
#     (not the decrypt-specific one), nothing spawned, live cfg untouched
# ---------------------------------------------------------------------------

reset_captures();
my $cfg_clone_die = base_cfg('uuid-dclone-die');
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    no warnings 'once';   # the real dclone calls live in PACEdit.pm
    local *PACEdit::dclone = sub { die "stub dclone die\n" };
    is(editor_for($cfg_clone_die, 'uuid-dclone-die')->_getCommandLine(), 1,
        'dclone die: handler returns 1');
}
is(scalar @RUNS, 0, 'dclone die: asbru_conn NOT spawned');
is(scalar tmp_entries(), 0, 'dclone die: no temp file created');
is(scalar @WMESSAGES, 1, 'dclone die: one user message');
is($WMESSAGES[0]{class}, 'w-error', 'dclone die: error class');
like($WMESSAGES[0]{msg}, qr/Could not get the command line/,
    'dclone die: generic retry user message');
unlike($WMESSAGES[0]{msg}, qr/Could not decrypt/,
    'dclone die: not the decrypt-specific message');
like($stderr, qr/snapshot failed for 'uuid-dclone-die': <stub dclone die>/,
    'dclone die: exception text logged to STDERR');
is($cfg_clone_die->{environments}{'uuid-dclone-die'}{pass}, $CT_PASS,
    'dclone die: live cfg still ciphertext');

# ---------------------------------------------------------------------------
# 12. empty ASBRU_CFG: fall back to the PACConfigDir default dir, never /tmp
# ---------------------------------------------------------------------------

reset_captures();
my $home = File::Temp::tempdir('asbru_getcmd_home_XXXXXX', TMPDIR => 1, CLEANUP => 1);
require File::Path;
File::Path::make_path("$home/.config/asbrux-cm/tmp");
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    local $ENV{ASBRU_CFG} = '';
    local $ENV{HOME} = $home;
    is(editor_for(base_cfg('uuid-default-dir'), 'uuid-default-dir')->_getCommandLine(), 1,
        'empty ASBRU_CFG: handler returns 1');
}
is(scalar @RUNS, 1, 'empty ASBRU_CFG: asbru_conn spawned');
like($RUNS[0][2], qr/^\Q$home\E\/\.config\/asbrux-cm\/tmp\/getcmd_/,
    'empty ASBRU_CFG: snapshot under the default config dir');
unlike($RUNS[0][2], qr{^/tmp/getcmd_},
    'empty ASBRU_CFG: not a bare system-/tmp snapshot (DIR fallback bug)');
ok(!-e $RUNS[0][2], 'empty ASBRU_CFG: temp snapshot removed');
is(scalar tmp_entries(), 0, 'empty ASBRU_CFG: fixture tmp dir untouched');
is(scalar @WMESSAGES, 1, 'empty ASBRU_CFG: one user message');
is($WMESSAGES[0]{class}, 'w-info', 'empty ASBRU_CFG: info class');

# ---------------------------------------------------------------------------
# 13. markup-sensitive command line: escaped before the info dialog (the line
#     comes from asbru_conn and reaches set_markup)
# ---------------------------------------------------------------------------

reset_captures();
$RUN_MODE = 'markup';
$stderr = '';
{
    local *STDERR;
    open STDERR, '>', \$stderr or die "cannot redirect STDERR: $!";
    is(editor_for(base_cfg('uuid-markup'), 'uuid-markup')->_getCommandLine(), 1,
        'markup: handler returns 1');
}
is(scalar @RUNS, 1, 'markup: asbru_conn spawned');
is(scalar @WMESSAGES, 1, 'markup: one user message');
is($WMESSAGES[0]{class}, 'w-info', 'markup: info class');
is($WMESSAGES[0]{msg}, '&lt;b&gt;&amp;&quot;cmd&quot;&lt;/b&gt;',
    'markup: <, & and " escaped in the shown command');

done_testing();
