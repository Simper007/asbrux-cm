#!/usr/bin/perl
#
# F4 commit 1: headless core tests for lib/PACFileTransfer.pm.
#
# The state machine is driven entirely through a model-driven FakeSession
# that stands in for the Expect session around the system sftp client: it
# keeps an in-memory remote filesystem, answers 'ls -ln'/'mkdir'/'put'/'get'
# against it, echoes commands the way a pty does, and replays scripted
# expect() outcomes (password/host-key prompts, timeouts, EOF, child exit)
# with the EXACT tuple shapes Expect 1.38 returns (TODO.md F4 Expect notes):
#
#   match   -> (parm_nr, undef, $match, $before, $after, $exp)
#   timeout -> (undef, '1:TIMEOUT', undef, $accum_kept, undef, undef)
#   EOF     -> (undef, '2:EOF', ...) + Expect's own hard_close chain
#   exit    -> (undef, '3:Child PID ... exited with status N', ...)
#
# Bare qr// patterns share one parm_nr, so the manager classifies a match by
# its TEXT - FakeSession follows the same contract and ignores the patterns.
#
# Headless guarantees (AGENTS.md): no Expect, no GTK, no display, no real
# user programs, no network.  spawn_cb is injected, so _default_spawn (which
# lazily requires Expect) never runs.  Secret-safety contract: passwords may
# only travel through the session's stdin - never in argv, never in %ENV,
# never in events - and log_stdout(0) must be the first thing set after
# spawn, before any send.
#
# Coverage (TODO.md F4 test plan):
#   - argv is a LIST, never a shell string; secrets never in argv;
#   - skip vs overwrite upload planning (level-by-level ls vs base-only);
#   - symlink COPIED with target size + device:inode cycle guard;
#   - host-key CHANGED always fatal; accept-new answers 'yes' once, strict
#     refuses;
#   - auth-prompt dispatch: passphrase prompt -> passphrase, else password;
#   - password only via stdin (argv/events/ENV/trace assertions);
#   - per-file errors do not abort the request (RE_FILE_FAIL scan);
#   - overwrite-mode mkdir "File exists" is a non-event;
#   - cancel drops the queue, interrupts with Ctrl-C, closes once;
#   - hard_close exactly once on every non-EOF terminal path (B1/B6/B7);
#   - '1:TIMEOUT' ticks are NOT fatal (connect and transfer phases);
#   - EOF / child-exit deaths are fatal; connect deadline via injectable clock;
#   - plan errors (remote_base_missing, bad paths) are non-fatal and the
#     session is reused; bad direction is rejected at enqueue;
#   - '?' link column + both date formats in parse_ls_long;
#   - path-traversal refusals: ls entry names with '/'/'\'/ctrl chars,
#     relative or '..'-laden remote bases;
#   - base ls failure: download and skip-mode upload fail as a plan error,
#     overwrite upload carries on with a warning;
#   - local walk depth-caps pathological trees (depth_cap);
#   - spawn death/undef are fatal spawn_failed carrying the reason; a
#     passphrase prompt without a passphrase is fatal (no_passphrase);
#   - enqueue after shutdown is refused (manager_shutdown);
#   - evaluate_gate does not autovivify the caller's config;
#   - browse_ls: connect-on-demand, busy refusals (active/queued/second
#     browse), synchronous path validation, ls_done/ls_failed events,
#     cancel/shutdown/fatal endings, enqueue-during-browse ordering and
#     edge paths (empty dir, 300 entries, trailing slash, root);
#   - fs_op: connect-on-demand, mandatory target prechecks (mkdir/rename
#     'exists', rmdir 'not_empty' refused WITHOUT sending, rm skips the
#     precheck), fsop_busy refusals (second fsop/browse/active/queue),
#     synchronous op/path validation (rename validates the target too),
#     fsop_done/fsop_failed events, ambiguous precheck errors, cancel/
#     shutdown/fatal endings, enqueue-during-fsop ordering.

use strict;
use warnings;
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;
use Data::Dumper;
use Time::HiRes ();    # fully-qualified sleep()/time(): the freeze-fix tests

use PACFileTransfer qw(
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

###############################################################################
# FakeSession - model-driven stand-in for the Expect session around sftp
#
# Blessed hash; methods live in the FakeSession:: namespace (the package is
# never declared, the string bless target is enough).  The manager only ever
# calls send/expect/clear_accum/log_stdout/hard_close - the public Expect API.
###############################################################################

sub FakeSession::new {
    my ($class, %opts) = @_;
    my $self = {
        model           => $opts{model}      // {},   # dir path => [ {name,type,size} ]
        files           => $opts{files}      // {},   # remote file path => content
        ls_error        => $opts{ls_error}   // {},   # dir path => raw ls failure line
        ls_missing      => $opts{ls_missing} // {},   # dir path => 1 (Can't ls ... not found)
        put_error       => $opts{put_error}  // {},   # remote path => raw put failure line
        get_error       => $opts{get_error}  // {},   # remote path => raw get failure line
        script          => $opts{script}     // [],   # queued expect() outcomes
        exp_timeouts    => [],                      # every timeout passed to expect()
        block           => $opts{block} ? 1 : 0,    # 1: expect() really sleeps its timeout
        trace           => [],                      # ['log_stdout',n] / ['send',s] / ['hard_close']
        sends           => [],                      # every string passed to send()
        accum           => '',
        pid             => 4242,
        dirs            => { map { $_ => 1 } keys %{ $opts{model} // {} } },
        uploaded        => {},                      # remote path => content written by put
        downloaded      => {},                      # remote path => 1 after a successful get
        hard_close_calls => 0,
        self_closes      => 0,   # Expect's OWN EOF-chain close, modelled separately
    };
    return bless $self, $class;
}

sub FakeSession::log_stdout {
    my ($self, $flag) = @_;
    push @{ $self->{trace} }, [ 'log_stdout', $flag ];
    return 1;
}

sub FakeSession::clear_accum {
    my ($self) = @_;
    $self->{accum} = '';
    return 1;
}

sub FakeSession::hard_close {
    my ($self) = @_;
    $self->{hard_close_calls}++;
    push @{ $self->{trace} }, [ 'hard_close' ];
    return 1;
}

# One scripted or default expect() outcome.  The patterns are ignored: bare
# qr//s share one parm_nr and the manager classifies by $match text, so the
# outcome is fully described by the script (or by "data arrived => prompt").
sub FakeSession::expect {
    my ($self, $timeout, @patterns) = @_;
    push @{ $self->{exp_timeouts} }, $timeout;

    if (@{ $self->{script} }) {
        my $step = shift @{ $self->{script} };
        my $kind = $step->[0];
        if ($kind eq 'match') {
            # Real Expect splits the accumulator at the FIRST occurrence of
            # the match text (index()): $before is everything before it,
            # $after everything after, and exp_Accum becomes $after
            # (Expect.pm: exp_Accum = $after).  A scripted match whose text
            # is not in the buffer keeps the whole buffer as $before and
            # clears it - graceful for fixtures asserting prompts the fake
            # never actually emitted.
            my $text   = $step->[1];
            my $pos    = index($self->{accum}, $text);
            my $before = $pos >= 0 ? substr($self->{accum}, 0, $pos)
                                   : $self->{accum};
            my $after  = $pos >= 0 ? substr($self->{accum}, $pos + length $text)
                                   : '';
            $self->{accum} = $after;
            return (1, undef, $text, $before, $after, $self);
        }
        if ($kind eq 'timeout') {
            # accum is NOT cleared on a timeout (TODO.md F4 Expect notes).
            Time::HiRes::sleep($timeout) if $self->{block};
            return (undef, '1:TIMEOUT', undef, $self->{accum}, undef, undef);
        }
        if ($kind eq 'eof') {
            # Real Expect: '2:EOF' + clear_accum, then waitpid '3:...' and
            # Expect ITSELF calls hard_close().  The internal close is modelled
            # by self_closes (kept out of hard_close_calls so the exactly-once
            # assertions stay meaningful).  The optional $step->[1] is the
            # leftover output Expect returns as $before at death (BUG-3).
            $self->{self_closes}++;
            $self->{accum} = '';
            return (undef, '2:EOF', undef, $step->[1], undef, undef);
        }
        if ($kind eq 'exit') {
            # Optional $step->[2]: leftover output returned as $before (BUG-3).
            return (undef, "3:Child PID $self->{pid} exited with status $step->[1]",
                    undef, $step->[2], undef, undef);
        }
        if ($kind eq 'error') {
            return (undef, "4:$step->[1]", undef, undef, undef, undef);
        }
        if ($kind eq 'die') {
            # Harness hook (K5): model an expect() that DIES instead of
            # returning - the manager's eval catches $@ and raises the
            # coded session_error.  No real process is involved.
            die $step->[1];
        }
        die "FakeSession: unknown script step kind '$kind'\n";
    }

    # Default: data in the accumulator means the sent command finished and the
    # child is back at its prompt; otherwise the tick simply times out.  The
    # split follows Expect: the prompt is the match, $before is everything
    # before its first occurrence (echo + output), the remainder stays
    # accumulated - the manager must never see the prompt as command output.
    if (length $self->{accum}) {
        my $prompt = 'sftp> ';
        my $pos    = index($self->{accum}, $prompt);
        if ($pos < 0) {
            # Data without a prompt: nothing finished - keep waiting.
            Time::HiRes::sleep($timeout) if $self->{block};
            return (undef, '1:TIMEOUT', undef, $self->{accum}, undef, undef);
        }
        my $before = substr($self->{accum}, 0, $pos);
        my $after  = substr($self->{accum}, $pos + length $prompt);
        $self->{accum} = $after;
        return (1, undef, $prompt, $before, $after, $self);
    }
    Time::HiRes::sleep($timeout) if $self->{block};
    return (undef, '1:TIMEOUT', undef, $self->{accum}, undef, undef);
}

# Write to the child's stdin.  The pty echoes it back (that echo is what
# _strip_echo() has to remove); a command also produces its output plus a
# fresh prompt.  Anything that is not a command (passwords, 'yes', Ctrl-C)
# is echoed only.
sub FakeSession::send {
    my ($self, $data) = @_;
    push @{ $self->{trace} }, [ 'send', $data ];
    push @{ $self->{sends} }, $data;

    my $line = $data;
    chomp $line;
    $line =~ s/\r\z//;
    # Ctrl-C: the tty consumes it as a signal (ISIG) - no echo, no output;
    # the child just returns to its prompt.
    return $self if $line eq "\x03";

    (my $echo = $data) =~ s/\n\z/\r\n/;
    $self->{accum} .= $echo;

    if    ($line =~ /\Als (.*)\z/s)     { $self->_fake_ls($1); }
    elsif ($line =~ /\Amkdir (.*)\z/s) { $self->_fake_mkdir($1); }
    elsif ($line =~ /\Arename (.*)\z/s) { $self->_fake_rename($1); }
    elsif ($line =~ /\Armdir (.*)\z/s) { $self->_fake_rmdir($1); }
    elsif ($line =~ /\Arm (.*)\z/s)    { $self->_fake_rm($1); }
    elsif ($line =~ /\Aput (.*)\z/s)   { $self->_fake_put($1); }
    elsif ($line =~ /\Aget (.*)\z/s)   { $self->_fake_get($1); }
    # else: secret / host-key answer - echo only (ssh turns tty echo off for
    # password prompts in reality; the echo here is harmless either way).
    return $self;
}

sub FakeSession::_fake_ls {
    my ($self, $rest) = @_;
    my @args = FakeSession::_fake_split($rest);
    if (@args != 2 || $args[0] ne '-ln') {
        $self->{accum} .= "ls: bad arguments\r\nsftp> ";
        return $self;
    }
    my $path = $args[1];
    if (my $err = $self->{ls_error}{$path}) {
        $self->{accum} .= "$err\r\nsftp> ";
        return $self;
    }
    if ($self->{ls_missing}{$path}) {
        $self->{accum} .= qq{Can't ls: "$path" not found\r\nsftp> };
        return $self;
    }
    if (!exists $self->{model}{$path} && !exists $self->{dirs}{$path}) {
        # A FILE path: the real 'ls -ln file' prints the file's OWN entry
        # line (name = basename, size = content length).  The fsop prechecks
        # rely on this - a rename/mkdir/rmdir target that is a file must be
        # seen as an entry ('exists'), not as 'not found'.
        my $content = $self->_fake_file_content($path);
        if (defined $content) {
            (my $name = $path) =~ s{\A.*/}{};
            $self->{accum} .= FakeSession::_fake_ls_line(
                { type => 'file', size => length $content, name => $name })
                . "\r\nsftp> ";
            return $self;
        }
        $self->{accum} .= qq{Can't ls: "$path" not found\r\nsftp> };
        return $self;
    }
    for my $e (@{ $self->{model}{$path} }) {
        $self->{accum} .= FakeSession::_fake_ls_line($e) . "\r\n";
    }
    $self->{accum} .= 'sftp> ';
    return $self;
}

# A dir path exists when the model fixture or a mkdir created it.
sub FakeSession::_fake_is_dir {
    my ($self, $path) = @_;
    return exists $self->{dirs}{$path} || exists $self->{model}{$path} ? 1 : 0;
}

# Content of a remote FILE path (a put-written file counts), undef for a
# dir/missing path.  '' (empty file) is defined content.
sub FakeSession::_fake_file_content {
    my ($self, $path) = @_;
    return $self->{files}{$path}    if exists $self->{files}{$path};
    return $self->{uploaded}{$path} if exists $self->{uploaded}{$path};
    return undef;
}

# Remote 'ls -ln' line layout (ls_file() in sftp-common.c, remote=1): mode,
# the literal '?' link column, numeric uid/gid, right-aligned size, a
# "%b %e %H:%M" date (English months under LC_ALL=C) and the name.
# NOTE: approximate - the real client pads the '?' column to %3s (two
# extra spaces before it) and prints the user/group NAMES when the server
# sends them (the fake always uses the numeric 1000).  The tests are
# unaffected: parse_ls_long tolerates both (\s+ and \S+ in
# PACFileTransfer.pm) and the fsop entry filter only looks at the mode
# characters.
sub FakeSession::_fake_ls_line {
    my ($e) = @_;
    my $mode = $e->{type} eq 'dir'     ? 'drwxr-xr-x'
             : $e->{type} eq 'symlink' ? 'lrwxrwxrwx'
             : $e->{type} eq 'special' ? 'prw-rw-rw-'
             :                            '-rw-r--r--';
    return sprintf '%s ? %-8s %-8s %8d Jan 13 18:39 %s',
        $mode, '1000', '1000', $e->{size} // 0, $e->{name};
}

sub FakeSession::_fake_mkdir {
    my ($self, $rest) = @_;
    my @args = FakeSession::_fake_split($rest);
    return $self if @args != 1;
    my $path = $args[0];
    if ($self->{dirs}{$path}) {
        # The sftp client prints only the generic fx2txt text for mkdir
        # failures, so "File exists" cannot be told apart from a real error
        # (TODO.md F4: overwrite mode treats both as non-events).
        $self->{accum} .= qq{remote mkdir "$path": Failure\r\nsftp> };
        return $self;
    }
    $self->{dirs}{$path} = 1;
    $self->{accum} .= 'sftp> ';
    return $self;
}

# rename src dst - POSIX semantics, modelled for the fsop tests:
#   * missing source            -> failure line (ENOENT)
#   * file onto an occupied dir -> failure line (EISDIR)
#   * dir onto a non-empty dir  -> failure line (ENOTEMPTY)
#   * dir onto a FILE           -> failure line (ENOTDIR)
#   * dir onto an EMPTY dir     -> SUCCESS (POSIX replaces the empty dir)
#   * file onto a free/occupied FILE -> SUCCESS (POSIX overwrites)
# Failure lines use the REAL client format 'remote rename "<a>" to "<b>":
# <fx2txt>' (sftp-client.c): fx2txt (sftp-common.c) prints "No such file
# or directory" for ENOENT/ENOTDIR and "Failure" for EISDIR/ENOTEMPTY -
# both texts match $RE_FILE_FAIL.  The manager's precheck catches
# collisions BEFORE sending, so the occupied-target paths model
# honest-client behaviour, not the usual manager flow.
sub FakeSession::_fake_rename {
    my ($self, $rest) = @_;
    my @args = FakeSession::_fake_split($rest);
    return $self if @args != 2;
    my ($src, $dst) = @args;
    my $src_dir  = $self->_fake_is_dir($src);
    my $src_file = !$src_dir && defined $self->_fake_file_content($src);
    if (!$src_dir && !$src_file) {
        $self->{accum} .= qq{remote rename "$src" to "$dst": No such file or directory\r\nsftp> };
        return $self;
    }
    my $dst_dir  = $self->_fake_is_dir($dst);
    my $dst_file = !$dst_dir && defined $self->_fake_file_content($dst);
    if ($dst_dir || $dst_file) {
        if (!$src_dir) {
            # file -> dir: POSIX refuses regardless of the dir's emptiness.
            $self->{accum} .= qq{remote rename "$src" to "$dst": Failure\r\nsftp> };
            return $self;
        }
        # src is a dir: it may replace an EMPTY dir only.
        my $dst_empty = $dst_dir
            && !(exists $self->{model}{$dst} && @{ $self->{model}{$dst} });
        if (!$dst_empty) {
            # ENOTEMPTY -> "Failure"; ENOTDIR -> "No such file or
            # directory" (what fx2txt prints for them).
            $self->{accum} .= $dst_dir
                ? qq{remote rename "$src" to "$dst": Failure\r\nsftp> }
                : qq{remote rename "$src" to "$dst": No such file or directory\r\nsftp> };
            return $self;
        }
        # dir onto an empty dir: POSIX replaces the empty dir - fall through
        # to the move below (the old dir's name simply goes away with it).
    }
    # POSIX move: target free, or the empty-dir overwrite above.  Model
    # fixtures (model{}) are scenery and stay; mkdir-created dirs and files
    # move between the dirs/files/uploaded maps.
    if ($src_dir) {
        delete $self->{dirs}{$src};
        $self->{dirs}{$dst} = 1;
    } else {
        my $content = exists $self->{files}{$src}    ? delete $self->{files}{$src}
                    : exists $self->{uploaded}{$src} ? delete $self->{uploaded}{$src}
                    : undef;
        $self->{files}{$dst} = $content;
    }
    $self->{accum} .= 'sftp> ';
    return $self;
}

# rmdir path - only an EMPTY dir goes; a non-empty one fails (ENOTEMPTY)
# and a missing/file path fails (ENOENT/ENOTDIR).  Lines use the real
# client format 'remote rmdir "<path>": <fx2txt>': ENOTEMPTY -> "Failure",
# ENOENT/ENOTDIR -> "No such file or directory" (both match $RE_FILE_FAIL).
# The manager precheck refuses non-empty dirs before sending, so that
# branch models the honest client.
sub FakeSession::_fake_rmdir {
    my ($self, $rest) = @_;
    my @args = FakeSession::_fake_split($rest);
    return $self if @args != 1;
    my $path = $args[0];
    if (!$self->_fake_is_dir($path)) {
        # ENOTDIR (a file in the way) and ENOENT both map to the fx2txt
        # text "No such file or directory".
        $self->{accum} .= qq{remote rmdir "$path": No such file or directory\r\nsftp> };
        return $self;
    }
    if (exists $self->{model}{$path} && @{ $self->{model}{$path} }) {
        $self->{accum} .= qq{remote rmdir "$path": Failure\r\nsftp> };
        return $self;
    }
    # Empty dir (mkdir-created or an empty fixture dir): gone.
    delete $self->{dirs}{$path};
    delete $self->{model}{$path};
    $self->{accum} .= 'sftp> ';
    return $self;
}

# rm path - removes a FILE only; a dir (EISDIR) or a missing path (ENOENT)
# fails.  Lines use the real client format 'remote delete <path>: <fx2txt>'
# (no quotes around the path, sftp-client.c do_delete): EISDIR ->
# "Failure", ENOENT -> "No such file or directory" (both match
# $RE_FILE_FAIL).  rm skips the manager's precheck, so these failure lines
# are reachable through fs_op.
sub FakeSession::_fake_rm {
    my ($self, $rest) = @_;
    my @args = FakeSession::_fake_split($rest);
    return $self if @args != 1;
    my $path = $args[0];
    if ($self->_fake_is_dir($path)) {
        $self->{accum} .= qq{remote delete $path: Failure\r\nsftp> };
        return $self;
    }
    if (!exists $self->{files}{$path} && !exists $self->{uploaded}{$path}) {
        $self->{accum} .= qq{remote delete $path: No such file or directory\r\nsftp> };
        return $self;
    }
    delete $self->{files}{$path};
    delete $self->{uploaded}{$path};
    $self->{accum} .= 'sftp> ';
    return $self;
}

sub FakeSession::_fake_put {
    my ($self, $rest) = @_;
    my @args = FakeSession::_fake_split($rest);
    return $self if @args != 2;
    my ($local, $remote) = @args;
    if (my $err = $self->{put_error}{$remote}) {
        $self->{accum} .= "$err\r\nsftp> ";
        return $self;
    }
    my $content;
    if (open my $fh, '<', $local) {
        local $/;
        $content = <$fh>;
        close $fh;
        $content = '' unless defined $content;
    } else {
        $self->{accum} .= qq{open local "$local": Permission denied\r\nsftp> };
        return $self;
    }
    $self->{uploaded}{$remote} = $content;
    $self->{accum} .= 'sftp> ';
    return $self;
}

sub FakeSession::_fake_get {
    my ($self, $rest) = @_;
    my @args = FakeSession::_fake_split($rest);
    return $self if @args != 2;
    my ($remote, $local) = @args;
    if (my $err = $self->{get_error}{$remote}) {
        $self->{accum} .= "$err\r\nsftp> ";
        return $self;
    }
    if (!exists $self->{files}{$remote}) {
        $self->{accum} .= qq{File "$remote" not found.\r\nsftp> };
        return $self;
    }
    if (open my $fh, '>', $local) {
        print $fh $self->{files}{$remote};
        close $fh;
        $self->{downloaded}{$remote} = 1;
    } else {
        $self->{accum} .= qq{write local "$local": Permission denied\r\nsftp> };
        return $self;
    }
    $self->{accum} .= 'sftp> ';
    return $self;
}

# Split an sftp command's arguments and undo quote_sftp_arg(): strip the
# surrounding double quotes, turn \\ and \" back into \ and ".
sub FakeSession::_fake_split {
    my ($rest) = @_;
    my @args;
    while (length $rest) {
        if ($rest =~ s/\A"//) {
            my $arg = '';
            while (length $rest) {
                if    ($rest =~ s/\A\\(.)/$1/s) { $arg .= $1; next; }
                elsif ($rest =~ s/\A"//)        { last; }
                else                            { $arg .= substr($rest, 0, 1, ''); }
            }
            push @args, $arg;
        } elsif ($rest =~ s/\A(\S+)//) {
            push @args, $1;
        } else {
            last;
        }
        $rest =~ s/\A\s+//;
    }
    return @args;
}

###############################################################################
# Test helpers
###############################################################################

my $TMP    = tempdir(CLEANUP => 1);
my $SECRET = 'Sup3r-Secret-Passw0rd!';

sub write_file {
    my ($path, $content) = @_;
    my ($vol, $dir, $file) = File::Spec->splitpath($path);
    make_path(File::Spec->catpath($vol, $dir, ''));
    open my $fh, '>', $path or die "cannot write $path: $!";
    print $fh $content;
    close $fh or die "cannot close $path: $!";
    return $path;
}

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or die "cannot read $path: $!";
    local $/;
    my $content = <$fh>;
    close $fh;
    return $content;
}

sub default_auth {
    return {
        dest            => 'user@host',
        port            => 22,
        connect_timeout => 40,
        accept_new      => 1,
        auth_type       => 'userpass',
        password        => '',
        key             => '',
    };
}

# One manager + its FakeSession + the argv list it was spawned with.  The
# default clock sits at 0, so the connect deadline (40 + 20) can never fire
# unless a test injects its own now_cb.
sub make_transfer {
    my (%opts) = @_;
    my $fs = $opts{fs} // FakeSession->new();
    my @spawn_argvs;
    my $mgr = PACFileTransfer->new_transfer(
        auth     => $opts{auth} // default_auth(),
        spawn_cb => sub { push @spawn_argvs, $_[0]; return $fs; },
        now_cb   => $opts{now_cb} // sub { 0 },
        tick     => 0.01,
    );
    return ($mgr, $fs, \@spawn_argvs);
}

# Pump until phase() is one of @stop (or $max ticks elapsed); returns phase.
# Pump BEFORE checking: after a request finished the phase is already in
# @stop, but a newly enqueued request still needs a pump to start.
sub pump_until {
    my ($mgr, $max, @stop) = @_;
    $max //= 80;
    my $i = 0;
    while ($i++ < $max) {
        $mgr->pump;
        last if grep { $mgr->phase() eq $_ } @stop;
    }
    return $mgr->phase();
}

# Pump until an event of $type appears (draining per tick and collecting);
# returns the arrayref of every event collected so far.  Needed because
# browse completion is NOT a phase change, so pump_until cannot see it.
sub pump_until_event {
    my ($mgr, $type, $max) = @_;
    $max //= 40;
    my @ev;
    for (1 .. $max) {
        $mgr->pump;
        push @ev, @{ $mgr->drain_events };
        last if grep { $_->{type} eq $type } @ev;
    }
    return \@ev;
}

# Connect script: password prompt, then the first sftp prompt (=> ready).
sub auth_script {
    my ($prompt) = @_;
    return [
        [ 'match', $prompt // "user\@host's password: " ],
        [ 'match', 'sftp> ' ],
    ];
}

sub first_trace_index {
    my ($kind, @tr) = @_;
    for my $i (0 .. $#tr) {
        return $i if $tr[$i][0] eq $kind;
    }
    return -1;
}

sub event_codes {
    my ($type, @events) = @_;
    return map { $_->{code} // '' } grep { $_->{type} eq $type } @events;
}

# ls_cb over a plain dir => [entries] model, counting observations.
sub mk_ls_cb {
    my ($model, $missing, $error, $count_ref) = @_;
    return sub {
        my ($path) = @_;
        $$count_ref++;
        return { ok => 0, code => 'not_found' } if $missing->{$path};
        return { ok => 0, code => 'error', message => $error->{$path} // 'ls failed' } if $error->{$path};
        my $entries = $model->{$path};
        return { ok => 0, code => 'not_found' } unless defined $entries;
        return { ok => 1, entries => [ map { { %$_ } } @$entries ], warnings => [] };
    };
}

sub ops_str {
    my ($plan) = @_;
    return join ',', map {
        $_->{op} eq 'mkdir'       ? "mkdir($_->{path})"
      : $_->{op} eq 'mkdir_local' ? "mkdir_local($_->{path})"
      : $_->{op} eq 'put'         ? "put($_->{name}->$_->{remote})"
      :                             "get($_->{remote}->$_->{local})"
    } @{ $plan->{ops} };
}

sub warn_codes {
    my ($plan) = @_;
    return join ',', map { $_->{code} } @{ $plan->{warnings} };
}

###############################################################################
# evaluate_gate
###############################################################################

subtest 'evaluate_gate' => sub {
    my $cfg = {
        defaults   => { proxy => 'No' },
        environments => {
            ssh_ok   => { method => 'SSH', 'auth type' => 'password' },
            rdp      => { method => 'RDP' },
            grp      => { _is_group => 1, method => 'SSH' },
            proxied  => { method => 'SSH', 'use proxy' => 1 },
            jumper   => { method => 'SSH', 'use proxy' => 3 },
            follow   => { method => 'SSH', 'use proxy' => 0 },
            manual   => { method => 'SSH', 'auth type' => 'manual' },
        },
    };

    my $g = PACFileTransfer::evaluate_gate($cfg, 'no_such');
    ok(!$g->{applicable} && $g->{reason} eq 'missing', 'missing env: not applicable');

    $g = PACFileTransfer::evaluate_gate($cfg, '__PAC__ROOT__');
    ok(!$g->{applicable} && $g->{reason} eq 'root', 'root node: not applicable');

    $g = PACFileTransfer::evaluate_gate($cfg, '__PAC_SHELL__');
    ok(!$g->{applicable} && $g->{reason} eq 'shell', 'shell node: not applicable');

    $g = PACFileTransfer::evaluate_gate($cfg, 'grp');
    ok(!$g->{applicable} && $g->{reason} eq 'group', 'group node: not applicable');

    $g = PACFileTransfer::evaluate_gate($cfg, 'rdp');
    ok(!$g->{applicable} && $g->{reason} eq 'not_ssh', 'RDP: not applicable');

    $g = PACFileTransfer::evaluate_gate($cfg, 'ssh_ok');
    ok($g->{applicable} && $g->{ok} && $g->{reason} eq '', 'plain SSH: applicable and ok');

    $g = PACFileTransfer::evaluate_gate($cfg, 'proxied');
    ok($g->{applicable} && !$g->{ok} && $g->{reason} eq 'proxy', 'use proxy=1: grayed');

    $g = PACFileTransfer::evaluate_gate($cfg, 'jumper');
    ok($g->{applicable} && !$g->{ok} && $g->{reason} eq 'proxy', 'use proxy=3 (jump): grayed');

    my $cfg_jump = {
        defaults => { proxy => 'Jump' },
        environments => { follow => { method => 'SSH', 'use proxy' => 0 } },
    };
    $g = PACFileTransfer::evaluate_gate($cfg_jump, 'follow');
    ok($g->{applicable} && !$g->{ok} && $g->{reason} eq 'proxy',
       'use proxy=0 + global Jump: grayed');

    $g = PACFileTransfer::evaluate_gate($cfg, 'manual');
    ok($g->{applicable} && !$g->{ok} && $g->{reason} eq 'manual_auth',
       'manual auth: grayed');

    # No autovivification of the caller's config (TODO.md F4 review): with
    # no 'defaults' key the gate still evaluates, but $$cfg{'defaults'} is
    # never created.
    my $cfg_min = {
        environments => { ssh_ok => { method => 'SSH', 'auth type' => 'password' } },
    };
    $g = PACFileTransfer::evaluate_gate($cfg_min, 'ssh_ok');
    ok($g->{applicable} && $g->{ok}, 'SSH without a defaults key: applicable');
    ok(!exists $cfg_min->{'defaults'}, 'evaluate_gate leaves the cfg hash untouched');
};

###############################################################################
# resolve_auth
###############################################################################

subtest 'resolve_auth' => sub {
    my $defaults = { 'timeout connect' => 30, 'auto accept key' => 1 };

    my ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'host.example', user => 'bob', port => 2222,
          'auth type' => 'userpass', pass => 'pw123' },
        $defaults);
    ok($auth && !@$errs, 'userpass with password resolves');
    is($auth->{dest}, 'bob@host.example', 'dest is user@host');
    is($auth->{port} + 0, 2222, 'port numeric');
    is($auth->{connect_timeout} + 0, 30, 'connect timeout from defaults');
    is($auth->{accept_new} + 0, 1, 'accept_new from auto accept key');
    is($auth->{auth_type}, 'userpass', 'auth type passed through');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'h', user => 'u', 'auth type' => 'userpass', pass => '<<ASK_PASS>>' },
        $defaults);
    ok(!$auth && @$errs && $errs->[0]{code} eq 'no_password',
       '<<ASK_PASS>> sentinel is no_password headlessly');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => '', user => 'u', 'auth type' => 'userpass', pass => 'x' }, $defaults);
    ok(!$auth && (grep { $_->{code} eq 'bad_host' } @$errs), 'empty host: bad_host');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'h', user => 'u', port => 0, 'auth type' => 'userpass', pass => 'x' },
        $defaults);
    ok(!$auth && (grep { $_->{code} eq 'bad_port' } @$errs), 'port 0: bad_port');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'h', user => 'u', port => 'abc', 'auth type' => 'userpass', pass => 'x' },
        $defaults);
    ok(!$auth && (grep { $_->{code} eq 'bad_port' } @$errs), 'non-numeric port: bad_port');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'h', user => 'u', 'auth type' => 'manual', pass => 'x' }, $defaults);
    ok(!$auth && (grep { $_->{code} eq 'bad_auth_type' } @$errs), 'manual auth: bad_auth_type');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'h', user => 'u', 'auth type' => 'publickey',
          'public key' => '/home/u/.ssh/id_rsa', passphrase => 'ph' },
        $defaults);
    ok($auth && !@$errs, 'publickey needs no password');
    is($auth->{key}, '/home/u/.ssh/id_rsa', 'key passed through');
    is($auth->{passphrase}, 'ph', 'passphrase passed through');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'h', user => 'u', 'auth type' => 'publickey',
          'public key' => "/key\nbad" },
        $defaults);
    ok(!$auth && (grep { $_->{code} eq 'bad_key' } @$errs),
       'key with control chars: bad_key');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'h', user => 'u', 'auth type' => 'userpass', pass => 'x',
          passphrase => "ph\x00bad" },
        $defaults);
    ok(!$auth && (grep { $_->{code} eq 'bad_passphrase' } @$errs),
       'passphrase with NUL rejected');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'h', user => 'u', 'auth type' => 'userpass', pass => "x\x00bad" },
        $defaults);
    ok(!$auth && (grep { $_->{code} eq 'bad_pass' } @$errs),
       'password with control chars: bad_pass');

    ($auth, $errs) = PACFileTransfer::resolve_auth(
        { ip => 'h', user => '', port => 22, 'auth type' => 'userpass',
          pass => 'x', 'auth fallback' => 1 },
        { 'timeout connect' => 0 });   # invalid -> falls back to 40
    ok($auth && !@$errs, 'missing port defaults to 22, no user -> bare host');
    is($auth->{dest}, 'h', 'dest without user');
    is($auth->{connect_timeout} + 0, 40, 'invalid connect timeout -> 40');
    is($auth->{auth_fallback} + 0, 1, 'auth fallback flag');

    ($auth, $errs) = PACFileTransfer::resolve_auth('not a hash', $defaults);
    ok(!$auth && $errs->[0]{code} eq 'bad_auth_type', 'non-hash env: bad_auth_type');
};

###############################################################################
# build_sftp_argv - LIST argv, secrets never inside
###############################################################################

subtest 'build_sftp_argv' => sub {
    my ($argv, $errs) = PACFileTransfer::build_sftp_argv({
        dest => 'bob@host', port => 22, connect_timeout => 40,
        accept_new => 1, auth_type => 'userpass', password => $SECRET,
    });
    ok($argv && !@$errs, 'userpass argv builds');
    is_deeply($argv, [
        'sftp', '-q', '-P', 22,
        '-o', 'ConnectTimeout=40',
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', 'NumberOfPasswordPrompts=1',
        'bob@host',
    ], 'exact argv list (accept-new, no key, no PreferredAuthentications)');
    ok(!(grep { index($_, $SECRET) >= 0 } @$argv), 'password never in argv');

    ($argv, $errs) = PACFileTransfer::build_sftp_argv({
        dest => 'h', port => 22, connect_timeout => 10, accept_new => 0,
        auth_type => 'publickey', key => '/k', auth_fallback => 0,
    });
    ok($argv && !@$errs, 'publickey argv builds');
    is_deeply($argv, [
        'sftp', '-q', '-P', 22,
        '-o', 'ConnectTimeout=10',
        '-o', 'StrictHostKeyChecking=yes',
        '-o', 'NumberOfPasswordPrompts=1',
        '-i', '/k',
        '-o', 'PreferredAuthentications=publickey',
        '-o', 'IdentitiesOnly=yes',
        'h',
    ], 'strict + key + publickey-only options');

    ($argv, $errs) = PACFileTransfer::build_sftp_argv({
        dest => 'h', port => 22, connect_timeout => 10, accept_new => 1,
        auth_type => 'publickey', key => '/k', auth_fallback => 1,
    });
    ok($argv && !@$errs, 'publickey with fallback builds');
    ok(!(grep { $_ eq 'PreferredAuthentications=publickey' } @$argv),
       'fallback keeps password method available');

    ($argv, $errs) = PACFileTransfer::build_sftp_argv({
        dest => '-oProxyCommand=evil', port => 22, connect_timeout => 40,
        accept_new => 1, auth_type => 'userpass',
    });
    ok(!$argv && $errs->[0]{code} eq 'invalid_dest', 'dest starting with - rejected');

    ($argv, $errs) = PACFileTransfer::build_sftp_argv({
        dest => "h\x00x", port => 22, connect_timeout => 40,
        accept_new => 1, auth_type => 'userpass',
    });
    ok(!$argv && $errs->[0]{code} eq 'invalid_dest', 'dest with NUL rejected');

    ($argv, $errs) = PACFileTransfer::build_sftp_argv({
        dest => 'h', port => 22, connect_timeout => 40, accept_new => 1,
        auth_type => 'userpass', key => "/bad\x01key",
    });
    ok(!$argv && (grep { $_->{code} eq 'bad_key' } @$errs), 'key with ctrl rejected');

    ($argv, $errs) = PACFileTransfer::build_sftp_argv('not a hash');
    ok(!$argv && $errs->[0]{code} eq 'bad_auth_type', 'non-hash auth: bad_auth_type');
};

###############################################################################
# quote_sftp_arg
###############################################################################

subtest 'quote_sftp_arg' => sub {
    is(PACFileTransfer::quote_sftp_arg('plain.txt'), '"plain.txt"', 'plain path quoted');
    is(PACFileTransfer::quote_sftp_arg('with space.txt'), '"with space.txt"', 'spaces inside quotes');
    is(PACFileTransfer::quote_sftp_arg('quo"te.txt'), '"quo\\"te.txt"', 'double quote escaped');
    is(PACFileTransfer::quote_sftp_arg('back\\slash.txt'), '"back\\\\slash.txt"', 'backslash escaped');
    is(PACFileTransfer::quote_sftp_arg("tab\tallowed.txt"), "\"tab\tallowed.txt\"", 'tab is allowed');
    is(PACFileTransfer::quote_sftp_arg(''), undef, 'empty path unquotable');
    is(PACFileTransfer::quote_sftp_arg(undef), undef, 'undef unquotable');
    is(PACFileTransfer::quote_sftp_arg("nl\nname.txt"), undef, 'newline unquotable');
    is(PACFileTransfer::quote_sftp_arg("cr\rname.txt"), undef, 'CR unquotable');
    is(PACFileTransfer::quote_sftp_arg("nul\x00name.txt"), undef, 'NUL unquotable');
};

###############################################################################
# parse_ls_long - remote 'ls -ln' layout, '?' link column, both date formats
###############################################################################

subtest 'parse_ls_long' => sub {
    my $text = join "\n",
        'sftp> ',                                             # noise: dropped
        'ls -ln /remote',                                    # echoed command: dropped
        'Listing /remote:',                                  # header: dropped
        'total 12',                                          # header: dropped
        '-rw-r--r-- ? 1000     1000     1234 Jan 13 18:39 file.txt',
        'drwxr-xr-x ? 1000     1000     4096 Jan 13 18:39 sub',
        'lrwxrwxrwx ? 1000     1000       10 Jan 13 18:39 link',
        'prw-r--r-- ? 1000     1000        0 Jan 13 18:39 pipe',
        '-rw-r--r-- ? 1000     1000      512 Dec 25  2024 old.txt',
        'drwxr-xr-x ? 0        0        4096 Jan 13 18:39 .',
        'drwxr-xr-x ? 0        0        4096 Jan 13 18:39 ..',
        '-rw-r--r-- ? 1000     1000      abc Jan 13 18:39 bad.txt',   # malformed
        '';
    my $res = PACFileTransfer::parse_ls_long($text);
    ok($res->{ok}, 'ok=1');
    is(scalar @{ $res->{entries} }, 5, 'five entries parsed');
    is($res->{entries}[0]{name}, 'file.txt', 'entry order preserved');
    is($res->{entries}[0]{type}, 'file', 'file type');
    is($res->{entries}[0]{size} + 0, 1234, 'size parsed');
    is($res->{entries}[1]{type}, 'dir', 'dir type');
    is($res->{entries}[2]{type}, 'symlink', 'symlink type');
    is($res->{entries}[3]{type}, 'special', 'fifo type is special');
    is($res->{entries}[4]{name}, 'old.txt', 'year-format date accepted');
    is($res->{entries}[4]{size} + 0, 512, 'year-format size parsed');
    ok(!(grep { $_->{name} eq '.' || $_->{name} eq '..' } @{ $res->{entries} }),
       '. and .. dropped');
    is(scalar @{ $res->{warnings} }, 1, 'one warning');
    is($res->{warnings}[0]{code}, 'malformed_line', 'malformed_line warning');
    like($res->{warnings}[0]{args}[0], qr/bad\.txt/, 'warning carries the raw line');

    # Noise-only output: no entries, no warnings.
    $res = PACFileTransfer::parse_ls_long("sftp> ls -ln /x\r\nListing /x:\r\ntotal 0\r\n");
    is(scalar @{ $res->{entries} }, 0, 'CRLF noise only: no entries');
    is(scalar @{ $res->{warnings} }, 0, 'CRLF noise only: no warnings');

    # Byte fidelity: a UTF-8 name passes through as the same bytes.
    my $raw = "\xd1\x84\xd0\xb9\xd0\xbb.txt";    # "файл.txt" in UTF-8 bytes
    $res = PACFileTransfer::parse_ls_long(
        "-rw-r--r-- ? 1000 1000 1 Jan 13 18:39 $raw\n");
    is($res->{entries}[0]{name}, $raw, 'UTF-8 name passes through as bytes');

    # Path-traversal names are refused (TODO.md F4 review, B12): a name
    # carrying '/', '\' or control chars is not ONE path component - never an
    # entry the planner could act on.  B12: refusals are COUNTED, not warned
    # per line (a Windows host emitted many such lines and the spam buried
    # the listing) - one aggregated unsafe_names_skipped warning, args: count.
    for my $bad_name ("etc/passwd", "back\\slash", "ctrl\x01name") {
        $res = PACFileTransfer::parse_ls_long(
            "-rw-r--r-- ? 1000 1000 7 Jan 13 18:39 $bad_name\n");
        ok(!@{ $res->{entries} }, "traversal name not listed: $bad_name");
        is(scalar @{ $res->{warnings} }, 1, "exactly one aggregated warning: $bad_name");
        is($res->{warnings}[0]{code}, 'unsafe_names_skipped',
            "warning code unsafe_names_skipped: $bad_name");
        is($res->{warnings}[0]{args}[0], 1, "refusal count is 1: $bad_name");
    }

    # BUG-2: the Windows drive-mount form is NORMALIZED, not refused - the
    # leading '/' is the server's own path separator, so '/C:' becomes the
    # browsable entry 'C:' (the owner's «remote panel empty» case: the drive
    # was the listing's only entry and the guard swallowed it).
    $res = PACFileTransfer::parse_ls_long(
        "drwxr-xr-x ? 0 0 8192 Dec 27 04:35 /C:\n"
      . "drwxr-xr-x ? 0 0 8192 Dec 27 04:35 /c:\n");
    is(scalar @{ $res->{entries} }, 2, 'drive mounts become entries');
    is($res->{entries}[0]{name}, 'C:', 'the server separator is stripped');
    is($res->{entries}[0]{type}, 'dir', 'drive mount keeps its dir type');
    is($res->{entries}[1]{name}, 'c:', 'lowercase drive letter kept');
    is(scalar @{ $res->{warnings} }, 0, 'drive mounts are not refusals');

    # The normalization is the EXACT drive form only (\A/[A-Za-z]:\z): every
    # near-miss still carries '/' (or a non-letter before ':') and stays a
    # refusal (B12 constraint preserved).
    for my $bad ("/C:/Users", "/1:", "/C") {
        $res = PACFileTransfer::parse_ls_long(
            "-rw-r--r-- ? 1000 1000 7 Jan 13 18:39 $bad\n");
        ok(!@{ $res->{entries} }, "near-miss not listed: $bad");
        is(scalar @{ $res->{warnings} }, 1, "near-miss aggregated: $bad");
        is($res->{warnings}[0]{code}, 'unsafe_names_skipped',
            "warning code unsafe_names_skipped: $bad");
        is($res->{warnings}[0]{args}[0], 1, "refusal count is 1: $bad");
    }

    # The normalized name must also JOIN cleanly: the leading '/' was the
    # server's separator, not part of the entry, so _join_path must not
    # produce a double slash on the root base (and children of the drive
    # join like any other name).
    is(PACFileTransfer::_join_path('/', 'C:'), '/C:',
       'drive mount joins onto root without a double slash');
    is(PACFileTransfer::_join_path('/C:', 'Users'), '/C:/Users',
       'children of a drive mount join cleanly');

    # B12 mixed listing: the exact lines the owner saw from a Windows host
    # (a '/C:' entry) among good and bad names - the good entries AND the
    # drive mount fill the panel, and every refusal aggregates into ONE
    # warning with the count.
    $res = PACFileTransfer::parse_ls_long(
        "-rw-r--r-- ? 1000 1000 7 Jan 13 18:39 ok.txt\n"
      . "-rw-r--r-- ? 1000 1000 7 Jan 13 18:39 etc/passwd\n"
      . "drwx------ ? 0 0 8192 Dec 27 04:35 /C:\n"
      . "-rw-r--r-- ? 1000 1000 7 Jan 13 18:39 back\\slash\n");
    is(scalar @{ $res->{entries} }, 2, 'mixed listing: good entry + drive survive');
    is($res->{entries}[0]{name}, 'ok.txt', 'mixed listing: entry name kept');
    is($res->{entries}[1]{name}, 'C:', 'mixed listing: drive mount normalized');
    is($res->{entries}[1]{type}, 'dir', 'mixed listing: drive is a dir');
    is(scalar @{ $res->{warnings} }, 1, 'mixed listing: one aggregated warning');
    is($res->{warnings}[0]{code}, 'unsafe_names_skipped', 'mixed listing: warning code');
    is($res->{warnings}[0]{args}[0], 2, 'mixed listing: count aggregates the refusals');

    $res = PACFileTransfer::parse_ls_long(undef);
    ok($res->{ok} && !@{ $res->{entries} }, 'undef text: ok, empty');
};

subtest 'parse_ls_long: base-aware acceptance (BUG-4)' => sub {
    # Windows SFTP hosts list EVERY entry as a full absolute path
    # ('/C:/Users', '/C:/Program Files (x86)', ...); with the browsed
    # directory as base the listing is reduced to ONE component (the B12
    # invariant stays intact: no traversal, no escape from the base).
    my @accept = (
        [ '/C:',       '/C:/Users',         'Users'   ],
        [ '/C:',       'C:\Users',          'Users'   ],
        [ '/C:',       '/Users',            'Users'   ],
        [ '/C:',       '/c:/Users',         'Users'   ],
        [ '/C:',       'Users',             'Users'   ],
        [ '/',          '/C:',              'C:'      ],
        [ '/',          '/foo',             'foo'     ],
        [ '/C:/Users', '/C:/Users/sub.txt', 'sub.txt' ],
        [ '/C:',       '/1:',               '1:'      ],
    );
    for my $row (@accept) {
        my ($base, $entry, $want) = @$row;
        my $res = PACFileTransfer::parse_ls_long(
            "-rw-r--r-- ? 1000 1000 7 Jan 13 18:39 $entry\n", $base);
        is(scalar @{ $res->{entries} }, 1, "accepted: $entry at $base");
        is($res->{entries}[0]{name}, $want, "reduced to one component: $entry");
        is(scalar @{ $res->{warnings} }, 0, "no warning: $entry at $base");
    }

    # Refusals keep riding the single aggregated counter (B12): '..' or '.'
    # anywhere, a deep path, a drive conflict, an entry inside a drive while
    # listing the root, an echo of the listed dir, a prefix mismatch, or
    # control characters.
    my @refuse = (
        [ '/C:',          '/C:/../x'      ],
        [ '/C:',          '/C:/a/../b'    ],
        [ '/C:',          '/C:/./Users'   ],
        [ '/C:',          '/C:/a/b'       ],
        [ '/C:',          '/D:/x'         ],
        [ '/C:',          '/C:'           ],
        [ '/',             '/C:/foo'      ],
        [ '/C:/Users',    '/C:/Windows/x' ],
        [ '/remote/mixed', 'bad/name'     ],
        [ '/C:',          "ctrl\x01name"  ],
    );
    for my $row (@refuse) {
        my ($base, $entry) = @$row;
        my $res = PACFileTransfer::parse_ls_long(
            "-rw-r--r-- ? 1000 1000 7 Jan 13 18:39 $entry\n", $base);
        ok(!@{ $res->{entries} }, "refused: $entry at $base");
        is(scalar @{ $res->{warnings} }, 1, "one aggregated warning: $entry");
        is($res->{warnings}[0]{code}, 'unsafe_names_skipped',
            "warning code: $entry");
        is($res->{warnings}[0]{args}[0], 1, "refusal count is 1: $entry");
    }
};

subtest 'parse_ls_long: the owner Windows fixture (BUG-4)' => sub {
    # The verbatim 'ls -ln /C:' capture from the owner's Windows OpenSSH
    # host: every entry is a full absolute path.  With the browsed '/C:'
    # as base all 19 entries parse; without base the old strict rule
    # refuses them all (what the owner saw: «unsafe names: 18», empty panel).
    my $fixture = join "\n",
        'ls -ln /C: ',
        'drwx------    ? 0        0               0 Apr 19  2025 /C:/$Recycle.Bin',
        'drwx------    ? 0        0               0 Nov 14 19:51 /C:/Backups',
        'drwx---r-x    ? 0        0               0 Apr 19  2025 /C:/Documents and Settings',
        'drwx---rwx    ? 0        0               0 Mar 26  2026 /C:/Games',
        'drwx---rwx    ? 0        0            4096 Jun 20  2025 /C:/Kuma',
        'drwx---rwx    ? 0        0               0 Apr 19  2025 /C:/OneDriveTemp',
        'drwx------    ? 0        0               0 Apr  1  2024 /C:/PerfLogs',
        'dr-x------    ? 0        0            8192 Oct 13 22:46 /C:/Program Files',
        'dr-x------    ? 0        0            4096 Apr 20  2025 /C:/Program Files (x86)',
        'drwx------    ? 0        0            8192 Oct 13 22:46 /C:/ProgramData',
        'drwx------    ? 0        0               0 May 14  2025 /C:/Recovery',
        'drwx------    ? 0        0               0 Apr 19  2025 /C:/Shared Files',
        'drwx------    ? 0        0            8192 Dec 31 11:53 /C:/System Volume Information',
        'dr-x---r-x    ? 0        0            4096 Oct 15  2025 /C:/Users',
        'drwx---rwx    ? 0        0               0 Mar 10  2026 /C:/Virtual',
        'drwx------    ? 0        0           20480 Dec 26 04:40 /C:/Windows',
        '-rw----rwx    ? 0        0             857 Jan  1 01:52 /C:/group_ssh_kabinet_kabinet-ur-rt-ru.remmina',
        'drwx------    ? 0        0               0 Apr 19  2025 /C:/inetpub',
        'drwx---rwx    ? 0        0               0 Mar  9  2026 /C:/tools',
        '';
    my $res = PACFileTransfer::parse_ls_long($fixture, '/C:');
    ok($res->{ok}, 'ok=1');
    is(scalar @{ $res->{entries} }, 19, 'all 19 entries parse');
    is_deeply([ map { $_->{name} } @{ $res->{entries} } ],
        [ '$Recycle.Bin', 'Backups', 'Documents and Settings', 'Games',
          'Kuma', 'OneDriveTemp', 'PerfLogs', 'Program Files',
          'Program Files (x86)', 'ProgramData', 'Recovery', 'Shared Files',
          'System Volume Information', 'Users', 'Virtual', 'Windows',
          'group_ssh_kabinet_kabinet-ur-rt-ru.remmina', 'inetpub', 'tools' ],
        'names reduced, listing order preserved');
    is_deeply([ map { $_->{type} } @{ $res->{entries} } ],
        [ (('dir') x 16), 'file', 'dir', 'dir' ],
        'types: dirs plus the one file');
    is_deeply([ map { $_->{size} + 0 } @{ $res->{entries} } ],
        [ 0, 0, 0, 0, 4096, 0, 0, 8192, 4096, 8192, 0, 0, 8192, 4096, 0,
          20480, 857, 0, 0 ],
        'sizes as printed');
    is(scalar @{ $res->{warnings} }, 0, 'ZERO warnings (the owner case)');

    # Contrast: the same text WITHOUT base keeps the old strict behaviour -
    # every path-style name is refused (this is what the owner saw).
    $res = PACFileTransfer::parse_ls_long($fixture);
    is(scalar @{ $res->{entries} }, 0, 'no base: nothing parses');
    is(scalar @{ $res->{warnings} }, 1, 'no base: one aggregated warning');
    is($res->{warnings}[0]{code}, 'unsafe_names_skipped', 'no base: warning code');
    is($res->{warnings}[0]{args}[0], 19, 'no base: all 19 refused');
};

###############################################################################
# walk_local - pre-order sorted walk, symlink copying, cycle guard
###############################################################################

subtest 'walk_local' => sub {
    my $base = "$TMP/walk_src";
    my $tree = "$base/tree";
    make_path("$tree/sub");
    write_file("$tree/a.txt", 'A');
    write_file("$tree/sub/b.txt", 'BB');
    my $res;

    # Symlinks need a privilege on some systems (Windows without developer
    # mode / admin): probe once and skip the link-dependent assertions then.
    my $have_symlink = eval { symlink 'a.txt', "$tree/.probe_link"; }
        && do { unlink "$tree/.probe_link"; 1 };

    SKIP: {
        skip 'symlink unavailable here', 4 unless $have_symlink;
        symlink 'a.txt',         "$tree/link_to_file";    # -> regular file
        symlink '.',             "$tree/loop";            # -> the root itself
        symlink 'nonexistent_x', "$tree/broken";          # -> nothing

        $res = PACFileTransfer::walk_local($tree);
        ok($res->{ok}, 'walk ok');
        my @got = map { "$_->{rel}:$_->{type}" } @{ $res->{entries} };
        is_deeply(\@got, [
            'tree:dir',
            'tree/a.txt:file',
            'tree/link_to_file:symlink',
            'tree/loop:dir',
            'tree/sub:dir',
            'tree/sub/b.txt:file',
        ], 'pre-order sorted entries: root, a.txt, link, loop, sub, b.txt');
        is((grep { $_->{rel} eq 'tree/link_to_file' } @{ $res->{entries} })[0]{size} + 0,
           1, 'symlink listed with the TARGET size (put reads through it)');
        my @wc = map { $_->{code} } @{ $res->{warnings} };
        is_deeply(\@wc, ['broken_symlink', 'symlink_loop'],
           'broken symlink warned, loop warned and NOT recursed (walk terminated)');
    }

    # A file root is a single entry, no walk.
    $res = PACFileTransfer::walk_local("$tree/a.txt");
    ok($res->{ok} && @{ $res->{entries} } == 1, 'file root: single entry');
    is($res->{entries}[0]{rel}, 'a.txt', 'file root rel is its basename');
    is($res->{entries}[0]{type}, 'file', 'file root type');

    # A symlink root to a file: single symlink entry.
    SKIP: {
        skip 'symlink unavailable here', 2 unless $have_symlink;
        $res = PACFileTransfer::walk_local("$tree/link_to_file");
        ok($res->{ok} && @{ $res->{entries} } == 1, 'symlink-to-file root: single entry');
        is($res->{entries}[0]{type}, 'symlink', 'symlink root type');
    }

    # A symlink root to a dir: the link's own name is the root entry.
    SKIP: {
        skip 'symlink unavailable here', 4 unless $have_symlink;
        make_path("$base/real_dir");
        write_file("$base/real_dir/inside.txt", 'x');
        symlink 'real_dir', "$base/dir_link";
        $res = PACFileTransfer::walk_local("$base/dir_link");
        ok($res->{ok}, 'symlink-to-dir root: walk ok');
        is($res->{entries}[0]{rel}, 'dir_link', 'symlink dir root: link name as root');
        is($res->{entries}[0]{type}, 'dir', 'symlink dir root entry is a dir');
        ok((grep { $_->{rel} eq 'dir_link/inside.txt' } @{ $res->{entries} }),
           'symlink dir root recursed');
    }

    # A broken symlink root is skipped with a warning.
    SKIP: {
        skip 'symlink unavailable here', 2 unless $have_symlink;
        symlink 'nowhere_at_all', "$base/broken_root";
        $res = PACFileTransfer::walk_local("$base/broken_root");
        ok($res->{ok} && !@{ $res->{entries} }, 'broken symlink root: no entries');
        is($res->{warnings}[0]{code}, 'broken_symlink', 'broken symlink root warned');
    }

    # Missing root.
    $res = PACFileTransfer::walk_local("$base/no_such_dir");
    ok(!$res->{ok} && $res->{warnings}[0]{code} eq 'path_not_found', 'missing root');

    # Empty / control-char root.
    $res = PACFileTransfer::walk_local('');
    ok(!$res->{ok} && $res->{warnings}[0]{code} eq 'bad_local_path', 'empty root');
    $res = PACFileTransfer::walk_local("bad\nroot");
    ok(!$res->{ok} && $res->{warnings}[0]{code} eq 'bad_local_path', 'ctrl-char root');

    # Real-dir depth cap (TODO.md F4 review): a pathological tree (or a
    # bind-mount loop the dev:inode guard cannot see) must not walk forever.
    # Past _MAX_DEPTH directory levels the walk stops descending with ONE
    # depth_cap warning; the download BFS caps the same way.
    SKIP: {
        my $dbase = "$TMP/walk_deep";
        my $built = eval {
            my $p = $dbase;
            for my $i (1 .. 70) { $p .= "/d$i"; make_path($p); }
            1;
        };
        skip 'cannot build a 70-deep tree here', 3 unless $built;
        $res = PACFileTransfer::walk_local($dbase);
        ok($res->{ok}, 'deep tree walk ok');
        is(scalar(grep { $_->{type} eq 'dir' } @{ $res->{entries} }), 65,
           'root + 64 levels listed, the cap stops the rest');
        ok((grep { $_->{code} eq 'depth_cap' } @{ $res->{warnings} }),
           'depth_cap warning');
    }

    # Special files: a fifo child is warned and skipped; a fifo root too.
    my $have_fifo = eval { require POSIX; 1 };
    SKIP: {
        skip 'POSIX unavailable', 2 unless $have_fifo;
        my $fbase = "$TMP/fifo_src";
        make_path("$fbase/d");
        POSIX::mkfifo("$fbase/d/pipe", 0644) or die "mkfifo: $!";
        $res = PACFileTransfer::walk_local("$fbase/d");
        ok(!(grep { $_->{rel} eq 'd/pipe' } @{ $res->{entries} }),
           'fifo child not listed');
        ok((grep { $_->{code} eq 'special_file' } @{ $res->{warnings} }),
           'fifo child warned special_file');
    }

    # Unreadable dir: warned, walk continues with siblings.
    SKIP: {
        skip 'mode bits not effective here', 2
            if $^O =~ /MSWin32|dos/i || $> == 0;
        my $ubase = "$TMP/unread_src";
        make_path("$ubase/outer/locked", "$ubase/outer/open_dir");
        write_file("$ubase/outer/locked/inside.txt", 'x');
        write_file("$ubase/outer/open_dir/ok.txt", 'y');
        chmod 0, "$ubase/outer/locked";
        $res = PACFileTransfer::walk_local("$ubase/outer");
        chmod 0755, "$ubase/outer/locked";    # before tempdir CLEANUP
        ok((grep { $_->{rel} eq 'outer/open_dir/ok.txt' } @{ $res->{entries} }),
           'siblings of an unreadable dir still walked');
        ok((grep { $_->{code} eq 'unreadable_dir' } @{ $res->{warnings} }),
           'unreadable_dir warning');
    }
};

###############################################################################
# build_upload_plan / build_download_plan (synchronous ls_cb wrappers)
###############################################################################

subtest 'build_upload_plan' => sub {
    my $pbase = "$TMP/plan_src";
    my $ptree = "$pbase/work";
    make_path("$ptree/sub");
    write_file("$ptree/a.txt", 'AAA');
    write_file("$ptree/sub/b.txt", 'BBB');

    # Skip mode: base and work exist, a.txt exists remotely -> skipped;
    # sub is missing -> mkdir, then put b.txt under it.  Two ls observations.
    my %model = (
        '/remote/base'      => [ { name => 'work', type => 'dir' } ],
        '/remote/base/work' => [ { name => 'a.txt', type => 'file', size => 3 } ],
    );
    my $ls = 0;
    my $plan = PACFileTransfer::build_upload_plan(
        local_root  => $ptree,
        remote_base => '/remote/base',
        overwrite   => 0,
        ls_cb       => mk_ls_cb(\%model, {}, {}, \$ls),
    );
    ok($plan->{ok}, 'skip-mode plan ok');
    is(ops_str($plan),
       'mkdir(/remote/base/work/sub),put(b.txt->/remote/base/work/sub/b.txt)',
       'skip mode: mkdir for the missing dir, put only for the new file');
    is($plan->{skipped} + 0, 1, 'existing a.txt skipped');
    is($ls, 2, 'two ls observations (base + work)');
    is(warn_codes($plan), '', 'no warnings');

    # Overwrite mode: no listing checks - mkdir for every dir (the executor
    # treats a remote "File exists" as a non-event), put for every file.
    $ls = 0;
    $plan = PACFileTransfer::build_upload_plan(
        local_root  => $ptree,
        remote_base => '/remote/base',
        overwrite   => 1,
        ls_cb       => mk_ls_cb(\%model, {}, {}, \$ls),
    );
    ok($plan->{ok}, 'overwrite plan ok');
    is(ops_str($plan),
       'mkdir(/remote/base/work),put(a.txt->/remote/base/work/a.txt),'
       . 'mkdir(/remote/base/work/sub),put(b.txt->/remote/base/work/sub/b.txt)',
       'overwrite mode: mkdir+put for everything');
    is($plan->{skipped} + 0, 0, 'overwrite skips nothing');
    is($ls, 1, 'overwrite mode observes only the base');

    # Remote has a non-dir where the local tree has a dir: warn, skip subtree.
    my %file_model = (
        '/remote/base' => [ { name => 'work', type => 'file', size => 3 } ],
    );
    $ls = 0;
    $plan = PACFileTransfer::build_upload_plan(
        local_root  => $ptree,
        remote_base => '/remote/base',
        overwrite   => 0,
        ls_cb       => mk_ls_cb(\%file_model, {}, {}, \$ls),
    );
    ok($plan->{ok}, 'not-a-dir plan still ok');
    is(scalar @{ $plan->{ops} }, 0, 'doomed subtree emitted no ops');
    is($plan->{skipped} + 0, 0, 'skipped subtree is not "skipped existing"');
    ok((grep { $_->{code} eq 'remote_not_a_dir' } @{ $plan->{warnings} }),
       'remote_not_a_dir warning');

    # Missing remote base -> coded plan error, not a crash.
    $plan = PACFileTransfer::build_upload_plan(
        local_root  => $ptree,
        remote_base => '/remote/nowhere',
        overwrite   => 0,
        ls_cb       => mk_ls_cb({}, { '/remote/nowhere' => 1 }, {}, \(my $c = 0)),
    );
    ok(!$plan->{ok}, 'missing base: plan not ok');
    is($plan->{error}{code}, 'remote_base_missing', 'remote_base_missing error');
    is(scalar @{ $plan->{ops} }, 0, 'no ops on plan error');

    # Bad local root / bad args.
    $plan = PACFileTransfer::build_upload_plan(
        local_root  => "$pbase/no_such",
        remote_base => '/remote/base',
        ls_cb       => mk_ls_cb(\%model, {}, {}, \(my $c2 = 0)),
    );
    ok(!$plan->{ok} && $plan->{error}{code} eq 'path_not_found', 'missing local root');

    $plan = PACFileTransfer::build_upload_plan(
        local_root => $ptree, remote_base => '/remote/base');
    ok(!$plan->{ok} && $plan->{error}{code} eq 'bad_ls_cb', 'missing ls_cb rejected');
};

subtest 'build_download_plan' => sub {
    my $target = "$TMP/plan_dl";
    make_path($target);

    my %model = (
        '/remote/dl' => [
            { name => 'x.txt', type => 'file',    size => 3 },
            { name => 'sub',   type => 'dir' },
        ],
        '/remote/dl/sub' => [
            { name => 'y.txt', type => 'file',   size => 4 },
            { name => 'pipe',  type => 'special', size => 0 },
        ],
    );
    my $ls = 0;
    my $plan = PACFileTransfer::build_download_plan(
        local_target => $target,
        remote_base  => '/remote/dl',
        overwrite    => 0,
        ls_cb        => mk_ls_cb(\%model, {}, {}, \$ls),
    );
    ok($plan->{ok}, 'download plan ok');
    is(ops_str($plan),
       "mkdir_local($target/dl),get(/remote/dl/x.txt->$target/dl/x.txt),"
       . "mkdir_local($target/dl/sub),get(/remote/dl/sub/y.txt->$target/dl/sub/y.txt)",
       'mkdir_local per remote dir, get per file');
    is($ls, 2, 'two ls observations');
    ok((grep { $_->{code} eq 'special_file' } @{ $plan->{warnings} }),
       'remote fifo warned special_file');

    # Skip mode: an existing local target file is skipped.
    write_file("$target/dl/x.txt", 'old');
    $ls = 0;
    $plan = PACFileTransfer::build_download_plan(
        local_target => $target,
        remote_base  => '/remote/dl',
        overwrite    => 0,
        ls_cb        => mk_ls_cb(\%model, {}, {}, \$ls),
    );
    is($plan->{skipped} + 0, 1, 'existing local file skipped');
    ok(!(grep { $_->{op} eq 'get' && $_->{name} eq 'x.txt' } @{ $plan->{ops} }),
       'skipped file has no get op');

    # Bad args.
    $plan = PACFileTransfer::build_download_plan(
        local_target => "$target/no_such_dir",
        remote_base  => '/remote/dl',
        ls_cb        => mk_ls_cb(\%model, {}, {}, \(my $c = 0)),
    );
    ok(!$plan->{ok} && $plan->{error}{code} eq 'bad_local_target', 'bad local target');

    $plan = PACFileTransfer::build_download_plan(
        local_target => $target, remote_base => '',
        ls_cb => mk_ls_cb(\%model, {}, {}, \(my $c2 = 0)),
    );
    ok(!$plan->{ok} && $plan->{error}{code} eq 'bad_remote_base', 'empty remote base');

    # Relative or '..'-laden remote bases could resolve above the directory
    # the user picked (TODO.md F4 review): refused as bad_remote_base.
    $plan = PACFileTransfer::build_download_plan(
        local_target => $target, remote_base => 'relative/base',
        ls_cb => mk_ls_cb(\%model, {}, {}, \(my $c3 = 0)),
    );
    ok(!$plan->{ok} && $plan->{error}{code} eq 'bad_remote_base', 'relative remote base');

    $plan = PACFileTransfer::build_download_plan(
        local_target => $target, remote_base => '/remote/dl/../etc',
        ls_cb => mk_ls_cb(\%model, {}, {}, \(my $c4 = 0)),
    );
    ok(!$plan->{ok} && $plan->{error}{code} eq 'bad_remote_base', 'remote base with a .. component');

    # Pathological self-referential tree: the visited guard plus the depth cap
    # stop the walk (bind-mount loop protection).
    my %deep;
    my $p = '/remote/deep';
    $deep{$p} = [ { name => 'self', type => 'dir' } ];
    for my $i (1 .. 80) {
        $p .= '/self';
        $deep{$p} = [ { name => 'self', type => 'dir' } ];
    }
    $ls = 0;
    $plan = PACFileTransfer::build_download_plan(
        local_target => $target,
        remote_base  => '/remote/deep',
        overwrite    => 1,
        ls_cb        => mk_ls_cb(\%deep, {}, {}, \$ls),
    );
    ok($plan->{ok}, 'deep tree walk terminates');
    is($ls, 65, 'base + depths 1..64 observed, then the cap stops it');
    ok((grep { $_->{code} eq 'depth_cap' } @{ $plan->{warnings} }),
       'depth_cap warning');
};

###############################################################################
# Transfer state machine - fixtures shared by the manager tests
###############################################################################

my $PHRASE = 'Key-Pass-Phrase!';

my $MGR_BASE = "$TMP/mgr_src";
my $MGR_TREE = "$MGR_BASE/work";
make_path("$MGR_TREE/sub");
write_file("$MGR_TREE/a.txt", 'AAA');
write_file("$MGR_TREE/sub/b.txt", 'BBB');

my %REMOTE_MODEL = (
    '/remote/base'      => [ { name => 'work', type => 'dir' } ],
    '/remote/base/work' => [ { name => 'a.txt', type => 'file', size => 3 } ],
);

# default_auth() merged with overrides (password => $SECRET and friends).
sub mgr_auth {
    return { %{ default_auth() }, @_ };
}

# One connect-phase death: enqueue, pump the scripted death, assert the
# failed phase + coded fatal + request_failed for the queued request +
# exactly one hard_close.  Returns ($fs, \@events).
sub connect_fatal_case {
    my ($name, $script_step, $expect_code) = @_;
    my $fs = FakeSession->new(model => {}, script => [ $script_step ]);
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    $mgr->pump;    # _start_connect
    $mgr->pump;    # the scripted death
    is($mgr->phase(), 'failed', "$name: phase failed");
    my @ev = @{ $mgr->drain_events };
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    ok($fatal && $fatal->{code} eq $expect_code, "$name: fatal $expect_code");
    my ($rf) = grep { $_->{type} eq 'request_failed' } @ev;
    ok($rf && $rf->{code} eq $expect_code, "$name: queued request failed with it");
    is($fs->{hard_close_calls} + 0, 1, "$name: hard_close exactly once");
    return ($fs, \@ev);
}

subtest 'manager: connect with password, happy upload, session reuse' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => [
            [ 'match', "user\@host's password: " ],
            [ 'match', 'sftp> ' ],
        ],
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));

    ok($mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                     local_root => $MGR_TREE), 'enqueue accepted');
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'upload finishes');

    is($fs->{uploaded}{'/remote/base/work/sub/b.txt'}, 'BBB', 'new file uploaded');
    ok(!exists $fs->{uploaded}{'/remote/base/work/a.txt'}, 'existing file skipped');
    is(scalar(grep { /\Als -ln/ } @{ $fs->{sends} }), 2, 'two ls observations');

    my @ev = @{ $mgr->drain_events };
    is(scalar(grep { $_->{type} eq 'request_start' } @ev), 1, 'one request_start');
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    ok($done, 'request_done emitted');
    is($done->{n} + 0, 1, 'n=1');
    is($done->{m} + 0, 1, 'm=1');
    is($done->{skipped} + 0, 1, 'skipped=1');
    is($done->{failed} + 0, 0, 'failed=0');
    my ($prog) = grep { $_->{type} eq 'progress' } @ev;
    ok($prog, 'progress emitted');
    is($prog->{name}, 'b.txt', 'progress carries the file name');
    is($prog->{size} + 0, 3, 'progress carries the size');
    is($prog->{n} + 0, 1, 'progress n');
    is($prog->{m} + 0, 1, 'progress m');
    ok(!(grep { $_->{type} eq 'error' || $_->{type} eq 'fatal' } @ev),
       'no error/fatal events');
    is(scalar @{ $mgr->drain_events }, 0, 'drain_events clears the queue');

    # --- secret-safety contract -----------------------------------------
    is(scalar @$argvs, 1, 'spawned exactly once');
    ok(!(grep { index($_, $SECRET) >= 0 } @{ $argvs->[0] }),
       'secret never in the spawn argv');
    my @envhits = grep {
        my $v = $ENV{$_};
        index($_, $SECRET) >= 0 || (defined $v && index($v, $SECRET) >= 0);
    } keys %ENV;
    ok(!@envhits, 'secret never in the environment');
    ok(index(Dumper(\@ev), $SECRET) < 0, 'secret never in event payloads');
    my $tr = $fs->{trace};
    is($tr->[0][0], 'log_stdout', 'first session op is log_stdout');
    is($tr->[0][1], 0, 'log_stdout(0) right after spawn, before any send');
    ok(first_trace_index('send', @$tr) > 0, 'no send before log_stdout(0)');
    is(scalar(grep { $_ eq "$SECRET\n" } @{ $fs->{sends} }), 1,
       'password sent exactly once via stdin');
    is($fs->{hard_close_calls} + 0, 0, 'finished keeps the session open');

    # --- reuse: a second request rides the same session ------------------
    ok($mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                     local_root => $MGR_TREE, overwrite => 1), 'second enqueue');
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'second (overwrite) upload finishes');
    is(scalar @$argvs, 1, 'session reused: no second spawn');
    is($fs->{uploaded}{'/remote/base/work/a.txt'}, 'AAA',
       'overwrite mode put the existing file');
    is($fs->{uploaded}{'/remote/base/work/sub/b.txt'}, 'BBB',
       'overwrite mode re-put the other file');
    is($fs->{hard_close_calls} + 0, 0, 'still open after the second request');
};

subtest 'manager: passphrase prompt sends the passphrase, not the password' => sub {
    my $fs = FakeSession->new(model => {}, script => [
        [ 'match', 'Enter passphrase for key /k: ' ],
        [ 'match', 'sftp> ' ],
    ]);
    my ($mgr) = make_transfer(
        fs   => $fs,
        auth => mgr_auth(auth_type => 'publickey', key => '/k',
                         passphrase => $PHRASE, password => $SECRET),
    );
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    is(pump_until($mgr, 20, 'ready', 'failed', 'cancelled'), 'ready', 'connected');
    ok((grep { $_ eq "$PHRASE\n" } @{ $fs->{sends} }), 'passphrase sent via stdin');
    ok(!(grep { index($_, $SECRET) >= 0 } @{ $fs->{sends} }),
       'password not sent when the prompt is a passphrase prompt');

    # PEM's two-word "pass phrase" must route the same way (the dispatch is
    # /pass\s*phrase/i, not just /passphrase/).
    my $fs2 = FakeSession->new(model => {}, script => [
        [ 'match', 'Enter PEM pass phrase: ' ],
        [ 'match', 'sftp> ' ],
    ]);
    my ($mgr2) = make_transfer(
        fs   => $fs2,
        auth => mgr_auth(auth_type => 'publickey', key => '/k',
                         passphrase => $PHRASE, password => $SECRET),
    );
    $mgr2->enqueue(direction => 'upload', remote_base => '/remote/base',
                   local_root => $MGR_TREE);
    is(pump_until($mgr2, 20, 'ready', 'failed', 'cancelled'), 'ready',
       'PEM pass phrase connects');
    ok((grep { $_ eq "$PHRASE\n" } @{ $fs2->{sends} }),
       'passphrase sent for the two-word "pass phrase" prompt');
    ok(!(grep { index($_, $SECRET) >= 0 } @{ $fs2->{sends} }),
       'password not sent for the two-word prompt either');
};

subtest 'manager: passphrase prompt without a passphrase is fatal' => sub {
    # Nothing valid to answer: fail instead of handing the password to a
    # prompt that was not meant for it (TODO.md F4 review).
    my $fs = FakeSession->new(model => {}, script => [
        [ 'match', 'Enter passphrase for key /k: ' ],
    ]);
    my ($mgr) = make_transfer(
        fs   => $fs,
        auth => mgr_auth(auth_type => 'publickey', key => '/k',
                         passphrase => '', password => $SECRET),
    );
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    is(pump_until($mgr, 20, 'failed', 'cancelled'), 'failed', 'fatal');
    my @ev = @{ $mgr->drain_events };
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    is($fatal->{code}, 'no_passphrase', 'no_passphrase fatal');
    ok(!(grep { index($_, $SECRET) >= 0 } @{ $fs->{sends} }),
       'password never handed to the passphrase prompt');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
};

subtest 'manager: unknown host key - accept-new answers yes, strict refuses' => sub {
    my $prompt = "The authenticity of host 'host' can't be established.\n"
        . 'Are you sure you want to continue connecting (yes/no/[fingerprint])? ';

    my $fs = FakeSession->new(model => {}, script => [
        [ 'match', $prompt ],
        [ 'match', "user\@host's password: " ],
        [ 'match', 'sftp> ' ],
    ]);
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    is(pump_until($mgr, 20, 'ready', 'failed'), 'ready', 'accept-new connects');
    is(scalar(grep { $_ eq "yes\n" } @{ $fs->{sends} }), 1,
       'answered yes exactly once');
    is(scalar(grep { $_ eq "$SECRET\n" } @{ $fs->{sends} }), 1,
       'password still sent after the host-key answer');

    my $fs2 = FakeSession->new(model => {}, script => [ [ 'match', $prompt ] ]);
    my ($mgr2) = make_transfer(fs => $fs2,
                               auth => mgr_auth(accept_new => 0, password => $SECRET));
    $mgr2->enqueue(direction => 'upload', remote_base => '/remote/base',
                   local_root => $MGR_TREE);
    is(pump_until($mgr2, 20, 'failed', 'cancelled'), 'failed', 'strict refuses');
    my @ev2 = @{ $mgr2->drain_events };
    my ($fatal2) = grep { $_->{type} eq 'fatal' } @ev2;
    is($fatal2->{code}, 'hostkey_refused', 'strict: hostkey_refused fatal');
    is($fs2->{hard_close_calls} + 0, 1, 'closed exactly once');
};

subtest 'manager: changed host key is fatal and fails the whole queue' => sub {
    my $fs = FakeSession->new(model => {}, script => [
        [ 'match', 'REMOTE HOST IDENTIFICATION HAS CHANGED!' ],
    ]);
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    is(pump_until($mgr, 20, 'failed', 'cancelled'), 'failed', 'failed');
    my @ev = @{ $mgr->drain_events };
    my @rf = grep { $_->{type} eq 'request_failed' } @ev;
    is(scalar @rf, 2, 'both queued requests got request_failed');
    is($rf[0]{code}, 'hostkey_changed', 'first: hostkey_changed');
    is($rf[1]{code}, 'hostkey_changed', 'second: hostkey_changed');
    my ($qd) = grep { $_->{type} eq 'queue_dropped' } @ev;
    is($qd->{count} + 0, 2, 'queue_dropped counts both');
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    is($fatal->{code}, 'hostkey_changed', 'fatal event carries the code');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
};

subtest 'manager: 1:TIMEOUT ticks are not fatal; the connect deadline is' => sub {
    my $now = 0;
    my $fs = FakeSession->new(model => {}, script => []);   # pure timeouts
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET),
                              now_cb => sub { $now });
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    $mgr->pump;                          # _start_connect: deadline 0+40+20
    $mgr->pump;
    $mgr->pump;
    $mgr->pump;                          # three idle ticks
    is($mgr->phase(), 'connecting', 'timeouts keep the session waiting');
    ok(!(grep { $_->{type} eq 'fatal' } @{ $mgr->drain_events }),
       'no fatal on plain timeouts');
    $now = 61;
    $mgr->pump;
    is($mgr->phase(), 'failed', 'deadline exceeded -> failed');
    my ($fatal) = grep { $_->{type} eq 'fatal' } @{ $mgr->drain_events };
    is($fatal->{code}, 'connect_timeout', 'connect_timeout fatal');
    is_deeply($fatal->{args}, [ 20 ], 'grace carried in args');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
};

subtest 'manager: the default tick is a short slice, not a full pump interval' => sub {
    # The UI pumps from a 50 ms Glib timeout and passes NO tick option, so
    # the core default is what the window actually lives on: a silent
    # expect() wait as long as the pump interval leaves the GTK main loop
    # no idle time to repaint (the window-freeze bug).  Built WITHOUT a
    # tick option - make_transfer pins 0.01 for the scripted tests.
    my $fs = FakeSession->new(script => [ [ 'timeout' ] ]);
    my $mgr = PACFileTransfer->new_transfer(
        auth     => mgr_auth(password => $SECRET),
        spawn_cb => sub { return $fs; },
        now_cb   => sub { 0 },
    );
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    $mgr->pump;    # _start_connect: spawn + log_stdout only, no expect
    $mgr->pump;    # _pump_connect: the session's first expect()
    is(scalar @{ $fs->{exp_timeouts} }, 1, 'the connect phase reached expect once');
    my $t = $fs->{exp_timeouts}[0];
    ok(defined $t && $t > 0, 'the expect() timeout is defined');
    ok($t <= 0.0125,
        'the default tick leaves at least 75% of a 50 ms interval to the main loop');

    # An explicit tick option still overrides the default (test harnesses
    # and tools may need a different slice), and tick => 0 is not a slice:
    # it falls back to the default.
    my $fs2 = FakeSession->new(script => [ [ 'timeout' ] ]);
    my $mgr2 = PACFileTransfer->new_transfer(
        auth     => mgr_auth(password => $SECRET),
        spawn_cb => sub { return $fs2; },
        now_cb   => sub { 0 },
        tick     => 0.02,
    );
    $mgr2->enqueue(direction => 'upload', remote_base => '/remote/base',
                   local_root => $MGR_TREE);
    $mgr2->pump;
    $mgr2->pump;
    is(scalar @{ $fs2->{exp_timeouts} }, 1, 'override: one expect() call');
    cmp_ok($fs2->{exp_timeouts}[0], '==', 0.02,
        'the explicit tick reaches expect()');

    my $fs3 = FakeSession->new(script => [ [ 'timeout' ] ]);
    my $mgr3 = PACFileTransfer->new_transfer(
        auth     => mgr_auth(password => $SECRET),
        spawn_cb => sub { return $fs3; },
        now_cb   => sub { 0 },
        tick     => 0,
    );
    $mgr3->enqueue(direction => 'upload', remote_base => '/remote/base',
                   local_root => $MGR_TREE);
    $mgr3->pump;
    $mgr3->pump;
    my $t3 = $fs3->{exp_timeouts}[0];
    ok(defined $t3 && $t3 > 0 && $t3 <= 0.0125,
        'tick => 0 falls back to the short default slice');
};

subtest 'manager: a silent wait under a 50 ms Glib timeout does not starve the main loop' => sub {
    # End-to-end shape of the freeze: a blocking session (expect() really
    # sleeps its timeout) under the UI's real 50 ms Glib timer.  Run the
    # SAME shape twice - once on the short default tick (the fix) and once
    # on a tick as long as the interval (the bug) - and compare how many
    # times a 5 ms heartbeat still fires in 300 ms.  A RATIO, not an
    # absolute count, so the pin survives loaded/CI machines: the fix must
    # leave the main loop free to tick, the bug must not.  Glib alone needs
    # no display, so this stays headless.
    #
    # Glib::Timeout / Glib::MainLoop are packages declared INSIDE Glib.pm -
    # there is no Glib/Timeout.pm file to `require` - so probe the methods,
    # not the files (reviewer MAJOR-1: a `require` guard skips everywhere,
    # even where Glib works, leaving the freeze invariant unpinned).
    my $have_glib = eval {
        require Glib;
        Glib::Timeout->can('add') && Glib::MainLoop->can('new')
            && Glib::Source->can('remove');
    };
    plan skip_all => 'Glib not available' unless $have_glib;

    my $beats_in = sub {
        my ($tick) = @_;    # undef = the core default (the fix)
        my $fs = FakeSession->new(
            script => [ map { [ 'timeout' ] } 1 .. 200 ],
            block  => 1,
        );
        my %opts = (
            auth     => mgr_auth(password => $SECRET),
            spawn_cb => sub { return $fs; },
            now_cb   => sub { 0 },
        );
        $opts{tick} = $tick if defined $tick;
        my $mgr = PACFileTransfer->new_transfer(%opts);
        $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                      local_root => $MGR_TREE);
        $mgr->pump;    # _start_connect
        $mgr->pump;    # _pump_connect: now on a blocking wait

        my $loop = Glib::MainLoop->new;
        my $beats = 0;
        my $t0 = Time::HiRes::time();
        # The pump source lives in the default main context; remove it when
        # done so it cannot leak into a later main-loop subtest (reviewer
        # MINOR-2).  The heartbeat removes itself by returning 0.
        my $pump_id = Glib::Timeout->add(50, sub { $mgr->pump; 1 });
        Glib::Timeout->add(5, sub {
            $beats++;
            if (Time::HiRes::time() - $t0 >= 0.3) {
                $loop->quit;
                return 0;
            }
            return 1;
        });
        $loop->run;
        Glib::Source->remove($pump_id);
        return $beats;
    };

    my $fast = $beats_in->(undef);    # default tick: the fix
    my $slow = $beats_in->(0.05);     # tick == interval: the freeze
    cmp_ok($fast, '>=', 15,
        'the default tick leaves the main loop free to tick');
    cmp_ok($fast, '>=', 2 * $slow,
        'a tick as long as the interval starves the main loop (ratio pin)');
};

subtest 'manager: a connect-phase Connection timed out match waits for the deadline' => sub {
    # K6: the connect scan uses $RE_CONNECT_LOST, which deliberately omits
    # 'Connection timed out'.  Real Expect cannot even return this match
    # (the text hits no pattern of the connect expect list), so this pins
    # the pump's tolerance: an unexpected match is ignored and the deadline
    # still fires.  The real ssh-timeout death path is pinned in the next
    # subtest.
    my $now = 0;
    my $fs = FakeSession->new(model => {},
                              script => [ [ 'match', 'Connection timed out' ] ]);
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET),
                              now_cb => sub { $now });
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    $mgr->pump;    # _start_connect: deadline 0+40+20
    $mgr->pump;    # the scripted match - unexpected, ignored, keeps waiting
    $mgr->pump;    # script exhausted: 1:TIMEOUT - keeps waiting
    is($mgr->phase(), 'connecting', 'the timed-out match keeps the session waiting');
    ok(!(grep { $_->{type} eq 'fatal' } @{ $mgr->drain_events }),
       'no fatal on the timed-out match');
    $now = 61;
    $mgr->pump;
    is($mgr->phase(), 'failed', 'deadline exceeded -> failed');
    my ($fatal) = grep { $_->{type} eq 'fatal' } @{ $mgr->drain_events };
    is($fatal->{code}, 'connect_timeout', 'connect_timeout fatal');
    is_deeply($fatal->{args}, [ 20 ], 'grace carried in args');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
};

subtest 'manager: a connect-phase ssh timeout death is connect_timeout' => sub {
    # The REAL TCP-timeout path (K6 review MAJOR): ssh -o ConnectTimeout=N
    # prints 'ssh: connect to host ... Connection timed out' and exits at
    # N, BEFORE the N+grace deadline fires, so the death arrives through
    # _connect_death_reason, not the deadline branch.  It must classify as
    # connect_timeout (same grace args) - not the generic connect_failed,
    # which would hide the timeout cause.
    my ($fs, $ev) = connect_fatal_case('connect timeout',
        [ 'exit', 255,
          'ssh: connect to host 10.0.0.99 port 22: Connection timed out' ],
        'connect_timeout');
    my ($fatal) = grep { $_->{type} eq 'fatal' } @$ev;
    is_deeply($fatal->{args}, [ 20 ], 'grace carried in args');
    is($fatal->{detail}, '3:Child PID 4242 exited with status 255',
       'technical death text rides as detail');
};

subtest 'manager: connect-phase deaths are fatal' => sub {
    # BUG-3: a connect-phase death with no leftover output falls back to the
    # generic connect_failed; the technical Expect text rides as log-only
    # detail on the fatal event (never in the request_failed args).
    my ($fs, $ev) = connect_fatal_case('EOF', [ 'eof' ], 'connect_failed');
    is($fs->{self_closes} + 0, 1, 'EOF: the Expect-side close is modelled');
    my ($f_eof) = grep { $_->{type} eq 'fatal' } @$ev;
    is($f_eof->{detail}, '2:EOF', 'EOF: technical text rides as detail');
    is_deeply($f_eof->{args}, [], 'EOF: no args');

    ($fs, $ev) = connect_fatal_case('child exit', [ 'exit', 1 ], 'connect_failed');
    my ($rf) = grep { $_->{type} eq 'request_failed' } @$ev;
    ok(!exists $rf->{detail}, 'child exit: request_failed carries no detail');
    my ($f_exit) = grep { $_->{type} eq 'fatal' } @$ev;
    is($f_exit->{detail}, '3:Child PID 4242 exited with status 1',
       'child exit: technical text rides as fatal detail');
    is_deeply($f_exit->{args}, [], 'child exit: no args');

    connect_fatal_case('auth denied',
                       [ 'match', 'Permission denied' ], 'auth_denied');
    connect_fatal_case('connect refused',
                       [ 'match', 'Connection refused' ], 'connect_lost');
    connect_fatal_case('dns error',
                       [ 'match', 'Name or service not known' ], 'dns_error');
    connect_fatal_case('hostkey refused',
                       [ 'match', 'Host key verification failed' ],
                       'hostkey_refused');
    # The connect branch classifies by leftover output only - a '4:' expect
    # error (no leftover) takes the same generic fallback, whatever its
    # prefix says (review follow-up).
    connect_fatal_case('expect error', [ 'error', 'synthetic' ],
                       'connect_failed');
};

subtest 'manager: connect-phase death derives a friendly reason from leftover output' => sub {
    # BUG-3: when the child dies during connect, Expect's leftover output is
    # the only place the reason survives.  The live patterns classify it
    # (friendly code + matched FRAGMENT only) and the technical death text
    # rides as log-only detail on the fatal event.
    my @cases = (
        [ 'ssh: connect to host 10.0.0.99 port 22: Connection refused',
          'connect_lost', 'Connection refused' ],
        [ 'ssh: Could not resolve hostname nosuchhost: Name or service not known',
          'dns_error', 'Could not resolve hostname' ],
        [ 'Permission denied (publickey,password).',
          'auth_denied', 'Permission denied' ],
        [ 'Host key verification failed.',
          'hostkey_refused', 'Host key verification failed' ],
        [ 'WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!',
          'hostkey_changed', 'REMOTE HOST IDENTIFICATION HAS CHANGED' ],
        [ 'ssh: weird thing happened', 'connect_failed', undef ],
        [ undef, 'connect_failed', undef ],
    );
    for my $case (@cases) {
        my ($text, $want, $frag) = @$case;
        my $fs = FakeSession->new(
            model  => {},
            script => [ [ 'exit', 255, $text ] ],
        );
        my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
        $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                      local_root => $MGR_TREE);
        $mgr->pump;    # _start_connect
        $mgr->pump;    # the scripted death with the leftover $text
        is($mgr->phase(), 'failed', "$want: phase failed");
        my @ev = @{ $mgr->drain_events };
        my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
        ok($fatal && $fatal->{code} eq $want, "$want: fatal code");
        is($fatal->{detail}, '3:Child PID 4242 exited with status 255',
            "$want: technical death text in detail");
        my ($rf) = grep { $_->{type} eq 'request_failed' } @ev;
        ok($rf, "$want: the queued request failed with it");
        ok(!exists $rf->{detail}, "$want: request_failed carries no detail");
        if (defined $frag) {
            is(scalar @{ $fatal->{args} }, 1, "$want: exactly one fragment arg");
            is($fatal->{args}[0], $frag, "$want: only the matched fragment");
        } else {
            is_deeply($fatal->{args}, [], "$want: no args");
        }
    }

    # SECURITY: the leftover may carry the echoed password - classification
    # must never surface it (no pattern matches this text).
    my $fs = FakeSession->new(
        model  => {},
        script => [ [ 'exit', 255, "password: SuperSecret42\r\nssh: bye" ] ],
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    $mgr->pump;
    $mgr->pump;
    my @ev = @{ $mgr->drain_events };
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    is($fatal->{code}, 'connect_failed', 'leftover with a secret: connect_failed');
    my $blob = join("\n", map {
        join('|', $_->{type}, $_->{code} // '',
             join(' ', @{ $_->{args} // [] }), $_->{detail} // '')
    } @ev);
    ok(index($blob, 'SuperSecret42') < 0,
       'the echoed password appears in no event');
};

subtest 'manager: a dying expect() becomes session_error with detail-only text' => sub {
    # K5: expect() itself can die - the eval around it catches $@.  The raw
    # death text may carry echoed session data, so it rides ONLY as the
    # log-pane detail of the fatal event (the _fatal contract): event args
    # stay empty and the UI renders a fixed msgid for the code.
    my $fs = FakeSession->new(
        model  => {},
        script => [ [ 'die', 'synthetic Expect failure: password echo SuperSecret42' ] ],
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    $mgr->pump;    # _start_connect
    $mgr->pump;    # the scripted expect() death
    is($mgr->phase(), 'failed', 'phase failed');
    my @ev = @{ $mgr->drain_events };
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    ok($fatal && $fatal->{code} eq 'session_error', 'fatal session_error');
    is_deeply($fatal->{args}, [], 'the raw death text never rides the args');
    like($fatal->{detail}, qr/synthetic Expect failure/,
         'the death text rides the fatal detail (log pane only)');
    my ($rf) = grep { $_->{type} eq 'request_failed' } @ev;
    ok($rf && $rf->{code} eq 'session_error', 'the queued request failed with it');
    is_deeply($rf->{args}, [], 'request_failed args stay empty');
    ok(!exists $rf->{detail}, 'request_failed carries no detail');

    # SECURITY: the die text may carry the echoed password.  With empty args
    # on every event, the blob WITHOUT detail must be clean; the fatal
    # detail is the one accepted technical surface (log pane).
    my $blob = join("\n", map {
        join('|', $_->{type}, $_->{code} // '',
             join(' ', @{ $_->{args} // [] }))
    } @ev);
    ok(index($blob, 'SuperSecret42') < 0,
       'the echoed password appears in no event outside the detail');
    ok(defined $fatal->{detail}
       && index($fatal->{detail}, 'SuperSecret42') >= 0,
       'the secret survives only in the fatal detail');
};

subtest 'manager: spawn failure is fatal and carries the reason' => sub {
    # A dying spawn callback (missing Expect, fork failure, ...) must not
    # escape the pump; _start_connect turns $@ into a spawn_failed fatal
    # carrying the die text (TODO.md F4 review).
    my $mgr = PACFileTransfer->new_transfer(
        auth     => mgr_auth(password => $SECRET),
        spawn_cb => sub { die "spawn boom\n" },
        now_cb   => sub { 0 },
        tick     => 0.01,
    );
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    $mgr->pump;    # _start_connect: the spawn callback dies
    is($mgr->phase(), 'failed', 'phase failed');
    my @ev = @{ $mgr->drain_events };
    my ($rf) = grep { $_->{type} eq 'request_failed' } @ev;
    ok($rf && $rf->{code} eq 'spawn_failed', 'queued request failed with spawn_failed');
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    is($fatal->{code}, 'spawn_failed', 'fatal event carries spawn_failed');
    like($fatal->{args}[0], qr/spawn boom/, 'the die text is carried');

    # A callback that merely returns undef gets the fixed message instead.
    my $mgr2 = PACFileTransfer->new_transfer(
        auth     => mgr_auth(password => $SECRET),
        spawn_cb => sub { return undef },
        now_cb   => sub { 0 },
        tick     => 0.01,
    );
    $mgr2->enqueue(direction => 'upload', remote_base => '/remote/base',
                   local_root => $MGR_TREE);
    $mgr2->pump;
    is($mgr2->phase(), 'failed', 'undef session: phase failed');
    my ($f2) = grep { $_->{type} eq 'fatal' } @{ $mgr2->drain_events };
    is($f2->{code}, 'spawn_failed', 'undef session: spawn_failed');
    like($f2->{args}[0], qr/no session/, 'fixed message for the undef case');
};

subtest 'manager: a failing put does not abort the request' => sub {
    my $fs = FakeSession->new(
        model     => { %REMOTE_MODEL },
        put_error => {
            '/remote/base/work/sub/b.txt' =>
                "Couldn't copy file: No space left on device",
        },
        script    => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'the request still completes');
    my @ev = @{ $mgr->drain_events };
    my ($err) = grep { $_->{type} eq 'error' } @ev;
    ok($err && $err->{code} eq 'transfer_failed', 'transfer_failed error event');
    like($err->{args}[0], qr/No space left on device/,
         'error carries the sftp failure line');
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    ok($done, 'request_done emitted');
    is($done->{n} + 0, 1, 'n counts the failed attempt too');
    is($done->{m} + 0, 1, 'm=1');
    is($done->{skipped} + 0, 1, 'a.txt skipped as existing');
    is($done->{failed} + 0, 1, 'the failed put is counted in failed');
    ok(!exists $fs->{uploaded}{'/remote/base/work/sub/b.txt'}, 'nothing uploaded');
    ok(!(grep { $_->{type} eq 'fatal' } @ev), 'a per-file failure is not fatal');
};

subtest 'manager: an unquotable local path is a per-file error' => sub {
    my $bbase = "$TMP/mgr_bad";
    make_path("$bbase/work/sub");
    write_file("$bbase/work/ok.txt", 'k');
    write_file("$bbase/work/sub/bad\nname.txt", 'x');   # newline: unquotable

    my $fs = FakeSession->new(model => { %REMOTE_MODEL }, script => auth_script());
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => "$bbase/work");
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'the request completes despite the bad name');
    my @ev = @{ $mgr->drain_events };
    my @unq = grep { $_->{type} eq 'error' && $_->{code} eq 'unquotable_path' } @ev;
    is(scalar @unq, 1, 'exactly one unquotable_path error');
    is($unq[0]{args}[0], "bad\nname.txt", 'the offending name is carried');
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    is($done->{n} + 0, 2, 'both files counted as attempts');
    is($done->{failed} + 0, 1, 'the never-sent file is counted in failed');
    is($fs->{uploaded}{'/remote/base/work/ok.txt'}, 'k', 'quotable file uploaded');
    ok(!exists $fs->{uploaded}{"/remote/base/work/sub/bad\nname.txt"},
       'unquotable file was never sent');
};

subtest 'manager: download end-to-end' => sub {
    my $dl_target = "$TMP/mgr_dl";
    make_path($dl_target);
    my $fs = FakeSession->new(
        model => {
            '/remote/dl' => [
                { name => 'x.txt', type => 'file', size => 3 },
                { name => 'sub',   type => 'dir' },
            ],
            '/remote/dl/sub' => [ { name => 'y.txt', type => 'file', size => 4 } ],
        },
        files  => {
            '/remote/dl/x.txt'     => 'XXX',
            '/remote/dl/sub/y.txt' => 'YYYY',
        },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'download', remote_base => '/remote/dl',
                  local_target => $dl_target);
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'download finishes');
    ok(-f "$dl_target/dl/x.txt", 'x.txt created');
    is(slurp("$dl_target/dl/x.txt"), 'XXX', 'x.txt content');
    is(slurp("$dl_target/dl/sub/y.txt"), 'YYYY', 'y.txt content');
    my @ev = @{ $mgr->drain_events };
    my ($rs) = grep { $_->{type} eq 'request_start' } @ev;
    ok($rs, 'request_start emitted');
    ok(!exists $rs->{files},
        'no files payload in directory mode (the UI keeps its single line)');
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    is($done->{n} + 0, 2, 'two gets counted');
    is($done->{m} + 0, 2, 'm=2');
    is($done->{failed} + 0, 0, 'no failures counted');
    ok(!(grep { $_->{type} eq 'error' } @ev), 'no errors');
};

subtest 'manager: explicit-files download lands FLAT in the target' => sub {
    # Owner 1.1.2027: selected files from a remote dir go directly into the
    # local target dir - no <target>/<remote-basename>/ subfolder (the
    # directory download above keeps recreating the tree, untouched).
    my $dl_target = "$TMP/mgr_files_dl";
    make_path($dl_target);
    my $fs = FakeSession->new(
        model => {
            '/remote/files' => [
                { name => 'a.txt', type => 'file', size => 3 },
                { name => 'sub',   type => 'dir' },
                { name => 'b.txt', type => 'file', size => 4 },
            ],
        },
        files  => {
            '/remote/files/a.txt' => 'AAA',
            '/remote/files/b.txt' => 'BBB',
        },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'download', remote_base => '/remote/files',
                  local_target => $dl_target, files => [ 'a.txt', 'b.txt' ]);
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'the files-mode download finishes');
    ok(-f "$dl_target/a.txt", 'a.txt created FLAT in the target');
    is(slurp("$dl_target/a.txt"), 'AAA', 'a.txt content');
    ok(-f "$dl_target/b.txt", 'b.txt created FLAT in the target');
    is(slurp("$dl_target/b.txt"), 'BBB', 'b.txt content');
    ok(!-d "$dl_target/files", 'no <target>/<basename>/ subfolder created');
    my @ev = @{ $mgr->drain_events };
    my ($rs) = grep { $_->{type} eq 'request_start' } @ev;
    ok($rs, 'request_start emitted');
    is_deeply($rs->{files}, [ 'a.txt', 'b.txt' ],
        'request_start carries the requested files payload (owner decision, 2027-01-01)');
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    is($done->{n} + 0, 2, 'two gets counted');
    is($done->{failed} + 0, 0, 'no failures');
    ok(!(grep { $_->{type} eq 'error' } @ev), 'no errors');
};

subtest 'manager: a malformed files shape ends terminally with bad_files' => sub {
    # Reviewer C2 MAJOR-1: enqueue stores files verbatim, so a non-arrayref
    # shape must not die in the request_start payload copy - it has to ride
    # to _scan_new and come back as a coded bad_files request_failed (the
    # every-request-ends-terminally invariant, queue stays usable).
    my $dl_target = "$TMP/mgr_files_bad";
    make_path($dl_target);
    my $fs = FakeSession->new(
        model  => { '/remote/badf' => [ { name => 'a.txt', type => 'file', size => 3 } ] },
        files  => { '/remote/badf/a.txt' => 'AAA' },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'download', remote_base => '/remote/badf',
                  local_target => $dl_target, files => 'a.txt');
    is(pump_until($mgr, 20, 'finished', 'failed', 'cancelled'), 'finished',
        'the malformed request ends without dying');
    my @ev = @{ $mgr->drain_events };
    my ($rs) = grep { $_->{type} eq 'request_start' } @ev;
    ok($rs, 'request_start emitted');
    ok(!exists $rs->{files}, 'no files payload for a malformed shape');
    my ($rf) = grep { $_->{type} eq 'request_failed' } @ev;
    ok($rf && $rf->{code} eq 'bad_files', 'terminal bad_files request_failed');
    ok(!(grep { $_->{type} eq 'fatal' } @ev), 'not fatal');
    is($mgr->phase(), 'finished', 'phase back to finished');
    ok(!-f "$dl_target/a.txt", 'nothing written locally');
};

subtest 'manager: a failing get counts in failed like a failing put' => sub {
    # BUG-2: 'failed' covers BOTH directions - the put side is pinned above;
    # this pins the same _command_done branch for a get_error download.
    my $dl_target = "$TMP/mgr_dl_fail";
    make_path($dl_target);
    my $fs = FakeSession->new(
        model     => { '/remote/dlf' => [ { name => 'x.txt', type => 'file', size => 3 } ] },
        files     => { '/remote/dlf/x.txt' => 'XXX' },
        get_error => { '/remote/dlf/x.txt' => "Couldn't copy file: Permission denied" },
        script    => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'download', remote_base => '/remote/dlf',
                  local_target => $dl_target);
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'the request still completes');
    my @ev = @{ $mgr->drain_events };
    my ($err) = grep { $_->{type} eq 'error' } @ev;
    ok($err && $err->{code} eq 'transfer_failed', 'transfer_failed error event');
    like($err->{args}[0], qr/Permission denied/,
         'error carries the sftp failure line');
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    ok($done, 'request_done emitted');
    is($done->{n} + 0, 1, 'n counts the failed attempt too');
    is($done->{m} + 0, 1, 'm=1');
    is($done->{failed} + 0, 1, 'the failed get is counted in failed');
    ok(!-f "$dl_target/dlf/x.txt", 'nothing written locally');
    ok(!(grep { $_->{type} eq 'fatal' } @ev), 'a per-file failure is not fatal');
};

subtest 'manager: download from a Windows drive base (/C:)' => sub {
    # BUG-2: a Windows host lists its drives as '/C:' at the listing root;
    # the normalized entry 'C:' must work as a download base end to end
    # (ls quoting, _join_path, get) - the owner's «second panel empty» case.
    my $dl_target = "$TMP/mgr_drive";
    make_path($dl_target);
    my $fs = FakeSession->new(
        model  => { '/C:' => [ { name => 'win.txt', type => 'file', size => 3 } ] },
        files  => { '/C:/win.txt' => 'WWW' },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'download', remote_base => '/C:',
                  local_target => $dl_target);
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'the download finishes');
    my $want_ls = 'ls -ln "/C:"' . "\n";
    ok((grep { $_ eq $want_ls } @{ $fs->{sends} }), 'the drive ls was sent');
    # The download mirrors the remote base name as a local subdirectory
    # (root_name = basename('/C:') = 'C:'), same as any other base.
    ok(-f "$dl_target/C:/win.txt", 'the file lands under the drive-named dir');
    is(slurp("$dl_target/C:/win.txt"), 'WWW', 'content intact');
    my @ev = @{ $mgr->drain_events };
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    ok($done, 'request_done emitted');
    is($done->{n} + 0, 1, 'n=1');
    is($done->{failed} + 0, 0, 'no failures');
    ok(!(grep { $_->{type} eq 'error' } @ev), 'no errors');
};

subtest 'manager: browse a Windows drive listing (path-style names, BUG-4)' => sub {
    # The owner scenario: inside the C: drive the Windows host answers with
    # full paths ('/C:/Users', ...); the browsed '/C:' is the base, so the
    # entries reduce to one component and the panel fills (no unsafe warning).
    my $fs = FakeSession->new(
        model  => { '/C:' => [
            { name => '/C:/Users',         type => 'dir', size => 4096 },
            { name => '/C:/Program Files', type => 'dir', size => 8192 },
            { name => '/C:/$Recycle.Bin',  type => 'dir', size => 0 },
        ] },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/C:'), 'browse accepted');
    my $ev = pump_until_event($mgr, 'ls_done', 20);
    my ($ls) = grep { $_->{type} eq 'ls_done' } @$ev;
    ok($ls, 'ls_done emitted');
    is($ls->{path}, '/C:', 'path echoed verbatim');
    is_deeply([ map { $_->{name} } @{ $ls->{entries} } ],
        [ 'Users', 'Program Files', '$Recycle.Bin' ],
        'path-style names reduced to one component');
    is_deeply([ map { $_->{type} } @{ $ls->{entries} } ],
        [ 'dir', 'dir', 'dir' ], 'types preserved');
    is_deeply($ls->{warnings}, [], 'NO unsafe-names warning (the owner case)');
};

subtest 'manager: nested download under a Windows drive (BUG-4)' => sub {
    # Inside '/C:/Users' the host lists full paths again; the WALKED dir is
    # the base for each ls observation, so the nested tree downloads.
    my $dl_target = "$TMP/mgr_win_nested";
    make_path($dl_target);
    my $fs = FakeSession->new(
        model  => {
            '/C:/Users' => [
                { name => '/C:/Users/notes.txt', type => 'file', size => 3 },
                { name => '/C:/Users/docs',      type => 'dir',  size => 0 },
            ],
            '/C:/Users/docs' => [
                { name => '/C:/Users/docs/deep.txt', type => 'file', size => 3 },
            ],
        },
        files  => {
            '/C:/Users/notes.txt'     => 'NNN',
            '/C:/Users/docs/deep.txt' => 'DDD',
        },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'download', remote_base => '/C:/Users',
                  local_target => $dl_target);
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
        'the download finishes');
    ok(-f "$dl_target/Users/notes.txt", 'top-level file downloaded');
    is(slurp("$dl_target/Users/notes.txt"), 'NNN', 'top-level content intact');
    ok(-f "$dl_target/Users/docs/deep.txt", 'nested file downloaded');
    is(slurp("$dl_target/Users/docs/deep.txt"), 'DDD', 'nested content intact');
    my @ev = @{ $mgr->drain_events };
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    ok($done, 'request_done emitted');
    is($done->{n} + 0, 2, 'n=2');
    is($done->{failed} + 0, 0,
        'no failures (the nested ls was parsed with the walked dir as base)');
    ok(!(grep { $_->{type} eq 'error' } @ev), 'no errors');
};

subtest 'manager: upload onto a Windows drive base (BUG-4)' => sub {
    # The put paths are built by joining the base with the reduced entry
    # names; quote_sftp_arg/_fake_split round-trip the '/C:/...' paths.
    my $fs = FakeSession->new(
        model  => { '/C:/tools' => [ ] },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/C:/tools',
                  local_root => $MGR_TREE);
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
        'the upload finishes');
    is($fs->{uploaded}{'/C:/tools/work/a.txt'}, 'AAA', 'top-level file uploaded');
    is($fs->{uploaded}{'/C:/tools/work/sub/b.txt'}, 'BBB', 'nested file uploaded');
    my @ev = @{ $mgr->drain_events };
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    ok($done, 'request_done emitted');
    is($done->{n} + 0, 2, 'n=2');
    is($done->{failed} + 0, 0, 'no failures');
    ok(!(grep { $_->{type} eq 'error' } @ev), 'no errors');
};

subtest 'manager: a mkdir failure does not count as a file failure' => sub {
    # BUG-2: 'failed' counts put/get failures only - a mkdir failure keeps
    # its own error line but leaves the file summary untouched.  The race is
    # modelled by pre-creating the remote dir the listing does not show, so
    # the mkdir comes back with the generic fx2txt 'Failure' text.
    my $fs = FakeSession->new(model => { %REMOTE_MODEL }, script => auth_script());
    $fs->{dirs}{'/remote/base/work/sub'} = 1;
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'the request completes');
    my @ev = @{ $mgr->drain_events };
    my ($err) = grep { $_->{type} eq 'error' } @ev;
    ok($err && $err->{code} eq 'mkdir_failed', 'the mkdir failure is reported');
    my ($done) = grep { $_->{type} eq 'request_done' } @ev;
    is($done->{n} + 0, 1, 'the put is attempted');
    is($done->{skipped} + 0, 1, 'a.txt skipped as existing');
    is($done->{failed} + 0, 0, 'the mkdir failure is NOT counted in failed');
    is($fs->{uploaded}{'/remote/base/work/sub/b.txt'}, 'BBB',
       'the file still uploads after the mkdir hiccup');
};

subtest 'manager: plan errors are non-fatal and the session is reused' => sub {
    my $fs = FakeSession->new(model => { %REMOTE_MODEL }, script => auth_script());
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));

    # Missing remote base: the ls answer says not found -> request_failed,
    # the session stays open.
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/nowhere',
                  local_root => $MGR_TREE);
    is(pump_until($mgr, 20, 'ready'), 'ready', 'connected');
    $mgr->pump;    # _start_request + first ls sent
    $mgr->pump;    # ls answer: Can't ls -> remote_base_missing
    my @ev = @{ $mgr->drain_events };
    my ($rf) = grep { $_->{type} eq 'request_failed' } @ev;
    ok($rf && $rf->{code} eq 'remote_base_missing', 'remote_base_missing');
    is($mgr->phase(), 'finished', 'non-fatal: back to finished');
    is($fs->{hard_close_calls} + 0, 0, 'session still open');

    # A good request right after reuses the same session.
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'second request succeeds');
    is(scalar @$argvs, 1, 'still exactly one spawn');
    ok(exists $fs->{uploaded}{'/remote/base/work/sub/b.txt'}, 'upload landed');
};

subtest 'manager: base ls failure is a plan error; overwrite upload carries on' => sub {
    my $err_line = q{ls: cannot open directory '/remote/x': Permission denied};

    # Download: the base listing is mandatory -> request_failed, session kept.
    my $dl_target = "$TMP/mgr_ls_fail";
    make_path($dl_target);
    my $fs = FakeSession->new(
        model    => {},
        ls_error => { '/remote/dl' => $err_line },
        script   => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'download', remote_base => '/remote/dl',
                  local_target => $dl_target);
    is(pump_until($mgr, 20, 'ready'), 'ready', 'connected');
    $mgr->pump;    # request starts, the base ls goes out
    $mgr->pump;    # ls answer: Permission denied -> remote_ls_failed
    my @ev = @{ $mgr->drain_events };
    my ($rf) = grep { $_->{type} eq 'request_failed' } @ev;
    ok($rf && $rf->{code} eq 'remote_ls_failed', 'download: remote_ls_failed');
    is($rf->{args}[0], '/remote/dl', 'offending base carried');
    like($rf->{args}[1], qr/Permission denied/, 'ls failure line carried');
    is($mgr->phase(), 'finished', 'non-fatal: back to finished');
    is($fs->{hard_close_calls} + 0, 0, 'session still open');

    # Upload in skip mode: the base listing is needed for the existence
    # checks -> same plan error.
    my $fs2 = FakeSession->new(
        model    => { %REMOTE_MODEL },
        ls_error => { '/remote/base' => $err_line },
        script   => auth_script(),
    );
    my ($mgr2) = make_transfer(fs => $fs2,
                               auth => mgr_auth(password => $SECRET));
    $mgr2->enqueue(direction => 'upload', remote_base => '/remote/base',
                   local_root => $MGR_TREE);
    pump_until($mgr2, 20, 'ready');
    $mgr2->pump;
    $mgr2->pump;
    my ($rf2) = grep { $_->{type} eq 'request_failed' } @{ $mgr2->drain_events };
    ok($rf2 && $rf2->{code} eq 'remote_ls_failed',
       'skip-mode upload: remote_ls_failed');
    is($fs2->{hard_close_calls} + 0, 0, 'skip mode: session still open');

    # Upload in overwrite mode: listings are never consulted, so the failure
    # is a warning and the whole tree is mkdir/put anyway.
    my $fs3 = FakeSession->new(
        model    => { %REMOTE_MODEL },
        ls_error => { '/remote/base' => $err_line },
        script   => auth_script(),
    );
    my ($mgr3) = make_transfer(fs => $fs3,
                               auth => mgr_auth(password => $SECRET));
    $mgr3->enqueue(direction => 'upload', remote_base => '/remote/base',
                   local_root => $MGR_TREE, overwrite => 1);
    is(pump_until($mgr3, 100, 'finished', 'failed', 'cancelled'), 'finished',
       'overwrite upload finishes despite the base ls failure');
    is($fs3->{uploaded}{'/remote/base/work/a.txt'}, 'AAA', 'a.txt put');
    is($fs3->{uploaded}{'/remote/base/work/sub/b.txt'}, 'BBB', 'b.txt put');
    my @ev3 = @{ $mgr3->drain_events };
    my ($warn) = grep { $_->{type} eq 'warning' && $_->{code} eq 'remote_ls_failed' } @ev3;
    ok($warn, 'warning event carries remote_ls_failed');
    my ($done3) = grep { $_->{type} eq 'request_done' } @ev3;
    ok($done3, 'request_done emitted');
    ok(!(grep { $_->{type} eq 'fatal' } @ev3), 'not fatal');
};

subtest 'manager: enqueue validation and bad local paths' => sub {
    my ($mgr) = make_transfer();
    is($mgr->enqueue(direction => 'sideways'), 0, 'bad direction rejected');
    my @ev = @{ $mgr->drain_events };
    is($ev[0]{type}, 'error', 'error event');
    is($ev[0]{code}, 'bad_direction', 'bad_direction code');
    is($ev[0]{args}[0], 'sideways', 'offending value carried');

    my $fs = FakeSession->new(model => { %REMOTE_MODEL }, script => auth_script());
    my ($mgr2, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr2->enqueue(direction => 'download', remote_base => '/remote/base',
                   local_target => "$TMP/no_such_target");
    pump_until($mgr2, 20, 'ready');
    $mgr2->pump;    # _scan_new: target missing -> request_failed at once
    my @ev2 = @{ $mgr2->drain_events };
    my ($rf) = grep { $_->{type} eq 'request_failed' } @ev2;
    ok($rf && $rf->{code} eq 'bad_local_target', 'bad_local_target');
    is($mgr2->phase(), 'finished', 'non-fatal');

    $mgr2->enqueue(direction => 'upload', remote_base => '/remote/base',
                   local_root => "$TMP/no_such_root");
    $mgr2->pump;    # walk fails -> request_failed
    my @ev3 = @{ $mgr2->drain_events };
    my ($rf2) = grep { $_->{type} eq 'request_failed' } @ev3;
    ok($rf2 && $rf2->{code} eq 'path_not_found', 'path_not_found');
    is(scalar @$argvs, 1, 'no extra spawn for failed requests');
};

subtest 'manager: cancel mid-transfer drops the queue and closes once' => sub {
    my $fs = FakeSession->new(model => { %REMOTE_MODEL }, script => auth_script());
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    for (1 .. 3) {
        $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                      local_root => $MGR_TREE);
    }
    is(pump_until($mgr, 50, 'transferring', 'finished', 'failed', 'cancelled'),
       'transferring', 'the first request is running');
    ok($mgr->cancel(), 'cancel accepted');
    $mgr->pump;    # the flag is processed on this tick
    is($mgr->phase(), 'cancelled', 'phase cancelled');
    ok((grep { $_ eq "\x03" } @{ $fs->{sends} }),
       'Ctrl-C sent to interrupt the running transfer');
    my @ev = @{ $mgr->drain_events };
    my ($qd) = grep { $_->{type} eq 'queue_dropped' } @ev;
    is($qd->{count} + 0, 2, 'the two queued requests were dropped');
    my ($c) = grep { $_->{type} eq 'cancelled' } @ev;
    is($c->{dropped} + 0, 2, 'cancelled reports the dropped count');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
};

subtest 'manager: cancel while ready sends no Ctrl-C' => sub {
    my $fs = FakeSession->new(model => { %REMOTE_MODEL }, script => auth_script());
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    pump_until($mgr, 20, 'ready');
    $mgr->cancel;
    $mgr->pump;
    is($mgr->phase(), 'cancelled', 'phase cancelled');
    ok(!(grep { $_ eq "\x03" } @{ $fs->{sends} }),
       'no Ctrl-C when nothing is transferring');
    my @ev = @{ $mgr->drain_events };
    my ($c) = grep { $_->{type} eq 'cancelled' } @ev;
    # At 'ready' the enqueued request has not started yet, so cancel drops
    # it from the queue (nothing was transferring -> no Ctrl-C above).
    is($c->{dropped} + 0, 1, 'the queued-but-unstarted request was dropped');
    my ($qd) = grep { $_->{type} eq 'queue_dropped' } @ev;
    is($qd->{count} + 0, 1, 'queue_dropped reports the dropped request');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
};

subtest 'manager: EOF mid-transfer fails the active request' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => [ @{ auth_script() }, [ 'eof' ] ],
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    pump_until($mgr, 20, 'ready');
    $mgr->pump;    # the request starts, the first ls goes out
    $mgr->pump;    # expect() hits the scripted EOF
    is($mgr->phase(), 'failed', 'phase failed');
    my @ev = @{ $mgr->drain_events };
    my ($rf) = grep { $_->{type} eq 'request_failed' } @ev;
    ok($rf && $rf->{code} eq 'session_eof', 'request_failed session_eof');
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    is($fatal->{code}, 'session_eof', 'fatal session_eof');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
    is($fs->{self_closes} + 0, 1, 'Expect-side EOF close modelled');
};

subtest 'manager: shutdown closes once and is inert afterwards' => sub {
    # Fresh manager: nothing was ever spawned.
    my $fs0 = FakeSession->new(model => {});
    my ($mgr0, undef, $argvs0) = make_transfer(fs => $fs0);
    $mgr0->shutdown;
    is($fs0->{hard_close_calls} + 0, 0, 'nothing to close before a spawn');
    is($mgr0->phase(), 'finished', 'phase becomes finished');
    $mgr0->pump;
    is(scalar @$argvs0, 0, 'pump after shutdown never spawns');

    # enqueue after shutdown: refused with a coded error, nothing queued
    # (TODO.md F4 review: a queued request would sit there forever, since
    # pump is inert after shutdown).
    is($mgr0->enqueue(direction => 'upload', remote_base => '/remote/base',
                      local_root => $MGR_TREE), 0,
       'enqueue after shutdown returns 0');
    my ($ms) = grep { $_->{type} eq 'error' && $_->{code} eq 'manager_shutdown' }
        @{ $mgr0->drain_events };
    ok($ms, 'manager_shutdown error event');
    is($mgr0->phase(), 'finished', 'phase stays finished');

    # Full lifecycle: connect, transfer, finish, then close the window.
    my $fs = FakeSession->new(model => { %REMOTE_MODEL }, script => auth_script());
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    $mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                  local_root => $MGR_TREE);
    pump_until($mgr, 100, 'finished', 'failed', 'cancelled');
    is($fs->{hard_close_calls} + 0, 0, 'finished keeps the session open');
    $mgr->shutdown;
    $mgr->shutdown;    # idempotent
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once across double shutdown');
    is($mgr->phase(), 'finished', 'still finished');
    my $sends_before = scalar @{ $fs->{sends} };
    $mgr->pump;
    is(scalar @{ $fs->{sends} }, $sends_before, 'pump after shutdown is a no-op');
    is(scalar @$argvs, 1, 'no respawn after shutdown');
};

subtest 'manager: the event log is capped (drop-oldest)' => sub {
    my ($mgr) = make_transfer();
    for (1 .. 5001) {
        $mgr->enqueue(direction => 'bogus');
    }
    my $ev = $mgr->drain_events;
    is(scalar @$ev, 5000, 'capped at _MAX_EVENTS');
    is($ev->[-1]{code}, 'bad_direction', 'the newest event is kept');
};

###############################################################################
# F4 commit 1.5: browse_ls() - remote-panel listings outside the request FIFO
###############################################################################

subtest 'manager: browse_ls connects on demand from init and lists (secret safety)' => sub {
    my @model = (
        { name => 'a.txt', type => 'file',    size => 3 },
        { name => 'sub',   type => 'dir',     size => 0 },
        { name => 'link',  type => 'symlink', size => 10 },
        { name => 'pipe',  type => 'special', size => 0 },
    );
    my $fs = FakeSession->new(
        model  => { '/remote/browse' => [ map { { %$_ } } @model ] },
        script => auth_script(),
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));

    is($mgr->browse_ls('/remote/browse'), 1, 'browse accepted from init');
    is(scalar @{ $mgr->drain_events }, 0,
        'acceptance is synchronous and silent');
    my $ev = pump_until_event($mgr, 'ls_done', 20);
    my ($ls) = grep { $_->{type} eq 'ls_done' } @$ev;
    ok($ls, 'ls_done emitted');
    is(scalar(grep { $_->{type} eq 'ls_done' } @$ev), 1, 'exactly one ls_done');
    is($ls->{path}, '/remote/browse', 'path echoed verbatim');
    is_deeply($ls->{entries}, \@model,
        'entries deep-equal the model (order, types incl. symlink, sizes)');
    is_deeply($ls->{warnings}, [], 'warnings always present, empty here');

    my @phases = map { $_->{phase} } grep { $_->{type} eq 'phase' } @$ev;
    is_deeply(\@phases, [ 'connecting', 'ready' ],
        'connect-on-demand phase events, no request phases');
    is($mgr->phase(), 'ready', 'browse leaves the phase at ready');
    ok(!(grep { $_->{type} =~ /\Arequest_(?:start|done|failed)\z/ } @$ev),
        'browse never touches the request lifecycle');
    ok(!(grep { $_->{type} eq 'error' || $_->{type} eq 'warning' } @$ev),
        'no error/warning events on the happy path');
    is(scalar(grep { /\Als -ln/ } @{ $fs->{sends} }), 1, 'one ls sent');
    ok((grep { $_ eq qq{ls -ln "/remote/browse"} . "\n" } @{ $fs->{sends} }),
        'ls sent quoted as one argv');
    is($fs->{hard_close_calls} + 0, 0, 'session stays open');

    # --- secret-safety contract -----------------------------------------
    is(scalar @$argvs, 1, 'spawned exactly once');
    ok(!(grep { index($_, $SECRET) >= 0 } @{ $argvs->[0] }),
        'secret never in the spawn argv');
    my @envhits = grep {
        my $v = $ENV{$_};
        index($_, $SECRET) >= 0 || (defined $v && index($v, $SECRET) >= 0);
    } keys %ENV;
    ok(!@envhits, 'secret never in the environment');
    ok(index(Dumper($ev), $SECRET) < 0, 'secret never in event payloads');
    my $tr = $fs->{trace};
    is($tr->[0][0], 'log_stdout', 'first session op is log_stdout');
    is($tr->[0][1], 0, 'log_stdout(0) right after spawn, before any send');
    ok(first_trace_index('send', @$tr) > 0, 'no send before log_stdout(0)');
    is(scalar(grep { $_ eq "$SECRET\n" } @{ $fs->{sends} }), 1,
        'password sent exactly once via stdin');
};

subtest 'manager: browse_ls is refused while busy (active, queued, second browse)' => sub {
    # (a) second browse while one is in flight: refused, the first completes
    my $fs = FakeSession->new(
        model  => { '/remote/browse' => [ { name => 'a.txt', type => 'file', size => 3 } ] },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/browse'), 'first browse accepted');
    is($mgr->browse_ls('/remote/browse'), 0, 'second browse refused while in flight');
    is($mgr->browse_ls('/remote/../bad'), 0,
        'a bad path while busy is refused too');
    is_deeply([ event_codes('error', @{ $mgr->drain_events }) ],
        [ 'browse_busy', 'browse_busy' ],
        'refusal order: busy beats bad_remote_base');
    my $ev = pump_until_event($mgr, 'ls_done', 20);
    is(scalar(grep { $_->{type} eq 'ls_done' } @$ev), 1,
        'the first browse still completes');

    # (b) active request: refused; after it finishes the session is reused
    my $fs2 = FakeSession->new(
        model  => { %REMOTE_MODEL,
                    '/remote/browse' => [ { name => 'x', type => 'file', size => 1 } ] },
        script => auth_script(),
    );
    my ($mgr2, undef, $argvs2) =
        make_transfer(fs => $fs2, auth => mgr_auth(password => $SECRET));
    ok($mgr2->enqueue(direction => 'upload', remote_base => '/remote/base',
                      local_root => $MGR_TREE), 'upload enqueued');
    is(pump_until($mgr2, 30, 'transferring', 'failed', 'cancelled'),
        'transferring', 'upload is active');
    is($mgr2->browse_ls('/remote/browse'), 0,
        'browse refused while a request is active');
    is(pump_until($mgr2, 100, 'finished', 'failed', 'cancelled'), 'finished',
        'the request finishes');
    $mgr2->drain_events;    # clear the request events
    ok($mgr2->browse_ls('/remote/browse'), 'browse accepted once idle again');
    my $ev2 = pump_until_event($mgr2, 'ls_done', 20);
    ok((grep { $_->{type} eq 'ls_done' } @$ev2), 'browse lists on the reused session');
    is(scalar @$argvs2, 1, 'no reconnect for the browse');

    # (c) queued request: refused without ever connecting
    my $fs3 = FakeSession->new(model => {});
    my ($mgr3, undef, $argvs3) =
        make_transfer(fs => $fs3, auth => mgr_auth(password => $SECRET));
    ok($mgr3->enqueue(direction => 'upload', remote_base => '/remote/base',
                      local_root => $MGR_TREE), 'upload queued');
    is($mgr3->browse_ls('/remote/browse'), 0,
        'browse refused while the queue is non-empty');
    ok((grep { $_->{type} eq 'error' && $_->{code} eq 'browse_busy' }
        @{ $mgr3->drain_events }), 'browse_busy error event');
    is(scalar @$argvs3, 0, 'no spawn for a refused browse');
};

subtest 'manager: browse_ls refuses invalid paths synchronously (bad_remote_base)' => sub {
    my ($mgr, undef, $argvs) = make_transfer();
    my @bad = (
        [ undef,             '' ],
        [ '',                '' ],
        [ 'remote/rel',      'remote/rel' ],
        [ '/remote/../etc',  '/remote/../etc' ],
        [ "/remote/br\x00owse", "/remote/br\x00owse" ],
    );
    for my $case (@bad) {
        my ($path, $expect_args) = @$case;
        my $name = defined $path ? "'$path'" : 'undef';
        is($mgr->browse_ls($path), 0, "browse refuses $name");
        my ($err) = grep { $_->{type} eq 'error' && $_->{code} eq 'bad_remote_base' }
            @{ $mgr->drain_events };
        ok($err, "bad_remote_base error for $name");
        is_deeply($err->{args}, [ $expect_args ], 'args carry the offending path');
    }
    is(scalar @$argvs, 0, 'no spawn: a bad path never reaches the session');
    is($mgr->phase(), 'init', 'phase untouched by refusals');
};

subtest 'manager: browse reuses the session after a finished transfer' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL,
                    '/remote/browse' => [ { name => 'a', type => 'file', size => 1 } ] },
        script => auth_script(),
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                     local_root => $MGR_TREE), 'upload enqueued');
    is(pump_until($mgr, 100, 'finished', 'failed', 'cancelled'), 'finished',
        'upload finishes');
    $mgr->drain_events;    # clear the upload events

    ok($mgr->browse_ls('/remote/browse'), 'browse accepted after the transfer');
    my $ev = pump_until_event($mgr, 'ls_done', 20);
    ok((grep { $_->{type} eq 'ls_done' } @$ev), 'ls_done emitted');
    ok(!(grep { $_->{type} =~ /\Arequest_/ } @$ev), 'no request events for a browse');
    ok(!(grep { $_->{type} eq 'phase' } @$ev),
        'no phase churn: finished stays finished');
    is($mgr->phase(), 'finished', 'phase stays finished after the browse');
    is(scalar @$argvs, 1, 'session reused: no second spawn');
    is($fs->{hard_close_calls} + 0, 0, 'session stays open');
};

subtest 'manager: browse of a missing directory fails with not_found' => sub {
    my $fs = FakeSession->new(
        model      => { '/remote/here' => [ { name => 'a', type => 'file', size => 1 } ] },
        ls_missing => { '/remote/gone' => 1 },
        script     => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/gone'), 'browse accepted');
    my $ev = pump_until_event($mgr, 'ls_failed', 20);
    my ($lf) = grep { $_->{type} eq 'ls_failed' } @$ev;
    ok($lf, 'ls_failed emitted');
    is(scalar(grep { $_->{type} eq 'ls_failed' } @$ev), 1, 'exactly one ls_failed');
    is($lf->{code}, 'not_found', 'code not_found');
    is_deeply($lf->{args}, [], 'args empty');
    is($lf->{path}, '/remote/gone', 'path echoed verbatim');
    is($mgr->phase(), 'ready', 'phase stays ready');
    is($fs->{hard_close_calls} + 0, 0, 'session stays open');
};

subtest 'manager: browse ls failure line becomes ls_failed error' => sub {
    my $line = qq{ls: cannot open directory "/remote/bad": Permission denied};
    my $fs = FakeSession->new(
        model    => {},
        ls_error => { '/remote/bad' => $line },
        script   => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/bad'), 'browse accepted');
    my $ev = pump_until_event($mgr, 'ls_failed', 20);
    my ($lf) = grep { $_->{type} eq 'ls_failed' } @$ev;
    ok($lf, 'ls_failed emitted');
    is($lf->{code}, 'error', 'code error');
    is_deeply($lf->{args}, [ $line ], 'args carry the raw failure line');
    is($lf->{path}, '/remote/bad', 'path echoed verbatim');
    is($mgr->phase(), 'ready', 'phase stays ready');
};

subtest 'manager: an entry named like a failure is listed, not misread' => sub {
    my $fs = FakeSession->new(
        model  => { '/remote/weird' =>
                        [ { name => 'Permission denied', type => 'file', size => 0 } ] },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/weird'), 'browse accepted');
    my $ev = pump_until_event($mgr, 'ls_done', 20);
    ok(!(grep { $_->{type} eq 'ls_failed' } @$ev),
        'no ls_failed: the failure word is part of an entry line');
    my ($ls) = grep { $_->{type} eq 'ls_done' } @$ev;
    ok($ls, 'ls_done emitted');
    is_deeply($ls->{entries},
        [ { name => 'Permission denied', type => 'file', size => 0 } ],
        'the weird name is listed as a regular entry');
    is_deeply($ls->{warnings}, [], 'no warnings');
};

subtest 'manager: parse warnings ride on ls_done (no separate events)' => sub {
    # A listing line whose entry name is not ONE path component (the fake
    # renders the model name verbatim) is refused by parse_ls_long and
    # surfaces as ONE aggregated unsafe_names_skipped warning (B12): it
    # rides on ls_done, no separate event.
    my $fs = FakeSession->new(
        model  => { '/remote/mixed' => [
            { name => 'ok.txt',   type => 'file', size => 2 },
            { name => 'bad/name', type => 'file', size => 0 },
        ] },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/mixed'), 'browse accepted');
    my $ev = pump_until_event($mgr, 'ls_done', 20);
    my ($ls) = grep { $_->{type} eq 'ls_done' } @$ev;
    ok($ls, 'ls_done emitted');
    is_deeply($ls->{entries}, [ { name => 'ok.txt', type => 'file', size => 2 } ],
        'the malformed entry is skipped, the good one listed');
    is(scalar @{ $ls->{warnings} }, 1, 'one warning rides on ls_done');
    is($ls->{warnings}[0]{code}, 'unsafe_names_skipped', 'warning code unsafe_names_skipped');
    is($ls->{warnings}[0]{args}[0], 1, 'the refused entry is counted');
    ok(!(grep { $_->{type} eq 'warning' } @$ev), 'no separate warning events');
};

subtest 'manager: cancel during a browse sends no Ctrl-C and closes once' => sub {
    my $fs = FakeSession->new(
        model  => { '/remote/browse' => [ { name => 'a', type => 'file', size => 1 } ] },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/browse'), 'browse accepted');
    is(pump_until($mgr, 20, 'ready', 'failed', 'cancelled'), 'ready', 'connected');
    $mgr->pump;    # the ls goes out, the wait is armed
    ok((grep { /\Als -ln/ } @{ $fs->{sends} }), 'the ls was sent');
    $mgr->cancel;
    $mgr->pump;    # cancel flag processed: browse terminated, no Ctrl-C
    is($mgr->phase(), 'cancelled', 'phase cancelled');
    ok(!(grep { $_ eq "\x03" } @{ $fs->{sends} }), 'no Ctrl-C for a browse');
    my @ev = @{ $mgr->drain_events };
    my ($lf) = grep { $_->{type} eq 'ls_failed' } @ev;
    ok($lf && $lf->{code} eq 'cancelled', 'ls_failed cancelled');
    is_deeply($lf->{args}, [], 'args empty');
    is($lf->{path}, '/remote/browse', 'path echoed verbatim');
    my ($c) = grep { $_->{type} eq 'cancelled' } @ev;
    is($c->{dropped} + 0, 0, 'cancelled dropped=0 (the queue was empty)');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
    # the browse slot is cleared: further pumps do nothing
    my $sends_before = scalar @{ $fs->{sends} };
    $mgr->pump;
    is(scalar @{ $fs->{sends} }, $sends_before, 'no sends after cancel');
};

subtest 'manager: cancel ends a browse started from the failed phase' => sub {
    # Review regression: browse_ls reconnects on demand from the failed/
    # cancelled phases (busy is the only gate), so cancel must still
    # terminate the listing - the old failed/cancelled guard swallowed it
    # and the next pump would have finished the browse with ls_done.
    my $fs = FakeSession->new(
        model  => { '/remote/browse' => [ { name => 'a', type => 'file', size => 1 } ] },
        script => [ [ 'eof' ] ],
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));

    # The first browse dies with the scripted EOF during connect-on-demand
    # (BUG-3: connect-phase deaths map to connect_failed, not session_eof).
    ok($mgr->browse_ls('/remote/browse'), 'first browse accepted');
    is(pump_until($mgr, 20, 'failed', 'ready', 'cancelled'), 'failed',
        'the first browse dies with the session');
    my @ev1 = @{ $mgr->drain_events };
    my ($lf1) = grep { $_->{type} eq 'ls_failed' } @ev1;
    ok($lf1 && $lf1->{code} eq 'connect_failed', 'ls_failed connect_failed');
    is(scalar @$argvs, 1, 'one spawn so far');

    # The second browse is accepted from the failed phase (not busy), and
    # cancel() ends it BEFORE any reconnect (pump honours the flag first).
    ok($mgr->browse_ls('/remote/browse'), 'browse accepted from failed');
    $mgr->cancel;
    $mgr->pump;
    is($mgr->phase(), 'cancelled', 'phase cancelled');
    my @ev2 = @{ $mgr->drain_events };
    my ($lf2) = grep { $_->{type} eq 'ls_failed' } @ev2;
    ok($lf2 && $lf2->{code} eq 'cancelled', 'ls_failed cancelled');
    is_deeply($lf2->{args}, [], 'args empty');
    my ($c) = grep { $_->{type} eq 'cancelled' } @ev2;
    ok($c && $c->{dropped} + 0 == 0, 'cancelled dropped=0 (queue was empty)');
    is(scalar @$argvs, 1, 'no reconnect after the cancel');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close still exactly once');

    # The browse slot is cleared: further pumps stay inert.
    my $sends_before = scalar @{ $fs->{sends} };
    $mgr->pump;
    is(scalar @{ $fs->{sends} }, $sends_before, 'no sends after the cancel');
};

subtest 'manager: session death mid-browse fails the browse and the phase' => sub {
    # (a) EOF while waiting for the ls output
    my $fs = FakeSession->new(
        model  => { '/remote/browse' => [ { name => 'a', type => 'file', size => 1 } ] },
        script => [ @{ auth_script() }, [ 'eof' ] ],
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/browse'), 'browse accepted');
    is(pump_until($mgr, 20, 'ready', 'failed', 'cancelled'), 'ready', 'connected');
    $mgr->pump;    # the ls goes out
    $mgr->pump;    # expect() hits the scripted EOF
    is($mgr->phase(), 'failed', 'phase failed');
    my @ev = @{ $mgr->drain_events };
    my ($lf) = grep { $_->{type} eq 'ls_failed' } @ev;
    ok($lf && $lf->{code} eq 'session_eof', 'ls_failed carries the fatal code');
    is_deeply($lf->{args}, [], 'fatal args pass through (empty for session_eof)');
    is($lf->{path}, '/remote/browse', 'path echoed verbatim');
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    is($fatal->{code}, 'session_eof', 'fatal session_eof');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
    is($fs->{self_closes} + 0, 1, 'Expect-side EOF close modelled');
    # the browse slot is cleared and the manager stays inert (empty queue)
    my $sends_before = scalar @{ $fs->{sends} };
    $mgr->pump;
    is(scalar @{ $fs->{sends} }, $sends_before, 'no sends after the fatal');
    is(scalar @$argvs, 1, 'no respawn');

    # (b) child-exit death: same contract, session_exit code + fatal args
    my $fs2 = FakeSession->new(
        model  => { '/remote/browse' => [ { name => 'a', type => 'file', size => 1 } ] },
        script => [ @{ auth_script() }, [ 'exit', 1 ] ],
    );
    my ($mgr2) = make_transfer(fs => $fs2, auth => mgr_auth(password => $SECRET));
    ok($mgr2->browse_ls('/remote/browse'), 'browse accepted');
    is(pump_until($mgr2, 20, 'ready', 'failed', 'cancelled'), 'ready', 'connected');
    $mgr2->pump;
    $mgr2->pump;    # expect() hits the scripted exit
    is($mgr2->phase(), 'failed', 'phase failed (exit)');
    my @ev2 = @{ $mgr2->drain_events };
    my ($lf2) = grep { $_->{type} eq 'ls_failed' } @ev2;
    ok($lf2 && $lf2->{code} eq 'session_exit', 'ls_failed session_exit');
    ok(ref $lf2->{args} eq 'ARRAY' && @{ $lf2->{args} },
        'fatal args pass through (non-empty for session_exit)');
    is($fs2->{hard_close_calls} + 0, 1, 'hard_close exactly once (exit)');
};

subtest 'manager: a connect-phase fatal during browse carries its code' => sub {
    # auth_denied while the browse is connecting on demand: the terminal
    # event is ls_failed with the fatal code (the _fatal browse branch),
    # the phase goes failed and the session closes exactly once.
    my $fs = FakeSession->new(
        model  => {},
        script => [ [ 'match', 'Permission denied' ] ],
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/browse'), 'browse accepted');
    $mgr->pump;    # _start_connect
    $mgr->pump;    # the scripted auth denial
    is($mgr->phase(), 'failed', 'phase failed');
    my @ev = @{ $mgr->drain_events };
    my ($lf) = grep { $_->{type} eq 'ls_failed' } @ev;
    ok($lf && $lf->{code} eq 'auth_denied', 'ls_failed carries auth_denied');
    is($lf->{path}, '/remote/browse', 'path echoed verbatim');
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    is($fatal->{code}, 'auth_denied', 'fatal event too');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
    # the browse slot is cleared: no reconnect, no further sends
    is(scalar @$argvs, 1, 'no respawn');
    my $sends_before = scalar @{ $fs->{sends} };
    $mgr->pump;
    is(scalar @{ $fs->{sends} }, $sends_before, 'pump stays inert');
};

subtest 'manager: shutdown mid-browse drops it silently' => sub {
    my $fs = FakeSession->new(
        model  => { '/remote/browse' => [ { name => 'a', type => 'file', size => 1 } ] },
        script => auth_script(),
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/browse'), 'browse accepted');
    is(pump_until($mgr, 20, 'ready', 'failed', 'cancelled'), 'ready', 'connected');
    $mgr->pump;    # the ls goes out, the wait is armed
    $mgr->drain_events;    # clear the pre-shutdown events
    $mgr->shutdown;
    is($mgr->phase(), 'finished', 'phase finished');
    my @ev = @{ $mgr->drain_events };
    ok(!(grep { $_->{type} =~ /\Als_/ } @ev),
        'no ls_done/ls_failed after shutdown (dropped silently)');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
    # inert afterwards: enqueue AND browse refused, pump a no-op
    is($mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                     local_root => $MGR_TREE), 0, 'enqueue after shutdown refused');
    ok((grep { $_->{type} eq 'error' && $_->{code} eq 'manager_shutdown' }
        @{ $mgr->drain_events }), 'manager_shutdown error event');
    is($mgr->browse_ls('/remote/browse'), 0, 'browse after shutdown refused');
    ok((grep { $_->{type} eq 'error' && $_->{code} eq 'manager_shutdown' }
        @{ $mgr->drain_events }), 'manager_shutdown error for browse too');
    is($mgr->browse_ls('/remote/../bad'), 0,
        'a bad path after shutdown is refused too');
    is_deeply([ event_codes('error', @{ $mgr->drain_events }) ],
        [ 'manager_shutdown' ],
        'refusal order: shutdown beats bad_remote_base');
    my $sends_before = scalar @{ $fs->{sends} };
    $mgr->pump;
    is(scalar @{ $fs->{sends} }, $sends_before, 'pump after shutdown is a no-op');
};

subtest 'manager: enqueue during a browse waits for the listing (event order)' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL,
                    '/remote/browse' => [ { name => 'a', type => 'file', size => 1 } ] },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->browse_ls('/remote/browse'), 'browse accepted');
    ok($mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                     local_root => $MGR_TREE),
        'enqueue during the browse is queued normally');
    my $ev = pump_until_event($mgr, 'request_start', 40);
    is(scalar(grep { $_->{type} eq 'ls_done' } @$ev), 1, 'one ls_done');
    is(scalar(grep { $_->{type} eq 'request_start' } @$ev), 1, 'one request_start');
    my @order = map { $_->{type} } @$ev;
    my ($ls_at)  = grep { $order[$_] eq 'ls_done' }       0 .. $#order;
    my ($rs_at)  = grep { $order[$_] eq 'request_start' } 0 .. $#order;
    ok(defined $ls_at && defined $rs_at, 'both events collected');
    ok($ls_at < $rs_at,
        'ls_done comes before request_start (the session is sequential)');
};

subtest 'manager: browse edge paths - empty dir, big dir, trailing slash, root' => sub {
    my @big = map { { name => "f$_.txt", type => 'file', size => $_ } } 1 .. 300;
    my $fs = FakeSession->new(
        model => {
            '/remote/empty'  => [],
            '/remote/big'    => [ map { { %$_ } } @big ],
            '/remote/slash/' => [ { name => 'x.txt', type => 'file', size => 1 } ],
            '/'              => [ { name => 'etc',   type => 'dir',  size => 0 } ],
        },
        script => auth_script(),
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));

    # empty directory: ls_done with no entries
    ok($mgr->browse_ls('/remote/empty'), 'empty dir accepted');
    my $ev1 = pump_until_event($mgr, 'ls_done', 20);
    my ($ls1) = grep { $_->{type} eq 'ls_done' } @$ev1;
    ok($ls1, 'empty dir: ls_done');
    is_deeply($ls1->{entries}, [], 'empty dir lists no entries');
    is_deeply($ls1->{warnings}, [], 'empty dir: no warnings');

    # 300 entries: ONE ls_done regardless of size, listing order kept
    ok($mgr->browse_ls('/remote/big'), 'big dir accepted');
    my $ev2 = pump_until_event($mgr, 'ls_done', 40);
    my ($ls2) = grep { $_->{type} eq 'ls_done' } @$ev2;
    ok($ls2, 'big dir: ls_done');
    is(scalar @{ $ls2->{entries} }, 300, 'all 300 entries in ONE ls_done');
    is($ls2->{entries}[0]{name}, 'f1.txt', 'first entry');
    is($ls2->{entries}[-1]{name}, 'f300.txt', 'last entry, listing order kept');

    # trailing slash: accepted, echoed verbatim, quoted as ONE argv
    ok($mgr->browse_ls('/remote/slash/'), 'trailing slash accepted');
    my $ev3 = pump_until_event($mgr, 'ls_done', 20);
    my ($ls3) = grep { $_->{type} eq 'ls_done' } @$ev3;
    is($ls3->{path}, '/remote/slash/', 'trailing slash echoed verbatim');
    ok((grep { $_ eq 'ls -ln "/remote/slash/"' . "\n" } @{ $fs->{sends} }),
        'trailing slash quoted as ONE argv, no normalization');

    # root: a valid browse target
    ok($mgr->browse_ls('/'), 'root accepted');
    my $ev4 = pump_until_event($mgr, 'ls_done', 20);
    my ($ls4) = grep { $_->{type} eq 'ls_done' } @$ev4;
    is($ls4->{path}, '/', 'root path echoed');
    is_deeply($ls4->{entries}, [ { name => 'etc', type => 'dir', size => 0 } ],
        'root lists its entries');

    is(scalar @$argvs, 1, 'one spawn for all four browses');
    is($fs->{hard_close_calls} + 0, 0, 'session stays open');
};

###############################################################################
# fs_op: ONE remote file operation per manager (mkdir/rename/rmdir/rm)
###############################################################################

subtest 'manager: fs_op mkdir connects on demand and reports fsop_done' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));

    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/newdir'),
        'mkdir accepted from init');
    is(scalar @{ $mgr->drain_events }, 0,
        'acceptance is synchronous and silent');
    is($mgr->phase(), 'init', 'phase untouched by acceptance');

    my $ev = pump_until_event($mgr, 'fsop_done', 20);
    my ($done) = grep { $_->{type} eq 'fsop_done' } @$ev;
    ok($done, 'fsop_done emitted');
    is(scalar(grep { $_->{type} eq 'fsop_done' } @$ev), 1,
        'exactly one fsop_done');
    is_deeply($done, { type => 'fsop_done', op => 'mkdir',
                       path => '/remote/base/newdir' },
        'exact fsop_done shape (no target for mkdir)');
    is($fs->{dirs}{'/remote/base/newdir'}, 1, 'the directory exists afterwards');
    is($mgr->phase(), 'ready', 'connect-on-demand ran; fsop never changes phase');
    ok((grep { $_ eq 'ls -ln "/remote/base/newdir"' . "\n" } @{ $fs->{sends} }),
        'the precheck ls probed the new name');
    ok((grep { $_ eq 'mkdir "/remote/base/newdir"' . "\n" } @{ $fs->{sends} }),
        'the mkdir command went out');
    is(scalar @$argvs, 1, 'exactly one spawn');
};

subtest 'manager: fs_op mkdir round-trips a name with a space' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/new dir'), 'accepted');
    my $ev = pump_until_event($mgr, 'fsop_done', 20);
    my ($done) = grep { $_->{type} eq 'fsop_done' } @$ev;
    ok($done, 'fsop_done');
    is($done->{path}, '/remote/base/new dir', 'path echoed verbatim (with space)');
    ok(exists $fs->{dirs}{'/remote/base/new dir'}, 'the spaced dir exists');
    ok((grep { $_ eq 'mkdir "/remote/base/new dir"' . "\n" } @{ $fs->{sends} }),
        'the command carries the quoted name as ONE argv');
};

subtest 'manager: fs_op mkdir refuses a taken name (exists, nothing sent)' => sub {
    # (a) taken by a FILE: the precheck ls sees the file's OWN entry line
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        files  => { '/remote/base/work/a.txt' => 'AAA',
                    '/remote/base/newname'    => 'x' },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/newname'), 'accepted');
    my $ev = pump_until_event($mgr, 'fsop_failed', 20);
    my ($failed) = grep { $_->{type} eq 'fsop_failed' } @$ev;
    ok($failed, 'fsop_failed emitted');
    is(scalar(grep { $_->{type} eq 'fsop_failed' } @$ev), 1,
        'exactly one fsop_failed');
    is($failed->{code}, 'exists', 'code exists');
    is($failed->{op}, 'mkdir', 'op echoed');
    is($failed->{path}, '/remote/base/newname', 'path echoed');
    is_deeply($failed->{args}, [], 'args empty');
    ok(!(grep { /\Amkdir/ } @{ $fs->{sends} }), 'mkdir never sent');
    is($mgr->phase(), 'ready', 'phase ready (fsop never changes it)');
    is($fs->{hard_close_calls} + 0, 0, 'session stays open after a refusal');

    # (b) the slot is free again: the next op is accepted and completes
    $mgr->drain_events;
    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/other'),
        'the next op is accepted after a refusal');
    my $ev2 = pump_until_event($mgr, 'fsop_done', 20);
    ok((grep { $_->{type} eq 'fsop_done' } @$ev2), 'and completes');

    # (c) taken by a DIR: same 'exists' refusal (entry line, not a file)
    my $fs2 = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr2) = make_transfer(fs => $fs2, auth => mgr_auth(password => $SECRET));
    ok($mgr2->fs_op(op => 'mkdir', path => '/remote/base/work'), 'accepted');
    my $ev3 = pump_until_event($mgr2, 'fsop_failed', 20);
    my ($f3) = grep { $_->{type} eq 'fsop_failed' } @$ev3;
    ok($f3 && $f3->{code} eq 'exists', 'a taken dir name also -> exists');
    ok(!(grep { /\Amkdir/ } @{ $fs2->{sends} }), 'mkdir still never sent');
};

subtest 'manager: fs_op rename probes the TARGET and moves the file' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        files  => { '/remote/base/work/a.txt' => 'AAA' },
        script => auth_script(),
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op       => 'rename',
                   path     => '/remote/base/work/a.txt',
                   target   => '/remote/base/work/b.txt'), 'rename accepted');
    my $ev = pump_until_event($mgr, 'fsop_done', 20);
    my ($done) = grep { $_->{type} eq 'fsop_done' } @$ev;
    ok($done, 'fsop_done');
    is($done->{op}, 'rename', 'op echoed');
    is($done->{path}, '/remote/base/work/a.txt', 'source echoed');
    is($done->{target}, '/remote/base/work/b.txt', 'target rides along');
    ok(exists $fs->{files}{'/remote/base/work/b.txt'},
        'the content followed the name');
    is($fs->{files}{'/remote/base/work/b.txt'}, 'AAA', 'content intact');
    ok(!exists $fs->{files}{'/remote/base/work/a.txt'}, 'the old name is gone');
    # the precheck probed the TARGET (the name that must be free), never
    # the source - the rename precheck is mandatory (POSIX overwrite)
    ok((grep { $_ eq 'ls -ln "/remote/base/work/b.txt"' . "\n" } @{ $fs->{sends} }),
        'the precheck probed the target');
    ok(!(grep { /\Als -ln "\/remote\/base\/work\/a\.txt"/ } @{ $fs->{sends} }),
        'the source was never probed');
    ok((grep { $_ eq 'rename "/remote/base/work/a.txt" "/remote/base/work/b.txt"' . "\n" }
            @{ $fs->{sends} }), 'rename went out with both paths');
    is(scalar @$argvs, 1, 'exactly one spawn');
};

subtest 'manager: fs_op rename refuses a collision BEFORE sending' => sub {
    # (a) target taken by a FILE: the mandatory precheck catches it
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        files  => { '/remote/base/work/a.txt' => 'AAA',
                    '/remote/base/work/b.txt' => 'BBB' },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op       => 'rename',
                   path     => '/remote/base/work/a.txt',
                   target   => '/remote/base/work/b.txt'), 'accepted');
    my $ev = pump_until_event($mgr, 'fsop_failed', 20);
    my ($failed) = grep { $_->{type} eq 'fsop_failed' } @$ev;
    ok($failed, 'fsop_failed emitted');
    is($failed->{code}, 'exists', 'code exists');
    is($failed->{op}, 'rename', 'op echoed');
    is($failed->{path}, '/remote/base/work/a.txt', 'source echoed');
    is($failed->{target}, '/remote/base/work/b.txt',
        'target rides along on the failure too');
    is_deeply($failed->{args}, [], 'args empty');
    ok(!(grep { /\Arename/ } @{ $fs->{sends} }),
        'rename never sent (a file would have overwritten b.txt)');
    is($fs->{files}{'/remote/base/work/b.txt'}, 'BBB', 'the target file intact');

    # (b) target taken by a DIR: same refusal (the precheck cannot tell
    #     emptiness for a file target; for a dir it sees the entries)
    my $fs2 = FakeSession->new(
        model  => { %REMOTE_MODEL },
        files  => { '/remote/base/work/a.txt' => 'AAA' },
        script => auth_script(),
    );
    my ($mgr2) = make_transfer(fs => $fs2, auth => mgr_auth(password => $SECRET));
    ok($mgr2->fs_op(op       => 'rename',
                    path     => '/remote/base/work/a.txt',
                    target   => '/remote/base/work'), 'accepted');
    my $ev2 = pump_until_event($mgr2, 'fsop_failed', 20);
    my ($f2) = grep { $_->{type} eq 'fsop_failed' } @$ev2;
    ok($f2 && $f2->{code} eq 'exists', 'a dir target also -> exists');
    ok(!(grep { /\Arename/ } @{ $fs2->{sends} }), 'rename still never sent');
};

subtest 'manager: fs_op rename of a MISSING source fails with the real line' => sub {
    # The precheck probes the TARGET only, so a vanished source reaches the
    # rename command; the fake prints the real client line ('remote rename
    # "<a>" to "<b>": <fx2txt>') and the manager must surface it as a
    # generic 'error' with the raw line in args.
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op       => 'rename',
                   path     => '/remote/base/work/gone.txt',
                   target   => '/remote/base/work/b.txt'), 'accepted');
    my $ev = pump_until_event($mgr, 'fsop_failed', 20);
    my ($failed) = grep { $_->{type} eq 'fsop_failed' } @$ev;
    ok($failed, 'fsop_failed emitted');
    is($failed->{code}, 'error', 'generic error');
    is_deeply($failed->{args},
        ['remote rename "/remote/base/work/gone.txt" to ' .
         '"/remote/base/work/b.txt": No such file or directory'],
        'the real client rename line rides along');
    ok((grep { /\Arename/ } @{ $fs->{sends} }),
        'rename WAS sent (the target-only precheck passed)');
    is($mgr->phase(), 'ready', 'the session survived');
};

subtest 'manager: fs_op rename validates the target synchronously' => sub {
    my ($mgr, undef, $argvs) = make_transfer();
    # missing target: rejected like any bad path, args carry it ('' for undef)
    is($mgr->fs_op(op => 'rename', path => '/remote/base/work/a.txt'), 0,
        'a missing target is refused');
    my @ev = @{ $mgr->drain_events };
    my ($err) = grep { $_->{type} eq 'error' } @ev;
    ok($err && $err->{code} eq 'bad_remote_base', 'bad_remote_base');
    is_deeply($err->{args}, [''], 'args carry the missing target');
    # bad SOURCE: the path is validated first, args carry the source
    is($mgr->fs_op(op       => 'rename',
                   path     => '/remote/../etc',
                   target   => '/remote/base/work/b.txt'), 0,
        'a bad source is refused');
    is_deeply([ event_codes('error', @{ $mgr->drain_events }) ],
        ['bad_remote_base'], 'bad_remote_base for the source');
    is($mgr->fs_op(op       => 'rename',
                   path     => '/remote/base/work/a.txt',
                   target   => "/remote/x\x00y"), 0,
        'a bad target (control char) is refused');
    is_deeply([ event_codes('error', @{ $mgr->drain_events }) ],
        ['bad_remote_base'], 'bad_remote_base for the target');
    is(scalar @$argvs, 0, 'no spawn: refusals never reach the session');
    is($mgr->phase(), 'init', 'phase untouched');
};

subtest 'manager: fs_op rmdir refuses a NON-EMPTY dir without sending' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'rmdir', path => '/remote/base/work'), 'accepted');
    my $ev = pump_until_event($mgr, 'fsop_failed', 20);
    my ($failed) = grep { $_->{type} eq 'fsop_failed' } @$ev;
    ok($failed, 'fsop_failed emitted');
    is($failed->{code}, 'not_empty', 'code not_empty');
    is($failed->{op}, 'rmdir', 'op echoed');
    is($failed->{path}, '/remote/base/work', 'path echoed');
    is_deeply($failed->{args}, [], 'args empty');
    ok(!(grep { /\Armdir/ } @{ $fs->{sends} }),
        'rmdir never sent (the precheck refused it)');
    is($mgr->phase(), 'ready', 'phase ready');
    is($fs->{hard_close_calls} + 0, 0, 'session stays open');
};

subtest 'manager: fs_op rmdir removes an empty dir; a missing one is a generic error' => sub {
    # (a) empty dir: precheck sees NO entries -> rmdir goes out -> done
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL, '/remote/empty' => [] },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'rmdir', path => '/remote/empty'), 'accepted');
    my $ev = pump_until_event($mgr, 'fsop_done', 20);
    my ($done) = grep { $_->{type} eq 'fsop_done' } @$ev;
    ok($done, 'fsop_done');
    is_deeply($done, { type => 'fsop_done', op => 'rmdir', path => '/remote/empty' },
        'exact fsop_done shape');
    ok(!exists $fs->{dirs}{'/remote/empty'}, 'the empty dir is gone');
    ok(!exists $fs->{model}{'/remote/empty'}, 'the model fixture too');
    ok((grep { $_ eq 'rmdir "/remote/empty"' . "\n" } @{ $fs->{sends} }),
        'rmdir went out');

    # (b) missing dir: precheck not_found -> proceed -> rmdir itself fails
    #     with the client's ENOENT line -> generic 'error' + raw line
    my $fs2 = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr2) = make_transfer(fs => $fs2, auth => mgr_auth(password => $SECRET));
    ok($mgr2->fs_op(op => 'rmdir', path => '/remote/gone'), 'accepted');
    my $ev2 = pump_until_event($mgr2, 'fsop_failed', 20);
    my ($f2) = grep { $_->{type} eq 'fsop_failed' } @$ev2;
    ok($f2, 'fsop_failed emitted');
    is($f2->{code}, 'error', 'generic error (the precheck cannot know)');
    is_deeply($f2->{args},
        ['remote rmdir "/remote/gone": No such file or directory'],
        'the raw client failure line rides along');
    ok((grep { /\Armdir/ } @{ $fs2->{sends} }),
        'rmdir WAS sent for a missing dir (precheck passed)');
};

subtest 'manager: fs_op rm skips the precheck and removes the file' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        files  => { '/remote/base/work/a.txt' => 'AAA' },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'rm', path => '/remote/base/work/a.txt'), 'accepted');
    my $ev = pump_until_event($mgr, 'fsop_done', 20);
    my ($done) = grep { $_->{type} eq 'fsop_done' } @$ev;
    ok($done, 'fsop_done');
    is_deeply($done, { type => 'fsop_done', op => 'rm',
                       path => '/remote/base/work/a.txt' },
        'exact fsop_done shape');
    ok(!exists $fs->{files}{'/remote/base/work/a.txt'}, 'the file is gone');
    ok(!(grep { /\Als -ln/ } @{ $fs->{sends} }),
        'NO precheck for rm (the first command is rm itself)');
    ok((grep { $_ eq 'rm "/remote/base/work/a.txt"' . "\n" } @{ $fs->{sends} }),
        'rm went out');

    # rm on a DIR and on a MISSING file: the command's own failure lines
    # (rm has no precheck, so these ARE reachable) -> generic 'error'
    $mgr->drain_events;
    ok($mgr->fs_op(op => 'rm', path => '/remote/base/work'), 'dir rm accepted');
    my $ev2 = pump_until_event($mgr, 'fsop_failed', 20);
    my ($f2) = grep { $_->{type} eq 'fsop_failed' } @$ev2;
    ok($f2, 'fsop_failed for the dir');
    is($f2->{code}, 'error', 'generic error');
    is_deeply($f2->{args},
        ['remote delete /remote/base/work: Failure'],
        'the raw EISDIR line rides along (fx2txt maps it to Failure)');

    $mgr->drain_events;
    ok($mgr->fs_op(op => 'rm', path => '/remote/base/work/gone.txt'),
        'missing-file rm accepted');
    my $ev3 = pump_until_event($mgr, 'fsop_failed', 20);
    my ($f3) = grep { $_->{type} eq 'fsop_failed' } @$ev3;
    ok($f3, 'fsop_failed for the missing file');
    is($f3->{code}, 'error', 'generic error');
    is_deeply($f3->{args},
        ['remote delete /remote/base/work/gone.txt: No such file or directory'],
        'the raw ENOENT line rides along');
    is($mgr->phase(), 'ready', 'the session survived all three ops');
};

subtest 'manager: an ambiguous precheck error fails with the raw line' => sub {
    my $fs = FakeSession->new(
        model    => { %REMOTE_MODEL },
        ls_error => { '/remote/base/newdir' =>
                          'ls: /remote/base/newdir: Permission denied' },
        script   => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/newdir'), 'accepted');
    my $ev = pump_until_event($mgr, 'fsop_failed', 20);
    my ($failed) = grep { $_->{type} eq 'fsop_failed' } @$ev;
    ok($failed, 'fsop_failed emitted');
    is($failed->{code}, 'error', 'code error (the manager does not guess)');
    is_deeply($failed->{args},
        ['ls: /remote/base/newdir: Permission denied'],
        'the raw precheck line rides along');
    ok(!(grep { /\Amkdir/ } @{ $fs->{sends} }), 'the op was never sent');
    is($mgr->phase(), 'ready', 'phase ready');
};

subtest 'manager: fs_op is refused while busy (second fsop, browse, active, queue)' => sub {
    # (a) second fsop while one is in flight; a browse is refused too
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/newdir'),
        'first op accepted');
    is($mgr->fs_op(op => 'rmdir', path => '/remote/base/work'), 0,
        'second fsop refused while in flight');
    is($mgr->browse_ls('/remote/base'), 0,
        'a browse is refused while an fsop runs');
    is($mgr->fs_op(op => 'chmod', path => '/remote/base'), 0,
        'a bad op while busy is refused too');
    is_deeply([ event_codes('error', @{ $mgr->drain_events }) ],
        [ 'fsop_busy', 'browse_busy', 'fsop_busy' ],
        'refusal order: busy beats bad_op');
    my $ev = pump_until_event($mgr, 'fsop_done', 20);
    is(scalar(grep { $_->{type} eq 'fsop_done' } @$ev), 1,
        'the first op still completes');

    # (b) active request: refused; after it finishes the session is reused
    my $fs2 = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr2, undef, $argvs2) =
        make_transfer(fs => $fs2, auth => mgr_auth(password => $SECRET));
    ok($mgr2->enqueue(direction => 'upload', remote_base => '/remote/base',
                      local_root => $MGR_TREE), 'upload enqueued');
    is(pump_until($mgr2, 30, 'transferring', 'failed', 'cancelled'),
        'transferring', 'upload is active');
    is($mgr2->fs_op(op => 'mkdir', path => '/remote/base/newdir'), 0,
        'fsop refused while a request is active');
    is(pump_until($mgr2, 100, 'finished', 'failed', 'cancelled'), 'finished',
        'the request finishes');
    $mgr2->drain_events;    # clear the request events
    ok($mgr2->fs_op(op => 'mkdir', path => '/remote/base/newdir'),
        'fsop accepted once idle again');
    my $ev2 = pump_until_event($mgr2, 'fsop_done', 20);
    ok((grep { $_->{type} eq 'fsop_done' } @$ev2),
        'the op completes on the reused session');
    is(scalar @$argvs2, 1, 'no reconnect for the fsop');

    # (c) queued request, no session yet: refused without connecting
    my $fs3 = FakeSession->new(model => {});
    my ($mgr3, undef, $argvs3) =
        make_transfer(fs => $fs3, auth => mgr_auth(password => $SECRET));
    ok($mgr3->enqueue(direction => 'upload', remote_base => '/remote/base',
                      local_root => $MGR_TREE), 'upload queued');
    is($mgr3->fs_op(op => 'mkdir', path => '/remote/base'), 0,
        'fsop refused while the queue is non-empty');
    ok((grep { $_->{type} eq 'error' && $_->{code} eq 'fsop_busy' }
        @{ $mgr3->drain_events }), 'fsop_busy error event');
    is(scalar @$argvs3, 0, 'no spawn for a refused fsop');
};

subtest 'manager: fs_op refuses unknown ops and invalid paths synchronously' => sub {
    my ($mgr, undef, $argvs) = make_transfer();
    # unknown op (check order: busy, then op, then path)
    is($mgr->fs_op(op => 'chmod', path => '/remote/base'), 0, 'bad op refused');
    my @ev = @{ $mgr->drain_events };
    my ($err) = grep { $_->{type} eq 'error' } @ev;
    ok($err, 'error event');
    is($err->{code}, 'bad_op', 'bad_op');
    is_deeply($err->{args}, ['chmod'], 'args carry the offending op');
    # missing op entirely
    is($mgr->fs_op(path => '/remote/base'), 0, 'a missing op is refused');
    is_deeply([ event_codes('error', @{ $mgr->drain_events }) ],
        ['bad_op'], 'bad_op for a missing op');
    # invalid paths (shared scanner validation)
    my @bad = (
        [ undef,               '' ],
        [ '',                  '' ],
        [ 'remote/rel',        'remote/rel' ],
        [ '/remote/../etc',    '/remote/../etc' ],
        [ "/remote/x\x00y",    "/remote/x\x00y" ],
    );
    for my $case (@bad) {
        my ($path, $expect_args) = @$case;
        my $name = defined $path ? "'$path'" : 'undef';
        is($mgr->fs_op(op => 'mkdir', path => $path), 0, "mkdir refuses $name");
        my @bev = @{ $mgr->drain_events };
        my ($berr) = grep { $_->{type} eq 'error' } @bev;
        ok($berr && $berr->{code} eq 'bad_remote_base',
            "bad_remote_base for $name");
        is_deeply($berr->{args}, [ $expect_args ],
            "args carry the offending path for $name");
    }
    is(scalar @$argvs, 0, 'no spawn: refusals never reach the session');
    is($mgr->phase(), 'init', 'phase untouched by refusals');
};

subtest 'manager: cancel during an fsop sends no Ctrl-C and closes once' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/newdir'), 'accepted');
    is(pump_until($mgr, 20, 'ready', 'failed', 'cancelled'), 'ready',
        'connected');
    $mgr->pump;    # the precheck ls goes out, the wait is armed
    ok((grep { /\Als -ln/ } @{ $fs->{sends} }), 'the precheck was sent');
    $mgr->cancel;
    $mgr->pump;    # cancel flag processed: op terminated, no Ctrl-C
    is($mgr->phase(), 'cancelled', 'phase cancelled');
    ok(!(grep { $_ eq "\x03" } @{ $fs->{sends} }),
        'no Ctrl-C for an fsop (one fast command, nothing to interrupt)');
    my @ev = @{ $mgr->drain_events };
    my ($ff) = grep { $_->{type} eq 'fsop_failed' } @ev;
    ok($ff, 'fsop_failed emitted');
    is($ff->{code}, 'cancelled', 'code cancelled');
    is_deeply($ff->{args}, [], 'args empty');
    is($ff->{op}, 'mkdir', 'op echoed');
    is($ff->{path}, '/remote/base/newdir', 'path echoed');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
    # the fsop slot is cleared: further pumps stay inert
    my $sends_before = scalar @{ $fs->{sends} };
    $mgr->pump;
    is(scalar @{ $fs->{sends} }, $sends_before, 'no sends after the cancel');
};

subtest 'manager: session death mid-fsop fails the op and the phase' => sub {
    # (a) EOF while waiting for the precheck answer
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => [ @{ auth_script() }, [ 'eof' ], @{ auth_script() } ],
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op       => 'rename',
                   path     => '/remote/base/work/a.txt',
                   target   => '/remote/base/work/b.txt'), 'accepted');
    is(pump_until($mgr, 20, 'ready', 'failed', 'cancelled'), 'ready',
        'connected');
    $mgr->pump;    # the precheck ls goes out
    $mgr->pump;    # expect() hits the scripted EOF
    is($mgr->phase(), 'failed', 'phase failed');
    my @ev = @{ $mgr->drain_events };
    my ($ff) = grep { $_->{type} eq 'fsop_failed' } @ev;
    ok($ff, 'fsop_failed emitted');
    is($ff->{code}, 'session_eof', 'fsop_failed carries the fatal code');
    is_deeply($ff->{args}, [], 'fatal args pass through (empty for session_eof)');
    is($ff->{op}, 'rename', 'op echoed');
    is($ff->{path}, '/remote/base/work/a.txt', 'source echoed');
    is($ff->{target}, '/remote/base/work/b.txt',
        'target rides along on the fatal path too');
    my ($fatal) = grep { $_->{type} eq 'fatal' } @ev;
    ok($fatal && $fatal->{code} eq 'session_eof', 'fatal session_eof');
    # fsop_failed comes FIRST (terminal-first contract, same as browse)
    my @order = map { $_->{type} } @ev;
    my ($ff_at) = grep { $order[$_] eq 'fsop_failed' } 0 .. $#order;
    my ($ft_at) = grep { $order[$_] eq 'fatal' }       0 .. $#order;
    ok(defined $ff_at && defined $ft_at && $ff_at < $ft_at,
        'fsop_failed precedes the fatal event');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
    is($fs->{self_closes} + 0, 1, 'Expect-side EOF close modelled');
    my $sends_before = scalar @{ $fs->{sends} };
    $mgr->pump;
    is(scalar @{ $fs->{sends} }, $sends_before, 'no sends after the fatal');

    # (b) the op is accepted again from the failed phase and reconnects
    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/newdir'),
        'fsop accepted from the failed phase');
    my $ev2 = pump_until_event($mgr, 'fsop_done', 20);
    ok((grep { $_->{type} eq 'fsop_done' } @$ev2),
        'the second op completes after a reconnect');
    is(scalar @$argvs, 2, 'exactly one reconnect');
    is($mgr->phase(), 'ready', 'phase ready again');
};

subtest 'manager: shutdown drops an in-flight fsop silently and stays inert' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr, undef, $argvs) =
        make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/newdir'), 'accepted');
    is(pump_until($mgr, 20, 'ready', 'failed', 'cancelled'), 'ready',
        'connected');
    $mgr->pump;    # the precheck ls goes out
    $mgr->shutdown;
    is($mgr->phase(), 'finished', 'phase finished');
    my @ev = @{ $mgr->drain_events };
    ok(!(grep { $_->{type} =~ /\Afsop_/ } @ev),
        'no fsop_done/fsop_failed after shutdown (dropped silently)');
    is($fs->{hard_close_calls} + 0, 1, 'hard_close exactly once');
    # inert afterwards: fs_op refused with manager_shutdown
    is($mgr->fs_op(op => 'mkdir', path => '/remote/base/other'), 0,
        'fsop after shutdown refused');
    ok((grep { $_->{type} eq 'error' && $_->{code} eq 'manager_shutdown' }
        @{ $mgr->drain_events }), 'manager_shutdown error event');
    is($mgr->fs_op(op => 'chmod', path => '/remote/base'), 0,
        'a bad op after shutdown is refused too');
    is_deeply([ event_codes('error', @{ $mgr->drain_events }) ],
        [ 'manager_shutdown' ],
        'refusal order: shutdown beats bad_op');
    my $sends_before = scalar @{ $fs->{sends} };
    $mgr->pump;
    is(scalar @{ $fs->{sends} }, $sends_before, 'pump after shutdown is a no-op');
};

subtest 'manager: enqueue during an fsop waits for the operation (event order)' => sub {
    my $fs = FakeSession->new(
        model  => { %REMOTE_MODEL },
        script => auth_script(),
    );
    my ($mgr) = make_transfer(fs => $fs, auth => mgr_auth(password => $SECRET));
    ok($mgr->fs_op(op => 'mkdir', path => '/remote/base/newdir'), 'accepted');
    ok($mgr->enqueue(direction => 'upload', remote_base => '/remote/base',
                     local_root => $MGR_TREE),
        'enqueue during the fsop is queued normally');
    my $ev = pump_until_event($mgr, 'request_start', 40);
    is(scalar(grep { $_->{type} eq 'fsop_done' } @$ev), 1, 'one fsop_done');
    is(scalar(grep { $_->{type} eq 'request_start' } @$ev), 1,
        'one request_start');
    my @order = map { $_->{type} } @$ev;
    my ($fd_at) = grep { $order[$_] eq 'fsop_done' }      0 .. $#order;
    my ($rs_at) = grep { $order[$_] eq 'request_start' }  0 .. $#order;
    ok(defined $fd_at && defined $rs_at, 'both events collected');
    ok($fd_at < $rs_at,
        'fsop_done comes before request_start (the session is sequential)');
};

done_testing();