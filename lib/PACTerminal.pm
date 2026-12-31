package PACTerminal;

###############################################################################
# This file is part of AsbruX Connection Manager
#
# Copyright (C) 2026 Artem Naumov <simper@outlook.com>
# Copyright (C) 2017-2022 Ásbrú Connection Manager team (https://asbru-cm.net)
# Copyright (C) 2010-2016 David Torrejón Vaquerizas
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
binmode STDOUT, ':utf8';
binmode STDERR, ':utf8';

$|++;

###################################################################
# Import Modules

# Standard
use strict;
use warnings;
use PACIcons; # Modern symbolic icon mapping

use FindBin qw ($RealBin $Bin $Script);
use lib "$RealBin/lib", "$RealBin/lib/ex";
use File::Spec;
use Storable qw (dclone nstore nstore_fd fd_retrieve);
use POSIX qw (strftime);
use File::Copy;
use Encode qw (encode decode);
use IO::Socket::IP;  # Modern replacement with IPv6 support
use PACNetworking qw(create_tcp_socket ping_host);
use Time::HiRes qw (gettimeofday usleep);
use PACKeePass;
use List::Util qw (min max);

use Config;

# GTK
use Gtk3 '-init';
use Gtk3::SimpleList;
use Gtk3::Gdk;
eval {require Gtk3::SourceView2;};
my $SOURCEVIEW = ! $@;

# AsbruX utilities
use PACUtils;
use PACCryptStore;
use PACCompat;  # AI-assisted modernization: GTK3/GTK4 compatibility layer

# VteTerminal (terminal widget) - AI-assisted modernization: Updated VTE binding
use PACVte;  # Modern VTE compatibility layer
my $HAVE_VTE = $PACVte::HAVE_VTE;

# END: Import Modules
###################################################################

###################################################################
# Define GLOBAL CLASS variables

my $APPNAME = $PACUtils::APPNAME;
my $APPVERSION = $PACUtils::APPVERSION;
my $APPICON = "$RealBin/res/asbru-logo-64.png";
# Process-wide lazily loaded cache of the window icon pixbuf (C23): the
# non-tabbed branch of _setTabColour runs on every focus/cursor event, and
# set_icon_from_file() re-read and re-decoded the PNG from disk on each
# call.  Stays undef until the first successful load, so a failure is
# retried on the next call instead of being cached.
my $APPICON_PIXBUF;
my $CFG_DIR = $ENV{"ASBRU_CFG"};

my $PAC_CONN = "$RealBin/lib/asbru_conn";

my $SHELL_BIN = -x '/bin/sh' ? '/bin/sh' : '/bin/bash';
my $SHELL_NAME = -x '/bin/sh' ? 'sh' : 'bash';

# Resolve an absolute perl path for child spawns (AppImage-safe)
my $PERL_BIN = $^X;
my $LOADER_BIN = undef;
my @LOADER_PREFIX = ();
if ($ENV{ASBRU_IS_APPIMAGE}) {
    # Prefer the bundled perl inside the AppImage
    my $appdir = $ENV{APPDIR} // '';
    if ($appdir && -x "$appdir/usr/bin/perl") {
        $PERL_BIN = "$appdir/usr/bin/perl";
    } elsif ($PERL_BIN !~ m{^/} && -x "$RealBin/../usr/bin/perl") {
        # Fallback: resolve relative to RealBin when running from build tree
        $PERL_BIN = File::Spec->rel2abs("$RealBin/../usr/bin/perl");
    }
    # Detect and use the bundled dynamic loader to avoid PT_INTERP issues
    if ($appdir) {
        # Prefer MUSL loader first to match Alpine-built perl/XS; fall back to glibc loader if needed
        if (-x "$appdir/lib/ld-musl-x86_64.so.1") {
            $LOADER_BIN = "$appdir/lib/ld-musl-x86_64.so.1";
        } elsif (-x "$appdir/usr/glibc-compat/lib/ld-linux-x86-64.so.2") {
            $LOADER_BIN = "$appdir/usr/glibc-compat/lib/ld-linux-x86-64.so.2";
        }
        if ($LOADER_BIN) {
            # Use loader both as program and argv[0] to satisfy FILE_AND_ARGV_ZERO semantics
            @LOADER_PREFIX = ($LOADER_BIN, $LOADER_BIN);
        }
    }

    # Ensure libperl.so soname exists for dynamic loader resolution inside AppImage
    if ($appdir && -d "$appdir/usr/lib/perl5/core_perl/CORE") {
        my $core = "$appdir/usr/lib/perl5/core_perl/CORE";
        if (! -e "$core/libperl.so") {
            opendir(my $dh, $core);
            my @cands = grep { /^libperl\.so\./ && -f "$core/$_" } readdir($dh);
            closedir($dh);
            if (@cands) {
                my $target = $cands[0];
                eval { symlink($target, "$core/libperl.so"); };
            }
        }
    }
}

my $_C = 1;
my $EXEC_STORM_TIME = 0.2;

# Auto-layout RDP typing pacing (the chunk loops in _typeRdpTextChunks and
# _typeRdpRunKeys): bytes/keys per invocation, the per-key delay in ms, and
# the per-key timeout budget derived from it.  Named so the per-chunk
# timeout sizing stays in sync with the delay actually passed to xdotool:
# retuning $RDP_KEY_DELAY_MS moves every timeout with it.
my $RDP_CHUNK_KEYS       = 200;
my $RDP_KEY_DELAY_MS     = 12;
my $RDP_TEXT_CHUNK_BYTES = 250;
# Timeout budget per key (or per byte on the legacy 'xdotool type' path),
# in seconds: the pacing delay times a 2.5x safety factor for a slow link
# (12 ms -> 0.03 s, the value both per-chunk timeout formulas used before
# it was named; derived, so a retuned delay keeps the timeouts in sync).
my $RDP_TIMEOUT_PER_KEY  = $RDP_KEY_DELAY_MS * 2.5 / 1000;

my @KPX;

my $NPOSX = 0;
my $NPOSY = 0;

my $right_click_deep = 0;

# Helper function for safe child_focus calls
sub _safe_child_focus {
    my $widget = shift;
    my $direction = shift // 'GTK_DIR_TAB_FORWARD';
    
    if (defined $widget && ref($widget) && $widget->can('child_focus')) {
        return $widget->child_focus($direction);
    }
    return 0;
}

# Helper function for safe widget packing to avoid gtk_box_pack warnings
sub _safe_pack_widget {
    my ($container, $widget, @pack_args) = @_;
    
    # Check if widget is valid
    return 0 unless (defined $widget && ref($widget));
    
    # Check if widget already has a parent
    if ($widget->can('get_parent') && defined $widget->get_parent()) {
        if ($ENV{ASBRU_DEBUG}) {
            print STDERR "DEBUG: Widget already has parent, removing first\n";
        }
        # Remove from current parent before adding to new container
        $widget->get_parent()->remove($widget);
    }
    
    # Now safely add to new container
    if ($container->can('pack_start')) {
        return $container->pack_start($widget, @pack_args);
    } elsif ($container->can('add')) {
        return $container->add($widget);
    }
    
    return 0;
}

my $COL_GREEN = "\e[1;38;5;2m";
my $COL_RED   = "\e[1;38;5;1m";
my $COL_BLUE  = "\e[1;38;5;33m";
my $COL_YELL  = "\e[1;38;5;11m";
my $COL_RESET = "\e[0m";

# END: Define GLOBAL CLASS variables
###################################################################

###################################################################
# START: Define CLASS methods

# CONSTRUCTOR: build GUI and setup callbacks
sub new {
    my $class = shift;
    my $self = {};

    $self->{_CFG} = shift;
    $self->{_UUID} = shift;
    $self->{_NOTEBOOK} = shift;
    $self->{_NOTEBOOKWINDOW} = shift;
    $self->{_CLUSTER} = shift // '';
    $self->{_MANUAL} = shift;

    $self->{_TABBED} = $self->{_CFG}{'environments'}{$$self{'_UUID'}}{'terminal options'}{'use personal settings'} ? $self->{_CFG}{'environments'}{$$self{'_UUID'}}{'terminal options'}{'open in tab'} // 1 : $self->{_CFG}{'defaults'}{'open connections in tabs'} // 1;
    if($ENV{ASBRU_DEBUG}) {
        print STDERR "DEBUG: Initial _TABBED=$$self{_TABBED} for UUID=$$self{_UUID}\n";
    }
    if(!$HAVE_VTE){
        # Provide a minimal placeholder so rest of code can check _VTE existence gracefully
        $self->{_GUI}{_VTE} = Gtk3::TextView->new();
        $self->{_GUI}{_VTE}->set_editable(0);
    }
    $self->{_NAME} = $self->{_CFG}{'environments'}{$$self{'_UUID'}}{'name'};
    $self->{_SPLIT} = 0;
    $self->{_SPLIT_VPANE} = 0;
    $self->{_SPLIT_VERTICAL} = 0;
    $self->{_POST_SPLIT} = 0;
    $self->{_PROPAGATE} = 1;
    $self->{_NO_UPDATE_CFG} = 0;
    $self->{_LAST_STATUS} = 'DISCONNECTED';
    $self->{_STATUS_UPDATER} = 0;
    $self->{_STATUS_COUNT} = 0;
    $self->{_LISTEN_COMMIT} = 1;
    $self->{_RESTART} = 0;
    $self->{_RECONNECTS} = 0;
    $self->{_GUI} = undef;
    $self->{_KEYS_BUFFER} = '';
    $self->{_SAVE_KEYS} = 1;
    $self->{_HAVE_PROMPT} = 0;
    $self->{_INTRO_PRESS} = 0;

    $self->{_SCRIPT_STATUS} = 'STOP';
    $self->{_SCRIPT_NAME} = '';

    $self->{_EXEC} = {};
    $self->{_EXEC_LAST} = join('.', gettimeofday());

    $self->{_BADEXIT} = 1;
    $self->{_GUILOCKED} = 0;
    $self->{CONNECTED} = 0;
    $self->{CONNECTING} = 0;
    $self->{ERROR} = '';
    $self->{_FULLSCREEN} = 0;
    $self->{_FSTOTAB} = 0;
    $self->{_NEW_DATA} = 0;
    $self->{_FOCUSED} = 0;
    $self->{FOCUS} = 0;
    $self->{EMBED} = $self->{_CFG}{'environments'}{$$self{_UUID}}{'embed'};
    
    # Auto-enable embedding for RDP connections if not explicitly configured
    my $method = eval { $self->{_CFG}{'environments'}{$$self{_UUID}}{'method'} } // '';
    if (!$self->{EMBED} && $method =~ /freerdp|rdesktop/i) {
        # Check if we're running under Wayland - GtkSocket doesn't work on Wayland
        my $is_wayland = ($ENV{WAYLAND_DISPLAY} || ($ENV{XDG_SESSION_TYPE} // '') eq 'wayland');
        if ($is_wayland) {
            # Try to use Xwayland for embedding instead of disabling
            my $xwayland_display = $ENV{DISPLAY};
            if ($xwayland_display && $xwayland_display =~ /^:\d+$/) {
                if ($ENV{ASBRU_DEBUG}) {
                    print STDERR "DIAG: Using Xwayland display $xwayland_display for EMBED on Wayland uuid=$self->{_UUID} method=$method\n";
                }
                # We can proceed with embedding using Xwayland
                my $embed_config = $self->{_CFG}{'environments'}{$$self{_UUID}}{'embed'};
                if (!defined($embed_config) || $embed_config eq '') {
                    $self->{EMBED} = 1;
                    print STDERR "DIAG: Auto-enabled EMBED for RDP connection in constructor uuid=$self->{_UUID} method=$method tabbed=$$self{_TABBED}\n" if $ENV{ASBRU_DEBUG};
                }
            } else {
                if ($ENV{ASBRU_DEBUG}) {
                    print STDERR "DIAG: No Xwayland available, skipping auto-enable EMBED for RDP connection uuid=$self->{_UUID} method=$method\n";
                }
            }
        } else {
            # Not on Wayland, normal embedding logic
            my $embed_config = $self->{_CFG}{'environments'}{$$self{_UUID}}{'embed'};
            if (!defined($embed_config) || $embed_config eq '') {
                $self->{EMBED} = 1;
                print STDERR "DIAG: Auto-enabled EMBED for RDP connection in constructor uuid=$self->{_UUID} method=$method tabbed=$$self{_TABBED}\n" if $ENV{ASBRU_DEBUG};
            }
        }
    }
    $self->{EMBED_CHECK_COUNT} = 0;
    $self->{EMBED_CHECK_TIMEOUT} = 250; # in milliseconds
    $self->{EMBED_CHECK_TIMEOUT_ID} = undef;
    $self->{VTE_EMULATION} = $self->{_CFG}{'environments'}{$$self{'_UUID'}}{'terminal options'}{'use personal settings'} ? $self->{_CFG}{'environments'}{$$self{'_UUID'}}{'terminal options'}{'terminal emulation'} // 0 : 0;

    ++$_C;
    $self->{_UUID_TMP} = "asbru_PID{$$}_n$_C";

    # By default, there is no session logs
    $self->{_LOGFILE} = '/dev/null';
    # If enabled at the session or global level, define the session logs file
    # accordingly. _sessionLogPath() validates the substituted pattern (and
    # the values _subst() inserts into it, e.g. the connection name) so a
    # crafted pattern cannot write outside the configured logs folder; an
    # invalid pattern falls back to the "no logging" default with a warning.
    if ($self->{_CFG}{'environments'}{$$self{_UUID}}{'save session logs'}) {
        $self->{_LOGFILE} = _sessionLogPath(
            $self->{_CFG}{'environments'}{$$self{_UUID}}{'session logs folder'},
            _subst($self->{_CFG}{'environments'}{$$self{_UUID}}{'session log pattern'}, $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP}),
            "connection $$self{_UUID}");
    } elsif ($self->{_CFG}{'defaults'}{'save session logs'}) {
        $self->{_LOGFILE} = _sessionLogPath(
            $self->{_CFG}{'defaults'}{'session logs folder'},
            _subst($self->{_CFG}{'defaults'}{'session log pattern'}, $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP}),
            'the global defaults');
    }
    $self->{_TMPCFG} = "$CFG_DIR/tmp/$$self{_UUID_TMP}freeze";

    $self->{_TMPPIPE} = $ENV{"ASBRU_TMP"}."/asbru_PID{$$}_n$_C.pipe";
    while (-f $$self{_TMPPIPE}) {
        ++$_C;
        $$self{_TMPPIPE} = $ENV{"ASBRU_TMP"}."/asbru_PID{$$}_n$_C.pipe";
    }
    unlink $$self{_TMPPIPE};

    $self->{_TMPSOCKET} = $ENV{"ASBRU_TMP"}."/asbru_PID{$$}_n$_C.socket";
    while (-f $$self{_TMPSOCKET}) {
        ++$_C;
        $$self{_TMPSOCKET} = $ENV{"ASBRU_TMP"}."/asbru_PID{$$}_n$_C.socket";
    }
    unlink $$self{_TMPSOCKET};

    $self->{_TMPSOCKETEXEC} = $ENV{"ASBRU_TMP"}."/asbru_PID{$$}_n$_C.exec.socket";
    while (-f $$self{_TMPSOCKETEXEC}) {
        ++$_C;
        $$self{_TMPSOCKETEXEC} = $ENV{"ASBRU_TMP"}."/asbru_PID{$$}_n$_C.exec.socket";
    }
    unlink $$self{_TMPSOCKETEXEC};

    $self->{_CMD} = '';
    $self->{_PID} = 0;
    $self->{_HISTORY} = ();
    $self->{_TEXT} = ();

    # Prepare the title
    my $name = $$self{_CFG}{'environments'}{$$self{_UUID}}{'name'};
    my $title = $$self{_CFG}{'environments'}{$$self{_UUID}}{'title'};
    $$self{_TITLE} = $title || $name;
    $$self{_TITLE} = _subst($$self{_TITLE}, $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP});

    # Build the GUI
    _initGUI($self) or return 0;
    # Setup callbacks
    _setupCallbacks($self) or return 0;
    # Load connection methods
    %{$$self{_METHODS}} = _getMethods($self, $PACMain::FUNCS{_MAIN}{_THEME}) or return 0;

    $PACMain::RUNNING{$$self{'_UUID_TMP'}}{'uuid'} = $$self{'_UUID'};
    $PACMain::RUNNING{$$self{'_UUID_TMP'}}{'terminal'} = $self;
    $PACMain::RUNNING{$$self{'_UUID_TMP'}}{'is_shell'} = 0;

    $PACMain::FUNCS{_KEYBINDS}->LoadHotKeys($$self{_CFG}, $$self{_UUID});

    $self->{_EXPECTED} = 0;
    $self->{_PULSE} = 1;
    $self->{_TOTAL} = 0;

    $self->{_SOCKET_CONN} = undef;
    $self->{_SOCKET_CLIENT} = undef;

    $self->{_SOCKET_CONN} = IO::Socket::UNIX->new(
        Type => SOCK_STREAM,
        Listen => 1,
        Local => $$self{_TMPSOCKET}
    ) or die "ERROR:$!";

    $self->{_SOCKET_CONN_EXEC} = IO::Socket::UNIX->new(
        Type => SOCK_STREAM,
        Listen => 1,
        Local => $$self{_TMPSOCKETEXEC}
    ) or die "ERROR:$!";

    # Add a Glib watcher to listen to new connections (in a non-blocking fashion)
    $self->{_SOCKET_WATCH_EXEC} = Glib::IO->add_watch(fileno($self->{_SOCKET_CONN_EXEC}), ['in', 'hup', 'err'], sub {
        my ($fd, $cond, $self) = @_;

        my $tmp_client;
        do {$tmp_client = $self->{_SOCKET_CONN_EXEC}->accept()} until defined $tmp_client;

        $self->{_SOCKET_CLIENT_EXEC} = $tmp_client;
        $self->{_SOCKET_CLIENT_EXEC}->blocking(0);

        return 1;

    }, $self);

    # Add a Glib watcher to listen to new connections (in a non-blocking fashion)
    $self->{_SOCKET_WATCH} = Glib::IO->add_watch(fileno($self->{_SOCKET_CONN}), ['in', 'hup', 'err'], sub {
        my ($fd, $cond, $self) = @_;

        if (($cond >= 'hup') || ($cond >= 'err')) {
            if (defined $self->{_SOCKET_CONN}) {
                $self->{_SOCKET_CONN}->close();
            }
            _wMessage($$self{_PARENTWINDOW}, sprintf(_t('Master socket at port %s was closed !!'), $self->{_SOCKET_PORT}));
            return 0;
        }

        my $tmp_client;
        do {
            $tmp_client = $self->{_SOCKET_CONN}->accept();
        } until defined $tmp_client;

        # Make sure that this client is a PAC client:
        if (!$self->_authClient($tmp_client)) {
            return 1;
        }

        $self->{_SOCKET_CLIENT} = $tmp_client;
        $self->{_SOCKET_CLIENT}->blocking(0);

        # Once we got the client, add a new Glib watcher to listen to incoming data from that client
        $self->{_SOCKET_CLIENT_WATCH} = Glib::IO->add_watch(fileno($self->{_SOCKET_CLIENT}), ['in', 'hup', 'err'], \&_watchConnectionData, $self);

        return 1;

    }, $self);

    #Accessability shortcuts
    $$self{variables}=$$self{_CFG}{environments}{$$self{_UUID}}{variables};

    # Autohide non tabbed help terminals
    if ((defined $$self{_WINDOWTERMINAL})&&(!$$self{_CFG}{'defaults'}{'debug'})&&(!$$self{EMBED})&&($$self{_CFG}{'environments'}{$$self{_UUID}}{'method'} =~ /vnc/i)) {
        $$self{_WINDOWTERMINAL}->hide();
    }

    bless($self, $class);
    if ($ENV{VERBOSE}) {
        my $uuid = $$self{_UUID} // '';
        my $method = $$self{_CFG}{'environments'}{$uuid}{'method'} // '' if $$self{_CFG} && $uuid;
        print STDERR "DIAG: PACTerminal->new uuid=$uuid method=$method tabbed=$$self{_TABBED} embed=$$self{EMBED}\n";
    }
    return $self;
}

# DESTRUCTOR
sub DESTROY {
    my $self = shift;
    if (defined $self->{_SOCKET_CONN}) {
        $self->{_SOCKET_CONN}->close();
    }
    if (defined $self->{_SOCKET_CLIENT}) {
        $self->{_SOCKET_CLIENT}->close();
    }
    undef $self;
    return 1;
}

# Launch connection
sub start {
    my $self = shift;
    $$self{_KEYS_RECEIVE} = shift // undef;

    # DEBUGGING: Check initial state at start of function
    my $start_method = eval { $$self{_CFG}{'environments'}{$$self{_UUID}}{'method'} } // 'undefined';
    my $current_embed = $$self{'EMBED'} // 'undefined';
    my $config_embed = eval { $$self{_CFG}{'environments'}{$$self{_UUID}}{'embed'} } // 'undefined';
    print "DEBUG START: Initial state - method='$start_method' UUID='$$self{_UUID}' current_embed='$current_embed' config_embed='$config_embed'\n";

    # Diagnostic: initial start invocation details
    if ($PACMain::FUNCS{_MAIN} && $PACMain::FUNCS{_MAIN}{_VERBOSE}) {
        my $m = eval { $$self{_CFG}{'environments'}{$$self{_UUID}}{'method'} } // 'undef';
        my $n = eval { $$self{_CFG}{'environments'}{$$self{_UUID}}{'name'} } // 'undef';
        print STDERR "DIAG: PACTerminal->start uuid=$$self{_UUID} name=$n method=$m embed=" . ($$self{EMBED}//0) . " reconnects=" . ($$self{'_RECONNECTS'}//0) . "\n";
    }

    if ($$self{CONNECTED} || $$self{CONNECTING}) {
        return 1;
    }
    my $name = $$self{_CFG}{'environments'}{$$self{_UUID}}{'name'};
    my $title = $$self{_TITLE};
    my $method = $$self{_CFG}{'environments'}{$$self{_UUID}}{'method'};
    my $reconnect_count = '';

    # Check that session information is still valid
    if (!defined($name)) {
        # Session is invalid for some reason, ignore
        return 0;
    }

    # If this terminal requires a KeePass database file and that we don't have a connection to a KeePass file yet; ask for the database password now
    # Lazy-crypt: defaults/keepass/password may still be ciphertext in lazy
    # mode; decrypt the defaults secrets before handing the master password
    # to KeePass (idempotent; re-encrypted on save).
    PACCryptStore::decrypt_defaults($$self{_CFG});
    if (!$PACMain::FUNCS{_KEEPASS}->hasMasterPassword() && $PACMain::FUNCS{_KEEPASS}->hasKeePassField($$self{_CFG}, $$self{_UUID})) {
        if ($$self{_CFG}{defaults}{keepass}{password}) {
            $PACMain::FUNCS{_KEEPASS}->setMasterPassword($$self{_CFG}{defaults}{keepass}{password});
        } else {
            my $kpxc = PACKeePass->new(0, $$self{_CFG}{defaults}{keepass});
            $kpxc->getMasterPassword($$self{_PARENTWINDOW});
        }
    }

    if ($$self{'_RECONNECTS'}) {
        $reconnect_count = " ${COL_RED}" . _t('attempt:') . "$$self{'_RECONNECTS'}${COL_RESET}";
    }
    my $verb;
    if ($method eq 'generic') {
        $verb = $$self{'_RECONNECTS'} ? _t('RELAUNCHING') : _t('LAUNCHING');
    } else {
        $verb = $$self{'_RECONNECTS'} ? _t('RECONNECTING WITH') : _t('CONNECTING WITH');
    }
    # Keep the whole line as a Perl character string and let _vteFeed()
    # encode it once.  Encoding here and concatenating the (character based)
    # reconnect suffix afterwards double-encoded the header and produced
    # mojibake such as "ÐÐ ÐÐÐ®ÐÐÐ Ð" on reconnect attempts.
    my $string = "${COL_GREEN}${verb}${COL_RESET} ${COL_YELL}$title${COL_RESET}";
    if ($$self{_GUI}{_VTE}) {
        _vteFeed($$self{_GUI}{_VTE}, "\r\n$string (" . (localtime(time)) . ")$reconnect_count\r\n\n");
    } else {
        print STDERR "WARN: VTE widget undefined early in start() uuid=$$self{_UUID}\n";
    }

    $$self{_PULSE} = 1;

    # Check for pre-connection commands execution
    $self->_wPrePostExec('local before');

    # Prepare a timer to "pulse" the progress bar while connecting
    $$self{_PULSE_TIMER} = Glib::Timeout->add (100, sub {
        if ($$self{_PULSE} && defined $$self{_GUI}{pb} && $$self{_GUI}{pb}->get_property('visible')) {
            $$self{_GUI}{pb}->pulse;
            return 1;
        } else {
            delete $$self{_PULSE_TIMER};
            return 0;
        }
    });

    $$self{_CFG}{'tmp'}{'log file'} = $$self{_LOGFILE};
    $$self{_CFG}{'tmp'}{'socket'} = $$self{_TMPSOCKET};
    $$self{_CFG}{'tmp'}{'socket exec'} = $$self{_TMPSOCKETEXEC};
    $$self{_CFG}{'tmp'}{'uuid'} = $$self{_UUID_TMP};

    if ($$self{'EMBED'}) {
        print STDERR "DIAG: EMBED mode enabled for connection uuid=$$self{_UUID}\n" if ($PACMain::FUNCS{_MAIN} && $PACMain::FUNCS{_MAIN}{_VERBOSE});
        # EMBED initialization will be done when connection starts and GUI is ready
    } else {
        delete $$self{_CFG}{'tmp'}{'xid'};
        delete $$self{_CFG}{'tmp'}{'width'};
        delete $$self{_CFG}{'tmp'}{'height'};
    }

    # Duplicate and dump non-persistent configuration into temporal file for 'asbru_conn'
    my %new_cfg;
    $new_cfg{'defaults'} = dclone($$self{_CFG}{'defaults'});
    $new_cfg{'environments'}{$$self{_UUID}} = dclone($$self{_CFG}{'environments'}{$$self{_UUID}});
    $new_cfg{'tmp'} = dclone($$self{_CFG}{'tmp'});
    
    # Debug: check XID in config before saving
    if ($ENV{ASBRU_DEBUG}) {
        my $saved_xid = $new_cfg{'tmp'}{'xid'} // 'undefined';
        my $current_xid = $$self{_CFG}{'tmp'}{'xid'} // 'undefined';
        print STDERR "DEBUG: Config XID before save: current=$current_xid, saved=$saved_xid\n";
    }
    
    if (defined $$self{_MANUAL}) {
        $new_cfg{'environments'}{$$self{_UUID}}{'auth type'} = $$self{_MANUAL};
    }
    if ($$self{_CFG}{'environments'}{$$self{_UUID}}{'method'} =~ /ssh/i && $$self{_CFG}{'environments'}{$$self{_UUID}}{'connection options'}{'randomSocksTunnel'}) {
        my $SOCKS5PORT = _getLocalPort(10240 + int(rand(65535 - 10240)));
        $PACMain::SOCKS5PORTS{$$self{_UUID_TMP}} = $SOCKS5PORT;
        $new_cfg{'tmp'}{'randomSocksTunnel'} = $SOCKS5PORT;
    }
    
    # Initialize embedding if enabled and GUI is ready (before saving config)
    if ($$self{'EMBED'}) {
        # Always reinitialize socket for each connection to ensure unique XID
        print STDERR "DIAG: Initializing EMBED socket before spawning connection uuid=$$self{_UUID}\n" if $ENV{ASBRU_DEBUG};
        my $result = _initEmbedSocket($self);
        if ($result && $$self{_CFG}{'tmp'}{'xid'}) {
            print STDERR "DIAG: EMBED socket initialized successfully, XID=$$self{_CFG}{'tmp'}{'xid'}\n" if $ENV{ASBRU_DEBUG};
            # Update new_cfg with the generated XID
            $new_cfg{'tmp'}{'xid'} = $$self{_CFG}{'tmp'}{'xid'};
            $new_cfg{'tmp'}{'width'} = $$self{_CFG}{'tmp'}{'width'};
            $new_cfg{'tmp'}{'height'} = $$self{_CFG}{'tmp'}{'height'};
        } else {
            print STDERR "WARN: EMBED socket initialization failed, disabling embedding\n";
            $$self{'EMBED'} = 0;
            delete $$self{_CFG}{'tmp'}{'xid'};
        }
    }
    
    # Lazy-crypt store: the live configuration keeps its secret fields
    # encrypted (and marked), but asbru_conn uses the passwords in the clear.
    # Decipher the snapshot here - it is already a dclone, so the live
    # configuration stays lazy - and strip() so no '_crypt' marker ever
    # reaches the temporal file.  decrypt_all() is a no-op on an already
    # plaintext (eager) configuration, so this is safe either way.
    PACCryptStore::decrypt_all(\%new_cfg);
    PACCryptStore::strip(\%new_cfg);

    nstore(\%new_cfg, $$self{_TMPCFG}) or die"ERROR: Could not save AsbruX config file '$$self{_TMPCFG}': $!";
    
    # Debug: Final config saved to asbru_conn
    if ($ENV{ASBRU_DEBUG}) {
        my $final_xid = $new_cfg{'tmp'}{'xid'} // 'undefined';
        my $final_embed = $$self{'EMBED'} // 'undefined';
        print STDERR "DEBUG: Final config saved: XID=$final_xid EMBED=$final_embed tmpcfg=$$self{_TMPCFG}\n";
    }
    
    undef %new_cfg;

    # Delete the oldest auto-saved session log
    if ($$self{_CFG}{'environments'}{$$self{_UUID}}{'save session logs'}) {
        if (-w $$self{_CFG}{'environments'}{$$self{_UUID}}{'session logs folder'}) {
            _deleteOldestSessionLog($$self{_UUID}, $$self{_CFG}{'environments'}{$$self{_UUID}}{'session logs folder'}, $$self{_CFG}{'environments'}{$$self{_UUID}}{'session logs amount'});
        } else {
            print STDERR "WARN: Unable to write into the session logs folder [$$self{_CFG}{'environments'}{$$self{_UUID}}{'session logs folder'}], session logs will not be recorded.\n";
            print STDERR "WARN: Check your terminal settings to fix the issue.\n";
        }
    }
    if (!$$self{_CFG}{'environments'}{$$self{_UUID}}{'save session logs'} && $$self{_CFG}{'defaults'}{'save session logs'}) {
        if (-w $$self{_CFG}{'defaults'}{'session logs folder'}) {
            _deleteOldestSessionLog($$self{_UUID}, $$self{_CFG}{'defaults'}{'session logs folder'}, $$self{_CFG}{'defaults'}{'session logs amount'});
        } else {
            print STDERR "WARN: Unable to write into the session logs folder [$$self{_CFG}{'defaults'}{'session logs folder'}], session logs will not be recorded.\n";
            print STDERR "WARN: Check your global preferences to fix the issue.\n";
        }
    }

    $$self{CONNECTING} = 1;
    $PACMain::FUNCS{_STATS}->start($$self{_UUID});
    my $isCluster = $$self{_CLUSTER} ? 1 : 0;
    # Start and fork our connector
    my @args;
    my $spawn_env;
    my $subCwd = $method eq 'PACShell' ? $$self{_CFG}{'defaults'}{'shell directory'} : '.';
    my $use_login_shell = $$self{_CFG}{'defaults'}{'use login shell to connect'};
    $use_login_shell = 0 if $ENV{ASBRU_IS_APPIMAGE};
    # Special-case local shell: spawn the configured shell directly inside VTE for robustness
    if (($method // '') eq 'PACShell') {
        my $sh_bin = $$self{_CFG}{'defaults'}{'shell binary'} || $SHELL_BIN;
        my $sh_opts = $$self{_CFG}{'defaults'}{'shell options'} || '';
        my @opt_tokens = grep { length($_) } split(/\s+/, $sh_opts);
        # Duplicate argv[0] to satisfy FILE_AND_ARGV_ZERO semantics
        @args = [$sh_bin, $sh_bin, @opt_tokens];
        # Use external minimal env and working dir
        $spawn_env = $ENV{'ASBRU_ENV_FOR_EXTERNAL'} // '';
        $spawn_env .= " ASBRU_SUB_CWD='$subCwd'";
        # Ensure TERM/SHELL present
        foreach my $pair (['TERM', ($ENV{TERM} // 'xterm-256color')], ['SHELL', ($ENV{SHELL} // $sh_bin)]) {
            my ($k,$v) = @$pair; $spawn_env .= " $k='$v'" if index($spawn_env, "$k=") < 0;
        }
        my @arr_spawn_env = $self->_convertEnv($spawn_env);
        if ($PACMain::FUNCS{_MAIN}{_VERBOSE}) {
            my $dbg_args = join(' ', @{$args[0]});
            print STDERR "DIAG: about to spawn local shell uuid=$$self{_UUID} method=$method cwd=$subCwd args=[${dbg_args}] env='$spawn_env'\n";
        }
        my $ok = eval { $$self{_GUI}{_VTE}->spawn_sync([], $subCwd, @args, \@arr_spawn_env, 'G_SPAWN_FILE_AND_ARGV_ZERO', undef, undef, undef); };
        if (!$ok || $@) {
            $$self{ERROR} = "ERROR: VTE could not start local shell '$sh_bin' with opts '$sh_opts' at: $@";
            print STDERR "DIAG: spawn_sync failed (local shell) uuid=$$self{_UUID} args=@args env=$spawn_env error=$@\n";
            $$self{CONNECTING} = 0;
            return 0;
        } else {
            print STDERR "DIAG: spawn_sync ok (local shell) uuid=$$self{_UUID} method=$method\n" if $PACMain::FUNCS{_MAIN}{_VERBOSE};
        }
    }
    elsif ($use_login_shell) {
        # Use login shell but execute the in-bundle perl explicitly (via loader if available)
        my $cmd = '';
        if (@LOADER_PREFIX) {
            my ($ld0, $ld_argv0) = @LOADER_PREFIX;
            $cmd = "($ENV{'ASBRU_ENV_FOR_INTERNAL'} '$ld0' '$PERL_BIN' '$PAC_CONN' '$$self{_TMPCFG}' '$$self{_UUID}' '$isCluster'; exit)";
        } else {
            $cmd = "($ENV{'ASBRU_ENV_FOR_INTERNAL'} '$PERL_BIN' '$PAC_CONN' '$$self{_TMPCFG}' '$$self{_UUID}' '$isCluster'; exit)";
        }
        @args = [$SHELL_BIN, $SHELL_NAME, '-l', '-c', $cmd];
        $spawn_env = $ENV{'ASBRU_ENV_FOR_EXTERNAL'};
    } else {
        # Direct exec of perl + asbru_conn (no shell). Use loader when available
        if (@LOADER_PREFIX) {
            @args = [@LOADER_PREFIX, $PERL_BIN, $PAC_CONN, $$self{_TMPCFG}, $$self{_UUID}, $isCluster];
        } else {
            # Duplicate $PERL_BIN to satisfy FILE_AND_ARGV_ZERO semantics
            @args = [$PERL_BIN, $PERL_BIN, $PAC_CONN, $$self{_TMPCFG}, $$self{_UUID}, $isCluster];
        }
        $spawn_env = "";
    }
    $spawn_env .= " ASBRU_SUB_CWD='$subCwd'";
    # Keep the GUI locale available to asbru_conn so its user-facing messages
    # are translated even though LANG is forced to English for parsing.
    if (($method // '') ne 'PACShell' && ($ENV{'ASBRU_UI_LANG'} // '') ne '') {
        $spawn_env .= " ASBRU_UI_LANG='$ENV{'ASBRU_UI_LANG'}'";
    }
    # Ensure essential runtime env is present for AppImage children (always add/merge)
    if ($ENV{ASBRU_IS_APPIMAGE}) {
        # Build a robust child LD_LIBRARY_PATH which includes CORE and all bundled lib dirs, CORE first
        my $appdir = $ENV{APPDIR} // '';
        my $ld_existing = $ENV{LD_LIBRARY_PATH} // '';
        my $ld_child = '';
        if ($appdir) {
            my @libdirs = (
                "$appdir/usr/lib/perl5/core_perl/CORE",
                "$appdir/lib",
                "$appdir/usr/local/lib",
                "$appdir/usr/lib",
                "$appdir/usr/lib64",
                "$appdir/usr/lib/x86_64-linux-gnu"
            );
            my @ordered = ();
            foreach my $d (@libdirs) {
                next unless length $d;
                push @ordered, $d unless grep { $_ eq $d } @ordered;
            }
            $ld_child = join(':', @ordered);
        }
        # Append any existing LD_LIBRARY_PATH from parent at the end to preserve host hints
        if ($ld_existing ne '') {
            $ld_child = length($ld_child) ? "$ld_child:$ld_existing" : $ld_existing;
        }
        # Compose essential runtime env; avoid adding empty values
        my @vars = qw(PERL5LIB GI_TYPELIB_PATH XDG_DATA_DIRS XDG_CONFIG_DIRS GTK_PATH GTK_EXE_PREFIX GTK_DATA_PREFIX GDK_PIXBUF_MODULE_FILE GTK_IM_MODULE GTK_IM_MODULE_FILE PANGO_LIBDIR APPDIR PATH LANG TERM SHELL DISPLAY XAUTHORITY WAYLAND_DISPLAY XDG_SESSION_TYPE XDG_RUNTIME_DIR);
        foreach my $k (@vars) {
            next unless defined $ENV{$k} && $ENV{$k} ne '';
            my $v = $ENV{$k};
            $spawn_env .= " $k='$v'";
        }
        # LC_ALL only if non-empty
        if (defined $ENV{LC_ALL} && $ENV{LC_ALL} ne '') { $spawn_env .= " LC_ALL='$ENV{LC_ALL}'"; }
        # Ensure LANG always has a sane installed default to avoid locale warnings
        if (index($spawn_env, " LANG=") < 0) {
            my $child_lang = $ENV{'ASBRU_CHILD_LANG'} // 'C.UTF-8';
            $spawn_env .= " LANG='$child_lang'";
        }
    # Finally, set the merged LD_LIBRARY_PATH (CORE first)
    if ($ld_child ne '') { $spawn_env .= " LD_LIBRARY_PATH='$ld_child'"; }
    }
    my @arr_spawn_env = $self->_convertEnv($spawn_env);
    if (($method // '') ne 'PACShell') {
        if ($PACMain::FUNCS{_MAIN}{_VERBOSE}) {
            my $dbg_args = join(' ', @{$args[0]});
            print STDERR "DIAG: about to spawn asbru_conn uuid=$$self{_UUID} method=$method tmpcfg=$$self{_TMPCFG} cluster=$isCluster args=[${dbg_args}] env='$spawn_env'\n";
        }
        my $spawnSyncResult = undef;
        eval {
            $spawnSyncResult = $$self{_GUI}{_VTE}->spawn_sync([], undef, @args, \@arr_spawn_env, 'G_SPAWN_FILE_AND_ARGV_ZERO', undef, undef, undef);
        };
        if (!$spawnSyncResult || $@) {
            $$self{ERROR} = "ERROR: VTE could not fork command '$PAC_CONN $$self{_TMPCFG} $$self{_UUID} $isCluster $subCwd'!! at: $@";
            print STDERR "DIAG: spawn_sync failed uuid=$$self{_UUID} args=@args env=$spawn_env error=$@\n";
            $$self{CONNECTING} = 0;
            return 0;
        } else {
            print STDERR "DIAG: spawn_sync ok uuid=$$self{_UUID} pid? (implicit) method=$method\n" if $PACMain::FUNCS{_MAIN}{_VERBOSE};
        }
    }

    # ... and save its data
    $PACMain::RUNNING{$$self{'_UUID_TMP'}}{'uuid'} = $$self{_UUID};
    $PACMain::RUNNING{$$self{'_UUID_TMP'}}{'start_time'} = time;

    foreach my $exp (@{$$self{_CFG}{'environments'}{$$self{_UUID}}{'expect'}}) {
        if (!($$exp{'active'} // 0)) {
            next;
        }
        ++$$self{_TOTAL};
    }

    # Create a progressbar and add it to GUI's bottombox
    $$self{_GUI}{pb} = Gtk3::ProgressBar->new();
    $$self{_GUI}{bottombox}->pack_start($$self{_GUI}{pb}, 0, 1, 0);
    $$self{_GUI}{pb}->show();

    if ($$self{_CLUSTER}) {
        $PACMain::FUNCS{_CLUSTER}->addToCluster($$self{_UUID_TMP}, $$self{_CLUSTER});
    }

    $self->_startSendStringTimeout();

    # If this is a Local shell (PACShell), mark as connected immediately to keep UI stable
    if (($method // '') eq 'PACShell') {
        # Stop pulsing and remove progress bar if present
        $$self{_PULSE} = 0;
        if (defined $$self{_GUI}{pb}) {
            eval { $$self{_GUI}{pb}->hide(); };
            eval { $$self{_GUI}{bottombox}->remove($$self{_GUI}{pb}); };
            delete $$self{_GUI}{pb};
        }
        $$self{CONNECTED} = 1;
        $$self{CONNECTING} = 0;
        if ($$self{_GUI}{status}) {
            $$self{_GUI}{status}->push(0, _t('Connected'));
        }
    }

    $$self{_CFG}{'environments'}{$$self{_UUID}}{'startup script'} and $PACMain::FUNCS{_SCRIPTS}->_execScript($$self{_CFG}{'environments'}{$$self{_UUID}}{'startup script name'}, $self->{_PARENTWINDOW}, $$self{_UUID_TMP});
    $$self{_GUI}{_VTE}->grab_focus();
    if ($PACMain::FUNCS{_MAIN}{_Vte}{has_bright}) {
        $$self{_GUI}{_VTE}->set_bold_is_bright($$self{_CFG}{'defaults'}{'bold is brigth'});
    }
    return 1;
}

# Converts env vars string list to array
sub _setStatusIconFromPACIcons {
    my ($widget, $logical, $fallback) = @_;

    return 0 unless $widget;

    my $image = PACIcons::icon_image($logical, $fallback);
    my $pixbuf = $image ? $image->get_pixbuf : undef;
    $widget->set_from_pixbuf($pixbuf) if $pixbuf;

    return $pixbuf ? 1 : 0;
}

sub _convertEnv {
    my $self = shift;
    my $env_string = shift;
    my @matches = ();
    while ($env_string =~ /(?<envName>\w+)=(?<envValue>(?<quot>['"])(.*?)\k{quot}|[^\s]+)/g) {
        my $name = $+{envName};
        my $val  = $+{envValue} // '';
        # Strip surrounding quotes if present
        if ($val =~ /^(['"])(.*)\1$/) { $val = $2; }
        push @matches, "$name=$val";
    }
    return @matches;
}

# Stop and close GUI
sub stop {
    my $self = shift;
    my $force = shift // 0;
    my $deep = shift // 0;

    my $name = $self->{_CFG}{'environments'}{$$self{_UUID}}{'name'};
    my $title = $self->{_CFG}{'environments'}{$$self{_UUID}}{'title'};

    # First of all, save THIS page's widget (to prevent closing a not selected tab)
    my $p_widget = $$self{_GUI}{_VBOX};

    # Set mouse pointer in case a postexec was executed
    if ($p_widget->get_window()) {
        $p_widget->get_window()->set_cursor(Gtk3::Gdk::Cursor->new('left-ptr'));
    }

    if ($NPOSX>0) {
        $NPOSX--;
        if (($NPOSY>0)&&($NPOSX==0)) {
            $NPOSY--;
            $NPOSX=2;
        }
    } elsif ($NPOSY>0) {
        $NPOSY--;
        $NPOSX=1;
    }

    # TODO : This coding sequence looks repeated unless is it is necessary to confirm connection that many times

    # May be user wants to close without confirmation...
    if ((! $force) && ($self->{CONNECTED})) {
        # Ask for confirmation
        if (!_wConfirm($$self{_WINDOWTERMINAL}, sprintf(_t("Are you sure you want to close '%s'?"), ($$self{_SPLIT} ? _t('this split tab') : __($$self{_TITLE}))), 'yes')) {
            return 1;
        }

        # Check for post-connection commands execution
        if ($$self{CONNECTED}){
            $self->_wPrePostExec('local after');
        }
    } elsif (! $force) {
        # Check for post-connection commands execution
        if ($$self{CONNECTED}) {
            $self->_wPrePostExec('local after');
        }
    }

    if ($$self{_CLUSTER} ne '') {
        $PACMain::FUNCS{_CLUSTER}->delFromCluster($$self{_UUID_TMP}, $$self{_CLUSTER});
    }

    # Send any configured keypress to close the forked binary
    if ($$self{CONNECTED} && defined $$self{_METHODS}{$$self{_CFG}{'environments'}{$$self{_UUID}}{'method'}}{'escape'}) {
        foreach my $esc (@{$$self{_METHODS}{$$self{_CFG}{'environments'}{$$self{_UUID}}{'method'}}{'escape'}}) {
            _vteFeedChild($$self{_GUI}{_VTE}, $esc);
        }
    }

    _vteFeedChild($$self{_GUI}{_VTE}, "__PAC__STOP__$$self{_UUID}__$$self{_PID}__");

    $$self{CONNECTED} = 0;

    if ($$self{_SPLIT} && $PACMain::RUNNING{$$self{_SPLIT}}{terminal}{CONNECTED}) {
        return 1;
    }
    if ($$self{_SPLIT} && $deep) {
        $PACMain::RUNNING{$$self{_SPLIT}}{terminal}->stop(1, 0);
    }

    # Try to ensure we leave no background "asbru_conn" processes running after closing the terminal
    $self->_disconnectTerminal();
    if ($$self{_PID}) {
        $PACMain::FUNCS{_STATS}->stop($$self{_UUID});
    }

    # Delete me from the running terminals list
    delete $PACMain::RUNNING{$$self{_UUID_TMP}};
    $PACMain::FUNCS{_CLUSTER}->_updateGUI();

    if (defined $$self{_SOCKET_CLIENT}) {
        $$self{_SOCKET_CLIENT}->close();
    }
    if (defined $$self{_SOCKET_CLIENT_WATCH}) {
        eval {
            Glib::Source->remove($$self{_SOCKET_CLIENT_WATCH});
        };
    }
    if (defined $$self{_SEND_STRING}) {
        eval {
            Glib::Source->remove($$self{_SEND_STRING});
            undef $$self{_SEND_STRING};
        };
    }
    $self->_stopEmbedKidnapTimeout();

    # Finish the GUI
    if ($$self{_TABBED}) {
        my $p_num = -1;
        if ($$self{_SPLIT}) {
            $p_num = $$self{_NOTEBOOK}->page_num($p_widget->get_parent());
        } else {
            $p_num = $$self{_NOTEBOOK}->page_num($p_widget);
        }

        # Skip destruction if this tab does not exists after having answered to _wConfirm
        if ($p_num >= 0) {
            $$self{_NOTEBOOK}->remove_page($p_num);
        }
    } else {
        $$self{_WINDOWTERMINAL}->destroy();
        undef($$self{_WINDOWTERMINAL});
    }

    unlink($$self{_TMPCFG});
    unlink($$self{_TMPPIPE});
    unlink($$self{_TMPSOCKET});
    unlink($$self{_TMPSOCKETEXEC});
    if (!($self->{_CFG}{'defaults'}{'save session logs'} || $self->{_CFG}{'environments'}{$$self{_UUID}}{'save session logs'})) {
        unlink($$self{_LOGFILE});
    }

    # If I was a temporal UUID, delete me
    if ($$self{_UUID} =~ /^_tmp_/go) {
        delete $$self{_CFG}{environments}{$$self{_UUID}};
    }

    delete $PACMain::SOCKS5PORTS{$$self{_UUID_TMP}};

    # And delete ourselves
    $$self{_GUI} = undef;
    undef $self;

    return 1;
}

sub lock {
    my $self = shift;
    $$self{_TABBED} and $$self{_GUI}{_TABLBL}->set_sensitive(0);
    $$self{_GUI}{_VBOX}->set_sensitive(0);
    $$self{_GUILOCKED} = 1;
    return 1;
}

sub unlock {
    my $self = shift;
    $$self{_TABBED} and $$self{_GUI}{_TABLBL}->set_sensitive(1);
    $$self{_GUI}{_VBOX}->set_sensitive(1);
    $self->_updateCFG();
    $$self{_GUILOCKED} = 0;
    return 1;
}

# END: Define CLASS methods
###################################################################

###################################################################
# START: Private functions definitions

# Create a Glib timeout to programatically send a given string to the connected terminal (if so is configured!)
sub _startSendStringTimeout {
    my $self = shift;
    defined $$self{_SEND_STRING} and Glib::Source->remove($$self{_SEND_STRING});
    $$self{_CFG}{environments}{$$self{_UUID}}{'send string active'} and $$self{_SEND_STRING} = Glib::Timeout->add_seconds(
        $$self{_CFG}{environments}{$$self{_UUID}}{'send string every'},
        sub {
            if (not $$self{CONNECTED} && $$self{_CFG}{environments}{$$self{_UUID}}{'send string active'}) {
                return 1;
            }

            my $txt = $$self{_CFG}{environments}{$$self{_UUID}}{'send string txt'};
            my $intro = $$self{_CFG}{environments}{$$self{_UUID}}{'send string intro'};
            $txt = _subst($txt, $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP});
            _vteFeedChild($$self{_GUI}{_VTE}, $txt . ($intro ? "\n" : ''));

            return 1;
        }
    );
}

# Find out a free local TCP port
sub _getLocalPort {
    my $LPORT = shift;

    my $default_ping_port = $ENV{ASBRU_PING_PORT} // 22;
    my $PING = Net::Ping->new({ proto => 'tcp', timeout => 5, port => $default_ping_port });
    # Guard service-name based checks; default to no service check if unavailable
    eval {
        $PING->tcp_service_check(1);
        1;
    } or do {
    $PING->tcp_service_check(0);
    $PING->port_number($default_ping_port);
    };

    for (my $break = 0; $break < 100; ++$break) {
        $PING->port_number($LPORT);
        if (!$PING->ping('localhost')) {
            return $LPORT;
        }
        $LPORT++;
    }
    return $LPORT;
}

sub _initGUI {
    my $self = shift;

    my $tabs = $$self{_NOTEBOOK};

    # Create a GtkVBox and its child widgets:
    $$self{_GUI}{_VBOX} = Gtk3::VBox->new(0, 0);

    $$self{_GUI}{_HBOX} = Gtk3::HPaned->new();

    #### $vbox 1st row: this will contain an HBOX with Gnome's VTE and keypresses list

    # Create a GtkScrolledWindow,
    # Create scrolled window using compatibility layer (AI-assisted modernization)
    my $sc = PACCompat::create_scrolled_window();
    $sc->set_policy('automatic', 'automatic');
    # Note: set_shadow_type deprecated in GTK4, handled by compatibility layer

    # Build a Gnome VTE Terminal (AI-assisted modernization: VTE 3.91/2.91 compatible)
    $$self{_GUI}{_VTE} = PACVte::new_terminal();

    # , add VTE to the scrolled window and...
    if (!$$self{'EMBED'}) {
        $$self{_GUI}{_VTE}->set_size_request(200, 100);
        $sc->add($$self{_GUI}{_VTE});
    }

    if (!$$self{'EMBED'}) {
        $$self{_GUI}{_VBOX}->pack_start($$self{_GUI}{_HBOX}, 1, 1, 0);

        # ... put this scrolled vte in $vbox
        $$self{_GUI}{_HBOX}->pack1($sc, 1, 0);
        $$self{_GUI}{_HBOX}->set_position(3000);

        $$self{FOCUS} = $$self{_GUI}{_VTE};
    } else {
        # Create socket parent window using compatibility layer (AI-assisted modernization)
        $$self{_GUI}{_SOCKET_PARENT_WINDOW} = PACCompat::create_scrolled_window();
        $$self{_GUI}{_SOCKET_PARENT_WINDOW}->set_policy('automatic', 'automatic');
        # Note: set_shadow_type deprecated in GTK4, handled by compatibility layer
        $$self{_GUI}{_SOCKET_PARENT_WINDOW}->hide();
        $$self{_GUI}{_VBOX}->pack_start($$self{_GUI}{_SOCKET_PARENT_WINDOW}, 1, 1, 0);

        $$self{_GUI}{_VBOX}->pack_start($$self{_GUI}{_VTE}, 1, 1, 0);
    }

    #### $vbox 2nd row: this will contain local/remote macros

    # MACROS Combobox??
    if ($$self{_CFG}{'defaults'}{'show commands box'} == 1) {
        $$self{_GUI}{_MACROSBOX} = Gtk3::HBox->new(0, 0);
        $$self{_GUI}{_VBOX}->pack_start($$self{_GUI}{_MACROSBOX}, 0, 1, 0);

        # Create a GtkButton and add it to $macrosbox
        $$self{_GUI}{_BTNLOCALTERMINALEXEC} = Gtk3::Button->new_with_mnemonic(_t('_Local'));
        $$self{_GUI}{_BTNLOCALTERMINALEXEC}->set_property('can_focus', 0);
        $$self{_GUI}{_BTNLOCALTERMINALEXEC}->set_sensitive(0);
    $$self{_GUI}{_BTNLOCALTERMINALEXEC}->set_image(PACIcons::icon_image('execute','system-run'));
        $$self{_GUI}{_BTNLOCALTERMINALEXEC}->set_size_request(60, 25);
        $$self{_GUI}{_BTNLOCALTERMINALEXEC}->set('can_focus', 0);
        $$self{_GUI}{_MACROSBOX}->pack_start($$self{_GUI}{_BTNLOCALTERMINALEXEC}, 0, 1, 0);

        # Create a GtkComboBox and add it to $macrosbox
        $$self{_GUI}{_CBLOCALEXECTERMINAL} = Gtk3::ComboBoxText->new();
        $$self{_GUI}{_CBLOCALEXECTERMINAL}->set_property('can_focus', 0);
        $$self{_GUI}{_CBLOCALEXECTERMINAL}->set_size_request(200, -1); # Limit combobox hsize!!
        $$self{_GUI}{_CBLOCALEXECTERMINAL}->set_sensitive(0);
        $$self{_GUI}{_CBLOCALEXECTERMINAL}->set_size_request(30, 25);
        $$self{_GUI}{_CBLOCALEXECTERMINAL}->set('can_focus', 0);
        $$self{_GUI}{_MACROSBOX}->pack_start($$self{_GUI}{_CBLOCALEXECTERMINAL}, 1, 1, 0);

        # Checkbutton to send or not to all terminals in cluster
        $$self{_GUI}{_MACROSCLUSTER} = Gtk3::CheckButton->new_with_label(_t('Sending THIS: '));
        $$self{_GUI}{_MACROSCLUSTER}->set('can-focus', 0);
        $$self{_GUI}{_MACROSCLUSTER}->signal_connect('toggled', sub {
            my $str = $$self{_GUI}{_MACROSCLUSTER}->get_active() ? 'Sending CLUSTER: ' : 'Sending THIS: ';
            $$self{_GUI}{_MACROSCLUSTER}->set_label($str);
        });
        $$self{_GUI}{_MACROSBOX}->pack_start($$self{_GUI}{_MACROSCLUSTER}, 0, 1, 0);

        # Create a GtkComboBox and add it to $macrosbox
        $$self{_GUI}{_CBMACROSTERMINAL} = Gtk3::ComboBoxText->new();
        $$self{_GUI}{_CBMACROSTERMINAL}->set_property('can_focus', 0);
        $$self{_GUI}{_CBMACROSTERMINAL}->set_size_request(200, -1); # Limit combobox hsize!!
        $$self{_GUI}{_CBMACROSTERMINAL}->set_sensitive(0);
        $$self{_GUI}{_CBMACROSTERMINAL}->set_size_request(60, 25);
        $$self{_GUI}{_CBMACROSTERMINAL}->set('can_focus', 0);
        $$self{_GUI}{_MACROSBOX}->pack_start($$self{_GUI}{_CBMACROSTERMINAL}, 1, 1, 0);

        # Create a GtkButton and add it to $macrosbox
        $$self{_GUI}{_BTNMACROSTERMINALEXEC} = Gtk3::Button->new_with_mnemonic(_t('_Remote'));
        $$self{_GUI}{_BTNMACROSTERMINALEXEC}->set_property('can_focus', 0);
        $$self{_GUI}{_BTNMACROSTERMINALEXEC}->set_sensitive(0);
    $$self{_GUI}{_BTNMACROSTERMINALEXEC}->set_image(PACIcons::icon_image('execute','system-run'));
        $$self{_GUI}{_BTNMACROSTERMINALEXEC}->set_size_request(70, 25);
        $$self{_GUI}{_BTNMACROSTERMINALEXEC}->set('can_focus', 0);
        $$self{_GUI}{_MACROSBOX}->pack_start($$self{_GUI}{_BTNMACROSTERMINALEXEC}, 0, 1, 0);
    }
    # MACROS Buttonbox??
    elsif ($$self{_CFG}{'defaults'}{'show commands box'} == 2)
    {
        $$self{_GUI}{_SCROLLMACROS} = Gtk3::ScrolledWindow->new();
        $$self{_GUI}{_SCROLLMACROS}->set_policy('automatic', 'never');
        $$self{_GUI}{_MACROSBOX} = Gtk3::HBox->new(0, 0);
        $$self{_GUI}{_SCROLLMACROS}->add_with_viewport($$self{_GUI}{_MACROSBOX});

        $$self{_GUI}{_VBOX}->pack_start($$self{_GUI}{_SCROLLMACROS}, 0, 1, 0);
    }

    if (defined $$self{_GUI}{_MACROSBOX}) {
        $$self{_GUI}{_MACROSBOX}->hide;
    }

    # bottombox will contain both progress and status bar
    $$self{_GUI}{bottombox} = Gtk3::HBox->new(0, 0);
    if ($$self{_CFG}{defaults}{'terminal show status bar'}) {
        $$self{_GUI}{_VBOX}->pack_end($$self{_GUI}{bottombox}, 0, 1, 0);
    }

    # Only in traditional mode, show additional buttons
    if ($$self{_CFG}{'defaults'}{'layout'} ne 'Compact') {
        # Create a checkbox to show/hide the button bar
        $$self{_GUI}{btnShowButtonBar} = Gtk3::Button->new();
        # Clear icon cache for fresh button bar icons
        PACIcons::clear_cache();
        $$self{_GUI}{btnShowButtonBar}->set_image(PACIcons::icon_image($$self{_CFG}{'defaults'}{'auto hide button bar'} ? 'buttonbar_show' : 'buttonbar_hide', 'view-list'));
        $$self{_GUI}{btnShowButtonBar}->set('can-focus' => 0);
        $$self{_GUI}{btnShowButtonBar}->set_tooltip_text(_t('Show/Hide button bar'));
        $$self{_GUI}{bottombox}->pack_end($$self{_GUI}{btnShowButtonBar}, 0, 1, 4);

        # Create a button to show the info tab
        $$self{_GUI}{btnShowInfoTab} = Gtk3::Button->new();
    $$self{_GUI}{btnShowInfoTab}->set_image(PACIcons::icon_image('info','dialog-information'));
        $$self{_GUI}{bottombox}->pack_end($$self{_GUI}{btnShowInfoTab}, 0, 1, 4);
    }

    if ($$self{'EMBED'}) {
        $$self{_GUI}{_BTNLOG} = Gtk3::Button->new_with_mnemonic(_t('Hide _messages'));
        $$self{_GUI}{_BTNLOG}->set_image(Gtk3::Image->new_from_icon_name('gtk-select-all', 'GTK_ICON_SIZE_BUTTON'));
        $$self{_GUI}{_BTNLOG}->set_always_show_image(1);
        $$self{_GUI}{_BTNLOG}->set('can_focus', 0);
        $$self{_GUI}{bottombox}->pack_end($$self{_GUI}{_BTNLOG}, 0, 1, 4);

        $$self{_GUI}{_BTNFOCUS} = Gtk3::Button->new_with_mnemonic(_t('Set _keyboard focus'));
        $$self{_GUI}{_BTNFOCUS}->set_image(Gtk3::Image->new_from_icon_name('input-keyboard', 'GTK_ICON_SIZE_BUTTON'));
        $$self{_GUI}{_BTNFOCUS}->set('can_focus', 0);
        $$self{_GUI}{_BTNFOCUS}->set_sensitive(0);
        $$self{_GUI}{bottombox}->pack_end($$self{_GUI}{_BTNFOCUS}, 0, 1, 4);

        # Send key combinations (CTRL+ALT+DEL, clipboard text) to embedded
        # RDP sessions; only meaningful for the RDP clients.
        my $method = eval { $$self{_CFG}{'environments'}{$$self{_UUID}}{'method'} } // '';
        if ($method =~ /freerdp|rdesktop/i) {
            $$self{_GUI}{_BTNSENDKEYS} = Gtk3::Button->new_with_mnemonic(_t('Send key _combinations'));
            $$self{_GUI}{_BTNSENDKEYS}->set_image(Gtk3::Image->new_from_icon_name('input-keyboard', 'GTK_ICON_SIZE_BUTTON'));
            $$self{_GUI}{_BTNSENDKEYS}->set('can_focus', 0);
            $$self{_GUI}{_BTNSENDKEYS}->set_sensitive(0);
            $$self{_GUI}{bottombox}->pack_end($$self{_GUI}{_BTNSENDKEYS}, 0, 1, 4);
        }
    }

    # Create gtkstatusbar
    $$self{_GUI}{status} = Gtk3::Statusbar->new();
    $$self{_GUI}{bottombox}->pack_end($$self{_GUI}{status}, 1, 1, 4);

    # Create a status icon
    $$self{_GUI}{statusIcon} = PACIcons::icon_image('status_disconnected','network-offline');
    $$self{_GUI}{statusIcon}->set_tooltip_text(_t('Disconnected'));
    $$self{_GUI}{bottombox}->pack_start($$self{_GUI}{statusIcon}, 0, 0, 4);

    # Create an Expect execute icon
    $$self{_GUI}{statusExpect} = PACIcons::icon_image('status_expect','media-playback-start');
    $$self{_GUI}{statusExpect}->set_tooltip_text(_t('Disconnected'));
    $$self{_GUI}{bottombox}->pack_start($$self{_GUI}{statusExpect}, 0, 0, 4);

    # Create a cluster icon
    $$self{_GUI}{statusCluster} = PACIcons::icon_image('status_cluster_off','emblem-remove');
    $$self{_GUI}{statusCluster}->set_tooltip_text(_t('Unclustered'));
    $$self{_GUI}{bottombox}->pack_start($$self{_GUI}{statusCluster}, 0, 0, 4);

    # Set the number of scrollback lines
    # If -2, uses the global preferences, otherwise use the value defined in terminal options
    $$self{_GUI}{_VTE}->set_scrollback_lines($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal scrollback lines'} > -2 ? $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal scrollback lines'} : $$self{_CFG}{'defaults'}{'terminal scrollback lines'});

    ############################################################################
    # Check if this terminal should start in a new window or in a new tab/window
    ############################################################################

    # New TAB:
    if ($$self{_TABBED}) {
        if ($ENV{ASBRU_DEBUG}) {
            print STDERR "DEBUG: Creating tabbed GUI for UUID=$$self{_UUID} TITLE='$$self{_TITLE}' EMBED=$$self{EMBED}\n";
        }
        # Append this GUI to a new TAB (with an associated label && event_box->image(close) button)
        $$self{_GUI}{_TABLBL} = Gtk3::HBox->new(0, 0);
        $$self{_GUI}{_TABLBL}{_EBLBL} = Gtk3::EventBox->new();
        
        # Add connection method icon to tab if available
        # Determine connection method for tab icon from environment config
        my $connection_method = '';
        if (ref($$self{_CFG}{'environments'}) eq 'HASH' && $$self{_UUID}) {
            $connection_method = $$self{_CFG}{'environments'}{$$self{_UUID}}{'method'} // '';
        }
        if ($connection_method && $PACMain::FUNCS{_MAIN}) {
            my $method_icon = $PACMain::FUNCS{_MAIN}->_getConnectionTypeIcon($connection_method);
            if ($method_icon) {
                my $tab_icon = Gtk3::Image->new_from_pixbuf($method_icon);
                $$self{_GUI}{_TABLBL}->pack_start($tab_icon, 0, 0, 2);
            }
        }
        
        $$self{_GUI}{_TABLBL}{_LABEL} = Gtk3::Label->new($$self{_TITLE});
        # First add to parent container
        $$self{_GUI}{_TABLBL}->pack_start($$self{_GUI}{_TABLBL}{_EBLBL}, 1, 1, 0);
        # Then add child to eventbox
        $$self{_GUI}{_TABLBL}{_EBLBL}->add($$self{_GUI}{_TABLBL}{_LABEL});
        my $eblbl1 = Gtk3::EventBox->new();
        # Create a new image widget each time to avoid GTK widget parent conflicts
        my $close_icon = Gtk3::Image->new_from_icon_name('window-close-symbolic', 'menu');
        $eblbl1->add($close_icon);
        if ($ENV{ASBRU_DEBUG}) {
            print STDERR "DEBUG: TAB_CLOSE_BUTTON created for UUID=$$self{_UUID} TITLE='$$self{_TITLE}' EMBED=$$self{EMBED}\n";
        }
        $eblbl1->signal_connect('button_release_event' => sub {
            if ($_[1]->button != 1) {
                return 0;
            }
            $self->stop(undef, 1);
        });
        # Safe pack with validation
        if ($eblbl1->get_parent()) {
            $eblbl1->get_parent()->remove($eblbl1);
        }
        $$self{_GUI}{_TABLBL}->pack_start($eblbl1, 0, 1, 0);

        $$self{_GUI}{_TABLBL}{_EBLBL}->signal_connect('button_press_event' => sub {
            if ($_[1]->button eq 2) {
                # Mid-button
                $self->stop(undef, 1);
                return 1;
            } elsif ($_[1]->button eq 3) {
                # Right-button
                $self->_tabMenu($_[1]);
                return 1;
            }
            return 0;
        });

        $$self{_GUI}{_TABLBL}->show_all();

        _setupTabDND($self);

        # DevNote: append_page is having a side effect that shows the main window (if hidden), see #783
        $tabs->append_page($$self{_GUI}{_VBOX}, $$self{_GUI}{_TABLBL});
        $tabs->show();
        $$self{_GUI}{_VBOX}->show_all();
        $tabs->set_tab_reorderable($$self{_GUI}{_VBOX}, 1);
        $tabs->set_current_page(-1);
        if (! $$self{_CFG}{'environments'}{$$self{_UUID}}{'embed'}) {
            if ($$self{_FOCUSED}) {
                _safe_child_focus($$self{FOCUS});
            }
            if (defined $$self{FOCUS} && $$self{FOCUS} && $$self{FOCUS}->can('get_window') && defined $$self{FOCUS}->get_window()) {
                $$self{FOCUS}->get_window()->show();
            }
        }
        if ($$self{_CFG}{'defaults'}{'start maximized'}) {
            $$self{_NOTEBOOKWINDOW}->maximize();
        }
        $self->{_PARENTWINDOW} = $$self{_NOTEBOOKWINDOW};

    }
    # New WINDOW:
    else
    {
        if ($ENV{ASBRU_DEBUG}) {
            print STDERR "DEBUG: Creating windowed GUI for UUID=$$self{_UUID} TITLE='$$self{_TITLE}' EMBED=$$self{EMBED}\n";
        }
        # Build a new window,
        $$self{_WINDOWTERMINAL} = Gtk3::Window->new();
        $$self{_WINDOWTERMINAL}->set_title("$$self{_TITLE} : $APPNAME (v$APPVERSION)");
        $$self{_WINDOWTERMINAL}->set_position('none');
        $$self{_WINDOWTERMINAL}->set_size_request(200, 100);

        my $hsize = $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'use personal settings'} ? $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal window hsize'} : $$self{_CFG}{'defaults'}{'terminal windows hsize'};
        my $vsize = $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'use personal settings'} ? $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal window vsize'} : $$self{_CFG}{'defaults'}{'terminal windows vsize'};

        my $conns_per_row = 2;
        my $conns_per_col = 1;
        if ($self->{_CLUSTER}) {
            if ($PACMain::FUNCS{_MAIN}{_NTERMINALS}>1) {
                my ($sw,$sh);
                eval {
                    my $screen = Gtk3::Gdk::Screen::get_default(); # may be undef on Wayland future GTK versions
                    if ($screen) { $sw = eval { $screen->get_width() }; $sh = eval { $screen->get_height() } }
                    1;
                };
                $sw ||= 1280; $sh = ($sh && $sh>200) ? ($sh-100) : 720;
                $conns_per_row = $PACMain::FUNCS{_MAIN}{_NTERMINALS} < 5 ? 2 : 3;
                $conns_per_col = $PACMain::FUNCS{_MAIN}{_NTERMINALS} < 7 ? 2 : 3;
                my $rows = POSIX::ceil($PACMain::FUNCS{_MAIN}{_NTERMINALS} / $conns_per_row) || 1;
                my $cols = POSIX::ceil($PACMain::FUNCS{_MAIN}{_NTERMINALS} / $conns_per_col) || 1;
                $hsize = int($sw / (POSIX::ceil($PACMain::FUNCS{_MAIN}{_NTERMINALS} / $rows)));
                if ($PACMain::FUNCS{_MAIN}{_NTERMINALS}>2) {
                    $vsize = int($sh / (POSIX::ceil($PACMain::FUNCS{_MAIN}{_NTERMINALS} / $cols)));
                } else {
                    $vsize = $sh;
                }
            }
        }
        $$self{_WINDOWTERMINAL}->set_default_size($hsize, $vsize);
        if ($$self{_CFG}{'defaults'}{'start maximized'}) {
            $$self{_WINDOWTERMINAL}->maximize();
        }
        $$self{_WINDOWTERMINAL}->set_icon_from_file($APPICON);
        # Wrap the terminal in the shared window container so a windowed
        # terminal also gets the "Return to tab" button (called as a plain
        # function: $self is not blessed yet at this point).
        my $outer = _buildWindowContainer($self);
        $outer->pack_start($$self{_GUI}{_VBOX}, 1, 1, 0);
        $$self{_WINDOWTERMINAL}->move(($NPOSX*$hsize+3), 5+($NPOSY*$vsize+($NPOSY*50)));

        if (($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'use personal settings'} && $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal transparency'} > 0) || $$self{_CFG}{defaults}{'terminal support transparency'}) {
            _setWindowPaintable($$self{_WINDOWTERMINAL});
        }

        $$self{_WINDOWTERMINAL}->show_all();
        $$self{_WINDOWTERMINAL}->present();
        $NPOSX++;
        if ($NPOSX == $conns_per_row) {
            $NPOSY++;
            $NPOSX = 0;
        }
        $self->{_PARENTWINDOW} = $$self{_WINDOWTERMINAL};
    }

    _updateCFG($self);

    return 1;
}

sub _initEmbedSocket {
    my $self = shift;
    
    # Check if we're running under Wayland - GtkSocket doesn't work on Wayland
    my $is_wayland = ($ENV{WAYLAND_DISPLAY} || ($ENV{XDG_SESSION_TYPE} // '') eq 'wayland');
    if ($is_wayland) {
        # Try to use Xwayland for embedding instead of failing
        my $xwayland_display = $ENV{DISPLAY};
        if ($xwayland_display && $xwayland_display =~ /^:\d+$/) {
            print STDERR "DIAG: Using Xwayland display $xwayland_display for embedding on Wayland uuid=$$self{_UUID}\n" if $ENV{ASBRU_DEBUG};
            # Force X11 backend for child processes that will use embedding
            $ENV{GDK_BACKEND} = 'x11' unless $ENV{GDK_BACKEND};
            # Also update ASBRU_ENV_FOR_EXTERNAL for RDP clients
            my $external_env = $ENV{ASBRU_ENV_FOR_EXTERNAL} || '';
            $external_env .= " DISPLAY=$xwayland_display GDK_BACKEND=x11";
            $ENV{ASBRU_ENV_FOR_EXTERNAL} = $external_env;
        } else {
            print STDERR "ERROR: Embedding not supported on Wayland without Xwayland uuid=$$self{_UUID}\n";
            $$self{'EMBED'} = 0;
            return 0;
        }
    }
    
    print STDERR "DIAG: Initializing EMBED socket before spawning connection uuid=$$self{_UUID}\n" if $ENV{ASBRU_DEBUG};
    
    # Clear any existing XID to ensure fresh generation
    delete $$self{_CFG}{'tmp'}{'xid'};
    
    # Reset counter
    $self->{EMBED_CHECK_COUNT} = 0;

    # Create new socket window to plug the embed window from the other process (rdp, vnc, ...)
    # (remove any remaining window before starting to add a new one)
    $$self{_GUI}{_SOCKET} = Gtk3::Socket->new();
    print STDERR "DIAG: Created Gtk3::Socket for embed uuid=$$self{_UUID}\n" if $PACMain::FUNCS{_MAIN}{_VERBOSE};
    
    # Now _SOCKET_PARENT_WINDOW should be initialized
    if ($$self{_GUI}{_SOCKET_PARENT_WINDOW}) {
        $$self{_GUI}{_SOCKET_PARENT_WINDOW}->foreach(sub {
            $$self{_GUI}{_SOCKET_PARENT_WINDOW}->remove($_[0]);
        });
        $$self{_GUI}{_SOCKET_PARENT_WINDOW}->add_with_viewport($$self{_GUI}{_SOCKET});
        # Do not show until connection is completed
        $$self{_GUI}{_SOCKET_PARENT_WINDOW}->hide();
    } else {
        print STDERR "ERROR: _SOCKET_PARENT_WINDOW still not initialized in _initEmbedSocket uuid=$$self{_UUID}\n";
        $$self{'EMBED'} = 0;
        return 0;
    }

    # Update GUI before querying the size of the embed window
    Gtk3::main_iteration() while Gtk3::events_pending();

    # Retrieve (with polling) the XID of the window on which the external process will plug into
    my $attempts = 0;
    # Note: $is_wayland already declared in this scope above

    while ($attempts < 10) {
        if ($$self{_GUI}{_SOCKET}->get_window()) {
            # The X server assigns a unique XID to every window, so the socket's own XID
            # is exactly what external clients must embed into. Never synthesize or offset it.
            my $xid = eval { $$self{_GUI}{_SOCKET}->get_window()->get_xid() };
            if (defined $xid && $xid > 0) {
                $$self{_CFG}{'tmp'}{'xid'} = $xid;
                $$self{FOCUS} = $$self{_GUI}{_SOCKET};
                print STDERR "DIAG: Socket XID=$xid uuid=$$self{_UUID} attempts=$attempts wayland=$is_wayland\n" if $ENV{ASBRU_DEBUG};
                last;
            }
            print STDERR "DIAG: Socket did not provide a usable XID (got '" . (defined $xid ? $xid : 'undef') . "'), retrying... uuid=$$self{_UUID}\n" if $ENV{ASBRU_DEBUG};
            delete $$self{_CFG}{'tmp'}{'xid'};
        }
        select(undef,undef,undef,0.05); # 50ms
        $attempts++;
    }

    if (!defined $$self{_CFG}{'tmp'}{'xid'} || $$self{_CFG}{'tmp'}{'xid'} <= 0) {
        print STDERR "WARN: Gtk3::Socket no usable XID after polling uuid=$$self{_UUID} -> disabling EMBED for this session (wayland=$is_wayland)\n";
        delete $$self{_CFG}{'tmp'}{'xid'}; # ensure asbru_conn treats as non-embed
        $$self{'EMBED'} = 0;
        return 0;
    } else {
        print STDERR "DIAG: Embedding ENABLED with XID=$$self{_CFG}{'tmp'}{'xid'} uuid=$$self{_UUID} wayland=$is_wayland\n" if $ENV{ASBRU_DEBUG};
    }

    # Get available size for the embed window
    $$self{_CFG}{'tmp'}{'width'} = $$self{_GUI}{_VBOX}->get_allocated_width();
    $$self{_CFG}{'tmp'}{'height'} = $$self{_GUI}{_VBOX}->get_allocated_height() - $$self{_GUI}{bottombox}->get_allocated_height();
    if (defined($$self{_GUI}{_MACROSBOX}) && $$self{_GUI}{_MACROSBOX}->get_visible()) {
        $$self{_CFG}{'tmp'}{'height'} -= $$self{_GUI}{_MACROSBOX}->get_allocated_height();
    }
    eval {
        $PACMain::FUNCS{_MAIN}{_GUI}{vboxCommandPanel}->get_visible() or $$self{_CFG}{'tmp'}{'width'} += $PACMain::FUNCS{_MAIN}{_GUI}{vboxCommandPanel}->get_allocated_width();
    };
    
    # Enhanced fallback for window size detection
    if (($$self{_CFG}{'tmp'}{'width'}||0) < 200 || ($$self{_CFG}{'tmp'}{'height'}||0) < 150) {
        print STDERR "WARN: EMBED geometry too small or undetected (".( $$self{_CFG}{'tmp'}{'width'}||'?' )."x".( $$self{_CFG}{'tmp'}{'height'}||'?' ).")\n" if $ENV{ASBRU_DEBUG};
        
        # Try to get reasonable fallback size
        my $fallback_width = 1024;
        my $fallback_height = 768;
        
        # Try to get screen dimensions as better fallback
        eval {
            my $screen = Gtk3::Gdk::Screen::get_default();
            if ($screen) {
                $fallback_width = int($screen->get_width() * 0.8);
                $fallback_height = int($screen->get_height() * 0.8);
            }
        };
        
        $$self{_CFG}{'tmp'}{'width'} = $fallback_width;
        $$self{_CFG}{'tmp'}{'height'} = $fallback_height;
        print STDERR "WARN: Using fallback size: ${fallback_width}x${fallback_height}\n" if $ENV{ASBRU_DEBUG};
    }
    print STDERR "DIAG: EMBED final geom=$$self{_CFG}{'tmp'}{'width'}x$$self{_CFG}{'tmp'}{'height'} xid=".( $$self{_CFG}{'tmp'}{'xid'} // 'none')." uuid=$$self{_UUID}\n" if $ENV{ASBRU_DEBUG};
    
    return 1;
}

sub _setupCallbacks {
    my $self = shift;

    # Show Bar (if any)
    if ($$self{_GUI}{btnShowButtonBar}) {
        $$self{_GUI}{btnShowButtonBar}->signal_connect('clicked', sub {
            if ($$self{'_CFG'}{'defaults'}{'auto hide button bar'}) {
                $$self{_GUI}{btnShowButtonBar}->set_image(PACIcons::icon_image('buttonbar_hide','view-list'));
                $PACMain::FUNCS{_MAIN}{_GUI}{hbuttonbox1}->show();
                $$self{'_CFG'}{'defaults'}{'auto hide button bar'} = 0;
            } else {
                $$self{_GUI}{btnShowButtonBar}->set_image(PACIcons::icon_image('buttonbar_show','view-list'));
                $PACMain::FUNCS{_MAIN}{_GUI}{hbuttonbox1}->hide();
                $$self{'_CFG'}{'defaults'}{'auto hide button bar'} = 1;
            };
        });
    }

    # Info button event (if any)
    if ($$self{_GUI}{btnShowInfoTab}) {
        $$self{_GUI}{btnShowInfoTab}->signal_connect('clicked', sub {
            $self->_showInfoTab();
        });
    }

    # Mouse move in out VTE events
    if ($$self{_CFG}{defaults}{'tabs in main window'}) {
        $$self{_GUI}{_VTE}->signal_connect('motion_notify_event', sub {
            if ($$self{_CFG}{'defaults'}{'prevent mouse over show tree'}) {
                return 0;
            }
            my @geo = $$self{_GUI}{_VTE}->get_window()->get_geometry();
            if ($$self{_CFG}{defaults}{'tree on right side'}) {
                if ($$self{_SPLIT_VPANE} && (($$self{_SPLIT_VPANE}->get_child1()) eq $$self{_GUI}{_VBOX}) && !$$self{_SPLIT_VERTICAL}) {
                    return 0;
                }
                $PACMain::FUNCS{_MAIN}{_GUI}{showConnBtn}->set_active($_[1]->x >= ($geo[2] - 30));
            } else {
                if ($$self{_SPLIT_VPANE} && (($$self{_SPLIT_VPANE}->get_child2()) eq $$self{_GUI}{_VBOX}) && !$$self{_SPLIT_VERTICAL}) {
                    return 0;
                }
                $PACMain::FUNCS{_MAIN}{_GUI}{showConnBtn}->set_active($_[1]->x <= 10);
            }
            return 0;
        });
    }

    # ------------------------------
    # Register callbacks from VTE
    # ------------------------------

    # Capture VTE title changes
    # note: actually raised by the appropriate Xterm escape sequence, see http://www.faqs.org/docs/Linux-mini/Xterm-Title.html#s3
    $$self{_GUI}{_VTE}->signal_connect('window-title-changed' => sub {
        my ($terminal, $myself) = @_;
        my $new_title=$terminal->get_window_title();
        if ($$self{_CFG}{defaults}{'capture xterm title'}) {
            $$myself{_TITLE} = $new_title;
        }
    }, $self);

    # Capture focus-in
    $$self{_GUI}{_VTE}->signal_connect('focus_in_event' => sub {
        if($$self{_CFG}{environments}{$$self{_UUID}}{'send string only when idle'}) {
            $self->_startSendStringTimeout();
        }
        if ($$self{_CFG}{defaults}{'change main title'}) {
            $$self{_NOTEBOOKWINDOW}->set_title("@{[__($$self{_TITLE})]}  - $APPNAME");
        }
    });

    # Capture focus-out of VTE when it shouldn't get out!!!
    $$self{_GUI}{_VTE}->signal_connect('focus_out_event' => sub {
        if (($PACMain::FUNCS{_MAIN}{_HAS_FOCUS} // '') eq $$self{_GUI}{_VTE}) {
            if (defined $$self{_WINDOWTERMINAL}) {
                $$self{_WINDOWTERMINAL}->present();
            }
            $$self{_GUI}{_VTE}->grab_focus();
            $PACMain::FUNCS{_MAIN}{_HAS_FOCUS} = '';
            1;
        }
    });

    # Capture keypresses on VTE
    $$self{_GUI}{_VTE}->signal_connect('key_press_event' => sub {
        my ($widget, $event) = @_;
        my ($action, $keymask);

        if($$self{_CFG}{environments}{$$self{_UUID}}{'send string only when idle'}) {
            $self->_startSendStringTimeout();
        }

        if (defined $$self{_KEYS_RECEIVE}) {
            return 1;
        }

        if ($$self{_TABBED}) {
            ($action, $keymask) = $PACMain::FUNCS{_KEYBINDS}->GetAction('pactabs', $widget, $event, $$self{_UUID});
            if ($action eq 'close') {
                $self->stop(undef, 1);
                return 1;
            }
        }
        ($action, $keymask) = $PACMain::FUNCS{_KEYBINDS}->GetAction('terminal', $widget, $event, $$self{_UUID}, $$self{VTE_EMULATION});
        if ($$self{VTE_EMULATION} && $action eq 'fkey') {
            _vteFeedChild($$self{_GUI}{_VTE}, $keymask);
            return 1;
        }
        if (!$action) {
            return 0;
        } elsif ($action eq 'Return' && !$$self{CONNECTED} && !$$self{CONNECTING}) {
            # Only consider "RETURN" if disconnected ; otherwise do not consider it as an action
            $self->start();
        } elsif ($action eq 'start') {
            if (!$$self{CONNECTED} && !$$self{CONNECTING}) {
                $self->start();
            }
        } elsif ($action eq 'fullscreen') {
            if ($$self{_FULLSCREEN}) {
                $$self{_FSTOTAB} and $self->_winToTab();
                $$self{_GUI}{_VBOX}->get_window()->unfullscreen();
                $$self{_FULLSCREEN} = 0;
            } else {
                $$self{_FSTOTAB} = $$self{_TABBED};
                $$self{_TABBED} and $self->_tabToWin();
                $$self{_GUI}{_VBOX}->get_window()->fullscreen();
                $$self{_FULLSCREEN} = 1;
            }
        } elsif ($action eq 'disconnect') {
            $self->_disconnectTerminal();
        } elsif ($action eq 'sftp') {
            $self->_openSFTP()
        } elsif ($action eq 'reset') {
            $$self{_GUI}{_VTE}->reset(1, 0);
        } elsif ($action eq 'reset-clear') {
            $$self{_GUI}{_VTE}->reset(1, 1);
        } elsif ($action eq 'remove_from_cluster') {
            $PACMain::FUNCS{_CLUSTER}->delFromCluster($$self{_UUID_TMP}, $$self{_CLUSTER});
        } elsif ($action eq 'copy') {
            $$self{_GUI}{_VTE}->copy_clipboard();
        } elsif ($action eq 'paste') {
            $$self{_GUI}{_VTE}->paste_clipboard();
        } elsif ($action eq 'paste-primary') {
            $$self{_GUI}{_VTE}->paste_primary();
        } elsif ($action eq 'paste-passwd' && ($$self{_CFG}{environments}{$$self{_UUID}}{'pass'} ne '' || $$self{_CFG}{environments}{$$self{_UUID}}{'passphrase'} ne '')) {
            $self->_pasteConnectionPassword();
        } elsif ($action eq 'paste-delete') {
            my $text = $$self{_GUI}{_VTE}->get_clipboard(Gtk3::Gdk::Atom::intern_static_string('CLIPBOARD'))->wait_for_text();
            my $delete = _wEnterValue(
                $$self{_PARENTWINDOW},
                _t("Enter the String/RegExp of text to be *deleted* when pasting.\nUseful for, for example, deleting 'carriage return' from the text before pasting it."),
                _t('Use string or Perl RegExps (ex: \n means "carriage return")'),
                '\n|\f|\r'
            ) or return 1;
            $text =~ s/$delete//g;
            _vteFeedChild($$self{_GUI}{_VTE}, $text);
        } elsif ($action eq 'hostname') {
            ($$self{CONNECTED} && !$$self{CONNECTING}) and $self->_execute('remote', '<CTRL_TITLE:hostname>', undef, undef, undef);
        } elsif ($action eq 'close') {
            $self->stop(undef, 1);
        } elsif ($action eq 'quit') {
            $PACMain::FUNCS{_MAIN}->_quitProgram;
        } elsif ($action eq 'find') {
            $PACMain::FUNCS{_MAIN}->_showConnectionsList(0);
            $PACMain::FUNCS{_MAIN}{_GUI}{_vboxSearch}->show();
            $PACMain::FUNCS{_MAIN}{_GUI}{_entrySearch}->grab_focus();
        } elsif ($action eq 'closealltabs') {
            $self->_closeAllTerminals();
        } elsif ($action eq 'close-disconected') {
            $self->_closeDisconnectedTerminals();
        } elsif ($action eq 'duplicate') {
            my $terminals = $PACMain::FUNCS{_MAIN}->_launchTerminals([[$$self{_UUID}]]);
            $$self{_NOTEBOOK}->reorder_child ($$terminals[0]->{_GUI}{_VBOX}, $$self{_NOTEBOOK}->page_num($$self{_GUI}{_VBOX}) + 1);
        } elsif ($action eq 'restart') {
            if ($$self{CONNECTED} || $$self{CONNECTING}) {
                $self->_disconnectAndRestartTerminal();
            } else {
                $self->start();
            }
        } elsif ($action eq 'infotab') {
            $self->_showInfoTab();
        } elsif ($action eq 'find-terminal') {
            _wFindInTerminal($self);
        } elsif ($action eq 'showconnections') {
            $PACMain::FUNCS{_MAIN}->_toggleConnectionsList();
        } elsif ($action eq 'edit_node') {
            if (not $$self{_UUID} eq '__PAC_SHELL__') {
                $PACMain::FUNCS{_EDIT}->show($$self{_UUID});
            }
        } elsif ($action =~ /zoom/) {
            $self->_zoomHandler($action);
        } elsif ($action =~ /HOTKEY_CMD:(\w+)/) {
            my $where = $1;
            my ($ask, $cmd) = $PACMain::FUNCS{_KEYBINDS}->GetHotKeyCommand('terminal', $keymask, $$self{_UUID});
            if (!$cmd) {
                return 0;
            }
            if ($where eq 'local') {
                $self->_execute('local', $cmd, $ask);
            } else {
                my $ok = $self->_execute('remote', $cmd, $ask, 1, 0, 0);
                if (($$self{_CLUSTER})&&($ok)) {
                    $self->_clusterCommit(undef, $cmd, undef);
                }
            }
        } elsif ($action eq 'cisco') {
            _vteFeedChildBinary($$self{_GUI}{_VTE}, "\c^x");
            #_vteFeedChildBinary($$self{_GUI}{_VTE}, "\c^");
            #_vteFeedChildBinary($$self{_GUI}{_VTE}, "\c]");
            _vteFeedChildBinary($$self{_GUI}{_VTE}, chr(30) . 'x');
            return 1;
        } else {
            return 0;
        }
        return 1;
    });

    # Right mouse click on VTE
    $$self{_GUI}{_VTE}->signal_connect('button_press_event' => sub {
        if ($right_click_deep) {
            return 0;  # Bubble up, let VTE's original handler take care of it.
        }
        my ($widget, $event) = @_;
        my $state = $event->get_state();
        my $shift = $state * ['shift-mask'];

        if ($event->button eq 2) {
            if (!$$self{_CFG}{'environments'}{$$self{_UUID}}{'send slow'}) {
                return 0;
            }
            $$self{_GUI}{_VTE}->paste_primary();
            _safe_child_focus($$self{FOCUS});
            return 1;
        } elsif ($event->button eq 3 and $event -> type eq 'button-press') {
            # See #209 for all this hack.
            my $handled_by_vte = 0;
            if (! $shift) {
                $right_click_deep = 1;
                $handled_by_vte = $$self{_GUI}{_VTE}->event($event);
                $right_click_deep = 0;
            }
            if (!$handled_by_vte) {
                _safe_child_focus($$self{FOCUS});
                $self->_vteMenu($event);
            }
            return 1;  # One way or another, we've handled it.
        }

        return 0;
    });

    # Capture mouse selection on VTE
    $$self{_GUI}{_VTE}->signal_connect('selection_changed' => sub {
        if ($$self{_CFG}{defaults}{'selection to clipboard'}) {
            if ($$self{_GUI}{_VTE}->get_has_selection()) {
                $$self{_GUI}{_VTE}->copy_clipboard();
                my $txt = $$self{_GUI}{_VTE}->get_clipboard(Gtk3::Gdk::Atom::intern_static_string('PRIMARY'))->wait_for_text();
                $txt =~ s/ +$//gm;
                use bytes;
                my $blen = length($txt);
                no bytes;
                Gtk3::Clipboard::get(Gtk3::Gdk::Atom::intern('CLIPBOARD', 0))->set_text($txt, $blen);
            }
        }
        return 0;
    });
    $$self{_GUI}{_VTE}->signal_connect('commit' => sub {
        $self->_clusterCommit(@_);
    });
    $$self{_GUI}{_VTE}->signal_connect('cursor_moved' => sub {
        $$self{_NEW_DATA} = 1;
        if($$self{_CFG}{environments}{$$self{_UUID}}{'send string only when idle'}) {
            $self->_startSendStringTimeout();
        }
        $self->_setTabColour();
    });

    # Capture Drag and Drop events
    my @targets = (Gtk3::TargetEntry->new('AsbruX Connect', [], 0));
    $$self{_GUI}{_VTE}->drag_dest_set('GTK_DEST_DEFAULT_ALL', \@targets, ['move']);
    $$self{_GUI}{_VTE}->signal_connect('drag_drop' => sub {
        if (!$$self{CONNECTED}) {
            _wMessage($$self{_PARENTWINDOW}, _t("This terminal is <b>DISCONNECTED</b>.\nPlease, start the connection before trying to <b>chain</b>."), 1);
            return 0;
        } elsif ($$self{CONNECTING}) {
            _wMessage($$self{_PARENTWINDOW}, _t("Please, <b>WAIT for current chain to finish</b> before starting a new one."), 1);
            return 0;
        } elsif ($$self{CONNECTED} && (scalar @{$PACMain::{FUNCS}{_MAIN}{'DND'}{'selection'}} == 1)) {
            my $sel = shift @{$PACMain::{FUNCS}{_MAIN}{'DND'}{'selection'}};
            my $name = $$self{_CFG}{environments}{$sel}{name};
            my $title = $$self{_CFG}{environments}{$sel}{title};
            if (!$self->_wSelectChain($sel)) {
                _wMessage($$self{_PARENTWINDOW}, sprintf(_t("No '<b>Expect/Send</b>' data available in:\n<b>%s (%s)</b>\nSo, there are <b>no commands to chain</b>"), $name, $title));
            }
            if ($$self{_FOCUSED}) {
                _safe_child_focus($$self{FOCUS});
            }
            return 1;
        } else {
            if ($$self{_FOCUSED}) {
                _safe_child_focus($$self{FOCUS});
            }
            return 0;
        }
    });
    $$self{_GUI}{_VTE}->signal_connect('drag_motion' => sub {
        $_[0]->get_parent_window()->raise(); return 1;
    });

    # Depending on terminal creation (window/tab), process connection closing differently
    if (!$$self{_TABBED}) {
        # Capture window close
        $$self{_WINDOWTERMINAL}->signal_connect('delete_event' => sub {
            if (!$$self{_GUILOCKED}) {
                $self->stop(undef, 1);
            }
            return 1;
        });
    }

    # If embedded, add some more callback to manage keyboard focus and messages window
    if ($$self{EMBED}) {
        $$self{_GUI}{_BTNFOCUS}->signal_connect('clicked' => sub {
            if (defined $$self{FOCUS}) {
                _safe_child_focus($$self{FOCUS});
            }
        });
        $$self{_GUI}{_BTNLOG}->signal_connect ('clicked' => sub {
            if ($$self{_GUI}{_VTE}->is_visible()) {
                # Messages (in Vte) were shown; hide them now
                $self->_hideEmbedMessages();
            } else {
                # Messages (in Vte) were not shown; show them now, and hide the actual embed window
                $self->_showEmbedMessages();
            }
        });
        $$self{_GUI}{_SOCKET_PARENT_WINDOW}->signal_connect('enter-notify-event' => sub {
            _safe_child_focus($$self{FOCUS});
            return 0;
        });
        if (defined $$self{_GUI}{_BTNSENDKEYS}) {
            $$self{_GUI}{_BTNSENDKEYS}->signal_connect('button-press-event' => sub {
                my ($widget, $event) = @_;
                return $self->_sendKeysMenu($event);
            });
        }
    }

    # Connect to the "map" signal of macrosbox widget to avoid showing it if so is configured
    if (defined $$self{_GUI}{_MACROSBOX}) {
        $$self{_GUI}{_MACROSBOX}->signal_connect('map' => sub {
            if (!$$self{_NO_UPDATE_CFG}) {
                $self->_updateCFG();
            }
        });
    }

    # Append VTE's connection finalization with CLOSE event
    $$self{_GUI}{_VTE}->signal_connect ('child_exited' => sub {
        if (defined $$self{_GUI}{statusIcon}) {
            _setStatusIconFromPACIcons($$self{_GUI}{statusIcon}, 'status_disconnected', 'network-offline');
        }
        if (defined $$self{_GUI}{statusIcon}) {
            $$self{_GUI}{statusIcon}->set_tooltip_text(_t('Disconnected'));
        }
        if (defined $$self{_GUI}{pb}) {
            $$self{_GUI}{pb}->destroy();
        }

        if (!defined $$self{_UUID}) {
            # Signal received too late, terminal is already closed
            return;
        }

        $PACMain::RUNNING{$$self{'_UUID_TMP'}}{'stop_time'} = time();
        $PACMain::FUNCS{_STATS}->stop($$self{_UUID});

        # Update 'CONNECTED' status
        $$self{_LAST_STATUS} = 'DISCONNECTED';
        $$self{CONNECTED} = 0;
        $$self{CONNECTING} = 0;

        # Show a "reconnect" message
        my $string = _t('DISCONNECTED (PRESS <ENTER> TO RECONNECT)');
        if (!defined($$self{_CFG}{'environments'}{$$self{_UUID}}{'method'})) {
            # Likely the session has been deleted from 'environments', there is no way to restart this session
            $string = _t('THIS CONNECTION IS NOT AVAILABLE ANYMORE');
        } elsif ($$self{_CFG}{'environments'}{$$self{_UUID}}{'method'} eq 'generic') {
            $string = _t('EXECUTION FINISHED (PRESS <ENTER> TO EXECUTE AGAIN)');
        }
        if (defined $$self{_GUI}{_VTE}) {
            _vteFeed($$self{_GUI}{_VTE}, "\r\n${COL_RED}$string (" . (localtime(time)) . ")${COL_RESET}\r\n\n");
        }

        # Switch to the message window
        if ($$self{EMBED}) {
            $self->_showEmbedMessages();
        }

        if (defined $$self{_SOCKET_CLIENT_EXEC}) {
            $$self{_SOCKET_CLIENT_EXEC}->close();
        }
        if (defined $$self{_SEND_STRING}) {
            eval {
                Glib::Source->remove($$self{_SEND_STRING});
                undef $$self{_SEND_STRING};
            };
        }
        $self->_stopEmbedKidnapTimeout();

        # _SOCKET_CLIENT is close so no more watch to expect
        undef $$self{_SOCKET_CLIENT_WATCH};

        $self->_setTabColour();
        $self->_updateStatus();

        # Update Cluster GUI
        $PACMain::FUNCS{_CLUSTER}->_updateGUI();

        if ($$self{_SPLIT} && $$self{_CFG}{'defaults'}{'unsplit disconnected terminals'}) {
            $self->_unsplit();
        }

        $$self{_PID} = 0;

        # Do retry on disconnect
        if ($$self{_RESTART} && $$self{_RECONNECTS} < $$self{_CFG}{'defaults'}{'max retry on disconnect'}) {
            if (!defined $$self{_RECONNECT_WAIT_TIME}) {
                # Using a list of prime numbers to wait more after each retry
                # (see http://neilk.net/blog/2000/06/01/abigails-regex-to-test-for-prime-numbers/)
                @{$$self{_RECONNECT_WAIT_TIME}} = grep { $_ if (1 x $_) !~ /^1?$|^(11+?)\1+$/ } 1..500;
            }
            sleep($$self{_RECONNECT_WAIT_TIME}[min(@{$$self{_RECONNECT_WAIT_TIME}}, $$self{_RECONNECTS})]);
            $$self{_RECONNECTS}++;
            $self->start();
        } else {
            # Check for post-connection commands execution
            $self->_wPrePostExec('local after');

            # And close if so is configured
            if (($$self{_CFG}{'defaults'}{'close terminal on disconnect'}) && (!$$self{_BADEXIT} || $$self{_CFG}{'environments'}{$$self{_UUID}}{'method'} !~ /ssh/i)) {
                $self->stop(undef, 1);
            }
        }

        $self->_updateCFG();

        return 1;
    });

    return 1;
}

sub _watchConnectionData {
    my ($fd, $cond, $self) = @_;

    if (($cond >= 'hup') || ($cond >= 'err')) {
        return 0;
    }

    # This should be as fast as possible, since we are called from a 'data-in' callback from the client socket
    $self->_receiveData();

    while (my $data = shift(@{$self->{_SOCKET_BUFFER}})) {
        $data = decode('UTF-16', $data);

        # Surface specific asbru_conn control diagnostics to main stderr
    if ($ENV{ASBRU_TEST_VERBOSE} && $data =~ /^(VNC_METHOD:|VNC_CMD:|RDP_METHOD:|RDP_CMD:|SPAWNED:'|PASSWORD:Asking user|CLOSE:|CONNECTED$)/) {
            print STDERR "TEST_DIAG: uuid=$$self{_UUID} $data\n";
        }

        if ($data eq 'CONNECTED') {
            _setStatusIconFromPACIcons($$self{_GUI}{statusIcon}, 'status_connected', 'network-transmit-receive');
            $$self{_GUI}{statusIcon}->set_tooltip_text(_t('Connected'));
            $$self{_GUI}{statusExpect}->clear();
            $$self{CONNECTED} = 1;
            $$self{CONNECTING} = 0;
            $$self{_BADEXIT} = 0;
            $$self{_RECONNECTS} = 0;
            if (defined $$self{_GUI}{pb}) {
                $$self{_GUI}{pb}->destroy();
            }
            $$self{_GUI}{pb} = undef;
            $$self{_SCRIPT_STATUS} = 'STOP';
            $PACMain::FUNCS{_MAIN}{_HAS_FOCUS} = '';
            $PACMain::FUNCS{_CLUSTER}->_updateGUI();
            $self->_updateCFG();
            $data = $self->_checkSendKeystrokes($data);

            $self->_stopEmbedKidnapTimeout();
            if ($$self{EMBED} && ($$self{_CFG}{environments}{$$self{_UUID}}{method} eq 'RDP (xfreerdp)' || $$self{_CFG}{environments}{$$self{_UUID}}{method} eq 'VNC')) {
                $$self{_EMBED_KIDNAP} = Glib::Timeout->add(500, sub {
                    my $title = 'FreeRDP: ' . $$self{_CFG}{environments}{$$self{_UUID}}{ip} . ($$self{_CFG}{environments}{$$self{_UUID}}{port} == 3389 ? '' : ":$$self{_CFG}{environments}{$$self{_UUID}}{port}");
                    $title = $$self{_CFG}{environments}{$$self{_UUID}}{method} eq 'RDP (xfreerdp)' ?
                    "FreeRDP: $$self{_CFG}{environments}{$$self{_UUID}}{ip}" . ($$self{_CFG}{environments}{$$self{_UUID}}{port} == 3389 ? '' : ":$$self{_CFG}{environments}{$$self{_UUID}}{port}") :
                    "TightVNC: $$self{_CFG}{environments}{$$self{_UUID}}{user}";
                    my $list = _getXWindowsList();
                    if (grep({$_ =~ /$title/ and $title = $_;} keys %{$$list{'by_name'}})) {
                        $$self{_GUI}{_SOCKET}->add_id($$list{'by_name'}{$title}{'xid'});
                    }
                    $$self{_EMBED_KIDNAP} = undef;
                    return 0;
                });
            }

            # Check that the embed window is ready and hide messages window accordingly
            if ($$self{EMBED}) {
                $self->_checkEmbedWindow();
            }

        } elsif ($data =~ /^EXPLORER:(.+)/go) {
            my $p = $1; $p =~ s/\s+$//;
            PACUtils::open_path($p);
        } elsif ($data =~ /^PIPE_WAIT\[(.+?)\]\[(.+)\]/go) {
            my $time = $1;
            my $prompt = $2;

            if (! defined $$self{_GUI}{pb}) {
                $$self{_GUI}{pb} = Gtk3::ProgressBar->new();
                $$self{_GUI}{bottombox}->pack_start($$self{_GUI}{pb}, 0, 1, 0);
                $$self{_GUI}{pb}->show();
            }
            $$self{CONNECTING} = 1;
            $$self{_PULSE} = 1;

            # Prepare a timer to "pulse" the progress bar while executing script
            $$self{_PULSE_TIMER} = Glib::Timeout->add (100, sub {
                if (defined $$self{_GUI}{pb}) {
                    $$self{_GUI}{pb}->pulse;
                    return $$self{_PULSE};
                }
            });
        } elsif ($data =~ /^SCRIPT_(START|STOP)\[NAME:(.+)\]/go) {
            $$self{_PULSE_TIMER} = Glib::Timeout->add (100, sub {
                if (defined $$self{_GUI}{pb}) {
                    $$self{_GUI}{pb}->pulse();
                }
                return $$self{_PULSE};
            });
        }
        elsif ($data =~ /^SCRIPT_(START|STOP)\[NAME:(.+)\]/go) {
            my ($status, $name) = ($1, $2);
            $$self{_SCRIPT_STATUS} = $status;
            $$self{_SCRIPT_NAME} = $name;

            if ($$self{CONNECTING} = $status eq 'START') {
                if (! defined $$self{_GUI}{pb}) {
                    $$self{_GUI}{pb} = Gtk3::ProgressBar->new();
                    $$self{_GUI}{bottombox}->pack_start($$self{_GUI}{pb}, 0, 1, 0);
                    $$self{_GUI}{pb}->show();
                }
                $$self{_PULSE} = 1;

                # Prepare a timer to "pulse" the progress bar while executing script
                $$self{_PULSE_TIMER} = Glib::Timeout->add (100, sub {
                    if (defined $$self{_GUI}{pb}) {
                        $$self{_GUI}{pb}->pulse;
                        return $$self{_PULSE};
                    }
                });
            } else {
                $$self{_PULSE} = 0;
                if (defined $$self{_GUI}{pb}) {
                    $$self{_GUI}{pb}->destroy();
                }
                $$self{_GUI}{pb} = undef;
                $PACMain::FUNCS{_CLUSTER}->_updateGUI();
            }
        } elsif ($data =~ /^SCRIPT_SUB_(.+)\[NAME:(.+)\]\[PARAMS:(.*)\]/go) {
            my ($func, $name, $params) = ($1, $2, $3);
            $data = "AsbruX Script '$name' --> $func($params)";
        } elsif ($data =~ /^TITLE:(.+)/go) {
            my $t = $1;
            if ($t !~ /<\w+:.+?>/) {
                $$self{_TITLE} = $t;
                $self->_updateCFG();
            }
        } elsif ($data =~ /^GET_TITLE:/go) {
            $self->_sendData("GET_TITLE|:|$$self{_TITLE}");
        } elsif ($data =~ /^PAC_CONN_MSG:(.+)/go) {
            _wMessage($$self{_PARENTWINDOW}, $1, 1);
            next;
        } elsif ($data eq 'RESTART') {
            $$self{_RESTART} = 1;
        } elsif ($data =~ /^CHAIN:(.+):(.+):(.+):(.+)/go) {
            my ($chain_name, $chain_uuid, $exp_partial, $exp_total) = ($1, $2, $3, $4);
            _setStatusIconFromPACIcons($$self{_GUI}{statusExpect}, 'status_expect', 'media-playback-start');
            $$self{_GUI}{statusExpect}->set_tooltip_text(sprintf(_t('Expect / Execute: %s / %s'), $1, $2));
            $$self{_PULSE} = 0;
            if (! defined $$self{_GUI}{pb}) {
                $$self{_GUI}{pb} = Gtk3::ProgressBar->new();
                $$self{_GUI}{bottombox}->pack_start($$self{_GUI}{pb}, 0, 1, 0);
                $$self{_GUI}{pb}->show();
            }
            $$self{_GUI}{pb}->set_fraction($exp_partial / $exp_total);
            $$self{CONNECTING} = 1;
        } elsif ($data eq 'EXEC:RECEIVE_OUT') {
            my $rin = '';
            vec($rin, fileno($$self{_SOCKET_CLIENT_EXEC}), 1) = 1;
            select($rin, undef, undef, 2) or return 1;
            $$self{_EXEC}{RECEIVED} = undef;
            eval {$$self{_EXEC}{RECEIVED} = ${fd_retrieve($$self{_SOCKET_CLIENT_EXEC})};};
            if ($@) {_wMessage($$self{_PARENTWINDOW}, sprintf(_t("ERROR: Could not retrieve output from command execution:\n%s"), $@)); return 1;}
            if (defined $$self{_EXEC}{RECEIVED}) {
                $$self{_EXEC_PROCESS} = Glib::Timeout->add(100, sub {
                    $self->_pipeExecOutput();
                    return 0;
                });
            }
        } elsif ($data =~ /^SENDSLOW:(.+)/go) {
            my $txt = $1;
            $$self{_PULSE} = 1;
            if (! defined $$self{_GUI}{pb}) {
                $$self{_GUI}{pb} = Gtk3::ProgressBar->new();
                $$self{_GUI}{bottombox}->pack_start($$self{_GUI}{pb}, 0, 1, 0);
                $$self{_GUI}{pb}->show();
            }
            # Prepare a timer to "pulse" the progress bar while connecting
            $$self{_PULSE_TIMER} = Glib::Timeout->add (100, sub {
                if ($$self{_PULSE} && defined $$self{_GUI}{pb} && $$self{_GUI}{pb}->get_property('visible')) {
                    $$self{_GUI}{pb}->pulse;
                    return 1;
                } else {
                    delete $$self{_PULSE_TIMER};
                    return 0;
                }
            });
        } elsif (($data eq 'DISCONNECTED') || ($data =~ /^CLOSE:.+/go) || ($data =~ /^TIMEOUT:.+/go) || ($data =~ /^connect\(\) failed with error '.+'$/go)) {
            $self->_stopEmbedKidnapTimeout();
            if ($$self{EMBED}) {
                $self->_showEmbedMessages();
            }
            $$self{_GUI}{statusExpect}->clear;
            $$self{_BADEXIT} = $$self{CONNECTING};
            $self->_disconnectTerminal();
        } elsif ($data =~ /^EXPECT:WAITING:(.+)/go) {
            _setStatusIconFromPACIcons($$self{_GUI}{statusExpect}, 'status_expect', 'media-playback-start');
            $$self{_GUI}{statusExpect}->set_tooltip_text(sprintf(_t("Expecting '%s'"), $1));
            $$self{_PULSE} = 0;
            $$self{_GUI}{pb}->set_fraction(++$$self{_EXPECTED} / $$self{_TOTAL});
            $$self{CONNECTING} = 1;
        } elsif ($data =~ /^SPAWNED:'(.+)'\s*\(PID:(\d+)\)$/go) {
            $$self{_CMD} = $1;
            $$self{_PID} = $2;
            $$self{CONNECTING} = 1;
            $$self{_RESTART} = 0;
        } elsif ($data eq 'HIDE_TERMINAL') {
            if (defined $$self{_WINDOWTERMINAL}) {
                $$self{_WINDOWTERMINAL}->hide();
            }
        } elsif ($data =~ /^WENTER\|/) {
            $PACMain::FUNCS{_MAIN}{_HAS_FOCUS} = '';
            my ($cmd, $lblup, $lbldown, $default, $visible) = split /\|:\|/, $data;
            # The WENTER protocol serialises an '<ASK:desc|opt>' option
            # list as join('|', @list) (asbru_conn::subst), so a
            # pipe-bearing default here is always an option list - even
            # a two-option list with a single pipe. Convert it to the
            # ARRAY contract explicitly: _enterValueOptions() must not
            # infer lists from plain strings, because non-protocol
            # callers (renames, the variable editor) pass user text in
            # that slot. A one-element list carries no pipe and stays a
            # pre-filled free-text entry (protocol limitation,
            # unchanged).
            $default = [split /\|/, $default]
                if defined $default && $default =~ /\|/;
            my ($val, $pos) = _wEnterValue($$self{_PARENTWINDOW}, $lblup, $lbldown, $default, $visible);
            if (defined $$self{_WINDOWTERMINAL}) {
                $$self{_WINDOWTERMINAL}->grab_focus();
                $PACMain::FUNCS{_MAIN}{_HAS_FOCUS} = $$self{_WINDOWTERMINAL};
            }
            $self->_sendData("WENTER|:|$val|:|$pos");
        }

        $$self{_LAST_STATUS} = $data;
    }

    $self->_setTabColour();
    $self->_updateStatus();

    return 1;
}

sub _receiveData {
    my $self = shift;
    my $socket = shift // $$self{_SOCKET_CLIENT};

    my $buffer = '';
    $$self{_SOCKET_BUFFER} = ();

    my $data = '';
    my $bytes;

    # At least one read should be done
    do {
        $bytes = sysread($socket, $data, 1024) // 0;
        if (!defined $bytes) {
            last;
        }

        $buffer .= $data;
        chomp $buffer;

        $buffer =~ s/\R/ /go;

        my $empty_buffer = 0;
        while ($buffer =~ s/PAC_MSG_START\[(.+?)\]PAC_MSG_END/$1/o) {
            my $buffer = $1;
            if (!$buffer) {
                next;
            }
            push(@{$$self{_SOCKET_BUFFER}}, $buffer);
            $empty_buffer = 1;
        }
        $empty_buffer and $buffer = '';

    } until $bytes < 1024;

    return 1;
}

# Send data back to the terminal or the defined socket
sub _sendData {
    my $self = shift;
    my $msg = shift // '';
    my $socket = shift // $$self{_SOCKET_CLIENT};

    $msg = encode('UTF-16', $msg);
    $socket->send("PAC_MSG_START[$msg]PAC_MSG_END");
}

sub _authClient {
    my $self = shift;
    my $socket = shift;

    # Make sure that this client is a PAC client:
    $self->_receiveData($socket);
    my $data = shift(@{$self->{_SOCKET_BUFFER}});
    $data = decode('UTF-16', $data);

    if ($data ne "!!_PAC_AUTH_[$$self{_UUID_TMP}]!!") {
        return 0;
    }

    $socket->send("!!_PAC_AUTH_[$$self{_UUID_TMP}]!!");

    return 1;
}

sub _vteMenu {
    my $self = shift;
    my $event = shift;

    my @vte_menu_items;

    push(@vte_menu_items, {
        label => _t("Show Terminal Keybindings"),
    logical_icon => 'help_action', stockicon => 'gtk-help',
        sensitive => 1,
        code => sub {
            _wMessage($$self{_PARENTWINDOW}, $PACMain::FUNCS{_KEYBINDS}->ListKeyBindings('terminal'), 1, 0, 'w-info');
        }
    });
    # If PAC Script running, show a STOP script menuitem
    if ($$self{_SCRIPT_STATUS} ne 'STOP') {
        push(@vte_menu_items,
        {
            label => sprintf(_t("Stop script '%s'"), $$self{_SCRIPT_NAME}),
            logical_icon => 'media_stop', stockicon => 'gtk-media-stop',
            sensitive => 1,
            code => sub {
                $self->_disconnectTerminal();
            }
        });

        _wPopUpMenu(\@vte_menu_items, $event);
        return 1,
    }

    if (!$$self{_CFG}{'defaults'}{'hide connections submenu'}) {
        # Add a submenu with available connections (including: LOCAL SHELL) and chaining connections
        push(@vte_menu_items, {
            label => _t('Connection'),
            stockicon => 'asbru-group',
            submenu =>
            [
                {
                    label => _t('Favourites'),
                    stockicon => 'asbru-favourite-on',
                    submenu => _menuFavouriteConnections($self)
                },
                {
                    label => _t('All'),
                    stockicon => 'asbru-treelist',
                    submenu =>
                    [
                        {
                            label => _t('Local Shell'), logical_icon => 'shell', stockicon => 'gtk-home', code => sub {
                                $PACMain::FUNCS{_MAIN}{_GUI}{shellBtn}->clicked;
                            }
                        },
                        {separator => 1},
                        @{_menuAvailableConnections($PACMain::FUNCS{_MAIN}{_GUI}{treeConnections}{data}, $self)}
                    ]
                },
            ]
        });
    }

    # Show a popup with the opened tabs (if tabbed!!)
    if ($$self{_TABBED}) {
        my @submenu_split_v;
        my @submenu_split_h;
        foreach my $uuid_tmp (keys %PACMain::RUNNING) {
            if (!defined $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT}) {
                next;
            }
            my $i = $$self{_NOTEBOOK}->page_num($PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT} ? $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT_VPANE} : $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_VBOX});
            if ($uuid_tmp eq $$self{_UUID_TMP} || $PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE} eq 'Info ' || $i < 0) {
                next;
            }
            if (($$self{_SPLIT} || $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT}) || (! $PACMain::RUNNING{$uuid_tmp}{terminal}{_TABBED})) {
                next;
            }
            push(@submenu_split_v,
            {
                label => "$i: $PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE}",
                tooltip => sprintf(_t('Arrange both connections (%s) and (%s) into the same vertically split window.'), $$self{_TITLE}, $PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE}),
                code => sub {
                    $self->_split($uuid_tmp);
                }
            });
            push(@submenu_split_h,
            {
                label => "$i: $PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE}",
                tooltip => sprintf(_t('Arrange both connections (%s) and (%s) into the same horizontally split window.'), $$self{_TITLE}, $PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE}),
                code => sub {
                    $self->_split($uuid_tmp, 1);
                }
            });
        }
        @submenu_split_v = sort {$$a{label} cmp $$b{label}} @submenu_split_v;
        @submenu_split_h = sort {$$a{label} cmp $$b{label}} @submenu_split_h;

        push(@vte_menu_items,
        {
            sensitive => 1,
            label => _t('Detach tab to a new Window'),
            shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'fullscreen'),
            tooltip => _t('Separate this connection window from the tabbed view, and put it in a separate window'),
            code => sub {
                $self->_tabToWin();
            }
        });

        if ($$self{_SPLIT}) {
            push(@vte_menu_items,
            {
                label => _t('Unsplit'),
                logical_icon => 'zoom_fit', stockicon => 'gtk-zoom-fit',
                tooltip => _t("Remove the split view and put each connection into its own tab"),
                code => sub {
                    $self->_unsplit();
                }
            });
            push(@vte_menu_items,
            {
                label => _t('Equally resize terminals'),
                logical_icon => 'zoom_fit', stockicon => 'gtk-zoom-fit',
                tooltip => _t("Resize terminals equally"),
                code => sub {
                    $self->_equalresize();
                }
            });
        } else {
            push(@vte_menu_items,
            {
                label => _t('Split'),
                logical_icon => 'zoom_fit', stockicon => 'gtk-zoom-fit',
                sensitive => scalar(@submenu_split_v) && scalar(@submenu_split_h),
                submenu =>
                [
                    {
                        label => _t('Vertically'),
                        logical_icon => 'zoom_fit', stockicon => 'gtk-zoom-fit',
                        submenu => \@submenu_split_v,
                        sensitive => scalar(@submenu_split_v)
                    },
                    {
                        label => _t('Horizontally'),
                        logical_icon => 'zoom_fit', stockicon => 'gtk-zoom-fit',
                        submenu => \@submenu_split_h,
                        sensitive => scalar(@submenu_split_h)
                    }
                ]
            });
        }
        push(@vte_menu_items, {separator => 1});
    } else {
        push(@vte_menu_items,
        {
            label => _t('Attach Window to main tab bar'),
            tooltip => _t('Put this connection window into main tabbed window'),
            code => sub {
                _winToTab($self);
            }
        });
        push(@vte_menu_items, {separator => 1});
    }

    # Prepare the "Add to Cluster" submenu...
    my @submenu_cluster;
    my %clusters;
    push(@submenu_cluster,
    {
        label => _t('New Cluster...'),
    logical_icon => 'new', stockicon => 'gtk-new',
        tooltip => _t('Create a new cluster and put this connection in it'),
        code => sub {
            my $cluster = _wEnterValue($$self{_PARENTWINDOW}, _t('Enter a name for the <b>New Cluster</b>'));
            if ((! defined $cluster) || ($cluster =~ /^\s*$/go)) {
                return 1;
            }
            $PACMain::FUNCS{_CLUSTER}->addToCluster($$self{_UUID_TMP}, $cluster);
        }
    });
    foreach my $uuid_tmp (keys %PACMain::RUNNING) {
        if (!defined $PACMain::RUNNING{$uuid_tmp}{terminal}{_CLUSTER} || $PACMain::RUNNING{$uuid_tmp}{terminal}{_CLUSTER} eq '') {
            next;
        }
        $clusters{$PACMain::RUNNING{$uuid_tmp}{terminal}{_CLUSTER}}{total}++;
        $clusters{$PACMain::RUNNING{$uuid_tmp}{terminal}{_CLUSTER}}{connections} .= "$PACMain::RUNNING{$uuid_tmp}{terminal}{_NAME}\n";
    }
    foreach my $cluster (sort {$a cmp $b} keys %clusters) {
        my $tmp = $cluster;
        push(@submenu_cluster,
        {
            label => sprintf(_t('%s (%d terminals connected)'), $cluster, $clusters{$cluster}{total}),
            tooltip => _t("Add to selected cluster, with connections:\n") . $clusters{$cluster}{connections},
            sensitive => $cluster ne $$self{_CLUSTER},
            code => sub {
                $PACMain::FUNCS{_CLUSTER}->addToCluster($$self{_UUID_TMP}, $tmp);
            }
        });
    }
    # Add to cluster / change to another cluster: the two shapes get their
    # own icons (N-2) -- a "change" action must not show a "plus" icon.
    if ($$self{_CLUSTER} eq '') {
        push(@vte_menu_items,
        {
            label => _t('Add to Cluster'),
            logical_icon => 'add', stockicon => 'gtk-add',
            sensitive => 1,
            submenu => \@submenu_cluster
        });
    } else {
        push(@vte_menu_items,
        {
            label => _t('Change to Cluster'),
            logical_icon => 'edit', stockicon => 'gtk-edit',
            sensitive => 1,
            submenu => \@submenu_cluster
        });
    }
    # Remove from cluster
    push(@vte_menu_items,
    {
        label => _t('Remove from Cluster'),
    logical_icon => 'delete_action', stockicon => 'gtk-delete',
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'remove_from_cluster'),
        tooltip => $$self{_CLUSTER} ne '' ? sprintf(_t("Remove this connection from cluster '%s'"), $$self{_CLUSTER}) : '',
        sensitive => $$self{_CLUSTER} ne '',
        code => sub {
            $PACMain::FUNCS{_CLUSTER}->delFromCluster($$self{_UUID_TMP}, $$self{_CLUSTER});
        }
    });
    # Show the PCC
    push(@vte_menu_items,
    {
        label => _t('Power Cluster Controller'),
    logical_icon => 'cluster', stockicon => 'gtk-justify-fill',
        sensitive => 1,
        tooltip => _t('Bring up the Power Cluster Controller GUI'),
        code => sub {
            $PACMain::FUNCS{_PCC}->show();
        }
    });
    push(@vte_menu_items, {separator => 1});

    # Show the list of available PAC Scripts to execute
    my @scripts_sub_menu;
    my $sl = $PACMain::FUNCS{_SCRIPTS}->scriptsList;
    foreach my $name (sort {$a cmp $b} keys %{$sl}) {
        my $file = $$sl{$name};
        push(@scripts_sub_menu,
        {
            label => $name,
            logical_icon => 'execute_action', stockicon => 'gtk-execute',
            sensitive => $$self{CONNECTED},
            tooltip => sprintf(_t("Exec the CONNECTIONS part of '%s' in this connection"), $name),
            code => sub {
                $PACMain::FUNCS{_SCRIPTS}->_execScript($name, $self->{_PARENTWINDOW}, $$self{_UUID_TMP});
            }
        });
    }
    push(@vte_menu_items,
    {
        label => _t('Execute Script'),
        stockicon => 'asbru-script',
        tooltip => _t('Execute selected AsbruX Script in this connection'),
        submenu => \@scripts_sub_menu,
    });

    # Show the list of REMOTE commands to execute
    my @cmd_remote_sub_menu;
    # Organize Remote commands by groups, Join Terminal Macros they are the same
    my %hgs;
    my $lg;
    foreach my $hash (@{$$self{_CFG}{'defaults'}{'remote commands'}}, @{$self->{_CFG}{'environments'}{$$self{_UUID}}{'macros'}}) {
        my $cmd = ref($hash) ? $$hash{txt} : $hash;
        my $desc = ref($hash) ? $$hash{description} : $hash;
        my $confirm = ref($hash) ? $$hash{confirm} : 0;
        my $intro = ref($hash) ? $$hash{intro} : 0;
        if ($cmd eq '') {
            next;
        }
        my ($g, $d) = split /:/, $desc, 2;
        if (!$d) {
            $d = $g;
            $g = 'Other???';
        }
        push (@{$hgs{$g}}, {
            label => $d,
            sensitive => $$self{CONNECTED},
            tooltip => $cmd,
            stockicon => $confirm ? 'gtk-dialog-question' : '',
            code => sub {
                my $ok = $self->_execute('remote', $cmd, $confirm, 1, 0, $intro);
                if (($$self{_CLUSTER})&&($ok)) {
                    if ($intro) {
                        $intro = "\n";
                    } else {
                        $intro = "";
                    }
                    $self->_clusterCommit(undef, "$cmd$intro", undef);
                }
            }
        });
    }
    # Create submenus except 'Others'
    foreach my $g (sort keys %hgs) {
        if ($g eq 'Other???') {
            next;
        }
        push(@cmd_remote_sub_menu, {
            label => $g,
            logical_icon => 'execute_action', stockicon => 'gtk-execute',
            submenu => \@{$hgs{$g}},
        });
    }
    # Push Others at the end with no group
    if ((defined $hgs{'Other???'})&&(@{$hgs{'Other???'}})) {
        push(@cmd_remote_sub_menu, @{$hgs{'Other???'}});
    }
    push(@vte_menu_items, {
        label => _t('Remote commands'),
    logical_icon => 'execute_action', stockicon => 'gtk-execute',
        tooltip => _t('Send to this connection the selected command (keypresses)'),
        submenu => \@cmd_remote_sub_menu,
    });

    # Show the list of LOCAL commands to execute
    my @cmd_local_sub_menu;
    foreach my $hash (@{$self->{_CFG}{'environments'}{$$self{_UUID}}{'local connected'}}) {
        my $cmd = ref($hash) ? $$hash{txt} : $hash;
        my $desc = ref($hash) ? $$hash{description} : $hash;
        my $confirm = ref($hash) ? $$hash{confirm} : 0;
        if ($cmd eq '') {
            next;
        }
        push(@cmd_local_sub_menu,
        {
            label => ($confirm ? _t('CONFIRM: ') : '') . ($desc ? $desc : $cmd),
            tooltip => $desc ? $cmd : $desc,
            stockicon => $confirm ? 'gtk-dialog-question' : '',
            code => sub {
                $self->_execute('local', $cmd, $confirm);
            }
        });
    }
    foreach my $hash (@{$$self{_CFG}{'defaults'}{'local commands'}}) {
        my $cmd = ref($hash) ? $$hash{txt} : $hash;
        my $desc = ref($hash) ? $$hash{description} : $hash;
        my $confirm = ref($hash) ? $$hash{confirm} : 0;
        if ($cmd eq '') {
            next;
        }
        push(@cmd_local_sub_menu,
        {
            label => ($confirm ? _t('CONFIRM: ') : '') . ($desc ? $desc : $cmd),
            tooltip => $desc ? $cmd : $desc,
            sensitive => $$self{CONNECTED},
            stockicon => $confirm ? 'gtk-dialog-question' : '',
            code => sub {
                $self->_execute('local', $cmd, $confirm);
            }
        });
    }
    push(@vte_menu_items,
    {
        label => _t('Local commands'),
    logical_icon => 'execute_action', stockicon => 'gtk-execute',
        tooltip => _t('Execute LOCALLY (in YOUR computer) the selected command'),
        submenu => \@cmd_local_sub_menu,
    });

    my @insert_menu_items;

    # Populate with user defined variables
    my @variables_menu;
    my $i = 0;
    foreach my $value (map{$_->{txt} // ''} @{$$self{variables}}) {
        my $j = $i;
        push(@variables_menu,
        {
            #label => "<V:$j> ($value)",
            #code => sub {_vteFeedChild($$self{_GUI}{_VTE}, _subst("<V:$j>", $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP}));}
            label => __($j),
            tooltip => "$j=$value",
            code => sub {
                my $t = _subst("<V:$j>", $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP});
                _vteFeedChild($$self{_GUI}{_VTE}, $t);
            }
        });
        ++$i;
    }
    push(@insert_menu_items,
    {
        label => _t('User variables...'),
        sensitive => scalar @{$$self{variables}},
        submenu => \@variables_menu
    });

    # Populate with global defined variables
    my @global_variables_menu;
    foreach my $var (sort {$a cmp $b} keys %{$PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'}}) {
        my $val = $PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'}{$var}{'value'};
        push(@global_variables_menu,
        {
            label => __($var),
            tooltip => "$var=$val",
            code => sub {
                my $t = _subst("<GV:$var>", $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP});
                _vteFeedChild($$self{_GUI}{_VTE}, $t);
            }
        });
    }
    push(@insert_menu_items,
    {
        label => _t('Global variables...'),
        sensitive => scalar(@global_variables_menu),
        submenu => \@global_variables_menu
    });

    # Populate with environment variables
    my @environment_menu;
    foreach my $key (sort {$a cmp $b} keys %ENV) {
        # Do not offer Master Password, or any other environment variable with word PRIVATE, TOKEN
        if ($key =~ /KPXC|PRIVATE|TOKEN/i) {
            next;
        }
        my $value = $ENV{$key};
        push(@environment_menu,
        {
            label => __($key),
            tooltip => "$key=$value",
            code => sub {
                my $t = _subst("<ENV:$key>", $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP});
                _vteFeedChild($$self{_GUI}{_VTE}, $t);
            }
        });
    }
    push(@insert_menu_items,
    {
        label => _t('Environment variables...'),
        submenu => \@environment_menu
    });

    push(@vte_menu_items,
    {
        label => _t('Insert value'),
    logical_icon => 'edit', stockicon => 'gtk-edit',
        tooltip => _t('Send selected local/global/environment value to terminal'),
        submenu => \@insert_menu_items,
    });

    push(@vte_menu_items, {separator => 1});

    # Copy
    push(@vte_menu_items,
    {
        label => _t('Copy'),
    logical_icon => 'copy_action', stockicon => 'gtk-copy',
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'copy'),
        code => sub {
            $$self{_GUI}{_VTE}->copy_clipboard();
        }
    });
    # Copy Connection Password
    if (($$self{_CFG}{environments}{$$self{_UUID}}{'pass'} ne '')||($$self{_CFG}{environments}{$$self{_UUID}}{'passphrase'} ne '')) {
        push(@vte_menu_items, {
            label => _t('Copy Connection Password'),
            logical_icon => 'copy_action', stockicon => 'gtk-copy',
            sensitive => $$self{CONNECTED},
            code => sub {
                _copyPass($$self{_UUID});
            }
        });
    };
    # Paste
    push(@vte_menu_items,
    {
        label => _t('Paste'),
    logical_icon => 'paste_action', stockicon => 'gtk-paste',
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'paste'),
        sensitive => $$self{CONNECTED} && $$self{_GUI}{_VTE}->get_clipboard(Gtk3::Gdk::Atom::intern_static_string('CLIPBOARD'))->wait_is_text_available(),
        code => sub {
            $$self{_GUI}{_VTE}->paste_clipboard();
        }
    });
    # Paste Current Connection Password
    if (($$self{_CFG}{environments}{$$self{_UUID}}{'pass'} ne '')||($$self{_CFG}{environments}{$$self{_UUID}}{'passphrase'} ne '')) {
        push(@vte_menu_items,
        {
            label => _t('Paste Connection Password'),
            logical_icon => 'paste_action', stockicon => 'gtk-paste',
            shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'paste-passwd'),
            code => sub {
                $self->_pasteConnectionPassword();
            }
        });
    };
    # Paste Special
    push(@vte_menu_items,
    {
        label => _t('Paste and Delete...'),
    logical_icon => 'paste_action', stockicon => 'gtk-paste',
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'paste-delete'),
        tooltip => _t('Paste clipboard contents, but remove any Perl RegExp matching string from the appearing prompt GUI'),
        sensitive => $$self{CONNECTED} && $$self{_GUI}{_VTE}->get_clipboard(Gtk3::Gdk::Atom::intern_static_string('CLIPBOARD'))->wait_is_text_available(),
        code => sub {
            my $text = $$self{_GUI}{_VTE}->get_clipboard(Gtk3::Gdk::Atom::intern_static_string('CLIPBOARD'))->wait_for_text();
            my $delete = _wEnterValue(
                $$self{_PARENTWINDOW},
                _t("Enter the String/RegExp of text to be *deleted* when pasting.\nUseful for, for example, deleting 'carriage return' from the text before pasting it."),
                _t('Use string or Perl RegExps (ex: \n means "carriage return")'),
                '\n|\f|\r'
            ) or return 1;
            $text =~ s/$delete//g;
            _vteFeedChild($$self{_GUI}{_VTE}, $text);
        }
    });

    # Add find string
    push(@vte_menu_items, {separator => 1});
    push(@vte_menu_items, {label => _t('Find...'), logical_icon => 'find_action', stockicon => 'gtk-find', shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'find-terminal'), code => sub {
        $self->_wFindInTerminal(); return 1;
    }});

    # Add save session log
    push(@vte_menu_items, {label => _t('Save session log...'), logical_icon => 'save', stockicon => 'gtk-save', code => sub {
        $self->_saveSessionLog();
    }});

    # Add edit session
    push(@vte_menu_items, {label => _t('Edit session...'), logical_icon => 'edit', stockicon => 'gtk-edit', sensitive => $$self{_UUID} ne '__PAC_SHELL__', code => sub {
        $PACMain::FUNCS{_EDIT}->show($$self{_UUID});
    }});

    # Add change temporary tab label
    push(@vte_menu_items, {label => _t('Temporary TAB Label change...'), logical_icon => 'edit', stockicon => 'gtk-edit', code => sub {
        # Prepare the input window
        my $new_label = _wEnterValue(
            $$self{_PARENTWINDOW},
            sprintf(_t("<b>Temporaly renaming label '%s'</b>"), __($$self{_TITLE})),
            _t('Enter the new temporal label:'), $$self{_TITLE}
        );
        if ((defined $new_label) && ($new_label !~ /^\s*$/go)) {
            $$self{_TITLE} = $new_label;
        }
        $self->_setTabColour();
    }});

    # Change title with guessed hostname
    push(@vte_menu_items, {label => _t('Set title with guessed hostname'), sensitive => ($$self{CONNECTED} && ! $$self{CONNECTING}), code => sub {
        $self->_execute('remote', '<CTRL_TITLE:hostname>', undef, undef, undef);
    }});

    # Open file explorer on current directory (for PAC Shells only)
    $$self{_UUID} eq '__PAC_SHELL__' and push(@vte_menu_items, {label => _t('Open file manager on current dir'), logical_icon => 'open', stockicon => 'gtk-open', sensitive => ($$self{CONNECTED} && ! $$self{CONNECTING}), code => sub {
        $self->_execute('remote', 'xdg-open .', undef, undef, undef);
    }});

    # Add take screenshot
    push(@vte_menu_items, {label => _t('Take Screenshot'), logical_icon => 'media_record', stockicon => 'gtk-media-record', sensitive => $$self{_UUID} ne '__PAC_SHELL__', code => sub {
        my $screenshot_file = '';
        $screenshot_file = '/tmp/asbru_screenshot_' . rand(123456789). '.png';
        while(-f $screenshot_file) {
            $screenshot_file = '/tmp/asbru_screenshot_' . rand(123456789). '.png';
        }
        select(undef, undef, undef, 0.5);
        _screenshot($$self{_GUI}{_VBOX}, $screenshot_file);
        $PACMain::FUNCS{_MAIN}{_GUI}{screenshots}->add($screenshot_file, $self->{_CFG}{'environments'}{$$self{_UUID}});
        $PACMain::FUNCS{_MAIN}->_updateGUIPreferences();
    }});

    push(@vte_menu_items, {separator => 1});

    if (($$self{_CFG}{environments}{$$self{_UUID}}{method} =~ /^.*ssh.*$/) || ($$self{_CFG}{environments}{$$self{_UUID}}{method} eq 'SSH')) {
        # Open SFTP to this connection if it is SSH
        push(@vte_menu_items, {
            label => _t('Open new SFTP window'),
            stockicon => 'asbru-method-SFTP', logical_icon => 'sftp',
            shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'sftp'),
            sensitive => 1,
            code => sub {
                $self->_openSFTP();
            }
        });
    }

    # Terminal reset options
    push(@vte_menu_items,
    {
        label => _t('Terminal'),
    stockicon => 'asbru-shell', logical_icon => 'shell',
        sensitive => 1,
        submenu =>
        [
            {
                label => _t('Reset'),
                stockicon => 'gtk-refresh', logical_icon => 'refresh',
                shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'reset'),
                sensitive => 1,
                code => sub {
                    $$self{_GUI}{_VTE}->reset(1, 0);
                }
            },
            {
                label => _t('Reset and clear'),
                stockicon => 'gtk-refresh', logical_icon => 'refresh',
                shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'reset-clear'),
                sensitive => 1,
                code => sub {
                    $$self{_GUI}{_VTE}->reset(1, 1);
                }
            }
        ]
    });

    # Session options
    push(@vte_menu_items,
    {
        label => _t('Session'),
    stockicon => 'asbru-method-' . $$self{_CFG}{environments}{$$self{_UUID}}{method},
        sensitive => 1,
        submenu =>
        [
            # Start/stop automatic string sending
            {
                label => (defined $$self{_SEND_STRING} ? _t('Stop programatically string sending') : _t('Start programatically string sending')),
                tooltip => $$self{_CFG}{environments}{$$self{_UUID}}{'send string txt'} ne '' ? ($$self{_CFG}{environments}{$$self{_UUID}}{'send string txt'} . "\n" . sprintf(_t('Every: %s seconds'), $$self{_CFG}{environments}{$$self{_UUID}}{'send string every'})) : '',
                sensitive => $$self{_CFG}{environments}{$$self{_UUID}}{'send string txt'} ne '',
                stockicon => defined $$self{_SEND_STRING} ? 'gtk-stop' : 'gtk-media-play', logical_icon => (defined $$self{_SEND_STRING} ? 'stop_action' : 'media_play'),
                code => sub {
                    if (defined $$self{_SEND_STRING}) {
                        Glib::Source->remove($$self{_SEND_STRING});
                        undef $$self{_SEND_STRING};
                    } else {
                        $self->_startSendStringTimeout();
                    }
                }
            },
            # Duplicate connection
            {
                label => _t('Duplicate connection'),
                stockicon => 'gtk-copy', logical_icon => 'copy_action',
                code => sub {
                    $PACMain::FUNCS{_MAIN}->_launchTerminals([[$$self{_UUID}]]);
                }
            },
            # Restart session
            {
                label => _t('Restart session'),
                stockicon => 'gtk-execute', logical_icon => 'execute_action',
                sensitive => ! $$self{CONNECTED} || ! $$self{_PID},
                code => sub {
                    $self->start();
                }
            },
            # Disconnect
            {
                label => _t('Disconnect'),
                stockicon => 'gtk-stop', logical_icon => 'disconnect',
                shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'disconnect'),
                sensitive => $$self{_PID},
                code => sub {
                    $self->_disconnectTerminal();
                }
            },
            # Disconnect and restart session
            {
                label => _t('Disconnect and Restart session'),
                stockicon => 'gtk-refresh', logical_icon => 'refresh',
                shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'restart'),
                sensitive => $$self{CONNECTED} && $$self{_PID},
                code => sub {
                    $self->_disconnectAndRestartTerminal();
                }
            },
            # Close terminal
            {
                label => _t('Close Terminal'),
                stockicon => 'gtk-close', logical_icon => 'close',
                shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'close'),
                code => sub {
                    $self->stop(0, 1);
                }
            },
            # Close other terminals
            {
                label => _t('Close Other Terminals'),
                shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'closeotherterminals'),
                stockicon => 'gtk-close', logical_icon => 'close',
                sensitive => $self->_hasOtherTerminals(),
                code => sub {
                    $self->_closeOtherTerminals();
                }
            },
            # Close all terminals
            {
                label => _t('Close All Terminals'),
                shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'closeallterminals'),
                stockicon => 'gtk-close', logical_icon => 'close',
                sensitive => $self->_hasOtherTerminals(),
                code => sub {
                    $self->_closeAllTerminals();
                }
            },
            # Close disconnected terminals
            {
                label => _t('Close Disconnected Terminals'),
                stockicon => 'gtk-close', logical_icon => 'close',
                shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('terminal', 'close-disconected'),
                sensitive => $self->_hasDisconnectedTerminals(),
                code => sub {
                    $self->_closeDisconnectedTerminals();
                }
            }
        ]
    });

    _wPopUpMenu(\@vte_menu_items, $event);
    return 1;
}

# Load (once) and return the window icon pixbuf.  The caller caches the
# result in $APPICON_PIXBUF via //=, so the bundled PNG is read and decoded
# at most once per process; on failure undef is returned and the next call
# retries the load (C23).
sub _windowIconPixbuf {
    return undef unless defined $APPICON && -f $APPICON;
    my $pixbuf = eval { Gtk3::Gdk::Pixbuf->new_from_file($APPICON) };
    if ($@ || !defined $pixbuf) {
        print STDERR "WARN: Could not load window icon $APPICON\n";
        return undef;
    }
    return $pixbuf;
}

sub _setTabColour {
    my $self = shift;
    my $i = shift // 1;

    # Auto take screenshots of connections without any of them
    # Disable auto screen shots on compact mode
    if (($$self{_CFG}{'defaults'}{'layout'} ne 'Compact') && (defined $$self{_TAKE_SCREENSHOT} && scalar(@{$$self{_CFG}{environments}{$$self{_UUID}}{screenshots}}))) {
        if (($$self{_UUID} ne '__PAC__QUICK__CONNECT__') && ($$self{_UUID} ne '__PAC_SHELL__') && $$self{'_CFG'}{'defaults'}{'show screenshots'}) {
            $$self{_TAKE_SCREENSHOT} = Glib::Timeout->add_seconds($$self{_CFG}{environments}{$$self{_UUID}}{method} =~ /rdesktop|RDP/go ? 10 : 2, sub {
                if ((! $$self{CONNECTED}) || (! $$self{_FOCUSED})) {
                    return 1;
                }

                my $screenshot_file = '';
                $screenshot_file = '/tmp/asbru_screenshot_' . rand(123456789). '.png';
                while(-f $screenshot_file) {$screenshot_file = '/tmp/asbru_screenshot_' . rand(123456789). '.png';}
                _screenshot($$self{EMBED} ? $$self{FOCUS} : $$self{_GUI}{_VBOX}, $screenshot_file);
                $PACMain::FUNCS{_MAIN}{_GUI}{screenshots}->add($screenshot_file, $$self{_CFG}{'environments'}{$$self{_UUID}});
                $PACMain::FUNCS{_MAIN}->_updateGUIPreferences();

                return 0;

            });
        }
    }

    # On TABS, choose correct colour depending on connection status
    if ($$self{_TABBED}) {
        my $check_gui = $PACMain::RUNNING{$$self{_UUID_TMP}}{terminal}{_SPLIT} ? $PACMain::RUNNING{$$self{_UUID_TMP}}{terminal}{_SPLIT_VPANE} : $PACMain::RUNNING{$$self{_UUID_TMP}}{terminal}{_GUI}{_VBOX};
        if (!defined $check_gui) {
            return 1;
        }
        $$self{_FOCUSED} = $check_gui->get_child_visible;

        $$self{_NEW_DATA} &&= ! $$self{_FOCUSED};
        if ($PACMain::RUNNING{$$self{_UUID_TMP}}{terminal}{_SPLIT}) {
            $PACMain::RUNNING{$PACMain::RUNNING{$$self{_UUID_TMP}}{terminal}{_SPLIT}}{terminal}{_FOCUSED} = $check_gui->get_child_visible;
        }
        $PACMain::RUNNING{$PACMain::RUNNING{$$self{_UUID_TMP}}{terminal}{_SPLIT}}{terminal}{_NEW_DATA} &&= ! $PACMain::RUNNING{$PACMain::RUNNING{$$self{_UUID_TMP}}{terminal}{_SPLIT}}{terminal}{_FOCUSED} if $PACMain::RUNNING{$$self{_UUID_TMP}}{terminal}{_SPLIT};

        my $conn_color = $$self{_NEW_DATA} ? $$self{_CFG}{defaults}{'new data color'} : $$self{_CFG}{defaults}{'connected color'};
        my $disconn_color = $$self{_CFG}{defaults}{'disconnected color'};
        my $rem_conn_color = $PACMain::RUNNING{$$self{_SPLIT}}{terminal}{_NEW_DATA} ? $$self{_CFG}{defaults}{'new data color'} : $$self{_CFG}{defaults}{'connected color'} if $$self{_SPLIT};

        if ($$self{_SPLIT}) {
            my $back1 = $$self{_CFG}{'environments'}{$$self{_UUID}}{'terminal options'}{'use personal settings'} && $$self{_CFG}{'environments'}{$$self{_UUID}}{'terminal options'}{'use tab back color'} ? "background=\"$$self{_CFG}{'environments'}{$$self{_UUID}}{'terminal options'}{'tab back color'}\"" : '';
            my $fore1 = 'foreground="' . ($$self{CONNECTED} ? $conn_color : $disconn_color) . '"';
            my $back2 = $$self{_CFG}{'environments'}{$PACMain::RUNNING{$$self{_SPLIT}}{terminal}{_UUID}}{'terminal options'}{'use personal settings'} && $$self{_CFG}{'environments'}{$PACMain::RUNNING{$$self{_SPLIT}}{terminal}{_UUID}}{'terminal options'}{'use tab back color'} ? "background=\"$$self{_CFG}{'environments'}{$PACMain::RUNNING{$$self{_SPLIT}}{terminal}{_UUID}}{'terminal options'}{'tab back color'}\"" : '';
            my $fore2 = 'foreground="' . ($PACMain::RUNNING{$$self{_SPLIT}}{terminal}{CONNECTED} ? $rem_conn_color : $disconn_color) . '"';
            $$self{_GUI}{_TABLBL}{_LABEL}->set_markup("<span $back1 $fore1>@{[__($$self{_TITLE})]}</span> + <span $back2 $fore2>__($PACMain::RUNNING{$$self{_SPLIT}}{terminal}{_TITLE})</span>");
            if ($i) {
                $PACMain::RUNNING{$$self{_SPLIT}}{terminal}->_setTabColour(--$i);
            }
        } else {
            my $back = $$self{_CFG}{'environments'}{$$self{_UUID}}{'terminal options'}{'use personal settings'} && $$self{_CFG}{'environments'}{$$self{_UUID}}{'terminal options'}{'use tab back color'} ? "background=\"$$self{_CFG}{'environments'}{$$self{_UUID}}{'terminal options'}{'tab back color'}\"" : '';
            my $fore = 'foreground="' . ($$self{CONNECTED} ? $conn_color : $disconn_color) . '"';
            $$self{_GUI}{_TABLBL}{_LABEL}->set_markup("<span $back $fore>@{[__($$self{_TITLE})]}</span>");
        }
    } else {
        # Window identity: always the high-contrast app logo.  The old
        # low-contrast asbru_terminal* artwork is retired for window icons;
        # connection state stays visible via the status bar icon/text.
        # The pixbuf is loaded once process-wide (C23) instead of re-reading
        # and re-decoding the PNG on every focus/cursor event.
        if (defined $$self{_WINDOWTERMINAL}) {
            $APPICON_PIXBUF //= _windowIconPixbuf();
            $$self{_WINDOWTERMINAL}->set_icon($APPICON_PIXBUF) if defined $APPICON_PIXBUF;
        }
    }

    # Set correct icon for hide/show button bar button
    # (it may have changed in another terminal)
    $$self{_GUI}{btnShowButtonBar}->set_image(PACIcons::icon_image($$self{_CFG}{'defaults'}{'auto hide button bar'} ? 'buttonbar_show' : 'buttonbar_hide','view-list'));

    # Once checked the availability of new data, reset its value
    $$self{_NEW_DATA} = 0;

    return 1;
}

sub _statusLabel {
    my $status = shift // '';

    # Internal protocol messages are not user-facing statuses: hide them from
    # the status bar and its tooltip instead of leaking tokens like GET_TITLE:
    return '' if $status =~ /^(?:GET_TITLE|TITLE|EXEC:RECEIVE_OUT|SENDSLOW):?/;

    my %known = (
        'CONNECTED' => _t('CONNECTED'),
        'DISCONNECTED' => _t('DISCONNECTED'),
        'CONNECTING' => _t('CONNECTING'),
        'DISCONNECTING' => _t('DISCONNECTING'),
        'HIDE_TERMINAL' => _t('Terminal hidden'),
        'UNHIDE_TERMINAL' => _t('Terminal shown'),
        'RESTART' => _t('Restarting...'),
    );

    if ($status =~ /^SPAWNING:(.*)$/s) {
        return sprintf(_t('SPAWNING: %s'), $1);
    }
    if ($status =~ /^SPAWNED:'(.*?)'\s*\(PID:\d+\)$/s) {
        return sprintf(_t('SPAWNED: %s'), $1);
    }
    if ($status =~ /^CHAIN:(.+?):(.+?):/) {
        return sprintf(_t('Expect / Execute: %s / %s'), $1, $2);
    }
    if ($status =~ /^EXPECT:WAITING:(.+)$/s) {
        return sprintf(_t("Expecting '%s'"), $1);
    }
    if ($status =~ /^WENTER\|/) {
        return _t('Waiting for input');
    }
    if ($status =~ /^CLOSE:(.*)$/s) {
        my $msg = $1;
        $msg =~ s/^\s+//;
        if ($msg =~ /^Connection ended by remote peer!!(?:\s+(.*))?$/s) {
            my $tail = $1 // '';
            return _t('Connection ended by remote peer!!') . ($tail ne '' ? " $tail" : '');
        }
        return sprintf(_t('Connection closed: %s'), $msg);
    }
    if ($status =~ /^ERROR:(.*)$/s) {
        return sprintf(_t('Error: %s'), $1);
    }

    return exists $known{$status} ? $known{$status} : $status;
}

sub _updateStatus {
    my $self = shift;
    my $forward_ports = '';

    # Show forwarding in status bar
    if ($self->{CONNECTED} &&
        $$self{_CFG}{environments}{$$self{_UUID}}{method} eq 'SSH' &&
        $$self{_CFG}{defaults}{'info in status bar'}){
        ($forward_ports) = $$self{_CFG}{environments}{$$self{_UUID}}{options} =~ /((-L|-D|-R)(.+))/;
        if (! defined $forward_ports){
            $forward_ports = '';
        }
        if ($$self{_CFG}{defaults}{'forwarding full names'}){
            $forward_ports =~ s/-L/Local Forwarding:/;
            $forward_ports =~ s/-R/Remote Forwarding:/;
            $forward_ports =~ s/-D/Dynamic Forwarding:/;
            $forward_ports =~ s/(-L|-R|-D) //g
        }
    }

    if (!defined $$self{_GUI}{status}) {
        return 1;
    }
    if ($$self{_STATUS_COUNT}++ >= 15) {
        splice(@{$$self{_HISTORY}}, 0, 2, (_t('(... older status skipped...)')));
    }
    my $status_label = _statusLabel($$self{_LAST_STATUS});
    # Do not replace the last meaningful status with an internal message.
    return 1 if !defined $status_label || $status_label eq '';
    push(@{$$self{_HISTORY}}, $status_label);

    # Control CLUSTER status
    my $status_line;
    if ($$self{_CLUSTER} ne '') {
        $status_line = sprintf(_t('[IN CLUSTER: %s] - Status: %s'), $$self{_CLUSTER}, $status_label);
    } else {
        $status_line = sprintf(_t('Status: %s'), $status_label);
    }
    $status_line .= " $forward_ports" if $forward_ports ne '';
    $$self{_GUI}{status}->push(0, $status_line);

    if (defined $$self{_GUI}{status}) {
        $$self{_GUI}{status}->set_property('tooltip-text', join("\n", @{$$self{_HISTORY}}));
    }
    if (defined $$self{_GUI}{pb}) {
        $$self{_GUI}{pb}->set_property('tooltip-text', join("\n", @{$$self{_HISTORY}}));
    }

    return 1;
}

sub _openSFTP {
    my $self = shift;

    if ($$self{_CFG}{environments}{$$self{_UUID}}{method} ne 'SSH') {
        return 0;
    }

    my @idx;
    my $newuuid = '_tmp_' . rand;
    push(@idx, [$newuuid]);
    $$self{_CFG}{environments}{$newuuid} = dclone($$self{_CFG}{environments}{$$self{_UUID}});
    $$self{_CFG}{environments}{$newuuid}{method} = 'SFTP';
    $$self{_CFG}{environments}{$newuuid}{expect} = [];
    $$self{_CFG}{environments}{$newuuid}{options} = '';
    $$self{_CFG}{environments}{$newuuid}{autossh} = 0;
    $$self{_CFG}{environments}{$newuuid}{_protected} = 1;
    $PACMain::{FUNCS}{_MAIN}->_launchTerminals(\@idx);
}

sub _clusterCommit {
    my ($self, $terminal, $string, $int) = @_;

    if (!($$self{_LISTEN_COMMIT} && ($$self{_CLUSTER} ne '') && $$self{CONNECTED} && $$self{_PROPAGATE})) {
        return 1;
    }
    $$self{_LISTEN_COMMIT} = 0;
    foreach my $uuid_tmp (keys %PACMain::RUNNING) {
        if ((!$PACMain::RUNNING{$uuid_tmp}{terminal}{CONNECTED}) || ($PACMain::RUNNING{$uuid_tmp}{terminal}{_CLUSTER} ne $$self{_CLUSTER}) || ($PACMain::RUNNING{$uuid_tmp}{terminal}{_UUID_TMP} eq $$self{_UUID_TMP})) {
            next;
        }
        $PACMain::RUNNING{$uuid_tmp}{terminal}{_LISTEN_COMMIT} = 0;
        _vteFeedChild($PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_VTE}, $string);
        $PACMain::RUNNING{$uuid_tmp}{terminal}{_LISTEN_COMMIT} = 1;
    }
    $$self{_LISTEN_COMMIT} = 1;

    return 1;
}

# Build the shared container for a standalone connection window: a thin
# toolbar holding the "Return to tab" button above the terminal content.
# Used by _tabToWin (tab detached) and by the window branch of _initGUI
# (connection opened directly as a window) so every windowed terminal offers
# a one-click way back into the main tab bar.  Must be called as a plain
# function (_buildWindowContainer($self)) because _initGUI runs before the
# object is blessed; the clicked handler is deferred, so by the time it fires
# $self is blessed and _winToTab can run as a method.
sub _buildWindowContainer {
    my $self = shift;

    my $win = $$self{_WINDOWTERMINAL};
    my $outer = Gtk3::VBox->new(0, 0);

    # Thin toolbar with the Return-to-tab button.  It lives in the window,
    # not inside _VBOX, so it stays visible even when the status bar is
    # disabled and never travels back into the notebook tab.
    my $hbox = Gtk3::HBox->new(0, 2);
    my $btn = Gtk3::Button->new_with_mnemonic(_t('_Return to tab'));
    $btn->set_image(PACIcons::icon_image('view-restore', 'view-restore'));
    $btn->set_always_show_image(1);
    $btn->set('can_focus', 0);
    $btn->set_tooltip_text(_t('Put this connection window into main tabbed window'));
    $btn->signal_connect('clicked' => sub {
        $self->_winToTab();
        return 1;
    });
    $hbox->pack_start($btn, 0, 0, 2);
    $hbox->show_all();

    $outer->pack_start($hbox, 0, 1, 2);
    $$self{_GUI}{_BTNRETURNTAB} = $btn;

    $win->add($outer);
    $outer->show();

    return $outer;
}

sub _tabToWin {
    my $self = shift;
    my $explode = shift;

    # Nothing to detach when this terminal is not currently tabbed.
    return 0 if !$$self{_TABBED};

    my $tabs = $self->{_NOTEBOOK};

    # The split partner may already be gone (stopped with deep=0 or removed
    # by a script).  Fetch it through exists() so a stale _SPLIT pointer
    # cannot autovivify a ghost entry in %PACMain::RUNNING; every partner
    # update below is skipped when it is not a live terminal object.
    my $partner = ($$self{_SPLIT} && exists $PACMain::RUNNING{$$self{_SPLIT}})
        ? $PACMain::RUNNING{$$self{_SPLIT}}{terminal} : undef;

    # The notebook page holding this terminal: the split pane while split,
    # otherwise _VBOX (which _unsplit points straight at the wrapper page,
    # so a plain page_num() on it is correct in every non-split case).
    my $page_widget = $$self{_SPLIT_VPANE} || $$self{_GUI}{_VBOX};

    $self->{_WINDOWTERMINAL} = Gtk3::Window->new();
    my $outer = _buildWindowContainer($self);
    if ($$self{_SPLIT_VPANE}) {
        $$self{_SPLIT_VPANE}->reparent($outer);
        if ($partner) {
            $partner->{_TABBED} = 0;
            # The partner's content lives in this window too now: its
            # dialogs must be parented to it, not to the old main window.
            $partner->{_PARENTWINDOW} = $$self{_WINDOWTERMINAL};
        }
    } else {
        # Reparent (never destroy) the terminal content so the running
        # session, its socket and its state survive the move.  This also
        # keeps embedded (RDP/VNC) terminals alive on re-attach: the old code
        # destroyed _VBOX here, which broke the return path and could kill
        # the embedded session when the window was destroyed.
        $$self{_GUI}{_VBOX}->reparent($outer);
    }

    $$self{_TABBED} = 0;

    $$self{_WINDOWTERMINAL}->set_title("$APPNAME (v$APPVERSION) : $$self{_TITLE}");
    $$self{_WINDOWTERMINAL}->set_icon_from_file($APPICON);
    $$self{_WINDOWTERMINAL}->set_size_request(200, 100);

    my $hsize = $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'use personal settings'} ? $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal window hsize'} : $$self{_CFG}{'defaults'}{'terminal windows hsize'};
    my $vsize = $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'use personal settings'} ? $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal window vsize'} : $$self{_CFG}{'defaults'}{'terminal windows vsize'};
    $$self{_WINDOWTERMINAL}->set_default_size(defined $explode ? ($$explode{'width'}, $$explode{'height'}) : ($hsize, $vsize));

    $$self{_WINDOWTERMINAL}->show();
    $$self{_WINDOWTERMINAL}->present();
    $self->{_PARENTWINDOW} = $$self{_WINDOWTERMINAL};

    # Capture window close
    $$self{_WINDOWTERMINAL}->signal_connect('delete_event' => sub {
        if (!$$self{_GUILOCKED}) {
            $self->stop(undef, 1);
        }
        return Gtk3::EVENT_STOP; # stop propagation
    });

    $self->_updateCFG();

    # Share the new window with the split partner (if still alive), so its
    # later dialog/close operations reference the window it actually lives in.
    $partner->{_WINDOWTERMINAL} = $$self{_WINDOWTERMINAL} if $partner;
    # The reparent above detaches the page from the notebook by itself with
    # current GTK; for the post-Unsplit wrapper the page can linger, so drop
    # it by its current index if it is still attached.  The old code reused a
    # stale page number here and could remove the wrong tab.
    my $attached = $tabs->page_num($page_widget);
    $tabs->remove_page($attached) if $attached >= 0;
    $$self{_POST_SPLIT} = 0;

    return 1;
}

sub _winToTab {
    my $self = shift;

    # Only meaningful for a windowed terminal; guard against re-entrant calls
    # (e.g. the Return-to-tab button clicked twice, or F11 racing the menu)
    # and against moves while the GUI is locked - lock() disables the tab
    # label and the terminal content, the window toolbar must not bypass it.
    return 0 if $$self{_GUILOCKED} || $$self{_TABBED} || !defined $$self{_WINDOWTERMINAL};

    my $tabs = $$self{_NOTEBOOK};

    # Append this GUI to a new TAB (with an associated label && event_box->image(close) button)
    $$self{_GUI}{_TABLBL} = Gtk3::HBox->new(0, 0);

    # Add connection method icon to tab if available
    my $connection_method = '';
    if (ref($$self{_CFG}{'environments'}) eq 'HASH' && $$self{_UUID}) {
        $connection_method = $$self{_CFG}{'environments'}{$$self{_UUID}}{'method'} // '';
    }
    if ($connection_method && $PACMain::FUNCS{_MAIN}) {
        my $method_icon = $PACMain::FUNCS{_MAIN}->_getConnectionTypeIcon($connection_method);
        if ($method_icon) {
            my $tab_icon = Gtk3::Image->new_from_pixbuf($method_icon);
            $$self{_GUI}{_TABLBL}->pack_start($tab_icon, 0, 0, 2);
        }
    }

    $$self{_GUI}{_TABLBL}{_EBLBL} = Gtk3::EventBox->new();
    # Safe pack with validation
    if ($$self{_GUI}{_TABLBL}{_EBLBL}->get_parent()) {
        $$self{_GUI}{_TABLBL}{_EBLBL}->get_parent()->remove($$self{_GUI}{_TABLBL}{_EBLBL});
    }
    $$self{_GUI}{_TABLBL}->pack_start($$self{_GUI}{_TABLBL}{_EBLBL}, 1, 1, 0);
    $$self{_GUI}{_TABLBL}{_LABEL} = Gtk3::Label->new($$self{_TITLE});
    $$self{_GUI}{_TABLBL}{_EBLBL}->add($$self{_GUI}{_TABLBL}{_LABEL});

    my $eblbl1 = Gtk3::EventBox->new();
    # Create a new image widget each time to avoid GTK widget parent conflicts  
    my $close_icon_wintotab = Gtk3::Image->new_from_icon_name('window-close-symbolic', 'menu');
    $eblbl1->add($close_icon_wintotab);
    $eblbl1->signal_connect('button_release_event' => sub {
        if ($_[1]->button != 1) {
            return 0;
        }
        $self->stop(undef, 1);
    });
    $$self{_GUI}{_TABLBL}->pack_start($eblbl1, 0, 1, 0);

    $$self{_GUI}{_TABLBL}{_EBLBL}->signal_connect('button_press_event' => sub {
        my ($widget, $event) = @_;

        if ($event->button eq 2) {
            $self->stop(undef, 1);
            return 1;
        }
        if ($event->button ne 3) {
            return 0;
        }

        $self->_tabMenu($event);
    });

    $$self{_GUI}{_TABLBL}->show_all();
    $self->{_PARENTWINDOW} = $$self{_NOTEBOOKWINDOW};

    $self->_setupTabDND();

    $tabs->show();

    if ($$self{_SPLIT_VPANE}) {
        $$self{_SPLIT_VPANE}->reparent($tabs);
        $tabs->set_tab_label($$self{_SPLIT_VPANE}, $$self{_GUI}{_TABLBL});
        $tabs->set_tab_reorderable($$self{_SPLIT_VPANE}, 1);
        # The split partner may already be gone (stopped with deep=0 or
        # removed by a script); fetch it through exists() so a stale _SPLIT
        # pointer cannot autovivify a ghost entry in %PACMain::RUNNING, and
        # never destroy() through an undefined window reference.
        my $partner = ($$self{_SPLIT} && exists $PACMain::RUNNING{$$self{_SPLIT}})
            ? $PACMain::RUNNING{$$self{_SPLIT}}{terminal} : undef;
        if ($partner) {
            $partner->{_TABBED} = 1;
            # Back in the notebook with us: its dialogs must not keep a
            # parent pointing at the shared window destroyed below.
            $partner->{_PARENTWINDOW} = $$self{_NOTEBOOKWINDOW};
            delete $partner->{_GUI}{_BTNRETURNTAB} if defined $partner->{_GUI};
            if (defined $partner->{_WINDOWTERMINAL}) {
                $partner->{_WINDOWTERMINAL}->destroy();
            }
            undef($partner->{_WINDOWTERMINAL});
            if (!$PACMain::RUNNING{$$self{_SPLIT}}{'is_shell'}) {
                $partner->_updateCFG();
            }
        }
        # Both halves share the same window object; clear our own reference
        # too so no dangling pointer to the destroyed window is left behind.
        undef($$self{_WINDOWTERMINAL});
    } else {
        $$self{_GUI}{_VBOX}->reparent($tabs);
        $tabs->set_tab_label($$self{_GUI}{_VBOX}, $$self{_GUI}{_TABLBL});
        $tabs->set_tab_reorderable($$self{_GUI}{_VBOX}, 1);
        $$self{_WINDOWTERMINAL}->destroy();
        undef($$self{_WINDOWTERMINAL});
    }

    # The Return-to-tab button died with the window; drop the stale reference
    # and reset the post-Unsplit marker so the next detach recomputes cleanly.
    delete $$self{_GUI}{_BTNRETURNTAB};
    $$self{_POST_SPLIT} = 0;

    $$self{_TABBED} = 1;
    $self->_updateCFG();

    $tabs->set_current_page(-1);
    if ($$self{EMBED}) {
        _safe_child_focus($$self{FOCUS});
    } else {
        $$self{FOCUS}->grab_focus();
    }

    return 1;
}

sub _tabMenu {
    my $self = shift;
    my $event = shift;

    my @vte_menu_items;

    # Show a popup with the opened tabs (if tabbed!!)
    my @submenu_goto;
    my %submenu_goto_labels;
    foreach my $uuid (keys %PACMain::RUNNING) {
        if (!defined $PACMain::RUNNING{$uuid}{terminal}{_SPLIT}) {
            next;
        }
        my $i = $$self{_NOTEBOOK}->page_num($PACMain::RUNNING{$uuid}{terminal}{_SPLIT} ? $PACMain::RUNNING{$uuid}{terminal}{_SPLIT_VPANE} : $PACMain::RUNNING{$uuid}{terminal}{_GUI}{_VBOX});
        if ($uuid eq $$self{_UUID} || $i < 0) {
            next;
        }
        # Remember the number of times we encountered the same label
        my $label = $PACMain::RUNNING{$uuid}{terminal}{_TITLE};
        if (!defined $submenu_goto_labels{$label}) {
            $submenu_goto_labels{$label} = 0;
        }
        $submenu_goto_labels{$label}++;

        # Add new entry into the list
        push(@submenu_goto,
            {
                label => $label,
                page_number => $i,
                code => sub {
                    $$self{_NOTEBOOK}->set_current_page($i);
                }
            }
        );
    }
    foreach my $submenu_goto_entry (@submenu_goto) {
        # If multiple tabs with the same name, add the page number to be able to identify them
        if ($submenu_goto_labels{$submenu_goto_entry->{label}} > 1) {
            $submenu_goto_entry->{label} .= ' (#' . $submenu_goto_entry->{page_number} . ')';
        }
    }
    @submenu_goto = sort {$$a{label} cmp $$b{label}} @submenu_goto;
    push(@vte_menu_items,
    {
        label => _t('Goto TAB'),
    stockicon => 'gtk-jump-to', logical_icon => 'jump_to',
        submenu => \@submenu_goto,
        sensitive => scalar(@submenu_goto)
    });

    # If PAC Script running, show a STOP script menuitem
    if ($$self{_SCRIPT_STATUS} ne 'STOP') {
        push(@vte_menu_items,
        {
            label => sprintf(_t("Stop script '%s'"), $$self{_SCRIPT_NAME}),
            stockicon => 'gtk-media-stop', logical_icon => 'media_stop',
            sensitive => 1,
            code => sub {
                $self->_disconnectTerminal();
            }
        });

        _wPopUpMenu(\@vte_menu_items, $event);
        return 1,
    }

    # Show a popup with the opened tabs (if tabbed!!)
    if (!$$self{EMBED}) {
        if ($$self{_TABBED}) {
            my @submenu_split_v;
            my @submenu_split_h;
            foreach my $uuid_tmp (keys %PACMain::RUNNING) {
                if (!defined $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT}) {
                    next;
                }
                my $i = $$self{_NOTEBOOK}->page_num($PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT} ? $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT_VPANE} : $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_VBOX});
                if ($uuid_tmp eq $$self{_UUID_TMP} || $PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE} eq 'Info ' || $i < 0) {
                    next;
                }
                if (($$self{_SPLIT} || $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT}) || (! $PACMain::RUNNING{$uuid_tmp}{terminal}{_TABBED})) {
                    next;
                }
                push(@submenu_split_v,
                {
                    label => "$i: $PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE}",
                    code => sub {
                        $self->_split($uuid_tmp);
                    }
                });
                push(@submenu_split_h,
                {
                    label => "$i: $PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE}",
                    code => sub {
                        $self->_split($uuid_tmp, 1);
                    }
                });
            }
            @submenu_split_v = sort {$$a{label} cmp $$b{label}} @submenu_split_v;
            @submenu_split_h = sort {$$a{label} cmp $$b{label}} @submenu_split_h;

            push(@vte_menu_items, {label => _t('Detach TAB to a new Window'), code => sub {
                _tabToWin($self);
                return 1;
            }});

            if ($$self{_SPLIT}) {
                push(@vte_menu_items,
                {
                    label => _t('Unsplit'),
                    stockicon => 'gtk-zoom-fit', logical_icon => 'zoom_fit',
                    code => sub {
                        $self->_unsplit();
                    }
                });
                push(@vte_menu_items,
                {
                    label => _t('Equally resize terminals'),
                    stockicon => 'gtk-zoom-fit', logical_icon => 'zoom_fit',
                    code => sub {
                        $self->_equalresize();
                    }
                });
            } else {
                push(@vte_menu_items,
                {
                    label => _t('Split'),
                    stockicon => 'gtk-zoom-fit', logical_icon => 'zoom_fit',
                    sensitive => scalar(@submenu_split_v) && scalar(@submenu_split_h),
                    submenu =>
                    [
                        {
                            label => _t('Vertically '),
                            stockicon => 'gtk-zoom-fit', logical_icon => 'zoom_fit',
                            submenu => \@submenu_split_v,
                            sensitive => scalar(@submenu_split_v)
                        },
                        {
                            label => _t('Horizontally'),
                            stockicon => 'gtk-zoom-fit', logical_icon => 'zoom_fit',
                            submenu => \@submenu_split_h,
                            sensitive => scalar(@submenu_split_h)
                        }
                    ]
                });
            }
            push(@vte_menu_items, {separator => 1});
        } else {
            push(@vte_menu_items, {label => _t('Attach Window to main TAB bar'), code => sub {
                _winToTab($self);
                return 1;
            }});
            push(@vte_menu_items, {separator => 1});
        }
    }

    # Prepare the "Add to Cluster" submenu...
    my @submenu_cluster;
    my %clusters;
    push(@submenu_cluster,
    {
        label => _t('New Cluster...'),
    stockicon => 'gtk-new', logical_icon => 'new',
        code => sub {
            my $cluster = _wEnterValue($$self{_PARENTWINDOW}, _t('Enter a name for the <b>New Cluster</b>'));
            if ((! defined $cluster) || ($cluster =~ /^\s*$/go)) {
                return 1;
            }
            $PACMain::FUNCS{_CLUSTER}->addToCluster($$self{_UUID_TMP}, $cluster);
        }
    });
    foreach my $uuid_tmp (keys %PACMain::RUNNING) {
        if (!defined $PACMain::RUNNING{$uuid_tmp}{terminal}{_CLUSTER} || $PACMain::RUNNING{$uuid_tmp}{terminal}{_CLUSTER} eq '') {
            next;
        }
        $clusters{$PACMain::RUNNING{$uuid_tmp}{terminal}{_CLUSTER}}{total}++;
        $clusters{$PACMain::RUNNING{$uuid_tmp}{terminal}{_CLUSTER}}{connections} .= "$PACMain::RUNNING{$uuid_tmp}{terminal}{_NAME}\n";
    }
    foreach my $cluster (sort {$a cmp $b} keys %clusters) {
        my $tmp = $cluster;
        push(@submenu_cluster,
        {
            label => sprintf(_t('%s (%d terminals connected)'), $cluster, $clusters{$cluster}{total}),
            tooltip => $clusters{$cluster}{connections},
            sensitive => $cluster ne $$self{_CLUSTER},
            code => sub {
                $PACMain::FUNCS{_CLUSTER}->addToCluster($$self{_UUID_TMP}, $tmp);
            }
        });
    }
    # Add to cluster / change to another cluster: the two shapes get their
    # own icons (N-2) -- a "change" action must not show a "plus" icon.
    if ($$self{_CLUSTER} eq '') {
        push(@vte_menu_items,
        {
            label => _t('Add to Cluster'),
            logical_icon => 'add', stockicon => 'gtk-add',
            sensitive => 1,
            submenu => \@submenu_cluster
        });
    } else {
        push(@vte_menu_items,
        {
            label => _t('Change to Cluster'),
            logical_icon => 'edit', stockicon => 'gtk-edit',
            sensitive => 1,
            submenu => \@submenu_cluster
        });
    }
    push(@vte_menu_items,
    {
        label => _t('Remove from Cluster'),
    stockicon => 'gtk-delete', logical_icon => 'delete',
        sensitive => $$self{_CLUSTER} ne '',
        code => sub {
            $PACMain::FUNCS{_CLUSTER}->delFromCluster($$self{_UUID_TMP}, $$self{_CLUSTER});
        }
    });
    push(@vte_menu_items,
    {
        label => _t('Cluster Admin...'),
    stockicon => 'gtk-justify-fill', logical_icon => 'cluster',
        sensitive => 1,
        code => sub {
            $PACMain::FUNCS{_CLUSTER}->show();
        }
    });
    push(@vte_menu_items, {separator => 1});

    push(@vte_menu_items, {label => _t('Find...'), logical_icon => 'find_action', stockicon => 'gtk-find', code => sub {
        $self->_wFindInTerminal();
        return 1;
    }});

    # Add save session log
    push(@vte_menu_items, {label => _t('Save session log...'), logical_icon => 'save', stockicon => 'gtk-save', code => sub {
        $self->_saveSessionLog();
    }});

    # Add edit session
    push(@vte_menu_items, {label => _t('Edit session...'), logical_icon => 'edit', stockicon => 'gtk-edit', sensitive => $$self{_UUID} ne '__PAC_SHELL__', code => sub {
        $PACMain::FUNCS{_EDIT}->show($$self{_UUID});
    }});

    # Add change temporary tab label
    push(@vte_menu_items, {label => _t('Temporary TAB Label change...'), logical_icon => 'edit', stockicon => 'gtk-edit', code => sub {
        # Prepare the input window
        my $new_label = _wEnterValue(
            $$self{_PARENTWINDOW},
            sprintf(_t("<b>Temporaly renaming label '%s'</b>"), __($$self{_TITLE})),
            _t('Enter the new temporal label:'),
            $$self{_TITLE}
        );

        if ((defined $new_label) && ($new_label !~ /^\s*$/go)) {
            $$self{_TITLE} = $new_label;
        }
        $self->_setTabColour();
    }});

    # Add a submenu with available connections
    push(@vte_menu_items, {separator => 1});
    push(@vte_menu_items, {label => _t('New connection'), logical_icon => 'connect', stockicon => 'gtk-connect', submenu => &_menuAvailableConnections($PACMain::FUNCS{_MAIN}{_GUI}{treeConnections}{data})});

    # Add a 'duplicate connection' button
    push(@vte_menu_items, {label => _t('Duplicate connection'), logical_icon => 'copy_action', stockicon => 'gtk-copy', sensitive => 1, code => sub {
        $PACMain::FUNCS{_MAIN}->_launchTerminals([[$$self{_UUID}]]);
    }});

    # Add close terminal
    push(@vte_menu_items, {separator => 1});
    # Add a 'disconnect' button to disconnect without closing the terminal
    push(@vte_menu_items, {label => _t('Disconnect session'), logical_icon => 'stop_action', stockicon => 'gtk-stop', sensitive => $$self{_PID}, code => sub {
        $self->_disconnectTerminal();
    }});
    push(@vte_menu_items, {label => _t('Restart session'), logical_icon => 'execute_action', stockicon => 'gtk-execute', sensitive => !$$self{CONNECTED} || !$$self{_PID}, code => sub {
        $self->start();
    }});
    push(@vte_menu_items, {label => _t('Close terminal'), logical_icon => 'close', stockicon => 'gtk-close', code => sub {
        $self->stop(undef, 1);
    }});
    push(@vte_menu_items, {label => _t('Close other terminals'), logical_icon => 'close', stockicon => 'gtk-close', code => sub {
        return $self->_closeOtherTerminals();
    }});
    push(@vte_menu_items, {label => _t('Close all terminals'), logical_icon => 'close', stockicon => 'gtk-close', code => sub {
        return $self->_closeAllTerminals();
    }});
    push(@vte_menu_items, {label => _t('Close terminals to the right'), logical_icon => 'close', stockicon => 'gtk-close', sensitive => ($self->_terminalsToRight ? 1 : 0), code => sub {
        return $self->_closeRightTerminals();
    }});

    _wPopUpMenu(\@vte_menu_items, $event);

    return 1;
}

sub _split {
    my $self = shift;
    my $uuid_tmp = shift;
    my $vertical = shift // '0';

    my $tabs = $self->{_NOTEBOOK};
    $$self{_SPLIT_VERTICAL} = $vertical;

    my $new_vpane = $vertical ? Gtk3::VPaned->new() : Gtk3::HPaned->new();

    $$self{_SPLIT_VPANE} = $new_vpane; # Assign new parent pane to both terminals
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT_VPANE} = $new_vpane; # Assign new parent pane to both terminals

    $$self{_GUI}{_VBOX}->reparent($new_vpane); # Move ME into new created PANE
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_VBOX}->reparent($new_vpane); # Move THE OTHER TERMINAL into new created PANE

    # Append this GUI to a new TAB (with an associated label && event_box->image(close) button)
    $$self{_GUI}{_TABLBL} = Gtk3::HBox->new(0, 0);

    # Add connection method icon to tab if available
    my $connection_method = $$self{_CFG}{'method'} // '';
    if ($connection_method && $PACMain::FUNCS{_MAIN}) {
        my $method_icon = $PACMain::FUNCS{_MAIN}->_getConnectionTypeIcon($connection_method);
        if ($method_icon) {
            my $tab_icon = Gtk3::Image->new_from_pixbuf($method_icon);
            $$self{_GUI}{_TABLBL}->pack_start($tab_icon, 0, 0, 2);
        }
    }

    $$self{_GUI}{_TABLBL}{_EBLBL} = Gtk3::EventBox->new();
    # Safe pack with validation
    if ($$self{_GUI}{_TABLBL}{_EBLBL}->get_parent()) {
        $$self{_GUI}{_TABLBL}{_EBLBL}->get_parent()->remove($$self{_GUI}{_TABLBL}{_EBLBL});
    }
    $$self{_GUI}{_TABLBL}->pack_start($$self{_GUI}{_TABLBL}{_EBLBL}, 1, 1, 0);
    $$self{_GUI}{_TABLBL}{_LABEL} = Gtk3::Label->new("$$self{_TITLE} + $PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE}");
    $$self{_GUI}{_TABLBL}{_EBLBL}->add($$self{_GUI}{_TABLBL}{_LABEL});

    my $eblbl1 = Gtk3::EventBox->new();
    # Create a new image widget each time to avoid GTK widget parent conflicts
    my $close_icon_split = Gtk3::Image->new_from_icon_name('window-close-symbolic', 'menu');
    $eblbl1->add($close_icon_split);
    $eblbl1->signal_connect('button_release_event' => sub {
        if ($_[1]->button != 1) {
            return 0;
        }
        $self->stop(undef, 1);
    });
    $$self{_GUI}{_TABLBL}->pack_start($eblbl1, 0, 1, 0);

    $$self{_GUI}{_TABLBL}{_EBLBL}->signal_connect('button_press_event' => sub {
        my ($widget, $event) = @_;
        if ($event->button eq 2) {$self->stop(undef, 1); return 1;}
        elsif ($event->button ne 3) {return 0;}
        $self->_tabMenu($event);
        return 1;
    });

    $$self{_GUI}{_TABLBL}->show_all();

    $tabs->append_page($new_vpane, $$self{_GUI}{_TABLBL});

    $tabs->show_all();
    $tabs->set_tab_reorderable($new_vpane, 1);
    $tabs->set_current_page(-1);

    $self->_setupTabDND($$self{_NOTEBOOK});

    $$self{_SPLIT} = $uuid_tmp;
    $$self{_POST_SPLIT} = 0;
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT} = $$self{_UUID_TMP};
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_POST_SPLIT} = 0;

    $self->_updateCFG();
    $self->_setTabColour();
    $PACMain::RUNNING{$uuid_tmp}{terminal}->_updateCFG();

    # Force redraw to have the correct split pane size
    Gtk3::main_iteration() while Gtk3::events_pending();

    # Equal size by default
    $self->_equalresize();

    # To always force keeping equal size
    if ($$self{_CFG}{'defaults'}{'force split tabs to 50%'}) {
        $$self{_SPLIT_VPANE}->signal_connect('size-allocate', sub {
            $self->_equalresize();
        });
    }

    return 1;
}

sub _equalresize {
    my $self = shift;

    my ($w, $h) = ($$self{_SPLIT_VPANE}->get_allocated_width(), $$self{_SPLIT_VPANE}->get_allocated_height());
    my $s = (($$self{_SPLIT_VERTICAL} ? $h : $w) / 2) - 7;

    # Set split position
    $$self{_SPLIT_VPANE}->set_position($s);

    # Force redraw
    Gtk3::main_iteration() while Gtk3::events_pending();

    return 1;
}

sub _unsplit {
    my $self = shift;

    my $uuid_tmp = $$self{_SPLIT};
    my $tabs = $$self{_NOTEBOOK};
    my $page = $$self{_NOTEBOOK}->page_num($$self{_SPLIT_VPANE});

    my $new_vbox_1 = Gtk3::VBox->new(0, 0);
    my $new_vbox_2 = Gtk3::VBox->new(0, 0);

    $$self{_GUI}{_VBOX}->reparent($new_vbox_1);
    $$self{_GUI}{_VBOX} = $new_vbox_1;
    $$self{_TABBED} = 1;
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_VBOX}->reparent($new_vbox_2);
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_VBOX} = $new_vbox_2;
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_TABBED} = 1;

    # Append this GUI to a new TAB (with an associated label && event_box->image(close) button)
    $$self{_GUI}{_TABLBL} = Gtk3::HBox->new(0, 0);

    $$self{_GUI}{_TABLBL}{_EBLBL} = Gtk3::EventBox->new();
    # Safe pack with validation
    if ($$self{_GUI}{_TABLBL}{_EBLBL}->get_parent()) {
        $$self{_GUI}{_TABLBL}{_EBLBL}->get_parent()->remove($$self{_GUI}{_TABLBL}{_EBLBL});
    }
    $$self{_GUI}{_TABLBL}->pack_start($$self{_GUI}{_TABLBL}{_EBLBL}, 1, 1, 0);
    $$self{_GUI}{_TABLBL}{_LABEL} = Gtk3::Label->new($$self{_TITLE});
    $$self{_GUI}{_TABLBL}{_EBLBL}->add($$self{_GUI}{_TABLBL}{_LABEL});

    my $eblbl1 = Gtk3::EventBox->new();
    # Create a new image widget each time to avoid GTK widget parent conflicts
    my $close_icon_merge = Gtk3::Image->new_from_icon_name('window-close-symbolic', 'menu');
    $eblbl1->add($close_icon_merge);
    $eblbl1->signal_connect('button_release_event' => sub {
        if ($_[1]->button != 1) {
            return 0;
        }
        $self->stop(undef, 1);
    });
    $$self{_GUI}{_TABLBL}->pack_start($eblbl1, 0, 1, 0);

    $$self{_GUI}{_TABLBL}{_EBLBL}->signal_connect('button_press_event' => sub {
        my ($widget, $event) = @_;

        if ($event->button eq 2) {
            $self->stop(undef, 1);
            return 1;
        } elsif ($event->button ne 3) {
            return 0;
        }

        $self->_tabMenu($event);
        return 1;
    });

    $$self{_GUI}{_TABLBL}->show_all();
    $tabs->append_page($new_vbox_1, $$self{_GUI}{_TABLBL});

    $tabs->show_all();
    $tabs->set_tab_reorderable($new_vbox_1, 1);

    $self->_setupTabDND();

    # Append this GUI to a new TAB (with an associated label && event_box->image(close) button)
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL} = Gtk3::HBox->new(0, 0);

    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}{_EBLBL} = Gtk3::EventBox->new();
    # Safe pack with validation
    if ($PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}{_EBLBL}->get_parent()) {
        $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}{_EBLBL}->get_parent()->remove($PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}{_EBLBL});
    }
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}->pack_start($PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}{_EBLBL}, 1, 1, 0);
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}{_LABEL} = Gtk3::Label->new($PACMain::RUNNING{$uuid_tmp}{terminal}{_TITLE});
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}{_EBLBL}->add($PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}{_LABEL});

    my $eblbl3 = Gtk3::EventBox->new();
    # Create a new image widget each time to avoid GTK widget parent conflicts
    my $close_icon_other = Gtk3::Image->new_from_icon_name('window-close-symbolic', 'menu');
    $eblbl3->add($close_icon_other);
    $eblbl3->signal_connect('button_release_event' => sub {
        if ($_[1]->button != 1) {
            return 0;
        }
        $PACMain::RUNNING{$uuid_tmp}{terminal}->stop(undef, 1);
    });
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}->pack_start($eblbl3, 0, 1, 0);

    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}{_EBLBL}->signal_connect('button_press_event' => sub {
        my ($widget, $event) = @_;

        if ($event->button eq 2) {
            $PACMain::RUNNING{$uuid_tmp}{terminal}->stop(undef, 1);
            return 1;
        } elsif ($event->button ne 3) {
            return 0;
        }

        $PACMain::RUNNING{$uuid_tmp}{terminal}->_tabMenu($event);
        return 1;
    });

    $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL}->show_all();
    $tabs->append_page($new_vbox_2, $PACMain::RUNNING{$uuid_tmp}{terminal}{_GUI}{_TABLBL});

    $tabs->show_all();
    $tabs->set_tab_reorderable($new_vbox_2, 1);

    $PACMain::RUNNING{$uuid_tmp}{terminal}->_setupTabDND();

    $$self{_SPLIT} = 0;
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT} = 0;
    $$self{_POST_SPLIT} = $new_vbox_1;
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_POST_SPLIT} = $new_vbox_1;

    $$self{_SPLIT_VPANE} = 0;
    $PACMain::RUNNING{$uuid_tmp}{terminal}{_SPLIT_VPANE} = 0;

    $$self{_NOTEBOOK}->remove_page($page);

    $tabs->set_current_page(-1);

    $self->_updateCFG();
    $PACMain::RUNNING{$uuid_tmp}{terminal}->_updateCFG();

    return 1;
}

sub _setupTabDND {
    my $self = shift;
    my $widget = shift // $$self{_GUI}{_VBOX};

    my @targets = (Gtk3::TargetEntry->new('AsbruX Tabbed', [], 0));
    $$self{_GUI}{_TABLBL}->drag_source_set('GDK_BUTTON1_MASK', \@targets, ['move']);
    $$self{_GUI}{_TABLBL}->signal_connect('drag_begin' => sub {
        # Does not work anymore on Gtk3
        #$_[1]->set_icon_pixbuf(_scale(_screenshot($widget), 128, 128, 1), 0, 0);
        my $i = $$self{_NOTEBOOK}->page_num($$self{_GUI}{_VBOX});
        $PACMain::FUNCS{_MAIN}{DND}{source_tab} = $$self{_NOTEBOOK}->get_nth_page($i);
    });
    $$self{_GUI}{_TABLBL}->signal_connect('drag_end' => sub {
        $PACMain::FUNCS{_MAIN}{DND} = undef;
        return 1;
    });
    $$self{_GUI}{_TABLBL}->signal_connect('drag_failed' => sub {
        if ($_[2] eq 'user-cancelled') {
            return 0;
        }
        $self->_tabToWin();
    });

    $$self{_GUI}{_TABLBL}->drag_dest_set('GTK_DEST_DEFAULT_ALL', \@targets, ['move']);
    $$self{_GUI}{_TABLBL}->signal_connect('drag_drop' => sub {
        my $i = $$self{_NOTEBOOK}->page_num($$self{_GUI}{_VBOX});
        $$self{_NOTEBOOK}->reorder_child($PACMain::FUNCS{_MAIN}{DND}{source_tab}, $i);
        $$self{_NOTEBOOK}->set_current_page($i);
    });

    return 1;
}

sub _saveSessionLog {
    my $self = shift;

    my $new_file = $$self{_LOGFILE};
    $new_file =~ s/.*\///go;

    my $dialog = Gtk3::FileChooserDialog->new(
        'Select file to save session log',
        undef,
        'select-folder'
    );
    # Replace deprecated stock dialog buttons with custom PACIcons buttons
    require PACIcons; my $btn_cancel = Gtk3::Button->new(); $btn_cancel->set_image(PACIcons::icon_image('cancel','gtk-cancel')); $btn_cancel->set_always_show_image(1); $btn_cancel->set_label(_t('Cancel')); my $btn_ok = Gtk3::Button->new(); $btn_ok->set_image(PACIcons::icon_image('ok','gtk-ok')); $btn_ok->set_always_show_image(1); $btn_ok->set_label(_t('OK')); $dialog->add_action_widget($btn_cancel,'cancel'); $dialog->add_action_widget($btn_ok,'ok');
    $dialog->set_action('GTK_FILE_CHOOSER_ACTION_SAVE');
    $dialog->set_do_overwrite_confirmation(1);
    $dialog->set_current_folder($ENV{'HOME'});
    $dialog->set_current_name($new_file);

    if ($dialog->run ne 'ok') {
        $dialog->destroy();
        return 1;
    }
    $new_file = $dialog->get_filename;
    $dialog->destroy();

    my $confirm = _wYesNoCancel($$self{_PARENTWINDOW}, _t('Do you want to remove escape sequences from the saved log?'));

    if ($confirm eq 'yes') {
        if (!open(F, "$$self{_LOGFILE}")) {
            _wMessage($$self{_PARENTWINDOW}, sprintf(_t("ERROR: Could not open file '%s' for reading!! (%s)"), $$self{_LOGFILE}, $!));
            return 1;
        }
        my @lines = <F>;
        close F;

        if (!open(F, ">$new_file")) {
            _wMessage($$self{_PARENTWINDOW}, sprintf(_t("ERROR: Could not open file '%s' for writting!! (%s)"), $new_file, $!));
            return 1;
        }
        print F _removeEscapeSeqs(join('', @lines));
        close F;
    } elsif ($confirm eq 'no') {
        # Copy temporal log file to selected path
        copy($$self{_LOGFILE}, $new_file);
    }

    return 1;
}

sub _execute {
    my $self = shift;
    my $where = shift;
    my $comm = shift;
    my $confirm = shift // 0;
    my $subst = shift // 1;
    my $chain = shift // 0;
    my $intro = shift // 1;

    # Ask for confirmation
    if (($confirm) && (!_wConfirm($$self{_WINDOWTERMINAL}, ($where ne 'remote' ? sprintf(_t("Execute <b>'%s'</b> LOCALLY"), $comm) : sprintf(_t("Execute <b>'%s'</b> REMOTELY"), $comm))))) {
        return 0;
    }

    my ($cmd, $data) = _subst($comm, $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP});
    if (!defined $cmd) {
        _wMessage($$self{_PARENTWINDOW}, sprintf(_t("Canceled '<b>%s</b>' execution of '<b>%s</b>'"), $where, $comm));
        return 0;
    }

    # Finally, execute 'remote' or 'local'
    if ($where eq 'remote') {
        # Save last executed command
        $$self{_EXEC}{CMD} = $cmd;
        $$self{_EXEC}{PIPE} = $$data{pipe};
        $$self{_EXEC}{PROMPT} = $$data{prompt};
        $$self{_EXEC}{FULL_CMD} = $comm;

        # Prevent "Remote Executions storms" (half a second between interruptions to spawned processes)
        my $time = join('.', gettimeofday());
        if (($time - $$self{_EXEC_LAST}) <= $EXEC_STORM_TIME) {
            _wMessage($$self{_PARENTWINDOW}, sprintf(_t('Please, wait at least <b>%s</b> seconds between Remote Commands Executions'), $EXEC_STORM_TIME), 1);
            return 0;
        }
        $$self{_EXEC_LAST} = $time;

        if (!kill('USR1', $$self{_PID})) {
            _wMessage($$self{_PARENTWINDOW}, sprintf(_t("ERROR: Could not signal process '%s'\nInconsistent state!\nPlease, restart PAC!!"), $$self{_PID}), 1);
            return 0;
        }
        my %tmp;
        $tmp{pipe} = defined $$data{pipe} ? 1 : 0;
        $tmp{tee} = $$data{tee} // 0;
        $tmp{prompt} = $$data{prompt};
        $tmp{ctrl} = $$data{ctrl};
        $tmp{intro} = $intro // 1;
        $tmp{cmd} = $cmd;
        nstore_fd(\%tmp, $$self{_SOCKET_CLIENT}) or die "ERROR:$!";
    } elsif ($where eq 'local') {
        # Execute locally without shell; split naïvely (commands are user-provided)
        # For complex commands, users should call a shell explicitly.
        my @argv = split(/\s+/, $cmd);
        PACUtils::run_cmd({ argv => \@argv, env => PACUtils::_external_env_hash() });
    }

    return 1;
}

sub _pipeExecOutput {
    my $self = shift;

    my $out = $$self{_EXEC}{RECEIVED};
    my $pipe = $$self{_EXEC}{PIPE};

    if (!defined $out or !defined $pipe) {
        return 1;
    }
    foreach my $cmd (@{$pipe}) {
        open(F, ">:utf8", $$self{_TMPPIPE});
        print F $out;
        close F;
        # Replace unsafe pipe with two-step processing
        my @argv = split(/\s+/, $cmd);
        my ($stdout, $stderr, $code) = PACUtils::run_cmd({ argv => ['cat', $$self{_TMPPIPE}], env => PACUtils::_external_env_hash() });
        if ($code == 0) {
            # Write to temp and process with command (simulate pipe)
            open(my $tf, '>:utf8', $$self{_TMPPIPE}); print $tf $stdout; close $tf;
            (my $o2, my $e2, my $c2) = PACUtils::run_cmd({ argv => \@argv, env => PACUtils::_external_env_hash() });
            $out = $o2 . ($e2 // '');
        } else {
            $out = $stdout . ($stderr // '');
        }
    }
    $$self{_EXEC}{OUT} = $out;
    $PACMain::FUNCS{_PIPE}->show();

    return 1;
}

sub _wPrePostExec {
    my $self = shift;
    my $when = shift;

    if (!((defined $$self{_CFG}{'environments'}{$$self{_UUID}}{$when} && scalar(@{$$self{_CFG}{'environments'}{$$self{_UUID}}{$when}})))) {
        return 1;
    }

    # Build window
    my %ppe = _ppeGUI($self);

    # Empty the connections tree
    @{$ppe{window}{gui}{treeview}{data}} = ();

    # Populate the local executions tree
    my $total = 0;
    my $total_noask = 0;
    my $total_ask = 0;
    foreach my $hash (@{$$self{_CFG}{'environments'}{$$self{_UUID}}{$when}}) {
        my $ask = $$hash{'ask'} || 0;
        my $default = $$hash{'default'} || 0;
        my $command = $$hash{'command'};
        if ($command eq '') {
            next;
        }

        $total_noask += ! $ask;
        $total_ask  += $ask;

        push(@{$ppe{window}{gui}{treeview}{data}}, [$default, $command]);
        ++$total;
    }
    if (!$total) {
        return 1;
    }

    # Change mouse cursor (to busy) in VTE window
    $$self{_GUI}{_VBOX}->get_window()->set_cursor(Gtk3::Gdk::Cursor->new('watch'));

    # Now, prepare the local executions window, show it, AND stop until something clicked
    $ppe{window}{data}->show_all();

    if (($total_noask) && ! $total_ask) {
        $ppe{window}{btnOk}->activate;
        return 1;
    }

    if ($when eq 'local before') {
        my $ok = $ppe{window}{data}->run;
    }

    return 1;

    sub _execLocalPPE {
        my $self = shift;
        my %ppe = %{shift()};

        # Get total # of commands checked to be executed (for the progress bar)
        my $t = 0;
        foreach my $line (@{$ppe{window}{gui}{treeview}{data}}) {
            my ($def, $cmd) = @{$line};
            $t += $def;
        }

        # Change mouse cursor (to busy)
        $ppe{window}{data}->get_window()->set_cursor(Gtk3::Gdk::Cursor->new('watch'));
        $ppe{window}{data}->set_sensitive(0);

        my $i = 0;
        foreach my $line (@{$ppe{window}{gui}{treeview}{data}}) {
            my ($def, $cmd) = @{$line};

            # Skip unchecked commands
            if (!$def) {
                next;
            }

            # Replace PAC variables with their corresponding values
            $cmd = _subst($cmd, $$self{_CFG}, $$self{_UUID}, $$self{_UUID_TMP});

            # Make some update to progress bar
            $ppe{window}{gui}{pb}->set_text(_t('Executing: ') . $cmd);
            $ppe{window}{gui}{pb}->set_fraction(++$i / $t);
            Gtk3::main_iteration while Gtk3::events_pending;

            # Launch the local command
            my @argv = split(/\s+/, $cmd);
            PACUtils::run_cmd({ argv => \@argv, env => PACUtils::_external_env_hash() });
        }

        # Change mouse cursor (to normal)
        $ppe{window}{data}->get_window()->set_cursor(Gtk3::Gdk::Cursor->new('left-ptr'));
        $ppe{window}{data}->set_sensitive(1);

        return 1;
    }

    sub _ppeGUI {
        my $self = shift;

        my %w;

        # Create the dialog window,
        $w{window}{data} = Gtk3::Dialog->new_with_buttons(
            $self->{_NAME} . " : $APPNAME : Local execution",
            $self->{_PARENTWINDOW},
            'modal',
        );
        # and setup some dialog properties.
        $w{window}{data}->set_default_response('ok');
        $w{window}{data}->set_icon_from_file($APPICON);
        $w{window}{data}->set_size_request(400, 300);
        $w{window}{data}->set_resizable(1);
        $w{window}{btnOk} = $w{window}{data}->add_button(_t('_Ok') , 1);
        $w{window}{btnCancel} = $w{window}{data}->add_button(_t('_Cancel') , 0);

        # Create frame
        $w{window}{gui}{frame} = Gtk3::Frame->new();
        $w{window}{data}->get_content_area->pack_start($w{window}{gui}{frame}, 1, 1, 0);
        $w{window}{gui}{frame}->set_label(_t('Select local command(s) to execute:'));
        $w{window}{gui}{frame}->set_border_width(5);

        # Create a GtkScrolledWindow,
        my $sct = Gtk3::ScrolledWindow->new();
        $w{window}{gui}{frame}->add($sct);

        $sct->set_shadow_type('none');
        $sct->set_policy('automatic', 'automatic');

        # Create treeview
        $w{window}{gui}{treeview} = Gtk3::SimpleList->new_from_treeview (
            Gtk3::TreeView->new(),
            _t(' EXECUTE?') => 'bool',
            _t(' LOCAL COMMAND') => 'text'
        );
        $sct->add($w{window}{gui}{treeview});

        # Create progress bar
        $w{window}{gui}{pb} = Gtk3::ProgressBar->new();
        $w{window}{data}->get_content_area->pack_start($w{window}{gui}{pb}, 0, 1, 5);

        $w{window}{data}->signal_connect('response' => sub {
            my ($me, $response) = @_;
            if ($response eq '1') {
                _execLocalPPE($self, \%w);
            }
            $w{window}{data}->destroy();
            if (defined $$self{_GUI}{_VBOX}) {
                # Change mouse pointer when pre exec, on post exec, the window might be gone already
                $$self{_GUI}{_VBOX}->get_window()->set_cursor(Gtk3::Gdk::Cursor->new('left-ptr'));
            }
            undef %w;
        });

        return %w;
    }

}

sub _wSelectChain {
    my $self = shift;
    my $drop_uuid = shift;

    # Build window
    my %ppe = _chainGUI($self, $drop_uuid);

    # Empty the connections tree
    @{$ppe{window}{gui}{treeview}{data}} = ();

    # Lazy-crypt (crypt review #3): the dialog lists the chain's expect
    # patterns and commands.  Hidden entries carry their send value as
    # ciphertext with a _crypt marker in the live cfg, so the dialog would
    # show ciphertext and _chain() would rebuild the payload from it.
    # Decrypt a copy for display only - the live configuration keeps its
    # lazy state.
    my $view_node = dclone($$self{_CFG}{'environments'}{$drop_uuid});
    PACCryptStore::decrypt_env({ environments => { $drop_uuid => $view_node } },
        $drop_uuid);

    # Populate the local executions tree
    my $total = 0;
    my $sfce = $$self{_CFG}{'defaults'}{'skip first chain expect'};
    foreach my $hash (@{ $view_node->{'expect'} }) {
        my $pattern = $$hash{'expect'}  // '';
        my $command = $$hash{'send'}  // '';
        my $hide = $$hash{'hidden'}  // 0;
        my $active = $$hash{'active'}  // 0;
        my $return = $$hash{'return'}  // 1;
        my $on_match = $$hash{'on_match'} // -1;
        my $on_fail = $$hash{'on_fail'}  // -1;
        my $time_out = $$hash{'time_out'} // -1;

        push(@{$ppe{window}{gui}{treeview}{data}},
        [
            $total,
            $active,
            $total ? $pattern : $sfce ? '<no-expect!>' : $pattern,
            $command,
            $return ? 'yes' : 'no',
            $on_match == -1 ? '' : ($on_match == -2 ? 'stop' : $on_match),
            $on_fail == -1 ? '' : ($on_fail == -2 ? 'stop' : $on_fail),
            $time_out == -1 ? '' : $time_out
        ]);
        ++$total;
    }
    if (!$total) {
        return 0;
    }

    if ($$self{_CFG}{'defaults'}{'confirm chains'}) {
        # Now, prepare the chains window, show it, AND stop until something clicked
        $ppe{window}{data}->show_all();
        _safe_child_focus($ppe{window}{data}->action_area);
        $ppe{window}{data}->signal_connect('response' => sub {
            my ($me, $response) = @_;
            $response eq 'ok' and _chain($self, $drop_uuid, \%ppe);
            $ppe{window}{data}->destroy();
            undef %ppe;
        });
        my $ok = $ppe{window}{data}->run;
    } else {
        _chain($self, $drop_uuid, \%ppe);
    }

    return 1;

    sub _chain
    {
        my $self = shift;
        my $drop_uuid = shift;
        my %ppe = %{shift()};

        # Prepare configuration to be chained with current connection
        my %new_cfg;
        $new_cfg{'defaults'} = dclone($$self{_CFG}{'defaults'});
        $new_cfg{'environments'}{$drop_uuid} = dclone($$self{_CFG}{'environments'}{$drop_uuid});
        $new_cfg{'tmp'} = dclone($$self{_CFG}{'tmp'});
        $new_cfg{'tmp'}{'set title'} = $ppe{window}{gui}{cbChangeTitle}->get_active;
        $new_cfg{'tmp'}{'title'} = $ppe{window}{gui}{entrytitle}->get_chars(0, -1);
        $new_cfg{'environments'}{$drop_uuid}{'expect'} = ();

        my $total = 0;
        my $sfce = $$self{_CFG}{'defaults'}{'skip first chain expect'};
        foreach my $line (@{$ppe{window}{gui}{treeview}{data}}) {
            my ($num, $active, $pattern, $command, $return, $on_match, $on_fail, $time_out) = @{$line};

            push(@{$new_cfg{'environments'}{$drop_uuid}{'expect'}}, {
                'expect' => $total ? $pattern : $sfce ? '' : $pattern,
                'send' => $command,
                'hidden' => 0,
                'active' => $active,
                'return' => $return eq '1',
                'on_match' => $on_match eq '' ? -1 : ($on_match eq 'stop' ? -2 : $on_match),
                'on_fail' => $on_fail  eq '' ? -1 : ($on_fail eq 'stop' ? -2 : $on_fail),
                'time_out' => $time_out ne '' ? $time_out : -1,
            });
            ++$total;
        }

        # Lazy-crypt (crypt review #3): %new_cfg is a private copy (built
        # with dclone() above), but it still carries the live cfg's
        # ciphertext secrets and _crypt markers - the defaults' sudo
        # password, the chained node's pass/passphrase and hidden variables.
        # asbru_conn consumes the payload verbatim (it neither decipheres
        # nor expects markers), so decrypt and strip the copy here - exactly
        # like the launch path does for its temporal config - and send the
        # plaintext copy over the socket; the live configuration is never
        # mutated.
        PACCryptStore::decrypt_all(\%new_cfg);
        PACCryptStore::strip(\%new_cfg);

        if ($ppe{window}{gui}{cbExecInCluster}->get_active) {
            foreach my $cluster_uuid (keys %PACMain::RUNNING) {
                if (! kill('HUP', $PACMain::RUNNING{$cluster_uuid}{terminal}{_PID})) {
                    _wMessage($$self{_PARENTWINDOW}, sprintf(_t("ERROR: Could not signal process '%s'\nInconsistent state!\nPlease, restart PAC!!"), $PACMain::RUNNING{$cluster_uuid}{terminal}{_PID}), 1);
                    return 0;
                }

                # Send the UUID to chain with
                $PACMain::RUNNING{$cluster_uuid}{terminal}{_SOCKET_CLIENT}->send("!!_PAC_CHAIN_[$drop_uuid]!!");
                # And send the configuration for that UUID
                nstore_fd(\%new_cfg, $PACMain::RUNNING{$cluster_uuid}{terminal}{_SOCKET_CLIENT}) or die "ERROR:$!";
            }
        } else {
            if (! kill('HUP', $$self{_PID})) {
                _wMessage($$self{_PARENTWINDOW}, sprintf(_t("ERROR: Could not signal process '%s'\nInconsistent state!\nPlease, restart PAC!!"), $$self{_PID}), 1);
                return 0;
            }

            # Send the UUID to chain with
            $$self{_SOCKET_CLIENT}->send("!!_PAC_CHAIN_[$drop_uuid]!!");
            # And send the configuration for that UUID
            nstore_fd(\%new_cfg, $$self{_SOCKET_CLIENT}) or die "ERROR:$!";
        }

        undef %new_cfg;

        return 1;
    }

    sub _chainGUI
    {
        my $self = shift;
        my $drop_uuid = shift;

        my $select_all = 0;

        my %w;

        # Create the dialog window,
        $w{window}{data} = Gtk3::Dialog->new_with_buttons(
            $self->{_NAME} . " : $APPNAME : Chain connections",
            $PACMain::FUNCS{_MAIN}{_GUI}{main},
            'modal'
        );
        require PACIcons;
        my $btn_cancel = Gtk3::Button->new();
        $btn_cancel->set_image(PACIcons::icon_image('cancel','gtk-cancel'));
        $btn_cancel->set_always_show_image(1);
        $btn_cancel->set_label(_t('Cancel'));
        my $btn_ok = Gtk3::Button->new();
        $btn_ok->set_image(PACIcons::icon_image('ok','gtk-ok'));
        $btn_ok->set_always_show_image(1);
        $btn_ok->set_label(_t('OK'));
        $w{window}{data}->add_action_widget($btn_cancel,'cancel');
        $w{window}{data}->add_action_widget($btn_ok,'ok');
        # and setup some dialog properties.
        $btn_ok->set_can_default(1);
        $w{window}{data}->set_default_response('ok');
        $w{window}{data}->set_position('center');
        $w{window}{data}->set_icon_from_file($APPICON);
        $w{window}{data}->set_size_request(600, 300);
        $w{window}{data}->set_resizable(1);

        # Create frame
        $w{window}{gui}{frame} = Gtk3::Frame->new();
        $w{window}{data}->get_content_area->pack_start($w{window}{gui}{frame}, 1, 1, 0);
        $w{window}{gui}{frame}->set_label(sprintf(_t(" Select 'expect/command' pairs from '%s' to be executed into '%s': "), $$self{_CFG}{'environments'}{$drop_uuid}{'name'}, $$self{_CFG}{'environments'}{$$self{_UUID}}{'name'}));
        $w{window}{gui}{frame}->set_border_width(5);

        # Create a GtkScrolledWindow,
        my $sct = Gtk3::ScrolledWindow->new();
        $w{window}{gui}{frame}->add($sct);

        $sct->set_shadow_type('none');
        $sct->set_policy('automatic', 'automatic');

        # Create treeview
        $w{window}{gui}{treeview} = Gtk3::SimpleList->new_from_treeview (
            Gtk3::TreeView->new(),
            ' # ' => 'int',
            _t(' ACTIVE ') => 'bool',
            _t(' PATTERN ') => 'text',
            _t(' COMMAND ') => 'text',
            _t(' RETURN ') => 'bool',
            _t(' ON MATCH ') => 'text',
            _t(' ON FAIL ') => 'text',
            _t(' TIME OUT ') => 'text'
        );
        $sct->add($w{window}{gui}{treeview});

        $w{window}{gui}{hboxtitle} = Gtk3::HBox->new(0, 0),
        $w{window}{data}->get_content_area->pack_start($w{window}{gui}{hboxtitle}, 0, 1, 0);

        $w{window}{gui}{btnSelectAll} = Gtk3::Button->new(_t("Select All/None"));
        $w{window}{gui}{hboxtitle}->pack_start($w{window}{gui}{btnSelectAll}, 0, 1, 5);
        $w{window}{gui}{btnSelectAll}->signal_connect('clicked' => sub {
            $$_[0] = $select_all foreach (@{$w{window}{gui}{treeview}{data}});
            $select_all = ! $select_all;
        });

        $w{window}{gui}{cbChangeTitle} = Gtk3::CheckButton->new_with_label(_t("Change TAB/Window title to: "));
        $w{window}{gui}{cbChangeTitle}->set_active(1);
        $w{window}{gui}{hboxtitle}->pack_start($w{window}{gui}{cbChangeTitle}, 0, 1, 0);

        $w{window}{gui}{entrytitle} = Gtk3::Entry->new();
        $w{window}{gui}{hboxtitle}->pack_start($w{window}{gui}{entrytitle}, 1, 1, 0);
        $w{window}{gui}{entrytitle}->set_text($$self{_CFG}{'environments'}{$drop_uuid}{'title'});

        $w{window}{gui}{cbExecInCluster} = Gtk3::CheckButton->new_with_label(_t('Send Chain to all connections in cluster') . ($$self{_CLUSTER} ne '' ? " '$$self{_CLUSTER}'" : ''));
        $w{window}{data}->get_content_area->pack_start($w{window}{gui}{cbExecInCluster}, 0, 1, 0);
        $w{window}{gui}{cbExecInCluster}->set_active(0);
        $w{window}{gui}{cbExecInCluster}->set_sensitive($$self{_CLUSTER} ne '');

        return %w;
    }

}

sub _updateCFG {
    my $self = shift;

    $$self{_NO_UPDATE_CFG} = 1;

    if (defined $$self{_GUI}{_MACROSBOX}) {
        $$self{_GUI}{_MACROSBOX}->hide;
        $$self{_GUI}{_MACROSBOX}->set_sensitive($$self{CONNECTED});
    }

    # Build ComboBoxes for macros
    if ($$self{_CFG}{'defaults'}{'show commands box'} == 1 && defined $$self{_GUI}{_MACROSBOX}) {
        $$self{_GUI}{_MACROSBOX}->show_all();
        # Empty every 'remote' and 'local' command
        $$self{_GUI}{_CBMACROSTERMINAL}->remove_all();
        $$self{_GUI}{_CBLOCALEXECTERMINAL}->remove_all();
        $$self{_GUI}{_BTNMACROSTERMINALEXEC}->set('can_focus', 0);
        $$self{_GUI}{_BTNLOCALTERMINALEXEC}->set('can_focus', 0);
        $$self{_GUI}{_BTNMACROSTERMINALEXEC}->set_sensitive($$self{CONNECTED});
        $$self{_GUI}{_CBMACROSTERMINAL}->set_sensitive($$self{CONNECTED});
        $$self{_GUI}{_BTNLOCALTERMINALEXEC}->set_sensitive(0);
        $$self{_GUI}{_CBLOCALEXECTERMINAL}->set_sensitive(0);

        ###################################################################
        # Populate the macros (remote executions) combobox
        foreach my $hash (sort {lc($$a{description}) cmp lc($$b{description})} @{$self->{_CFG}{'environments'}{$$self{_UUID}}{'macros'}}) {
            my $cmd = $$hash{txt};
            my $desc = $$hash{description} // '';
            my $confirm = $$hash{confirm};
            if ($cmd eq '') {
                next;
            }

            $$self{_GUI}{_BTNMACROSTERMINALEXEC}->set_sensitive(1);
            $$self{_GUI}{_CBMACROSTERMINAL}->set_sensitive(1);

            $$self{_GUI}{_CBMACROSTERMINAL}->append_text(($confirm ? _t('CONFIRM: ') : '') . ($desc ? $desc : $cmd));

            $$self{_GUI}{_MACROSCLUSTER}->show();
            $$self{_GUI}{_MACROSBOX}->show();
            $$self{_GUI}{_BTNMACROSTERMINALEXEC}->show_all();
            $$self{_GUI}{_CBMACROSTERMINAL}->show_all();
        }
        foreach my $hash (sort {lc($$a{description}) cmp lc($$b{description})} @{$self->{_CFG}{'defaults'}{'remote commands'}}) {
            my $cmd = ref($hash) ? $$hash{txt} : $hash;
            my $desc = ref($hash) ? $$hash{description} : $hash;
            my $confirm = ref($hash) ? $$hash{confirm} : 0;
            if ($cmd eq '') {
                next;
            }

            $$self{_GUI}{_BTNMACROSTERMINALEXEC}->set_sensitive(1);
            $$self{_GUI}{_CBMACROSTERMINAL}->set_sensitive(1);

            $$self{_GUI}{_MACROSCLUSTER}->show();
            $$self{_GUI}{_CBMACROSTERMINAL}->append_text(($confirm ? _t('CONFIRM: ') : '') . ($desc ? $desc : $cmd));
            $$self{_GUI}{_MACROSBOX}->show();
            $$self{_GUI}{_BTNMACROSTERMINALEXEC}->show_all();
            $$self{_GUI}{_CBMACROSTERMINAL}->show_all();
        }
        $$self{_GUI}{_CBMACROSTERMINAL}->set_active($$self{_BTNREMOTESEL} // 0);
        if ($$self{_SIGNALS}{_BTNMACROSTERMINALEXEC}) {
            $$self{_GUI}{_BTNMACROSTERMINALEXEC}->signal_handler_disconnect($$self{_SIGNALS}{_BTNMACROSTERMINALEXEC});
        }
        $$self{_SIGNALS}{_BTNMACROSTERMINALEXEC} = $$self{_GUI}{_BTNMACROSTERMINALEXEC}->signal_connect('clicked' => sub {
            my $active = $$self{_GUI}{_CBMACROSTERMINAL}->get_active;
            my $conn_cmds = scalar(@{$$self{_CFG}{'environments'}{$$self{_UUID}}{'macros'}});
            if ($$self{_GUI}{_CBMACROSTERMINAL}->get_active == -1) {
                return 1;
            }
            $$self{_BTNREMOTESEL} = $active;

            my $hash = $active >= $conn_cmds ? $$self{_CFG}{'defaults'}{'remote commands'}[$active - $conn_cmds] : $$self{_CFG}{'environments'}{$$self{_UUID}}{'macros'}[$active];
            my $cmd = $$hash{txt};
            my $desc = $$hash{description};
            my $confirm = $$hash{confirm};
            my $intro = $$hash{intro};

            my $ok = $self->_execute('remote', $cmd, $confirm, undef, undef, $intro);
            if (($ok)&&($$self{_GUI}{_MACROSCLUSTER}->get_active())) {
                $self->_clusterCommit(undef, $cmd . "\n", undef);
            }
            return 1;
        });
        ###################################################################

        ###################################################################
        # Populate the local executions combobox
        foreach my $hash (sort {lc($$a{description}) cmp lc($$b{description})} @{$self->{_CFG}{'environments'}{$$self{_UUID}}{'local connected'}}) {
            my $cmd = $$hash{txt};
            my $desc = $$hash{description} // '';
            my $confirm = $$hash{confirm};
            if ($cmd eq '') {
                next;
            }

            $$self{_GUI}{_BTNLOCALTERMINALEXEC}->set_sensitive(1);
            $$self{_GUI}{_CBLOCALEXECTERMINAL}->set_sensitive(1);

            $$self{_GUI}{_CBLOCALEXECTERMINAL}->append_text(($confirm ? _t('CONFIRM: ') : '') . ($desc ? $desc : $cmd));

            $$self{_GUI}{_MACROSBOX}->show();
            $$self{_GUI}{_BTNLOCALTERMINALEXEC}->show_all();
            $$self{_GUI}{_CBLOCALEXECTERMINAL}->show_all();
        }
        foreach my $hash (sort {lc($$a{description}) cmp lc($$b{description})} @{$self->{_CFG}{'defaults'}{'local commands'}}) {
            my $cmd = ref($hash) ? $$hash{txt} : $hash;
            my $desc = ref($hash) ? $$hash{description} : $hash;
            my $confirm = ref($hash) ? $$hash{confirm} : 0;
            if ($cmd eq '') {
                next;
            }

            $$self{_GUI}{_BTNLOCALTERMINALEXEC}->set_sensitive(1);
            $$self{_GUI}{_CBLOCALEXECTERMINAL}->set_sensitive(1);

            $$self{_GUI}{_CBLOCALEXECTERMINAL}->append_text(($confirm ? _t('CONFIRM: ') : '') . ($desc ? $desc : $cmd));
            $$self{_GUI}{_MACROSBOX}->show();
            $$self{_GUI}{_BTNLOCALTERMINALEXEC}->show_all();
            $$self{_GUI}{_CBLOCALEXECTERMINAL}->show_all();
        }
        $$self{_GUI}{_CBLOCALEXECTERMINAL}->set_active($$self{_BTNLOCALSEL} // 0);
        if ($$self{_SIGNALS}{_BTNLOCALTERMINALEXEC}) {
            $$self{_GUI}{_BTNLOCALTERMINALEXEC}->signal_handler_disconnect($$self{_SIGNALS}{_BTNLOCALTERMINALEXEC});
        }
        $$self{_SIGNALS}{_BTNLOCALTERMINALEXEC} = $$self{_GUI}{_BTNLOCALTERMINALEXEC}->signal_connect('clicked' => sub {
            my $active = $$self{_GUI}{_CBLOCALEXECTERMINAL}->get_active;
            my $conn_cmds = scalar(@{$$self{_CFG}{'environments'}{$$self{_UUID}}{'local connected'}});
            if ($active == -1) {
                return 1;
            }
            $$self{_BTNLOCALSEL} = $active;

            my $hash = $active >= $conn_cmds ? $$self{_CFG}{'defaults'}{'local commands'}[$active - $conn_cmds] : $$self{_CFG}{'environments'}{$$self{_UUID}}{'local connected'}[$active];
            my $cmd = $$hash{txt};
            my $desc = $$hash{description};
            my $confirm = $$hash{confirm};

            $self->_execute('local', $cmd, $confirm);
            return 1;
        });
        ###################################################################
    }
    # Build Buttons for macros
    elsif ($$self{_CFG}{'defaults'}{'show commands box'} == 2 && defined($$self{_GUI}{_MACROSBOX}))
    {
        my $isCluster = $$self{_CLUSTER} ? 1 : 0;
        my $wasMacroClusterActive = defined($$self{_GUI}{_MACROSCLUSTER}) ? $$self{_GUI}{_MACROSCLUSTER}->get_active() : $isCluster;

        my $updateMacroButton = sub  {
            my $str = 'Sending ' . ($$self{_GUI}{_MACROSCLUSTER}->get_active() ? 'CLUSTER' : 'THIS') . ':';
            $$self{_GUI}{_MACROSCLUSTER}->set_label($str);
        };

        $$self{_GUI}{_MACROSBOX}->set_sensitive($$self{CONNECTED});
        $$self{_GUI}{_MACROSBOX}->foreach(sub { $_[0]->destroy(); });
        $$self{_GUI}{_MACROSCLUSTER} = Gtk3::CheckButton->new();
        $$self{_GUI}{_MACROSCLUSTER}->set('can-focus', 0);
        $$self{_GUI}{_MACROSCLUSTER}->signal_connect('toggled', $updateMacroButton);
        $$self{_GUI}{_MACROSCLUSTER}->set_active($wasMacroClusterActive);
        &$updateMacroButton();
        $$self{_GUI}{_MACROSBOX}->pack_start($$self{_GUI}{_MACROSCLUSTER}, 0, 1, 0);

        ###################################################################
        # Populate the macros (remote executions) buttons box
        my $i = 0;
        foreach my $hash (sort {lc($$a{description}) cmp lc($$b{description})} @{$self->{_CFG}{'environments'}{$$self{_UUID}}{'macros'}}) {
            my $cmd = $$hash{txt};
            my $desc = $$hash{description} // '';
            my $confirm = $$hash{confirm};
            my $intro = $$hash{intro};
            if ($cmd eq '') {
                next;
            }

            $$self{_GUI}{"_BTNMACRO_$i"} = Gtk3::Button->new();
            $$self{_GUI}{"_BTNMACRO_$i"}->set('can-focus', 0);
            $$self{_GUI}{"_BTNMACRO_$i"}->set_tooltip_text($cmd);
            my $btn1 = Gtk3::Label->new($desc ? $desc : $cmd);
            $btn1->set_ellipsize('PANGO_ELLIPSIZE_END');
            $$self{_GUI}{"_BTNMACRO_$i"}->add($btn1);
            $$self{_GUI}{"_BTNMACRO_$i"}->set_size_request(60, 20);
            $$self{_GUI}{_MACROSBOX}->pack_start($$self{_GUI}{"_BTNMACRO_$i"}, 1, 1, 0);
            $$self{_GUI}{_MACROSBOX}->show_all();

            $$self{_GUI}{"_BTNMACRO_$i"}->signal_connect('clicked' => sub {
                my $ok = $self->_execute('remote', $cmd, $confirm, undef, undef, $intro);
                if ($ok && $$self{_GUI}{_MACROSCLUSTER}->get_active()) {
                    $self->_clusterCommit(undef, $cmd . "\n", undef);
                }
            });

            ++$i;
        }
        if ($$self{_CFG}{'defaults'}{'show global commands box'}) {
            foreach my $hash (sort {lc($$a{description}) cmp lc($$b{description})} @{$self->{_CFG}{'defaults'}{'remote commands'}}) {
                my $cmd = ref($hash) ? $$hash{txt} : $hash;
                my $desc = ref($hash) ? $$hash{description} : $hash;
                my $confirm = ref($hash) ? $$hash{confirm} : 0;
                my $intro = ref($hash) ? $$hash{intro} : 0;
                if ($cmd eq '') {
                    next;
                }

                $$self{_GUI}{"_BTNMACRO_GLOB_$i"} = Gtk3::Button->new();
                $$self{_GUI}{"_BTNMACRO_GLOB_$i"}->set('can-focus', 0);
                $$self{_GUI}{"_BTNMACRO_GLOB_$i"}->set_tooltip_text($cmd);

                my $btn2 = Gtk3::Label->new($desc ? $desc : $cmd);
                $btn2->set_ellipsize('PANGO_ELLIPSIZE_END');
                $$self{_GUI}{"_BTNMACRO_GLOB_$i"}->add($btn2);
                $$self{_GUI}{"_BTNMACRO_GLOB_$i"}->set_size_request(60, 20);
                $$self{_GUI}{_MACROSBOX}->pack_start($$self{_GUI}{"_BTNMACRO_GLOB_$i"}, 1, 1, 0);
                $$self{_GUI}{_MACROSBOX}->show_all();

                $$self{_GUI}{"_BTNMACRO_GLOB_$i"}->signal_connect('clicked' => sub {
                    my $ok = $self->_execute('remote', $cmd, $confirm, undef, undef, $intro);
                    if ($ok && $$self{_GUI}{_MACROSCLUSTER}->get_active()) {
                        $self->_clusterCommit(undef, $cmd . "\n", undef);
                    }
                });

                ++$i;
            }
        }
    }

    _setTabColour($self);

    my $colors = [Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color black'} // '#000000000000'),  # black
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color red'}), # red
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color green'}), # green
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color yellow'}), # yellow (=brown)
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color blue'}), # blue
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color magenta'}), # magenta
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color cyan'}), # cyan
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color white'}), # white (=light grey)
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color bright black'}), # light black (=dark grey)
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color bright red'}), # light red
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color bright green'}), # light green
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color bright yellow'}), # light yellow
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color bright blue'}), # light blue
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color bright magenta'}), # light magenta
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color bright cyan'}), # light cyan
        Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'color bright white'})
    ]; # light white
    # Update some VTE options
    if (($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'use personal settings'}) && (defined $$self{_GUI}{_VTE})) {
        $$self{_GUI}{_VTE}->set_colors(scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'text color'}), scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'back color'}), $colors);
        if ($$self{_CFG}{defaults}{'terminal support transparency'} && $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal transparency'} > 0) {
            _setTransparency($self, $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal transparency'}, $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'back color'});
        } else {
            $$self{_GUI}{_VTE}->set_color_background(scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'back color'}));
        }
        $$self{_GUI}{_VTE}->set_color_foreground(scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'text color'}));
        $$self{_GUI}{_VTE}->set_color_bold(scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'bold color like text'} ? $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'text color'} : $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'bold color'}));
        $$self{_GUI}{_VTE}->set_font(Pango::FontDescription::from_string($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal font'}));
        $$self{_GUI}{_VTE}->set_property('cursor-shape', $$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'cursor shape'});
        $$self{_GUI}{_VTE}->set_encoding($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal character encoding'} // 'UTF-8');
        $$self{_GUI}{_VTE}->set_backspace_binding($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal backspace'});
        $$self{_GUI}{_VTE}->set_word_char_exceptions($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'terminal select words'});
        $$self{_GUI}{_VTE}->set_audible_bell($$self{_CFG}{environments}{$$self{_UUID}}{'terminal options'}{'audible bell'});
    } elsif (defined $$self{_GUI}{_VTE}) {
        $$self{_GUI}{_VTE}->set_colors(scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'text color'}), scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'back color'}), $colors);
        if ($$self{_CFG}{defaults}{'terminal support transparency'} && $$self{_CFG}{defaults}{'terminal transparency'} > 0) {
            _setTransparency($self, $$self{_CFG}{defaults}{'terminal transparency'}, $$self{_CFG}{'defaults'}{'back color'});
        } else {
            $$self{_GUI}{_VTE}->set_color_background(scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'back color'}));
        }
        $$self{_GUI}{_VTE}->set_color_foreground(scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'text color'}));
        $$self{_GUI}{_VTE}->set_color_bold(scalar Gtk3::Gdk::RGBA::parse($$self{_CFG}{'defaults'}{'bold color like text'} ? $$self{_CFG}{'defaults'}{'text color'} : $$self{_CFG}{'defaults'}{'bold color'}));
        $$self{_GUI}{_VTE}->set_font(Pango::FontDescription::from_string($$self{_CFG}{'defaults'}{'terminal font'}));
        $$self{_GUI}{_VTE}->set_property('cursor-shape', $$self{_CFG}{'defaults'}{'cursor shape'});
        $$self{_GUI}{_VTE}->set_encoding($$self{_CFG}{'defaults'}{'terminal character encoding'} // 'UTF-8');
        $$self{_GUI}{_VTE}->set_backspace_binding($$self{_CFG}{'defaults'}{'terminal backspace'});
        $$self{_GUI}{_VTE}->set_word_char_exceptions($$self{_CFG}{'defaults'}{'word characters'});
        $$self{_GUI}{_VTE}->set_audible_bell($$self{_CFG}{'defaults'}{'audible bell'});
    }

    if ($$self{_FOCUSED} && $$self{FOCUS}) {
        _safe_child_focus($$self{FOCUS});
    }
    $$self{_NO_UPDATE_CFG} = 0;

    return 1;
}

sub _setTransparency {
    my $self = shift;
    my $transparency = shift;
    my $bgcolor = shift;
    my $alpha = 1 - $transparency;

    my $color = Gtk3::Gdk::RGBA::parse($bgcolor);
    if (!$color) {
        $color = Gtk3::Gdk::RGBA::parse("#000000");
    }
    $color->alpha($alpha);
    $$self{_GUI}{_VTE}->set_color_background($color);
}

sub _wFindInTerminal {
    my $self = shift;
    our $searching = 0;
    our $stop = 0;
    our %w;
    my $text;

    if (defined $w{window}) {
        # Load the contents of the textbuffer with the corresponding log file
        if (open(F, "<:utf8", $$self{_LOGFILE})) {
            @{$$self{_TEXT}} = <F>;
            $text = _removeEscapeSeqs(join('', @{$$self{_TEXT}}));
            close F;
        } else {
            $text = "ERROR: Could not open file '$$self{_LOGFILE}': $!";
        }
        $w{window}{buffer}->set_text($text // '');

        return $w{window}{data}->present();
    }

    # Create the 'windowFind' dialog window,
    $w{window}{data} = Gtk3::Window->new();

    $w{window}{data}->signal_connect('delete_event' => sub {
        $searching = 0;
        $stop = 0;
        $w{window}{data}->destroy();
        undef %w;
        return 1;
    });

    $w{window}{data}->signal_connect('key_press_event' => sub {
        my ($widget, $event) = @_;
        my $keyval = '' . ($event->keyval);
        if ($keyval != 65307) {
            return 0;
        }
        $w{window}{gui}{btnclose}->activate();
        return 1;
    });

    # and setup some dialog properties.
    $w{window}{data}->set_title("$$self{_TITLE} : $APPNAME : " . _t('Find in Terminal'));
    $w{window}{data}->set_position('center');
    $w{window}{data}->set_icon_from_file($APPICON);
    $w{window}{data}->set_default_size(600, 400);
    $w{window}{data}->maximize();
    $w{window}{data}->set_resizable(1);

    # Create an hbox
    $w{window}{gui}{hboxmain} = Gtk3::HPaned->new();
    $w{window}{data}->add($w{window}{gui}{hboxmain});

    # Create a vbox
    $w{window}{gui}{vbox} = Gtk3::VBox->new(0, 0);
    $w{window}{gui}{vbox}->set_size_request(300, 200);
    $w{window}{gui}{hboxmain}->pack1($w{window}{gui}{vbox}, 1, 0);

    # Create frame 1
    $w{window}{gui}{frame1} = Gtk3::Frame->new();
    $w{window}{gui}{vbox}->pack_start($w{window}{gui}{frame1}, 0, 1, 0);
    $w{window}{gui}{frame1}->set_label(_t(' Enter Regular Expression to look for: '));
    $w{window}{gui}{frame1}->set_border_width(5);

    $w{window}{gui}{hbox} = Gtk3::HBox->new(0, 0);
    $w{window}{gui}{frame1}->add($w{window}{gui}{hbox});
    $w{window}{gui}{hbox}->set_border_width(5);

    # Create 'find' image
    $w{window}{gui}{img} = PACIcons::icon_image('search','system-search');
    $w{window}{gui}{hbox}->pack_start($w{window}{gui}{img}, 0, 1, 5);

    # Create search entry
    $w{window}{gui}{entry} = Gtk3::Entry->new();
    $w{window}{gui}{hbox}->pack_start($w{window}{gui}{entry}, 1, 1, 0);
    $w{window}{gui}{entry}->set_activates_default(1);
    $w{window}{gui}{entry}->has_focus();

    # Create 'case sensitive search' checkbutton
    $w{window}{gui}{cbCaseSensitive} = Gtk3::CheckButton->new_with_label(_t('Case sensitive'));
    $w{window}{gui}{hbox}->pack_start($w{window}{gui}{cbCaseSensitive}, 0, 1, 0);
    $w{window}{gui}{cbCaseSensitive}->set_active(0);

    # Create "Search" button
    $w{window}{gui}{btnfind} = Gtk3::Button->new();
    $w{window}{gui}{btnfind}->set_image(PACIcons::icon_image('search','system-search'));
    $w{window}{gui}{btnfind}->set_always_show_image(1);
    $w{window}{gui}{hbox}->pack_start($w{window}{gui}{btnfind}, 0, 1, 0);
    $w{window}{gui}{btnfind}->signal_connect('clicked' => sub {
        if (!$searching) {
            $searching = 1;
            $self->_find;
            $searching = 0;
        } else {
            $stop = 1;
        }
    });
    $w{window}{gui}{btnfind}->set_can_default(1);
    eval {
        # Fix GTK critical error: ensure button can grab default before calling grab_default
        if ($w{window}{gui}{btnfind}->get_can_default()) {
            $w{window}{gui}{btnfind}->grab_default;
        }
    };

    # Create frame 2
    $w{window}{gui}{frame2} = Gtk3::Frame->new();
    $w{window}{gui}{vbox}->pack_start($w{window}{gui}{frame2}, 1, 1, 0);
    $w{window}{gui}{frame2}->set_label(_t(' Lines matching string: '));
    $w{window}{gui}{frame2}->set_border_width(5);

    # Create a GtkScrolledWindow,
    my $sctxt = Gtk3::ScrolledWindow->new();
    $w{window}{gui}{frame2}->add($sctxt);
    $sctxt->set_shadow_type('none');
    $sctxt->set_policy('automatic', 'automatic');
    $sctxt->set_border_width(5);

    # Create treefound
    $w{window}{gui}{treefound} = Gtk3::SimpleList->new_from_treeview (
        Gtk3::TreeView->new(),
        _t(' Line # ') => 'text',
        _t(' Line contents ') => 'text'
    );
    $w{window}{gui}{treefound}->set_headers_visible(1);
    $w{window}{gui}{treefound}->set_grid_lines('both');
    $w{window}{gui}{treefound}->get_selection->set_mode('multiple');

    $w{window}{gui}{treefound}->signal_connect('row_activated' => sub {
        my @index = $w{window}{gui}{treefound}->get_selected_indices;
        if (scalar(@index) != 1) {
            return;
        }
        my $id = pop(@index);
        $self->_showLine($w{window}{gui}{treefound}{data}[$id][0]);
        return 1;
   });

    # Put treefound into scrolled window
    $sctxt->add($w{window}{gui}{treefound});

    # Put a separator
    $w{window}{gui}{sep} = Gtk3::HSeparator->new();
    $w{window}{gui}{vbox}->pack_start($w{window}{gui}{sep}, 0, 1, 5);

    # Put a hbox to add copy/close buttons
    $w{window}{gui}{hbtnbox} = Gtk3::HBox->new();
    $w{window}{gui}{vbox}->pack_start($w{window}{gui}{hbtnbox}, 0, 1, 0);
    $w{window}{gui}{hbtnbox}->set_border_width(5);

    # Put a button to copy selected rows to clipboard
    $w{window}{gui}{btnCopy} = Gtk3::Button->new();
    $w{window}{gui}{btnCopy}->set_image(PACIcons::icon_image('copy','edit-copy'));
    $w{window}{gui}{btnCopy}->set_always_show_image(1);
    $w{window}{gui}{hbtnbox}->pack_start($w{window}{gui}{btnCopy}, 1, 1, 0);
    $w{window}{gui}{btnCopy}->signal_connect('clicked' => sub {
        $$self{_GUI}{_VTE}->get_clipboard(Gtk3::Gdk::Atom::intern_static_string('CLIPBOARD'))->set_text (
            join(
            "\n",
            map $w{window}{gui}{treefound}{data}[$_][1],
            $w{window}{gui}{treefound}->get_selected_indices
        )),
    });

    # Put a 'close' button
    $w{window}{gui}{btnclose} = Gtk3::Button->new();
    $w{window}{gui}{btnclose}->set_image(PACIcons::icon_image('close','window-close'));
    $w{window}{gui}{btnclose}->set_always_show_image(1);
    $w{window}{gui}{hbtnbox}->pack_start($w{window}{gui}{btnclose}, 0, 1, 0);
    $w{window}{gui}{btnclose}->signal_connect('clicked' => sub {
        $w{window}{data}->destroy();
        undef %w;
        return 1;
    });

    # Create frame 3
    $w{window}{gui}{frame3} = Gtk3::Frame->new();
    $w{window}{gui}{frame3}->set_size_request(200, 200);
    $w{window}{gui}{hboxmain}->pack2($w{window}{gui}{frame3}, 1, 0);
    $w{window}{gui}{frame3}->set_label(_t(' Contents of current log: '));
    $w{window}{gui}{frame3}->set_border_width(5);

    $w{window}{gui}{scroll} = Gtk3::ScrolledWindow->new();
    $w{window}{gui}{frame3}->add($w{window}{gui}{scroll});
    $w{window}{gui}{scroll}->set_policy('automatic', 'automatic');
    $w{window}{gui}{scroll}->set_border_width(5);

    if ($SOURCEVIEW) {
        $w{window}{buffer} = Gtk3::SourceView2::Buffer->new(undef);
        $w{window}{gui}{text} = Gtk3::SourceView2::View->new_with_buffer($w{window}{buffer});
        $w{window}{gui}{text} ->set_show_line_numbers(1);
        $w{window}{gui}{text} ->set_highlight_current_line(1);
    } else {
        $w{window}{buffer} = Gtk3::TextBuffer->new();
        $w{window}{gui}{text} = Gtk3::TextView->new_with_buffer($w{window}{buffer});
    }

    $w{window}{gui}{text}->set_editable(0);
    $w{window}{gui}{text}->modify_font(Pango::FontDescription::from_string('monospace'));
    $w{window}{gui}{scroll}->add($w{window}{gui}{text});

    $w{window}{data}->show_all();
    $w{window}{gui}{hboxmain}->set_position(($w{window}{data}->get_size) / 2);

    # Load the contents of the textbuffer with the corresponding log file
    if (open(F, "<:utf8", $$self{_LOGFILE})) {
        @{$$self{_TEXT}} = <F>;
        $text = _removeEscapeSeqs(join('', @{$$self{_TEXT}}));
        close F;
    } else {
        $text = "ERROR: Could not open file '$$self{_LOGFILE}': $!";
    }
    $w{window}{buffer}->set_text($text);

    sub _showLine {
        my $self = shift;
        my $line = shift;

        --$line;

        my $siter = $w{window}{buffer}->get_iter_at_line($line);
        my $eiter = $w{window}{buffer}->get_iter_at_line($line);
        $eiter->forward_to_line_end;
        $w{window}{buffer}->select_range($siter, $eiter);
        $w{window}{gui}{text}->scroll_to_iter($siter, 0, 1, 0, 0.5);

        return 1;
    }

    sub _find {
        my $self = shift;

        my $val = $w{window}{gui}{entry}->get_chars(0, -1);

        $w{window}{gui}{vbox}->get_window()->set_cursor(Gtk3::Gdk::Cursor->new('watch'));
        $w{window}{gui}{hbtnbox}->set_sensitive(0);
        $w{window}{gui}{frame2}->set_label(_t(' PLEASE, WAIT. SEARCHING... '));
        $w{window}{gui}{btnfind}->set_label(_t('STOP SEARCH'));
    $w{window}{gui}{btnfind}->set_image(PACIcons::icon_image('close','window-close'));

        # Empty previous found lines
        @{$w{window}{gui}{'treefound'}{data}} = ();

        Gtk3::main_iteration while Gtk3::events_pending;

        my %found;
        my $i = 0;
        my $l = 0;
        my $regexp = $w{window}{gui}{cbCaseSensitive}->get_active() ? qr/(?m)$val/ : qr/$val/im;
        foreach my $line (@{$$self{_TEXT}}) {
            ++$l;
            if ($stop) {
                last;
            }
            if (++$i >= 1000) {
                $i = 0;
                $w{window}{gui}{frame2}->set_label(sprintf(_t(" PLEASE, WAIT. Searching... (%d lines matching '%s' so far in %d processed lines) "), scalar(keys %found), $val, $l));
                Gtk3::main_iteration;
            }
            chomp $line;
            if ($line !~ /$regexp/) {
                next;
            }
            $found{$l} = _removeEscapeSeqs($line);
        }

        if ($stop) {
            # Update label text to announce that search was stopped
            $w{window}{gui}{frame2}->set_label(sprintf(_t(" SEARCH WAS STOPPED WITH %d LINES MATCHING '%s' SO FAR!! "), scalar(keys %found), $val));
            Gtk3::main_iteration;
            $stop = 0;
        } else {
            # Update label text with number of matches found
            $w{window}{gui}{frame2}->set_label(sprintf(_t(" PLEASE, WAIT. Updating... (%d lines matching '%s') "), scalar(keys %found), $val));
            Gtk3::main_iteration while Gtk3::events_pending;
            # Update tree with the list of found lines
            foreach my $line_num (sort {$a <=> $b} keys %found) {
                push(@{$w{window}{gui}{treefound}{data}}, [$line_num, $found{$line_num}]);
            }
        }

        $w{window}{gui}{vbox}->get_window()->set_cursor(Gtk3::Gdk::Cursor->new('left-ptr'));
        $w{window}{gui}{hbtnbox}->set_sensitive(1);
        $w{window}{gui}{frame2}->set_label(sprintf(_t(" %d lines matching '%s': "), scalar(keys %found), $val));
        $w{window}{gui}{btnfind}->set_label(_t('Find'));
    $w{window}{gui}{btnfind}->set_image(PACIcons::icon_image('search','system-search'));

        $w{window}{gui}{entry}->has_focus();
        $w{window}{gui}{entry}->grab_focus();

        return 1;
    }

    return 1;
}

sub _checkSendKeystrokes {
    my $self = shift;
    my $data = shift // '';

    if (! defined $$self{_KEYS_RECEIVE}{cmd}) {
        delete $$self{_KEYS_RECEIVE};
        return $data;
    }

    my $prev_data = $data;
    $data = "CONNECTED: Sending keystrokes for FULL Duplication ($$self{_KEYS_RECEIVE}{sleep} seconds interval)...";

    my $keys = $$self{_KEYS_RECEIVE};
    my $accum = 0;
    my $i = 0;
    $$self{_PULSE} = 0;

    if (! defined $$self{_GUI}{pb}) {
        $$self{_GUI}{pb} = Gtk3::ProgressBar->new();
        $$self{_GUI}{bottombox}->pack_start($$self{_GUI}{pb}, 0, 1, 0);
        $$self{_GUI}{pb}->show();
    }

    foreach my $cmd (@{$$keys{cmd}}) {
        my $j = $i++;
        Glib::Timeout->add_seconds($accum += ($$keys{sleep}), sub {
            if (!defined $$self{_GUI}{pb}) {
                return 0;
            }

            $$self{_GUI}{pb}->set_fraction($j / ($#{$$keys{cmd}} || $#{$$keys{cmd}} + 1));
            _vteFeedChild($$self{_GUI}{_VTE}, $cmd . "\n");
            if ($j < $#{$$keys{cmd}}) {
                return 0; # Continue, unless finish reached
            }

            $$self{_GUI}{pb}->destroy();
            $$self{_GUI}{pb} = undef;
            delete $$self{_KEYS_RECEIVE};
            $data = $prev_data;
            $$self{_LAST_STATUS} = $data;
            $self->_updateCFG();
            $self->_updateStatus();

            return 0; # Finish
        });
    }

    return $data;
}

sub _disconnectTerminal {
    my $self = shift;

    if ($self->{CONNECTED} && $$self{_PID}) {
        # Hide the embed window to avoid unexpected updates or crashes when killing the underlying process
        if ($$self{_GUI}{_SOCKET} && $$self{_GUI}{_SOCKET}->get_plug_window()) {
            $self->_showEmbedMessages();
        }
        return kill(15, $$self{_PID});
    }

    return 0;
}

sub _disconnectAndRestartTerminal {
    my $self = shift;

    if ($self->_disconnectTerminal()) {
        # If successfully killed, restart
        Glib::Timeout->add_seconds(1, sub {
            $self->start();
            return 0;
        });
    }
}

sub _closeOtherTerminals {
    my $self = shift;
    my @list = keys %PACMain::RUNNING;

    if (!(scalar(@list) > 1 && _wConfirm($$self{_PARENTWINDOW}, _t("Are you sure you want to close <b>other</b> terminals?")))) {
        return 1;
    }
    foreach my $uuid (@list) {
        if (ref($PACMain::RUNNING{$uuid}{'terminal'}) =~ /^PACTerminal|PACShell$/go) {
            if ($self != $PACMain::RUNNING{$uuid}{'terminal'}) {
                $PACMain::RUNNING{$uuid}{'terminal'}->stop('force', 'deep');
            }
        }
    }
    return 1;
}

sub _closeAllTerminals {
    my $self = shift;
    my @list = keys %PACMain::RUNNING;

    if (!(scalar(@list) && _wConfirm($$self{_PARENTWINDOW}, _t("Are you sure you want to close <b>all</b> terminals?")))) {
        return 1;
    }
    foreach my $uuid (@list) {
        if (ref($PACMain::RUNNING{$uuid}{'terminal'}) =~ /^PACTerminal|PACShell$/go) {
            $PACMain::RUNNING{$uuid}{'terminal'}->stop('force', 'deep');
        }
    }
    return 1;
}

sub _terminalsToRight {
    my $self = shift;
    my $tabs = $$self{_NOTEBOOK};
    return () unless defined $tabs;

    # Page of the clicked terminal; a split pair shares a single page (_SPLIT_VPANE).
    my $my_widget = $$self{_SPLIT} ? $$self{_GUI}{_SPLIT_VPANE} : $$self{_GUI}{_VBOX};
    return () unless ref($my_widget);
    my $my_page = $tabs->page_num($my_widget);
    return () if ($my_page // -1) < 0;

    my @right;
    foreach my $uuid (keys %PACMain::RUNNING) {
        my $terminal = $PACMain::RUNNING{$uuid}{'terminal'};
        next unless ref($terminal) =~ /^PACTerminal|PACShell$/go;
        next unless $terminal->{_TABBED};
        next unless ref($terminal->{_NOTEBOOK}) && $terminal->{_NOTEBOOK} eq $$self{_NOTEBOOK};
        next unless ref($terminal->{_GUI});
        my $widget = $terminal->{_SPLIT} ? $terminal->{_GUI}{_SPLIT_VPANE} : $terminal->{_GUI}{_VBOX};
        next unless ref($widget);
        my $page = $tabs->page_num($widget);
        next if ($page // -1) < 0;
        push(@right, $uuid) if $page > $my_page;
    }
    return @right;
}

sub _closeRightTerminals {
    my $self = shift;
    my @list = $self->_terminalsToRight;

    if (!(scalar(@list) && _wConfirm($$self{_PARENTWINDOW}, _t("Are you sure you want to close <b>all</b> terminals to the right?")))) {
        return 1;
    }
    # Work on a snapshot: stop() removes the UUID from %PACMain::RUNNING (and
    # with a split pair, both halves), so re-check each record before closing.
    foreach my $uuid (@list) {
        if (ref($PACMain::RUNNING{$uuid}{'terminal'}) =~ /^PACTerminal|PACShell$/go) {
            $PACMain::RUNNING{$uuid}{'terminal'}->stop('force', 'deep');
        }
    }
    return 1;
}

sub _hasOtherTerminals {
    my $self = shift;
    my $list_count = keys %PACMain::RUNNING;

    return $list_count > 1;
}

sub _closeDisconnectedTerminals {
    my $self = shift;
    my @list = keys %PACMain::RUNNING;

    foreach my $uuid (@list) {
        if (defined $PACMain::RUNNING{$uuid}{'terminal'}{_LAST_STATUS} && $PACMain::RUNNING{$uuid}{'terminal'}{_LAST_STATUS} eq 'DISCONNECTED') {
            $PACMain::RUNNING{$uuid}{'terminal'}->stop('force', 'deep');
        }
    }
    return 1;
}

sub _hasDisconnectedTerminals {
    my $self = shift;
    my @list = keys %PACMain::RUNNING;

    foreach my $uuid (@list) {
        if (! defined $PACMain::RUNNING{$uuid}{'terminal'}{_LAST_STATUS} || ($PACMain::RUNNING{$uuid}{'terminal'}{_LAST_STATUS} eq 'DISCONNECTED')) {
            return 1;
        }
    }
    return 0;
}

sub _showInfoTab {
    my $self = shift;

    $PACMain::FUNCS{_MAIN}{_GUI}{nb}->set_current_page(0);
}

sub _hideEmbedMessages {
    my $self = shift;

    if (!$$self{_GUI}{_VTE}) {
        # Too late, probably ; message window does not exist anymore
        return;
    }

    # Hide messages and show the embed window
    $$self{_GUI}{_VTE}->hide();
    $$self{_GUI}{_SOCKET_PARENT_WINDOW}->show_all();
    if ($$self{FOCUS}) {
        _safe_child_focus($$self{FOCUS});
    }
    $$self{_GUI}{_BTNFOCUS}->set_sensitive(1);
    # Only enable while connected: after a disconnect the embed window can
    # still be re-shown via the messages button, but key injection must
    # stay disabled (there is no session left to send to).
    $$self{_GUI}{_BTNSENDKEYS}->set_sensitive($$self{CONNECTED} ? 1 : 0) if defined $$self{_GUI}{_BTNSENDKEYS};

    # Next time we click on the button, it will be to hide messages
    $$self{_GUI}{_BTNLOG}->set_label(_t('Show _messages'));
}

sub _showEmbedMessages {
    my $self = shift;

    if (!$$self{_GUI}{_VTE}) {
        # Too late, probably ; message window does not exist anymore
        return;
    }

    # Show messages and hide the embed window
    $$self{_GUI}{_SOCKET_PARENT_WINDOW}->hide();
    $$self{_GUI}{_VTE}->show();
    $$self{_GUI}{_VTE}->grab_focus();
    $$self{_GUI}{_BTNFOCUS}->set_sensitive(0);
    $$self{_GUI}{_BTNSENDKEYS}->set_sensitive(0) if defined $$self{_GUI}{_BTNSENDKEYS};

    # Next time we click on the button, it will be to hide messages
    $$self{_GUI}{_BTNLOG}->set_label(_t('Hide _messages'));
}

# --- Embedded RDP key injection ---------------------------------------------
#
# The "Send key combinations" button (next to "Set _keyboard focus") offers
# CTRL+ALT+DEL and clipboard-text injection for embedded RDP sessions. The
# clipboard redirection channel is often blocked by policy on the remote
# host, so text has to be typed as keystrokes instead.
#
# Injection goes through xdotool's XTEST support (never XSendEvent, which
# applications may ignore) and is aimed at the RDP client window:
#   1. primary: walk the /proc children of the asbru_conn process to find
#      the xfreerdp/rdesktop PID, then focus its visible window with
#      'xdotool windowfocus --sync' and confirm the focus stuck - a
#      just-closed modal dialog can hand it back asynchronously - with up
#      to three re-assertions inside a bounded deadline;
#   2. secondary: when the window cannot be focused (unusual WM state),
#      proceed only if the X focus already belongs to a window owned by
#      the RDP client process (verified via _NET_WM_PID).
# When no safe target can be established the injection is refused: XTEST
# would type into whatever window holds the focus, which may be an
# unrelated application (potentially leaking clipboard content there).
# Clipboard text is typed in chunks and the focus is re-verified before
# every chunk, so a focus change during a long typing run cannot leak the
# remainder of the clipboard into another application either.
#
# The two auto-layout submenu items ("as key presses (EN/RU on remote PC)")
# additionally switch the REMOTE
# keyboard layout (Left Alt+Shift - a toggle with no programmatic readback)
# at script boundaries, so mixed Cyrillic+Latin text types correctly, and
# borrow the other layout for a cluster of characters the active layout's
# table lacks (# $ @ ... inside a Cyrillic run, the Cyrillic letters and the
# No-sign inside an EN run), switching back afterwards.  The remote's layout
# at the end is the one of the last typed cluster (the borrowed one when the
# text ends there).  The keys go out as EXPLICIT X keycodes ('xdotool key' +
# the char=>keycode tables in PACUtils), NOT as 'xdotool type': the latter
# resolves characters through the LOCAL keymap, which on a US-only layout
# cannot type Cyrillic at all (every Cyrillic keysym resolves to keycode 0).
# The remote renders each key position with ITS active layout.  The remote's
# current layout cannot be detected, so the user states it by picking the
# menu item that matches the remote layout right now; the choice is used for
# one run only and never persisted (see _sendRdpAutoLayoutClipboardText).

# Locale for the xdotool child: UTF-8 LC_CTYPE is required so that 'type'
# can decode multi-byte clipboard text. Fall back to the app-wide child
# locale when the user's current one is not UTF-8.
sub _xdotoolEnv {
    my $cur = $ENV{LC_ALL} || $ENV{LC_CTYPE} || $ENV{LANG} || '';
    return {} if $cur =~ /utf[-_]?8/i;
    return { LC_ALL => $ENV{ASBRU_CHILD_LANG} // 'C.UTF-8' };
}

# Descendant PIDs of a process via /proc/<pid>/task/<tid>/children,
# depth-limited. Returns a flat list.
sub _procDescendants {
    my ($pid, $depth) = @_;
    $depth //= 0;
    return () if $depth > 6;
    my @pids;
    if (open(my $fh, '<', "/proc/$pid/task/$pid/children")) {
        my $line = <$fh>;
        close($fh);
        foreach my $tok (defined $line ? split(/\s+/, $line) : ()) {
            next unless $tok =~ /\A\d+\z/;
            push(@pids, $tok, _procDescendants($tok, $depth + 1));
        }
    } elsif ($depth == 0 && $ENV{ASBRU_DEBUG}) {
        # CONFIG_PROC_CHILDREN is kernel >= 3.5; without it the RDP client
        # cannot be located and key injection is refused.
        print STDERR "WARN: cannot read /proc/$pid/task/$pid/children: $!\n";
    }
    return @pids;
}

# Find the PID of the embedded RDP client (xfreerdp/rdesktop) among the
# descendants of the asbru_conn process. The client is a grandchild
# (asbru_conn -> sh wrapper -> sh cmdfile -> client), so walk the tree.
sub _findRdpClientPid {
    my ($self, $root) = @_;
    return undef unless defined $root && $root =~ /\A\d+\z/;
    foreach my $pid (_procDescendants($root)) {
        my $comm = '';
        if (open(my $fh, '<', "/proc/$pid/comm")) {
            $comm = <$fh>;
            close($fh);
            $comm //= '';
            chomp $comm;
        }
        return $pid if $comm =~ /\A(xfreerdp\d*|rdesktop)\z/i;
    }
    return undef;
}

# Focus the embedded RDP client window so that XTEST key events reach it.
# Returns the RDP client PID when the focus was placed on a window owned by
# that process and verified to stay there (a just-closed modal dialog can
# hand the focus back asynchronously), or when it already holds the focus;
# undef when no safe target could be established - the caller then shows an
# error and does NOT inject, because XTEST would type into whatever window
# holds the focus, which may be an unrelated application.
sub _focusRdpTarget {
    my ($self, $xdotool) = @_;

    my $pid = $self->_findRdpClientPid($$self{_PID});
    my $found_window = 0;    # a visible client window was located (error wording)
    if (!defined $pid) {
        print STDERR "WARN: no embedded RDP client process found among the descendants of $$self{_PID}\n" if $ENV{ASBRU_DEBUG};
    } else {
        # The whole path runs on the GUI thread and is bounded by a ~10 s
        # deadline (run_cmd adds a short kill grace after a timeout): every
        # xdotool call below is capped at the time left, so a wedged X
        # server cannot stretch it indefinitely.
        my $deadline = Time::HiRes::time() + 10;

        # Primary: find the client's visible window(s) by PID and focus them.
        my ($out, $s_err, $s_code) = PACUtils::run_cmd({
            argv    => [$xdotool, 'search', '--onlyvisible', '--pid', $pid],
            env     => _xdotoolEnv(),
            timeout => 5,
        });
        if ($s_code != 0) {
            print STDERR "WARN: xdotool search failed for pid $pid (code $s_code): $s_err\n" if $ENV{ASBRU_DEBUG};
        } else {
            # xdotool prints one XID per line; the client may own more than
            # one visible window, so try each until one takes the focus.
            # 'windowfocus --sync' returning 0 does NOT mean the focus stays
            # there: a modal dialog that was just closed hands the focus
            # back to its parent asynchronously (the WM processes the
            # dialog's UnmapNotify after our code continued), which can
            # steal the focus right after --sync returned.  So verify with
            # XGetInputFocus (_rdpFocusOnClient) and re-assert up to three
            # times before falling through to the secondary check.
            my @xids = $out =~ /^\s*(\d+)\s*$/mg;
            $found_window = 1 if @xids;
            for my $attempt (1 .. 3) {
                foreach my $xid (@xids) {
                    my $remaining = $deadline - Time::HiRes::time();
                    last if $remaining <= 0;
                    # Cap this call at the time left in the budget (never 0,
                    # which would mean "unlimited" to run_cmd).
                    my $to = ($remaining < 5) ? (($remaining < 1) ? 1 : int($remaining)) : 5;
                    my (undef, $f_err, $f_code) = PACUtils::run_cmd({
                        argv    => [$xdotool, 'windowfocus', '--sync', $xid],
                        env     => _xdotoolEnv(),
                        timeout => $to,
                    });
                    if ($f_code == 124) {
                        # Timed out.  Either the X server is wedged or this
                        # window vanished/was minimised since the search;
                        # either way skip THIS window - the deadline bounds
                        # the loop and a sibling window may still focus.
                        print STDERR "WARN: xdotool windowfocus timed out for window $xid\n" if $ENV{ASBRU_DEBUG};
                        next;
                    }
                    if ($f_code != 0) {
                        print STDERR "WARN: xdotool windowfocus failed for window $xid (code $f_code): $f_err\n" if $ENV{ASBRU_DEBUG};
                        next;
                    }
                    # Small grace period so the focus settles before we
                    # verify it and before XTEST fires.
                    usleep(150000);
                    next if Time::HiRes::time() >= $deadline;
                    if (_rdpFocusOnClient($xdotool, $pid, $deadline)) {
                        print STDERR "INFO: focused embedded RDP window $xid (pid $pid)\n" if $ENV{ASBRU_DEBUG};
                        return $pid;
                    }
                    print STDERR "WARN: focus on window $xid did not stick (attempt $attempt of 3)\n" if $ENV{ASBRU_DEBUG};
                }
                last if Time::HiRes::time() >= $deadline;
            }
        }

        # Secondary: the window could not be focused (unusual WM state,
        # minimized window, ...). Proceed only when the X focus already
        # belongs to a window owned by the RDP client process, so the
        # injection cannot land in another application.  Skipped once the
        # deadline has passed: verifying would overshoot the bound, and
        # refusing the injection is always the safe outcome.
        if (Time::HiRes::time() < $deadline && _rdpFocusOnClient($xdotool, $pid, $deadline)) {
            print STDERR "INFO: embedded RDP client (pid $pid) already holds the focus\n" if $ENV{ASBRU_DEBUG};
            return $pid;
        }
        print STDERR "WARN: could not focus the embedded RDP window (pid $pid); refusing to inject blind\n" if $ENV{ASBRU_DEBUG};
    }

    # «could not be focused» vs «could not find»: the window was located
    # but the focus would not stay (fighting WM, just-closed modal dialog)
    # is a different problem from no window at all, and the remedies
    # differ.
    _wMessage($$self{_PARENTWINDOW},
        $found_window
            ? _t('ERROR: The embedded RDP window could not be focused')
            : _t('ERROR: Could not find the embedded RDP window'),
        1, 0, 'w-error');
    return undef;
}

# 1 when the raw X input focus (XGetInputFocus) is on a window owned by
# the given process (verified via the _NET_WM_PID property); 0 otherwise.
# Confirms that XTEST injection reaches the RDP client and not another
# application. The '-f' matters: without it 'getwindowfocus' walks up
# from the focused window to the nearest WM-managed ancestor ("sane"
# mode), and an embedded RDP window is reparented into the GtkSocket
# before it is mapped, so it is never WM-managed and has no WM_STATE -
# the walk would land on the Asbru toplevel and the check would always
# fail (or, worse, match the wrong process).
# Optional $deadline: each probe is capped at the time left, so a wedged
# X server cannot stretch the caller's bounded path; once the deadline
# has passed there is nothing left to verify, so this reports "not on the
# client" and the caller refuses the injection - the safe outcome.
sub _rdpFocusOnClient {
    my ($xdotool, $pid, $deadline) = @_;

    # Timeout for the next probe: never 0 (run_cmd reads 0 as "unlimited"),
    # undef when the deadline left no budget at all.
    my $probe_timeout = sub {
        return 5 unless defined $deadline;
        my $remaining = $deadline - Time::HiRes::time();
        return undef if $remaining <= 0;
        return ($remaining < 5) ? (($remaining < 1) ? 1 : int($remaining)) : 5;
    };

    my $to = $probe_timeout->();
    return 0 unless defined $to;
    my ($fwin, undef, $g_code) = PACUtils::run_cmd({
        argv    => [$xdotool, 'getwindowfocus', '-f'],
        env     => _xdotoolEnv(),
        timeout => $to,
    });
    my ($fwin_id) = (defined $fwin ? $fwin : '') =~ /\A\s*(\d+)/;
    return 0 unless $g_code == 0 && defined $fwin_id;

    $to = $probe_timeout->();
    return 0 unless defined $to;
    my ($fpid, undef, $p_code) = PACUtils::run_cmd({
        argv    => [$xdotool, 'getwindowpid', $fwin_id],
        env     => _xdotoolEnv(),
        timeout => $to,
    });
    my ($focus_pid) = (defined $fpid ? $fpid : '') =~ /\A\s*(\d+)/;
    return ($p_code == 0 && defined $focus_pid && $focus_pid == $pid) ? 1 : 0;
}

# Current CLIPBOARD selection as text ('' when unavailable).
sub _clipboardText {
    my $text = '';
    eval {
        my $clipboard = Gtk3::Clipboard::get(Gtk3::Gdk::Atom::intern('CLIPBOARD', 0));
        $text = $clipboard->wait_for_text() if defined $clipboard;
    };
    if ($@ && $ENV{ASBRU_DEBUG}) {
        print STDERR "WARN: clipboard read failed: $@\n";
    }
    return $text // '';
}

# Popup menu of the "Send key combinations" button.
sub _sendKeysMenu {
    my ($self, $event) = @_;

    my @menu_items = (
        { label => _t('Send CTRL+ALT+DEL'), logical_icon => 'input-keyboard', stockicon => 'gtk-execute', code => sub {
            $self->_deferSendKeys(sub { $self->_sendRdpKeyCombo() });
        } },
        # Clipboard text: one submenu with the three typing variants.  The
        # plain item types with 'xdotool type' through the LOCAL keymap, so it
        # only comes out right when the local and remote layouts agree; the two
        # auto-layout items state the remote's layout right now (EN / RU) and
        # switch it as needed - see the block comment above.
        { label => _t('Send text from clipboard'), logical_icon => 'edit-paste', stockicon => 'gtk-paste', submenu => [
            { label => _t('as key presses'), logical_icon => 'edit-paste', stockicon => 'gtk-paste', code => sub {
                $self->_deferSendKeys(sub { $self->_sendRdpClipboardText() });
            } },
            { label => _t('as key presses (EN on remote PC)'), logical_icon => 'edit-paste', stockicon => 'gtk-paste', code => sub {
                $self->_deferSendKeys(sub { $self->_sendRdpAutoLayoutClipboardText('latin') });
            } },
            { label => _t('as key presses (RU on remote PC)'), logical_icon => 'edit-paste', stockicon => 'gtk-paste', code => sub {
                $self->_deferSendKeys(sub { $self->_sendRdpAutoLayoutClipboardText('cyrillic') });
            } },
        ] },
    );

    _wPopUpMenu(\@menu_items, $event);
    return 1;
}

# Run a key-injection action once the popup menu is gone. The menu holds a
# keyboard grab while it is open, so XTEST events fired synchronously from
# the menu activation callback could land in the menu instead of the RDP
# window; the short Glib timeout lets the menu tear down first. The pending
# flag keeps a second activation from queueing a concurrent injection.
sub _deferSendKeys {
    my ($self, $action) = @_;
    return 0 if $$self{_SENDKEYS_PENDING};
    $$self{_SENDKEYS_PENDING} = 1;
    my $tid = Glib::Timeout->add(150, sub {
        # Skip when the terminal was disconnected or closed meanwhile;
        # _GUI is undef once the terminal has been torn down.
        my $gui = $$self{_GUI};
        unless (defined $gui && $$self{CONNECTED}) {
            $$self{_SENDKEYS_PENDING} = 0;
            return 0;
        }
        my $btn = $gui->{_BTNSENDKEYS};
        # Keep the pending flag set for the whole action, not just until it
        # starts: the send-keys actions focus the RDP window and then type,
        # which takes much longer than the menu-teardown delay.  Reset it even
        # if the action dies, or the button would stay dead for this terminal.
        my $ok = eval { $action->() if defined $btn && $btn->get_sensitive(); 1 };
        if (!$ok) {
            print STDERR "ERROR: send-keys action died: $@\n";
        }
        $$self{_SENDKEYS_PENDING} = 0;
        return 0;
    });
    if (!$tid) {
        # Timeout could not be scheduled; do not leave the flag stuck.
        $$self{_SENDKEYS_PENDING} = 0;
    }
    return $tid ? 1 : 0;
}

# Send CTRL+ALT+DEL to the embedded RDP session (remote security screen /
# task manager) through xdotool XTEST.
sub _sendRdpKeyCombo {
    my $self = shift;

    my $xdotool = PACUtils::which_cached('xdotool');
    if (!$xdotool) {
        _wMessage($$self{_PARENTWINDOW}, _t('ERROR: Failed to send keys: xdotool is not installed'), 1, 0, 'w-error');
        return 0;
    }
    my $pid = $self->_focusRdpTarget($xdotool);
    return 0 unless defined $pid;
    # Re-verify right before sending: the focus could have moved away
    # during the focus/settle delay, and XTEST would then type into
    # whatever window holds the focus.
    unless (_rdpFocusOnClient($xdotool, $pid)) {
        print STDERR "WARN: embedded RDP client (pid $pid) lost the focus before the key combination was sent\n" if $ENV{ASBRU_DEBUG};
        _wMessage($$self{_PARENTWINDOW}, _t('ERROR: Failed to send the key combination to the embedded RDP session'), 1, 0, 'w-error');
        return 0;
    }

    my ($out, $err, $code) = PACUtils::run_cmd({
        argv    => [$xdotool, 'key', '--clearmodifiers', 'ctrl+alt+Delete'],
        env     => _xdotoolEnv(),
        timeout => 10,
    });
    if ($code != 0) {
        print STDERR "WARN: xdotool key failed (code $code): $err\n" if $ENV{ASBRU_DEBUG};
        _wMessage($$self{_PARENTWINDOW}, _t('ERROR: Failed to send the key combination to the embedded RDP session'), 1, 0, 'w-error');
        return 0;
    }
    return 1;
}

# Type the clipboard text into the embedded RDP session as keystrokes
# (clipboard redirection is usually blocked on the remote host).
sub _sendRdpClipboardText {
    my $self = shift;

    my $xdotool = PACUtils::which_cached('xdotool');
    if (!$xdotool) {
        _wMessage($$self{_PARENTWINDOW}, _t('ERROR: Failed to send keys: xdotool is not installed'), 1, 0, 'w-error');
        return 0;
    }
    my $text = $self->_clipboardText();
    if ($text eq '') {
        _wMessage($$self{_PARENTWINDOW}, _t('Clipboard is empty'), 1, 0, 'w-info');
        return 0;
    }
    my $pid = $self->_focusRdpTarget($xdotool);
    return 0 unless defined $pid;

    # xdotool 'type' decodes its stdin with the child locale (UTF-8). GTK
    # hands back either raw UTF-8 bytes or a decoded string depending on the
    # binding, so normalise idempotently (same pattern as
    # PACUtils::encode_terminal_text) instead of encoding unconditionally.
    my $bytes = $text;
    utf8::encode($bytes) if utf8::is_utf8($bytes);

    return $self->_typeRdpTextChunks($xdotool, $pid, $bytes,
        { deadline => Time::HiRes::time() + 120, typed => 0 });
}

# The stop messages shared by the RDP clipboard typing helpers.  They say
# precisely whether anything reached the remote yet: $budget->{typed} marks
# that at least one chunk completed; $interrupted marks a chunk killed
# mid-way, which may be partly typed even when no chunk completed.  Both
# return the translated string for _wMessage.
sub _rdpStopMsgFocus {
    my ($budget) = @_;
    return $budget->{typed}
        ? _t('Stopped sending the clipboard text: the embedded RDP session lost focus; part of it may have been typed')
        : _t('Stopped sending the clipboard text: the embedded RDP session lost focus');
}

sub _rdpStopMsgTimeout {
    my ($budget, $interrupted) = @_;
    return ($budget->{typed} || $interrupted)
        ? _t('Timed out sending the clipboard text; part of it may have been typed')
        : _t('Timed out sending the clipboard text');
}

# Type $bytes (UTF-8 encoded) into the embedded RDP session as keystrokes, in
# chunks, re-verifying the focus before every chunk.  Shared by the plain
# clipboard-text sender (_sendRdpClipboardText) and the auto-layout
# sender (_sendRdpAutoLayoutClipboardText).
#
# $budget is a hash ref { deadline => epoch seconds, typed => 0|1 } advanced in
# place, so one overall time budget can span several calls (the auto-layout
# path types run by run under a single 120 s deadline) and the "nothing typed
# yet vs part typed" message selection stays accurate.
#
# Returns 1 when everything was typed, 0 when it stopped early - the user has
# already been told why via _wMessage in that case.
sub _typeRdpTextChunks {
    my ($self, $xdotool, $pid, $bytes, $budget) = @_;

    # Type in chunks and re-verify the focus before every chunk: a focus
    # change during a long typing run (Alt+Tab, notification, lock screen)
    # would otherwise leak the rest of the clipboard - possibly passwords -
    # into whatever window grabbed the focus.  $RDP_TEXT_CHUNK_BYTES bytes
    # at $RDP_KEY_DELAY_MS per keystroke is a few seconds per chunk.
    my @chunks;
    my $len = length($bytes);
    my $off = 0;
    while ($off < $len) {
        my $end = $off + $RDP_TEXT_CHUNK_BYTES;
        if ($end < $len) {
            # Never cut a multi-byte UTF-8 character in half: back up
            # while the byte at $end is a continuation byte (0x80..0xBF),
            # i.e. $end lands inside a character. Each chunk is a separate
            # 'xdotool type' process and would reject an incomplete
            # trailing sequence.
            while ($end > $off && (ord(substr($bytes, $end, 1)) & 0xC0) == 0x80) {
                $end--;
            }
            # Degenerate safety net (invalid UTF-8): keep making progress.
            $end = $off + $RDP_TEXT_CHUNK_BYTES if $end <= $off;
        }
        push(@chunks, substr($bytes, $off, $end - $off));
        $off = $end;
    }
    my $partial = 0;
    my $interrupted = 0;    # a chunk was killed mid-way; it may be partly typed
    foreach my $chunk (@chunks) {
        my $remaining = $budget->{deadline} - Time::HiRes::time();
        if ($remaining <= 0) {
            $partial = 1;
            last;
        }

        unless (_rdpFocusOnClient($xdotool, $pid)) {
            print STDERR "WARN: embedded RDP client (pid $pid) lost the focus during clipboard typing; stopping\n" if $ENV{ASBRU_DEBUG};
            # On the first chunk nothing was typed yet; say so precisely -
            # whether a partial password reached the remote session matters.
            _wMessage($$self{_PARENTWINDOW}, _rdpStopMsgFocus($budget), 1, 0, 'w-warning');
            return 0;
        }

        # The focus check itself may have taken time (up to two probes
        # with 5 s timeouts); recompute the remaining budget before
        # sizing the chunk timeout.
        $remaining = $budget->{deadline} - Time::HiRes::time();

        # Per-chunk timeout: 5 s of startup slack plus $RDP_TIMEOUT_PER_KEY
        # per byte, never beyond the global budget (and never 0, which
        # run_cmd reads as "unlimited").
        my $timeout = 5 + int(length($chunk) * $RDP_TIMEOUT_PER_KEY);
        if ($timeout > $remaining) {
            $timeout = int($remaining);
            if ($timeout < 1) {
                $partial = 1;
                last;
            }
        }
        my (undef, $err, $code) = PACUtils::run_cmd({
            argv    => [$xdotool, 'type', '--clearmodifiers', '--delay', $RDP_KEY_DELAY_MS, '--file', '-'],
            env     => _xdotoolEnv(),
            stdin   => $chunk,
            timeout => $timeout,
        });
        if ($code == 124) {
            # The timeout fired: part of the chunk may already have been typed.
            $partial = 1;
            $interrupted = 1;
            last;
        }
        if ($code != 0) {
            print STDERR "WARN: xdotool type failed (code $code): $err\n" if $ENV{ASBRU_DEBUG};
            _wMessage($$self{_PARENTWINDOW}, _t('ERROR: Failed to send the clipboard text to the embedded RDP session'), 1, 0, 'w-error');
            return 0;
        }
        $budget->{typed} = 1;
    }

    if ($partial) {
        # The budget ran out or a chunk timeout fired.  Say precisely whether
        # anything reached the remote: a killed chunk may be partly typed even
        # when no chunk completed, but when the budget simply ran out before
        # the first chunk nothing was typed.
        _wMessage($$self{_PARENTWINDOW}, _rdpStopMsgTimeout($budget, $interrupted), 1, 0, 'w-warning');
        return 0;
    }
    return 1;
}

# Type one run's DECODED text into the embedded RDP session as explicit X
# keycodes ('xdotool key' + the static char=>keycode tables in PACUtils), so
# the LOCAL keyboard layout is irrelevant: only the REMOTE layout matters,
# and _sendRdpAutoLayoutClipboardText drives it with Alt+Shift toggles.
# This is what makes Cyrillic typeable at all on a US-only local keymap,
# where 'xdotool type' resolves every Cyrillic keysym to keycode 0.
#
# $layout is 'cyrillic' or 'latin' - the remote layout the planner chose for
# this segment (the run's home layout, or the borrowed other one for a
# cluster its table lacks).  The helper itself knows nothing about borrowing:
# what still reaches the undef branch below is only a character absent from
# BOTH tables (emoji, Greek/CJK, Cyrillic letters outside RU ЙЦУКЕН, ...).
# Such characters are skipped and counted, never guessed; the caller reports
# the total at the end.
#
# Chunks of at most 200 keys per invocation, with the same 12 ms pacing,
# focus re-verification and budget rules as _typeRdpTextChunks.
#
# Returns (1|0, $skipped_count): 0 ends the whole invocation - the user has
# already been told why via _wMessage - and the count feeds the end-of-run
# "skipped characters" warning.
sub _typeRdpRunKeys {
    my ($self, $xdotool, $pid, $text, $layout, $budget) = @_;

    my @seqs;
    my $skipped = 0;
    foreach my $ch (split //, $text) {
        my $seq = PACUtils::rdp_char_keyseq($ch, $layout);
        if (defined $seq) {
            push(@seqs, $seq);
        } else {
            $skipped++;
            print STDERR "WARN: auto-layout: no key in either layout for U+"
                . sprintf('%04X', ord($ch)) . "; skipping\n" if $ENV{ASBRU_DEBUG};
        }
    }

    # $RDP_CHUNK_KEYS keys per invocation: at $RDP_KEY_DELAY_MS each that is
    # ~2.4 s of typing, small enough for a meaningful per-chunk timeout and
    # focus re-check (the slicing itself lives in PACUtils::rdp_key_chunks,
    # unit-tested).
    my @chunks = @{ PACUtils::rdp_key_chunks(\@seqs, $RDP_CHUNK_KEYS) };

    my $partial = 0;
    my $interrupted = 0;
    foreach my $chunk (@chunks) {
        my $remaining = $budget->{deadline} - Time::HiRes::time();
        if ($remaining <= 0) {
            $partial = 1;
            last;
        }

        # Deadline-capped probe: a wedged X server cannot stretch the
        # invocation past the budget.  Once the deadline has passed there is
        # nothing left to verify, so report the timeout, not a focus loss.
        unless (_rdpFocusOnClient($xdotool, $pid, $budget->{deadline})) {
            if (Time::HiRes::time() >= $budget->{deadline}) {
                _wMessage($$self{_PARENTWINDOW}, _rdpStopMsgTimeout($budget, 0), 1, 0, 'w-warning');
            } else {
                print STDERR "WARN: embedded RDP client (pid $pid) lost the focus during auto-layout typing; stopping\n" if $ENV{ASBRU_DEBUG};
                _wMessage($$self{_PARENTWINDOW}, _rdpStopMsgFocus($budget), 1, 0, 'w-warning');
            }
            return (0, $skipped);
        }
        # The focus check itself may have taken time; recompute the budget
        # before sizing the chunk timeout (same as _typeRdpTextChunks).
        $remaining = $budget->{deadline} - Time::HiRes::time();

        # Per-chunk timeout: 5 s of startup slack plus $RDP_TIMEOUT_PER_KEY
        # per key (the pacing delay times a 2.5x safety factor), capped at
        # the remaining global budget (and never below 1, which run_cmd reads
        # as "unlimited").
        my $timeout = min(5 + int(scalar(@$chunk) * $RDP_TIMEOUT_PER_KEY),
                          int($remaining));
        if ($timeout < 1) {
            $partial = 1;
            last;
        }
        my (undef, $err, $code) = PACUtils::run_cmd({
            argv    => [$xdotool, 'key', '--clearmodifiers', '--delay', $RDP_KEY_DELAY_MS, @$chunk],
            env     => _xdotoolEnv(),
            timeout => $timeout,
        });
        if ($code == 124) {
            # The timeout fired: part of the chunk may already have been typed.
            $partial = 1;
            $interrupted = 1;
            last;
        }
        if ($code != 0) {
            print STDERR "WARN: xdotool key failed (code $code): $err\n" if $ENV{ASBRU_DEBUG};
            _wMessage($$self{_PARENTWINDOW}, _t('ERROR: Failed to send the clipboard text to the embedded RDP session'), 1, 0, 'w-error');
            return (0, $skipped);
        }
        $budget->{typed} = 1;
    }

    if ($partial) {
        _wMessage($$self{_PARENTWINDOW}, _rdpStopMsgTimeout($budget, $interrupted), 1, 0, 'w-warning');
        return (0, $skipped);
    }
    return (1, $skipped);
}

# Experimental: type the clipboard text into the embedded RDP session while
# switching the REMOTE keyboard layout at script boundaries, so mixed
# Cyrillic+Latin text comes out correct.  Typing goes through explicit X
# keycodes ('xdotool key' + the static char=>keycode tables in PACUtils),
# NOT through 'xdotool type': the latter resolves characters via the LOCAL
# keymap, which on the verified target is US-only and resolves every
# Cyrillic keysym to keycode 0 - Cyrillic cannot be typed that way at all.
# With explicit keycodes the local layout is irrelevant; the remote renders
# each key position with ITS active layout, so the remote layout has to be
# driven.  Alt+Shift is a toggle with no programmatic readback, so the
# remote's current layout cannot be detected - the user states it by clicking
# the submenu item that matches the remote's layout right now ("as key
# presses (RU/EN on remote PC)").  The choice is used only for this run and never persisted (a
# stored guess would drift silently: a manual Alt+Shift, Windows per-window
# layout memory or a reconnect).
#
# Assumptions (the verified target environment): the remote has exactly two
# layouts (RU and EN) and Windows toggles them with Left Alt+Shift.  If the
# chosen baseline is wrong, every run is typed in the wrong layout and comes
# out garbled (Russian as "ghbdtn", Latin as Cyrillic look-alikes); recovery
# is to undo it in the remote and retry with the other menu item.  Characters
# the active layout's table lacks but the other one has (# $ @ ... in RU, the
# Cyrillic letters and the No-sign in EN) are borrowed: the planner switches
# the remote to the other layout for the cluster and back (home-first, so
# shared characters such as digits stay in the run's own layout); only
# characters absent from BOTH tables are skipped and the run reports how many
# were lost.  The remote's layout at the end is the one of the last typed
# cluster - the next invocation states the baseline again from its menu item.
# The injection safety model (XTEST only, verified focus, refuse blind
# injection) is unchanged - see the header comment above.
sub _sendRdpAutoLayoutClipboardText {
    my ($self, $baseline) = @_;

    my $xdotool = PACUtils::which_cached('xdotool');
    if (!$xdotool) {
        _wMessage($$self{_PARENTWINDOW}, _t('ERROR: Failed to send keys: xdotool is not installed'), 1, 0, 'w-error');
        return 0;
    }
    my $text = $self->_clipboardText();
    if ($text eq '') {
        _wMessage($$self{_PARENTWINDOW}, _t('Clipboard is empty'), 1, 0, 'w-info');
        return 0;
    }

    # $baseline states the remote layout that is active RIGHT NOW; it comes
    # from the menu item the user clicked ('cyrillic' / 'latin') and is used
    # only for this run, never persisted.  No dialog runs, so no window can
    # steal the focus between the menu teardown and the injection.
    # Validate instead of guessing: a wrong baseline types every run in the
    # wrong layout with no warning, so anything outside the two menu values
    # (a programming error - both call sites pass literals) refuses to type.
    my $initial;
    if (defined $baseline && $baseline eq 'cyrillic') {
        $initial = 'cyrillic';
    } elsif (defined $baseline && $baseline eq 'latin') {
        $initial = 'latin';
    } else {
        print STDERR "ERROR: _sendRdpAutoLayoutClipboardText: invalid baseline '"
            . (defined $baseline ? $baseline : '') . "'; refusing to type\n";
        return 0;
    }

    # Normalise idempotently (same pattern as PACUtils::encode_terminal_text):
    # $bytes for xdotool 'type', $chars decoded once for the script splitter.
    my $bytes = $text;
    utf8::encode($bytes) if utf8::is_utf8($bytes);
    my $chars = $text;
    my $splittable = utf8::is_utf8($chars) || utf8::decode($chars);
    # Normalise line endings before splitting (PACUtils::rdp_normalize_line_endings):
    # clipboard text from Windows tools carries \r\n, and both \r and \n map
    # to Return in the key tables, so an unnormalised \r\n would type two
    # Returns per line break.
    $chars = PACUtils::rdp_normalize_line_endings($chars) if $splittable;

    my @runs = $splittable ? PACUtils::split_text_script_runs($chars) : ();

    # The clipboard read may have blocked for a while; the terminal could have
    # been closed in the meantime.
    return 0 unless $$self{CONNECTED};

    my $pid = $self->_focusRdpTarget($xdotool);
    return 0 unless defined $pid;

    # One 120 s budget for the whole invocation (all toggles - script switches
    # and borrow switches - plus all typed chunks).
    my $budget = { deadline => Time::HiRes::time() + 120, typed => 0 };

    # Undecodable clipboard: no reliable script boundaries, so type as-is
    # without layout switching.
    if (!$splittable) {
        print STDERR "WARN: clipboard text is not valid UTF-8; sending without layout switching\n" if $ENV{ASBRU_DEBUG};
        return $self->_typeRdpTextChunks($xdotool, $pid, $bytes, $budget);
    }

    my @plan = PACUtils::plan_text_layout(\@runs, $initial);
    # The plan carries every layout decision (script switches AND borrow
    # switches) with its toggle flag; the remote-layout mirror lives in the
    # planner, not here.
    my $skipped_total = 0;
    foreach my $step (@plan) {
        if ($step->{toggle}) {
            # Switch the remote layout (Alt+Shift) before typing this segment.
            # Re-verify the focus first: XTEST would otherwise send the toggle
            # to whatever window holds the focus.
            # Deadline-capped probe, as in _typeRdpRunKeys: report the
            # timeout rather than a focus loss once the budget is spent.
            unless (_rdpFocusOnClient($xdotool, $pid, $budget->{deadline})) {
                if (Time::HiRes::time() >= $budget->{deadline}) {
                    _wMessage($$self{_PARENTWINDOW}, _rdpStopMsgTimeout($budget, 0), 1, 0, 'w-warning');
                } else {
                    print STDERR "WARN: embedded RDP client (pid $pid) lost the focus before a layout switch; stopping\n" if $ENV{ASBRU_DEBUG};
                    _wMessage($$self{_PARENTWINDOW}, _rdpStopMsgFocus($budget), 1, 0, 'w-warning');
                }
                return 0;
            }
            my $remaining = $budget->{deadline} - Time::HiRes::time();
            if ($remaining < 1) {
                # No meaningful timeout left (0 would mean "unlimited" to
                # run_cmd): treat the budget as spent, same as in
                # _typeRdpTextChunks.  Nothing was typed unless an earlier
                # run completed, so say so precisely.
                _wMessage($$self{_PARENTWINDOW}, _rdpStopMsgTimeout($budget, 0), 1, 0, 'w-warning');
                return 0;
            }
            # The toggle is a single key combo; cap its timeout at 5 s but
            # never beyond the remaining budget.
            my $ktimeout = ($remaining < 5) ? int($remaining) : 5;
            my (undef, $k_err, $k_code) = PACUtils::run_cmd({
                argv    => [$xdotool, 'key', '--clearmodifiers', 'Alt_L+Shift_L'],
                env     => _xdotoolEnv(),
                timeout => $ktimeout,
            });
            if ($k_code == 124) {
                # The toggle timed out.  Residual risk: xdotool killed between
                # keydown and keyup could leave a modifier stuck (locally or on
                # the remote); the user sees the remote layout and can correct
                # it.  Nothing was typed unless an earlier run completed.
                print STDERR "WARN: xdotool key Alt_L+Shift_L timed out (code 124)\n" if $ENV{ASBRU_DEBUG};
                _wMessage($$self{_PARENTWINDOW}, _rdpStopMsgTimeout($budget, 0), 1, 0, 'w-warning');
                return 0;
            }
            if ($k_code != 0) {
                print STDERR "WARN: xdotool key Alt_L+Shift_L failed (code $k_code): $k_err\n" if $ENV{ASBRU_DEBUG};
                _wMessage($$self{_PARENTWINDOW}, _t('ERROR: Failed to switch the keyboard layout in the embedded RDP session'), 1, 0, 'w-error');
                return 0;
            }
            # Give the remote a moment to apply the new layout before typing.
            usleep(150000);
        }

        # The layout to type this segment with: the run's home layout for
        # shared characters, the borrowed layout for a cluster its table
        # lacks.  The toggle above already aligned the remote with it.
        my $layout = $step->{layout};

        # Explicit-keycode typing: the local layout is irrelevant, the remote
        # renders each key position with $layout.  The helper shows its own
        # messages and returns 0 on a focus loss / timeout, which ends the
        # whole invocation.
        my ($typed_ok, $skipped) =
            $self->_typeRdpRunKeys($xdotool, $pid, $step->{text}, $layout, $budget);
        $skipped_total += $skipped;
        return 0 unless $typed_ok;
    }

    if ($skipped_total) {
        # Characters no layout table can type (emoji, Greek/CJK, Cyrillic
        # letters outside RU ЙЦУКЕН, ...).  A character of the other layout
        # was borrowed, not skipped.  The text went out minus them; report
        # how many were lost so the gap is not a mystery.
        print STDERR "WARN: auto-layout typing skipped $skipped_total character(s) absent from both layout tables\n" if $ENV{ASBRU_DEBUG};
        _wMessage($$self{_PARENTWINDOW},
            sprintf(_t('RDP auto-layout: skipped %d character(s) no layout can type'), $skipped_total),
            1, 0, 'w-warning');
    }
    return 1;
}

sub _zoomHandler {
    my $self = shift;
    my $action = shift;

    my $zoom = 0;
    my $scale = $$self{_GUI}{_VTE}->get_font_scale();

    if ($action eq 'zoomin') {
        $zoom = 1;
        $scale += 0.1;
    } elsif ($action eq 'zoomout') {
        $zoom = 1;
        $scale -= 0.1;
    } elsif ($action eq 'zoomreset') {
        $zoom = 1;
        $scale = 1;
    }
    if ($zoom) {
        $$self{_GUI}{_VTE}->set_font_scale($scale);
        return 1;
    }

    return 0;
}

sub _pasteConnectionPassword {
    my $self = shift;
    my $pass = '';

    # Lazy-crypt (crypt review #3): pass/passphrase may still be ciphertext
    # with a _crypt marker in the live cfg.  Work on a decrypted copy so the
    # terminal receives the plaintext and the KeePass mask check compares
    # against the real value; the live configuration keeps its lazy state.
    my $uuid = $$self{_UUID};
    my $env  = dclone($$self{_CFG}{environments}{$uuid});
    PACCryptStore::decrypt_env({ environments => { $uuid => $env } }, $uuid);

    if ($env->{'passphrase'} ne '') {
        $pass = $env->{'passphrase'};
    } else {
        $pass = $env->{'pass'};
    }
    if ($$self{_CFG}{defaults}{'keepass'}{'use_keepass'} && PACKeePass->isKeePassMask($pass)) {
        my $kpxc = $PACMain::FUNCS{_KEEPASS};
        $pass = $kpxc->applyMask($pass);
    }
    _vteFeedChild($$self{_GUI}{_VTE}, $pass);
}

sub _checkEmbedWindow {
    my $self = shift;
    my $time_to_connect = $self->{_CFG}{'defaults'}{'timeout connect'};

    if (!$$self{_GUI}{_SOCKET}) {
        # Too late, the socket does not exist anymore
        $self->{EMBED_CHECK_TIMEOUT_ID} = undef;
        return 0;
    }

    if ($$self{_GUI}{_SOCKET}->get_plug_window()) {
        $self->_hideEmbedMessages();
        $self->{EMBED_CHECK_TIMEOUT_ID} = undef;
        return 0;
    }

    if ($time_to_connect > 0 && ($self->{EMBED_CHECK_COUNT}++) * $self->{EMBED_CHECK_TIMEOUT} > 1000 * $time_to_connect) {
        # We waited too long, force disconnection (if still connected)
        if ($self->{CONNECTED}) {
            _vteFeed($$self{_GUI}{_VTE}, "\r\n\n${COL_YELL}WARNING: No window could be connected with expected timeout of $time_to_connect seconds, aborting connection...${COL_RESET}\r\n(note: this timeout can be changed in Preferences > Terminal Options)\r\n");
            $self->_disconnectTerminal();
        }
        # and stop the timeout
        $self->{EMBED_CHECK_TIMEOUT_ID} = undef;
        return 0;
    };

    # Update GUI before querying the size of the embed window
    Gtk3::main_iteration() while Gtk3::events_pending();
    $self->_showEmbedMessages();

    # If not yet done, start a timeout that will check again that the embed window
    # if correctly plugged into the AsbruX socket
    if (!defined($self->{EMBED_CHECK_TIMEOUT_ID})) {
        $self->{EMBED_CHECK_TIMEOUT_ID} = Glib::Timeout->add($self->{EMBED_CHECK_TIMEOUT}, sub {
            return $self->_checkEmbedWindow();
        });
    }

    return 1;
}

sub _stopEmbedKidnapTimeout {
    my $self = shift;

    if (defined($$self{_EMBED_KIDNAP})) {
        Glib::Source->remove($$self{_EMBED_KIDNAP});
        $$self{_EMBED_KIDNAP} = undef;
    }
}

# END: Private functions definitions
###################################################################

1;

__END__

=encoding utf8

=head1 NAME

PACTerminal.pm

=head1 SYNOPSIS

Package to create a terminal object with its own windows, event handlers and menus.

=head1 DESCRIPTION

=head2 Internal Variables

    $NPOSX, $NPOSY       Next coordinates to locate the next tiled window when opening a cluster in multiple windows

    _CFG                Pointer to configuration object structure
    _UUID               Internal UUID of this terminal in the nodes tree in PACMain
    _CLUSTER            Cluster name : If window is attached to a cluster
    _TABBED             0 No , 1 Yes
    _NAME               Name of this terminal from node tree configuration
    _LAST_STATUS        DISCONNECTED, CONNECTED
    _GUI                Access to gtk window object and its elements
    {_GUI}{_VTE}        Access to the Vte::Terminal object attached to this GUI
    _FOCUS              0 No , 1 Yes
    _GUILOCKED          0 No , 1 Yes
    _FOCUSED            0 No , 1 Yes
    _UUID_TMP           Current UUID assigned to this terminal : asbru_PID{pidnumber}_n$COUNT

=head2 sub new

Create new terminal object

    CONNECTED = 0
    CONNECTING = 0
    Calls _initGUI
    Calls _setupCallbacks
        _watchConnectionData : receive connection from forked connectin

=head2 sub DESTROY

Destroys object on exit

=head2 sub start

Create the connection

    Create connection using lib/asbru_conn
    Update progressbar
    CONNECTED=1
    Execute Startup scripts
    Grab focus

=head2 sub stop

Stop the terminal and the Gui

    Remove count of opened terminals for reposition cluster windows
    CONNECTED = 0
    Kill processes
    Close window, tab

=head2 sub lock

Lock terminal

=head2 sub unlock

Unlock Terminal

=head2 sub _initGUI

    Create Gtk Window and attach elements to it
    Create a terminal and assign instance to : {_GUI}{VTE}
    Attaches Terminal to newly created window
    Attach more elements to window depending on users options:
        Satusbar
        Command History
        Macro Buttons, List
    if _TABBED
        Append to Current tabs list
    else
        Create new Window and position on screen
        if Cluster
            Calculate screen width, height
            Calculate position of next terminal
            Move terminal and size to new position
    Call _updateCFG

=head2 sub _setupCallbacks

Attaches different event signals from Gui elements and the terminal to routines to handle each event

    Gui Callbacks for elements in the StatusBar
    Vte Callbacks
        Mouse events
        Keys events

=head2 sub _watchConnectionData

    Ignore 'hup', 'err' signals
    _receiveData    : load data into _SOCKET_BUFFER
    Process command received from attached connection
        CONNECTED              : inform the user we are connected, set icons messages
        EXPLORER
        PIPE_WAIT
        SCRIPT_(START|STOP)
        SCRIPT_SUB
        TITLE
        PAC_CONN_MSG
        CHAIN
        EXEC:RECEIVE_OUT
        SENDSLOW
        DISCONNECTED           : inform user we got disconnected
        EXPECT:WAIT
        SPAWNED
        UNHIDE_TERMINAL        : in window mode, unhide terminals that open rdp, vnc connections
        WENTER                 : request user to enter data and return to the forked connection


=head2 sub _receiveData

Read data from socket and save into _SOCKET_BUFFER

=head2 sub _sendData

Send a message to the de defined socket or the attached connection

=head2 sub _authClient

Validate the socket connection is from AsbruX application and not some other process

=head2 sub _vteMenu

Display the popup Terminal menu on [shift] - right click

=head2 sub _windowIconPixbuf

Load the window icon pixbuf once for the //= cache used by _setTabColour (C23)

=head2 sub _setTabColour

Set the Tab title color based on the status of the terminal: green (connected) or red (disconnected)

=head2 sub _updateStatus

Update status information on Statusbar

=head2 sub _clusterCommit

Transmit characters to other terminals in the same cluster using the _vteFeedChild routine

=head2 sub _buildWindowContainer

Build the shared standalone-window container (Return-to-tab toolbar above the
terminal content); called as a plain function from _tabToWin and _initGUI.

=head2 sub _tabToWin

Move a tabbed terminal to a stand alone window (reparents the content, so the
running session and embedded RDP/VNC sockets stay alive; the window carries a
Return-to-tab button).

=head2 sub _winToTab

Move a window terminal back to a Tab without reconnecting the session.

=head2 sub _tabMenu

Open a popup menu with tabbed terminals

=head2 sub _split

Split terminal

=head2 sub _equalresize

Calculate width, height of new detached window or split

=head2 sub _unsplit

Closed split termina (on tb or window) and remove

=head2 sub _setupTabDND

Drag and Drop Terminals in Tab

=head2 sub _saveSessionLog

Create a log file of the current session session

=head2 sub _execute

Execute a typed command locally or remotely

=head2 sub _pipeExecOutput

Send command using a pipe to terminal

Command output read in : _watchConnectionData

=head2 sub _wPrePostExec (when)

Called on start to execute commands before connection
Called on disconnect to execute commands before connection ends

    calls   _execLocalPPE
            _ppeGUI

=head3 sub _execLocalPPE

Routine to execute pre post commands

=head3 sub _ppeGUI

Creates Dialog Window for pre post commands execution

=head2 sub _wSelectChain

Documentation pending

=head3 sub _chain

Pending

=head3 sub _chainGUI

Pending

=head2 sub _updateCFG

Update configuration changes in current session

=head2 sub _wFindInTerminal

Find Dialog to search session history

=head3 sub _showLine

Support routines to _wFindInTerminal

=head3 sub _find

Support routines to _wFindInTerminal

=head2 sub _wHistory

Creates the History window

=head2 sub _checkSendKeystrokes

Receives keystrokes from _watchConnectionData and transfer the data to the current terminal

=head2 sub _disconnectAndRestartTerminal

Kill the terminal and restart again

=head2 sub _closeAllTerminals

Function to close all opened terminals

=head2 sub _terminalsToRight

List of UUIDs of the tabbed terminals in the same notebook positioned to the right of the current one

=head2 sub _closeRightTerminals

Close the terminals to the right of the current one (with confirmation)

=head2 sub _hasOtherTerminals

Check if there are other terminals open beside the current one

=head2 sub _closeDisconnectedTerminals

Close terminal window if disconnected

=head2 sub _hasDisconnectedTerminals

Returns true (1) if there are disconnected terminals, 0 if none

=head2 sub _showInfoTab

Show the information Tab

=head2 sub _hideEmbedMessages

For an embed connection, hide the console displaying the messages concerning the connection.

=head2 sub _showEmbedMessages

For an embed connection, show the console displaying the messages concerning the connection.

=head2 sub _xdotoolEnv

Locale environment for xdotool child processes (UTF-8 LC_CTYPE required for multi-byte text)

=head2 sub _procDescendants

Descendant PIDs of a process via /proc/<pid>/task/<tid>/children, depth-limited

=head2 sub _findRdpClientPid

Find the PID of the embedded RDP client (xfreerdp/rdesktop) among the descendants of the asbru_conn process

=head2 sub _focusRdpTarget

Focus the embedded RDP client window and confirm the focus stuck (a just-closed modal dialog can hand it back asynchronously; up to three re-assertions inside a bounded deadline), or verify it already holds the focus; return its PID, or undef and refuse blind injection when no safe target can be established

=head2 sub _rdpFocusOnClient

Check that the raw X input focus (getwindowfocus -f) is on a window owned by the given process (_NET_WM_PID); the default "sane" focus lookup would resolve an embedded, WM-unmanaged window to its Asbru toplevel. An optional deadline caps each probe at the time left and reports "not on the client" once it has passed, so a wedged X server cannot stretch the caller's bounded path

=head2 sub _rdpStopMsgFocus

Pick the user-facing stop message for a focus loss during clipboard typing: mentions that part of the text may have been typed only when $budget->{typed} says something already reached the remote

=head2 sub _rdpStopMsgTimeout

Pick the user-facing stop message for a timeout during clipboard typing; $interrupted marks a chunk killed mid-way, so part of it may have been typed even when no chunk completed

=head2 sub _deferSendKeys

Run a key-injection action after the popup menu is torn down (XTEST must not fire while the menu holds the keyboard grab)

=head2 sub _clipboardText

Current CLIPBOARD selection as text ('' when unavailable)

=head2 sub _sendKeysMenu

Popup menu of the "Send key combinations" button: CTRL+ALT+DEL, and the "Send text from clipboard" submenu with the three typing variants - plain key presses, or auto-layout typing with the remote's current layout stated as EN / RU by the child item

=head2 sub _sendRdpKeyCombo

Send CTRL+ALT+DEL to the embedded RDP session through xdotool XTEST, re-verifying the focus right before sending

=head2 sub _sendRdpClipboardText

Type the clipboard text into the embedded RDP session as keystrokes; delegates the chunking and focus re-check to _typeRdpTextChunks

=head2 sub _typeRdpTextChunks

Type UTF-8 bytes into the embedded RDP session as keystrokes, in boundary-safe chunks (never splitting a multi-byte character) with a focus re-check before every chunk; a shared {deadline, typed} budget hash lets one overall time limit span several calls. Returns 1 when all was typed, 0 when it stopped early (the message is already shown)

=head2 sub _typeRdpRunKeys

Type one auto-layout segment's DECODED text as explicit X keycodes ('xdotool key' + the static char=>keycode tables in PACUtils::rdp_char_keyseq), so the LOCAL keyboard layout is irrelevant and Cyrillic is typeable even on a US-only keymap; characters absent from both layout tables (emoji, Greek/CJK, ...) are skipped and counted. Returns (typed_ok, $skipped_count)

=head2 sub _sendRdpAutoLayoutClipboardText

Type the clipboard text into the embedded RDP session while switching the REMOTE keyboard layout (Left Alt+Shift toggle) at script boundaries, so mixed Cyrillic+Latin text comes out correct; characters the active layout's table lacks but the other one has (# $ @ ... in RU, the Cyrillic letters and the No-sign in EN) are borrowed with a temporary switch and switch back. Typing goes through explicit X keycodes (_typeRdpRunKeys), NOT 'xdotool type': the local keymap cannot resolve Cyrillic keysyms. Alt+Shift has no readback, so the user states the remote's current layout by picking the submenu item that matches it ('cyrillic' / 'latin' baseline for this run only, never persisted); only undecodable text falls back to plain typing without layout planning (all-neutral text goes through the same planner and borrows as needed). Characters absent from both layout tables are skipped and reported in one end-of-run warning

=head2 sub _zoomHandler

On a keypress, check if zoom factor of the terminal should be changed.

=head2 sub _hasKeePassField

Returns true (1) if this terminal has a least on field whose value is kept into a KeePass database file

=head2 sub _pasteConnectionPassword

Paste the password of the current connection into the current VTE terminal

=head1 Vte::Terminal

Reference to available methods are located at : https://developer.gnome.org/vte/

=head2 C to Perl mapping examples

    |C Methods                |Perl Methods                      |
    |-------------------------|----------------------------------|
    |vte_terminal_feed()      |$$self{'_GUI'}{_VTE}->feed()      |
    |vte_terminal_feed_child()|$$self{'_GUI'}{_VTE}->feed_child()|

=head2 Access to properties examples

    Properties are available through methods, though not all methods are documented and yet they exist

    |Properties   |C method to access a property  |Perl access to property                  |
    |-------------|-------------------------------|-----------------------------------------|
    |audible-bell |vte_terminal_set_audible_bell()|$$self{'_GUI'}{_VTE}->set_audible_bell() |
    |audible-bell |vte_terminal_get_audible_bell()|$$self{'_GUI'}{_VTE}->get_audible_bell() |
    |property-name|not documented                 |$$self{'_GUI'}{_VTE}->get_property_name()|

=head2 Signal handling examples

    |Signal      |Perl catch event                                                     |
    |------------|---------------------------------------------------------------------|
    |child-exited|$$self{_GUI}{_VTE}->signal_connect('child_exited' => sub {# my code})|
    |commit      |$$self{_GUI}{_VTE}->signal_connect('commit' => sub {# my code})      |

=======
