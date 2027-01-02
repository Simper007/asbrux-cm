package PACFileTransfer;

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

# F4: headless core for the SSH file-transfer window (two panels, upload and
# download in one window).  The GUI lives in PACFileTransferUI.pm and drives
# the state machine below from a Glib::Timeout pump.
#
# DESIGN RULES (owner decisions recorded in TODO.md, F4 section):
#   * No Gtk3, no Glib, no PACUtils here - every function is headless and
#     testable without a display.  Expect is required lazily inside the
#     default spawn callback only.
#   * Transport is the system OpenSSH 'sftp' binary over a persistent
#     per-window session (OQ: no Net::SFTP::Foreign, no sshpass, no new CPAN
#     dependencies).  argv is always a LIST - never a shell string.
#   * Secrets (passwords, passphrases) exist only in RAM and are only ever
#     written to the child's stdin through Expect with stdout logging
#     disabled.  They never appear in argv, in the child environment, in
#     logs or in error/warning payloads (all coded entries carry names,
#     paths and sizes only).
#   * Recursion in v1 (OQ-2): selecting a folder transfers it recursively -
#     remote 'mkdir' per missing directory on upload, a recursive 'ls -ln'
#     walk on download.  Per-file progress only (OQ-6): sftp gives no
#     byte-level progress, so the state machine reports N/M plus the current
#     file name and size.
#   * Existing targets are skipped by default (OQ-1); the per-request
#     'overwrite' flag switches to overwriting.
#   * Symlinks are COPIED (owner decision, revision OQ-4): local symlinks
#     resolve to their target (file content copied, directory recursed with
#     a device:inode cycle guard); broken symlinks are skipped with a coded
#     warning.  Remote symlinks are handed to 'get', which follows them
#     server-side.
#   * Host-key handling respects defaults{'auto accept key'} (OQ-5):
#     accept-new (unknown keys answered 'yes' once) vs strict (refused).
#     A CHANGED host key is always a fatal error - known_hosts is never
#     edited automatically (owner decision, revision OQ-2).
#   * The state machine NEVER calls exit (unlike asbru_conn): every abort
#     path returns through _close_session(), which hard-closes the child
#     exactly once.  Tests assert the exactly-once contract (lesson B1/B6/B7).
#   * One active transfer per window; further requests are queued FIFO
#     (owner decision, revision OQ-5).  Cancel aborts the active request,
#     sends Ctrl-C to interrupt a running file transfer, closes the session
#     and drops the queued requests (reported in the summary).
#   * Remote-panel browsing (owner decision, 2026-12-30): browse_ls() runs
#     ONE 'ls -ln' per call OUTSIDE the request lifecycle - it never enters
#     the FIFO, is refused while a request is active/queued or another
#     browse is in flight (browse_busy), connects on demand, and has no
#     per-ls deadline (the prompt returns or the session dies).  Cancel
#     sends it no Ctrl-C; shutdown drops it silently.

use strict;
use warnings;
use utf8;

use Exporter 'import';
use File::Basename qw(basename);
use File::Path ();
use Time::HiRes qw(time);

our @EXPORT_OK = qw(
    evaluate_gate
    resolve_auth
    build_sftp_argv
    quote_sftp_arg
    parse_ls_long
    walk_local
    build_upload_plan
    build_download_plan
    new_transfer
);
our $VERSION = '1.0';

# Depth cap for the download BFS walk (TODO.md F4 decisions): a bind-mount
# loop or a pathological tree must not scan forever.
use constant _MAX_DEPTH   => 64;

# Extra seconds beyond the SSH ConnectTimeout before a connecting session is
# declared hung (ConnectTimeout only covers the TCP connect, not DNS or a
# silent peer).
use constant _CONNECT_GRACE => 20;

# Event log cap: the UI drains events every pump tick; the cap only protects
# against a UI that never drains (drop-oldest, never unbounded growth).
use constant _MAX_EVENTS => 5000;

# Per-tick expect() wait of the state machine.  MUST stay far below the
# driver's timer interval (PACFileTransferUI pumps from a 50 ms
# Glib::Timeout): a tick costs one blocked wait, and a wait as long as the
# interval leaves the GTK main loop no idle time to repaint (window freezes).
use constant _PUMP_TICK => 0.005;

# sftp prompt: "sftp> " at the start of a line (or start of buffer).  The
# leading anchor keeps filenames or listings that merely contain "sftp>"
# from ending a command wait early.
my $RE_PROMPT = qr/(?:\A|\n)sftp> ?/;

# Authentication prompts.  Anchored at the end of the buffer because a
# prompt is always the newest thing the child wrote.
my $RE_PASSPHRASE = qr/[pP]ass(?:phrase|word)?[^:\n]*:[ \t]*\z/i;
my $RE_PASSWORD   = $RE_PASSPHRASE;
my $RE_HOSTKEY_NEW     = qr/Are you sure you want to continue connecting/i;
my $RE_HOSTKEY_CHANGED = qr/REMOTE HOST IDENTIFICATION HAS CHANGED/i;

# Fatal connection-level failures (checked before the prompt on every wait).
my $RE_HOSTKEY_REFUSED = qr/Host key verification failed/i;
my $RE_CONN_LOST       = qr/Connection (?:closed|reset) by|Connection refused|Connection timed out|Network is unreachable|No route to host/i;
# K6: connect-phase variant - the SAME alternatives minus 'Connection timed
# out'.  A timed-out connect is reported as connect_timeout, never through
# this heuristic ('Connection lost' would be wrong there - the connection
# was never established): the expect list no longer wakes on it, a child
# that dies printing ssh's own timeout message is classified in
# _connect_death_reason, and a silent child runs out the deadline.
my $RE_CONNECT_LOST    = qr/Connection (?:closed|reset) by|Connection refused|Network is unreachable|No route to host/i;
my $RE_NAME_RESOLUTION = qr/Name or service not known|Could not resolve hostname|nodename nor servname/i;
my $RE_AUTH_DENIED     = qr/Permission denied/i;

# BUG-3: connect-phase death classification.  When the child dies while the
# connect wait is still running, Expect returns its leftover output as
# $before - the only place the child's error text survives (the session is
# hard-closed by then).  Scan it with the SAME patterns the live connect
# wait uses, in the live order ($RE_CONNECT_LOST: no 'Connection timed out'
# - ssh's own timeout message is classified as connect_timeout right below
# the scan, because the child usually dies before the deadline fires), and
# report the matched FRAGMENT only: $before may carry an echoed password,
# so the full leftover text is never returned or rendered.  Anything
# unrecognised falls back to the generic connect_failed; the technical
# death text rides along as log-only detail (see _fatal).
my @CONNECT_DEATH_CHECKS = (
    [ $RE_HOSTKEY_CHANGED => 'hostkey_changed' ],
    [ $RE_HOSTKEY_REFUSED => 'hostkey_refused' ],
    [ $RE_CONNECT_LOST    => 'connect_lost' ],
    [ $RE_NAME_RESOLUTION => 'dns_error' ],
    [ $RE_AUTH_DENIED     => 'auth_denied' ],
);

# Per-file failures: recorded, the scan/transfer continues.  The raw matched
# line is carried in the error args (names/paths only, never secrets).  The
# patterns mirror the exact strings OpenSSH's sftp prints (sftp.c /
# sftp-client.c): glob misses print  File "..." not found. , a non-regular
# download prints  download ...: not a regular file , mkdir prints
# remote mkdir "...": <reason> , and ls prints  Can't ls: "..." not found .
# Protocol-level refusals ride the same line (C4 review MINOR-2): a request
# the server cannot service prints  Bad message  or  Operation unsupported .
my $RE_FILE_FAIL = qr/Permission denied|No such file or directory|Not a directory|Is a directory|No space left on device|Disk quota exceeded|Read-only file system|not found|Too many matches|not a regular file|Failure|Couldn't|Bad message|Operation unsupported/i;

# Noise lines that parse_ls_long() silently drops before parsing entries.
my $RE_LS_NOISE = qr/^(?:sftp>|ls\s|Listing\b|total\s)/;

# Control characters rejected inside paths and arguments.  Tab (\x09) is a
# legal filename character and stays allowed.
my $RE_CTRL = qr/[\x00-\x08\x0a-\x1f\x7f]/;

###############################################################################
# Public API - gates and argument building
###############################################################################

=head1 NAME

PACFileTransfer - headless core for the SSH file-transfer window (F4)

=head1 DESCRIPTION

Two-panel file transfer (local | remote, both directions in one window) for
SSH connections, driven by the system OpenSSH C<sftp> binary over a
persistent Expect session.  This module is the headless half: menu gating,
auth resolution, argv construction, directory walking, listing parsing and
the transfer state machine.  The GTK half lives in PACFileTransferUI.pm.

=head2 evaluate_gate($cfg, $uuid)

Returns C<{ applicable, ok, reason }> for the connections-tree context menu.
C<applicable=0> means "do not show the item at all" (not a single normal
connection, or method is not SSH); C<applicable=1, ok=0> means "show it
grayed out" with C<reason> one of C<'proxy'> / C<'manual_auth'> (the GUI
maps the reason to a translated label suffix).

Proxy semantics follow asbru_conn: the connection key C<'use proxy'> is
0=follow global, 1=always, 2=never, 3=jump; the global mode lives in
C<defaults{'proxy'}> ('No'|'Proxy'|'Jump').  A transfer is proxy-effective
when C<use proxy> is 1 or 3, or when it is 0 and the global mode is
'Proxy'/'Jump'.

=cut

sub evaluate_gate {
    my ($cfg, $uuid) = @_;

    # The synthetic tree nodes are classified by their uuid alone: they never
    # exist in $cfg->{environments}, so this check precedes the lookup.
    if (($uuid // '') eq '__PAC__ROOT__') {
        return { applicable => 0, ok => 0, reason => 'root' };
    }
    if (($uuid // '') eq '__PAC_SHELL__') {
        return { applicable => 0, ok => 0, reason => 'shell' };
    }

    my $env = (ref $cfg eq 'HASH' && ref $$cfg{'environments'} eq 'HASH')
        ? $$cfg{'environments'}{$uuid // ''}
        : undef;

    if (!defined $env || ref $env ne 'HASH') {
        return { applicable => 0, ok => 0, reason => 'missing' };
    }
    if ($$env{'_is_group'}) {
        return { applicable => 0, ok => 0, reason => 'group' };
    }
    if (($$env{'method'} // '') ne 'SSH') {
        return { applicable => 0, ok => 0, reason => 'not_ssh' };
    }

    my $use_proxy = $$env{'use proxy'} // 0;
    # Read defaults into a temp first: indexing $$cfg{'defaults'} directly
    # would autovivify the caller's cfg hash when 'defaults' is missing.
    my $defaults = (ref $cfg eq 'HASH' && ref $$cfg{'defaults'} eq 'HASH')
        ? $$cfg{'defaults'} : {};
    my $global_proxy = $defaults->{'proxy'} // '';
    if ($use_proxy == 1 || $use_proxy == 3
        || ($use_proxy == 0 && ($global_proxy eq 'Proxy' || $global_proxy eq 'Jump'))) {
        return { applicable => 1, ok => 0, reason => 'proxy' };
    }
    if (($$env{'auth type'} // '') eq 'manual') {
        return { applicable => 1, ok => 0, reason => 'manual_auth' };
    }

    return { applicable => 1, ok => 1, reason => '' };
}

=head2 resolve_auth($env, $defaults)

Validates a DECRYPTED, variable-substituted environment record and returns
C<(\%auth, \@errors)>; C<\%auth> is undef when C<@errors> is non-empty.
The caller (UI layer) must hand over a dclone() copy it decrypted and
resolved itself (PACCryptStore::decrypt_env, substitution, KeePass masks) -
this function never touches the live config and never logs secret values.

C<\%auth> keys: C<user>, C<host>, C<port>, C<dest>, C<auth_type>
('userpass'|'publickey'), C<password>, C<key>, C<passphrase>,
C<auth_fallback>, C<accept_new>, C<connect_timeout>.  Error codes:
C<'bad_host'>, C<'bad_user'>, C<'bad_port'>, C<'no_password'>, C<'bad_pass'>,
C<'bad_key'>, C<'bad_passphrase'>, C<'bad_auth_type'>.

=cut

sub resolve_auth {
    my ($env, $defaults) = @_;
    my @errors;

    return (undef, [{ code => 'bad_auth_type', args => [] }])
        if ref $env ne 'HASH' || ref $defaults ne 'HASH';

    my $host = defined $$env{'ip'} ? $$env{'ip'} : '';
    my $user = defined $$env{'user'} ? $$env{'user'} : '';
    my $port = defined $$env{'port'} && length $$env{'port'} ? $$env{'port'} : 22;
    my $auth_type = $$env{'auth type'} // 'userpass';

    push @errors, { code => 'bad_host', args => [] }
        if !length $host || $host =~ $RE_CTRL || $host =~ /^\s|\s$/;
    push @errors, { code => 'bad_user', args => [] }
        if length $user && $user =~ $RE_CTRL;
    push @errors, { code => 'bad_port', args => [ "$port" ] }
        if !defined $port || "$port" !~ /\A[0-9]+\z/ || $port < 1 || $port > 65535;

    my $password = defined $$env{'pass'} ? $$env{'pass'} : '';
    my $passphrase = defined $$env{'passphrase'} ? $$env{'passphrase'} : '';
    my $key = defined $$env{'public key'} ? $$env{'public key'} : '';

    # '<<ASK_PASS>>' is AsbruX's runtime-ask sentinel; the headless core
    # cannot prompt the user, so it is treated as "no password" here and
    # the UI surfaces the error when the transfer is started.
    if ($auth_type eq 'userpass') {
        push @errors, { code => 'no_password', args => [] }
            if !length $password || $password eq '<<ASK_PASS>>';
    } elsif ($auth_type ne 'publickey') {
        push @errors, { code => 'bad_auth_type', args => [ "$auth_type" ] };
    }
    push @errors, { code => 'bad_key', args => [] } if length $key && $key =~ $RE_CTRL;
    push @errors, { code => 'bad_pass', args => [] } if length $password && $password =~ $RE_CTRL;
    push @errors, { code => 'bad_passphrase', args => [] } if length $passphrase && $passphrase =~ $RE_CTRL;

    return (undef, \@errors) if @errors;

    my $dest = length $user ? "$user\@$host" : $host;
    my $connect_timeout = $defaults->{'timeout connect'};
    $connect_timeout = 40 if !defined $connect_timeout || "$connect_timeout" !~ /\A[0-9]+\z/ || $connect_timeout < 1;

    my %auth = (
        user            => $user,
        host            => $host,
        port            => $port + 0,
        dest            => $dest,
        auth_type       => $auth_type,
        password        => $password,
        key             => $key,
        passphrase      => $passphrase,
        auth_fallback   => $$env{'auth fallback'} ? 1 : 0,
        accept_new      => $defaults->{'auto accept key'} ? 1 : 0,
        connect_timeout => $connect_timeout + 0,
    );

    return (\%auth, \@errors);
}

=head2 build_sftp_argv($auth)

Returns C<(\@argv, \@errors)> - a LIST for direct exec (never a shell
string).  Secret values are never placed in the list; passwords and
passphrases travel through the Expect session's stdin only.  Error codes:
C<'invalid_dest'> (destination starts with C<-> or contains control
characters), C<'bad_key'>.

=cut

sub build_sftp_argv {
    my ($auth) = @_;
    my @errors;

    return (undef, [{ code => 'bad_auth_type', args => [] }]) if ref $auth ne 'HASH';

    my $dest = $auth->{'dest'} // '';
    if (!length $dest || $dest =~ /\A-/ || $dest =~ $RE_CTRL) {
        push @errors, { code => 'invalid_dest', args => [] };
    }
    my $key = $auth->{'key'} // '';
    if (length $key && $key =~ $RE_CTRL) {
        push @errors, { code => 'bad_key', args => [] };
    }
    return (undef, \@errors) if @errors;

    my @argv = (
        'sftp', '-q',
        '-P', $auth->{'port'},
        '-o', 'ConnectTimeout=' . $auth->{'connect_timeout'},
        '-o', 'StrictHostKeyChecking=' . ($auth->{'accept_new'} ? 'accept-new' : 'yes'),
        '-o', 'NumberOfPasswordPrompts=1',
    );
    if (length $key) {
        push @argv, '-i', $key;
    }
    if ($auth->{'auth_type'} eq 'publickey' && !$auth->{'auth_fallback'}) {
        # OQ-5/owner: without fallback the key is the only method offered.
        push @argv, '-o', 'PreferredAuthentications=publickey', '-o', 'IdentitiesOnly=yes';
    }
    push @argv, $dest;

    return (\@argv, \@errors);
}

=head2 quote_sftp_arg($path)

Quotes a path for the sftp command parser: backslashes and double quotes
are escaped and the result is wrapped in double quotes.  Returns C<undef>
for paths containing newline, carriage return, NUL or other control
characters (tab is allowed) - those cannot round-trip through the
line-based sftp protocol and are rejected by the callers with a coded
warning instead.

=cut

sub quote_sftp_arg {
    my ($path) = @_;
    return undef if !defined $path || !length $path;
    return undef if $path =~ $RE_CTRL;
    (my $escaped = $path) =~ s/([\\"])/\\$1/g;
    return '"' . $escaped . '"';
}

=head2 parse_ls_long($text, $base)

Parses C<ls -ln> output from the sftp session.  C<$base> is the directory
being listed (optional; the manager threads it from the browse/request
context).  Returns C<{ ok, entries, warnings }>:

=over 4

=item * C<entries> - arrayref of C<{ name, type, size }> in listing order;
C<type> is C<'dir'>, C<'file'>, C<'symlink'> or C<'special'>; C<size> is
the byte count or undef.  C<.> and C<..> are dropped.

=item * C<warnings> - coded C<{ code, args }> entries: C<'malformed_line'>
for entry-looking lines that do not parse, and one C<'unsafe_names_skipped'>
(args: the number of entries refused) for names that are not ONE safe path
component (several such lines can aggregate, so they are counted, not warned
per line).  Known noise (echoed commands, C<sftp> prompts, C<Listing>/
C<total> headers) is dropped silently.

=back

Name handling (B12 invariant: every accepted entry is exactly ONE path
component, so joining it onto the base can never escape the base directory):

=over 4

=item * Without C<$base> (strict mode): a plain name is accepted; the exact
Windows drive-mount form C</C:> is normalized to C<C:> (BUG-2: the leading
'/' is the server's separator, not part of the name); every other name
carrying C</>, C<\> or control characters is refused (aggregated warning).

=item * With C<$base> (BUG-4): Windows SFTP hosts list EVERY entry as a
full absolute path (C</C:/Users>, C</C:/Program Files (x86)>, ...), so a
listing inside a drive carries the base as a prefix.  Separators are
normalised (C<\> to C</>), empty components dropped, the leading C</> and
an optional drive C<X:> stripped; the entry is ACCEPTED when the remaining
components are exactly the base components plus ONE more component - that
one component becomes the entry name (C</C:/Users> listed at C</C:> ->
C<Users>; C</C:> listed at C</> -> C<C:>, subsuming the BUG-2 form).  A
drive letter is compared case-insensitively.  Refused (aggregated warning):
control characters, C<.> or C<..> anywhere, a deep path (more than one
component beyond the base), a drive conflict (C</D:/x> while listing
C</C:>), an entry inside a drive while listing C</>, zero remaining
components (the server echoed the listed directory itself), or a base
prefix mismatch.

=back

The parser works on bytes; UTF-8 names pass through unchanged (the sftp
client and the filesystem agree on bytes, decoding is a UI concern).

=cut

sub parse_ls_long {
    my ($text, $base) = @_;
    my @entries;
    my @warnings;
    my $unsafe_names = 0;

    return { ok => 1, entries => \@entries, warnings => \@warnings }
        if !defined $text;

    for my $line (split /\n/, $text) {
        $line =~ s/\r\z//;
        next if !length $line;
        next if $line =~ $RE_LS_NOISE;

        # Remote 'ls -ln' line layout (ls_file() in sftp-common.c, remote=1):
        #   mode(10) SP link SP uid SP gid SP size SP "%b %e %H:%M"-style
        #   date SP name.  The link column is the literal '?' for remote
        #   listings (strlcpy(lc, "?")), uid/gid are printed numerically
        #   with -n (%-8s, so any padding is whitespace) and the size is
        #   right-aligned (%8llu).  The date is either "%b %e %H:%M"
        #   (recent files) or "%b %e  %Y" (older, two spaces before the
        #   year); both are accepted.  Months are English only under
        #   LC_ALL=C, which the spawn callback forces.  uid/gid are
        #   matched as non-space runs rather than digits so a name that
        #   slips through (e.g. a missing -n) still parses.
        if ($line =~ /\A([dbsclpw-][a-zA-ZSt-]{9})\s+(?:\d+|\?)\s+\S+\s+\S+\s+(\d+)\s+[A-Za-z]{3}\s+\d+\s+(?:\d{4}|\d{1,2}:\d{2})\s+(.+)\z/) {
            my ($mode, $size, $name) = ($1, $2, $3);
            next if $name eq '.' || $name eq '..';
            # B12 invariant: the entry name must be ONE path component.
            # _normalize_ls_name() applies the strict rule without $base
            # (today's behaviour, incl. the BUG-2 '/C:' drive form) and the
            # base-aware rule with it (BUG-4: Windows hosts list full
            # paths; the base prefix is stripped down to one component).
            # Refusals count into one aggregated warning (B12: a broken or
            # hostile host can emit several such entries and per-line spam
            # buried the listing).  The near-miss refusal policy for
            # path-style names changed by owner request (BUG-4).
            my $entry = _normalize_ls_name($name, $base);
            if (!defined $entry) {
                $unsafe_names++;
                next;
            }
            $name = $entry;
            my $type_ch = substr($mode, 0, 1);
            my $type = $type_ch eq 'd' ? 'dir'
                     : $type_ch eq '-' ? 'file'
                     : $type_ch eq 'l' ? 'symlink'
                     : 'special';
            push @entries, { name => $name, type => $type, size => $size + 0 };
            next;
        }

        # Entry-looking but malformed: surface it, do not guess.
        if ($line =~ /\A[dbsclpw-][a-zA-ZSt-]{9}/) {
            push @warnings, { code => 'malformed_line', args => [$line] };
        }
    }

    # B12: one aggregated warning for the refused unsafe names (see above).
    push @warnings, { code => 'unsafe_names_skipped', args => [$unsafe_names] }
        if $unsafe_names;

    return { ok => 1, entries => \@entries, warnings => \@warnings };
}

# Normalise one listing entry name against the directory being listed.
# Returns the entry name (ONE path component) or undef (refusal).
#
# Without $base - the strict rule, unchanged from before BUG-4: a plain
# name passes; the exact Windows drive-mount form '/C:' (and '/D:' ...)
# becomes 'C:' (BUG-2: the leading '/' is the server's separator, not part
# of the name); every other name carrying '/' or '\' is refused.
#
# With $base - BUG-4: Windows SFTP hosts list EVERY entry as a full
# absolute path ('/C:/Users', '/C:/Program Files (x86)', ...), so a
# listing inside a drive carries the base as a prefix.  Normalise
# separators ('\' -> '/'), drop empty components, strip the leading '/'
# and an optional drive 'X:'; ACCEPT when the remaining components are
# exactly the base components plus ONE more (drive letters compare
# case-insensitively).  REFUSE: control chars, '.'/'..' anywhere, a deep
# path, a drive conflict ('/D:/x' while listing '/C:'), an entry inside a
# drive while listing '/', zero components (the server echoed the listed
# dir itself), a base prefix mismatch.  The '/C:'-at-'/' case (the drive
# IS the entry) subsumes the BUG-2 exact form.
#
# B12 invariant: every accepted entry is ONE path component - no '/', no
# '\', no '.', no '..', no control chars, drive-consistent - so
# _join_path($base, $name) can never escape $base and never yields
# traversal.  Refusals ride the single aggregated counter (B12 spam
# protection preserved).
sub _normalize_ls_name {
    my ($name, $base) = @_;

    return undef if $name =~ $RE_CTRL;
    # Fast path: a name without separators is already one component.
    return $name if index($name, '/') < 0 && index($name, '\\') < 0;

    if (!defined $base) {
        # Strict mode (today's behaviour): only the exact drive form is
        # normalized, everything else with a separator is refused.
        (my $m = $name) =~ s{\A/([A-Za-z]:)\z}{$1};
        return undef if index($m, '/') >= 0 || index($m, '\\') >= 0;
        return $m;
    }

    # --- base-aware mode (BUG-4) ---
    (my $n = $name) =~ tr{\\}{/};
    $n =~ s{\A/+}{};
    my ($drv) = $n =~ /\A([A-Za-z]):(?=\/|\z)/;
    $n =~ s{\A[A-Za-z]:/*}{} if defined $drv;
    my @c = grep { length } split m{/}, $n;
    return undef if grep { $_ eq '.' || $_ eq '..' } @c;

    (my $b = $base) =~ tr{\\}{/};
    $b =~ s{\A/+}{};
    my ($bdrv) = $b =~ /\A([A-Za-z]):(?=\/|\z)/;
    $b =~ s{\A[A-Za-z]:/*}{} if defined $bdrv;
    my @bc = grep { length } split m{/}, $b;
    return undef if grep { $_ eq '.' || $_ eq '..' } @bc;

    # Drive conflict: the entry lives on a different drive than the base.
    return undef if defined $drv && defined $bdrv && lc($drv) ne lc($bdrv);
    # '/C:' listed at '/': the drive IS the entry (subsumes BUG-2).
    return "$drv:" if defined $drv && !defined $bdrv && !@c;
    # An entry inside a drive while listing the root is not a child of
    # '/': the root listing shows the drives themselves, not their
    # contents.
    return undef if defined $drv && !defined $bdrv;
    # Base prefix + exactly one component; that component is the entry.
    return undef if @c != @bc + 1;
    for my $i (0 .. $#bc) {
        return undef if $c[$i] ne $bc[$i];
    }
    return $c[-1];
}

=head2 walk_local($root)

Iterative, deterministic walk of a local path.
Returns C<{ ok, entries, warnings }>.  Entries are pre-order (a directory
is followed by its contents) and sorted by name per directory:
C<{ rel, type, size, path }> where C<rel> is the C</>-separated path below
the selected root's own name (selecting C</home/me/work> yields entries
C<work>, C<work/a.txt>, C<work/sub/b.txt>), C<path> is absolute and
C<type> is C<'dir'>, C<'file'> or C<'symlink'>.

Symlinks are COPIED (owner decision): a symlink to a file is listed as
C<'symlink'> with the TARGET's size (the sftp put reads through the link);
a symlink to a directory is recursed into under a device:inode cycle guard
(C<'symlink_loop'> warning on revisit).  Real directories are guarded the
same way against bind-mount loops (C<'dir_loop'>).  The walk stops
descending past C<_MAX_DEPTH> directory levels (one C<'depth_cap'> warning,
the subtree is skipped).  Broken symlinks, symlinks to special files and
other special files are skipped with C<'broken_symlink'> /
C<'special_file'> warnings.  Unreadable directories yield
C<'unreadable_dir'> and the walk continues.

=cut

sub walk_local {
    my ($root) = @_;
    my @entries;
    my @warnings;

    if (!defined $root || !length $root || $root =~ $RE_CTRL) {
        return { ok => 0, entries => \@entries, warnings => [
            { code => 'bad_local_path', args => [ defined $root ? "$root" : '' ] },
        ] };
    }

    # Normalize trailing slashes ("/" itself stays, it is the filesystem root).
    $root =~ s{/\z}{} if length $root > 1;

    my @root_stat = lstat $root;
    if (!@root_stat) {
        return { ok => 0, entries => \@entries, warnings => [
            { code => 'path_not_found', args => [$root] },
        ] };
    }

    my $root_name = basename $root;
    $root_name = '' if $root_name eq '/' || !length $root_name;
    my $root_mode = $root_stat[2];
    my @root_follow = stat $root;    # follow a symlinked root

    # The selected root itself is always the first entry (rel = its own
    # name), so selecting a folder recreates the folder on the far side.
    # The filesystem root "/" has no name of its own and gets no entry.
    # A file root (or a symlink to one) yields a single entry and stops.
    # A directory root (real, or a symlink to one) falls through to the
    # iterative walk below.  Dispatch on the lstat mode first so a symlink
    # root is resolved through stat() deliberately, never by accident.
    if (_S_ISLNK($root_mode)) {
        if (!@root_follow) {
            return { ok => 1, entries => \@entries, warnings => [
                { code => 'broken_symlink', args => [$root] },
            ] };
        }
        if (_S_ISDIR($root_follow[2])) {
            push @entries, { rel => $root_name, type => 'dir', size => undef, path => $root } if length $root_name;
        } elsif (_S_ISREG($root_follow[2])) {
            push @entries, { rel => $root_name, type => 'symlink', size => $root_follow[7], path => $root } if length $root_name;
            return { ok => 1, entries => \@entries, warnings => \@warnings };
        } else {
            return { ok => 1, entries => \@entries, warnings => [
                { code => 'special_file', args => [$root] },
            ] };
        }
    } elsif (_S_ISDIR($root_mode)) {
        push @entries, { rel => $root_name, type => 'dir', size => undef, path => $root } if length $root_name;
    } elsif (_S_ISREG($root_mode)) {
        push @entries, { rel => $root_name, type => 'file', size => $root_stat[7], path => $root } if length $root_name;
        return { ok => 1, entries => \@entries, warnings => \@warnings };
    } else {
        return { ok => 1, entries => \@entries, warnings => [
            { code => 'special_file', args => [$root] },
        ] };
    }

    # Cycle guard: "dev:inode" of every directory we ENTER, seeded with the
    # followed root inode so a symlink loop back to the root is caught too.
    my %seen_dir;
    $seen_dir{ _dev_ino(@root_follow) } = 1;

    # Iterative DFS yielding sorted pre-order: every popped path is classified
    # and emitted immediately; a directory's children are pushed back-to-front
    # so the first child pops first.  (Emitting children during the parent's
    # own iteration - the obvious shortcut - reverses sibling order and
    # interleaves subtrees, breaking both the documented order and the
    # scanner's contiguous-subtree assumption.)  The root's own entry was
    # emitted above, so its pop only expands it.  Stack entries carry the
    # depth so the walk can cap itself (the download scanner caps its BFS
    # the same way, _scan_download_queue).
    my @stack = ( [ $root, 0 ] );
    my $depth_cap_warned = 0;
    while (@stack) {
        my ($path, $depth) = @{ pop @stack };
        if ($path eq $root) {
            # The root's own entry was emitted above; popping it only expands
            # it (opendir follows a symlinked root too).
            my $kids = _kids_reversed($root);
            if (!defined $kids) {
                push @warnings, { code => 'unreadable_dir', args => [$root] };
            } else {
                push @stack, [ $_, 1 ] for @$kids;
            }
            next;
        }

        my @lst = lstat $path;
        if (!@lst) {
            push @warnings, { code => 'path_not_found', args => [$path] };
            next;
        }
        my $mode = $lst[2];
        my $rel  = _rel_under($root, $path, $root_name);

        if (_S_ISDIR($mode)) {    # real directory
            # Pathological tree (e.g. a bind-mount loop): warn once and stop
            # descending, mirroring the download BFS cap.
            if ($depth > _MAX_DEPTH()) {
                if (!$depth_cap_warned) {
                    $depth_cap_warned = 1;
                    push @warnings, { code => 'depth_cap', args => [$path, _MAX_DEPTH()] };
                }
                next;
            }
            push @entries, { rel => $rel, type => 'dir', size => undef, path => $path };
            # dev:inode cycle guard (TODO.md F4 review): a real directory
            # cannot contain itself on a normal filesystem, but a bind mount
            # can make one appear below itself.  The entry is emitted before
            # the guard (mirroring the symlink branch below) so the caller
            # still sees the folder that could not be descended into.
            # (Triggering the guard needs root in a test; the depth cap
            # above covers walk termination.)
            my $key = _dev_ino(@lst);
            if ($seen_dir{$key}++) {
                push @warnings, { code => 'dir_loop', args => [$rel] };
                next;
            }
            my $kids = _kids_reversed($path);
            if (!defined $kids) {
                push @warnings, { code => 'unreadable_dir', args => [$path] };
                next;
            }
            push @stack, [ $_, $depth + 1 ] for @$kids;
            next;
        }

        if (_S_ISLNK($mode)) {
            my @st = stat $path;    # follow
            if (!@st) {
                push @warnings, { code => 'broken_symlink', args => [$rel] };
                next;
            }
            if (_S_ISDIR($st[2])) {
                # Symlinked directory: recurse under the inode guard.
                push @entries, { rel => $rel, type => 'dir', size => undef, path => $path };
                my $key = _dev_ino(@st);
                if ($seen_dir{$key}++) {
                    push @warnings, { code => 'symlink_loop', args => [$rel] };
                    next;
                }
                my $kids = _kids_reversed($path);
                if (!defined $kids) {
                    push @warnings, { code => 'unreadable_dir', args => [$path] };
                    next;
                }
                push @stack, [ $_, $depth + 1 ] for @$kids;
                next;
            }
            if (_S_ISREG($st[2])) {
                push @entries, { rel => $rel, type => 'symlink', size => $st[7], path => $path };
                next;
            }
            push @warnings, { code => 'special_file', args => [$rel] };
            next;
        }

        if (_S_ISREG($mode)) {
            push @entries, { rel => $rel, type => 'file', size => $lst[7], path => $path };
            next;
        }

        push @warnings, { code => 'special_file', args => [$rel] };
    }

    return { ok => 1, entries => \@entries, warnings => \@warnings };
}

# Sorted child paths of $dir, back-to-front, so a LIFO stack yields them in
# sorted order.  Returns undef when the directory cannot be opened (the
# caller warns); an empty list is a legitimate empty directory.
sub _kids_reversed {
    my ($dir) = @_;
    # opendir returns false on failure; assigning it to an array would give a
    # one-element list either way, so test the return value directly.  A
    # failed open must not fall through to readdir.
    my $dh;
    return undef if !opendir($dh, $dir);
    my @kids = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir($dh);
    return [ map { "$dir/$_" } reverse @kids ];
}

# S_IS* helpers without the Exporter hassle on every platform: lstat modes
# come from the same stat syscalls the rest of the project uses.
use constant _S_ISLNK_MASK => 0o170000;
use constant _S_IFLNK      => 0o120000;
use constant _S_IFDIR      => 0o040000;
use constant _S_IFREG      => 0o100000;
sub _S_ISLNK { my ($mode) = @_; return (defined $mode && ($mode & _S_ISLNK_MASK()) == _S_IFLNK()) ? 1 : 0 }
sub _S_ISDIR  { my ($mode) = @_; return (defined $mode && ($mode & 0o170000) == _S_IFDIR())  ? 1 : 0 }
sub _S_ISREG  { my ($mode) = @_; return (defined $mode && ($mode & 0o170000) == _S_IFREG())  ? 1 : 0 }

sub _dev_ino {
    my (@st) = @_;
    return join(':', $st[0] // -1, $st[1] // -1);
}

sub _rel_under {
    my ($root, $path, $root_name) = @_;
    # Entries below $root are "$root_name/..."; the root itself is
    # "$root_name" (its basename), so selecting a folder recreates the
    # folder on the far side.  The filesystem root "/" has no name of its
    # own and gets no prefix - strip just the leading slash there, not
    # length($root)+1 characters (which would eat into the first entry).
    return $root_name if $path eq $root;
    my $prefix = $root eq '/' ? '/' : "$root/";
    my $rel = $path;
    substr($rel, 0, length($prefix)) = '';    # strip "$prefix"
    return $root_name eq '' ? $rel : $root_name . '/' . $rel;
}

###############################################################################
# Resumable scanner - "one remote observation per step"
#
# The scanner plans a transfer by observing the remote side through an ls
# callback.  It is deliberately resumable: after each remote observation it
# returns control to the caller, so the synchronous plan builders can loop
# until done while the state machine can drive ONE observation per pump tick
# (the UI never blocks and cancel is honoured between ticks).
#
# Protocol:
#   my $s = _scan_new(%spec);      # may set $s->{error} immediately
#   while (!$s->{done}) {
#       my $path = $s->{need_ls};  # undef => done (or error)
#       last unless defined $path;
#       my $result = $observe->($path);
#       _scan_feed($s, $path, $result);
#   }
#
# $result shapes:
#   { ok => 1, entries => [...], warnings => [...] }   parsed 'ls -ln'
#   { ok => 0, code => 'not_found' }                   Can't ls: ... not found
#   { ok => 0, code => 'error', message => $line }     any other ls failure
#
# Scanner fields (read by the callers, never written externally):
#   mode, overwrite, base, entries, target, files, file_names, listings,
#   self_created, blocked, ops, warnings, skipped, queue, visited, idx,
#   need_ls, done, error
###############################################################################

# Join a remote base path with a rel path.  rel never starts with '/';
# handles base '/' and a trailing slash on base.
sub _join_path {
    my ($base, $rel) = @_;
    return $rel if !defined $rel || !length $rel;
    $base = '/' . $base if defined $base && length $base && substr($base, 0, 1) ne '/';
    $base =~ s{/\z}{} if length $base > 1;
    return $base eq '/' ? "/$rel" : "$base/$rel";
}

# Split a rel path into (parent_rel, name); parent_rel is '' for a top-level
# entry.  rel never starts with '/'.
sub _split_rel {
    my ($rel) = @_;
    my $i = rindex($rel, '/');
    return $i < 0 ? ('', $rel) : (substr($rel, 0, $i), substr($rel, $i + 1));
}

# True when $rel is strictly below $parent (i.e. "$parent/..." and not a
# sibling that merely shares a prefix, e.g. "workshop" vs parent "work").
sub _rel_is_child {
    my ($rel, $parent) = @_;
    return index($rel, "$parent/") == 0 ? 1 : 0;
}

# Local path a remote download path maps to: <target>/<root_name>/<rel below
# base>.  root_name is '' when base is '/' (then the target itself stands in
# for the unnamed root).  remote may equal base (the selected root itself).
sub _local_for_remote {
    my ($s, $remote) = @_;
    my $base = $s->{base};
    $base =~ s{/\z}{} if length $base > 1;
    my $rel;
    if ($base eq '/') {
        $rel = $remote eq '/' ? '' : substr($remote, 1);
    } elsif ($remote eq $base) {
        $rel = '';
    } else {
        my $prefix = "$base/";
        $rel = index($remote, $prefix) == 0 ? substr($remote, length($prefix)) : $remote;
    }
    my $root_name = $s->{root_name};
    my @parts = grep { length } ($root_name, split m{/}, $rel);
    return $s->{target} . ( @parts ? '/' . join('/', @parts) : '' );
}

# Validate one remote directory path - shared by the transfer scanner
# (_scan_new) and browse_ls() so both refuse the same things (TODO.md F4):
# defined, non-empty, absolute, no control characters, no '..' component -
# a relative path or an embedded '..' could resolve above the directory the
# user picked (remote-side path traversal, TODO.md F4 review).  Trailing
# slashes are legal and passed through verbatim (no normalization anywhere).
# Returns the coded error hash, or undef when the path is valid.
sub _remote_path_error {
    my ($path) = @_;
    return undef if defined $path && length $path
        && $path !~ $RE_CTRL
        && substr($path, 0, 1) eq '/'
        && !(grep { $_ eq '..' } split m{/}, $path);
    return { code => 'bad_remote_base', args => [ defined $path ? "$path" : '' ] };
}

# Validate and initialise a scanner.  Returns the scanner hash; a bad spec
# sets $scanner->{done}=1 and $scanner->{error}.
sub _scan_new {
    my (%spec) = @_;
    my $s = {
        mode         => $spec{mode},
        overwrite    => $spec{overwrite} ? 1 : 0,
        base         => $spec{base},
        entries      => $spec{entries},       # upload: local walk entries
        target       => $spec{target},        # download: local target dir
        root_name    => '',
        listings     => {},                   # remote dir => { entries, warnings }
        self_created => {},                   # remote dir we will mkdir => 1
        blocked      => {},                   # remote dir skipped after ls failure
        ops          => [],
        warnings     => [],
        skipped      => 0,
        queue        => [],                   # download BFS: [path, depth]
        visited      => {},
        idx          => 0,
        need_ls      => undef,
        done         => 0,
        error        => undef,
    };

    # Base validation shared with browse_ls (see _remote_path_error above).
    my $base_err = _remote_path_error($s->{base});
    if ($base_err) {
        $s->{done}  = 1;
        $s->{error} = $base_err;
        return $s;
    }
    # Optional explicit file list (download only, TODO MAJOR-1/C10): plain
    # names inside base, no paths.  Invalid shapes fail here so the manager
    # surfaces them as request_failed without a session round-trip.
    if (defined $spec{files}) {
        my $files = $spec{files};
        if ($s->{mode} ne 'download' || ref $files ne 'ARRAY' || !@$files) {
            $s->{done}  = 1;
            $s->{error} = { code => 'bad_files', args => [] };
            return $s;
        }
        my (%seen, @names);
        for my $n (@$files) {
            if (!defined $n || ref $n || !length $n
                || $n eq '.' || $n eq '..' || index($n, '/') >= 0) {
                $s->{done}  = 1;
                $s->{error} = { code => 'bad_files', args => [] };
                return $s;
            }
            next if $seen{$n}++;
            push @names, $n;
        }
        $s->{files}       = { map { $_ => 1 } @names };
        $s->{file_names}  = \@names;    # requested order, for deterministic warnings
    }
    if ($s->{mode} eq 'upload') {
        if (ref $s->{entries} ne 'ARRAY') {
            $s->{done}  = 1;
            $s->{error} = { code => 'bad_entries', args => [] };
            return $s;
        }
    } else {
        # Download: the local target must already exist and be a directory.
        my @st = stat $s->{target} if defined $s->{target} && length $s->{target};
        if (!@st || !_S_ISDIR($st[2])) {
            $s->{done}  = 1;
            $s->{error} = { code => 'bad_local_target', args => [ defined $s->{target} ? "$s->{target}" : '' ] };
            return $s;
        }
        if ($s->{files}) {
            # Explicit-file mode (owner decision, 2027-01-01): the selected files land
            # FLAT in the local target dir - no <target>/<remote-basename>/
            # subfolder.  An empty root_name makes _local_for_remote() map
            # each file directly onto the target (the target dir itself is
            # the container, like the '/' base case below).
            $s->{root_name} = '';
        } else {
            $s->{root_name} = basename($s->{base});
            # basename('/') is '/' - the root base has no name of its own (the
            # local target dir stands in for it), same as walk_local().
            $s->{root_name} = '' if !length $s->{root_name}
                || $s->{root_name} eq '.' || $s->{root_name} eq '/';
        }
    }

    # First observation: the base directory itself.
    $s->{need_ls} = $s->{base};
    return $s;
}

# Feed one ls observation back into the scanner and process as much as
# possible without needing another observation.  $path must equal the
# scanner's current need_ls (a mismatch is a caller bug and is ignored).
sub _scan_feed {
    my ($s, $path, $result) = @_;
    return if $s->{done};
    return if !defined $s->{need_ls} || $path ne $s->{need_ls};
    $s->{need_ls} = undef;

    # Classify the observation.
    if (ref $result eq 'HASH' && $result->{ok}) {
        $s->{listings}{$path} = {
            entries  => $result->{entries}  // [],
            warnings => $result->{warnings} // [],
        };
        push @{ $s->{warnings} }, @{ $result->{warnings} } if @{ $result->{warnings} // [] };
    } else {
        my $code = (ref $result eq 'HASH' && defined $result->{code}) ? $result->{code} : 'error';
        if ($code eq 'not_found') {
            if ($path eq $s->{base}) {
                $s->{error} = { code => 'remote_base_missing', args => [$path] };
                $s->{done}  = 1;
                return;
            }
            # A non-base dir reported missing after its parent's listing saw
            # it: a race or an inconsistent listing.  Treat as an ls failure.
            push @{ $s->{warnings} }, { code => 'remote_ls_failed', args => [$path, 'not found'] };
        } else {
            my $msg = $code eq 'error' ? ($result->{message} // 'error') : $code;
            if ($path eq $s->{base}) {
                # Without the base listing nothing can be planned: download
                # always needs it, upload needs it in skip mode.  Overwrite
                # upload never consults listings, so it carries on with a
                # warning (plain mkdir/put for the whole tree).
                if ($s->{mode} ne 'upload' || !$s->{overwrite}) {
                    $s->{error} = { code => 'remote_ls_failed', args => [$path, $msg] };
                    $s->{done}  = 1;
                    return;
                }
            }
            push @{ $s->{warnings} }, { code => 'remote_ls_failed', args => [$path, $msg] };
        }
        # ls failure on a non-base dir: skip its whole subtree (TODO.md F4).
        $s->{blocked}{$path} = 1;
        # Keep processing: in skip mode the failed dir's subtree gets skipped
        # while siblings are still planned; in overwrite mode everything
        # carries on; on download the next queued dir is pulled.  Without this
        # the drive loop stalls with need_ls undef and silently drops the
        # remaining entries / BFS queue.
        _scan_process($s) unless $s->{done};
        return;
    }

    if ($s->{mode} eq 'upload') {
        _scan_upload_after_ls($s, $path);
    } else {
        _scan_download_after_ls($s, $path);
    }
    _scan_process($s);
}

# Drive the scanner until it needs another observation, is done, or errored.
sub _scan_process {
    my ($s) = @_;
    return if $s->{done} || $s->{error};
    if ($s->{mode} eq 'upload') {
        _scan_upload_entries($s);
    } else {
        _scan_download_queue($s);
    }
    return;
}

# ---- upload -----------------------------------------------------------------

# After the base (or an existing subdir) listing arrived: continue the
# entry walk.  For upload the entry walk itself is the processor, so this is
# a no-op hook kept for symmetry; _scan_process does the work.
sub _scan_upload_after_ls {
    my ($s, $path) = @_;
    return;
}

# Process local walk entries against the cached remote listings.  Runs until
# an observation is needed (need_ls set), the entries run out (done) or an
# error stops the walk.  One entry per iteration of the outer loop; each
# iteration either advances idx, emits ops, or sets need_ls and returns.
sub _scan_upload_entries {
    my ($s) = @_;
    my @entries = @{ $s->{entries} };

    while ($s->{idx} < @entries) {
        return if defined $s->{need_ls};          # wait for an observation
        my $e = $entries[$s->{idx}];
        my $rel    = $e->{rel};
        my $remote = _join_path($s->{base}, $rel);
        my ($parent_rel, $name) = _split_rel($rel);
        my $parent = length $parent_rel ? _join_path($s->{base}, $parent_rel) : $s->{base};

        # A blocked dir (ls failed) skips its whole subtree.
        if ($s->{blocked}{$remote}) {
            _scan_skip_subtree($s, $rel);
            next;
        }

        if ($e->{type} eq 'dir') {
            if ($s->{self_created}{$remote}) {
                # We will create it; under it everything is new, no checks.
                $s->{idx}++;
                next;
            }
            if ($s->{overwrite}) {
                # Overwrite mode consults no listings: every directory gets a
                # mkdir and the executor treats a remote "File exists" as
                # success (TODO.md F4: "mkdir-ошибку File exists считать
                # успехом").
                push @{ $s->{ops} }, { op => 'mkdir', path => $remote };
                $s->{idx}++;
                next;
            }
            my $plisting = $s->{listings}{$parent};
            if (!defined $plisting) {
                # Invariant violation (parent listing never observed).  In
                # overwrite mode listings are not consulted, so this cannot
                # happen; in skip mode it would be a caller bug - stop safely.
                $s->{done} = 1;
                return;
            }
            my $found;
            for my $pe (@{ $plisting->{entries} }) {
                if ($pe->{name} eq $name) { $found = $pe; last; }
            }
            if ($found && $found->{type} eq 'dir') {
                if (defined $s->{listings}{$remote}) {
                    $s->{idx}++;                   # already observed: descend
                } else {
                    $s->{need_ls} = $remote;       # observe it, then resume
                    return;
                }
            } elsif ($found) {
                # Remote has a non-dir where the local tree has a dir: mkdir
                # would fail and every child with it.  Warn and skip the
                # subtree rather than emit doomed ops.
                push @{ $s->{warnings} }, { code => 'remote_not_a_dir', args => [$remote, $rel] };
                $s->{blocked}{$remote} = 1;
                _scan_skip_subtree($s, $rel);
                next;
            } else {
                # Missing remotely: create it; under it everything is new.
                push @{ $s->{ops} }, { op => 'mkdir', path => $remote };
                $s->{self_created}{$remote} = 1;
                $s->{listings}{$remote} = { entries => [], warnings => [] };
                $s->{idx}++;
                next;
            }
        } else {
            # file / symlink: skip-check against the parent listing unless
            # overwriting (overwrite emits put for everything, no checks).
            if (!$s->{overwrite}) {
                my $plisting = $s->{listings}{$parent};
                my $exists = 0;
                if (defined $plisting) {
                    for my $pe (@{ $plisting->{entries} }) {
                        if ($pe->{name} eq $name) { $exists = 1; last; }
                    }
                }
                if ($exists) { $s->{skipped}++; $s->{idx}++; next; }
            }
            push @{ $s->{ops} }, {
                op     => 'put',
                local  => $e->{path},
                remote => $remote,
                name   => $name,
                size   => $e->{size},
            };
            $s->{idx}++;
        }
    }
    $s->{done} = 1;
    return;
}

# Skip a blocked dir's subtree: its own entry plus every entry strictly below
# it (pre-order, so they are contiguous).
sub _scan_skip_subtree {
    my ($s, $rel) = @_;
    $s->{idx}++;    # the dir's own entry
    while ($s->{idx} < @{ $s->{entries} } && _rel_is_child($s->{entries}[$s->{idx}]{rel}, $rel)) {
        $s->{idx}++;
    }
    return;
}

# ---- download ---------------------------------------------------------------

# After a remote dir listing arrived: queue its child dirs and emit gets for
# its files (skipping local-existing targets in skip mode).
sub _scan_download_after_ls {
    my ($s, $path) = @_;
    my $listing = $s->{listings}{$path};
    return unless defined $listing;

    # The remote dir maps to a local dir; create it before its files land.
    # Explicit-file mode is the exception (owner decision, 2027-01-01): the files go
    # FLAT into the already-validated local target dir, so there is no
    # mapped subdir to create (root_name stays '' in that mode).
    push @{ $s->{ops} }, { op => 'mkdir_local', path => _local_for_remote($s, $path) }
        unless $s->{files};

    # Explicit-file mode (TODO MAJOR-1/C10): only base is observed and only
    # the requested names are planned; child dirs are never queued.
    my $files = $s->{files};
    my $filtering = $files && $path eq $s->{base};
    my %found;

    for my $e (@{ $listing->{entries} }) {
        my $child = _join_path($path, $e->{name});
        if ($filtering) {
            next unless $files->{ $e->{name} };
            $found{ $e->{name} } = 1;
            if ($e->{type} eq 'dir') {
                # A requested name that resolved to a dir cannot be fetched;
                # warn instead of failing the whole request.
                push @{ $s->{warnings} }, { code => 'not_a_file', args => [$child] };
                next;
            }
        }
        if ($e->{type} eq 'dir') {
            push @{ $s->{queue} }, [ $child, _depth_of($s, $path) + 1 ];
            next;
        }
        if ($e->{type} eq 'special') {
            # fifo/socket/device: reading would block or is meaningless.
            push @{ $s->{warnings} }, { code => 'special_file', args => [$child] };
            next;
        }
        # file or symlink: 'get' follows symlinks server-side; a dir-symlink
        # that slipped through fails per-file at exec time and we continue.
        if (!$s->{overwrite}) {
            my $local = _local_for_remote($s, $child);
            my @st = lstat $local;
            if (@st) { $s->{skipped}++; next; }
        }
        push @{ $s->{ops} }, {
            op     => 'get',
            remote => $child,
            local  => _local_for_remote($s, $child),
            name   => $e->{name},
            size   => $e->{size},
        };
    }

    # Requested names that the listing never showed: warn per name, in the
    # requested order (a missing file must not fail the whole request).
    if ($filtering) {
        for my $name (@{ $s->{file_names} }) {
            next if $found{$name};
            push @{ $s->{warnings} },
                { code => 'path_not_found', args => [ _join_path($path, $name) ] };
        }
    }
    return;
}

# Depth of a remote dir below base (for the BFS depth cap).  base is depth 0.
sub _depth_of {
    my ($s, $path) = @_;
    my $base = $s->{base};
    $base =~ s{/\z}{} if length $base > 1;
    return 0 if $path eq $base;
    my $rel = $path;
    if ($base ne '/') {
        my $prefix = "$base/";
        $rel = substr($path, length($prefix)) if index($path, $prefix) == 0;
    } else {
        $rel = substr($path, 1) if substr($path, 0, 1) eq '/';
    }
    my @parts = grep { length } split m{/}, $rel;
    return scalar @parts;
}

# Pull the next directory to observe off the BFS queue (one per step) and
# mark the scanner done when the queue is exhausted.
sub _scan_download_queue {
    my ($s) = @_;
    while (@{ $s->{queue} }) {
        return if defined $s->{need_ls};          # an observation is in flight
        my ($dir, $depth) = @{ shift @{ $s->{queue} } };
        next if $s->{visited}{$dir};
        if ($depth > _MAX_DEPTH()) {
            # Pathological tree (e.g. a bind-mount loop): warn once, stop.
            if (!$s->{depth_cap_warned}) {
                $s->{depth_cap_warned} = 1;
                push @{ $s->{warnings} }, { code => 'depth_cap', args => [$dir, _MAX_DEPTH()] };
            }
            next;
        }
        $s->{visited}{$dir} = 1;
        $s->{need_ls} = $dir;
        return;
    }
    $s->{done} = 1;
    return;
}

###############################################################################
# Plan builders - synchronous wrappers over the resumable scanner
###############################################################################

=head2 build_upload_plan(\%opts)

Plans an upload.  C<%opts>: C<local_root> (selected local path),
C<remote_base> (existing remote target dir), C<overwrite> (0/1), C<ls_cb>
(coderef C<$ls_cb->($remote_path)> returning an ls result - see the scanner
protocol above).  Returns C<{ ok, ops, warnings, skipped, error }>:

=over 4

=item * C<ops> - ordered C<{ op=>'mkdir', path }> / C<{ op=>'put', local,
remote, name, size }>.  Directories are created before their contents; in
overwrite mode every directory gets a mkdir (the executor treats a remote
"File exists" as success) and every file a put without existence checks.

=item * C<skipped> - number of local files that already exist remotely and
were skipped (skip mode only).

=item * C<error> - undef on success, otherwise a coded C<{ code, args }>
(e.g. C<path_not_found>, C<remote_base_missing>).

=back

=cut

sub build_upload_plan {
    my (%opts) = @_;
    my $ls_cb = $opts{ls_cb};
    return { ok => 0, ops => [], warnings => [], skipped => 0,
             error => { code => 'bad_ls_cb', args => [] } }
        if ref $ls_cb ne 'CODE';

    my $walk = walk_local($opts{local_root});
    my @warnings = @{ $walk->{warnings} };
    if (!$walk->{ok}) {
        return { ok => 0, ops => [], warnings => \@warnings, skipped => 0,
                 error => $warnings[0] };
    }

    my $s = _scan_new(
        mode      => 'upload',
        overwrite => $opts{overwrite},
        base      => $opts{remote_base},
        entries   => $walk->{entries},
    );
    return { ok => 0, ops => [], warnings => \@warnings, skipped => 0,
             error => $s->{error} } if $s->{done} && $s->{error};

    _drive_scanner($s, $ls_cb);

    return {
        ok       => ($s->{error} ? 0 : 1),
        ops      => $s->{ops},
        warnings => [ @warnings, @{ $s->{warnings} } ],
        skipped  => $s->{skipped},
        error    => $s->{error},
    };
}

=head2 build_download_plan(\%opts)

Plans a download.  C<%opts>: C<local_target> (existing local dir),
C<remote_base> (selected remote source dir), C<overwrite> (0/1), C<ls_cb>.
Optional C<files>: an arrayref of plain file names (no path separators)
inside C<remote_base> - only those files are planned and C<remote_base> is
the only directory observed (TODO MAJOR-1/C10); per-file skip mode,
special files and symlink handling match the whole-directory scan, a
requested name that resolves to a dir or is missing yields a C<not_a_file>
/ C<path_not_found> warning instead of failing the plan.  Returns the same
shape as L</build_upload_plan>, with ops
C<{ op=>'mkdir_local', path }> / C<{ op=>'get', remote, local, name, size }>.

=cut

sub build_download_plan {
    my (%opts) = @_;
    my $ls_cb = $opts{ls_cb};
    return { ok => 0, ops => [], warnings => [], skipped => 0,
             error => { code => 'bad_ls_cb', args => [] } }
        if ref $ls_cb ne 'CODE';

    my $s = _scan_new(
        mode      => 'download',
        overwrite => $opts{overwrite},
        base      => $opts{remote_base},
        target    => $opts{local_target},
        files     => $opts{files},
    );
    return { ok => 0, ops => [], warnings => [], skipped => 0,
             error => $s->{error} } if $s->{done} && $s->{error};

    _drive_scanner($s, $ls_cb);

    return {
        ok       => ($s->{error} ? 0 : 1),
        ops      => $s->{ops},
        warnings => $s->{warnings},
        skipped  => $s->{skipped},
        error    => $s->{error},
    };
}

# Drive a scanner to completion with a synchronous ls callback.  Bounded by
# the number of observations the tree requires (the depth cap protects the
# download walk); a malicious ls_cb could loop, which is the caller's concern.
sub _drive_scanner {
    my ($s, $ls_cb) = @_;
    while (!$s->{done}) {
        my $path = $s->{need_ls};
        last unless defined $path;
        my $result = $ls_cb->($path);
        _scan_feed($s, $path, $result);
    }
    return;
}

###############################################################################
# Transfer state machine - persistent sftp session, FIFO queue, tick pump
#
# The UI (PACFileTransferUI) creates one manager per window and drives it
# from a Glib::Timeout: every tick calls L</pump>, which performs at most
# ONE expect() wait of at most C<tick> seconds (default 5 ms), so a UI
# timer callback returns with most of its interval left for painting and
# input, and L</cancel> is honoured between ticks.  The remote side is
# observed through the same resumable scanner the synchronous plan
# builders use (one 'ls' per step); file ops are plain sftp commands
# ('mkdir'/'put'/'get') on the persistent session.
###############################################################################

=head2 new_transfer(%opts)

Creates a transfer manager (class method: C<PACFileTransfer->new_transfer(%opts)>).
C<%opts>: C<auth> (the C<\%auth> hash from
L</resolve_auth>), C<spawn_cb> (optional C<$cb->(\@argv)> returning a
session object - defaults to the system C<sftp> under Expect, see
L</_default_spawn>), C<now_cb> (optional clock coderef for the connect
deadline, defaults to Time::HiRes C<time>), C<tick> (optional seconds of
the single expect() wait per pump, default 0.005 - it must stay well
below the driver's timer interval, see L</pump>).

The session object must support C<send>, C<expect>, C<clear_accum>,
C<log_stdout> and C<hard_close> - the public Expect API.  Secrets travel
only through the session's stdin; C<log_stdout(0)> is set right after
spawn so nothing (not even the tty echo of a password) is ever logged.

=cut

sub new_transfer {
    my ($class, %opts) = @_;
    my $self = {
        auth             => $opts{auth},
        spawn_cb         => $opts{spawn_cb} // \&_default_spawn,
        now_cb           => $opts{now_cb} // sub { time() },
        tick             => (defined $opts{tick} && $opts{tick} > 0) ? $opts{tick} + 0 : _PUMP_TICK,
        phase            => 'init',
        queue            => [],          # FIFO of pending requests
        session          => undef,
        session_closed   => 1,           # nothing open yet
        shutdown         => 0,
        cancel_flag      => 0,
        events           => [],
        active           => undef,       # the one running request
        browse           => undef,       # in-flight remote-panel ls (one at a time)
        fsop             => undef,       # in-flight remote file op (one at a time)
        connect_deadline => undef,
    };
    return bless $self, __PACKAGE__;
}

=head2 enqueue(%req)

Queues one request (FIFO; one runs at a time, the rest wait).  C<%req>:
C<direction> ('upload'|'download'), C<remote_base> (the existing remote
target/source directory), C<local_root> (upload: selected local path),
C<local_target> (download: existing local directory), C<overwrite> (0/1).
Download requests may also carry C<files>: an arrayref of plain file names
inside C<remote_base> to fetch individually instead of the whole directory
(TODO MAJOR-1/C10); a malformed list is rejected at plan time with a
C<bad_files> error event, like the other path validations.
Returns 1 when queued; a request with an unknown direction is rejected
with an C<error> event and returns 0.  Path validation happens at plan
time (C<request_failed> event) so a bad path never wedges the queue.
After C<failed>/C<cancelled> a new enqueue reconnects on the next pump;
after L</shutdown> the manager is inert and enqueue returns 0 with a
C<manager_shutdown> error event.  An enqueue issued during a browse
(L</browse_ls>) or a remote file operation (L</fs_op>) is queued normally
and starts after the in-flight work completes - the sftp session is
strictly sequential.

=cut

sub enqueue {
    my ($self, %req) = @_;
    if ($self->{shutdown}) {
        # The manager is inert after shutdown(): pump is a no-op, so a
        # queued request would sit there forever.  Reject it with a coded
        # event instead (TODO.md F4 review).
        $self->_event(error => code => 'manager_shutdown', args => []);
        return 0;
    }
    my $dir = $req{direction} // '';
    if ($dir ne 'upload' && $dir ne 'download') {
        $self->_event(error => code => 'bad_direction', args => ["$dir"]);
        return 0;
    }
    push @{ $self->{queue} }, {
        direction    => $dir,
        remote_base  => $req{remote_base},
        local_root   => $req{local_root},
        local_target => $req{local_target},
        overwrite    => $req{overwrite} ? 1 : 0,
        files        => $req{files},
    };
    return 1;
}

=head2 phase()

Current phase string: C<'init'>, C<'connecting'>, C<'ready'> (connected,
no request yet), C<'transferring'>, C<'finished'> (idle after at least one
request - the session stays open for reuse), C<'failed'> or C<'cancelled'>.
The terminal pair closes the session and drops the queue; enqueueing after
either reconnects.  Browsing and L</fs_op> never change the phase: a
connect-on-demand browse or operation shows the normal C<connecting>C<->C<ready>
events and stays C<ready> afterwards (C<finished> stays C<finished>).

=cut

sub phase { return $_[0]{phase} }

=head2 pump()

Advances the state machine by one step.  Performs at most ONE expect()
wait per call, bounded by C<tick> (deterministic local work is
unbounded), so a UI timer callback stays responsive as long as C<tick>
stays well below the driver's timer interval.  Safe to call in every
phase; after C<failed>/C<cancelled> it reconnects when the queue is
non-empty, and it is a no-op after L</shutdown>.

=cut

sub pump {
    my ($self) = @_;
    return if $self->{shutdown};

    # Cancel is a flag honoured between ticks (TODO.md F4).
    if ($self->{cancel_flag}) {
        $self->{cancel_flag} = 0;
        $self->_do_cancel;
        return;
    }

    # Idle: nothing queued, nothing running, no browse in flight, no fsop.
    return if !$self->{active} && !$self->{browse} && !$self->{fsop}
        && !@{ $self->{queue} };

    # (Re)connect before any request - also after failed/cancelled.
    if (!$self->{session} || $self->{session_closed}) {
        $self->_start_connect;
        return;
    }

    return $self->_pump_connect if $self->{phase} eq 'connecting';

    # Connected: a browse in flight owns the session until its 'ls' output
    # is consumed (one expect per tick); a queued request starts only after
    # it completes.  Browse and active request never coexist (browse_ls
    # refuses while either is present).
    if ($self->{browse}) {
        $self->_pump_browse;
        return;
    }

    # An fsop in flight owns the session the same way; the three never
    # coexist (fs_op and browse_ls refuse while any of them is present).
    if ($self->{fsop}) {
        $self->_pump_fsop;
        return;
    }

    # Connected: start the next queued request.
    $self->_start_request unless $self->{active};

    $self->_pump_active if $self->{active};
    return;
}

=head2 browse_ls($remote_path)

Lists ONE remote directory for the remote panel (owner decision 2026-12-30:
the panel is a real browser).  Returns 1 when the listing was accepted, 0
when it was refused synchronously - a refusal ALWAYS carries a coded C<error>
event on the same tick (check order: shutdown, busy, path):

=over 4

=item * C<manager_shutdown> - after L</shutdown> the manager is inert.

=item * C<browse_busy> - a request is active or queued, another browse is in
flight, or a remote file operation (L</fs_op>) is running: the sftp session is
strictly sequential, so browse never queues behind a transfer and never
overtakes another ls or an operation.  The UI retries when the manager is
idle again.

=item * C<bad_remote_base> - path validation, shared with the transfer
scanner: absolute, no control chars, no C<..> components (C<args> carries
the offending path).  Trailing slashes are legal and passed through
verbatim; C<'/'> is a valid target.

=back

An ACCEPTED browse (return 1) ends with exactly ONE C<ls_done> or C<ls_failed>
event (L</drain_events> shapes), except after L</shutdown>, which drops the
in-flight browse silently (the window is closing).  On acceptance the normal
connect flow runs when there is no session yet (connect-on-demand: phase
events C<connecting> then C<ready>, the connect deadline applies); the
browse itself never changes the phase and has NO per-ls deadline - the sftp
prompt returns, or EOF/exit/conn-lost ends it through the existing fatal
paths (which terminate the browse with a coded C<ls_failed>).  L</cancel>
during a browse sends no Ctrl-C and terminates it with
C<ls_failed{code=>cancelled}>.  A C<enqueue()> issued during a browse is
queued normally and starts after the in-flight listing completes.  No entry
cap: a huge directory produces one large C<ls_done> event.

=cut

sub browse_ls {
    my ($self, $remote_path) = @_;

    if ($self->{shutdown}) {
        # Same inert-manager contract as enqueue().
        $self->_event(error => code => 'manager_shutdown', args => []);
        return 0;
    }
    if ($self->{active} || $self->{browse} || $self->{fsop}
        || @{ $self->{queue} })
    {
        # Strictly sequential session: reject instead of queueing - a queued
        # browse would sit behind an unbounded transfer (owner decision).
        $self->_event(error => code => 'browse_busy', args => []);
        return 0;
    }
    # Synchronous validation shared with the scanner: a bad path never
    # reaches the session (same channel as enqueue's bad_direction).
    my $err = _remote_path_error($remote_path);
    if ($err) {
        $self->_event(error => %{ $err });
        return 0;
    }

    $self->{browse} = {
        path     => $remote_path,    # echoed verbatim in ls_done/ls_failed
        cmd      => undef,           # the sent 'ls -ln ...' (echo strip)
        awaiting => 0,
    };
    return 1;
}

=head2 fs_op(%args)

Runs ONE remote file operation (the remote panel's context-menu actions) on
the sftp session: C<mkdir>, C<rename>, C<rmdir> or C<rm>.  C<%args>: C<op>,
C<path> (the target of mkdir/rmdir/rm, the SOURCE of rename), C<target> (the
destination of rename only).  Returns 1 when the operation was accepted, 0
when it was refused synchronously - a refusal ALWAYS carries a coded C<error>
event on the same tick (check order: shutdown, busy, op, path):

=over 4

=item * C<manager_shutdown> - after L</shutdown> the manager is inert.

=item * C<fsop_busy> - a request is active or queued, a browse is in flight,
or another operation is running: the sftp session is strictly sequential, so
operations never queue behind transfers and never overtake each other (same
contract as L</browse_ls>).  The UI retries when the manager is idle again.

=item * C<bad_op> - unknown C<op> (only the four above; C<args> carry the
offending op).

=item * C<bad_remote_base> - path validation shared with the transfer scanner
(C<args> carry the offending path).  C<rename> validates C<target> too (its
C<args> carry the target); a missing target is rejected the same way.

=back

An ACCEPTED operation (return 1) ends with exactly ONE C<fsop_done> or
C<fsop_failed> event (L</drain_events> shapes), except after L</shutdown>,
which drops the in-flight operation silently.  Every operation except C<rm>
prechecks its target with C<ls -ln> first, so "name already taken" can be
told apart from a generic failure - POSIX C<rename> overwrites an existing
EMPTY target, so the rename precheck is mandatory, not an optimisation; a
C<not found> precheck means "no collision, proceed", any other precheck
error fails the operation with C<error> without guessing.  C<rmdir>
additionally refuses a NON-EMPTY directory with C<fsop_failed{code=>not_empty}>
WITHOUT sending anything (parity with the local helper).  A path that cannot
be quoted fails with C<error> and empty C<args>, mirroring L</browse_ls>.
As with browse: the normal connect flow runs when there is no session yet,
the operation has NO deadline, EOF/exit/conn-lost end it through the existing
fatal paths (C<fsop_failed> carries the fatal code), and L</cancel>
terminates it with C<fsop_failed{code=>cancelled}> and no Ctrl-C.  An
C<enqueue()> during an operation is queued normally and starts after it
completes.

Two documented limitations (C4 NITs, kept by decision).  The rename
precheck is check-then-act: between the C<ls> check and the C<rename>
command, a name taken at the target can be silently overwritten -
neither sftp nor Perl C<rename> exposes an atomic no-replace variant on
every platform (NIT-3).  And C<rmdir> whose target is a FILE is
classified C<not_empty> by the precheck (the C<ls> probe prints the
file's own entry), while the real C<rmdir> would fail with ENOTDIR -
the entry-based mapping is kept because the operation is refused either
way and no more precise msgid exists for it (NIT-1).

=cut

sub fs_op {
    my ($self, %args) = @_;

    if ($self->{shutdown}) {
        # Same inert-manager contract as enqueue() and browse_ls().
        $self->_event(error => code => 'manager_shutdown', args => []);
        return 0;
    }
    if ($self->{active} || $self->{browse} || $self->{fsop}
        || @{ $self->{queue} })
    {
        # Strictly sequential session (same contract as browse_ls()): reject
        # instead of queueing - an operation would sit behind an unbounded
        # transfer (owner decision).
        $self->_event(error => code => 'fsop_busy', args => []);
        return 0;
    }
    my $op = $args{op} // '';
    if ($op ne 'mkdir' && $op ne 'rename' && $op ne 'rmdir' && $op ne 'rm') {
        $self->_event(error => code => 'bad_op', args => ["$op"]);
        return 0;
    }
    # Synchronous validation shared with the scanner: a bad path never
    # reaches the session (same channel as enqueue's bad_direction).
    my $err = _remote_path_error($args{path});
    if ($err) {
        $self->_event(error => %{ $err });
        return 0;
    }
    if ($op eq 'rename') {
        # rename carries a destination: validate it too, so neither path
        # reaches the session unvalidated.
        my $terr = _remote_path_error($args{target});
        if ($terr) {
            $self->_event(error => %{ $terr });
            return 0;
        }
    }

    $self->{fsop} = {
        op       => $op,
        path     => $args{path},     # echoed verbatim in fsop_done/fsop_failed
        target   => $args{target},   # rename only
        # rm needs no probe; the others precheck the target name first.
        step     => ($op eq 'rm' ? 'send' : 'precheck'),
        cmd      => undef,           # the sent command (echo strip)
        awaiting => 0,
    };
    return 1;
}

=head2 cancel()

Requests cancellation of the active transfer and everything queued.  The
flag is processed on the next L</pump> tick: Ctrl-C (interrupts a running
file transfer), session close, queue drop (C<queue_dropped> event) and a
C<cancelled> event carrying the dropped count.  Safe in any phase.  During
a browse or an fsop no Ctrl-C is sent; the browse is terminated with
C<ls_failed{code=>cancelled}> and the operation with
C<fsop_failed{code=>cancelled}>.

=cut

sub cancel {
    my ($self) = @_;
    $self->{cancel_flag} = 1;
    return 1;
}

=head2 shutdown()

Window-close path: drops the queue, hard-closes the session exactly once
and marks the manager inert (C<pump> becomes a no-op).  Idempotent.  The
phase becomes C<'finished'>.  An in-flight browse or remote file operation
is dropped silently (no terminal event) - the caller of shutdown() knows
everything is dead.

=cut

sub shutdown {
    my ($self) = @_;
    return if $self->{shutdown}++;
    $self->{active} = undef;
    # Dropped silently, like the active request - the window is closing;
    # the POD documents that no terminal event follows (TODO.md F4 browse,
    # C4 fsop).
    $self->{browse} = undef;
    $self->{fsop}   = undef;
    $self->_drop_queue;
    $self->_close_session;
    $self->_set_phase('finished');
    return;
}

=head2 drain_events()

Returns (and clears) every event collected since the last drain, in order.
Event shapes (all are C<{ type => ..., ... }> hashes):

=over 4

=item * C<phase> - C<{ phase }>

=item * C<request_start> / C<request_done> / C<request_failed> -
C<{ direction, remote_base }>; C<request_start> also carries C<{ files }>
(an arrayref of the requested names) for explicit-file downloads only, so
the UI can log one started line per file; C<request_done> also C<{ n, m,
skipped, failed }> (C<n> counts put/get ATTEMPTS, C<failed> the put/get ops
that ended in a per-file error, C<skipped> the existing-target skips),
C<request_failed> also C<{ code, args }>

=item * C<progress> - C<{ n, m, name, size }>: the C<n>-th file attempt
(out of C<m> put/get ops; n counts failures too), current file name/size

=item * C<warning> / C<error> / C<fatal> - C<{ code, args }>: coded
payloads only (names/paths/lines), never secret values

=item * C<cancelled> - C<{ dropped }>; C<queue_dropped> - C<{ count }>

=item * C<ls_done> - C<{ path, entries, warnings }>: entries are the
C<parse_ls_long> hashes (C<{name, type, size}>) in listing order;
C<warnings> are coded C<{code, args}> (e.g. C<malformed_line>) and are
ALWAYS present (possibly empty) - they ride on the listing event, there
are no separate warning events for browse

=item * C<ls_failed> - C<{ path, code, args }>: C<not_found> (args
C<[]>), C<error> (args carry the raw sftp failure line), any fatal code
(args = the fatal args) when the session dies mid-browse, C<cancelled>
when L</cancel> drops it.  C<path> echoes the L</browse_ls> argument
verbatim

=item * C<fsop_done> - C<{ op, path, (target) }>: a remote file operation
(L</fs_op>) succeeded.  C<target> rides along for C<rename> only; C<path>
echoes the L</fs_op> argument verbatim

=item * C<fsop_failed> - C<{ op, path, (target), code, args }>: the
operation did NOT happen.  C<code> is C<exists> (the target name is
taken), C<not_empty> (a non-empty directory was refused BEFORE anything
was sent), C<error> (the precheck or the command itself failed; C<args>
carry the raw sftp failure line, or C<[]> when the path could not be
quoted), C<cancelled> when L</cancel> drops it, or any fatal code (the
session died mid-operation; args = the fatal args).  C<target> rides along
for C<rename> only

=back

=cut

sub drain_events {
    my ($self) = @_;
    my $events = $self->{events};
    $self->{events} = [];
    return $events;
}

# ---- connect -----------------------------------------------------------------

# Spawn the sftp child and enter the connecting phase.  The connect
# deadline covers DNS and a silent peer beyond ssh's ConnectTimeout (which
# only bounds the TCP connect); it is checked per tick via the injectable
# clock.
sub _start_connect {
    my ($self) = @_;
    $self->{active} = undef;

    my ($argv, $errors) = build_sftp_argv($self->{auth});
    if (!$argv) {
        # argv problems are fatal for the whole session.  _fatal fails every
        # queued request (nothing is active during the connect phase); any
        # further argv errors ride along as extra fatal events.
        my @errs = @{ $errors // [] };
        @errs = ({ code => 'spawn_failed', args => [] }) unless @errs;
        my $first = shift @errs;
        $self->_fatal($first->{code}, $first->{args} // []);
        $self->_event(fatal => code => $_->{code}, args => $_->{args} // [])
            for @errs;
        return;
    }

    my $auth = ref $self->{auth} eq 'HASH' ? $self->{auth} : {};
    $self->{connect_deadline} = $self->{now_cb}->()
        + ($auth->{connect_timeout} // 40) + _CONNECT_GRACE();
    $self->_set_phase('connecting');

    my $session = eval { $self->{spawn_cb}->($argv) };
    if ($@) {
        # Spawn died (missing Expect, fork failure, ...): carry the reason
        # so the spawn_failed event is diagnosable (TODO.md F4 review).
        $self->_fatal('spawn_failed', ["$@"]);
        return;
    }
    if (!defined $session) {
        $self->_fatal('spawn_failed', ['spawn callback returned no session']);
        return;
    }
    $self->{session} = $session;
    $self->{session_closed} = 0;
    # stdout logging OFF before anything else can reach the log: the child
    # echoes our stdin (including passwords) back through the pty.
    if (!eval { $session->log_stdout(0); 1 }) {
        $self->_fatal('spawn_failed', ['log_stdout']);
        return;
    }
    return;
}

# One connecting-phase wait: fatal patterns first, then the auth prompts,
# then the host-key safety net, then the first sftp prompt (=> ready).
# Bare qr// patterns share one parm_nr, so the match is classified by its
# TEXT (TODO.md F4 Expect notes).
sub _pump_connect {
    my ($self) = @_;

    if ($self->{now_cb}->() > $self->{connect_deadline}) {
        $self->_fatal('connect_timeout', [ _CONNECT_GRACE() ]);
        return;
    }

    my @res = eval {
        $self->{session}->expect($self->{tick},
            $RE_HOSTKEY_CHANGED, $RE_HOSTKEY_REFUSED, $RE_CONNECT_LOST,
            $RE_NAME_RESOLUTION, $RE_AUTH_DENIED, $RE_PASSPHRASE,
            $RE_HOSTKEY_NEW, $RE_PROMPT);
    };
    if ($@) {
        # A dying expect() must not escape the pump tick and kill the UI
        # timer callback; the session is gone either way.  The raw death
        # text may carry an echoed password, so it rides along as detail
        # (log pane only, _fatal contract) and never as event args.
        $self->_fatal('session_error', [], "$@");
        return;
    }
    my ($nr, $err, $match, $before) = @res;

    if (defined $match) {
        if    ($match =~ $RE_HOSTKEY_CHANGED)  { $self->_fatal('hostkey_changed', [$match]) }
        elsif ($match =~ $RE_HOSTKEY_REFUSED)  { $self->_fatal('hostkey_refused', [$match]) }
        elsif ($match =~ $RE_CONNECT_LOST)     { $self->_fatal('connect_lost', [$match]) }
        elsif ($match =~ $RE_NAME_RESOLUTION)  { $self->_fatal('dns_error', [$match]) }
        elsif ($match =~ $RE_AUTH_DENIED)      { $self->_fatal('auth_denied', [$match]) }
        elsif ($match =~ /pass\s*phrase/i) {
            # Key passphrase prompt: send the passphrase, NEVER the password.
            # /pass\s*phrase/i covers both "passphrase" and PEM's two-word
            # "pass phrase".  With no passphrase configured there is nothing
            # valid to answer - fail instead of handing the password to a
            # prompt that was not meant for it.
            my $pp = $self->{auth}{passphrase};
            if (!defined $pp || !length $pp) {
                $self->_fatal('no_passphrase', [$match]);
            } else {
                $self->_send_line($pp);
            }
        }
        elsif ($match =~ $RE_PASSPHRASE) {
            $self->_send_line($self->{auth}{password} // '');
        }
        elsif ($match =~ $RE_HOSTKEY_NEW) {
            # Safety net only: argv already pins StrictHostKeyChecking to
            # accept-new or yes, so this prompt should never appear.
            if ($self->{auth}{accept_new}) {
                $self->_send_line('yes');
            } else {
                $self->_fatal('hostkey_refused', [$match]);
            }
        }
        elsif ($match =~ $RE_PROMPT) {
            $self->_set_phase('ready');
        }
        # An unexpected match is ignored; the next tick keeps waiting.
        return;
    }

    # No match: '1:TIMEOUT' (or nothing at all) just means "keep waiting" -
    # only the 2:/3:/4: deaths are fatal (TODO.md F4 Expect notes).
    return if !defined $err || $err =~ /\A1:/;
    $self->_fatal_from_expect($err, $before);
    return;
}

# Write one line to the child's stdin (a secret, or the host-key answer)
# and wipe the accumulator: the tick pump re-matches the accumulated buffer
# on every expect() call, and without the clear the prompt could match
# again and send the secret twice.
sub _send_line {
    my ($self, $line) = @_;
    my $ok = eval {
        $self->{session}->send($line . "\n");
        $self->{session}->clear_accum;
        1;
    };
    if (!$ok) {
        $self->_fatal('session_error', [], "$@");
    }
    return;
}

# Map an expect() death status to a coded fatal.  On these paths Expect has
# already hard-closed the child itself (its EOF chain ends in its own
# hard_close, which clears exp_Pid - TODO.md F4 Expect notes), so the
# follow-up _close_session returns immediately there; the session_closed
# flag keeps every OTHER terminal path at exactly one hard_close.
# $before is the leftover output at death (see _pump_connect); it is only
# consulted in the connecting phase, where it carries the child's reason.
sub _fatal_from_expect {
    my ($self, $err, $before) = @_;
    if ($self->{phase} eq 'connecting') {
        # BUG-3: a connect-phase death is the owner's «host unreachable»
        # case - the session never came up and the raw '3:Child PID ...
        # exited with status 255' means nothing to the user.  The leftover
        # output is the only place the child's reason survives: classify it
        # (friendly code + matched fragment) and keep the technical death
        # text as log-only detail.
        my ($code, $args) = _connect_death_reason($before);
        $self->_fatal($code, $args, "$err");
        return;
    }
    if ($err =~ /\A2:/) {
        $self->_fatal('session_eof', []);
    } elsif ($err =~ /\A3:/) {
        # Session died after it was up (transfer/browse).  The args keep the
        # raw death text for the existing pins, but the msgid renders nothing
        # from them any more (BUG-3) - the text rides along as detail.
        $self->_fatal('session_exit', ["$err"], "$err");
    } else {
        # Unlike session_exit above, no pin depends on these args, so the
        # raw death text rides along as detail (log pane) only.
        $self->_fatal('session_error', [], "$err");
    }
    return;
}

# Classify a connect-phase death from the leftover output: the first live
# pattern that matches wins (same order as _pump_connect), and ONLY the
# matched fragment is returned - the full buffer may echo the password, so
# it is never handed back.  ssh's own 'Connection timed out' message =>
# connect_timeout (the usual real TCP-timeout path).  No leftover, no match
# => connect_failed.
sub _connect_death_reason {
    my ($before) = @_;
    if (defined $before) {
        for my $p (@CONNECT_DEATH_CHECKS) {
            if ($before =~ $p->[0]) {
                return ($p->[1], [$&]);
            }
        }
        # K6 review MAJOR: ssh -o ConnectTimeout=N prints 'ssh: connect to
        # host ... Connection timed out' and EXITS at N - before the
        # N+grace deadline fires - so a real TCP timeout almost always
        # arrives HERE, not through the deadline branch.  Without this, the
        # generic connect_failed would hide the timeout cause.  Same code
        # and grace args as the deadline path.
        return ('connect_timeout', [ _CONNECT_GRACE() ])
            if $before =~ /Connection timed out/i;
    }
    return ('connect_failed', []);
}

=head2 _default_spawn(\@argv)

The default spawn callback: runs the system C<sftp> under Expect.  Expect
is required lazily so this module stays loadable (and testable) on systems
without it.  C<LC_ALL>/C<LANG> are forced to C around the spawn only - the
child inherits them (English month names for L</parse_ls_long>) while the
UI's own locale stays untouched.  Returns the session; a failed
require/spawn dies (the caller's eval reports it as C<spawn_failed>
carrying the die text).

=cut

sub _default_spawn {
    my ($argv) = @_;
    return undef if ref $argv ne 'ARRAY' || !@$argv;
    # require/Expect->spawn die straight to the caller (the eval in
    # _start_connect turns $@ into a spawn_failed fatal): swallowing it
    # here would lose the reason (missing Expect, fork failure, ...) that
    # makes the event diagnosable (TODO.md F4 review).
    require Expect;
    local $ENV{LC_ALL} = 'C';
    local $ENV{LANG} = 'C';
    return Expect->spawn(@$argv);
}

# ---- requests ----------------------------------------------------------------

# Take the next queued request and prepare its scanner.  The local walk
# (upload) and the local-target check (download) are synchronous; the
# remote observations run through the pump, one 'ls' per step.
sub _start_request {
    my ($self) = @_;
    my $req = shift @{ $self->{queue} };
    my $dir = $req->{direction};

    $self->_set_phase('transferring');
    # Explicit-file downloads (TODO MAJOR-1/C10; owner decision, 2027-01-01) carry the
    # requested names so the UI can log one started line per file; dir mode
    # and uploads emit no files payload.  The ref check (not just defined)
    # keeps a malformed files shape out of the copy: _scan_new rejects it
    # with a coded bad_files event, so the request still ends terminally
    # instead of dying here before validation (reviewer C2 MAJOR-1).
    my %start = (direction => $dir, remote_base => $req->{remote_base});
    $start{files} = [ @{ $req->{files} } ]
        if $dir eq 'download' && ref $req->{files} eq 'ARRAY';
    $self->_event(request_start => %start);

    my %spec = (
        mode      => $dir,
        overwrite => $req->{overwrite},
        base      => $req->{remote_base},
    );
    if ($dir eq 'upload') {
        my $walk = walk_local($req->{local_root});
        for my $w (@{ $walk->{warnings} }) {
            $self->_event(warning => %{ $w });
        }
        if (!$walk->{ok}) {
            $self->_request_failed($req, $walk->{warnings}[0]);
            return;
        }
        $spec{entries} = $walk->{entries};
    } else {
        $spec{target} = $req->{local_target};
        # Explicit-file download (TODO MAJOR-1/C10); _scan_new validates.
        $spec{files} = $req->{files} if defined $req->{files};
    }

    my $s = _scan_new(%spec);
    if ($s->{done} && $s->{error}) {
        $self->_request_failed($req, $s->{error});
        return;
    }
    $self->{active} = {
        req       => $req,
        scanner   => $s,
        planning  => 1,
        ops       => [],
        op_idx    => 0,
        total     => 0,
        n         => 0,
        failed    => 0,
        awaiting  => 0,
        cmd       => undef,
        ls_path   => undef,
        exec_kind => undef,
    };
    return;
}

# One pump step of the active request.  While a command is in flight this
# performs the single expect() wait; otherwise it runs deterministic work
# (plan completion, local mkdir, sending the next command).
sub _pump_active {
    my ($self) = @_;
    my $a = $self->{active} or return;

    if ($a->{awaiting}) {
        # Command wait: the prompt plus a connection-lost safety net ONLY
        # (no RE_FILE_FAIL pattern - per-file failures are scanned from the
        # output below; no command timeout - a legitimate large transfer
        # must never be killed, EOF/conn-lost ends the wait).
        my @res = eval {
            $self->{session}->expect($self->{tick}, $RE_PROMPT, $RE_CONN_LOST);
        };
        if ($@) {
            # See _pump_connect: a dying expect() becomes a coded fatal,
            # never an exception escaping the UI timer callback.
            $self->_fatal('session_error', [], "$@");
            return;
        }
        my ($nr, $err, $match, $before) = @res;
        if (!defined $match) {
            # '1:TIMEOUT' just means "keep waiting" - a legitimate large
            # transfer must never be killed by an idle tick; only the
            # 2:/3:/4: deaths are fatal.
            return if !defined $err || $err =~ /\A1:/;
            $self->_fatal_from_expect($err);
            return;
        }
        if ($match =~ $RE_CONN_LOST) {
            $self->_fatal('conn_lost', [$match]);
            return;
        }
        my $out = $self->_strip_echo($before, $a->{cmd});
        $a->{awaiting} = 0;
        $self->_command_done($out);
        # The next step may be another send or pure local work; no second
        # expect() in this pump (one wait per tick).
        $self->_active_step if $self->{active};
        return;
    }

    $self->_active_step;
    return;
}

# ---- browse: one 'ls' for the remote panel, outside the request lifecycle ----

# One pump step of an in-flight browse: send the 'ls' (deterministic) or
# perform its single expect() wait.  Same wait discipline as _pump_active:
# prompt + connection-lost safety net, no RE_FILE_FAIL pattern (failures are
# scanned from the output), no per-ls deadline - a legitimate large listing
# must never be killed by an idle tick; EOF/exit/conn-lost end the wait
# through the existing fatal paths, which terminate the browse (_fatal).
sub _pump_browse {
    my ($self) = @_;
    my $b = $self->{browse} or return;

    if ($b->{awaiting}) {
        my @res = eval {
            $self->{session}->expect($self->{tick}, $RE_PROMPT, $RE_CONN_LOST);
        };
        if ($@) {
            # See _pump_connect: a dying expect() becomes a coded fatal.
            $self->_fatal('session_error', [], "$@");
            return;
        }
        my ($nr, $err, $match, $before) = @res;
        if (!defined $match) {
            # '1:TIMEOUT' just means "keep waiting" (see _pump_active).
            return if !defined $err || $err =~ /\A1:/;
            $self->_fatal_from_expect($err);
            return;
        }
        if ($match =~ $RE_CONN_LOST) {
            $self->_fatal('conn_lost', [$match]);
            return;
        }
        my $out = $self->_strip_echo($before, $b->{cmd});
        $self->_browse_done($out);
        return;
    }

    # Deterministic: send the listing command.  The path passed browse_ls
    # validation, so quote_sftp_arg cannot reject it; the undef branch is a
    # belt-and-braces guard (coded, never silent) - args => [] keeps its
    # event form inside the ls_failed contract from the POD.
    my $q = quote_sftp_arg($b->{path});
    if (!defined $q) {
        $self->{browse} = undef;
        $self->_event(ls_failed => path => $b->{path},
                      code => 'error', args => []);
        return;
    }
    $self->_send_cmd($b, 'ls -ln ' . $q);
    return;
}

# Classify the ls output of a completed browse and emit its terminal event.
# Reuses _ls_result (not_found / error-line / parse_ls_long) with the
# browsed path as the listing base (BUG-4: Windows hosts emit full-path
# entry names), so the Uploading/Fetcheting progress-noise skip and the
# entry-line skip in the failure scans are inherited; warnings ride on
# ls_done (one atomic event for the UI).
sub _browse_done {
    my ($self, $out) = @_;
    my $b = $self->{browse} or return;
    my $path = $b->{path};
    $self->{browse} = undef;

    my $r = $self->_ls_result($out, $path);
    if (ref $r eq 'HASH' && $r->{ok}) {
        $self->_event(ls_done =>
            path     => $path,
            entries  => $r->{entries}  // [],
            warnings => $r->{warnings} // []);
    } elsif (ref $r eq 'HASH' && ($r->{code} // '') eq 'not_found') {
        $self->_event(ls_failed => path => $path,
                      code => 'not_found', args => []);
    } else {
        $self->_event(ls_failed => path => $path,
                      code => 'error',
                      args => [ ref $r eq 'HASH' ? ($r->{message} // 'error')
                                                : 'error' ]);
    }
    return;
}

# ---- fsop: one remote file operation (mkdir/rename/rmdir/rm) ------------------

# One pump step of an in-flight fsop: send the precheck ls / the op command
# (deterministic) or perform its single expect() wait.  Same wait discipline
# as _pump_browse: prompt + connection-lost safety net, no per-op deadline -
# EOF/exit/conn-lost end the wait through the existing fatal paths, which
# terminate the operation (_fatal).  The state alternates send/expect exactly
# like browse (one expect per tick); the precheck answer may advance the step
# to 'send', whose command goes out on the next tick.
sub _pump_fsop {
    my ($self) = @_;
    my $f = $self->{fsop} or return;

    if ($f->{awaiting}) {
        my @res = eval {
            $self->{session}->expect($self->{tick}, $RE_PROMPT, $RE_CONN_LOST);
        };
        if ($@) {
            # See _pump_connect: a dying expect() becomes a coded fatal.
            $self->_fatal('session_error', [], "$@");
            return;
        }
        my ($nr, $err, $match, $before) = @res;
        if (!defined $match) {
            # '1:TIMEOUT' just means "keep waiting" (see _pump_active).
            return if !defined $err || $err =~ /\A1:/;
            $self->_fatal_from_expect($err);
            return;
        }
        if ($match =~ $RE_CONN_LOST) {
            $self->_fatal('conn_lost', [$match]);
            return;
        }
        my $out = $self->_strip_echo($before, $f->{cmd});
        $f->{awaiting} = 0;
        if ($f->{step} eq 'precheck') {
            $self->_fsop_precheck_done($out);
        } else {
            $self->_fsop_send_done($out);
        }
        return;
    }

    # Deterministic: send the precheck probe ('precheck' step) or the op
    # command itself ('send' step).  Paths passed fs_op validation, so
    # quote_sftp_arg cannot reject them; the undef branches are
    # belt-and-braces guards (coded, never silent), same shape as
    # _pump_browse.
    if ($f->{step} eq 'precheck') {
        # rename probes the TARGET (the name that must be free), the rest
        # probe their own path.
        my $q = quote_sftp_arg($f->{op} eq 'rename' ? $f->{target}
                                                    : $f->{path});
        if (!defined $q) {
            $self->_fsop_fail('error', []);
            return;
        }
        $self->_send_cmd($f, 'ls -ln ' . $q);
        return;
    }
    my @paths = $f->{op} eq 'rename' ? ($f->{path}, $f->{target})
                                     : ($f->{path});
    my @quoted;
    for my $p (@paths) {
        my $q = quote_sftp_arg($p);
        if (!defined $q) {
            $self->_fsop_fail('error', []);
            return;
        }
        push @quoted, $q;
    }
    # The op names ARE the sftp command words (mkdir/rename/rmdir/rm).
    $self->_send_cmd($f, $f->{op} . ' ' . join(' ', @quoted));
    return;
}

# Classify the precheck ls output and either fail the operation (target name
# taken, non-empty dir, ambiguous precheck error) or advance to the send
# step.  Reuses _ls_result - the same not_found / error-line protocol as
# browse - with the PROBED path as the listing base.
sub _fsop_precheck_done {
    my ($self, $out) = @_;
    my $f = $self->{fsop} or return;
    my $probe = $f->{op} eq 'rename' ? $f->{target} : $f->{path};
    my $r = $self->_ls_result($out, $probe);
    if (ref $r eq 'HASH' && $r->{ok}) {
        if ($f->{op} eq 'rmdir') {
            my @names = map { $_->{name} } @{ $r->{entries} // [] };
            if (@names) {
                # Non-empty: refuse WITHOUT sending anything (parity with
                # the local helper, which maps ENOTEMPTY to this code).
                $self->_fsop_fail('not_empty', []);
                return;
            }
            # Empty directory: fall through to the send step.
        } else {
            # mkdir/rename: the destination name is taken.  POSIX rename
            # overwrites an existing EMPTY target, so for rename this
            # refusal is mandatory, not an optimisation (C4 design R3).
            $self->_fsop_fail('exists', []);
            return;
        }
    } elsif (ref $r eq 'HASH' && ($r->{code} // '') eq 'not_found') {
        # No collision - proceed (for rmdir on a missing dir the rmdir
        # itself fails and reports the generic error).
    } else {
        # Ambiguous precheck failure (RE_FILE_FAIL line, unparsable output):
        # do not guess - fail with 'error' and the raw line in args.
        $self->_fsop_fail('error',
            [ ref $r eq 'HASH' ? ($r->{message} // 'error') : 'error' ]);
        return;
    }
    # Precheck passed: arm the op command for the next tick.
    $f->{step} = 'send';
    return;
}

# Classify the op command's own output: the sftp client prints ONE failure
# line and nothing on success (no entry lines can appear here), so any
# RE_FILE_FAIL line is a generic 'error' (raw line in args) and silence
# means success.  The entry/progress skips mirror _ls_result's scan.
sub _fsop_send_done {
    my ($self, $out) = @_;
    for my $line (split /\n/, $out) {
        $line =~ s/\r\z//;
        next if $line =~ /\A[dbsclpw-][a-zA-ZSt-]{9}/;    # entry line
        next if $line =~ /\A(?:Uploading|Fetching)\b/;    # progress noise
        if ($line =~ $RE_FILE_FAIL) {
            $self->_fsop_fail('error', [$line]);
            return;
        }
    }
    $self->_fsop_done();
    return;
}

# Terminal success: exactly one fsop_done ("accepted op => exactly one
# terminal event", same contract as browse).
sub _fsop_done {
    my ($self) = @_;
    my $f = $self->{fsop} or return;
    $self->{fsop} = undef;
    $self->_event(fsop_done =>
        op   => $f->{op},
        path => $f->{path},
        ($f->{op} eq 'rename' ? (target => $f->{target}) : ()));
    return;
}

# Terminal failure: exactly one fsop_failed.  The target rides along for
# rename only (the UI needs both paths to name the operation).  $args
# defaults to []; the unquotable guards in _pump_fsop pass [] explicitly.
sub _fsop_fail {
    my ($self, $code, $args) = @_;
    my $f = delete $self->{fsop} or return;
    $args //= [];
    $self->_event(fsop_failed =>
        op       => $f->{op},
        path     => $f->{path},
        ($f->{op} eq 'rename' ? (target => $f->{target}) : ()),
        code     => $code,
        args     => $args);
    return;
}

# Advance the active request through deterministic work: finish planning,
# create local dirs, send the next remote command.  Loops over purely local
# steps; a sent command arms the wait and returns (its completion is
# observed on a later pump).
sub _active_step {
    my ($self) = @_;
    while (my $a = $self->{active}) {
        # ---- planning: one remote 'ls' observation per step ----
        if ($a->{planning}) {
            my $s = $a->{scanner};
            if ($s->{error}) {
                # Plan errors are NOT fatal (TODO.md F4): the session stays
                # open and the next queued request starts.
                $self->_request_failed($a->{req}, $s->{error});
                next;
            }
            my $path = $s->{need_ls};
            if (defined $path && length $path) {
                my $q = quote_sftp_arg($path);
                if (!defined $q) {
                    # Unquotable remote path: feed it back as an ls failure
                    # so the scanner skips the subtree with a warning.
                    _scan_feed($s, $path,
                        { ok => 0, code => 'error', message => 'unquotable path' });
                    next;
                }
                $a->{ls_path} = $path;
                $self->_send_cmd($a, 'ls -ln ' . $q);
                return;
            }
            # Planning done: hand the plan to the executor.
            $a->{planning} = 0;
            $a->{ops}   = $s->{ops};
            $a->{total} = scalar grep { $_->{op} eq 'put' || $_->{op} eq 'get' } @{ $s->{ops} };
            for my $w (@{ $s->{warnings} }) {
                $self->_event(warning => %{ $w });
            }
            next;
        }

        # ---- executing ----
        if ($a->{op_idx} >= scalar @{ $a->{ops} }) {
            $self->_request_done($a);
            next;
        }
        my $op = $a->{ops}[ $a->{op_idx} ];
        $a->{op_idx}++;

        if ($op->{op} eq 'mkdir_local') {
            # Local dirs (download) are created synchronously - no session
            # wait (TODO.md F4).
            $self->_mkdir_local($op->{path});
            next;
        }

        my ($cmd, $kind);
        if ($op->{op} eq 'mkdir') {
            my $q = quote_sftp_arg($op->{path});
            if (!defined $q) {
                $self->_event(error => code => 'unquotable_path', args => [ $op->{path} ]);
                next;
            }
            $cmd = 'mkdir ' . $q;
            $kind = 'mkdir';
        } else {
            # put / get: per-file progress (OQ-6).  n counts attempts -
            # including failures - so it always reaches m.
            $a->{n}++;
            $self->_event(progress =>
                n => $a->{n}, m => $a->{total},
                name => $op->{name}, size => $op->{size});
            my $q1 = quote_sftp_arg($op->{op} eq 'put' ? $op->{local}  : $op->{remote});
            my $q2 = quote_sftp_arg($op->{op} eq 'put' ? $op->{remote} : $op->{local});
            if (!defined $q1 || !defined $q2) {
                # BUG-2: a per-file failure - the attempt was counted (n++)
                # but the file was never sent; the done line reports it.
                $a->{failed}++;
                $self->_event(error => code => 'unquotable_path', args => [ $op->{name} ]);
                next;
            }
            $cmd = $op->{op} . ' ' . $q1 . ' ' . $q2;
            $kind = 'transfer';
        }
        $a->{exec_kind} = $kind;
        $self->_send_cmd($a, $cmd);
        return;
    }
    return;
}

# One sftp command finished (its prompt matched): classify the output.
sub _command_done {
    my ($self, $out) = @_;
    my $a = $self->{active} or return;

    if ($a->{planning}) {
        my $path = delete $a->{ls_path};
        return unless defined $path;    # prompt without a pending ls: ignore
        # Scanner result protocol (TODO.md F4): Can't ls ... not found =>
        # not_found; any other failure line => error; else parse entries.
        _scan_feed($a->{scanner}, $path, $self->_ls_result($out, $path));
        return;
    }

    # Executing: per-file failures are scanned from the output (RE_FILE_FAIL
    # is deliberately NOT an expect pattern).  Listing-entry-looking lines
    # are excluded so a file named e.g. "Permission denied" cannot trip it.
    my @fails;
    for my $line (split /\n/, $out) {
        $line =~ s/\r\z//;
        next if !length $line;
        next if $line =~ /\A[dbsclpw-][a-zA-ZSt-]{9}/;
        # sftp progress lines ("Uploading foo (42%)") carry the file name:
        # a name that happens to contain a RE_FILE_FAIL phrase must not be
        # mistaken for a failure.  Real failure lines never start this way.
        next if $line =~ /\A(?:Uploading|Fetching)\b/;
        push @fails, $line if $line =~ $RE_FILE_FAIL;
    }
    return unless @fails;
    my $line = $fails[0];
    if ($a->{exec_kind} eq 'mkdir' && $a->{req}{overwrite}) {
        # Overwrite mode: the sftp client prints only the generic fx2txt
        # text for mkdir failures ("remote mkdir \"...\": Failure"), so an
        # existing dir cannot be told apart from a real error here.  Both
        # are non-events: the dir is there already, or a real failure
        # surfaces as per-file put/get errors, which keep reporting.
        return;
    }
    # BUG-2: a transfer failure is a per-file error (the done line counts
    # it in 'failed'); a mkdir failure is directory plumbing - its log line
    # stays, but the file-count summary is not touched (a real mkdir problem
    # surfaces as per-file put/get failures anyway).
    $a->{failed}++ if $a->{exec_kind} ne 'mkdir';
    $self->_event(error =>
        code => ($a->{exec_kind} eq 'mkdir' ? 'mkdir_failed' : 'transfer_failed'),
        args => [ $line ]);
    return;
}

# Classify raw 'ls -ln' output (echo stripped) into the scanner result
# protocol: { ok=>0, code=>'not_found' } / { ok=>0, code=>'error', message }
# / parse_ls_long().  $base is the directory being listed (threaded from
# the browse/request context) so parse_ls_long can accept the full-path
# entry names Windows SFTP hosts emit (BUG-4).
sub _ls_result {
    my ($self, $out, $base) = @_;
    for my $line (split /\n/, $out) {
        $line =~ s/\r\z//;
        next if $line =~ /\A[dbsclpw-][a-zA-ZSt-]{9}/;    # entry line
        return { ok => 0, code => 'not_found' } if $line =~ /Can't ls:.*not found/;
    }
    for my $line (split /\n/, $out) {
        $line =~ s/\r\z//;
        next if $line =~ /\A[dbsclpw-][a-zA-ZSt-]{9}/;
        next if $line =~ /\A(?:Uploading|Fetching)\b/;    # progress line, see _command_done
        return { ok => 0, code => 'error', message => $line } if $line =~ $RE_FILE_FAIL;
    }
    return parse_ls_long($out, $base);
}

# Local directory creation for downloads: synchronous File::Path::mkpath
# inside eval (no session wait).  Failures are per-op errors; the request
# continues (files under it report individually).
sub _mkdir_local {
    my ($self, $path) = @_;
    return 0 if !defined $path || !length $path;
    my $ok = eval {
        # Plain string, NOT [\ $path ]: in the new style (trailing hashref)
        # mkpath takes a LIST of paths, so an arrayref here would be taken
        # as one path and stringified to ARRAY(0x...) in the CWD.
        File::Path::mkpath($path, { verbose => 0 });
        1;
    };
    if (!$ok) {
        $self->_event(error => code => 'mkdir_local_failed', args => [ $path, "$@" ]);
        return 0;
    }
    return 1;
}

# Send one command line and arm the prompt wait.  clear_accum BEFORE the
# send keeps the next $before clean for the echo strip; the wait itself
# happens on a later pump (one expect per pump).
sub _send_cmd {
    my ($self, $state, $cmd) = @_;
    # $state is $self->{active}, $self->{browse} or $self->{fsop}: all three
    # carry cmd/awaiting.  All callers guard it; the check keeps a future
    # undef from dereferencing outside the eval (the old '$self->{active} or
    # return' did the same).
    return unless $state;
    $state->{cmd} = $cmd;
    my $ok = eval {
        $self->{session}->clear_accum;
        $self->{session}->send($cmd . "\n");
        1;
    };
    if (!$ok) {
        $state->{awaiting} = 0;
        $self->_fatal('session_error', [], "$@");
        return;
    }
    $state->{awaiting} = 1;
    return;
}

# Strip the tty echo of the command we just sent (the child echoes its
# stdin) so the output scan sees only the command's own output.
sub _strip_echo {
    my ($self, $before, $cmd) = @_;
    return '' unless defined $before;
    (my $out = $before) =~ s/\A\Q$cmd\E(?:\r\n|\r|\n)?//;
    return $out;
}

# ---- request completion / terminal paths -------------------------------------

sub _request_done {
    my ($self, $a) = @_;
    my $req = $a->{req};
    $self->{active} = undef;
    $self->_set_phase(@{ $self->{queue} } ? 'transferring' : 'finished');
    $self->_event(request_done =>
        direction   => $req->{direction},
        remote_base => $req->{remote_base},
        n           => $a->{n},
        m           => $a->{total},
        skipped     => $a->{scanner}{skipped},
        failed      => $a->{failed});
    return;
}

# A plan-time failure (bad path, missing remote base, ...): NOT fatal - the
# session stays open and the next queued request starts.
sub _request_failed {
    my ($self, $req, $error) = @_;
    $self->{active} = undef;
    $self->_set_phase(@{ $self->{queue} } ? 'transferring' : 'finished');
    $self->_event(request_failed =>
        direction   => $req->{direction},
        remote_base => $req->{remote_base},
        code        => $error->{code},
        args        => $error->{args} // []);
    return;
}

# Fatal: the session is gone (or never came up).  The active request fails
# with it; a connect-phase fatal (nothing active yet) fails EVERY queued
# request instead, so each request still ends with a terminal event.  The
# queue is dropped and the phase becomes 'failed'; a later enqueue
# reconnects.  $detail (optional, BUG-3): technical text for the log pane
# ONLY - the UI renders it nowhere else (status bar/dialog stay friendly).
sub _fatal {
    my ($self, $code, $args, $detail) = @_;
    $args //= [];
    # An in-flight fsop never completes: terminate it with a coded
    # fsop_failed FIRST (same "accepted op => exactly one terminal event"
    # contract as browse), then the request events.  The session is gone
    # either way.
    if ($self->{fsop}) {
        my $f = delete $self->{fsop};
        $self->_event(fsop_failed =>
            op       => $f->{op},
            path     => $f->{path},
            ($f->{op} eq 'rename' ? (target => $f->{target}) : ()),
            code     => $code,
            args     => $args);
    }
    # An in-flight browse never completes: terminate it with a coded
    # ls_failed FIRST (the UI contract is "accepted browse => exactly one
    # ls_done or ls_failed"); the session is gone either way.
    if ($self->{browse}) {
        my $path = $self->{browse}{path};
        $self->{browse} = undef;
        $self->_event(ls_failed => path => $path,
                      code => $code, args => $args);
    }
    if ($self->{active}) {
        my $req = $self->{active}{req};
        $self->_event(request_failed =>
            direction   => $req->{direction},
            remote_base => $req->{remote_base},
            code        => $code,
            args        => $args);
        $self->{active} = undef;
    } else {
        for my $req (@{ $self->{queue} }) {
            $self->_event(request_failed =>
                direction   => $req->{direction},
                remote_base => $req->{remote_base},
                code        => $code,
                args        => $args);
        }
    }
    $self->_drop_queue;
    $self->_close_session;
    $self->_event(fatal => code => $code, args => $args,
                  (defined $detail ? (detail => $detail) : ()));
    $self->_set_phase('failed');
    return;
}

# Cancel processing (from the pump tick): Ctrl-C interrupts a running file
# transfer (sftp returns to its prompt), then the session closes, the queue
# is dropped with a report, a browse in flight is terminated with
# ls_failed{cancelled} and an fsop with fsop_failed{cancelled}.
sub _do_cancel {
    my ($self) = @_;
    $self->{cancel_flag} = 0;
    return if $self->{shutdown};
    # failed/cancelled are terminal for a REQUEST, but a browse or an fsop in
    # flight is still cancellable: browse_ls/fs_op reconnect on demand from
    # those phases (busy is the only gate), so cancel must end them with
    # coded events instead of letting the next pump finish them.
    return if !$self->{browse} && !$self->{fsop}
        && $self->{phase} =~ /\A(?:failed|cancelled)\z/;

    if ($self->{phase} eq 'transferring'
        && $self->{session} && !$self->{session_closed}) {
        eval { $self->{session}->send("\x03") };
    }
    $self->{active} = undef;
    # A browse or an fsop in flight is terminated with a coded event; no
    # Ctrl-C is sent for them (the transferring-only guard above already
    # keeps it that way - an ls/op is one fast command, nothing to
    # interrupt).
    if ($self->{fsop}) {
        my $f = delete $self->{fsop};
        $self->_event(fsop_failed =>
            op       => $f->{op},
            path     => $f->{path},
            ($f->{op} eq 'rename' ? (target => $f->{target}) : ()),
            code     => 'cancelled', args => []);
    }
    if ($self->{browse}) {
        my $path = $self->{browse}{path};
        $self->{browse} = undef;
        $self->_event(ls_failed => path => $path,
                      code => 'cancelled', args => []);
    }
    $self->_close_session;
    my $dropped = $self->_drop_queue;
    $self->_set_phase('cancelled');
    $self->_event(cancelled => dropped => $dropped);
    return;
}

sub _drop_queue {
    my ($self) = @_;
    my $n = scalar @{ $self->{queue} };
    return 0 unless $n;
    $self->{queue} = [];
    $self->_event(queue_dropped => count => $n);
    return $n;
}

# Hard-close the child EXACTLY once (lessons B1/B6/B7): every terminal path
# goes through here and the flag makes repeats no-ops.  After a real EOF
# Expect has already hard-closed the session, so our repeat returns
# immediately there too.
sub _close_session {
    my ($self) = @_;
    return if $self->{session_closed};
    $self->{session_closed} = 1;
    my $session = delete $self->{session};
    eval { $session->hard_close };
    return;
}

sub _set_phase {
    my ($self, $phase) = @_;
    return if $self->{phase} eq $phase;
    $self->{phase} = $phase;
    $self->_event(phase => phase => $phase);
    return;
}

# Append one event; the drop-oldest cap protects against a UI that never
# drains (the UI normally drains every tick, so the cap never bites).
sub _event {
    my ($self, $type, %payload) = @_;
    push @{ $self->{events} }, { type => $type, %payload };
    if (@{ $self->{events} } > _MAX_EVENTS()) {
        splice @{ $self->{events} }, 0,
            scalar(@{ $self->{events} }) - _MAX_EVENTS();
    }
    return;
}

1;

__END__

=head1 AUTHOR

Artem Naumov <simper@outlook.com>

=head1 LICENSE

GPL-3.0-or-later, see the header of this file.
