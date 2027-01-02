package PACFileTransferUI;

###############################################################################
# This file is part of AsbruX Connection Manager
#
# Copyright (C) 2026 Artem Naumov <simper@outlook.com>
#
# AsbruX Connection Manager is free software: you can redistribute it and/or
# modify it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# AsbruX Connection Manager is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License version 3
# along with AsbruX Connection Manager.
# If not, see <http://www.gnu.org/licenses/gpl-3.0.html>.
###############################################################################

# F4 commit 2: the GTK layer of the SSH file-transfer window (two panels).
# It drives the headless state machine of PACFileTransfer.pm from a
# Glib::Timeout pump and owns every widget, signal and dialog.
#
# DESIGN RULES (owner decisions recorded in TODO.md, F4 section):
#   * Everything is built programmatically - no Glade file, no new CPAN
#     dependency.  Gtk3 is loaded WITHOUT '-init': PACUtils/PACMain already
#     ran gtk_init (exactly like PACImportWizard.pm), so no widget is created
#     at load time and the headless logic test can load the whole module.
#   * The window NEVER calls ->run() on itself and never builds a
#     Gtk3::Dialog/Gtk3::MessageDialog directly: modal feedback goes through
#     PACUtils::_wMessage/_wConfirm only (lesson B9 - no string response ids
#     in Gtk3::Dialog).  'while (Gtk3::events_pending)' busy loops are
#     forbidden; deferred work uses Glib::Timeout.
#   * Secrets (passwords, passphrases) never reach the log, a window title,
#     an event payload or STDERR; they live only in the manager's auth hash
#     and are wiped on close.  The live config is never mutated (the single
#     exception is the idempotent PACCryptStore::decrypt_defaults call).
#   * The pump callback never dies outward: every fallible step is wrapped in
#     eval and the timeout source is removed (return 0) if pump() throws, so
#     a broken session cannot spin a dialog in an infinite loop.
#   * The remote panel is a REAL browser (owner decision 2026-12-30): it
#     starts at '/', navigates via Up/Refresh/double-click and re-lists on
#     demand.  Navigation is deferred while a transfer is active (FIFO), the
#     overwrite flag is snapshotted per click, and a changed host key is
#     always refused (known_hosts is never edited).

use strict;
use warnings;
use utf8;

use Storable qw(dclone);
use Scalar::Util qw(reftype);
use Gtk3;
use Glib;
use PACUtils;
use PACIcons;
use PACCryptStore;
use PACFileTransfer;

# uuid => PACFileTransferUI object.  The single module-level state: it lets
# the menu reuse an already-open window and lets _quitProgram shut every
# window down without keeping a separate list.
our %WINDOWS;

# request_failed codes that are PLANNED refusals (the user can act on one):
# they ride in a single batched list window.  Fatal codes are handled by the
# 'fatal' event instead (one error window, remote navigation blocked until
# an explicit Refresh).
our @PLAN_ERROR_CODES = qw(
    remote_base_missing remote_ls_failed bad_local_path bad_local_target
    bad_remote_base bad_direction path_not_found special_file broken_symlink
);

# ---------------------------------------------------------------------------
# Pure helpers (headless-testable; no Gtk3 object is created here)
# ---------------------------------------------------------------------------

# Strip trailing '/' except for the root itself.  undef stays undef.
sub remote_norm {
    my ($path) = @_;
    return undef unless defined $path;
    $path =~ s{/+\z}{};
    return $path eq '' ? '/' : $path;
}

# Join a child name onto a directory.  The SAME helper serves local and
# remote paths (both are POSIX absolute here); '/' yields "/$name".
sub remote_child {
    my ($dir, $name) = @_;
    my $n = remote_norm($dir);
    return "/$name" if !defined $n || $n eq '/';
    return "$n/$name";
}

# One level up.  '/a' and '/' both give '/'; '/a/b' gives '/a'.
sub remote_parent {
    my ($path) = @_;
    my $n = remote_norm($path);
    return '/' unless defined $n;
    return '/' if $n eq '/';
    my $i = rindex($n, '/');
    return '/' if $i <= 0;
    return substr($n, 0, $i);
}

# Human-readable size.  undef/non-numeric => ''; below 1 KiB => '%d B', then
# one decimal KB/MB/GB/TB (the units are never translated).
sub format_size {
    my ($bytes) = @_;
    return '' unless defined $bytes && !ref $bytes && $bytes =~ /\A[+-]?\d+(?:\.\d+)?\z/;
    my $v = $bytes + 0;
    if ($v < 1024) {
        return sprintf('%d B', $v);
    }
    my @units = ('KB', 'MB', 'GB', 'TB');
    my $u = 0;
    # After k divisions the unit is units[k-1]; the guard lets u reach 4 so
    # TB is displayable (values beyond TB clamp at 1024.0 TB).
    while ($v >= 1024 && $u < scalar(@units)) {
        $v /= 1024;
        $u++;
    }
    return sprintf('%.1f %s', $v, $units[$u - 1]);
}

# Folders first, then everything else keeping its input order (Perl's sort is
# stable); within a group, case-insensitive by name with a byte-wise
# tie-break.  The input array is never mutated.
sub sort_entries {
    my ($entries) = @_;
    return [] unless ref $entries eq 'ARRAY';
    my @sorted = sort {
        my $da = ((($a->{type}) // '') eq 'dir') ? 0 : 1;
        my $db = ((($b->{type}) // '') eq 'dir') ? 0 : 1;
        $da <=> $db
            or lc(($a->{name}) // '') cmp lc(($b->{name}) // '')
            or (($a->{name}) // '') cmp (($b->{name}) // '');
    } @$entries;
    return \@sorted;
}

# Icon name (a themed string column, not a loaded pixbuf) for an entry type.
sub _icon_for_type {
    my ($type) = @_;
    $type = $type // '';
    return 'folder'                if $type eq 'dir';
    return 'emblem-symbolic-link' if $type eq 'symlink';
    return 'dialog-warning'       if $type eq 'special';
    return 'text-x-generic';
}

# List one local directory.  Returns {ok=>1, entries=>[...]} (already sorted
# by sort_entries) or {ok=>0, error=>'not_found'|'not_dir'|'no_access'|
# 'bad_path'}.  A symlink to a directory gets is_dir=>1 (stat resolves it);
# its size is the lstat size (the target length, like 'ls -l').  Broken
# symlinks and special files are listed but never navigated into.
sub local_list {
    my ($path) = @_;
    return { ok => 0, error => 'bad_path' } unless defined $path && $path ne '';
    return { ok => 0, error => 'bad_path' } unless substr($path, 0, 1) eq '/';
    return { ok => 0, error => 'bad_path' } if $path =~ /[\x00-\x1f\x7f]/;

    my $dh;
    unless (opendir($dh, $path)) {
        # Capture errno first: nothing below may overwrite it (PACRdpRedir
        # lesson).  %! maps errno names to their numeric values.
        my $err = $! + 0;
        return { ok => 0, error => 'not_found' } if $err == $!{ENOENT};
        return { ok => 0, error => 'not_dir' }   if $err == $!{ENOTDIR};
        return { ok => 0, error => 'no_access' } if $err == $!{EACCES} || $err == $!{EPERM};
        return { ok => 0, error => 'bad_path' };
    }

    my @entries;
    while (my $name = readdir($dh)) {
        next if $name eq '.' || $name eq '..';
        my $full = remote_child($path, $name);
        my @lst = lstat($full);
        next unless @lst;    # vanished between readdir and lstat: skip it

        my $type;
        my $is_dir = 0;
        if (-d _) {
            $type = 'dir';
            $is_dir = 1;
        } elsif (-l _) {
            $type = 'symlink';
            my @ts = stat($full);
            $is_dir = (@ts && -d _) ? 1 : 0;
        } elsif (-f _) {
            $type = 'file';
        } else {
            $type = 'special';
        }
        push @entries, { name => $name, type => $type, size => $lst[7], is_dir => $is_dir };
    }
    closedir($dh);

    return { ok => 1, entries => sort_entries(\@entries) };
}

# Shared path guard for the local FS operation helpers below: the SAME
# convention as local_list() - defined, non-empty, absolute POSIX path, no
# control characters.  Returns 1 when the path may be used, 0 for 'bad_path'.
sub _local_path_ok {
    my ($path) = @_;
    return 0 unless defined $path && $path ne '';
    return 0 unless substr($path, 0, 1) eq '/';
    return 0 if $path =~ /[\x00-\x1f\x7f]/;
    return 1;
}

# Create ONE local directory (the local panel's "Create directory" action).
# Returns {ok=>1} or {ok=>0, error=>'bad_path'|'exists'|'error'} - CODED
# results only, no rendering (C5 maps the codes to msgids).  A dangling
# symlink counts as existing too (-l, not just -e): the name is taken as
# much as for a real file, and mkdir over a link would fail anyway.
sub local_mkdir {
    my ($path) = @_;
    return { ok => 0, error => 'bad_path' } unless _local_path_ok($path);
    return { ok => 0, error => 'exists' } if -e $path || -l $path;
    my $ok = mkdir($path);
    if (!$ok) {
        # Capture errno first (PACRdpRedir lesson): EEXIST is the race where
        # the name appeared between the precheck and the mkdir - same coded
        # result as the precheck.
        my $err = $! + 0;
        return { ok => 0, error => 'exists' } if $err == $!{EEXIST};
        return { ok => 0, error => 'error' };
    }
    return { ok => 1 };
}

# Rename ONE local entry (the local panel's "Rename" action).  $target is
# the NEW PATH of $path, not a directory.  Returns {ok=>1} or
# {ok=>0, error=>'bad_path'|'exists'|'error'}.  The target-name precheck is
# MANDATORY, not an optimisation: POSIX rename() overwrites an existing
# EMPTY directory, so a collision must be caught BEFORE the call (-e OR -l:
# a dangling symlink occupies the name just like a real file).  Any other
# failure (missing source, permissions, ...) is the generic 'error'.
# Known limitation (C4 NIT-3, kept): the precheck leaves a TOCTOU window -
# a name taken at $target after the check can be silently overwritten,
# because neither POSIX rename() nor sftp exposes an atomic no-replace
# variant on every platform.
sub local_rename {
    my ($path, $target) = @_;
    return { ok => 0, error => 'bad_path' }
        unless _local_path_ok($path) && _local_path_ok($target);
    return { ok => 0, error => 'exists' } if -e $target || -l $target;
    my $ok = rename($path, $target);
    return { ok => 1 } if $ok;
    return { ok => 0, error => 'error' };
}

# Delete ONE local entry (the local panel's "Delete" action).  Returns
# {ok=>1} or {ok=>0, error=>'bad_path'|'not_empty'|'error'}.  A symlink is
# UNLINKED (the link itself - its target is never followed, dangling or
# not); a directory is removed with rmdir, which only ever succeeds on an
# EMPTY directory and never recurses; a non-empty directory is refused with
# 'not_empty' (ENOTEMPTY from rmdir, mapped without any recursion attempt).
# Anything else that fails (missing entry, permissions, ...) is 'error'.
sub local_delete {
    my ($path) = @_;
    return { ok => 0, error => 'bad_path' } unless _local_path_ok($path);
    my $ok;
    if (-l $path) {
        # Symlink first: -l before -d, so a link to a directory removes the
        # LINK, never the directory it points at.
        $ok = unlink($path);
    } elsif (-d $path) {
        $ok = rmdir($path);
        if (!$ok) {
            my $err = $! + 0;
            return { ok => 0, error => 'not_empty' } if $err == $!{ENOTEMPTY};
            return { ok => 0, error => 'error' };
        }
    } else {
        # Regular file (or socket/FIFO - unlink removes the name only).
        $ok = unlink($path);
    }
    return { ok => 1 } if $ok;
    return { ok => 0, error => 'error' };
}

# Build the enqueue job list for one Upload/Download click.  Returns
# (\@jobs, \@rejected).  Upload: one job per selected item (the core's local
# walk accepts a file OR a folder root).  Download (TODO MAJOR-1/C11): per
# row - every selected FOLDER becomes one job; the selected files (and
# symlinks) of the current directory are grouped into ONE explicit-file job
# (remote_base = current dir, files = names) that the core plans with
# directory-scan semantics.  A missing remote_base/local_target rejects
# everything.
sub plan_requests {
    my ($direction, $overwrite, $remote_path, $local_cwd, $selected) = @_;
    $direction = $direction // '';
    $selected  = [] unless ref $selected eq 'ARRAY';
    my $ow         = $overwrite ? 1 : 0;
    my $has_base   = (defined $remote_path && $remote_path ne '') ? 1 : 0;
    my $has_target = (defined $local_cwd && $local_cwd ne '') ? 1 : 0;

    if ($direction eq 'upload') {
        if (!$has_base) {
            return ([], [ map { ($_->{name}) // '' } @$selected ]);
        }
        my @jobs = map {
            {
                direction   => 'upload',
                remote_base => $remote_path,
                local_root  => remote_child($local_cwd, ($_->{name}) // ''),
                overwrite   => $ow,
            }
        } @$selected;
        return (\@jobs, []);
    }

    if ($direction eq 'download') {
        if (!$has_base || !$has_target) {
            return ([], [ map { ($_->{name}) // '' } @$selected ]);
        }
        my (@jobs, @files);
        for my $e (@$selected) {
            if ((($e->{type}) // '') eq 'dir') {
                push @jobs, {
                    direction    => 'download',
                    remote_base  => remote_child($remote_path, ($e->{name}) // ''),
                    local_target => $local_cwd,
                    overwrite    => $ow,
                };
            } else {
                # Files and symlinks: rows all live in the current remote
                # directory, so one grouped explicit-file job covers them.
                push @files, ($e->{name}) // '';
            }
        }
        push @jobs, {
            direction    => 'download',
            remote_base  => $remote_path,
            local_target => $local_cwd,
            overwrite    => $ow,
            files        => \@files,
        } if @files;
        return (\@jobs, []);
    }

    # Unknown direction: reject everything rather than guess.
    return ([], [ map { ($_->{name}) // '' } @$selected ]);
}

# Count the printf-style conversions in a msgid.  Only %s/%d occur in this
# module (%% would be a literal percent and is not a conversion); flags, a
# field width and a precision are tolerated so the count matches what
# sprintf would consume.  Used to feed sprintf EXACTLY the right number of
# arguments: passing too few or too many both raise warnings under
# `use warnings` ("Use of uninitialized value" / "Redundant argument"), so
# the argument list is padded or trimmed to this count.
# NOTE: plan §1.1.9 said "pad args to 2"; that emits "Redundant argument"
# warnings for every msgid with fewer than 2 conversions and contradicts the
# plan's own test (empty args must not warn).  Corrected here - see TODO.md.
sub _count_spec {
    my ($text) = @_;
    return 0 unless defined $text;
    my $n = 0;
    $n++ while $text =~ /%(?!%)[-+ #0]*[0-9]*(?:\.[0-9]+)?[a-zA-Z]/g;
    return $n;
}

# Map a coded manager payload ({code, args}) to a localized, user-visible
# string.  One if/elsif branch per code with a LITERAL _t() msgid so
# xgettext extracts every string (the pattern of PACUtils::_importWarningText
# and the reason t/lib/test_import_warning_mapping.pl can pin the mapping).
# args is normalised to a list (refs become '[...]', undef becomes ''), then
# fed to sprintf with exactly _count_spec($text) arguments.  Unknown codes
# fall back to a generic message that still names the code.
sub event_text {
    my ($code, $args) = @_;
    $code = $code // '';
    my @a = (ref($args) // '') eq 'ARRAY' ? @$args : ();
    my @mapped = map { ref($_) ? '[...]' : ( defined($_) ? $_ : '' ) } @a;

    my $text;
    if    ($code eq 'malformed_line')    { $text = _t('Unrecognized line in the remote listing: %s'); }
    elsif ($code eq 'bad_local_path')   { $text = _t('Invalid local path: %s'); }
    elsif ($code eq 'path_not_found')   { $text = _t('Path not found: %s'); }
    elsif ($code eq 'broken_symlink')   { $text = _t('Broken symbolic link skipped: %s'); }
    elsif ($code eq 'special_file')     { $text = _t('Special file skipped: %s'); }
    elsif ($code eq 'unreadable_dir')   { $text = _t('Directory could not be read: %s'); }
    elsif ($code eq 'depth_cap')        { $text = _t('Too deeply nested, skipped: %s (limit %s)'); }
    elsif ($code eq 'dir_loop')         { $text = _t('Directory loop detected, skipped: %s'); }
    elsif ($code eq 'symlink_loop')     { $text = _t('Symbolic link loop detected, skipped: %s'); }
    elsif ($code eq 'remote_ls_failed') { $text = _t('Could not list remote directory %s: %s'); }
    elsif ($code eq 'remote_not_a_dir') { $text = _t('Remote path %s is not a directory (%s), skipped'); }
    elsif ($code eq 'bad_local_target') { $text = _t('Local target is not a directory: %s'); }
    elsif ($code eq 'bad_entries')      { $text = _t('Internal error: the transfer plan has no entries'); }
    elsif ($code eq 'bad_files')        { $text = _t('Internal error: the file selection is malformed'); }
    elsif ($code eq 'not_a_file')       { $text = _t('Not a file, skipped: %s'); }
    elsif ($code eq 'remote_base_missing') { $text = _t('Remote directory does not exist: %s'); }
    elsif ($code eq 'bad_remote_base')  { $text = _t('Invalid remote path: %s'); }
    elsif ($code eq 'bad_direction')    { $text = _t('Invalid transfer direction: %s'); }
    elsif ($code eq 'bad_ls_cb')        { $text = _t('Internal error: no directory listing callback'); }
    elsif ($code eq 'unquotable_path')  { $text = _t('The path cannot be quoted for SFTP: %s'); }
    elsif ($code eq 'mkdir_local_failed') { $text = _t('Could not create the local directory %s: %s'); }
    elsif ($code eq 'mkdir_failed')     { $text = _t('Could not create the remote directory: %s'); }
    elsif ($code eq 'transfer_failed')  { $text = _t('Transfer failed: %s'); }
    elsif ($code eq 'browse_busy')      { $text = _t('The connection is busy, try again later'); }
    elsif ($code eq 'manager_shutdown') { $text = _t('The transfer session is already closed'); }
    elsif ($code eq 'not_found')        { $text = _t('Directory not found'); }
    # C5 fsop codes: the operation results (the local FS helpers map their
    # coded results to the SAME msgids) and the synchronous refusals of
    # fs_op.  The error/cancelled branches below are fsop-only now: the
    # ls_failed error/cancelled texts are built inline in _apply_event.
    elsif ($code eq 'exists')           { $text = _t('A file or directory with that name already exists.'); }
    elsif ($code eq 'not_empty')        { $text = _t('Cannot delete a non-empty directory.'); }
    elsif ($code eq 'bad_op')           { $text = _t('Unsupported operation: %s'); }
    elsif ($code eq 'fsop_busy')        { $text = _t('The connection is busy, try again later'); }
    elsif ($code eq 'error')            { $text = _t('File operation failed: %s'); }
    elsif ($code eq 'cancelled')        { $text = _t('Operation cancelled'); }
    elsif ($code eq 'hostkey_changed')  { $text = _t('The host key has changed (%s) - connection refused. known_hosts was not modified.'); }
    elsif ($code eq 'hostkey_refused')  { $text = _t('The host key was refused: %s'); }
    elsif ($code eq 'conn_lost')        { $text = _t('Connection lost: %s'); }
    elsif ($code eq 'connect_lost')     { $text = _t('Connection could not be established: %s'); }
    elsif ($code eq 'dns_error')        { $text = _t('Could not resolve the host name: %s'); }
    elsif ($code eq 'auth_denied')      { $text = _t('Authentication failed: %s'); }
    elsif ($code eq 'no_passphrase')    { $text = _t('The private key needs a passphrase: %s'); }
    elsif ($code eq 'spawn_failed')     { $text = _t('Could not start sftp: %s'); }
    elsif ($code eq 'connect_timeout')  { $text = _t('Connection timed out (the connect limit was exceeded by %s seconds)'); }
    elsif ($code eq 'connect_failed')   { $text = _t('Connection failed'); }
    elsif ($code eq 'session_error')    { $text = _t('Session error'); }
    elsif ($code eq 'session_eof')      { $text = _t('The sftp session ended unexpectedly'); }
    elsif ($code eq 'session_exit')     { $text = _t('The sftp client exited unexpectedly'); }
    elsif ($code eq 'bad_auth_type')    { $text = _t('Unsupported authentication type: %s'); }
    elsif ($code eq 'bad_host')         { $text = _t('The connection has no valid host name'); }
    elsif ($code eq 'bad_user')         { $text = _t('The user name contains invalid characters'); }
    elsif ($code eq 'bad_port')         { $text = _t('Invalid port: %s'); }
    elsif ($code eq 'no_password')      { $text = _t('No password is saved for this connection'); }
    elsif ($code eq 'bad_key')          { $text = _t('The private key path contains invalid characters'); }
    elsif ($code eq 'bad_pass')         { $text = _t('The password contains invalid characters'); }
    elsif ($code eq 'bad_passphrase')   { $text = _t('The passphrase contains invalid characters'); }
    elsif ($code eq 'invalid_dest')     { $text = _t('Invalid destination for sftp'); }
    elsif ($code eq 'decrypt_failed')   { $text = _t('Could not decrypt the saved credentials for this connection'); }
    elsif ($code eq 'keepass_failed')   { $text = _t('Could not read the password from KeePassXC'); }
    elsif ($code eq 'no_connection')    { $text = _t('The connection no longer exists'); }
    elsif ($code eq 'unsafe_names_skipped') { $text = _t('Skipped remote entries with unsafe names: %s'); }
    else { return sprintf(_t('Unrecognized transfer message: %s'), $code); }

    # Feed sprintf exactly the number of conversions: pad missing args with
    # '' and drop surplus ones so neither "not enough" nor "redundant" warns.
    my $n = _count_spec($text);
    my @out;
    for my $i (0 .. $n - 1) {
        push @out, defined $mapped[$i] ? $mapped[$i] : '';
    }
    return sprintf($text, @out);
}

# Resolve the credentials for one connection into the \%auth hash that
# PACFileTransfer->new_transfer expects, WITHOUT mutating the live config.
# Everything happens on a dclone; the single deliberate touch of the live cfg
# is the idempotent PACCryptStore::decrypt_defaults() in the KeePass branch
# (same pattern as PACTerminal.pm:494).  Returns (\%auth, []) on success or
# (undef, [{code,args},...]) on failure - the codes are the ones event_text()
# knows.  Headless-testable: no widget, no dialog except the optional KeePass
# master-password prompt, which needs a real $parent_window (tests pass undef).
sub prepare_auth {
    my ($cfg, $uuid, $kpxc, $parent_window) = @_;

    # The connection may have been deleted/renamed between the menu click and
    # now (open_for re-checks the gate, but the config can still race).
    return (undef, [{ code => 'no_connection', args => [] }])
        unless ref $cfg eq 'HASH' && ref $$cfg{'environments'} eq 'HASH';
    my $env_live = $$cfg{'environments'}{ $uuid // '' };
    return (undef, [{ code => 'no_connection', args => [] }])
        unless ref $env_live eq 'HASH';

    # Private working copy: decrypt and substitute here, never in the live cfg.
    my $env           = dclone($env_live);
    my $defaults_copy = dclone($$cfg{'defaults'} // {});
    my $copy = { environments => { $uuid => $env }, defaults => $defaults_copy };
    $env->{'auth type'} //= 'userpass';   # _subst warns on an undef value

    # Decrypt the copy's secrets.  PACCryptStore keeps the encrypted value AND
    # its _crypt marker when a field fails to decrypt, so a surviving marker
    # means decryption failed: fail closed rather than hand resolve_auth a
    # ciphertext (the live cfg stays in its lazy, still-encrypted state).
    PACCryptStore::decrypt_env($copy, $uuid);
    if (PACCryptStore::has_markers($env)) {
        return (undef, [{ code => 'decrypt_failed', args => [] }]);
    }

    my $use_kp = (ref $$cfg{'defaults'} eq 'HASH'
                  && ref $$cfg{'defaults'}{'keepass'} eq 'HASH'
                  && $$cfg{'defaults'}{'keepass'}{'use_keepass'}) ? 1 : 0;

    # KeePass master-password setup.  decrypt_defaults() is idempotent and is
    # the only live-cfg write; hasKeePassField() only reads.
    if ($use_kp && defined $kpxc) {
        PACCryptStore::decrypt_defaults($cfg);
        if ($kpxc->hasKeePassField($cfg, $uuid)) {
            if (!$kpxc->hasMasterPassword()) {
                my $mp = $$cfg{'defaults'}{'keepass'}{'password'};
                if (defined $mp && $mp ne '') {
                    $kpxc->setMasterPassword($mp);
                }
                elsif (defined $parent_window) {
                    # Modal prompt; only before the pump starts and only with a
                    # real window (headless tests pass undef and must not block).
                    $kpxc->getMasterPassword($parent_window);
                }
                if (!$kpxc->hasMasterPassword()) {
                    return (undef, [{ code => 'keepass_failed', args => [] }]);
                }
            }
        }
    }

    # Remember the raw secret fields BEFORE substitution so the mask check
    # below can tell a KeePass mask from a real password.
    my %raw = map { $_ => $env->{$_} } ('pass', 'passphrase');

    # Substitute variables / commands / KeePass masks in the copy's fields.
    # asbru_conn=1 keeps _subst from opening <ASK>/<CMD> dialogs; <GV:...>
    # resolve against the cloned defaults; the mask is applied only because we
    # pass $kpxc explicitly (PACUtils.pm:4280-4292).
    for my $f ('ip', 'user', 'port', 'pass', 'passphrase',
               'public key', 'auth type', 'auth fallback') {
        my $v = $env->{$f};
        next unless defined $v && !ref $v && $v ne '';
        my $sub = _subst($v, $copy, $uuid, undef, 1, $kpxc);
        $env->{$f} = defined $sub ? $sub : '';
    }

    # Fail closed on unresolved KeePass masks: applyMask() returns '' silently
    # on failure, so an empty or still-masked secret must never reach
    # resolve_auth as a password/passphrase.
    for my $f ('pass', 'passphrase') {
        my $rawval = $raw{$f};
        next unless defined $rawval && $rawval ne '' && !ref $rawval;
        my $was_mask;
        if (defined $kpxc) {
            $was_mask = $kpxc->isKeePassMask($rawval) ? 1 : 0;
        } else {
            # No KeePass object: mirror PACKeePass::isKeePassMask's pattern so
            # a mask that cannot be resolved is still recognised.
            $was_mask = ($rawval =~ /<.\w+\|.+?>/ ? 1 : 0);
        }
        next unless $was_mask;
        return (undef, [{ code => 'keepass_failed', args => [] }]) unless defined $kpxc;
        my $res = $env->{$f};
        if (!defined $res || $res eq '' || $kpxc->isKeePassMask($res)) {
            return (undef, [{ code => 'keepass_failed', args => [] }]);
        }
    }

    my ($auth, $errs) = PACFileTransfer::resolve_auth($env, $defaults_copy);
    if (!$auth || (ref $errs eq 'ARRAY' && @$errs)) {
        return (undef, $errs // [{ code => 'bad_host', args => [] }]);
    }

    # The copy held decrypted secrets; wipe it - and the raw-secret snapshot
    # and the defaults clone, which may carry decrypted KeePass material - so
    # they do not linger in memory.  ($auth is an independent hash built by
    # resolve_auth from scalars, so wiping the inputs is safe.)
    %$env           = ();
    %raw            = ();
    %$defaults_copy = ();
    return ($auth, []);
}

# ---------------------------------------------------------------------------
# Entry point and window construction
# ---------------------------------------------------------------------------

# Single entry point from the connection menu (PACMain).  Re-checks the gate
# (the config may have changed since the menu was built), reuses an already
# open window for the same uuid, and otherwise builds the two-panel window,
# resolves the credentials and starts the pump.  Returns the window object or
# undef.  Authorization is snapshotted at open time; re-reading a changed
# config into an open window is outside v1 (TODO.md, F4).
sub open_for {
    my ($class, $main, $uuid) = @_;
    return undef unless defined $main && defined $uuid;

    # $main is a blessed PACMain object: ref() returns the class name, so the
    # hash check goes through reftype (accepts blessed AND plain hashes).
    my $cfg = ((reftype($main) // '') eq 'HASH') ? $main->{_CFG} : undef;
    return undef unless ref $cfg eq 'HASH';

    # The menu already filtered non-applicable nodes; this is the race guard
    # (deleted / grouped / re-proxied connection between menu build and click).
    my $gate = PACFileTransfer::evaluate_gate($cfg, $uuid);
    return undef unless ref $gate eq 'HASH' && $gate->{applicable};
    if (!$gate->{ok}) {
        my $reason = $gate->{reason} // '';
        my $msg = $reason eq 'proxy'
            ? _t('File transfer is not available for proxy connections')
            : $reason eq 'manual_auth'
            ? _t('File transfer is not available when the authentication type is manual')
            : '';
        if ($msg ne '') {
            _wMessage($main->{_GUI}{main}, __($msg), 1, 1, 'w-info');
        }
        return undef;
    }

    # Reuse: present the existing window as-is (no re-authorization).
    if (my $win = $WINDOWS{$uuid}) {
        $win->{window}->present() if ref $win->{window};
        return $win;
    }

    my $env = $$cfg{'environments'}{$uuid};
    my $name = (ref $env eq 'HASH' && defined $env->{'name'}) ? $env->{'name'} : $uuid;

    my $self = bless {
        uuid            => $uuid,
        main            => $main,
        cfg             => $cfg,            # LIVE reference, never a copy
        name            => $name,
        window          => undef,
        gui             => {},
        manager         => undef,
        pump_source     => undef,
        paused          => 0,               # a modal dialog is on screen
        closing         => 0,
        destroyed       => 0,
        ui_dirty        => 1,               # controls need a repaint (MINOR-8)
        local_cwd       => undef,
        remote_path     => undef,           # last successful listing (normalized)
        remote_desired  => undef,           # where the user wants to go
        remote_inflight => 0,               # browse_ls accepted, awaiting ls_*
        remote_blocked  => 0,               # fatal seen or browse_ls threw; no auto-retry (Refresh clears)
        active          => 0,               # a transfer request is running
        queued          => 0,               # requests waiting in the FIFO
        active_dir      => undef,
        active_base     => undef,
        job_mirror      => [],              # enqueued jobs awaiting request_start
        fsop_queue      => [],              # C5: queued remote file operations (one fs_op at a time)
        fsop_inflight   => 0,               # C5: an fs_op was accepted, awaiting its terminal event
        fsop_batch      => undef,           # C5: active multi-delete batch {total, ok, fail}
        fsop_drain      => 0,               # C5: a terminal event arrived; drain the queue at end of tick
        fsop_refresh    => 0,               # C5: a remote fs op succeeded; re-list the panel at end of tick
        warnings_count  => 0,
        errors_count    => 0,
        log             => [],
        log_since_sync  => 0,               # lines logged since the last buffer re-sync (_log cap)
        fatal_reason    => undef,           # concrete fatal text kept on the status bar (MINOR-7)
    }, $class;

    $self->_initGUI();
    $self->_setupCallbacks();
    # Register BEFORE _build_auth: a modal KeePass prompt may run inside it,
    # and a re-entrant menu click must reuse this window, not build a second.
    $WINDOWS{$uuid} = $self;
    my $ok = eval { $self->_build_auth(); 1 };
    if (!$ok) {
        # An unexpected exception in the auth chain (a bug, not a credential
        # error): report it, then tear the half-built window down so the
        # registry never keeps a broken object and a later menu click can
        # rebuild cleanly (_destroy drops the slot only if it is still ours).
        my $err = $@;
        $err =~ s/\s+\z//;
        $self->_show_message(sprintf(_t('Internal error: %s'), __($err)), 'w-error');
        $self->_destroy();
        return undef;
    }
    # The window may have been destroyed while _build_auth ran its modal
    # auth prompt (the _build_auth guard returns early, but eval still
    # yields 1): honour the 'live window or undef' contract (review).
    return undef if $self->{destroyed};
    return $self;
}

# Resolve the credentials and start the pump.  On failure the window stays
# open (the user reads the error and closes it) with NO manager: every
# transfer/navigation control is insensitive and the status reads Failed
# (plan 1.1.2 step 5 / A.3 note).
sub _build_auth {
    my ($self) = @_;

    # MINOR-6 (cheap part): paint the pre-auth state BEFORE prepare_auth,
    # which can block on an interactive KeePass prompt: the status reads
    # 'Connecting...' and the controls are already in their no-manager
    # sensitivity, instead of the window looking empty-and-active while the
    # credential chain (or a hung keepassxc-cli) freezes the GUI thread.
    $self->_set_status(_t('Connecting...'));
    $self->_update_controls();

    my ($auth, $errors) = PACFileTransferUI::prepare_auth(
        $self->{cfg}, $self->{uuid}, $PACMain::FUNCS{_KEEPASS}, $self->{window});

    # prepare_auth can block on an interactive prompt (KeePass): the window
    # may have been closed while it ran; bail out before touching widgets.
    return if $self->{destroyed};

    if (!$auth) {
        my @list = (ref $errors eq 'ARRAY' && @$errors) ? @$errors
                 : ({ code => 'no_connection', args => [] });
        for my $e (@list) {
            $self->_log(event_text($e->{code}, $e->{args}));
        }
        $self->_set_status(_t('Failed'));
        # First error in the dialog; the rest are already in the log.
        $self->_show_message(__(event_text($list[0]{code}, $list[0]{args})), 'w-error');
        $self->_update_controls();
        return;
    }

    $self->{manager} = PACFileTransfer->new_transfer(auth => $auth);
    # 50 ms pump timer.  Each tick blocks at most the manager's expect()
    # slice (PACFileTransfer's default tick, 5 ms), so most of the
    # interval stays with the GTK main loop for painting and input.
    # Never pair this interval with a tick of the same size: a callback
    # that overruns its interval is re-dispatched immediately and
    # starves idle-priority redraws - the window looks frozen.
    $self->{pump_source} = Glib::Timeout->add(50, sub { $self->_tick; 1 });

    # Connection header: name + user@host:port (never secrets).  An
    # undefined port is omitted entirely (no dangling colon); the full
    # string doubles as the tooltip so the ellipsized label stays readable.
    my $dest = '';
    if (defined $auth->{user} && defined $auth->{host}) {
        $dest = $auth->{user} . '@' . $auth->{host};
        $dest .= ':' . $auth->{port} if defined $auth->{port};
    }
    my $conn = sprintf(_t('Connection: %s %s'), $self->{name}, $dest);
    $self->{gui}{lbl_connection}->set_text($conn);
    $self->{gui}{lbl_connection}->set_tooltip_text($conn);

    # Starting local directory (A.2): HOME, else the passwd home, else cwd,
    # else '/'.  Cwd is loaded via PACUtils; require keeps it explicit.
    my $start;
    if (defined $ENV{HOME} && -d $ENV{HOME}) {
        $start = $ENV{HOME};
    } else {
        my $pw = (getpwuid($<))[7];
        if (defined $pw && -d $pw) {
            $start = $pw;
        } else {
            require Cwd;
            my $cwd = Cwd::getcwd();
            $start = (defined $cwd && -d $cwd) ? $cwd : '/';
        }
    }
    $self->{local_cwd} = remote_norm($start);
    $self->_local_refresh();

    # The remote panel is a real browser starting at '/' (owner decision
    # OQ-1); the first tick's _maybe_browse triggers connect-on-demand.
    $self->{remote_path}    = undef;
    $self->{remote_desired} = '/';
    $self->_update_controls();
    $self->_maybe_browse();
}

# Build the whole widget tree programmatically (no Glade) - layout per plan
# 1.1.3 + Appendix A: header | horizontal Paned(local | remote) | action row |
# status | progress bar | log expander.  The two panels are mirrors built by
# _build_panel; column 0 of each ListStore is an icon NAME string (rendered
# through the 'icon-name' attribute, no pixbufs are loaded).
sub _initGUI {
    my ($self) = @_;
    my $g = $self->{gui};

    my $win = Gtk3::Window->new('toplevel');
    $win->set_title($PACUtils::APPNAME . ' : '
        . sprintf(_t('File transfer - %s'), $self->{name}));
    $win->set_icon_name('asbru-app-big');
    $win->set_default_size(980, 640);
    $win->set_border_width(6);
    # reftype: $self->{main} is a blessed PACMain (ref() would give the class).
    my $main_win = ((reftype($self->{main}) // '') eq 'HASH')
        ? $self->{main}{_GUI}{main} : undef;
    $win->set_transient_for($main_win) if ref $main_win;
    $self->{window} = $win;
    $g->{window}   = $win;

    my $root = Gtk3::VBox->new(0, 0);
    $root->set_spacing(6);
    $win->add($root);

    # 1. Connection header (text only until the auth resolves; never markup).
    my $lbl_conn = Gtk3::Label->new($self->{name});
    $lbl_conn->set_xalign(0);
    $lbl_conn->set_ellipsize('end');
    $lbl_conn->set_selectable(1);
    # MINOR-3 (C21): selectable for the mouse, but out of the tab chain -
    # focus should cycle through the interactive controls only.
    $lbl_conn->set_can_focus(0);
    $root->pack_start($lbl_conn, 0, 0, 0);
    $g->{lbl_connection} = $lbl_conn;

    # 2. Two-panel browser.
    my $paned = Gtk3::Paned->new('horizontal');
    $paned->set_position(480);
    # Wide handle: the default thin separator is hard to hit with a mouse
    # (F4 ui review nit).
    $paned->set_wide_handle(1);
    $root->pack_start($paned, 1, 1, 0);

    my $local  = $self->_build_panel(_t('Local'));
    my $remote = $self->_build_panel(_t('Remote'));
    $paned->pack1($local->{box},  1, 1);
    $paned->pack2($remote->{box}, 1, 1);

    $g->{tree_local}         = $local->{tree};
    $g->{sw_local}           = $local->{sw};
    $g->{store_local}        = $local->{store};
    $g->{btn_local_up}       = $local->{btn_up};
    $g->{btn_local_refresh}  = $local->{btn_refresh};
    $g->{lbl_local_path}     = $local->{lbl_path};
    $g->{lbl_local_empty}    = $local->{lbl_empty};
    $g->{eb_local_empty}     = $local->{eb_empty};
    $g->{lbl_local_error}    = $local->{lbl_error};

    $g->{tree_remote}         = $remote->{tree};
    $g->{sw_remote}           = $remote->{sw};
    $g->{store_remote}        = $remote->{store};
    $g->{btn_remote_up}       = $remote->{btn_up};
    $g->{btn_remote_refresh}  = $remote->{btn_refresh};
    $g->{lbl_remote_path}     = $remote->{lbl_path};
    $g->{lbl_remote_empty}    = $remote->{lbl_empty};
    $g->{eb_remote_empty}     = $remote->{eb_empty};
    $g->{lbl_remote_error}    = $remote->{lbl_error};

    # 3. Action row (A.3: Upload, Download, [Overwrite] on the left; Cancel
    # and Close packed to the RIGHT end - GTK convention, ui review nit -
    # Cancel left of Close).  The checkbox is NEVER signal-connected: its
    # value is snapshotted per Upload/Download click (owner decision OQ-2).
    my $actions = Gtk3::HBox->new(0, 0);
    $actions->set_spacing(8);
    $root->pack_start($actions, 0, 0, 0);

    # MINOR-3 (C21): mnemonics.  new_with_mnemonic('') gives the button a
    # use_underline label child, so the set_label() below re-parses the '_'
    # of the translated label (the wizard's btn_choose pattern, probe
    # 2026-12-31).  The per-page mnemonic letters stay unique in all three
    # locales - a duplicate would be a focus-only dead key (C12.1b lesson):
    # en U/D/O/C, ru З/С/П/О, it C/S/o/A.  Close deliberately has NO
    # mnemonic: en '_Cancel'/'_Close' would share 'C' on this page, and
    # Escape is the keyboard path to close (key-press-event in
    # _setupCallbacks).
    my $btn_upload = Gtk3::Button->new_with_mnemonic('');
    $btn_upload->set_image(PACIcons::icon_image('go-up', 'gtk-go-up'));
    $btn_upload->set_always_show_image(1);
    $btn_upload->set_label(_t('_Upload'));
    $btn_upload->set_tooltip_text(
        _t('Upload the selected local items to the current remote directory'));
    $actions->pack_start($btn_upload, 0, 0, 0);
    $g->{btn_upload} = $btn_upload;

    my $btn_download = Gtk3::Button->new_with_mnemonic('');
    $btn_download->set_image(PACIcons::icon_image('go-down', 'gtk-go-down'));
    $btn_download->set_always_show_image(1);
    $btn_download->set_label(_t('_Download'));
    $btn_download->set_tooltip_text(
        _t('Download the selected remote item(s) to the current local directory'));
    $actions->pack_start($btn_download, 0, 0, 0);
    $g->{btn_download} = $btn_download;

    my $chk = Gtk3::CheckButton->new_with_mnemonic(
        _t('_Overwrite existing files'));
    $chk->set_active(0);    # OQ-1: existing destinations are SKIPPED by default
    $chk->set_tooltip_text(
        _t('When unchecked, files that already exist on the destination are skipped'));
    $actions->pack_start($chk, 0, 0, 0);
    $g->{chk_overwrite} = $chk;

    # '_Cancel' is reused from the terminal/import-wizard catalogs (ru
    # «_Отмена», it «_Annulla»); its '_' already marks the unique page
    # letter in every locale.
    my $btn_cancel = Gtk3::Button->new_with_mnemonic('');
    $btn_cancel->set_image(PACIcons::icon_image('cancel', 'gtk-cancel'));
    $btn_cancel->set_always_show_image(1);
    $btn_cancel->set_label(_t('_Cancel'));

    # No mnemonic on Close (en 'C' would collide with Cancel - see above);
    # the Escape accelerator covers the keyboard path.
    my $btn_close = Gtk3::Button->new();
    $btn_close->set_image(PACIcons::icon_image('close', 'window-close'));
    $btn_close->set_always_show_image(1);
    $btn_close->set_label(_t('Close'));

    # pack_end packs right-to-left in call order: Close first to end up
    # rightmost, Cancel to its left.
    $actions->pack_end($btn_close, 0, 0, 0);
    $actions->pack_end($btn_cancel, 0, 0, 0);
    $g->{btn_cancel} = $btn_cancel;
    $g->{btn_close} = $btn_close;

    # 4. Status line (plain text, never markup).
    my $lbl_status = Gtk3::Label->new(_t('Not connected'));
    $lbl_status->set_xalign(0);
    $lbl_status->set_ellipsize('end');
    $root->pack_start($lbl_status, 0, 0, 0);
    $g->{lbl_status} = $lbl_status;

    # 5. Progress bar (per-file counts only; text updated on progress events).
    my $progress = Gtk3::ProgressBar->new();
    $progress->set_show_text(1);
    $progress->set_fraction(0);
    $root->pack_start($progress, 0, 0, 0);
    $g->{progress} = $progress;

    # 6. Collapsible log (collapsed by default).
    my $exp = Gtk3::Expander->new();
    $exp->set_label(_t('Log'));
    my $log_sw = Gtk3::ScrolledWindow->new();
    $log_sw->set_policy('automatic', 'automatic');
    $log_sw->set_size_request(-1, 140);
    my $log_view = Gtk3::TextView->new();
    $log_view->set_editable(0);
    $log_view->set_cursor_visible(0);
    $log_view->set_wrap_mode('word_char');
    $log_view->set_monospace(1);
    # MINOR-3 (C21): read-only log - informational, so it stays out of the
    # tab chain (the expander itself remains focusable to toggle it).
    $log_view->set_can_focus(0);
    $log_sw->add($log_view);
    $exp->add($log_sw);
    $root->pack_start($exp, 0, 0, 0);
    $g->{log_view}   = $log_view;
    $g->{log_buffer} = $log_view->get_buffer();

    $win->show_all();
    # show_all() re-shows everything: re-hide the conditional labels; the
    # store-fill / error paths show them again as needed.  The EventBox
    # wrappers (M1) toggle alongside their labels - hiding/showing a
    # container also acts on its children, so both flags stay in sync.
    $g->{eb_local_empty}->hide();
    $g->{lbl_local_empty}->hide();
    $g->{lbl_local_error}->hide();
    $g->{eb_remote_empty}->hide();
    $g->{lbl_remote_empty}->hide();
    $g->{lbl_remote_error}->hide();
}

# One file panel: bold title, Up/Refresh toolbar + path label, TreeView in a
# scrolled window, plus the hidden "empty directory" and error labels.  The
# title arrives pre-localized (literal _t() at the call site for xgettext).
# ListStore columns: 0 icon-name, 1 name, 2 size, 3 type, 4 is_dir ('1'/'0').
sub _build_panel {
    my ($self, $title) = @_;

    my $box = Gtk3::VBox->new(0, 0);
    $box->set_spacing(4);

    my $lbl_title = Gtk3::Label->new();
    $lbl_title->set_markup('<b>' . __($title) . '</b>');
    $lbl_title->set_xalign(0);
    $box->pack_start($lbl_title, 0, 0, 0);

    my $bar = Gtk3::HBox->new(0, 0);
    $bar->set_spacing(6);

    my $btn_up = Gtk3::Button->new();
    $btn_up->set_image(PACIcons::icon_image('go-up', 'gtk-go-up'));
    $btn_up->set_always_show_image(1);
    $btn_up->set_tooltip_text(_t('Parent directory'));
    $bar->pack_start($btn_up, 0, 0, 0);

    my $btn_refresh = Gtk3::Button->new();
    $btn_refresh->set_image(PACIcons::icon_image('refresh', 'view-refresh'));
    $btn_refresh->set_always_show_image(1);
    $btn_refresh->set_tooltip_text(_t('Refresh'));
    $bar->pack_start($btn_refresh, 0, 0, 0);

    # C3 (R4/D8): the path bar is an EDITABLE Entry now - type a path and
    # press Enter to navigate (owner batch).  The panel hash key stays
    # lbl_path so the aliases and every set_text sync site keep working;
    # unlike the old selectable Label it JOINS the tab chain (the old
    # can_focus(0) guard of MINOR-3 is gone here on purpose).
    my $lbl_path = Gtk3::Entry->new();
    # GtkEntry has no set_xalign (that is a GtkLabel method): the alignment
    # rides the generic property setter instead.
    $lbl_path->set('xalign', 0);
    $bar->pack_start($lbl_path, 1, 1, 0);

    $box->pack_start($bar, 0, 0, 0);

    my $store = Gtk3::ListStore->new(
        'Glib::String', 'Glib::String', 'Glib::String',
        'Glib::String', 'Glib::String');
    my $tree = Gtk3::TreeView->new($store);
    $tree->set_headers_visible(1);

    my $col = Gtk3::TreeViewColumn->new();
    $col->set_title(_t('Name'));
    my $pix = Gtk3::CellRendererPixbuf->new();
    my $name_rd = Gtk3::CellRendererText->new();
    $col->pack_start($pix, 0);
    $col->pack_start($name_rd, 1);
    $col->add_attribute($pix, 'icon-name', 0);
    $col->add_attribute($name_rd, 'text', 1);
    $name_rd->set('ellipsize', 'end');
    $col->set_expand(1);
    $tree->append_column($col);

    my $col_size = Gtk3::TreeViewColumn->new();
    $col_size->set_title(_t('Size'));
    # Right-align the header with the right-aligned size cells (ui review:
    # the default 0.0 left alignment desynced 'Size' from its numbers).
    $col_size->set_alignment(1.0);
    my $size_rd = Gtk3::CellRendererText->new();
    $col_size->pack_start($size_rd, 1);
    $col_size->add_attribute($size_rd, 'text', 2);
    $size_rd->set('xalign', 1);
    $tree->append_column($col_size);

    $tree->get_selection->set_mode('multiple');

    my $sw = Gtk3::ScrolledWindow->new();
    $sw->set_policy('automatic', 'automatic');
    $sw->add($tree);
    $box->pack_start($sw, 1, 1, 0);

    my $lbl_empty = Gtk3::Label->new(_t('Empty directory'));
    $lbl_empty->set_xalign(0.5);
    # Centered in the panel body: the fill functions hide the tree's
    # scrolled window while the store is empty, so this label gets the
    # whole area (ui review nit: it used to hug the bottom edge).  Gtk3
    # valign is a GtkAlign enum, not the old Gtk2 0..1 float.
    $lbl_empty->set_valign('center');
    # C5 ui review M1: a GtkLabel is WINDOWLESS - it never receives button
    # events, so the context menu could not open in an EMPTY panel, exactly
    # where 'Create directory' matters most.  The EventBox owns a real
    # GdkWindow and routes the right button to the same handler (the
    # PACTerminal tab labels use the same trick); with an empty store
    # get_path_at_pos() returns undef, so the menu comes up with the D4
    # empty-area sensitivity (Create live, Rename/Delete greyed).
    my $eb_empty = Gtk3::EventBox->new();
    $eb_empty->add($lbl_empty);
    $box->pack_start($eb_empty, 1, 1, 0);

    my $lbl_error = Gtk3::Label->new('');
    $lbl_error->set_xalign(0);
    $lbl_error->set_ellipsize('end');
    $box->pack_start($lbl_error, 0, 0, 0);

    return {
        box         => $box,
        tree        => $tree,
        sw          => $sw,
        store       => $store,
        btn_up      => $btn_up,
        btn_refresh => $btn_refresh,
        lbl_path    => $lbl_path,
        lbl_empty   => $lbl_empty,
        eb_empty    => $eb_empty,
        lbl_error   => $lbl_error,
    };
}

# ---------------------------------------------------------------------------
# Signals, pump loop, event mapping
# ---------------------------------------------------------------------------

# Central signal wiring (plan 1.1.4).  delete-event ALWAYS returns 1: the
# window is only destroyed by _on_close after a possible confirmation.
sub _setupCallbacks {
    my ($self) = @_;
    my $g = $self->{gui};

    $g->{window}->signal_connect('delete-event' => sub { $self->_on_close; 1 });
    $g->{window}->signal_connect('destroy'     => sub { $self->_on_destroy });
    # MINOR-3 (C21): window-level accelerators.  The body lives in
    # _on_key_press so the headless logic tests can drive it directly.
    $g->{window}->signal_connect('key-press-event' => sub {
        my ($w, $ev) = @_;
        return $self->_on_key_press($ev);
    });

    $g->{btn_local_up}->signal_connect('clicked'    => sub {
        $self->_local_goto(remote_parent($self->{local_cwd}));
        1;
    });
    $g->{btn_local_refresh}->signal_connect('clicked' => sub {
        $self->_local_refresh();
        1;
    });
    # C3 (D7): Enter in the local path bar navigates - _local_entry_go carries
    # the closing guard and the empty-bar no-op (ui review), _local_goto the
    # synchronous validation (a missing/unreadable dir keeps cwd and puts the
    # typed path back, see its failure branch).
    $g->{lbl_local_path}->signal_connect('activate' => sub {
        $self->_local_entry_go();
        1;
    });
    $g->{tree_local}->signal_connect('row-activated' => sub {
        my ($tree, $path) = @_;
        my $model = $tree->get_model();
        my $it = defined($path) ? $model->get_iter($path) : undef;
        return 1 unless defined $it;    # stale row: ignore
        my $is_dir = $model->get_value($it, 4);
        if (defined($is_dir) && $is_dir eq '1') {
            my $name = $model->get_value($it, 1);
            $self->_local_goto(remote_child($self->{local_cwd}, $name));
        }
        # Files do nothing on activation: a transfer is always an explicit
        # button action (plan 2 p.11).
        1;
    });
    $g->{tree_local}->get_selection()->signal_connect('changed' => sub {
        $self->_update_controls();
        1;
    });

    $g->{btn_remote_up}->signal_connect('clicked' => sub {
        # Remember the target only: while a transfer runs (ui_busy)
        # _maybe_browse defers it until the session frees up (OQ-3).
        # MINOR-5 (race window): a throw in _maybe_browse raises
        # remote_blocked AFTER the last control refresh, so the button can
        # still be live for one tick - the handler clears the block like
        # Refresh does instead of dying silently.
        $self->{remote_blocked} = 0;
        $self->{remote_desired} = remote_parent($self->{remote_path} // '/');
        $self->{ui_dirty} = 1;
        $self->_maybe_browse();
        1;
    });
    $g->{btn_remote_refresh}->signal_connect('clicked' => sub {
        $self->_remote_refresh();
        1;
    });
    # C3 (D7): Enter in the remote path bar navigates optimistically - the
    # named helper stores the typed path as the revert anchor and forces
    # the listing (dedup would swallow a typed current directory).
    $g->{lbl_remote_path}->signal_connect('activate' => sub {
        $self->_remote_entry_go();
        1;
    });
    $g->{tree_remote}->signal_connect('row-activated' => sub {
        my ($tree, $path) = @_;
        my $model = $tree->get_model();
        my $it = defined($path) ? $model->get_iter($path) : undef;
        return 1 unless defined $it;
        my $type = $model->get_value($it, 3);
        # Only real directories navigate: 'ls -ln' cannot tell a symlink to a
        # directory from one to a file, so a symlink never navigates (plan
        # 2 p.4).  Broken links are listed but not browsable.
        if (defined($type) && $type eq 'dir') {
            my $name = $model->get_value($it, 1);
            $self->{remote_desired} = remote_child($self->{remote_path} // '/', $name);
            $self->{ui_dirty} = 1;
            $self->_maybe_browse();
        }
        1;
    });
    $g->{tree_remote}->get_selection()->signal_connect('changed' => sub {
        $self->_update_controls();
        1;
    });
    # C5 (owner batch): right-click opens the file-operation context menu on
    # the panel's OWN selection (Create directory / Rename / Delete).  The
    # handler does its own hit-test + selection (D4) and returns 1 only for
    # the right button; every other button falls through to the default
    # TreeView behaviour (selection, focus).
    $g->{tree_local}->signal_connect('button-press-event' => sub {
        my ($tree, $ev) = @_;
        return $self->_on_context_menu('local', $ev);
    });
    $g->{tree_remote}->signal_connect('button-press-event' => sub {
        my ($tree, $ev) = @_;
        return $self->_on_context_menu('remote', $ev);
    });
    # C5 ui review M1: the "Empty directory" labels sit in EventBoxes (a
    # windowless GtkLabel never receives button events), so right-clicking
    # the empty panel body opens the SAME menu.  The hidden tree's
    # get_path_at_pos() returns undef, so the shared handler applies the D4
    # empty-area sensitivity (Create live, Rename/Delete greyed).
    $g->{eb_local_empty}->signal_connect('button-press-event' => sub {
        my ($eb, $ev) = @_;
        return $self->_on_context_menu('local', $ev);
    });
    $g->{eb_remote_empty}->signal_connect('button-press-event' => sub {
        my ($eb, $ev) = @_;
        return $self->_on_context_menu('remote', $ev);
    });

    $g->{btn_upload}->signal_connect('clicked'   => sub { $self->_enqueue_selected_from_local(); 1 });
    $g->{btn_download}->signal_connect('clicked' => sub { $self->_enqueue_selected_from_remote(); 1 });
    $g->{btn_cancel}->signal_connect('clicked'   => sub {
        # Cancel only touches the manager: the UI reacts to the events
        # (queue_dropped / cancelled / ls_failed), never directly (plan 1.1.4).
        eval { $self->{manager}->cancel() if $self->{manager} };
        1;
    });
    $g->{btn_close}->signal_connect('clicked'    => sub { $self->_on_close; 1 });
    # The Overwrite checkbox is deliberately NOT connected: its value is read
    # per Upload/Download click (owner decision OQ-2).
}

# One pump tick.  Order (plan 1.1.5 + A.5): guards -> one core pump() ->
# drain_events -> apply every event (dialogs collected, not shown) ->
# _update_controls -> _maybe_browse -> flush at most one dialog.  The pump
# callback never dies outward: on a pump() exception the source is removed
# and nulled BEFORE the error window so no dialog can spin in a loop.
sub _tick {
    my ($self) = @_;
    return 1 if $self->{destroyed};
    return 1 if $self->{paused};
    return 1 if $self->{closing};
    my $m = $self->{manager};
    return 1 unless $m;

    my $ok = eval { $m->pump(); 1 };
    if (!$ok) {
        my $err = $@;
        $err =~ s/\s+\z//;
        $self->_log(sprintf(_t('ERROR: %s'), $err));
        if (defined $self->{pump_source}) {
            eval { Glib::Source->remove($self->{pump_source}) };
            $self->{pump_source} = undef;
        }
        $self->_show_message(sprintf(_t('Internal error: %s'), __($err)), 'w-error');
        return 0;
    }

    my $events = eval { $m->drain_events() };
    if (!ref $events) {
        # drain_events threw: log and continue with an empty batch (the next
        # tick retries; a failed drain leaves the manager state unchanged).
        my $err = $@;
        $err =~ s/\s+\z//;
        $self->_log(sprintf(_t('ERROR: %s'), $err));
        $events = [];
    }
    my @dialogs;
    for my $ev (@$events) {
        $self->_apply_event($ev, \@dialogs);
    }
    # C5: drain the remote fs-op queue once per tick (see _fsop_submit).  The
    # fatal branch above may have cleared it; the batch summary and the
    # listing refresh it raises land in the passes below.
    if ($self->{fsop_drain}) {
        $self->{fsop_drain} = 0;
        $self->_fsop_next();
    }
    # MINOR-8: the control refresh is gated on a dirty flag - the 20 Hz pump
    # no longer recomputes sensitivity/tooltips every tick while idle (deep
    # sleep friendliness).  Mutators either call _update_controls directly
    # (user-driven paths: selection, enqueue, local navigation) or raise
    # ui_dirty (event batch below, navigation handlers, _maybe_browse).
    if ($self->{ui_dirty}) {
        $self->_update_controls();
        $self->{ui_dirty} = 0;
    }
    $self->_maybe_browse();
    $self->_flush_dialogs(\@dialogs);
    return 1;
}

# Map one manager event to UI state (plan 1.1.7).  Dialog texts are only
# COLLECTED into $dialogs (batched, at most one window per tick); warnings
# and planned refusals ride the log/counter path, fatals the dialog path.
sub _apply_event {
    my ($self, $ev, $dialogs) = @_;
    my $type = ref($ev) eq 'HASH' ? ($ev->{type} // '') : '';
    my $m = $self->{manager};

    if ($type eq 'phase') {
        my $ph = $ev->{phase} // '';
        if ($ph eq 'init') {
            # init/connecting start a new session: the fatal_reason status
            # guard (MINOR-7) must not survive into it.
            $self->{fatal_reason} = undef;
            $self->_set_status(_t('Not connected'));
        } elsif ($ph eq 'connecting') {
            $self->{fatal_reason} = undef;
            # reftype: $m is a blessed PACFileTransfer (ref() gives the class).
            my $host = ((reftype($m) // '') eq 'HASH' && ref $m->{auth} eq 'HASH')
                ? ($m->{auth}{host} // '') : '';
            $self->_set_status(sprintf(_t('Connecting to %s...'), $host));
        } elsif ($ph eq 'ready') {
            my $host = ((reftype($m) // '') eq 'HASH' && ref $m->{auth} eq 'HASH')
                ? ($m->{auth}{host} // '') : '';
            $self->_set_status($host ne '' ? sprintf(_t('Connected to %s'), $host)
                                           : _t('Ready'));
        } elsif ($ph eq 'transferring') {
            $self->_set_status(_t('Transferring...'));
        } elsif ($ph eq 'finished') {
            if (!$self->{active} && $self->{queued} <= 0) {
                $self->_set_status(_t('Ready'));
            }
        } elsif ($ph eq 'failed') {
            # _fatal emits this right after the fatal event: when that branch
            # already put the concrete reason on the status bar (MINOR-7),
            # the generic word must not overwrite it.
            $self->_set_status(_t('Failed')) unless defined $self->{fatal_reason};
        } elsif ($ph eq 'cancelled') {
            $self->_set_status(_t('Cancelled'));
        }

    } elsif ($type eq 'request_start') {
        $self->{queued}-- if $self->{queued} > 0;
        $self->{active} = 1;
        $self->{active_dir}  = $ev->{remote_base};
        $self->{active_base} = $ev->{remote_base};
        # The event carries direction + remote_base (+ files in explicit-file
        # download mode); the request's local path is remembered in job_mirror
        # when the UI enqueues it (the mirror follows the core FIFO exactly:
        # one push per accepted enqueue, one shift per request_start, cleared
        # on cancel/drop/fatal).
        my $job = shift @{ $self->{job_mirror} };
        $job = {} unless ref $job eq 'HASH';
        my $base = $ev->{remote_base} // '';
        if (($ev->{direction} // '') eq 'upload') {
            $self->_log(sprintf(_t('Upload started: %s -> %s'),
                $job->{local_root} // '', $base));
        } else {
            # Explicit-file downloads (owner decision, 2027-01-01): one started line per
            # file, so the log names what is actually transferred (the event
            # carries the requested names).  Directory downloads keep the
            # single base -> target line.
            my @files = ref $ev->{files} eq 'ARRAY'
                ? grep { defined && length } @{ $ev->{files} } : ();
            if (@files) {
                my $target = $job->{local_target} // '';
                for my $name (@files) {
                    $self->_log(sprintf(_t('Download started: %s -> %s'),
                        remote_child($base, $name), remote_child($target, $name)));
                }
            } else {
                $self->_log(sprintf(_t('Download started: %s -> %s'),
                    $base, $job->{local_target} // ''));
            }
        }
        $self->{gui}{progress}->set_fraction(0);
        $self->{gui}{progress}->set_text(_t('Starting...'));

    } elsif ($type eq 'progress') {
        my $n = $ev->{n} // 0;
        my $mm = $ev->{m} // 0;
        # Per-file text (ui review nits): an undefined size adds no empty
        # "()" pair, and a single file carries no meaningful N-of-M counter
        # - fraction 1/1 from the first tick looked frozen at "finished",
        # so for m <= 1 show just the name and keep the bar empty until
        # request_done fills it.
        my $sz = format_size($ev->{size});
        my $name = $ev->{name} // '';
        my $detail = $sz eq '' ? $name : "$name ($sz)";
        $self->{gui}{progress}->set_fraction($mm > 1 ? $n / $mm : 0);
        $self->{gui}{progress}->set_text(
            $mm > 1 ? sprintf(_t('%d of %d: %s'), $n, $mm, $detail) : $detail);
        # Per-file lines are NOT logged (plan 1.1.7): the progress bar carries
        # the detail; only the final 'request_done' line reaches the log.

    } elsif ($type eq 'request_done') {
        $self->{active} = 0;
        # BUG-2: an honest report - n counts ATTEMPTS, so the «Transferred»
        # count is the attempts minus the per-file failures (clamped at 0);
        # 'failed' reports the errors n used to hide.  One string for the
        # log and the progress bar (they always agreed before).
        my $ok = ($ev->{n} // 0) - ($ev->{failed} // 0);
        $ok = 0 if $ok < 0;
        my $line = sprintf(_t('Transferred %d of %d file(s), skipped %d, failed %d'),
            $ok, $ev->{m} // 0, $ev->{skipped} // 0, $ev->{failed} // 0);
        $self->_log($line);
        $self->{gui}{progress}->set_fraction(1);
        $self->{gui}{progress}->set_text($line);
        $self->{active_dir}  = undef;
        $self->{active_base} = undef;
        # The core sets the terminal phase BEFORE emitting this event, so the
        # phase 'finished' branch above still saw active=1: reset the status
        # here once the queue is drained (else it sticks on 'Transferring...').
        $self->_set_status(_t('Ready')) if $self->{queued} <= 0;

    } elsif ($type eq 'request_failed') {
        $self->{active} = 0;
        my $code = $ev->{code} // '';
        my $line = event_text($code, $ev->{args});
        $self->_log(sprintf(_t('%s: %s'), _t('Failed'), $line));
        # Planned refusals get a batched window; fatal codes are reported by
        # the 'fatal' event itself (one dialog per tick, plan 1.1.5).
        push @$dialogs, $line
            if grep { $_ eq $code } @PLAN_ERROR_CODES;
        # Same phase-before-event order as request_done: reset the status when
        # the queue is drained.  A fatal code overwrites this within the same
        # batch (the fatal event puts its concrete reason on the status bar;
        # the trailing 'failed' phase keeps it - MINOR-7).
        $self->_set_status(_t('Ready')) if $self->{queued} <= 0;

    } elsif ($type eq 'warning') {
        $self->{warnings_count}++;
        $self->_log(event_text($ev->{code} // '', $ev->{args}));
        # Warnings never open a dialog (plan 1.1.7).

    } elsif ($type eq 'error') {
        my $code = $ev->{code} // '';
        if ($code eq 'browse_busy') {
            # Silent by design (plan 2 p.2): the navigation target stays in
            # remote_desired and _maybe_browse retries on the next event that
            # clears ui_busy.  Nothing is logged, nothing is shown.
            $self->{remote_inflight} = 0;
        } elsif ($code eq 'manager_shutdown') {
            # The window is closing; ignore (plan 1.1.7).
        } elsif ($code eq 'bad_remote_base') {
            $self->{remote_inflight} = 0;
            $self->{remote_desired} = $self->{remote_path} // '/';
            $self->_set_remote_error(
                sprintf(_t('Invalid remote path: %s'), ($ev->{args}[0]) // ''));
            $self->_log(event_text($code, $ev->{args}));
            # C3 (D7): the synchronous rejection kills the pending Entry
            # navigation just like ls_failed does - revert the bar too.
            $self->_revert_remote_entry();
        } elsif ($code eq 'bad_direction') {
            $self->_log(event_text($code, $ev->{args}));
            push @$dialogs, event_text($code, $ev->{args});
        } else {
            # transfer_failed / mkdir_failed / unquotable_path /
            # mkdir_local_failed: log + counter, no dialog (the fatal path
            # handles connection-killing codes).
            $self->{errors_count}++;
            $self->_log(event_text($code, $ev->{args}));
        }

    } elsif ($type eq 'fatal') {
        $self->{active} = 0;
        $self->{queued} = 0;
        @{ $self->{job_mirror} } = ();
        $self->{remote_blocked}  = 1;
        $self->{remote_inflight} = 0;
        # C5: a fatal death ends the run - drop any queued remote file
        # operations and the delete batch BEFORE the end-of-tick drain runs
        # (the manager drops an in-flight fs_op silently after shutdown, so
        # no terminal event would ever advance the queue on its own).
        @{ $self->{fsop_queue} } = ();
        $self->{fsop_batch}   = undef;
        $self->{fsop_inflight} = 0;
        $self->{fsop_refresh} = 0;
        my $line = event_text($ev->{code} // '', $ev->{args});
        $self->_log($line);
        # BUG-3: the technical death text (PID/exit status) goes to the log
        # pane ONLY - the status bar and the dialog carry the friendly line.
        # Indented so the raw Expect line reads as a continuation of the
        # friendly line above it (ui review NIT-1).
        $self->_log('  ' . $ev->{detail})
            if defined $ev->{detail} && length $ev->{detail};
        # The status bar carries the concrete reason too (F4 ui review
        # MINOR-7): the modal window is transient and the log pane is
        # collapsed by default.  fatal_reason guards the generic 'Failed'
        # phase event that _fatal emits right afterwards.
        $self->{fatal_reason} = $line;
        $self->_set_status($line);
        # K7: a fatal death ends the run - reset the progress bar (same two
        # lines as 'cancelled' below) and put the concrete reason on the
        # remote panel's error label, so the two-panel window keeps showing
        # why the remote side died after the transient dialog is closed.
        $self->{gui}{progress}->set_fraction(0);
        $self->{gui}{progress}->set_text('');
        $self->_set_remote_error($line);
        # One error window for the whole batch; hostkey_changed's text already
        # states that known_hosts was NOT modified (owner decision Q2).
        push @$dialogs, { msg => $line, class => 'w-error' };

    } elsif ($type eq 'cancelled') {
        $self->{active} = 0;
        $self->{queued} = 0;
        @{ $self->{job_mirror} } = ();
        $self->_log(_t('Transfer cancelled'));
        $self->{gui}{progress}->set_fraction(0);
        $self->{gui}{progress}->set_text('');
        $self->_set_status(_t('Cancelled'));

    } elsif ($type eq 'queue_dropped') {
        $self->{queued} = 0;
        @{ $self->{job_mirror} } = ();
        $self->_log(sprintf(_t('%d queued request(s) dropped'), $ev->{count} // 0));

    } elsif ($type eq 'ls_done') {
        $self->{remote_inflight} = 0;
        $self->{remote_path} = remote_norm($ev->{path});
        my $entries = ref($ev->{entries}) eq 'ARRAY' ? $ev->{entries} : [];
        $self->_fill_remote_store($entries);
        for my $w (ref($ev->{warnings}) eq 'ARRAY' ? @{ $ev->{warnings} } : ()) {
            # Coded {code,args} payloads (malformed_line et al); anything
            # else is logged verbatim.
            if (ref($w) eq 'HASH') {
                $self->_log(event_text($w->{code} // '', $w->{args}));
            } else {
                $self->_log(defined($w) ? "$w" : '');
            }
        }
        $self->_clear_remote_error();
        # The displayed path changes ONLY when a listing arrives (plan 2 p.10).
        # C3 ui review NIT-1 (accepted): a bar edit typed WHILE the listing
        # was in flight is overwritten on purpose - the bar must mirror the
        # tree that just landed; re-type the target if it was different.
        $self->{gui}{lbl_remote_path}->set_text($self->{remote_path} // '');
        $self->{gui}{lbl_remote_path}->set_tooltip_text($self->{remote_path} // '');
        # C3 (D7): the listing commits whatever the path bar had pending.
        delete $self->{remote_pending};

    } elsif ($type eq 'ls_failed') {
        $self->{remote_inflight} = 0;
        my $code = $ev->{code} // '';
        my $path = $ev->{path} // '';
        if ($code eq 'not_found') {
            $self->_set_remote_error(sprintf(_t('Directory not found: %s'), $path));
            $self->{remote_desired} = $self->{remote_path};
            $self->_log(sprintf(_t('Directory not found: %s'), $path));
        } elsif ($code eq 'error') {
            my $detail = ($ev->{args}[0]) // '';
            $self->_set_remote_error(
                sprintf(_t('Could not read remote directory %s: %s'), $path, $detail));
            $self->{remote_desired} = $self->{remote_path};
            $self->_log(sprintf(_t('Could not read remote directory %s: %s'),
                $path, $detail));
        } elsif ($code eq 'cancelled') {
            $self->_set_remote_error(_t('Listing cancelled'));
            $self->{remote_desired} = $self->{remote_path};
            $self->_log(_t('Listing cancelled'));
            # No dialog (plan 2 p.3): the user presses Refresh to retry.
        } else {
            # Fatal family (hostkey_changed, conn_lost, ...): the label is a
            # placeholder - the 'fatal' event in the same batch shows the real
            # text and sets remote_blocked; no automatic retry.
            $self->_set_remote_error(_t('Connection failed'));
            $self->{remote_desired} = $self->{remote_path};
        }
        # The previous listing stays on screen: remote_entries is NOT cleared.
        # C3 (D7): a failed Entry navigation must not leave the typed path on
        # the bar - put the last good path back unless the user typed a newer
        # one (ls_failed is the only place a pending target can die).
        $self->_revert_remote_entry();

    } elsif ($type eq 'fsop_done') {
        # C5: one accepted remote file operation succeeded.  Log the concrete
        # result (the msgids are shared with the local inline actions) and
        # mark the queue for draining at end of tick - the fatal branch may
        # clear it first, and the refresh must not run inside event
        # processing.  Only rm/rmdir count toward a delete batch's summary
        # (an interleaved mkdir/rename must not pollute it).
        my $op = $ev->{op} // '';
        $self->_log(_fsop_done_text($op, $ev->{path}, $ev->{target}));
        if (ref($self->{fsop_batch}) eq 'HASH'
            && ($op eq 'rm' || $op eq 'rmdir')) {
            $self->{fsop_batch}{ok}++;
        }
        $self->{fsop_refresh} = 1;
        $self->{fsop_drain} = 1;
    } elsif ($type eq 'fsop_failed') {
        # C5: one accepted remote file operation failed.  event_text renders
        # the coded reason (exists/not_empty/error/cancelled + the fatal
        # family); never silent.  A user cancel ends the whole batch (the
        # remaining ops are dropped); a fatal code is handled by clearing the
        # batch in the 'fatal' branch below, which arrives in the same tick
        # BEFORE the end-of-tick drain runs.
        my $code = $ev->{code} // '';
        $self->_log(event_text($code, $ev->{args}));
        if (ref($self->{fsop_batch}) eq 'HASH'
            && ($ev->{op} // '') =~ /\A(?:rm|rmdir)\z/) {
            $self->{fsop_batch}{fail}++;
        }
        if ($code eq 'cancelled') {
            @{ $self->{fsop_queue} } = ();
            $self->{fsop_batch} = undef;
        }
        $self->{fsop_drain} = 1;
    }
    # MINOR-8: any applied event can change control-relevant state (active,
    # queued, remote_inflight, remote_blocked, ...); the gated refresh in
    # _tick repaints once per batch.
    $self->{ui_dirty} = 1;
}

# Issue the pending remote listing when the session is free (plan 1.1.5).
# Called after the event batch and from the navigation handlers - never from
# inside event processing.  ui_busy (active transfer or queued requests)
# defers the navigation; remote_blocked stops AUTO retries only (an explicit
# Upload/Download still reconnects on demand per the core POD).
sub _maybe_browse {
    my ($self, $force) = @_;
    return if $self->{destroyed} || $self->{closing};
    my $m = $self->{manager};
    return unless $m;
    return if $self->{remote_inflight};
    return if $self->{remote_blocked};
    return if $self->{active} || $self->{queued} > 0;
    my $want = $self->{remote_desired};
    return unless defined $want;
    # Automatic calls dedup against the last successful listing (normalized: a
    # trailing slash must not defeat the check).  A FORCED call (the Refresh
    # button) re-lists the current directory even when it matches - that is
    # the manual recovery path after a fatal, so the dedup is skipped.
    if (!$force
        && defined($self->{remote_path})
        && remote_norm($want) eq $self->{remote_path}) {
        return;
    }
    my $rc = eval { $m->browse_ls($want) };
    if (!$rc) {
        # Rejections (browse_busy, bad path, shutdown) arrive as events and
        # are handled there; a thrown exception must not kill the tick.
        if ($@) {
            my $why = $@;
            $why =~ s/\s+\z//;
            $self->_log(sprintf(_t('ERROR: %s'), $why));
            # The throw must be VISIBLE, not just an ERROR line in the
            # collapsed log expander (C19 review reviewer-1/ui-2): the remote
            # error label carries the same message the ls_failed 'error' path
            # uses, so Up/Refresh dead-silence becomes a named failure.
            $self->_set_remote_error(sprintf(
                _t('Could not read remote directory %s: %s'), $want, $why));
            # A throw is not a coded rejection: with the target still set the
            # next tick would re-issue the same call and add another ERROR
            # line every tick (F4 ui review MINOR-9).  Drop the pending
            # target and stop AUTO retries; Refresh clears the block and
            # re-issues the listing.
            $self->{remote_desired} = undef;
            $self->{remote_blocked} = 1;
            # C3 review MINOR-1: an Entry navigation that throws still owns
            # its anchor - revert the bar against it (for an auto-browse
            # throw there is no anchor and this is a no-op).
            $self->_revert_remote_entry();
            $self->{ui_dirty} = 1;
        }
        return;
    }
    $self->{remote_inflight} = 1;
    $self->{ui_dirty} = 1;
}

# Forced remote re-listing - shared by the Refresh button and the F5
# accelerator (MINOR-3/C21).  Guarded exactly like the old inline handler:
# skip while a listing is in flight, clear a fatal block, and re-issue the
# CURRENT directory even though desired == path - that forced re-list is the
# manual recovery path after a fatal (plan 2 p.9/p.15).
sub _remote_refresh {
    my ($self) = @_;
    return if $self->{remote_inflight};
    $self->{remote_blocked} = 0;
    $self->{remote_desired} = $self->{remote_path} // '/';
    $self->{ui_dirty} = 1;
    $self->_maybe_browse(1);
}

# C3 (D7): Enter in the remote path bar - optimistic navigation.  The typed
# text becomes the pending anchor (a failed listing reverts against it),
# the fatal block is cleared like on the Up/Refresh buttons, and the listing
# is FORCED: typing the current directory on purpose must still re-list it
# (the auto dedup would swallow it).  ls_done commits the target and syncs
# the Entry; ls_failed / bad_remote_base revert it (see _revert_remote_entry).
# While a listing or a transfer owns the session the target simply stays
# pending - _tick's _maybe_browse retries it when the session frees up.
sub _remote_entry_go {
    my ($self) = @_;
    return if $self->{destroyed} || $self->{closing};
    my $typed = $self->{gui}{lbl_remote_path}->get_text();
    if ($typed eq '') {
        # C3 ui review NIT-2: an EMPTY bar is a silent no-op, not a refused
        # path - the current directory goes back instead of navigating to ''
        # and earning a bare 'Invalid remote path: ' (symmetric with
        # _local_entry_go).
        $self->{gui}{lbl_remote_path}->set_text($self->{remote_path} // '/');
        return;
    }
    $self->{remote_pending} = $typed;
    $self->{remote_blocked} = 0;
    $self->{remote_desired} = $typed;
    $self->{ui_dirty} = 1;
    $self->_maybe_browse(1);
}

# C3 (D7): put the remote path bar back to the last successful listing when
# the pending Entry navigation failed.  Only while the bar still shows what
# we asked for - if the user typed somewhere else in the meantime, that
# newer edit survives (plan risk R4/C3: never clobber a newer edit).
sub _revert_remote_entry {
    my ($self) = @_;
    my $pending = delete $self->{remote_pending};
    return unless defined $pending;
    my $entry = $self->{gui}{lbl_remote_path};
    $entry->set_text($self->{remote_path} // '/')
        if $entry->get_text() eq $pending;
}

# Show at most ONE window per tick (plan 1.1.5): a fatal event's text wins,
# otherwise the planned-refusal list is joined into one info window.  The
# paused flag shields the tick loop while the modal runs (A.5): _tick returns
# immediately while paused, and paused is restored unconditionally.
sub _flush_dialogs {
    my ($self, $dialogs) = @_;
    return unless ref $dialogs eq 'ARRAY' && @$dialogs;
    my $fatal;
    for my $d (@$dialogs) {
        if (ref($d) eq 'HASH' && defined($d->{class})) { $fatal = $d; last; }
    }
    if ($fatal) {
        # _wMessage takes markup: escape the dynamic event text.
        $self->_show_message(__(defined($fatal->{msg}) ? $fatal->{msg} : ''),
            $fatal->{class} // 'w-error');
        return;
    }
    my @lines = map { ref($_) ? ($_->{msg} // '') : $_ } @$dialogs;
    return unless @lines;
    my $msg = join("\n", map { __(defined($_) ? $_ : '') } @lines);
    $self->_show_message($msg, 'w-info');
}

# Modal message wrapper.  Dynamic content is escaped by the caller via __()
# before it reaches here (_wMessage takes markup).  paused is raised for the
# duration and restored to its previous value even on exception (A.5).
sub _show_message {
    my ($self, $msg, $class) = @_;
    my $saved = $self->{paused};
    $self->{paused} = 1;
    eval { _wMessage($self->{window}, $msg, 1, 1, $class // 'w-error') };
    if ($@) { $self->_log(sprintf(_t('ERROR: %s'), $@)); }
    $self->{paused} = $saved;
}

# ---------------------------------------------------------------------------
# Local panel browser, selection collection, enqueue handlers
# ---------------------------------------------------------------------------

# Collect the selected rows of a panel TreeView into [{name,type,is_dir},...].
# get_selected_rows() returns undef when nothing is selected (probe-confirmed);
# every iterator is validated via get_iter() before use (stale paths ignored).
sub _selected_rows {
    my ($self, $tree) = @_;
    return [] unless ref $tree;
    my ($aref, $model) = $tree->get_selection()->get_selected_rows();
    return [] unless defined $aref && ref $aref eq 'ARRAY';
    my @rows;
    for my $path (@$aref) {
        my $it = eval { $model->get_iter($path) };
        next unless defined $it;
        push @rows, {
            name   => $model->get_value($it, 1),
            type   => $model->get_value($it, 3),
            is_dir => $model->get_value($it, 4),
        };
    }
    return \@rows;
}

# Fill one panel's ListStore from an entries array (already coded by the
# source: local_list sorts, ls_done entries are re-sorted here).  Columns
# (plan 1.1.3 + A.2): 0 icon-name, 1 name, 2 size, 3 type, 4 is_dir.  With
# $remote_dir_only, is_dir='1' ONLY for type 'dir' - a remote symlink to a
# directory stays '0' so it never navigates (plan 2 p.4); local entries carry
# the stat-resolved is_dir from local_list.  Returns the row count.
sub _fill_store {
    my ($self, $store, $entries, $remote_dir_only) = @_;
    $store->clear();
    my $sorted = sort_entries($entries);
    for my $e (@$sorted) {
        my $it = $store->append();
        my $type = defined($e->{type}) ? $e->{type} : '';
        my $is_dir = $remote_dir_only
            ? (($type eq 'dir') ? '1' : '0')
            : (($e->{is_dir}) ? '1' : '0');
        # Directories show no size: st_size of a directory entry is inode
        # metadata (a few KiB), meaningless to the user (ui review nit).
        $store->set($it,
            0 => _icon_for_type($type),
            1 => (defined($e->{name}) ? $e->{name} : ''),
            2 => ($is_dir eq '1' ? '' : format_size($e->{size})),
            3 => $type,
            4 => $is_dir);
    }
    return scalar @$sorted;
}

sub _fill_local_store {
    my ($self, $entries) = @_;
    my $n = $self->_fill_store($self->{gui}{store_local}, $entries, 0);
    # Empty store: swap the tree for the centered "Empty directory" label so
    # the label owns the whole panel body (ui review nit: it used to hug the
    # bottom edge under an empty tree).  The EventBox wrapper (M1) toggles
    # alongside the label so right-clicks reach the menu in an empty panel.
    if ($n > 0) { $self->{gui}{sw_local}->show(); $self->{gui}{eb_local_empty}->hide(); $self->{gui}{lbl_local_empty}->hide(); }
    else        { $self->{gui}{sw_local}->hide(); $self->{gui}{eb_local_empty}->show(); $self->{gui}{lbl_local_empty}->show(); }
}

sub _fill_remote_store {
    my ($self, $entries) = @_;
    my $n = $self->_fill_store($self->{gui}{store_remote}, $entries, 1);
    # Same tree/label/EventBox swap as the local panel (see _fill_local_store).
    if ($n > 0) { $self->{gui}{sw_remote}->show(); $self->{gui}{eb_remote_empty}->hide(); $self->{gui}{lbl_remote_empty}->hide(); }
    else        { $self->{gui}{sw_remote}->hide(); $self->{gui}{eb_remote_empty}->show(); $self->{gui}{lbl_remote_empty}->show(); }
}

# Translate a local_list error code into its msgid (A.4).
sub _local_error_reason {
    my ($code) = @_;
    $code = $code // '';
    return _t('not found')         if $code eq 'not_found';
    return _t('not a directory')   if $code eq 'not_dir';
    return _t('permission denied') if $code eq 'no_access';
    return _t('invalid path');
}

sub _set_local_error {
    my ($self, $text) = @_;
    return if $self->{destroyed};
    $self->{gui}{lbl_local_error}->set_text(defined($text) ? $text : '');
    $self->{gui}{lbl_local_error}->show();
}

sub _clear_local_error {
    my ($self) = @_;
    return if $self->{destroyed};
    $self->{gui}{lbl_local_error}->set_text('');
    $self->{gui}{lbl_local_error}->hide();
}

sub _set_remote_error {
    my ($self, $text) = @_;
    return if $self->{destroyed};
    $self->{gui}{lbl_remote_error}->set_text(defined($text) ? $text : '');
    $self->{gui}{lbl_remote_error}->show();
}

sub _clear_remote_error {
    my ($self) = @_;
    return if $self->{destroyed};
    $self->{gui}{lbl_remote_error}->set_text('');
    $self->{gui}{lbl_remote_error}->hide();
}

# Re-read the current local directory.  On failure the previous list and path
# stay untouched and only the error label appears (A.2).
sub _local_refresh {
    my ($self) = @_;
    my $path = $self->{local_cwd};
    my $r = local_list($path);
    if (ref($r) eq 'HASH' && $r->{ok}) {
        $self->_fill_local_store($r->{entries});
        $self->_clear_local_error();
        $self->{gui}{lbl_local_path}->set_text($path);
        $self->{gui}{lbl_local_path}->set_tooltip_text($path);
    } else {
        my $msg = sprintf(_t('Could not read the local directory %s: %s'),
            $path // '', _local_error_reason($r->{error} // ''));
        $self->_set_local_error($msg);
        # The label ellipsizes, so the full reason also rides the log -
        # parity with the remote ls_failed path (F4 ui review MINOR-2).
        $self->_log($msg);
        # C3 review NIT-2 (accepted as-is): a bar edit typed without Enter
        # may survive this failure; the next successful refresh re-syncs the
        # bar (the remote ls_failed path behaves the same without a pending
        # anchor), so any mismatch stays transient.
    }
    $self->_update_controls();
}

# C3 (D7) + ui review MINOR-1/NIT-2: Enter in the local path bar.  Symmetric
# with _remote_entry_go - the closing guard keeps a dying window's bar inert
# (a focused Entry could still fire even as the controls grey out), and an
# EMPTY bar is a silent no-op: the current directory goes back instead of
# navigating to '' and earning a bare 'Could not read the local directory :'.
sub _local_entry_go {
    my ($self) = @_;
    return if $self->{destroyed} || $self->{closing};
    my $typed = $self->{gui}{lbl_local_path}->get_text();
    if ($typed eq '') {
        $self->{gui}{lbl_local_path}->set_text($self->{local_cwd} // '');
        return;
    }
    $self->_local_goto($typed);
}

# Navigate into a local directory.  Only successful listings move local_cwd;
# a failed one keeps the current directory and shows the error label (A.2).
sub _local_goto {
    my ($self, $p) = @_;
    return unless defined $p;
    my $r = local_list($p);
    if (ref($r) eq 'HASH' && $r->{ok}) {
        $self->{local_cwd} = remote_norm($p);
        $self->_fill_local_store($r->{entries});
        $self->_clear_local_error();
        $self->{gui}{lbl_local_path}->set_text($self->{local_cwd});
        $self->{gui}{lbl_local_path}->set_tooltip_text($self->{local_cwd});
    } else {
        my $msg = sprintf(_t('Could not read the local directory %s: %s'),
            $p, _local_error_reason($r->{error} // ''));
        $self->_set_local_error($msg);
        $self->_log($msg);    # full reason, parity with _local_refresh (MINOR-2)
        # C3 (D7): the bar mirrors the CURRENT dir - put back the typed path
        # that failed the check (synchronous, so no newer edit to protect).
        $self->{gui}{lbl_local_path}->set_text($self->{local_cwd} // '');
        $self->{gui}{lbl_local_path}->set_tooltip_text($self->{local_cwd} // '');
    }
    $self->_update_controls();
}

# One Upload click = N enqueue calls (A.1): the overwrite flag is snapshotted
# HERE, once per click, and shared by every job of this click (OQ-2).  Each
# accepted enqueue also pushes its job onto job_mirror so request_start can
# log the local path the event itself does not carry.
sub _enqueue_selected_from_local {
    my ($self) = @_;
    my $m = $self->{manager};
    return unless $m;
    return unless defined $self->{remote_path};
    my $ow = $self->{gui}{chk_overwrite}->get_active ? 1 : 0;
    my $sel = $self->_selected_rows($self->{gui}{tree_local});
    return unless @$sel;

    my ($jobs, $rejected) = plan_requests(
        'upload', $ow, $self->{remote_path}, $self->{local_cwd}, $sel);
    for my $job (@$jobs) {
        my $rc = eval { $m->enqueue(%$job) };
        if ($rc) {
            $self->{queued}++;
            push @{ $self->{job_mirror} }, $job;
        }
        # rc==0: the core emitted an error event (bad_direction /
        # manager_shutdown); _apply_event handles it, nothing here to do.
    }
    # The selection is deliberately NOT reset, and _maybe_browse() is not
    # called directly - the next _tick retries once ui_busy clears (A.1).
    $self->_update_controls();
}

# One Download click (TODO MAJOR-1/C11): folders become one job each and the
# selected files/symlinks one grouped explicit-file job; the overwrite flag is
# snapshotted here, once per click, like the upload path.
sub _enqueue_selected_from_remote {
    my ($self) = @_;
    my $m = $self->{manager};
    return unless $m;
    return unless defined $self->{remote_path} && defined $self->{local_cwd};
    my $ow = $self->{gui}{chk_overwrite}->get_active ? 1 : 0;
    my $sel = $self->_selected_rows($self->{gui}{tree_remote});
    return unless @$sel;

    my ($jobs, $rejected) = plan_requests(
        'download', $ow, $self->{remote_path}, $self->{local_cwd}, $sel);
    for my $job (@$jobs) {
        my $rc = eval { $m->enqueue(%$job) };
        if ($rc) {
            $self->{queued}++;
            push @{ $self->{job_mirror} }, $job;
        }
    }
    # remote_blocked does NOT forbid enqueue: an explicit request makes the
    # core reconnect on the next pump (A.1); a new fatal shows a new dialog.
    $self->_update_controls();
}

# ---------------------------------------------------------------------------
# C5: context-menu file operations (Create directory / Rename / Delete)
# ---------------------------------------------------------------------------

# Right-click on one panel's TreeView (D4).  The handler does its own
# hit-test: a clicked row that is NOT selected becomes the ONLY selection
# (the action then targets what was clicked, never a stale multi-selection);
# a clicked row that IS selected keeps the whole selection; an empty area
# leaves the selection untouched.  The menu is transient - its sensitivity
# is computed HERE, not in _update_controls (A.3), and it follows WHERE the
# user clicked (D4): Create is always live (a directory-level action, D3);
# Rename/Delete act on the selection and stay greyed out for an empty-area
# click even when rows are selected; Rename additionally needs a SINGLE
# selection (D2).  Returns 1 for the right button (consumed), 0 for every
# other button so the default TreeView behaviour (selection, focus) runs.
sub _on_context_menu {
    my ($self, $panel, $ev) = @_;
    return 0 unless defined $ev && $ev->button == 3;
    return 1 if $self->{destroyed} || $self->{closing};
    my $tree = $self->{gui}{"tree_$panel"};
    return 0 unless ref $tree;

    my ($path) = $tree->get_path_at_pos($ev->x, $ev->y);
    my $on_row = defined $path;
    if ($on_row) {
        my ($aref) = $tree->get_selection()->get_selected_rows();
        my @cur = (ref $aref eq 'ARRAY') ? @$aref : ();
        my $hit = grep { "$_" eq "$path" } @cur;
        if (!$hit) {
            # D4: right-click on an unselected row selects it ALONE.
            $tree->get_selection()->unselect_all();
            $tree->get_selection()->select_path($path);
        }
    }

    my $rows = $self->_selected_rows($tree);
    my $n = scalar @$rows;
    my @items = (
        {
            label     => _t('Create directory'),
            # C5 ui review m1: a REMOTE create needs the live listing's
            # directory (remote_path, D3) - before the first ls completes
            # _on_create_dir would be a silent no-op, so grey it out.  The
            # local panel always has its cwd.
            sensitive => ($panel eq 'local' || defined $self->{remote_path}) ? 1 : 0,
            code      => sub { $self->_on_create_dir($panel) },
        },
        { separator => 1 },
        {
            label     => _t('Rename'),
            sensitive => ($on_row && $n == 1) ? 1 : 0,
            code      => sub { $self->_on_rename($panel) },
        },
        {
            label     => _t('Delete'),
            sensitive => ($on_row && $n >= 1) ? 1 : 0,
            code      => sub { $self->_on_delete($panel) },
        },
    );
    _wPopUpMenu(\@items, $ev);
    return 1;
}

# C5: validate one NAME typed into a create/rename prompt (D2/D3).  Trims
# the surrounding whitespace and requires a single path component (no '/',
# no control characters, not '.' or '..').  Returns ($name, $state): 'ok'
# with the usable name, 'empty' for a blank entry (a silent no-op) or 'bad'
# with the trimmed name (the caller logs the refusal).  _wEnterValue's
# Cancel (undef) is handled by the caller before this runs.
sub _fsop_check_name {
    my ($typed) = @_;
    my $name = defined $typed ? $typed : '';
    $name =~ s/\A\s+//;
    $name =~ s/\s+\z//;
    return ($name, 'empty') if $name eq '';
    return ($name, 'bad') if $name eq '.' || $name eq '..';
    return ($name, 'bad') if $name =~ m{/};
    return ($name, 'bad') if $name =~ /[\x00-\x1f\x7f]/;
    return ($name, 'ok');
}

# C5 D3: "Create directory" - one new subdirectory in the panel's CURRENT
# directory.  Local: the synchronous helper, then a re-list.  Remote: fs_op
# mkdir (the terminal event logs the result and re-lists).  A malformed name
# is logged and nothing is created.
sub _on_create_dir {
    my ($self, $panel) = @_;
    return if $self->{destroyed} || $self->{closing};
    my $typed = _wEnterValue($self->{window},
        _t('Create directory'), _t('Directory name:'), '');
    return unless defined $typed;
    my ($name, $state) = _fsop_check_name($typed);
    return if $state eq 'empty';
    if ($state eq 'bad') {
        $self->_log(sprintf($panel eq 'local'
            ? _t('Invalid local path: %s') : _t('Invalid remote path: %s'),
            $name));
        return;
    }
    if ($panel eq 'local') {
        my $path = remote_child($self->{local_cwd} // '/', $name);
        my $r = local_mkdir($path);
        if ($r->{ok}) {
            $self->_log(sprintf(_t('Created directory: %s'), $path));
            $self->_local_refresh();
        } else {
            $self->_log(_fsop_error_text($r->{error}, $path));
        }
    } else {
        return unless defined $self->{remote_path};
        $self->_fsop_submit(op => 'mkdir',
            path => remote_child($self->{remote_path}, $name));
    }
}

# C5 D2: rename the SINGLE selected entry (the menu item is insensitive on
# any other selection count).  Local: the synchronous helper, then a re-list.
# Remote: fs_op rename - the manager prechecks the destination (ls -ln), so
# a collision fails with 'exists' without overwriting anything.
sub _on_rename {
    my ($self, $panel) = @_;
    return if $self->{destroyed} || $self->{closing};
    my $tree = $self->{gui}{"tree_$panel"};
    return unless ref $tree;
    my $rows = $self->_selected_rows($tree);
    return unless @$rows == 1;
    my $row = $rows->[0];
    my $typed = _wEnterValue($self->{window},
        _t('Rename'), _t('Rename to'), $row->{name});
    return unless defined $typed;
    my ($name, $state) = _fsop_check_name($typed);
    return if $state eq 'empty';
    if ($state eq 'bad') {
        $self->_log(sprintf($panel eq 'local'
            ? _t('Invalid local path: %s') : _t('Invalid remote path: %s'),
            $name));
        return;
    }
    return if $name eq $row->{name};    # same name: nothing to do
    if ($panel eq 'local') {
        my $src = remote_child($self->{local_cwd} // '/', $row->{name});
        my $dst = remote_child($self->{local_cwd} // '/', $name);
        my $r = local_rename($src, $dst);
        if ($r->{ok}) {
            $self->_log(sprintf(_t('Renamed %s to %s'), $src, $dst));
            $self->_local_refresh();
        } else {
            $self->_log(_fsop_error_text($r->{error}, $src));
        }
    } else {
        return unless defined $self->{remote_path};
        $self->_fsop_submit(op => 'rename',
            path   => remote_child($self->{remote_path}, $row->{name}),
            target => remote_child($self->{remote_path}, $name));
    }
}

# C5 D1+D5: delete the selected entries - ONE confirmation for the whole
# selection (default 'no'), then one operation per item.  Local: the
# synchronous helper per item (a symlink unlinks, an empty dir rmdirs, a
# non-empty dir is refused with 'not_empty'), then ONE re-list.  Remote: one
# fs_op per item, sequenced by the UI queue (the manager's session is
# strictly sequential); the batch summary lands when the queue drains.
sub _on_delete {
    my ($self, $panel) = @_;
    return if $self->{destroyed} || $self->{closing};
    my $tree = $self->{gui}{"tree_$panel"};
    return unless ref $tree;
    my $rows = $self->_selected_rows($tree);
    return unless @$rows;
    # C5 review MINOR-1: a second REMOTE delete while the previous batch is
    # still draining would overwrite fsop_batch - the old results would be
    # counted into the new batch and the first summary lost.  Refuse with
    # the manager's own busy wording (same msgid as the fsop_busy event);
    # the local branch touches no fsop state and stays unguarded.
    if ($panel eq 'remote'
        && ($self->{fsop_inflight} || @{ $self->{fsop_queue} }
            || (ref $self->{fsop_batch} eq 'HASH'))) {
        $self->_log(_t('The connection is busy, try again later'));
        # ui review MINOR-1: the log pane is collapsed by default, so the
        # refusal also rides the status bar (same pattern as the fatal
        # branch) - otherwise the click looks like a dead menu item.
        $self->_set_status(_t('The connection is busy, try again later'));
        return;
    }
    return unless $self->_show_confirm(_t('Delete the selected item(s)?'));

    if ($panel eq 'local') {
        my ($ok, $fail) = (0, 0);
        for my $row (@$rows) {
            my $path = remote_child($self->{local_cwd} // '/', $row->{name});
            my $r = local_delete($path);
            if ($r->{ok}) {
                $self->_log(sprintf(_t('Deleted: %s'), $path));
                $ok++;
            } else {
                $self->_log(_fsop_error_text($r->{error}, $path));
                $fail++;
            }
        }
        if (@$rows > 1) {
            $self->_log(sprintf(_t('Deleted %s. Failed: %s.'), $ok, $fail));
        }
        $self->_local_refresh();
        return;
    }

    return unless defined $self->{remote_path};
    # One confirm, then the queue: the first fs_op goes out now, the rest
    # drain one per terminal event (see _fsop_submit/_fsop_next).  is_dir is
    # '1' ONLY for real remote directories (a symlink stays '0' and unlinks
    # like a file, plan 2 p.4).
    $self->{fsop_batch} = { total => scalar(@$rows), ok => 0, fail => 0 };
    for my $row (@$rows) {
        my $rc = $self->_fsop_submit(
            op   => ((defined($row->{is_dir}) && $row->{is_dir} eq '1')
                    ? 'rmdir' : 'rm'),
            path => remote_child($self->{remote_path}, $row->{name}));
        # A synchronous refusal (fsop_busy / bad_remote_base / shutdown)
        # already emitted its coded error event AND dropped the batch - stop
        # queuing so the refusal is not repeated once per row.
        last unless $rc;
    }
    return;
}

# C5: queue ONE remote file operation.  The manager's sftp session is
# strictly sequential - a parallel fs_op is rejected with fsop_busy - so the
# UI drains its own queue: the first call goes out immediately, the rest wait
# for the terminal event (fsop_done/fsop_failed -> _fsop_next at end of
# tick).  Returns 1 when the op was accepted or queued; 0 on a synchronous
# refusal, which already emitted its coded error event AND dropped the whole
# batch (the queue must not stall or spin on refusals that produce no
# terminal event).  A THROWN exception is logged and drops the batch the
# same way (fs_op answers refusals with coded events, so a die is an
# internal bug - C5 review MINOR-2); the no-manager branch resets for the
# same "a refusal drops the batch" contract (NIT-2).
sub _fsop_submit {
    my ($self, %args) = @_;
    my $m = $self->{manager};
    if (!$m) {
        @{ $self->{fsop_queue} } = ();
        $self->{fsop_batch} = undef;
        return 0;
    }
    if ($self->{fsop_inflight}) {
        push @{ $self->{fsop_queue} }, {
            op   => $args{op},
            path => $args{path},
            ($args{op} eq 'rename' ? (target => $args{target}) : ()),
        };
        return 1;
    }
    my $rc = eval { $m->fs_op(%args) };
    if (!$rc) {
        # MINOR-2 (C5 review): a die from fs_op must not vanish - log it
        # (the _tick/_maybe_browse pattern) and drop the batch like any
        # refusal.  A plain coded rejection leaves $@ empty.
        my $why = $@;
        if ($why) {
            $why =~ s/\s+\z//;
            $self->_log(sprintf(_t('ERROR: %s'), $why));
        }
        @{ $self->{fsop_queue} } = ();
        $self->{fsop_batch} = undef;
        return 0;
    }
    $self->{fsop_inflight} = 1;
    return 1;
}

# C5: end-of-tick drain of the remote fs-op queue.  Submits the next queued
# op, or finishes the batch: the multi-delete summary (counts - the per-item
# lines above already name every file) and a forced re-list when anything
# succeeded, so the tree shows the result.
sub _fsop_next {
    my ($self) = @_;
    $self->{fsop_inflight} = 0;
    my $next = shift @{ $self->{fsop_queue} };
    if (ref $next eq 'HASH') {
        $self->_fsop_submit(%$next);
        return;
    }
    my $b = $self->{fsop_batch};
    $self->{fsop_batch} = undef;
    if (ref $b eq 'HASH' && ($b->{total} // 0) > 1) {
        $self->_log(sprintf(_t('Deleted %s. Failed: %s.'),
            $b->{ok} // 0, $b->{fail} // 0));
    }
    if (delete $self->{fsop_refresh}) {
        $self->_remote_refresh();
    }
    return;
}

# C5: the per-operation success line (fsop_done; the local inline actions
# build the same strings).  $target is the rename destination (rename only).
# The defensive last branch names an op the UI never sends (the manager
# rejects bad_op before an operation can run, so it is unreachable in
# practice) rather than dropping the line.
sub _fsop_done_text {
    my ($op, $path, $target) = @_;
    $op = defined $op ? $op : '';
    $path = defined $path ? $path : '';
    if ($op eq 'mkdir') {
        return sprintf(_t('Created directory: %s'), $path);
    } elsif ($op eq 'rename') {
        return sprintf(_t('Renamed %s to %s'),
            $path, defined $target ? $target : '');
    } elsif ($op eq 'rm' || $op eq 'rmdir') {
        return sprintf(_t('Deleted: %s'), $path);
    }
    return sprintf(_t('Unsupported operation: %s'), $op);
}

# C5: map a coded FS-op failure to its log line.  'exists' and 'not_empty'
# have dedicated msgids (shared by the local helpers and the fsop codes);
# anything else - the generic 'error', which carries no reason of its own -
# names the path under the generic fsop msgid.  'bad_path' cannot reach the
# local handlers (the path is built from the current directory and a
# validated name), so it falls through to the generic line too.
sub _fsop_error_text {
    my ($code, $path) = @_;
    $code = defined $code ? $code : '';
    $path = defined $path ? $path : '';
    return _t('A file or directory with that name already exists.')
        if $code eq 'exists';
    return _t('Cannot delete a non-empty directory.')
        if $code eq 'not_empty';
    return sprintf(_t('File operation failed: %s'), $path);
}

# ---------------------------------------------------------------------------
# Control sensitivity (single writer: every set_sensitive lives here, A.3)
# ---------------------------------------------------------------------------

sub _update_controls {
    my ($self) = @_;
    return if $self->{destroyed};
    my $g = $self->{gui};
    my $m = $self->{manager};
    my $phase = $m ? ($m->phase() // '') : '';
    my $closing = $self->{closing};

    my $local_sel  = $self->_selected_rows($g->{tree_local});
    my $remote_sel = $self->_selected_rows($g->{tree_remote});

    # Download sensitivity reuses the planner: any non-empty selection of
    # folders and/or files is plannable (TODO MAJOR-1/C11).
    my ($dl_jobs, $dl_rejected) = plan_requests(
        'download', 1, $self->{remote_path}, $self->{local_cwd}, $remote_sel);
    my $remote_sel_ok = (@$dl_jobs > 0 && @$dl_rejected == 0) ? 1 : 0;

    $g->{btn_local_up}->set_sensitive(
        (defined($self->{local_cwd}) && $self->{local_cwd} ne '/' && !$closing) ? 1 : 0);
    $g->{btn_local_refresh}->set_sensitive($closing ? 0 : 1);
    $g->{tree_local}->set_sensitive($closing ? 0 : 1);
    # C3 ui review MINOR-1: the path Entries join the grey-out - a focused
    # bar could otherwise still fire Enter during the close phase (the
    # activate helpers guard too; this keeps the whole surface in agreement).
    $g->{lbl_local_path}->set_sensitive($closing ? 0 : 1);
    # MINOR-4/MINOR-5: the remote navigation controls show the busy state
    # instead of dying silently.  nav_busy covers a listing in flight or a
    # transfer that keeps a navigation target pending (OQ-3 deferral);
    # nav_pending is a queued target that differs from the displayed listing.
    # While either holds, Refresh greys out (its click would be a no-op the
    # core never sees) and Up stays disabled until the target lands.  After a
    # fatal remote_blocked takes over: Up dies, Refresh is the manual
    # recovery path (plan 2 p.9/p.15).
    my $nav_busy = ($self->{active} || $self->{queued} > 0
        || $self->{remote_inflight}) ? 1 : 0;
    my $nav_pending = (defined($self->{remote_desired})
        && (!defined($self->{remote_path})
            || remote_norm($self->{remote_desired}) ne $self->{remote_path})) ? 1 : 0;

    $g->{btn_remote_up}->set_sensitive(
        ($m && defined($self->{remote_path}) && $self->{remote_path} ne '/'
            && !$closing && !$self->{remote_blocked}
            && !$nav_busy && !$nav_pending) ? 1 : 0);
    $g->{btn_remote_refresh}->set_sensitive(
        ($m && !$closing && !$nav_busy) ? 1 : 0);
    $g->{tree_remote}->set_sensitive($closing ? 0 : 1);
    # C3 ui review MINOR-1: the remote path Entry joins the grey-out too.
    $g->{lbl_remote_path}->set_sensitive($closing ? 0 : 1);
    $g->{btn_upload}->set_sensitive(
        ($m && defined($self->{remote_path}) && !$closing && @$local_sel) ? 1 : 0);
    $g->{btn_download}->set_sensitive(
        ($m && defined($self->{local_cwd}) && defined($self->{remote_path})
            && !$closing && $remote_sel_ok) ? 1 : 0);
    # C5 review MINOR-3: fs ops (delete/rename/create) are cancellable by
    # the manager too (fsop_failed{cancelled}), so Cancel must light up
    # while a batch is in flight or queued - otherwise a mistaken batch
    # could not be stopped.
    $g->{btn_cancel}->set_sensitive(
        ($m && !$closing
            && ($self->{active} || $self->{queued} > 0 || $self->{remote_inflight}
                || $self->{fsop_inflight} || @{ $self->{fsop_queue} }
                || $phase eq 'connecting' || $phase eq 'transferring')) ? 1 : 0);
    $g->{btn_close}->set_sensitive($closing ? 0 : 1);
    # MINOR-1 (C20 ui review): with the synchronous 'Closing...' grey
    # surface the checkbox was the only control left live; grey it too so
    # the whole control surface agrees (its value is only read on an
    # Upload/Download click, which closing already blocks).
    $g->{chk_overwrite}->set_sensitive($closing ? 0 : 1);

    # One base tooltip (TODO MAJOR-1/C11): folders AND files are both
    # plannable now, so the old folder-only hint is gone.
    $g->{btn_download}->set_tooltip_text(
        _t('Download the selected remote item(s) to the current local directory'));
}

# ---------------------------------------------------------------------------
# Logging, status, close/destroy lifecycle
# ---------------------------------------------------------------------------

# Append a line to the in-memory log (trimmed to ~2000 entries) and to the
# window's TextView.  Never contains secrets (plan design rules).  The
# visible buffer is capped together with the journal: once past the trim
# threshold it is rebuilt from the trimmed journal via set_text, at most
# once per ~200 further lines.  get_iter_at_line is deliberately NOT used -
# the Gtk3 binding takes different arguments than the C API (F4 review).
sub _log {
    my ($self, $line) = @_;
    return if $self->{destroyed};
    $line = '' unless defined $line;
    push @{ $self->{log} }, $line;
    my $trimmed = 0;
    if (@{ $self->{log} } > 2000) {
        shift @{ $self->{log} } while @{ $self->{log} } > 2000;
        $trimmed = 1;
    }
    my $buf = $self->{gui}{log_buffer};
    return unless ref $buf;
    $buf->insert($buf->get_end_iter(), $line . "\n");
    $self->{log_since_sync} = ($self->{log_since_sync} // 0) + 1;
    if ($trimmed && $self->{log_since_sync} >= 200) {
        # Rebuild the whole buffer from the trimmed journal: exact, and rare
        # enough (a re-sync needs ~200 further lines) to stay cheap.
        $buf->set_text(join("\n", @{ $self->{log} }) . "\n");
        $self->{log_since_sync} = 0;
    }
}

sub _set_status {
    my ($self, $text) = @_;
    return if $self->{destroyed};
    $text = '' unless defined $text;
    $self->{gui}{lbl_status}->set_text($text);
    # The status label ellipsizes (ui review C19): long fatal reasons
    # (hostkey_changed and friends) lose their tail on narrow windows, so
    # the same text also rides the tooltip - the convention already used
    # for lbl_connection and lbl_local_path.
    $self->{gui}{lbl_status}->set_tooltip_text($text);
}

# Confirmation wrapper (A.5): paused is raised for the dialog's duration and
# restored unconditionally; on exception the answer defaults to 'no' so a
# broken dialog can never close the window implicitly.
sub _show_confirm {
    my ($self, $msg) = @_;
    my $saved = $self->{paused};
    $self->{paused} = 1;
    my $yes = 0;
    eval { $yes = _wConfirm($self->{window}, __($msg), 'no') ? 1 : 0 };
    if ($@) { $self->_log(sprintf(_t('ERROR: %s'), $@)); $yes = 0; }
    $self->{paused} = $saved;
    return $yes;
}

# MINOR-3 (C21): window key-press accelerators.  Escape routes through
# _on_close - the same path as the Close button / WM delete, so an
# in-progress confirmation still applies and the closing guard keeps it
# idempotent; F5 refreshes BOTH panels (local re-list + forced remote
# re-list).  Numeric keyvals match the house style (PACConfig.pm:604):
# GDK_KEY_Escape=65307, GDK_KEY_F5=65474 (probe 2026-12-31).  Returns 1
# when the key was consumed, 0 to let it propagate.
sub _on_key_press {
    my ($self, $ev) = @_;
    my $kv = $ev->keyval;
    if ($kv == 65307) {              # Escape
        # C3 (D6): with a path Entry focused, Escape reverts the bar to the
        # current path and pulls the focus back out instead of closing the
        # window.  When a modal (the close prompt and friends) is open the
        # focus sits in the dialog, so this guard cannot fire and Escape
        # keeps riding _on_close - the busy confirmation still applies.
        my $bar = $self->_focused_path_bar();
        if (defined $bar) {
            $self->{gui}{$bar}->set_text(
                $bar eq 'lbl_local_path'
                    ? ($self->{local_cwd} // '')
                    : ($self->{remote_path} // '/'));
            if ($bar eq 'lbl_remote_path') {
                # C3 review MINOR-2 (+ ui review MINOR-2): an Enter navigation
                # deferred while the session was busy must not survive Escape
                # - the next free tick would re-issue it and re-sync the bar
                # to the typed path, silently undoing the revert.  Consume the
                # anchor and re-aim the deferred target at the current listing
                # ONLY when the anchor exists: a deferred target from the Up
                # button (OQ-3 queue) has no anchor and belongs to the user,
                # not to this bar.  (A listing already in flight is NOT
                # recalled - ls_done still commits it, recalling that would
                # need a cancel request.)
                my $had_anchor = delete $self->{remote_pending};
                if (defined $had_anchor) {
                    $self->{remote_desired} = $self->{remote_path} // '/';
                    $self->{ui_dirty} = 1;
                }
            }
            my $tree = $bar eq 'lbl_local_path'
                ? $self->{gui}{tree_local} : $self->{gui}{tree_remote};
            $tree->grab_focus() if defined $tree;
            return 1;
        }
        $self->_on_close;
        return 1;
    }
    if ($kv == 65474) {              # F5
        return 0 if $self->{closing} || $self->{destroyed};
        # C3 (D6): F5 keeps refreshing both panels even with an Entry
        # focused; the refresh re-syncs the bar text to the (possibly
        # changed) current path via the existing sync points.
        $self->_local_refresh();
        $self->_remote_refresh();
        return 1;
    }
    return 0;
}

# C3 (D6): which path bar (gui key) holds the keyboard focus, or undef.
# The window only exists in a real GUI run; headless stubs have no bar, so
# the Escape guard simply never fires there.
sub _focused_path_bar {
    my ($self) = @_;
    my $g = $self->{gui};
    return unless ref($g) eq 'HASH' && defined $g->{window};
    my $focus = $g->{window}->get_focus();
    return unless defined $focus;
    for my $key ('lbl_local_path', 'lbl_remote_path') {
        return $key
            if defined $g->{$key} && "$focus" eq "$g->{$key}";
    }
    return;
}

# Close button / delete-event handler (plan 1.1.8).  ALWAYS returns 1: only
# this function (or shutdown_all) destroys the window.
sub _on_close {
    my ($self) = @_;
    return 1 if $self->{closing};

    # C5 review MINOR-3: fs ops count as busy too - closing mid-batch must
    # confirm and cancel (the manager ends it with fsop_failed{cancelled},
    # which the UI handles) instead of silently dropping the queue.
    my $busy    = $self->{active} || $self->{queued} > 0
        || $self->{fsop_inflight} || @{ $self->{fsop_queue} };
    my $listing = $self->{remote_inflight};
    # A listing accepted while the session is still connecting/opening (the
    # open flow primes remote_desired='/' and the first tick connects on
    # demand) is not "a directory listing in progress" from the user's point
    # of view - the connection itself is what is pending (ui review nit).
    my $phase    = (defined $self->{manager}) ? ($self->{manager}->phase() // '') : '';
    my $settling = ($phase eq 'init' || $phase eq 'connecting');

    if ($busy) {
        my $yes = $self->_show_confirm(
            _t('A transfer is in progress. Cancel it and close the window?'));
        return 1 unless $yes;
    } elsif ($listing) {
        my $yes = $self->_show_confirm(
            $settling
            ? _t('A connection is being established. Close the window anyway?')
            : _t('A directory listing is in progress. Close the window anyway?'));
        return 1 unless $yes;
    }

    # MINOR-6 (cheap part): acknowledge the close on the status bar BEFORE
    # the teardown, which can block for seconds (shutdown waits for the
    # child).  The teardown itself runs from an idle callback so GTK gets a
    # main-loop iteration to paint the 'Closing...' status and the greyed
    # controls first - a synchronous shutdown would freeze the window before
    # a single frame was drawn.  The deferral is safe against re-entry:
    # _on_close stops on the closing flag, the pump tick stops on it too,
    # and _destroy is idempotent (an external WM destroy just wins the race;
    # shutdown_all likewise).
    $self->{closing} = 1;
    $self->_set_status(_t('Closing...'));
    $self->_update_controls();
    Glib::Idle->add(sub {
        eval { $self->{manager}->cancel() }   if $busy && $self->{manager};
        eval { $self->{manager}->shutdown() } if $self->{manager};
        $self->_destroy();
        return 0;
    });
    return 1;
}

# Window destroy handler (insurance against external closes).
sub _on_destroy {
    my ($self) = @_;
    $self->_destroy();
}

# Exact teardown order (A.5): idempotent; remove+nul the pump source BEFORE
# shutdown so no tick can re-enter; shutdown the manager (drops the queue and
# kills the child exactly once); wipe the auth secrets; drop the registry slot
# only if it still points at THIS object; destroy the window (its 'destroy'
# signal re-enters _destroy, which returns immediately).
sub _destroy {
    my ($self) = @_;
    return if $self->{destroyed};
    $self->{destroyed} = 1;
    $self->{closing} = 1;

    if (defined $self->{pump_source}) {
        eval { Glib::Source->remove($self->{pump_source}) };
        $self->{pump_source} = undef;
    }
    my $m = $self->{manager};
    eval { $m->shutdown() } if $m;
    if ($m) {
        eval {
            if (ref($m->{auth}) eq 'HASH') {
                $m->{auth}{password}   = '';
                $m->{auth}{passphrase} = '';
                delete $m->{auth};
            }
            $m->{queue} = [];
        };
    }
    $self->{manager} = undef;
    delete $WINDOWS{$self->{uuid}}
        if ref($WINDOWS{$self->{uuid}}) && $WINDOWS{$self->{uuid}} == $self;
    $self->{window}->destroy() if ref $self->{window};
}

# Exit hook (called by PACMain::_quitProgram): every open window is torn down
# without dialogs (A.5).  Class method; the copy of the keys protects against
# _destroy() deleting slots mid-loop.
sub shutdown_all {
    my ($class) = @_;
    my @keys = keys %WINDOWS;
    for my $k (@keys) {
        my $w = $WINDOWS{$k};
        next unless ref $w;
        $w->{closing} = 1;
        if ($w->{active} || $w->{queued} > 0) {
            eval { $w->{manager}->cancel() } if $w->{manager};
        }
        $w->_destroy();
    }
    %WINDOWS = ();
    return 1;
}

1;

__END__

=head1 AUTHOR

Artem Naumov <simper@outlook.com>

=head1 LICENSE

GPL-3.0-or-later, see the header of this file.

