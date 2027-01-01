package PACUtils;

###############################################################################
# This file is part of AsbruX Connection Manager
#
# Copyright (C) 2026 Artem Naumov <simper@outlook.com>
# Copyright (C) 2017-2022 Ásbrú Connection Manager team (https://asbru-cm.net)
# Copyright (C) 2010-2016 David Torrejón Vaquerizas
# Copyright (C) 2025 Anton Isaiev totoshko88@gmail.com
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
use utf8;
binmode STDOUT,':utf8';
binmode STDERR,':utf8';

$|++;

###################################################################
# Import Modules

# Standard
use strict;
use warnings;

use FindBin qw ($RealBin $Bin $Script);
use File::Basename;
use POSIX qw (strftime setlocale LC_ALL EINTR WNOHANG);
use PACConfigData qw(clone_data serialize_data deserialize_data);
use Storable qw (freeze thaw dclone);
use PACCryptoCompat;
use PACCryptStore;
use PACCompat;
use PACSafe qw(log_relpath_clean);
use Socket qw(:all);
use PACNetworking qw(ping_host resolve_hostname is_ipv4 is_ipv6);
use Sys::Hostname;
use Net::ARP;
use Net::Ping;
use YAML::XS;
use Encode;
use DynaLoader; # Required for PACTerminal and PACShell modules
use File::Path qw(remove_tree);
use Cwd qw(getcwd);
use IPC::Open3;
use Symbol 'gensym';
use IO::Select;
use Time::HiRes ();
use Text::ParseWords qw(shellwords);

# GTK
use Gtk3 '-init';

# Try to load Gtk3::Gdk; if unavailable, set up via introspection as a fallback
our $GDK_AVAILABLE = 0;
BEGIN {
    eval {
        require Gtk3::Gdk; Gtk3::Gdk->import();
        $GDK_AVAILABLE = 1;
        1;
    } or do {
        eval {
            require Glib::Object::Introspection;
            Glib::Object::Introspection->setup(
                basename => 'Gdk',    version => '3.0', package => 'Gtk3::Gdk'
            );
            Glib::Object::Introspection->setup(
                basename => 'GdkPixbuf', version => '2.0', package => 'Gtk3::Gdk'
            );
            $GDK_AVAILABLE = 1;
            1;
        } or do {
            warn "WARN: Gtk3::Gdk not available; image features limited\n" if $ENV{ASBRU_DEBUG};
        };
    };
}

# Wnck (window navigator) optional binding for X11 window enumeration
our $WNCK_AVAILABLE = 0;
BEGIN {
    eval {
        require Wnck; Wnck->import();
        $WNCK_AVAILABLE = 1;
        1;
    } or do {
        # Try bundled introspection shim
        my $shim = "$RealBin/lib/ex/Wnck.pm";
        if (-f $shim) {
            eval { require $shim; $WNCK_AVAILABLE = 1; 1 } or do {
                warn "WARN: Failed to load Wnck shim: $@\n" if $ENV{ASBRU_DEBUG};
            };
        } else {
            warn "WARN: Wnck not available; window enumeration disabled\n" if $ENV{ASBRU_DEBUG};
        }
    };
}

# Module's functions/variables to export
use vars qw($VERSION @ISA @EXPORT @EXPORT_OK);
###################################################################
# Safe execution helpers (no-shell)

my %_WHICH_CACHE;

sub _currentUsername {
    my $user = $ENV{'USER'} || $ENV{'LOGNAME'} || $ENV{'USERNAME'};
    if (!$user) {
        my ($name) = getpwuid($<);
        $user = $name if defined $name;
    }
    return $user // '';
}

sub which_cached {
    my $bin = shift // return undef;
    return $_WHICH_CACHE{$bin} if exists $_WHICH_CACHE{$bin};

    # Prefer File::Which if available, otherwise search PATH
    my $found;
    eval {
        require File::Which;
        $found = File::Which::which($bin);
        1;
    } or do {
        foreach my $dir (split(/:/, $ENV{PATH} // '')) {
            my $p = "$dir/$bin";
            if (-x $p) { $found = $p; last; }
        }
    };
    $_WHICH_CACHE{$bin} = $found // '';
    return $_WHICH_CACHE{$bin};
}

# Per-stream output cap for run_cmd(). Reading NEVER stops at the cap (the
# child must stay drainable or it would block on a full pipe and the timeout
# could not save us) - only appending does. Below-cap results are
# byte-identical to the old slurp implementation.
our $_RUN_CMD_MAX_BYTES = 10 * 1024 * 1024;
# Grace period between SIGTERM and SIGKILL when a run_cmd() timeout fires.
our $_RUN_CMD_KILL_GRACE = 2;

sub run_cmd {
    # List-form execution with CONCURRENT stdout/stderr draining, an optional
    # timeout and a per-stream output cap; supports optional stdin => string.
    #
    # Options (hash or flat list): argv (arrayref, required), cwd, env
    # (hashref; default _external_env_hash()), stdin (string), timeout
    # (seconds, >0 enables; 0/undef/negative/garbage = unlimited),
    # preserve_app_env.
    #
    # Returns ($out, $err, $code). $code contract:
    #   0..255   child exit status
    #   124      the timeout fired (child was SIGTERM'd/SIGKILL'd)
    #   127      execution failed (open3 died / empty argv)
    #   128+N    child died from signal N (was 0 before - a latent bug)
    #   255      waitpid failed (child vanished)
    # On timeout/truncation a note is appended to $err. The default stays
    # "no timeout": long-lived callers (ssh -f tunnels, interactive
    # sessions) must not be cut.
    my %opt = @_ == 1 && ref($_[0]) eq 'HASH' ? %{$_[0]} : @_;
    my $argv  = $opt{argv} // [];
    my $cwd   = $opt{cwd};
    # Use a sanitized environment by default for external commands so we don't leak
    # AppImage LD_LIBRARY_PATH (prevents libreadline "no version information" spam from host shells)
    my $envp  = exists $opt{env} ? $opt{env} : _external_env_hash();
    my $stdin = defined $opt{stdin} ? $opt{stdin} : undef;
    # timeout > 0 enables it; anything else stays unlimited so long-lived
    # callers (ssh -f tunnels, interactive sessions) are never cut.
    my $timeout = $opt{timeout};
    # Check the string form FIRST: a numeric comparison on garbage ('abc')
    # would emit an "Argument ... isn't numeric" warning into the GUI's
    # STDERR before the regex could reject it.
    $timeout = (!defined $timeout || "$timeout" !~ /\A\s*\d+(?:\.\d+)?\s*\z/
                || $timeout <= 0) ? 0 : $timeout + 0;
    my ($out, $err) = ('','');
    my $pid;

    my $old_cwd;
    if ($cwd) { $old_cwd = Cwd::getcwd(); chdir $cwd; }

    # State that outlives the eval block (cleanup, code computation, notes).
    my $ran = 0;
    my ($w, $r);
    my ($timed_out, $term_sent, $kill_sent) = (0, 0, 0);
    my $kill_at = 0;
    my ($trunc_out, $trunc_err) = (0, 0);
    my $child_reaped = 0;
    my $raw_status;

    # The child environment is built in a localized copy of %ENV: modifications
    # must not leak into the GUI process (a one-way PATH/LD_LIBRARY_PATH change
    # used to break later connection launches in the same process).
    my $err_fh = gensym;
    {
        local %ENV = %ENV;
        if ($envp && %$envp) {
            # Start from current env, but scrub noisy libs unless explicitly provided
            foreach my $k (keys %$envp) { $ENV{$k} = $envp->{$k}; }
        }
        # Ensure host shell and helpers don't inherit our AppImage library paths by default
        delete $ENV{LD_LIBRARY_PATH} unless ($opt{preserve_app_env});
        if (!exists $envp->{GTK_PATH}) { delete $ENV{GTK_PATH}; }
        if (!exists $envp->{GDK_PIXBUF_MODULE_FILE}) { delete $ENV{GDK_PIXBUF_MODULE_FILE}; }
        if (!exists $envp->{GTK_IM_MODULE}) { delete $ENV{GTK_IM_MODULE}; }
        if (!exists $envp->{GTK_IM_MODULE_FILE}) { delete $ENV{GTK_IM_MODULE_FILE}; }
        if (!exists $envp->{PANGO_LIBDIR}) { delete $ENV{PANGO_LIBDIR}; }
        # Force a sane host PATH unless the caller supplied one
        if (!exists $envp->{PATH}) { $ENV{PATH} = '/usr/bin:/bin'; }

        $w = gensym;
        $r = gensym;

        # Append one chunk to $out/$err under the per-stream cap. Reading
        # NEVER stops at the cap - the child must stay drainable or it would
        # block on a full pipe and the timeout could not save us.
        my $drain = sub {
            my ($fh, $is_out) = @_;
            my $n = sysread($fh, my $buf, 65536);
            if (!defined $n) {
                # EINTR: retry next iteration; any other error: drop the fd
                return 'retry' if (($! + 0) == EINTR);
                return 'drop';
            }
            return 'eof' if $n == 0;
            my $cap = $_RUN_CMD_MAX_BYTES;
            if ($is_out) {
                my $room = $cap - length($out);
                if ($room > 0) {
                    if (length($buf) > $room) {
                        $out .= substr($buf, 0, $room);
                        $trunc_out = 1;
                    } else {
                        $out .= $buf;
                    }
                } else {
                    $trunc_out = 1;
                }
            } else {
                my $room = $cap - length($err);
                if ($room > 0) {
                    if (length($buf) > $room) {
                        $err .= substr($buf, 0, $room);
                        $trunc_err = 1;
                    } else {
                        $err .= $buf;
                    }
                } else {
                    $trunc_err = 1;
                }
            }
            return 'ok';
        };

        my $ok = eval {
            $pid = open3($w, $r, $err_fh, @$argv);
            # After the fork: a child that closed its stdin must not be able
            # to kill the GUI process with the default SIGPIPE disposition.
            local $SIG{PIPE} = 'IGNORE';
            binmode($w, ':raw');
            binmode($r, ':raw');
            binmode($err_fh, ':raw');

            my $sel_r = IO::Select->new($r, $err_fh);
            my $sel_w;
            my $stdin_done = 1;
            my $stdin_pos = 0;
            if (defined $stdin && length($stdin)) {
                $sel_w = IO::Select->new($w);
                $stdin_done = 0;
            } else {
                close $w;    # undef/empty stdin: child sees EOF (old behaviour)
            }
            my ($r_done, $err_done) = (0, 0);
            my $t0 = Time::HiRes::time();
            my $timeout_at = $timeout ? $t0 + $timeout : 0;

            while (!$child_reaped) {
                my $now = Time::HiRes::time();

                # --- timeout escalation: TERM, grace, then KILL ---
                if ($timeout_at && !$term_sent && $now >= $timeout_at) {
                    kill 'TERM', $pid;
                    $term_sent = 1;
                    $timed_out = 1;
                    $kill_at = $now + $_RUN_CMD_KILL_GRACE;
                }
                if ($term_sent && !$kill_sent && $kill_at && $now >= $kill_at) {
                    kill 'KILL', $pid;
                    $kill_sent = 1;
                }

                # --- stdin progress: greedy non-blocking chunked writes ---
                if (!$stdin_done) {
                    while (!$stdin_done && $sel_w->can_write(0)) {
                        my $n = syswrite($w, $stdin, 65536, $stdin_pos);
                        if (defined $n && $n > 0) {
                            $stdin_pos += $n;
                            if ($stdin_pos >= length($stdin)) {
                                close $w;
                                $sel_w->remove($w);
                                $stdin_done = 1;
                            }
                        } elsif (($! + 0) == EINTR) {
                            # Interrupted by a signal: keep the payload and
                            # retry on the next iteration (the read path does
                            # the same); only a real error ends stdin.
                            next;
                        } else {
                            # EPIPE (child gone) or write error: give up on stdin
                            close $w;
                            $sel_w->remove($w);
                            $stdin_done = 1;
                        }
                    }
                }

                # --- reap ---
                if ($timeout_at) {
                    # Timeout active: try to reap opportunistically EVERY
                    # iteration. The direct child may die (TERM/KILL) while
                    # a grandchild keeps the pipes open - waiting for pipe
                    # EOF before reaping would hang exactly the case the
                    # timeout is meant to rescue. Whatever is still buffered
                    # is drained by the orphan phase below.
                    my $reaped = waitpid($pid, WNOHANG);
                    if ($reaped == $pid || $reaped == -1) {
                        $raw_status = ($reaped == -1) ? -1 : $?;
                        $child_reaped = 1;
                        last;
                    }
                } elsif ($r_done && $err_done && $stdin_done) {
                    # Default semantics: blocking reap once the child closed
                    # everything it holds - exactly like the old
                    # slurp-then-waitpid implementation.
                    my $reaped = waitpid($pid, 0);
                    $raw_status = ($reaped == -1) ? -1 : $?;
                    $child_reaped = 1;
                    last;
                }

                # --- wait for events ---
                my @ready;
                if ($r_done && $err_done) {
                    # Pipes closed, child/stdin still pending: brief poll.
                    Time::HiRes::usleep(20000);
                } elsif (!$stdin_done) {
                    # stdin pending: wait for the child to drain the stdin
                    # pipe (write-driven) so neither side starves; IO::Select
                    # cannot multiplex reads and writes in one call. The read
                    # fds are polled once per iteration.
                    my $wwait = 0.1;
                    if ($timeout_at) {
                        my $next = $timeout_at;
                        $next = $kill_at if $kill_at && $kill_at < $next;
                        my $rem = $next - Time::HiRes::time();
                        $wwait = $rem > 0.01 ? ($rem < 0.1 ? $rem : 0.1) : 0.01;
                    }
                    $sel_w->can_write($wwait);
                    @ready = $sel_r->can_read(0);
                } else {
                    my $wait;
                    if ($timeout_at) {
                        my $next = $timeout_at;
                        $next = $kill_at if $kill_at && $kill_at < $next;
                        $wait = $next - Time::HiRes::time();
                        $wait = 0.01 if $wait < 0.01;
                    }
                    @ready = $sel_r->can_read($wait);
                }

                foreach my $fh (@ready) {
                    my $is_out = ($fh == $r);
                    my $res = $drain->($fh, $is_out);
                    if ($res ne 'ok' && $res ne 'retry') {
                        if ($is_out) {
                            $r_done = 1;
                            close $r;
                        } else {
                            $err_done = 1;
                            close $err_fh;
                        }
                        $sel_r->remove($fh);
                    }
                }
            }

            # Best-effort orphan cleanup: a KILLed direct child may leave
            # grandchildren holding the pipes. Drain whatever is still
            # buffered for a short grace, then close everything.
            if (!$r_done || !$err_done) {
                my $orphan_until = Time::HiRes::time() + 0.25;
                while ((!$r_done || !$err_done)
                       && Time::HiRes::time() < $orphan_until) {
                    my @ready = $sel_r->can_read(0.05);
                    foreach my $fh (@ready) {
                        my $is_out = ($fh == $r);
                        my $res = $drain->($fh, $is_out);
                        if ($res ne 'ok' && $res ne 'retry') {
                            if ($is_out) { $r_done = 1; close $r; }
                            else         { $err_done = 1; close $err_fh; }
                            # Mirror the main loop: a closed fd must leave
                            # the select set, or the next can_read() runs
                            # select() on a bad descriptor (EBADF) - which
                            # IO::Select turns into an empty result, silently
                            # ending the orphan drain and losing buffered
                            # data from the surviving stream.
                            $sel_r->remove($fh);
                        }
                    }
                }
            }
            close $r      unless $r_done;
            close $err_fh unless $err_done;
            close $w      unless $stdin_done;
            $ran = 1;
            1;
        };
        if (!$ok) {
            $err ||= "Failed to execute: $@";
            # Unexpected death (e.g. an external alarm): no orphans, no leaks.
            if (defined $pid && !$child_reaped) {
                kill 'KILL', $pid;
                # The child may not have become a zombie yet; give SIGKILL a
                # brief moment to land so we do not leave a zombie behind.
                for (1 .. 20) {
                    last if waitpid($pid, WNOHANG) != 0;
                    Time::HiRes::usleep(5000);
                }
            }
            # open3 may have died before opening the handles: fileno() is
            # undef for unopened ones, and close() would warn on them.
            close $w      if defined fileno($w);
            close $r      if defined fileno($r);
            close $err_fh if defined fileno($err_fh);
        }
    }

    if ($cwd) { chdir $old_cwd if defined $old_cwd; }

    my $code;
    if (!$ran || !defined $pid || !defined $raw_status) {
        $code = 127;
    } elsif ($raw_status == -1) {
        $code = 255;    # waitpid failed: child vanished, status unknown
    } elsif ($timed_out) {
        $code = 124;
    } elsif ($raw_status & 127) {
        $code = 128 + ($raw_status & 127);
    } else {
        $code = $raw_status >> 8;
    }
    my $notes = '';
    if ($timed_out) {
        $notes = "run_cmd: timeout after ${timeout}s, sent SIGTERM";
        $notes .= ", then SIGKILL after ${_RUN_CMD_KILL_GRACE}s grace" if $kill_sent;
        $notes .= "\n";
    }
    $notes .= "run_cmd: output truncated after $_RUN_CMD_MAX_BYTES bytes\n" if $trunc_out;
    $notes .= "run_cmd: stderr truncated after $_RUN_CMD_MAX_BYTES bytes\n" if $trunc_err;
    if ($notes ne '') {
        # Keep the notes on their own line when the child's stderr did not
        # end with a newline.
        $err .= "\n" if ($err ne '' && $err !~ /\n\z/);
        $err .= $notes;
    }
    return ($out, $err, $code);
}

# Cached major version of the installed xfreerdp client (2, 3, or 0 when unavailable).
# FreeRDP 3 renamed/removed several command-line switches that FreeRDP 2 accepted.
our $_XFREERDP_MAJOR;
sub xfreerdp_major_version {
    return $_XFREERDP_MAJOR if defined $_XFREERDP_MAJOR;

    my $bin = which_cached('xfreerdp');
    if (!$bin) {
        $_XFREERDP_MAJOR = 0;
        return 0;
    }

    my ($out) = run_cmd({ argv => [$bin, '/version'] });
    my $major = 0;
    if (defined $out && $out =~ /\bversion\s+(\d+)\./i) {
        $major = $1 + 0;
    }
    $_XFREERDP_MAJOR = $major;
    return $major;
}

# Rewrite FreeRDP 2.x/3.x switches into the syntax of the installed client.
# Returns the input unchanged when no client is detected.
sub xfreerdp_modernize_options {
    my $opts = shift // return '';

    my $major = xfreerdp_major_version();
    if ($major < 2) {
        $opts =~ s/^\s+|\s+$//g;
        return $opts;
    }

    if ($major >= 3) {
        $opts =~ s{(?<![\w/])/cert-ignore(?![\w-])}{/cert:ignore}g;
        # FreeRDP 3 dropped the fast-path toggle entirely; just remove the legacy flag
        $opts =~ s{(?<![\w/])-fast-path(?![\w-])}{}g;
        $opts =~ s{(?<![\w/])-sec-rdp(?![\w-])}{/sec:rdp:off}g;
        $opts =~ s{(?<![\w/])-sec-tls(?![\w-])}{/sec:tls:off}g;
        $opts =~ s{(?<![\w/])-sec-nla(?![\w-])}{/sec:nla:off}g;
        $opts =~ s{/tls-seclevel:}{/tls:seclevel:}g;
    } else {
        # Configuration saved on a FreeRDP 3 system, launched with FreeRDP 2
        $opts =~ s{(?<![\w/])/cert:ignore(?![\w-])}{/cert-ignore}g;
        $opts =~ s{(?<![\w/])/sec:rdp:off(?![\w-])}{-sec-rdp}g;
        $opts =~ s{(?<![\w/])/sec:tls:off(?![\w-])}{-sec-tls}g;
        $opts =~ s{(?<![\w/])/sec:nla:off(?![\w-])}{-sec-nla}g;
        $opts =~ s{/tls:seclevel:}{/tls-seclevel:}g;
    }

    $opts =~ s/\s+/ /g;
    $opts =~ s/^\s+|\s+$//g;

    return $opts;
}

# Sanitize xfreerdp options: keep only the token syntax xfreerdp documents.
#
# `xfreerdp --help` defines exactly three token forms:
#   /option[:value]   option or flag   (/flag enables it)
#   +toggle           enable a toggle
#   -toggle           disable a toggle (long names only, e.g. -sec-nla)
#
# Single-character dash flags (-x, -a 24, -g 1280x800, -T "title", ...) are
# rdesktop syntax. FreeRDP 2.x accepts only some of them through a deprecated
# compatibility layer, and that layer breaks the whole command line as soon as
# it also contains /parent-window: and /size: (asbru_conn always adds those
# when embedding); FreeRDP 3 removed the layer entirely. '--...' tokens are
# rejected too ("Invalid sigil"), and bare tokens without a sigil are not
# options at all. Dropping all of them (plus the value that follows a removed
# flag) keeps the generated command parseable on every FreeRDP version.
#
# Limitations: concatenated short forms (-xl) and unbalanced quotes are not
# handled; does NOT shell-escape, it only filters option syntax.
# Returns the cleaned options string.
sub xfreerdp_sanitize_options {
    my ($opts, %args) = @_;
    return '' unless defined $opts && $opts ne '';

    # /size: is dropped only when embedding: asbru_conn appends its own
    # /parent-window:/size: pair in that case and a duplicate /size: coming
    # from the profile would override the embedded window geometry.
    my $strip_size = $args{strip_size} // 0;

    # Tokenize, keeping quoted strings intact (/drive:share,"path with space")
    my @tokens = ($opts =~ /(?:[^\s"']+|"[^"]*"|'[^']*')+/g);

    my @out;
    my $skip_next = 0;

    for (my $i = 0; $i < @tokens; $i++) {
        my $token = $tokens[$i];

        # Value of a previously dropped flag
        if ($skip_next) {
            $skip_next = 0;
            next;
        }

        # Drop /size: when embedding (asbru_conn adds its own)
        next if $strip_size && $token =~ m{^/size:};

        # Drop '--...' tokens: xfreerdp rejects them ("Invalid sigil").
        # Checked before the single-char rule below so a bare '--' does not
        # match it and eat the following token as a value.
        next if $token =~ /^--/;

        # Drop rdesktop-style single-character dash flags (-x, -5, -P, ...)
        # together with the value that follows them (-a 24, -g 1280x800, ...).
        # A value is any token not starting with a '-', '/' or '+' sigil, so
        # '+clipboard' after a dropped flag survives.
        if ($token eq '-' || $token =~ /^-.$/) {
            if ($i + 1 < @tokens && $tokens[$i + 1] !~ m{^[-/+]}) {
                $skip_next = 1;
            }
            next;
        }

        # Keep only the documented token forms (/option[:value], +toggle,
        # -long-toggle). Anything else is a bare leftover - the second word of
        # an unquoted '-T My Title', the value of a dropped '--compression on',
        # ... - and would fail xfreerdp with "Unexpected keyword", so it is
        # dropped instead of passed through.
        # Residual risks of this syntax-only rule (no per-flag arity table):
        # concatenated short forms (-xl, -a24) look like long toggles and are
        # kept, and a value starting with '/', '+' or '-' after a dropped flag
        # (e.g. '-T /tmp/title') is kept as if it were an option.
        next unless $token =~ m{^(?:/|\+|-[A-Za-z])};
        push @out, $token;
    }

    my $result = join(' ', @out);
    $result =~ s/^\s+|\s+$//g;

    return $result;
}

# Return the VNC viewer flavour from its `--help` output.
sub vncviewer_flavor {
    my $help = shift // '';
    return 'TigerVNC' if $help =~ /TigerVNC/i;
    return 'RealVNC'  if $help =~ /RealVNC/i;
    return 'TightVNC';
}

# TightVNC levels are 0..9; the GUI sliders still allow larger values.
sub _vnc_level {
    my ($value, $default) = @_;
    return $default unless defined $value && $value =~ /^\d+$/;
    return $value < 0 ? 0 : $value > 9 ? 9 : $value;
}

sub _vnc_flag {
    my $value = shift;
    return 1 if !defined $value || $value eq '';
    return $value =~ /^(?:0|false|off|no)$/i ? 0 : 1;
}

# TigerVNC rejects TightVNC-only switches such as '-quality' with
# "Unrecognized option". Translate the options saved by older profiles at
# launch instead of rewriting the stored connection. TigerVNC parameter names
# are case-insensitive and accept both '-Name value' and '-Name=value'.
sub vncviewer_modernize_options {
    my $opts = shift // '';
    return '' if $opts eq '';

    my @tokens = shellwords($opts);
    my @out;
    while (defined(my $token = shift @tokens)) {
        my ($name, $inline) = $token =~ /^--?([A-Za-z][\w-]*)(?:=(.*))?$/;
        if (!defined $name) {
            push @out, $token;
            next;
        }
        $name = lc $name;

        # Value is either inline ('-name=value') or the next word; never swallow
        # the following option.
        my $take = sub {
            return $inline if defined $inline;
            return undef if !@tokens || $tokens[0] =~ /^-/;
            return shift @tokens;
        };

        if ($name eq 'fullscreen') {
            push @out, '-FullScreen=' . _vnc_flag($take->());
        } elsif ($name eq 'listen') {
            push @out, '-listen=' . _vnc_flag($take->());
        } elsif ($name eq 'viewonly') {
            push @out, '-ViewOnly=' . _vnc_flag($take->());
        } elsif ($name eq 'autopass') {
            # TigerVNC gets the password through -PasswordFile (set by AsbruX-CM).
        } elsif ($name eq 'quality') {
            my $value = $take->();
            push @out, '-QualityLevel=' . _vnc_level($value, 8)
                if defined $value && $value ne '';
        } elsif ($name eq 'compresslevel') {
            my $value = $take->();
            push @out, '-CompressLevel=' . _vnc_level($value, 2)
                if defined $value && $value ne '';
        } elsif ($name eq 'depth') {
            my $value = $take->();
            next if !defined $value || $value eq '' || $value =~ /^default$/i;
            push @out, ($value =~ /^\d+$/ && $value >= 24) ? '-FullColor=1' : '-FullColor=0';
        } elsif ($name eq 'encodings') {
            my $value = $take->() // '';
            my $encoding = '';
            for my $candidate (qw(Tight ZRLE Hextile Raw)) {
                if ($value =~ /\b\Q$candidate\E\b/i) { $encoding = $candidate; last; }
            }
            push @out, "-PreferredEncoding=$encoding" if $encoding ne '';
        } else {
            push @out, $token;
        }
    }

    return join(' ', @out);
}

sub _external_env_hash {
    # Convert ASBRU_ENV_FOR_EXTERNAL string (KEY='VAL' ...) to hash, best-effort
    my $s = $ENV{ASBRU_ENV_FOR_EXTERNAL} // '';
    my %h;
    while ($s =~ /(\w+)=\'([^\']*)\'/g) { $h{$1} = $2; }
    return \%h;
}

sub open_url {
    my $url = shift // return 0;
    return 0 unless $url =~ m{^https?://[\w\-\./%#\?=&:]+$}i;
    my $xdg = which_cached('xdg-open') || '/usr/bin/xdg-open';
    my $env = _external_env_hash();
    my (undef, $err, $code) = run_cmd({ argv => [$xdg, $url], env => $env });
    return $code == 0;
}

sub open_path {
    my $path = shift // return 0;
    return 0 unless -e $path;
    my $xdg = which_cached('xdg-open') || '/usr/bin/xdg-open';
    my $env = _external_env_hash();
    my (undef, $err, $code) = run_cmd({ argv => [$xdg, $path], env => $env });
    return $code == 0;
}

sub remove_tmp_dirs {
    my $base = shift // return 0;
    my @dirs = @_ ? @_ : ('sockets','tmp');
    foreach my $d (@dirs) {
        my $p = "$base/$d";
        next unless -d $p;
        eval { remove_tree($p, { error => \my $err, keep_root => 1 }); 1 } or do { warn "Failed to clean $p: $@" if $ENV{ASBRU_DEBUG}; };
    }
    return 1;
}

require Exporter;
@ISA        = qw(Exporter);
@EXPORT     = qw(
    _
    __
    _t
    _importWarningText
    _gladeBuilder
    _screenshot
    _scale
    _pixBufFromFile
    _getMethods
    _registerPACIcons
    _sortTreeData
    _menuFavouriteConnections
    _menuAvailableConnections
    _menuClusterConnections
    _wEnterValue
    _wAddRenameNode
    _wPopUpMenu
    _wConfirm
    _wMessage
    _wProgress
    _wYesNoCancel
    _wSetPACPassword
    _wPrePostEntry
    _wExecEntry
    _cfgCheckMigrationV3
    _cfgSanityCheck
    _syncAutoDescription
    _cfgGetTmpSessions
    _cfgAddSessions
    _updateSSHToIPv6
    _cipherCFG
    _decipherCFG
    _decipherDefaults
    _substCFG
    _parseBulkCondition
    _bulkConditionMatches
    _subst
    _wakeOnLan
    _deleteOldestSessionLog
    _sessionLogPath
    _replaceBadChars
    _removeEscapeSeqs
    _purgeUnusedOrMissingScreenshots
    _purgeUnusedScreenshots
    _purgeMissingScreenshots
    _splash
    _getXWindowsList
    _checkREADME
    _getEncodings
    _makeDesktopFile
    _updateWidgetColor
    _getSelectedRows
    _vteFeed
    _vteFeedChild
    _vteFeedChildBinary
    _createBanner
    _copyPass
    _appName
    _setWindowPaintable
    _setDefaultRGBA
    _currentUsername
); # Functions/variables to export

@EXPORT_OK  = qw();

# END: Import Modules
###################################################################

###################################################################
# Define GLOBAL CLASS variables

our $APPNAME = 'AsbruX Connection Manager';
our $APPVERSION = '1.0.2';
our $DEBUG_LEVEL = 1;
our $ARCH = '';
my ($ARCH_TMP, $_ae, $_ac) = run_cmd({ argv => ['/bin/uname','-m'], env => _external_env_hash() });
if ($ARCH_TMP =~ /x86_64/gio) {
    $ARCH = 64;
} elsif ($ARCH_TMP =~ /ppc64/gio) {
    $ARCH = 'PPC64';
} elsif ($ARCH_TMP =~ /armv7l/gio) {
    $ARCH = 'ARMV7L';
} elsif ($ARCH_TMP =~ /arm/gio) {
    $ARCH = 'ARM';
} else {
    $ARCH = 32;
}
my $RES_DIR = "$RealBin/res";
my $THEME_DIR = "$RES_DIR/themes/default";
# Bright with-text mark for the _wEnterValue "show the splash image"
# legacy contract; the splash screen itself picks per-palette via
# _logoFile().
my $SPLASH_IMG = "$RES_DIR/asbru-logo-text-400.png";
my $CFG_DIR = $ENV{"ASBRU_CFG"};
my $CFG_FILE = "$CFG_DIR/asbru.yml";
my $R_CFG_FILE = $PACMain::R_CFG_FILE;
# Modern cryptographic system - AI-assisted modernization 2024
my $CIPHER = PACCryptoCompat->new(-key => 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)', -migration => 1) or die "ERROR: Failed to initialize crypto system";
# Legacy salt constant for compatibility
my $SALT = '12345678';

my %WINDOWSPLASH;
my %WINDOWPROGRESS;
my $WIDGET_POPUP;
my ($R,$G,$B,$A);

our @DONATORS_LIST = (
    'Angelo Maria Lambiasi',
    'TWEB Inc',
    'Jeff Bakst',
    'Sebastian Treu',
    "Brian's Consultant Services",
    'Cheah CH',
    'Joseph Whipple',
    'Felix Brack',
    'Kalmykov Alexander',
    'Paul Verreth',
    'Iftimie Catalin Panaite',
    'Andre Geißler',
    'Arend de Boer',
    'Taylor Finklea',
    'Egbert Gerber',
    'Гусаров Андрей',
    'Carlos Bragatto',
    'Nicklas Börjesson',
    'Peter Taylor',
    'Javier Martin Garcia-Asenjo',
    'Helmut Kleinhans',
    'Richard Kozel',
    'Timo Büttner',
    'Max Maskevich',
    '1one - 18mind',
    'von Karman Institute',
    'Julian Thomas Bourne',
    'iPERFEX',
    'Joaquín Ferrero San Pedro',
    'Yan Lebedev ',
    'Florian Jerusalem',
    'Brendan Bell',
    'Microflow Software SA De CB',
    'Giuseppe Massimiani',
    'Рукавков Никита',
    'Miguel Rodriguez Vazquez',
    'Voronkov Vladislav',
    'Murathan Bostanci',
    'Adrian King',
    'Sebastian Treu',
    'Voronkov Vladislav',
    'Dejan Korent',
    'Diego Vasquez',
    'Christoph Korn',
    'Victor Demonchy',
    'Ilir Pruthi',
    'Robson Ramaldes',
    'justine cattiaux',
    'Ralph Hübner',
    'Kalin Ivanov',
    'Nikolay Penev',
    'panagiotis palias',
    'Lomakova Anastasia',
    'Andre M Saunite',
    'Jason Cyr',
    'Andreas Diesner',
    'Liam Ward',
    'Andrei Padshyvalau',
    'Gaston Martini',
    'Host Revenda Ltda',
    'Otto Schakenbos',
    'Fernando Moreira',
    'Don Jacobs'
);
our @PACDESKTOP = (
    '[Desktop Entry]',
    'Name=AsbruX Connection Manager',
    'Comment=A user interface that helps organizing remote terminal sessions and automating repetitive tasks',
    'Terminal=false',
    'Icon=asbrux-cm',
    'Type=Application',
    'Exec=env GDK_BACKEND=x11 /usr/bin/asbrux-cm --no-splash',
    'StartupNotify=false',
    'Name[en_US]=AsbruX Connection Manager',
    'Comment[en_US]=A user interface that helps organizing remote terminal sessions and automating repetitive tasks',
    'Categories=Applications;Network;',
    'X-GNOME-Autostart-enabled=true',
);

# Default configuration on application first startup
our $DEFAULT_COMMAND_PROMPT = '(([#%:>~\$\] ])(?!\g{-1})){3,4}|(\w[@\/]\w|sftp).*?[#%>~\$\]]|([\w\-\.]+)[%>\$\]]( |\033)|^[#%\$>\:\]~] *$';
our $DEFAULT_USERNAME_PROMPT = '([lL]ogin|[uU]suario|([uU]ser-?)*[nN]ame.*|[uU]ser)\s*:\s*$';
our $DEFAULT_PASSWORD_PROMPT = '([pP]ass|[pP]ass[wW]or[dt](\s+for\s+|\w+@[\w\-\.]+)*|[cC]ontrase.a|Enter passphrase for key \'.+\')\s*:\s*$';
our $DEFAULT_HOSTKEYCHANGED_PROMPT = '^.+ontinue connecting \(([^/]+)\/([^/]+)(?:[^)]+)?\)\?\s*$';
our $DEFAULT_PRESSANYKEY_PROMPT = '.*(any key to continue|tecla para continuar).*';
our $DEFAULT_REMOTEHOSTCHANGED_PROMPT = '.*ffending .*key in (.+?)\:(\d+).*';

# Translations (gettext): the user interface follows the language of the
# environment AsbruX was started from (Perl reads it before the main script
# forces LANG for the child processes). Translations live in res/locale,
# compiled from po/*.po.
our $TEXT_DOMAIN = 'asbru-cm';
# Locale::gettext is optional: without it the interface stays in English.
our $LOCALE_DIR =
    -d "$RealBin/res/locale"      ? "$RealBin/res/locale" :
    -d "$RealBin/../res/locale"   ? "$RealBin/../res/locale" :
                                    '/usr/share/locale';
our $HAS_GETTEXT = eval { require Locale::gettext; 1 } // 0;
if ($HAS_GETTEXT) {
    Locale::gettext::bindtextdomain($TEXT_DOMAIN, $LOCALE_DIR);
    Locale::gettext::bind_textdomain_codeset($TEXT_DOMAIN, 'UTF-8');
    # Activate the selected UI locale now: asbru-cm overrides LANG for its
    # child processes, which would otherwise leave the interface in English.
    # Helper processes receive the original locale in ASBRU_UI_LANG.
    # LANGUAGE selects the message catalog, while setlocale() needs any real
    # non-C locale; fall back through common names if the exact one is not
    # generated on this machine.
    my $ui_locale = $ENV{'ASBRU_UI_LANG'} // '';
    my $selected = $ENV{'ASBRU_LANGUAGE'} // '';
    my @candidates;
    push(@candidates, $ui_locale) if $ui_locale ne '';
    push(@candidates, 'ru_RU.UTF-8', 'ru_RU.utf8') if $selected eq 'ru';
    push(@candidates, 'it_IT.UTF-8', 'it_IT.utf8') if $selected eq 'it';
    push(@candidates, 'en_US.UTF-8', 'en_US.utf8', 'ru_RU.UTF-8', 'ru_RU.utf8', 'C.UTF-8');
    my %seen;
    for my $loc (@candidates) {
        next if $loc eq '' || $seen{$loc}++;
        last if setlocale(LC_ALL, $loc);
    }
}

# Gtk3's '-init' calls setlocale(LC_ALL, '') and would reset the locale to the
# forced child LANG.  Helper processes that print user-facing messages call
# this again after Gtk3 is initialised.  Only LC_MESSAGES is changed, so
# command output (numbers, dates, ssh diagnostics) keeps the forced C locale.
sub init_message_locale {
    return 0 unless $HAS_GETTEXT;

    Locale::gettext::bindtextdomain($TEXT_DOMAIN, $LOCALE_DIR);
    Locale::gettext::bind_textdomain_codeset($TEXT_DOMAIN, 'UTF-8');

    my $ui_locale = $ENV{'ASBRU_UI_LANG'} // '';
    my $selected = $ENV{'ASBRU_LANGUAGE'} // '';
    # The selected language drives the catalog; the locale below only has to
    # be a real non-C UTF-8 locale for libintl to look the catalog up.
    if ($selected !~ /^(?:ru|it|en)$/ && $ui_locale =~ /^(ru|it|en)(?:[_.]|$)/i) {
        $selected = lc($1);
    }
    if ($selected =~ /^(?:ru|it|en)$/) {
        $ENV{'LANGUAGE'} = $selected;
    }

    my @candidates;
    push(@candidates, 'ru_RU.UTF-8', 'ru_RU.utf8') if $selected eq 'ru';
    push(@candidates, 'it_IT.UTF-8', 'it_IT.utf8') if $selected eq 'it';
    push(@candidates, $ui_locale) if $ui_locale ne '';
    push(@candidates, 'en_US.UTF-8', 'en_US.utf8',
                      'en_GB.UTF-8', 'en_GB.utf8',
                      'ru_RU.UTF-8', 'ru_RU.utf8',
                      'it_IT.UTF-8', 'it_IT.utf8',
                      'de_DE.UTF-8', 'fr_FR.UTF-8', 'es_ES.UTF-8');
    push(@candidates, 'C.UTF-8', 'C.utf8');

    my %seen;
    my $c_locale;
    for my $loc (@candidates) {
        next if !defined $loc || $loc eq '' || $seen{$loc}++;
        # libintl does not translate when LC_MESSAGES is the C locale, even
        # with LANGUAGE set, so keep C only as a last resort.
        if ($loc =~ /^(?:C|POSIX)(?:\.|$)/i) {
            $c_locale //= $loc;
            next;
        }
        return 1 if setlocale(POSIX::LC_MESSAGES(), $loc);
    }
    return 1 if defined $c_locale && setlocale(POSIX::LC_MESSAGES(), $c_locale);
    return 0;
}

# END: Define GLOBAL CLASS variables
###################################################################

######################################################
# START: Private functions definitions

sub _ {
    return shift->{_GLADE}->get_object(shift);
};

sub _t {
    my $str = shift // '';

    return $str if $str eq '' || !$HAS_GETTEXT;
    return decode('UTF-8', Locale::gettext::dgettext($TEXT_DOMAIN, encode('UTF-8', $str)));
};

# OQ-6 (owner decision 2026-12-29): PACImport warnings are coded entries
# ({ code, args }); this maps a code to its translated msgid and formats
# args into it.  Plain strings (defensive producers such as
# PACConfig::_parseImportFile's error fallback) pass through unchanged.
# One branch per code with a literal _t() msgid, so xgettext extracts every
# msgid and t/lib/test_import_warning_mapping.pl can pin the mapping; the
# args order matches the %s placeholder order of each msgid.
sub _importWarningText {
    my ($w) = @_;
    return $w unless (ref $w) eq 'HASH';
    my $code = $w->{code} // '';
    my @args = (ref($w->{args}) // '') eq 'ARRAY' ? @{ $w->{args} } : ();
    my $text;
    if    ($code eq 'cannot_read')                  { $text = _t('cannot read %s: %s'); }
    elsif ($code eq 'dir_open_failed')             { $text = _t('cannot open directory %s: %s'); }
    elsif ($code eq 'path_not_found')              { $text = _t('path not found: %s'); }
    elsif ($code eq 'file_too_large')              { $text = _t('file too large (>%s bytes): %s'); }
    elsif ($code eq 'putty_no_hostname')           { $text = _t("session '%s': no HostName, skipped"); }
    elsif ($code eq 'putty_unsupported_protocol')  { $text = _t("session '%s': unsupported protocol '%s', skipped"); }
    elsif ($code eq 'superputty_empty_name')       { $text = _t('session: empty name and SessionId, skipped'); }
    elsif ($code eq 'superputty_empty_host')       { $text = _t("session '%s': empty Host, skipped"); }
    elsif ($code eq 'superputty_unsupported_proto'){ $text = _t("session '%s': unsupported proto '%s', skipped"); }
    elsif ($code eq 'remmina_no_server')           { $text = _t("remmina file '%s': no server, skipped"); }
    elsif ($code eq 'remmina_unsupported_protocol'){ $text = _t("remmina file '%s': unsupported protocol '%s', skipped"); }
    elsif ($code eq 'port_missing_session')        { $text = _t("session '%s': no port, using protocol default %s"); }
    elsif ($code eq 'port_invalid_session')        { $text = _t("session '%s': port '%s', using protocol default %s"); }
    elsif ($code eq 'port_missing_remmina')        { $text = _t("remmina file '%s': no port, using protocol default %s"); }
    elsif ($code eq 'port_invalid_remmina')        { $text = _t("remmina file '%s': port '%s', using protocol default %s"); }
    else { return sprintf(_t('Unrecognized import warning: %s'), $code); }
    return sprintf($text, @args);
};

sub _gladeBuilder {
    my $file = shift;

    my $builder = Gtk3::Builder->new();
    $builder->set_translation_domain($TEXT_DOMAIN);
    $builder->add_from_file($file);

    return $builder;
};

sub __ {
    my $str = shift // '';

    $str =~ s/\&/&amp;/go;
    $str =~ s/\|/&#124;/go;
    $str =~ s/\'/&apos;/go;
    $str =~ s/\"/&quot;/go;
    $str =~ s/</&lt;/go;
    $str =~ s/>/&gt;/go;

    return $str;
};

sub __text {
    my $str = shift // '';

    while ($str =~ s/&amp;/\&/g) {}
    $str =~ s/&#124;/\|/go;
    $str =~ s/&apos;/\'/go;
    $str =~ s/&quot;/\"/go;
    $str =~ s/&lt;/</go;
    $str =~ s/&gt;/>/go;

    return $str;
};

# Palette decision shared by the splash screen and the about dialog.
# Priority: the internal asbru-dark theme paints window/dialog dark via
# its own CSS provider, overriding any GTK_THEME variant; then a
# GTK_THEME=Name:dark/:light override forces that variant regardless of
# the property (same priority and loose match as
# PACCompat::tree_dark_decision); finally the app-synced
# gtk-application-prefer-dark-theme decides.
sub _themeIsDark {
    my $cfg_theme = '';
    # FUNCS{_MAIN} holds the blessed PACMain object (ref() yields the
    # package name, not 'HASH'); the eval guards a malformed config.
    my $main = $PACMain::FUNCS{_MAIN};
    if (ref $main) {
        eval { $cfg_theme = $main->{_CFG}{'defaults'}{'theme'} // ''; 1; };
    }
    return 1 if $cfg_theme eq 'asbru-dark';
    my $gtk_env = $ENV{GTK_THEME} // '';
    if ($gtk_env ne '') {
        return 1 if $gtk_env =~ /dark/i;
        return 0 if $gtk_env =~ /light/i;
    }
    my $dark = 0;
    eval { my $s = Gtk3::Settings::get_default(); $dark = ($s && $s->get_property('gtk-application-prefer-dark-theme')) ? 1 : 0; 1; };
    return $dark;
}

# Logo file for a palette: the bright with-text mark on dark themes, the
# light variant with dark lettering on light ones.  The plain mark is the
# emergency fallback for incomplete builds; it is self-contained and stays
# readable on both backgrounds.  $dir overrides the resource directory
# (test seam; defaults to the installed res/ location).
sub _logoFile {
    my ($dark, $dir) = @_;
    $dir //= $RES_DIR;
    my $file = $dark ? "$dir/asbru-logo-text-400.png"
                     : "$dir/asbru-logo-light-400.png";
    return -r $file ? $file : "$dir/asbru-logo-400.png";
}

# Re-pick the splash logo after the startup theme resolution settles the
# palette: the first _splash() call happens before the configured theme is
# read, so its logo may not match the final window palette.  $dark is the
# palette the startup theme block settled on; only asbru-dark needs to
# pass it, because its CSS paints window/dialog dark regardless of any
# GTK_THEME variant and %PACMain::FUNCS (the other source _themeIsDark
# uses) is not populated until _initGUI runs.  undef lets _themeIsDark
# decide.  No-op when --no-splash was given (window never created) or the
# slots were cleared; the guard only proves "defined" - _splash(0)
# destroys the window without undefing the slots - so this must run while
# the splash is up (the startup theme block, long before the first
# _splash(0)).
sub _splashRefreshLogo {
    my ($dark) = @_;
    return 1 unless defined $WINDOWSPLASH{_GUI} && defined $WINDOWSPLASH{_IMG} && ref $WINDOWSPLASH{_IMG};
    my $file = _logoFile(defined $dark ? $dark : _themeIsDark());
    eval { $WINDOWSPLASH{_IMG}->set_from_file($file); 1; } or do {
        print STDERR "WARN: Failed to refresh splash logo '$file': $@";
    };
    return 1;
}

sub _splash {
    my $show = shift;
    my $txt = shift // (emoji('🚀 ') . '<b>' . sprintf(_t('Starting %s (v%s)...'), $APPNAME, $APPVERSION) . '</b>' . emoji(' ✨'));
    my $partial = shift // 0;
    my $total = shift // 1;

    if ($PACMain::_NO_SPLASH) {
        return 1;
    }

    if (!defined $WINDOWSPLASH{_GUI}) {
        $WINDOWSPLASH{_GUI} = Gtk3::Window->new();
        $WINDOWSPLASH{_GUI}->set_type_hint('splashscreen');
        $WINDOWSPLASH{_GUI}->set_position('center');
        $WINDOWSPLASH{_GUI}->set_keep_above(1);

        $WINDOWSPLASH{_VBOX} = Gtk3::VBox->new(0, 0);
        $WINDOWSPLASH{_GUI}->add($WINDOWSPLASH{_VBOX});

        # Palette-aware pick; theme resolution may not have run yet when
        # the first splash appears, so _splashRefreshLogo() re-checks it
        # once the configured theme is known.
        $WINDOWSPLASH{_IMG} = Gtk3::Image->new_from_file(_logoFile(_themeIsDark()));
        $WINDOWSPLASH{_VBOX}->pack_start($WINDOWSPLASH{_IMG}, 1, 1, 0);

        $WINDOWSPLASH{_LBL} = Gtk3::ProgressBar->new();
        $WINDOWSPLASH{_VBOX}->pack_start($WINDOWSPLASH{_LBL}, 1, 1, 5);
    }

    $WINDOWSPLASH{_LBL}->set_show_text(1);
    $WINDOWSPLASH{_LBL}->set_text(_maybe_strip_emojis($txt));
    $WINDOWSPLASH{_LBL}->set_fraction($partial / $total);

    if ($show) {
        $WINDOWSPLASH{_GUI}->show_all();
        $WINDOWSPLASH{_GUI}->present();
        while (Gtk3::events_pending()) {
            Gtk3::main_iteration();
        }
    } else {
        $WINDOWSPLASH{_GUI}->hide();
        $WINDOWSPLASH{_GUI}->destroy();
    }

    return 1;
}

# Emoji preference helpers
sub emojis_enabled {
    # Priority: runtime config defaults > env override > default on
    my $cfg_root;
    # FUNCS{_MAIN} holds the blessed PACMain object (ref() yields the
    # package name, not 'HASH'), so test ref() for truthiness like
    # _themeIsDark does; the eval guards a mis-typed main ref whose
    # deref would otherwise die.
    my $main = $PACMain::FUNCS{_MAIN};
    if (ref $main) {
        eval { $cfg_root = $main->{_CFG}; 1; };
    }
    if (ref($cfg_root) eq 'HASH') {
        my $defs = $cfg_root->{defaults};
        if (ref($defs) eq 'HASH' && exists $defs->{'ui emojis'}) {
            return $defs->{'ui emojis'} ? 1 : 0;
        }
    }
    if (exists $ENV{ASBRU_EMOJI_MODE}) {
        return $ENV{ASBRU_EMOJI_MODE} =~ /^(1|true|on|yes)$/i ? 1 : 0;
    }
    return 1;
}

sub emoji {
    my ($s) = @_;
    return emojis_enabled() ? ($s // '') : '';
}

sub _maybe_strip_emojis {
    my ($t) = @_;
    return $t if emojis_enabled();
    # Strip emojis robustly: remove Extended Pictographic, VS16, and ZWJ
    $t =~ s/\p{Extended_Pictographic}//g;
    $t =~ s/[\x{FE0F}\x{200D}]//g; # variation selector-16 and zero-width joiner
    return $t;
}

sub _screenshot {
    my $widget = shift;
    my $file = shift;

    my $gdkpixbuf = Gtk3::Gdk::pixbuf_get_from_window($widget->get_window, $widget->get_allocation->{'x'}, $widget->get_allocation->{'y'}, $widget->get_allocation->{'width'}, $widget->get_allocation->{'height'});

    return defined $file ? $gdkpixbuf->save($file, 'png') : $gdkpixbuf;
}

# TODO: This should validate for file existence, eval generates errors an warnings in verbose mode
sub _scale {
    my $file  = shift;
    my $w     = shift;
    my $h     = shift;
    my $ratio = shift // '';

    # Avoid invoking the pixbuf loader on missing files; this can raise GErrors via introspection
    if (!ref($file)) {
        if (!defined $file || !-r $file) {
            print STDERR "WARN: Pixbuf source not readable: '" . ($file // 'undef') . "'\n";
            return 0;
        }
    }

    my $gdkpixbuf;
    eval { $gdkpixbuf = ref($file) ? $file : Gtk3::Gdk::Pixbuf->new_from_file($file); };
    if ($@ || !$gdkpixbuf) {
        print STDERR "WARN: Error while loading pixBuf from file '" . ($file // 'undef') . "': $@";
        return 0;
    }

    if ($ratio && (($gdkpixbuf->get_width > $w) || ($gdkpixbuf->get_height > $h))) {
        if ($gdkpixbuf->get_width > $gdkpixbuf->get_height) {
            $h = int(($w * $gdkpixbuf->get_height) / $gdkpixbuf->get_width);
        } elsif ($gdkpixbuf->get_height >= $gdkpixbuf->get_width) {
            $w = int(($h * $gdkpixbuf->get_width) / $gdkpixbuf->get_height);
        }
    }

    return $gdkpixbuf->scale_simple($w, $h, 'GDK_INTERP_HYPER');
}

# TODO: This should validate for file existence, eval generates errors an warnings in verbose mode
sub _pixBufFromFile {
    my $file = shift;

    # Guard against unreadable/missing paths to prevent introspection errors during startup
    if (!defined $file || !-r $file) {
        print STDERR "WARN: Pixbuf file not readable: '" . ($file // 'undef') . "'\n";
        return 0;
    }

    my $gdkpixbuf;
    eval { $gdkpixbuf = Gtk3::Gdk::Pixbuf->new_from_file($file); };
    if ($@ || !$gdkpixbuf) {
        print STDERR "WARN: Error while loading pixBuf from file '" . ($file // 'undef') . "': $@";
        return 0;
    }
    return $gdkpixbuf;
}

sub _getMethods {
    my $self = shift;
    my $theme_dir = shift;
    my %methods;

    if ($theme_dir) {
        $THEME_DIR = $theme_dir;
    }

    my $rdesktop = PACUtils::which_cached('rdesktop') ? 1 : 0;
    $methods{'RDP (rdesktop)'} = {
        'installed' => sub {return $rdesktop ? 1 : "No 'rdesktop' binary found.\nTo use this option, please, install :'rdesktop'";},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;
            if (! _($self, 'entryPort')->get_chars(0, -1)) {
                push(@faults, 'Port');
            }
            if (_($self, 'rbCfgAuthUserPass')->get_active()) {
                if (! _($self, 'entryUser')->get_chars(0, -1)) {
                    push(@faults, 'User (User/Password authentication method selected)');
                }
                if (! _($self, 'entryPassword')->get_chars(0, -1)) {
                    push(@faults, 'Password (User/Password authentication method selected)');
                }
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'RDP (rdesktop)';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(1);
            _($self, 'entryPort')->set_value($method eq $$cfg{method} ? $$cfg{port} : 3389);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the machine to connect to');
            _($self, 'entryIP')->set_text($$cfg{ip} // '');
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'alignAuthMethod')->set_sensitive(1);
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'alignUserPass')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(0);
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthManual')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'entryPassphrase')->set_text('');
            _($self, 'fileCfgPublicKey')->unselect_all();
            _($self, 'frameExpect')->set_sensitive(0);
            _($self, 'frameRemoteMacros')->set_sensitive(0);
            _($self, 'frameLocalMacros')->set_sensitive(0);
            _($self, 'frameVariables')->set_sensitive(0);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(0);
            _($self, 'labelRemoteMacros')->set_sensitive(0);
            _($self, 'labelLocalMacros')->set_sensitive(0);
            _($self, 'labelVariables')->set_sensitive(0);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
    'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_rdesktop.svg", 16, 16, 0),
        'escape' => ["\cc"]
    };

    my $xfreerdp = PACUtils::which_cached('xfreerdp') ? 1 : 0;
    $methods{'RDP (xfreerdp)'} = {
        'installed' => sub {return $xfreerdp ? 1 : "No 'xfreerdp' binary found.\nTo use this option, please, install FreeRDP 3.x:\n'xfreerdp3' (ALT Linux) or 'freerdp3-x11' (Debian/Ubuntu)";},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;

            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'IP/Hostname');
            }
            if (! _($self, 'entryPort')->get_chars(0, -1)) {
                push(@faults, 'Port');
            }
            if (_($self, 'rbCfgAuthUserPass')->get_active()) {
                if (! _($self, 'entryUser')->get_chars(0, -1)) {
                    push(@faults, 'User (User/Password authentication method selected)');
                }
                if (! _($self, 'entryPassword')->get_chars(0, -1)) {
                    push(@faults, 'Password (User/Password authentication method selected)');
                }
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'RDP (xfreerdp)';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(1);
            _($self, 'entryPort')->set_value($method eq $$cfg{method} ? $$cfg{port} : 3389);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the machine to connect to');
            _($self, 'entryIP')->set_text($$cfg{ip} // '');
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'alignAuthMethod')->set_sensitive(1);
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'alignUserPass')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(0);
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthManual')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'entryPassphrase')->set_text('');
            _($self, 'fileCfgPublicKey')->unselect_all();
            _($self, 'frameExpect')->set_sensitive(0);
            _($self, 'frameRemoteMacros')->set_sensitive(0);
            _($self, 'frameLocalMacros')->set_sensitive(0);
            _($self, 'frameVariables')->set_sensitive(0);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(0);
            _($self, 'labelRemoteMacros')->set_sensitive(0);
            _($self, 'labelLocalMacros')->set_sensitive(0);
            _($self, 'labelVariables')->set_sensitive(0);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
    'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_rdesktop.svg", 16, 16, 0),
        'escape' => ["\cc"]
    };

    my $xtightvncviewer = PACUtils::which_cached('vncviewer') ? 1 : 0;
    my ($vnc_help, $vnc_help_err) = run_cmd({ argv => ['vncviewer', '--help'], env => _external_env_hash() });
    # Some viewers write their help to stderr (TigerVNC does and exits non-zero).
    my $vnc_info = ($vnc_help // '') . ($vnc_help_err // '');
    my $tigervnc = vncviewer_flavor($vnc_info) eq 'TigerVNC' ? 1 : 0;
    $methods{'VNC'} = {
        'installed' => sub {return $xtightvncviewer || $tigervnc ? 1 : "No 'vncviewer' binary found.\nTo use this option, please, install any of:\n'xtightvncviewer' or 'tigervnc'\n'tigervnc' is preferred, since it allows embedding its window into AsbruX Connection Manager.";},
        'checkCFG' => sub {

            my $cfg = shift;

            my @faults;

            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'IP/Hostname');
            }
            if (! _($self, 'entryPort')->get_chars(0, -1)) {
                push(@faults, 'Port');
            }
            if ((_($self, 'rbCfgAuthUserPass')->get_active()) && (_($self, 'entryPassword')->get_chars(0, -1) eq '')) {
                push(@faults, "Password (User/Password authentication method selected)");
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'VNC';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(1);
            _($self, 'entryPort')->set_value($method eq $$cfg{method} ? $$cfg{port} : 5900);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the machine to connect to');
            _($self, 'entryIP')->set_text($$cfg{ip} // '');
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'alignAuthMethod')->set_sensitive(1);
            _($self, 'alignUserPass')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(0);
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthManual')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'entryPassphrase')->set_text('');
            _($self, 'fileCfgPublicKey')->unselect_all();
            _($self, 'frameExpect')->set_sensitive(0);
            _($self, 'frameRemoteMacros')->set_sensitive(0);
            _($self, 'frameLocalMacros')->set_sensitive(0);
            _($self, 'frameVariables')->set_sensitive(0);
            _($self, 'frameTerminalOptions')->set_sensitive(0);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(0);
            _($self, 'labelRemoteMacros')->set_sensitive(0);
            _($self, 'labelLocalMacros')->set_sensitive(0);
            _($self, 'labelVariables')->set_sensitive(0);
            _($self, 'labelTerminalOptions')->set_sensitive(0);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
    'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_vncviewer.svg", 16, 16, 0),
        'escape' => ["\cc"]
    };

    my $cu = PACUtils::which_cached('cu') ? 1 : 0;
    $methods{'Serial (cu)'} = {
        'installed' => sub {return $cu ? 1 : "No 'cu' binary found.\nTo use this option, please, install 'cu'.";},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;
            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'Serial (cu)';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(0);
            _($self, 'entryPort')->set_value(0);
            _($self, 'labelIP')->set_text(_t('System / Phone / "dir": '));
            _($self, 'entryIP')->set_property('tooltip-markup', "Enter string of kind: system | phone | 'dir' or\nleave empty and use the 'Line' option under the 'cu options' tab on the left");
            _($self, 'entryIP')->set_text($$cfg{ip} // '');
            _($self, 'entryUser')->set_text('');
            _($self, 'entryPassword')->set_text('');
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'entryUser')->set_sensitive(0);
            _($self, 'entryPassphrase')->set_text('');
            _($self, 'fileCfgPublicKey')->unselect_all();
            _($self, 'rbCfgAuthManual')->set_active(1);
            _($self, 'vboxAuthMethod')->set_sensitive(0);
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
    'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_cu.svg", 16, 16, 0),
        'escape' => ['~.']
    };

    my $remote_tty = PACUtils::which_cached('remote-tty') ? 1 : 0;
    $methods{'Serial (remote-tty)'} = {
        'installed' => sub {return $remote_tty ? 1 : "No 'remote-tty' binary found.\nTo use this option, please, install 'remote-tty'.";},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;

            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'TTY Socket');
            }
            if (_($self, 'rbCfgAuthUserPass')->get_active()) {
                if (! _($self, 'entryUser')->get_chars(0, -1)) {
                    push(@faults, 'User (User/Password authentication method selected)');
                }
                if (! _($self, 'entryPassword')->get_chars(0, -1)) {
                    push(@faults, 'Password (User/Password authentication method selected)');
                }
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'Serial (remote-tty)';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(0);
            _($self, 'entryPort')->set_value(0);
            _($self, 'labelIP')->set_text(_t('TTY Socket: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'Enter a TTY / Serial socket (eg: /dev/tty*)');
            _($self, 'entryIP')->set_text($$cfg{ip} // '');
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'alignUserPass')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(0);
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthManual')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'entryPassphrase')->set_text('');
            _($self, 'fileCfgPublicKey')->unselect_all();
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
    'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_remote-tty.svg", 16, 16, 0)
    };

    my $c3270 = PACUtils::which_cached('c3270') ? 1 : 0;
    $methods{'IBM 3270/5250'} = {
        'installed' => sub {return $c3270 ? 1 : "No 'c3270' binary found.\nTo use this option, please, install 'c3270' or 'x3270-text'.";},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;
            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'IP/Hostname');
            }

            return @faults;
        },
        'updateGUI'  => sub {
            my $cfg = shift;

            my $method = 'IBM 3270/5250';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(1);
            _($self, 'entryPort')->set_value(23);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the host to connect to');
            _($self, 'entryUser')->set_text('');
            _($self, 'entryPassword')->set_text('');
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'vboxAuthMethod')->set_sensitive(0);
            _($self, 'rbCfgAuthManual')->set_active(1);
            _($self, 'entryUser')->set_sensitive(0);
            _($self, 'entryPassphrase')->set_text('');
            _($self, 'fileCfgPublicKey')->unselect_all();
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
    'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_3270.svg", 16, 16, 0)
    };

    my $autossh = PACUtils::which_cached('autossh') ? 1 : 0;
    $methods{'SSH'} = {
        'installed' => sub {return 1;},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;

            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'IP/Hostname cannot be empty');
            }
            # User name is optional: when left empty the current local user
            # name is used (ssh does the same when no user is supplied).

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'SSH';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(1);
            _($self, 'entryPort')->set_range(0, 65536);
            _($self, 'entryPort')->set_value($method eq $$cfg{method} ? $$cfg{port} : 22);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the machine to connect to');
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'cbCfgAuthFallback')->set_sensitive(1);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'alignAuthMethod')->set_sensitive(1);
            _($self, 'alignUserPass')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(1);
            _($self, 'entryPassphrase')->set_text($$cfg{passphrase} // '');
            _($self, 'rbCfgAuthPublicKey')->set_active($$cfg{'auth type'} eq 'publickey');
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive($autossh);
            _($self, 'cbAutossh')->set_active($$cfg{'autossh'});
        },
        'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_ssh.svg", 16, 16, 0),
        'escape' => ['~.']
    };

    my $mosh = PACUtils::which_cached('mosh') ? 1 : 0;
    $methods{'MOSH'} = {
        'installed' => sub {return $mosh ? 1 : "No 'mosh' binary found.\nTo use this option, please, install 'mosh'.";},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;

            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'IP/Hostname');
            }
            if (_($self, 'rbCfgAuthUserPass')->get_active()) {
                if (! _($self, 'entryUser')->get_chars(0, -1)) {
                    push(@faults, 'User (User/Password authentication method selected)');
                }
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'MOSH';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(1);
            _($self, 'entryPort')->set_value($method eq $$cfg{method} ? $$cfg{port} : 22);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the machine to connect to');
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'alignAuthMethod')->set_sensitive(1);
            _($self, 'alignUserPass')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(1);
            _($self, 'entryPassphrase')->set_text($$cfg{passphrase} // '');
            _($self, 'fileCfgPublicKey')->set_filename($$cfg{'public key'} // '');
            _($self, 'rbCfgAuthPublicKey')->set_active($$cfg{'auth type'} eq 'publickey');
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
        'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_mosh.svg", 16, 16, 0),
        'escape' => ["\c^x."]
    };

    my $cadaver = PACUtils::which_cached('cadaver') ? 1 : 0;
    $methods{'WebDAV'} = {
        'installed' => sub {return $cadaver ? 1 : "No 'cadaver' binary found.\nTo use this option, please, install 'cadaver'.";},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;

            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'IP/Hostname');
            }
            if (_($self, 'rbCfgAuthUserPass')->get_active()) {
                if (! _($self, 'entryUser')->get_chars(0, -1)) {
                    push(@faults, 'User (User/Password authentication method selected)');
                }
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'WebDAV';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(0);
            _($self, 'entryPort')->set_value($method eq $$cfg{method} ? $$cfg{port} : 80);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the machine to connect to');
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'alignAuthMethod')->set_sensitive(1);
            _($self, 'alignUserPass')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(0);
            _($self, 'entryPassphrase')->set_text($$cfg{passphrase} // '');
            _($self, 'fileCfgPublicKey')->set_filename($$cfg{'public key'} // '');
            _($self, 'rbCfgAuthPublicKey')->set_active($$cfg{'auth type'} eq 'publickey');
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
        'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_cadaver.svg", 16, 16, 0),
        'escape' => ["\cc", "quit\n"]
    };

    my $telnet = PACUtils::which_cached('telnet') ? 1 : 0;
    $methods{'Telnet'} = {
        'installed' => sub {return $telnet ? 1 : "No 'telnet' binary found.\nTo use this option, please, install 'telnet' or 'telnet-ssl'.";},
        'checkCFG' => sub {
            my $cfg = shift;
            my @faults;

            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'IP/Hostname');
            }
            if (! _($self, 'entryPort')->get_chars(0, -1)) {
                push(@faults, 'Port');
            }
            if (_($self, 'rbCfgAuthUserPass')->get_active()) {
                if (! _($self, 'entryUser')->get_chars(0, -1)) {
                    push(@faults, 'User (User/Password authentication method selected)');
                }
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'Telnet';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(1);
            _($self, 'entryPort')->set_value($method eq $$cfg{method} ? $$cfg{port} : 23);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the machine to connect to');
            _($self, 'entryIP')->set_text($$cfg{ip} // '');
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(0);
            _($self, 'alignAuthMethod')->set_sensitive(1);
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthManual')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'entryPassphrase')->set_text('');
            _($self, 'fileCfgPublicKey')->unselect_all();
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
        'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_telnet.svg", 16, 16, 0),
        'escape' => ["\c]", "quit\n"]
    };

    $methods{'SFTP'} = {
        'installed' => sub {return 1;},
        'checkCFG' => sub {
            my $cfg = shift;
            my @faults;

            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'IP/Hostname');
            }
            if (! _($self, 'entryPort')->get_chars(0, -1)) {
                push(@faults, 'Port');
            }
            # TODO : Check if this nested "ifs" can be rewritten
            if (_($self, 'rbCfgAuthUserPass')->get_active()) {
                if (! _($self, 'entryUser')->get_chars(0, -1)) {
                    push(@faults, 'User (User/Password authentication method selected)');
                }
            } elsif (_($self, 'rbCfgAuthPublicKey')->get_active()) {
                if (! _($self, 'fileCfgPublicKey')->get_filename()) {
                    push(@faults, 'Public Key File (Public Key authentication method selected)');
                }
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'SFTP';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(1);
            _($self, 'entryPort')->set_value($method eq $$cfg{method} ? $$cfg{port} : 22);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the machine to connect to');
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'cbCfgAuthFallback')->set_sensitive(1);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'alignUserPass')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(1);
            _($self, 'entryPassphrase')->set_text($$cfg{passphrase} // '');
            _($self, 'fileCfgPublicKey')->set_filename($$cfg{'public key'} // '');
            _($self, 'rbCfgAuthPublicKey')->set_active($$cfg{'auth type'} eq 'publickey');
            _($self, 'alignAuthMethod')->set_sensitive(1);
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
        'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_sftp.svg", 16, 16, 0)
    };

    $methods{'FTP'} = {
        'installed' => sub {return 1;},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;

            if (! _($self, 'entryIP')->get_chars(0, -1)) {
                push(@faults, 'IP/Hostname');
            }
            if (! _($self, 'entryPort')->get_chars(0, -1)) {
                push(@faults, 'Port');
            }
            if (_($self, 'rbCfgAuthUserPass')->get_active()) {
                if (! _($self, 'entryUser')->get_chars(0, -1)) {
                    push(@faults, 'User (User/Password authentication method selected)');
                }
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $cfg = shift;

            my $method = 'FTP';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(1);
            _($self, 'framePort')->set_sensitive(1);
            _($self, 'entryPort')->set_value($method eq $$cfg{method} ? $$cfg{port} : 21);
            _($self, 'labelIP')->set_text(_t('Host: '));
            _($self, 'entryIP')->set_property('tooltip-markup', 'IP or Hostname of the machine to connect to');
            _($self, 'entryUser')->set_text($$cfg{user} // '');
            _($self, 'entryPassword')->set_text($$cfg{pass} // '');
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'vboxAuthMethod')->set_sensitive(1);
            _($self, 'entryUser')->set_sensitive(1);
            _($self, 'alignAuthMethod')->set_sensitive(1);
            _($self, 'rbCfgAuthUserPass')->set_active(1);
            _($self, 'rbCfgAuthUserPass')->set_active($$cfg{'auth type'} eq 'userpass');
            _($self, 'framePublicKey')->set_sensitive(0);
            _($self, 'entryPassphrase')->set_text('');
            _($self, 'fileCfgPublicKey')->unselect_all();
            _($self, 'rbCfgAuthManual')->set_sensitive(1);
            _($self, 'rbCfgAuthManual')->set_active($$cfg{'auth type'} eq 'manual');
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
        'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_ftp.svg", 16, 16, 0)
    };

    $methods{'Generic Command'} = {
        'installed' => sub {return 1;},
        'checkCFG' => sub {
            my $cfg = shift;

            my @faults;

            if (_($self, 'entryIP')->get_chars(0, -1) eq '') {
                push(@faults, 'Full command line');
            }

            return @faults;
        },
        'updateGUI' => sub {
            my $method = 'Generic Command';
            my $pixbuf = $$self{_METHODS}{$method}{'icon'};

            _($self, 'imageMethod')->set_from_pixbuf($pixbuf);
            _($self, 'imageConnOptions')->set_from_pixbuf($pixbuf);
            #_($self, 'vboxVarious')->set_sensitive(0);
            _($self, 'labelIP')->set_text(_t('Full command line: '));
            _($self, 'entryIP')->set_property('tooltip-markup', "Full command line to execute, example:\nfirefox http://www.google.es\nor\nxdg-open \$HOME/Pictures/mounaint.jpg\nor\n/bin/bash -login\netc...");
            _($self, 'framePort')->set_sensitive(0);
            _($self, 'entryPort')->set_value(0);
            _($self, 'entryUser')->set_text('');
            _($self, 'entryPassword')->set_text('');
            _($self, 'cbCfgAuthFallback')->set_sensitive(0);
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'frameRemoteMacros')->set_sensitive(1);
            _($self, 'frameLocalMacros')->set_sensitive(1);
            _($self, 'frameVariables')->set_sensitive(1);
            _($self, 'frameTerminalOptions')->set_sensitive(1);
            _($self, 'alignAuthMethod')->set_sensitive(0);
            _($self, 'rbCfgAuthManual')->set_active(1);
            _($self, 'entryUser')->set_sensitive(0);
            _($self, 'entryPassphrase')->set_text('');
            _($self, 'fileCfgPublicKey')->unselect_all();
            _($self, 'labelConnOptions')->set_markup("<b>$method</b>");
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelRemoteMacros')->set_sensitive(1);
            _($self, 'labelLocalMacros')->set_sensitive(1);
            _($self, 'labelVariables')->set_sensitive(1);
            _($self, 'labelTerminalOptions')->set_sensitive(1);
            _($self, 'labelCmdLineOptions')->set_markup(sprintf(_t(' <b>%s</b> command line options'), $method));
            _($self, 'cbAutossh')->set_sensitive(0);
            _($self, 'cbAutossh')->set_active(0);
        },
        'icon' => Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_method_generic.svg", 16, 16, 0)
    };

    return %methods;
}

# Helper function to create icons without PACIcons dependency
sub _createIcon {
    my ($logical_name, $fallback_stock) = @_;

    # new_from_icon_name() always returns a widget, even for a name that is not
    # in the theme, so verify availability before using it.  Modern Adwaita
    # only ships symbolic variants for several legacy names.
    my @candidates;
    push @candidates, $logical_name if $logical_name;
    push @candidates, "$logical_name-symbolic"
        if $logical_name && $logical_name !~ /-symbolic$/;
    push @candidates, $fallback_stock if $fallback_stock;
    push @candidates, 'object-select-symbolic', 'window-close-symbolic',
        'dialog-information-symbolic', 'image-missing';

    my $theme = eval { Gtk3::IconTheme::get_default() };
    foreach my $name (@candidates) {
        next unless defined $name && length $name;
        my $available = eval { $theme ? $theme->has_icon($name) : 0 };
        next unless $available;
        my $image = eval { Gtk3::Image->new_from_icon_name($name, 'button') };
        return $image if $image;
    }

    # Legacy stock ids are not part of the icon theme but still work.
    if ($fallback_stock) {
        my $image = eval { Gtk3::Image->new_from_stock($fallback_stock, 'button') };
        return $image if $image;
    }

    return Gtk3::Image->new();
}

sub _registerPACIcons {
    my $theme_dir = shift;
    if ($theme_dir) {
        $THEME_DIR = $theme_dir;
    }

    my %icons = (
        'asbru-help' => "$THEME_DIR/asbru-help.svg",
        'gtk-edit' => "$THEME_DIR/gtk-edit.svg",
        'gtk-delete' => "$THEME_DIR/gtk-delete.svg",
        'gtk-find' => "$THEME_DIR/gtk-find.svg",
        'gtk-spell-check' => "$THEME_DIR/gtk-spell-check.svg",
        'asbru-app-big' => "$RES_DIR/asbru-logo-64.png",
        'asbru-group-add' => "$THEME_DIR/asbru_group_add_16x16.svg",
        'asbru-node-add' => "$THEME_DIR/asbru_node_add_16x16.svg",
    # No explicit asbru_node_del asset; use themed delete icon
    'asbru-node-del' => "$THEME_DIR/gtk-delete.svg",
    'asbru-chain' => "$THEME_DIR/asbru_chain.svg",
    'asbru-cluster-auto' => "$THEME_DIR/asbru_cluster_auto.svg",
    'asbru-cluster-manager2' => "$THEME_DIR/asbru_cluster_manager2.svg",
        'asbru-cluster-manager' => "$THEME_DIR/asbru_cluster_manager.svg",
        'asbru-cluster-manager-off' => "$THEME_DIR/asbru_cluster_manager_off.svg",
        'asbru-favourite-on' => "$THEME_DIR/asbru_favourite_on.svg",
        'asbru-favourite-off' => "$THEME_DIR/asbru_favourite_off.svg",
        'asbru-group-closed' => "$THEME_DIR/asbru_group_closed_16x16.svg",
        'asbru-group-open' => "$THEME_DIR/asbru_group_open_16x16.svg",
        'asbru-group' => "$THEME_DIR/asbru_group.svg",
        'asbru-history' => "$THEME_DIR/asbru_history.svg",
    'asbru-keepass' => "$THEME_DIR/asbru_keepass.svg",
        'asbru-method-WebDAV' => "$THEME_DIR/asbru_method_cadaver.svg",
        'asbru-method-MOSH' => "$THEME_DIR/asbru_method_mosh.svg",
        'asbru-method-IBM 3270/5250' => "$THEME_DIR/asbru_method_3270.svg",
        'asbru-method-Serial (cu)' => "$THEME_DIR/asbru_method_cu.svg",
        'asbru-method-FTP' => "$THEME_DIR/asbru_method_ftp.svg",
        'asbru-method-Generic Command' => "$THEME_DIR/asbru_method_generic.svg",
        'asbru-method-RDP (Windows)' => "$THEME_DIR/asbru_method_rdesktop.svg",
        'asbru-method-RDP (rdesktop)' => "$THEME_DIR/asbru_method_rdesktop.svg",
        'asbru-method-RDP (xfreerdp)' => "$THEME_DIR/asbru_method_rdesktop.svg",
        'asbru-method-Serial (remote-tty)' => "$THEME_DIR/asbru_method_remote-tty.svg",
        'asbru-method-SFTP' => "$THEME_DIR/asbru_method_sftp.svg",
        'asbru-method-SSH' => "$THEME_DIR/asbru_method_ssh.svg",
        'asbru-method-Telnet' => "$THEME_DIR/asbru_method_telnet.svg",
        'asbru-method-VNC' => "$THEME_DIR/asbru_method_vncviewer.svg",
        'asbru-quick-connect' => "$THEME_DIR/asbru_quick_connect.svg",
    'asbru-script' => "$THEME_DIR/asbru_script.svg",
        'asbru-shell' => "$THEME_DIR/asbru_shell.svg",
    'asbru-tab' => "$THEME_DIR/asbru_tab.svg",
        'asbru-terminal-ok-small' => "$RES_DIR/asbru_terminal16x16.png",
        'asbru-terminal-ok-big' => "$RES_DIR/asbru_terminal64x64.png",
        'asbru-terminal-ko-small' => "$RES_DIR/asbru_terminal_x16x16.png",
        'asbru-terminal-ko-big' => "$RES_DIR/asbru_terminal_x64x64.png",
    'asbru-tray-bw' => "$RES_DIR/asbru_tray_bw.png",
    'asbru-tray' => "$RES_DIR/asbru-logo-tray.png",
    # Indicator icon (explicit for panel/tray usage)
    'asbru-indicator' => "$RES_DIR/asbru_terminal64x64.png",
    'asbru_terminal64x64' => "$RES_DIR/asbru_terminal64x64.png",
        'asbru-treelist' => "$THEME_DIR/asbru_treelist.svg",
        'asbru-wol' => "$THEME_DIR/asbru_wol.svg",
    'asbru-prompt' => "$THEME_DIR/asbru_prompt.svg",
    'asbru-protected' => "$THEME_DIR/asbru_protected.svg",
    'asbru-unprotected' => "$THEME_DIR/asbru_unprotected.svg",
    'asbru-buttonbar-show' => "$THEME_DIR/asbru_buttonbar_show.svg",
    'asbru-buttonbar-hide' => "$THEME_DIR/asbru_buttonbar_hide.svg",
    );

    # Use PACCompat for GTK3/GTK4 compatibility
    my $registered_count = PACCompat::register_icons(\%icons);
    
    if ($ENV{ASBRU_DEBUG}) {
        print STDERR "PACUtils: Registered $registered_count icons using GTK" . PACCompat::get_gtk_version() . "\n";
    }

    return $registered_count > 0 ? 1 : 0;
}

sub _sortTreeData {
    my ($a_name,$b_name,$a_is_group,$b_is_group);
    my $cfg = $PACMain::FUNCS{_MAIN}{_CFG};
    my $groups_1st = $$cfg{'defaults'}{'sort groups first'} // 1;

    $a_name = lc($$a{'value'}[1] // '');
    $a_name =~ s/<.+>(.+?)<\/.+>/$1/go;
    $b_name = lc($$b{'value'}[1] // '');
    $b_name =~ s/<.+>(.+?)<\/.+>/$1/go;
    $a_is_group = $$cfg{'environments'}{$$a{'value'}[2] // ''}{'_is_group'} // 0;
    $b_is_group = $$cfg{'environments'}{$$b{'value'}[2] // ''}{'_is_group'} // 0;

    if ($groups_1st) {
        if ($a_is_group && ! $b_is_group) {
            return -1;
        }
        if (! $a_is_group && $b_is_group) {
            return 1;
        }
        if (! $a_is_group && ! $b_is_group) {
            return $a_name cmp  $b_name;
        }
        if ($a_is_group && $b_is_group) {
            return $a_name cmp  $b_name;
        }
    } else {
        return $a_name cmp $b_name;
    }
}

# TODO : displayed name should include group
sub _menuFavouriteConnections {
    my $terminal = shift // 0;

    my $cfg = $PACMain::FUNCS{_MAIN}{_CFG};
    my @fav;

    foreach my $uuid (keys %{$$cfg{environments}}) {
        if ($uuid eq '__PAC__ROOT__') {
            next;
        }
        if (!$$cfg{'environments'}{$uuid}{'favourite'}) {
            next;
        }

        # Root-level favourites have no group prefix. '__PAC__ROOT__' has no
        # name, and an orphaned parent must not produce a bogus ' : ' prefix.
        my $parent_uuid = $$cfg{'environments'}{$uuid}{'parent'} // '';
        my $group = '';
        if ($parent_uuid ne '' && $parent_uuid ne '__PAC__ROOT__') {
            my $parent_name = $$cfg{'environments'}{$parent_uuid}{'name'} // '';
            $group = "$parent_name : " if $parent_name ne '';
        }
        my $name = "$group" . ($$cfg{'environments'}{$uuid}{'name'} // '');

        if ($terminal) {
            push(@fav, {
                label => $name,
                stockicon => $PACMain::UNITY ? '' : "asbru-method-$$cfg{'environments'}{$uuid}{'method'}",
                tooltip => $$cfg{'environments'}{$uuid}{'description'},
                submenu => [
                    {label => _t('Start'),
                        stockicon => $PACMain::UNITY ? '' : 'gtk-media-play',
                        code => sub {
                            $PACMain::FUNCS{_MAIN}->_launchTerminals([[$uuid]]);
                        }
                    }, {
                        label => sprintf(_t("Chain with '%s'"), $$terminal{_NAME}),
                        stockicon => $PACMain::UNITY ? '' : 'asbru-chain',
                        sensitive => $$terminal{CONNECTED},
                        code => sub {
                            $terminal->_wSelectChain($uuid);
                        }
                    }
                ]
            });
        } else {
            push(@fav, {
                label => $name,
                stockicon => $PACMain::UNITY ? '' : "asbru-method-$$cfg{'environments'}{$uuid}{'method'}",
                tooltip => $$cfg{'environments'}{$uuid}{'description'},
                code => sub {
                    $PACMain::FUNCS{_MAIN}->_launchTerminals([[$uuid]]);
                }
            });
        }
    }

    @fav = sort {lc($$a{label}) cmp lc($$b{label})} @fav;
    return \@fav;
}

sub _menuClusterConnections {
    my @fav;

    foreach my $ac (sort {lc($a) cmp lc($b)} keys %{$PACMain::FUNCS{_MAIN}{_CFG}{defaults}{'auto cluster'}}) {
        push(@fav, {
            label => $ac,
            stockicon => $PACMain::UNITY ? '' : 'asbru-cluster-auto',
            code => sub {$PACMain::FUNCS{_MAIN}->_startCluster($ac);}
        });
    }

    foreach my $cluster (sort {lc($a) cmp lc($b)} keys %{$PACMain::FUNCS{_MAIN}{_CLUSTER}->getCFGClusters}) {
        push(@fav, {
            label => $cluster,
            stockicon => $PACMain::UNITY ? '' : 'asbru-cluster-manager2',
            code => sub {$PACMain::FUNCS{_MAIN}->_startCluster($cluster);}
        });
    }

    return \@fav;
}

sub _menuAvailableConnections {
    my $tree = shift // $PACMain::FUNCS{_MAIN}{_GUI}{treeConnections}{data};
    my $terminal = shift // 0;

    my $cfg = $PACMain::FUNCS{_MAIN}{_CFG};
    my @tray_menu_items;

    foreach my $elem_hash (sort _sortTreeData @{$tree}) {
        my $this_icon = $$elem_hash{'value'}[0];
        my $this_name = $$elem_hash{'value'}[1];
        my $this_uuid = $$elem_hash{'value'}[2];

        if ($this_uuid eq '__PAC__ROOT__') {
            next;
        }

        $this_name =~ s/<.+>(.+?)<\/.+>/$1/go;
        $this_name = __($this_name);

        if (scalar(@{$$elem_hash{'children'}})) {
            push(@tray_menu_items, {
                label => $this_name,
                stockicon => $PACMain::UNITY ? '' : 'asbru-group-closed',
                tooltip => $$cfg{'environments'}{$this_uuid}{'description'} // '',
                submenu => _menuAvailableConnections($$elem_hash{'children'}, $terminal)
            });
        } elsif ($terminal) {
            push(@tray_menu_items, {
                label => $this_name,
                stockicon => $PACMain::UNITY ? '' : "asbru-method-$$cfg{'environments'}{$this_uuid}{'method'}",
                tooltip => $$cfg{'environments'}{$this_uuid}{'description'},
                submenu => [{
                        label => _t('Start'),
                        stockicon => $PACMain::UNITY ? '' : 'gtk-media-play',
                        code => sub {
                            $PACMain::FUNCS{_MAIN}->_launchTerminals([[$this_uuid]]);
                        }
                    }, {
                        label => sprintf(_t("Chain with '%s'"), $$terminal{_NAME}),
                        stockicon => $PACMain::UNITY ? '' : 'asbru-chain',
                        sensitive => $$terminal{CONNECTED},
                        code => sub {
                            $terminal->_wSelectChain($this_uuid);
                        }
                    }
                ]
            });
        } else {
            push(@tray_menu_items, {
                label => $this_name,
                stockicon => $PACMain::UNITY ? '' : "asbru-method-$$cfg{'environments'}{$this_uuid}{'method'}",
                tooltip => $$cfg{'environments'}{$this_uuid}{'description'},
                code => sub {
                    $PACMain::FUNCS{_MAIN}->_launchTerminals([[$this_uuid]]);
                }
            });
        }
    }

    return \@tray_menu_items;
}

# Interpret the $default argument of _wEnterValue() as a list of choices:
# an ARRAY reference is taken as-is (the contract _subst() uses for
# '<ASK:desc|opt>' tokens), a plain string with TWO OR MORE literal '|'
# characters is split on it (the legacy string form), and anything else -
# undef, a pipe-free string, a single-pipe string or a non-ARRAY
# reference - yields an empty list, i.e. a free-text entry.
# A single pipe is deliberately NOT treated as a list here: non-protocol
# callers (group/cluster rename, the variable editor, tab rename) pass
# arbitrary user strings in this slot and must keep getting a free-text
# entry. The asbru_conn WENTER protocol serialises option lists as
# join('|', @list); the PACTerminal WENTER handler converts that wire
# form to an ARRAY reference before calling _wEnterValue(), so even a
# two-option list reaches the combobox without ambiguous string
# inference. Extracted as a helper so the classification is
# unit-testable headless.
sub _enterValueOptions {
    my $default = shift;
    return () unless defined $default;
    if (ref($default) eq 'ARRAY') {
        return @$default;
    }
    return () if ref($default);
    return () unless $default =~ /.+?\|.+?\|/;
    return split /\|/, $default;
}

sub _wEnterValue {
    my $parent = shift;
    my $lblup = shift;
    my $lbldown = shift;
    my $default = shift;
    my $visible = shift // 1;
    my $stock_icon = shift // 'asbru-help';
    my $entry;
    my @list;
    my $pos = -1;
    my %w;

    if (!defined $default) {
        $default = '';
    } elsif (ref($default) && ref($default) ne 'ARRAY') {
        # Load splash image safely with fallbacks (legacy contract: any
        # non-ARRAY reference in this slot means "show the splash image")
        my $img_ok = 0;
        if (defined $SPLASH_IMG && -r $SPLASH_IMG) {
            eval { $WINDOWSPLASH{_IMG} = Gtk3::Image->new_from_file($SPLASH_IMG); $img_ok = 1; };
            if ($@) {
                print STDERR "WARN: Failed to load splash image '$SPLASH_IMG': $@";
            }
        }
        if (!$img_ok) {
            # Fallback to a stock/icon-name image; if that also fails, use an empty image
            eval { $WINDOWSPLASH{_IMG} = Gtk3::Image->new_from_icon_name('dialog-information', 'dialog'); $img_ok = 1; };
            if ($@ || !$img_ok) {
                eval { $WINDOWSPLASH{_IMG} = Gtk3::Image->new(); $img_ok = 1; };
            }
        }
    } else {
        # Option list: an ARRAY reference (the '<ASK:desc|opt>' contract
        # used by _subst(), and the WENTER wire form converted to an
        # ARRAY reference by the PACTerminal handler) or the legacy
        # multi-pipe '|' separated string. A pipe-free or single-pipe
        # string stays a free-text entry pre-filled with $default; an
        # empty option list falls back to an empty entry.
        @list = _enterValueOptions($default);
        $default = '' if ref($default) && !@list;
    }

    # If no parent given, try to use an existing "global" window (main window or splash screen)
    if (defined $parent && ref $parent ne 'Gtk3::Window') {
        print STDERR "WARN: Wrong parent parameter received _wEnterValue ",ref $parent,"\n";
        undef $parent;
    }
    if (!defined $parent) {
        if (defined $PACMain::FUNCS{_MAIN}{_GUI}{main}) {
            $parent = $PACMain::FUNCS{_MAIN}{_GUI}{main};
        } elsif (defined $WINDOWSPLASH{_GUI}) {
            $parent = $WINDOWSPLASH{_GUI};
        }
    }
    if (!$stock_icon) {
        $stock_icon = 'asbru-help';
    }
    # Create the dialog window,
    $w{window}{data} = Gtk3::Dialog->new_with_buttons("$APPNAME : " . _t('Enter data'), $parent, 'modal');
    my $btn_cancel = Gtk3::Button->new(); $btn_cancel->set_image(_createIcon('window-close-symbolic','gtk-cancel')); $btn_cancel->set_always_show_image(1); $btn_cancel->set_label(_t('Cancel')); my $btn_ok = Gtk3::Button->new(); $btn_ok->set_image(_createIcon('object-select-symbolic','gtk-ok')); $btn_ok->set_always_show_image(1); $btn_ok->set_label(_t('OK')); $w{window}{data}->add_action_widget($btn_cancel,'cancel'); $w{window}{data}->add_action_widget($btn_ok,'ok');
    # and setup some dialog properties.
    $w{window}{data}->set_decorated(0);
    $w{window}{data}->get_style_context()->add_class('w-entervalue');
    $btn_ok->set_can_default(1);
    $w{window}{data}->set_default_response('ok');
    if (!$parent) {
        $w{window}{data}->set_position('center');
    }
    $w{window}{data}->set_icon_name('asbru-app-big');
    $w{window}{data}->set_resizable(0);
    $w{window}{data}->set_border_width(5);

    # Create a VBox to avoid vertical expansions
    $w{window}{gui}{vbox} = Gtk3::VBox->new(0, 0);
    $w{window}{data}->get_content_area->pack_start($w{window}{gui}{vbox}, 0, 0, 0);

    # Create an HBox to contain a picture and a label
    $w{window}{gui}{hbox} = Gtk3::HBox->new(0, 0);
    $w{window}{gui}{hbox}->set_border_width(0);
    $w{window}{gui}{vbox}->pack_start($w{window}{gui}{hbox}, 0, 0, 5);

    # Create image
    $w{window}{gui}{img} = _createIcon('dialog-information-symbolic',$stock_icon);
    $w{window}{gui}{hbox}->pack_start($w{window}{gui}{img}, 0, 1, 5);

    # Create 1st label
    $w{window}{gui}{lblup} = Gtk3::Label->new();
    $w{window}{gui}{hbox}->pack_start($w{window}{gui}{lblup}, 0, 0, 0);
    $w{window}{gui}{lblup}->set_markup($lblup // '');

    # Create 2nd label
    $w{window}{gui}{lbldwn} = Gtk3::Label->new();
    $w{window}{gui}{vbox}->pack_start($w{window}{gui}{lbldwn}, 0, 0, 5);
    $w{window}{gui}{lbldwn}->set_markup($lbldown // '');

    if (@list) {
        # Create combobox widget
        $w{window}{gui}{comboList} = Gtk3::ComboBoxText->new();
        $w{window}{gui}{vbox}->pack_start($w{window}{gui}{comboList}, 0, 1, 5);
        $w{window}{gui}{comboList}->set_property('can_focus', 0);
        foreach my $text (@list) {
            $w{window}{gui}{comboList}->append_text($text)
        };
        $w{window}{gui}{comboList}->set_active(0);
    } else {
        # Create the entry widget
        $w{window}{gui}{entry} = Gtk3::Entry->new();
        $entry = $w{window}{gui}{entry};
        $w{window}{gui}{vbox}->pack_start($w{window}{gui}{entry}, 0, 1, 5);
        $w{window}{gui}{entry}->set_text($default);
        $w{window}{gui}{entry}->set_width_chars(30);
        $w{window}{gui}{entry}->set_activates_default(1);
        $w{window}{gui}{entry}->set_visibility($visible);
        $w{window}{gui}{entry}->grab_focus();
    }

    # Show the window (in a modal fashion)
    if ($entry) {
        $entry->grab_focus();
    }
    $w{window}{data}->show_all();
    my $ok = $w{window}{data}->run();
    my $val = undef;

    if (@list) {
        if ($ok eq 'ok') {
            $val = $w{window}{gui}{comboList}->get_active_text();
        }
        $pos = $w{window}{gui}{comboList}->get_active();
    } else {
        if ($ok eq 'ok') {
            $val = $w{window}{gui}{entry}->get_chars(0, -1);
        }
    }

    $w{window}{data}->destroy();
    while (Gtk3::events_pending) {
        Gtk3::main_iteration();
    }

    return wantarray ? ($val, $pos) : $val;
}

sub _wAddRenameNode {
    my $action = shift;
    my $cfg = shift;
    my $uuid = shift;

    my ($name, $parent_name, $prefill, $lblup);

    if ($action eq 'rename') {
        $name = $$cfg{'environments'}{$uuid}{'name'};
        # Name wins over a legacy title: the tree shows the name, so the
        # single field is prefilled with it (name == title since F2).
        $prefill = $name // $$cfg{'environments'}{$uuid}{'title'} // '';
        $lblup = sprintf(_t('Renaming node <b>%s</b>'), __($name));
    } elsif ($action eq 'add') {
        $name = '';
        $parent_name = $$cfg{'environments'}{$uuid}{'name'};
        $prefill = '';
        my $parent_label = $uuid eq '__PAC__ROOT__' ? _t('ROOT') : __($parent_name);
        $lblup = sprintf(_t('Adding new node into <b>%s</b>'), $parent_label);
    }

    my %w;
    my $new_value;

    # Create the dialog window,
    $w{window}{data} = Gtk3::Dialog->new_with_buttons("$APPNAME : " . _t('Enter data'), $PACMain::FUNCS{_MAIN}{_GUI}{main}, 'modal');
    my $btn_cancel2 = Gtk3::Button->new(); $btn_cancel2->set_image(_createIcon('window-close-symbolic','gtk-cancel')); $btn_cancel2->set_always_show_image(1); $btn_cancel2->set_label(_t('Cancel')); my $btn_ok2 = Gtk3::Button->new(); $btn_ok2->set_image(_createIcon('object-select-symbolic','gtk-ok')); $btn_ok2->set_always_show_image(1); $btn_ok2->set_label(_t('OK')); $w{window}{data}->add_action_widget($btn_cancel2,'cancel'); $w{window}{data}->add_action_widget($btn_ok2,'ok');
    # and setup some dialog properties.
    $w{window}{data}->set_decorated(0);
    $w{window}{data}->get_style_context()->add_class('w-renamenode');
    $btn_ok2->set_can_default(1);
    $w{window}{data}->set_default_response('ok');
    $w{window}{data}->set_icon_name('asbru-app-big');
    $w{window}{data}->set_resizable(0);
    $w{window}{data}->set_border_width(5);

    # Create an HBox to contain a picture and a label
    $w{window}{gui}{hbox} = Gtk3::HBox->new(0, 0);
    $w{window}{data}->get_content_area->pack_start($w{window}{gui}{hbox}, 0, 1, 0);
    $w{window}{gui}{hbox}->set_border_width(5);

    # Create image
    $w{window}{gui}{img} = _createIcon('document-edit-symbolic','gtk-edit');
    $w{window}{gui}{hbox}->pack_start($w{window}{gui}{img}, 0, 1, 0);

    # Create 1st label
    $w{window}{gui}{lblup} = Gtk3::Label->new();
    $w{window}{gui}{hbox}->pack_start($w{window}{gui}{lblup}, 1, 1, 0);
    $w{window}{gui}{lblup}->set_markup($lblup);

    # Single input field: since F2 the name always equals the title, so the
    # dialog asks for the value once; callers store it under both keys.
    # Create an HBox to contain a label and an entry
    $w{window}{gui}{hbox2} = Gtk3::HBox->new(0, 0);
    $w{window}{data}->get_content_area->pack_start($w{window}{gui}{hbox2}, 0, 1, 0);
    $w{window}{gui}{hbox2}->set_border_width(5);

    # Create label
    $w{window}{gui}{lbl2} = Gtk3::Label->new();
    $w{window}{gui}{hbox2}->pack_start($w{window}{gui}{lbl2}, 0, 1, 0);
    $w{window}{gui}{lbl2}->set_text(_t('Enter new TITLE '));

    # Create the entry widget
    $w{window}{gui}{entry2} = Gtk3::Entry->new();
    $w{window}{gui}{hbox2}->pack_start($w{window}{gui}{entry2}, 1, 1, 0);
    $w{window}{gui}{entry2}->set_text($prefill);
    $w{window}{gui}{entry2}->set_width_chars(30);
    $w{window}{gui}{entry2}->set_activates_default(1);

    # Show the window (in a modal fashion)
    $w{window}{data}->show_all();
    my $ok = $w{window}{data}->run();

    if ($ok eq 'ok') {
        $new_value = $w{window}{gui}{entry2}->get_chars(0, -1);
        $new_value =~ s/^\s+//go;
        $new_value =~ s/\s+$//go;
        $new_value = undef if $new_value eq '';
    }

    $w{window}{data}->destroy();
    while (Gtk3::events_pending) {
        Gtk3::main_iteration;
    }

    return $new_value;
}

sub _wPopUpMenu {
    my $mref = shift;
    our $event = shift;
    my $below = shift // '0';
    my $ref = shift // '0';

    if (defined $WIDGET_POPUP && $WIDGET_POPUP->get_visible()) {
        return 1;
    }

    our $jari = -1;
    my @array;
    my %props;
    my %icons;

    my $xml = "<ui>\n<popup name='Menu' accelerators='true'>\n";
    $xml .= _buildMenuData(\@array, $mref, \%props, '', \%icons);
    $xml .= "</popup>\n</ui>";

    my $actions = Gtk3::ActionGroup->new('Actions');
    $actions->add_actions(\@array, undef);

    my $ui = Gtk3::UIManager->new();
    $ui->set_add_tearoffs(1);
    $ui->insert_action_group($actions, 0);

    $ui->add_ui_from_string($xml);

    foreach my $path (keys %props) {
        foreach my $prop (keys %{$props{$path}}) {
            $ui->get_widget('/Menu' . $path)->set($prop, $props{$path}{$prop});
        }
    }

    # The stock-id path through UIManager is dead in GTK3: stock items were
    # removed and GtkAction only mirrors stock-id into the widget when
    # use-action-appearance is on, so menu items would never show an icon.
    # Every <menuitem> proxy is a GtkImageMenuItem (gtkaction.c
    # menu_item_type), so items that declare a logical_icon get a real 16x16
    # pixbuf from PACIcons instead; items without it stay icon-less.
    eval {
        require PACIcons;
        foreach my $path (keys %icons) {
            my $w = $ui->get_widget('/Menu' . $path);
            next unless defined $w && $w->can('set_image');
            $w->set_image(PACIcons::icon_image($icons{$path}{logical}, $icons{$path}{stock}, 'menu'));
            $w->set_always_show_image(1) if $w->can('set_always_show_image');
        }
        1;
    } or do {
        print STDERR "WARN: could not apply popup-menu icons: $@";
    };

    $WIDGET_POPUP = $ui->get_widget('/Menu');
    $WIDGET_POPUP->show_all();
    if ($ref) {
        return $WIDGET_POPUP;
    }

    if (defined $event) {
        $WIDGET_POPUP->popup(undef, undef, ($below ? \&_pos : undef), undef, $event->button, $event->time);
    } else {
        $WIDGET_POPUP->popup(undef, undef, undef, undef, 0, 0);
    }

    sub _buildMenuData {
        my $menu_array = shift;
        my $mref = shift;
        my $props = shift;
        my $path = shift // '';
        my $icons = shift;

        my $xml = '';

        for my $m (@{$mref}) {
            my $label = $$m{label} // '';
            my $sensitive = $$m{sensitive} // 1;
            my $tooltip = $$m{tooltip} // '';

            if (!$$m{shortcut}) {
                $$m{shortcut} = '';
            }

            my $label_orig =  __text($label);
            $label =~ s/\//__backslash__/go;
            my $pre_path = $path;

            ++$jari;
            if ($$m{separator}) {
                $xml .= "<separator/>\n";
            } elsif ($$m{submenu}) {
                $xml .= qq|<menu action="MenuParent@{[__($label)]}:$jari:EndMenuParent">\n|;
                push(@{$menu_array}, ["MenuParent$label:$jari:EndMenuParent", $$m{stockicon}, $label_orig]);

                $path .= "/MenuParent$label:$jari:EndMenuParent";
                $$props{$path}{sensitive} = $sensitive;
                $$props{$path}{tooltip_text} = $tooltip;
                $$props{$path}{use_underline} = 0;
                if ($$m{logical_icon}) {
                    $$icons{$path}{logical} = $$m{logical_icon};
                    $$icons{$path}{stock}   = $$m{stockicon};
                }

                $xml .= _buildMenuData($menu_array, $$m{submenu}, $props, $path, $icons);
                $xml .= "</menu>\n";
            } else {
                $xml .= qq|<menuitem action="MenuItem@{[__($label)]}:$jari:EndMenuItem"/>\n|;
                push(@{$menu_array}, [
                    "MenuItem$label:$jari:EndMenuItem",
                    $$m{stockicon},
                    $label_orig, $$m{shortcut},
                    $$m{tooltip},
                    sub {&{$$m{code}};}
                ]);

                $path .= "/MenuItem$label:$jari:EndMenuItem";
                $$props{$path}{sensitive} = $sensitive;
                $$props{$path}{tooltip_text} = $tooltip;
                $$props{$path}{use_underline} = 0;
                if ($$m{logical_icon}) {
                    $$icons{$path}{logical} = $$m{logical_icon};
                    $$icons{$path}{stock}   = $$m{stockicon};
                }
            }

            $path = $pre_path;
        }

        return $xml;
    }

    sub _pos {
        my $h = $_[0]->size_request->height;
        my $ymax = $event->get_screen()->get_height();
        my ($x, $y) = $event->window->get_origin();
        my $dy = $event->window->get_height();

        # Over the event widget
        if ($dy + $y + $h > $ymax) {
            $y -= $h;
            if ($y < 0) {
                $y = 0;
            }
        # Below the event widget
        } else {
            $y += $dy;
        }

        return $x, $y;
    }
 }

# Resolve the GTK message type and the CSS class for a message dialog.
# An explicit $msg_type wins over the /error/i text heuristic; an
# explicitly passed $class wins over the w-error sync that an explicit
# $msg_type of GTK_MESSAGE_ERROR triggers.  With neither, ERROR is
# inferred from the text and the default is WARNING - and on that
# heuristic path the inferred w-error replaces even an explicitly passed
# $class (legacy behaviour, preserved and pinned by the resolution test).
# Private helper (not exported), extracted from _wMessage so the
# resolution is covered by a headless test.
sub _message_style {
    my ($msg, $class, $msg_type) = @_;
    my $class_given = defined $class;
    $class //= 'w-warning';
    if (defined $msg_type) {
        # Explicit type: skip the text heuristic, but keep the CSS class in
        # sync so an ERROR dialog does not render with the warning style
        # (an explicitly passed $class still wins).
        $class = 'w-error' if !$class_given && $msg_type eq 'GTK_MESSAGE_ERROR';
    } elsif ($msg =~ /error/i) {
        $msg_type = 'GTK_MESSAGE_ERROR';
        $class = 'w-error';
    }
    $msg_type //= 'GTK_MESSAGE_WARNING';
    return ($msg_type, $class);
}

sub _wMessage {
    my $window = shift;
    my $msg = shift;
    my $modal = shift // 1;
    my $selectable = shift // 0;
    my $class = shift;
    # Optional explicit message type, 6th parameter: 'GTK_MESSAGE_ERROR',
    # 'GTK_MESSAGE_WARNING', 'GTK_MESSAGE_INFO', 'GTK_MESSAGE_QUESTION' or
    # 'GTK_MESSAGE_OTHER'. When omitted (undef), the legacy behaviour is
    # unchanged: WARNING by default, ERROR (with the w-error class) when the
    # message text matches /error/i. When given, it wins over that heuristic.
    my $msg_type = shift;

    if (defined $window && ref $window ne 'Gtk3::Window') {
        print STDERR "WARN: Wrong parent parameter received _wMessage ",ref $window,"\n";
        undef $window;
    }
    if (!$window) {
        $window = $PACMain::FUNCS{_MAIN}{_GUI}{main};
    }
    ($msg_type, $class) = _message_style($msg, $class, $msg_type);
    my $windowConfirm = Gtk3::MessageDialog->new(
        $window,
        'GTK_DIALOG_DESTROY_WITH_PARENT',
        $msg_type,
        'none',
        ''
    );
    $windowConfirm->set_decorated(0);
    $windowConfirm->get_style_context()->add_class($class);
    $windowConfirm->set_markup($msg);
    $windowConfirm->set_icon_name('asbru-app-big');
    $windowConfirm->set_title("$APPNAME : " . _t('Message'));

    # The message can be selected by user (eg for copy/paste)
    if ($selectable) {
        $windowConfirm->get_message_area()->foreach(sub {
            my $child = shift;
            if (ref($child) eq 'Gtk3::Label') {
                $child->set_selectable(1);
            }
        });
    }

    if ($modal) {
        my $btn_ok = Gtk3::Button->new(); $btn_ok->set_image(_createIcon('object-select-symbolic','gtk-ok')); $btn_ok->set_always_show_image(1); $btn_ok->set_label(_t('OK')); $windowConfirm->add_action_widget($btn_ok,'ok');
        $windowConfirm->show_all();
        my $close = $windowConfirm->run();
        $windowConfirm->destroy();
    } else {
        $windowConfirm->show_all();
        while (Gtk3::events_pending()) {
            Gtk3::main_iteration();
        }
    }

    return $windowConfirm;
}

# Exception safety + re-entrancy (crypt review #5): the event pump further
# down (events_pending/main_iteration) runs arbitrary queued callbacks while
# the dialog is up, and any of them may die.  Before this guard a death left
# the %WINDOWPROGRESS singleton half-built or hidden-but-alive, and the next
# _wProgress() call reused that broken state.  On any exception the window is
# destroyed and every slot freed so the next call rebuilds cleanly; the
# exception is re-raised unchanged.  On normal exit the singleton is kept (the
# closing call hides it and later operations reuse the window), exactly as
# before.  Together with the _saveConfiguration() re-entrancy guard
# (PACMain.pm) this removes the known path where a re-entrant save clobbered
# the shared progress window mid-flight.  The body below is unchanged except
# for its closing return (now an assignment plus a "; 1" sentinel, so the
# success flag never depends on $@ stringification), so the normal-exit
# behaviour and the return contract ($WINDOWPROGRESS{_RET}: 1 = not
# cancelled, 0 = user dismissed) are untouched.
sub _wProgressCleanup {
    my $gui = delete $WINDOWPROGRESS{_GUI};
    %WINDOWPROGRESS = ();
    # destroy() must never mask the exception that triggered the cleanup
    # (review follow-up, batch 3): a Glib fatal during destruction would
    # otherwise replace it.  The state is already consistent at this point
    # (_GUI deleted, every slot freed), so swallowing here is safe.
    eval { $gui->destroy() if defined $gui; };
    warn "WARN: progress window cleanup failed: $@" if $@;
    return;
}

sub _wProgress {
    my $window = shift;
    my $title = shift;
    my $msg = shift;
    my $progress = shift;
    # Optional explicit headline (markup) for this run.  Without it the
    # generic "Please, wait..." label is used; callers that know what they
    # are doing (the save path) pass their own, so the window states the
    # operation instead of just asking the user to wait.
    my $label = shift;

    # Sentinel (review follow-up, batch 3): the eval BLOCK ends with "; 1"
    # (the closing return below became an assignment to $wp_ret), so success
    # is recognised independently of $@ instead of relying on every die value
    # stringifying to a truthy $@ (true on the target Perl, but not a
    # guarantee the wrapper should depend on).
    my ($wp_ok, $wp_ret);
    $wp_ok = eval {
    $WINDOWPROGRESS{_RET} = 1;

    if (! defined $WINDOWPROGRESS{_GUI}) {
        $WINDOWPROGRESS{_GUI} = Gtk3::Window->new();

        $WINDOWPROGRESS{_GUI}->set_position('center');
        $WINDOWPROGRESS{_GUI}->set_icon_name('asbru-app-big');
        $WINDOWPROGRESS{_GUI}->set_size_request('400', '150');
        $WINDOWPROGRESS{_GUI}->set_resizable(0);
        if (defined $window) {
            $WINDOWPROGRESS{_GUI}->set_transient_for($window);
        }
        $WINDOWPROGRESS{_GUI}->set_modal(1);

        $WINDOWPROGRESS{vbox} = Gtk3::VBox->new(0, 0);
        $WINDOWPROGRESS{_GUI}->add($WINDOWPROGRESS{vbox});

        $WINDOWPROGRESS{lbl1} = Gtk3::Label->new();
        $WINDOWPROGRESS{vbox}->pack_start($WINDOWPROGRESS{lbl1}, 0, 1, 5);

        $WINDOWPROGRESS{pb} = Gtk3::ProgressBar->new();
        $WINDOWPROGRESS{pb}->set_show_text(1);
        $WINDOWPROGRESS{vbox}->pack_start($WINDOWPROGRESS{pb}, 1, 1, 5);

        $WINDOWPROGRESS{sep} = Gtk3::HSeparator->new();
        $WINDOWPROGRESS{vbox}->pack_start($WINDOWPROGRESS{sep}, 0, 1, 5);

    $WINDOWPROGRESS{btnCancel} = Gtk3::Button->new(); $WINDOWPROGRESS{btnCancel}->set_image(_createIcon('window-close-symbolic','gtk-cancel')); $WINDOWPROGRESS{btnCancel}->set_always_show_image(1);
        $WINDOWPROGRESS{vbox}->pack_start($WINDOWPROGRESS{btnCancel}, 0, 1, 5);

        $WINDOWPROGRESS{_GUI}->signal_connect('delete_event' => sub {return 1;});
        $WINDOWPROGRESS{btnCancel}->signal_connect('clicked' => sub {
            $WINDOWPROGRESS{_RET} = 0;
            $WINDOWPROGRESS{_GUI}->hide();
            return 1;
        });
    }

    $WINDOWPROGRESS{_GUI}->set_icon_name('asbru-app-big');
    # Cache the last title: the save path calls this per field with the
    # same title, and re-setting an identical title is a wasted GTK
    # refresh (review follow-up).  The cache lives in %WINDOWPROGRESS, so
    # _wProgressCleanup() frees it together with the window.
    my $full_title = "$APPNAME (v$APPVERSION) : $title";
    if (!defined $WINDOWPROGRESS{_TITLE}
        || $WINDOWPROGRESS{_TITLE} ne $full_title) {
        $WINDOWPROGRESS{_GUI}->set_title($full_title);
        $WINDOWPROGRESS{_TITLE} = $full_title;
    }

    if ($progress) {
        my ($partial, $total) = split('/', $progress);

        $WINDOWPROGRESS{lbl1}->set_markup(
            defined $label ? $label : _t('<b>Please, wait...</b>'));
        # The bar carries the message plus the "done/total" counts: the
        # fraction alone is too coarse to tell a slow-but-working save from
        # a hung window.
        $WINDOWPROGRESS{pb}->set_text(
            defined $msg ? "$msg  $progress" : $progress);
        # Guard the division: a malformed 'k/0' progress string must not
        # raise "Illegal division by zero" inside the save path.
        $WINDOWPROGRESS{pb}->set_fraction($partial / $total)
            if defined $partial && defined $total && $total > 0;

        # show_all() only when the window is not visible: with chunk => 1
        # the save path refreshes the dialog per field, and re-showing an
        # already visible window is pure overhead (review follow-up).  The
        # closing call hides the window, so the next run shows it again.
        $WINDOWPROGRESS{_GUI}->show_all()
            unless $WINDOWPROGRESS{_GUI}->get_visible();

        while (Gtk3::events_pending()) {
            Gtk3::main_iteration();
        }
    } else {
        $WINDOWPROGRESS{_GUI}->hide();
    }

    $wp_ret = $WINDOWPROGRESS{_RET};
    1;
    };
    my $wp_err = $@;
    if (!$wp_ok) {
        _wProgressCleanup();
        die $wp_err;
    }
    return $wp_ret;
}

sub _wConfirm {
    my $window = shift;
    my $msg = shift;
    my $default = shift // 'no';

    if (!$window) {
        $window = $PACMain::FUNCS{_MAIN}{_GUI}{main};
    }
    # Why no Gtk3::MessageDialog->new_with_markup() available??
    if (defined $window && ref $window ne 'Gtk3::Window') {
        print STDERR "WARN: Wrong parent parameter received _wMessage ",ref $window,"\n";
        undef $window;
    }
    if (!$window) {
        $window = $PACMain::FUNCS{_MAIN}{_GUI}{main};
    }
    my $windowConfirm = Gtk3::MessageDialog->new(
        $window,
        'GTK_DIALOG_DESTROY_WITH_PARENT',
        'GTK_MESSAGE_QUESTION',
        'none',
        ''
    );
    $windowConfirm->set_decorated(0);
    $windowConfirm->get_style_context()->add_class('w-confirm');
    $windowConfirm->set_markup($msg);
    my $btn_no = Gtk3::Button->new(); $btn_no->set_image(_createIcon('window-close-symbolic','gtk-cancel')); $btn_no->set_always_show_image(1); $btn_no->set_label(_t('No')); my $btn_yes = Gtk3::Button->new(); $btn_yes->set_image(_createIcon('object-select-symbolic','gtk-ok')); $btn_yes->set_always_show_image(1); $btn_yes->set_label(_t('Yes')); $windowConfirm->add_action_widget($btn_no,'no'); $windowConfirm->add_action_widget($btn_yes,'yes');
    # add_action_widget() does not mark buttons as default-capable; without
    # this, set_default_response() triggers:
    # Gtk-CRITICAL: gtk_widget_grab_default: assertion
    # 'gtk_widget_get_can_default (widget)' failed
    foreach my $btn ($btn_no, $btn_yes) {
        $btn->set_can_default(1);
        $btn->set_receives_default(1);
    }
    $windowConfirm->set_icon_name('asbru-app-big');
    $windowConfirm->set_title(_t('Confirm action') . " : $APPNAME");
    $windowConfirm->set_default_response($default);

    $windowConfirm->show_all();
    my $close = $windowConfirm->run();
    $windowConfirm->destroy();

    return ($close eq 'yes');
}

sub _wYesNoCancel {
    my $window = shift;
    my $msg = shift;

    # Why no Gtk3::MessageDialog->new_with_markup() available??
    if (!$window) {
        $window = $PACMain::FUNCS{_MAIN}{_GUI}{main};
    }
    my $windowConfirm = Gtk3::MessageDialog->new(
        $window,
        'GTK_DIALOG_DESTROY_WITH_PARENT',
        'GTK_MESSAGE_QUESTION',
        'none',
        ''
    );
    $windowConfirm->set_decorated(0);
    $windowConfirm->get_style_context()->add_class('w-confirm');
    $windowConfirm->set_markup($msg);
    my $btn_cancel = Gtk3::Button->new(); $btn_cancel->set_image(_createIcon('window-close-symbolic','gtk-cancel')); $btn_cancel->set_always_show_image(1); $btn_cancel->set_label(_t('Cancel')); my $btn_no = Gtk3::Button->new(); $btn_no->set_image(_createIcon('window-close-symbolic','gtk-no')); $btn_no->set_always_show_image(1); $btn_no->set_label(_t('No')); my $btn_yes = Gtk3::Button->new(); $btn_yes->set_image(_createIcon('object-select-symbolic','gtk-yes')); $btn_yes->set_always_show_image(1); $btn_yes->set_label(_t('Yes')); $windowConfirm->add_action_widget($btn_cancel,'cancel'); $windowConfirm->add_action_widget($btn_no,'no'); $windowConfirm->add_action_widget($btn_yes,'yes');
    foreach my $btn ($btn_cancel, $btn_no, $btn_yes) {
        $btn->set_can_default(1);
        $btn->set_receives_default(1);
    }
    $windowConfirm->set_icon_name('asbru-app-big');
    $windowConfirm->set_title(_t('Confirm action') . " : $APPNAME");

    $windowConfirm->show_all();
    my $close = $windowConfirm->run();
    $windowConfirm->destroy();

    return (($close eq 'delete-event') || ($close eq 'cancel')) ? 'cancel' : $close;
}

sub _wSetPACPassword {
    my $self = shift;
    my $ask_old = shift // 0;

    # Ask for old password
    if ($ask_old) {
        my $old_pass = _wEnterValue($$self{_WINDOWCONFIG}, _t('GUI Password Change'), _t("Please, enter <b>OLD</b> GUI Password..."), undef, 0, 'asbru-protected');
        if (!defined $old_pass) {
            return 0;
        }

        if ($CIPHER->encrypt_hex($old_pass) ne $$self{_CFG}{'defaults'}{'gui password'}) {
            _wMessage($$self{_WINDOWCONFIG}, _t("ERROR: Wrong <b>OLD</b> password!!"));
            return 0;
        }
    }

    # Ask for new password
    my $new_pass1 = _wEnterValue($$self{_WINDOWCONFIG}, _t('<b>GUI Password Change</b>'), _t("Please, enter <b>NEW</b> GUI Password..."), undef, 0, 'asbru-protected');
    if (!defined $new_pass1) {
        return 0;
    }

    # Re-type new password
    my $new_pass2 = _wEnterValue($$self{_WINDOWCONFIG}, _t('<b>GUI Password Change</b>'), _t("Please, <b>confirm NEW</b> GUI Password..."), undef, 0, 'asbru-protected');
    if (!defined $new_pass2) {
        return 0;
    }

    if ($new_pass1 ne $new_pass2) {
        _wMessage($$self{_WINDOWCONFIG}, _t('<b>ERROR</b>: Provided <b>NEW</b> passwords <span color="red"><b>DO NOT MATCH</b></span>!!!'));
        return 0;
    }

    $$self{_CFG}{'defaults'}{'gui password'} = $CIPHER->encrypt_hex($new_pass1);
    $PACMain::FUNCS{_MAIN}->_setCFGChanged(1);

    return 1;
}

# F2: keep auto-generated descriptions in sync when a node is renamed (tree
# rename, connection card).  Only rewrites descriptions that still carry the
# auto-generated text - in the current locale or in the legacy English form -
# so user-written descriptions are never touched.  $old_name is the node name
# from before the rename; the new name is read back from the cfg.
sub _syncAutoDescription {
    my ($cfg, $uuid, $old_name) = @_;

    my $new_name = $$cfg{'environments'}{$uuid}{'name'} // '';
    my $desc = $$cfg{'environments'}{$uuid}{'description'} // '';
    my $is_group = $$cfg{'environments'}{$uuid}{'_is_group'};

    my $old_conn_desc  = sprintf(_t("Connection with '%s'"), $old_name);
    my $old_group_desc = sprintf(_t("Connection group '%s'"), $old_name);
    if ($desc eq $old_conn_desc || $desc eq "Connection with '$old_name'") {
        $$cfg{'environments'}{$uuid}{'description'} = sprintf(_t("Connection with '%s'"), $new_name);
    } elsif ($is_group && ($desc eq $old_group_desc || $desc eq "Connection group '$old_name'")) {
        $$cfg{'environments'}{$uuid}{'description'} = sprintf(_t("Connection group '%s'"), $new_name);
    }

    return 1;
}

sub _cfgSanityCheck {
    my $cfg = shift;

    defined $$cfg{'defaults'} or $$cfg{'defaults'} = {};
    # Interface language: 'auto' follows the system locale (Russian when the
    # system is Russian, English otherwise); 'ru'/'it'/'en' force a catalog.
    $$cfg{'defaults'}{'language'} //= 'auto';
    # Ensure new theming keys exist (system theming support)
    $$cfg{'defaults'}{'theme'} //= 'default';
    # Don't invent a value for the override; only keep if already set
    if (exists $$cfg{'defaults'}{'system icon theme override'}) {
        $$cfg{'defaults'}{'system icon theme override'} = $$cfg{'defaults'}{'system icon theme override'}; # no-op retain
    }

    $$cfg{'defaults'}{'version'} //= $APPVERSION;
    $$cfg{'defaults'}{'config version'} //= 1;
    #$$cfg{'defaults'}{'config location'} //= $ENV{"ASBRU_CFG"};
    $$cfg{'defaults'}{'auto accept key'} //= 1;
    $$cfg{'defaults'}{'show screenshots'} //= 1;
    $$cfg{'defaults'}{'back color'} //= '#000000000000';
    $$cfg{'defaults'}{'close terminal on disconnect'} //= '';
    $$cfg{'defaults'}{'max retry on disconnect'} //= 50;
    my $close_to_tray = $$cfg{'defaults'}{'close to tray'};
    $$cfg{'defaults'}{'close to tray'} =
        (defined $close_to_tray && $close_to_tray =~ /^\s*(?:1|true|yes|on)\s*$/i) ? 1 : 0;
    $$cfg{'defaults'}{'color black'} //= '#000000000000';
    $$cfg{'defaults'}{'color blue'} //=  '#34346565a4a4';
    $$cfg{'defaults'}{'color bright black'} //=  '#555557575353';
    $$cfg{'defaults'}{'color bright blue'} //=  '#72729f9fcfcf';
    $$cfg{'defaults'}{'color bright cyan'} //=  '#3434e2e2e2e2';
    $$cfg{'defaults'}{'color bright green'} //=  '#8a8ae2e23434';
    $$cfg{'defaults'}{'color bright magenta'} //=  '#adad7f7fa8a8';
    $$cfg{'defaults'}{'color bright red'} //=  '#efef29292929';
    $$cfg{'defaults'}{'color bright white'} //=  '#eeeeeeeeecec';
    $$cfg{'defaults'}{'color bright yellow'} //=  '#fcfce9e94f4f';
    $$cfg{'defaults'}{'color cyan'} //=  '#060698209a9a';
    $$cfg{'defaults'}{'color green'} //=  '#4e4e9a9a0606';
    $$cfg{'defaults'}{'color magenta'} //=  '#757550507b7b';
    $$cfg{'defaults'}{'color red'} //=  '#cccc00000000';
    $$cfg{'defaults'}{'color white'} //=  '#d3d3d7d7cfcf';
    $$cfg{'defaults'}{'color yellow'} //=  '#c4c4a0a00000';
    $$cfg{'defaults'}{'command prompt'} //= $DEFAULT_COMMAND_PROMPT;
    $$cfg{'defaults'}{'username prompt'} //= $DEFAULT_USERNAME_PROMPT;
    $$cfg{'defaults'}{'password prompt'} //= $DEFAULT_PASSWORD_PROMPT;
    $$cfg{'defaults'}{'hostkey changed prompt'} //= $DEFAULT_HOSTKEYCHANGED_PROMPT;
    $$cfg{'defaults'}{'press any key prompt'} //= $DEFAULT_PRESSANYKEY_PROMPT;
    $$cfg{'defaults'}{'remote host changed prompt'} //= $DEFAULT_REMOTEHOSTCHANGED_PROMPT;
    $$cfg{'defaults'}{'sudo prompt'} //= '[__PAC__SUDO__PROMPT__]';
    $$cfg{'defaults'}{'sudo password'} //= '<<ASK_PASS>>';
    $$cfg{'defaults'}{'sudo show password'} //= 0;
    $$cfg{'defaults'}{'cursor shape'} //= 'block';
    $$cfg{'defaults'}{'debug'} //= 0;
    $$cfg{'defaults'}{'tabs in main window'} //= 1;
    $$cfg{'defaults'}{'auto hide connections list'} //= 0;
    $$cfg{'defaults'}{'auto hide button bar'}     //= 0;
    $$cfg{'defaults'}{'hide on connect'} //= 0;
    $$cfg{'defaults'}{'force split tabs to 50%'} //= 0;
    $$cfg{'defaults'}{'open connections in tabs'} //= 1;
    $$cfg{'defaults'}{'proxy ip'} //= '';
    $$cfg{'defaults'}{'proxy pass'} //= '';
    $$cfg{'defaults'}{'proxy port'} //= 8080;
    $$cfg{'defaults'}{'proxy user'} //= '';
    $$cfg{'defaults'}{'shell binary'} //= $ENV{'SHELL'} // '/bin/bash';
    $$cfg{'defaults'}{'shell options'} //= ($ENV{'SHELL'} ? '' : '-login');
    $$cfg{'defaults'}{'shell directory'} //= $ENV{'HOME'};
    $$cfg{'defaults'}{'tabs position'} //= 'top';
    $$cfg{'defaults'}{'auto save'} //= 1;
    $$cfg{'defaults'}{'save on exit'} //= 0;
    $$cfg{'defaults'}{'start iconified'} //= 0;
    $$cfg{'defaults'}{'start maximized'} //= 0;
    $$cfg{'defaults'}{'start main maximized'} //= 0;
    $$cfg{'defaults'}{'start at session startup'} //= 0;
    $$cfg{'defaults'}{'remember main size'} //= 1;
    $$cfg{'defaults'}{'show commands box'} = defined $$cfg{'defaults'}{'show commands box'} ? ($$cfg{'defaults'}{'show commands box'} || '0') : 0;
    $$cfg{'defaults'}{'show global commands box'} //= 0;
    $$cfg{'defaults'}{'terminal backspace'} //= 'auto';
    $$cfg{'defaults'}{'terminal transparency'} //= 0;
    $$cfg{'defaults'}{'terminal support transparency'} //= $$cfg{'defaults'}{'terminal transparency'} > 0;
    # DejaVu Sans Mono renders both Cyrillic and Latin and is available on
    # virtually every Linux distribution.
    $$cfg{'defaults'}{'terminal font'} //= 'DejaVu Sans Mono 11';
    # Migrate the old cramped default so existing configurations also benefit.
    if (($$cfg{'defaults'}{'terminal font'} // '') =~ /^\s*monospace\s+9\s*$/i) {
        $$cfg{'defaults'}{'terminal font'} = 'DejaVu Sans Mono 11';
    }
    $$cfg{'defaults'}{'terminal character encoding'} //= 'UTF-8';
    $$cfg{'defaults'}{'terminal scrollback lines'} //= 5000;
    $$cfg{'defaults'}{'terminal windows hsize'} //= 800;
    $$cfg{'defaults'}{'terminal windows vsize'} //= 600;
    $$cfg{'defaults'}{'terminal show status bar'} //= 1;
    $$cfg{'defaults'}{'text color'} //= '#cc62cc62cc62';
    $$cfg{'defaults'}{'bold color'} //= $$cfg{'defaults'}{'text color'};
    $$cfg{'defaults'}{'bold color like text'} //= 1;
    $$cfg{'defaults'}{'connected color'} //= '#0CBA00'; # mid-green
    $$cfg{'defaults'}{'disconnected color'} //= '#FF0000'; # red
    $$cfg{'defaults'}{'new data color'} //= '#0088FF'; # blue
    $$cfg{'defaults'}{'timeout command'} //= 60;
    $$cfg{'defaults'}{'timeout connect'} //= 40;
    $$cfg{'defaults'}{'use bw icon'} //= 0;
    $$cfg{'defaults'}{'confirm exit'} //= 1;
    $$cfg{'defaults'}{'use proxy'} //= 0;
    $$cfg{'defaults'}{'use system proxy'} //= 1;
    $$cfg{'defaults'}{'save session logs'} //= 0;
    $$cfg{'defaults'}{'session log pattern'} //= '<UUID>_<NAME>_<DATE_Y><DATE_M><DATE_D>_<TIME_H><TIME_M><TIME_S>.txt';
    $$cfg{'defaults'}{'session logs folder'} //= "$CFG_DIR/session_logs";
    $$cfg{'defaults'}{'session logs amount'} //= 10;
    $$cfg{'defaults'}{'screenshots external viewer'} //= '/usr/bin/xdg-open';
    $$cfg{'defaults'}{'screenshots use external viewer'}//= 0;
    $$cfg{'defaults'}{'sort groups first'} //= 1;
    $$cfg{'defaults'}{'word characters'} //= '-.:_/';
    $$cfg{'defaults'}{'show tray icon'} //= 1;
    $$cfg{'defaults'}{'unsplit disconnected terminals'} //= 0;
    $$cfg{'defaults'}{'confirm chains'} //= 1;
    $$cfg{'defaults'}{'skip first chain expect'} //= 1;
    $$cfg{'defaults'}{'enable tree lines'} //= 0;
    $$cfg{'defaults'}{'show tree titles'} //= 1;
    #DevNote: option currently disabled
    $$cfg{'defaults'}{'check versions at start'} //= 0;
    $$cfg{'defaults'}{'show statistics'} //= 1;
    $$cfg{'defaults'}{'protected color'} //= '#FFB022'; #orange
    $$cfg{'defaults'}{'protected set'} //= 'background';
    
    # AI-assisted modernization: Cosmic desktop integration defaults
    $$cfg{'defaults'}{'cosmic_workspace_tracking'} //= 0;
    $$cfg{'defaults'}{'cosmic_theme_monitoring'} //= 1;
    $$cfg{'defaults'}{'cosmic_use_system_theme'} //= 1;
    $$cfg{'defaults'}{'cosmic_panel_integration'} //= 1;
    if ($$cfg{'defaults'}{'version'} lt '4.5.0.1') {
        $$cfg{'defaults'}{'use gui password'} = 0;
        $$cfg{'defaults'}{'gui password'} = '';
    } else {
        $$cfg{'defaults'}{'use gui password'} //= 0;
        $$cfg{'defaults'}{'gui password'} //= '';
    }
    $$cfg{'defaults'}{'use gui password tray'} //= 0;
    $$cfg{'defaults'}{'autostart shell upon start'} //= 0;
    $$cfg{'defaults'}{'tree on right side'} //= 0;
    $$cfg{'defaults'}{'prevent mouse over show tree'} //= 1;
    $$cfg{'defaults'}{'start PAC tree on'} //= 'connections';
    $$cfg{'defaults'}{'show connections tooltips'} //= 0;
    $$cfg{'defaults'}{'hide connections submenu'} //= 0;
    $$cfg{'defaults'}{'tree font'} //= 'Normal';
    $$cfg{'defaults'}{'info font'} //= 'monospace';
    $$cfg{'defaults'}{'use login shell to connect'} //= 0;
    $$cfg{'defaults'}{'audible bell'} //= 0;
    $$cfg{'defaults'}{'when no more tabs'} //= 0;
    $$cfg{'defaults'}{'selection to clipboard'} //= 1;
    $$cfg{'defaults'}{'remove control chars'} //= 0;
    $$cfg{'defaults'}{'allow more instances'} //= 0;
    $$cfg{'defaults'}{'show favourites in unity'} //= 0;
    $$cfg{'defaults'}{'capture xterm title'} //= 0;
    $$cfg{'defaults'}{'tree overlay scrolling'} //= 1;

    $$cfg{'defaults'}{'global variables'} //= {};
    $$cfg{'defaults'}{'local commands'} //= [];
    $$cfg{'defaults'}{'remote commands'} //= [];
    $$cfg{'defaults'}{'auto cluster'} //= {};

    if (!defined $$cfg{'defaults'}{'keepass'}) {
        $$cfg{'defaults'}{'keepass'}{'database'} = '';
        $$cfg{'defaults'}{'keepass'}{'password'} = '';
        $$cfg{'defaults'}{'keepass'}{'use_keepass'} = 0;
    }

    $$cfg{'tmp'}{'changed'} = 0;

    $$cfg{'environments'}{'__PAC_SHELL__'}{'_protected'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'parent'} = '__PAC__ROOT__';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'name'} = "PACShell";
    $$cfg{'environments'}{'__PAC_SHELL__'}{'description'} = "A shell on the local machine";
    $$cfg{'environments'}{'__PAC_SHELL__'}{'title'} = 'Local';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'ip'} = 'bash';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'port'} = 22;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'user'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'pass'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'search pass on KPX'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'send slow'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'method'} = 'PACShell';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'auth fallback'} = 1;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'options'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'auth type'} = 'manual';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'public key'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'passphrase user'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'passphrase'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'use proxy'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'use proxy'} = '0';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'save session logs'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'session log pattern'} = 'PACShell_<DATE_Y><DATE_M><DATE_D>_<TIME_H><TIME_M><TIME_S>.txt';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'session logs folder'} = "$CFG_DIR/session_logs";
    $$cfg{'environments'}{'__PAC_SHELL__'}{'session logs amount'} = 10;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'use prepend command'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'prepend command'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'use postpend command'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'postpend command'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'quote command'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'quotepost command'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'send string active'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'send string txt'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'send string intro'} = 1;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'send string every'} = 60;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'send string only when idle'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'embed'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'mac'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'autoreconnect'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'remove control chars'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'startup launch'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'startup script'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'startup script name'} = '';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'favourite'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'autossh'} = 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'cluster'} = [];
    $$cfg{'environments'}{'__PAC_SHELL__'}{'variables'} = [];
    $$cfg{'environments'}{'__PAC_SHELL__'}{'screenshots'} = [];
    $$cfg{'environments'}{'__PAC_SHELL__'}{'local before'} = [];
    $$cfg{'environments'}{'__PAC_SHELL__'}{'expect'} = [];
    $$cfg{'environments'}{'__PAC_SHELL__'}{'local connected'} = [];
    $$cfg{'environments'}{'__PAC_SHELL__'}{'macros'} = [];
    $$cfg{'environments'}{'__PAC_SHELL__'}{'local after'} = [];
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'use tab back color'} //= 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'tab back color'} //= '#000000000000'; # Black
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'back color'} //= '#000000000000'; # Black
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'command prompt'} //= $DEFAULT_COMMAND_PROMPT;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'username prompt'} //= $DEFAULT_USERNAME_PROMPT;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'password prompt'} //= $DEFAULT_PASSWORD_PROMPT;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'cursor shape'} //= 'block';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'open in tab'} //= 1;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'terminal font'} //= 'DejaVu Sans Mono 11';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'terminal backspace'} //= 'auto';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'terminal select words'} //= '-.:_/';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'terminal character encoding'} //= 'UTF-8';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'terminal scrollback lines'} //= -2;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'terminal transparency'} //= 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'terminal window hsize'} //= 800;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'terminal window vsize'} //= 600;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'text color'} //= '#cc62cc62cc62';
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'bold color'} //= $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'text color'};
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'bold color like text'} //= 1;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'timeout command'} //= 40;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'timeout connect'} //= 40;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'use personal settings'} //= 0;
    $$cfg{'environments'}{'__PAC_SHELL__'}{'terminal options'}{'audible bell'} //= 0;

    foreach my $uuid (keys %{$$cfg{'environments'}}) {
        if ($uuid =~ /^HASH/go) {
            delete $$cfg{'environments'}{$uuid};
            next;
        } elsif($uuid =~ /^_tmp_/go) {
            delete $$cfg{'environments'}{$uuid};
            next;
        } elsif ($uuid =~ /^pacshell_PID/go) {
            delete $$cfg{'environments'}{$uuid};
            next;
        } elsif (! $uuid) {
            delete $$cfg{'environments'}{$uuid};
            next;
        } elsif (! defined $$cfg{'environments'}{$uuid}{'name'} && $uuid ne '__PAC__ROOT__') {
            delete $$cfg{'environments'}{$uuid};
            next;
        } elsif ($$cfg{'environments'}{$uuid}{'_is_group'}) {
            my $name = $$cfg{'environments'}{$uuid}{'name'};
            my $description = $$cfg{'environments'}{$uuid}{'description'};
            my $children = dclone($$cfg{'environments'}{$uuid}{'children'});
            my $parent = $$cfg{'environments'}{$uuid}{'parent'};
            my @screenshots = @{$$cfg{'environments'}{$uuid}{'screenshots'} // []};
            my $protected = $$cfg{'environments'}{$uuid}{'_protected'} // 0;
            delete $$cfg{'environments'}{$uuid};
            $$cfg{'environments'}{$uuid}{'_is_group'} = 1;
            $$cfg{'environments'}{$uuid}{'name'} = $name;
            $$cfg{'environments'}{$uuid}{'description'} = $description;
            $$cfg{'environments'}{$uuid}{'parent'} = $parent;
            $$cfg{'environments'}{$uuid}{'children'}  = $children;
            @{$$cfg{'environments'}{$uuid}{'screenshots'}} = @screenshots;
            $$cfg{'environments'}{$uuid}{'_protected'}  = $protected;

            next;
        }

        if (!defined $$cfg{'environments'}{$uuid}{'name'}) {
            next;
        }

        $$cfg{'environments'}{$uuid}{'_protected'} //= 0;
        $$cfg{'environments'}{$uuid}{'parent'} //= '__PAC__ROOT__';
        $$cfg{'environments'}{$uuid}{'description'} //= sprintf(_t("Connection with '%s'"), $$cfg{'environments'}{$uuid}{'name'});

        # Older versions always stored the English default text.  Translate it
        # on load so existing connections also show a localized description.
        my $auto_name = $$cfg{'environments'}{$uuid}{'name'};
        my $auto_desc = $$cfg{'environments'}{$uuid}{'description'};
        if (defined $auto_desc && defined $auto_name) {
            my $localized_conn  = sprintf(_t("Connection with '%s'"), $auto_name);
            my $localized_group = sprintf(_t("Connection group '%s'"), $auto_name);
            if ($auto_desc eq "Connection with '$auto_name'" && $localized_conn ne $auto_desc) {
                $$cfg{'environments'}{$uuid}{'description'} = $localized_conn;
            } elsif ($auto_desc eq "Connection group '$auto_name'" && $localized_group ne $auto_desc) {
                $$cfg{'environments'}{$uuid}{'description'} = $localized_group;
            }
        }
        # F2: name and title are a single value.  A missing OR empty title
        # falls back to the name; this must run before the 'KPX title regexp'
        # default below, which interpolates the title.
        if (!defined $$cfg{'environments'}{$uuid}{'title'} || $$cfg{'environments'}{$uuid}{'title'} eq '') {
            $$cfg{'environments'}{$uuid}{'title'} = $$cfg{'environments'}{$uuid}{'name'};
        }
        $$cfg{'environments'}{$uuid}{'ip'} //= '';
        $$cfg{'environments'}{$uuid}{'port'} = defined $$cfg{'environments'}{$uuid}{'port'} ? $$cfg{'environments'}{$uuid}{'port'} || '0' : 22;
        $$cfg{'environments'}{$uuid}{'user'} //= '';
        $$cfg{'environments'}{$uuid}{'pass'} //= '';
        $$cfg{'environments'}{$uuid}{'search pass on KPX'} //= 0;
        $$cfg{'environments'}{$uuid}{'KPX title regexp'} //= ".*$$cfg{'environments'}{$uuid}{'title'}.*";
        $$cfg{'environments'}{$uuid}{'send slow'} //= 0;
        $$cfg{'environments'}{$uuid}{'method'} //= 'SSH';
        if ($$cfg{'environments'}{$uuid}{'method'} =~ /^.*ssh.*$/go) {
            $$cfg{'environments'}{$uuid}{'method'} = 'SSH';
        }
        if ($$cfg{'environments'}{$uuid}{'method'} =~ /^.*sftp.*$/go) {
            $$cfg{'environments'}{$uuid}{'method'} = 'SFTP';
        }
        if ($$cfg{'environments'}{$uuid}{'method'} =~ /^.*telnet.*$/go) {
            $$cfg{'environments'}{$uuid}{'method'} = 'Telnet';
        }
        if ($$cfg{'environments'}{$uuid}{'method'} =~ /^.*ftp.*$/go) {
            $$cfg{'environments'}{$uuid}{'method'} = 'FTP';
        }
        if ($$cfg{'environments'}{$uuid}{'method'} =~ /^.*cu$/go) {
            $$cfg{'environments'}{$uuid}{'method'} = 'Serial (cu)';
        }
        if ($$cfg{'environments'}{$uuid}{'method'} =~ /^.*remote-tty.*$/go) {
            $$cfg{'environments'}{$uuid}{'method'} = 'Serial (remote-tty)';
        }
        if ($$cfg{'environments'}{$uuid}{'method'} =~ /^.*3270.*$/go) {
            $$cfg{'environments'}{$uuid}{'method'} = 'IBM 3270/5250';
        }
        if ($$cfg{'environments'}{$uuid}{'method'} eq 'RDP (Windows)') {
            $$cfg{'environments'}{$uuid}{'method'} = 'RDP (rdesktop)';
        }
        if ($$cfg{'environments'}{$uuid}{'method'} =~ /^.*vncviewer.*$/go) {
            $$cfg{'environments'}{$uuid}{'method'} = 'VNC';
        }
        if ($$cfg{'environments'}{$uuid}{'method'} =~ /^.*generic.*$/go) {
            $$cfg{'environments'}{$uuid}{'method'} = 'Generic Command';
        }
        $$cfg{'environments'}{$uuid}{'auth fallback'} //= 1;
        $$cfg{'environments'}{$uuid}{'options'} //= '';
        if ($$cfg{'environments'}{$uuid}{'method'} eq 'SSH') {
            $$cfg{'environments'}{$uuid}{'options'} =~ s/(-[DLR])\s+(.*?)\/(.*?)\/(.*?)\/(.*?)/$1 $2:$3:$4:$5/go;
        }
        if ($$cfg{'environments'}{$uuid}{'options'} =~ s/\s+\-o\s+\"IdentityFile(\s+|\s*=\s*)(.+)\"//gio) {
            my $idfile = $2;
            $$cfg{'environments'}{$uuid}{'auth type'} = 'publickey';
            $$cfg{'environments'}{$uuid}{'passphrase user'} //= $$cfg{'environments'}{$uuid}{'user'} // '';
            $$cfg{'environments'}{$uuid}{'passphrase'} //= $$cfg{'environments'}{$uuid}{'pass'} // '';
            $$cfg{'environments'}{$uuid}{'public key'} = $idfile;
        }
        $$cfg{'environments'}{$uuid}{'auth type'} //= $$cfg{'environments'}{$uuid}{'manual'} // '0' ? 'manual' : 'userpass';
        $$cfg{'environments'}{$uuid}{'public key'} //= '';
        $$cfg{'environments'}{$uuid}{'passphrase user'} //= '';
        $$cfg{'environments'}{$uuid}{'passphrase'} //= '';
        $$cfg{'environments'}{$uuid}{'use proxy'} //= 0;
        $$cfg{'environments'}{$uuid}{'use proxy'} ||= '0';
        $$cfg{'environments'}{$uuid}{'proxy ip'} //= '';
        $$cfg{'environments'}{$uuid}{'proxy port'} //= 8080;
        $$cfg{'environments'}{$uuid}{'proxy user'} //= '';
        $$cfg{'environments'}{$uuid}{'proxy pass'} //= '';
        $$cfg{'environments'}{$uuid}{'save session logs'} //= 0;
        $$cfg{'environments'}{$uuid}{'session log pattern'} //= '<UUID>_<NAME>_<DATE_Y><DATE_M><DATE_D>_<TIME_H><TIME_M><TIME_S>.txt';
        $$cfg{'environments'}{$uuid}{'session logs folder'} //= "$CFG_DIR/session_logs";
        $$cfg{'environments'}{$uuid}{'session logs amount'} //= 10;
        $$cfg{'environments'}{$uuid}{'use prepend command'} //= 0;
        $$cfg{'environments'}{$uuid}{'prepend command'} //= '';
        $$cfg{'environments'}{$uuid}{'use postpend command'} //= 0;
        $$cfg{'environments'}{$uuid}{'postpend command'} //= '';
        $$cfg{'environments'}{$uuid}{'quote command'} //= 0;
        $$cfg{'environments'}{$uuid}{'quotepost command'} //= 0;
        $$cfg{'environments'}{$uuid}{'send string active'} //= 0;
        $$cfg{'environments'}{$uuid}{'send string txt'} //= '';
        $$cfg{'environments'}{$uuid}{'send string intro'} //= 1;
        $$cfg{'environments'}{$uuid}{'send string every'} //= 60;
        $$cfg{'environments'}{$uuid}{'send string only when idle'} //= 0;
        $$cfg{'environments'}{$uuid}{'embed'} //= 0;
        $$cfg{'environments'}{$uuid}{'mac'} //= '';
        $$cfg{'environments'}{$uuid}{'autoreconnect'} //= 0;
        $$cfg{'environments'}{$uuid}{'startup launch'} //= 0;
        $$cfg{'environments'}{$uuid}{'startup script'} //= 0;
        $$cfg{'environments'}{$uuid}{'startup script name'} //= '';
        $$cfg{'environments'}{$uuid}{'favourite'} //= 0;
        $$cfg{'environments'}{$uuid}{'remove control chars'}//= 0;
        $$cfg{'environments'}{$uuid}{'autossh'} //= 0;
        $$cfg{'environments'}{$uuid}{'cluster'} //= [];
        $$cfg{'environments'}{$uuid}{'use sudo'} //= 0;

        if (! defined $$cfg{'environments'}{$uuid}{'variables'}) {
            $$cfg{'environments'}{$uuid}{'variables'} =[];
        } else {
            my $i = 0;
            foreach my $hash (@{$$cfg{'environments'}{$uuid}{'variables'}}) {
                if (! ref($hash)) {
                    delete $$cfg{'environments'}{$uuid}{'variables'}[$i];
                    $$cfg{'environments'}{$uuid}{'variables'}[$i]{'hide'} = 0;
                    $$cfg{'environments'}{$uuid}{'variables'}[$i]{'txt'} = $hash // '';
                } else {
                    $$hash{'hide'} //= 0;
                    $$hash{'txt'} //= '';
                }
                ++$i;
            }
        }

        if (! defined $$cfg{'environments'}{$uuid}{'screenshots'}) {
            $$cfg{'environments'}{$uuid}{'screenshots'} = [];
            if (defined $$cfg{'environments'}{$uuid}{'screenshot'}) {
                if (-f $$cfg{'environments'}{$uuid}{'screenshot'}) {
                    push(@{$$cfg{'environments'}{$uuid}{'screenshots'}}, $$cfg{'environments'}{$uuid}{'screenshot'});
                }
            }
            delete $$cfg{'environments'}{$uuid}{'screenshot'};
        } else {
            if (defined $$cfg{'environments'}{$uuid}{'screenshot'}) {
                delete $$cfg{'environments'}{$uuid}{'screenshot'};
            }
        }

        if (! defined $$cfg{'environments'}{$uuid}{'local before'}) {
            $$cfg{'environments'}{$uuid}{'local before'} = [];
        } else {
            my $i = 0;
            foreach my $hash (@{$$cfg{'environments'}{$uuid}{'local before'}}) {
                if (! ref($hash)) {
                    delete $$cfg{'environments'}{$uuid}{'local before'}[$i];
                    $$cfg{'environments'}{$uuid}{'local before'}[$i]{'default'} //= 1;
                    $$cfg{'environments'}{$uuid}{'local before'}[$i]{'ask'} = 1;
                    $$cfg{'environments'}{$uuid}{'local before'}[$i]{'command'} = $hash // '';
                } else {
                    $$hash{'ask'} //= 1;
                    $$hash{'default'} //= 1;
                    $$hash{'command'} //= '';
                }
                ++$i;
            }
        }

        if (! defined $$cfg{'environments'}{$uuid}{'expect'}) {
            $$cfg{'environments'}{$uuid}{'expect'} = [];
        } else {
            my $i = 0;
            foreach my $hash (@{$$cfg{'environments'}{$uuid}{'expect'}}) {
                if (! ref($hash)) {
                    delete $$cfg{'environments'}{$uuid}{'expect'}[$i];
                    $$cfg{'environments'}{$uuid}{'expect'}[$i]{'active'} = 1;
                    $$cfg{'environments'}{$uuid}{'expect'}[$i]{'expect'} = '';
                    $$cfg{'environments'}{$uuid}{'expect'}[$i]{'send'} = '';
                    $$cfg{'environments'}{$uuid}{'expect'}[$i]{'hidden'} = 0;
                    $$cfg{'environments'}{$uuid}{'expect'}[$i]{'return'} = 1;
                    $$cfg{'environments'}{$uuid}{'expect'}[$i]{'on_match'} = -1;
                    $$cfg{'environments'}{$uuid}{'expect'}[$i]{'on_fail'} = -1;
                    $$cfg{'environments'}{$uuid}{'expect'}[$i]{'time_out'} = -1;
                } else {
                    $$hash{'active'} //= 1;
                    $$hash{'expect'} //= '';
                    $$hash{'hidden'} //= 0;
                    $$hash{'send'} //= '';
                    $$hash{'return'} //= 1;
                    $$hash{'on_match'} //= -1;
                    $$hash{'on_fail'} //= -1;
                    $$hash{'time_out'} //= -1;
                }
                ++$i;
            }
        }

        if (! defined $$cfg{'environments'}{$uuid}{'local connected'}) {
            $$cfg{'environments'}{$uuid}{'local connected'} = [];
        } else {
            my $i = 0;
            foreach my $hash (@{$$cfg{'environments'}{$uuid}{'local connected'}}) {
                if (! ref($hash)) {
                    delete $$cfg{'environments'}{$uuid}{'local connected'}[$i];
                    $$cfg{'environments'}{$uuid}{'local connected'}[$i]{'confirm'} = 0;
                    $$cfg{'environments'}{$uuid}{'local connected'}[$i]{'txt'} = $hash // '';
                } else {
                    $$hash{'confirm'} //= 0;
                    $$hash{'txt'} //= '';
                }
                ++$i;
            }
        }

        if (! defined $$cfg{'environments'}{$uuid}{'macros'}) {
            $$cfg{'environments'}{$uuid}{'macros'} = [];
        } else {
            my $i = 0;
            foreach my $hash (@{$$cfg{'environments'}{$uuid}{'macros'}}) {
                if (! ref($hash)) {
                    delete $$cfg{'environments'}{$uuid}{'macros'}[$i];
                    $$cfg{'environments'}{$uuid}{'macros'}[$i]{'confirm'} = 0;
                    $$cfg{'environments'}{$uuid}{'macros'}[$i]{'intro'} = 1;
                    $$cfg{'environments'}{$uuid}{'macros'}[$i]{'txt'} = $hash // '';
                } else {
                    $$hash{'confirm'} //= 0;
                    $$hash{'intro'} //= 1;
                    $$hash{'txt'} //= '';
                }
                ++$i;
            }
        }

        if (! defined $$cfg{'environments'}{$uuid}{'local after'}) {
            $$cfg{'environments'}{$uuid}{'local after'} = [];
        } else {
            my $i = 0;
            foreach my $hash (@{$$cfg{'environments'}{$uuid}{'local after'}}) {
                if (! ref($hash)) {
                    delete $$cfg{'environments'}{$uuid}{'local after'}[$i];
                    $$cfg{'environments'}{$uuid}{'local after'}[$i]{'default'} = 1;
                    $$cfg{'environments'}{$uuid}{'local after'}[$i]{'ask'} = 1;
                    $$cfg{'environments'}{$uuid}{'local after'}[$i]{'command'} = $hash // '';
                } else {
                    $$hash{'ask'} //= 1;
                    $$hash{'default'} //= 1;
                    $$hash{'command'} //= '';
                }
                ++$i;
            }
        }
        if (! defined $$cfg{'environments'}{$uuid}{'terminal options'}) {
            $$cfg{'environments'}{$uuid}{'terminal options'}{'use tab back color'} = 0;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'tab back color'} = '#000000000000'; # Black
            $$cfg{'environments'}{$uuid}{'terminal options'}{'back color'} = '#000000000000'; # Black
            $$cfg{'environments'}{$uuid}{'terminal options'}{'command prompt'} = $DEFAULT_COMMAND_PROMPT;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'username prompt'} = $DEFAULT_USERNAME_PROMPT;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'password prompt'} = $DEFAULT_PASSWORD_PROMPT;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'cursor shape'}  = 'block';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'open in tab'} = 1;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal font'} = 'DejaVu Sans Mono 11';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal select words'} = '-.:_/';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal backspace'} = 'auto';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal character encoding'} = 'UTF-8';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal scrollback lines'} = -2;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal transparency'} = 0;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal window hsize'} = 800;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal window vsize'} = 600;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'text color'} = '#cc62cc62cc62';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'bold color'} = $$cfg{'environments'}{$uuid}{'terminal options'}{'text color'};
            $$cfg{'environments'}{$uuid}{'terminal options'}{'bold color like text'} = 1;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'timeout command'} = 40;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'timeout connect'} = 40;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'use personal settings'} = 0;
        } else {
            $$cfg{'environments'}{$uuid}{'terminal options'}{'use tab back color'} //= 0;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'tab back color'} //= '#000000000000'; # Black
            $$cfg{'environments'}{$uuid}{'terminal options'}{'back color'} //= '#000000000000'; # Black
            $$cfg{'environments'}{$uuid}{'terminal options'}{'command prompt'} //= $DEFAULT_COMMAND_PROMPT;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'username prompt'} //= $DEFAULT_USERNAME_PROMPT;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'password prompt'} //= $DEFAULT_PASSWORD_PROMPT;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'cursor shape'} //= 'block';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'open in tab'} //= 1;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal font'} //= 'DejaVu Sans Mono 11';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal select words'} //= '-.:_/';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal backspace'} //= 'auto';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal character encoding'} //= 'UTF-8';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal scrollback lines'} //= -2;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal transparency'} //= 0;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal window hsize'} //= 800;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal window vsize'} //= 600;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'text color'} //= '#cc62cc62cc62';
            $$cfg{'environments'}{$uuid}{'terminal options'}{'bold color'} //= $$cfg{'environments'}{$uuid}{'terminal options'}{'text color'};
            $$cfg{'environments'}{$uuid}{'terminal options'}{'bold color like text'} //= 1;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'timeout command'} //= 40;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'timeout connect'} //= 40;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'use personal settings'} //= 0;
            $$cfg{'environments'}{$uuid}{'terminal options'}{'audible bell'} //= 0;
        }

        # Upgrade the old default font saved by older versions.
        if (($$cfg{'environments'}{$uuid}{'terminal options'}{'terminal font'} // '') =~ /^\s*monospace\s+9\s*$/i) {
            $$cfg{'environments'}{$uuid}{'terminal options'}{'terminal font'} = 'DejaVu Sans Mono 11';
        }
    }

    return 1;
}

sub _cfgGetTmpSessions {
    my $cfg = shift;
    my %tmp;

    foreach my $uuid (keys %{$$cfg{'environments'}}) {
        if ($uuid =~ /^(HASH|_tmp_|pacshell_PID)/go) {
            $tmp{$uuid} = $$cfg{'environments'}{$uuid};
        }
    }

    return %tmp;
}

sub _cfgAddSessions {
    my $cfg = shift;
    my $tmp = shift;

    foreach my $uuid (keys %{$tmp}) {
        $$cfg{'environments'}{$uuid} = $tmp->{$uuid};
    }
}

sub _updateSSHToIPv6 {
    my $cmd_line = shift // '';

    my %hash;
    $hash{sshVersion} = 'any';
    $hash{ipVersion} = 'any';
    $hash{forwardX} = 1;
    $hash{useCompression} = 0;
    $hash{allowRemoteConnection} = 0;
    $hash{forwardAgent} = 0;
    $hash{otherOptions} = '';
    @{$hash{dynamicForward}} = ();
    @{$hash{forwardPort}} = ();
    @{$hash{remotePort}} = ();

    while ($cmd_line =~ s/\s*\-o\s+\"(.+)\"//go) {
        $hash{otherOptions} .= qq| -o "$1"|;
    }
    my @opts = split(/\s+-/, $cmd_line);
    foreach my $opt (@opts) {
        if ($opt eq '') {
            next;
        }
        $opt =~ s/\s+$//go;

        if ($opt =~ /^([1|2]$)/go) {
            $hash{sshVersion} = $1;
        }
        if ($opt =~ /^([4|6]$)/go) {
            $hash{ipVersion} = $1;
        }
        if ($opt =~ /^([X|x]$)/go) {
            $hash{forwardX} = $1 eq 'X' ? 1 : 0;
        }
        if ($opt eq 'C') {
            $hash{useCompression} = 1;
        }
        if ($opt eq 'g') {
            $hash{allowRemoteConnection} = 1;
        }
        if ($opt eq 'A') {
            $hash{forwardAgent} = 1;
        }

        while ($opt =~ /^D\s+([^\s]*:)*(\d+)$/go) {
            my %dynamic;
            ($dynamic{dynamicIP}, $dynamic{dynamicPort}) = ($1 // '', $2);
            $dynamic{dynamicIP} =~ s/:+//go;
            push(@{$hash{dynamicForward}}, \%dynamic);
        }
        while ($opt =~ /^L\s+(.+)$/go) {
            my @fields = split(':', $1);
            my %forward;
            $forward{remotePort} = pop(@fields);
            $forward{remoteIP} = pop(@fields);
            $forward{localPort} = pop(@fields);
            $forward{localIP} = pop(@fields) // '';
            push(@{$hash{forwardPort}}, \%forward);
        }
        while ($opt =~ /^R\s+(.+)$/go) {
            my @fields = split(':', $1);
            my %remote;
            $remote{remotePort} = pop(@fields);
            $remote{remoteIP} = pop(@fields);
            $remote{localPort} = pop(@fields);
            $remote{localIP} = pop(@fields) // '';
            push(@{$hash{remotePort}}, \%remote);
        }
    }

    my $txt = '';

    if ($hash{sshVersion} ne 'any') {
        $txt .= " -$hash{sshVersion}";
    }
    if ($hash{ipVersion} ne 'any') {
        $txt .= " -$hash{ipVersion}";
    }
    $txt .= ' -' . ($hash{forwardX} ? 'X' : 'x');
    if ($hash{useCompression}) {
        $txt .= ' -C';
    }
    if ($hash{allowRemoteConnection}) {
        $txt .= ' -g';
    }
    if ($hash{forwardAgent}) {
        $txt .= ' -A';
    }
    if ($hash{otherOptions}) {
        $txt .= " $hash{otherOptions}";
    }
    foreach my $dynamic (@{$hash{dynamicForward}}) {
        $txt .= ' -D ' . ($$dynamic{dynamicIP} ? "$$dynamic{dynamicIP}/" : '') . $$dynamic{dynamicPort};
    }
    foreach my $forward (@{$hash{forwardPort}}) {
        $txt .= ' -L ' . ($$forward{localIP} ? "$$forward{localIP}/" : '') . $$forward{localPort} . '/' . $$forward{remoteIP} . '/' . $$forward{remotePort};
    }
    foreach my $remote (@{$hash{remotePort}}) {
        $txt .= ' -R ' . ($$remote{localIP} ? "$$remote{localIP}/" : '') . $$remote{localPort} . '/' . $$remote{remoteIP} . '/' . $$remote{remotePort};
    }

    return $txt;
}

sub _cipherCFG {
    my $cfg = shift;
    my %opt = @_;

    # Lazy-crypt store (PACCryptStore): encrypt only the secret fields that
    # are not ciphertext yet.  In the classic eager world the configuration
    # arrives here fully plaintext, so this encrypts everything - byte for
    # byte what the old unconditional _cipherCFG did (empty values stay
    # empty).  In lazy mode the marked ciphertext fields are preserved as-is
    # and only the fields the user actually touched are re-encrypted, which
    # is what makes saving a large profile cheap.  Any in-memory '_crypt'
    # markers are stripped so that none ever reaches disk.
    # Optional 'progress'/'chunk' options are passed through to
    # cipher_pending() so callers can drive a progress dialog for large
    # profiles (see PACMain::_saveConfiguration).
    PACCryptStore::cipher_pending($cfg, %opt);
    PACCryptStore::strip($cfg);

    # Report encryption failures: cipher_pending() counts every secret field
    # whose _encrypt() returned undef (cipher_error_count()).  A non-zero
    # count means those fields are still plaintext with no _crypt marker, so
    # the caller must cancel the disk write instead of storing plaintext.
    # Failed fields stay pending, so a retry re-encrypts them; strip() above
    # only removed the markers from the fields that DID encrypt and leaves the
    # plaintext failures untouched.  The success path still returns 1 exactly
    # as before (byte-for-byte compatible); 0 means "do not write this cfg".
    return PACCryptStore::cipher_error_count() > 0 ? 0 : 1;
}

sub _decipherDefaults {
    my $cfg = shift;

    # Decrypt just the defaults secrets (sudo password + keepass password),
    # without the global variables and without the environments.  This is the
    # defaults half of the _decipherCFG($cfg, $uuid) single-uuid contract,
    # exposed on its own for callers that only need the defaults.  mark_all()
    # first so the marker-aware decryption also works on a configuration that
    # arrived without markers (e.g. straight from disk or after _cipherCFG).
    PACCryptStore::mark_all($cfg);
    PACCryptStore::decrypt_defaults($cfg);

    return 1;
}

sub _decipherCFG {
    my $cfg = shift;
    my $single_uuid = shift // 0;

    # Lazy-crypt store (PACCryptStore).  mark_all() tags every ciphertext
    # field (content-driven, no crypto) so the marker-aware decryption below
    # also works on a configuration that arrived without markers - e.g. a
    # config loaded straight from disk, or one that _cipherCFG just stripped.
    # Decryption then happens per field; a field that fails to decrypt keeps
    # its ciphertext (and an ERROR is logged) instead of being silently wiped
    # to '' the way the old eval-based code did.
    PACCryptStore::mark_all($cfg);

    # Defaults: sudo + keepass passwords.  The single-uuid contract always
    # decrypts these, so this runs regardless of $single_uuid.
    PACCryptStore::decrypt_defaults($cfg);

    # Global variables are only decrypted on a full decipher (legacy contract:
    # the single-uuid path leaves them encrypted).
    PACCryptStore::decrypt_global_variables($cfg) unless $single_uuid;

    if ($single_uuid) {
        PACCryptStore::decrypt_env($cfg, $single_uuid);
    } else {
        my $envs = $cfg->{'environments'};
        if (ref $envs eq 'HASH') {
            foreach my $uuid (keys %$envs) {
                PACCryptStore::decrypt_env($cfg, $uuid);
            }
        }
    }

    return 1;
}

# F5: bulk-edit condition.  A condition is a single 'field = value' clause;
# only connections whose field equals the value exactly (case-sensitive) are
# substituted.  Secret fields (the ones that may be encrypted) are refused:
# the condition always matches against plaintext, and the filtering must run
# before the bulk edit decrypts anything.
my @BULK_CONDITION_SECRET_FIELDS = qw(pass passphrase EXPECT:expect EXPECT:send);

sub _parseBulkCondition {
    my ($text) = @_;

    return undef unless defined $text;
    $text =~ s/^\s+//go;
    $text =~ s/\s+$//go;
    return undef if $text eq '';
    # '=' is required; split on the FIRST one only, so the value may contain
    # further '=' characters.
    return undef unless $text =~ /=/go;
    my ($field, $value) = split(/=/, $text, 2);
    $value = '' unless defined $value;
    $field =~ s/^\s+//go; $field =~ s/\s+$//go;
    $value =~ s/^\s+//go; $value =~ s/\s+$//go;
    return undef if $field eq '';
    return undef if grep { $_ eq $field } @BULK_CONDITION_SECRET_FIELDS;

    return { field => $field, value => $value };
}

sub _bulkConditionMatches {
    my ($env, $field, $value) = @_;

    return 0 unless ref $env eq 'HASH';
    return 0 unless defined $field && $field ne '';
    return 0 unless defined $value;
    my $current = $$env{$field};
    # Only defined, non-reference (scalar) fields can match.
    return 0 unless defined $current && !ref $current;
    # Exact match, case-sensitive.
    return ($current eq $value) ? 1 : 0;
}

sub _substCFG {
    my $cfg = shift;
    my $list = shift;

    foreach my $key (keys %{$cfg}) {
        if ($key =~ /^(variables|screenshots|local before|local connected|local after|expect|macros|terminal options)$/go) {
            next;
        }
        if (!defined $$list{$key}) {
            next;
        }
        if (!$$list{$key}{'change'}) {
            next;
        }

        if ($$list{$key}{'regexp'} // 0) {
            $$cfg{$key} =~ s/$$list{$key}{'match'}/"'\"$$list{$key}{value}\"'"/eeeg;
        } else {
            $$cfg{$key} = $$list{$key}{'value'};
        }
    }

    if ((defined $$list{'EXPECT:expect'}) && ($$list{'EXPECT:expect'}{'change'})){
        foreach my $exp (@{$$cfg{'expect'}}) {
            if ($$list{'EXPECT:expect'}{'regexp'} // 0) {
                $$exp{'expect'} =~ s/$$list{'EXPECT:expect'}{'match'}/"'\"$$list{'EXPECT:expect'}{value}\"'"/eeeg;
            } else {
                $$exp{'expect'} = $$list{'EXPECT:expect'}{'value'};
            }
        }
    }

    if ((defined $$list{'EXPECT:send'}) && ($$list{'EXPECT:send'}{'change'})){
        foreach my $exp (@{$$cfg{'expect'}}) {
            if ($$list{'EXPECT:send'}{'regexp'} // 0) {
                $$exp{'send'} =~ s/$$list{'EXPECT:send'}{'match'}/"'\"$$list{'EXPECT:send'}{value}\"'"/eeeg;
            } else {
                $$exp{'send'} = $$list{'EXPECT:send'}{'value'};
            }
        }
    }

    if ($$list{'__delete_hidden_fields__'} // 0) {
        foreach my $hash (@{$$cfg{'expect'}}) {
            if ($$hash{'hidden'}) {
                $$hash{'send'} = '';
            }
        }
    }

    return 1;
}

sub _subst {
    my $string = shift;
    my $CFG = shift;
    my $uuid = shift;
    my $uuid_tmp = shift;
    my $asbru_conn = shift;
    my $kpxc = shift;
    my $ret = $string;
    my %V = ();
    my %out;
    my $pos = -1;
    my @LOCAL_VARS = ('UUID','SOCKS5_PORT','TIMESTAMP','DATE_Y','DATE_M','DATE_D','TIME_H','TIME_M','TIME_S','NAME','TITLE','IP','PORT','USER','PASS');
    my $parent;

    # Lazy-crypt store: decipher the secret fields this substitution can
    # insert, on demand and only when the matching token is actually present.
    # <PASS> and <V:#> read the connection's pass/passphrase/variables; <GV:>
    # reads the hidden global variables.  <USER> maps to the (unencrypted)
    # user / passphrase user, so it needs no decipher.  These calls are no-ops
    # on an already plaintext (eager) configuration and clear the markers of
    # the fields they decrypt, so repeat calls stay cheap.
    if (defined $uuid && $string =~ /<PASS>|<V:/) {
        PACCryptStore::decrypt_env($CFG, $uuid);
    }
    if ($string =~ /<GV:/) {
        PACCryptStore::decrypt_global_variables($CFG);
    }

    if ($uuid) {
        if (defined $PACMain::RUNNING{$uuid}{_PARENTWINDOW}) {
            $parent = $PACMain::RUNNING{$uuid}{_PARENTWINDOW};
        }
    } else {
        $parent = $PACMain::FUNCS{_MAIN}{_GUI}{main};
    }
    if (defined $uuid) {
        if (!defined $$CFG{'environments'}{$uuid}) {
            return $string;
        }
        $V{'UUID'}  = $uuid;
        $V{'NAME'}  = $$CFG{'environments'}{$uuid}{name};
        $V{'TITLE'} = $$CFG{'environments'}{$uuid}{title};
        $V{'IP'}    = $$CFG{'environments'}{$uuid}{ip};
        $V{'PORT'}  = $$CFG{'environments'}{$uuid}{port};
        if ($$CFG{'environments'}{$uuid}{'auth type'} eq 'publickey') {
            $V{'USER'}  = $$CFG{'environments'}{$uuid}{'passphrase user'};
            $V{'PASS'}  = $$CFG{'environments'}{$uuid}{passphrase};
        } else {
            $V{'USER'}  = $$CFG{'environments'}{$uuid}{user};
            $V{'PASS'}  = $$CFG{'environments'}{$uuid}{pass};
        }
        if ($$CFG{'environments'}{$uuid}{'method'} =~ /ssh/i && $$CFG{'environments'}{$uuid}{'connection options'}{'randomSocksTunnel'} && defined($uuid_tmp) && defined($PACMain::SOCKS5PORTS{$uuid_tmp})) {
          $V{'SOCKS5_PORT'} = $PACMain::SOCKS5PORTS{$uuid_tmp};
        } else {
          $V{'SOCKS5_PORT'} = "";
        }
    }
    $V{'TIMESTAMP'} = time;
    ($V{'DATE_Y'},$V{'DATE_M'},$V{'DATE_D'},$V{'TIME_H'},$V{'TIME_M'},$V{'TIME_S'}) = split('_', strftime("%Y_%m_%d_%H_%M_%S", localtime));

    foreach my $var (@LOCAL_VARS) {
        if (defined $V{$var}) {
            # Single pass: s///g replaces every occurrence without rescanning
            # the inserted text, so a value containing its own token (e.g. a
            # password that includes '<PASS>') can no longer loop forever
            # (BUG-03). $var comes from the fixed @LOCAL_VARS list, so no
            # \Q...\E quoting is needed here.
            $string =~ s/<$var>/$V{$var}/g;
            $ret = $string;
        }
    }

    # Replace '<GV:.+>' with user saved global variables for '$connection_cmd' execution
    # Chained values (a global variable whose value references another
    # '<GV:...>' token) are still resolved transitively, but under a pass
    # limit so a cyclic chain cannot hang the GUI (BUG-03). Only successful
    # substitutions consume the budget; a successful s/// resets pos(), so
    # leaving the loop never skips tokens at the start of the string.
    my $MAX_SUBST_PASSES = 100;
    my $gv_passes = 0;
    while ($string =~ /<GV:(.+?)>/go) {
        my $var = $1;
        my $val;
        if (defined $$CFG{'defaults'}{'global variables'}{$var}) {
            $val = $$CFG{'defaults'}{'global variables'}{$var}{'value'} // '';
        } elsif ($asbru_conn && exists $ENV{$var}) {
            # In asbru_conn path, attempt an env fallback, otherwise leave token
            # intact so upstream preflight can detect and report a helpful error.
            $val = $ENV{$var} // '';
        } else {
            next;
        }
        $string =~ s/<GV:\Q$var\E>/$val/g;
        $ret = $string;
        if (++$gv_passes >= $MAX_SUBST_PASSES) {
            print STDERR "WARN: _subst: '<GV:...>' substitution hit the $MAX_SUBST_PASSES-pass limit (cyclic or deeply chained value?); leaving tokens unresolved\n";
            last;
        }
    }

    # Replace '<V:#>' with user saved variables for '$connection_cmd'
    # (pass-limited like the '<GV:...>' block above, BUG-03)
    if (defined $uuid) {
        my $v_passes = 0;
        while ($string =~ /<V:(\d+?)>/go) {
            my $var = $1;
            if (defined $$CFG{'environments'}{$uuid}{'variables'}[$var]) {
                my $val = $$CFG{'environments'}{$uuid}{'variables'}[$var]{txt} // '';
                $string =~ s/<V:\Q$var\E>/$val/g;
                $ret = $string;
                if (++$v_passes >= $MAX_SUBST_PASSES) {
                    print STDERR "WARN: _subst: '<V:#>' substitution hit the $MAX_SUBST_PASSES-pass limit (cyclic or deeply chained value?); leaving tokens unresolved\n";
                    last;
                }
            }
        }
    }

    # Replace '<ENV:#>' with environment variables for '$connection_cmd'
    # (pass-limited like the '<GV:...>' block above, BUG-03)
    my $env_passes = 0;
    while ($string =~ /<ENV:(.+?)>/go) {
        my $var = $1;
        if (defined $ENV{$var}) {
            my $val = $ENV{$var} // '';
            $string =~ s/<ENV:\Q$var\E>/$val/g;
            $ret = $string;
            if (++$env_passes >= $MAX_SUBST_PASSES) {
                print STDERR "WARN: _subst: '<ENV:...>' substitution hit the $MAX_SUBST_PASSES-pass limit (cyclic or deeply chained value?); leaving tokens unresolved\n";
                last;
            }
        }
    }

    if (!$asbru_conn) {
        # Execute when not from asbru_conn
        # The s/// replacement scanner does not track string or regex context:
        # an unescaped '/' inside '</b>', '/bin/sh' or /\R/ would end the
        # replacement early ("Unknown regexp modifier"). Keep those literals in
        # lexicals defined here; _t() stays a plain literal call so gettext
        # extraction still sees it. Dynamic label parts are markup-escaped
        # with __() because _wEnterValue() renders them with set_markup().
        my $lbl_ask_num  = _t("<b>Variable substitution '%s'</b>");
        my $lbl_ask_pick = _t("<b>Choose variable value:</b>");
        my $lbl_ask_star = _t("<b>Variable substitution</b>");
        my @sh_lc         = ('/bin/sh', '-lc');
        my $re_newline    = qr/\R/;

        # Replace '<ASK:#>' with user provided data for 'cmd' execution.
        # Single /ge pass: one dialog per unique token (memoised), the entered
        # value is inserted verbatim and never rescanned, so a value containing
        # its own token terminates (BUG-03). The 'return undef' on cancel still
        # aborts _subst(). $1 is captured before the dialog because the modal
        # loop may run other code that would clobber the capture variables.
        my %ask_cache;
        $string =~ s/<ASK:(\d+?)>/ do {
            my $key = $1;
            my $val;
            if (exists $ask_cache{$key}) {
                $val = $ask_cache{$key};
            } else {
                $val = _wEnterValue(undef, sprintf($lbl_ask_num, $key), __($string));
                return undef unless defined $val;
                $ask_cache{$key} = $val;
            }
            $val;
        } /ge;
        $ret = $string;

        # Replace '<ASK:description|opt1|opt2|...|optN>' with user provided data
        # for 'cmd' execution. One dialog per occurrence (as before); the single
        # /ge pass replaces the matched token itself and never rescans the
        # entered value (BUG-03).
        $string =~ s/<ASK:(.+?)\|(.+?)>/ do {
            my $desc = $1;
            my $var = $2;
            my @list = split('\|', $var);
            my ($val, $p) = _wEnterValue(undef, $lbl_ask_pick, __($desc), \@list);
            $pos = $p;
            # ternary, not defined-or: a slash here would end the replacement
            defined $val ? $val : '';
        } /ge;
        $ret = $string;

        # Replace '<ASK:*>' with user provided data for 'cmd' execution.
        # Single /ge pass: one dialog per unique token name (memoised), value
        # inserted verbatim and never rescanned (BUG-03).
        my %ask_name_cache;
        $string =~ s/<ASK:(.+?)>/ do {
            my $key = $1;
            my $val;
            if (exists $ask_name_cache{$key}) {
                $val = $ask_name_cache{$key};
            } else {
                $val = _wEnterValue(undef, $lbl_ask_star, sprintf(_t("Please, enter a value for:'%s'"), __($key)));
                return undef unless defined $val;
                $ask_name_cache{$key} = $val;
            }
            $val;
        } /ge;
        $ret = $string;

        # Replace '<CMD:.+>' with the result of executing 'cmd'. Single /ge
        # pass: one execution per unique command (memoised), output inserted
        # verbatim and never rescanned, so a cyclic output cannot re-run the
        # command forever (BUG-03).
        my %cmd_cache;
        $string =~ s/<CMD:(.+?)>/ do {
            my $var = $1;
            my $repl;
            if (exists $cmd_cache{$var}) {
                $repl = $cmd_cache{$var};
            } else {
                my ($output, $e, $c) = run_cmd({ argv => [@sh_lc, $var], env => _external_env_hash() });
                chomp $output;
                if ($output =~ $re_newline) {
                    $repl = 'echo "' . $output . '"';
                } else {
                    $repl = $output;
                }
                $cmd_cache{$var} = $repl;
            }
            $repl;
        } /ge;
        $ret = $string;

        # Delete '<CTRL_.+:.+>' and save it's value (output)
        while ($string =~ /<CTRL_(.+?):(.+?)>/go) {
            my $ctrl = $1;
            my $cmd = $2;
            $out{'ctrl'}{'ctrl'} = $ctrl;
            $out{'ctrl'}{'cmd'} = $cmd;
            $string =~ s/<CTRL_\Q$ctrl\E:\Q$cmd\E>//g;
            $ret = $string;
        }

        # Delete '<TEE:.+>' and save it's value (output)
        while ($string =~ /<TEE:(.+)>/go) {
            my $var = $1;
            $out{'tee'} = $var;
            $string =~ s/<TEE:\Q$var\E>//g;
            $ret = $string;
        }

        # Delete '<PIPE:.+:.+>' and save it's value (command to pipe the result through)
        while ($string =~ /<PIPE:(.+?):(.+?)>/go) {
            my $pipe = $1;
            my $prompt = $2;
            push(@{$out{'pipe'}}, $pipe);
            $out{'prompt'} = $prompt;
            $string =~ s/<PIPE:\Q$pipe\E:\Q$prompt>\E//g;
            $ret = $string;
        }
        # Delete '<PIPE:.+>' and save it's value (command to pipe the result through)
        while ($string =~ /<PIPE:(.+?)>/go) {
            my $var = $1;
            push(@{$out{'pipe'}}, $var);
            $string =~ s/<PIPE:\Q$var\E>//g;
            $ret = $string;
        }
    }

    # KeePassXC
    if ($$CFG{'defaults'}{'keepass'}{'use_keepass'}) {
        if (!$asbru_conn) {
            $kpxc = $PACMain::FUNCS{_KEEPASS};
        }
        if (defined $kpxc) {
            $ret = $kpxc->applyMask($ret);
        }
    }

    if ($asbru_conn) {
        return $ret;
    }

    $out{'pos'} = $pos;
    return wantarray ? ($ret, \%out) : $ret;
}

sub _wakeOnLan {
    my $cfg = shift;
    my $uuid = shift;

    my $port = 9;
    my $ping_port = 7;

    my $ip = $$cfg{ip} // '';
    my $mac = ($$cfg{mac} // '00:00:00:00:00:00') || '00:00:00:00:00:00';

    if (defined $uuid) {
        $ip = _subst($ip, $PACMain::FUNCS{_MAIN}{_CFG}, $uuid);
    }
    my $packed_ip = gethostbyname($ip);
    if (defined $packed_ip) {
        $ip = inet_ntoa($packed_ip);
    }

    my %w;

    # Create the dialog window,
    $w{window}{data} = Gtk3::Dialog->new_with_buttons("$APPNAME (v$APPVERSION) : " . _t('Wake On LAN'), undef, 'modal');
    my $btn_cancel3 = Gtk3::Button->new(); $btn_cancel3->set_image(_createIcon('window-close-symbolic','gtk-cancel')); $btn_cancel3->set_always_show_image(1); $btn_cancel3->set_label(_t('Cancel')); my $btn_ok3 = Gtk3::Button->new(); $btn_ok3->set_image(_createIcon('object-select-symbolic','gtk-ok')); $btn_ok3->set_always_show_image(1); $btn_ok3->set_label(_t('OK')); $w{window}{data}->add_action_widget($btn_cancel3,'cancel'); $w{window}{data}->add_action_widget($btn_ok3,'ok');
    # and setup some dialog properties.
    $btn_ok3->set_can_default(1);
    $w{window}{data}->set_default_response('ok');
    $w{window}{data}->set_position('center');
    $w{window}{data}->set_icon_name('asbru-app-big');
    $w{window}{data}->set_size_request(480, 0);
    $w{window}{data}->set_resizable(0);
    $w{window}{data}->set_transient_for($PACMain::FUNCS{_MAIN}{_GUI}{main});

    # Banner
    $w{window}{gui}{banner} = PACUtils::_createBanner('asbru-wol.svg', _t('Wake On LAN'));
    $w{window}{data}->get_content_area->pack_start($w{window}{gui}{banner}, 0, 1, 0);

    # Create an HBox to contain a picture and a label
    $w{window}{gui}{hbox} = Gtk3::HBox->new(0, 0);
    $w{window}{gui}{hbox}->set_margin_top(10);
    $w{window}{gui}{hbox}->set_margin_bottom(10);
    $w{window}{data}->get_content_area->pack_start($w{window}{gui}{hbox}, 1, 1, 0);

    # Create 1st label
    $w{window}{gui}{lblup} = Gtk3::Label->new();
    $w{window}{gui}{hbox}->pack_start($w{window}{gui}{lblup}, 1, 1, 0);
    $w{window}{gui}{lblup}->set_markup(_t("<b>Enter the following data and press 'OK' to send Magic Packet:</b>"));

    $w{window}{gui}{table} = Gtk3::Table->new(3, 3, 0);
    $w{window}{gui}{table}->set_margin_top(10);
    $w{window}{gui}{table}->set_margin_bottom(10);
    $w{window}{data}->get_content_area->pack_start($w{window}{gui}{table}, 1, 1, 0);

    # Create MAC label
    $w{window}{gui}{lblmac} = Gtk3::Label->new();
    $w{window}{gui}{table}->attach_defaults($w{window}{gui}{lblmac}, 0, 1, 0, 1);
    $w{window}{gui}{lblmac}->set_text(_t('MAC Address: '));

    # Create MAC entry widget
    $w{window}{gui}{entrymac} = Gtk3::Entry->new();
    $w{window}{gui}{table}->attach_defaults($w{window}{gui}{entrymac}, 1, 2, 0, 1);
    $w{window}{gui}{entrymac}->set_text($mac);
    $w{window}{gui}{entrymac}->set_activates_default(1);
    $w{window}{gui}{entrymac}->grab_focus();

    # Create MAC icon widget
    $w{window}{gui}{iconmac} = _createIcon('dialog-error-symbolic','gtk-no');
    $w{window}{gui}{table}->attach_defaults($w{window}{gui}{iconmac}, 2, 3, 0, 1);

    # Create HOST label
    $w{window}{gui}{lblip} = Gtk3::Label->new();
    $w{window}{gui}{table}->attach_defaults($w{window}{gui}{lblip}, 0, 1, 1, 2);
    $w{window}{gui}{lblip}->set_text(_t('Host: '));

    # Create HOST entry widget
    $w{window}{gui}{entryip} = Gtk3::Entry->new();
    $w{window}{gui}{table}->attach_defaults($w{window}{gui}{entryip}, 1, 2, 1, 2);
    $w{window}{gui}{entryip}->set_text($ip);
    $w{window}{gui}{entryip}->set_sensitive(0);
    $w{window}{gui}{entryip}->set_activates_default(0);

    # Create IP icon widget
    $w{window}{gui}{iconip} = _createIcon('object-select-symbolic','gtk-yes');
    $w{window}{gui}{table}->attach_defaults($w{window}{gui}{iconip}, 2, 3, 1, 2);

    # Create PORT label
    $w{window}{gui}{lblport} = Gtk3::Label->new();
    $w{window}{gui}{table}->attach_defaults($w{window}{gui}{lblport}, 0, 1, 2, 3);
    $w{window}{gui}{lblport}->set_text(_t('Port Number: '));

    # Create PORT entry widget
    $w{window}{gui}{entryport} = Gtk3::SpinButton->new_with_range(1, 65535, 1);
    $w{window}{gui}{table}->attach_defaults($w{window}{gui}{entryport}, 1, 2, 2, 3);
    $w{window}{gui}{entryport}->set_value($port);
    $w{window}{gui}{entryport}->set_activates_default(1);

    # Send to broadcast
    $w{window}{gui}{cbbroadcast} = Gtk3::CheckButton->new_with_label(_t('Send to broadcast'));
    $w{window}{gui}{cbbroadcast}->set_active(1);
    $w{window}{gui}{cbbroadcast}->set_sensitive($ip);
    $w{window}{gui}{hbox2} = Gtk3::HBox->new(0, 0);
    $w{window}{gui}{hbox2}->set_halign('center');
    $w{window}{gui}{hbox2}->set_margin_top(10);
    $w{window}{gui}{hbox2}->set_margin_bottom(10);
    $w{window}{gui}{hbox2}->pack_start($w{window}{gui}{cbbroadcast}, 1, 1, 0);
    $w{window}{data}->get_content_area->pack_start($w{window}{gui}{hbox2}, 0, 1, 0);

    $w{window}{gui}{lblstatus} = Gtk3::Label->new();
    $w{window}{gui}{lblstatus}->set_margin_bottom(20);
    $w{window}{data}->get_content_area->pack_start($w{window}{gui}{lblstatus}, 0, 1, 0);
    $w{window}{gui}{lblstatus}->set_text(sprintf(_t("Checking MAC for '%s' ..."), $ip));

    # Show the window
    $w{window}{data}->show_all();

    # Setup some callbacks...
    $w{window}{gui}{cbbroadcast}->signal_connect('toggled' => sub {$w{window}{gui}{entryport}->set_sensitive(! $w{window}{gui}{cbbroadcast}->get_active()); return 0;});

    $w{window}{gui}{entrymac}->signal_connect('event' => sub {
        $w{window}{data}->get_action_area->foreach(sub {
            if ($_[0]->get_label ne 'gtk-ok') {
                return 1;
            }
            my $valid = $w{window}{gui}{entrymac}->get_chars(0, -1) =~ /^[\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}$/go; my $img = _createIcon($valid ? 'object-select-symbolic' : 'dialog-error-symbolic', $valid ? 'gtk-yes' : 'gtk-no'); $w{window}{gui}{iconmac}->set_from_pixbuf($img->get_pixbuf) if $img->get_storage_type eq 'pixbuf';
            $_[0]->set_sensitive($w{window}{gui}{entrymac}->get_chars(0, -1) =~ /^[\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}$/go ? 1 : 0);
        });
        return 0;
    });

    ##########################################################
    # Try some net movement to resolve remote host's MAC address
    if ($ip && ($mac eq '00:00:00:00:00:00')) {
        $w{window}{gui}{table}->set_sensitive(0);
        while (Gtk3::events_pending()) {
            Gtk3::main_iteration;
        }
    my $default_ping_port = $ENV{ASBRU_PING_PORT} // 22;
    my $PING = Net::Ping->new({ proto => 'tcp', timeout => 5, port => $default_ping_port });
        # Guard tcp_service_check in case 'echo' is not present in /etc/services
        eval {
            $PING->tcp_service_check(1);
            1;
        } or do {
            $PING->tcp_service_check(0);
            $PING->port_number($default_ping_port);
        };
        # If a specific ping port is provided, prefer it
        $PING->port_number($ping_port) if defined $ping_port;
        my $up = $PING->ping($ip, '1');
        $mac = Net::ARP::arp_lookup('', $ip);
        if (! $mac || ($mac eq 'unknown') || ($mac eq '00:00:00:00:00:00')) {
            $up = $PING->ping($ip, '1');
            $mac = Net::ARP::arp_lookup('', $ip);
            $mac = $mac eq 'unknown' ? '00:00:00:00:00:00' : $mac;
        }
    my $img_ip = _createIcon($up ? 'network-transmit-receive-symbolic' : 'network-offline-symbolic', $up ? 'gtk-connect' : 'gtk-disconnect'); $w{window}{gui}{iconip}->set_from_pixbuf($img_ip->get_pixbuf) if $img_ip->get_storage_type eq 'pixbuf';
        $w{window}{gui}{entrymac}->set_text($mac);
        $w{window}{gui}{entrymac}->select_region(0, length($mac));
        $w{window}{gui}{lblstatus}->set_text("'$ip' TCP port $ping_port seems to be " . ($up ? 'REACHABLE' : 'UNREACHABLE'));
        $w{window}{gui}{table}->set_sensitive(1);
        $w{window}{gui}{entrymac}->grab_focus();
        $w{window}{data}->get_action_area->foreach(sub {
            if ($_[0]->get_label ne 'gtk-ok') {
                return 1;
            }
            $_[0]->set_sensitive($w{window}{gui}{entrymac}->get_chars(0, -1) =~ /^[\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}[:-][\da-fA-F]{2}$/go ? 1 : 0);
        });
        while (Gtk3::events_pending()) {
            Gtk3::main_iteration;
        }
    } elsif (! $ip) {
        $w{window}{gui}{entrymac}->set_text($mac);
        $w{window}{gui}{entrymac}->select_region(0, length($mac));
        $w{window}{gui}{lblstatus}->set_text(_t('No IP/hostname to test reachability'));
    } else {
        $w{window}{gui}{entrymac}->set_text($mac);
        $w{window}{gui}{entrymac}->select_region(0, length($mac));
        $w{window}{gui}{lblstatus}->set_text(_t("Selected saved MAC"));
    }

    ##########################################################

    $w{window}{gui}{entryport}->set_sensitive(! $w{window}{gui}{cbbroadcast}->get_active());

    my $ok = $w{window}{data}->run();
    $mac = $w{window}{gui}{entrymac}->get_chars(0, -1);

    $w{window}{data}->destroy();

    if ($ok ne 'ok') {
        return 0;
    }

    $$cfg{mac} = $mac;

    my $broadcast = $w{window}{gui}{cbbroadcast}->get_active();

    # Prepare UDP socket
    socket(S, PF_INET, SOCK_DGRAM, getprotobyname('udp')) || die "ERROR: Can't create socket ($!)";
    if ($broadcast) {
        setsockopt(S, SOL_SOCKET, SO_BROADCAST, 1) || die "ERROR: Can't change socket properties ($!)";
    }

    # Prepare the magic packet (6 times the hex 'ff' and 16 times the 'clean' MAC addresss)
    my $new_mac = $mac;
    $new_mac =~ s/[:-]//g;
    my $MAGIC = ("\xff" x 6) . (pack('H12', $new_mac) x 16);

    my $SIZE;
    my $paddr;
    my $ipaddr;
    if ($broadcast) {
        $SIZE = 0;
        $paddr = sockaddr_in(0x2fff, INADDR_BROADCAST);
    } else {
        $SIZE = length($MAGIC);
        if ($ip) {
            $ipaddr = inet_aton($ip) || die "ERROR: Unknown host: $ip";
        }
        $paddr = sockaddr_in($port, $ipaddr) || die "ERROR: Sockaddr_in failed ($!)";
    }

    if (! send(S, $MAGIC, $SIZE, $paddr)) {
        _wMessage($PACMain::FUNCS{_MAIN}{_GUI}{main}, sprintf(_t("ERROR: Sending magic packet to %s (MAC: %s) failed:\n%s"), $ip, $mac, $!));
        return $mac;
    } else {
        send(S, $MAGIC, $SIZE, $paddr);
        send(S, $MAGIC, $SIZE, $paddr);
        send(S, $MAGIC, $SIZE, $paddr);

        if (defined $ipaddr) {
            # Try sending some packets to standard WoL ports of provided host ip...
            send(S, $MAGIC, $SIZE, sockaddr_in(7, $ipaddr));
            send(S, $MAGIC, $SIZE, sockaddr_in(7, $ipaddr));
            send(S, $MAGIC, $SIZE, sockaddr_in(7, $ipaddr));
            send(S, $MAGIC, $SIZE, sockaddr_in(9, $ipaddr));
            send(S, $MAGIC, $SIZE, sockaddr_in(9, $ipaddr));
            send(S, $MAGIC, $SIZE, sockaddr_in(9, $ipaddr));
        }

        _wMessage($PACMain::FUNCS{_MAIN}{_GUI}{main}, sprintf(_t("Wake On Lan 'Magic Packet'\nCORRECTLY sent to %s\n(MAC: %s)"), ($broadcast ? 'BROADCAST' : "IP: $ip"), $mac));
    }

    return $mac;
}

sub _deleteOldestSessionLog {
    my $uuid = shift;
    my $folder = shift;
    my $max = shift;

    # If MAX is 0, then keep ALL the logs.
    if (!$max) {
        return 1;
    }

    opendir(my $F, $folder) or die "ERROR: Could not open folder '$folder' for reading: $!";

    my @total;
    foreach my $file (readdir $F) {
        if ($file !~ /^PAC_\[(.+)_Name_(.+)\]_\[(\d{8})_(\d{6})\]\.txt$/g) {
            next;
        }
        my ($fenv, $fconn, $fdate, $ftime) = ($1, $2, $3, $4);
        push(@total, "$folder/$file");
    }

    close $F;

    if (scalar(@total) lt $max) {
        return 1;
    }

    my $i = 0;
    foreach my $file (sort {$a cmp $b} @total) {
        unlink $file or die "ERROR: Could not delete oldest log file '$file': $!";
        if ((scalar(@total) - $max) <= $i++) {
            last;
        }
    }

    return 1;
}

# Build the path of a session log file: <folder>/<pattern>. $pattern has
# already been through _subst(), so it may contain config- and user-
# controlled values (connection name, IP, ...): the relative part is
# validated with PACSafe::log_relpath_clean() so a crafted pattern cannot
# write outside the configured logs folder (BUG-06). Returns '/dev/null'
# (the "no logging" sentinel PACTerminal uses) and warns on STDERR when
# the pattern is unusable (empty, absolute, '..' component, NUL/newline).
sub _sessionLogPath {
    my ($folder, $pattern, $where) = @_;
    my $name = log_relpath_clean($pattern);
    if (!defined $name) {
        print STDERR "WARN: Invalid session log pattern for $where, session logs will not be recorded.\n";
        return '/dev/null';
    }
    return $folder . '/' . $name;
}

sub _replaceBadChars {
    my $string = shift // '';

    $string =~ s/\x0/'NUL (null)'/go;
    $string =~ s/\x1/'SOH(start of heading)'/go;
    $string =~ s/\x2/'STX (start of text)'/go;
    $string =~ s/\x3/'ETX (end of text)'/go;
    $string =~ s/\x4/'EOT (end of trans.)'/go;
    $string =~ s/\x5/'ENQ (enquiry)'/go;
    $string =~ s/\x6/'ACK (acknowledge)'/go;
    $string =~ s/\x7/'BEL (bell)'/go;
    $string =~ s/\x8/'BS (backspace)'/go;
    $string =~ s/\x9/'AB (horizontal tab)'/go;
    $string =~ s/\xA/'LF (NL New Line)'/go;
    $string =~ s/\xB/'VT (vertical tab)'/go;
    $string =~ s/\xC/'FF (NP new page)'/go;
    $string =~ s/\xD/'CR (carriage return)'/go;
    $string =~ s/\xE/'SO (shift out)'/go;
    $string =~ s/\xF/'SI (shift in)'/go;
    $string =~ s/\x10/'DLE (data link escape)'/go;
    $string =~ s/\x11/'DC1 (device control 1)'/go;
    $string =~ s/\x12/'DC2 (device control 2)'/go;
    $string =~ s/\x13/'DC3 (device control 3)'/go;
    $string =~ s/\x14/'DC4 (device control 4)'/go;
    $string =~ s/\x15/'NAK (negative acknow.)'/go;
    $string =~ s/\x16/'SYN (synchronous idle)'/go;
    $string =~ s/\x17/'ETB (end of trans.blow)'/go;
    $string =~ s/\x18/'CAN (cancel)'/go;
    $string =~ s/\x19/'EM (end of medium)'/go;
    $string =~ s/\x1A/'SUB (substitute)'/go;
    $string =~ s/\x1B/'ESC (escape)'/go;
    $string =~ s/\x1C/'FS (file separator)'/go;
    $string =~ s/\x1D/'GS (group separator)'/go;
    $string =~ s/\x1E/'RS (record separator)'/go;
    $string =~ s/\x1F/'US (unit separator)'/go;
    $string =~ s/\x7f/\(BACKSPACE\)/go;

    return $string;
}

sub _removeEscapeSeqs {
    my $string = shift // '';

    $string =~ s/\x07/\x07\n/g;
    $string =~ s/\x1B[=>]//g;
    $string =~ s/\e\[[0-9;]*[a-zA-Z]%?//g;
    $string =~ s/\e\[[0-9;]*m(?:\e\[K)?//g;
    $string =~ s/\x1B\]1.+?\x07\n?//g;
    $string =~ s/(\x1B|\x08|\x07)(\[w|=|\(B)?//g;
    $string =~ s/\[\?\d+\w{1,2}//g;
    $string =~ s/\]\d;//g;

    return $string;
}

sub _purgeUnusedOrMissingScreenshots {
    my $cfg = shift;

    my %screenshots;

    foreach my $uuid (keys %{$$cfg{'environments'}}) {
        my $i = 0;
        foreach my $screenshot (@{$$cfg{'environments'}{$uuid}{'screenshots'}}) {
            if (! -f $screenshot) {
                splice(@{$$cfg{'environments'}{$uuid}{'screenshots'}}, $i, 1);
            } else {
                ++$i;
                $screenshots{$screenshot} = 1;
            }
        }
    }

    opendir(my $dir, "$CFG_DIR/screenshots") or die "ERROR: Could not open dir '$CFG_DIR/screenshots' for reading: $!";
    while (my $file = readdir($dir)) {
        if ($file =~ /^\.|\.\.$/go) {
            next;
        }
        defined $screenshots{"$CFG_DIR/screenshots/$file"} or unlink "$CFG_DIR/screenshots/$file";
    }
    closedir $dir;

    return 1;
}

sub _getXWindowsList {
    my %list;

    # If Wnck is unavailable (or Wayland session), return empty lists gracefully
    if (!$WNCK_AVAILABLE || ($PACCompat::DISPLAY_SERVER && $PACCompat::DISPLAY_SERVER ne 'x11')) {
        return { 'by_xid' => {}, 'by_name' => {} };
    }

    eval {
        my $s = Wnck::Screen::get_default() or die "Failed to get Wnck screen";
        $s->force_update();

        foreach my $w (@{$s->get_windows}) {
            next unless defined $w && $w->isa('Wnck::Window');
            my $xid = $w->get_xid() or next;
            my $data_name = eval { $w->get_name() } || '';

            $list{'by_xid'}{$xid}{'title'} = $data_name;
        $list{'by_xid'}{$xid}{'window'} = $w;

        if (defined $data_name) {
            $list{'by_name'}{$data_name}{'xid'} = $xid;
            $list{'by_name'}{$data_name}{'window'} = $w;
        }
    }
    };
    if ($@) {
        warn "Wnck window enumeration failed: $@" if $ENV{ASBRU_DEBUG};
        # Return empty list on Wnck failures (common on Wayland)
        return { 'by_xid' => {}, 'by_name' => {} };
    }

    return \%list;
}

sub _checkREADME {
    my $readme_file = "$CFG_DIR/tmp/latest_README";
    if (!open(F,"<:utf8",$readme_file)) {
        return 0;
    }
    my @readme;
    while(my $line = <F>) {
        chomp $line;
        push(@readme, $line);
    }
    close F;

    my $version = $readme[56] // 0;
    $version =~ s/^\s+-\s+(.+):/$1/go;
    $version or return 0;

    my $i = 54;
    my @changes = splice(@readme, 54);
    unlink $readme_file;

    return $version, \@changes;
}

sub _getEncodings {
    return {
        "Adobe-Standard-Encoding" => "PostScript Language Reference Manual",
        "Adobe-Symbol-Encoding" => "PostScript Language Reference Manual",
        "Amiga-1251" => "See (http://www.amiga.ultranet.ru/Amiga-1251.html)",
        "ANSI_X3.110-1983" => "ECMA registry",
        "ANSI_X3.4-1968" => "ECMA registry",
        "ASMO_449" => "ECMA registry",
        "Big5" => "Chinese for Taiwan Multi-byte set.",
        "Big5-HKSCS" => "See (http://www.iana.org/assignments/charset-reg/Big5-HKSCS)",
        "BOCU-1" => "http://www.unicode.org/notes/tn6/",
        "BRF" => "See <http://www.iana.org/assignments/charset-reg/BRF>",
        "BS_4730" => "ECMA registry",
        "BS_viewdata" => "ECMA registry",
        "CESU-8" => "<http://www.unicode.org/unicode/reports/tr26>",
        "CP1251" => "Microsoft Windows Cyrillic (code page 1251)",
        "CP51932" => "See <http://www.iana.org/assignments/charset-reg/CP51932>",
        "CP866" => "IBM/DOS Cyrillic (code page 866, GOST 19768-74)",
        "CSA_Z243.4-1985-1" => "ECMA registry",
        "CSA_Z243.4-1985-2" => "ECMA registry",
        "CSA_Z243.4-1985-gr" => "ECMA registry",
        "CSN_369103" => "ECMA registry",
        "DEC-MCS" => "VAX/VMS User's Manual,",
        "DIN_66003" => "ECMA registry",
        "dk-us" => "",
        "DS_2089" => "Danish Standard, DS 2089, February 1974",
        "EBCDIC-AT-DE-A" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-AT-DE" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-CA-FR" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-DK-NO-A" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-DK-NO" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-ES-A" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-ES" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-ES-S" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-FI-SE-A" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-FI-SE" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-FR" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-IT" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-PT" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-UK" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "EBCDIC-US" => "IBM 3270 Char Set Ref Ch 10, GA27-2837-9, April 1987",
        "ECMA-cyrillic" => "ISO registry (formerly ECMA registry)",
        "ES2" => "ECMA registry",
        "ES" => "ECMA registry",
        "EUC-KR" => "RFC-1557 (see also KS_C_5861-1992)",
        "Extended_UNIX_Code_Fixed_Width_for_Japanese" => "Used in Japan.  Each character is 2 octets.",
        "Extended_UNIX_Code_Packed_Format_for_Japanese" => "Standardized by OSF, UNIX International, and UNIX Systems",
        "GB18030" => "Chinese IT Standardization Technical Committee",
        "GB_1988-80" => "ECMA registry",
        "GB_2312-80" => "ECMA registry",
        "GB2312" => "Chinese for People's Republic of China (PRC) mixed one byte,",
        "GBK" => "Chinese IT Standardization Technical Committee",
        "GOST_19768-74" => "ECMA registry",
        "greek7" => "ECMA registry",
        "greek7-old" => "ECMA registry",
        "greek-ccitt" => "ECMA registry",
        "HP-DeskTop" => "PCL 5 Comparison Guide, Hewlett-Packard,",
        "HP-Legal" => "PCL 5 Comparison Guide, Hewlett-Packard,",
        "HP-Math8" => "PCL 5 Comparison Guide, Hewlett-Packard,",
        "HP-Pi-font" => "PCL 5 Comparison Guide, Hewlett-Packard,",
        "hp-roman8" => "LaserJet IIP Printer User's Manual,",
        "HZ-GB-2312" => "RFC 1842, RFC 1843",
        "IBM00858" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM00858)",
        "IBM00924" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM00924)",
        "IBM01140" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01140)",
        "IBM01141" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01141)",
        "IBM01142" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01142)",
        "IBM01143" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01143)",
        "IBM01144" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01144)",
        "IBM01145" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01145)",
        "IBM01146" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01146)",
        "IBM01147" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01147)",
        "IBM01148" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01148)",
        "IBM01149" => "IBM See (http://www.iana.org/assignments/charset-reg/IBM01149)",
        "IBM037" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM038" => "IBM 3174 Character Set Ref, GA27-3831-02, March 1990",
        "IBM1026" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM1047" => "IBM1047 (EBCDIC Latin 1/Open Systems)",
        "IBM273" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM274" => "IBM 3174 Character Set Ref, GA27-3831-02, March 1990",
        "IBM275" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM277" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM278" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM280" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM281" => "IBM 3174 Character Set Ref, GA27-3831-02, March 1990",
        "IBM284" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM285" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM290" => "IBM 3174 Character Set Ref, GA27-3831-02, March 1990",
        "IBM297" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM420" => "IBM NLS RM Vol2 SE09-8002-01, March 1990,",
        "IBM423" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM424" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM437" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM500" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM775" => "HP PCL 5 Comparison Guide (P/N 5021-0329) pp B-13, 1996",
        "IBM850" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM851" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM852" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM855" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM857" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM860" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM861" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM862" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM863" => "IBM Keyboard layouts and code pages, PN 07G4586 June 1991",
        "IBM864" => "IBM Keyboard layouts and code pages, PN 07G4586 June 1991",
        "IBM865" => "IBM DOS 3.3 Ref (Abridged), 94X9575 (Feb 1987)",
        "IBM866" => "IBM NLDG Volume 2 (SE09-8002-03) August 1994",
        "IBM868" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM869" => "IBM Keyboard layouts and code pages, PN 07G4586 June 1991",
        "IBM870" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM871" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM880" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM891" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM903" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM904" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM905" => "IBM 3174 Character Set Ref, GA27-3831-02, March 1990",
        "IBM918" => "IBM NLS RM Vol2 SE09-8002-01, March 1990",
        "IBM-Symbols" => "Presentation Set, CPGID: 259",
        "IBM-Thai" => "Presentation Set, CPGID: 838",
        "IEC_P27-1" => "ECMA registry",
        "INIS-8" => "ECMA registry",
        "INIS-cyrillic" => "ECMA registry",
        "INIS" => "ECMA registry",
        "INVARIANT" => "",
        "ISO_10367-box" => "ECMA registry",
        "ISO-10646-J-1" => "ISO 10646 Japanese, see RFC 1815.",
        "ISO-10646-UCS-2" => "the 2-octet Basic Multilingual Plane, aka Unicode",
        "ISO-10646-UCS-4" => "the full code space. (same comment about byte order,",
        "ISO-10646-UCS-Basic" => "ASCII subset of Unicode.  Basic Latin = collection 1",
        "ISO-10646-Unicode-Latin1" => "ISO Latin-1 subset of Unicode. Basic Latin and Latin-1",
        "ISO-10646-UTF-1" => "Universal Transfer Format (1), this is the multibyte",
        "ISO-11548-1" => "See <http://www.iana.org/assignments/charset-reg/ISO-11548-1>",
        "ISO-2022-CN-EXT" => "RFC-1922",
        "ISO-2022-CN" => "RFC-1922",
        "ISO-2022-JP-2" => "RFC-1554",
        "ISO-2022-JP" => "RFC-1468 (see also RFC-2237)",
        "ISO-2022-KR" => "RFC-1557 (see also KS_C_5601-1987)",
        "ISO_2033-1983" => "ECMA registry",
        "ISO_5427:1981" => "ECMA registry",
        "ISO_5427" => "ECMA registry",
        "ISO_5428:1980" => "ECMA registry",
        "ISO_646.basic:1983" => "ECMA registry",
        "ISO_646.irv:1983" => "ECMA registry",
        "ISO_6937-2-25" => "ECMA registry",
        "ISO_6937-2-add" => "ECMA registry and ISO 6937-2:1983",
        "ISO-8859-10" => "ECMA registry",
        "ISO_8859-1:1987" => "ECMA registry",
        "ISO-8859-13" => "ISO See (http://www.iana.org/assignments/charset-reg/ISO-8859-13)",
        "ISO-8859-14" => "ISO See (http://www.iana.org/assignments/charset-reg/ISO-8859-14)",
        "ISO-8859-15" => "ISO",
        "ISO-8859-16" => "ISO",
        "ISO-8859-1-Windows-3.0-Latin-1" => "Extended ISO 8859-1 Latin-1 for Windows 3.0.",
        "ISO-8859-1-Windows-3.1-Latin-1" => "Extended ISO 8859-1 Latin-1 for Windows 3.1.",
        "ISO_8859-2:1987" => "ECMA registry",
        "ISO-8859-2-Windows-Latin-2" => "Extended ISO 8859-2.  Latin-2 for Windows 3.1.",
        "ISO_8859-3:1988" => "ECMA registry",
        "ISO_8859-4:1988" => "ECMA registry",
        "ISO_8859-5:1988" => "ECMA registry",
        "ISO_8859-6:1987" => "ECMA registry",
        "ISO_8859-6-E" => "RFC1556",
        "ISO_8859-6-I" => "RFC1556",
        "ISO_8859-7:1987" => "ECMA registry",
        "ISO_8859-8:1988" => "ECMA registry",
        "ISO_8859-8-E" => "RFC1556",
        "ISO_8859-8-I" => "RFC1556",
        "ISO_8859-9:1989" => "ECMA registry",
        "ISO-8859-9-Windows-Latin-5" => "Extended ISO 8859-9.  Latin-5 for Windows 3.1",
        "ISO_8859-supp" => "ECMA registry",
        "iso-ir-90" => "ECMA registry",
        "ISO-Unicode-IBM-1261" => "IBM Latin-2, -3, -5, Extended Presentation Set, GCSGID: 1261",
        "ISO-Unicode-IBM-1264" => "IBM Arabic Presentation Set, GCSGID: 1264",
        "ISO-Unicode-IBM-1265" => "IBM Hebrew Presentation Set, GCSGID: 1265",
        "ISO-Unicode-IBM-1268" => "IBM Latin-4 Extended Presentation Set, GCSGID: 1268",
        "ISO-Unicode-IBM-1276" => "IBM Cyrillic Greek Extended Presentation Set, GCSGID: 1276",
        "IT" => "ECMA registry",
        "JIS_C6220-1969-jp" => "ECMA registry",
        "JIS_C6220-1969-ro" => "ECMA registry",
        "JIS_C6226-1978" => "ECMA registry",
        "JIS_C6226-1983" => "ECMA registry",
        "JIS_C6229-1984-a" => "ECMA registry",
        "JIS_C6229-1984-b-add" => "ECMA registry",
        "JIS_C6229-1984-b" => "ECMA registry",
        "JIS_C6229-1984-hand-add" => "ECMA registry",
        "JIS_C6229-1984-hand" => "ECMA registry",
        "JIS_C6229-1984-kana" => "ECMA registry",
        "JIS_Encoding" => "JIS X 0202-1991",
        "JIS_X0201" => "JIS X 0201-1976. One byte only",
        "JIS_X0212-1990" => "ECMA registry",
        "JUS_I.B1.002" => "ECMA registry",
        "JUS_I.B1.003-mac" => "ECMA registry",
        "JUS_I.B1.003-serb" => "ECMA registry",
        "KOI7-switched" => "See <http://www.iana.org/assignments/charset-reg/KOI7-switched>",
        "KOI8-R" => "RFC 1489, based on GOST-19768-74, ISO-6937/8,",
        "KOI8-U" => "RFC 2319",
        "KS_C_5601-1987" => "ECMA registry",
        "KSC5636" => "",
        "KZ-1048" => "See <http://www.iana.org/assignments/charset-reg/KZ-1048>",
        "Latin-greek-1" => "ECMA registry",
        "latin-greek" => "ECMA registry",
        "latin-lap" => "ECMA registry",
        "macintosh" => "The Unicode Standard ver1.0, ISBN 0-201-56788-1, Oct 1991",
        "Microsoft-Publishing" => "PCL 5 Comparison Guide, Hewlett-Packard,",
        "MNEMONIC" => "RFC 1345, also known as 'mnemonic+ascii+38'",
        "MNEM" => "RFC 1345, also known as 'mnemonic+ascii+8200'",
        "MSZ_7795.3" => "ECMA registry",
        "NATS-DANO-ADD" => "ECMA registry",
        "NATS-DANO" => "ECMA registry",
        "NATS-SEFI-ADD" => "ECMA registry",
        "NATS-SEFI" => "ECMA registry",
        "NC_NC00-10:81" => "ECMA registry",
        "NF_Z_62-010_(1973)" => "ECMA registry",
        "NF_Z_62-010" => "ECMA registry",
        "NS_4551-1" => "ECMA registry",
        "NS_4551-2" => "ECMA registry",
        "OSD_EBCDIC_DF03_IRV" => "Fujitsu-Siemens standard mainframe EBCDIC encoding",
        "OSD_EBCDIC_DF04_15" => "Fujitsu-Siemens standard mainframe EBCDIC encoding",
        "OSD_EBCDIC_DF04_1" => "Fujitsu-Siemens standard mainframe EBCDIC encoding",
        "PC8-Danish-Norwegian" => "PC Danish Norwegian",
        "PC8-Turkish" => "PC Latin Turkish.  PCL Symbol Set id: 9T",
        "PT2" => "ECMA registry",
        "PTCP154" => "See (http://www.iana.org/assignments/charset-reg/PTCP154)",
        "PT" => "ECMA registry",
        "SCSU" => "SCSU See (http://www.iana.org/assignments/charset-reg/SCSU)",
        "SEN_850200_B" => "ECMA registry",
        "SEN_850200_C" => "ECMA registry",
        "Shift_JIS" => "This charset is an extension of csHalfWidthKatakana",
        "T.101-G2" => "ECMA registry",
        "T.61-7bit" => "ECMA registry",
        "T.61-8bit" => "ECMA registry",
        "TIS-620" => "Thai Industrial Standards Institute (TISI)",
        "TSCII" => "See <http://www.iana.org/assignments/charset-reg/TSCII>",
        "UNICODE-1-1" => "RFC 1641",
        "UNICODE-1-1-UTF-7" => "RFC 1642",
        "UNKNOWN-8BIT" => "",
        "us-dk" => "",
        "UTF-16BE" => "RFC 2781",
        "UTF-16LE" => "RFC 2781",
        "UTF-16" => "RFC 2781",
        "UTF-32BE" => "<http://www.unicode.org/unicode/reports/tr19/>",
        "UTF-32" => "<http://www.unicode.org/unicode/reports/tr19/>",
        "UTF-32LE" => "<http://www.unicode.org/unicode/reports/tr19/>",
        "UTF-7" => "RFC 2152",
        "UTF-8" => "RFC 3629",
        "Ventura-International" => "Ventura International.  ASCII plus coded characters similar",
        "Ventura-Math" => "PCL 5 Comparison Guide, Hewlett-Packard,",
        "Ventura-US" => "Ventura US.  ASCII plus characters typically used in",
        "videotex-suppl" => "ECMA registry",
        "VIQR" => "RFC 1456",
        "VISCII" => "RFC 1456",
        "windows-1250" => "Microsoft  (http://www.iana.org/assignments/charset-reg/windows-1250)",
        "windows-1251" => "Microsoft  (http://www.iana.org/assignments/charset-reg/windows-1251)",
        "windows-1252" => "Microsoft  (http://www.iana.org/assignments/charset-reg/windows-1252)",
        "windows-1253" => "Microsoft  (http://www.iana.org/assignments/charset-reg/windows-1253)",
        "windows-1254" => "Microsoft  (http://www.iana.org/assignments/charset-reg/windows-1254)",
        "windows-1255" => "Microsoft  (http://www.iana.org/assignments/charset-reg/windows-1255)",
        "windows-1256" => "Microsoft  (http://www.iana.org/assignments/charset-reg/windows-1256)",
        "windows-1257" => "Microsoft  (http://www.iana.org/assignments/charset-reg/windows-1257)",
        "windows-1258" => "Microsoft  (http://www.iana.org/assignments/charset-reg/windows-1258)",
        "Windows-31J" => "Windows Japanese.  A further extension of Shift_JIS",
        "windows-874" => "See <http://www.iana.org/assignments/charset-reg/windows-874>",
    };
}

sub _makeDesktopFile {
    my $cfg = shift;

    if (! $$cfg{'defaults'}{'show favourites in unity'}) {
    unlink "$ENV{HOME}/.local/share/applications/asbru.desktop";
    my $xdg = which_cached('xdg-desktop-menu') || '/usr/bin/xdg-desktop-menu';
    run_cmd({ argv => [$xdg, 'forceupdate'], env => _external_env_hash() });
        return 1;
    }

    my $d = "[Desktop Entry]\n";
    $d .= "Name=AsbruX Connection Manager\n";
    $d .= "Comment=A user interface that helps organizing remote terminal sessions and automating repetitive tasks\n";
    $d .= "Terminal=false\n";
    $d .= "Icon=asbrux-cm\n";
    $d .= "Type=Application\n";
    $d .= "Exec=env GDK_BACKEND=x11 /usr/bin/asbrux-cm\n";
    $d .= "StartupNotify=true\n";
    $d .= "Name[en_US]=AsbruX Connection Manager\n";
    $d .= "Comment[en_US]=A user interface that helps organizing remote terminal sessions and automating repetitive tasks\n";
    $d .= "Categories=Applications;Network;\n";
    $d .= "X-GNOME-Autostart-enabled=false\n";
    my $dal = 'Actions=Shell;Quick;Preferences;';
    my $da = "\n[Desktop Action Shell]\n";
    $da .= "Name=<Start local shell>\n";
    $da .= "Exec=env GDK_BACKEND=x11 /usr/bin/asbrux-cm --start-shell\n";
    $da .= "\n[Desktop Action Quick]\n";
    $da .= "Name=<Quick connect...>\n";
    $da .= "Exec=env GDK_BACKEND=x11 /usr/bin/asbrux-cm --quick-conn\n";
    $da .= "\n[Desktop Action Preferences]\n";
    $da .= "Name=<Open Preferences...>\n";
    $da .= "Exec=env GDK_BACKEND=x11 /usr/bin/asbrux-cm --preferences\n";
#    my $action = 0;
#    foreach my $uuid (keys %{$$cfg{environments}}) {
#        if (($uuid eq '__PAC__ROOT__') || (! $$cfg{'environments'}{$uuid}{'favourite'})) {
#            next;
#        }

#        $dal .= "$action;";
#        $da .= "\n[Desktop Action " . $action++ . "]\n";
#        $da .= "Name=" . ($$cfg{'environments'}{$uuid}{'name'} =~ s/_/__/go) . "\n";
#        $da .= "Exec=asbrux-cm --start-uuid=$uuid\n";
#    }

    if (!open(F,">:utf8","$ENV{HOME}/.local/share/applications/asbru.desktop")) {
        return 0;
    }

    open F, ">$ENV{HOME}/.local/share/applications/asbru.desktop" or return 0;
    print F "$d\n$dal\n$da\n";
    close F;
    my $xdg = which_cached('xdg-desktop-menu') || '/usr/bin/xdg-desktop-menu';
    run_cmd({ argv => [$xdg, 'forceupdate'], env => _external_env_hash() });

    return 1;
}

sub _updateWidgetColor {
    my $self = shift;
    my $cfg = shift;
    my $widget = shift;
    my $cfgName = shift;
    my $defaultColor = shift;
    # If we don't have an object yet, get it from self
    if (ref($widget) eq '') {
        $widget = _($self, $widget);
    }
    my $tmpColor = Gtk3::Gdk::RGBA::parse($$cfg{$cfgName} // $defaultColor);
    $widget->set_rgba($tmpColor);
}

sub _getSelectedRows {
    my $treeSelection = shift;
    # https://metacpan.org/pod/Gtk3
    # "Gtk3::TreeSelection: get_selected_rows() now returns two values: an array ref containing the selected paths, and the model."
    # Go back to the Gtk2 behavior: drop the model, return the selected paths as array.
    my ($aref, $model) = $treeSelection->get_selected_rows();
    if (!$aref) {
        return ();
    }
    return @$aref;
}

sub encode_terminal_text {
    my ($text, $encoding) = @_;

    $text = '' unless defined $text;
    utf8::encode($text) if utf8::is_utf8($text);

    # UTF-8 is what we build internally, so there is nothing to convert.
    return $text if !defined $encoding || $encoding eq '' || $encoding =~ /^utf-?8$/i;

    my $converted = eval {
        Encode::encode($encoding, Encode::decode('UTF-8', $text, Encode::FB_DEFAULT));
    };

    return defined $converted ? $converted : $text;
}

# Split a decoded text into runs of a single writing system, for the
# experimental "auto-layout" clipboard typing into embedded RDP sessions
# (see PACTerminal::_sendRdpAutoLayoutClipboardText).  Returns a list of hash
# refs { script => 'cyrillic'|'latin'|'neutral', text => $chars }.
#
# Classification (experimental, RU/EN focus):
#   cyrillic - /\p{Cyrillic}/ (includes Ё/ё)
#   latin    - /\p{Latin}/
#   neutral  - everything else (digits, punctuation, spaces, newlines, tabs,
#              emoji, Greek/CJK letters, ...).  Neutral characters never open
#              a run alongside script characters: they attach to the current
#              run (or to the first run when they lead the text), so "привет,
#              мир!" stays a single cyrillic run instead of toggling on every
#              comma.  Switching layouts for a neutral character is the
#              planner's job, not the splitter's (see below).  An entirely
#              neutral input yields one neutral run, planned in whatever
#              layout is active (no dialog: the baseline comes from the menu
#              item); it borrows the other layout for characters only that
#              table carries, exactly like a script run (plan_text_layout).
#              Characters that are neither Cyrillic nor Latin (emoji, CJK,
#              ...) join the neutral run but have no key position in either
#              layout table: the typing path skips them and reports the count.
#              A character that only the OTHER layout's table can type (# inside
#              a Cyrillic run, ... ) is not the splitter's concern - the planner
#              borrows that layout for it (see plan_text_layout).
#
# The caller decodes the input once (UTF-8) before calling; this is a pure
# function with no GTK, X or I/O, so it is unit-testable in isolation
# (t/lib/test_text_script_runs.pl).  Invariants: joining the runs' text
# reproduces the input; no two adjacent runs share a non-neutral script;
# undef/'' yields ().
sub split_text_script_runs {
    my ($text) = @_;
    return () unless defined $text && length $text;

    my @runs;
    my $cur;             # current non-neutral script ('cyrillic'/'latin') or undef
    my $cur_text = '';
    my $lead     = '';   # neutral chars seen before the first script char

    foreach my $ch (split //, $text) {
        my $script;
        if    ($ch =~ /\p{Cyrillic}/) { $script = 'cyrillic' }
        elsif ($ch =~ /\p{Latin}/)    { $script = 'latin' }
        else                          { $script = 'neutral' }

        if ($script eq 'neutral') {
            # Neutral chars join the current run; before any script run has
            # opened they wait in $lead so the first script char can decide the
            # run's script.
            if (defined $cur) { $cur_text .= $ch } else { $lead .= $ch }
            next;
        }
        if (!defined $cur) {
            $cur      = $script;
            $cur_text = $lead . $ch;
            $lead     = '';
        } elsif ($script ne $cur) {
            push(@runs, { script => $cur, text => $cur_text });
            $cur      = $script;
            $cur_text = $ch;
        } else {
            $cur_text .= $ch;
        }
    }

    if (defined $cur) {
        push(@runs, { script => $cur, text => $cur_text });
    } elsif (length $lead) {
        # Whole input is neutral (digits/punctuation only): one neutral run.
        push(@runs, { script => 'neutral', text => $lead });
    }
    return @runs;
}

# Build the layout-switch plan for one auto-layout typing run.  Input is the
# list from split_text_script_runs() plus $initial_layout - the layout the
# REMOTE session is known to have at the start of THIS invocation.  Hard
# preconditions (the caller _sendRdpAutoLayoutClipboardText validates both):
# $runs is the splitter's output and $initial_layout is exactly 'cyrillic'
# or 'latin'; outside them the plan is meaningless (characters get looked up
# against the wrong table), though the function still never dies.  The caller
# must ask the user for the baseline: Alt+Shift is a toggle with no
# programmatic readback, so it cannot be detected, only stated.
#
# Returns a list of hash refs { script, layout, text, toggle => 0|1 }:
#   script  the originating run's script ('cyrillic'/'latin'/'neutral')
#   layout  the remote layout to type this segment with ('cyrillic'/'latin')
#   text    non-empty decoded characters, typed as explicit X keycodes
#   toggle  1    switch the remote layout (Alt+Shift) before typing this segment
#          0    the remote layout already matches, type directly
#
# Borrowing: a character the run's home layout cannot type but the other
# layout's table can ($ # & ' < > @ [ ] ^ ` { | } ~ inside a Cyrillic run,
# the Cyrillic letters and the No-sign inside an EN run, ...) makes the
# planner split the run around it: the cluster is typed after a temporary
# switch to the other layout, then the run resumes in its home layout.
# Home-first: characters both tables carry (digits, shared punctuation,
# space, ...) stay in the run's own layout, which keeps borrow-free plans
# identical to the pre-borrow ones and leaves the remote in the home layout
# unless the text literally ends on a borrowed character.  A mirror-
# hysteresis alternative (stay in whatever layout is active when a character
# is shared) was rejected: it silently changes the layout used for shared
# characters after a borrow.
#
# Characters absent from BOTH tables (emoji, Greek/CJK, Cyrillic letters
# outside RU ЙЦУКЕН such as the Ukrainian/serbian ї і є ґ ј њ ћ ђ, ...) are
# absorbed into the surrounding segment text; the typing path finds no key
# for them in either layout, skips and counts them.  A run with nothing
# typeable at all emits one segment in the ACTIVE (mirror) layout: the
# characters cannot be typed in any layout, so no toggle is spent.
#
# The mirror of the remote layout advances segment by segment, so within a
# single invocation it stays exact by construction (only our own toggles
# change it).  Within one run adjacent segments always have different
# layouts; across a run boundary the next run may repeat the previous
# layout (toggle 0).  Invariants: joining the plan texts reproduces the
# input; every character of every step is either typeable in the step's
# layout or absent from both tables; toggle == (mirror ne layout) before
# the step.  Pure function (no GTK/X/I/O), unit-tested in
# t/lib/test_text_script_runs.pl.
sub plan_text_layout {
    my ($runs, $initial_layout) = @_;
    my @plan;
    my $mirror = $initial_layout;
    foreach my $run (@$runs) {
        my $script = $run->{script};
        # Home layout: where shared characters stay - a script run's own
        # script, or (for an all-neutral run, only possible when the whole
        # text is neutral) the layout active at this point.  Characters only
        # the other table carries still borrow from it below.
        my $home = ($script eq 'neutral') ? $mirror : $script;
        my $other;
        $other = 'latin'    if $home eq 'cyrillic';
        $other = 'cyrillic' if $home eq 'latin';

        # Segments of this run: maximal stretches of characters typed with the
        # same layout - the home layout, or (borrowed) the other one for a
        # character its table lacks.  Untypeable characters ride along in the
        # open segment (or buffer until the first typeable one opens it).
        my @segs;
        my $cur_layout;
        my $cur_text = '';
        my $pending  = '';
        foreach my $ch (split //, $run->{text}) {
            my $want;
            if    (defined rdp_char_keyseq($ch, $home)) { $want = $home }
            elsif (defined $other && defined rdp_char_keyseq($ch, $other)) {
                $want = $other;    # borrow: only the other layout can type it
            }
            if (!defined $want) {
                if (defined $cur_layout) { $cur_text .= $ch }
                else                     { $pending  .= $ch }
                next;
            }
            if (defined $cur_layout && $want eq $cur_layout) {
                $cur_text .= $ch;
            } else {
                push(@segs, { layout => $cur_layout, text => $cur_text })
                    if defined $cur_layout;
                $cur_layout = $want;
                $cur_text   = $pending . $ch;
                $pending    = '';
            }
        }
        push(@segs, { layout => $cur_layout, text => $cur_text })
            if defined $cur_layout;
        if (!@segs && length $run->{text}) {
            # Nothing typeable at all (an all-untypeable neutral run, or a
            # script run of table-exotic letters): one segment in the ACTIVE
            # (mirror) layout so the skips are still counted.  Those
            # characters are absent from both tables, so the layout cannot
            # affect what gets typed - using the mirror keeps toggle 0 and
            # leaves the remote where it was instead of switching for a step
            # that types nothing.
            @segs = ({ layout => $mirror, text => $run->{text} });
        }

        foreach my $seg (@segs) {
            my $toggle = ($mirror ne $seg->{layout}) ? 1 : 0;
            push(@plan, { script => $script, layout => $seg->{layout},
                          text => $seg->{text}, toggle => $toggle });
            $mirror = $seg->{layout};
        }
    }
    return @plan;
}

# Static char => [keycode, shift] tables for the experimental RDP auto-layout
# typing (PACTerminal::_sendRdpAutoLayoutClipboardText / _typeRdpRunKeys).
# Why they exist: xdotool 'type' resolves characters through the LOCAL X
# keymap (XKeysymToKeycode), which on the verified target is US-only - every
# Cyrillic keysym resolves to keycode 0, so Cyrillic cannot be typed locally
# at all.  These tables make the local layout irrelevant: the typing path
# sends explicit keycodes via 'xdotool key' and lets the REMOTE render each
# key position with its own layout.
#
# Provenance (generated 2026-12-25 on ALTLinux-11 by gen_layout_table.pl,
# kept with the diagnostics): parsed from the authoritative XKB symbol files -
# ru variant "winkeys" (ru(common) + the Windows punctuation overrides) and us
# variant "basic" - combined with the evdev keycodes file (verified identical
# to the xfree86 numbering the running server uses, for every key involved).
# The ISO-only LSGT key is dropped from the RU table: Windows RU types '/' as
# Shift+BKSL, and keeping LSGT would let a phantom ISO key win that collision.
# Space/Return/Tab are added explicitly (neither symbol file defines <SPCE>;
# the control keys are layout-independent: kc36/kc23/kc65).  Spot-checked
# against the live server's rendered output (the Windows RU remote shows
# Shift+3 as №, Shift+; as Ж, AB09 as ю) and against explicit-keycode xdotool
# probes.  Do not hand-edit the entries: regenerate.
#
# Characters absent from a table genuinely have no simple key position in that
# Windows layout: RU ЙЦУКЕН carries no Latin letters and no $ @ # & ' < > [ ] ^ `
# { | } ~, EN carries no Cyrillic letters and no No-sign (U+2116).  The planner
# borrows the other layout for such a character (a temporary Alt+Shift switch);
# only characters absent from BOTH tables are skipped, and the typing path
# warns about them - it never guesses.

my %RDP_RU_KEYS = (
    "\t"           => [ 23, 0 ],  # U+0009
    "\n"           => [ 36, 0 ],  # U+000A
    "\r"           => [ 36, 0 ],  # U+000D
    ' '            => [ 65, 0 ],  # U+0020
    '!'            => [ 10, 1 ],  # U+0021
    '"'            => [ 11, 1 ],  # U+0022
    '%'            => [ 14, 1 ],  # U+0025
    '('            => [ 18, 1 ],  # U+0028
    ')'            => [ 19, 1 ],  # U+0029
    '*'            => [ 17, 1 ],  # U+002A
    '+'            => [ 21, 1 ],  # U+002B
    ','            => [ 61, 1 ],  # U+002C
    '-'            => [ 20, 0 ],  # U+002D
    '.'            => [ 61, 0 ],  # U+002E
    '/'            => [ 51, 1 ],  # U+002F
    '0'            => [ 19, 0 ],  # U+0030
    '1'            => [ 10, 0 ],  # U+0031
    '2'            => [ 11, 0 ],  # U+0032
    '3'            => [ 12, 0 ],  # U+0033
    '4'            => [ 13, 0 ],  # U+0034
    '5'            => [ 14, 0 ],  # U+0035
    '6'            => [ 15, 0 ],  # U+0036
    '7'            => [ 16, 0 ],  # U+0037
    '8'            => [ 17, 0 ],  # U+0038
    '9'            => [ 18, 0 ],  # U+0039
    ':'            => [ 15, 1 ],  # U+003A
    ';'            => [ 13, 1 ],  # U+003B
    '='            => [ 21, 0 ],  # U+003D
    '?'            => [ 16, 1 ],  # U+003F
    '\\'           => [ 51, 0 ],  # U+005C
    '_'            => [ 20, 1 ],  # U+005F
    'Ё'            => [ 49, 1 ],  # U+0401
    'А'            => [ 41, 1 ],  # U+0410
    'Б'            => [ 59, 1 ],  # U+0411
    'В'            => [ 40, 1 ],  # U+0412
    'Г'            => [ 30, 1 ],  # U+0413
    'Д'            => [ 46, 1 ],  # U+0414
    'Е'            => [ 28, 1 ],  # U+0415
    'Ж'            => [ 47, 1 ],  # U+0416
    'З'            => [ 33, 1 ],  # U+0417
    'И'            => [ 56, 1 ],  # U+0418
    'Й'            => [ 24, 1 ],  # U+0419
    'К'            => [ 27, 1 ],  # U+041A
    'Л'            => [ 45, 1 ],  # U+041B
    'М'            => [ 55, 1 ],  # U+041C
    'Н'            => [ 29, 1 ],  # U+041D
    'О'            => [ 44, 1 ],  # U+041E
    'П'            => [ 42, 1 ],  # U+041F
    'Р'            => [ 43, 1 ],  # U+0420
    'С'            => [ 54, 1 ],  # U+0421
    'Т'            => [ 57, 1 ],  # U+0422
    'У'            => [ 26, 1 ],  # U+0423
    'Ф'            => [ 38, 1 ],  # U+0424
    'Х'            => [ 34, 1 ],  # U+0425
    'Ц'            => [ 25, 1 ],  # U+0426
    'Ч'            => [ 53, 1 ],  # U+0427
    'Ш'            => [ 31, 1 ],  # U+0428
    'Щ'            => [ 32, 1 ],  # U+0429
    'Ъ'            => [ 35, 1 ],  # U+042A
    'Ы'            => [ 39, 1 ],  # U+042B
    'Ь'            => [ 58, 1 ],  # U+042C
    'Э'            => [ 48, 1 ],  # U+042D
    'Ю'            => [ 60, 1 ],  # U+042E
    'Я'            => [ 52, 1 ],  # U+042F
    'а'            => [ 41, 0 ],  # U+0430
    'б'            => [ 59, 0 ],  # U+0431
    'в'            => [ 40, 0 ],  # U+0432
    'г'            => [ 30, 0 ],  # U+0433
    'д'            => [ 46, 0 ],  # U+0434
    'е'            => [ 28, 0 ],  # U+0435
    'ж'            => [ 47, 0 ],  # U+0436
    'з'            => [ 33, 0 ],  # U+0437
    'и'            => [ 56, 0 ],  # U+0438
    'й'            => [ 24, 0 ],  # U+0439
    'к'            => [ 27, 0 ],  # U+043A
    'л'            => [ 45, 0 ],  # U+043B
    'м'            => [ 55, 0 ],  # U+043C
    'н'            => [ 29, 0 ],  # U+043D
    'о'            => [ 44, 0 ],  # U+043E
    'п'            => [ 42, 0 ],  # U+043F
    'р'            => [ 43, 0 ],  # U+0440
    'с'            => [ 54, 0 ],  # U+0441
    'т'            => [ 57, 0 ],  # U+0442
    'у'            => [ 26, 0 ],  # U+0443
    'ф'            => [ 38, 0 ],  # U+0444
    'х'            => [ 34, 0 ],  # U+0445
    'ц'            => [ 25, 0 ],  # U+0446
    'ч'            => [ 53, 0 ],  # U+0447
    'ш'            => [ 31, 0 ],  # U+0448
    'щ'            => [ 32, 0 ],  # U+0449
    'ъ'            => [ 35, 0 ],  # U+044A
    'ы'            => [ 39, 0 ],  # U+044B
    'ь'            => [ 58, 0 ],  # U+044C
    'э'            => [ 48, 0 ],  # U+044D
    'ю'            => [ 60, 0 ],  # U+044E
    'я'            => [ 52, 0 ],  # U+044F
    'ё'            => [ 49, 0 ],  # U+0451
    '№'            => [ 12, 1 ],  # U+2116
);

my %RDP_EN_KEYS = (
    "\t"           => [ 23, 0 ],  # U+0009
    "\n"           => [ 36, 0 ],  # U+000A
    "\r"           => [ 36, 0 ],  # U+000D
    ' '            => [ 65, 0 ],  # U+0020
    '!'            => [ 10, 1 ],  # U+0021
    '"'            => [ 48, 1 ],  # U+0022
    '#'            => [ 12, 1 ],  # U+0023
    '$'            => [ 13, 1 ],  # U+0024
    '%'            => [ 14, 1 ],  # U+0025
    '&'            => [ 16, 1 ],  # U+0026
    '\''           => [ 48, 0 ],  # U+0027
    '('            => [ 18, 1 ],  # U+0028
    ')'            => [ 19, 1 ],  # U+0029
    '*'            => [ 17, 1 ],  # U+002A
    '+'            => [ 21, 1 ],  # U+002B
    ','            => [ 59, 0 ],  # U+002C
    '-'            => [ 20, 0 ],  # U+002D
    '.'            => [ 60, 0 ],  # U+002E
    '/'            => [ 61, 0 ],  # U+002F
    '0'            => [ 19, 0 ],  # U+0030
    '1'            => [ 10, 0 ],  # U+0031
    '2'            => [ 11, 0 ],  # U+0032
    '3'            => [ 12, 0 ],  # U+0033
    '4'            => [ 13, 0 ],  # U+0034
    '5'            => [ 14, 0 ],  # U+0035
    '6'            => [ 15, 0 ],  # U+0036
    '7'            => [ 16, 0 ],  # U+0037
    '8'            => [ 17, 0 ],  # U+0038
    '9'            => [ 18, 0 ],  # U+0039
    ':'            => [ 47, 1 ],  # U+003A
    ';'            => [ 47, 0 ],  # U+003B
    '<'            => [ 59, 1 ],  # U+003C
    '='            => [ 21, 0 ],  # U+003D
    '>'            => [ 60, 1 ],  # U+003E
    '?'            => [ 61, 1 ],  # U+003F
    '@'            => [ 11, 1 ],  # U+0040
    'A'            => [ 38, 1 ],  # U+0041
    'B'            => [ 56, 1 ],  # U+0042
    'C'            => [ 54, 1 ],  # U+0043
    'D'            => [ 40, 1 ],  # U+0044
    'E'            => [ 26, 1 ],  # U+0045
    'F'            => [ 41, 1 ],  # U+0046
    'G'            => [ 42, 1 ],  # U+0047
    'H'            => [ 43, 1 ],  # U+0048
    'I'            => [ 31, 1 ],  # U+0049
    'J'            => [ 44, 1 ],  # U+004A
    'K'            => [ 45, 1 ],  # U+004B
    'L'            => [ 46, 1 ],  # U+004C
    'M'            => [ 58, 1 ],  # U+004D
    'N'            => [ 57, 1 ],  # U+004E
    'O'            => [ 32, 1 ],  # U+004F
    'P'            => [ 33, 1 ],  # U+0050
    'Q'            => [ 24, 1 ],  # U+0051
    'R'            => [ 27, 1 ],  # U+0052
    'S'            => [ 39, 1 ],  # U+0053
    'T'            => [ 28, 1 ],  # U+0054
    'U'            => [ 30, 1 ],  # U+0055
    'V'            => [ 55, 1 ],  # U+0056
    'W'            => [ 25, 1 ],  # U+0057
    'X'            => [ 53, 1 ],  # U+0058
    'Y'            => [ 29, 1 ],  # U+0059
    'Z'            => [ 52, 1 ],  # U+005A
    '['            => [ 34, 0 ],  # U+005B
    '\\'           => [ 51, 0 ],  # U+005C
    ']'            => [ 35, 0 ],  # U+005D
    '^'            => [ 15, 1 ],  # U+005E
    '_'            => [ 20, 1 ],  # U+005F
    '`'            => [ 49, 0 ],  # U+0060
    'a'            => [ 38, 0 ],  # U+0061
    'b'            => [ 56, 0 ],  # U+0062
    'c'            => [ 54, 0 ],  # U+0063
    'd'            => [ 40, 0 ],  # U+0064
    'e'            => [ 26, 0 ],  # U+0065
    'f'            => [ 41, 0 ],  # U+0066
    'g'            => [ 42, 0 ],  # U+0067
    'h'            => [ 43, 0 ],  # U+0068
    'i'            => [ 31, 0 ],  # U+0069
    'j'            => [ 44, 0 ],  # U+006A
    'k'            => [ 45, 0 ],  # U+006B
    'l'            => [ 46, 0 ],  # U+006C
    'm'            => [ 58, 0 ],  # U+006D
    'n'            => [ 57, 0 ],  # U+006E
    'o'            => [ 32, 0 ],  # U+006F
    'p'            => [ 33, 0 ],  # U+0070
    'q'            => [ 24, 0 ],  # U+0071
    'r'            => [ 27, 0 ],  # U+0072
    's'            => [ 39, 0 ],  # U+0073
    't'            => [ 28, 0 ],  # U+0074
    'u'            => [ 30, 0 ],  # U+0075
    'v'            => [ 55, 0 ],  # U+0076
    'w'            => [ 25, 0 ],  # U+0077
    'x'            => [ 53, 0 ],  # U+0078
    'y'            => [ 29, 0 ],  # U+0079
    'z'            => [ 52, 0 ],  # U+007A
    '{'            => [ 34, 1 ],  # U+007B
    '|'            => [ 51, 1 ],  # U+007C
    '}'            => [ 35, 1 ],  # U+007D
    '~'            => [ 49, 1 ],  # U+007E
);

my %RDP_LAYOUT_TABLES = (
    cyrillic => \%RDP_RU_KEYS,
    latin    => \%RDP_EN_KEYS,
);

# Map ONE decoded character to an 'xdotool key' keysequence for $layout
# ('cyrillic' | 'latin'): '38' for a plain key, 'shift+47' when the character
# sits on the shifted level.  Returns undef when the layout cannot type the
# character, when the input is not exactly one character, or when $layout is
# outside the two menu literals.  The planner answers "cannot type" by falling
# back to the other layout's table (borrowing); a character missing from both
# is skipped and warned about by the typing path - it never falls back to a
# guess.  Pure function (no GTK/X/I/O); unit-tested in
# t/lib/test_text_script_runs.pl.
sub rdp_char_keyseq {
    my ($char, $layout) = @_;
    return undef unless defined $char && length($char) == 1;
    my $table = $RDP_LAYOUT_TABLES{ defined $layout ? $layout : '' };
    return undef unless $table;
    my $entry = $table->{$char};
    return undef unless $entry;
    return $entry->[1] ? 'shift+' . $entry->[0] : $entry->[0];
}

# Normalise clipboard line endings BEFORE the text is split into script runs
# and typed: Windows tools deliver \r\n, and both \r and \n map to Return in
# the key tables, so an unnormalised \r\n would type two Returns per line
# break.  A lone \r (legacy Mac format) becomes \n as well.  Pure function
# (no GTK/X/I/O); unit-tested in t/lib/test_text_script_runs.pl.
sub rdp_normalize_line_endings {
    my ($text) = @_;
    return $text unless defined $text;
    $text =~ s/\r\n?/\n/g;
    return $text;
}

# Slice the per-character keysequences of one run into chunks of at most
# $chunk_size entries, so every 'xdotool key' invocation stays short enough
# for a meaningful per-chunk timeout and focus re-check.  Returns an array
# ref of array refs.  Any degenerate input yields no chunks (the caller must
# then NOT invoke xdotool): $seqs that is not a non-empty array ref, or a
# $chunk_size that is not a positive integer - undef, zero, negative,
# fractional or non-numeric sizes would mis-slice the loop below.  Pure
# function; unit-tested in t/lib/test_text_script_runs.pl.
sub rdp_key_chunks {
    my ($seqs, $chunk_size) = @_;
    return [] unless ref $seqs eq 'ARRAY' && @$seqs
                  && defined $chunk_size
                  && $chunk_size =~ /\A[1-9][0-9]*\z/;
    my @chunks;
    for (my $i = 0; $i < @$seqs; $i += $chunk_size) {
        my $end = ($i + $chunk_size - 1 < $#$seqs)
                ? $i + $chunk_size - 1 : $#$seqs;
        push(@chunks, [ @$seqs[$i .. $end] ]);
    }
    return \@chunks;
}

# Windows OpenSSH/conhost emits Win32-input-mode sequences that some
# terminals print as garbage before the Windows banner.  Strip them from the
# displayed stream while leaving the data used for pattern matching intact.
#
# Conhost also enables DECSET 1004 focus reporting in the same burst.  VTE
# then answers focus changes with three-byte ESC[I / ESC[O reports written to
# the PTY, and while the connection process is still in its authentication
# phase the PTY slave is in canonical mode with echo+echoctl (verified with
# an stty probe on 2026-12-24): the line discipline echoes the control bytes
# straight back onto the grid as caret text ("^[[O", "^[[I") - a path no
# stream dump can see.  Stripping the enable/disable markers keeps VTE from
# ever turning focus reporting on, so no report is sent and nothing is echoed
# back.  The strip is unconditional: 1004h can precede the Win32 marker, and
# console applications in an SSH session do not depend on focus events.
# The prelude caret cleanup stays as a defensive removal of caret text that
# reaches the stream itself.
sub filter_console_sequences {
    my ($state, $data) = @_;
    $state ||= {};
    $data = '' unless defined $data;

    my $buf = ($state->{buf} // '') . $data;
    my $seen = $state->{seen} // 0;

    # The prelude is the part of the stream before the first visible text.  It
    # is scanned only until the Win32 marker, the first visible character or a
    # hard byte limit, whichever comes first.  The limit is checked against the
    # bytes already processed, so the size of the first read does not matter.
    my $prelude = !$state->{started} && $seen < 65536;
    my $tail = '';

    if ($prelude) {
        ($buf, $tail) = _filter_console_prelude($buf, $state);
    }
    # Expect delivers bytes, so this is a byte count.
    $state->{seen} = $seen + length($data) if $seen < 65536;

    # Complete conhost/Win32-input-mode sequences and the focus-report
    # markers that start the caret echo described above.
    $buf =~ s/\e\[\?9001[hl]//g;
    $buf =~ s/\e\[\?1004[hl]//g;
    $buf =~ s/\e\[O//g;

    # Hold back an incomplete sequence until the next read.  The prelude
    # scanner has already split off its own pending tail.  The 1004 branch
    # keeps a focus marker split across reads from reaching VTE in pieces:
    # the strip above only ever sees complete markers.
    if (!$tail && $buf =~ /(\e(?:\[(?:\?(?:9(?:0(?:0(?:1)?)?)?|1(?:0(?:0(?:4)?)?)?)?|O)?)?)\z/) {
        $tail = $1;
        $buf = substr($buf, 0, length($buf) - length($tail));
    }

    $state->{buf} = $tail;

    return $buf;
}

# Scan the start of a session and drop the caret-notation focus echoes that
# conhost prints before it switches to Win32 input mode.  Known escape
# sequences and whitespace are passed through, but the first visible character
# ends the prelude so that ordinary output is never modified.  Only incomplete
# escape sequences or caret prefixes are held back; if a session ends before
# any visible text, nothing but such prelude noise is dropped.
sub _filter_console_prelude {
    my ($buf, $state) = @_;
    my $out = '';
    my $tail = '';

    while (length $buf) {
        # Win32 input mode is on: conhost no longer echoes focus reports.
        if ($buf =~ s/\A\e\[\?9001[hl]//) {
            $state->{started} = 1;
            $out .= $buf;
            last;
        }

        # Known conhost sequences are removed.
        if ($buf =~ s/\A\e\[O//) {
            next;
        }
        if ($buf =~ s/\A\^\[\[[OI]//) {
            next;
        }

        # Whitespace and escape sequences are not visible text.
        if ($buf =~ s/\A([ \t\r\n]+)//) {
            $out .= $1;
            next;
        }
        if ($buf =~ s/\A(\e\][^\a\e]*(?:\a|\e\\))//) {
            $out .= $1;
            next;
        }
        if ($buf =~ s/\A(\e[P^_X][^\e]*(?:\e\\|\a))//) {
            $out .= $1;
            next;
        }
        if ($buf =~ s/\A(\e\[[0-9:;<=>?]*[ -\/]*[@-~])//) {
            $out .= $1;
            next;
        }
        # Two-byte escapes; the string/CSI introducers are handled above.
        if ($buf =~ s/\A(\e(?![\[\]PX^_])[@-~])//) {
            $out .= $1;
            next;
        }

        # An incomplete sequence is kept for the next read.  A trailing ESC
        # may be the beginning of the ST terminator of an OSC/DCS string.
        if ($buf =~ /\A(\e(?:\[[0-9:;<=>?]*[ -\/]*)?|\e\][^\a\e]*\e?|\e[P^_X][^\e]*\e?|\^\[?(?:\[[OI]?)?)\z/) {
            $tail = $1;
            last;
        }

        # The first visible character ends the prelude.
        $out .= $buf;
        $state->{started} = 1;
        last;
    }

    return ($out, $tail);
}

my $expect_output_filter_installed = 0;

sub install_expect_output_filter {
    return 0 if $expect_output_filter_installed;
    return 0 unless defined &Expect::_print_handles;

    my $orig = \&Expect::_print_handles;
    {
        no warnings 'redefine';
        *Expect::_print_handles = sub {
            my ($self, $data) = @_;

            # Only filter output coming from the spawned child; stdin input
            # must pass through untouched (function keys use ESC sequences).
            if (my $pid = ${*$self}{exp_Pid}) {
                my $state = (${*$self}{pac_filter_state} ||= {});
                # A reused Expect object starts a fresh session: reset the
                # prelude tracking when the child process changes.
                if ((${*$self}{pac_filter_pid} // 0) != $pid) {
                    $state = {};
                    ${*$self}{pac_filter_state} = $state;
                    ${*$self}{pac_filter_pid} = $pid;
                }
                $data = filter_console_sequences($state, $data);
            }

            return $orig->($self, $data);
        };
    }

    $expect_output_filter_installed = 1;
    return 1;
}

sub _vteFeed {
    my $vte = shift;
    my $str = shift;

    # VTE expects bytes; translated strings are Perl character strings, so
    # encode them before unpacking to bytes.  It decodes the stream with the
    # terminal's configured charset, so convert our UTF-8 text to that charset
    # (e.g. CP866) to keep status messages readable.
    my $enc = eval { $vte->get_encoding() };
    $str = encode_terminal_text($str, $enc);

    my @arr = unpack ('C*', $str);
    $vte->feed(\@arr);
}

sub _vteFeedChild {
    my $vte = shift;
    my $str = shift;
    my $feedVersion = $PACMain::FUNCS{_MAIN}{_Vte}{vte_feed_child};

    use bytes;
    my $b = length($str);
    my @arr = unpack ('C*', $str);

    if ($feedVersion == 1) {
        # Newer version only requires 1 parameter
        $vte->feed_child(\@arr);
    } else {
        # Elder versions requires 2 parameters
        $vte->feed_child($str, $b);
    }
}

sub _vteFeedChildBinary {
    my $vte = shift;
    my $str = shift;
    my @arr = unpack ('C*', $str);
    my $feedVersion = $PACMain::FUNCS{_MAIN}{_Vte}{vte_feed_binary};

    if ($feedVersion == 1) {
        # Newer version only requires 1 parameter
        $vte->feed_child_binary(\@arr);
    } else {
        # Elder versions requires 2 parameters
        $vte->feed_child_binary(\@arr, length(\@arr));
    }
}

sub _createBanner {
    my $icon_filename = shift;
    my $text_label = shift;
    my $banner;
    my $icon;
    my $text;

    $icon = Gtk3::Image->new_from_file("${THEME_DIR}/${icon_filename}");
    $icon->set_margin_left(10);
    $icon->set_margin_right(10);
    $text = Gtk3::Label->new();
    $text->set_margin_left(10);
    $text->set_margin_right(10);
    $text->set_text($text_label);
    $text->get_style_context->add_class('banner-text');
    $banner = Gtk3::HBox->new(0, 0);
    $banner->set_size_request(-1, 50);
    $banner->get_style_context->add_class('banner-fill');
    $banner->pack_start($icon, 0, 1, 0);
    $banner->pack_start($text, 0, 1, 0);

    return $banner;
}

sub _copyPass {
    my $uuid = shift;
    my $cfg = $PACMain::FUNCS{_MAIN}{_CFG};
    my $clip;

    # Lazy-crypt store: the password may still be ciphertext, so decipher the
    # connection before putting it on the clipboard.  No-op on an eager
    # configuration; the field is re-encrypted on the next save.
    PACCryptStore::decrypt_env($cfg, $uuid);

    my $clipboard = Gtk3::Clipboard::get(Gtk3::Gdk::Atom::intern('PRIMARY', 0));
    if ($$cfg{environments}{$uuid}{'passphrase'} ne '') {
        $clip = $$cfg{environments}{$uuid}{'passphrase'};
    } else {
        $clip = $$cfg{environments}{$uuid}{'pass'};
    }
    if ($$cfg{'defaults'}{'keepass'}{'use_keepass'} && PACKeePass->isKeePassMask($clip)) {
        my $kpxc = $PACMain::FUNCS{_KEEPASS};
        $clip = $kpxc->applyMask($clip);
    }
    use bytes;
    $clipboard->set_text($clip,length($clip));
}

sub _appName {
    return "$APPNAME $APPVERSION";
}

sub _setDefaultRGBA {
    ($R,$G,$B,$A) = ($_[0]/255,$_[1]/255,$_[2]/255,$_[3]);
}

sub _setWindowPaintable {
    my $win = shift;

    $win->signal_connect("draw" => \&mydraw);
    my $screen = $win->get_screen();
    my $visual = $screen->get_rgba_visual();
    if (($visual) && ($screen->is_composited())) {
        $win->set_visual($visual);
    }
    $win->set_app_paintable(1);
}

sub mydraw {
    my ($w,$c) = @_;

    $c->set_source_rgba($R,$G,$B,$A);
    $c->set_operator('source');
    $c->paint();
    $c->set_operator('over');
    return 0;
}

1;

__END__

=encoding utf8

=head1 NAME

PACUtils.pm

=head1 SYNOPSIS

General support routines for common tasks for all modules

=head1 DESCRIPTION

=head2 sub _ (_CONFIG object,name)

Returns GLADE object named "name" from _CONFIG object

Example

    _($$self{_CONFIG}, 'cbCfgStartIconified')

=head2 sub __(string)

Prepare string to be included in a HTML TAG

    Returns a new string after substituting
    &       &amp;
    '       &apos;
    "       &quot;
    <       &let;
    >       &gt;

=head2 sub _importWarningText(warning)

Turn one PACImport warning entry into its display string (OQ-6, owner
decision 2026-12-29).  A coded entry C<< { code, args } >> is mapped to a
translated C<_t()> msgid and C<sprintf>ed with C<args> (whose order matches
the msgid's C<%s> placeholders); an unknown code falls back to the translated
C<"Unrecognized import warning: %s">.  Plain strings (defensive producers)
pass through unchanged.  The result is markup-unsafe until escaped with
C<__()> by the caller.  See the C<"Warning entries"> POD section of
PACImport for the full code inventory.

=head2 sub __text(string)

Inverse of __(string)

=head2 sub _splash

Build and Show Splash screen

=head2 sub _themeIsDark

True when the active palette is dark (asbru-dark internal theme, then a GTK_THEME dark/light variant, else the GTK prefer-dark property)

=head2 sub _logoFile(dark[,dir])

Logo file for a palette: with-text mark on dark, light variant on light, plain mark as fallback

=head2 sub _splashRefreshLogo([dark])

Re-pick the splash logo after the startup theme resolution settles the palette; $dark optionally overrides the palette decision (asbru-dark passes it explicitly)

=head2 sub _screenshot (widget,file)

Creates a pixbuffer from widget and saves it to file

=head2 sub _scale(file,width,height[,ratio])

Scales a pixbuffer by width,height or using with or height as the relation of the ratio

=head2 sub _pixBufFromFile(file)

Loads a pixbuffer from file

=head2 sub _getMethods(PACMain object)

Test for the existence for support applications for selected connection methods : VNC, RDP, etc.

Depending on result sets the callbacks and error messages if you try tu use a non supported method.

=head2 sub _registerPACIcons

Registers al icons available for the application

=head2 sub _sortTreeData

Sorts the titles from the connections nodes tree

=head2 sub _menuFavouriteConnections

Creates the favorites list and attaches the callback routines to the elements

=head2 sub _menuClusterConnections

Creates the cluster connections list and attaches the callback routines to the elements

=head2 sub _menuAvailableConnections

Creates the list of connect to popups from the existing list of connections

=head2 sub _wEnterValue

Creates a Dialog Box to enter a value

    parent     parent window (undef: main window or splash screen)
    lblup      title label (markup)
    lbldown    prompt label (markup)
    default    pre-filled value. An ARRAY reference is an option list
               (combobox; the '<ASK:desc|opt>' contract). A legacy
               string with two or more '|' characters is split into
               options. Any other non-ARRAY reference is the legacy
               splash-image trigger. NOTE: single-pipe strings are
               free text - callers that mean "option list" must pass
               an ARRAY reference (the asbru_conn WENTER handler
               converts the wire form itself).
    visible    1 = visible entry (default), 0 = password-style
    stock_icon icon name

Returns ($val, $pos) in list context, $val in scalar context; on
Cancel $val is undef. Over the asbru_conn WENTER wire a Cancel
reaches the connection process as an empty response, indistinguishable
from an empty answer.

=head2 sub _wAddRenameNode (action, cfg, uuid)

Adds or renames a node in the node tree.  Since F2 the dialog asks for the
node's single name/title value once and returns that trimmed scalar; on
Cancel or empty input it returns undef.  Callers store the value under both
the 'name' and 'title' keys (groups: 'name' only).

=head2 sub _wPopUpMenu

Creates popup menus for Cluster, Favorites, Connections

=head3 sub _buildMenuData

Support function to build and xml file to build the popup menu

=head3 sub _pos

Support function to calculate the location of the popup menu

=head2 sub _wMessage(window,msg,modal,selectable,class,msg_type)

    window      parent window to be transient for
    msg         message to display
    modal       0 no, 1 yes (defaul yes)
    selectable  should message be selectable (default no)
    class       css class : w-warning, w-info, w-error (default w-warning)
    msg_type    optional explicit GTK message type (GTK_MESSAGE_ERROR,
                GTK_MESSAGE_WARNING, GTK_MESSAGE_INFO, GTK_MESSAGE_QUESTION
                or GTK_MESSAGE_OTHER).  When omitted, the legacy behaviour
                applies: WARNING, overridden to ERROR (with the w-error
                class) when the message text matches /error/i.  When given,
                it wins over the heuristic; an ERROR type also switches the
                default w-warning class to w-error unless class was passed.

Create a modal message to the user

=head2 sub _wProgress(window,title,msg,progress,label)

    window      parent window to be transient for
    title       dialog title (plain text: the app name and version are
                prefixed automatically - do not sprintf them in)
    msg         status message shown on the progress bar
    progress    "done/total" string: given = show the dialog and pump the
                event loop, omitted = hide it (closing call; $label is
                then ignored)
    label       optional explicit headline markup for the dialog
                (default '<b>Please, wait...</b>').  TRUSTED markup: it
                goes to set_markup() verbatim, so escape any dynamic
                fragment with __() before passing it in - never put raw
                user data in a label.

Loading progress display in a modal dialog

=head2 sub _wConfirm

Create Confirm Dialog

=head2 sub _wYesNoCancel

Create Yes, No, Cancel Dialog

=head2 sub _wSetPACPassword

Sets the Application password

=head2 sub _syncAutoDescription (cfg, uuid, old_name)

Keeps an auto-generated description in sync after a node rename: rewrites
"Connection with 'X'" / "Connection group 'X'" (current locale or the
legacy English form) to the new name.  User-written descriptions are left
untouched.  $old_name is the name from before the rename; the new name is
read back from the configuration.

=head2 sub _cfgSanityCheck

Sanitize the configuration and delete temporary sessions that should not be persisted

=head2 sub _cfgGetTmpSessions

Extract the temporary sessions from the configuration.  Those sessions will be deleted by _cfgSanityCheck

=head2 sub _cfgAddSessions

Restore a list of sessions to the configuration.

=head2 sub _updateSSHToIPv6

Pending

=head2 sub _cipherCFG

Encrypt the secret fields of a configuration before it is written to disk.
Delegates to L<PACCryptStore/CIPHER_PENDING>: only fields that are not
ciphertext yet are encrypted, and any in-memory C<_crypt> markers are
stripped so none reach disk.  On a fully plaintext configuration (the
classic eager path) this is equivalent to the old unconditional ciphering.
Accepts optional C<progress> (callback) and C<chunk> options, passed
through to CIPHER_PENDING, so callers can drive a progress dialog for
large profiles.

Returns 1 if every pending secret field was encrypted, 0 if at least one
failed (PACCryptStore::cipher_error_count() > 0).  Failed fields stay
plaintext WITHOUT a C<_crypt> marker, so they remain pending and a retry
re-encrypts them; a 0 return means the caller must not write the
configuration to disk (see PACMain::_saveConfiguration, which cancels the
save in that case).

=head2 sub _decipherDefaults

Decrypt only the defaults secrets (sudo password and keepass password),
without the global variables or the environments.  The defaults half of the
single-uuid L</_decipherCFG> contract, exposed for callers that need just
the defaults.

=head2 sub _decipherCFG

Decrypt the secret fields of a configuration after it is read.  Delegates to
L<PACCryptStore>: C<mark_all> tags the ciphertext fields first, then the
requested scope is decrypted on demand.  With a C<$single_uuid> argument only
that connection's secrets (plus the defaults sudo/keepass passwords) are
decrypted; global variables are only decrypted on a full decipher.  A field
that fails to decrypt keeps its ciphertext and logs an ERROR instead of being
wiped to an empty string.

=head2 sub _parseBulkCondition

Parses the bulk-edit condition C<'field = value'> text into a
C<{field, value}> hash reference.  Splits on the first C<=>, trims both
sides, and refuses empty fields and secret fields (pass, passphrase,
EXPECT:expect, EXPECT:send) - conditions always match against plaintext.
Returns undef for invalid input (no C<=>, empty field, secret field).

=head2 sub _bulkConditionMatches

Exact, case-sensitive match of one connection field against a condition
value.  Only defined scalar (non-reference) fields can match; anything
else returns 0.

=head2 sub _substCFG

Pending

=head2 sub _subst

Substitution of tags for corresponding string value

=head2 sub _wakeOnLan

Pending

=head2 sub _deleteOldestSessionLog

Pending

=head2 sub _replaceBadChars

Transform non printable messages in a printable message

=head2 sub _removeEscapeSeqs

Remove escape sequences from string

=head2 sub _purgeUnusedOrMissingScreenshots

Deletes screen shots, missing, old

=head2 sub _getXWindowsList

Pending

=head2 sub _getREADME

Get the readme file from url location

=head2 sub _checkREADME

Return README file if exists

=head2 sub _showUpdate

UNIMPLEMENTED : Check for updates and notify

=head2 sub _getEncodings

Get hash (table, dictionary list) or encoders

=head2 sub _makeDesktopFile

Creates a asbru.desktop file to launch application

=head2 sub _updateWidgetColor

Pendind

=head2 sub _getSelectedRows

Pending

=head2 sub _vteFeed

Call Vte->feed(array reference)

=head2 sub _vteFeedChild

Call Vte->vteFeedChild, depending on the version installed

=head2 sub _vteFeedChildBinary

Call Vte->vteFeedChildBinary, depending on the version installed

=head2 sub _createBanner

Create a standard banner to be displayed on all AsbruX Connection Manager dialogs

=head2 sub _setWindowPaintable

Takes a window object, attaches a general drawing routine and sets the paintable property to true

Hack to make transparent terminals

=head2 sub mydraw

Generic routine to draw a gray background for widgets that do not painted their own.

=head1 Perl particulars

    @{[function(parameters)]} ==> Inside an interpolation, executes the function and uses the result as the string in that position
    Used as   : "My string @{[function(parameters)]} continues here"
    Instead of: "My string " . function(parameters) . " continues here"
