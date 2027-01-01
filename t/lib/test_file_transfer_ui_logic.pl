#!/usr/bin/perl
#
# Headless behavioural tests for the pure helpers of the F4 file-transfer
# window (lib/PACFileTransferUI.pm): the event_text mapper (msgids, argument
# arity, ref/undef normalisation), the path helpers, format_size,
# sort_entries, local_list, the local FS operation helpers
# (local_mkdir/local_rename/local_delete), the C5 context-menu file
# operations (name validation, D4 menu dispatch, the fs-op queue sequencing,
# the cancel/fatal batch clearing) and the prepare_auth credential chain
# (happy path, every error code, the KeePass branch, live-cfg laziness).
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
    exists             => [0, 0, 'A file or directory with that name already exists.'],
    not_empty          => [0, 0, 'Cannot delete a non-empty directory.'],
    bad_op             => [1, 1, 'Unsupported operation: %s'],
    fsop_busy          => [0, 0, 'The connection is busy, try again later'],
    error              => [0, 1, 'File operation failed: %s'],
    cancelled          => [0, 0, 'Operation cancelled'],
    hostkey_changed    => [1, 1, 'The host key has changed (%s) - connection refused. known_hosts was not modified.'],
    hostkey_refused    => [1, 1, 'The host key was refused: %s'],
    conn_lost          => [1, 1, 'Connection lost: %s'],
    connect_lost       => [1, 1, 'Connection could not be established: %s'],
    dns_error          => [1, 1, 'Could not resolve the host name: %s'],
    auth_denied        => [1, 1, 'Authentication failed: %s'],
    no_passphrase      => [1, 1, 'The private key needs a passphrase: %s'],
    spawn_failed       => [0, 1, 'Could not start sftp: %s'],
    connect_timeout    => [1, 1, 'Connection timed out (the connect limit was exceeded by %s seconds)'],
    connect_failed     => [0, 0, 'Connection failed'],
    session_error      => [0, 0, 'Session error'],
    session_eof        => [0, 0, 'The sftp session ended unexpectedly'],
    session_exit       => [0, 0, 'The sftp client exited unexpectedly'],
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
    # C5: error/cancelled are fsop-only now (the ls_failed texts are inline
    # in _apply_event); the fsop codes carry the file-operation msgids.
    is(PACFileTransferUI::event_text('cancelled'), 'Operation cancelled',
       'fsop cancelled is the batch-level label');
    is(PACFileTransferUI::event_text('error', ['boom']),
       'File operation failed: boom', 'fsop error carries the reason');
    is(PACFileTransferUI::event_text('exists'),
       'A file or directory with that name already exists.',
       'a create/rename collision gets the dedicated msgid');
    is(PACFileTransferUI::event_text('not_empty'),
       'Cannot delete a non-empty directory.',
       'rmdir on a non-empty directory gets the dedicated msgid');
    is(PACFileTransferUI::event_text('bad_op', ['chmod']),
       'Unsupported operation: chmod', 'an unknown fs op names itself');
    is(PACFileTransferUI::event_text('fsop_busy'),
       'The connection is busy, try again later',
       'fsop_busy reuses the busy msgid');
    # BUG-3: connect-phase death and session_exit render friendly - the
    # technical death text (PID/exit status) never reaches the user; the
    # core still carries it in args (pins keep passing) and in the fatal
    # event's log-only detail.
    is(PACFileTransferUI::event_text('connect_failed'),
       'Connection failed', 'connect_failed is the friendly connect death');
    is(PACFileTransferUI::event_text('session_exit',
          ['3:Child PID 4242 exited with status 255']),
       'The sftp client exited unexpectedly',
       'session_exit hides the raw PID/status (surplus args ignored)');
};

subtest 'path helpers' => sub {
    is(PACFileTransferUI::remote_norm('/'), '/', 'root stays root');
    is(PACFileTransferUI::remote_norm('/a/'), '/a', 'one trailing slash stripped');
    is(PACFileTransferUI::remote_norm('/a/b//'), '/a/b', 'all trailing slashes stripped');
    is(PACFileTransferUI::remote_norm(undef), undef, 'undef stays undef');

    is(PACFileTransferUI::remote_child('/', 'a'), '/a', 'child of root');
    is(PACFileTransferUI::remote_child('/a', 'b'), '/a/b', 'child of a directory');
    is(PACFileTransferUI::remote_child('/a/', 'b'), '/a/b', 'trailing slash is normalised');
    # BUG-2: the normalized Windows drive-mount name joins like any other.
    is(PACFileTransferUI::remote_child('/', 'C:'), '/C:', 'a drive-mount name joins cleanly');
    is(PACFileTransferUI::remote_child('/C:', 'Users'), '/C:/Users', 'children of a drive mount');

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

subtest 'local FS operation helpers (mkdir/rename/delete)' => sub {
    my $tmp = tempdir('asbrux-f4ui-fsop-XXXX', TMPDIR => 1, CLEANUP => 1);

    my $f1 = File::Spec->catfile($tmp, 'f1.txt');
    open my $fh, '>', $f1 or die "cannot create $f1: $!";
    print $fh 'hello';
    close $fh;
    my $sub = File::Spec->catdir($tmp, 'sub');
    make_path($sub);
    open my $fh2, '>', File::Spec->catfile($sub, 'b.txt')
        or die "cannot create b.txt: $!";
    print $fh2 'world';
    close $fh2;

    my $have_symlinks = eval {
        symlink($f1, File::Spec->catfile($tmp, 'link_f1'))
            or die "symlink to file: $!";
        symlink($sub, File::Spec->catdir($tmp, 'link_sub'))
            or die "symlink to dir: $!";
        1;
    };
    my $sym_note = $have_symlinks ? '' : " ($@)";

    # ---- local_mkdir -------------------------------------------------------
    my $newdir = File::Spec->catdir($tmp, 'brand_new');
    my $rm = PACFileTransferUI::local_mkdir($newdir);
    ok($rm->{ok}, 'mkdir: a free name creates the directory');
    ok(-d $newdir, 'mkdir: the directory exists');
    is($rm->{error}, undef, 'mkdir: no error on success');

    my $rm2 = PACFileTransferUI::local_mkdir($newdir);
    is($rm2->{ok}, 0, 'mkdir: an existing dir is refused');
    is($rm2->{error}, 'exists', 'mkdir: existing dir -> exists');
    my $rm3 = PACFileTransferUI::local_mkdir($f1);
    is($rm3->{ok}, 0, 'mkdir: a file in the way is refused');
    is($rm3->{error}, 'exists', 'mkdir: file collision -> exists');

    is(PACFileTransferUI::local_mkdir(undef)->{error}, 'bad_path',
       'mkdir: undef -> bad_path');
    is(PACFileTransferUI::local_mkdir('')->{error}, 'bad_path',
       'mkdir: empty -> bad_path');
    is(PACFileTransferUI::local_mkdir('relative/dir')->{error}, 'bad_path',
       'mkdir: relative -> bad_path');
    is(PACFileTransferUI::local_mkdir("/tmp/x\x00y")->{error}, 'bad_path',
       'mkdir: control chars -> bad_path');
    is(PACFileTransferUI::local_mkdir('/no/such/base/x')->{error}, 'error',
       'mkdir: unwritable spot -> generic error');

    SKIP: {
        skip "symlinks not supported here$sym_note", 2 unless $have_symlinks;
        my $broken = File::Spec->catfile($tmp, 'broken_link');
        symlink('/definitely/not/here', $broken) or die "broken symlink: $!";
        my $rmb = PACFileTransferUI::local_mkdir($broken);
        is($rmb->{ok}, 0, 'mkdir: a dangling symlink occupies the name');
        is($rmb->{error}, 'exists', 'mkdir: dangling symlink -> exists');
    }

    # ---- local_rename ------------------------------------------------------
    my $f2 = File::Spec->catfile($tmp, 'f2.txt');
    my $rn = PACFileTransferUI::local_rename($f1, $f2);
    ok($rn->{ok}, 'rename: file -> new name');
    ok(!-e $f1, 'rename: the old name is gone');
    ok(-f $f2, 'rename: the new name exists');
    is(do { open my $g, '<', $f2 or die; local $/; <$g> }, 'hello',
       'rename: the content followed');

    my $sub2 = File::Spec->catdir($tmp, 'sub2');
    ok(PACFileTransferUI::local_rename($sub, $sub2)->{ok},
       'rename: a directory renames');
    ok(-d $sub2 && !-e $sub, 'rename: the dir moved');

    # collision: the target name is taken -> 'exists', nothing moves
    my $f3 = File::Spec->catfile($tmp, 'f3.txt');
    open my $fh3, '>', $f3 or die; print $fh3 'three'; close $fh3;
    my $rnc = PACFileTransferUI::local_rename($f2, $f3);
    is($rnc->{ok}, 0, 'rename: a taken target is refused');
    is($rnc->{error}, 'exists', 'rename: collision -> exists');
    ok(-f $f2 && -f $f3, 'rename: both files intact after the refusal');
    is(do { open my $g, '<', $f3 or die; local $/; <$g> }, 'three',
       'rename: the target content was NOT overwritten');

    # an EMPTY dir target is refused too (POSIX rename would overwrite it)
    my $empty = File::Spec->catdir($tmp, 'empty_target');
    make_path($empty);
    my $rnd = PACFileTransferUI::local_rename($sub2, $empty);
    is($rnd->{ok}, 0, 'rename: an empty dir target is refused (no overwrite)');
    is($rnd->{error}, 'exists', 'rename: empty dir target -> exists');
    ok(-d $sub2, 'rename: the source dir survived');

    # missing source -> generic 'error'
    my $rnmiss = PACFileTransferUI::local_rename(
        File::Spec->catfile($tmp, 'gone.txt'),
        File::Spec->catfile($tmp, 'whatever.txt'));
    is($rnmiss->{ok}, 0, 'rename: a missing source fails');
    is($rnmiss->{error}, 'error', 'rename: missing source -> error');

    # target inside a missing dir -> generic 'error'
    my $rnbad = PACFileTransferUI::local_rename(
        $f3, File::Spec->catfile($tmp, 'no_such_dir', 'x.txt'));
    is($rnbad->{ok}, 0, 'rename: an impossible target fails');
    is($rnbad->{error}, 'error', 'rename: impossible target -> error');

    is(PACFileTransferUI::local_rename(undef, $f2)->{error}, 'bad_path',
       'rename: undef source -> bad_path');
    is(PACFileTransferUI::local_rename($f2, '')->{error}, 'bad_path',
       'rename: empty target -> bad_path');
    is(PACFileTransferUI::local_rename('rel/a', 'rel/b')->{error}, 'bad_path',
       'rename: relative paths -> bad_path');
    is(PACFileTransferUI::local_rename($f2, "/tmp/x\x00y")->{error}, 'bad_path',
       'rename: control chars in target -> bad_path');

    # ---- local_delete ------------------------------------------------------
    my $del_f = File::Spec->catfile($tmp, 'delete_me.txt');
    open my $fh4, '>', $del_f or die; print $fh4 'bye'; close $fh4;
    ok(PACFileTransferUI::local_delete($del_f)->{ok}, 'delete: a file goes');
    ok(!-e $del_f, 'delete: the file is gone');

    my $empty2 = File::Spec->catdir($tmp, 'empty2');
    make_path($empty2);
    ok(PACFileTransferUI::local_delete($empty2)->{ok},
       'delete: an EMPTY directory goes');
    ok(!-d $empty2, 'delete: the empty dir is gone');

    # non-empty dir: refused with 'not_empty', contents intact
    my $rnn = PACFileTransferUI::local_delete($sub2);
    is($rnn->{ok}, 0, 'delete: a non-empty dir is refused');
    is($rnn->{error}, 'not_empty', 'delete: non-empty -> not_empty');
    ok(-d $sub2, 'delete: the dir survived');
    ok(-f File::Spec->catfile($sub2, 'b.txt'),
       'delete: the contents were NOT touched');

    my $delmiss = PACFileTransferUI::local_delete(
        File::Spec->catfile($tmp, 'gone.txt'));
    is($delmiss->{ok}, 0, 'delete: a missing path fails');
    is($delmiss->{error}, 'error', 'delete: missing path -> error');

    is(PACFileTransferUI::local_delete(undef)->{error}, 'bad_path',
       'delete: undef -> bad_path');
    is(PACFileTransferUI::local_delete('')->{error}, 'bad_path',
       'delete: empty -> bad_path');
    is(PACFileTransferUI::local_delete('relative')->{error}, 'bad_path',
       'delete: relative -> bad_path');
    is(PACFileTransferUI::local_delete("/tmp/x\x00y")->{error}, 'bad_path',
       'delete: control chars -> bad_path');

    SKIP: {
        skip "symlinks not supported here$sym_note", 4 unless $have_symlinks;
        # a symlink to a DIR removes the LINK only - the target dir stays
        ok(PACFileTransferUI::local_delete(
               File::Spec->catfile($tmp, 'link_sub'))->{ok},
           'delete: a symlink to a dir is removed');
        ok(!-l File::Spec->catfile($tmp, 'link_sub'),
           'delete: the link is gone');
        ok(-d $sub2, 'delete: the symlink TARGET dir was not touched');
        # a dangling symlink unlinks like a file
        my $broken = File::Spec->catfile($tmp, 'broken2');
        symlink('/definitely/not/here', $broken) or die "broken symlink: $!";
        ok(PACFileTransferUI::local_delete($broken)->{ok},
           'delete: a dangling symlink is removed');
        ok(!-l $broken, 'delete: the dangling link is gone');
    }
};

subtest 'C5 context-menu file operations (headless)' => sub {
    # --- name validation ------------------------------------------------------
    is_deeply([ PACFileTransferUI::_fsop_check_name('  new dir  ') ],
              [ 'new dir', 'ok' ], 'a padded name is trimmed');
    is_deeply([ PACFileTransferUI::_fsop_check_name('ok.name') ],
              [ 'ok.name', 'ok' ], 'dots inside a name are fine');
    is_deeply([ PACFileTransferUI::_fsop_check_name('') ],
              [ '', 'empty' ], 'a blank entry is a silent no-op');
    is_deeply([ PACFileTransferUI::_fsop_check_name(undef) ],
              [ '', 'empty' ], 'undef counts as blank');
    is_deeply([ PACFileTransferUI::_fsop_check_name('.') ],
              [ '.', 'bad' ], 'a dot-alone name is refused');
    is_deeply([ PACFileTransferUI::_fsop_check_name('..') ],
              [ '..', 'bad' ], 'dot-dot is refused');
    is_deeply([ PACFileTransferUI::_fsop_check_name('a/b') ],
              [ 'a/b', 'bad' ], 'a slash is refused (one component only)');
    is_deeply([ PACFileTransferUI::_fsop_check_name("tab\there") ],
              [ "tab\there", 'bad' ], 'control characters are refused');

    # --- menu dispatch + sensitivity (D4) ------------------------------------
    # _wPopUpMenu records the item list; the handler subs are stubbed so the
    # dispatch is observed without touching the FS or a display.
    my (@menu, @dispatched);
    {
        no warnings 'redefine';
        local *PACFileTransferUI::_wPopUpMenu = sub { push @menu, $_[0]; };
        local *PACFileTransferUI::_on_create_dir =
            sub { push @dispatched, "create:$_[1]"; };
        local *PACFileTransferUI::_on_rename =
            sub { push @dispatched, "rename:$_[1]"; };
        local *PACFileTransferUI::_on_delete =
            sub { push @dispatched, "delete:$_[1]"; };

        my $rows = {
            '0' => { name => 'f1', type => 'file', is_dir => '0' },
            '1' => { name => 'd1', type => 'dir',  is_dir => '1' },
        };
        my $o = bless {
            gui       => { tree_local => FakeTree->new(hit => '0', sel => [], rows => $rows) },
            log       => [],
            destroyed => 0,
            closing   => 0,
        }, 'PACFileTransferUI';

        # right-click on an UNSELECTED row: it becomes the only selection and
        # all three actions go live (single row).
        my $rc = PACFileTransferUI::_on_context_menu($o, 'local',
            FakeEvent->new(button => 3));
        is($rc, 1, 'the right button is consumed');
        is(scalar @menu, 1, 'the menu popped up');
        is_deeply([ map { $_->{label} // '-' } @{ $menu[0] } ],
                  [ 'Create directory', '-', 'Rename', 'Delete' ],
                  'the menu carries Create / Rename / Delete with a separator');
        is($menu[0][0]{sensitive}, 1, 'Create is always live (D3)');
        is($menu[0][2]{sensitive}, 1, 'a single clicked row enables Rename');
        is($menu[0][3]{sensitive}, 1, 'a single clicked row enables Delete');
        is_deeply($o->{gui}{tree_local}{sel}{paths}, [ '0' ],
            'the unselected clicked row became the ONLY selection');

        # every item dispatches to its handler on the OWN panel
        $menu[0][0]{code}->();
        $menu[0][2]{code}->();
        $menu[0][3]{code}->();
        is_deeply(\@dispatched, [ 'create:local', 'rename:local', 'delete:local' ],
            'the items dispatch to the local panel handlers');

        # left button: no menu, the event falls through
        @menu = (); @dispatched = ();
        $rc = PACFileTransferUI::_on_context_menu($o, 'local',
            FakeEvent->new(button => 1));
        is($rc, 0, 'the left button is not consumed');
        is(scalar @menu, 0, 'the left button pops no menu');

        # empty area (hit undef) with an existing selection: Create only (D4);
        # the selection is left alone.
        @menu = ();
        $o->{gui}{tree_local} =
            FakeTree->new(hit => undef, sel => [ '0', '1' ], rows => $rows);
        $rc = PACFileTransferUI::_on_context_menu($o, 'local',
            FakeEvent->new(button => 3));
        is($rc, 1, 'an empty-area right-click is still consumed');
        is($menu[0][0]{sensitive}, 1, 'Create stays live on an empty area');
        is($menu[0][2]{sensitive}, 0, 'an empty-area click greys Rename out (D4)');
        is($menu[0][3]{sensitive}, 0, 'an empty-area click greys Delete out (D4)');
        is_deeply($o->{gui}{tree_local}{sel}{paths}, [ '0', '1' ],
            'an empty-area click leaves the selection untouched');
        is_deeply($o->{gui}{tree_local}{sel}{ops}, [],
            'no selection ops ran for an empty area');

        # right-click on a row INSIDE a multi-selection: the selection stays,
        # Rename greys out (n>1), Delete stays live.
        @menu = ();
        $o->{gui}{tree_local} =
            FakeTree->new(hit => '0', sel => [ '0', '1' ], rows => $rows);
        PACFileTransferUI::_on_context_menu($o, 'local',
            FakeEvent->new(button => 3));
        is($menu[0][2]{sensitive}, 0, 'Rename greys out on a multi-selection');
        is($menu[0][3]{sensitive}, 1, 'Delete stays live on a multi-selection');
        is_deeply($o->{gui}{tree_local}{sel}{paths}, [ '0', '1' ],
            'a selected clicked row keeps the whole selection');

        # m1 (C5 ui review): a REMOTE Create needs the live listing's
        # directory - before the first ls completes it greys out (the click
        # would be a silent no-op), once the listing lands it goes live.
        # The LOCAL panel always has its cwd (the case above).
        @menu = ();
        $o->{gui}{tree_remote} =
            FakeTree->new(hit => '0', sel => [], rows => $rows);
        PACFileTransferUI::_on_context_menu($o, 'remote',
            FakeEvent->new(button => 3));
        is($menu[0][0]{sensitive}, 0,
            'remote Create greys out before the first listing (m1)');
        $o->{remote_path} = '/r';
        @menu = ();
        PACFileTransferUI::_on_context_menu($o, 'remote',
            FakeEvent->new(button => 3));
        is($menu[0][0]{sensitive}, 1,
            'remote Create goes live once the listing lands (m1)');

        # a dying window swallows the menu
        @menu = ();
        $o->{destroyed} = 1;
        $rc = PACFileTransferUI::_on_context_menu($o, 'local',
            FakeEvent->new(button => 3));
        is($rc, 1, 'a destroyed window still consumes the right button');
        is(scalar @menu, 0, 'a destroyed window pops no menu');
    }

    # --- remote fs-op sequencing ----------------------------------------------
    # A stub window wide enough for the fsop event branches (log, status,
    # progress, remote error label) plus the queue state; FakeMgr records the
    # fs_op calls and serves the configured rc.
    my $mk_seq = sub {
        my (%over) = @_;
        # 'defined', not ref(): an override is a BLESSED FakeMgr (same parser
        # workaround as the _maybe_browse stub - a nested 'bless {...}' next
        # to a %over expansion trips the Perl 5.40 parser).
        my $mgr = delete $over{manager};
        $mgr = bless { calls => [], fsop_calls => [], fsop_rc => 1 }, 'FakeMgr'
            unless defined $mgr;
        return bless {
            gui             => { lbl_status       => FakeLabel->new(),
                                 progress         => FakeProgress->new(),
                                 lbl_remote_error => FakeLabel->new() },
            log             => [],
            destroyed       => 0,
            closing         => 0,
            manager         => $mgr,
            remote_path     => '/r',
            remote_desired  => undef,
            remote_inflight => 0,
            remote_blocked  => 0,
            active          => 0,
            queued          => 0,
            job_mirror      => [],
            fsop_queue      => [],
            fsop_inflight   => 0,
            fsop_batch      => undef,
            fsop_drain      => 0,
            fsop_refresh    => 0,
            %over,
        }, 'PACFileTransferUI';
    };

    # first submit goes out; a second one queues (the manager is sequential)
    my $o = $mk_seq->();
    is(PACFileTransferUI::_fsop_submit($o, op => 'mkdir', path => '/r/new'), 1,
        'the first fs_op is accepted');
    is($o->{fsop_inflight}, 1, 'the in-flight flag is raised');
    is(PACFileTransferUI::_fsop_submit($o, op => 'rm', path => '/r/f1'), 1,
        'the busy op is accepted (queued)');
    is(scalar @{ $o->{manager}{fsop_calls} }, 1, 'the queued op is NOT sent yet');
    is(scalar @{ $o->{fsop_queue} }, 1, 'the op sits in the UI queue');

    # the terminal event logs, raises the refresh + drain flags
    PACFileTransferUI::_apply_event($o,
        { type => 'fsop_done', op => 'mkdir', path => '/r/new' }, []);
    is($o->{fsop_drain}, 1, 'fsop_done raises the end-of-tick drain');
    is($o->{fsop_refresh}, 1, 'fsop_done raises the listing refresh');
    ok((grep { /Created directory: \/r\/new/ } @{ $o->{log} }),
        'fsop_done names the created directory');

    # the drain sends the queued op in order
    PACFileTransferUI::_fsop_next($o);
    is_deeply($o->{manager}{fsop_calls}[1], { op => 'rm', path => '/r/f1' },
        'the queued op drains in order');
    is($o->{fsop_inflight}, 1, 'the drained op is in flight');
    is_deeply($o->{fsop_queue}, [], 'the queue is empty after the drain');

    # a delete batch: counts only rm/rmdir, summary at total > 1 on drain
    $o->{fsop_batch} = { total => 2, ok => 0, fail => 0 };
    PACFileTransferUI::_apply_event($o,
        { type => 'fsop_done', op => 'rm', path => '/r/f1' }, []);
    is($o->{fsop_batch}{ok}, 1, 'a successful rm advances the batch');
    $o->{fsop_queue} = [];
    PACFileTransferUI::_fsop_next($o);
    ok((grep { /Deleted 1\. Failed: 0\./ } @{ $o->{log} }),
        'the batch summary lands when the queue drains (total > 1)');
    ok(!defined $o->{fsop_batch}, 'the batch is consumed');
    is_deeply($o->{manager}{calls}, [ '/r' ],
        'the pending refresh re-lists the remote directory');

    # a user cancel drops the rest of the batch
    $o = $mk_seq->();
    $o->{fsop_batch} = { total => 2, ok => 0, fail => 0 };
    $o->{fsop_queue} = [ { op => 'rm', path => '/r/f2' } ];
    PACFileTransferUI::_apply_event($o,
        { type => 'fsop_failed', op => 'rm', path => '/r/f1',
          code => 'cancelled' }, []);
    is_deeply($o->{fsop_queue}, [], 'a cancel drops the rest of the queue');
    ok(!defined $o->{fsop_batch}, 'a cancel drops the batch');
    is($o->{fsop_drain}, 1, 'a cancel still raises the drain');
    ok((grep { /Operation cancelled/ } @{ $o->{log} }),
        'the cancel is logged');

    # a coded failure logs its dedicated msgid and counts toward the batch
    $o = $mk_seq->();
    $o->{fsop_batch} = { total => 1, ok => 0, fail => 0 };
    PACFileTransferUI::_apply_event($o,
        { type => 'fsop_failed', op => 'rmdir', path => '/r/d',
          code => 'not_empty' }, []);
    is($o->{fsop_batch}{fail}, 1, 'a failed rmdir counts toward the batch');
    ok((grep { /Cannot delete a non-empty directory\./ } @{ $o->{log} }),
        'not_empty gets the dedicated msgid');

    # a fatal death clears the WHOLE fs-op state (before the drain runs)
    $o = $mk_seq->();
    $o->{fsop_queue}     = [ { op => 'rm', path => '/r/x' } ];
    $o->{fsop_batch}     = { total => 3, ok => 1, fail => 0 };
    $o->{fsop_inflight}  = 1;
    $o->{fsop_refresh}   = 1;
    $o->{active}         = 1;
    $o->{queued}         = 1;
    $o->{remote_inflight} = 1;
    PACFileTransferUI::_apply_event($o,
        { type => 'fatal', code => 'conn_lost', args => ['down'] }, []);
    is_deeply($o->{fsop_queue}, [], 'a fatal death drops the fs-op queue');
    ok(!defined $o->{fsop_batch}, 'a fatal death drops the batch');
    is($o->{fsop_inflight}, 0, 'a fatal death clears the inflight flag');
    is($o->{fsop_refresh}, 0, 'a fatal death clears the pending refresh');

    # a synchronous refusal (fs_op returns 0) drops queue+batch and stops
    # the delete loop after ONE attempt - no error event per row
    my $confirm_yes = 0;
    {
        no warnings 'redefine';
        local *PACFileTransferUI::_wConfirm = sub { return $confirm_yes; };
        my $mgr = bless { calls => [], fsop_calls => [], fsop_rc => 0 },
                      'FakeMgr';
        $o = $mk_seq->(
            manager => $mgr,
            gui     => { tree_remote => FakeTree->new(
                            hit => '0', sel => [ '0', '1' ],
                            rows => {
                                '0' => { name => 'f1', type => 'file', is_dir => '0' },
                                '1' => { name => 'f2', type => 'file', is_dir => '0' },
                            } ) });
        # declined at the confirm: nothing runs
        PACFileTransferUI::_on_delete($o, 'remote');
        is_deeply($o->{manager}{fsop_calls}, [], 'a declined confirm deletes nothing');
        ok(!defined $o->{fsop_batch}, 'a declined confirm leaves no batch');

        # accepted confirm, refused fs_op: ONE attempt, no per-row loop
        $confirm_yes = 1;
        PACFileTransferUI::_on_delete($o, 'remote');
        is(scalar @{ $o->{manager}{fsop_calls} }, 1,
            'a refused fs_op is attempted ONCE (no per-row repetition)');
        is_deeply($o->{manager}{fsop_calls}[0],
            { op => 'rm', path => '/r/f1' },
            'the single attempt names the first selected row');
        is_deeply($o->{fsop_queue}, [], 'the refusal drops the queue');
        ok(!defined $o->{fsop_batch}, 'the refusal drops the batch');
    }

    # MINOR-2 (C5 review): a THROWN fs_op exception is an internal bug - it
    # must be logged (the shared ERROR msgid), not swallowed, and still drop
    # the batch like any refusal.
    {
        my $mgr = bless { calls => [], fsop_calls => [], fsop_die => 1 },
                      'FakeMgr';
        $o = $mk_seq->(manager => $mgr);
        $o->{fsop_batch} = { total => 1, ok => 0, fail => 0 };
        is(PACFileTransferUI::_fsop_submit($o, op => 'rm', path => '/r/f1'), 0,
            'a thrown fs_op exception is treated as a refusal');
        ok(!defined $o->{fsop_batch}, 'the throw drops the batch');
        is_deeply($o->{fsop_queue}, [], 'the throw drops the queue');
        is(scalar @{ $o->{log} }, 1, 'the throw logs exactly one line');
        like($o->{log}[0], qr/^ERROR: stub fs_op failure$/,
            'the throw rides the shared ERROR msgid (MINOR-2)');
    }

    # NIT-2 (C5 review): the no-manager branch keeps the same "refusal drops
    # the batch" contract - a batch set before a vanished manager must not
    # survive.  ($mk_seq always installs a manager, so the stub is direct.)
    $o = bless {
        gui           => { lbl_status       => FakeLabel->new(),
                           progress         => FakeProgress->new(),
                           lbl_remote_error => FakeLabel->new() },
        log           => [],
        destroyed     => 0,
        closing       => 0,
        manager       => undef,
        fsop_queue    => [ { op => 'rm', path => '/r/x' } ],
        fsop_batch    => { total => 2, ok => 0, fail => 0 },
        fsop_inflight => 0,
    }, 'PACFileTransferUI';
    is(PACFileTransferUI::_fsop_submit($o, op => 'mkdir', path => '/r/new'), 0,
        'a vanished manager refuses the op');
    is_deeply($o->{fsop_queue}, [],
        'the no-manager branch drops the queue too (NIT-2)');
    ok(!defined $o->{fsop_batch}, 'and the batch (NIT-2)');

    # MINOR-1 (C5 review): a second REMOTE delete while the previous batch
    # is still draining would overwrite fsop_batch (mixed counters, lost
    # summary) - refuse with the busy msgid BEFORE the confirm dialog.  The
    # LOCAL branch touches no fsop state and stays unguarded.  _show_confirm
    # records and refuses (0), so nothing touches the FS either way.
    {
        no warnings 'redefine';
        my @confirms;
        local *PACFileTransferUI::_show_confirm =
            sub { push @confirms, $_[1]; return 0; };
        my $mgr = bless { calls => [], fsop_calls => [], fsop_rc => 1 },
                      'FakeMgr';
        my $rows1 = { '0' => { name => 'f1', type => 'file', is_dir => '0' } };
        $o = $mk_seq->(manager => $mgr, fsop_inflight => 1);
        $o->{gui}{tree_remote} = FakeTree->new(hit => '0', sel => [ '0' ],
                                               rows => $rows1);
        $o->{gui}{tree_local}  = FakeTree->new(hit => '0', sel => [ '0' ],
                                               rows => $rows1);
        PACFileTransferUI::_on_delete($o, 'remote');
        is(scalar @confirms, 0,
            'an in-flight batch refuses a second delete BEFORE the confirm (MINOR-1)');
        ok((grep { /The connection is busy/ } @{ $o->{log} }),
            "the refusal rides the manager's busy msgid");
        is($o->{gui}{lbl_status}{text},
            'The connection is busy, try again later',
            'the refusal also rides the status bar (ui review MINOR-1)');
        is_deeply($o->{manager}{fsop_calls}, [], 'and submits nothing');

        # a queued op counts as busy too, and the refusal leaves it alone
        @confirms = ();
        $o->{log} = [];
        $o->{fsop_inflight} = 0;
        $o->{fsop_queue} = [ { op => 'rm', path => '/r/f2' } ];
        PACFileTransferUI::_on_delete($o, 'remote');
        is(scalar @confirms, 0, 'a queued fs-op also refuses a second delete');
        is_deeply($o->{fsop_queue}, [ { op => 'rm', path => '/r/f2' } ],
            'the refusal leaves the running queue untouched');

        # the LOCAL branch is not guarded: with fsop state live it still
        # reaches the confirm (refused here, so no FS access)
        @confirms = ();
        $o->{fsop_inflight} = 1;
        PACFileTransferUI::_on_delete($o, 'local');
        is(scalar @confirms, 1, 'a local delete is not busy-guarded (MINOR-1)');
        is_deeply($o->{manager}{fsop_calls}, [],
            'the local delete path submits no fs_op');
    }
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
    # A stub window: _maybe_browse touches nothing but the manager, the
    # (destroyed-guarded) log and - on a throw only - the remote error
    # label, so no widget tree and no session is needed.
    # (The default manager is built outside the hash literal: a nested
    # 'bless {...}' next to a %over expansion trips the Perl 5.40 parser.)
    my $mk_obj = sub {
        my (%over) = @_;
        my $mgr = delete $over{manager};
        # 'defined', not ref(): an override is a BLESSED FakeMgr, and ref()
        # gives the class name, not 'HASH'.
        $mgr = bless { calls => [], rc => 1 }, 'FakeMgr' unless defined $mgr;
        my %obj = (
            gui             => { lbl_remote_error => FakeLabel->new() },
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
    # C20 (MINOR-5): the throw must be VISIBLE, not just an ERROR line in
    # the collapsed log expander - the remote error label carries the same
    # message shape the ls_failed 'error' path uses.
    is($o->{gui}{lbl_remote_error}{text},
        'Could not read remote directory /b: stub browse_ls failure',
        'the thrown error surfaces on the remote error label');
    is($o->{gui}{lbl_remote_error}{shown}, 1,
        'the remote error label is shown for the throw');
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
    # recorded state, the log, lbl_status, the progress bar and
    # lbl_remote_error - no widget tree, no session.  K7: the fatal branch
    # also resets the progress bar and fills lbl_remote_error, so both are
    # stubbed here.  _fatal emits the 'failed' phase event right after the
    # fatal one, so both are fed here in the production order.
    my $status = FakeLabel->new();
    my $o = bless {
        gui             => { lbl_status         => $status,
                             progress           => FakeProgress->new(),
                             lbl_remote_error   => FakeLabel->new() },
        log             => [],
        destroyed       => 0,
        manager         => bless({ calls => [] }, 'FakeMgr'),
        active          => 1,
        queued          => 1,
        job_mirror      => [ { local_root => '/l' } ],
        remote_blocked  => 0,
        remote_inflight => 1,
    }, 'PACFileTransferUI';
    # Dirty progress state so the fatal's reset is observable - a fresh
    # FakeProgress already sits at 0/'', which would make the reset
    # assertions below vacuous.
    $o->{gui}{progress}{fraction} = 0.67;
    $o->{gui}{progress}{text} = 'Transferred 2 of 3 file(s), skipped 0, failed 0';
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
    # K7: the fatal resets the progress bar and puts the concrete reason on
    # the remote error label - the same line the status bar carries.
    is($o->{gui}{progress}{fraction}, 0,
        'the fatal resets the progress fraction');
    is($o->{gui}{progress}{text}, '',
        'the fatal clears the progress text');
    is($o->{gui}{lbl_remote_error}{text}, 'Connection lost: the pipe broke',
        'the fatal puts the concrete reason on the remote error label');
    is($o->{gui}{lbl_remote_error}{shown}, 1,
        'the remote error label is shown');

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

subtest 'fatal: session_error keeps the raw text in the log only (K5)' => sub {
    # K5: the raw expect() death text rides ONLY as the indented detail log
    # line; dialog, status bar and the remembered reason are the fixed
    # 'Session error' msgid - never the raw text (it may echo a password).
    my $status = FakeLabel->new();
    my $o = bless {
        gui             => { lbl_status       => $status,
                             progress         => FakeProgress->new(),
                             lbl_remote_error => FakeLabel->new() },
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
        { type => 'fatal', code => 'session_error', args => [],
          detail => 'synthetic Expect failure: password echo SuperSecret42' },
        \@dialogs);
    is(scalar @dialogs, 1, 'the fatal collects one error dialog');
    is($dialogs[0]{class}, 'w-error', 'the dialog is an error window');
    is($dialogs[0]{msg}, 'Session error',
        'the dialog carries the fixed msgid, not the raw text');
    is($o->{fatal_reason}, 'Session error',
        'the remembered reason is the fixed msgid');
    is($status->{text}, 'Session error',
        'the status bar shows the fixed msgid');
    is($status->{tooltip}, 'Session error',
        'the status tooltip carries the fixed msgid too');
    is(scalar @{ $o->{log} }, 2, 'the log carries exactly the two lines');
    is($o->{log}[0], 'Session error', 'the log opens with the friendly line');
    is($o->{log}[1],
       '  synthetic Expect failure: password echo SuperSecret42',
       'the raw death text rides only the indented detail line');
    my $visible = join("\n", $o->{fatal_reason}, $status->{text},
                       $status->{tooltip}, $dialogs[0]{msg}, $o->{log}[0]);
    ok(index($visible, 'SuperSecret42') < 0,
       'the secret appears nowhere outside the indented log line');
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
                # C3: the path bar is an Entry now - the stub must serve
                # get_text as well as set_text (the revert reads it back).
                lbl_local_path  => FakeEntry->new($dir),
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
        # C3 (D7): the user typed the missing path into the bar - the failed
        # navigation must put the current directory back on the bar.
        $o->{gui}{lbl_local_path}->set_text($missing);
        PACFileTransferUI::_local_goto($o, $missing);
        is($o->{local_cwd}, $dir, 'a failed navigation keeps the current directory');
        is(scalar @{ $o->{log} }, 1, 'the failed navigation logs exactly one line');
        like($o->{log}[0],
             qr/^Could not read the local directory \Q$missing\E: not found$/,
             'the log line carries the full reason');
        is($o->{gui}{lbl_local_error}{text}, $o->{log}[0],
            'the label shows the same text the log keeps');
        is($o->{gui}{lbl_local_error}{shown}, 1, 'the error label is shown');
        is($o->{gui}{lbl_local_path}->get_text(), $dir,
            'a failed navigation reverts the typed path (C3)');
        # _local_refresh: same contract for the Refresh button path.
        my $o2 = $mk->(local_cwd => $missing);
        PACFileTransferUI::_local_refresh($o2);
        is(scalar @{ $o2->{log} }, 1, 'a failed refresh logs exactly one line');
        like($o2->{log}[0], qr/\Q$missing\E: not found$/,
            'the refresh failure logs the full reason too');
    }
};

subtest 'C3 path Entries: Enter navigates, failures revert the bar' => sub {
    # Owner batch: both path bars are editable Entries.  The remote bar is
    # optimistic - the typed path is the pending anchor, ls_done commits it,
    # ls_failed / bad_remote_base revert it UNLESS the user typed something
    # newer; Escape with a bar focused reverts instead of closing (D6/D7).
    my $mk_remote = sub {
        my (%over) = @_;
        return bless {
            gui => {
                lbl_remote_path  => FakeEntry->new('/srv/cur'),
                lbl_remote_error => FakeLabel->new(),
            },
            log         => [],
            destroyed   => 0,
            closing     => 0,
            remote_path => '/srv/cur',
            %over,
        }, 'PACFileTransferUI';
    };

    # _remote_entry_go: the typed text becomes the anchor, the listing is
    # FORCED and an explicit Enter clears the fatal block (like Up/Refresh).
    {
        my @browsed;
        local *PACFileTransferUI::_maybe_browse = sub { push @browsed, $_[1] };
        my $o = $mk_remote->();
        $o->{gui}{lbl_remote_path}->set_text('/srv/new');
        $o->{remote_blocked} = 1;
        PACFileTransferUI::_remote_entry_go($o);
        is($o->{remote_pending}, '/srv/new', 'the typed path is the revert anchor');
        is($o->{remote_desired}, '/srv/new', 'the typed path is the browse target');
        is($o->{remote_blocked}, 0, 'an explicit Enter clears the fatal block');
        is_deeply(\@browsed, [1], 'the Enter navigation is forced');
    }

    # UI review NIT-2: an EMPTY bar is a silent no-op, not a refused path -
    # the current directory goes back and nothing is navigated (no bare
    # 'Invalid remote path: ').
    {
        my @browsed;
        local *PACFileTransferUI::_maybe_browse = sub { push @browsed, 1 };
        my $o = $mk_remote->();
        $o->{remote_desired} = '/srv/cur';
        $o->{gui}{lbl_remote_path}->set_text('');
        PACFileTransferUI::_remote_entry_go($o);
        is($o->{gui}{lbl_remote_path}->get_text(), '/srv/cur',
            'an empty bar goes back to the current directory');
        ok(!exists $o->{remote_pending}, 'no revert anchor is created');
        is($o->{remote_desired}, '/srv/cur', 'the browse target is untouched');
        is(scalar @browsed, 0, 'nothing is navigated');
    }

    # The local bar carries the same contract through _local_entry_go
    # (ui review MINOR-1/NIT-2): empty-bar no-op + closing guard before the
    # synchronous _local_goto.
    {
        my @gotos;
        local *PACFileTransferUI::_local_goto = sub { push @gotos, $_[1] };
        my $o = bless {
            gui       => { lbl_local_path => FakeEntry->new('') },
            destroyed => 0,
            closing   => 0,
            local_cwd => '/tmp/cur',
        }, 'PACFileTransferUI';
        PACFileTransferUI::_local_entry_go($o);
        is($o->{gui}{lbl_local_path}->get_text(), '/tmp/cur',
            'an empty local bar goes back to the cwd');
        is(scalar @gotos, 0, 'an empty local bar navigates nowhere');
        $o->{gui}{lbl_local_path}->set_text('/tmp/new');
        PACFileTransferUI::_local_entry_go($o);
        is_deeply(\@gotos, ['/tmp/new'],
            'a typed local path reaches _local_goto');
        # A dying window's bar stays inert even if focus still fires it.
        $o->{closing} = 1;
        $o->{gui}{lbl_local_path}->set_text('/tmp/dying');
        PACFileTransferUI::_local_entry_go($o);
        is(scalar @gotos, 1, 'a closing window does not navigate from the bar');
    }

    # A THROW inside browse_ls during an Entry navigation must revert the bar
    # too (C3 review MINOR-1): the typed path never became remote_path, so
    # leaving it on the bar would desync the bar from the committed listing.
    {
        my $mgr = bless { calls => [], die => 1 }, 'FakeMgr';
        my $o = $mk_remote->(manager => $mgr, active => 0, queued => 0);
        $o->{gui}{lbl_remote_path}->set_text('/srv/throw');
        PACFileTransferUI::_remote_entry_go($o);
        is($o->{gui}{lbl_remote_path}->get_text(), '/srv/cur',
            'a thrown browse_ls reverts the bar to the last good path');
        ok(!exists $o->{remote_pending}, 'the throw consumes the anchor');
        ok(!defined $o->{remote_desired}, 'the throw drops the deferred target');
        is($o->{remote_blocked}, 1, 'the throw blocks AUTO retries');
    }

    # ls_failed not_found: the bar reverts to the last good path, the anchor
    # is consumed and the coded warning rides the error label.
    {
        my $o = $mk_remote->();
        $o->{remote_pending} = '/srv/gone';
        $o->{gui}{lbl_remote_path}->set_text('/srv/gone');
        PACFileTransferUI::_apply_event($o,
            { type => 'ls_failed', code => 'not_found', path => '/srv/gone' },
            []);
        is($o->{gui}{lbl_remote_path}->get_text(), '/srv/cur',
            'ls_failed reverts the bar to the last good path');
        ok(!exists $o->{remote_pending}, 'the pending anchor is consumed');
        like($o->{gui}{lbl_remote_error}{text}, qr/^Directory not found: \/srv\/gone$/,
            'the not_found warning still rides the error label');
    }

    # A NEWER user edit must survive the revert (plan risk R4/C3).
    {
        my $o = $mk_remote->();
        $o->{remote_pending} = '/srv/gone';
        $o->{gui}{lbl_remote_path}->set_text('/srv/typed_later');
        PACFileTransferUI::_apply_event($o,
            { type => 'ls_failed', code => 'not_found', path => '/srv/gone' },
            []);
        is($o->{gui}{lbl_remote_path}->get_text(), '/srv/typed_later',
            'a newer edit is not clobbered by the revert');
        ok(!exists $o->{remote_pending}, 'the stale anchor is still consumed');
    }

    # bad_remote_base (the synchronous rejection) reverts the bar too.
    {
        my $o = $mk_remote->();
        $o->{remote_pending} = '../escape';
        $o->{gui}{lbl_remote_path}->set_text('../escape');
        PACFileTransferUI::_apply_event($o,
            { type => 'error', code => 'bad_remote_base',
              args => ['../escape'] }, []);
        is($o->{gui}{lbl_remote_path}->get_text(), '/srv/cur',
            'a synchronously rejected path reverts the bar');
    }

    # ls_done COMMITS: the anchor is consumed, the bar mirrors the listing.
    {
        my $store = FakeStore->new();
        my $o = bless {
            gui => {
                lbl_remote_path  => FakeEntry->new('/srv/gone'),
                lbl_remote_error => FakeLabel->new(),
                store_remote     => $store,
                sw_remote        => FakeVis->new(),
                eb_remote_empty  => FakeVis->new(),
                lbl_remote_empty => FakeLabel->new(),
            },
            log            => [],
            destroyed      => 0,
            closing        => 0,
            remote_path    => undef,
            remote_pending => '/srv/gone',
        }, 'PACFileTransferUI';
        # M1: the empty label AND its EventBox wrapper start visible (the
        # _initGUI re-hide leaves them that way after show_all) and must
        # toggle together once the store fills.
        $o->{gui}{lbl_remote_empty}->show();
        PACFileTransferUI::_apply_event($o,
            { type => 'ls_done', path => '/srv/gone', entries => [
                { name => 'x.txt', type => 'file', size => 3 },
            ] }, []);
        is($o->{remote_path}, '/srv/gone', 'the listing commits the path');
        is($o->{gui}{lbl_remote_path}->get_text(), '/srv/gone',
            'the bar mirrors the committed listing');
        ok(!exists $o->{remote_pending}, 'ls_done consumes the anchor');
        is(scalar @{ $store->{rows} }, 1, 'the row lands in the store');
        is($o->{gui}{sw_remote}{shown}, 1, 'the tree is shown');
        is($o->{gui}{eb_remote_empty}{shown}, 0,
            'the EventBox hides with the label once the store fills (M1)');
        is($o->{gui}{lbl_remote_empty}{shown}, 0,
            'and so does the empty label');
    }

    # An EMPTY listing swaps the tree for the label AND its EventBox wrapper
    # (M1): a right-click on an empty panel must still reach the menu.
    {
        my $o = bless {
            gui => {
                lbl_remote_path  => FakeEntry->new('/srv/empty'),
                lbl_remote_error => FakeLabel->new(),
                store_remote     => FakeStore->new(),
                sw_remote        => FakeVis->new(),
                eb_remote_empty  => FakeVis->new(0),
                lbl_remote_empty => FakeLabel->new(),
            },
            log            => [],
            destroyed      => 0,
            closing        => 0,
            remote_path    => undef,
            remote_pending => '/srv/empty',
        }, 'PACFileTransferUI';
        PACFileTransferUI::_apply_event($o,
            { type => 'ls_done', path => '/srv/empty', entries => [] }, []);
        is($o->{gui}{sw_remote}{shown}, 0, 'an empty listing hides the tree');
        is($o->{gui}{eb_remote_empty}{shown}, 1,
            'and shows the EventBox wrapper (M1)');
        is($o->{gui}{lbl_remote_empty}{shown}, 1, 'with the label inside');
    }

    # Escape focus guard (D6): with a path bar focused, Escape reverts the
    # bar and pulls the focus out instead of closing the window; anywhere
    # else it keeps riding _on_close.
    {
        my @closed;
        local *PACFileTransferUI::_on_close = sub { push @closed, 1 };
        my $mk_ev = sub { return bless { kv => $_[0] }, 'FakeKey'; };
        my $mk_o = sub {
            my ($focus) = @_;
            my $o = bless {
                gui => {
                    window          => FakeWin->new($focus),
                    lbl_local_path  => FakeEntry->new('/tmp/typed'),
                    tree_local      => FakeCtl->new(),
                    lbl_remote_path => FakeEntry->new('/r/typed'),
                    tree_remote     => FakeCtl->new(),
                },
                log         => [],
                closing     => 0,
                destroyed   => 0,
                local_cwd   => '/tmp/real',
                remote_path => '/r/real',
            }, 'PACFileTransferUI';
            return $o;
        };
        my $o = $mk_o->(undef);    # nothing focused: the close path applies
        is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65307)), 1,
            'Escape is consumed even without a focused bar');
        is(scalar @closed, 1, 'without a focused bar Escape closes');

        # Local bar focused: revert + focus out, no close.
        @closed = ();
        my $le = $o->{gui}{lbl_local_path};
        $o->{gui}{window}{focus} = $le;
        is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65307)), 1,
            'Escape with the local bar focused is consumed');
        is($le->get_text(), '/tmp/real',
            'the local bar reverts to the current path');
        ok($o->{gui}{tree_local}{grabbed}, 'focus is pulled out of the bar');
        is(scalar @closed, 0, 'the close prompt is NOT triggered');

        # Remote bar focused: same contract against remote_path.
        @closed = ();
        my $re = $o->{gui}{lbl_remote_path};
        $o->{gui}{window}{focus} = $re;
        is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65307)), 1,
            'Escape with the remote bar focused is consumed');
        is($re->get_text(), '/r/real',
            'the remote bar reverts to the current path');
        ok($o->{gui}{tree_remote}{grabbed}, 'focus is pulled out of the bar');
        is(scalar @closed, 0, 'the close prompt is NOT triggered');

        # C3 review MINOR-2: an Enter navigation deferred while the session
        # was busy must not survive Escape - the next free tick would re-issue
        # it and re-sync the bar to the typed path, silently undoing the
        # revert (the stub has no manager; the consumption itself is what the
        # tick would have acted on).
        $re->set_text('/r/typed');
        $o->{remote_pending} = '/r/typed';
        $o->{remote_desired} = '/r/typed';
        $o->{ui_dirty} = 0;
        is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65307)), 1,
            'Escape with a deferred navigation pending is consumed');
        is($re->get_text(), '/r/real',
            'the bar reverts while the navigation is still deferred');
        ok(!exists $o->{remote_pending}, 'Escape consumes the pending anchor');
        is($o->{remote_desired}, '/r/real',
            'the deferred target is re-aimed at the current listing');
        is($o->{ui_dirty}, 1, 'cancelling the deferred nav flags a repaint');
        is(scalar @closed, 0, 'the close prompt is still NOT triggered');

        # UI review MINOR-2: an anchor-less deferred target (the Up button's
        # OQ-3 queue) belongs to the user, not to this bar - Escape reverts
        # the text but must NOT cancel it.
        $re->set_text('/r/typed_again');
        $o->{remote_desired} = '/r/up';
        $o->{ui_dirty} = 0;
        is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65307)), 1,
            'Escape without an anchor is still consumed');
        is($re->get_text(), '/r/real',
            'the bar still reverts without an anchor');
        is($o->{remote_desired}, '/r/up',
            'an anchor-less deferred Up target survives Escape');
        is($o->{ui_dirty}, 0,
            'no repaint is flagged for a target this bar does not own');
        is(scalar @closed, 0, 'the close prompt is still NOT triggered');
    }
};

subtest 'request_start: explicit-file downloads log one line per file' => sub {
    # Owner 1.1.2027: the started line must name the concrete file(s) of an
    # explicit-file download, not just the base -> target dirs (that looked
    # like a folder download).  The manager event carries the requested
    # names; directory downloads and uploads keep their single line.
    my $mk = sub {
        my (%over) = @_;
        return bless {
            gui        => { progress => FakeProgress->new() },
            log        => [],
            destroyed  => 0,
            manager    => bless({ calls => [] }, 'FakeMgr'),
            active     => 0,
            queued     => 1,
            job_mirror => [ { remote_base => '/r', local_target => '/t' } ],
            %over,
        }, 'PACFileTransferUI';
    };
    my $o = $mk->();
    PACFileTransferUI::_apply_event($o,
        { type => 'request_start', direction => 'download',
          remote_base => '/r', files => [ 'a.txt', 'b.txt' ] }, []);
    is_deeply($o->{log},
        [ 'Download started: /r/a.txt -> /t/a.txt',
          'Download started: /r/b.txt -> /t/b.txt' ],
        'one started line per requested file, flat local path');
    is($o->{active}, 1, 'the request is marked active');
    is($o->{queued}, 0, 'the queued counter is decremented');
    is_deeply($o->{job_mirror}, [], 'the job mirror is shifted');

    # Directory download: no files payload -> the single base -> target line.
    my $o2 = $mk->();
    PACFileTransferUI::_apply_event($o2,
        { type => 'request_start', direction => 'download',
          remote_base => '/r' }, []);
    is_deeply($o2->{log}, [ 'Download started: /r -> /t' ],
        'a directory download keeps the single line');

    # Upload: unchanged (local root -> remote base).
    my $o3 = bless {
        gui        => { progress => FakeProgress->new() },
        log        => [],
        destroyed  => 0,
        manager    => bless({ calls => [] }, 'FakeMgr'),
        active     => 0,
        queued     => 1,
        job_mirror => [ { local_root => '/l' } ],
    }, 'PACFileTransferUI';
    PACFileTransferUI::_apply_event($o3,
        { type => 'request_start', direction => 'upload',
          remote_base => '/r' }, []);
    is_deeply($o3->{log}, [ 'Upload started: /l -> /r' ],
        'the upload line is unchanged');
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

subtest '_update_controls: remote navigation busy gating (MINOR-4/MINOR-5)' => sub {
    # The nav buttons are the only visible busy indicator for the two
    # silent cases C20 closes: a listing in flight (Refresh click would be
    # a no-op the core never sees) and an Up target deferred by a running
    # transfer (OQ-3).  _selected_rows is stubbed to an empty list so the
    # planner leaves the transfer buttons alone; every widget the control
    # pass touches is a FakeCtl that records its sensitivity.
    my $mk_ui = sub {
        my (%over) = @_;
        my $mgr = exists $over{manager} ? delete $over{manager}
                : bless { calls => [], phase => 'ready' }, 'FakeMgr';
        my %obj = (
            gui => {
                btn_local_up       => FakeCtl->new(),
                btn_local_refresh  => FakeCtl->new(),
                tree_local         => FakeCtl->new(),
                lbl_local_path     => FakeCtl->new(),
                btn_remote_up      => FakeCtl->new(),
                btn_remote_refresh => FakeCtl->new(),
                tree_remote        => FakeCtl->new(),
                lbl_remote_path    => FakeCtl->new(),
                btn_upload         => FakeCtl->new(),
                btn_download       => FakeCtl->new(),
                btn_cancel         => FakeCtl->new(),
                btn_close          => FakeCtl->new(),
                chk_overwrite      => FakeCtl->new(),
            },
            manager         => $mgr,
            destroyed       => 0,
            closing         => 0,
            local_cwd       => '/l',
            remote_path     => '/r',
            remote_desired  => '/r',
            remote_inflight => 0,
            remote_blocked  => 0,
            active          => 0,
            queued          => 0,
            # MINOR-3 (C5 review): _update_controls reads the fs-op state
            # for Cancel sensitivity - the stub must carry it.
            fsop_inflight   => 0,
            fsop_queue      => [],
            %over,
        );
        return bless \%obj, 'PACFileTransferUI';
    };
    local *PACFileTransferUI::_selected_rows = sub { return []; };

    # Idle, mid-directory: both nav buttons live.
    my $o = $mk_ui->();
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 1,
        'Up is live mid-directory when idle');
    is($o->{gui}{btn_remote_refresh}{sensitive}, 1,
        'Refresh is live when idle');
    is($o->{gui}{lbl_local_path}{sensitive}, 1,
        'the local path bar is live when idle');
    is($o->{gui}{lbl_remote_path}{sensitive}, 1,
        'the remote path bar is live when idle');

    # A listing in flight (MINOR-4): both grey out instead of dying
    # silently - the click would never reach the core.
    $o = $mk_ui->(remote_inflight => 1);
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 0,
        'a listing in flight disables Up');
    is($o->{gui}{btn_remote_refresh}{sensitive}, 0,
        'a listing in flight disables Refresh');

    # A running transfer holds both: the queue may keep a nav target
    # pending (OQ-3 deferral) and the session is not free anyway.
    $o = $mk_ui->(active => 1);
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 0, 'a transfer disables Up');
    is($o->{gui}{btn_remote_refresh}{sensitive}, 0,
        'a transfer disables Refresh');
    $o = $mk_ui->(queued => 1);
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 0, 'a queued job disables Up');
    is($o->{gui}{btn_remote_refresh}{sensitive}, 0,
        'a queued job disables Refresh');

    # A deferred target that differs from the displayed listing (MINOR-4):
    # Up waits for the target to land, Refresh stays live - clicking it
    # abandons the pending target and re-lists the current directory.
    $o = $mk_ui->(remote_desired => '/r/sub');
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 0,
        'a pending nav target disables Up until it lands');
    is($o->{gui}{btn_remote_refresh}{sensitive}, 1,
        'Refresh stays the escape hatch while a target is pending');
    # The pending comparison normalises: a trailing slash is the same dir.
    $o = $mk_ui->(remote_desired => '/r/');
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 1,
        'a trailing slash does not count as a pending target');

    # After a fatal the block takes over (MINOR-5): Up dies, Refresh is
    # the manual recovery path (plan 2 p.9/p.15).
    $o = $mk_ui->(remote_blocked => 1);
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 0,
        'the post-fatal block disables Up');
    is($o->{gui}{btn_remote_refresh}{sensitive}, 1,
        'Refresh remains the post-fatal recovery path');

    # Root has nothing above; Refresh stays live.
    $o = $mk_ui->(remote_path => '/', remote_desired => '/');
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 0, 'Up is dead at the root');
    is($o->{gui}{btn_remote_refresh}{sensitive}, 1,
        'Refresh is live at the root');

    # No manager yet (the pre-auth window): both nav buttons dead.
    $o = $mk_ui->(manager => undef);
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 0,
        'Up is dead before the session exists');
    is($o->{gui}{btn_remote_refresh}{sensitive}, 0,
        'Refresh is dead before the session exists');

    # Idle: the overwrite checkbox is live (its value is snapshotted per
    # Upload/Download click, OQ-2).
    $o = $mk_ui->();
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{chk_overwrite}{sensitive}, 1,
        'the overwrite checkbox is live when idle');

    # MINOR-3 (C5 review): an fs-op batch is cancellable too - Cancel
    # lights up while one is in flight or queued, with no transfer running.
    $o = $mk_ui->(fsop_inflight => 1);
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_cancel}{sensitive}, 1,
        'an in-flight fs-op batch lights Cancel up');
    $o = $mk_ui->(fsop_queue => [ { op => 'rm', path => '/r/x' } ]);
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_cancel}{sensitive}, 1,
        'a queued fs-op batch lights Cancel up too');
    $o = $mk_ui->();
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_cancel}{sensitive}, 0,
        'Cancel stays dark when nothing runs');

    # Closing greys the whole control surface, Close itself included
    # (MINOR-1: the checkbox used to stay live inside the grey surface).
    $o = $mk_ui->(closing => 1);
    PACFileTransferUI::_update_controls($o);
    is($o->{gui}{btn_remote_up}{sensitive}, 0, 'closing disables Up');
    is($o->{gui}{btn_remote_refresh}{sensitive}, 0,
        'closing disables Refresh');
    is($o->{gui}{btn_close}{sensitive}, 0, 'closing disables Close itself');
    is($o->{gui}{tree_remote}{sensitive}, 0, 'closing disables the remote tree');
    is($o->{gui}{chk_overwrite}{sensitive}, 0,
        'closing disables the overwrite checkbox too');
    is($o->{gui}{lbl_local_path}{sensitive}, 0,
        'closing disables the local path bar (ui review MINOR-1)');
    is($o->{gui}{lbl_remote_path}{sensitive}, 0,
        'closing disables the remote path bar too');
};

subtest '_tick: the control refresh is gated on ui_dirty (MINOR-8)' => sub {
    # The 20 Hz pump used to recompute sensitivity/tooltips every tick.
    # The dirty flag keeps that work to the ticks that actually changed
    # something; the localized helpers isolate the gate from the browse
    # and dialog machinery.
    my @refreshed;
    local *PACFileTransferUI::_update_controls = sub { push @refreshed, 1 };
    local *PACFileTransferUI::_maybe_browse    = sub { };
    local *PACFileTransferUI::_flush_dialogs   = sub { };
    my $mk = sub {
        my (%over) = @_;
        return bless {
            gui       => {},
            log       => [],
            destroyed => 0,
            paused    => 0,
            closing   => 0,
            ui_dirty  => 0,
            manager   => bless({ calls => [], events => [] }, 'FakeMgr'),
            %over,
        }, 'PACFileTransferUI';
    };

    # Clean tick: no events, nothing dirty -> no control refresh.
    my $o = $mk->();
    is(PACFileTransferUI::_tick($o), 1, 'a clean tick returns 1');
    is(scalar @refreshed, 0,
        'a tick with nothing dirty does not refresh the controls');
    is($o->{ui_dirty}, 0, 'the clean tick leaves the flag down');

    # Dirty tick: exactly one refresh, flag cleared.
    $o = $mk->(ui_dirty => 1);
    PACFileTransferUI::_tick($o);
    is(scalar @refreshed, 1, 'a dirty tick refreshes the controls once');
    is($o->{ui_dirty}, 0, 'the refresh clears the dirty flag');

    # closing stops the tick before any refresh (the window is on its way
    # out; the deferred teardown must not be disturbed).
    $o = $mk->(ui_dirty => 1, closing => 1);
    PACFileTransferUI::_tick($o);
    is(scalar @refreshed, 1, 'a closing tick does not refresh the controls');
    is($o->{ui_dirty}, 1, 'a closing tick leaves the flag untouched');
};

subtest '_apply_event marks the controls dirty (MINOR-8)' => sub {
    # Every applied event can change control-relevant state (active,
    # queued, remote_inflight, remote_blocked, ...), so the batch end
    # raises the flag once - the gated refresh in _tick repaints.
    my $o = bless {
        gui             => { lbl_status => FakeLabel->new() },
        log             => [],
        destroyed       => 0,
        manager         => bless({ calls => [] }, 'FakeMgr'),
        active          => 1,
        queued          => 1,
        job_mirror      => [],
        remote_blocked  => 0,
        remote_inflight => 1,
        ui_dirty        => 0,
    }, 'PACFileTransferUI';
    my @dialogs;
    PACFileTransferUI::_apply_event($o,
        { type => 'phase', phase => 'failed' }, \@dialogs);
    is($o->{ui_dirty}, 1, 'an applied event raises the dirty flag');
};

subtest '_build_auth: the pre-auth state is painted before the chain (MINOR-6)' => sub {
    # prepare_auth can block on an interactive KeePass prompt; the window
    # must already show 'Connecting...' and its no-manager sensitivity
    # when the chain runs, not look empty-and-active while it freezes the
    # GUI thread.  The order is pinned with recording stubs.
    my @order;
    my $o = bless {
        gui       => {},
        log       => [],
        destroyed => 0,
        cfg       => {},
        uuid      => 'u1',
        name      => 'test',
        manager   => undef,
    }, 'PACFileTransferUI';
    {
        local *PACFileTransferUI::_set_status =
            sub { push @order, 'status:' . ($_[1] // '') };
        local *PACFileTransferUI::_update_controls = sub { push @order, 'controls' };
        local *PACFileTransferUI::_show_message    = sub { };
        local *PACFileTransferUI::prepare_auth = sub {
            push @order, 'prepare_auth';
            return (undef, [{ code => 'no_connection', args => [] }]);
        };
        PACFileTransferUI::_build_auth($o);
    }
    is_deeply([@order[0 .. 2]],
        ['status:Connecting...', 'controls', 'prepare_auth'],
        'Connecting... and the control pass run BEFORE prepare_auth');
    ok((grep { $_ eq 'status:Failed' } @order),
        'the failure path still reports Failed afterwards');
    is(scalar @{ $o->{log} }, 1, 'the auth failure is logged');
    is($o->{manager}, undef, 'a failed chain builds no manager');

    # The window closed while the chain ran: bail out before touching
    # anything else (the guard predates C20, pinned while we are here).
    my $o2 = bless {
        gui => {}, log => [], destroyed => 0, uuid => 'u1',
    }, 'PACFileTransferUI';
    {
        local *PACFileTransferUI::_set_status      = sub { };
        local *PACFileTransferUI::_update_controls = sub { };
        local *PACFileTransferUI::prepare_auth = sub {
            $o2->{destroyed} = 1;    # the WM closed the window mid-chain
            return ({ user => 'u', host => 'h' }, []);
        };
        PACFileTransferUI::_build_auth($o2);
    }
    is($o2->{manager}, undef,
        'a window closed during the chain stops _build_auth');
};

subtest '_on_close: Closing... first, teardown deferred (MINOR-6)' => sub {
    # The teardown can block for seconds (shutdown waits for the child),
    # so _on_close paints 'Closing...' and greys the controls
    # synchronously, then defers cancel/shutdown/destroy into a Glib idle
    # callback - GTK gets a main-loop iteration to paint the frame first.
    my (@msgs, @idle, @destroyed);
    my $answer = 0;
    local *PACFileTransferUI::_show_confirm = sub {
        my ($self, $msg) = @_;
        push @msgs, $msg;
        return $answer;
    };
    local *PACFileTransferUI::_update_controls = sub { };
    local *PACFileTransferUI::_destroy = sub {
        my ($self) = @_;
        $self->{destroyed} = 1;
        push @destroyed, 1;
    };
    local *Glib::Idle::add = sub { push @idle, $_[1]; return 1; };
    my $mk = sub {
        my (%over) = @_;
        return bless {
            gui             => { lbl_status => FakeLabel->new() },
            log             => [],
            destroyed       => 0,
            closing         => 0,
            paused          => 0,
            active          => 0,
            queued          => 0,
            remote_inflight => 0,
            # MINOR-3 (C5 review): _on_close counts an fs-op batch as busy -
            # the stub must carry the state it reads.
            fsop_inflight   => 0,
            fsop_queue      => [],
            manager         => bless({ calls => [], phase => 'ready' },
                                     'FakeMgr'),
            %over,
        }, 'PACFileTransferUI';
    };

    # Nothing running: no dialog, Closing... painted, teardown deferred.
    my $o = $mk->();
    is(PACFileTransferUI::_on_close($o), 1, 'close always returns 1');
    is($o->{closing}, 1, 'the closing flag is raised synchronously');
    is($o->{gui}{lbl_status}{text}, 'Closing...',
        'the status acknowledges the close before the teardown');
    is(scalar @msgs, 0, 'an idle window needs no confirmation');
    is_deeply($o->{manager}{calls}, [],
        'shutdown is NOT called synchronously - it would freeze the paint');
    is(scalar @idle, 1, 'the teardown waits for a Glib idle callback');
    my $rc = $idle[0]->();
    is($rc, 0, 'the idle callback disarms itself (one-shot)');
    is_deeply($o->{manager}{calls}, ['shutdown'],
        'the deferred teardown shuts the manager down');
    is(scalar @destroyed, 1, 'the deferred teardown destroys the window');
    is($o->{destroyed}, 1, 'the window ends up destroyed');

    # A running transfer: confirm first, then cancel-before-shutdown.
    @msgs = (); @idle = (); @destroyed = ();
    $answer = 1;
    my $o2 = $mk->(active => 1);
    PACFileTransferUI::_on_close($o2);
    is(scalar @msgs, 1, 'a busy window asks for confirmation');
    like($msgs[0], qr/Cancel it and close/,
        'the confirmation mentions cancelling the transfer');
    is_deeply($o2->{manager}{calls}, [],
        'nothing is torn down before the idle callback runs');
    is($o2->{gui}{lbl_status}{text}, 'Closing...',
        'the busy path paints Closing... too');
    $idle[0]->();
    is_deeply($o2->{manager}{calls}, ['cancel', 'shutdown'],
        'the deferred teardown cancels before shutting down');

    # An fs-op batch counts as busy too (MINOR-3): the same confirm wording
    # and cancel-before-shutdown - no silent drop of a draining queue.
    @msgs = (); @idle = (); @destroyed = ();
    $answer = 1;
    my $o2b = $mk->(fsop_inflight => 1,
                    fsop_queue    => [ { op => 'rm', path => '/r/f2' } ]);
    PACFileTransferUI::_on_close($o2b);
    is(scalar @msgs, 1, 'an in-flight fs-op batch asks for confirmation');
    like($msgs[0], qr/Cancel it and close/,
        'the cancelling wording is reused (no separate fs-op text)');
    $idle[0]->();
    is_deeply($o2b->{manager}{calls}, ['cancel', 'shutdown'],
        'the deferred teardown cancels the batch before shutting down');

    # Refusing the confirmation changes nothing at all.
    @msgs = (); @idle = (); @destroyed = ();
    $answer = 0;
    my $o3 = $mk->(active => 1);
    is(PACFileTransferUI::_on_close($o3), 1, 'a refused close still returns 1');
    is($o3->{closing}, 0, 'a refused close leaves the window open');
    is(scalar @idle, 0, 'a refused close defers nothing');
    is_deeply($o3->{manager}{calls}, [], 'a refused close tears nothing down');
    is($o3->{gui}{lbl_status}{text}, '',
        'a refused close changes no status');

    # A listing accepted while the session settles: the connection
    # wording, and no cancel (nothing is transferring).
    @msgs = (); @idle = (); @destroyed = ();
    $answer = 1;
    my $o4 = $mk->(remote_inflight => 1,
                   manager => bless { calls => [], phase => 'connecting' },
                              'FakeMgr');
    PACFileTransferUI::_on_close($o4);
    is(scalar @msgs, 1, 'an inflight listing asks for confirmation');
    like($msgs[0], qr/A connection is being established/,
        'the settling wording is used while the session connects');
    $idle[0]->();
    is_deeply($o4->{manager}{calls}, ['shutdown'],
        'the listing path cancels nothing, only shuts down');

    # The same listing after the session settled: the listing wording.
    @msgs = (); @idle = (); @destroyed = ();
    my $o4b = $mk->(remote_inflight => 1);
    PACFileTransferUI::_on_close($o4b);
    like($msgs[0], qr/A directory listing is in progress/,
        'the listing wording is used once the session is up');

    # A second close while closing is a no-op (the pump stops on the same
    # flag; the deferred callback stays the only teardown path).
    @msgs = (); @idle = (); @destroyed = ();
    my $o5 = $mk->();
    PACFileTransferUI::_on_close($o5);
    my $idle_after_first = scalar @idle;
    is(PACFileTransferUI::_on_close($o5), 1, 'a second close still returns 1');
    is(scalar @idle, $idle_after_first, 'a second close defers nothing');
    is(scalar @msgs, 0, 'a second close asks nothing');
};

subtest 'shutdown_all wins the race: the deferred teardown no-ops (MINOR-6)' => sub {
    # The deferral must be safe against an external teardown (WM destroy,
    # shutdown_all): _destroy is idempotent and nulls the manager, so the
    # idle callback finds nothing to shut down and simply disarms.  The
    # REAL _destroy runs here - the stub would hide the idempotency.
    my @idle;
    local *PACFileTransferUI::_update_controls = sub { };
    local *Glib::Idle::add = sub { push @idle, $_[1]; return 1; };
    my $o = bless {
        gui             => { lbl_status => FakeLabel->new() },
        log             => [],
        destroyed       => 0,
        closing         => 0,
        paused          => 0,
        active          => 0,
        queued          => 0,
        remote_inflight => 0,
        # MINOR-3 (C5 review): _on_close reads the fs-op state for its
        # busy check - the direct bless must carry it too.
        fsop_inflight   => 0,
        fsop_queue      => [],
        uuid            => 'race-1',
        manager         => bless({ calls => [], phase => 'ready' },
                                 'FakeMgr'),
    }, 'PACFileTransferUI';
    my $mgr = $o->{manager};
    PACFileTransferUI::_on_close($o);
    my $cb = $idle[0];
    ok($cb, 'the close deferred its teardown');
    # shutdown_all (or an external WM destroy) tears the window down first.
    PACFileTransferUI::_destroy($o);
    is($o->{destroyed}, 1, 'the real teardown destroys the window');
    is_deeply($mgr->{calls}, ['shutdown'],
        'the real teardown shuts the manager down exactly once');
    is($o->{manager}, undef, 'the real teardown nulls the manager');
    is($cb->(), 0, 'the racing idle callback still disarms');
    is_deeply($mgr->{calls}, ['shutdown'],
        'the racing callback does NOT shut the manager down a second time');
};

subtest 'C21 accelerators: _on_key_press routes Escape and F5' => sub {
    # The window's key-press-event handler delegates to the named
    # _on_key_press; Escape rides _on_close (so the busy-window
    # confirmation still applies), F5 rides both panel refreshes and is
    # inert once the teardown owns the exit.
    my @calls;
    local *PACFileTransferUI::_on_close       = sub { push @calls, 'close'; 1 };
    local *PACFileTransferUI::_local_refresh  = sub { push @calls, 'local' };
    local *PACFileTransferUI::_remote_refresh = sub { push @calls, 'remote' };
    my $mk_ev = sub { return bless { kv => $_[0] }, 'FakeKey'; };
    my $o = bless { closing => 0, destroyed => 0 }, 'PACFileTransferUI';

    is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65307)), 1,
        'Escape is consumed');
    is_deeply(\@calls, ['close'], 'Escape routes through _on_close');

    @calls = ();
    is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65474)), 1,
        'F5 is consumed');
    is_deeply(\@calls, ['local', 'remote'],
        'F5 refreshes the local panel then forces the remote re-list');

    @calls = ();
    is(PACFileTransferUI::_on_key_press($o, $mk_ev->(97)), 0,
        'an unrelated key propagates');
    is_deeply(\@calls, [], 'an unrelated key does nothing');

    # A closing/destroyed window ignores F5 (the teardown owns the exit).
    @calls = ();
    $o->{closing} = 1;
    is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65474)), 0,
        'F5 is inert while closing');
    is_deeply(\@calls, [], 'a closing window refreshes nothing');
    $o->{closing} = 0;
    $o->{destroyed} = 1;
    is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65474)), 0,
        'F5 is inert while destroyed');
    $o->{destroyed} = 0;

    # Escape stays consumed even mid-close: the real _on_close stops on
    # the closing flag, the accelerator itself never blocks the event.
    @calls = ();
    is(PACFileTransferUI::_on_key_press($o, $mk_ev->(65307)), 1,
        'Escape is consumed again');
    is_deeply(\@calls, ['close'], 'the second Escape still rides _on_close');
};

subtest 'C21 _remote_refresh: the shared forced re-list helper' => sub {
    # The Refresh button and F5 share this helper; it mirrors the old
    # inline handler exactly: skip while inflight, clear the fatal block,
    # re-issue the CURRENT directory forcibly (the recovery path after a
    # fatal, plan 2 p.9/p.15).
    my @browse;
    local *PACFileTransferUI::_maybe_browse = sub {
        my ($self, $forced) = @_;
        push @browse, $forced;
    };
    my $mk = sub {
        my (%over) = @_;
        return bless {
            remote_inflight => 0,
            remote_blocked  => 0,
            remote_path     => undef,
            remote_desired  => undef,
            ui_dirty        => 0,
            %over,
        }, 'PACFileTransferUI';
    };

    my $o = $mk->();
    PACFileTransferUI::_remote_refresh($o);
    is($o->{remote_blocked}, 0, 'the fatal block is cleared');
    is($o->{remote_desired}, '/', 'an unset path falls back to /');
    is($o->{ui_dirty}, 1, 'the refresh marks the controls dirty');
    is_deeply(\@browse, [1], 'the re-list is forced');

    @browse = ();
    my $o2 = $mk->(remote_inflight => 1, remote_path => '/data',
                   remote_desired => '/data');
    PACFileTransferUI::_remote_refresh($o2);
    is_deeply(\@browse, [], 'an inflight listing is not re-issued');
    is($o2->{ui_dirty}, 0, 'the inflight guard leaves the state untouched');

    @browse = ();
    my $o3 = $mk->(remote_blocked => 1, remote_path => '/data/sub');
    PACFileTransferUI::_remote_refresh($o3);
    is($o3->{remote_blocked}, 0, 'the block clears on a manual refresh');
    is($o3->{remote_desired}, '/data/sub',
        'the CURRENT directory is re-issued (recovery after a fatal)');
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
# Minimal transfer-manager stand-in for the _maybe_browse/_tick/_on_close and
# the C5 fs-op tests: records the browse_ls and fs_op calls and the lifecycle
# calls, never touches a session.  rc => 0 simulates a rejection, die => 1 a
# thrown exception; fsop_rc/fsop_die shape the fs_op answer;
# events/pump_rc/phase feed the pump-shaped tests.
# ---------------------------------------------------------------------------
package FakeMgr;

sub browse_ls {
    my ($self, $path) = @_;
    push @{ $self->{calls} }, $path;
    die "stub browse_ls failure\n" if $self->{die};
    return $self->{rc} // 1;
}
sub fs_op {
    my ($self, %args) = @_;
    push @{ $self->{fsop_calls} }, { %args };
    die "stub fs_op failure\n" if $self->{fsop_die};
    return $self->{fsop_rc} // 1;
}
sub cancel       { push @{ $_[0]{calls} }, 'cancel'; }
sub shutdown     { push @{ $_[0]{calls} }, 'shutdown'; }
sub phase        { return $_[0]{phase} // ''; }
sub pump         { return $_[0]{pump_rc} // 1; }
sub drain_events { return $_[0]{events} // []; }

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
# Minimal Entry stand-in for the C3 path-bar tests: records the last text
# (set_text) and serves it back (get_text) - the revert logic reads the bar
# text to decide whether a newer user edit must survive.
# ---------------------------------------------------------------------------
package FakeEntry;

sub new { my ($class, $text) = @_; return bless { text => $text // '' }, $class; }
sub set_text         { $_[0]{text}    = $_[1]; }
sub get_text         { return $_[0]{text}; }
sub set_tooltip_text { $_[0]{tooltip} = $_[1]; }

# ---------------------------------------------------------------------------
# Minimal ListStore stand-in for the ls_done commit test: rows are plain
# hashrefs filled by set($it, col => value, ...).
# ---------------------------------------------------------------------------
package FakeStore;

sub new    { return bless { rows => [] }, $_[0]; }
sub clear  { $_[0]{rows} = []; }
sub append { push @{ $_[0]{rows} }, {}; return scalar @{ $_[0]{rows} } - 1; }
sub set    { my ($s, $it, @cols) = @_; %{ $s->{rows}[$it] } = @cols; }

# ---------------------------------------------------------------------------
# Minimal show/hide stand-in (the scrolled-window swap of _fill_store) and a
# window stand-in whose get_focus serves the focused widget (the C3 Escape
# guard reads it).
# ---------------------------------------------------------------------------
package FakeVis;

sub new  { my ($class, $shown) = @_;
           return bless { shown => (defined $shown ? $shown : 1) }, $class; }
sub show { $_[0]{shown} = 1; }
sub hide { $_[0]{shown} = 0; }

package FakeWin;

sub new       { my ($class, $focus) = @_; return bless { focus => $focus }, $class; }
sub get_focus { return $_[0]{focus}; }

# ---------------------------------------------------------------------------
# Minimal progress-bar stand-in for the stub windows: records the last
# set_fraction/set_text (the fatal and 'cancelled' branches reset both).
# ---------------------------------------------------------------------------
package FakeProgress;

sub new { my ($class) = @_; return bless { fraction => 0, text => '' }, $class; }
sub set_fraction { $_[0]{fraction} = $_[1]; }
sub set_text     { $_[0]{text}     = $_[1]; }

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

# ---------------------------------------------------------------------------
# Minimal control stand-in for the _update_controls tests: records the last
# sensitivity and tooltip.  Stands in for every GtkButton/GtkTreeView/
# GtkCheckButton the control pass touches.  sensitive => -1 is the
# "never touched" sentinel, so a pin of 0/1 means set_sensitive really ran.
# ---------------------------------------------------------------------------
package FakeCtl;

sub new { my ($class) = @_; return bless { sensitive => -1, tooltip => '' }, $class; }
sub set_sensitive    { $_[0]{sensitive} = $_[1]; }
sub set_tooltip_text { $_[0]{tooltip} = $_[1]; }
# C3: the Escape guard pulls the focus out of a path bar onto the panel's
# tree - records that grab_focus ran.
sub grab_focus       { $_[0]{grabbed} = 1; }

# ---------------------------------------------------------------------------
# Minimal key-press event stand-in for the _on_key_press tests: only the
# keyval matters (the handler never touches the event otherwise).
# ---------------------------------------------------------------------------
package FakeKey;

sub keyval { return $_[0]{kv} }

# ---------------------------------------------------------------------------
# Minimal TreeView/selection/model stand-ins for the C5 context-menu tests:
# get_path_at_pos serves the configured hit path (undef = an empty area),
# the selection records its unselect/select ops, and the model serves the
# row values the sensitivity rules read (columns 1/3/4 = name/type/is_dir).
# ---------------------------------------------------------------------------
package FakeModel;

# BEGIN-time: the named subs below are hoisted at compile time, but the
# subtests run long before the interpreter reaches this file end - a plain
# runtime 'my %COL = (...)' would still be EMPTY when they call get_value
# (2027-01-02: every model-derived name came out undef).
my %COL;
BEGIN { %COL = (1 => 'name', 3 => 'type', 4 => 'is_dir'); }

sub new       { my ($class, %rows) = @_; return bless { rows => \%rows }, $class; }
sub get_iter  { my ($s, $p) = @_; return exists $s->{rows}{$p} ? $p : undef; }
sub get_value { my ($s, $p, $col) = @_; return $s->{rows}{$p}{ $COL{$col} // '' }; }

package FakeSel;

sub new {
    my ($class, @paths) = @_;
    return bless { paths => [@paths], ops => [] }, $class;
}
sub get_selected_rows { my $s = shift; return ([ @{ $s->{paths} } ], $s->{model}); }
sub unselect_all { my $s = shift; push @{ $s->{ops} }, 'unselect'; $s->{paths} = []; }
sub select_path  {
    my ($s, $p) = @_;
    push @{ $s->{ops} }, "select:$p";
    push @{ $s->{paths} }, $p;
}

package FakeTree;

# rows: path-string => { name, type, is_dir }; sel: initially selected paths;
# hit: the path get_path_at_pos serves (undef = an empty area).
sub new {
    my ($class, %a) = @_;
    my $sel = FakeSel->new();
    $sel->{model} = FakeModel->new(%{ $a{rows} // {} });
    $sel->{paths} = [ @{ $a{sel} // [] } ];
    return bless { hit => $a{hit}, sel => $sel }, $class;
}
sub get_path_at_pos { return $_[0]{hit}; }
sub get_selection   { return $_[0]{sel}; }

# ---------------------------------------------------------------------------
# Minimal event stand-in for the context-menu tests (button/x/y only).
# ---------------------------------------------------------------------------
package FakeEvent;

sub new {
    my ($class, %a) = @_;
    return bless { button => $a{button} // 3, x => $a{x} // 0, y => $a{y} // 0 },
                 $class;
}
sub button { return $_[0]{button}; }
sub x      { return $_[0]{x}; }
sub y      { return $_[0]{y}; }
