#!/usr/bin/perl
#
# Headless behavioural tests for the pure helpers of the F4 file-transfer
# window (lib/PACFileTransferUI.pm): the event_text mapper (msgids, argument
# arity, ref/undef normalisation), the path helpers, format_size,
# sort_entries, local_list and the prepare_auth credential chain (happy
# path, every error code, the KeePass branch, live-cfg laziness).
#
# No Gtk widget is created, no D-Bus is touched and no process is spawned;
# the only GTK dependency is the gtk_init that PACUtils runs at load time
# (same pattern as t/lib/test_subst_regression.pl).  The source-level guards
# (menu wiring, dialog rules, secret safety) live in
# t/lib/test_f4_transfer_ui_wiring.pl.
#
# Usage:
#   prove -Ilib t/lib/test_file_transfer_ui_logic.pl
#

use strict;
use warnings;
use utf8;
use Test::More;
use FindBin qw($RealBin);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use Storable qw(dclone);
use POSIX qw(setlocale LC_ALL);
use Data::Dumper;

BEGIN {
    # A private config dir BEFORE PACUtils resolves its config paths at load.
    require File::Temp;
    $ENV{ASBRU_CFG} = tempdir('asbrux-f4ui-logic-XXXX', TMPDIR => 1, CLEANUP => 1);
    # Deterministic msgids: no catalog override at load time, and the C
    # locale is pinned right after the modules load (see below).
    $ENV{ASBRU_LANGUAGE} = 'en';
    delete $ENV{ASBRU_UI_LANG};
    delete $ENV{LANGUAGE};
}

use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
       "$RealBin/../../lib/edit", "$RealBin/../../lib/method";

if (!defined $ENV{DISPLAY} && !defined $ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACUtils initializes Gtk3 at load)';
}

require PACFileTransferUI;
require PACFileTransfer;
PACFileTransfer->import(qw(resolve_auth));

# Pin translations to "none": under the C locale with no LANGUAGE set, every
# _t() call returns its msgid unchanged, so the assertions below can pin the
# English strings regardless of the catalogs shipped in res/locale.
setlocale(LC_ALL, 'C');

# ---------------------------------------------------------------------------
# The coded-message inventory (plan 1.1.10): code => [min_args, max_args,
# msgid].  The wiring test pins the literal _t() branches; here the same
# table drives the behavioural checks (arity, placeholder handling).
# ---------------------------------------------------------------------------
my %mapper = (
    malformed_line     => [1, 1, 'Unrecognized line in the remote listing: %s'],
    unsafe_names_skipped => [1, 1, 'Skipped remote entries with unsafe names: %s'],
    bad_local_path     => [1, 1, 'Invalid local path: %s'],
    path_not_found     => [1, 1, 'Path not found: %s'],
    broken_symlink     => [1, 1, 'Broken symbolic link skipped: %s'],
    special_file       => [1, 1, 'Special file skipped: %s'],
    unreadable_dir     => [1, 1, 'Directory could not be read: %s'],
    depth_cap          => [2, 2, 'Too deeply nested, skipped: %s (limit %s)'],
    dir_loop           => [1, 1, 'Directory loop detected, skipped: %s'],
    symlink_loop       => [1, 1, 'Symbolic link loop detected, skipped: %s'],
    remote_ls_failed   => [2, 2, 'Could not list remote directory %s: %s'],
    remote_not_a_dir   => [2, 2, 'Remote path %s is not a directory (%s), skipped'],
    bad_local_target   => [1, 1, 'Local target is not a directory: %s'],
    bad_entries        => [0, 0, 'Internal error: the transfer plan has no entries'],
    bad_files          => [0, 0, 'Internal error: the file selection is malformed'],
    not_a_file         => [1, 1, 'Not a file, skipped: %s'],
    remote_base_missing => [1, 1, 'Remote directory does not exist: %s'],
    bad_remote_base    => [1, 1, 'Invalid remote path: %s'],
    bad_direction      => [1, 1, 'Invalid transfer direction: %s'],
    bad_ls_cb          => [0, 0, 'Internal error: no directory listing callback'],
    unquotable_path    => [1, 1, 'The path cannot be quoted for SFTP: %s'],
    mkdir_local_failed => [2, 2, 'Could not create the local directory %s: %s'],
    mkdir_failed       => [1, 1, 'Could not create the remote directory: %s'],
    transfer_failed    => [1, 1, 'Transfer failed: %s'],
    browse_busy        => [0, 0, 'The connection is busy, try again later'],
    manager_shutdown   => [0, 0, 'The transfer session is already closed'],
    not_found          => [0, 0, 'Directory not found'],
    error              => [0, 1, 'Could not read the directory: %s'],
    cancelled          => [0, 0, 'Listing cancelled'],
    hostkey_changed    => [1, 1, 'The host key has changed (%s) - connection refused. known_hosts was not modified.'],
    hostkey_refused    => [1, 1, 'The host key was refused: %s'],
    conn_lost          => [1, 1, 'Connection lost: %s'],
    dns_error          => [1, 1, 'Could not resolve the host name: %s'],
    auth_denied        => [1, 1, 'Authentication failed: %s'],
    no_passphrase      => [1, 1, 'The private key needs a passphrase: %s'],
    spawn_failed       => [0, 1, 'Could not start sftp: %s'],
    connect_timeout    => [1, 1, 'Connection timed out (the connect limit was exceeded by %s seconds)'],
    session_error      => [1, 1, 'Session error: %s'],
    session_eof        => [0, 0, 'The sftp session ended unexpectedly'],
    session_exit       => [1, 1, 'The sftp client exited: %s'],
    bad_auth_type      => [0, 1, 'Unsupported authentication type: %s'],
    bad_host           => [0, 0, 'The connection has no valid host name'],
    bad_user           => [0, 0, 'The user name contains invalid characters'],
    bad_port           => [1, 1, 'Invalid port: %s'],
    no_password        => [0, 0, 'No password is saved for this connection'],
    bad_key            => [0, 0, 'The private key path contains invalid characters'],
    bad_pass           => [0, 0, 'The password contains invalid characters'],
    bad_passphrase     => [0, 0, 'The passphrase contains invalid characters'],
    invalid_dest       => [0, 0, 'Invalid destination for sftp'],
    decrypt_failed     => [0, 0, 'Could not decrypt the saved credentials for this connection'],
    keepass_failed     => [0, 0, 'Could not read the password from KeePassXC'],
    no_connection      => [0, 0, 'The connection no longer exists'],
);

subtest 'event_text: mapping, arity and argument handling' => sub {
    # Every code formats with its full argument set: no warnings, no leftover
    # printf placeholder.
    for my $code (sort keys %mapper) {
        my ($min, $max) = @{ $mapper{$code} };
        my @args = map { "a$_" } (1 .. $max);
        my @warns;
        my $text;
        {
            local $SIG{__WARN__} = sub { push @warns, $_[0] };
            $text = PACFileTransferUI::event_text($code, \@args);
        }
        is_deeply(\@warns, [], "$code: full args do not warn");
        ok(defined $text && length $text, "$code: formats to a non-empty string");
        unlike($text, qr/%[sd]\b/, "$code: no placeholder left after substitution");
    }

    # Empty argument lists: still no warnings (sprintf gets exactly the right
    # count), and no placeholder survives.
    for my $code (sort keys %mapper) {
        my @warns;
        my $text;
        {
            local $SIG{__WARN__} = sub { push @warns, $_[0] };
            $text = PACFileTransferUI::event_text($code, []);
        }
        is_deeply(\@warns, [], "$code: empty args do not warn");
        unlike($text // '', qr/%[sd]\b/, "$code: empty args leave no placeholder");
    }

    # Surplus arguments are dropped without a warning.
    {
        my @warns;
        my $text;
        {
            local $SIG{__WARN__} = sub { push @warns, $_[0] };
            $text = PACFileTransferUI::event_text('bad_host', ['x', 'y', 'z']);
        }
        is_deeply(\@warns, [], 'extra args do not warn');
        is($text, 'The connection has no valid host name', 'extra args are ignored');
    }

    # undef element -> empty string; ref element -> '[...]'; no args at all.
    is(PACFileTransferUI::event_text('path_not_found', [undef]),
       'Path not found: ', 'undef argument becomes an empty string');
    is(PACFileTransferUI::event_text('path_not_found', [{ a => 1 }]),
       'Path not found: [...]', 'reference argument becomes [...]');
    is(PACFileTransferUI::event_text('transfer_failed'),
       'Transfer failed: ', 'missing argument list is treated as empty');

    # Unknown codes fall back to a message that still names the code.
    is(PACFileTransferUI::event_text('zzz_unknown', []),
       'Unrecognized transfer message: zzz_unknown', 'unknown code names itself');
    is(PACFileTransferUI::event_text('zzz_unknown', ['ignored']),
       'Unrecognized transfer message: zzz_unknown', 'unknown code ignores args');

    # Pinned texts (plan 1.1.10 / 2 p.3).
    is(PACFileTransferUI::event_text('depth_cap', ['deep', '5']),
       'Too deeply nested, skipped: deep (limit 5)', 'two-placeholder substitution');
    is(PACFileTransferUI::event_text('hostkey_changed', ['ED25519']),
       'The host key has changed (ED25519) - connection refused. '
       . 'known_hosts was not modified.',
       'hostkey_changed pins the known_hosts refusal');
    like(PACFileTransferUI::event_text('hostkey_changed', ['x']),
         qr/known_hosts was not modified/, 'hostkey_changed mentions known_hosts');
    is(PACFileTransferUI::event_text('not_found'), 'Directory not found',
       'ls_failed not_found is the panel label');
    is(PACFileTransferUI::event_text('cancelled'), 'Listing cancelled',
       'ls_failed cancelled is the panel label');
    is(PACFileTransferUI::event_text('error', ['boom']),
       'Could not read the directory: boom', 'ls_failed error carries the reason');
};

subtest 'path helpers' => sub {
    is(PACFileTransferUI::remote_norm('/'), '/', 'root stays root');
    is(PACFileTransferUI::remote_norm('/a/'), '/a', 'one trailing slash stripped');
    is(PACFileTransferUI::remote_norm('/a/b//'), '/a/b', 'all trailing slashes stripped');
    is(PACFileTransferUI::remote_norm(undef), undef, 'undef stays undef');

    is(PACFileTransferUI::remote_child('/', 'a'), '/a', 'child of root');
    is(PACFileTransferUI::remote_child('/a', 'b'), '/a/b', 'child of a directory');
    is(PACFileTransferUI::remote_child('/a/', 'b'), '/a/b', 'trailing slash is normalised');

    is(PACFileTransferUI::remote_parent('/'), '/', 'parent of root is root');
    is(PACFileTransferUI::remote_parent('/a'), '/', 'parent of a top dir is root');
    is(PACFileTransferUI::remote_parent('/a/b'), '/a', 'parent one level up');
    is(PACFileTransferUI::remote_parent('/a/b/'), '/a', 'parent normalises first');
};

subtest 'format_size' => sub {
    is(PACFileTransferUI::format_size(0), '0 B', 'zero bytes');
    is(PACFileTransferUI::format_size(1023), '1023 B', 'below 1 KiB stays bytes');
    is(PACFileTransferUI::format_size(1024), '1.0 KB', '1 KiB is 1.0 KB');
    is(PACFileTransferUI::format_size(1536), '1.5 KB', '1.5 KiB is 1.5 KB (off-by-one fixed)');
    is(PACFileTransferUI::format_size(1048576), '1.0 MB', '1 MiB is 1.0 MB');
    is(PACFileTransferUI::format_size(1024 ** 3), '1.0 GB', 'GiB is reachable');
    is(PACFileTransferUI::format_size(1024 ** 4), '1.0 TB', 'TiB is reachable');
    is(PACFileTransferUI::format_size(undef), '', 'undef formats as empty');
    is(PACFileTransferUI::format_size(''), '', 'empty string formats as empty');
};

subtest 'sort_entries' => sub {
    my $in = [
        { name => 'beta',  type => 'file' },
        { name => 'Alpha', type => 'dir' },
        { name => 'alpha', type => 'file' },
        { name => 'gamma', type => 'dir' },
        { name => 'Beta',  type => 'symlink' },
    ];
    my $snapshot = dclone($in);
    my $sorted = PACFileTransferUI::sort_entries($in);
    is_deeply([ map { $_->{name} } @$sorted ],
              ['Alpha', 'gamma', 'alpha', 'Beta', 'beta'],
              'directories first, case-insensitive, byte-wise tie-break');
    is_deeply($in, $snapshot, 'the input array is not modified');
    is_deeply(PACFileTransferUI::sort_entries([]), [], 'empty input');
    is_deeply(PACFileTransferUI::sort_entries(undef), [], 'non-array input');
};

subtest 'local_list' => sub {
    my $tmp = tempdir('asbrux-f4ui-list-XXXX', TMPDIR => 1, CLEANUP => 1);

    my $f1 = File::Spec->catfile($tmp, 'f1.txt');
    open my $fh, '>', $f1 or die "cannot create $f1: $!";
    print $fh 'hello';    # 5 bytes
    close $fh;
    my $sub = File::Spec->catdir($tmp, 'sub');
    make_path($sub);

    my $have_symlinks = eval {
        symlink($f1, File::Spec->catfile($tmp, 'link_f1'))
            or die "symlink to file: $!";
        symlink($sub, File::Spec->catdir($tmp, 'link_sub'))
            or die "symlink to dir: $!";
        symlink('/definitely/not/here', File::Spec->catfile($tmp, 'broken'))
            or die "broken symlink: $!";
        1;
    };
    my $sym_note = $have_symlinks ? '' : " ($@)";

    my $r = PACFileTransferUI::local_list($tmp);
    ok($r->{ok}, 'the directory lists');
    my %by = map { $_->{name} => $_ } @{ $r->{entries} };

    is($by{'f1.txt'}{type}, 'file', 'regular file type');
    is($by{'f1.txt'}{size}, 5, 'file size is the lstat size');
    is($by{'f1.txt'}{is_dir}, 0, 'file is not a directory');
    is($by{'sub'}{type}, 'dir', 'directory type');
    is($by{'sub'}{is_dir}, 1, 'directory is_dir');
    is($r->{entries}[0]{name}, 'sub', 'directories sort first');

    SKIP: {
        skip "symlinks not supported here$sym_note", 6 unless $have_symlinks;
        is($by{'link_f1'}{type}, 'symlink', 'symlink to a file stays type symlink');
        is($by{'link_f1'}{is_dir}, 0, 'symlink to a file is not a directory');
        is($by{'link_sub'}{type}, 'symlink', 'symlink to a directory stays type symlink');
        is($by{'link_sub'}{is_dir}, 1, 'is_dir resolves the symlink target (stat)');
        is($by{'broken'}{type}, 'symlink', 'broken symlink is listed');
        is($by{'broken'}{is_dir}, 0, 'broken symlink is not a directory');
    }

    # Empty directory.
    my $empty = File::Spec->catdir($tmp, 'empty');
    make_path($empty);
    my $re = PACFileTransferUI::local_list($empty);
    ok($re->{ok}, 'an empty directory lists');
    is_deeply($re->{entries}, [], 'an empty directory has no entries');

    # Error paths.
    my $rn = PACFileTransferUI::local_list(File::Spec->catdir($tmp, 'no_such_dir'));
    is($rn->{ok}, 0, 'a missing path fails');
    is($rn->{error}, 'not_found', 'missing path -> not_found');

    my $rf = PACFileTransferUI::local_list($f1);
    is($rf->{ok}, 0, 'a file as the listed path fails');
    is($rf->{error}, 'not_dir', 'file path -> not_dir');

    is(PACFileTransferUI::local_list('relative/path')->{error}, 'bad_path',
       'relative path -> bad_path');
    is(PACFileTransferUI::local_list(undef)->{error}, 'bad_path',
       'undef path -> bad_path');
    is(PACFileTransferUI::local_list('')->{error}, 'bad_path',
       'empty path -> bad_path');
    is(PACFileTransferUI::local_list("/tmp/x\x00y")->{error}, 'bad_path',
       'control characters -> bad_path');
};

subtest 'plan_requests' => sub {
    # Upload: one job per selected item (file OR folder OR symlink root),
    # rooted at remote_child(local_cwd, name) with the remote dir as base.
    my $up = [
        { name => 'alpha', type => 'file' },
        { name => 'beta',  type => 'dir' },
        { name => 'gamma', type => 'symlink' },
    ];
    my ($jobs, $rejected) =
        PACFileTransferUI::plan_requests('upload', 1, '/remote/dir', '/local/cwd', $up);
    is(scalar(@$jobs), 3, 'upload: one job per selected item');
    is_deeply($rejected, [], 'upload: nothing is rejected');
    is_deeply([ map { $_->{local_root} } @$jobs ],
              [ '/local/cwd/alpha', '/local/cwd/beta', '/local/cwd/gamma' ],
              'upload: local_root = remote_child(local_cwd, name)');
    is_deeply([ map { $_->{remote_base} } @$jobs ],
              [ '/remote/dir', '/remote/dir', '/remote/dir' ],
              'upload: remote_base is the current remote directory');
    is_deeply([ map { $_->{overwrite} } @$jobs ], [ 1, 1, 1 ],
              'upload: the overwrite flag is snapshotted per job');
    ok(!(grep { $_->{direction} ne 'upload' } @$jobs), 'upload: direction stamped');

    # Download (TODO MAJOR-1/C11): per row - folders become one job each;
    # files and symlinks are grouped into ONE explicit-file job rooted at the
    # current remote directory (the core plans it with directory semantics).
    my $dl = [
        { name => 'one',   type => 'dir' },
        { name => 'two',   type => 'file' },
        { name => 'three', type => 'symlink' },
        { name => 'four',  type => 'dir' },
    ];
    ($jobs, $rejected) =
        PACFileTransferUI::plan_requests('download', 0, '/remote', '/local', $dl);
    is(scalar(@$jobs), 3, 'download: two folder jobs + one grouped file job');
    is_deeply([ map { $_->{remote_base} } @$jobs ],
              [ '/remote/one', '/remote/four', '/remote' ],
              'download: folder jobs per selection, file job at the current dir');
    is_deeply([ map { $_->{local_target} } @$jobs ], [ '/local', '/local', '/local' ],
              'download: local_target is the local cwd');
    is_deeply($rejected, [], 'download: nothing is rejected any more');
    is_deeply($jobs->[2]{files}, [ 'two', 'three' ],
              'download: the file job carries the non-dir names in selection order');
    ok(!(grep { exists $_->{files} } @$jobs[ 0, 1 ] ),
       'download: folder jobs carry no files field');

    # Files-only selection: exactly one grouped job.
    ($jobs, $rejected) =
        PACFileTransferUI::plan_requests('download', 1, '/remote', '/local',
            [ { name => 'a', type => 'file' }, { name => 'b', type => 'symlink' } ]);
    is(scalar(@$jobs), 1, 'download files-only: one job');
    is_deeply($jobs->[0]{files}, [ 'a', 'b' ], 'download files-only: names grouped');
    is($jobs->[0]{overwrite}, 1, 'download files-only: overwrite snapshotted');

    # A missing base or target rejects the whole selection instead of guessing.
    ($jobs, $rejected) =
        PACFileTransferUI::plan_requests('download', 0, undef, '/local', $dl);
    is(scalar(@$jobs), 0, 'download without remote_path: no jobs');
    is(scalar(@$rejected), 4, 'download without remote_path: everything rejected');

    ($jobs, $rejected) =
        PACFileTransferUI::plan_requests('download', 0, '/remote', undef, $dl);
    is(scalar(@$jobs), 0, 'download without local_cwd: no jobs');
    is(scalar(@$rejected), 4, 'download without local_cwd: everything rejected');
};

# Synthetic connection config for the prepare_auth tests: everything the
# chain touches, nothing else.  $over overrides fields of the live env.
sub f4_cfg {
    my (%over) = @_;
    return {
        defaults => {
            keepass           => { use_keepass => 0 },
            'timeout connect' => 10,
            'auto accept key' => 1,
        },
        environments => {
            u1 => {
                method      => 'SSH',
                'auth type' => 'userpass',
                ip          => '10.0.0.5',
                user        => 'tester',
                port        => '22',
                pass        => 's3cret',
                variables   => [],
                expect      => [],
                %over,
            },
        },
    };
}

subtest 'prepare_auth: happy path' => sub {
    $ENV{TEST_F4_PORT} = '2222';

    my $cfg = {
        defaults => {
            keepass           => { use_keepass => 0 },
            'timeout connect' => 10,
            'auto accept key' => 1,
            'global variables' => { gv1 => { value => 'tester' } },
        },
        environments => {
            u1 => {
                method      => 'SSH',
                'auth type' => 'userpass',
                ip          => '<V:1>',            # variables[1]{txt}
                user        => '<GV:gv1>',         # global variable
                port        => '<ENV:TEST_F4_PORT>',
                pass        => 's3cret',
                variables   => [ { txt => 'ignored' }, { txt => '10.0.0.5' } ],
                expect      => [],
            },
        },
    };
    my $snapshot = dclone($cfg);

    my ($auth, $errors) = PACFileTransferUI::prepare_auth($cfg, 'u1', undef, undef);
    ok($auth, 'auth returned') or diag(Dumper($errors));
    is($auth->{host}, '10.0.0.5', '<V:1> resolved from the connection variables');
    is($auth->{user}, 'tester', '<GV:gv1> resolved from the global variables');
    is($auth->{port}, 2222, '<ENV:TEST_F4_PORT> resolved');
    is($auth->{password}, 's3cret', 'password passed through');
    is($auth->{dest}, 'tester@10.0.0.5', 'destination built');
    is($auth->{auth_type}, 'userpass', 'auth type kept');
    is($auth->{accept_new}, 1, "defaults' auto-accept-key honoured");
    is($auth->{connect_timeout}, 10, "defaults' connect timeout honoured");
    is_deeply($errors, [], 'no errors');

    # The live cfg is never mutated: the tokens are still there, no markers.
    is_deeply($cfg, $snapshot, 'the live config is unchanged');
    is($cfg->{environments}{u1}{ip}, '<V:1>', 'the live ip still carries the token');
    ok(!PACCryptStore::has_markers($cfg), 'no _crypt markers added to the live cfg');
};

subtest 'prepare_auth: error codes' => sub {
    my ($auth, $errors);

    # resolve_auth itself rejects the runtime-ask sentinel (pinned directly).
    my ($a0, $e0) = resolve_auth(
        { ip => 'h.example', user => 'u', port => 22,
          'auth type' => 'userpass', pass => '<<ASK_PASS>>' }, {});
    ok(!$a0, 'resolve_auth rejects <<ASK_PASS>>');
    is($e0->[0]{code}, 'no_password', 'sentinel -> no_password');

    ($auth, $errors) =
        PACFileTransferUI::prepare_auth(f4_cfg(pass => '<<ASK_PASS>>'), 'u1', undef, undef);
    ok(!$auth, 'the ask sentinel never becomes a credential');
    is($errors->[0]{code}, 'no_password', 'no_password via prepare_auth');

    ($auth, $errors) = PACFileTransferUI::prepare_auth(f4_cfg(ip => ''), 'u1', undef, undef);
    ok(!$auth);
    is($errors->[0]{code}, 'bad_host', 'empty host -> bad_host');

    ($auth, $errors) = PACFileTransferUI::prepare_auth(f4_cfg(port => 'x'), 'u1', undef, undef);
    ok(!$auth);
    is($errors->[0]{code}, 'bad_port', 'non-numeric port -> bad_port');
    is($errors->[0]{args}[0], 'x', 'bad_port names the bad value');

    ($auth, $errors) =
        PACFileTransferUI::prepare_auth(f4_cfg('auth type' => 'foo'), 'u1', undef, undef);
    ok(!$auth);
    is($errors->[0]{code}, 'bad_auth_type', 'unknown auth type -> bad_auth_type');
    is($errors->[0]{args}[0], 'foo', 'bad_auth_type names the type');

    ($auth, $errors) = PACFileTransferUI::prepare_auth(f4_cfg(), 'no_such_uuid', undef, undef);
    ok(!$auth);
    is($errors->[0]{code}, 'no_connection', 'missing connection -> no_connection');

    # decrypt_failed: a surviving _crypt marker fails closed; the failed
    # decryption is logged to STDERR (captured, not prove output).
    my $cfg_d = f4_cfg(pass => 'zz_not_a_cipher', _crypt => { pass => 1 });
    my $err = '';
    {
        local *STDERR;
        open(STDERR, '>', \$err) or die "cannot capture STDERR: $!";
        ($auth, $errors) = PACFileTransferUI::prepare_auth($cfg_d, 'u1', undef, undef);
    }
    ok(!$auth, 'undecryptable credentials fail closed');
    is($errors->[0]{code}, 'decrypt_failed', 'decrypt_failed code');
    like($err, qr/could not decrypt/, 'the decrypt failure is logged to STDERR');
    ok(PACCryptStore::has_markers($cfg_d->{environments}{u1}),
       'the live marker survives the failed attempt');

    # keepass_failed: applyMask() returns '' for the mask, and the emptied
    # secret must never reach resolve_auth.
    my $kpxc = FakeKpxc->new();
    my $cfg_k = {
        defaults => {
            keepass           => { use_keepass => 1, password => 'mp' },
            'timeout connect' => 10,
            'auto accept key' => 1,
        },
        environments => {
            u1 => {
                method      => 'SSH',
                'auth type' => 'userpass',
                ip          => '10.0.0.5',
                user        => 'tester',
                port        => '22',
                pass        => '<Pass|Entry>',
                variables   => [],
                expect      => [],
            },
        },
    };
    ($auth, $errors) = PACFileTransferUI::prepare_auth($cfg_k, 'u1', $kpxc, undef);
    ok(!$auth, 'an unresolved KeePass mask fails closed');
    is($errors->[0]{code}, 'keepass_failed', 'keepass_failed code');
};

subtest 'prepare_auth: KeePass branch' => sub {
    # Case A: the master password is saved in the defaults -> applied via
    # setMasterPassword(), no modal prompt, everything else works.
    my $kpxc = FakeKpxc->new();
    my $cfg = {
        defaults => {
            keepass           => { use_keepass => 1, password => 'mp' },
            'timeout connect' => 10,
            'auto accept key' => 1,
        },
        environments => {
            u1 => {
                method      => 'SSH',
                'auth type' => 'userpass',
                ip          => '10.0.0.5',
                user        => 'tester',
                port        => '22',
                pass        => 's3cret',
                variables   => [],
                expect      => [],
            },
        },
    };
    my $snapshot = dclone($cfg);

    my ($auth, $errors) = PACFileTransferUI::prepare_auth($cfg, 'u1', $kpxc, undef);
    ok($auth, 'auth resolved with KeePass enabled') or diag(Dumper($errors));
    is($auth->{password}, 's3cret', 'the password survives the identity applyMask');
    ok((grep { $_ eq 'setMasterPassword' } @{ $kpxc->{calls} }),
       'setMasterPassword called for the saved password');
    is($kpxc->{mp}, 'mp', 'the defaults password was applied verbatim');
    ok(!(grep { $_ eq 'getMasterPassword' } @{ $kpxc->{calls} }),
       'no modal prompt when a password is saved');
    is_deeply($cfg, $snapshot,
       'the live cfg is unchanged (decrypt_defaults is a no-op without markers)');

    # Case B: no saved password and no parent window -> keepass_failed; the
    # modal prompt must NOT be attempted (tests pass undef and must not block).
    my $kpxc2 = FakeKpxc->new();
    my $cfg2 = {
        defaults => {
            keepass           => { use_keepass => 1, password => '' },
            'timeout connect' => 10,
            'auto accept key' => 1,
        },
        environments => {
            u1 => {
                method      => 'SSH',
                'auth type' => 'userpass',
                ip          => '10.0.0.5',
                user        => 'tester',
                port        => '22',
                pass        => 's3cret',
                variables   => [],
                expect      => [],
            },
        },
    };
    my ($auth2, $errors2) = PACFileTransferUI::prepare_auth($cfg2, 'u1', $kpxc2, undef);
    ok(!$auth2, 'no master password available -> failure');
    is($errors2->[0]{code}, 'keepass_failed', 'keepass_failed code');
    ok(!(grep { $_ eq 'getMasterPassword' } @{ $kpxc2->{calls} }),
       'getMasterPassword is not called without a parent window');
};

subtest 'prepare_auth: the live cfg stays lazy' => sub {
    # A live env WITH a _crypt marker: prepare_auth must fail closed on the
    # private copy and leave the live config (markers included) untouched.
    my $cfg = f4_cfg(pass => 'zz_not_a_cipher', _crypt => { pass => 1 });
    my $snapshot = dclone($cfg);
    my $before = PACCryptStore::has_markers($cfg);

    my $err = '';
    my ($auth, $errors);
    {
        local *STDERR;
        open(STDERR, '>', \$err) or die "cannot capture STDERR: $!";
        ($auth, $errors) = PACFileTransferUI::prepare_auth($cfg, 'u1', undef, undef);
    }
    ok(!$auth, 'marked-and-undecryptable credentials fail closed');
    is($errors->[0]{code}, 'decrypt_failed', 'decrypt_failed code');
    is(PACCryptStore::has_markers($cfg), $before,
       'the live marker snapshot is unchanged (nothing added, nothing removed)');
    is_deeply($cfg, $snapshot, 'the live cfg was not decrypted in place');
    is($cfg->{environments}{u1}{pass}, 'zz_not_a_cipher',
       'the ciphertext is still in the live cfg');
};

subtest '_maybe_browse: dedup, forced re-list and deferral' => sub {
    # A stub window: _maybe_browse touches nothing but the manager and the
    # (destroyed-guarded) log, so no widget and no session is needed.
    # (The default manager is built outside the hash literal: a nested
    # 'bless {...}' next to a %over expansion trips the Perl 5.40 parser.)
    my $mk_obj = sub {
        my (%over) = @_;
        my $mgr = delete $over{manager};
        # 'defined', not ref(): an override is a BLESSED FakeMgr, and ref()
        # gives the class name, not 'HASH'.
        $mgr = bless { calls => [], rc => 1 }, 'FakeMgr' unless defined $mgr;
        my %obj = (
            gui             => {},
            log             => [],
            destroyed       => 0,
            closing         => 0,
            manager         => $mgr,
            remote_desired  => undef,
            remote_path     => undef,
            remote_inflight => 0,
            remote_blocked  => 0,
            active          => 0,
            queued          => 0,
            %over,
        );
        return bless \%obj, 'PACFileTransferUI';
    };

    # First listing: no remote_path yet -> browse_ls('/') goes out.
    my $o = $mk_obj->(remote_desired => '/');
    PACFileTransferUI::_maybe_browse($o);
    is_deeply($o->{manager}{calls}, ['/'], 'the first listing is issued');
    is($o->{remote_inflight}, 1, 'the in-flight flag is raised');

    # Automatic dedup against the last successful listing.
    $o = $mk_obj->(remote_desired => '/a', remote_path => '/a');
    PACFileTransferUI::_maybe_browse($o);
    is_deeply($o->{manager}{calls}, [], 'an automatic call dedups against remote_path');
    is($o->{remote_inflight}, 0, 'the dedup leaves nothing in flight');

    # The dedup comparison normalises: a trailing slash must not slip through.
    $o = $mk_obj->(remote_desired => '/a/', remote_path => '/a');
    PACFileTransferUI::_maybe_browse($o);
    is_deeply($o->{manager}{calls}, [], 'a trailing slash does not defeat the dedup');

    # Forced (the Refresh button): re-lists even though desired == remote_path.
    $o = $mk_obj->(remote_desired => '/a', remote_path => '/a');
    PACFileTransferUI::_maybe_browse($o, 1);
    is_deeply($o->{manager}{calls}, ['/a'], 'a forced call re-lists the current directory');
    is($o->{remote_inflight}, 1, 'the forced call goes in flight');

    # A changed target is never deduped.
    $o = $mk_obj->(remote_desired => '/b', remote_path => '/a');
    PACFileTransferUI::_maybe_browse($o);
    is_deeply($o->{manager}{calls}, ['/b'], 'a changed target is listed');

    # ui_busy defers even a forced call (the target stays remembered).
    $o = $mk_obj->(remote_desired => '/b', remote_path => '/a', active => 1);
    PACFileTransferUI::_maybe_browse($o, 1);
    is_deeply($o->{manager}{calls}, [], 'a forced call defers while a transfer runs');
    $o = $mk_obj->(remote_desired => '/b', remote_path => '/a', queued => 1);
    PACFileTransferUI::_maybe_browse($o, 1);
    is_deeply($o->{manager}{calls}, [], 'a forced call defers while the queue is busy');

    # remote_blocked stops the call too (the Refresh handler clears the flag
    # itself before calling, so this combination never arises in production).
    $o = $mk_obj->(remote_desired => '/b', remote_path => '/a', remote_blocked => 1);
    PACFileTransferUI::_maybe_browse($o, 1);
    is_deeply($o->{manager}{calls}, [], 'remote_blocked stops the call');

    # An in-flight listing is not duplicated.
    $o = $mk_obj->(remote_desired => '/b', remote_path => '/a', remote_inflight => 1);
    PACFileTransferUI::_maybe_browse($o, 1);
    is_deeply($o->{manager}{calls}, [], 'an in-flight listing is not duplicated');

    # A rejection (rc = 0) leaves nothing in flight; a thrown error is logged.
    $o = $mk_obj->(remote_desired => '/b',
                   manager => bless { calls => [], rc => 0 }, 'FakeMgr');
    PACFileTransferUI::_maybe_browse($o);
    is($o->{remote_inflight}, 0, 'a rejected browse_ls leaves nothing in flight');
    $o = $mk_obj->(remote_desired => '/b',
                   manager => bless { calls => [], die => 1 }, 'FakeMgr');
    PACFileTransferUI::_maybe_browse($o);
    is($o->{remote_inflight}, 0, 'a thrown browse_ls error is contained');
    ok((grep { /^ERROR:/ } @{ $o->{log} }), 'the thrown error is logged');
    # MINOR-9: the throw drops the pending target and blocks AUTO retries,
    # so the next tick neither re-issues the call nor re-logs the error.
    ok(!defined $o->{remote_desired}, 'a thrown browse_ls drops the pending target');
    is($o->{remote_blocked}, 1, 'a thrown browse_ls blocks AUTO retries');
    my ($calls_before, $log_before) =
        (scalar @{ $o->{manager}{calls} }, scalar @{ $o->{log} });
    PACFileTransferUI::_maybe_browse($o);
    is(scalar @{ $o->{manager}{calls} }, $calls_before,
        'the next tick does not re-issue the thrown call');
    is(scalar @{ $o->{log} }, $log_before, 'the next tick does not re-log the throw');
};

subtest 'open_for: the blessed PACMain reaches the gate with the live cfg' => sub {
    # PACMain is a blessed object (ref() gives the class name): open_for must
    # read _CFG through reftype.  The stubbed gate records its arguments and
    # rejects, so open_for returns before any widget is built.
    my $cfg = f4_cfg();
    my ($seen_cfg, $seen_uuid);
    {
        local *PACFileTransfer::evaluate_gate = sub {
            ($seen_cfg, $seen_uuid) = ($_[0], $_[1]);
            return { applicable => 0, ok => 0, reason => 'stub' };
        };
        my $main = bless { _CFG => $cfg }, 'FakeMain';
        my $win = PACFileTransferUI->open_for($main, 'u1');
        ok(!defined $win, 'open_for returns undef when the gate rejects');
    }
    ok(defined $seen_cfg, 'the gate was reached (the blessed main was accepted)');
    is($seen_cfg, $cfg, 'the LIVE cfg object reached the gate (not a copy)');
    is($seen_uuid, 'u1', 'the uuid is forwarded to the gate');
};

subtest 'prepare_auth: a KeePass mask without a KeePass object fails closed' => sub {
    # use_keepass is off and no kpxc object exists: the raw <Type|Entry> mask
    # is recognised by the fallback pattern and refused - it is never handed
    # to resolve_auth as a password (the production case where the KeePass
    # integration is absent but a saved mask lingers in the connection).
    my ($auth, $errors) =
        PACFileTransferUI::prepare_auth(f4_cfg(pass => '<Pass|Entry>'), 'u1', undef, undef);
    ok(!$auth, 'a mask without a KeePass object fails closed');
    is($errors->[0]{code}, 'keepass_failed', 'keepass_failed via the no-kpxc branch');
};

subtest 'fatal: the concrete reason stays on the status bar (MINOR-7)' => sub {
    # Stub window: the fatal branch and the phase branches touch only the
    # recorded state, the log and lbl_status - no widget tree, no session.
    # _fatal emits the 'failed' phase event right after the fatal one, so
    # both are fed here in the production order.
    my $status = FakeLabel->new();
    my $o = bless {
        gui             => { lbl_status => $status },
        log             => [],
        destroyed       => 0,
        manager         => bless({ calls => [] }, 'FakeMgr'),
        active          => 1,
        queued          => 1,
        job_mirror      => [ { local_root => '/l' } ],
        remote_blocked  => 0,
        remote_inflight => 1,
    }, 'PACFileTransferUI';
    my @dialogs;
    PACFileTransferUI::_apply_event($o,
        { type => 'fatal', code => 'conn_lost', args => ['the pipe broke'] }, \@dialogs);
    is($o->{remote_blocked}, 1, 'the fatal blocks AUTO retries');
    is($o->{remote_inflight}, 0, 'the fatal clears the in-flight browse');
    is($o->{fatal_reason}, 'Connection lost: the pipe broke',
        'the concrete reason is remembered for the status bar');
    is($status->{text}, 'Connection lost: the pipe broke',
        'the status bar shows the concrete reason, not a stub');
    is($status->{tooltip}, 'Connection lost: the pipe broke',
        'the same text rides the status tooltip (ellipsized label, ui C19)');
    is(scalar @dialogs, 1, 'the fatal collects one error dialog');
    is($dialogs[0]{class}, 'w-error', 'the dialog is an error window');

    # The trailing 'failed' phase must NOT overwrite the reason with 'Failed'.
    PACFileTransferUI::_apply_event($o,
        { type => 'phase', phase => 'failed' }, \@dialogs);
    is($status->{text}, 'Connection lost: the pipe broke',
        'the generic Failed does not overwrite the concrete reason');

    # A new session (connecting) clears the guard: a later plain failure
    # shows the generic word again.
    PACFileTransferUI::_apply_event($o,
        { type => 'phase', phase => 'connecting' }, \@dialogs);
    PACFileTransferUI::_apply_event($o,
        { type => 'phase', phase => 'failed' }, \@dialogs);
    is($status->{text}, 'Failed', 'after a reconnect the generic Failed returns');
};

subtest 'local listing errors ride the log (MINOR-2)' => sub {
    # The ellipsized error label alone would lose the reason (no tooltip,
    # truncated tail): the full text must also reach the log - parity with
    # the remote ls_failed path.  _update_controls needs the full panel, so
    # it is stubbed for the duration of the block (local glob, same pattern
    # as the open_for subtest above).
    my $dir     = tempdir(CLEANUP => 1);
    my $missing = File::Spec->catdir($dir, 'no_such_dir');
    my $mk = sub {
        my (%over) = @_;
        return bless {
            gui => {
                lbl_local_path  => FakeLabel->new(),
                lbl_local_error => FakeLabel->new(),
            },
            log       => [],
            destroyed => 0,
            local_cwd => $dir,
            %over,
        }, 'PACFileTransferUI';
    };
    {
        local *PACFileTransferUI::_update_controls = sub { };
        # _local_goto: a failed navigation keeps cwd and logs the full reason.
        my $o = $mk->();
        PACFileTransferUI::_local_goto($o, $missing);
        is($o->{local_cwd}, $dir, 'a failed navigation keeps the current directory');
        is(scalar @{ $o->{log} }, 1, 'the failed navigation logs exactly one line');
        like($o->{log}[0],
             qr/^Could not read the local directory \Q$missing\E: not found$/,
             'the log line carries the full reason');
        is($o->{gui}{lbl_local_error}{text}, $o->{log}[0],
            'the label shows the same text the log keeps');
        is($o->{gui}{lbl_local_error}{shown}, 1, 'the error label is shown');
        # _local_refresh: same contract for the Refresh button path.
        my $o2 = $mk->(local_cwd => $missing);
        PACFileTransferUI::_local_refresh($o2);
        is(scalar @{ $o2->{log} }, 1, 'a failed refresh logs exactly one line');
        like($o2->{log}[0], qr/\Q$missing\E: not found$/,
            'the refresh failure logs the full reason too');
    }
};

subtest '_log: the TextView buffer is capped with the journal' => sub {
    # FakeBuf records inserts and set_text rebuilds; the code only ever
    # inserts at get_end_iter and rebuilds via set_text (get_iter_at_line is
    # deliberately not used - the Gtk3 binding takes different arguments).
    my $buf = FakeBuf->new();
    my $o = bless {
        gui            => { log_buffer => $buf },
        log            => [],
        destroyed      => 0,
        log_since_sync => 0,
    }, 'PACFileTransferUI';
    # Re-syncs fire every 200th logged line once trimming starts, so the
    # first one lands exactly on line 2001 (journal trimmed + sync >= 200).
    PACFileTransferUI::_log($o, "a$_") for 1 .. 2001;
    is(scalar @{ $o->{log} }, 2000, 'the journal is trimmed to 2000 entries');
    is($buf->{syncs}, 1, 'the buffer was re-synced once (line 2001)');
    is($buf->{lines}, 2000, 'the re-synced buffer matches the journal exactly');
    like($buf->{text}, qr/\Aa2\n/,
        'the re-sync starts at the second journal line (line 1 was trimmed)');
    like($buf->{text}, qr/a2001\n\z/, 'the buffer ends with the newest line');
    unlike($buf->{text}, qr/\Aa1\n/, 'the trimmed line 1 is gone');
    # 199 further lines stay below the threshold.
    PACFileTransferUI::_log($o, "b$_") for 1 .. 199;
    is($buf->{syncs}, 1, '199 further lines do not trigger a re-sync');
    is($buf->{lines}, 2199, 'the buffer grew by the 199 inserted lines');
    # The 200th one re-syncs to exactly the trimmed journal.
    PACFileTransferUI::_log($o, 'b200');
    is($buf->{syncs}, 2, 'the 200th further line triggers the re-sync');
    is($buf->{lines}, 2000, 'the re-synced buffer matches the journal exactly');
    like($buf->{text}, qr/\Aa202\n/, 'the second window starts at journal line 202');
    like($buf->{text}, qr/b200\n\z/, 'and ends with the newest line');
};

done_testing();

# ---------------------------------------------------------------------------
# Minimal KeePassXC stand-in: records calls, never touches a real database,
# never prompts.  isKeePassMask() mirrors PACKeePass's <Type|Entry> pattern;
# applyMask() "resolves" nothing (returns '' for masks), which is exactly the
# failure mode prepare_auth must fail closed on.
# ---------------------------------------------------------------------------
package FakeKpxc;

sub new {
    my ($class) = @_;
    return bless { calls => [], mp => undef }, $class;
}

sub hasKeePassField   { return 1; }
sub hasMasterPassword { return defined $_[0]->{mp} ? 1 : 0; }
sub setMasterPassword {
    my ($self, $mp) = @_;
    push @{ $self->{calls} }, 'setMasterPassword';
    $self->{mp} = $mp;
}
sub getMasterPassword {
    my ($self, $win) = @_;
    push @{ $self->{calls} }, 'getMasterPassword';
    $self->{mp} = 'prompted';
}
sub isKeePassMask { return $_[1] =~ /<.\w+\|.+?>/ ? 1 : 0; }
sub applyMask {
    my ($self, $s) = @_;
    push @{ $self->{calls} }, 'applyMask';
    return $s =~ /<.\w+\|.+?>/ ? '' : $s;
}

# ---------------------------------------------------------------------------
# Minimal transfer-manager stand-in for the _maybe_browse tests: records the
# browse_ls calls, never touches a session.  rc => 0 simulates a rejection,
# die => 1 a thrown exception.
# ---------------------------------------------------------------------------
package FakeMgr;

sub browse_ls {
    my ($self, $path) = @_;
    push @{ $self->{calls} }, $path;
    die "stub browse_ls failure\n" if $self->{die};
    return $self->{rc} // 1;
}

# ---------------------------------------------------------------------------
# Minimal label stand-in for the _apply_event/_local_goto stub windows:
# records the last set_text and the shown/hidden state.
# ---------------------------------------------------------------------------
package FakeLabel;

sub new { my ($class) = @_; return bless { text => '', shown => 0 }, $class; }
sub set_text         { $_[0]{text}  = $_[1]; }
sub set_tooltip_text { $_[0]{tooltip} = $_[1]; }
sub show             { $_[0]{shown} = 1; }
sub hide             { $_[0]{shown} = 0; }

# ---------------------------------------------------------------------------
# Minimal GtkTextBuffer stand-in for the _log cap test: records the appended
# text and every set_text rebuild.  insert() only accepts the end iter, the
# way _log uses it.
# ---------------------------------------------------------------------------
package FakeBuf;

sub new { my ($class) = @_; return bless { text => '', lines => 0, syncs => 0 }, $class; }
sub get_end_iter { return 'END'; }
sub insert {
    my ($self, $iter, $text) = @_;
    die "insert away from the end iter\n" unless $iter eq 'END';
    my $n = () = $text =~ /\n/g;
    $self->{lines} += $n;
    $self->{text} .= $text;
}
sub set_text {
    my ($self, $text) = @_;
    $self->{syncs}++;
    $self->{text}  = $text;
    $self->{lines} = () = $text =~ /\n/g;
}
