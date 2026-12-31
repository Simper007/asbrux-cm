package PACMain;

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

# AI-ASSISTED MODERNIZATION NOTE: This file has been modified with AI assistance
# as part of the AsbruX Connection Manager v7.0.0 modernization project.
# Key AI-assisted changes include:
# - GTK4 compatibility integration via PACCompat module
# - Modern cryptography integration via PACCryptoCompat
# - Wayland display server support
# - Updated VTE terminal emulation
# - Enhanced desktop environment detection and integration
# All changes have been thoroughly tested and validated by human developers.

use utf8;
binmode STDOUT,':utf8';
binmode STDERR,':utf8';

$|++;

###################################################################
# Import Modules

use FindBin qw ($RealBin $Bin $Script);
my $REALBIN = $RealBin;
use lib "$RealBin/lib", "$RealBin/lib/ex";

# Standard
use strict;
use warnings;
use YAML qw (LoadFile DumpFile);
use Storable qw (thaw dclone nstore retrieve);
use Encode;
use File::Copy;
use Net::Ping;
use Data::UUID;
use POSIX ":sys_wait_h";
use POSIX qw (strftime);
use Scalar::Util qw(blessed refaddr);
use Time::HiRes ();  # ms-precision stamps for the DIAG startup/save profile
use PACCryptoCompat;
use PACCryptStore;
use SortedTreeStore;
use PACVte;  # Modern VTE compatibility layer
my $HAVE_VTE = $PACVte::HAVE_VTE;
use PACIcons;  # Modern symbolic icon mapping

use Config;

# GTK - AI-assisted modernization: Updated for GTK3/GTK4 compatibility
use PACCompat;

# PAC modules
use PACUtils;
use PACSafe;
use PACTray;
use PACTerminal;
use PACEdit;
use PACConfig;
use PACCluster;
use PACScreenshots;
use PACStatistics;
use PACTree;
use PACPipe;
use PACScripts;
use PACWidgetSafety;

# END: Import Modules
###################################################################

###################################################################
# Define GLOBAL CLASS variables

my $APPNAME = $PACUtils::APPNAME;
my $APPVERSION = $PACUtils::APPVERSION;
my $AUTOSTART_FILE = "$RealBin/res/asbru_start.desktop";
my $RES_DIR = "$RealBin/res";

# Register icons on Gtk
#&_registerPACIcons;

my $VENDOR_CFG_FILE = "$RealBin/vendor/asbru-conf-default-overrides.yml";
my $INIT_CFG_FILE = "$RealBin/res/asbru.yml";
my $CFG_DIR = $ENV{"ASBRU_CFG"};
my $CFG_FILE = "$CFG_DIR/asbru.yml";
my $THEME_DIR = "$RES_DIR/themes/default"; # internal assets
our $R_CFG_FILE = '';
my $CFG_FILE_FREEZE = "$CFG_DIR/asbru.freeze";
my $CFG_FILE_NFREEZE = "$CFG_DIR/asbru.nfreeze";
my $CFG_FILE_DUMPER = "$CFG_DIR/asbru.dumper";

my $PAC_START_PROGRESS = 0;
my $PAC_START_TOTAL = 6;
my $APP_START_TIME = time();

my $APPICON = "$RES_DIR/asbru-logo-64.png";
sub _applyDefaultAppIcon {
    # Try file icon first, then theme icon name, then a generic terminal
    my $ok = 0;
    eval {
        Gtk3::Window::set_default_icon_from_file($APPICON);
        $ok = 1;
    };
    if (!$ok) {
        eval { Gtk3::Window::set_default_icon_name('asbrux-cm'); $ok = 1; };
    }
    if (!$ok) {
        eval { Gtk3::Window::set_default_icon_name('utilities-terminal'); $ok = 1; };
    }
    if ($ENV{ASBRU_DEBUG}) {
        print STDERR "ICON: default app icon applied via " . ($ok ? "success" : "fallback-failed") . "\n";
    }
}
my $AUTOCLUSTERICON;
my $CLUSTERICON;
my $GROUPICON_ROOT;
my $GROUPICON;
my $GROUPICONOPEN;
my $GROUPICONCLOSED;
my $DEFCONNICON; # Default individual connection icon (fallback when a connection lacks its own icon)

my $CHECK_VERSION = 0;
my $NEW_VERSION = 0;
my $NEW_CHANGES = '';
our $_NO_SPLASH = 0;
# Modern cryptographic system - AI-assisted modernization 2024
my $CIPHER = PACCryptoCompat->new(-key => 'PAC Manager (David Torrejon Vaquerizas, david.tv@gmail.com)', -migration => 1) or die "ERROR: Failed to initialize crypto system";
# Legacy salt constant for compatibility
my $SALT = '12345678';

our $UNITY = 0; # Are we in a Unity environment?
our $COSMIC = 0; # Are we in a Cosmic desktop environment? (AI-assisted modernization)
our $STRAY = 1; # Are we using a system tray icon?
our $DESKTOP_LOGGED = 0; # Guard to avoid duplicate desktop detection log lines
our $START_CALLS = 0;     # Count invocations of start()
our $STARTED = 0;         # Latch to prevent double initialization

our %RUNNING;
our %FUNCS;
our %SOCKS5PORTS;
my @SELECTED_UUIDS;
my $LAST_COPIED_NODES;
# END: Define GLOBAL CLASS variables
###################################################################

###################################################################
# START: Private helpers (instance mode & remote commands)

# Read the 'allow more instances' flag straight from the persisted config
# file, because new() needs it BEFORE _CFG is loaded.  Returns 1/0; any
# missing, unreadable or corrupt file means "single instance" (safe
# default).  $path is optional and exists for tests ($CFG_FILE_NFREEZE is
# a file-scope lexical).
sub _peekAllowMoreInstances {
    my ($path) = @_;
    $path //= $CFG_FILE_NFREEZE;
    return 0 unless defined $path && -f $path;
    my $cfg = eval { retrieve($path) };
    return 0 if $@ || !ref $cfg;
    return ($cfg->{'defaults'}{'allow more instances'} // 0) ? 1 : 0;
}

# D-Bus application id.  Fork-specific on purpose: upstream asbru-cm owns
# 'org.asbru-cm.main', and sharing it made AsbruX forward its launch to a
# running upstream asbru-cm ("AsbruX is already running.") and exit.  The
# 'allow more instances' path appends a per-PID suffix (any true value;
# callers pass the 1/0 from _peekAllowMoreInstances(), see new()).
sub _appId {
    my ($allow_more) = @_;
    my $app_id = 'org.asbrux-cm.main';
    $app_id .= ".p$$" if $allow_more;
    return $app_id;
}

# Map command line options to a single GApplication 'open' message for an
# already running instance.  Returns ($command, $message); never undef -
# with nothing actionable the running instance is simply asked to show its
# connection list.  Pure (no GTK, no config) so it can be unit-tested.
# Priority: first actionable option in argument order wins.
# Note: --password is deliberately never forwarded.
sub _remoteCommandForOpts {
    my ($opts) = @_;
    return ('show-conn', '') unless ref $opts eq 'ARRAY';

    for my $opt (@$opts) {
        return ('start-shell',  '')       if $opt eq '--start-shell';
        return ('quick-conn',   '')       if $opt eq '--quick-conn';
        return ('preferences',  '')       if $opt eq '--preferences';
        return ('scripts',      '')       if $opt eq '--scripts';
        return ('start-script', $1)       if $opt =~ /^--start-script=(.+)$/;
        return ('edit-uuid',    $1)       if $opt =~ /^--edit-uuid=(.+)$/;
        return ('start-uuid',   $1)       if $opt =~ /^--start-uuid=(.+)$/;
    }
    return ('show-conn', '');
}

# Headless diagnostic options (--dump-uuid=UUID, --list-uuids) read the
# local config and print; they must bypass the early remote exit in new()
# so they keep working while an instance is running.  The patterns mirror
# the handlers exactly: --dump-uuid needs a value, --list-uuids is exact.
# Pure (no GTK, no config) so it can be unit-tested.
sub _isHeadlessDiagnosticOpts {
    my ($opts) = @_;
    return 0 unless ref $opts eq 'ARRAY';
    for my $opt (@$opts) {
        return 1 if $opt =~ /^--dump-uuid=.+$/ || $opt eq '--list-uuids';
    }
    return 0;
}

# END: Private helpers (instance mode & remote commands)
###################################################################

###################################################################
# START: Define PUBLIC CLASS methods

sub new {
    my $class = shift;
    my @argv = @_;

    my $self = {};

    # Expose resources directory for modules that need it (e.g., PACConfig theme scanning)
    # This is critical inside AppImage where relative 'res' may not resolve.
    $self->{_RES_DIR} = $RES_DIR;

    print STDERR "INFO: Config directory is '$CFG_DIR'\n";

    $SIG{'TERM'} = $SIG{'STOP'} = $SIG{'QUIT'} = $SIG{'INT'} = sub {
        print STDERR "INFO: Signal '$_[0]' received. Exiting AsbruX...\n";
        # Do not run the shutdown from inside the signal handler: it may
        # interrupt a modal dialog's nested loop. Mark a forced quit, let a
        # short timer dismiss open dialogs, then run the regular cleanup.
        $$self{_FORCE_QUIT} = 1;
        return if $$self{_CLEANING};
        if (!$$self{_QUIT_TIMER}) {
            $$self{_QUIT_TIMER} = Glib::Timeout->add(50, sub {
                my @toplevels = eval { Gtk3::Window::list_toplevels() };
                my $dismissed = 0;
                for my $w (@toplevels) {
                    next unless $w && $w->get_visible;
                    if ($w->isa('Gtk3::Dialog') && $w->can('response')) {
                        eval { $w->response('cancel'); $dismissed = 1; };
                    }
                }
                if ($$self{_CLEANING}) {
                    $$self{_QUIT_TIMER} = undef;
                    return 0;
                }
                return 1 if $dismissed;
                # An in-progress _quitProgram() will notice _FORCE_QUIT and
                # finish the shutdown itself once its dialog returns.
                return 1 if $$self{_QUITTING};
                $$self{_QUIT_TIMER} = undef;
                _quitProgram($self, 'force');
                return 0;
            });
        }
    };

    $self->{_CFG} = {};
    @{ $self->{_OPTS} } = @argv;
    $self->{_PREVTAB} = 0;

    $self->{_GUI} = undef;
    $self->{_PACTABS} = undef;
    $self->{_TABSINWINDOW} = 0;
    $self->{_COPY}{'data'} = {};
    $self->{_COPY}{'cut'} = 0;
    $self->{_UPDATING} = 0;
    $self->{_CMDLINETRAY} = 0;
    $self->{_SHOWFINDTREE} = 0;
    $self->{_READONLY} = 0;
    $self->{_HAS_FOCUS} = '';
    $self->{_VERBOSE} = 0;
    $self->{_Vte} = undef;

    @{ $self->{_UNDO} } = ();
    $$self{_GUILOCKED} = 0;

    # Create application & register it
    # This will let us know if another AsbruX instance is running.  The id
    # is fork-specific (see _appId()) so a running upstream asbru-cm, which
    # owns 'org.asbru-cm.main', no longer blocks AsbruX from starting.
    # When the user allows multiple instances we must NOT share the
    # application id: with the same id GApplication would treat the second
    # launch as a remote message and the single-instance rule would still
    # apply.  A per-PID suffix gives every extra instance its own id.
    my $app_id = _appId(_peekAllowMoreInstances());
    $self->{_APP} = Gtk3::Application->new($app_id, 'handles-open');
    if (!$self->{_APP}->register()) {
        print("ERROR: Failed to register Gtk3 application.\n");
        exit 0;
    }

    # Check if only one instance is allowed.  Deliberately before the GUI
    # password gate and the config load: a remote launch only forwards one
    # message to the running instance and exits, so it must neither prompt
    # for the password nor decrypt a config it is about to throw away.
    # Headless diagnostics (--dump-uuid=UUID / --list-uuids) are exempt:
    # they read the local config and print, and never touch the running
    # instance, so they must keep working while an instance is up.
    if ($$self{_APP}->get_is_remote() &&
        !_isHeadlessDiagnosticOpts($$self{_OPTS})) {
        print "INFO: AsbruX is already running.\n";

        my ($command, $message) = _remoteCommandForOpts($$self{_OPTS});
        _sendAppMessage($$self{_APP}, $command, $message);

        # Leave the process immediately.  Returning from new() here would
        # hand a plain scalar back to the entry point, which would then die
        # calling start() on an unblessed reference.
        exit 0;
    }

    $_NO_SPLASH = grep({ /^(--no-splash)|(--list-uuids)|(--dump-uuid)/go } @{ $$self{_OPTS} });

    # Show splash-screen while loading
    PACUtils::_splash(1, PACUtils::emoji('🚀 ') . sprintf(_t('Starting %s (v%s)...'), $PACUtils::APPNAME, $PACUtils::APPVERSION) . PACUtils::emoji(' ✨'), ++$PAC_START_PROGRESS, $PAC_START_TOTAL);
    $self->{_START_TS} = Time::HiRes::time();
    $self->{_PROFILE} = [];
    push @{$self->{_PROFILE}}, sprintf('[%0.3f] start:new()', 0.0);

    # Initialize Net::Ping safely: some systems lack the 'echo' service in /etc/services.
    # Construct with an explicit TCP port to avoid croak during object creation.
    my $default_ping_port = $ENV{ASBRU_PING_PORT} // 22;
    $self->{_PING} = Net::Ping->new({ proto => 'tcp', timeout => 5, port => $default_ping_port });
    # Some systems lack the 'echo' tcp service in /etc/services, which makes
    # tcp_service_check(1) die when resolving the port name. Guard and fall back.
    eval {
        $self->{_PING}->tcp_service_check(1);
        1;
    } or do {
        # Disable service name check and use a reasonable default TCP port; later code may override.
        $self->{_PING}->tcp_service_check(0);
        $self->{_PING}->port_number($default_ping_port);
    };

    if (grep({ /^--verbose$/ } @{ $$self{_OPTS} })) {
        $$self{_VERBOSE} = 1;
    }

    # Show some info about dependencies
    if ($$self{_VERBOSE}) {
        print STDERR "INFO: Crypt::CBC version is ${Crypt::CBC::VERSION}\n";
        _checkDependencies($self);
    }

    # Read the config/connections file...
    PACUtils::_splash(1, PACUtils::emoji('📖 ') . _t('Reading config...'), ++$PAC_START_PROGRESS, $PAC_START_TOTAL);
    my $t0 = Time::HiRes::time(); _readConfiguration($self); my $dt = Time::HiRes::time() - $t0; push @{$self->{_PROFILE}}, sprintf('[%0.3f] config loaded', $dt);

    # Set conflictive layout options as early as possible
    my $t1 = Time::HiRes::time(); _setSafeLayoutOptions($self,$$self{_CFG}{'defaults'}{'layout'}); push @{$self->{_PROFILE}}, sprintf('[%0.3f] safe layout options', Time::HiRes::time() - $t1);

    # Test Vte Capabilities
    my $t2 = Time::HiRes::time(); _setVteCapabilities($self); push @{$self->{_PROFILE}}, sprintf('[%0.3f] vte capabilities', Time::HiRes::time() - $t2);

    # If VTE missing, enforce safe transparency defaults to avoid UI glitches
    if (!$$self{_Vte}) {
        my $d = $$self{_CFG}{defaults} ||= {};
        if (($d->{'terminal support transparency'} // 0) || ($d->{'terminal transparency'} // 0)) {
            $d->{'terminal support transparency'} = 0;
            $d->{'terminal transparency'} = 0;
        }
    }
    
    # Initialize UI appearance defaults
    my $d = $$self{_CFG}{defaults} ||= {};
    $d->{'use_native_connection_icons'} //= 1;  # Use method-specific icons by default
    $d->{'ui emojis'} //= 1;                    # Enable UI emojis by default (toggleable)

    # Unless told otherwise, load our CSS; we'll disable it when following system theme
    $$self{_USE_APP_CSS} = 1;

    # Tell PACCompat which tree palette the chosen theme implies.  Without
    # this the widget-level tree CSS provider (light variant on KDE with a
    # non-"dark" theme name) overrides the dark app CSS and the connection
    # tree stays white on a dark desktop.  'default'/'system'/unknown keep
    # mode undef so the tree follows live system detection instead.
    # Set BEFORE any gtk-application-prefer-dark-theme write below: changing
    # that property fires the tree-theme monitoring callback synchronously,
    # which must already see the new mode.
    eval {
        my $cfg_theme = $$self{_CFG}{'defaults'}{'theme'} // '';
        PACCompat::set_tree_theme_mode(
            $cfg_theme eq 'asbru-dark' ? 'dark'
          : $cfg_theme eq 'asbru-color' ? 'light'
          : undef
        );
        1;
    } or do { };

    # Palette the startup theme block settles on, handed to the splash
    # logo refresh below; undef lets _themeIsDark() decide from
    # GTK_THEME/the prefer-dark property.  Only asbru-dark needs to say
    # so: its CSS paints window/dialog dark regardless of any GTK_THEME
    # variant, and %PACMain::FUNCS (the other source _themeIsDark uses)
    # is not populated until _initGUI runs.
    my $splash_dark;

    if ($$self{_CFG}{'defaults'}{'theme'}) {
        my $cfg_theme = $$self{_CFG}{'defaults'}{'theme'} // 'default';
        if ($cfg_theme eq 'asbru-dark' || $cfg_theme eq 'asbru-color') {
            $THEME_DIR = "$RES_DIR/themes/$cfg_theme";
            # Hint GTK of the chosen palette (dark for asbru-dark, light
            # for asbru-color) so the window background and the
            # palette-aware logo pick agree with the theme.  Mirrors the
            # runtime _apply_internal_theme write; the tree mode above is
            # already set, so a monitoring callback fired by the property
            # change sees the new mode.
            my $hint = $cfg_theme eq 'asbru-dark' ? 1 : 0;
            eval { my $s = Gtk3::Settings::get_default(); $s && $s->set_property('gtk-application-prefer-dark-theme', $hint); 1; };
            $splash_dark = 1 if $cfg_theme eq 'asbru-dark';
            eval { require PACIcons; PACIcons::set_theme_dir($THEME_DIR, force => ($ENV{ASBRU_FORCE_ICON_RESCAN}?1:0)); };
        } elsif ($cfg_theme eq 'default') {
            # Treat 'default' as follow-system (don't force our light CSS):
            # dark only when the active GTK theme can actually render dark.
            my ($prefer_dark) = _apply_follow_system_theme($self);
            print STDERR sprintf("INFO: Following system theme (cfg=default): %s\n", $prefer_dark?'dark':'light') if $$self{_VERBOSE};
        } elsif ($cfg_theme eq 'system') {
            # System theme: follow OS dark/light preference for our CSS and hint GTK
            if (my $sys_theme = $$self{_CFG}{'defaults'}{'system icon theme override'}) {
                $$self{_DEFER_SYSTEM_ICON_THEME} = $sys_theme; # apply later (realized)
            }
            my ($prefer_dark) = _apply_follow_system_theme($self);
            print STDERR sprintf("INFO: System theme detected: %s (GTK prefer-dark=%d)\n", ($prefer_dark?'dark':'light'), $prefer_dark) if $$self{_VERBOSE};
        } else {
            # Unknown -> fallback
            $THEME_DIR = "$RES_DIR/themes/default";
            eval { require PACIcons; PACIcons::set_theme_dir($THEME_DIR, force => ($ENV{ASBRU_FORCE_ICON_RESCAN}?1:0)); };
        }
    } else {
        # No explicit theme configured -> follow system preference as a sensible default
        my ($prefer_dark) = _apply_follow_system_theme($self);
        print STDERR sprintf("INFO: Defaulting to %s theme based on system (GTK prefer-dark=%d)\n", ($prefer_dark?'dark':'light'), $prefer_dark) if $$self{_VERBOSE};
    }

    # The first _splash() call ran before the configured theme was known;
    # re-pick the splash logo now that the palette decision is final.
    PACUtils::_splashRefreshLogo($splash_dark);

    $$self{_THEME} = $THEME_DIR;
    # Capture GUI builder reference early when available (preferences & refresh use it)
    $$self{_GUI_BUILDER} ||= $$self{_GUI}{builder} if eval { $$self{_GUI}{builder} };
    print STDERR "INFO: Theme directory is '$$self{_THEME}'\n";
    if ($$self{_VERBOSE}) { print STDERR "DIAG: Startup profile so far -> " . join(' | ', @{$self->{_PROFILE}}) . "\n"; }

    # Register the bundled icon set for every theme mode.  Without this the
    # asbru-* stock names used by toolbars and context menus resolve to
    # "image-missing" (or nothing at all).
    eval { require PACIcons; PACIcons::set_theme_dir($THEME_DIR); };
    _registerPACIcons($THEME_DIR);

    # GTK3 hides button/menu images by default on many themes.  AsbruX uses
    # icon-only buttons and stock icons in context menus, so force them on.
    eval {
        my $settings = Gtk3::Settings::get_default();
        if ($settings) {
            $settings->set_property('gtk-button-images', 1);
            $settings->set_property('gtk-menu-images', 1);
        }
    };

    $AUTOCLUSTERICON = _pixBufFromFile("$THEME_DIR/asbru_cluster_auto.svg");
    $CLUSTERICON = _pixBufFromFile("$THEME_DIR/asbru_cluster_connection.svg");
    # Scale root group icon to 16x16 to match other group icons
    my $root_pixbuf = _pixBufFromFile("$THEME_DIR/asbru_group.svg");
    $GROUPICON_ROOT = $root_pixbuf ? $root_pixbuf->scale_simple(16, 16, 'hyper') : _pixBufFromFile("$THEME_DIR/asbru_group_open_16x16.svg");
    $GROUPICON = _pixBufFromFile("$THEME_DIR/asbru_group_open_16x16.svg");
    $GROUPICONOPEN = _pixBufFromFile("$THEME_DIR/asbru_group_open_16x16.svg");
    $GROUPICONCLOSED = _pixBufFromFile("$THEME_DIR/asbru_group_closed_16x16.svg");
    # Try preferred themed connection icon; fallback to cluster connection icon if missing
    if (-f "$THEME_DIR/asbru_quick_connect.svg") {
        my $def_pixbuf = _pixBufFromFile("$THEME_DIR/asbru_quick_connect.svg");
        $DEFCONNICON = $def_pixbuf ? $def_pixbuf->scale_simple(16, 16, 'hyper') : $CLUSTERICON;
    } else {
        my $cluster_pixbuf = $CLUSTERICON;
        $DEFCONNICON = $cluster_pixbuf ? $cluster_pixbuf->scale_simple(16, 16, 'hyper') : $cluster_pixbuf;
    }

    map({
    if (/^--dump-uuid=(.+)$/) {
        require Data::Dumper;
        print Data::Dumper::Dumper($$self{_CFG}{environments}{$1});
        exit 0;
    } } @{ $$self{_OPTS} });

    # Option --list-uuids, list uuids and exit

    if (grep({ /^--list-uuids$/ } @{ $$self{_OPTS} })) {
        print '-'x36 . '|' . '-'x36 . '|' . '-'x5 . '|' . '-'x15 . '|' . '-'x21 . "\n";
        printf "%36s|%36s|%5s|%15s|%s\n", 'UUID', 'PARENT_UUID', 'TYPE', 'METHOD', 'NAME';
        print '-'x36 . '|' . '-'x36 . '|' . '-'x5 . '|' . '-'x15 . '|' . '-'x21 . "\n";
        foreach my $uuid (keys %{ $$self{_CFG}{environments} }) {
            if ((!defined $$self{_CFG}{environments}{$uuid}{name})||($uuid eq '__PAC_SHELL__')) {
                next;
            }
            print "$uuid|";
            printf "%36s|", $$self{_CFG}{environments}{$uuid}{parent};
            printf "%5s|", ($$self{_CFG}{environments}{$uuid}{_is_group} ? 'GROUP' : '');
            printf "%15s|", (defined $$self{_CFG}{environments}{$uuid}{method} ? "$$self{_CFG}{environments}{$uuid}{method}" : '');
            printf "%s\n", $$self{_CFG}{environments}{$uuid}{name};
        }
        print '-'x36 . '|' . '-'x36 . '|' . '-'x5 . '|' . '-'x15 . '|' . '-'x21 . "\n";
        exit 0;
    }

    # Start iconified is option set or command line option --iconified
    if (($$self{_CFG}{defaults}{'start iconified'}) || (grep({ /^--iconified$/ } @{ $$self{_OPTS} }))) {
        $$self{_CMDLINETRAY} = 1;
    }

    # Check if startup password is required and validate

    if ($$self{_CFG}{'defaults'}{'use gui password'}) {
        my $pass;
        grep({ if (/^--password=(.+)$/) { $pass = $1; } } @{ $$self{_OPTS} });
        if (!defined $pass) {
            PACUtils::_splash(1, PACUtils::emoji('🔐 ') . _t('Waiting for password...'), $PAC_START_PROGRESS, $PAC_START_TOTAL);
            $pass = _wEnterValue(undef, _t('GUI Password Protection'), _t('Please, enter GUI Password...'), undef, 0, 'asbru-protected');
        }
        if (!defined $pass) {
            exit 0;
        }
        if (!$CIPHER->salt()) {
            $CIPHER->salt(pack('Q',$SALT));
        }
        if ($pass ne $CIPHER->decrypt_hex($$self{_CFG}{'defaults'}{'gui password'})) {
            _wMessage(undef, _t('ERROR: Wrong password!!'));
            exit 0;
        }
    }

    if (grep(/^--readonly$/, @{ $$self{_OPTS} })) {
        print "INFO: Starting '$0' in READ ONLY mode!\n";
        $$self{_READONLY} = 1;
    }

    # Gtk style (skip when following system theme to avoid forcing light palette)
    if ($$self{_USE_APP_CSS}) {
        my $css_provider = Gtk3::CssProvider->new();
        $css_provider->load_from_path("$THEME_DIR/asbru.css");
        # Guard deprecated Gdk::Screen usage (Wayland/GTK4 forward compatibility)
        eval {
            my $screen = Gtk3::Gdk::Screen::get_default(); # may be undef
            if ($screen) {
                Gtk3::StyleContext::add_provider_for_screen($screen, $css_provider, 600);
                $$self{_THEME_CSS_PROVIDER} = $css_provider; # Store for later replacement
            } else {
                # Fallback: apply provider to a dummy widget so rules cascade
                my $dummy = Gtk3::Window->new();
                $dummy->get_style_context->add_provider($css_provider, 600);
            }
            1;
        } or do { };
    } else {
        print STDERR "INFO: Skipping app CSS to honor system theme palette\n" if $$self{_VERBOSE};
    }
    # The gradient banner is part of the application identity: load it in
    # every theme mode so it does not depend on the app CSS being active.
    PACMain::_ensure_banner_css($self);
    # Load optional modern icon tweaks
    if (-f "$THEME_DIR/modern-icons.css") {
        my $css_icons = Gtk3::CssProvider->new();
        eval { $css_icons->load_from_path("$THEME_DIR/modern-icons.css"); };
        unless ($@) {
            eval {
                my $screen = Gtk3::Gdk::Screen::get_default();
                if ($screen) {
                    Gtk3::StyleContext::add_provider_for_screen($screen, $css_icons, 610);
                } else {
                    my $dummy = Gtk3::Window->new();
                    $dummy->get_style_context->add_provider($css_icons, 610);
                }
                1;
            } or do { };
        }
    }

    # Environment override still wins for quick testing
    if ($ENV{ASBRU_ICON_THEME}) {
        if ((!defined $$self{_CURRENT_SYSTEM_ICON_THEME}) || $$self{_CURRENT_SYSTEM_ICON_THEME} ne $ENV{ASBRU_ICON_THEME}) {
            my $ok = 0;
            eval {
                my $settings = Gtk3::Settings::get_default();
                if ($settings) {
                    $settings->set_property('gtk-icon-theme-name', $ENV{ASBRU_ICON_THEME});
                    $ok = 1;
                }
                1;
            } or do { };
            if ($ok) {
                eval { Gtk3::IconTheme::get_default()->rescan_if_needed(); };
                print STDERR "INFO: Icon theme override: $ENV{ASBRU_ICON_THEME} (ASBRU_ICON_THEME)\n";
                $$self{_CURRENT_SYSTEM_ICON_THEME} = $ENV{ASBRU_ICON_THEME};
            } else {
                print STDERR "WARN: Failed to apply icon theme '$ENV{ASBRU_ICON_THEME}' via settings\n" if $ENV{ASBRU_DEBUG};
            }
        }
    }
    if ($ENV{ASBRU_LARGE_ICONS}) {
        if ($$self{_GUI}{main}) {
            eval { $$self{_GUI}{main}->get_style_context()->add_class('asbru-large-icons'); 1 };
        } else {
            warn "WARN: main window not yet initialized for large icon class (will retry later)" if $ENV{ASBRU_DEBUG};
        }
        print STDERR "INFO: Large icon mode enabled (ASBRU_LARGE_ICONS)\n";
    }
    elsif (my $scale = $ENV{GDK_SCALE}) {
        if ($scale >= 2) {
            if ($$self{_GUI}{main}) {
                eval { $$self{_GUI}{main}->get_style_context()->add_class('asbru-large-icons'); 1 };
            } else {
                warn "WARN: main window not yet initialized for auto large icon class (will retry later)" if $ENV{ASBRU_DEBUG};
            }
            print STDERR "INFO: Auto large icons (GDK_SCALE=$scale)\n";
        }
    }

    # Setup known connection methods
    %{ $$self{_METHODS} } = _getMethods($self,$$self{_THEME});

    # Dynamically load the Tray icon class related to the current environment/settings
    if ($ENV{'ASBRU_DESKTOP'} eq 'unity') {
        print("INFO: Trying to loading Unity specific tray icon package...\n");
        $@ = '';
        $UNITY = 1;
        eval {
            require 'PACTrayUnity.pm';
        };
        if ($@) {
            $UNITY = 0;
        }
    }
    
    # AI-assisted modernization: Add Cosmic desktop detection (with opt-out)
    # NOTE: Actual module loading & object instantiation now deferred to _initGUI via _initCosmicEnvironment
    if ($ENV{ASBRU_DISABLE_COSMIC}) {
        print "INFO: Cosmic integration disabled (ASBRU_DISABLE_COSMIC set)\n";
    } else {
        eval {
            require 'PACCosmic.pm';
            if (PACCosmic::is_cosmic_desktop()) {
                $COSMIC = 1; # defer any logging until start() to keep single detection line
            }
        };
        if ($@) { print "WARNING: Cosmic detection failed: $@\n"; $COSMIC = 0; }
    }

    bless($self, $class);

    if ($$self{_VERBOSE} && $self->{_START_TS}) {
        my $elapsed = Time::HiRes::time() - $self->{_START_TS};
        push @{$self->{_PROFILE}}, sprintf('[%0.3f] total initialization', $elapsed);
        print STDERR "DIAG: Startup profile summary -> " . join(' | ', @{$self->{_PROFILE}}) . "\n";
    }

    return $self;
}

# DESTRUCTOR
sub DESTROY {
    my $self = shift;
    undef $self;
    return 1;
}

# Start GUI and launch connection
sub start {
    my $self = shift;

    $START_CALLS++;
    return 1 if $STARTED; # Prevent double initialization and duplicate logs

    # Re-evaluate desktop environment early and set $COSMIC flag (robust cosmic detection)
    my $detected_de = eval { PACCompat::detect_desktop_environment(1) } || 'unknown';
    $COSMIC = ($detected_de eq 'cosmic') ? 1 : 0;
    # Decide tray availability / messaging only once (avoid duplicate lines across multiple loads)
    if (!$DESKTOP_LOGGED) {
        if ($ENV{'ASBRU_DESKTOP'} =~ /gnome-shell/ && $ENV{'ASBRU_DESKTOP'} !~ /withtray/ && !$UNITY && !$COSMIC) {
            $STRAY = 0;
            print "INFO: Desktop environment detected: $detected_de\n";
            print "INFO: No tray available\n";
        } else {
            print "INFO: Desktop environment detected: $detected_de\n";
            if ($COSMIC) {
                print "INFO: Using Cosmic tray integration (initializing)\n";
            } else {
                my $label = $UNITY ? 'Unity AppIndicator' : 'legacy StatusIcon';
                print "INFO: Using $label tray integration\n";
            }
        }
    $DESKTOP_LOGGED = 1;
    $ENV{ASBRU_DESKTOP_DETECTED} = 1;
    }

    # Build the GUI (only first invocation reaches here due to $STARTED latch)
    PACUtils::_splash(1, PACUtils::emoji('🎨 ') . _t('Building GUI...'), ++$PAC_START_PROGRESS, $PAC_START_TOTAL);
    if (!$self->_initGUI()) {
        _splash(0);
        return 0;
    }

    # Build the Tree with the connections list
    PACUtils::_splash(1, PACUtils::emoji('🔗 ') . _t('Loading Connections...'), ++$PAC_START_PROGRESS, $PAC_START_TOTAL);
    $self->_loadTreeConfiguration('__PAC__ROOT__');

    # Enable tray menu
    $FUNCS{_TRAY}->set_tray_menu();

    PACUtils::_splash(1, PACUtils::emoji('✨ ') . _t('Finalizing...'), ++$PAC_START_PROGRESS, $PAC_START_TOTAL);

    $STARTED = 1; # Mark successful initialization

    # Automated test hook: auto-exit after N ms if ASBRU_AUTOTEST is set (avoid manual interaction during integration tests)
    if ($ENV{ASBRU_AUTOTEST} && $ENV{ASBRU_AUTOTEST} =~ /^(\d{2,6})$/) {
        my $delay = $1 + 0;
        Glib::Timeout->add($delay, sub { eval { $self->_quitProgram(); }; return 0; });
        print STDERR "INFO: Auto-test mode: will exit after ${delay}ms (ASBRU_AUTOTEST)\n" if $ENV{ASBRU_DEBUG};
    }

    # Setup callbacks
    $self->_setupCallbacks();

    # If version is lower than current, update and save the new one
    if ($APPVERSION gt $$self{_CFG}{defaults}{version}) {
        $$self{_CFG}{defaults}{version} = $APPVERSION;
        $self->_saveConfiguration();
    }

    # Load information about last expanded groups
    $self->_loadTreeExpanded();

    Gtk3::Gdk::notify_startup_complete();
    Glib::Idle->add(
        sub {
            _splash(0);
            return 0;
        }
    );

    # Show main interface
    if (!$$self{_CMDLINETRAY}) {
        $$self{_GUI}{main}->show_all();
        
        # Start automatic theme monitoring for tree widgets (Task 4.2)
        PACCompat::startTreeThemeMonitoring();
        
        if ($$self{_GUI}{hpane}) {
            $self->_applyPanePosition();
            Glib::Idle->add(sub { $self->_applyPanePosition(); return 0; });
            # The window is resized to its saved geometry shortly after being
            # shown; GtkPaned then rescales its children, so restore the saved
            # splitter ratio once more after the geometry has settled.
            Glib::Timeout->add(500, sub { $self->_applyPanePosition(); return 0; });
            Glib::Timeout->add(1500, sub { $self->_applyPanePosition(); return 0; });
        }
        # If system icon theme application was deferred, apply now (after realization) to reduce Gtk criticals
        if (defined $$self{_DEFER_SYSTEM_ICON_THEME}) {
            my $sys_theme = delete $$self{_DEFER_SYSTEM_ICON_THEME};
            Glib::Idle->add(sub {
                my $now = time;
                my $skip = 0;
                if (defined $$self{_CURRENT_SYSTEM_ICON_THEME} && $$self{_CURRENT_SYSTEM_ICON_THEME} eq $sys_theme) {
                    if (defined $$self{_LAST_SYSTEM_ICON_THEME_APPLY} && ($now - $$self{_LAST_SYSTEM_ICON_THEME_APPLY}) < 1) { $skip = 1; }
                }
                if (!$skip) {
                    my $applied = 0;
                    eval {
                        my $settings = Gtk3::Settings::get_default();
                        if ($settings) {
                            $settings->set_property('gtk-icon-theme-name', $sys_theme);
                            $applied = 1;
                        }
                        1;
                    } or do { };
                    if ($applied) {
                        $$self{_CURRENT_SYSTEM_ICON_THEME} = $sys_theme;
                        $$self{_LAST_SYSTEM_ICON_THEME_APPLY} = $now;
                        eval { Gtk3::IconTheme::get_default()->rescan_if_needed(); };
                        print STDERR "INFO: Applied deferred system icon theme '$sys_theme'\n" if $ENV{ASBRU_DEBUG};
                        eval { $self->_refresh_all_icons(); };
                    } else {
                        print STDERR "WARN: Deferred icon theme apply failed via settings for '$sys_theme'\n" if $ENV{ASBRU_DEBUG};
                    }
                }
                return 0;
            });
        }
    }

    # Apply Layout as early as possible
    $self->_ApplyLayout($$self{_CFG}{'defaults'}{'layout'});

    # Autostart selected connections
    my @idx;
    grep({ $$self{_CFG}{'environments'}{$_}{'startup launch'} and push(@idx, [ $_ ]); } keys %{ $$self{_CFG}{'environments'} });
    grep({ if (/^--start-uuid=(.+)$/) { my ($uuid, $clu) = split(':', $1); push(@idx, [ $uuid, undef, $clu // undef ]); } } @{ $$self{_OPTS} });
    $self->_launchTerminals(\@idx) if scalar(@idx);

    # Autostart Shell if so is configured
    if ($$self{_CFG}{'defaults'}{'autostart shell upon PAC start'}) {
        $$self{_GUI}{shellBtn}->clicked();
    }

    $$self{_GUI}{statistics}->update('__PAC__ROOT__', $$self{_CFG});

    # Is tray available (Gnome or Unity)?
    if (!$$self{_CFG}{defaults}{'start iconified'} && !$$self{_CMDLINETRAY}) {
        $$self{_GUI}{main}->present();
    } else {
        $self->_hideConnectionsList();
    }

    # Auto open "Edit" dialog
    foreach my $arg (@{ $$self{_OPTS} }) {
        if ($arg =~ /^--edit-uuid=(.+)$/go) {
            my $uuid = $1;
            my $path = $$self{_GUI}{treeConnections}->_getPath($uuid);
            if (($uuid eq '__PAC__ROOT__') || (!$path)) {
                next;
            }
            $$self{_GUI}{treeConnections}->expand_to_path($path);
            $$self{_GUI}{treeConnections}->set_cursor($path, undef, 0);
            $$self{_GUI}{connEditBtn}->clicked();
        }
    }

    # Auto start scripts
    grep({ /^--start-script=(.+)$/ and $$self{_SCRIPTS}->_execScript($1,$$self{_GUI}{main}); } @{ $$self{_OPTS} });

    # Auto start Shell
    grep({ /^--start-shell$/ and $$self{_GUI}{shellBtn}->clicked(); } @{ $$self{_OPTS} });

    # Auto start Quick Connect edit dialog
    grep({ /^--quick-conn$/ and $$self{_GUI}{connQuickBtn}->clicked(); } @{ $$self{_OPTS} });

    # Auto start Preferences dialog
    grep({ /^--preferences$/ and $$self{_GUI}{configBtn}->clicked(); } @{ $$self{_OPTS} });

    # Auto start Scripts window
    grep({ /^--scripts$/ and $$self{_GUI}{scriptsBtn}->clicked(); } @{ $$self{_OPTS} });

    # Goto GTK's event loop
    Gtk3->main();

    return 1;
}

# END: Define PUBLIC CLASS methods
###################################################################

###################################################################
# START: Define PRIVATE CLASS functions

# Purge the five legacy Compact-layout keys written by _ApplyLayout() in
# the compact-mode era (commit 30c7ecc "compact mode round 2"):
# 'lt tabs in main window', 'lt start iconified', 'lt close to tray',
# 'lt auto save' and 'layout traditional settings'.  Pure function: no
# $self, no config writes beyond the passed defaults hash; returns the
# number of removed keys (0..5).
# NOTE: the list MUST stay explicit - qw// splits on whitespace, so the
# old qw// form also purged the live single-word 'layout' key on every
# start (regression: the config was re-marked dirty each start, and the
# user got a "Configuration has changed. Save changes?" prompt on every
# exit even with auto-save enabled).
sub _purgeLegacyCompactKeys {
    my ($defaults) = @_;
    return 0 unless ref $defaults eq 'HASH';
    my $removed = 0;
    foreach my $k ('lt tabs in main window', 'lt start iconified',
                   'lt close to tray', 'lt auto save', 'layout traditional settings') {
        if (exists $defaults->{$k}) { delete $defaults->{$k}; $removed++; }
    }
    return $removed;
}

sub _initGUI {
    my $self = shift;

    # Prevent from creating the main window a second time
    if (defined $$self{_GUI}{main}) {
        return 0;
    }

    ############################################################################################
    # Create main window
    ############################################################################################
    # The main window is made of:
    #  - a "command panel" with tools buttons, connections list, favorites, etc.
    #  - a "connections panel" with info tab & tabbed connections
    ############################################################################################
    # AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{main} = create_window('toplevel', $APPNAME);
    if ($$self{_CFG}{defaults}{'tabs in main window'} && $$self{_CFG}{defaults}{'terminal support transparency'}) {
        _setWindowPaintable($$self{_GUI}{main});
    }

    # Normalize deprecated 'Compact' layout to 'Traditional'
    if (defined $$self{_CFG}{defaults}{layout} && $$self{_CFG}{defaults}{layout} eq 'Compact') {
        $$self{_CFG}{defaults}{layout} = 'Traditional';
        $$self{_CFG}{defaults}{'layout previous'} = 'Traditional';
        eval { $self->_saveConfiguration(); };
    }

    # Migration A (2025-08): Remove legacy Compact layout artifacts & restore tabbed Traditional behavior
    if (!$ENV{ASBRU_SKIP_TAB_MIGRATION} && !$$self{_READONLY}) {
        my $d = $$self{_CFG}{defaults};
        my $changed = 0;
        # Re-enable tabs if disabled due to previous Compact usage (heuristics: lt* keys present OR previous layout recorded as Compact)
        if ((defined $d->{'tabs in main window'} && !$d->{'tabs in main window'}) &&
            (exists $d->{'lt tabs in main window'} || (($d->{'layout previous'} // '') eq 'Compact'))) {
            $d->{'tabs in main window'} = 1; $changed = 1;
        }
        # Purge legacy Compact-related keys (exact multi-word list; the
        # qw// form would also purge the live 'layout' key)
        $changed = 1 if _purgeLegacyCompactKeys($d);
        if (defined $d->{'layout previous'} && $d->{'layout previous'} eq 'Compact') { delete $d->{'layout previous'}; $changed = 1; }
        if ($changed) {
            $d->{'migrated from compact'} = 1;
            if ($d->{'auto save'}) {
                # Persist the migration right away and keep the session CLEAN:
                # the save runs with $normal=0, which never clears the live
                # tmp.changed flag (_saveConfiguration only clears it when
                # $normal), so leaving it at 1 would make _quitProgram() prompt
                # "Configuration has changed. Save changes?" on every exit even
                # though the migration was already written to disk.  If the
                # local save fails, _saveConfiguration() shows its own error
                # dialog and the legacy keys stay on disk, so the migration
                # simply runs again on the next start (no silent loss); a
                # failed remote copy alone keeps the local save and only warns.
                $self->_saveConfiguration(undef, 0);
                $$self{_CFG}{tmp}{changed} = 0;
            } else {
                # Manual save mode: keep the dirty flag so the user can save
                # manually (or is prompted on exit) - unchanged semantics.
                $$self{_CFG}{tmp}{changed} = 1;
            }
        }
    }

    # DevNote: would be nice to have this inside the theme itself
    if ($$self{_THEME} =~ /dark/) {
        _setDefaultRGBA(56,56,56,1);
    } else {
        _setDefaultRGBA(240,240,240,1);
    }

    # Create a main horizontal box - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{hpane} = create_paned('horizontal');
    $$self{_GUI}{hpane}->set_wide_handle(1);  # DevNote: if not set, text selection in a terminal will not be possible near the handle
    $$self{_GUI}{main}->add($$self{_GUI}{hpane});

    # Create a vboxCommandPanel: actions, connections and other tools - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{vboxCommandPanel} = create_box('vertical', 0);
    $$self{_GUI}{vboxCommandPanel}->set_size_request(200, -1);
    # Ensure layout key is always defined (migration may have removed legacy Compact entry)
    if (!defined $$self{_CFG}{defaults}{layout}) {
        $$self{_CFG}{defaults}{layout} = 'Traditional';
    }
    if ($$self{_CFG}{defaults}{'tree on right side'}) {
        $$self{_GUI}{hpane}->pack2($$self{_GUI}{vboxCommandPanel}, 0, 0);
    } else {
        $$self{_GUI}{hpane}->pack1($$self{_GUI}{vboxCommandPanel}, 0, 0);
    }

    # Create a hbuttonbox1: add, rename, delete, etc... - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{hbuttonbox1} = create_box('horizontal', 0);
    $$self{_GUI}{hbuttonbox1}->get_style_context()->add_class('asbru-actionbar');
    $$self{_GUI}{vboxCommandPanel}->pack_start($$self{_GUI}{hbuttonbox1}, 0, 1, 0);

    # Create "Add Group" button (symbolic)
    $$self{_GUI}{groupAddBtn} = create_button();
    $$self{_GUI}{groupAddBtn}->set_image(PACIcons::icon_image('asbru-group-add'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{groupAddBtn}, 1, 1, 0);
    $$self{_GUI}{groupAddBtn}->set('can-focus' => 0);
    $$self{_GUI}{groupAddBtn}->get_style_context()->add_class("button-cp");
    $$self{_GUI}{groupAddBtn}->set_tooltip_text(_t('Add a new group in the selected node'));

    # Create "Add Connection" button (symbolic)
    $$self{_GUI}{connAddBtn} = create_button();
    $$self{_GUI}{connAddBtn}->set_image(PACIcons::icon_image('add','asbru-node-add'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{connAddBtn}, 1, 1, 0);
    $$self{_GUI}{connAddBtn}->set('can-focus' => 0);
    $$self{_GUI}{connAddBtn}->get_style_context()->add_class("button-cp");
    $$self{_GUI}{connAddBtn}->set_tooltip_text(_t('Add a new connection in the selected node'));

    # Create "Edit" button (symbolic)
    $$self{_GUI}{connEditBtn} = create_button();
    $$self{_GUI}{connEditBtn}->set_image(PACIcons::icon_image('edit','gtk-edit'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{connEditBtn}, 1, 1, 0);
    $$self{_GUI}{connEditBtn}->set('can-focus' => 0);
    $$self{_GUI}{connEditBtn}->get_style_context()->add_class("button-cp");
    $$self{_GUI}{connEditBtn}->set_tooltip_text(_t('Edit the currently selected node'));

    # Create "Rename" button (text caret icon, distinct from the Edit pencil)
    $$self{_GUI}{nodeRenBtn} = create_button();
    $$self{_GUI}{nodeRenBtn}->set_image(PACIcons::icon_image('rename','insert-text-symbolic'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{nodeRenBtn}, 1, 1, 0);
    $$self{_GUI}{nodeRenBtn}->set('can-focus' => 0);
    $$self{_GUI}{nodeRenBtn}->get_style_context()->add_class("button-cp");
    $$self{_GUI}{nodeRenBtn}->set_tooltip_text(_t('Rename the currently selected node'));

    # Create "Delete" button (symbolic)
    $$self{_GUI}{nodeDelBtn} = create_button();
    $$self{_GUI}{nodeDelBtn}->set_image(PACIcons::icon_image('delete','gtk-delete'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{nodeDelBtn}, 1, 1, 0);
    $$self{_GUI}{nodeDelBtn}->set('can-focus' => 0);
    $$self{_GUI}{nodeDelBtn}->get_style_context()->add_class("button-cp");
    $$self{_GUI}{nodeDelBtn}->set_sensitive(0);
    $$self{_GUI}{nodeDelBtn}->set_tooltip_text(_t('Delete the selected node(s)'));

    # Removed Compact layout decoration stripping to retain standard window controls

    # Put a notebook for connections, favourites and history - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{nbTree} = create_notebook();
    $$self{_GUI}{vboxCommandPanel}->pack_start($$self{_GUI}{nbTree}, 1, 1, 0);
    $$self{_GUI}{nbTree}->set_scrollable(1);

    # Create a scrolled1 scrolled window to contain the connections tree - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{scroll1} = create_scrolled_window();
    $$self{_GUI}{scroll1}->set_overlay_scrolling($$self{_CFG}{'defaults'}{'tree overlay scrolling'});
    $$self{_GUI}{nbTreeTab} = create_box('horizontal', 0);
    $$self{_GUI}{nbTreeTabLabel} = create_label();
    
    # Fix GTK critical error: ensure icon has no parent before packing
    eval {
        my $tree_icon = PACIcons::icon_image('asbru-tab');
        if ($tree_icon) {
            # Check if icon already has a parent and remove it if necessary
            if (my $parent = $tree_icon->get_parent()) {
                $parent->remove($tree_icon);
            }
            $$self{_GUI}{nbTreeTab}->pack_start($tree_icon, 0, 1, 0);
        }
    };
    if ($$self{_CFG}{'defaults'}{'layout'} ne 'Compact') {
        $$self{_GUI}{nbTreeTab}->pack_start($$self{_GUI}{nbTreeTabLabel}, 0, 1, 0);
    }
    $$self{_GUI}{nbTreeTab}->set_tooltip_text(_t('Connection Tree'));
    $$self{_GUI}{nbTreeTab}->show_all();
    $$self{_GUI}{nbTree}->append_page($$self{_GUI}{scroll1}, $$self{_GUI}{nbTreeTab});
    $$self{_GUI}{nbTree}->set_tab_reorderable($$self{_GUI}{scroll1}, 1);
    $$self{_GUI}{scroll1}->set_policy('automatic', 'automatic');

    # Create a treeConnections treeview for connections
    $$self{_GUI}{treeConnections} = PACTree->new(
        'Icon:' => 'pixbuf',
        'Name:' => 'hidden',
        'UUID:' => 'hidden',
        'List:' => 'image_text',
    );
    $$self{_GUI}{scroll1}->add($$self{_GUI}{treeConnections});
    $$self{_GUI}{treeConnections}->set_enable_tree_lines($$self{_CFG}{'defaults'}{'enable tree lines'});
    $$self{_GUI}{treeConnections}->set_headers_visible(0);
    $$self{_GUI}{treeConnections}->set_enable_search(0);
    $$self{_GUI}{treeConnections}->set_has_tooltip(1);
    $$self{_GUI}{treeConnections}->set_grid_lines('GTK_TREE_VIEW_GRID_LINES_NONE');
    
    # Apply theme-aware styling to connection tree (Task 4.1)
    PACCompat::registerTreeWidgetForThemeUpdates($$self{_GUI}{treeConnections});
    
    # Set custom CSS class for better theme targeting
    $$self{_GUI}{treeConnections}->get_style_context()->add_class('asbru-connection-tree');
    # Implement a "TreeModelSort" to auto-sort the data
    $$self{_GUI}{treeConnections}->set_model(SortedTreeStore->create($$self{_GUI}{treeConnections}->get_model(), $$self{_CFG}, $$self{_VERBOSE}));
    $$self{_GUI}{treeConnections}->get_selection()->set_mode('GTK_SELECTION_MULTIPLE');

    @{$$self{_GUI}{treeConnections}{'data'}}=(
        {
            value => [ $GROUPICON_ROOT, $self->__treeBuildNodeName('__PAC__ROOT__', _t('My Connections')), '__PAC__ROOT__' ],
            children => []
        }
    );

    $$self{_GUI}{_vboxSearch} = create_box('vertical', 0);
    $$self{_GUI}{vboxCommandPanel}->pack_start($$self{_GUI}{_vboxSearch}, 0, 1, 0);

    $$self{_GUI}{_entrySearch} = create_entry();
    $$self{_GUI}{_vboxSearch}->pack_start($$self{_GUI}{_entrySearch}, 0, 1, 0);
    $$self{_GUI}{_entrySearch}->grab_focus();

    $$self{_GUI}{_hboxSearch} = create_box('horizontal', 0);
    $$self{_GUI}{_vboxSearch}->pack_start($$self{_GUI}{_hboxSearch}, 0, 1, 0);

    $$self{_GUI}{_btnPrevSearch} = create_button(_t('Previous'));
    $$self{_GUI}{_btnPrevSearch}->set_image(PACIcons::icon_image('previous','gtk-media-previous'));
    $$self{_GUI}{_hboxSearch}->pack_start($$self{_GUI}{_btnPrevSearch}, 0, 1, 0);
    $$self{_GUI}{_btnPrevSearch}->set('can_focus', 0);
    $$self{_GUI}{_btnPrevSearch}->set_sensitive(0);

    $$self{_GUI}{_btnNextSearch} = create_button(_t('Next'));
    $$self{_GUI}{_btnNextSearch}->set_image(PACIcons::icon_image('next','gtk-media-next'));
    $$self{_GUI}{_hboxSearch}->pack_start($$self{_GUI}{_btnNextSearch}, 0, 1, 0);
    $$self{_GUI}{_btnNextSearch}->set('can_focus', 0);
    $$self{_GUI}{_btnNextSearch}->set_sensitive(0);

    $$self{_GUI}{_rbSearchName} = create_radio_button(undef, _t('Name'));
    $$self{_GUI}{_rbSearchName}->set('can-focus', 0);
    $$self{_GUI}{_vboxSearch}->pack_start($$self{_GUI}{_rbSearchName}, 0, 1, 0);
    $$self{_GUI}{_rbSearchHost} = create_radio_button($$self{_GUI}{_rbSearchName}, _t('IP / Host'));
    $$self{_GUI}{_rbSearchHost}->set('can-focus', 0);
    $$self{_GUI}{_vboxSearch}->pack_start($$self{_GUI}{_rbSearchHost}, 0, 1, 0);
    $$self{_GUI}{_rbSearchDesc} = create_radio_button($$self{_GUI}{_rbSearchName}, _t('Description'));
    $$self{_GUI}{_rbSearchDesc}->set('can-focus', 0);
    $$self{_GUI}{_vboxSearch}->pack_start($$self{_GUI}{_rbSearchDesc}, 0, 1, 0);

    # Create a scrolled2 scrolled window to contain the favourites tree - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{scroll2} = create_scrolled_window();
    $$self{_GUI}{nbFavTab} = create_box('horizontal', 0);
    $$self{_GUI}{nbFavTabLabel} = create_label();
    
    # Fix GTK critical error for favourites icon
    eval {
        my $fav_icon = PACIcons::icon_image('favourite_on','asbru-favourite-on');
        if ($fav_icon) {
            if (my $parent = $fav_icon->get_parent()) {
                $parent->remove($fav_icon);
            }
            $$self{_GUI}{nbFavTab}->pack_start($fav_icon, 0, 1, 0);
        }
    };
    if ($$self{_CFG}{'defaults'}{'layout'} ne 'Compact') {
        $$self{_GUI}{nbFavTab}->pack_start($$self{_GUI}{nbFavTabLabel}, 0, 1, 0);
    }
    $$self{_GUI}{nbFavTab}->set_tooltip_text(_t('Favourites'));
    $$self{_GUI}{nbFavTab}->show_all();
    $$self{_GUI}{nbTree}->append_page($$self{_GUI}{scroll2}, $$self{_GUI}{nbFavTab});
    $$self{_GUI}{nbTree}->set_tab_reorderable($$self{_GUI}{scroll2}, 1);
    $$self{_GUI}{scroll2}->set_shadow_type('none');
    $$self{_GUI}{scroll2}->set_policy('automatic', 'automatic');

    # Create treeFavourites
    $$self{_GUI}{treeFavourites} = PACTree->new(
        'Icon:' => 'pixbuf',
        'Name:' => 'markup',
        'UUID:' => 'hidden',
    );
    $$self{_GUI}{scroll2}->add($$self{_GUI}{treeFavourites});

    # Implement a "TreeModelSort" to auto-sort the data
    $$self{_GUI}{treeFavourites}->set_model(SortedTreeStore->create($$self{_GUI}{treeFavourites}->get_model(), $$self{_CFG}, $$self{_VERBOSE}));

    $$self{_GUI}{treeFavourites}->set_enable_tree_lines(0);
    $$self{_GUI}{treeFavourites}->set_show_expanders(0);
    $$self{_GUI}{treeFavourites}->set_headers_visible(0);
    $$self{_GUI}{treeFavourites}->set_enable_search(0);
    $$self{_GUI}{treeFavourites}->set_has_tooltip(1);
    $$self{_GUI}{treeFavourites}->get_selection()->set_mode('GTK_SELECTION_MULTIPLE');
    
    # Apply theme-aware styling to favourites tree (Task 4.1)
    PACCompat::registerTreeWidgetForThemeUpdates($$self{_GUI}{treeFavourites});
    
    # Set custom CSS class for better theme targeting
    $$self{_GUI}{treeFavourites}->get_style_context()->add_class('asbru-connection-tree');

    # Create a scrolled3 scrolled window to contain the history tree - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{scroll3} = create_scrolled_window();
    $$self{_GUI}{nbHistTab} = create_box('horizontal', 0);
    $$self{_GUI}{nbHistTabLabel} = create_label();
    
    # Fix GTK critical error for history icon
    eval {
        my $hist_icon = PACIcons::icon_image('history','asbru-history');
        if ($hist_icon) {
            if (my $parent = $hist_icon->get_parent()) {
                $parent->remove($hist_icon);
            }
            $$self{_GUI}{nbHistTab}->pack_start($hist_icon, 0, 1, 0);
        }
    };
    if ($$self{_CFG}{'defaults'}{'layout'} ne 'Compact') {
        $$self{_GUI}{nbHistTab}->pack_start($$self{_GUI}{nbHistTabLabel}, 0, 1, 0);
    }
    $$self{_GUI}{nbHistTab}->set_tooltip_text(_t('Connection History'));
    $$self{_GUI}{nbHistTab}->show_all();
    $$self{_GUI}{nbTree}->append_page($$self{_GUI}{scroll3}, $$self{_GUI}{nbHistTab});
    $$self{_GUI}{nbTree}->set_tab_reorderable($$self{_GUI}{scroll3}, 1);
    $$self{_GUI}{scroll3}->set_shadow_type('none');
    $$self{_GUI}{scroll3}->set_policy('automatic', 'automatic');

    # Create treeHistory
    $$self{_GUI}{treeHistory} = PACTree->new(
        'Icon:' => 'pixbuf',
        'Name:' => 'markup',
        'UUID:' => 'hidden',
        'Last:' => 'text',
    );
    $$self{_GUI}{scroll3}->add($$self{_GUI}{treeHistory});
    $$self{_GUI}{treeHistory}->set_enable_tree_lines(0);
    $$self{_GUI}{treeHistory}->set_show_expanders(0);
    $$self{_GUI}{treeHistory}->set_headers_visible(0);
    $$self{_GUI}{treeHistory}->set_enable_search(0);
    $$self{_GUI}{treeHistory}->set_has_tooltip(1);
    
    # Apply theme-aware styling to history tree (Task 4.1)
    PACCompat::registerTreeWidgetForThemeUpdates($$self{_GUI}{treeHistory});

    $$self{_GUI}{vboxclu} = create_box('vertical', 0);

    if ($$self{_CFG}{'defaults'}{'layout'} ne 'Compact') {
        $$self{_GUI}{btneditclu} = create_button(_t(' Manage Clusters'));
        $$self{_GUI}{vboxclu}->pack_start($$self{_GUI}{btneditclu}, 0, 1, 0);
    $$self{_GUI}{btneditclu}->set_image(PACIcons::icon_image('asbru-cluster-manager2'));
        $$self{_GUI}{btneditclu}->set('can-focus', 0);
    }

    # Create a scrolledclu scrolled window to contain the clusters tree - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{scrolledclu} = create_scrolled_window();
    $$self{_GUI}{nbCluTab} = create_box('horizontal', 0);
    $$self{_GUI}{nbCluTabLabel} = create_label();
    
    # Fix GTK critical error for cluster icon
    eval {
        my $clu_icon = PACIcons::icon_image('asbru-cluster-manager');
        if ($clu_icon) {
            if (my $parent = $clu_icon->get_parent()) {
                $parent->remove($clu_icon);
            }
            $$self{_GUI}{nbCluTab}->pack_start($clu_icon, 0, 1, 0);
        }
    };
    if ($$self{_CFG}{'defaults'}{'layout'} ne 'Compact') {
        $$self{_GUI}{nbCluTab}->pack_start($$self{_GUI}{nbCluTabLabel}, 0, 1, 0);
    }
    $$self{_GUI}{nbCluTab}->set_tooltip_text(_t('Clusters'));
    $$self{_GUI}{nbCluTab}->show_all();
    $$self{_GUI}{vboxclu}->pack_start($$self{_GUI}{scrolledclu}, 1, 1, 0);
    $$self{_GUI}{nbTree}->append_page($$self{_GUI}{vboxclu}, $$self{_GUI}{nbCluTab});
    $$self{_GUI}{nbTree}->set_tab_reorderable($$self{_GUI}{vboxclu}, 1);
    $$self{_GUI}{scrolledclu}->set_shadow_type('none');
    $$self{_GUI}{scrolledclu}->set_policy('automatic', 'automatic');

    # Create treeClusters
    $$self{_GUI}{treeClusters} = PACTree->new(
        'Icon:' => 'pixbuf',
        'Name:' => 'markup'
    );
    $$self{_GUI}{scrolledclu}->add($$self{_GUI}{treeClusters});
    $$self{_GUI}{treeClusters}->set_enable_tree_lines(0);
    $$self{_GUI}{treeClusters}->set_show_expanders(0);
    $$self{_GUI}{treeClusters}->set_headers_visible(0);
    $$self{_GUI}{treeClusters}->set_enable_search(0);
    $$self{_GUI}{treeClusters}->set_has_tooltip(0);
    
    # Apply theme-aware styling to clusters tree (Task 4.1)
    PACCompat::registerTreeWidgetForThemeUpdates($$self{_GUI}{treeClusters});

    # Create a hbox0: exec and clusters - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{hbox0} = create_box('vertical', 0);
    $$self{_GUI}{vboxCommandPanel}->pack_start($$self{_GUI}{hbox0}, 0, 1, 0);

    $$self{_GUI}{hboxsearchstart} = create_box('horizontal', 0);
    $$self{_GUI}{hboxsearchstart}->get_style_context()->add_class('asbru-actionbar');
    $$self{_GUI}{hbox0}->pack_start($$self{_GUI}{hboxsearchstart}, 0, 1, 0);

    # Create a "Search" button
    $$self{_GUI}{connSearch} = create_button();
    $$self{_GUI}{hboxsearchstart}->pack_start($$self{_GUI}{connSearch}, 0, 1, 0);
    $$self{_GUI}{connSearch}->set_image(PACIcons::icon_image('search','gtk-find'));
    $$self{_GUI}{connSearch}->set('can-focus' => 0);
    $$self{_GUI}{connSearch}->set_tooltip_text(_t('Start interactive search for connections'));

    # Create "Start" button
    $$self{_GUI}{connExecBtn} = create_button(_t('Connect'));
    $$self{_GUI}{hboxsearchstart}->pack_start($$self{_GUI}{connExecBtn}, 1, 1, 0);
    $$self{_GUI}{connExecBtn}->set_image(PACIcons::icon_image('connect','gtk-connect'));
    $$self{_GUI}{connExecBtn}->set('can-focus' => 0);
    $$self{_GUI}{connExecBtn}->set_tooltip_text(_t('Start selected terminals/groups'));

    # Create "Quick Connect" button
    $$self{_GUI}{connQuickBtn} = create_button();
    $$self{_GUI}{hboxsearchstart}->pack_start($$self{_GUI}{connQuickBtn}, 0, 1, 0);
    $$self{_GUI}{connQuickBtn}->set_image(PACIcons::icon_image('connect','asbru-quick-connect'));
    $$self{_GUI}{connQuickBtn}->set('can-focus' => 0);
    $$self{_GUI}{connQuickBtn}->set_tooltip_text(_t('Start a new connection, without saving it'));

    # Create "Favourite" button
    $$self{_GUI}{connFavourite} = create_toggle_button();
    $$self{_GUI}{hboxsearchstart}->pack_start($$self{_GUI}{connFavourite}, 1, 1, 0);
    $$self{_GUI}{connFavourite}->set_image(PACIcons::icon_image('favourite_off','gtk-about'));
    $$self{_GUI}{connFavourite}->set('can-focus' => 0);
    $$self{_GUI}{connFavourite}->set_tooltip_text(_t('Add to/remove from favourites connections list'));

    $$self{_GUI}{hboxclusters} = create_box('horizontal', 0);
    $$self{_GUI}{hboxclusters}->get_style_context()->add_class('asbru-actionbar');
    $$self{_GUI}{hbox0}->pack_start($$self{_GUI}{hboxclusters}, 0, 1, 0);

    # Create "Clusters" button
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{clusterBtn} = create_button();
        $$self{_GUI}{clusterBtn}->get_style_context()->add_class("button-cp");
    } else {
        $$self{_GUI}{clusterBtn} = create_button(_t('Clusters'));
    }
    $$self{_GUI}{hboxclusters}->pack_start($$self{_GUI}{clusterBtn}, 1, 1, 0);
    $$self{_GUI}{clusterBtn}->set_image(PACIcons::icon_image('asbru-cluster-manager2'));
    $$self{_GUI}{clusterBtn}->set('can-focus' => 0);
    $$self{_GUI}{clusterBtn}->set_tooltip_text(_t('Open the Clusters Administration Console'));

    # Create "Scripts" button
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{scriptsBtn} = create_button();
    } else {
        $$self{_GUI}{scriptsBtn} = create_button(_t('Scripts'));
    }
    $$self{_GUI}{hboxclusters}->pack_start($$self{_GUI}{scriptsBtn}, 1, 1, 0);
    $$self{_GUI}{scriptsBtn}->set_image(PACIcons::icon_image('text-x-script','asbru-script'));
    $$self{_GUI}{scriptsBtn}->set('can-focus' => 0);
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{scriptsBtn}->get_style_context()->add_class("button-cp");
    }
    $$self{_GUI}{scriptsBtn}->set_tooltip_text(_t('Open the Scripts Administration Console'));

    # Create "Clusters" button
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{pccBtn} = create_button();
        $$self{_GUI}{pccBtn}->get_style_context()->add_class("button-cp");
    } else {
        $$self{_GUI}{pccBtn} = create_button(_t('PCC'));
    }
    $$self{_GUI}{hboxclusters}->pack_start($$self{_GUI}{pccBtn}, 1, 1, 0);
    $$self{_GUI}{pccBtn}->set_image(PACIcons::icon_image('applications-system','gtk-justify-fill'));
    $$self{_GUI}{pccBtn}->set('can-focus' => 0);
    $$self{_GUI}{pccBtn}->set_tooltip_text(_t("Open the Power Clusters Controller:\nexecute commands in every clustered terminal from this single window"));

    # Create a vbox for info tab, connections (if tabbed) and button bar
    # Desired layout:
    #  - When tree on left (default): command panel (non-expand) LEFT (pack1, expand=0), connections panel RIGHT (pack2, expand=1)
    #  - When tree on right: command panel (non-expand) RIGHT (pack2, expand=0), connections panel LEFT (pack1, expand=1)
    $$self{_GUI}{vboxConnectionPanel} = create_box('vertical', 0);
    if ($$self{_CFG}{defaults}{'tree on right side'}) {
        # command panel already packed as pack2 earlier; put connections as pack1 expand=1
        $$self{_GUI}{hpane}->pack1($$self{_GUI}{vboxConnectionPanel}, 1, 0);
    } else {
        # standard: command panel packed as pack1 earlier; put connections as pack2 expand=1
        $$self{_GUI}{hpane}->pack2($$self{_GUI}{vboxConnectionPanel}, 1, 0);
    }
    $$self{_GUI}{vboxConnectionPanel}->show_all();

    # Create a notebook for info tab and connections - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{nbConnectionPanel} = create_notebook();
    $$self{_GUI}{vboxConnectionPanel}->pack_start($$self{_GUI}{nbConnectionPanel}, 1, 1, 0);
    $$self{_GUI}{nbConnectionPanel}->set_scrollable(1);
    $$self{_GUI}{nbConnectionPanel}->set_tab_pos($$self{_CFG}{'defaults'}{'tabs position'});

    my $tablbl = create_box('horizontal', 0);
    $tablbl->pack_start(create_label(_t('Info ')), 0, 1, 0);
    # Use current theme's information icon for Info tab
    $$self{_GUI}{_TABIMG} = PACIcons::icon_image('info','dialog-information');
    $tablbl->pack_start($$self{_GUI}{_TABIMG}, 0, 1, 0);
    $tablbl->show_all();

    # Create a vboxInfo: description - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{vboxInfo} = create_box('vertical', 0);
    $$self{_GUI}{nbConnectionPanel}->append_page($$self{_GUI}{vboxInfo}, $tablbl);

    # Create a scrolled2 scrolled window to contain the description textview - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{scrollDescription} = create_scrolled_window();
    $$self{_GUI}{vboxInfo}->pack_start($$self{_GUI}{scrollDescription}, 1, 1, 0);
    $$self{_GUI}{scrollDescription}->set_policy('automatic', 'automatic');
    $$self{_GUI}{scrollDescription}->set_shadow_type('GTK_SHADOW_IN');
    $$self{_GUI}{scrollDescription}->set_border_width(5);

    # Create descView as a gtktextview with descBuffer
    $$self{_GUI}{descBuffer} = Gtk3::TextBuffer->new();
    $$self{_GUI}{descView} = create_text_view_with_buffer($$self{_GUI}{descBuffer});
    $$self{_GUI}{descView}->set_border_width(5);
    $$self{_GUI}{scrollDescription}->add($$self{_GUI}{descView});
    $$self{_GUI}{descView}->set_wrap_mode('GTK_WRAP_WORD');
    $$self{_GUI}{descView}->set_sensitive(1);
    $$self{_GUI}{descView}->drag_dest_unset();
    $$self{_GUI}{descView}->modify_font(Pango::FontDescription::from_string('monospace'));

    # Create a frameStatistics for statistics
    $$self{_GUI}{frameStatistics} = create_frame(_t('STATISTICS '));
    $$self{_GUI}{frameStatistics}->set_border_width(5);
    $$self{_GUI}{frameStatistics}->set_shadow_type('GTK_SHADOW_NONE');
    $$self{_GUI}{frameStatisticslbl} = create_label();
    $$self{_GUI}{frameStatisticslbl}->set_markup(_t('<b>STATISTICS</b> '));
    $$self{_GUI}{frameStatistics}->set_label_widget($$self{_GUI}{frameStatisticslbl});
    $$self{_GUI}{statistics} = $$self{_SCREENSHOTS} = PACStatistics->new();
    $$self{_GUI}{frameStatistics}->add($$self{_GUI}{statistics}->{container});
    $$self{_GUI}{ebFrameStatistics} = Gtk3::EventBox->new(); # required to get motion events
    $$self{_GUI}{ebFrameStatistics}->add_events('GDK_POINTER_MOTION_MASK');
    $$self{_GUI}{ebFrameStatistics}->add($$self{_GUI}{frameStatistics});
    $$self{_GUI}{vboxInfo}->pack_start($$self{_GUI}{ebFrameStatistics}, 0, 1, 0);

    # Create a frameScreenshot for screenshot
    $$self{_GUI}{frameScreenshots} = create_frame(_t('SCREENSHOTS '));
    $$self{_GUI}{frameScreenshots}->set_border_width(5);
    $$self{_GUI}{frameScreenshots}->set_shadow_type('GTK_SHADOW_NONE');
    $$self{_GUI}{frameScreenshotslbl} = create_label();
    $$self{_GUI}{frameScreenshotslbl}->set_markup(_t('<b>SCREENSHOTS</b> '));
    $$self{_GUI}{frameScreenshots}->set_label_widget($$self{_GUI}{frameScreenshotslbl});
    $$self{_GUI}{screenshots} = $$self{_SCREENSHOTS} = PACScreenshots->new();
    $$self{_GUI}{frameScreenshots}->add($$self{_GUI}{screenshots}->{container});
    $$self{_GUI}{ebFrameScreenshots} = Gtk3::EventBox->new(); # required to get motion events
    $$self{_GUI}{ebFrameScreenshots}->add_events('GDK_POINTER_MOTION_MASK');
    $$self{_GUI}{ebFrameScreenshots}->add($$self{_GUI}{frameScreenshots});
    $$self{_GUI}{vboxInfo}->pack_start($$self{_GUI}{ebFrameScreenshots}, 0, 1, 0);

    # Create a hbuttonbox1: show/hide, WOL, Shell, Preferences, etc... - AI-assisted modernization: Updated for GTK4 compatibility
    $$self{_GUI}{hbuttonbox1} = create_box('horizontal', 0);
    $$self{_GUI}{vboxConnectionPanel}->pack_start($$self{_GUI}{hbuttonbox1}, 0, 1, 0);

    # Create "Hide command panel" button
    $$self{_GUI}{showConnBtn} = Gtk3::ToggleButton->new();
    $$self{_GUI}{showConnBtn}->set_image(PACIcons::icon_image('asbru-treelist'));
    $$self{_GUI}{showConnBtn}->set_active(1);
    $$self{_GUI}{showConnBtn}->set('can-focus' => 0);
    $$self{_GUI}{showConnBtn}->set_tooltip_text(_t('Show/Hide connections tree panel'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{showConnBtn}, 0, 1, 0);

    # Create "Wake on LAN" button
    $$self{_GUI}{wolBtn} = create_button(_t('Wake On Lan'));
    $$self{_GUI}{wolBtn}->set_image(PACIcons::icon_image('connect','asbru-wol'));
    $$self{_GUI}{wolBtn}->set_always_show_image(1);
    $$self{_GUI}{wolBtn}->set('can-focus' => 0);
    $$self{_GUI}{wolBtn}->set_tooltip_text(_t('Start the "Wake On LAN" utility window'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{wolBtn}, 1, 1, 0);

    # Create "Local Shell" button
    $$self{_GUI}{shellBtn} = create_button();
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{hboxclusters}->pack_start($$self{_GUI}{shellBtn}, 1, 1, 0);
    } else {
        $$self{_GUI}{shellBtn}->set_label(_t('Local shell'));
        $$self{_GUI}{shellBtn}->set_always_show_image(1);
        $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{shellBtn}, 1, 1, 0);
    }
    $$self{_GUI}{shellBtn}->set_image(PACIcons::icon_image('shell','asbru-shell'));
    $$self{_GUI}{shellBtn}->set('can-focus' => 0);
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{shellBtn}->get_style_context()->add_class("button-cp");
    }
    $$self{_GUI}{shellBtn}->set_tooltip_text(_t('Launch new local shell'));

    # Create "Preferences" button
    $$self{_GUI}{configBtn} = create_button();
    $$self{_GUI}{configBtn}->get_style_context()->add_class("button-cp");
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{hboxclusters}->pack_start($$self{_GUI}{configBtn}, 1, 1, 0);
    } else {
        $$self{_GUI}{configBtn}->set_label(_t('Preferences'));
        $$self{_GUI}{configBtn}->set_always_show_image(1);
        $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{configBtn}, 1, 1, 0);
    }
    $$self{_GUI}{configBtn}->set_image(PACIcons::icon_image('settings','gtk-preferences'));
    $$self{_GUI}{configBtn}->set('can-focus' => 0);
    $$self{_GUI}{configBtn}->set_tooltip_text(_t('Open the general preferences control'));

    # Create "Save" button
    $$self{_GUI}{saveBtn} = create_button(_t('Save'));
    $$self{_GUI}{saveBtn}->set_always_show_image(1);
    $$self{_GUI}{saveBtn}->set_image(PACIcons::icon_image('save','gtk-save'));
    $$self{_GUI}{saveBtn}->set('can-focus' => 0);
    $$self{_GUI}{saveBtn}->set_sensitive(0);
    $$self{_GUI}{saveBtn}->set_tooltip_text(_t('Save the latest configuration changes, see also the "Automatically save every configuration change" field under "Preferences"->"Main Options"'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{saveBtn}, 1, 1, 0);

    # Sync the button with the startup state (READ ONLY / auto save / manual)
    # so it no longer shows a plain "Save" until the first user action.
    $self->_syncSaveButtonState();

    # Create "Lock/Unlock" button
    $$self{_GUI}{lockApplicationBtn} = Gtk3::ToggleButton->new();
    # Clear icon cache for fresh lock icons
    PACIcons::clear_cache();
    $$self{_GUI}{lockApplicationBtn}->set_image(PACIcons::icon_image('lock_off','changes-allow'));
    eval { $$self{_GUI}{lockApplicationBtn}->set_always_show_image(1); };
    $$self{_GUI}{lockApplicationBtn}->set_active(0);
    $$self{_GUI}{lockApplicationBtn}->set('can-focus' => 0);
    $$self{_GUI}{lockApplicationBtn}->set_tooltip_text(_t('Password [un]lock GUI. In order to use this functionality, check the "Protect with password" field under "Preferences"->"Main Options"'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{lockApplicationBtn}, 0, 1, 0);

    # Create "About" button
    $$self{_GUI}{aboutBtn} = create_button();
    $$self{_GUI}{aboutBtn}->set_image(PACIcons::icon_image('about','gtk-about'));
    $$self{_GUI}{aboutBtn}->set('can-focus' => 0);
    $$self{_GUI}{aboutBtn}->set_tooltip_text(_t('Show the *so needed* "About" dialog'));
    $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{aboutBtn}, 0, 1, 0);

    # Create "Quit" button
    $$self{_GUI}{quitBtn} = create_button();
    $$self{_GUI}{quitBtn}->get_style_context()->add_class("button-cp");
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{hboxclusters}->pack_start($$self{_GUI}{quitBtn}, 1, 1, 0);
    } else {
        $$self{_GUI}{quitBtn}->set_label(_t('Quit'));
        $$self{_GUI}{quitBtn}->set_always_show_image(1);
        $$self{_GUI}{hbuttonbox1}->pack_start($$self{_GUI}{quitBtn}, 1, 1, 0);
    }
    $$self{_GUI}{quitBtn}->set_image(PACIcons::icon_image('quit','gtk-quit'));
    # Harden: avoid becoming default or being triggered by Enter on startup
    eval { $$self{_GUI}{quitBtn}->set_can_default(0); };
    eval { $$self{_GUI}{quitBtn}->set_activates_default(0); };
    $$self{_GUI}{quitBtn}->set('can-focus' => 0);
    $$self{_GUI}{quitBtn}->set_tooltip_text(_t('Close all terminals and terminate the application'));

    # Setup some window properties.
    $$self{_GUI}{main}->set_title("$APPNAME" . ($$self{_READONLY} ? ' - ' . _t('READ ONLY MODE') : ''));
    _applyDefaultAppIcon();
    $$self{_GUI}{main}->set_default_size($$self{_GUI}{sw} // 600, $$self{_GUI}{sh} // 480);
    $$self{_GUI}{main}->set_resizable(1);

    # Set treeviews font
    foreach my $tree ('Connections', 'Favourites', 'History', 'Clusters') {
        my @col = $$self{_GUI}{"tree$tree"}->get_columns();
        if ($tree eq 'Connections') {
            $col[0]->set_visible(0);
        } else {
            my ($c) = $col[1]->get_cells();
            $c->set('font',$$self{_CFG}{defaults}{'tree font'});
            if ($tree eq 'History') {
                my ($c) = $col[2]->get_cells();
                $c->set('font',$$self{_CFG}{defaults}{'tree font'});
            }
        }
    }

    ##############################################
    # Build TABBED TERMINAL WINDOW
    ##############################################

    if ($$self{_CFG}{defaults}{'tabs in main window'}) {
        $$self{_GUI}{nb} = $$self{_GUI}{nbConnectionPanel};
        $$self{_GUI}{_PACTABS} = $$self{_GUI}{main};
    } else {
        # Create window - AI-assisted modernization: Updated for GTK4 compatibility
        $$self{_GUI}{_PACTABS} = create_window('toplevel', "$APPNAME - Connections");
        if ($$self{_CFG}{defaults}{'terminal support transparency'}) {
            _setWindowPaintable($$self{_GUI}{_PACTABS});
        }
        # Setup some window properties.
        $$self{_GUI}{_PACTABS}->set_title(sprintf(_t('Terminals Tabbed Window : %s (v%s)'), $APPNAME, $APPVERSION));
        $$self{_GUI}{_PACTABS}->set_position('center');
        $$self{_GUI}{_PACTABS}->set_size_request(200, 100);
        $$self{_GUI}{_PACTABS}->set_default_size(600, 400);
        $$self{_GUI}{_PACTABS}->set_resizable(1);
        $$self{_GUI}{_PACTABS}->maximize() if $$self{_CFG}{'defaults'}{'start maximized'};
    _applyDefaultAppIcon();

        # Create a notebook widget - AI-assisted modernization: Updated for GTK4 compatibility
        $$self{_GUI}{nb} = create_notebook();
        $$self{_GUI}{nb}->set_scrollable(1);
        $$self{_GUI}{nb}->set_tab_pos($$self{_CFG}{'defaults'}{'tabs position'});
        $$self{_GUI}{_PACTABS}->add($$self{_GUI}{nb});

        # Hide tabs on main window
        $$self{_GUI}{nbConnectionPanel}->set_show_tabs(0);
        $$self{_GUI}{nbConnectionPanel}->set_property('show_border', 0);

        $$self{_TABSINWINDOW} = 1;
    }

    $$self{_GUI}{nb}->set('can_focus', 0);
    $$self{_GUI}{treeConnections}->grab_focus();

    # Load window size/position, and treeconnections size
    $self->_loadGUIData();
    if ($$self{_CFG}{defaults}{'start main maximized'} && $$self{_CFG}{'defaults'}{'layout'} ne 'Compact') {
        $$self{_GUI}{main}->set_position('center');
        $$self{_GUI}{main}->maximize();
    } else {
        if (defined $$self{_GUI}{posx} && ($$self{_GUI}{posx} eq 'maximized')) {
            $$self{_GUI}{main}->maximize();
        } else {
            # DevNote: there's no reliable way to restore the position, do only resize
            #          (see https://wiki.gnome.org/HowDoI/SaveWindowState and https://developer.gnome.org/gtk3/stable/GtkWindow.html#gtk-window-get-position)
            # $$self{_GUI}{main}->move($$self{_GUI}{posx} // 0, $$self{_GUI}{posy} // 0);
            $$self{_GUI}{main}->resize($$self{_GUI}{sw} // 1024, $$self{_GUI}{sh} // 768);
        }
    }

    # Build Config window
    $FUNCS{_CONFIG} = $$self{_CONFIG} = PACConfig->new($$self{_CFG});
    # Set parent
    $$self{_CONFIG}{_WINDOWCONFIG}->set_transient_for($$self{_GUI}{main});

    # Get the KeePass object from configuration
    $$self{_CONFIG}{_KEEPASS}{_VERBOSE} = $$self{_VERBOSE};
    $FUNCS{_KEEPASS} = $$self{_CONFIG}{_KEEPASS};

    # Get the KeyBindings object from configuration
    $FUNCS{_KEYBINDS} = $$self{_CONFIG}{_KEYBINDS};

    # Add some key bindings to existing button tooltip
    $$self{_GUI}{shellBtn}->set_tooltip_text($$self{_GUI}{shellBtn}->get_tooltip_text() . ' (' . $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('pacmain', 'localshell') . ')');
    $$self{_GUI}{showConnBtn}->set_tooltip_text($$self{_GUI}{showConnBtn}->get_tooltip_text() . ' (' . $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('pacmain', 'showconnections') . ')');

    # Build Edit window
    $FUNCS{_EDIT} = $$self{_EDIT} = PACEdit->new($$self{_CFG});
    # Set parent
    $$self{_EDIT}{_WINDOWEDIT}->set_transient_for($$self{_GUI}{main});

    # Build Cluster Administration window
    $$self{_CLUSTER} = PACCluster->new(\%RUNNING);
    $FUNCS{_CLUSTER} = $$self{_CLUSTER};

    # Build Power Cluster Controller window
    $FUNCS{_PCC} = $$self{_PCC} = PACPCC->new(\%RUNNING);

    # Build Tray icon with robust Cosmic fallback
    if ($COSMIC) {
        eval { require 'PACTrayCosmic.pm'; 1 } or do {
            print "WARNING: Cosmic tray module load failed: $@\n";
            $COSMIC = 0;
        };
    }
    if ($COSMIC) {
        my $maybe = eval { PACTrayCosmic->new($self) };
        if ($ENV{ASBRU_DEBUG}) {
            my $defined = defined $maybe ? 'yes' : 'no';
            my $reftype = ref($maybe) || '';
            my $val = defined $maybe ? $maybe : 'undef';
            print "DEBUG: Cosmic tray constructor returned: defined=$defined, ref='$reftype', value='$val'\n";
        }
        if ($@) { print "WARNING: Cosmic tray construction error: $@\n"; }
        if (defined $maybe && ref($maybe)) {
            $FUNCS{_TRAY} = $$self{_TRAY} = $maybe;
        } else {
            print "INFO: Falling back to standard tray (Cosmic tray unavailable)\n";
            $COSMIC = 0;
        }
    }
    if (!$COSMIC) {
        if ($UNITY) {
            $FUNCS{_TRAY} = $$self{_TRAY} = PACTrayUnity->new($self);
        } else {
            $FUNCS{_TRAY} = $$self{_TRAY} = PACTray->new($self);
        }
    }

    if ($COSMIC && $$self{_TRAY}) {
        my $mode = $$self{_TRAY}->can('get_integration_mode') ? $$self{_TRAY}->get_integration_mode() : 'unknown';
        my $have_ai = $$self{_TRAY}->can('have_appindicator') ? $$self{_TRAY}->have_appindicator() : 0;
        my $ai_pkg = $$self{_TRAY}->can('appindicator_package') ? $$self{_TRAY}->appindicator_package() : '';
        print "INFO: Cosmic tray integration mode: $mode (AppIndicator=$have_ai pkg=$ai_pkg)\n";
    }

    # Build PIPE object
    $FUNCS{_PIPE} = $$self{_PIPE} = PACPipe->new(\%RUNNING);

    # Build SCRIPTS object
    $FUNCS{_SCRIPTS} = $$self{_SCRIPTS} = PACScripts->new();

    # Build the STATISTICS object
    $FUNCS{_STATS} = $$self{_GUI}{statistics};

    $FUNCS{_METHODS} = $$self{_METHODS};
    $FUNCS{_MAIN} = $self;

    # AI-assisted modernization: Integrate Cosmic menu bar if using Cosmic tray (before workspace/theme)
    if ($COSMIC && $$self{_TRAY} && $$self{_TRAY}->can('get_menu_bar')) {
        my $cosmic_menu_bar = $$self{_TRAY}->get_menu_bar();
        if ($cosmic_menu_bar) {
            $$self{_GUI}{vboxCommandPanel}->pack_start($cosmic_menu_bar, 0, 0, 0);
            $$self{_GUI}{vboxCommandPanel}->reorder_child($cosmic_menu_bar, 0);
        }
    }

    # Unified Cosmic workspace & theme initialization
    $self->_initCosmicEnvironment() if $COSMIC;

    # Show the main window if not initially hidden in the systray
    if (!$$self{_CMDLINETRAY}) {
        if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
            $$self{_GUI}{vboxCommandPanel}->show_all();
            $$self{_GUI}{hpane}->show();
        } else {
            $$self{_GUI}{main}->show_all();
        }
    }
    # The splitter is positioned after the window has a real allocation; see
    # start(), which calls _applyPanePosition() for both layouts.
    $$self{_GUI}{_vboxSearch}->hide();

    $self->_updateGUIPreferences();
    if ($$self{_CFG}{'defaults'}{'start PAC tree on'} eq 'connections') {
        $$self{_GUI}{nbTree}->set_current_page(0);
    } elsif ($$self{_CFG}{'defaults'}{'start PAC tree on'} eq 'favourites') {
        $$self{_GUI}{nbTree}->set_current_page(1);
        $self->_updateFavouritesList();
        $self->_updateGUIFavourites();
    } elsif ($$self{_CFG}{'defaults'}{'start PAC tree on'} eq 'history') {
        $$self{_GUI}{nbTree}->set_current_page(2);
        $self->_updateGUIHistory();
    } else {
        $$self{_GUI}{nbTree}->set_current_page(3);
        $self->_updateClustersList();
        $self->_updateGUIClusters();
    }

    # Ensure the window is placed near the newly created icon (in compact mode only)
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact' && $$self{_TRAY}->is_visible()) {
        # Update GUI
        Gtk3::main_iteration() while Gtk3::events_pending();

        my @geo = $$self{_TRAY}->get_geometry();
        my $x = $geo[2]{x};
        my $y = $geo[2]{y};

        if ($x > 0 || $y > 0) {
            $$self{_GUI}{posx} = $x;
            $$self{_GUI}{posy} = $y;
            $$self{_GUI}{main}->move($$self{_GUI}{posx}, $$self{_GUI}{posy});
        }
    }

    return 1;
}

sub _setupCallbacks {
    my $self = shift;

    $$self{_APP}->signal_connect('open' , sub {
        my ($app, $files, $nfile, $hint) = @_;
        my ($command, $message) = $hint =~ /([^\|]+)\|(.*)?/;
        print "INFO: Received message : [$command]-[$message]\n";
        if ($command eq 'start-shell') {
            $$self{_GUI}{shellBtn}->clicked();
        } elsif ($command eq 'quick-conn') {
            $$self{_GUI}{connQuickBtn}->clicked();
        } elsif ($command eq 'start-uuid') {
            my ($uuid, $clu) = split(':', $message);
            $self->_launchTerminals([ [ $uuid, undef, $clu // undef ] ]);
        } elsif ($command eq 'show-conn') {
            $self->_showConnectionsList();
        } elsif ($command eq 'edit-uuid') {
            my $uuid = $message;
            my $path = $$self{_GUI}{treeConnections}->_getPath($uuid);
            # Unknown uuid or the root node: nothing to reveal and edit.
            # Plain 'next' is not an option here - this callback is not a
            # loop, so it would croak ("Can't "next" outside a loop block")
            # inside the running instance.
            if (!$path || $uuid eq '__PAC__ROOT__') {
                return 'ok';
            }
            $$self{_GUI}{treeConnections}->expand_to_path($path);
            $$self{_GUI}{treeConnections}->set_cursor($path, undef, 0);
            $$self{_GUI}{connEditBtn}->clicked();
        } elsif ($command eq 'preferences') {
            $$self{_GUI}{configBtn}->clicked();
        } elsif ($command eq 'scripts') {
            $$self{_GUI}{scriptsBtn}->clicked();
        } elsif ($command eq 'start-script') {
            $$self{_SCRIPTS}->_execScript($message, $$self{_GUI}{main});
        } else {
            print "WARN: Unknown command received ($command)\n";
        }

        return 'ok';
    });

    ###################################
    # TREECONNECTIONS RELATED CALLBACKS
    ###################################

    # Create a structure to be managed by drag and drop operations (that can be used to start a new connection)
    my $target_new_connection = Gtk3::TargetEntry->new('asbru/connection', ${Gtk3::TargetFlags->new (qw/same-app/)}, 0);

    # Enable a drag and drop destination on which a new connection can be started
    my $drag_dest = $$self{_CFG}{'defaults'}{'tabs in main window'} ? $$self{_GUI}{vboxConnectionPanel} : $$self{_GUI}{nb};
    $drag_dest->drag_dest_set('GTK_DEST_DEFAULT_ALL', [ $target_new_connection ], [ 'move' ]);

    # Handle drag and drop events
    $drag_dest->signal_connect('drag_motion' => sub {
        $_[0]->get_parent_window()->raise();
        return 0;
    });
    $drag_dest->signal_connect('drag_drop' => sub {
        my ($me, $context, $x, $y, $data, $info, $time) = @_;
        my @idx;
        my %tmp;

        foreach my $uuid (@{ $$self{'DND'}{'selection'} }) {
            if (($$self{_CFG}{'environments'}{$uuid}{'_is_group'}) || ($uuid eq '__PAC__ROOT__')) {
                if (!_wConfirm($$self{_GUI}{main}, _t("<b>ATTENTION!!</b> You have dropped some group(s)\nAre you sure you want to start <b>ALL</b> of its child connections?"))) {
                    return 1;
                }
                map $tmp{$_} = 1, $$self{_GUI}{treeConnections}->_getChildren($uuid, 0, 1);
            } else {
                $tmp{$uuid} = 1;
            }
        }
        foreach my $uuid (keys %tmp) {
            push(@idx, [ $uuid, 'tab' ]);
        }
        $self->_launchTerminals(\@idx);
        delete $$self{'DND'}{'selection'};
        return 1;
    });

    # Prepare common signalhandler for all three trees (DnD and tooltips)
    foreach my $what ('treeConnections', 'treeFavourites', 'treeHistory') {
        # This tree ($what) will be a drag target for itself
        my $target_tree = Gtk3::TargetEntry->new('GTK_TREE_MODEL_ROW', ${Gtk3::TargetFlags->new (qw/same-widget/)}, 1);
        $$self{_GUI}{$what}->enable_model_drag_dest([ $target_tree ], [ 'default', 'move' ]);

        # This tree will be a drag source several targets
        $$self{_GUI}{$what}->enable_model_drag_source('GDK_BUTTON1_MASK', [ $target_new_connection, $target_tree ], [ 'default', 'move' ]);

        # Render tooltip on tree nodes
        $$self{_GUI}{$what}->signal_connect('query_tooltip' => sub {
            my ($widget, $x, $y, $keyboard_tooltip, $tooltip_widget) = @_;

            if (!$$self{_CFG}{'defaults'}{'show connections tooltips'}) {
                return 0;
            }

            my ($bx, $by) = $$self{_GUI}{$what}->convert_widget_to_bin_window_coords($x, $y);
            my ($path, $col, $cx, $cy) = $$self{_GUI}{$what}->get_path_at_pos($bx, $by);
            if (!$path) {
                return 0;
            }
            my $model = $$self{_GUI}{$what}->get_model();
            my $uuid = $model->get_value($model->get_iter($path), 2);

            if ($$self{_CFG}{environments}{$uuid}{_is_group} || $uuid eq '__PAC__ROOT__') {
                return 0;
            }

            my $name = $$self{_CFG}{'environments'}{$uuid}{'name'};
            my $method = $$self{_CFG}{'environments'}{$uuid}{'method'};
            my $ip = $$self{_CFG}{'environments'}{$uuid}{'ip'};
            my $port = $$self{_CFG}{'environments'}{$uuid}{'port'};
            my $user = $$self{_CFG}{'environments'}{$uuid}{'user'};

            my $total_exp = 0;
            foreach my $exp (@{$$self{_CFG}{'environments'}{$uuid}{'expect'}}) {
                if (!$$exp{'active'}) {
                    next;
                }
                ++$total_exp;
            }
            $ip =~ s/<.+?\|.+?>/******/;
            $user =~ s/<.+?\|.+?>/******/;
            # Translatable labels; dynamic values stay escaped via __() and are
            # concatenated outside the msgid so placeholders cannot be injected.
            # Keep the __() calls as plain scalars here: outside a double-quoted
            # string an array deref like @{[ ... ]} yields the element count,
            # not the value (it would print "1" instead of the connection name).
            my $string = _t("- <b>Name</b>: ") . __( $name ) . "\n";
            # Escape every dynamic field before _subst(): otherwise secret
            # tokens left in method/port would be replaced by their real
            # values in a visible tooltip, and raw markup could break
            # set_markup().
            $string .= _t("- <b>Method</b>: ") . __( $method ) . "\n";
            $string .= _t("- <b>IP / port</b>: ") . __( $ip ) . ':' . __( $port ) . "\n";
            $string .= _t("- <b>User</b>: ") . __( $user );
            if ($total_exp) {
                # Leading newline: without it this line concatenated onto the
                # User line (bug report 2026-12).
                $string .= "\n" . sprintf(_t("- With %d active <b>Expects</b>"), $total_exp);
            }
            $string = _subst($string, $$self{_CFG}, $uuid);
            $tooltip_widget->set_markup($string);

            return 1;
        });

        $$self{_GUI}{$what}->signal_connect('drag_begin' => sub {
            my ($tree, $context) = @_;
            my @sel = $$self{_GUI}{$what}->_getSelectedUUIDs();

            # No drag and drop for the root node
            if ($sel[0] eq '__PAC__ROOT__') {
                delete $$self{'DND'}{'selection'};
                return;
            }

            # Remember information about the dragged item
            $$self{'DND'}{'context'} = $context;
            $$self{'DND'}{'text'} = '';
            @{ $$self{'DND'}{'selection'} } = @sel;
        });

        $$self{_GUI}{$what}->signal_connect('drag_failed' => sub {
            my ($w, $px, $py) = $$self{_GUI}{main}->get_window()->get_pointer();
            my $wsx = $$self{_GUI}{main}->get_window()->get_width();
            my $wsy = $$self{_GUI}{main}->get_window()->get_height();

            if ($$self{_VERBOSE}) {
                print("drag failed $_[2] \n");
            }

            # User cancelled the drop operation (or time out), do not process further
            # (only consider valid DnD that did not end up onto a valid target
            if ($_[2] ne 'no-target') {
                delete $$self{'DND'}{'selection'};
                return 1;
            }

            # Drop happened out of window: launch terminals
            if ($px < 0 || $py < 0 || $px > $wsx || $py > $wsy) {
                my @idx;
                my %tmp;

                foreach my $uuid (@{ $$self{'DND'}{'selection'} }) {
                    if (($$self{_CFG}{'environments'}{$uuid}{'_is_group'}) || ($uuid eq '__PAC__ROOT__')) {
                        if (!_wConfirm($$self{_GUI}{main}, _t("<b>ATTENTION!!</b> You have dropped some group(s)\nAre you sure you want to start <b>ALL</b> of its child connections?"))) {
                            return 1;
                        }
                        map $tmp{$_} = 1, $$self{_GUI}{treeConnections}->_getChildren($uuid, 0, 1);
                    } else {
                        $tmp{$uuid} = 1;
                    }
                }
                foreach my $uuid (keys %tmp) {
                    push(@idx, [ $uuid, 'window' ]);
                }
                $self->_launchTerminals(\@idx);
                delete $$self{'DND'}{'selection'};
                return 1;
            }

            # Drop happened inside of window: finish
            delete $$self{'DND'}{'selection'};
            return 1;
        });

        $$self{_GUI}{$what}->signal_connect('drag_drop' => sub {
            my ($tree, $context, $x, $y, $time) = @_;
            my ($dest_path, $position) = $tree->get_dest_row_at_pos($x, $y);
            my $model = $tree->get_model();
            my ($src_uuid, $src, $dest_uuid, $dest);

            if ($$self{'DND'}{'selection'} && @{$$self{'DND'}{'selection'}}) {
                $src_uuid = @{$$self{'DND'}{'selection'}}[0];
                $src = $$self{_CFG}{'environments'}{$src_uuid};
            }
            if ($model->get_iter($dest_path)) {
                $dest_uuid = $model->get_value($model->get_iter($dest_path), 2);
                $dest = $$self{_CFG}{'environments'}{$dest_uuid};
            }

            if (!$src_uuid || !$dest_uuid || $src_uuid eq $dest_uuid) {
                # No source, no destination or they are equal, nothing to do
                return 1;
            }

            if ($$self{_VERBOSE}) {
                print("Drag drop on $what ; $tree ; $context ; $time ; ($dest_path, $position)\n");
                print("--------------------------------------------\n");
                print("Drag source:\n");
                print("UUID = {$src_uuid}\n");
                print("Name = [" . $$src{'name'} . "], Is Group? = [" . $$src{'_is_group'} . "]\n");
                print("--------------------------------------------\n");
                print("Drag destination:\n");
                print("UUID = {$dest_uuid}\n");
                print("Name = [" . $$dest{'name'} . "], Is Group? = [" . $$dest{'_is_group'} . "]\n");
                print("--------------------------------------------\n");
            }

            $self->_cutNodes([ $src_uuid ]);

            foreach my $copy_uuid (keys %{ $$self{_COPY}{'data'}{'__PAC__COPY__'}{'children'} }) {
                $self->_pasteNodes($dest_uuid, $copy_uuid);
                $tree->_setTreeFocus($copy_uuid);
            }
            $$self{_COPY}{'data'} = {};

            return 1;
        });

    }

    # Capture mouse motion and show the connections list if the cursor is near the borders of the "info" panel
    if ($$self{_CFG}{defaults}{'tabs in main window'} && !$$self{_CFG}{'defaults'}{'prevent mouse over show tree'}) {
        sub _autoShowConnectionsList {
            my $self = shift;
            my $x = shift;

            if (!defined($self)) {
                return 0;
            }

            my ($vbInfo_x, $vbInfo_y) = $$self{_GUI}{vboxInfo}->get_window()->get_origin();
            if ($$self{_CFG}{defaults}{'tree on right side'}) {
                my ($dummy_x, $dummy_y, $vbInfo_width, $vbInfo_height) = $$self{_GUI}{vboxInfo}->get_window()->get_geometry();
                $$self{_GUI}{showConnBtn}->set_active($x >= $vbInfo_x + $vbInfo_width - 30);
            } else {
                $$self{_GUI}{showConnBtn}->set_active($x <= $vbInfo_x + 10);
            }
            return 0;
        }

        $$self{_GUI}{vboxInfo}->signal_connect('motion_notify_event', sub {
            _autoShowConnectionsList($self, $_[1]->x_root);
        });
        $$self{_GUI}{ebFrameStatistics}->signal_connect('motion_notify_event', sub {
            _autoShowConnectionsList($self, $_[1]->x_root);
        });
        $$self{_GUI}{ebFrameScreenshots}->signal_connect('motion_notify_event', sub {
            _autoShowConnectionsList($self, $_[1]->x_root);
        });
    }

    # Capture 'add group' button clicked
    $$self{_GUI}{groupAddBtn}->signal_connect('clicked' => sub {
        my @groups = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();
        my $group_uuid = $groups[0];
        my $parent_name = $$self{_CFG}{'environments'}{$group_uuid}{'name'} // _t('My Connections');
        if (!(($group_uuid eq '__PAC__ROOT__') || $$self{_CFG}{'environments'}{$group_uuid}{'_is_group'})) {
            return 1;
        }

        my $new_group = _wEnterValue($$self{_GUI}{main}, _t("<b>Creating new group</b>")  , sprintf(_t("Enter a name for the new group under '%s'"), $parent_name));
        if ((! defined $new_group) || ($new_group =~ /^\s*$/go) || ($new_group eq '__PAC__ROOT__')) {
            return 1;
        }

        # Generate the UUID for the new Group
        my $uuid = Data::UUID->new();
        my $txt_uuid = lc($uuid->create_str());
        undef $uuid;

        # Add this new group to the list of children of it's parent
        $$self{_CFG}{'environments'}{$group_uuid}{'children'}{$txt_uuid} = 1;

        # Add the new group to the configuration
        $$self{_CFG}{'environments'}{$txt_uuid}{'_is_group'} = 1;
        $$self{_CFG}{'environments'}{$txt_uuid}{'name'} = $new_group;
        $$self{_CFG}{'environments'}{$txt_uuid}{'uuid'} = $txt_uuid;
        $$self{_CFG}{'environments'}{$txt_uuid}{'description'} = sprintf(_t("Connection group '%s'"), $new_group);
        $$self{_CFG}{'environments'}{$txt_uuid}{'screenshots'} = [];
        $$self{_CFG}{'environments'}{$txt_uuid}{'children'} = {};
        $$self{_CFG}{'environments'}{$txt_uuid}{'parent'} = $group_uuid // '__PAC__ROOT__';

        # Add the new group to the PACTree
        $$self{_GUI}{treeConnections}->_addNode($$self{_CFG}{'environments'}{$txt_uuid}{'parent'}, $txt_uuid, $self->__treeBuildNodeName($txt_uuid), $GROUPICON);

        # Now, expand parent's group and focus the new connection
        $$self{_GUI}{treeConnections}->_setTreeFocus($txt_uuid);

        $FUNCS{_TRAY}->set_tray_menu();
        $self->_setCFGChanged(1);
        return 1;
    });

    # Capture 'rename node' button clicked
    $$self{_GUI}{nodeRenBtn}->signal_connect('clicked' => sub {
        my $selection = $$self{_GUI}{treeConnections}->get_selection();
        my $modelsort = $$self{_GUI}{treeConnections}->get_model();
        my $model = $modelsort->get_model();
        my ($path) = _getSelectedRows($selection);
        if (!defined $path) {
            return 1;
        }
        my $node_uuid = $model->get_value($modelsort->convert_iter_to_child_iter($modelsort->get_iter($path)), 2);
        my $node = $$self{_CFG}{'environments'}{$node_uuid}{'name'};

        if ($$self{_CFG}{'environments'}{$node_uuid}{'_protected'}) {
            return _wMessage($$self{_GUI}{main}, _t("Cannot rename selection:\nSelected node is <b>Protected</b>"));
        }

        my $new_name;
        if ($$self{_CFG}{'environments'}{$node_uuid}{'_is_group'}) {
            $new_name = _wEnterValue($$self{_GUI}{main}, _t("<b>Renaming Group</b>"), sprintf(_t('Enter a new name for Group <b>%s</b>'), $node), $node);
        } else {
            # F2: one value for name and title; the dialog returns it trimmed.
            $new_name = _wAddRenameNode('rename', $$self{_CFG}, $node_uuid);
        }
        if ((!defined $new_name)||($new_name =~ /^\s*$/go)||($new_name eq '__PAC__ROOT__')) {
            return 1;
        }
        my $gui_name = $self->__treeBuildNodeName($node_uuid,$new_name);

        $model->set($modelsort->convert_iter_to_child_iter($modelsort->get_iter($path)), 1, $gui_name);

        my $old_name = $$self{_CFG}{'environments'}{$node_uuid}{'name'};
        $$self{_CFG}{'environments'}{$node_uuid}{'name'} = $new_name;
        # Groups carry a name only; connections keep name == title (F2).
        $$self{_CFG}{'environments'}{$node_uuid}{'title'} = $new_name
            if !$$self{_CFG}{'environments'}{$node_uuid}{'_is_group'};
        # Keep auto-generated descriptions in sync with the new name.
        _syncAutoDescription($$self{_CFG}, $node_uuid, $old_name);

        $self->_setCFGChanged(1);
        $FUNCS{_TRAY}->set_tray_menu();
        $self->_updateGUIWithUUID($node_uuid);
        return 1;
    });

    # Capture 'delete environment' button clicked
    $$self{_GUI}{nodeDelBtn}->signal_connect('clicked' => sub {
        my @del = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();

        if (scalar(@del) && $del[0] eq '__PAC__ROOT__') {
            return 1;
        }
        if ($self->_hasProtectedChildren(\@del)) {
            return _wMessage($$self{_GUI}{main}, _t("Cannot delete selection.\n\nThere are <b>protected</b> nodes selected."));
        }

        if (scalar(@del) > 1) {
            if (!_wConfirm($$self{_GUI}{main}, sprintf(_t('Delete <b>%d</b> nodes and ALL of their contents?'), scalar(@del)))) {
                return 1;
            }
        } elsif (!_wConfirm($$self{_GUI}{main}, sprintf(_t('Delete node <b>%s</b> and ALL of its contents?'), __($$self{_CFG}{'environments'}{ $del[0] }{'name'})))) {
            return 1;
        }
        # Delete selected nodes from treeConnections
        map $$self{_GUI}{treeConnections}->_delNode($_), @del;
        # Delete selected node from the configuration
        $self->_delNodes(@del);
        $FUNCS{_TRAY}->set_tray_menu();
        $self->_setCFGChanged(1);
        return 1;
    });

    # Prepare common signalhandler for favs and hist trees (edit, row activate and lite tree menu)
    foreach my $what ('treeFavourites', 'treeHistory') {
        # Capture 'treeFavourites' keypress
        $$self{_GUI}{$what}->signal_connect('key_press_event' => sub {
            my ($widget, $event) = @_;

            my @sel = $$self{_GUI}{$what}->_getSelectedUUIDs();
            if (!@sel) {
                return 0;
            }
            my $action = $FUNCS{_KEYBINDS}->GetAction($what, $widget, $event);
            if (!$action) {
                return 0;
            }
            if ($action eq 'edit_node' && $sel[0] ne '__PAC_SHELL__') {
                $$self{_GUI}{connEditBtn}->clicked();
                return 1;
            } elsif ($action eq 'del_favourite') {
                if ($$self{_GUI}{connFavourite}->get_sensitive()) {
                    my $tree = $self->_getCurrentTree();
                    if (!$tree->_getSelectedUUIDs()) {
                        return 1;
                    }
                    $self->_setFavourite(0,$tree);
                }
                return 1;
            }
            return 0;
        });

        # Capture row double clicking (execute selected connection)
        $$self{_GUI}{$what}->signal_connect('row_activated' => sub {
            $$self{_GUI}{connExecBtn}->clicked();
            return 1;
        });

        # Capture right click
        $$self{_GUI}{$what}->signal_connect('button_release_event' => sub {
            my ($widget, $event) = @_;
            if ($event->button ne 3) {
                return 0;
            }
            if (!$$self{_GUI}{$what}->_getSelectedUUIDs()) {
                return 1;
            }
            $self->_treeConnections_menu_lite($$self{_GUI}{$what});
            return 0;
        });
    }

    # Capture selected element changed
    $$self{_GUI}{treeFavourites}->get_selection()->signal_connect('changed' => sub { $self->_updateGUIFavourites(); });
    $$self{_GUI}{treeHistory}->get_selection()->signal_connect('changed' => sub { $self->_updateGUIHistory(); });

    if ($$self{_CFG}{'defaults'}{'layout'} ne 'Compact') {
        $$self{_GUI}{btneditclu}->signal_connect('clicked' => sub {
            $$self{_CLUSTER}->show(1);
        });
    }

    # Capture 'treeClusters' row activated
    $$self{_GUI}{treeClusters}->signal_connect('row_activated' => sub {
        my @sel = $$self{_GUI}{treeClusters}->_getSelectedNames();
        $self->_startCluster($sel[0]);
    });

    $$self{_GUI}{treeClusters}->get_selection()->signal_connect('changed' => sub {
        $self->_updateGUIClusters();
    });
    $$self{_GUI}{treeClusters}->signal_connect('key_press_event' => sub {
        my ($widget, $event) = @_;

        my @sel = $$self{_GUI}{treeClusters}->_getSelectedNames();
        if (!@sel) {
            return 0;
        }
        my $action = $FUNCS{_KEYBINDS}->GetAction('treeClusters', $widget, $event);
        if (!$action) {
            return 0;
        }
        if ($action eq 'edit_node') {
            $$self{_CLUSTER}->show($sel[0]);
            return 1;
        }
    });

    # Capture 'treeconnections' keypress
    $$self{_GUI}{treeConnections}->signal_connect('key_press_event' => sub {
        my ($widget, $event) = @_;
        my @sel = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();

        my $is_group = 0;
        my $is_root = 0;
        foreach my $uuid (@sel) {
            if ($uuid eq '__PAC__ROOT__') {
                $is_root = 1;
            }
            if ($$self{_CFG}{'environments'}{$uuid}{'_is_group'}) {
                $is_group = 1;
            }
        }
        my $action = $FUNCS{_KEYBINDS}->GetAction('treeConnections', $widget, $event);

        if (!$action) {
            return 0;
        }
        if ($action eq 'find') {
            $$self{_SHOWFINDTREE} = 1;
            $$self{_GUI}{_vboxSearch}->show();
            $$self{_GUI}{_entrySearch}->grab_focus();
        } elsif ($action eq 'expand_all') {
            $$self{_GUI}{treeConnections}->expand_all();
        } elsif ($action eq 'collaps_all') {
            $$self{_GUI}{treeConnections}->collapse_all();
        } elsif ($action eq 'clone') {
            $self->_cloneNodes();
        } elsif ($action eq 'copy') {
            $self->_copyNodes();
        } elsif ($action eq 'cut') {
            $self->_cutNodes();
        } elsif ($action eq 'paste') {
            map $self->_pasteNodes($sel[0], $_), keys %{ $$self{_COPY}{'data'}{'__PAC__COPY__'}{'children'} };
            $$self{_COPY}{'data'} = {};
            $self->_copyNodes(0,undef,$LAST_COPIED_NODES);
        } elsif ($action eq 'edit_node') {
            if (!$is_root) {
                $$self{_GUI}{connEditBtn}->clicked();
            }
        } elsif ($action eq 'connect_node') {
            if (!$is_root) {
                $$self{_GUI}{connExecBtn}->clicked();
            }
        } elsif ($action eq 'protection') {
            if (!$is_root) {
                $self->__treeToggleProtection();
            }
        } elsif ($action eq 'rename') {
            if ((scalar(@sel) == 1) && ($sel[0] ne '__PAC__ROOT__')) {
                $$self{_GUI}{nodeRenBtn}->clicked();
            }
        } elsif ($action eq 'add_favourite' || $action eq 'del_favourite') {
            if ($$self{_GUI}{connFavourite}->get_sensitive()) {
                my $tree = $self->_getCurrentTree();
                if (!$tree->_getSelectedUUIDs()) {
                    return 1;
                }
                if ($action eq 'add_favourite') {
                    $self->_setFavourite(1,$tree);
                } else {
                    $self->_setFavourite(0,$tree);
                }
            }
        } elsif ($action eq 'Delete') {
            $$self{_GUI}{nodeDelBtn}->clicked();
        } elsif ($action eq 'Left') {
            my @idx;
            foreach my $uuid (@sel) {
                push(@idx, [ $uuid ]);
            }
            if (scalar @idx != 1) {
                return 0;
            }
            my $tree = $$self{_GUI}{treeConnections};
            my $selection = $tree->get_selection();
            my $model = $tree->get_model();
            my @paths = _getSelectedRows($selection);
            my $uuid = $model->get_value($model->get_iter($paths[0]), 2);

            if (($uuid eq '__PAC__ROOT__') || ($$self{_CFG}{'environments'}{$uuid}{'_is_group'})) {
                if ($tree->row_expanded($$self{_GUI}{treeConnections}->_getPath($uuid))) {
                    $tree->collapse_row($$self{_GUI}{treeConnections}->_getPath($uuid));
                } elsif ($uuid ne '__PAC__ROOT__') {
                    $tree->set_cursor($$self{_GUI}{treeConnections}->_getPath($$self{_CFG}{'environments'}{$uuid}{'parent'}), undef, 0);
                }
            } else {
                $tree->set_cursor($$self{_GUI}{treeConnections}->_getPath($$self{_CFG}{'environments'}{$uuid}{'parent'}), undef, 0);
            }
        } elsif ($action eq 'Right') {
            my @idx;
            foreach my $uuid (@sel) {
                push(@idx, [ $uuid ]);
            }
            if (scalar @idx != 1) {
                return 0;
            }
            my $tree = $$self{_GUI}{treeConnections};
            my $selection = $tree->get_selection();
            my $model = $tree->get_model();
            my @paths = _getSelectedRows($selection);
            my $uuid = $model->get_value($model->get_iter($paths[0]), 2);
            if (!(($uuid eq '__PAC__ROOT__') || ($$self{_CFG}{'environments'}{$uuid}{'_is_group'}))) {
                return 0;
            }
            $tree->expand_row($paths[0], 0);
        } elsif ($action eq 'Return') {
            my $tree = $$self{_GUI}{treeConnections};
            my $selection = $tree->get_selection();
            my $model = $tree->get_model();
            my @paths = _getSelectedRows($selection);
            my $uuid = $model->get_value($model->get_iter($paths[0]), 2);

            if ((scalar(@paths) == 1) && (($uuid eq '__PAC__ROOT__') || ($$self{_CFG}{'environments'}{$uuid}{'_is_group'}))) {
                $tree->row_expanded($paths[0]) ? $tree->collapse_row($paths[0]) : $tree->expand_row($paths[0], 0);
            } else {
                my @idx;
                foreach my $uuid (@sel) {
                    push(@idx,[$uuid]);
                }
                $self->_launchTerminals(\@idx);
            }
        } elsif ($action eq 'Down') {
            return 0;
        } elsif ($action eq 'Up') {
            return 0;
        } elsif (($event->keyval >= 32) && ($event->keyval <= 126)) {
            # This does not consider other languages
            $$self{_SHOWFINDTREE} = 1;
            $$self{_GUI}{_vboxSearch}->show();
            $$self{_GUI}{_entrySearch}->grab_focus();
            $$self{_GUI}{_entrySearch}->insert_text(chr($event->keyval), -1, 0);
            $$self{_GUI}{_entrySearch}->set_position(-1);
        }
        return 1;
    });

    # Capture 'treeconnections' selected element changed
    $$self{_GUI}{treeConnections}->get_selection()->signal_connect('changed' => sub {
        $self->_updateGUIPreferences();
    });

    # Capture row double clicking (execute selected connection)
    $$self{_GUI}{treeConnections}->signal_connect('row_activated' => sub {
        my @idx;
        foreach my $uuid ($$self{_GUI}{treeConnections}->_getSelectedUUIDs()) {
            push(@idx, [ $uuid ]);
        }
        if (scalar @idx != 1) {
            return 0;
        }

        my $tree = $$self{_GUI}{treeConnections};
        my $selection = $tree->get_selection();
        my $model = $tree->get_model();
        my @paths = _getSelectedRows($selection);
        return 0 unless defined $paths[0];
        my $uuid = $model->get_value($model->get_iter($paths[0]), 2);
        return 0 unless defined $uuid;

        if ($uuid eq '__PAC__ROOT__') {
            # Double-clicking the root "My connections" node opens the
            # new-connection dialog; groups still toggle expansion and
            # connections still launch.  The modal dialog is deferred out
            # of the GDK double-click event so the tree's pointer grab is
            # released before its nested main loop starts.
            Glib::Timeout->add(0, sub {
                $$self{_GUI}{connAddBtn}->clicked();
                return 0;
            });
            return 1;
        } elsif ($$self{_CFG}{'environments'}{$uuid}{'_is_group'}) {
            $tree->row_expanded($paths[0]) ? $tree->collapse_row($paths[0]) : $tree->expand_row($paths[0], 0);
        } else {
            $$self{_GUI}{connExecBtn}->clicked();
        }
    });

    # Capture tree rows collapsing
    $$self{_GUI}{treeConnections}->signal_connect('row_collapsed' => sub {
        my ($tree, $iter, $path) = @_;

        my $selection = $$self{_GUI}{treeConnections}->get_selection();
        my $modelsort = $$self{_GUI}{treeConnections}->get_model();
        my $model = $modelsort->get_model();
        my $group_uuid = $model->get_value($modelsort->convert_iter_to_child_iter($modelsort->get_iter($path)), 2);
        $$self{_GUI}{treeConnections}->columns_autosize();
        if ($group_uuid eq '__PAC__ROOT__') {
            return 0;
        }
        $model->set($modelsort->convert_iter_to_child_iter($modelsort->get_iter($path)), 0, $GROUPICONCLOSED);
        return 1;
    });

    # Capture tree rows expanding
    $$self{_GUI}{treeConnections}->signal_connect('row_expanded' => sub {
        my ($tree, $iter, $path) = @_;

        my $selection = $$self{_GUI}{treeConnections}->get_selection();
        my $modelsort = $$self{_GUI}{treeConnections}->get_model();
        my $model = $modelsort->get_model();
        my $group_uuid = $model->get_value($modelsort->convert_iter_to_child_iter($modelsort->get_iter($path)), 2);
        if ($group_uuid eq '__PAC__ROOT__') {
            return 0;
        }
        $model->set($modelsort->convert_iter_to_child_iter($modelsort->get_iter($path)), 0, $GROUPICONOPEN);
        foreach my $child ($$self{_GUI}{treeConnections}->_getChildren($group_uuid, 1, 0)) {
            $model->set($modelsort->convert_iter_to_child_iter($modelsort->get_iter($$self{_GUI}{treeConnections}->_getPath($child))), 0, $GROUPICONCLOSED);
        }
        return 1;
    });

    # Capture 'treeconnections' right click
    $$self{_GUI}{treeConnections}->signal_connect('button_press_event' => sub {
        my ($widget, $event) = @_;
        if ($event->button eq 3) {
            if (@SELECTED_UUIDS && $#SELECTED_UUIDS>0) {
                # There are selected rows, abort reselecting
                return 1;
            }
        }
        return 0;
    });

    $$self{_GUI}{treeConnections}->signal_connect('button_release_event' => sub {
        my ($widget, $event) = @_;

        if ($event->button ne 3) {
            # Load selected rows from left click
            @SELECTED_UUIDS = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();
            return 0;
        }
        if (!@SELECTED_UUIDS || $#SELECTED_UUIDS<1) {
            # There is only one selected element, is obsolete, selecte the current one
            @SELECTED_UUIDS = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();
        }
        $self->_treeConnections_menu($event);
        return 1;
    });

    # Capture 'add connection' button clicked
    $$self{_GUI}{connAddBtn}->signal_connect('clicked' => sub {
        my @groups = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();
        my $group_uuid = $groups[0];
        if (!(($group_uuid eq '__PAC__ROOT__') || $$self{_CFG}{'environments'}{$group_uuid}{'_is_group'})) {
            return 1;
        }
        # Prepare the input window
        # F2: one value for name and title; the dialog returns it trimmed.
        my $new_conn = _wAddRenameNode('add', $$self{_CFG}, $group_uuid);
        if ((! defined $new_conn) || ($new_conn =~ /^\s*$/go) || ($new_conn eq '__PAC__ROOT__')) {
            return 1;
        }
        my $uuid = Data::UUID->new();
        my $txt_uuid = lc($uuid->create_str());
        undef $uuid;

        # Create and initialize the new connection in configuration
        $$self{_CFG}{'environments'}{$txt_uuid}{'_is_group'} = 0;
        $$self{_CFG}{'environments'}{$txt_uuid}{'name'} = $new_conn;
        $$self{_CFG}{'environments'}{$txt_uuid}{'parent'} = $group_uuid;
        $$self{_CFG}{'environments'}{$txt_uuid}{'description'} = sprintf(_t("Connection with '%s'"), $new_conn);
        $$self{_CFG}{'environments'}{$txt_uuid}{'screenshots'} = [];
        # F2: name and title are a single value - store the same scalar under
        # both keys (asbru_conn reads them separately).
        $$self{_CFG}{'environments'}{$txt_uuid}{'title'} = $new_conn;
        $$self{_CFG}{'environments'}{$txt_uuid}{'method'} = 'ssh';
        $$self{_CFG}{'environments'}{$txt_uuid}{'ip'} = '';
        $$self{_CFG}{'environments'}{$txt_uuid}{'port'} = 22;
        $$self{_CFG}{'environments'}{$txt_uuid}{'user'} = '';
        $$self{_CFG}{'environments'}{$txt_uuid}{'pass'} = '';
        $$self{_CFG}{'environments'}{$txt_uuid}{'use proxy'} = 0;
        $$self{_CFG}{'environments'}{$txt_uuid}{'options'} = '';
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'local before'} } = ();
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'local connected'} } = ();
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'local after'} } = ();
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'macros'} } = ();
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'expect'} } = ();

        _cfgSanityCheck($$self{_CFG});

        # Add the node to the tree
        $$self{_GUI}{treeConnections}->_addNode($$self{_CFG}{'environments'}{$txt_uuid}{'parent'}, $txt_uuid, $self->__treeBuildNodeName($txt_uuid), $$self{_METHODS}{ $$self{_CFG}{'environments'}{$txt_uuid}{'method'} }{'icon'});
        $$self{_GUI}{treeConnections}->_setTreeFocus($txt_uuid);

        # Add the node to the parent's childs list
        $$self{_CFG}{'environments'}{$group_uuid}{'children'}{$txt_uuid} = 1;

        $self->_updateGUIPreferences();

        $$self{_EDIT}->show($txt_uuid, 'new');

        $FUNCS{_TRAY}->set_tray_menu();
        $self->_setCFGChanged(1);
        return 1;
    });

    # Capture 'quick connect' button clicked
    $$self{_GUI}{connQuickBtn}->signal_connect('clicked' => sub {
        my $txt_uuid = '__PAC__QUICK__CONNECT__';

        # Create and initialize the new connection in configuration
        $$self{_CFG}{'environments'}{$txt_uuid}{'_is_group'} = 0;
        $$self{_CFG}{'environments'}{$txt_uuid}{'name'} = 'Quick Connect';
        $$self{_CFG}{'environments'}{$txt_uuid}{'parent'} = '__PAC__ROOT__';
        $$self{_CFG}{'environments'}{$txt_uuid}{'description'} = _t('Quick Connection');
        $$self{_CFG}{'environments'}{$txt_uuid}{'screenshots'} = [];
        $$self{_CFG}{'environments'}{$txt_uuid}{'title'} = 'Quick Connect';
        $$self{_CFG}{'environments'}{$txt_uuid}{'method'} = 'ssh';
        $$self{_CFG}{'environments'}{$txt_uuid}{'ip'} = '';
        $$self{_CFG}{'environments'}{$txt_uuid}{'port'} = 22;
        $$self{_CFG}{'environments'}{$txt_uuid}{'user'} = '';
        $$self{_CFG}{'environments'}{$txt_uuid}{'pass'} = '';
        $$self{_CFG}{'environments'}{$txt_uuid}{'use proxy'} = 0;
        $$self{_CFG}{'environments'}{$txt_uuid}{'options'} = '';
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'local before'} } = ();
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'local connected'} } = ();
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'local after'} } = ();
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'macros'} } = ();
        @{ $$self{_CFG}{'environments'}{$txt_uuid}{'expect'} } = ();

        _cfgSanityCheck($$self{_CFG});

        $$self{_EDIT}->show($txt_uuid, 'quick');

        return 1;
    });

    ###############################
    # OTHER CALLBACKS
    ###############################

    $$self{_GUI}{connSearch}->signal_connect('clicked' => sub {
        if (!$$self{_GUI}{_vboxSearch}->get_visible) {
            $$self{_SHOWFINDTREE} = 1;
            $$self{_GUI}{_vboxSearch}->show();
            $$self{_GUI}{_entrySearch}->grab_focus();
        } else {
            $$self{_SHOWFINDTREE} = 0;
            $$self{_GUI}{_vboxSearch}->hide();
        }
    });
    $$self{_GUI}{_entrySearch}->signal_connect('key_press_event' => sub {
        my ($widget, $event) = @_;
        # Capture 'escape' keypress to hide the interactive search

        my $action = $FUNCS{_KEYBINDS}->GetAction('pactabs', $widget, $event);

        if ($action eq 'Escape') {
            $$self{_SHOWFINDTREE} = 0;
            $$self{_GUI}{_entrySearch}->set_text('');
            $$self{_GUI}{_vboxSearch}->hide();
            $$self{_GUI}{treeConnections}->grab_focus();
            return 1;
        }
        # Capture 'up arrow'  keypress to move to previous ocurrence
        elsif ($action eq 'Up') {
            $$self{_GUI}{_btnPrevSearch}->clicked();
            return 1;
        }
        # Capture 'down arrow'  keypress to move to next ocurrence
        elsif ($action eq 'Down') {
            $$self{_GUI}{_btnNextSearch}->clicked();
            return 1;
        }
        return 0
    });

    $$self{_GUI}{_entrySearch}->signal_connect('activate' => sub {
        my @sel = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();
        if ((scalar(@sel)==1)&&($sel[0] ne '__PAC__ROOT__')&&(!$$self{_CFG}{'environments'}{$sel[0]}{'_is_group'})&&($$self{_GUI}{_entrySearch}->get_chars(0, -1) ne '')) {
            $$self{_GUI}{connExecBtn}->clicked();
        }
    });
    $$self{_GUI}{_entrySearch}->signal_connect('focus_out_event' => sub {
        $$self{_SHOWFINDTREE} = 0;
        $$self{_GUI}{_vboxSearch}->hide();
        $$self{_GUI}{_entrySearch}->set_text('');
    });
    foreach my $what ('Name', 'Host', 'Desc') {
        $$self{_GUI}{"_rbSearch" . $what}->signal_connect('toggled' => sub {
            my $text = $$self{_GUI}{_entrySearch}->get_chars(0, -1);
            $$self{_GUI}{_btnPrevSearch}->set_sensitive(0);
            $$self{_GUI}{_btnNextSearch}->set_sensitive(0);
            if ($text eq '') {
                return 0;
            }
            my $where = 'name';
            $$self{_GUI}{_rbSearchHost}->get_active() and $where = 'host';
            $$self{_GUI}{_rbSearchDesc}->get_active() and $where = 'desc';
            $$self{_GUI}{_RESULT} = $self->__search($text, $$self{_GUI}{treeConnections}, $where);
            $$self{_GUI}{_ACTUAL} = 0;
            if (@{ $$self{_GUI}{_RESULT} }) {
                $$self{_GUI}{_btnPrevSearch}->set_sensitive(1);
                $$self{_GUI}{_btnNextSearch}->set_sensitive(1);
                $$self{_GUI}{treeConnections}->_setTreeFocus($$self{_GUI}{_RESULT}[ $$self{_GUI}{_ACTUAL} ]);
            }
            return 0;
        });
    }
    $$self{_GUI}{_entrySearch}->signal_connect('changed' => sub {
        my $text = $$self{_GUI}{_entrySearch}->get_chars(0, -1);
        $$self{_GUI}{_btnPrevSearch}->set_sensitive(0);
        $$self{_GUI}{_btnNextSearch}->set_sensitive(0);
        if ($text eq '') {
            return 0;
        }
        my $where = 'name';
        $$self{_GUI}{_rbSearchHost}->get_active() and $where = 'host';
        $$self{_GUI}{_rbSearchDesc}->get_active() and $where = 'desc';
        $$self{_GUI}{_RESULT} = $self->__search($text, $$self{_GUI}{treeConnections}, $where);
        $$self{_GUI}{_ACTUAL} = 0;
        if (@{ $$self{_GUI}{_RESULT} }) {
            $$self{_GUI}{_btnPrevSearch}->set_sensitive(1);
            $$self{_GUI}{_btnNextSearch}->set_sensitive(1);
            $$self{_GUI}{treeConnections}->_setTreeFocus($$self{_GUI}{_RESULT}[ $$self{_GUI}{_ACTUAL} ]);
        } else {
            $$self{_GUI}{_btnPrevSearch}->set_sensitive(0);
            $$self{_GUI}{_btnNextSearch}->set_sensitive(0);
            $$self{_GUI}{treeConnections}->_setTreeFocus('__PAC__ROOT__');
        }
        return 0;
    });

    $$self{_GUI}{_btnPrevSearch}->signal_connect('clicked' => sub {
        if (!@{$$self{_GUI}{_RESULT}}) {
            return 1;
        }
        if ($$self{_GUI}{_ACTUAL} == 0) {
            $$self{_GUI}{_ACTUAL} = $#{$$self{_GUI}{_RESULT}};
        } else {
            $$self{_GUI}{_ACTUAL}--;
        }
        $$self{_GUI}{treeConnections}->_setTreeFocus($$self{_GUI}{_RESULT}[$$self{_GUI}{_ACTUAL}]);
        return 1;
    });

    $$self{_GUI}{_btnNextSearch}->signal_connect('clicked' => sub {
        if (!@{$$self{_GUI}{_RESULT}}) {
            return 1;
        }
        if ($$self{_GUI}{_ACTUAL} == $#{ $$self{_GUI}{_RESULT} }) {
            $$self{_GUI}{_ACTUAL} = 0;
        } else {
            $$self{_GUI}{_ACTUAL}++;
        }
        $$self{_GUI}{treeConnections}->_setTreeFocus($$self{_GUI}{_RESULT}[ $$self{_GUI}{_ACTUAL} ]);
        return 1;
    });

    $$self{_GUI}{showConnBtn}->signal_connect('toggled' => sub {
        $self->_doToggleDisplayConnectionsList();
        return 1;
    });

    # Catch buttons' keypresses
    $$self{_GUI}{connExecBtn}->signal_connect('clicked' => sub {
        my ($tree,@idx,%tmp);
        my $pnum = $$self{_GUI}{nbTree}->get_current_page();
        if  ($$self{_GUI}{nbTree}->get_nth_page($pnum) eq $$self{_GUI}{scroll1}) {
            $tree = $$self{_GUI}{treeConnections};
        } elsif ($$self{_GUI}{nbTree}->get_nth_page($pnum) eq $$self{_GUI}{scroll2}) {
            $tree = $$self{_GUI}{treeFavourites};
        } elsif ($$self{_GUI}{nbTree}->get_nth_page($pnum) eq $$self{_GUI}{scroll3}) {
            $tree = $$self{_GUI}{treeHistory};
        } else {
            my @sel = $$self{_GUI}{treeClusters}->_getSelectedNames();
            $self->_startCluster($sel[0]);
            return 1;
        }
        if (!$tree->_getSelectedUUIDs()) {
            return 1;
        }
        foreach my $uuid ($tree->_getSelectedUUIDs()) {
            if (($$self{_CFG}{'environments'}{$uuid}{'_is_group'}) || ($uuid eq '__PAC__ROOT__')) {
                my @children = $$self{_GUI}{treeConnections}->_getChildren($uuid, 0, 1);
                foreach my $child (@children) {
                    if (!$$self{_CFG}{'environments'}{$child}{'_is_group'}) {
                        $tmp{$child} = 1;
                    }
                }
            } else {
                $tmp{$uuid} = 1;
            }
        }
        map push(@idx,[$_]),keys %tmp;
        $self->_launchTerminals(\@idx);
    });
    $$self{_GUI}{configBtn}->signal_connect('clicked' => sub {
        $$self{_CONFIG}->show();
    });
    $$self{_GUI}{connEditBtn}->signal_connect('clicked' => sub {
        my $tree = $self->_getCurrentTree();
        my @sel = $tree->_getSelectedUUIDs();

        if (!scalar(@sel)) {
            return 1;
        }
        my $is_group = 0;
        my $is_root = 0;

        foreach my $uuid (@sel) {
            if ($uuid eq '__PAC__ROOT__') {
                $is_root = 1;
            }
            if ($$self{_CFG}{'environments'}{$uuid}{'_is_group'}) {
                $is_group = 1;
            }
        }
        if (((scalar(@sel)>1) || ((scalar(@sel)==1) && $is_group)) && ($self->_hasProtectedChildren(\@sel))) {
            return _wMessage($$self{_GUI}{main}, (scalar(@sel) > 1 ? _t("Cannot Bulk Edit selection:\nThere are <b>Protected</b> nodes selected") : _t("Cannot Edit selection:\nThere are <b>Protected</b> nodes selected")));
        }

        if ((scalar(@sel) == 1) && (! $is_group)) {
            $$self{_EDIT}->show($sel[0]);
        } elsif ((scalar(@sel) > 1) || ((scalar(@sel) == 1) && $is_group)) {
            # _bulkEdit returns four values (\%list, $all, cipher-slot, $cond);
            # this call passes cipher=0, so the cipher slot is always undef.
            # Skip it explicitly - capturing only three variables put the cipher
            # slot into $cond and the condition filter never ran (B4).
            my ($list, $all, undef, $cond) = $self->_bulkEdit(sprintf(_t('%s (v%s) : Bulk Edit'), $APPNAME, $APPVERSION), sprintf(_t("Bulk Editing <b>%d</b> nodes.\nSelect and change the values you want to modify in the list below.\n<b>Only those checked will be affected.</b>\nFor Regular Expressions, <b>Match pattern</b> will substituted with <b>New value</b>,\nmuch like Perl's: <b>s/<span foreground=\"#E60023\">Match pattern</span>/<span foreground=\"#04C100\">New value</span>/g</b>"), scalar(@sel)), $is_group, 0, 1);
            if (!defined $list) {
                return 1;
            }
            # F5: when a condition is set, filter the affected connections
            # BEFORE any crypto runs - the condition matches plaintext only,
            # and connections it excludes must not be decrypted at all.
            my @affected = $self->_bulkListAffectedEnvs(\@sel, $all);
            if ($cond && @affected) {
                # F5 review: an empty expansion (e.g. an empty group) stays a
                # silent no-op like the condition-less path - only a non-empty
                # set filtered down to zero earns the 'no match' message.
                @affected = grep {
                    _bulkConditionMatches($$self{_CFG}{'environments'}{$_}, $cond->{'field'}, $cond->{'value'})
                } @affected;
                if (!@affected) {
                    return _wMessage($$self{_GUI}{main}, sprintf(_t("No connection matches the condition:\n\n\t<b>%s</b>\n\nNothing was changed."), __($cond->{'field'} . ' = ' . $cond->{'value'})));
                }
            }
            # Lazy-crypt: _substCFG() works on raw field values, so when the
            # list touches encrypted fields (pass, passphrase, expect/send,
            # hidden-field deletion) exactly those fields are decrypted - or,
            # when a literal change discards the old value, only their markers
            # are cleared.  Idempotent; the save path re-encrypts the
            # unmarked plaintext via cipher_pending().
            if (_bulkListTouchesSecrets($list)) {
                $self->_prepareBulkSecrets(\@sel, $list, $all, \@affected);
            }
            foreach my $uuid (@affected) {
                _substCFG($$self{_CFG}{'environments'}{$uuid}, $list);
            }
            $self->_setCFGChanged(1);
        }
    });
    $$self{_GUI}{shellBtn}->signal_connect('clicked' => sub {
        $self->_launchTerminals([[ '__PAC_SHELL__' ]]);
        return 1;
    });
    $$self{_GUI}{clusterBtn}->signal_connect('clicked' => sub {
        $$self{_CLUSTER}->show();
    });
    $$self{_GUI}{connFavourite}->signal_connect('toggled' => sub {
        if ($$self{_NO_PROPAGATE_FAV_TOGGLE}) {
            return 1;
        }
        my $tree = $self->_getCurrentTree();
        if (!$tree->_getSelectedUUIDs()) {
            return 1;
        }
        $self->_setFavourite($$self{_GUI}{connFavourite}->get_active(),$tree);
        return 1;
    });
    $$self{_GUI}{scriptsBtn}->signal_connect('clicked' => sub { $$self{_SCRIPTS}->show(); });
    $$self{_GUI}{pccBtn}->signal_connect('clicked' => sub { $$self{_PCC}->show(); });
    if ($ENV{ASBRU_DEBUG}) {
        $$self{_GUI}{quitBtn}->signal_connect('clicked' => sub {
            my $age = time() - ($self->{_START_TS} // time);
            print STDERR "DEBUG: quitBtn clicked ignored under ASBRU_DEBUG (age=${age}s)\n";
            return 1; # ignore accidental activations during debug runs
        });
    } else {
        $$self{_GUI}{quitBtn}->signal_connect('clicked' => sub {
            print STDERR "DEBUG: quitBtn clicked -> invoking _quitProgram()\n" if $ENV{ASBRU_DEBUG};
            $self->_quitProgram();
        });
    }
    $$self{_GUI}{saveBtn}->signal_connect('clicked' => sub { $self->_saveConfiguration(); });
    $$self{_GUI}{aboutBtn}->signal_connect('clicked' => sub { $self->_showAboutWindow(); });
    $$self{_GUI}{wolBtn}->signal_connect('clicked' => sub { _wakeOnLan(); });
    $$self{_GUI}{lockApplicationBtn}->signal_connect('toggled' => sub {
        if ($$self{_GUI}{lockApplicationBtn}->get_active()) {
            $self->_lockAsbru();
            # Update icon to locked
            $$self{_GUI}{lockApplicationBtn}->set_image(PACIcons::icon_image('lock_on','changes-prevent'));
        } else {
            $self->_unlockAsbru();
            # Update icon to unlocked
            $$self{_GUI}{lockApplicationBtn}->set_image(PACIcons::icon_image('lock_off','changes-allow'));
        }
    });
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{nodeClose}->signal_connect('clicked' => sub { $$self{_GUI}{main}->close(); });
    }

    # Capture CONN TAB page switching
    $$self{_GUI}{nbTree}->signal_connect('switch_page' => sub {
        my ($nb, $p, $pnum) = @_;

        $$self{_NO_PROPAGATE_FAV_TOGGLE} = 1;
        $$self{_GUI}{connFavourite}->set_active(0);
        $$self{_GUI}{connFavourite}->set_sensitive(0);
    $$self{_GUI}{connFavourite}->set_image(PACIcons::icon_image('favourite_off','asbru-favourite-off'));
        $$self{_NO_PROPAGATE_FAV_TOGGLE} = 0;

        my $page = $$self{_GUI}{nbTree}->get_nth_page($pnum);

        if ($page eq $$self{_GUI}{scroll1}) {
            # Connections
            $self->_updateGUIPreferences();
        } elsif ($page eq $$self{_GUI}{scroll2}) {
            # Favourites
            $self->_updateFavouritesList();
            $self->_updateGUIFavourites();
        } elsif ($page eq $$self{_GUI}{scroll3}) {
            # History
            $self->_updateGUIHistory();
        } else {
            # Clusters
            $self->_updateClustersList();
            $self->_updateGUIClusters();
        }
        return 1;
    });

    # Capture tabs events on pactabs window
    $$self{_GUI}{nb}->signal_connect('page_removed' => sub {
        if (!defined $$self{_GUI}{_PACTABS}) {
            return 1;
        }
        my $pages = $$self{_GUI}{nb}->get_n_pages();
        if ($pages == 0) {
            # No more tabs left: apply user preference
            $$self{_GUI}{_PACTABS}->hide();
            my $pref = $$self{_CFG}{defaults}{'when no more tabs'} // 0;
            if ($pref == 1) {
                # quit
                $self->_quitProgram();
            } elsif ($pref == 2) {
                # hide
                $$self{_TRAY}->set_active();
                # Trigger the "lock" procedure ?
                if ($$self{_CFG}{'defaults'}{'use gui password'} && $$self{_CFG}{'defaults'}{'use gui password tray'}) {
                    $$self{_GUI}{lockApplicationBtn}->set_active(1);
                }
                # Hide main window
                $self->_hideConnectionsList();
            } else {
                # nothing
            }
        } elsif ($pages == 1) {
            # Still one tab left: just reset focus UI, do not apply "no more tabs" preference
            $$self{_GUI}{treeConnections}->grab_focus();
            $$self{_GUI}{showConnBtn}->set_active(1);
        }
        return 1;
    });
    $$self{_GUI}{nb}->signal_connect('page_added' => sub {
        if (defined $$self{_GUI}{_PACTABS}) {
            if ($$self{_GUI}{nb}->get_n_pages) {
                $$self{_GUI}{_PACTABS}->show();
            }
        }
        return 1;
    });

    # Capture TABs window closing
    ! $$self{_CFG}{defaults}{'tabs in main window'} and $$self{_GUI}{_PACTABS}->signal_connect('delete_event' => sub {
        if ($$self{_GUILOCKED} || ! _wConfirm($$self{_GUI}{_PACTABS}, _t("Close <b>TABBED TERMINALS</b> Window ?"))) {
            return 1;
        }
        foreach my $uuid (keys %RUNNING) {
            # Should && this two together, will leave it for another time
            if (!defined $RUNNING{$uuid}{'terminal'}) {
                next;
            }
            if (!($RUNNING{$uuid}{'terminal'}{_TABBED} || $RUNNING{$uuid}{'terminal'}{_RETABBED})) {
                next;
            }
            $RUNNING{$uuid}{'terminal'}->stop('force');
        }
        return 1;
    });

    # Capture some keypress on TABBED window
    $$self{_GUI}{_PACTABS}->signal_connect('key_press_event' => sub {
        my ($widget, $event) = @_;
        # Get current page's tab number
        my $curr_page = $$self{_GUI}{nb}->get_current_page();

        my $action = $FUNCS{_KEYBINDS}->GetAction('pactabs', $widget, $event);

        if (!$action) {
            return 0;
        } elsif ($action eq 'infotab') {
            $$self{_GUI}{nb}->set_current_page(0);
        } elsif ($action eq 'last') {
            $$self{_GUI}{nb}->set_current_page($$self{_PREVTAB});
        } elsif ($action eq 'next') {
            if ($curr_page == $$self{_GUI}{nb}->get_n_pages - 1) {
                $$self{_GUI}{nb}->set_current_page(0);
            } else {
                $$self{_GUI}{nb}->next_page();
            }
        } elsif ($action eq 'previous') {
            if ($curr_page == 0) {
                $$self{_GUI}{nb}->set_current_page(-1);
            } else {
                $$self{_GUI}{nb}->prev_page();
            }
        } elsif ($action eq 'Ctrl+0') {
            # Special case: if Ctrl+0 is not bind to an action then ignore it
            return 0;
        } elsif ($action =~ /^Ctrl\+(\d+)/) {
            my $n = $1;
            $$self{_GUI}{nb}->set_current_page($n - ($$self{_CFG}{'defaults'}{'tabs in main window'} ? 0 : 1));
        } else {
            return 0;
        }
        return 1;
    });

    # Capture some keypress on Description widget
    $$self{_GUI}{descView}->signal_connect('key_press_event' => sub {
        my ($widget, $event) = @_;
        my $keyval = '' . ($event->keyval);
        my $state = '' . ($event->state);

        my $action = $FUNCS{_KEYBINDS}->GetAction('pactabs', $widget, $event);

        # Check if <Ctrl>z is pushed
        if ($action eq 'Ctrl+z' || $action eq 'Ctrl+Z') {
            $$self{_GUI}{descBuffer}->set_text(pop(@{ $$self{_UNDO} }));
            return 1;
        }
        return 0;
    });

    # Capture text changes on Description widget
    $$self{_GUI}{descBuffer}->signal_connect('begin_user_action' => sub {
        $self->_setCFGChanged(1);
        push(@{ $$self{_UNDO} }, $$self{_GUI}{descBuffer}->get_property('text'));
        return 0;
    });

    $$self{_GUI}{descBuffer}->signal_connect('changed' => sub {
        my @sel = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();
        if (!(scalar(@sel) == 1 && $$self{_GUI}{nbTree}->get_current_page() == 0 && $$self{_GUI}{descView}->is_sensitive)) {
            return 0;
        }
        $$self{_CFG}{environments}{$sel[0]}{description} = $$self{_GUI}{descBuffer}->get_property('text');
        return 0;
    });

    # Capture TAB page switching
    $$self{_GUI}{nb}->signal_connect('switch_page' => sub {
        my ($nb, $p, $pnum) = @_;

        $$self{_PREVTAB} = $nb->get_current_page();

        $self->_doFocusPage($pnum);

        # Show/hide the button bar
        $$self{_GUI}{hbuttonbox1}->set_visible($pnum == 0 || !$$self{'_CFG'}{'defaults'}{'auto hide button bar'});

        # Show/hide the connections list
        if (($pnum == 0)&&($$self{_CFG}{'defaults'}{'auto hide connections list'})) {
            # Info Tab, show connection list
            $$self{_GUI}{showConnBtn}->set_active(1);
        } elsif (($$self{_CFG}{'defaults'}{'auto hide connections list'})&&($$self{_GUI}{showConnBtn}->get_active())) {
            $$self{_GUI}{showConnBtn}->set_active(0);
        }
        return 1;
    });

    # Capture window closing
    $$self{_GUI}{main}->signal_connect('delete_event' => sub {
        return $self->_onMainWindowDeleteEvent();
    });
    $$self{_GUI}{main}->signal_connect('destroy' => sub { exit 0; });

    # GUI size/position are saved explicitly by _quitProgram() while the
    # window is still mapped; saving on unmap stores wrong splitter widths.

    $$self{_GUI}{_vboxSearch}->signal_connect('map' => sub { $$self{_GUI}{_vboxSearch}->hide() unless $$self{_SHOWFINDTREE}; });

    # Capture 'main' keypress
    $$self{_GUI}{main}->signal_connect('key_press_event' => sub {
        my ($widget, $event) = @_;

        my $action = $FUNCS{_KEYBINDS}->GetAction('pacmain', $widget, $event);

        if (!$action) {
            return 0;
        } elsif ($action eq 'find') {
            $$self{_SHOWFINDTREE} = 1;
            $$self{_GUI}{_vboxSearch}->show();
            $$self{_GUI}{_entrySearch}->grab_focus();
        } elsif ($action eq 'quit') {
            $PACMain::FUNCS{_MAIN}->_quitProgram();
        } elsif ($action eq 'localshell') {
            $$self{_GUI}{shellBtn}->clicked();
        } elsif ($action eq 'showconnections') {
            $$self{_GUI}{showConnBtn}->clicked();
        } else {
            return 0;
        }
        return 1;
    });
    $$self{_SIGNALS}{_WINDOWSTATEVENT} = $$self{_GUI}{main}->signal_connect('window_state_event' => sub {
        $$self{_GUI}{maximized} = $_[1]->new_window_state eq 'maximized';
        return 0;
    });
    return 1;
}

###############################################################################
# AI-assisted modernization: Centralized Cosmic initialization to avoid
# duplicated object creation and previous unblessed reference / SNI issues.
# This method is idempotent and safe to call multiple times.
sub _initCosmicEnvironment {
    my $self = shift;
    return 0 unless $COSMIC; # nothing to do
    # Avoid re-initialization
    my $already_ws = defined $self->{_COSMIC_WORKSPACE};
    my $already_theme = defined $self->{_COSMIC_THEME};

    eval { require 'PACCosmicWorkspace.pm'; 1 } or do {
        print "WARNING: Could not load PACCosmicWorkspace ($@)\n" if $@; return 0; } unless $already_ws;
    eval { require 'PACCosmicTheme.pm'; 1 } or do {
        print "WARNING: Could not load PACCosmicTheme ($@)\n" if $@; } unless $already_theme;

    # Workspace
    if (!$already_ws) {
        eval {
            $FUNCS{_COSMIC_WORKSPACE} = $self->{_COSMIC_WORKSPACE} = PACCosmicWorkspace->new($self);
            if ($self->{_COSMIC_WORKSPACE} && $self->{_COSMIC_WORKSPACE}->can('is_workspace_integration_available') && $self->{_COSMIC_WORKSPACE}->is_workspace_integration_available()) {
                print "INFO: Cosmic workspace integration initialized\n";
                if ($self->{_CFG}{defaults}{'cosmic_workspace_tracking'}) {
                    $self->{_COSMIC_WORKSPACE}->enable_workspace_tracking();
                }
            } else {
                print "INFO: Cosmic workspace integration not available (capabilities missing)\n";
            }
        };
        print "WARNING: Cosmic workspace module failed to initialize: $@\n" if $@;
    }

    # Theme (optional)
    if (!$already_theme) {
        eval {
            $FUNCS{_COSMIC_THEME} = $self->{_COSMIC_THEME} = PACCosmicTheme->new($self);
            if ($self->{_COSMIC_THEME} && $self->{_COSMIC_THEME}->can('is_cosmic_theme_available') && $self->{_COSMIC_THEME}->is_cosmic_theme_available()) {
                print "INFO: Cosmic theme integration initialized\n";
                $self->{_COSMIC_THEME}->apply_cosmic_theme() if $self->{_COSMIC_THEME}->can('apply_cosmic_theme');
                if ($self->{_CFG}{defaults}{'cosmic_theme_monitoring'} && $self->{_COSMIC_THEME}->can('enable_theme_monitoring')) {
                    $self->{_COSMIC_THEME}->enable_theme_monitoring();
                }
                if ($self->{_COSMIC_THEME}->can('register_theme_callback')) {
                    $self->{_COSMIC_THEME}->register_theme_callback(sub {
                        my ($variant, $accent, $colors) = @_;
                        print "INFO: Theme changed to $variant variant\n";
                        $self->_updateGUIForThemeChange($variant, $accent, $colors) if $self->can('_updateGUIForThemeChange');
                    });
                }
            }
        };
        print "WARNING: Cosmic theme module failed to initialize: $@\n" if $@;
    }
    return 1;
}

sub _setFavourite {
    my ($self,$b,$tree) = @_;

    map $$self{_CFG}{'environments'}{$_}{'favourite'} = $b, $tree->_getSelectedUUIDs();
    if ($$self{_GUI}{nbTree}->get_current_page() == 1) {
        $self->_updateFavouritesList();
        $self->_updateGUIFavourites();
        $self->_updateGUIPreferences();
    }
    $$self{_GUI}{connFavourite}->set_image(PACIcons::icon_image($b ? 'favourite_on' : 'favourite_off','asbru-favourite-' . ($b ? 'on' : 'off')));
    $$self{_GUI}{connFavourite}->set_active($b);
    if ($UNITY) {
        $FUNCS{_TRAY}->set_tray_menu();
    }
    $self->_setCFGChanged(1);
}

sub _lockAsbru {
    my $self = shift;

    $$self{_GUI}{lockApplicationBtn}->set_image(PACIcons::icon_image('lock_on','changes-prevent'));
    $$self{_GUI}{lockApplicationBtn}->set_active(1);
    $$self{_GUI}{vboxCommandPanel}->set_sensitive(0);
    $$self{_GUI}{showConnBtn}->set_sensitive(0);
    $$self{_GUI}{shellBtn}->set_sensitive(0);
    $$self{_GUI}{quitBtn}->set_sensitive(0);
    $$self{_GUI}{saveBtn}->set_sensitive(0);
    $$self{_GUI}{configBtn}->set_sensitive(0);
    $$self{_GUI}{aboutBtn}->set_sensitive(0);
    $$self{_GUI}{wolBtn}->set_sensitive(0);

    if ($$self{_TABSINWINDOW}){
        $$self{_GUI}{_PACTABS}->set_sensitive(0);
    }
    foreach my $tmp_uuid (keys %RUNNING) {
        if (!defined $RUNNING{$tmp_uuid}{terminal}) {
            next;
        }
        if (ref($RUNNING{$tmp_uuid}{terminal}) =~ /^PACTerminal|PACShell$/go) {
            $RUNNING{$tmp_uuid}{terminal}->lock();
        }
    }
    $$self{_GUILOCKED} = 1;

    return 1;
}

sub _unlockAsbru {
    my $self = shift;

    if (!$CIPHER->salt()) {
        $CIPHER->salt(pack('Q',$SALT));
    }
    my $pass = _wEnterValue($$self{_GUI}{main}, _t('GUI Unlock'), _t('Enter current GUI Password to remove protection...'), undef, 0, 'asbru-protected');
    if ((! defined $pass) || ($pass ne $CIPHER->decrypt_hex($$self{_CFG}{'defaults'}{'gui password'}))) {
        $$self{_GUI}{lockApplicationBtn}->set_active(1);
        _wMessage($$self{_WINDOWCONFIG}, _t('ERROR: Wrong password!!'));
        return 0;
    }

    $$self{_GUI}{lockApplicationBtn}->set_image(PACIcons::icon_image('lock_off','changes-allow'));
    $$self{_GUI}{lockApplicationBtn}->set_active(0);
    $$self{_GUI}{vboxCommandPanel}->set_sensitive(1);
    $$self{_GUI}{showConnBtn}->set_sensitive(1);
    $$self{_GUI}{shellBtn}->set_sensitive(1);
    $$self{_GUI}{quitBtn}->set_sensitive(1);
    $$self{_GUI}{saveBtn}->set_sensitive(1);
    $$self{_GUI}{configBtn}->set_sensitive(1);
    $$self{_GUI}{aboutBtn}->set_sensitive(1);
    $$self{_GUI}{wolBtn}->set_sensitive(1);

    if ($$self{_TABSINWINDOW}) {
        $$self{_GUI}{_PACTABS}->set_sensitive(1);
    }
    foreach my $tmp_uuid (keys %RUNNING) {
        if (!defined $RUNNING{$tmp_uuid}{terminal}) {
            next;
        }
        if (ref($RUNNING{$tmp_uuid}{terminal}) =~ /^PACTerminal|PACShell$/go) {
            $RUNNING{$tmp_uuid}{terminal}->unlock();
        }
    }
    $$self{_GUILOCKED} = 0;

    return 1;
}

sub __search {
    my $self = shift;
    my $text = shift;
    my $tree = shift;
    my $where = shift // 'name';

    my @result;
    my $model = $tree->get_model();
    $model->foreach(sub {
        my ($store, $path, $iter) = @_;
        my $elem_uuid = $model->get_value($model->get_iter($path), 2);
        my %elem;
        $elem{name} = $$self{_CFG}{environments}{$elem_uuid}{name} // '';
        $elem{host} = $$self{_CFG}{environments}{$elem_uuid}{ip} // '';
        $elem{desc} = $$self{_CFG}{environments}{$elem_uuid}{description} // '';
        if ($elem{$where} !~ /$text/gi) {
            return 0;
        }
        push(@result, $elem_uuid);
        return 0;
    });
    return \@result;
}

sub __treeBuildNodeName {
    my $self = shift;
    my $uuid = shift;
    my $name = shift;
    my $bold = '';
    my $pset = '';

    my $is_group = $$self{_CFG}{'environments'}{$uuid}{'_is_group'} // 0;
    my $protected = ($$self{_CFG}{'environments'}{$uuid}{'_protected'} // 0) || 0;
    my $p_set = $$self{_CFG}{defaults}{'protected set'};
    my $p_unset = $$self{_CFG}{defaults}{'unprotected set'} // 'foreground';
    my $p_color = $$self{_CFG}{defaults}{'protected color'};
    my $p_uncolor = $$self{_CFG}{defaults}{'unprotected color'} // '#000000';

    # For connection tree, let CSS handle the color instead of forcing Pango markup
    # This ensures consistency with the rest of the GTK theme
    if ($$self{_CFG}{defaults}{theme} eq 'system' || $$self{_CFG}{defaults}{theme} eq 'asbru-dark' || $$self{_CFG}{defaults}{theme} eq 'default') {
        # Skip color override for connection tree elements - let CSS do the work
        # Only set color for protected items or non-tree elements
        if ($protected) {
            my $auto_color = $self->_getSystemThemeTextColor();
            $p_uncolor = $auto_color if $auto_color;
        } else {
            # For unprotected tree elements, don't set color - let CSS handle it
            $p_unset = '' if !$protected;
            $p_uncolor = '';
        }
    }

    if ($name) {
        $name = __($name);
    } else {
        $name = __($$self{_CFG}{'environments'}{$uuid}{'name'});
    }
    if ($is_group) {
        $bold = " weight='bold'";
    }
    if ($protected) {
        $pset = "$p_set='$p_color'";
    } else {
        # Only set color if we have a color to set
        if ($p_uncolor && $p_unset) {
            $pset = "$p_unset='$p_uncolor'";
        }
    }
    $name = "<span$bold font='$$self{_CFG}{defaults}{'tree font'}'> $name</span>";
    if ($pset) {
        $name = "<span $pset$bold font='$$self{_CFG}{defaults}{'tree font'}'> $name</span>";
    }

    return $name;
}

sub _getSystemThemeTextColor {
    my $self = shift;
    
    # Cache the result to avoid repeated expensive calls
    if (defined $$self{_CACHED_THEME_COLOR} && time() - $$self{_CACHED_THEME_TIME} < 5) {
        return $$self{_CACHED_THEME_COLOR};
    }
    
    # Try to detect if we're using a dark theme
    my $is_dark = 0;
    
    # Method 1: Check KDE theme settings
    if ($ENV{XDG_CURRENT_DESKTOP} =~ /kde/i) {
        # For KDE, check if the current theme contains "dark" or if it's a known dark theme
        my ($kde_theme, $e1, $c1) = PACUtils::run_cmd({ argv => ['kreadconfig6', '--group', 'General', '--key', 'ColorScheme'] });
        if ($c1 != 0 || $kde_theme eq '') { ($kde_theme) = PACUtils::run_cmd({ argv => ['kreadconfig5', '--group', 'General', '--key', 'ColorScheme'] }); }
        chomp $kde_theme;
        $is_dark = 1 if $kde_theme =~ /dark|opensusedark|breeze.*dark/i;

        # Also check the window decoration theme
        my ($kde_window_theme, $e2, $c2) = PACUtils::run_cmd({ argv => ['kreadconfig6', '--group', 'org.kde.kdecoration2', '--key', 'theme'] });
        if ($c2 != 0 || $kde_window_theme eq '') { ($kde_window_theme) = PACUtils::run_cmd({ argv => ['kreadconfig5', '--group', 'org.kde.kdecoration2', '--key', 'theme'] }); }
        $is_dark = 1 if $kde_window_theme =~ /dark/i;

        # Fallback: check if system prefers dark mode globally
        my ($kde_global_theme, $e3, $c3) = PACUtils::run_cmd({ argv => ['kreadconfig6', '--group', 'KDE', '--key', 'LookAndFeelPackage'] });
        if ($c3 != 0 || $kde_global_theme eq '') { ($kde_global_theme) = PACUtils::run_cmd({ argv => ['kreadconfig5', '--group', 'KDE', '--key', 'LookAndFeelPackage'] }); }
        $is_dark = 1 if $kde_global_theme =~ /dark/i;

        print STDERR "DEBUG: KDE theme detection - kde_theme: '$kde_theme', window: '$kde_window_theme', global: '$kde_global_theme', is_dark: $is_dark\n" if $ENV{ASBRU_DEBUG};
    }
    
    # Method 2: Check COSMIC theme settings (original code)
    if (!$is_dark && $ENV{XDG_CURRENT_DESKTOP} =~ /cosmic/i) {
        # For COSMIC, check if the system prefers dark mode
        my ($cosmic_dark) = PACUtils::run_cmd({ argv => ['gsettings', 'get', 'org.gnome.desktop.interface', 'color-scheme'] });
        $is_dark = 1 if $cosmic_dark =~ /prefer-dark/;

        # Also check for dark window theme
        my ($window_theme) = PACUtils::run_cmd({ argv => ['gsettings', 'get', 'org.gnome.desktop.wm.preferences', 'theme'] });
        $is_dark = 1 if $window_theme =~ /dark/i;

        # COSMIC specific: check for dark appearance
        my ($cosmic_appearance) = PACUtils::run_cmd({ argv => ['dconf', 'read', '/org/cosmic/desktop/appearance'] });
        $is_dark = 1 if $cosmic_appearance =~ /dark/i;
    }
    
    # Method 3: Check GTK theme name
    if (!$is_dark) {
        my $gtk_theme = $ENV{GTK_THEME};
        if (!defined $gtk_theme || $gtk_theme eq '') {
            ($gtk_theme) = PACUtils::run_cmd({ argv => ['gsettings', 'get', 'org.gnome.desktop.interface', 'gtk-theme'] });
        }
        $is_dark = 1 if ($gtk_theme // '') =~ /dark/i;
    }
    
    # Method 4: Heuristic based on known dark themes
    if (!$is_dark) {
        my $gtk_env = $ENV{GTK_THEME} // '';
        my ($gtk_sys) = PACUtils::run_cmd({ argv => ['gsettings', 'get', 'org.gnome.desktop.interface', 'gtk-theme'] });
        my $all_theme_info = "GTK: $gtk_env\n$gtk_sys";
        $is_dark = 1 if $all_theme_info =~ /breeze.*dark|adwaita.*dark|arc.*dark|numix.*dark/i;
    }
    
    # Method 5: For openSUSE with Breeze theme, assume dark if no explicit light theme
    if (!$is_dark && -f '/etc/os-release') {
        my ($os_info) = PACUtils::run_cmd({ argv => ['/bin/cat', '/etc/os-release'] });
        if ($os_info =~ /opensuse/i) {
            my ($current_theme) = PACUtils::run_cmd({ argv => ['gsettings', 'get', 'org.gnome.desktop.interface', 'gtk-theme'] });
            # If it's Breeze and not explicitly light, assume it follows system dark preference
            if ($current_theme =~ /breeze/i && $current_theme !~ /light/i) {
                # Check if system has dark preference through various methods
                if (-f "$ENV{HOME}/.config/kdeglobals") {
                    my ($grep_out, undef, $grep_code) = PACUtils::run_cmd({ argv => ['/bin/grep', '-i', 'colorscheme.*dark', "$ENV{HOME}/.config/kdeglobals"] });
                    $is_dark = 1 if $grep_code == 0 && $grep_out ne '';
                }
            }
        }
    }
    
    # Method 6: Check if TreeView has dark background (heuristic) 
    if (!$is_dark && $$self{_GUI}{treeConnections}) {
        eval {
            my $style_context = $$self{_GUI}{treeConnections}->get_style_context();
            if ($style_context) {
                my $bg_color = $style_context->get_background_color('normal');
                if ($bg_color && ref($bg_color) eq 'Gtk3::Gdk::RGBA') {
                    # If background is dark (sum of RGB < 1.5), use light text
                    my $brightness = $bg_color->red + $bg_color->green + $bg_color->blue;
                    $is_dark = 1 if $brightness < 1.5;
                }
            }
        };
    }
    
    # Method 7: Heuristic - if current window has dark background, assume dark theme
    if (!$is_dark && $$self{_GUI}{main}) {
        eval {
            my $style_context = $$self{_GUI}{main}->get_style_context();
            if ($style_context) {
                my $bg_color = $style_context->get_background_color('normal');
                if ($bg_color && ref($bg_color) eq 'Gtk3::Gdk::RGBA') {
                    my $brightness = $bg_color->red + $bg_color->green + $bg_color->blue;
                    $is_dark = 1 if $brightness < 1.5;
                }
            }
        };
    }
    
    print STDERR "DEBUG: Theme detection - is_dark: $is_dark (cached for 5s)\n" if $ENV{ASBRU_DEBUG};
    
    # Cache the result
    my $color = $is_dark ? '#e6e6e6' : '#000000';
    $$self{_CACHED_THEME_COLOR} = $color;
    $$self{_CACHED_THEME_TIME} = time();
    
    return $color;
}

sub _getConnectionTypeIcon {
    my $self = shift;
    my $method = shift // '';
    
    my $icon;
    
    # Use method-specific icons based on asbru_method_* naming
    if ($method eq 'SSH') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_ssh.svg");
    } elsif ($method =~ /^RDP|xfreerdp|rdesktop/i) {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_rdesktop.svg");
    } elsif ($method eq 'VNC') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_vncviewer.svg");
    } elsif ($method eq 'SFTP') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_sftp.svg");
    } elsif ($method eq 'FTP') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_ftp.svg");
    } elsif ($method eq 'Telnet') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_telnet.svg");
    } elsif ($method eq 'MOSH') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_mosh.svg");
    } elsif ($method eq 'WebDAV') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_cadaver.svg");
    } elsif ($method eq 'Generic Command') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_generic.svg");
    } elsif ($method eq 'PACShell' || $method eq 'Local') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_local.svg");
    } elsif ($method eq 'IBM 3270/5250') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_3270.svg");
    } elsif ($method eq 'Serial (cu)') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_cu.svg");
    } elsif ($method eq 'Serial (remote-tty)') {
        $icon = _pixBufFromFile("$$self{_THEME}/asbru_method_remote-tty.svg");
    }
    
    # Fallback to default connection icon if method-specific icon not found
    $icon //= $DEFCONNICON;
    
    # Ensure all connection icons are scaled to 16x16 for consistency
    if ($icon && $icon->get_width() != 16 || $icon->get_height() != 16) {
        $icon = $icon->scale_simple(16, 16, 'hyper');
    }
    
    return $icon;
}

sub _hasProtectedChildren {
    my $self = shift;
    my $uuids = shift;
    my $search_children = shift // 1;

    my $with_protected = 0;

    foreach my $uuid (@{ $uuids }) {
        if ($$self{_CFG}{'environments'}{$uuid}{'_is_group'}) {
            if (!$search_children) {
                next;
            }
            foreach my $child ($$self{_GUI}{treeConnections}->_getChildren($uuid, 'all', 1)) {
                if ($with_protected = ($$self{_CFG}{'environments'}{$child}{'_protected'} // 0) || 0) {
                    last;
                }
            }
        } elsif ($with_protected = ($$self{_CFG}{'environments'}{$uuid}{'_protected'} // 0) || 0) {
            last;
        }
    }

    return $with_protected;
}

sub __treeToggleProtection {
    my $self = shift;

    my $selection = $$self{_GUI}{treeConnections}->get_selection();
    my $modelsort = $$self{_GUI}{treeConnections}->get_model();
    my $model = $modelsort->get_model();
    my @sel = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();

    foreach my $uuid (@sel) {
        $$self{_CFG}{'environments'}{$uuid}{'_protected'} = !$$self{_CFG}{'environments'}{$uuid}{'_protected'};
        my $gui_name = $self->__treeBuildNodeName($uuid);
        $model->set($modelsort->convert_iter_to_child_iter($modelsort->get_iter($$self{_GUI}{treeConnections}->_getPath($uuid))), 1, $gui_name);
    }
    $self->_updateGUIPreferences();
    $self->_setCFGChanged(1);
}

sub _treeConnections_menu_lite {
    my $self = shift;
    my $tree = shift;

    my @sel = $tree->_getSelectedUUIDs();

    if (scalar(@sel) == 0) {
        return 1;
    }

    my $with_protected = $self->_hasProtectedChildren(\@sel);
    my @tree_menu_items;

    # Edit
    if (scalar(@sel) == 1) {
        push(@tree_menu_items, {
            label => _t('Edit connection'),
            logical_icon => 'edit', stockicon => 'gtk-edit',
            tooltip => _t("Edit this connection\'s data"),
            sensitive => $sel[0] ne '__PAC_SHELL__',
            code => sub { $$self{_GUI}{connEditBtn}->clicked(); }
        });
    }
    # Bulk Edit
    elsif (scalar(@sel) > 1) {
        push(@tree_menu_items, {
            label => _t('Bulk Edit connections...'),
            logical_icon => 'edit', stockicon => 'gtk-edit',
            tooltip => _t("Bulk edit some values of selected connection\'s"),
            sensitive => 1,
            code => sub { $$self{_GUI}{connEditBtn}->clicked(); }
        });
    }

    # Quick Edit variables
    my @var_submenu;
    my $i = 0;
    foreach my $var (map { ($_->{hide} ? '<hidden>' : $_->{txt}) // '' } @{ $$self{_CFG}{'environments'}{$sel[0]}{'variables'} }) {
        my $j = $i;
        push(@var_submenu, {
            label => '<V:' . $j . '> = ' . $var,
            code => sub {
                my $new_var = _wEnterValue(
                    $$self{_GUI}{main},
                    "Change variable <b>" . __("<V:$j>") . "</b>",
                    _t('Enter a NEW value or close to keep this value...'),
                    $var
                );
                if (!defined $new_var) {
                    return 1;
                }
                $$self{_CFG}{'environments'}{$sel[0]}{'variables'}[$j]{txt} = $new_var;
            }
        });
        ++$i;
    }
    if (scalar(@sel) == 1) {
        push(@tree_menu_items, {
            label => _t('Edit Local Variables'),
            logical_icon => 'question_action', stockicon => 'gtk-dialog-question',
            sensitive => ! $with_protected,
            submenu => \@var_submenu
        });
    }

    # Send Wake On LAN magic packet
    if ($sel[0] ne '__PAC_SHELL__') {
        push(@tree_menu_items, {
            label => _t('Wake On LAN...') . ($$self{_CFG}{'environments'}{$sel[0]}{'use proxy'} || $$self{_CFG}{'defaults'}{'use proxy'} ? _t('(can\'t, PROXY configured!!)') : ''),
            stockicon => 'asbru-wol',
            sensitive => ! ($$self{_CFG}{'environments'}{$sel[0]}{'use proxy'} || $$self{_CFG}{'defaults'}{'use proxy'}) && (scalar(@sel) >= 1) && (scalar(@sel) == 1) && (! ($$self{_CFG}{'environments'}{$sel[0]}{'_is_group'} || $sel[0] eq '__PAC__ROOT__')),
            code => sub { $self->_setCFGChanged(1) if _wakeOnLan($$self{_CFG}{'environments'}{$sel[0]}, $sel[0]); }
        });
    }

    # Start various instances of this connection
    my @submenu_nconns;
    foreach my $i (2 .. 9) {
        push(@submenu_nconns, {
            label => sprintf(_t('%d instances'), $i),
            code => sub {
                my @idx;
                foreach my $uuid (@sel) {
                    foreach my $j (1 .. $i) {
                        push(@idx, [ $uuid ]);
                    }
                }
                $self->_launchTerminals(\@idx);
            }
        });
    }
    if (scalar(@sel) == 1) {
        push(@tree_menu_items, {

            label => _t('Start'),
            logical_icon => 'execute_action', stockicon => 'gtk-execute',
            sensitive => (scalar(@sel) == 1) && ! ($$self{_CFG}{'environments'}{$sel[0]}{'_is_group'} || $sel[0] eq '__PAC__ROOT__'),
            submenu => \@submenu_nconns
        });
    }

    push(@tree_menu_items, { separator => 1 });

    # Execute clustered
    push(@tree_menu_items, {
        label => _t('Execute in New Cluster...'),
    logical_icon => 'new', stockicon => 'gtk-new',
        sensitive => scalar @sel >= 1,
        code => sub {
            my $cluster = _wEnterValue($$self{_GUI}{main}, _t('Enter a name for the <b>New Cluster</b>'));
            if ((!defined $cluster) || ($cluster =~ /^\s*$/go)){
                return 1;
            }
            my @idx;
            my %tmp;
            foreach my $uuid ($tree->_getSelectedUUIDs()) {
                $tmp{$uuid} = 1;
            }
            foreach my $uuid (keys %tmp) {
                push(@idx, [ $uuid, undef, $cluster ]);
            }
            $self->_launchTerminals(\@idx);
        }
    });

    my @submenu_cluster;
    my %clusters;
    foreach my $uuid_tmp (keys %RUNNING) {
        if (!$RUNNING{$uuid_tmp}{terminal}{_CLUSTER}) {
            next;
        }
        $clusters{$RUNNING{$uuid_tmp}{terminal}{_CLUSTER}}{total}++;
        $clusters{$RUNNING{$uuid_tmp}{terminal}{_CLUSTER}}{connections} .= "$RUNNING{$uuid_tmp}{terminal}{_NAME}\n";
    }
    foreach my $cluster (sort { $a cmp $b } keys %clusters) {
        my $tmp = $cluster;
        push(@submenu_cluster, {
            label => sprintf(_t('%s (%d terminals connected)'), $cluster, $clusters{$cluster}{total}),
            tooltip => $clusters{$cluster}{connections},
            sensitive => $cluster ne $$self{_CLUSTER},
            code => sub {
                my @idx;
                my %tmp;
                foreach my $uuid ($tree->_getSelectedUUIDs()) {
                    $tmp{$uuid} = 1;
                }
                foreach my $uuid (keys %tmp) {
                    push(@idx, [ $uuid, undef, $cluster ]);
                }
                $self->_launchTerminals(\@idx);
            }
        });
    }
    if (scalar(keys(%clusters))) {
        push(@tree_menu_items, {
            label => _t('Execute in existing Cluster'),
            logical_icon => 'add', stockicon => 'gtk-add',
            submenu => \@submenu_cluster
        });
    }

    _wPopUpMenu(\@tree_menu_items);

    return 1;
}

sub _treeConnections_menu {
    my $self = shift;
    my $event = shift;
    my $p = '';
    my $clip = scalar (keys %{$$self{_COPY}{'data'}{'__PAC__COPY__'}{'children'}});

    my @sel = @SELECTED_UUIDS;
    if (scalar(@sel) == 0) {
        return 1;
    } elsif ((scalar(@sel)>1)||($clip > 1)) {
        $p = 's';
    }
    # Unique ID of parent node
    my $parent_uuid = $$self{_CFG}{'environments'}{$sel[0]}{'parent'};
    # Main selected node is protected
    my $is_protected = $$self{_CFG}{'environments'}{$sel[0]}{'_protected'};
    # Any of the selected node is protected
    my $has_protected_children = $self->_hasProtectedChildren(\@sel);
    # Parent of selected node is protected
    my $protected_parent = defined $parent_uuid ? $$self{_CFG}{'environments'}{$parent_uuid}{'_protected'} : 0;

    my @tree_menu_items;

    # Show keyboard shortcuts
    push(@tree_menu_items, {
        label => _t("Show Keybindings"),
    logical_icon => 'help_action', stockicon => 'gtk-help',
        sensitive => 1,
        code => sub {
            _wMessage($$self{_GUI}{main},$PACMain::FUNCS{_KEYBINDS}->ListKeyBindings('treeConnections'),1,0,'w-info');
        }
    });

    # Separator
    push(@tree_menu_items, { separator => 1 });

    # Expand All
    push(@tree_menu_items, {
        label => _t('Expand all'),
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','expand_all'),
        tooltip => _t('Expand ALL (including sub-nodes)'),
        sensitive => 1,
        code => sub { $$self{_GUI}{treeConnections}->expand_all(); }
    });
    # Collapse All
    push(@tree_menu_items, {
        label => _t('Collapse all'),
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','collaps_all'),
        tooltip => _t('Collapse ALL (including sub-nodes)'),
        sensitive => 1,
        code => sub { $$self{_GUI}{treeConnections}->collapse_all(); }
    });
    push(@tree_menu_items, { separator => 1 });
    # Toggle Protect
    if (scalar(@sel) >= 1 && $sel[0] ne '__PAC__ROOT__') {
        push(@tree_menu_items, {
            label => scalar(@sel) > 1 ? _t('Toggle Protected state') : ($is_protected ? _t('Un-Protect') : _t('Protect')),
            stockicon => 'asbru-' . ($is_protected ? 'un' : '') . 'protected',
            shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','protection'),
            tooltip => _t("Protect or not this node, in order to avoid any changes (Edit, Delete, Rename, ...)"),
            sensitive => 1,
            code => sub { $self->__treeToggleProtection(); }
        });
    }
    # Edit
    if (scalar(@sel) == 1 && (! $$self{_CFG}{'environments'}{$sel[0]}{'_is_group'}) && $sel[0] ne '__PAC__ROOT__') {
        push(@tree_menu_items, {
            label => _t('Edit connection') . $p,
            logical_icon => 'edit', stockicon => 'gtk-edit',
            shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','edit_node'),
            tooltip => _t("Edit this connection\'s data"),
            sensitive => 1,
            code => sub { $$self{_GUI}{connEditBtn}->clicked(); }
        });
    }
    # Copy Connection Password
    if ((defined($$self{_CFG}{environments}{$sel[0]}{'pass'}) && $$self{_CFG}{environments}{$sel[0]}{'pass'} ne '') || (defined($$self{_CFG}{environments}{$sel[0]}{'passphrase'}) && $$self{_CFG}{environments}{$sel[0]}{'passphrase'} ne '')) {
        push(@tree_menu_items, {
            label => _t('Copy Password'),
            logical_icon => 'copy_action', stockicon => 'gtk-copy',
            shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','copy'),
            sensitive => 1,
            code => sub {
                _copyPass($sel[0]);
            }
        });
    }
    # Bulk Edit
    if ((scalar(@sel) > 1 || $$self{_CFG}{'environments'}{$sel[0]}{'_is_group'}) && $sel[0] ne '__PAC__ROOT__') {
        push(@tree_menu_items, {
            label => _t('Bulk Edit connections...'),
            logical_icon => 'edit', stockicon => 'gtk-edit',
            shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','edit_node'),
            tooltip => _t("Bulk edit some values of selected connection\'s"),
            sensitive => 1,
            code => sub { $$self{_GUI}{connEditBtn}->clicked(); }
        });
    }
    # Export
    push(@tree_menu_items, {
        label => $sel[0] eq '__PAC__ROOT__' ? _t('Export ALL connection(s)...') : _t('Export SELECTED connection(s)...'),
    logical_icon => 'save_as', stockicon => 'gtk-save-as',
        tooltip => _t('Export connection(s) to a YAML file'),
        sensitive =>  scalar @sel >= 1,
        code => sub {
            if ($sel[0] eq '__PAC__ROOT__') {
                $$self{_GUI}{treeConnections}->get_selection()->unselect_path(Gtk3::TreePath->new_from_string('0'));
                for my $i (1 .. 65535) {
                    $$self{_GUI}{treeConnections}->get_selection()->select_path(Gtk3::TreePath->new_from_string("$i"));
                }
                $self->__exportNodes();
                for my $i (1 .. 65535) {
                    $$self{_GUI}{treeConnections}->get_selection()->unselect_path(Gtk3::TreePath->new_from_string("$i"));
                }
                $$self{_GUI}{treeConnections}->set_cursor(Gtk3::TreePath->new_from_string('0'), undef, 0);
            } else {
                $self->__exportNodes();
            }
        }
    });
    # Import (F7: the unified wizard covers AsbruX YAML exports AND
    # PuTTY / SuperPutty / Remmina).  Owner decision OQ-5 variant A: enabled
    # only with exactly one selected node - a group/root imports into itself,
    # a connection into its parent group, multiple selection disables the
    # item.  Protected targets are refused inside the wizard (_importWizard
    # validates the target as the single choke point).
    my $import_target;
    if (@sel == 1) {
        $import_target = ($$self{_CFG}{'environments'}{$sel[0]}{'_is_group'} || $sel[0] eq '__PAC__ROOT__')
            ? $sel[0]
            : ($$self{_CFG}{'environments'}{$sel[0]}{'parent'} // '__PAC__ROOT__');
    }
    push(@tree_menu_items, {
        label => _t('Import connections...'),
    logical_icon => 'open', stockicon => 'gtk-open',
        tooltip => _t('Import connections from an AsbruX export or a PuTTY / SuperPutty / Remmina file'),
        sensitive => (defined $import_target) ? 1 : 0,
        code => sub { $PACMain::FUNCS{_CONFIG}->_importWizard($import_target); }
    });
    # Quick Edit variables
    my @var_submenu;
    my $i = 0;
    foreach my $var (map{ ($_->{hide} ? '<hidden>' : $_->{txt}) // '' } @{ $$self{_CFG}{'environments'}{$sel[0]}{'variables'} }) {
        my $j = $i;
        push(@var_submenu, {
            label => '<V:' . $j . '> = ' . $var,
            code => sub {
                my $new_var = _wEnterValue(
                    $$self{_GUI}{main},
                    "Change variable <b>" . __("<V:$j>") . "</b>",
                    _t('Enter a NEW value or close to keep this value...'),
                    $var
                );
                if (!defined $new_var) {
                    return 1;
                }
                $$self{_CFG}{'environments'}{$sel[0]}{'variables'}[$j]{txt} = $new_var;
            }
        });
        ++$i;
    }
    if ((scalar(@sel) == 1) && !($$self{_CFG}{'environments'}{$sel[0]}{'_is_group'} || $sel[0] eq '__PAC__ROOT__')) {
        push(@tree_menu_items, {
            label => _t('Edit Local Variables'),
            logical_icon => 'question_action', stockicon => 'gtk-dialog-question',
            sensitive => ! $has_protected_children,
            submenu => \@var_submenu
        });
    }

    # Separator
    push(@tree_menu_items, { separator => 1 });

    # Start all connections of the selected group
    if (scalar @sel == 1 && $$self{_CFG}{'environments'}{$sel[0]}{'_is_group'}) {
        push(@tree_menu_items, {
            label => _t('Start Group'),
            stockicon => 'asbru-group-connect',
            shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections', 'connect'),
            tooltip => _t("Start all connections of this group"),
            code => sub{
                $$self{_GUI}{connExecBtn}->clicked();
            }
        });
    }
    # Add connection/group
    if (scalar @sel == 1 && ($$self{_CFG}{'environments'}{$sel[0]}{'_is_group'} || $sel[0] eq '__PAC__ROOT__')) {
        # Add Connection
        push(@tree_menu_items, {
            label => _t('Add Connection'),
            stockicon => 'asbru-node-add',
            tooltip => sprintf(_t("Create a new connection under '%s'"), ($sel[0] eq '__PAC__ROOT__' ? 'ROOT' : $$self{_CFG}{'environments'}{$sel[0]}{'name'})),
            sensitive => !$is_protected,
            code => sub{
                $$self{_GUI}{connAddBtn}->clicked();
            }
        });
        # Add Group
        push(@tree_menu_items, {
            label => _t('Add Group'),
            stockicon => 'asbru-group-add',
            tooltip => sprintf(_t("Create a new group under '%s'"), ($sel[0] eq '__PAC__ROOT__' ? 'ROOT' : $$self{_CFG}{'environments'}{$sel[0]}{'name'})),
            sensitive => !$is_protected,
            code => sub{
                $$self{_GUI}{groupAddBtn}->clicked();
            }
        });
    }
    # Rename
    push(@tree_menu_items, {
        label => ($$self{_CFG}{'environments'}{$sel[0]}{'_is_group'} || $sel[0] eq '__PAC__ROOT__' ? _t('Rename Group') : _t('Rename Connection')),
    logical_icon => 'spell_check', stockicon => 'gtk-spell-check',
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections', 'rename'),
        sensitive => (scalar(@sel) == 1) && $sel[0] ne '__PAC__ROOT__' && !$has_protected_children && !$is_protected && !$protected_parent,
        code => sub {
            $$self{_GUI}{nodeRenBtn}->clicked();
        }
    });
    # Delete
    push(@tree_menu_items, {
        label => _t('Delete...'),
    logical_icon => 'delete_action', stockicon => 'gtk-delete',
        sensitive => (scalar(@sel) >= 1) && $sel[0] ne '__PAC__ROOT__' && !$has_protected_children && !$is_protected && !$protected_parent,
        code => sub {
            $$self{_GUI}{nodeDelBtn}->clicked();
        }
    });

    # Separator
    push(@tree_menu_items, { separator => 1 });

    # Clone connection
    push(@tree_menu_items, {
        label => _t('Clone connection') . $p,
    logical_icon => 'copy_action', stockicon => 'gtk-copy',
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','clone'),
        sensitive => scalar(@sel) == 1 && $sel[0] ne '__PAC__ROOT__' && !$protected_parent,
        code => sub {
            $self->_cloneNodes();
        }
    });
    # Copy
    push(@tree_menu_items, {
        label => _t('Copy node') . $p,
    logical_icon => 'copy_action', stockicon => 'gtk-copy',
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','copy'),
        sensitive => scalar @sel >= 1 && $sel[0] ne '__PAC__ROOT__',
        code => sub{
            $self->_copyNodes();
            # Unselect nodes after copy
            $$self{_GUI}{treeConnections}->get_selection()->unselect_all();
        }
    });
    # Cut
    push(@tree_menu_items, {
        label => _t('Cut node') . $p,
    logical_icon => 'cut_action', stockicon => 'gtk-cut',
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','cut'),
        sensitive => scalar @sel >= 1 && $sel[0] ne '__PAC__ROOT__' && !$is_protected && !$has_protected_children && !$protected_parent,
        code => sub{
            $self->_cutNodes();
        }
    });
    push(@tree_menu_items, {
        label => _t('Paste node') . $p,
    logical_icon => 'paste_action', stockicon => 'gtk-paste',
        shortcut => $PACMain::FUNCS{_KEYBINDS}->GetAccelerator('treeConnections','paste'),
        sensitive => ($clip && scalar @sel == 1 ? 1 : 0) && !$is_protected,
        code => sub {
            foreach my $child (keys %{ $$self{_COPY}{'data'}{'__PAC__COPY__'}{'children'} }) {
                $self->_pasteNodes($sel[0], $child);
            }
            $$self{_COPY}{'data'} = {};
            $self->_copyNodes(0,undef,$LAST_COPIED_NODES);
            return 1;
        }
    });

    push(@tree_menu_items, { separator => 1 });

    # Send Wake On LAN magic packet
    push(@tree_menu_items, {

        label => _t('Wake On LAN...') . ($$self{_CFG}{'environments'}{$sel[0]}{'use proxy'} || $$self{_CFG}{'defaults'}{'use proxy'} ? _t('(can\'t, PROXY configured!!)') : ''),
        stockicon => 'asbru-wol',
        sensitive => ! ($$self{_CFG}{'environments'}{$sel[0]}{'use proxy'} || $$self{_CFG}{'defaults'}{'use proxy'}) && (scalar(@sel) >= 1) && (scalar(@sel) == 1) && (! ($$self{_CFG}{'environments'}{$sel[0]}{'_is_group'} || $sel[0] eq '__PAC__ROOT__')),
        code => sub { $self->_setCFGChanged(1) if _wakeOnLan($$self{_CFG}{'environments'}{$sel[0]}, $sel[0]); }
    });

    # Start various instances of this connection
    my @submenu_nconns;
    foreach my $i (2 .. 9) {
        push(@submenu_nconns, {
            label => sprintf(_t('%d instances'), $i),
            code => sub {
                my @idx;
                foreach my $uuid (@sel) {
                    foreach my $j (1 .. $i) {
                        push(@idx, [ $uuid ]);
                    }
                }
                $self->_launchTerminals(\@idx);
            }
        });
    }
    if ((scalar(@sel) == 1) && ! ($$self{_CFG}{'environments'}{$sel[0]}{'_is_group'} || $sel[0] eq '__PAC__ROOT__')) {
        push(@tree_menu_items, {
            label => _t('Start'),
            logical_icon => 'execute_action', stockicon => 'gtk-execute',
            sensitive => (scalar(@sel) == 1) && ! ($$self{_CFG}{'environments'}{$sel[0]}{'_is_group'} || $sel[0] eq '__PAC__ROOT__'),
            submenu => \@submenu_nconns
        });
    }

    # F4: two-panel SFTP file transfer window for a single SSH connection.
    # The gate is advisory at menu-build time; PACFileTransferUI->open_for()
    # re-checks it on click.  PACFileTransferUI is required lazily inside
    # code so the GTK module is not loaded until the item is actually used.
    if (scalar(@sel) == 1) {
        # Lazy require under eval: a broken/missing core module must not abort
        # the whole context-menu build - the item is simply skipped (ui review
        # nit).  evaluate_gate itself is pure and cannot die.
        my $ft_have = eval { require PACFileTransfer; 1 };
        my $ft_uuid = $sel[0];
        my $ft_gate = $ft_have ? PACFileTransfer::evaluate_gate($$self{_CFG}, $ft_uuid)
                               : undef;
        if (ref $ft_gate eq 'HASH' && $ft_gate->{applicable}) {
            # Only 'proxy' and 'manual_auth' fail an applicable gate
            # (evaluate_gate); an unknown reason gets a generic suffix instead
            # of silently claiming "manual authentication" (ui review nit).
            my $ft_reason = $ft_gate->{reason} // '';
            my $ft_suffix = $ft_gate->{ok} ? ''
                : $ft_reason eq 'proxy'       ? _t(' (unavailable for proxy connections)')
                : $ft_reason eq 'manual_auth' ? _t(' (unavailable for manual authentication)')
                : _t(' (unavailable)');
            push(@tree_menu_items, {
                label        => _t('Transfer files...') . $ft_suffix,
                logical_icon => 'sftp', stockicon => 'folder-remote',
                tooltip      => _t('Open the two-panel SFTP file transfer window for this connection'),
                sensitive    => $ft_gate->{ok} ? 1 : 0,
                code         => sub {
                    eval { require PACFileTransferUI; 1 } or do {
                        _wMessage($$self{_GUI}{main},
                            __(sprintf(_t('Could not open the file transfer window: %s'), $@)),
                            1, 1, 'w-error');
                        return 1;
                    };
                    # open_for() may die (GTK/config race) - surface it like
                    # the require failure above.  An undef return is a refusal
                    # or a state race: the known reasons (proxy, manual auth)
                    # are messaged inside open_for(); the remaining silent
                    # paths (gate no longer applicable, unknown reason) are a
                    # recorded TODO.md follow-up, so nothing extra here.
                    my $ft_opened = eval { PACFileTransferUI->open_for($self, $ft_uuid); 1 };
                    if (!$ft_opened) {
                        _wMessage($$self{_GUI}{main},
                            __(sprintf(_t('Could not open the file transfer window: %s'), $@)),
                            1, 1, 'w-error');
                    }
                    return 1;
                },
            });
        }
    }

    push(@tree_menu_items, { separator => 1 });
    # Execute clustered
    push(@tree_menu_items, {
        label => _t('Execute in New Cluster...'),
    logical_icon => 'new', stockicon => 'gtk-new',
        sensitive => ((scalar @sel >= 1) && ($sel[0] ne '__PAC__ROOT__')),
        code => sub {
            my $cluster = _wEnterValue($$self{_GUI}{main}, _t('Enter a name for the <b>New Cluster</b>'));
            if ((! defined $cluster) || ($cluster =~ /^\s*$/go)) {
                return 1;
            }
            my @idx;
            my %tmp;
            foreach my $uuid ($$self{_GUI}{treeConnections}->_getSelectedUUIDs()) {
                if (($$self{_CFG}{'environments'}{$uuid}{'_is_group'}) || ($uuid eq '__PAC__ROOT__')) {
                    my @children = $$self{_GUI}{treeConnections}->_getChildren($uuid, 0, 1);
                    foreach my $child (@children) {
                        $tmp{$child} = 1;
                    }
                } else {
                    $tmp{$uuid} = 1;
                }
            }
            foreach my $uuid (keys %tmp) {
                push(@idx, [ $uuid, undef, $cluster ]);
            }
            $self->_launchTerminals(\@idx);
        }
    });

    my @submenu_cluster;
    my %clusters;
    foreach my $uuid_tmp (keys %RUNNING) {
        if (!$RUNNING{$uuid_tmp}{terminal}{_CLUSTER}) {
            next;
        }
        $clusters{$RUNNING{$uuid_tmp}{terminal}{_CLUSTER}}{total}++;
        $clusters{$RUNNING{$uuid_tmp}{terminal}{_CLUSTER}}{connections} .= "$RUNNING{$uuid_tmp}{terminal}{_NAME}\n";
    }
    foreach my $cluster (sort { $a cmp $b } keys %clusters) {
        my $tmp = $cluster;
        push(@submenu_cluster, {
            label => sprintf(_t('%s (%d terminals connected)'), $cluster, $clusters{$cluster}{total}),
            tooltip => $clusters{$cluster}{connections},
            sensitive => $cluster ne $$self{_CLUSTER},
            code => sub {
                my @idx;
                my %tmp;
                foreach my $uuid ($$self{_GUI}{treeConnections}->_getSelectedUUIDs()) {
                    if (($$self{_CFG}{'environments'}{$uuid}{'_is_group'}) || ($uuid eq '__PAC__ROOT__')) {
                        my @children = $$self{_GUI}{treeConnections}->_getChildren($uuid, 0, 1);
                        foreach my $child (@children) {
                            $tmp{$child} = 1;
                        }
                    } else {
                        $tmp{$uuid} = 1;
                    }
                }
                foreach my $uuid (keys %tmp) {
                    push(@idx, [ $uuid, undef, $cluster ]);
                }
                $self->_launchTerminals(\@idx);
            }
        });
    }
    if (scalar(keys(%clusters))) {
        push(@tree_menu_items, {
            label => _t('Execute in existing Cluster'),
            logical_icon => 'add', stockicon => 'gtk-add',
            submenu => \@submenu_cluster
        });
    }
    _wPopUpMenu(\@tree_menu_items, $event);

    return 1;
}

sub _aboutWidgetText {
    my $widget = shift;
    return '' unless $widget;

    if ($widget->isa('Gtk3::Label')) {
        return $widget->get_text() // '';
    }
    if ($widget->isa('Gtk3::Container')) {
        for my $child ($widget->get_children()) {
            my $text = _aboutWidgetText($child);
            return $text if $text ne '';
        }
    }
    return '';
}

sub _aboutSetLabelText {
    my ($widget, $text) = @_;
    return 0 unless $widget;

    if ($widget->isa('Gtk3::Label')) {
        $widget->set_text($text);
        return 1;
    }
    if ($widget->isa('Gtk3::Container')) {
        for my $child ($widget->get_children()) {
            return 1 if _aboutSetLabelText($child, $text);
        }
    }
    return 0;
}

sub _translateAboutDialog {
    my $widget = shift;
    return unless $widget;

    if ($widget->isa('Gtk3::AboutDialog')) {
        # GtkAboutDialog resets the title to "About <program name>" when it is
        # realized, so set our translated title only after show_all().
        $widget->set_title(_t('About'));
    }

    if ($widget->isa('Gtk3::RadioButton')) {
        my $text = _aboutWidgetText($widget);
        if ($text =~ /^(?:About|О программе)$/i) {
            _aboutSetLabelText($widget, _t('About'));
        } elsif ($text =~ /^(?:License|Лицензия)$/i) {
            _aboutSetLabelText($widget, _t('License'));
        }
    }

    if ($widget->isa('Gtk3::LinkButton')) {
        my $label = $widget->get_label() // '';
        $widget->set_label(_t('Website')) if $label eq 'Website';
    } elsif ($widget->isa('Gtk3::Button') && !$widget->isa('Gtk3::RadioButton')) {
        my $label = $widget->get_label() // '';
        if ($label =~ /^_?License$/i) {
            $widget->set_label(_t('License'));
        } elsif ($label =~ /^_?Close$/i) {
            $widget->set_label(_t('Close'));
        }
    }

    if ($widget->isa('Gtk3::Container')) {
        for my $child ($widget->get_children()) {
            _translateAboutDialog($child);
        }
    }
}

sub _showAboutWindow {
    my $self = shift;

        my $version_txt = PACUtils::emoji('🚀 ') . "v$APPVERSION";
        my $copyright = PACUtils::_maybe_strip_emojis(
                _t("Copyright © 2026 Artem Naumov") . "\n"
            . _t("Copyright © 2025 Anton Isaiev") . "\n"
            . _t("Copyright © 2017-2022 Ásbrú Connection Manager team") . "\n"
            . _t("Copyright © 2010-2016 David Torrejón Vaquerizas")
        );
        my $license_txt = PACUtils::_maybe_strip_emojis(
                "\n" . _t('AsbruX Connection Manager') . "\n\n"
            . _t('Copyright © 2026 Artem Naumov') . "\n"
            . _t('Copyright © 2025 Anton Isaiev') . "\n"
            . _t('Copyright © 2017-2022 Ásbrú Connection Manager team') . "\n"
            . _t('Copyright © 2010-2016 David Torrejón Vaquerizas') . "\n\n"
            . _t("This program is free software: you can redistribute it and/or modify\nit under the terms of the GNU General Public License as published by\nthe Free Software Foundation, either version 3 of the License, or\n(at your option) any later version.") . "\n\n"
            . _t("This program is distributed in the hope that it will be useful,\nbut WITHOUT ANY WARRANTY; without even the implied warranty of\nMERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the\nGNU General Public License for more details.") . "\n\n"
            . _t("You should have received a copy of the GNU General Public License\nalong with this program.  If not, see <http://www.gnu.org/licenses/>.") . "\n\n"
            . _t('Connection manager for Alt Linux 11.4 with KDE Plasma; GTK3, Wayland via XWayland') . "\n"
            . _t('GitHub: https://github.com/Simper007/asbrux-cm') . "\n"
            . _t('Features: KeePassXC integration, session recording, modern UI themes')
        );

    my $dialog = Gtk3::AboutDialog->new();
    $dialog->set_transient_for($$self{_GUI}{main});
    $dialog->set_modal(1);
    $dialog->set_title(_t('About'));
    $dialog->set_program_name('');
    $dialog->set_version($version_txt);
    # program_name stays empty above, so the name is carried by the logo.
    # Palette-aware pick shared with the splash screen: the bright
    # with-text mark on dark themes, the light variant with dark lettering
    # on light themes, so logo and dialog background agree; plain mark as
    # the emergency fallback for incomplete builds.
    my $logo = _pixBufFromFile(PACUtils::_logoFile(PACUtils::_themeIsDark()));
    $dialog->set_logo($logo) if ref $logo;
    $dialog->set_copyright($copyright);
    $dialog->set_website('https://github.com/Simper007/asbrux-cm');
    $dialog->set_website_label(_t('Website'));
    # Keep dialog size stable and avoid jitter when showing license
    $dialog->set_license($license_txt);
    $dialog->set_wrap_license(1);
    $dialog->set_default_size(640, 480);

    # Do NOT call show_all() here.  GtkAboutDialog keeps its "Credits" page
    # and matching button hidden when no authors/credits are configured; a
    # recursive show would reveal that button.  show() displays the dialog and
    # the widgets already enabled by the setters above, leaving Credits hidden.
    $dialog->show();
    _translateAboutDialog($dialog);
    $dialog->run();
    $dialog->destroy();

    return 1;
}

sub _startCluster {
    my $self = shift;
    my $cluster = shift;

    my @idx;
    my $clulist = $$self{_CLUSTER}->getCFGClusters();

    if (defined $$self{_CFG}{defaults}{'auto cluster'}{$cluster}) {
        my $name = qr/$$self{_CFG}{defaults}{'auto cluster'}{$cluster}{name}/;
        my $host = qr/$$self{_CFG}{defaults}{'auto cluster'}{$cluster}{host}/;
        my $title = qr/$$self{_CFG}{defaults}{'auto cluster'}{$cluster}{title}/;
        my $desc = qr/$$self{_CFG}{defaults}{'auto cluster'}{$cluster}{desc}/;
        foreach my $uuid (keys %{ $$self{_CFG}{environments} }) {
            if ($uuid eq '__PAC__ROOT__' || $$self{_CFG}{environments}{$uuid}{_is_group}) {
                next;
            }
            if (($name ne '')&&($$self{_CFG}{environments}{$uuid}{name} !~ /$name/)) {
                next;
            }
            if (($host ne '')&&($$self{_CFG}{environments}{$uuid}{ip} !~ /$host/)) {
                next;
            }
            if (($title ne '')&&($$self{_CFG}{environments}{$uuid}{title} !~ /$title/)) {
                next;
            }
            if (($desc ne '')&&($$self{_CFG}{environments}{$uuid}{description} !~ /$desc/)) {
                next;
            }
            push(@idx, [ $uuid, undef, $cluster ]);
        }
    } else {
        foreach my $uuid (keys %{ $$clulist{$cluster} }) {
            push(@idx, [ $uuid, undef, $cluster ]);
        }
    }
    if ((scalar(@idx) >= 10)&&(!_wConfirm($$self{_GUI}{main}, sprintf(_t("Are you sure you want to start <b>%d</b> terminals from cluster '%s'?"), scalar(@idx), $cluster)))) {
        return 1;
    } elsif (!@idx) {
        _wMessage($$self{_GUI}{main}, sprintf(_t('Cluster <b>%s</b> contains no elements'), $cluster));
        return 1;
    }
    $self->_launchTerminals(\@idx);
    return 1;
}

sub _launchTerminals {
    my $self = shift;
    my $terminals = shift;
    my $keys_buffer = shift;

    my @new_terminals;
    if (defined $$self{_GUI} && defined $$self{_GUI}{main}) {
        my $window = $$self{_GUI}{main}->get_window();
        if ($window) {
            $window->set_cursor(Gtk3::Gdk::Cursor->new('watch'));
        }
        $$self{_GUI}{main}->set_sensitive(0);
    }

    # Check if user wants main window to be close when a terminal comes up
    if ($$self{_CFG}{'defaults'}{'hide on connect'} && ! $$self{_CFG}{'defaults'}{'tabs in main window'}) {
        if (!$STRAY) {
            $$self{_GUI}{main}->iconify();
        } else {
            $self->_hideConnectionsList();
        }
    }
    if ($$self{_CFG}{'defaults'}{'tabs in main window'} && $$self{_CFG}{'defaults'}{'auto hide connections list'}) {
        $$self{_GUI}{showConnBtn}->set_active(0);
    }
    if ($$self{_CFG}{'defaults'}{'auto hide button bar'}) {
        $$self{_GUI}{hbuttonbox1}->hide();
    }

    my $wtmp;
    scalar(@{ $terminals }) > 1 and $wtmp = _wMessage($$self{_GUI}{main}, sprintf(_t('Starting <b><big>%d</big></b> terminals...'), scalar(@{ $terminals })), 0);
    $$self{_NTERMINALS} = scalar(@{ $terminals });

    # Create all selected terminals
    foreach my $sel (@{ $terminals }) {
        my $uuid = $$sel[0];
        if (!defined $$self{_CFG}{'environments'}{$uuid}) {
            # $uuid may arrive via remote message: keep it markup-safe.
            _wMessage($$self{_GUI}{main}, sprintf(_t("ERROR: UUID <b>%s</b> does not exist in DDBB\nNot starting connection!"), __( $uuid )), 1);
            next;
        } elsif ($$self{_CFG}{'environments'}{$uuid}{_is_group} || ($uuid eq '__PAC__ROOT__')) {
            if ($$self{_VERBOSE}) {
                print STDERR "DEBUG: Ignoring group [{$uuid} while trying to launch a terminal.\n";
            }
            next;
        }
        if ($$self{_VERBOSE}) {
            my $m = $$self{_CFG}{'environments'}{$uuid}{'method'} // 'UNKNOWN';
            my $n = $$self{_CFG}{'environments'}{$uuid}{'name'} // '';
            print STDERR "DIAG: Launch queue uuid=$uuid method=$m name=$n\n";
        }
        my $pset = $$self{_CFG}{'environments'}{$uuid}{'terminal options'}{'open in tab'} ? 'tab' : 'window';
        my $gset = $$self{_CFG}{'defaults'}{'open connections in tabs'} ? 'tab' : 'window';
        my $usepset = $$self{_CFG}{'environments'}{$uuid}{'terminal options'}{'use personal settings'};
        my $where = $$sel[1] // ($usepset ? $pset : $gset);
        my $cluster = $$sel[2] // '';
        my $manual = $$sel[3];
        my $name = $$self{_CFG}{'environments'}{$uuid}{'name'};
        # Change some variables
        my $pre_def = $$self{_CFG}{'defaults'}{'open connections in tabs'};
        my $pre_ter = $$self{_CFG}{'environments'}{$uuid}{'terminal options'}{'open in tab'};
        $$self{_CFG}{'defaults'}{'open connections in tabs'} = $where eq 'tab';
        $$self{_CFG}{'environments'}{$uuid}{'terminal options'}{'open in tab'} = $where eq 'tab';

        my $t = PACTerminal->new($$self{_CFG}, $uuid, $$self{_GUI}{nb}, $$self{_GUI}{_PACTABS}, $cluster, $manual) or die "ERROR: Could not create object($!)";
        push(@new_terminals, $t);

        # Restore previously changed variables
        $$self{_CFG}{'defaults'}{'open connections in tabs'} = $pre_def;
        $$self{_CFG}{'environments'}{$uuid}{'terminal options'}{'open in tab'} = $pre_ter;
    }

    # Start all created terminals
    foreach my $t (@new_terminals) {
        if ($$t{_TABBED} && !$$self{_CMDLINETRAY}) {
            $$self{_GUI}{_PACTABS}->present();
        }

    # BUGFIX 2025-08: incorrect scalar dereference caused 'Not a SCALAR reference' when invoking start()
    # $t is a blessed HASH ref (PACTerminal). Using $$t->start attempts to dereference as SCALAR.
    if (!$t->start($keys_buffer)) {
            _wMessage($$self{_GUI}{main}, sprintf(_t("ERROR: Could not start terminal '%s':\n%s"), __($$self{_CFG}{environments}{$$t{_UUID}}{title}), __($$t{ERROR})), 1);
            next;
        }
        my $uuid = $$t{_UUID};
        
        # AI-assisted modernization: Cosmic workspace integration (guarded)
        if ($COSMIC && $$self{_COSMIC_WORKSPACE}) {
            eval {
                $$self{_COSMIC_WORKSPACE}->associate_connection_with_workspace($uuid) if $$self{_COSMIC_WORKSPACE}->can('associate_connection_with_workspace');
                if ($$t{_GUI} && $$t{_GUI}{main}) {
                    my $connection_type = $$self{_CFG}{'environments'}{$uuid}{'method'} || 'terminal';
                    if ($$self{_COSMIC_WORKSPACE}->can('handle_cosmic_window_placement')) {
                        $$self{_COSMIC_WORKSPACE}->handle_cosmic_window_placement($$t{_GUI}{main}, $connection_type);
                    }
                }
            };
            if ($@) { print STDERR "WARN: Cosmic placement failed for $uuid : $@\n"; }
        }
        
        my $icon = $uuid eq '__PAC_SHELL__' ? Gtk3::Gdk::Pixbuf->new_from_file_at_scale("$THEME_DIR/asbru_shell.svg", 16, 16, 0) : $$self{_METHODS}{ $$self{_CFG}{'environments'}{$uuid}{'method'} }{'icon'};
        my $name = __($$self{_CFG}{'environments'}{$uuid}{'name'});
        unshift(@{ $$self{_GUI}{treeHistory}{data} }, ({ value => [ $icon, $name, $uuid,  strftime("%H:%M:%S %d-%m-%Y", localtime($FUNCS{_STATS}{statistics}{$uuid}{start})) ] }));
    }

    if (scalar(@{ $terminals }) > 1) {
        $wtmp->destroy(); undef $wtmp;
    }

    if (defined $$self{_GUI} && defined $$self{_GUI}{main}) {
        my $window = $$self{_GUI}{main}->get_window();
        if ($window) {
            $window->set_cursor(Gtk3::Gdk::Cursor->new('left-ptr'));
        }
        $$self{_GUI}{main}->set_sensitive(1);
    }

    if (!$$self{_CMDLINETRAY} && $$self{_CFG}{'defaults'}{'open connections in tabs'} && $$self{_CFG}{'defaults'}{'tabs in main window'}) {
        $self->_showConnectionsList(0);
    }
    if (@new_terminals) {
        $$self{_HAS_FOCUS} = $new_terminals[ $#new_terminals ]{_GUI}{_VTE};
    }

    return \@new_terminals;
}

# Handle a close request on the main window (title-bar close button).
# With "close to tray" enabled the window is hidden and the process stays
# alive in the tray; otherwise run the normal quit flow (confirmation, save,
# terminal shutdown) exactly like the Quit button.
sub _onMainWindowDeleteEvent {
    my $self = shift;
    my $to_tray = $$self{_CFG}{'defaults'}{'close to tray'} ? 1 : 0;
    print STDERR "DEBUG: main delete_event received (close to tray=$to_tray)\n" if $ENV{ASBRU_DEBUG};

    if (!$to_tray || !$$self{_TRAY}) {
        $self->_quitProgram();
        return 1;
    }

    # Show tray icon
    $$self{_TRAY}->set_active();
    # Trigger the "lock" procedure?
    if (($$self{_CFG}{'defaults'}{'use gui password'} // 0)
        && ($$self{_CFG}{'defaults'}{'use gui password tray'} // 0)) {
        $$self{_GUI}{lockApplicationBtn}->set_active(1) if $$self{_GUI}{lockApplicationBtn};
    }
    # Hide main window
    if (!$STRAY) {
        $$self{_GUI}{main}->iconify();
    } else {
        $self->_hideConnectionsList();
    }
    return 1;
}

sub _quitProgram {
    my $self = shift;
    my $force = shift // '0';
    $force = 1 if $$self{_FORCE_QUIT};

    if ($ENV{ASBRU_DEBUG}) {
        my @c = caller();
        print "DEBUG: _quitProgram invoked (force=$force) at $c[1]:$c[2] t=".(time()-$APP_START_TIME)."s\n";
        my $depth=1; while (my @cc = caller($depth++)) { print "DEBUG:  stack[$depth] $cc[1]:$cc[2] sub=$cc[3]\n"; }
    }
    # Prevent accidental early quit during startup (<2s) unless forced
    if (!$force && (time() - $APP_START_TIME) < 2) {
        print "DEBUG: Suppressing early quit during startup window\n" if $ENV{ASBRU_DEBUG};
        return 1;
    }
    # Guard against re-entry while a confirmation dialog's nested main loop
    # can deliver another quit request (second window close, timer, signal).
    # Forced exits (signals) may break out of the confirmation prompt, but
    # the cleanup phase itself is never entered twice.
    return 1 if $$self{_CLEANING};
    return 1 if $$self{_QUITTING} && !$force;
    $$self{_QUITTING} = 1;

    my $ok = eval {
        my $changed = $$self{_CFG}{tmp}{changed} // '0';
        my $save = 0;
        my $rc = 0;
        my $cancelled = 0;

        # Get the list of connected terminals
        foreach my $uuid_tmp (keys %RUNNING) {
            $rc += $RUNNING{$uuid_tmp}{'terminal'}{CONNECTED} // 0;
        }

        # Check for user confirmation for close/save
        if ($$self{_FORCE_QUIT}) {
            $force = 1;
        }
        if (!$force) {
            my $string = sprintf(_t('Are you sure you want to <b>exit</b> %s ?'), $APPNAME);
            $rc and $string .= "\n\n(" . ($rc > 1 ? sprintf(_t('there are %d open terminals'), $rc) : sprintf(_t('there is %d open terminal'), $rc))  . ")";
            if ($$self{_CFG}{'defaults'}{'confirm exit'} || $rc) {
                if (!_wConfirm($$self{_GUI}{main}, $string, 'yes')) {
                    if ($$self{_FORCE_QUIT}) {
                        $force = 1;
                    } else {
                        $$self{_QUITTING} = 0;
                        $cancelled = 1;
                    }
                }
            };
            if (!$cancelled && !$force && $changed && (!$$self{_CFG}{defaults}{'save on exit'})) {
                my $opt = _wYesNoCancel($$self{_GUI}{main}, _t("<b>Configuration has changed.</b>\n\nSave changes?"));
                $save = $opt eq 'yes';
                if ($opt eq 'cancel') {
                    if ($$self{_FORCE_QUIT}) {
                        $force = 1;
                    } else {
                        $$self{_QUITTING} = 0;
                        $cancelled = 1;
                    }
                }
            } elsif (!$cancelled && !$force && $changed) {
                $save = 1;
            }
        }

        if (!$cancelled) {
            $$self{_CLEANING} = 1;

            print "INFO: Finishing ($Script) with pid $$\n";

            # Persist the window size and connections-list ratio before hiding widgets.
            eval { $self->_saveGUIData(); };

            # Disconnect some events (to avoid side effects when closing/hiding)
            $$self{_GUI}{main}->signal_handler_disconnect($$self{_SIGNALS}{_WINDOWSTATEVENT}) if $$self{_SIGNALS}{_WINDOWSTATEVENT};

            # Hide every GUI component has already finished
            $$self{_TRAY}->set_passive() if $$self{_TRAY};
            $$self{_SCRIPTS}{_WINDOWSCRIPTS}{main}->hide();    # Hide scripts window
            $$self{_CLUSTER}{_WINDOWCLUSTER}{main}->hide();    # Hide clusters window
            $$self{_PCC}{_WINDOWPCC}{main}->hide();    # Hide PCC window
            $$self{_GUI}{main}->hide();    # Hide main window
            $$self{_GUI}{_PACTABS}->hide();    # Hide TABs window
        }

        if (!$cancelled && !$$self{_READONLY}) {
            # Force the stop of every opened terminal
            foreach my $tmp_uuid (keys %RUNNING) {
                if (!defined $RUNNING{$tmp_uuid}{terminal}) {
                    next;
                }
                if (ref($RUNNING{$tmp_uuid}{terminal}) =~ /^PACTerminal|PACShell$/go) {
                    # AI-assisted modernization: Cosmic workspace cleanup
                    if ($COSMIC && $$self{_COSMIC_WORKSPACE}) {
                        $$self{_COSMIC_WORKSPACE}->cleanup_connection($tmp_uuid);
                    }

                    $RUNNING{$tmp_uuid}{terminal}->stop(1, 0);
                }
            }

            # F4: tear down any open file-transfer windows without dialogs
            # (the module is only loaded if a transfer window was ever opened;
            # %PACFileTransferUI::WINDOWS stays empty otherwise).  The pragma
            # silences the "used only once" hint for the lazy module's symbol.
            {
                no warnings 'once';
                eval { PACFileTransferUI->shutdown_all() if keys %PACFileTransferUI::WINDOWS; };
            }

            Gtk3::main_iteration() while Gtk3::events_pending();   # Update GUI
            # Once everything is hidden, we may last any time in our final I/O
            delete $$self{_CFG}{environments}{'__PAC_SHELL__'};    # Delete PACShell environment
            delete $$self{_CFG}{environments}{'__PAC__QUICK__CONNECT__'}; # Delete quick connect environment
            $self->_saveTreeExpanded();                       # Save Tree opened/closed  groups
            $self->_saveConfiguration() if $save;             # Save config, if applies
            if (defined $$self{_GUI}{statistics}) {
                $$self{_GUI}{statistics}->purge($$self{_CFG});    # Purge trash statistics
                $$self{_GUI}{statistics}->saveStats();            # Save statistics
            } else {
                warn "WARN: statistics object undefined during quit sequence" if $ENV{ASBRU_DEBUG};
            }
            unless (grep(/^--no-backup$/, @{ $$self{_OPTS} })) {
                $$self{_CONFIG}->_exporter('yaml', $CFG_FILE);        # Export as YAML file
                $$self{_CONFIG}->_exporter('perl', $CFG_FILE_DUMPER); # Export as Perl data
            };
            eval { chdir(${CFG_DIR}); 1 } or warn "WARN: could not chdir to ${CFG_DIR}: $@";
            eval { PACUtils::remove_tmp_dirs(${CFG_DIR}, 'sockets', 'tmp'); 1 } or warn "WARN: cleanup failed: $@";  # Delete temporal files safely
        }

        if (!$cancelled) {
            # And finish every GUI
            Gtk3->main_quit();
            # A single main_quit() only marks the loop that is currently active.
            # If exit was requested from inside a modal dialog's nested loop,
            # keep requesting quit so the outer Gtk3->main() exits as well.
            Glib::Timeout->add(100, sub { Gtk3->main_quit(); return 1; });
        }

        1;
    };
    if (!$ok) {
        my $err = $@ || 'unknown error';
        warn "WARN: _quitProgram failed: $err";
        $$self{_QUITTING} = 0;
        $$self{_CLEANING} = 0;
        return 0;
    }
    return 1;
}

# AI-assisted modernization: Handle Cosmic theme changes
sub _updateGUIForThemeChange {
    my $self = shift;
    my $variant = shift;
    my $accent_color = shift;
    my $theme_colors = shift;
    
    return unless $COSMIC && $$self{_COSMIC_THEME};
    
    print "INFO: Updating GUI for Cosmic theme change to $variant\n";
    
    # Update main window styling
    if ($$self{_GUI}{main}) {
        # Add CSS classes for theme-aware styling
        my $style_context = $$self{_GUI}{main}->get_style_context();
        $style_context->remove_class('asbru-light-theme');
        $style_context->remove_class('asbru-dark-theme');
        $style_context->add_class("asbru-${variant}-theme");
    }
    
    # Update connection list styling
    if ($$self{_GUI}{treeConnections}) {
        my $style_context = $$self{_GUI}{treeConnections}->get_style_context();
        $style_context->add_class('asbru-cosmic-tree');
    }
    
    # Update button styling
    foreach my $button_name (qw(connectBtn shellBtn configBtn quitBtn)) {
        if ($$self{_GUI}{$button_name}) {
            my $style_context = $$self{_GUI}{$button_name}->get_style_context();
            $style_context->add_class('asbru-cosmic-button');
        }
    }
    
    # Force GUI update (respect actual GTK version to avoid calling Gtk4 APIs under Gtk3)
    eval {
        if ($PACCompat::GTK_VERSION && $PACCompat::GTK_VERSION >= 4) {
            while (Gtk4::events_pending()) { Gtk4::main_iteration(); }
        } else {
            while (Gtk3::events_pending()) { Gtk3::main_iteration(); }
        }
        1;
    } or do {
        warn "WARN: GUI refresh loop failed during cosmic theme change: $@" if $ENV{ASBRU_DEBUG};
    };
    
    return 1;
}

# Reentrancy guard + pending-save state machine (crypt review #5, batch 3;
# the pending re-run is the follow-up that batch deferred).
# _saveConfiguration() lets other callbacks run re-entrantly: _wProgress()
# pumps the GTK event loop (main_iteration) while the cipher progress dialog
# is up, and every _wMessage() is modal.  The known re-entrant path is
# auto-save - _setCFGChanged(), triggered from such a callback, calls
# _saveConfiguration() again - and a second full save used to re-dclone,
# re-cipher and re-write the configuration while the first was still in
# flight, clobbering the shared %WINDOWPROGRESS singleton mid-flight.
# A nested call is therefore skipped (INFO log, undef return) and marked
# pending: the running save works on a dclone taken at entry, and when it
# completes a pending flag triggers exactly one bounded re-run, so the
# change is persisted immediately instead of waiting for the next trigger.
# The re-run is not itself re-run-eligible, so a save that keeps provoking
# changes can never spin; leftover pending changes ride the next trigger.
# The guard flag is released on every exit, exceptions included, so a
# failure inside the save can never wedge later saves.  The skip path
# returns undef ("no save happened"); every normal caller ignores the return
# value, scripts ($PAC{cfg_save}) get a falsy value they can act on.
sub _saveConfiguration {
    my $self = shift;

    if ($$self{_SAVING}) {
        # Record the missed change: the running save dcloned the config at
        # entry and re-runs once after it completes, so the change is
        # persisted immediately instead of waiting for the next trigger.
        $$self{_SAVE_PENDING} = 1;
        print STDERR "INFO: configuration save skipped - another save is already running\n";
        return;
    }
    $$self{_SAVING} = 1;
    # Sentinel (review follow-up, batch 3): the eval BLOCK appends "; 1" so
    # success is recognised independently of $@.  A truthy-$@ test happens to
    # work on the target Perl (every die value stringifies to a non-empty $@,
    # empty/undef messages become "Died at ..."), but the wrapper should not
    # depend on that stringification guarantee.
    my ($sc_ok, $sc_ret, $sc_err);
    my $sc_rerun = 0;
    # A bounded loop, not "redo LABEL": labelled-statement redo is unreliable
    # on the target Perl (the redo op exits the sub and then dies with
    # "Label not found"), so the re-run below uses next inside this loop.
    # The guard stays held across the re-run: a change arriving during it
    # takes the skip path (and waits for the next trigger) instead of
    # starting a full save concurrently - releasing it for the re-run would
    # let a re-entrant callback recurse without bound.
    while (1) {
        # Every pass dclones the live config at entry, so changes made before
        # a pass are captured; _SAVE_PENDING only ever refers to changes
        # arriving during the pass below.
        $$self{_SAVE_PENDING} = 0;
        $sc_ok = eval { $sc_ret = $self->_saveConfigurationLocked(@_); 1 };
        $sc_err = $@;
        last unless $sc_ok;    # failure: release + re-raise after the loop
        if ($$self{_SAVE_PENDING} && !$sc_rerun) {
            if ($$self{_SAVE_FAILED}) {
                # The pass failed AFTER the change arrived (cipher or write
                # error, already messaged to the user through the modal dialog
                # that pumped the event loop): re-running would repeat the same
                # error dialog instead of persisting anything.  The change stays
                # in the live config and rides the next trigger (review pass,
                # major: a failed pass must not be re-run as if it succeeded).
                print STDERR "INFO: configuration save re-run skipped - the pass reported a failure\n";
            } else {
                # A change arrived while the save was in flight (auto-save re-entry
                # from a modal-dialog callback, or a manual-mode edit during the
                # cipher dialog): re-run once so it is persisted now.  The chain is
                # bounded - a change arriving during the re-run is skipped as above
                # and waits for the next trigger - so a save that keeps provoking
                # changes can never spin here.
                $sc_rerun = 1;
                print STDERR "INFO: configuration save re-run - a change arrived during the save\n";
                next;
            }
        }
        last;
    }
    $$self{_SAVING} = 0;
    die $sc_err unless $sc_ok;
    return $sc_ret;
}

sub _saveConfigurationLocked {
    my $self = shift;
    my $cfg = shift // $$self{_CFG};
    my $normal = shift // 1;

    # Outcome of THIS pass for the _saveConfiguration() wrapper (review pass,
    # major): a failed pass reports itself with an early return carrying the
    # usual return value, not an exception, so the wrapper cannot tell it from
    # a successful pass by $@ alone.  Record the outcome: 0 on entry, 1 before
    # each failed-pass return below.  The wrapper re-runs a pass that saw a
    # pending change only when the pass did not fail - a failed pass has
    # already messaged the user, and re-running would repeat the same error
    # dialog instead of persisting anything (the change rides the next
    # trigger; the dirty flag stays set for manual mode).
    $$self{_SAVE_FAILED} = 0;

    # BUG-05: work on a deep copy. _purgeUnusedOrMissingScreenshots,
    # _cfgSanityCheck and _cipherCFG all mutate their argument, and the
    # ciphered form must exist only in what goes to disk: with the live
    # configuration untouched, a failure anywhere below can never leave
    # $$self{_CFG} ciphered or half-normalised - the copy is simply dropped.
    my $sc_t0 = Time::HiRes::time();
    my $save_cfg = dclone($cfg);

    # Preserve new custom keys that _cfgSanityCheck does not yet whitelist
    my $pre_override_save = eval { $save_cfg->{'defaults'}{'system icon theme override'} };

    # Purge screenshots (deleting the files from disk is the same side effect
    # as before). The reference splices only touch the copy; the live config's
    # stale references to missing files are mirrored out right after the save
    # committed (see below), so the disk and $$self{_CFG} stay in sync without
    # a failed save ever mutating the live configuration.
    _purgeUnusedOrMissingScreenshots($save_cfg);
    # Cleanup the configuration before saving (sanity check + removal of the
    # temporary sessions from the saved copy; the live config keeps its own)
    _cfgSanityCheck($save_cfg);
    # Restore system icon theme override if removed by sanity check so it is persisted
    if (defined $pre_override_save && !defined $save_cfg->{'defaults'}{'system icon theme override'}) {
        $save_cfg->{'defaults'}{'system icon theme override'} = $pre_override_save;
        print STDERR "DEBUG: Re-added system icon theme override during save: $pre_override_save\n" if $ENV{ASBRU_DEBUG};
    }
    my $sc_t1 = Time::HiRes::time();
    # Do not keep passwords in plain text in the configuration
    # Lazy-crypt: encrypting a large profile field by field (PBKDF2 per
    # field) can take a noticeable while - e.g. right after a bulk edit
    # decrypted hundreds of secrets, or on the eager ASBRU_LAZY_DECRYPT=0
    # path.  Show the shared progress dialog when more than a couple of
    # dozen fields are still pending, so the save reads as visible work
    # instead of a hung window.  The dialog is best effort: any failure
    # (missing Gtk3 bindings, user dismissing it) falls back to the plain
    # ciphering below, which is idempotent - already encrypted fields keep
    # their marker and are skipped, so the saved copy always ends up fully
    # encrypted.  Dismissing the dialog only stops the GUI updates; the
    # encryption still runs to completion to keep the save consistent.
    # Snapshot of the fields this pass is about to encrypt (plaintext values
    # + exact paths; the walk mirrors pending_count() exactly, so its size IS
    # the threshold number below).  After the write commits, apply_encrypted()
    # mirrors the ciphertext back into the live configuration for the fields
    # the user did not touch meanwhile, so the next save - or the re-run for a
    # change that arrived mid-save - skips them instead of paying one PBKDF2
    # call (~0.15 s) per field again.
    my $sc_snapshot = PACCryptStore::pending_snapshot($save_cfg);
    my $sc_pending = scalar @$sc_snapshot;
    my $sc_dialoged = 0;
    # Outcome of the encryption attempt (crypt review #1, CRITICAL): 1 =
    # every pending secret field could be encrypted, 0 = at least one field
    # failed and stayed plaintext, so the disk write below must be cancelled.
    my $sc_cipher_ok = 1;
    if ($sc_pending > 20) {
        # Plain title: _wProgress() prefixes "$APPNAME (v$APPVERSION) : "
        # itself, so sprintf-ing the app name in here double-prefixed the
        # old title.  The headline label states what is actually happening
        # ("Saving configuration...") instead of a generic "please, wait".
        my $sc_title = _t('Saving configuration');
        my $sc_msg = _t('Encrypting connection secrets...');
        my $sc_label = _t('<b>Saving configuration...</b>');
        my $sc_dismissed = 0;
        $sc_dialoged = eval {
            $sc_dismissed = 1
                unless _wProgress($$self{_GUI}{main}, $sc_title, $sc_msg, '0/' . $sc_pending, $sc_label);
            $sc_cipher_ok = _cipherCFG($save_cfg, progress => sub {
                my ($done, $total) = @_;
                return if $sc_dismissed;
                $sc_dismissed = 1
                    unless _wProgress($$self{_GUI}{main}, $sc_title, $sc_msg, "$done/$total", $sc_label);
            }, chunk => 1);
            _wProgress($$self{_GUI}{main}, $sc_title, $sc_msg) unless $sc_dismissed;
            1;
        };
        warn "WARN: save progress dialog failed: $@" if $@;
    }
    $sc_cipher_ok = _cipherCFG($save_cfg) unless $sc_dialoged;
    my $sc_t2 = Time::HiRes::time();
    # Encryption failure (crypt review #1, CRITICAL): at least one secret
    # field could not be encrypted, so the copy still holds plaintext for it.
    # Cancel the save BEFORE anything touches the disk - no atomic_nstore, no
    # remote copy, no flag reset - and notify the user.  The failed fields
    # keep their plaintext and no _crypt marker, so they stay pending and a
    # retry re-encrypts them.  The progress dialog (if one was shown) is
    # already hidden by the closing _wProgress() above; this early return
    # mirrors the write-failure exit below: the changed flag stays set, so
    # the user is prompted again on exit.
    unless ($sc_cipher_ok) {
        print STDERR 'ERROR: save cancelled - '
            . PACCryptStore::cipher_error_count()
            . " secret field(s) could not be encrypted\n";
        _wMessage($$self{_GUI}{main},
            _t('ERROR: Could not encrypt all secrets - the configuration was NOT saved. Please try again.'));
        # The changed flag stays set: the user is prompted again on exit
        $$self{_SAVE_FAILED} = 1;
        return $CFG_FILE_NFREEZE;
    }
    # Store the configuration on disk atomically (temp file + fsync + 0600 +
    # rename), so a failure cannot truncate the working file. After the
    # primitive returns (0, $err) the $! is not a reliable diagnosis, so the
    # error string is reported instead.
    my ($saved, $save_err) = PACSafe::atomic_nstore($save_cfg, $CFG_FILE_NFREEZE);
    my $sc_t3 = Time::HiRes::time();
    print STDERR sprintf(
        "DIAG: save internals: copy+sanity=%.3fs cipher=%.3fs nstore=%.3fs\n",
        $sc_t1 - $sc_t0, $sc_t2 - $sc_t1, $sc_t3 - $sc_t2
    ) if $$self{_VERBOSE} || $ENV{ASBRU_CRYPT_PROFILE};
    unless ($saved) {
        _wMessage($$self{_GUI}{main}, sprintf(_t("ERROR: Could not save config file '%s':\n\n%s"), $CFG_FILE_NFREEZE, $save_err));
        # The changed flag stays set: the user is prompted again on exit
        $$self{_SAVE_FAILED} = 1;
        return $CFG_FILE_NFREEZE;
    }

    if ($R_CFG_FILE) {
        my ($rsaved, $rsave_err) = PACSafe::atomic_nstore($save_cfg, $R_CFG_FILE);
        unless ($rsaved) {
            _wMessage($$self{_GUI}{main}, sprintf(_t("ERROR: Could not save config file '%s':\n\n%s\n\nLocal copy saved at '%s'"), $R_CFG_FILE, $rsave_err, $CFG_FILE_NFREEZE));
            # The local copy is saved: continue with the flag/tree/stats below
        }
    }

    # Review follow-up (BUG-05): mirror the missing-file screenshot removal
    # into the live configuration - but only when it is the very hash that was
    # saved. The export-on-exit dump reads $$self{_CFG} (PACConfig.pm), so it
    # must not keep references to files that no longer exist. This runs after
    # the save committed: a failure here can at worst leave one stale thumbnail
    # in the UI until the next reload, never a corrupted config.
    if (refaddr($cfg) == refaddr($$self{_CFG})) {
        my $envs = $$self{_CFG}{'environments'};
        if (ref $envs eq 'HASH') {
            foreach my $uuid (keys %$envs) {
                next unless ref $envs->{$uuid} eq 'HASH';
                my $shots = $envs->{$uuid}{'screenshots'};
                next unless ref $shots eq 'ARRAY';
                my @kept = grep { -f $_ } @$shots;
                $envs->{$uuid}{'screenshots'} = \@kept if @kept != @$shots;
            }
        }
        # Save sync-back: the copy just written holds the encrypted form of
        # every secret that was pending at dclone time.  Mirroring it back
        # for the fields whose live value still equals the snapshot restores
        # the marked-ciphertext steady state, so the next save skips the
        # PBKDF2 call for them; a field edited while this save ran keeps its
        # new plaintext and rides the next trigger.  Same refaddr guard as
        # the screenshot mirror: only ever touch the very hash this pass
        # saved from (a config replaced underneath - a reload - keeps its own
        # state).  Pure in-memory surgery, no eval wrapper needed.
        my $sc_synced = PACCryptStore::apply_encrypted($$self{_CFG}, $save_cfg, $sc_snapshot);
        print STDERR "INFO: save sync-back: $sc_synced secret field(s) back to ciphertext\n"
            if $ENV{ASBRU_CRYPT_PROFILE};
    }

    # Save tree positions (guard: tree may not yet exist in early migrations or headless operations)
    eval { $self->_saveTreeExpanded(); };
    # Save satistics
    $$self{_GUI}{statistics} && $$self{_GUI}{statistics}->saveStats();

    # Save committed: clear the dirty flag directly instead of going
    # through the changed-flag setter - in auto-save mode that setter
    # re-entered the save while this save still held the re-entrancy
    # guard, logging a bogus 'configuration save skipped' line on every
    # auto-save.  The flag handling mirrors the setter's: manual mode
    # marks the config clean (0 = saved), READ ONLY and auto-save leave
    # the live flag untouched, and the save button syncs either way.
    # A pending change (one that arrived during this save window) must
    # keep the dirty flag: this pass's dclone predates it, so the config
    # is not clean until the pending work is persisted.  No save is
    # triggered here: this save just completed.
    if ($normal) {
        $$self{_CFG}{tmp}{changed} = 0
            if !$$self{_READONLY} && !$$self{_CFG}{defaults}{'auto save'}
            && !$$self{_SAVE_PENDING};
        $self->_syncSaveButtonState();
    }

    # Prepare the .desktop file to contain list of favourites connections
    #_makeDesktopFile($cfg);

    return $CFG_FILE_NFREEZE;
}

sub _readConfiguration {
    my $self = shift;
    my $splash = shift // 1;

    # Stage stamps for the DIAG profile (ms precision), printed at the end of
    # the sub under --verbose or ASBRU_CRYPT_PROFILE.  Numbers only, never
    # values, so no secret can leak through them.
    my $rc_t0 = Time::HiRes::time();

    my $continue = 1;

    if ($continue && $R_CFG_FILE && -r $R_CFG_FILE) {
        eval { $$self{_CFG} = retrieve($R_CFG_FILE); };
        if ($@) {
            print STDERR "WARNING: There were errors reading remote file '$R_CFG_FILE' config file: $@\n";
        } else {
            print STDERR "INFO: Used remote config file '$R_CFG_FILE'\n";
            $continue = 0;
        }
    }

    if ($continue && -f $CFG_FILE_NFREEZE) {
        eval { $$self{_CFG} = retrieve($CFG_FILE_NFREEZE); };
        if ($@) {
            print STDERR "WARNING: There were errors reading '$CFG_FILE_NFREEZE' config file: $@\n";
        } else {
            print STDERR "INFO: Used config file '$CFG_FILE_NFREEZE'\n";
            if ($R_CFG_FILE) {
                nstore($$self{_CFG}, $R_CFG_FILE) or die "ERROR: Could not save remote config file '$R_CFG_FILE': $!";
            }
            $continue = 0;
        }
    }

    if ($continue && -f $CFG_FILE) {
        if (! ($$self{_CFG} = YAML::LoadFile($CFG_FILE))) {
            print STDERR "WARNING: Could not load config file '$CFG_FILE': $!\n";
        } else {
            print STDERR "INFO: Used config file '$CFG_FILE'\n";
            if ($R_CFG_FILE) {
                nstore($$self{_CFG}, $R_CFG_FILE) or die "ERROR: Could not save remote config file '$R_CFG_FILE': $!";
            }
            nstore($$self{_CFG}, $CFG_FILE_NFREEZE) or die "ERROR: Could not save config file '$CFG_FILE_NFREEZE': $!";
            $continue = 0;
        }
    }

    if ($continue && -f $CFG_FILE_DUMPER) {
        # BUG-09: never slurp an unbounded file into memory; the loader
        # enforces the same limit on the content itself.
        my $dumper_size = -s $CFG_FILE_DUMPER;
        if (defined $dumper_size && $dumper_size > $PACSafe::DUMPER_MAX_BYTES) {
            print STDERR "ERROR: Could not load config file from '$CFG_FILE_DUMPER': "
                       . "dump is too large ($dumper_size bytes, limit $PACSafe::DUMPER_MAX_BYTES bytes)\n";
        } else {
            my $fh;
            if (!open($fh, '<:utf8', $CFG_FILE_DUMPER)) {
                die "ERROR: Could not open for reading file '$CFG_FILE_DUMPER': $!";
            }
            my $data = do { local $/; <$fh> };
            close $fh;
            # Sandboxed evaluation: a crafted dump file must not be able to run code.
            # Success is ($data, ''); failure is (undef, $error).
            my ($dumper_cfg, $load_err) = PACSafe::load_legacy_dumper($data);
            if (defined $dumper_cfg) {
                print STDERR "INFO: Used config file '$CFG_FILE_DUMPER'\n";
                $$self{_CFG} = $dumper_cfg;
                nstore($$self{_CFG}, $CFG_FILE_NFREEZE) or die "ERROR: Could not save config file '$CFG_FILE_NFREEZE': $!";
                if ($R_CFG_FILE) {
                    nstore($$self{_CFG}, $R_CFG_FILE) or die "ERROR: Could not save remote config file '$R_CFG_FILE': $!";
                }
                $continue = 0;
            } else {
                print STDERR "ERROR: Could not load config file from '$CFG_FILE_DUMPER': $load_err\n";
            }
        }
    }

    if ($continue && -f $CFG_FILE_FREEZE) {
        eval {
            $$self{_CFG} = retrieve($CFG_FILE_FREEZE);
        };
        if ($@) {
            print STDERR "WARNING: There were errors reading the '$CFG_FILE_FREEZE' config file: $@\n";
        } else {
            print STDERR "INFO: Used config file '$CFG_FILE_FREEZE'\n";
            nstore($$self{_CFG}, $CFG_FILE_NFREEZE) or die"ERROR: Could not save config file '$CFG_FILE_NFREEZE': $!";
            if ($R_CFG_FILE) {
                nstore($$self{_CFG}, $R_CFG_FILE) or die "ERROR: Could not save remote config file '$R_CFG_FILE': $!";
            }
            unlink($CFG_FILE_FREEZE);
            $continue = 0;
        }
    }

     # PENDING: I think we should be able to remove this code
    if ($continue && (! -f "${CFG_FILE}.prev3") && (-f $CFG_FILE)) {
        print STDERR "INFO: Migrating config file to v3...\n";
        PACUtils::_splash(1, PACUtils::emoji('🔄 ') . sprintf(_t('%s (v%s): Migrating config...'), $APPNAME, $APPVERSION), ++$PAC_START_PROGRESS, $PAC_START_TOTAL);
        $$self{_CFG} = _cfgCheckMigrationV3();
        copy($CFG_FILE, "${CFG_FILE}.prev3") or die "ERROR: Could not copy pre v.3 cfg file '$CFG_FILE' to '$CFG_FILE.prev3': $!";
        nstore($$self{_CFG}, $CFG_FILE_NFREEZE) or die"ERROR: Could not save config file '$CFG_FILE_NFREEZE': $!";
        if ($R_CFG_FILE) {
            nstore($$self{_CFG}, $R_CFG_FILE) or die "ERROR: Could not save remote config file '$R_CFG_FILE': $!";
        }
        $continue = 0;
    }
    # END of removing

    # Default partial vendor config, but since it is partial, do not set $continue to 0.
    if ($continue && -f "${VENDOR_CFG_FILE}") {
        my $temp_cfg;
        if (! ($temp_cfg = YAML::LoadFile($VENDOR_CFG_FILE))) {
            print STDERR "WARNING: Could not load vendor config file '$VENDOR_CFG_FILE': $!\n";
        } else {
            print STDERR "INFO: Using vendor config file '$VENDOR_CFG_FILE'\n";
            $$self{_CFG} //= {};
            foreach my $config (keys %{ $temp_cfg->{'__PAC__EXPORTED__PARTIAL_CONF'} }) {
                $$self{_CFG}{$config} = $temp_cfg->{'__PAC__EXPORTED__PARTIAL_CONF'}{$config};
            }
            print STDERR "INFO: Used vendor config file '$VENDOR_CFG_FILE'\n";
        }
    }

    if ($R_CFG_FILE && $continue) {
         print STDERR "WARN: No configuration file in (remote) '$CFG_DIR', creating a new one...\n";
    }
    if ($continue) {
        print STDERR "WARN: No configuration file found in '$CFG_DIR', creating a new one...\n";
    }

    # Make some sanity checks
    $splash and PACUtils::_splash(1, PACUtils::emoji('🔍 ') . sprintf(_t('%s (v%s): Checking config...'), $APPNAME, $APPVERSION), 4, 5);
    my $pre_override = $$self{_CFG}{'defaults'}{'system icon theme override'};
    my $rc_t1 = Time::HiRes::time();
    _cfgSanityCheck($$self{_CFG});
    # Restore system icon theme override if sanity check discarded it (allow new key persistence)
    if (defined $pre_override && !defined $$self{_CFG}{'defaults'}{'system icon theme override'}) {
        $$self{_CFG}{'defaults'}{'system icon theme override'} = $pre_override;
        print STDERR "DEBUG: Restored system icon theme override after sanity check: $pre_override\n" if $ENV{ASBRU_DEBUG};
    }
    print STDERR "DEBUG: Loaded system icon theme override='" . (defined $$self{_CFG}{'defaults'}{'system icon theme override'} ? $$self{_CFG}{'defaults'}{'system icon theme override'} : '') . "' theme='" . ($$self{_CFG}{'defaults'}{'theme'} // '') . "'\n" if $ENV{ASBRU_DEBUG};
    my $rc_t2 = Time::HiRes::time();
    # Lazy-crypt store (stage K2): tag every ciphertext field WITHOUT any
    # crypto, so loading a large profile no longer pays one PBKDF2 call per
    # secret field (~0.15s each).  Secrets are deciphered on demand by the
    # code that actually uses them (PACCryptStore::decrypt_env() /
    # decrypt_defaults() / decrypt_global_variables()).  Setting
    # ASBRU_LAZY_DECRYPT=0 restores the classic eager behaviour (decipher the
    # whole profile at load) as a rollback / debugging escape hatch.
    PACCryptStore::mark_all($$self{_CFG});
    if (($ENV{ASBRU_LAZY_DECRYPT} // 1) eq '0') {
        PACCryptStore::decrypt_all($$self{_CFG});
    }
    my $rc_t3 = Time::HiRes::time();
    print STDERR sprintf(
        "DIAG: config load internals: load=%.3fs sanity=%.3fs cipher=%.3fs\n",
        $rc_t1 - $rc_t0, $rc_t2 - $rc_t1, $rc_t3 - $rc_t2
    ) if $$self{_VERBOSE} || $ENV{ASBRU_CRYPT_PROFILE};

    $$self{_CFG}{'defaults'}{'layout'} = defined $$self{_CFG}{'defaults'}{'layout'} ? $$self{_CFG}{'defaults'}{'layout'} : 'Traditional';
    return 1;
}

sub _loadTreeConfiguration {
    my $self = shift;
    my $group = shift;
    my $tree = shift // $$self{_GUI}{treeConnections};

    @{ $$self{_GUI}{treeConnections}{'data'} } =
    ({
        value => [ $GROUPICON_ROOT, $self->__treeBuildNodeName('__PAC__ROOT__', _t('My Connections')), '__PAC__ROOT__' ],
        children => []
    });
    foreach my $child (keys %{ $$self{_CFG}{environments}{'__PAC__ROOT__'}{children} }) {
        push(@{ $$tree{data} }, $self->__recurLoadTree($child));
    }

    # Select the root path
    $tree->set_cursor($tree->_getPath('__PAC__ROOT__'), undef, 0);

    return 1;
}

sub __recurLoadTree {
    my $self = shift;
    my $uuid = shift;

    my $node_name = $self->__treeBuildNodeName($uuid);
    my @list;

    if (!$$self{_CFG}{environments}{$uuid}{'_is_group'}) {
        # Leaf connection node (not a group)
        my $icon = $$self{_CFG}{environments}{$uuid}{'icon'};
        
        # Use native connection icons if preference is set or no custom icon
        my $use_native = $$self{_CFG}{'defaults'}{'use_native_connection_icons'} // 1;
        if ($use_native && $$self{_CFG}{environments}{$uuid}{'method'}) {
            $icon = $self->_getConnectionTypeIcon($$self{_CFG}{environments}{$uuid}{'method'} // '');
        } elsif (!$icon) {
            $icon = $self->_getConnectionTypeIcon($$self{_CFG}{environments}{$uuid}{'method'} // '');
        }
        my $label = $node_name;
        my $node = {
            value => [ $icon, $label, $uuid ],
            children => []
        };
        if ($ENV{ASBRU_TREE_DEBUG}) {
            print STDERR "TREE_DEBUG: add connection uuid=$uuid name=$label icon=$icon\n";
        }
        push(@list, $node);
    } else {
        my @clist;
        foreach my $child (keys %{ $$self{_CFG}{environments}{$uuid}{children} }) {
            push(@clist, $self->__recurLoadTree($child));
        }
        push(@list, {
            value => [ $GROUPICONCLOSED, $node_name, $uuid ],
            children => \@clist
        });
    }

    return @list;
}

sub _saveTreeExpanded {
    my $self = shift;
    return 0 if $ENV{ASBRU_EARLY_VERSION}; # silent skip in early --version mode
    my $tree = shift // $$self{_GUI}{treeConnections};

    # Migration A hardening: treeConnections may be undefined if invoked very early (e.g., during startup autosave)
    if (!defined $tree || !ref($tree) || !eval { $tree->isa('Gtk3::TreeView') }) {
        # This is normal during startup - tree not yet initialized
        return 0;
    }
    my $modelsort = eval { $tree->get_model };
    if (!$modelsort) {
        # Tree model not yet ready during startup
        return 0;
    }

    my $selection = eval { $tree->get_selection() };
    $modelsort = eval { $tree->get_model() } unless $modelsort; # re-fetch if needed
    if (!$modelsort) {
        warn "WARN: _saveTreeExpanded aborted: model retrieval failed\n" if $ENV{ASBRU_DEBUG};
        return 0;
    }
    my $model = $modelsort->get_model();

    open(F,">:utf8","$CFG_FILE.tree") or die "ERROR: Could not save Tree Config file '$CFG_FILE.tree': $!";
    $modelsort->foreach(sub {
        my ($store, $path, $iter, $tmp) = @_;
        my $uuid = $store->get_value($iter, 2);
        if (!($tree->row_expanded($path) && $uuid ne '__PAC__ROOT__')) {
            return 0;
        }
        print F $uuid . "\n";
        return 0;
    });

    my $page0 = $$self{_GUI}{nbTree}->get_nth_page(0);
    my $page1 = $$self{_GUI}{nbTree}->get_nth_page(1);
    my $page2 = $$self{_GUI}{nbTree}->get_nth_page(2);
    my $page3 = $$self{_GUI}{nbTree}->get_nth_page(3);

    # Connections
    $$self{_GUI}{scroll1} eq $page0 and print F "tree_page_0:scroll1\n";
    $$self{_GUI}{scroll1} eq $page1 and print F "tree_page_1:scroll1\n";
    $$self{_GUI}{scroll1} eq $page2 and print F "tree_page_2:scroll1\n";
    $$self{_GUI}{scroll1} eq $page3 and print F "tree_page_3:scroll1\n";
    # Favourites
    $$self{_GUI}{scroll2} eq $page0 and print F "tree_page_0:scroll2\n";
    $$self{_GUI}{scroll2} eq $page1 and print F "tree_page_1:scroll2\n";
    $$self{_GUI}{scroll2} eq $page2 and print F "tree_page_2:scroll2\n";
    $$self{_GUI}{scroll2} eq $page3 and print F "tree_page_3:scroll2\n";
    # History
    $$self{_GUI}{scroll3} eq $page0 and print F "tree_page_0:scroll3\n";
    $$self{_GUI}{scroll3} eq $page1 and print F "tree_page_1:scroll3\n";
    $$self{_GUI}{scroll3} eq $page2 and print F "tree_page_2:scroll3\n";
    $$self{_GUI}{scroll3} eq $page3 and print F "tree_page_3:scroll3\n";
    # Clusters
    $$self{_GUI}{vboxclu} eq $page0 and print F "tree_page_0:vboxclu\n";
    $$self{_GUI}{vboxclu} eq $page1 and print F "tree_page_1:vboxclu\n";
    $$self{_GUI}{vboxclu} eq $page2 and print F "tree_page_2:vboxclu\n";
    $$self{_GUI}{vboxclu} eq $page3 and print F "tree_page_3:vboxclu\n";

    close F;

    return 1;
}

sub _loadTreeExpanded {
    my $self = shift;
    my $tree = shift // $$self{_GUI}{treeConnections};

    my %TREE_TABS;

    if (-f "$CFG_FILE.tree") {
        open(F,"<:utf8","$CFG_FILE.tree") or die "ERROR: Could not read Tree Config file '$CFG_FILE.tree': $!";;
        foreach my $uuid (<F>) {

            chomp $uuid;
            if ($uuid =~ /^tree_page_(\d):(.+)$/go) {
                $TREE_TABS{$1} = $2;
            } else {
                my $path = $$self{_GUI}{treeConnections}->_getPath($uuid) or next;
                $tree->expand_row($path, 0);
            }
        }
        close F;
    }

    defined $TREE_TABS{0} and $$self{_GUI}{nbTree}->reorder_child($$self{_GUI}{$TREE_TABS{0}}, 0);
    defined $TREE_TABS{1} and $$self{_GUI}{nbTree}->reorder_child($$self{_GUI}{$TREE_TABS{1}}, 1);
    defined $TREE_TABS{2} and $$self{_GUI}{nbTree}->reorder_child($$self{_GUI}{$TREE_TABS{2}}, 2);
    defined $TREE_TABS{3} and $$self{_GUI}{nbTree}->reorder_child($$self{_GUI}{$TREE_TABS{3}}, 3);

    return 1;
}

sub _saveGUIData {
    my $self = shift;

    open(F,">:utf8","$CFG_FILE.gui") or die "ERROR: Could not save GUI Config file '$CFG_FILE.gui': $!";;

    # Save Top Window size/position
    if ($$self{_GUI}{maximized}) {
        print F 'maximized';
    } else {
        my ($x, $y) = $$self{_GUI}{main}->get_position();
        my ($w, $h) = $$self{_GUI}{main}->get_size();
        print F $x . ':' . $y . ':' . $w . ':' . $h;

        if ($$self{_VERBOSE}) {
            print STDERR "DEBUG: Saving window position = ($x, $y) ; window size ($w, $h)\n";
        }
    }
    print F "\n";

    # Save the width of the connections panel (not of the splitter handle),
    # as a fraction of the whole splitter.  The splitter position is the width
    # of the "other" panel and is inverted when the connection tree is on the
    # right, which is the default layout.
    # Only trust the splitter while it is actually mapped: when the window is
    # hidden (tray/minimize) the allocation no longer matches the real width
    # and would store a bogus ratio.
    my $connfrac = 0.25;
    if ($$self{_GUI}{hpane} && $$self{_GUI}{hpane}->get_mapped()) {
        my $panepos = $$self{_GUI}{hpane}->get_position();
        my $alloc = $$self{_GUI}{hpane}->get_allocation();
        my $panewidth = $alloc->{width} // 0;
        if ($panewidth > 200 && $panepos > 0) {
            $connfrac = $$self{_CFG}{defaults}{'tree on right side'}
                ? ($panewidth - $panepos) / $panewidth
                : $panepos / $panewidth;
        }
        print STDERR "DEBUG: Saving pane pos=$panepos width=$panewidth conn_ratio=$connfrac mapped=" . ($$self{_GUI}{hpane}->get_mapped() ? 1 : 0) . "\n" if $$self{_VERBOSE};
    }
    # Never persist an absurd width; 10%..60% is the sane range.
    $connfrac = 0.25 if $connfrac < 0.10 || $connfrac > 0.60;
    print F sprintf("conn:%.6f\n", $connfrac);

    close F;

    return 1;
}

sub _loadGUIData {
    my $self = shift;

    if (!-f "$CFG_FILE.gui") {
        return 1;
    }

    open(F,"<:utf8","$CFG_FILE.gui") or die "ERROR: Could not read GUI Config file '$CFG_FILE.gui': $!";

    # Read top level window's psize/position
    my $win = <F>;
    chomp $win;

    ($$self{_GUI}{posx}, $$self{_GUI}{posy}, $$self{_GUI}{sw}, $$self{_GUI}{sh}) =
        $win eq 'maximized'
        ? ('maximized', 'maximized', 'maximized', 'maximized')
        : split(':', $win);

    if ($$self{_VERBOSE}) {
        print STDERR "DEBUG: Starting window position = ($$self{_GUI}{posx}, $$self{_GUI}{posy}} ; window size ($$self{_GUI}{sw}, $$self{_GUI}{sh})\n";
    }

    # Read the connections list width.  New files store
    # "conn:<fraction>"; older files stored the raw splitter position, which
    # was captured at unstable moments (tray/minimize) and is unreliable, so
    # they are ignored and the panel falls back to its default width.
    my $tree = <F> // '';
    chomp $tree;
    $$self{_GUI}{connfrac} = 0.25;
    if ($tree =~ /^conn:(\d*\.\d+)$/ && $1 >= 0.10 && $1 <= 0.60) {
        $$self{_GUI}{connfrac} = $1 + 0;
    }

    close F;

    return 1;
}

# Apply the saved connections-list width once the splitter has a real size.
# The connections panel is packed first when the tree is on the right side,
# hence the splitter position must be mirrored in that case.
sub _applyPanePosition {
    my $self = shift;

    return 0 unless $$self{_GUI}{hpane};

    my $alloc = $$self{_GUI}{hpane}->get_allocation();
    my $width = $alloc->{width} // 0;
    return 0 if $width <= 200;

    my $connfrac = $$self{_GUI}{connfrac};
    $connfrac = 0.25 unless defined $connfrac && $connfrac >= 0.10 && $connfrac <= 0.60;

    my $tree_on_right = $$self{_CFG}{defaults}{'tree on right side'} ? 1 : 0;
    my $pos = $tree_on_right
        ? int($width * (1 - $connfrac))
        : int($width * $connfrac);

    my $min = 120;
    $pos = $min if $pos < $min;
    $pos = $width - $min if $pos > $width - $min;

    eval { $$self{_GUI}{hpane}->set_position($pos); };
    print STDERR "DEBUG: Pane width=$width conn_ratio=$connfrac position=$pos actual=" . $$self{_GUI}{hpane}->get_position() . "\n" if $$self{_VERBOSE};
    return 1;
}

sub _updateGUIWithUUID {
    my $self = shift;
    my $uuid = shift;

    my $is_root = $uuid eq '__PAC__ROOT__';

     if ($is_root) {
          my $welcome = sprintf(_t(qq|
🌟 Welcome to %s v%s! 🌟

🔗 AsbruX Connection Manager
    Independent fork of Ásbrú Connection Manager
    Target platform: Alt Linux 11.4 with KDE Plasma
    GTK3 + VTE 2.91; Wayland sessions via XWayland

┌─────────────────────────────────────────────────────────────┐
│ 🔗 Quick Start Guide                                        │
└─────────────────────────────────────────────────────────────┘

📁 Create Connection Groups:
    1️⃣ Click on 'My Connections' or existing group
    2️⃣ Use the leftmost toolbar icon 📋 or right-click
    3️⃣ Follow the setup wizard ✨

🖥️  Add New Connections:
    1️⃣ Select target group (or root)
    2️⃣ Click the connection icon ⚡ in toolbar
    3️⃣ Configure your connection settings 🔧

┌─────────────────────────────────────────────────────────────┐
│ 🌐 Resources & Support                                      │
└─────────────────────────────────────────────────────────────┘

🔗 Repository: https://github.com/Simper007/asbrux-cm
📖 Upstream project: https://asbru-cm.net
💡 Documentation: See doc/ and the repository wiki
🐛 Issues: Report bugs on GitHub

┌─────────────────────────────────────────────────────────────┐
│ ✨ Key Features                                             │
└─────────────────────────────────────────────────────────────┘

🔐 KeePassXC password manager integration
🖼️  Screenshot capture and session logging
📊 Connection statistics and usage tracking
🎨 Built-in themes and system theme support
🌍 Protocol support (SSH, Telnet, RDP, VNC, SFTP, FTP and more)
⚡ Connection clusters, Expect automation, Wake On LAN

Start exploring by expanding 'My Connections' in the tree! 🎯
|), $APPNAME, $APPVERSION);
          $$self{_GUI}{descBuffer}->set_text(PACUtils::_maybe_strip_emojis($welcome));
    } else {
        if (!$$self{_CFG}{'environments'}{$uuid}{'description'}) {
            $$self{_CFG}{'environments'}{$uuid}{'description'} = _t('Insert your comments for this connection here ...');
        }
        $$self{_GUI}{descBuffer}->set_text("$$self{_CFG}{'environments'}{$uuid}{'description'}");
    }

    if ($$self{_CFG}{'defaults'}{'show statistics'}) {
        $$self{_GUI}{statistics}->update($uuid, $$self{_CFG});
        $$self{_GUI}{frameStatistics}->show();
    } else {
        $$self{_GUI}{frameStatistics}->hide();
    }

    if ($$self{_CFG}{'defaults'}{'show screenshots'}) {
        $$self{_GUI}{screenshots}->update($$self{_CFG}{'environments'}{$uuid}, $uuid);
        $$self{_GUI}{frameScreenshots}->show_all();
    } else {
        $$self{_GUI}{frameScreenshots}->hide();
    }

    return 1;
}

sub _clearLeftMenuTabLabels {
    my $self = shift;

    $$self{_GUI}{nbTreeTabLabel}->set_text('');
    $$self{_GUI}{nbFavTabLabel}->set_text('');
    $$self{_GUI}{nbHistTabLabel}->set_text('');
    $$self{_GUI}{nbCluTabLabel}->set_text('');
}

sub _updateGUIPreferences {
    my $self = shift;

    my @sel_uuids = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();
    my $total = scalar(@sel_uuids);

    my $is_group = 0;
    my $is_root = 0;
    my $protected = 0;
    my $uuid = $sel_uuids[0];
    defined $uuid or return 1;

    foreach my $uuid (@sel_uuids) {
        $uuid eq '__PAC__ROOT__' and $is_root = 1;
        $$self{_CFG}{'environments'}{$uuid}{'_is_group'} and $is_group = 1;
        $$self{_CFG}{'environments'}{$uuid}{'_protected'} and $protected = 1;
    }

    $self->_clearLeftMenuTabLabels();
    if ($$self{_CFG}{defaults}{'show tree titles'}) {
        $$self{_GUI}{nbTreeTabLabel}->set_text(_t(' Connections'));
    }
    $$self{_GUI}{connSearch}->set_sensitive(1);
    $$self{_GUI}{groupAddBtn}->set_sensitive($total eq 1 && ($is_group || $is_root) && !$protected);
    $$self{_GUI}{connAddBtn}->set_sensitive($total eq 1 && ($is_group || $is_root) && !$protected);
    $$self{_GUI}{connEditBtn}->set_sensitive($total >= 1 && ! $is_root);
    $$self{_GUI}{nodeRenBtn}->set_sensitive($total eq 1 && ! $is_root && ! $protected);
    $$self{_GUI}{nodeDelBtn}->set_sensitive($total >= 1 && ! $is_root && ! $protected);
    $$self{_GUI}{connExecBtn}->set_sensitive($total >= 1);
    $$self{_GUI}{descView}->set_sensitive($total eq 1 && ! $is_root);
    $$self{_GUI}{frameStatistics}->set_sensitive($total eq 1);
    $$self{_GUI}{frameScreenshots}->set_sensitive($total eq 1 && ! $is_root);
    $$self{_GUI}{connFavourite}->set_sensitive($total >= 1 && ! ($is_root || $is_group));
    $$self{_NO_PROPAGATE_FAV_TOGGLE} = 1;
    $$self{_GUI}{connFavourite}->set_active($total eq 1 && ! ($is_root || $is_group) && $$self{_CFG}{'environments'}{$uuid}{'favourite'});
    $$self{_GUI}{connFavourite}->set_image(PACIcons::icon_image($$self{_CFG}{'environments'}{$uuid}{'favourite'} ? 'favourite_on' : 'favourite_off','asbru-favourite-' . ($$self{_CFG}{'environments'}{$uuid}{'favourite'} ? 'on' : 'off')));
    $$self{_NO_PROPAGATE_FAV_TOGGLE} = 0;

    $$self{_GUI}{nb}->set_tab_pos($$self{_CFG}{'defaults'}{'tabs position'});
    $$self{_GUI}{treeConnections}->set_enable_tree_lines($$self{_CFG}{'defaults'}{'enable tree lines'});
    $$self{_GUI}{scroll1}->set_overlay_scrolling($$self{_CFG}{'defaults'}{'tree overlay scrolling'});
    $$self{_GUI}{descView}->modify_font(Pango::FontDescription::from_string($$self{_CFG}{'defaults'}{'info font'}));

    if ($$self{_TRAY} && ref($$self{_TRAY}) && $$self{_TRAY}->can('set_active')) {
        !$$self{_GUI}{main}->get_visible() || $$self{_CFG}{defaults}{'show tray icon'} ? $$self{_TRAY}->set_active() : $$self{_TRAY}->set_passive();
    } else {
        print "INFO: Tray object unavailable or not initialized (skipping visibility toggle)\n" if $ENV{ASBRU_DEBUG};
    }

    $$self{_GUI}{lockApplicationBtn}->set_sensitive($$self{_CFG}{'defaults'}{'use gui password'});

    $self->_updateGUIWithUUID($sel_uuids[0]) if $total == 1;

    return 1;
}

# Refresh visible icons after icon theme change (system/internal) without restart
sub _refresh_all_icons {
    my $self = shift;
    eval { require PACIcons; } or return; # safety
    my $builder = $$self{_GUI_BUILDER};
    # Fallback: attempt to detect builder from known GUI hash
    if (!$builder && eval { $$self{_GUI}{builder} }) { $builder = $$self{_GUI_BUILDER} = $$self{_GUI}{builder}; }
    # If still no builder, attempt manual traversal starting from main window
    my @objects;
    if ($builder) {
        @objects = eval { $builder->get_objects };
    } elsif (my $main = eval { $$self{_GUI}{main} }) {
        # breadth-first traverse to collect GtkImage
        my @queue = ($main);
        my %seen;
        while (@queue) {
            my $w = shift @queue; next if $seen{$w}++;
            push @objects, $w;
            if (eval { $w->can('get_children') }) {
                push @queue, ($w->get_children);
            } elsif (eval { $w->can('get_child') }) {
                my $child = eval { $w->get_child }; push @queue, $child if $child;
            }
        }
    } else {
        return; # nothing to refresh yet
    }
    my %map_basic = (
        imgTrayIcon => ($$self{_CFG}{'defaults'}{'use bw icon'} ? 'tray_bw' : 'tray_color'),
        imgKeePassOpts => 'keepass',
        imageMethod => 'ssh',
        imageConnOptions => 'preferences-system',
        imgProtectedEdit => 'protected',
    # Link help buttons (they are GtkLinkButton containing image set earlier, some may also be GtkImage by name)
    linkHelpConn1 => 'help_link', linkHelpNetwokSettings => 'help_link',
    linkHelpMOBE => 'help_link', linkHelpMOLF => 'help_link', linkHelpMOAD => 'help_link', linkHelpTOBE => 'help_link',
    linkHelpTOLF => 'help_link', linkHelpTOAD => 'help_link', linkHelpLocalShell => 'help_link', linkHelpGlobalNetwork => 'help_link',
    );
    my %system_name_map = (
        tray_bw => 'network-transmit-receive',
        tray_color => 'network-workgroup',
        keepass => 'dialog-password',
        ssh => 'network-server',
        'preferences-system' => 'preferences-system',
        protected => 'changes-prevent',
    );
    my $system_active = ($$self{_CFG}{defaults}{theme} // '') eq 'system';
    my $force_internal = $$self{_CFG}{defaults}{'force_internal_icons'} ? 1 : 0;
    my $icon_theme = eval { Gtk3::IconTheme::get_default() };
    for my $obj (@objects) {
        next unless eval { $obj->isa('Gtk3::Image') };
        my $name = eval { $obj->get_name } // '';
        my $logical = $map_basic{$name};
        if (!$logical && $name =~ /method/i) { $logical = 'ssh'; }
        if (!$logical && $name =~ /lock|protected/i) { $logical = 'protected'; }
        if (!$logical && $name =~ /tray/i) { $logical = ($$self{_CFG}{'defaults'}{'use bw icon'} ? 'tray_bw' : 'tray_color'); }
        next unless $logical;
    if ($system_active && !$force_internal && $icon_theme) {
            my $std = $system_name_map{$logical};
            if ($std && eval { $icon_theme->has_icon($std) }) {
                eval { $obj->set_from_icon_name($std, 'dialog'); };
        print STDERR "DEBUG: refresh system icon $std ($logical)\n" if $ENV{ASBRU_DEBUG};
                next;
            }
        }
        my $img = PACIcons::icon_image($logical, undef);
        if ($img && $img->get_storage_type eq 'pixbuf') { $obj->set_from_pixbuf($img->get_pixbuf); }
    }
    # Refresh images inside primary buttons (if they contain GtkImage children)
    for my $btn_name (qw(connectBtn shellBtn configBtn quitBtn)) {
        my $btn = eval { $self->{_GUI}{$btn_name} } or next;
        next unless eval { $btn->can('get_children') };
        my @kids = eval { $btn->get_children };
        for my $kid (@kids) {
            next unless eval { $kid->isa('Gtk3::Image') };
            my $logical = ($btn_name eq 'connectBtn') ? 'connect' :
                          ($btn_name eq 'shellBtn')   ? 'shell'   :
                          ($btn_name eq 'configBtn')  ? 'preferences' :
                          ($btn_name eq 'quitBtn')    ? 'quit_action' : undef;
            next unless $logical;
        if ($system_active && !$force_internal && $icon_theme) {
                my $std = $system_name_map{$logical};
                if ($std && eval { $icon_theme->has_icon($std) }) {
                    eval { $kid->set_from_icon_name($std, 'button'); };
            print STDERR "DEBUG: refresh system icon $std ($logical) [button]\n" if $ENV{ASBRU_DEBUG};
                    next;
                }
            }
            my $img = PACIcons::icon_image($logical, undef);
            if ($img && $img->get_storage_type eq 'pixbuf') { $kid->set_from_pixbuf($img->get_pixbuf); }
            elsif ($img && eval { $img->get_storage_type } ne 'pixbuf') { # icon_name-based
                # Recreate by name if possible
                # (No direct API to extract name; rely on logical mapping already applied above if needed)
            }
        }
    }
    # Refresh GtkLinkButton images (help links)
    for my $lnk (qw(linkHelpConn1 linkHelpNetwokSettings linkHelpMOBE linkHelpMOLF linkHelpMOAD linkHelpTOBE linkHelpTOLF linkHelpTOAD linkHelpLocalShell linkHelpGlobalNetwork)) {
        my $btn = eval { $self->{_GUI}{$lnk} } or next;
        next unless eval { $btn->can('get_children') };
        my @kids = eval { $btn->get_children };
        for my $kid (@kids) {
            next unless eval { $kid->isa('Gtk3::Image') };
            if ($system_active && !$force_internal && $icon_theme) {
                my $std = 'help-browser';
                if (eval { $icon_theme->has_icon($std) }) { eval { $kid->set_from_icon_name($std,'button'); }; next; }
            }
            my $img = PACIcons::icon_image('help_link', undef);
            if ($img && $img->get_storage_type eq 'pixbuf') { $kid->set_from_pixbuf($img->get_pixbuf); }
        }
    }
    return 1;
}

# Refresh tree node colors after theme change
sub _refresh_tree_colors {
    my $self = shift;
    
    return unless $$self{_GUI}{treeConnections};
    
    print STDERR "DEBUG: Refreshing tree colors for theme change\n" if $ENV{ASBRU_DEBUG};
    
    # Get current model
    my $modelsort = $$self{_GUI}{treeConnections}->get_model();
    return unless $modelsort;
    my $model = $modelsort->get_model();
    return unless $model;
    
    # Traverse all tree nodes and update their text
    $model->foreach(sub {
        my ($store, $path, $iter) = @_;
        my $uuid = $store->get_value($iter, 2);
        return 0 unless defined $uuid && $uuid ne '';
        
        # Rebuild node name with current theme colors
        my $gui_name = $self->__treeBuildNodeName($uuid);
        $store->set($iter, 1, $gui_name);
        
        return 0; # continue traversal
    });
    
    print STDERR "DEBUG: Tree colors refreshed\n" if $ENV{ASBRU_DEBUG};
}

# Apply a system icon theme at runtime (used by preferences preview)
sub _apply_system_icon_theme {
    my ($self, $theme) = @_;
    return unless defined $theme && length $theme;
    return 1 if ($$self{_SYSTEM_THEME_SET} && $$self{_CURRENT_SYSTEM_ICON_THEME} && $$self{_CURRENT_SYSTEM_ICON_THEME} eq $theme);
    my $now = time;
    if (defined $$self{_CURRENT_SYSTEM_ICON_THEME} && $$self{_CURRENT_SYSTEM_ICON_THEME} eq $theme && defined $$self{_LAST_SYSTEM_ICON_THEME_APPLY} && ($now - $$self{_LAST_SYSTEM_ICON_THEME_APPLY}) < 1) {
        return 1; # throttle duplicate rapid apply
    }
    eval { require PACIcons; PACIcons::clear_cache(); };
    my $ok = 0;
    eval {
        my $settings = Gtk3::Settings->get_default();
        if ($settings) {
            $settings->set_property('gtk-icon-theme-name', $theme);
            $ok = 1;
        }
        1;
    } or do { };
    unless ($ok) {
        print STDERR "WARN: Failed to apply system icon theme '$theme' via settings\n" if $ENV{ASBRU_DEBUG};
        return 0;
    }
    $$self{_CURRENT_SYSTEM_ICON_THEME} = $theme; $$self{_SYSTEM_THEME_SET}=1;
    $$self{_LAST_SYSTEM_ICON_THEME_APPLY} = $now;
    eval { Gtk3::IconTheme::get_default()->rescan_if_needed(); };
    print STDERR "INFO: Applied system icon theme '$theme'\n" if $ENV{ASBRU_DEBUG};
    $self->_refresh_all_icons();
    return 1;
}

# Load the gradient banner provider once, for every theme mode.
sub _ensure_banner_css {
    my $self = shift;
    return 1 if $$self{_BANNER_CSS_PROVIDER};
    my $path = "$RES_DIR/themes/banner.css";
    return 0 unless -f $path;
    my $provider = Gtk3::CssProvider->new();
    eval { $provider->load_from_path($path); } or return 0;
    eval {
        my $screen = Gtk3::Gdk::Screen::get_default();
        if ($screen) {
            Gtk3::StyleContext::add_provider_for_screen($screen, $provider, 605);
            $$self{_BANNER_CSS_PROVIDER} = $provider;
        }
        1;
    } or do { return 0; };
    return 1;
}

# Single follow-system theme resolver, shared by the startup branches
# ('default', 'system', no theme configured) and by
# _apply_internal_theme('default').  Keeping one implementation means the
# window palette (gtk-application-prefer-dark-theme), the tree (CSS
# provider) and the icons all follow the same decision.
#
# Order matters:
#   1. apply the system gtk-theme name (when GTK_THEME is unset) so the
#      detection below sees the theme that will actually be used;
#   2. detect and decide via PACCompat::tree_dark_decision with
#      dark_capable - dark only when the active GTK theme can actually
#      render dark (ships gtk-dark.css), regardless of what the desktop
#      merely prefers;
#   3. pick the internal icon dir and switch the app CSS off;
#   4. write gtk-application-prefer-dark-theme exactly once.  Callers must
#      set PACCompat's tree theme mode BEFORE calling this, because the
#      property write fires the tree-theme monitoring callback synchronously.
#
# Options: force => 1 forces an icon theme rescan (runtime theme switch).
# ASBRU_FORCE_DARK is deliberately NOT consulted here - it stays a debug
# override for _applyTreeTheme only.
# Returns ($prefer_dark, $THEME_DIR, $theme_info); sets the file-scoped
# $THEME_DIR and $$self{_USE_APP_CSS}.
sub _apply_follow_system_theme {
    my ($self, %opts) = @_;

    # Apply the system GTK theme name when there is no explicit override.
    if (!defined $ENV{GTK_THEME} || $ENV{GTK_THEME} eq '') {
        my ($gtk_sys) = PACUtils::run_cmd({ argv => ['gsettings', 'get', 'org.gnome.desktop.interface', 'gtk-theme'] });
        if (defined $gtk_sys && $gtk_sys ne '') {
            $gtk_sys =~ s/^\s*'//; $gtk_sys =~ s/'\s*$//; # strip quotes
            eval { my $s = Gtk3::Settings::get_default(); $s && $s->set_property('gtk-theme-name', $gtk_sys); 1; } or do { };
            print STDERR "INFO: Applied system GTK theme '$gtk_sys'\n" if $$self{_VERBOSE};
        }
    }

    my ($name, undef, $info) = PACCompat::_detectSystemTheme(1);
    $info = {} unless ref($info) eq 'HASH';
    my $prefer_dark = PACCompat::tree_dark_decision(
        gtk_env      => $ENV{GTK_THEME},
        name         => $name,
        de           => $info->{desktop_environment},
        is_dark      => $info->{is_dark},
        prefer_dark  => $info->{prefer_dark},
        appimage     => $ENV{ASBRU_IS_APPIMAGE},
        dark_capable => $info->{dark_capable},
    );

    # Internal assets follow the resolved palette; skip the app CSS so the
    # system palette applies (same as the old follow-system branches).
    $THEME_DIR = $prefer_dark ? "$RES_DIR/themes/asbru-dark" : "$RES_DIR/themes/default";
    $$self{_USE_APP_CSS} = 0;

    # One single prefer-dark write, after the tree mode is settled.
    eval { my $settings = Gtk3::Settings::get_default(); $settings && $settings->set_property('gtk-application-prefer-dark-theme', $prefer_dark ? 1 : 0); 1; };

    eval { require PACIcons; PACIcons::set_theme_dir($THEME_DIR, force => ($opts{force} // ($ENV{ASBRU_FORCE_ICON_RESCAN} ? 1 : 0))); };

    print STDERR "INFO: Follow-system resolved: theme='$name' dark_capable="
        . ($info->{dark_capable} ? 1 : 0) . " prefer_dark=$prefer_dark\n"
        if $ENV{ASBRU_DEBUG};

    return ($prefer_dark, $THEME_DIR, $info);
}

# Apply internal (bundled) theme at runtime and refresh icons
sub _apply_internal_theme {
    my ($self, $theme) = @_;
    return 0 unless defined $theme && $theme =~ /^(asbru-dark|asbru-color|default)$/;
    my $dir = "$RES_DIR/themes/$theme";
    return 0 unless -d $dir;
    $$self{_CFG}{'defaults'}{'theme'} = $theme;
    delete $$self{_CFG}{'defaults'}{'system icon theme override'}; # clear system override when switching to internal theme

    # Keep PACCompat's tree palette in sync with the internal theme choice
    # (same mapping as the startup theme resolution).  Set this BEFORE any
    # gtk-application-prefer-dark-theme property write: changing that
    # property synchronously fires the tree-theme monitoring callback, which
    # re-applies _applyTreeTheme() and must already see the new mode.
    eval { PACCompat::set_tree_theme_mode($theme eq 'asbru-dark' ? 'dark' : ($theme eq 'asbru-color' ? 'light' : undef)); 1; };

    if ($theme eq 'default') {
        # 'default' means "follow the system palette", exactly like at
        # startup: resolve dark/light through the shared follow-system rule
        # (tree_dark_decision + dark_capable), so window, tree and icons
        # stay consistent even on a dark desktop whose GTK theme cannot
        # render dark.  Clear our own previous override first, otherwise
        # detection would keep reporting dark after switching away from
        # asbru-dark.
        eval { my $s = Gtk3::Settings::get_default(); $s && $s->set_property('gtk-application-prefer-dark-theme', 0); 1; };
        my (undef, $resolved_dir) = _apply_follow_system_theme($self, force => 1);
        $dir = $resolved_dir;
        $$self{_THEME} = $dir;
        _registerPACIcons($dir);
    } else {
        $$self{_THEME} = $dir;
        eval { require PACIcons; PACIcons::set_theme_dir($dir, force => 1); };
        _registerPACIcons($dir);
        # Keep GTK's own palette in sync with the chosen internal theme.
        my $prefer_dark = ($theme eq 'asbru-dark') ? 1 : 0;
        eval { my $settings = Gtk3::Settings::get_default(); $settings && $settings->set_property('gtk-application-prefer-dark-theme', $prefer_dark); 1; };
    }

    my $screen = eval { Gtk3::Gdk::Screen::get_default() };
    # Remove the previously applied theme provider before installing a new one.
    if ($screen && $$self{_THEME_CSS_PROVIDER}) {
        eval { Gtk3::StyleContext::remove_provider_for_screen($screen, $$self{_THEME_CSS_PROVIDER}); };
        delete $$self{_THEME_CSS_PROVIDER};
    }

    # 'default' means "follow the system palette", exactly like at startup;
    # do not force the light stylesheet over a dark desktop.
    $$self{_USE_APP_CSS} = ($theme eq 'default') ? 0 : 1;
    if ($$self{_USE_APP_CSS} && -f "$dir/asbru.css") {
        my $css_provider = Gtk3::CssProvider->new();
        eval { $css_provider->load_from_path("$dir/asbru.css"); };
        unless ($@) {
            eval {
                if ($screen) {
                    Gtk3::StyleContext::add_provider_for_screen($screen, $css_provider, 600);
                    $$self{_THEME_CSS_PROVIDER} = $css_provider;
                } else {
                    my $dummy = Gtk3::Window->new();
                    $dummy->get_style_context->add_provider($css_provider, 600);
                }
                1;
            } or do { };
            print STDERR "INFO: Reloaded CSS for theme '$theme'\n" if $ENV{ASBRU_DEBUG};
        }
    }

    # Keep the gradient banner no matter which theme was selected.
    $self->_ensure_banner_css();

    eval { $self->_refresh_all_icons(); };
    eval { $self->_refresh_tree_colors(); };
    # Re-apply the tree palette explicitly: writing the same prefer-dark
    # value does not always emit a notify, so the monitor callback may not
    # have fired; the tree must end up in the resolved palette either way.
    eval { PACCompat::applyTreeThemeToRegisteredWidgets(); };
    print STDERR "INFO: Applied internal icon theme '$theme'\n" if $ENV{ASBRU_DEBUG};
    return 1;
}

sub _updateGUIFavourites {
    my $self = shift;

    my @sel_uuids = $$self{_GUI}{treeFavourites}->_getSelectedUUIDs();
    my $total = scalar(@sel_uuids);
    my $uuid = $sel_uuids[0];

    $self->_clearLeftMenuTabLabels();
    if ($$self{_CFG}{defaults}{'show tree titles'}) {
        $$self{_GUI}{nbFavTabLabel}->set_text(_t(' Favourites'));
    }

    $$self{_GUI}{connSearch}->set_sensitive(0);
    $$self{_GUI}{groupAddBtn}->set_sensitive(0);
    $$self{_GUI}{connAddBtn}->set_sensitive(0);
    $$self{_GUI}{connEditBtn}->set_sensitive($total >= 1 && $uuid ne '__PAC__ROOT__');
    $$self{_GUI}{nodeRenBtn}->set_sensitive(0);
    $$self{_GUI}{nodeDelBtn}->set_sensitive(0);
    $$self{_GUI}{connExecBtn}->set_sensitive($total >= 1 && $uuid ne '__PAC__ROOT__');
    $$self{_GUI}{descView}->set_sensitive(0);
    $$self{_GUI}{frameStatistics}->set_sensitive(0);
    $$self{_GUI}{frameScreenshots}->set_sensitive(0);
    $$self{_GUI}{connFavourite}->set_sensitive(1 && $uuid ne '__PAC__ROOT__');
    $$self{_NO_PROPAGATE_FAV_TOGGLE} = 1;
    $$self{_GUI}{connFavourite}->set_active($uuid ne '__PAC__ROOT__');
    $$self{_GUI}{connFavourite}->set_image(PACIcons::icon_image('favourite_on','asbru-favourite-on'));
    $$self{_NO_PROPAGATE_FAV_TOGGLE} = 0;

    if ($total == 1) {
        $self->_updateGUIWithUUID($sel_uuids[0]);
    }

    return 1;
}

sub _updateGUIHistory {
    my $self = shift;

    my @sel_uuids = $$self{_GUI}{treeHistory}->_getSelectedUUIDs();
    my $total = scalar(@sel_uuids);
    my $uuid = $sel_uuids[0];

    $self->_clearLeftMenuTabLabels();
    if ($$self{_CFG}{defaults}{'show tree titles'}) {
        $$self{_GUI}{nbHistTabLabel}->set_text(_t(' History'));
    }
    $$self{_GUI}{connSearch}->set_sensitive(0);
    $$self{_GUI}{groupAddBtn}->set_sensitive(0);
    $$self{_GUI}{connAddBtn}->set_sensitive(0);
    $$self{_GUI}{connEditBtn}->set_sensitive($total >= 1 && $uuid ne '__PAC__ROOT__' && $uuid ne '__PAC_SHELL__');
    $$self{_GUI}{nodeRenBtn}->set_sensitive(0);
    $$self{_GUI}{nodeDelBtn}->set_sensitive(0);
    $$self{_GUI}{connExecBtn}->set_sensitive($total >= 1 && $uuid ne '__PAC__ROOT__');
    $$self{_GUI}{descView}->set_sensitive(0);
    $$self{_GUI}{frameStatistics}->set_sensitive(0);
    $$self{_GUI}{frameScreenshots}->set_sensitive(0);
    $$self{_GUI}{connFavourite}->set_sensitive(0);
    $$self{_NO_PROPAGATE_FAV_TOGGLE} = 1;
    $$self{_GUI}{connFavourite}->set_active($$self{_CFG}{'environments'}{$uuid}{'favourite'});
    $$self{_GUI}{connFavourite}->set_image(PACIcons::icon_image($$self{_CFG}{'environments'}{$uuid}{'favourite'} ? 'favourite_on' : 'favourite_off', $$self{_CFG}{'environments'}{$uuid}{'favourite'} ? 'asbru-favourite-on' : 'asbru-favourite-off'));
    $$self{_NO_PROPAGATE_FAV_TOGGLE} = 0;

    $self->_updateGUIWithUUID($sel_uuids[0]) if $total == 1;

    return 1;
}

sub _updateGUIClusters {
    my $self = shift;

    my @sel_uuids = $$self{_GUI}{treeClusters}->_getSelectedNames();
    my $total = scalar(@sel_uuids);
    my $uuid = $sel_uuids[0];

    $self->_clearLeftMenuTabLabels();
    if ($$self{_CFG}{defaults}{'show tree titles'}) {
        $$self{_GUI}{nbCluTabLabel}->set_text(_t(' Clusters'));
    }
    $$self{_GUI}{connSearch}->set_sensitive(0);
    $$self{_GUI}{groupAddBtn}->set_sensitive(0);
    $$self{_GUI}{connAddBtn}->set_sensitive(0);
    $$self{_GUI}{connEditBtn}->set_sensitive(0);
    $$self{_GUI}{nodeRenBtn}->set_sensitive(0);
    $$self{_GUI}{nodeDelBtn}->set_sensitive(0);
    $$self{_GUI}{connExecBtn}->set_sensitive($total == 1);
    $$self{_GUI}{descView}->set_sensitive(0);
    $$self{_GUI}{frameStatistics}->set_sensitive(0);
    $$self{_GUI}{frameScreenshots}->set_sensitive(0);
    $$self{_GUI}{connFavourite}->set_sensitive(0);
    $$self{_NO_PROPAGATE_FAV_TOGGLE} = 1;
    $$self{_GUI}{connFavourite}->set_active(0);
    $$self{_NO_PROPAGATE_FAV_TOGGLE} = 0;

    $self->_updateGUIWithUUID('__PAC__ROOT__');

    return 1;
}

sub _updateClustersList {
    my $self = shift;

    @{ $$self{_GUI}{treeClusters}{data} } = ();
    foreach my $ac (sort { $a cmp $b } keys %{ $$self{_CFG}{defaults}{'auto cluster'} }) {
        push(@{ $$self{_GUI}{treeClusters}{data} }, ({ value => [ $AUTOCLUSTERICON, $ac ]}));
    }
    foreach my $cluster (sort { $a cmp $b } keys %{ $$self{_CLUSTER}->getCFGClusters() }) {
        push(@{ $$self{_GUI}{treeClusters}{data} }, ({ value => [ $CLUSTERICON, $cluster ]}));
    }

    return 1;
}

sub _updateFavouritesList {
    my $self = shift;
    my ($name);

    @{ $$self{_GUI}{treeFavourites}{data} } = ();
    foreach my $uuid (keys %{ $$self{_CFG}{'environments'} }) {
        if (!$$self{_CFG}{'environments'}{$uuid}{'favourite'}) {
            next;
        }
        my $icon = $$self{_METHODS}{ $$self{_CFG}{'environments'}{$uuid}{'method'} }{'icon'};
        my $group = $$self{_CFG}{'environments'}{$uuid}{'parent'};
        my $group_name = $group ? ($$self{_CFG}{'environments'}{$group}{'name'} // '') : '';
        if ($group && $group_name ne '') {
            $name = __($$self{_CFG}{'environments'}{$uuid}{'name'});
            $group = __("$group_name : ");
            $name = "$group$name";
        } else {
            $name = __($$self{_CFG}{'environments'}{$uuid}{'name'} // '');
        }
        push(@{ $$self{_GUI}{treeFavourites}{data} }, ({ value => [ $icon, $name, $uuid ] }));
    }

    $self->_updateGUIFavourites();

    return 1;
}

sub _delNodes {
    my $self = shift;
    my @uuids = @_;

    foreach my $uuid (@uuids) {
        if (!defined $$self{_CFG}{'environments'}{$uuid}) {
            next;
        }

        # Delete every possible "sweet child of mine"
        $$self{_CFG}{'environments'}{$uuid}{'_is_group'} and $self->_delNodes($_) foreach (keys %{ $$self{_CFG}{'environments'}{$uuid}{'children'} });

        # Delete me from my parent's children list
        my $parent_uuid = $$self{_CFG}{'environments'}{$uuid}{'parent'};
        if (!((defined $parent_uuid) && (defined $$self{_CFG}{'environments'}{$parent_uuid}))) {
            next;
        }
        if (defined $$self{_CFG}{'environments'}{$parent_uuid}{'children'}{$uuid}) {
            delete $$self{_CFG}{'environments'}{$parent_uuid}{'children'}{$uuid};
        }

        # Delete me from the configuration
        delete $$self{_CFG}{'environments'}{$uuid};
    }

    return 1;
}

sub _showConnectionsList {
    my $self = shift;
    my $force = shift // 1;

    if ($force) {
        # Force hidden state so that the show operation is properly handled
        # (otherwise the window may remain in the 'scratchpad' / 'withdrawn' state, as with i3wm)
        $$self{_GUI}{main}->hide();
        $$self{_GUI}{main}->show();
    }

    # Ensure compact panel is shown (could still be hidden if started iconified)
    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        $$self{_GUI}{vboxCommandPanel}->show_all();
        $$self{_GUI}{hpane}->show();
    }

    # The first first display when started iconified must be a show_all
    if ($$self{_CMDLINETRAY} == 1) {
        $$self{_GUI}{main}->show_all();
        $$self{_CMDLINETRAY} = 2;
        $self->_applyPanePosition();
        Glib::Idle->add(sub { $self->_applyPanePosition(); return 0; });
        Glib::Timeout->add(500, sub { $self->_applyPanePosition(); return 0; });
    }


    # Do show the main window
    $$self{_GUI}{main}->present();

    if ($force) {
        $$self{_GUI}{main}->move($$self{_GUI}{posx} // 0, $$self{_GUI}{posy} // 0);
    }
}

sub _hideConnectionsList {
    my $self = shift;

    if ($$self{_GUI}{main}->get_visible()) {
        my ($x, $y) = $$self{_GUI}{main}->get_position();
        if ($x > 0 || $y > 0) {
            ($$self{_GUI}{posx}, $$self{_GUI}{posy}) = ($x, $y);
        }
    }

    $$self{_GUI}{main}->hide();
}

sub _toggleConnectionsList {
    my $self = shift;
    $$self{_GUI}{showConnBtn}->set_active(!$$self{_GUI}{showConnBtn}->get_active());
}

sub _doToggleDisplayConnectionsList {
    my $self = shift;

    if ($$self{_CFG}{'defaults'}{'layout'} eq 'Compact') {
        if ($$self{_GUI}{showConnBtn}->get_active()) {
            $PACMain::FUNCS{_MAIN}->_showConnectionsList();
        } else {
            $PACMain::FUNCS{_MAIN}->_hideConnectionsList();
        }
    } else {
        if ($$self{_GUI}{showConnBtn}->get_active()) {
            $$self{_GUI}{vboxCommandPanel}->show();
        } else {
            $$self{_GUI}{vboxCommandPanel}->hide();
        }
        if ($$self{_GUI}{showConnBtn}->get_active()) {
            # Remeber that no VTE has te focus anymore
            $$self{_HAS_FOCUS} = '';
            # Get the currently displayed tray and move keyboard focus to it
            my $tree = $self->_getCurrentTree();
            if ($tree) {
                $tree->grab_focus();
            }
        } else {
            # Look for the current tab page and move keyboard focus to it
            my $pnum = $$self{_GUI}{nb}->get_current_page();
            $self->_doFocusPage($pnum);
        }
    }
}

sub _copyNodes {
    my $self = shift;
    my $cut = shift // '0';
    my $parent = shift // '__PAC__COPY__';
    my $sel_uuids = shift // [ $$self{_GUI}{treeConnections}->_getSelectedUUIDs() ];

    $LAST_COPIED_NODES = [@{ $sel_uuids }];
    # Empty the copy-vault
    $$self{_COPY}{'data'} = {};
    $$self{_COPY}{'cut'} = $cut;

    my $total = scalar(@{ $sel_uuids });
    if (!$total || ($$sel_uuids[0] eq '__PAC__ROOT__')) {
        return 1;
    }
    foreach my $sel (@{ $sel_uuids }) {
        $self->__dupNodes($parent, $sel, $$self{_COPY}{'data'}, $cut);
    }

    return 1;
}

sub _cutNodes {
    my $self = shift;

    my @sel_uuids = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();
    my $total = scalar(@sel_uuids);

    if (!$total) {
        print("ERROR: Nothing to cut\n");
        return 1;
    }
    if ($sel_uuids[0] eq '__PAC__ROOT__') {
        print("ERROR: Cannot cut the root node\n");
        return 1;
    }
    if ($self->_hasProtectedChildren(\@sel_uuids)) {
        return _wMessage($$self{_GUI}{main}, _t("Cannot cut selection.\n\nThere are <b>protected</b> nodes selected."));
    }

    # Check that the cut node is not protected
    if ($$self{_CFG}{'environments'}{$sel_uuids[0]}{'_is_group'} && $$self{_CFG}{'environments'}{$sel_uuids[0]}{'_protected'}) {
        print("ERROR: Cannot cut a protected folder [$$self{_CFG}{'environments'}{$sel_uuids[0]}{name}]\n");
        return _wMessage($$self{_GUI}{main}, sprintf(_t("Cannot cut a protected folder:\n\n\t<b>%s</b>"), $$self{_CFG}{'environments'}{$sel_uuids[0]}{name}));
    }

    # Check that parent node is not protected
    foreach my $uuid (@sel_uuids) {
        my $parent =  $$self{_CFG}{'environments'}{$uuid}{'parent'};
        if ($$self{_CFG}{'environments'}{$parent}{'_is_group'} && $$self{_CFG}{'environments'}{$parent}{'_protected'}) {
            print("ERROR: Cannot cut from a protected folder [$$self{_CFG}{'environments'}{$parent}{name}]\n");
            return _wMessage($$self{_GUI}{main}, sprintf(_t("Cannot cut from a protected folder:\n\n\t<b>%s</b>"), $$self{_CFG}{'environments'}{$parent}{name}));
        }
    }

    # Copy the selected nodes
    $self->_copyNodes('cut', '__PAC__COPY__', \@sel_uuids);
    if (! scalar(keys %{ $$self{_COPY}{'data'} })) {
        print("ERROR: Failed to copy-cut selected data\n");
        return 1;
    }

    # Delete selected nodes from treeConnections
    foreach my $uuid (@sel_uuids) {
        $$self{_GUI}{treeConnections}->_delNode($uuid);
    }

    # Delete selected nodes from the configuration
    $self->_delNodes(@sel_uuids);

    $self->_setCFGChanged(1);
    return 1;
};

sub _pasteNodes {
    my $self = shift;
    my $parent = shift // '__PAC__COPY__';
    my $uuid = shift;
    my $first = shift // 1;

    if (!scalar(keys %{ $$self{_COPY}{'data'} })) {
        print("ERROR: No data to copy...\n");
        return 1;
    }
    if (!$$self{_CFG}{'environments'}{$parent}{'_is_group'} && $parent ne '__PAC__ROOT__') {
        print("ERROR: Cannot paste outside of root parent\n");
        return 1;
    }

    if ($$self{_CFG}{'environments'}{$parent}{'_is_group'} && $$self{_CFG}{'environments'}{$parent}{'_protected'}) {
        print("ERROR: Cannot paste into a protected folder [$$self{_CFG}{'environments'}{$parent}{name}]\n");
        return _wMessage($$self{_GUI}{main}, sprintf(_t("Cannot paste into a protected folder:\n\n\t<b>%s</b>"), $$self{_CFG}{'environments'}{$parent}{name}));
    }

    if ($parent ne $$self{_COPY}{'data'}{$uuid}{'original_parent'}) {
        # If paste is under different parent, remove copy message, it is not necessary
        $$self{_COPY}{'data'}{$uuid}{'name'} =~ s/ - copy//;
        # F2: keep the title in sync with the de-suffixed name
        $$self{_COPY}{'data'}{$uuid}{'title'} =~ s/ - copy//
            if defined $$self{_COPY}{'data'}{$uuid}{'title'};
    }
    # Remove original_parent value is not part of the configuration standard
    delete $$self{_COPY}{'data'}{$uuid}{'original_parent'};

    # Add new node to configuration
    $$self{_CFG}{'environments'}{$uuid} = $$self{_COPY}{'data'}{$uuid};
    $$self{_CFG}{'environments'}{$uuid}{'parent'} = $parent;
    $$self{_CFG}{'environments'}{$parent}{'children'}{$uuid} = 1;
    # DevNote: a pasted folder cannot be protected otherwise recursiveness will likely fail
    $$self{_CFG}{'environments'}{$uuid}{'_protected'} = $$self{_CFG}{'environments'}{$uuid}{'_protected'} && !$$self{_CFG}{'environments'}{$uuid}{'_is_group'};

    # Add new node to Connections Tree
    $$self{_GUI}{treeConnections}->_addNode(
        $$self{_CFG}{'environments'}{$uuid}{'parent'},       # Parent UUID
        $uuid,                                               # UUID
        $self->__treeBuildNodeName($uuid),                   # Name
        ! $$self{_CFG}{'environments'}{$uuid}{'_is_group'} ? # Icon
            $$self{_METHODS}{ $$self{_CFG}{'environments'}{$uuid}{'method'} }{'icon'} :
            $GROUPICONCLOSED);

    # Repeat procedure for every 1st level child
    foreach my $child (keys %{ $$self{_COPY}{'data'}{$uuid}{'children'} }) {
        $self->_pasteNodes($uuid, $child, 0);
        delete $$self{_COPY}{'data'}{$uuid};
    }

    if ($first) {
        $FUNCS{_TRAY}->set_tray_menu();
    }

    $self->_setCFGChanged(1);
    return 1;
};

sub __dupNodes {
    my $self = shift;
    my $parent = shift;
    my $uuid = shift;
    my $cfg = shift;
    my $cut = shift // '0';

    # Generate a new UUID for the copied element
    my $new_uuid = Data::UUID->new();
    my $new_txt_uuid = lc($new_uuid->create_str());
    undef $new_uuid;

    # Clone the node with the NEW UUID
    $$cfg{$new_txt_uuid} = dclone($$self{_CFG}{'environments'}{$uuid});
    # Save original parent node for reference on paste
    $$cfg{$new_txt_uuid}{'original_parent'} = $$cfg{$new_txt_uuid}{'parent'};
    $$cfg{$new_txt_uuid}{'parent'} = $parent;
    if (!$cut) {
        # If action is not a cut, add 'copy' to the name, so it is different from previous node
        $$cfg{$new_txt_uuid}{'name'} = "$$self{_CFG}{'environments'}{$uuid}{'name'} - copy";
        # F2: the copy's title follows its name - a legacy divergent title
        # gets the suffix too, a missing/empty one falls back to the name.
        # Groups carry a name only (F2 invariant), so they get no title.
        if (!$$self{_CFG}{'environments'}{$uuid}{'_is_group'}) {
            my $src_title = $$self{_CFG}{'environments'}{$uuid}{'title'};
            $$cfg{$new_txt_uuid}{'title'} = (defined $src_title && $src_title ne '')
                ? "$src_title - copy"
                : $$cfg{$new_txt_uuid}{'name'};
        }
    }
    $$cfg{$parent}{'children'}{$new_txt_uuid} = 1;
    $$cfg{$new_txt_uuid}{'cluster'} = [];
    $$cfg{$new_txt_uuid}{'_protected'} = 0;

    # Delete screenshots and statistics on duplicated node
    $$cfg{$new_txt_uuid}{'screenshots'} = ();
    delete $FUNCS{_STATS}{statistics}{$new_txt_uuid};

    delete $$cfg{$parent}{'children'}{$uuid};

    # Repeat procedure for every 1st level child
    foreach my $child ($$self{_GUI}{treeConnections}->_getChildren($uuid, 'all', 0)) {
        $self->__dupNodes($new_txt_uuid, $child, $cfg, $cut);
    }

    return $cfg;
}

sub _cloneNodes {
    my $self = shift;
    my @sel = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();
    if (scalar(@sel) != 1) {
        # We can only clone a single selection
        return;
    }

    # The parent node
    my $parent_uuid = $$self{_CFG}{'environments'}{$sel[0]}{'parent'};

    # Prevent cloning into a protected folder
    if (!defined($parent_uuid) || $$self{_CFG}{'environments'}{$parent_uuid}{_protected}) {
        print("ERROR: " . (defined($parent_uuid) ? "Cannot duplicate into a protected folder [$$self{_CFG}{'environments'}{$parent_uuid}{name}]\n" : "Cannot duplicate the root folder.\n"));
        return _wMessage($$self{_GUI}{main}, (defined($parent_uuid) ? sprintf(_t("Cannot duplicate into a protected folder:\n\n\t<b>%s</b>"), $$self{_CFG}{'environments'}{$parent_uuid}{name}) : _t('Cannot duplicate the root folder.')));
    }

    # Actually perform cloning
    $self->_copyNodes();
    foreach my $child (keys %{ $$self{_COPY}{'data'}{'__PAC__COPY__'}{'children'} }) {
        $self->_pasteNodes($parent_uuid, $child);
    };
    $$self{_COPY}{'data'} = {};
}

sub __exportNodes {
    my $self = shift;
    my $sel = shift // [ $$self{_GUI}{treeConnections}->_getSelectedUUIDs() ];

    my ($list, $all, $cipher) = $self->_bulkEdit(sprintf(_t('%s (v%s) Choose fields to skip during Export phase'), $APPNAME, $APPVERSION), _t("Please, <b>check</b> the fields to be changed during the Export phase\nand put a new (may be empty) value for them.\n<b>Unchecked</b> elements will be exported with their original values."), 0, 'ask for cipher');

    if (!defined $list) {
        return 0;
    }

    my $choose = Gtk3::FileChooserDialog->new(
        sprintf(_t('%s (v%s) Choose file to Export'), $APPNAME, $APPVERSION),
        $$self{_WINDOWCONFIG},
        'GTK_FILE_CHOOSER_ACTION_SAVE',
        _t('Export') , 'GTK_RESPONSE_ACCEPT',
        _t('Cancel') , 'GTK_RESPONSE_CANCEL',
    );
    $choose->set_do_overwrite_confirmation(1);
    $choose->set_current_folder($ENV{'HOME'} // '/tmp');
    $choose->set_current_name("asbru_export.yml");

    my $out = $choose->run();
    my $file = $choose->get_filename();
    $file =~ /^(.+)\.yml$/ or $file .= '.yml';
    $choose->destroy();

    if ($out ne 'accept') {
        return 1;
    }

    my $w = _wMessage($$self{_WINDOWCONFIG}, sprintf(_t('Please, wait while file <b>%s</b> is being exported...'), __($file)), 0);
    Gtk3::main_iteration() while Gtk3::events_pending();

    # Copy-first export (crypt review #2, MAJOR): _copyNodes() dclone()s the
    # selected nodes and their descendants into the copy vault.  Every
    # transformation below runs on that private copy only - the live config is
    # never mutated - so any failure (bad regexp in the bulk list, cipher
    # error, YAML error) leaves the live configuration exactly as the user
    # left it: secrets still ciphertext with their _crypt markers.  No
    # backup/restore round-trip is needed anymore.
    # Export outcome: $ex_ok = the file was written, $ex_err = its error text
    # ($! or an exception message), $ex_cipher_ok = 0 means at least one
    # secret field failed to encrypt and the export must be cancelled.
    # Building the copy is part of the same eval: an exception there
    # (_copyNodes()/dclone() dying) must not leave the wait window hanging.
    my $ex_ok        = 0;
    my $ex_err       = '';
    my $ex_cipher_ok = 1;
    my $cfg;
    eval {
        $self->_copyNodes(0, '__PAC__EXPORTED__', $sel);
        $cfg = dclone($$self{_COPY}{'data'});
        delete $$self{_COPY}{'data'}{'children'};
        # Lazy-crypt: the copy carries the in-memory _crypt markers (dclone
        # moves them with the records).  When the cipher box is unchecked - or
        # when the bulk list touches secret fields and _substCFG() needs
        # plaintext on both sides - decrypt the copied nodes first, so the
        # substitutions work and, with the box unchecked, the file holds
        # plaintext (legacy parity).  The live config keeps its lazy state.
        if ((!$cipher) || _bulkListTouchesSecrets($list)) {
            my $flat = { environments => $cfg };
            foreach my $uuid (grep { $_ ne '__PAC__EXPORTED__' } keys %$cfg) {
                PACCryptStore::decrypt_env($flat, $uuid);
            }
        }

        # Apply the bulk changes to the copy (never to the live config).
        foreach my $uuid (grep { $_ ne '__PAC__EXPORTED__' } keys %$cfg) {
            _substCFG($cfg->{$uuid}, $list);
        }

        if ($cipher) {
            # _cipherCFG() encrypts the pending secrets of the copy and
            # strips the _crypt markers; it returns 0 when any field failed
            # to encrypt (crypt review #1 mechanics).  Fail closed: a file
            # mixing ciphertext with plaintext secrets is never written.
            $ex_cipher_ok = _cipherCFG({ environments => $cfg });
        } else {
            # Plaintext export by user choice: no _crypt marker may reach the
            # file either (decrypt_env() already removed the markers it
            # cleared; strip() catches any left behind).
            PACCryptStore::strip($cfg);
        }

        if ($ex_cipher_ok) {
            require YAML;
            $ex_ok  = YAML::DumpFile($file, $cfg) ? 1 : 0;
            $ex_err = "$!" unless $ex_ok;
        }
        1;
    } or do {
        $ex_err = "$@" unless length $ex_err;
        print STDERR "ERROR: export failed: $@\n";
    };

    # Guaranteed cleanup (crypt review #2): the wait window is destroyed on
    # every exit path, including an exception from any transformation above.
    $w->destroy();

    unless ($ex_cipher_ok) {
        print STDERR 'ERROR: export cancelled - '
            . PACCryptStore::cipher_error_count()
            . " secret field(s) could not be encrypted\n";
        _wMessage($$self{_WINDOWCONFIG},
            _t('ERROR: Could not encrypt all secrets - nothing has been exported. Please try again.'));
        return 0;
    }

    if ($ex_ok) {
        _wMessage($$self{_WINDOWCONFIG}, sprintf(_t("Connection(s) succesfully exported to:\n\n%s"), __($file)));
    } else {
        # $file and $ex_err may carry user data (e.g. a bad regexp from the
        # bulk list): _wMessage() renders markup, so the dynamic parts are
        # escaped with __() as elsewhere (AGENTS.md markup rule).
        _wMessage($$self{_WINDOWCONFIG}, sprintf(_t("ERROR: Could not export connection(s) to file <b>%s</b>:\n\n%s"), __($file), __($ex_err)));
    }

    return 1;
}

sub __importNodes {
    my $self = shift;
    # F7: the unified import wizard calls this with an explicit
    # ($file, $parent_uuid) pair, so neither the chooser nor the tree
    # selection is needed.  The no-argument form stays as a backward-
    # compatible fallback (owner decision OQ-8 variant A): selection +
    # chooser below.  The FULL-confirm/restart and partial-paste branches
    # after validation are untouched.
    my $file            = shift;
    my $parent_override = shift;

    my @sel = $$self{_GUI}{treeConnections}->_getSelectedUUIDs();

    my $parent_uuid = $parent_override // $sel[0];
    # (The old $parent_name read here was dead code and autovivified a
    # junk environments{''} record when the tree selection was empty -
    # e.g. import launched from the preferences footer.)

    if (!defined $file) {
        my $choose = Gtk3::FileChooserDialog->new(
            sprintf(_t('%s (v%s) Choose a YAML file to Import'), $APPNAME, $APPVERSION),
            $$self{_WINDOWCONFIG},
            'GTK_FILE_CHOOSER_ACTION_OPEN',
            _t('Import') , 'GTK_RESPONSE_ACCEPT',
            _t('Cancel') , 'GTK_RESPONSE_CANCEL',
        );
        $choose->set_do_overwrite_confirmation(1);
        $choose->set_current_folder($ENV{'HOME'} // '/tmp');
        # B3 lesson: GTK globs are case-sensitive on Linux, so every
        # extension needs its upper-case variant too (plus the .yaml
        # spelling the wizard accepts).
        my $filter = Gtk3::FileFilter->new();
        $filter->set_name('YAML Files');
        $filter->add_pattern('*.yml');
        $filter->add_pattern('*.YML');
        $filter->add_pattern('*.yaml');
        $filter->add_pattern('*.YAML');
        $choose->add_filter($filter);

        my $out = $choose->run();
        $file = $choose->get_filename();
        $choose->destroy();
        if ($out ne 'accept') {
            return 1;
        }
    }

    # Case-insensitive extension check (F7): .yml/.yaml in any case, matching
    # the wizard's plan_import_source.  The wizard pre-validates its file, so
    # this guard only catches sources that changed in the meantime.
    if (!-f $file || $file !~ /\.ya?ml\z/io) {
        return 1;
    }

    my $w = _wMessage($$self{_GUI}{main}, sprintf(_t('Please, wait while file <b>%s</b> is being imported...'), $file), 0);
    Gtk3::main_iteration() while Gtk3::events_pending();

    require YAML;
    Gtk3::main_iteration() while Gtk3::events_pending();
    eval { $$self{_COPY}{'data'} = YAML::LoadFile($file); };
    if ($@) {
        $w->destroy();
        _wMessage($$self{_WINDOWCONFIG}, sprintf(_t("ERROR: Could not import connection from file <b>%s</b>:\n\n%s"), $file, $@));
        return 1;
    }

    Gtk3::main_iteration() while Gtk3::events_pending();

    # Full export file? (including config!)
    if (defined $$self{_COPY}{'data'}{'__PAC__EXPORTED__FULL__'}) {
        if (! _wConfirm($$self{_GUI}{main}, _t("Selected config file is a <b>FULL</b> backup.\nImporting it will result in all current data being <b>substituted</b> by the new one.\n<b>Plus, it REQUIRES restarting the application</b>.\nReplace current configuration?"))) {
            delete $$self{_COPY}{'data'}{'children'};
            $w->destroy();
            return 1;
        }

        Gtk3::main_iteration() while Gtk3::events_pending();
        @{ $$self{_GUI}{treeConnections}{'data'} } = ();
        @{ $$self{_GUI}{treeConnections}{'data'} } = ({
            value => [ $GROUPICON_ROOT, $self->__treeBuildNodeName('__PAC__ROOT__', _t('My Connections')), '__PAC__ROOT__' ],
            children => []
        });
        Gtk3::main_iteration() while Gtk3::events_pending();

        copy($file, $CFG_FILE) and unlink $CFG_FILE_NFREEZE;
        delete $$self{_CFG};
        $self->_readConfiguration(0);
        $self->_loadTreeConfiguration('__PAC__ROOT__');
        delete $$self{_COPY}{'data'};
        $w->destroy();
        $self->_setCFGChanged(1);
        delete $$self{_CFG}{'__PAC__EXPORTED__'};
        delete $$self{_CFG}{'__PAC__EXPORTED__FULL__'};
        _wMessage($$self{_WINDOWCONFIG}, sprintf(_t("File <b>%s</b> succesfully imported.\n now <b>restarting</b>!"), $file), 0);
        sleep 1;
        Gtk3::main_iteration() while Gtk3::events_pending();
        sleep 1;
        Gtk3::main_iteration() while Gtk3::events_pending();
        sleep 1;
        Gtk3::main_iteration() while Gtk3::events_pending();
        print STDERR "[DEBUG] Restarting using executable '$^X' with arg '$0'";
        exec($^X, $0) or print STDERR "[ERROR] Couldn't exec {$^X} $0: $!";
        exit 1;

    # Bad export file
    } elsif (! defined $$self{_COPY}{'data'}{'__PAC__EXPORTED__'}) {
        delete $$self{_COPY}{'data'}{'children'};
        $w->destroy();
        _wMessage($$self{_WINDOWCONFIG}, sprintf(_t('File <b>%s</b> does not look like a valid exported connection!'), $file));
        return 1;

    # Correct partial export file
    } else {
        my $i = 0;
        foreach my $child (keys %{ $$self{_COPY}{'data'}{'__PAC__EXPORTED__'}{'children'} }) {
            $self->_pasteNodes($parent_uuid, $child);
            ++$i;
        }
        $$self{_COPY}{'data'} = {};
        # Lazy-crypt: the pasted nodes arrive without _crypt markers (the
        # export stripped them); re-mark them from their content so a later
        # save re-encrypts ciphertext instead of double-encrypting it.  No
        # crypto here - the fields stay encrypted until a consumer needs them.
        PACCryptStore::mark_all($$self{_CFG});
        $w->destroy();
        _wMessage($$self{_WINDOWCONFIG}, sprintf(_t("File <b>%s</b> succesfully imported:\n<b>%d</b> element(s) added"), $file, $i));
        delete $$self{_CFG}{'__PAC__EXPORTED__'};
        delete $$self{_CFG}{'__PAC__EXPORTED__FULL__'};
        $self->_setCFGChanged(1);
    }

    $FUNCS{_TRAY}->set_tray_menu();

    return 1;
}

sub _bulkEdit {
    my $self = shift;
    my $title = shift // sprintf(_t('%s (v%s) : Bulk Edit'), $APPNAME, $APPVERSION);
    my $label = shift // _t("Select and change the values you want to modify in the list below.\n<b>Only those checked will be affected.</b>\nFor Regular Expressions, <b>Match pattern</b> will be substituted with <b>New value</b>,\nmuch like Perl's: <b>s/Match pattern/New value/g</b>");
    my $groups = shift // 0;
    my $cipher = shift // 0;
    # F5: offer the 'field = value' condition row.  The export phase passes
    # 0 explicitly - exporting stays unconditional.
    my $condition = shift // 0;
    my %list;
    my %w;

    # Create the 'bulkEdit' dialog window,
    $w{data} = Gtk3::Dialog->new_with_buttons($title, undef, 'modal');
    # Replace deprecated stock buttons with custom buttons + PACIcons
    require PACIcons;
    my $btn_ok = Gtk3::Button->new();
    $btn_ok->set_image(PACIcons::icon_image('ok','gtk-ok'));
    $btn_ok->set_always_show_image(1);
    $btn_ok->set_label(_t('OK'));
    my $btn_cancel = Gtk3::Button->new();
    $btn_cancel->set_image(PACIcons::icon_image('cancel','gtk-cancel'));
    $btn_cancel->set_always_show_image(1);
    $btn_cancel->set_label(_t('Cancel'));
    $w{data}->add_action_widget($btn_cancel, 'cancel');
    $w{data}->add_action_widget($btn_ok, 'ok');

    $w{data}->signal_connect('delete_event' => sub {
        $w{data}->destroy();
        undef %w;
        return 1;
    });

    # and setup some dialog properties.
    $w{data}->set_border_width(5);
    $w{data}->set_position('center');
    $w{data}->set_icon_from_file($APPICON);
    $w{data}->set_resizable(0);
    $btn_ok->set_can_default(1);
    $w{data}->set_default_response('ok');

    $w{gui}{hboxIconLabel} = create_box('horizontal', 5);
    $w{data}->get_content_area->pack_start($w{gui}{hboxIconLabel}, 0, 1, 5);

    require PACIcons; $w{gui}{imgUP} = PACIcons::icon_image('edit','gtk-edit');
    $w{gui}{hboxIconLabel}->pack_start($w{gui}{imgUP}, 0, 1, 0);

    $w{gui}{lblUP} = create_label();
    $w{gui}{lblUP}->set_markup($label);
    $w{gui}{hboxIconLabel}->pack_start($w{gui}{lblUP}, 0, 1, 0);

    $w{data}->get_content_area->pack_start(create_separator(), 0, 1, 0);

    #$w{gui}{frameAffect} = create_frame(' There are GROUP(S) in the selection. Apply to: ');
    $w{gui}{frameAffect} = create_frame();
    my $lblaffect = create_label();
    $lblaffect->set_markup(_t(' There are <b>GROUP(S)</b> in the selection. Apply to: '));
    $w{gui}{frameAffect}->set_label_widget($lblaffect);
    $w{data}->get_content_area->pack_start($w{gui}{frameAffect}, 0, 1, 0);

    $w{gui}{vboxaffect} = create_box('vertical', 0);
    $w{gui}{frameAffect}->add($w{gui}{vboxaffect});

    $w{gui}{rb1level} = Gtk3::RadioButton->new_with_label(_t('level affected'), _t("1st level children"));
    $w{gui}{vboxaffect}->pack_start($w{gui}{rb1level}, 0, 1, 0);
    $w{gui}{rballlevel} = create_radio_button($w{gui}{rb1level}, _t("ALL sub-levels children"));
    $w{gui}{vboxaffect}->pack_start($w{gui}{rballlevel}, 0, 1, 0);

    # Create a vbox for the list os elements to bulk-edit - AI-assisted modernization: Updated for GTK4 compatibility
    $w{gui}{vboxlist} = create_box('vertical', 0);
    $w{data}->get_content_area->pack_start($w{gui}{vboxlist}, 1, 1, 0);

    $w{gui}{framecommon} = create_frame();
    my $lblcom = create_label();
    $lblcom->set_markup(_t(' <b><span foreground="orange">COMMON</span></b> entries: '));
    $w{gui}{framecommon}->set_label_widget($lblcom);
    $w{data}->get_content_area->pack_start($w{gui}{framecommon}, 0, 1, 0);

    $w{gui}{vboxcommon} = create_box('vertical', 0);
    $w{gui}{framecommon}->add($w{gui}{vboxcommon});

    # Build the COMMON elements - AI-assisted modernization: Updated for GTK4 compatibility
    foreach my $key ('title', 'ip', 'port', 'user', 'pass', 'passphrase user', 'passphrase') {
        $w{gui}{"hb$key"} = create_box('horizontal', 0);
        $w{gui}{vboxcommon}->pack_start($w{gui}{"hb$key"}, 0, 1, 0);

        $w{gui}{"cb$key"} = Gtk3::CheckButton->new(sprintf(_t("Set '%s': "), $key));
        $w{gui}{"hb$key"}->pack_start($w{gui}{"cb$key"}, 0, 1, 0);
        $w{gui}{"cb$key"}->set('can_focus', 0);

        $w{gui}{"hboxre$key"} = create_box('horizontal', 0);
        $w{gui}{"hb$key"}->pack_start($w{gui}{"hboxre$key"}, 1, 1, 0);

        $w{gui}{"hboxre$key"}->pack_start(create_label(_t('change ')), 0, 1, 0);

        $w{gui}{"entryWhat$key"} = create_entry();
        $w{gui}{"hboxre$key"}->pack_start($w{gui}{"entryWhat$key"}, 1, 1, 0);
        $w{gui}{"entryWhat$key"}->set_activates_default(1);
        $w{gui}{"entryWhat$key"}->hide();

        $w{gui}{"hboxre$key"}->pack_start(create_label(_t(' with ')), 0, 1, 0);

        $w{gui}{"entry$key"} = create_entry();
        $w{gui}{"hb$key"}->pack_start($w{gui}{"entry$key"}, 1, 1, 0);
        $w{gui}{"entry$key"}->set_activates_default(1);

        $w{gui}{"cbRE$key"} = create_check_button(_t('RegExp'));
        $w{gui}{"hb$key"}->pack_start($w{gui}{"cbRE$key"}, 0, 1, 0);
        $w{gui}{"cbRE$key"}->set('can_focus', 0);
        $w{gui}{"cbRE$key"}->set_active(1);

    $w{gui}{"image$key"} = PACIcons::icon_image('edit','document-edit');
        $w{gui}{"hb$key"}->pack_start($w{gui}{"image$key"}, 0, 1, 0);

        # And setup some signals
        $w{gui}{"entry$key"}->signal_connect('changed', sub { $w{gui}{"cb$key"}->set_active($w{gui}{"entry$key"}->get_chars(0, -1) ne ''); });
    $w{gui}{"cb$key"}->signal_connect('toggled', sub { require PACIcons; my $img = PACIcons::icon_image(($w{gui}{"cb$key"}->get_active() ? 'ok' : 'edit'), ($w{gui}{"cb$key"}->get_active() ? 'gtk-ok' : 'gtk-edit')); $w{gui}{"image$key"}->set_from_pixbuf($img->get_pixbuf) if $img->get_storage_type eq 'pixbuf'; });
        $w{gui}{"cbRE$key"}->signal_connect('toggled', sub { $w{gui}{"cbRE$key"}->get_active() ? $w{gui}{"hboxre$key"}->show() : $w{gui}{"hboxre$key"}->hide(); });

        # Asign a callback to populate this entry with its own context menu
        $w{gui}{"entry$key"}->signal_connect('button_press_event' => sub {
            my ($widget, $event) = @_;
            return 0 unless $event->button eq 3;
            my @menu_items;

            # Populate with global defined variables
            # Lazy-crypt: GV values may still be ciphertext in lazy mode;
            # decrypt them in place (shared cfg) so the menu shows clear text.
            PACCryptStore::decrypt_global_variables($$self{_CFG});
            my @global_variables_menu;
            foreach my $var (sort { $a cmp $b } keys %{ $PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'} }) {
                my $val = $PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'}{$var}{'value'};
                push(@global_variables_menu, {
                    label => "<GV:$var> ($val)",
                    code => sub { $w{gui}{"entry$key"}->insert_text("<GV:$var>", -1, $w{gui}{"entry$key"}->get_position()); }
                    });
                }
                push(@menu_items, {
                    label => _t('Global variables...'),
                    sensitive => scalar(@global_variables_menu),
                    submenu => \@global_variables_menu
                });

                # Populate with environment variables
                my @environment_menu;
                foreach my $key (sort { $a cmp $b } keys %ENV) {
                    # Do not offer Master Password, or any other environment variable with word PRIVATE, TOKEN
                    if ($key =~ /KPXC|PRIVATE|TOKEN/i) {
                        next;
                    }
                    my $value = $ENV{$key};
                    push(@environment_menu, {
                        label => "<ENV:$key>",
                        tooltip => "$key=$value",
                        code => sub { $w{gui}{"entry$key"}->insert_text("<ENV:$key>", -1, $w{gui}{"entry$key"}->get_position()); }
                    });
                }
                push(@menu_items, {
                    label => _t('Environment variables...'),
                    submenu => \@environment_menu
                });
                # Put an option to ask user for variable substitution
                push(@menu_items, {
                    label => _t('Runtime substitution (<ASK:change_by_number>)'),
                    code => sub {
                        my $pos = $w{gui}{"entry$key"}->get_property('cursor_position');
                        $w{gui}{"entry$key"}->insert_text("<ASK:change_by_number>", -1, $w{gui}{"entry$key"}->get_position());
                        $w{gui}{"entry$key"}->select_region($pos + 5, $pos + 21);
                    }
                });
                # Populate with <ASK:*|> special string
                push(@menu_items, {
                    label => _t('Interactive user choose from list'),
                    tooltip => _t('User will be prompted to choose a value form a user defined list separated with "|" (pipes without quotes)'),
                    code => sub {
                        my $pos = $w{gui}{"entry$key"}->get_property('cursor_position');
                        $w{gui}{"entry$key"}->insert_text('<ASK:descriptive line|opt1|opt2|...|optN>', -1, $w{gui}{"entry$key"}->get_position());
                        $w{gui}{"entry$key"}->select_region($pos + 5, $pos + 40);
                    }
                });
                # Populate with <CMD:*> special string
                push(@menu_items, {
                    label => _t('Use a command output as value'),
                    tooltip => _t('The given command line will be locally executed, and its output (both STDOUT and STDERR) will be used to replace this value'),
                    code => sub {
                        my $pos = $w{gui}{"entry$key"}->get_property('cursor_position');
                        $w{gui}{"entry$key"}->insert_text('<CMD:command to launch>', -1, $w{gui}{"entry$key"}->get_position());
                        $w{gui}{"entry$key"}->select_region($pos + 5, $pos + 22);
                    }
                });

                _wPopUpMenu(\@menu_items, $event);

                return 1;
        });
    }

    $w{gui}{frameExpect} = create_frame();
    my $lblexp = create_label();
    $lblexp->set_markup(_t(' <b><span foreground="orange">EXPECT</span></b> entries: '));
    $w{gui}{frameExpect}->set_label_widget($lblexp);
    $w{data}->get_content_area->pack_start($w{gui}{frameExpect}, 0, 1, 0);

    $w{gui}{vboxexpect} = create_box('vertical', 0);
    $w{gui}{frameExpect}->add($w{gui}{vboxexpect});

    # Build the EXPECT elements - AI-assisted modernization: Updated for GTK4 compatibility
    foreach my $key ('expect', 'send') {
        $w{gui}{"hb$key"} = create_box('horizontal', 0);
        $w{gui}{vboxexpect}->pack_start($w{gui}{"hb$key"}, 0, 1, 0);

        $w{gui}{"cb$key"} = Gtk3::CheckButton->new(sprintf(_t("Set '%s': "), $key));
        $w{gui}{"hb$key"}->pack_start($w{gui}{"cb$key"}, 0, 1, 0);
        $w{gui}{"cb$key"}->set('can_focus', 0);

        $w{gui}{"hboxre$key"} = create_box('horizontal', 0);
        $w{gui}{"hb$key"}->pack_start($w{gui}{"hboxre$key"}, 1, 1, 0);

        $w{gui}{"hboxre$key"}->pack_start(create_label(_t('change ')), 0, 1, 0);

        $w{gui}{"entryWhat$key"} = create_entry();
        $w{gui}{"hboxre$key"}->pack_start($w{gui}{"entryWhat$key"}, 1, 1, 0);
        $w{gui}{"entryWhat$key"}->set_activates_default(1);
        $w{gui}{"entryWhat$key"}->hide();

        $w{gui}{"hboxre$key"}->pack_start(create_label(_t(' with ')), 0, 1, 0);

        $w{gui}{"entry$key"} = create_entry();
        $w{gui}{"hb$key"}->pack_start($w{gui}{"entry$key"}, 1, 1, 0);
        $w{gui}{"entry$key"}->set_activates_default(1);

        $w{gui}{"cbRE$key"} = create_check_button(_t('RegExp'));
        $w{gui}{"hb$key"}->pack_start($w{gui}{"cbRE$key"}, 0, 1, 0);
        $w{gui}{"cbRE$key"}->set('can_focus', 0);
        $w{gui}{"cbRE$key"}->set_active(1);

    $w{gui}{"image$key"} = PACIcons::icon_image('edit','document-edit');
        $w{gui}{"hb$key"}->pack_start($w{gui}{"image$key"}, 0, 1, 0);

        # And setup some signals
        $w{gui}{"entry$key"}->signal_connect('changed', sub { $w{gui}{"cb$key"}->set_active($w{gui}{"entry$key"}->get_chars(0, -1) ne ''); });
    $w{gui}{"cb$key"}->signal_connect('toggled', sub { require PACIcons; my $img = PACIcons::icon_image(($w{gui}{"cb$key"}->get_active() ? 'ok' : 'edit'), ($w{gui}{"cb$key"}->get_active() ? 'gtk-ok' : 'gtk-edit')); $w{gui}{"image$key"}->set_from_pixbuf($img->get_pixbuf) if $img->get_storage_type eq 'pixbuf'; });
        $w{gui}{"cbRE$key"}->signal_connect('toggled', sub { $w{gui}{"cbRE$key"}->get_active() ? $w{gui}{"hboxre$key"}->show() : $w{gui}{"hboxre$key"}->hide(); });

        # Asign a callback to populate this entry with its own context menu
        $w{gui}{"entry$key"}->signal_connect('button_press_event' => sub {
            my ($widget, $event) = @_;

            return 0 unless $event->button eq 3;

            my @menu_items;

            # Populate with global defined variables
            # Lazy-crypt: GV values may still be ciphertext in lazy mode;
            # decrypt them in place (shared cfg) so the menu shows clear text.
            PACCryptStore::decrypt_global_variables($$self{_CFG});
            my @global_variables_menu;
            foreach my $var (sort { $a cmp $b } keys %{ $PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'} }) {
                my $val = $PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'}{$var}{'value'};
                push(@global_variables_menu, {
                    label => "<GV:$var> ($val)",
                    code => sub { $w{gui}{"entry$key"}->insert_text("<GV:$var>", -1, $w{gui}{"entry$key"}->get_position()); }
                });
            }
            push(@menu_items, {
                label => _t('Global variables...'),
                sensitive => scalar(@global_variables_menu),
                submenu => \@global_variables_menu
            });
            # Populate with environment variables
            my @environment_menu;
            foreach my $key (sort { $a cmp $b } keys %ENV) {
                # Do not offer Master Password, or any other environment variable with word PRIVATE, TOKEN
                if ($key =~ /KPXC|PRIVATE|TOKEN/i) {
                    next;
                }
                my $value = $ENV{$key};
                push(@environment_menu, {
                    label => "<ENV:$key>",
                    tooltip => "$key=$value",
                    code => sub { $w{gui}{"entry$key"}->insert_text("<ENV:$key>", -1, $w{gui}{"entry$key"}->get_position()); }
                });
            }
            push(@menu_items, {
                label => _t('Environment variables...'),
                submenu => \@environment_menu
            });

            # Put an option to ask user for variable substitution
            push(@menu_items, {
                label => _t('Runtime substitution (<ASK:change_by_number>)'),
                code => sub {
                    my $pos = $w{gui}{"entry$key"}->get_property('cursor_position');
                    $w{gui}{"entry$key"}->insert_text("<ASK:change_by_number>", -1, $w{gui}{"entry$key"}->get_position());
                    $w{gui}{"entry$key"}->select_region($pos + 5, $pos + 21);
                }
            });

            # Populate with <ASK:*|> special string
            push(@menu_items, {
                label => _t('Interactive user choose from list'),
                tooltip => _t('User will be prompted to choose a value form a user defined list separated with "|" (pipes without quotes)'),
                code => sub {
                    my $pos = $w{gui}{"entry$key"}->get_property('cursor_position');
                    $w{gui}{"entry$key"}->insert_text('<ASK:descriptive line|opt1|opt2|...|optN>', -1, $w{gui}{"entry$key"}->get_position());
                    $w{gui}{"entry$key"}->select_region($pos + 5, $pos + 40);
                }
            });

            # Populate with <CMD:*> special string
            push(@menu_items, {
                label => _t('Use a command output as value'),
                tooltip => _t('The given command line will be locally executed, and its output (both STDOUT and STDERR) will be used to replace this value'),
                code => sub {
                    my $pos = $w{gui}{"entry$key"}->get_property('cursor_position');
                    $w{gui}{"entry$key"}->insert_text('<CMD:command to launch>', -1, $w{gui}{"entry$key"}->get_position());
                    $w{gui}{"entry$key"}->select_region($pos + 5, $pos + 22);
                }
            });

            _wPopUpMenu(\@menu_items, $event);

            return 1;
        });
    }

    $w{gui}{cbDelHidden} = Gtk3::CheckButton->new(_t("Remove strings checked 'Hide' from the 'Expect' configuration"));
    $w{gui}{vboxexpect}->pack_start($w{gui}{cbDelHidden}, 0, 1, 0);
    $w{gui}{cbDelHidden}->set_tooltip_text(_t("If checked, every field marked as 'hide' (for example, under 'Expect' TAB) will be erased.\nThis overrides any value set for both 'pass' and 'passphrase'"));

    if ($cipher) {
        $w{gui}{cbCipher} = Gtk3::CheckButton->new(_t("Cipher secure strings"));
        $w{data}->get_content_area->pack_start($w{gui}{cbCipher}, 0, 1, 0);
        $w{gui}{cbCipher}->set_tooltip_text(_t("If checked, every passord-like and field marked as 'hide' (for example, under 'Expect' TAB) will be ciphered.\nThis may cause incompatibilities when importing from a server other than this."));
    }

    # F5: optional 'field = value' condition.  When checked, only the
    # connections whose field equals the value exactly (case-sensitive) are
    # substituted; the caller filters the affected set before any crypto.
    if ($condition) {
        $w{gui}{hboxCond} = create_box('horizontal', 5);
        $w{data}->get_content_area->pack_start($w{gui}{hboxCond}, 0, 1, 0);
        $w{gui}{cbCond} = Gtk3::CheckButton->new(_t('Apply only to connections matching:'));
        $w{gui}{hboxCond}->pack_start($w{gui}{cbCond}, 0, 1, 0);
        $w{gui}{cbCond}->set('can_focus', 0);
        $w{gui}{entryCond} = create_entry();
        $w{gui}{hboxCond}->pack_start($w{gui}{entryCond}, 1, 1, 0);
        $w{gui}{entryCond}->set_activates_default(1);
        $w{gui}{entryCond}->set_tooltip_text(_t("Condition format: field = value (exact, case-sensitive match).\nExample:  user = Simper\nSecret fields (pass, passphrase, EXPECT:expect, EXPECT:send) cannot be used in conditions."));
        # F5 review: the entry follows the checkbox, so a typed condition can
        # never be silently ignored while the box is unchecked.
        $w{gui}{entryCond}->set_sensitive(0);
        $w{gui}{cbCond}->signal_connect('toggled' => sub {
            $w{gui}{entryCond}->set_sensitive($w{gui}{cbCond}->get_active());
        });
    }

    $w{data}->get_content_area->pack_start(create_separator(), 0, 1, 0);

    $w{data}->show_all();
    $groups or $w{gui}{frameAffect}->hide();
    if ($w{data}->run ne 'ok') {
        defined $w{data} and $w{data}->destroy();
        return undef;
    }

    # F5: validate the condition once OK is pressed; a typo closes the dialog
    # and aborts instead of silently widening the edit to every selected
    # connection.
    my $cond;
    if ($condition && $w{gui}{cbCond}->get_active()) {
        $cond = _parseBulkCondition($w{gui}{entryCond}->get_chars(0, -1));
        if (!defined $cond) {
            $w{data}->destroy();
            _wMessage($$self{_GUI}{main}, _t("The condition is not valid.\nUse the format: field = value (for example: user = Simper).\nSecret fields (pass, passphrase, EXPECT:expect, EXPECT:send) cannot be used in conditions."));
            return undef;
        }
    }

    # Get the GUI data
    foreach my $key ('title', 'ip', 'port', 'user', 'pass', 'passphrase user', 'passphrase', 'expect', 'send') {
        my $tkey = $key;
        ($key eq 'expect') and $tkey = 'EXPECT:' . $key;
        ($key eq 'send')  and $tkey = 'EXPECT:' . $key;
        $list{$tkey}{change} = $w{gui}{"cb$key"}->get_active();
        $list{$tkey}{match} = $w{gui}{"entryWhat$key"}->get_chars(0, -1);
        $list{$tkey}{value} = $w{gui}{"entry$key"}->get_chars(0, -1);
        $list{$tkey}{regexp} = $w{gui}{"cbRE$key"}->get_active();
    }
    $list{'__delete_hidden_fields__'} = $w{gui}{cbDelHidden}->get_active();

    $w{data}->destroy();
    return \%list, $w{gui}{rballlevel}->get_active(), $cipher ? $w{gui}{cbCipher}->get_active() : undef, $cond;
}

# Lazy-crypt helper: does a _bulkEdit() list carry a change that touches
# encrypted fields?  Those are 'pass', 'passphrase', 'EXPECT:expect' and
# 'EXPECT:send' (hash entries with 'change' set) plus the scalar
# '__delete_hidden_fields__' flag.  _substCFG() works on raw field values,
# so the fields it overwrites must be decrypted (or unmarked) first - see
# _prepareBulkSecrets().
sub _bulkListTouchesSecrets {
    my ($list) = @_;
    return 0 unless ref $list eq 'HASH';
    foreach my $key ('pass', 'passphrase', 'EXPECT:expect', 'EXPECT:send') {
        return 1 if $$list{$key}{'change'};
    }
    return 1 if $$list{'__delete_hidden_fields__'};
    return 0;
}

# Lazy-crypt helper: the environments a bulk edit will actually substitute
# into - the selected records themselves, or, for a group / the root node,
# its children (the same expansion the _substCFG() loop uses).  Returns a
# list of UUIDs (unordered; each affected env is prepared exactly once).
sub _bulkListAffectedEnvs {
    my ($self, $sel, $all) = @_;
    my %affected;
    foreach my $parent_uuid (@$sel) {
        if ($$self{_CFG}{'environments'}{$parent_uuid}{'_is_group'} || $parent_uuid eq '__PAC__ROOT__') {
            $affected{$_} = 1 for $$self{_GUI}{treeConnections}->_getChildren($parent_uuid, 0, $all);
        } else {
            $affected{$parent_uuid} = 1;
        }
    }
    return keys %affected;
}

# Lazy-crypt helper: decrypt exactly the env fields a bulk edit list is
# going to overwrite, and clear the markers of the fields it is going to
# discard.  decrypt_env() would pay one PBKDF2 call (~0.15 s) for EVERY
# marked field of every affected environment; the list usually touches one
# or two of them.  The plan mirrors _substCFG():
#   - a regexp change runs s/// on the CURRENT value, so the field must be
#     plaintext first: decrypt it (a no-op when the field is unmarked);
#   - a literal change overwrites the value wholesale, so no decryption is
#     needed - but the marker MUST be cleared first: a marked field whose
#     new value happens to look like hex ciphertext would make
#     _needs_cipher() skip encrypting it at save time (plaintext on disk).
#     '__delete_hidden_fields__' is a literal overwrite with '' too;
#   - 'EXPECT:expect' overwrites the non-secret 'expect' pattern and needs
#     no crypto at all.
# Idempotent; the save path re-encrypts the unmarked plaintext via
# cipher_pending().
sub _prepareBulkSecrets {
    my ($self, $sel, $list, $all, $affected) = @_;
    my $cfg = $$self{_CFG};

    # $affected: an explicit list of env UUIDs (F5: the condition-filtered
    # set).  When absent, the selection is expanded as usual.
    my @targets = (defined $affected && ref $affected eq 'ARRAY')
        ? @$affected
        : $self->_bulkListAffectedEnvs($sel, $all);

    foreach my $uuid (@targets) {
        my $env = $cfg->{'environments'}{$uuid};
        next unless ref $env eq 'HASH';

        foreach my $field ('pass', 'passphrase') {
            next unless $$list{$field}{'change'};
            if ($$list{$field}{'regexp'} // 0) {
                PACCryptStore::decrypt_env_field($cfg, $uuid, $field);
            } else {
                PACCryptStore::clear_env_marker($cfg, $uuid, $field);
            }
        }

        # expect/send: only marked entries can be secrets, and only
        # EXPECT:send / '__delete_hidden_fields__' overwrite 'send'
        # (EXPECT:expect alone touches the non-secret pattern).  The
        # _crypt lookup stays one level at a time: a two-level chain
        # would autovivify an empty _crypt on secret-less records.
        my $crypt = ref $env->{_crypt} eq 'HASH' ? $env->{_crypt} : undef;
        my $send_change = $$list{'EXPECT:send'}{'change'};
        my $delete_hidden = ($$list{'__delete_hidden_fields__'} // 0);
        if (($send_change || $delete_hidden)
            && ref $crypt eq 'HASH' && ref $crypt->{expect} eq 'HASH') {
            if ($send_change) {
                my $send_re = $$list{'EXPECT:send'}{'regexp'} // 0;
                foreach my $i (keys %{$crypt->{expect}}) {
                    if ($send_re) {
                        PACCryptStore::decrypt_expect_send($cfg, $uuid, $i);
                    } else {
                        PACCryptStore::clear_env_marker($cfg, $uuid, 'expect', $i);
                    }
                }
            }
            # '__delete_hidden_fields__' overwrites the hidden entries'
            # 'send' with '' - another literal overwrite, so their markers
            # must go even when EXPECT:send only failed to decrypt them
            # (a marked empty value would break the marked<=>ciphertext
            # invariant).  'hidden' is checked truthy, exactly like the
            # _substCFG() branch it mirrors (not eq '1').
            if ($delete_hidden && ref $crypt->{expect} eq 'HASH') {
                my $arr = $env->{'expect'};
                if (ref $arr eq 'ARRAY') {
                    foreach my $i (keys %{$crypt->{expect}}) {
                        next unless ref $arr->[$i] eq 'HASH'
                                 && $arr->[$i]{'hidden'};
                        PACCryptStore::clear_env_marker($cfg, $uuid, 'expect', $i);
                    }
                }
            }
        }
    }
    return;
}

# Set the Save button label / tooltip / sensitivity to match the current
# instance state.  Side-effect-free by contract: it never saves and never
# writes tmp.changed - the actual save stays in _setCFGChanged() and in the
# button click handler.  Shared by the creation site in _initGUI() (so the
# button reflects READ ONLY / auto-save / manual from the first frame,
# instead of a hardcoded "Save" until the first user action) and by
# _setCFGChanged().
sub _syncSaveButtonState {
    my $self = shift;

    if ($$self{_READONLY}) {
        $$self{_GUI}{saveBtn}->set_label(_t('READ ONLY INSTANCE'));
        $$self{_GUI}{saveBtn}->set_sensitive(0);
    } elsif ($$self{_CFG}{defaults}{'auto save'}) {
        $$self{_GUI}{saveBtn}->set_label(_t('Auto saving ACTIVE'));
        $$self{_GUI}{saveBtn}->set_tooltip_text(_t('Every configuration change will be saved automatically.  You can disable this feature in Preferences > Main Options.'));
        $$self{_GUI}{saveBtn}->set_sensitive(0);
    } else {
        $$self{_GUI}{saveBtn}->set_sensitive($$self{_CFG}{tmp}{changed} ? 1 : 0);
        $$self{_GUI}{saveBtn}->set_label(_t('_Save'));
        $$self{_GUI}{saveBtn}->set_tooltip_text(_t('Save the latest configuration changes, see also the "Automatically save every configuration change" field under "Preferences"->"Main Options"'));
    }
    return 1;
}

sub _setCFGChanged {
    my $self = shift;
    my $stat = shift;

    # Flag handling unchanged: READ ONLY and auto-save never write the live
    # flag; manual mode mirrors $stat.  The visible button state now lives in
    # _syncSaveButtonState() so the creation site in _initGUI() agrees with
    # it from the first frame.
    if (!$$self{_READONLY} && !$$self{_CFG}{defaults}{'auto save'}) {
        $$self{_CFG}{tmp}{changed} = $stat;
        # Manual mode has no save re-entry via the auto-save trigger
        # below, so a change landing while a save is in flight would
        # otherwise be missed by that save (its dclone predates the
        # change) and cleared by its tail.  Mark it pending: the running
        # save re-runs once when it completes, and the tail keeps the
        # dirty flag while that re-run is still owed.  Only a DIRTY
        # marking ($stat) is pending-worthy - a $stat=0 reset landing
        # mid-save must not schedule a re-run of nothing.  The Wake On LAN
        # actions guard the call themselves (_setCFGChanged(1) only when
        # _wakeOnLan() was confirmed; it returns 0 on cancel), so a
        # cancelled dialog leaves the dirty flag untouched and every
        # current caller passes 1 - the $stat guard is a defensive backstop.
        $$self{_SAVE_PENDING} = 1 if $stat && $$self{_SAVING};
    }
    $self->_syncSaveButtonState();
    $self->_saveConfiguration(undef, 0)
        if !$$self{_READONLY} && $$self{_CFG}{defaults}{'auto save'};
    return 1;
}

# Persist a quick preference change (icon theme, emoji UI, ...) with
# exactly one save pass.  The five PACConfig quick-preference handlers
# used to run _setCFGChanged(1) followed by an explicit
# _saveConfiguration() in one breath: in auto-save mode _setCFGChanged()
# already saves (see above), so the pair performed two full save passes
# per change - and on builds without the save sync-back both passes saw
# the same >20 pending secrets and showed the "Saving configuration"
# dialog twice in a row.  _setCFGChanged() still owns the auto-save
# trigger; the explicit save below covers manual mode only, where
# _setCFGChanged() just flags the change.  $normal=1 is deliberate: a
# successful manual save commits the config, so its tail clears
# tmp.changed (on a failure the tail never runs and the flag stays
# set).  READ ONLY instances never write.  Keep the auto-save condition
# in sync with _setCFGChanged() above.  Return contract: always 1 - the
# save pass's own outcome is not propagated (a pass skipped by the
# re-entrancy guard returns undef, a failed pass is messaged to the user
# and leaves the dirty flag set); only exceptions propagate, and callers
# keep their eval wrapper.
sub _persistPreferenceChange {
    my $self = shift;

    $self->_setCFGChanged(1);
    $self->_saveConfiguration(undef, 1)
        unless $$self{_READONLY} || $$self{_CFG}{defaults}{'auto save'};
    return 1;
}

# Sends a message to the AsbruX application that is already running
sub _sendAppMessage {
    my $app = shift;
    my $msg = shift;
    my $text = shift // '';

    # Do not open any file but pass the message as 'hint'
    $app->open ([], $msg.'|'.$text);
}

# Set and recover conflictive options
sub _setSafeLayoutOptions {
    my ($self,$layout) = @_;
    # Compact layout removed (Migration A 2025-08). Preserve existing settings only; no mutations.
    $$self{_CFG}{'defaults'}{'layout previous'} = $layout if defined $$self{_CFG}{'defaults'};
}

# Apply layout to window and widgets
sub _ApplyLayout {
    my ($self,$layout) = @_;
    return 1; # No-op layout handler (Compact removed)
}

# Test various options supported by the VTE library
# to centralize all tests concerning VTE into a single function
sub _setVteCapabilities {
    my $self = shift;
    
    # Use modern VTE compatibility layer
    my $capabilities = PACVte::get_vte_capabilities();
    
    # Copy capabilities to internal structure
    $$self{_Vte} = {
        major_version => $capabilities->{major_version},
        minor_version => $capabilities->{minor_version},
        binding_version => $capabilities->{binding_version},
        gtk4_compatible => $capabilities->{gtk4_compatible},
        is_legacy => $capabilities->{is_legacy},
        has_bright => $capabilities->{has_bright},
        vte_feed_child => $capabilities->{vte_feed_child},
        vte_feed_binary => $capabilities->{vte_feed_binary}
    };
    
    # Create temporary terminal for testing (only if VTE is available)
    my $vte;
    if ($HAVE_VTE) {
        $vte = PACVte::new_terminal();
        
        if ($vte) {
            # Test set_bold_is_bright support (VTE 0.52+)
            eval {
                $vte->set_bold_is_bright(0);
                $$self{_Vte}{has_bright} = 1;
            };
            if ($@) {
                $$self{_Vte}{has_bright} = 0;
            }
            
            # Test feed_child parameter count
            $$self{_Vte}{vte_feed_child} = 0;
            eval {
                local $SIG{__WARN__} = sub { die @_ };
                $vte->feed_child('abc', 3);
                1;
            } or do {
                $$self{_Vte}{vte_feed_child} = 1;
            };
            
            # Test feed_child_binary (VTE 0.46+)
            $$self{_Vte}{vte_feed_binary} = 0;
            if ($$self{_Vte}{major_version} >= 1 or $$self{_Vte}{minor_version} >= 46) {
                $$self{_Vte}{vte_feed_binary} = 1;
            }
        }
    }
    
    # Report VTE capabilities (AI-assisted modernization)
    if ($HAVE_VTE) {
        my $binding_info = $$self{_Vte}{binding_version} ? " (binding: $$self{_Vte}{binding_version})" : "";
        my $gtk4_info = $$self{_Vte}{gtk4_compatible} ? " [GTK4 Compatible]" : " [GTK3 Legacy]";
        print STDERR "INFO: Virtual terminal emulator (VTE) version is $$self{_Vte}{major_version}.$$self{_Vte}{minor_version}$binding_info$gtk4_info\n";
        if ($$self{_VERBOSE}) {
            foreach my $k (sort keys %{$$self{_Vte}}) {
                print STDERR "       - $k = $$self{_Vte}{$k}\n";
            }
        }
    } else {
        print STDERR "WARNING: VTE not available - terminal functionality limited\n";
    }
    
    # Cleanup temporary VTE widget
    eval {
        if ($vte && ref($vte) && $vte->can('destroy')) {
            $vte->destroy();
        }
    };
    undef $vte;
}

# Returns the currently selected tree
sub _getCurrentTree {
    my $self = shift;
    my $pnum = $$self{_GUI}{nbTree}->get_current_page();
    my $page = $$self{_GUI}{nbTree}->get_nth_page($pnum);
    my $tree;

    # Search for the PACTree into the selected tab
    $page->foreach(sub {
        my $child = shift;
        if (ref($child) eq 'PACTree') {
            $tree = $child;
        }
    });

    return $tree;
}

# Forces focus to the terminal inside the focused page
sub _doFocusPage {
    my $self = shift;
    my $pnum = shift;
    my $tab_page = $$self{_GUI}{nb}->get_nth_page($pnum);

    $$self{_HAS_FOCUS} = '';
    foreach my $tmp_uuid (keys %RUNNING) {
        my $check_gui = $RUNNING{$tmp_uuid}{terminal}{_SPLIT} ? $RUNNING{$tmp_uuid}{terminal}{_SPLIT_VPANE} : $RUNNING{$tmp_uuid}{terminal}{_GUI}{_VBOX};

        if (!defined($check_gui) || ($check_gui ne $tab_page)) {
            next;
        }

        my $uuid = $RUNNING{$tmp_uuid}{uuid};
        my $path = $$self{_GUI}{treeConnections}->_getPath($uuid);
        if ($path) {
            $$self{_GUI}{treeConnections}->expand_to_path($path);
            $$self{_GUI}{treeConnections}->set_cursor($path, undef, 0);
        }

        $RUNNING{$tmp_uuid}{terminal}->_setTabColour();

        if (!$RUNNING{$tmp_uuid}{terminal}{EMBED}) {
            eval {
                if (defined $RUNNING{$tmp_uuid}{terminal}{FOCUS}->get_window()) {
                    $RUNNING{$tmp_uuid}{terminal}{FOCUS}->get_window()->focus(time);
                }
            };
            $RUNNING{$tmp_uuid}{terminal}{_GUI}{_VTE}->grab_focus();
        }
        $$self{_HAS_FOCUS} = $RUNNING{$tmp_uuid}{terminal}{_GUI}{_VTE};

        # When found, do not process further
        last;
    }
}

sub _checkDependencies {
    my $self = shift;
    
    print STDERR "INFO: Checking system dependencies...\n";
    
    # Define tools with their installation hints and version detection
    my %tools = (
        # RDP clients
        'xfreerdp' => {
            'description' => 'FreeRDP client for RDP connections',
            'install_hint' => 'freerdp2-wayland or freerdp-x11',
            'critical' => 0,
            'version_argv' => ['xfreerdp','--version'],
            'version_line' => 'first',
            'alternatives' => ['rdesktop']
        },
        'rdesktop' => {
            'description' => 'Alternative RDP client',
            'install_hint' => 'rdesktop',
            'critical' => 0,
            # Prefer -v if supported; fall back to plain rdesktop output parsing
            'version_argv' => ['rdesktop','-v'],
            'version_line' => 'first',
            'alternatives' => ['xfreerdp']
        },
        
        # VNC clients
        'vncviewer' => {
            'description' => 'VNC viewer client',
            'install_hint' => 'tigervnc-viewer or xtightvncviewer',
            'critical' => 0,
            'version_argv' => ['vncviewer','--version'],
            'version_line' => 'second',
            'alternatives' => ['vinagre']
        },
        'vinagre' => {
            'description' => 'GNOME VNC/RDP viewer',
            'install_hint' => 'vinagre',
            'critical' => 0,
            'alternatives' => ['vncviewer', 'remmina']
        },
        'remmina' => {
            'description' => 'Multi-protocol remote desktop client',
            'install_hint' => 'remmina',
            'critical' => 0,
            'version_argv' => ['remmina','--version'],
            'version_line' => 'last',
            'alternatives' => ['vinagre']
        },
        
        # SSH and secure connections
        'ssh' => {
            'description' => 'SSH client for secure connections',
            'install_hint' => 'openssh-client',
            'critical' => 1,
            'version_argv' => ['ssh','-V'],
            'version_line' => 'first'
        },
        'mosh' => {
            'description' => 'Mobile shell for unstable connections',
            'install_hint' => 'mosh',
            'critical' => 0,
            'version_argv' => ['mosh','--version'],
            'version_line' => 'first'
        },
        'sshpass' => {
            'description' => 'SSH password authentication helper',
            'install_hint' => 'sshpass',
            'critical' => 0,
            'version_argv' => ['sshpass','-V'],
            'version_line' => 'first'
        },
        
        # Legacy protocols
        'telnet' => {
            'description' => 'Telnet client for legacy connections',
            'install_hint' => 'telnet',
            'critical' => 0
        },
        'ftp' => {
            'description' => 'FTP client for file transfers',
            'install_hint' => 'ftp',
            'critical' => 0
        },
        'sftp' => {
            'description' => 'Secure FTP client',
            'install_hint' => 'openssh-client',
            'critical' => 0
        },
        
        # Serial connection tools
        'cu' => {
            'description' => 'Serial connection utility',
            'install_hint' => 'cu or uucp',
            'critical' => 0,
            'version_argv' => ['cu','--version'],
            'version_line' => 'first',
            'alternatives' => ['screen', 'minicom']
        },
        'screen' => {
            'description' => 'Terminal multiplexer (can handle serial)',
            'install_hint' => 'screen',
            'critical' => 0,
            'version_argv' => ['screen','-v'],
            'version_line' => 'first',
            'alternatives' => ['cu', 'minicom']
        },
        'minicom' => {
            'description' => 'Serial communication program',
            'install_hint' => 'minicom',
            'critical' => 0,
            'version_argv' => ['minicom','--version'],
            'version_line' => 'first',
            'alternatives' => ['cu', 'screen']
        },
        
        # Additional useful tools
        'expect' => {
            'description' => 'Automation tool for interactive applications',
            'install_hint' => 'expect',
            'critical' => 0,
            'version_argv' => ['expect','-v'],
            'version_line' => 'first'
        },
        'socat' => {
            'description' => 'Multipurpose relay tool',
            'install_hint' => 'socat',
            'critical' => 0,
            'version_argv' => ['socat','-V'],
            'version_line' => 'first'
        },
        
        # KeePass integration tools
        'keepassxc-cli' => {
            'description' => 'KeePassXC command line interface',
            'install_hint' => 'keepassxc',
            'critical' => 0,
            'version_argv' => ['keepassxc-cli','--version'],
            'version_line' => 'first'
        },
        
        # IBM Mainframe connection tools
        'x3270' => {
            'description' => 'IBM 3270 terminal emulator for mainframe connections',
            'install_hint' => 'x3270',
            'critical' => 0
        }
    );
    
    my $missing_critical = 0;
    my $missing_optional = 0;
    my %available_tools = ();
    
    # Check tool availability and get versions
    foreach my $tool (sort keys %tools) {
        my $available = PACUtils::which_cached($tool) ? 1 : 0;
        
        if ($available) {
            $available_tools{$tool} = 1;
            my $version_info = "";
            
            if ($tools{$tool}{'version_argv'}) {
                my ($out, $err, $code) = PACUtils::run_cmd({ argv => $tools{$tool}{'version_argv'} });
                my $txt = '';
                $txt .= $out if defined $out;
                $txt .= $err if defined $err;
                my @lines = grep { defined($_) && $_ ne '' } map { s/[\r\n]+$//r } split(/\n/, $txt // '');
                if (!@lines && $tool eq 'rdesktop') {
                    # Fallback: try plain rdesktop for version banner
                    ($out, $err, $code) = PACUtils::run_cmd({ argv => ['rdesktop'] });
                    $txt = ($out // '') . ($err // '');
                    @lines = grep { $_ ne '' } map { s/[\r\n]+$//r } split(/\n/, $txt);
                }
                my $pick = $lines[0] // '';
                if (($tools{$tool}{'version_line'} // '') eq 'last') {
                    $pick = $lines[-1] // $pick;
                } elsif (($tools{$tool}{'version_line'} // '') eq 'second') {
                    $pick = $lines[1] // $pick;
                }
                $version_info = $pick ? " [$pick]" : "";
            }
            
            print STDERR PACUtils::emoji('✅ ') . "$tool: Available$version_info ($tools{$tool}{'description'})\n";
        } else {
            if ($tools{$tool}{'critical'}) {
                print STDERR PACUtils::emoji('❌ ') . "$tool: Missing (CRITICAL) - $tools{$tool}{'description'}\n";
                print STDERR "   Install with: $tools{$tool}{'install_hint'}\n";
                $missing_critical++;
            } else {
                print STDERR PACUtils::emoji('⚠️ ') . "$tool: Missing (optional) - $tools{$tool}{'description'}\n";
                print STDERR "   Install with: $tools{$tool}{'install_hint'}\n";
                $missing_optional++;
            }
        }
    }
    
    # Check for alternative tools and provide suggestions
    print STDERR "\nINFO: Alternative tool analysis:\n";
    my %categories = (
        'RDP' => ['xfreerdp', 'rdesktop', 'remmina'],
        'VNC' => ['vncviewer', 'vinagre', 'remmina'],
        'Serial' => ['cu', 'screen', 'minicom'],
        'Mainframe' => ['x3270']
    );
    
    foreach my $category (sort keys %categories) {
        my @available_in_category = grep { $available_tools{$_} } @{$categories{$category}};
        my @missing_in_category = grep { !$available_tools{$_} } @{$categories{$category}};
        
        if (@available_in_category) {
            print STDERR PACUtils::emoji('✅ ') . "$category connections: " . join(', ', @available_in_category) . " available\n";
        } else {
            print STDERR PACUtils::emoji('❌ ') . "$category connections: No tools available. Consider installing: " . 
                         join(' or ', @missing_in_category) . "\n";
        }
    }
    
    # Detect distribution and provide specific installation commands
    my $distro = _detectDistribution();
    if ($distro && ($missing_critical > 0 || $missing_optional > 0)) {
        print STDERR "\nINFO: Distribution-specific installation suggestions for $distro:\n";
        _provideInstallationSuggestions($distro, \%tools, \%available_tools);
    }
    
    # Summary
    print STDERR "\n";
    if ($missing_critical > 0) {
        print STDERR "WARNING: $missing_critical critical tool(s) missing. Some features may not work.\n";
    }
    if ($missing_optional > 0) {
        print STDERR "INFO: $missing_optional optional tool(s) missing. Install them for full functionality.\n";
    }
    if ($missing_critical == 0 && $missing_optional == 0) {
        print STDERR "INFO: All dependency checks passed successfully.\n";
    }
    
    return 1;
}

sub _detectDistribution {
    # Try to detect the Linux distribution
    if (-f '/etc/os-release') {
        my ($os_release) = PACUtils::run_cmd({ argv => ['/bin/cat','/etc/os-release'] });
        if ($os_release =~ /^ID=(.+)$/m) {
            my $id = $1;
            $id =~ s/["']//g;
            return $id;
        }
    }
    
    # Fallback methods
    if (-f '/etc/debian_version') {
        return 'debian';
    } elsif (-f '/etc/redhat-release') {
        return 'rhel';
    } elsif (-f '/etc/arch-release') {
        return 'arch';
    } elsif (-f '/etc/SuSE-release') {
        return 'suse';
    }
    
    return undef;
}

sub _provideInstallationSuggestions {
    my ($distro, $tools, $available_tools) = @_;
    
    my %package_maps = (
        'ubuntu' => {
            'xfreerdp' => 'freerdp2-x11',
            'rdesktop' => 'rdesktop',
            'vncviewer' => 'tigervnc-viewer',
            'vinagre' => 'vinagre',
            'remmina' => 'remmina',
            'ssh' => 'openssh-client',
            'mosh' => 'mosh',
            'sshpass' => 'sshpass',
            'telnet' => 'telnet',
            'ftp' => 'ftp',
            'sftp' => 'openssh-client',
            'cu' => 'cu',
            'screen' => 'screen',
            'minicom' => 'minicom',
            'expect' => 'expect',
            'socat' => 'socat',
            'keepassxc-cli' => 'keepassxc',
            'x3270' => 'x3270'
        },
        'debian' => {
            'xfreerdp' => 'freerdp2-x11',
            'rdesktop' => 'rdesktop',
            'vncviewer' => 'tigervnc-viewer',
            'vinagre' => 'vinagre',
            'remmina' => 'remmina',
            'ssh' => 'openssh-client',
            'mosh' => 'mosh',
            'sshpass' => 'sshpass',
            'telnet' => 'telnet',
            'ftp' => 'ftp',
            'sftp' => 'openssh-client',
            'cu' => 'cu',
            'screen' => 'screen',
            'minicom' => 'minicom',
            'expect' => 'expect',
            'socat' => 'socat',
            'keepassxc-cli' => 'keepassxc',
            'x3270' => 'x3270'
        },
        'fedora' => {
            'xfreerdp' => 'freerdp',
            'rdesktop' => 'rdesktop',
            'vncviewer' => 'tigervnc',
            'vinagre' => 'vinagre',
            'remmina' => 'remmina',
            'ssh' => 'openssh-clients',
            'mosh' => 'mosh',
            'sshpass' => 'sshpass',
            'telnet' => 'telnet',
            'ftp' => 'ftp',
            'sftp' => 'openssh-clients',
            'cu' => 'uucp',
            'screen' => 'screen',
            'minicom' => 'minicom',
            'expect' => 'expect',
            'socat' => 'socat',
            'keepassxc-cli' => 'keepassxc',
            'x3270' => 'x3270'
        },
        'arch' => {
            'xfreerdp' => 'freerdp',
            'rdesktop' => 'rdesktop',
            'vncviewer' => 'tigervnc',
            'vinagre' => 'vinagre',
            'remmina' => 'remmina',
            'ssh' => 'openssh',
            'mosh' => 'mosh',
            'sshpass' => 'sshpass',
            'telnet' => 'inetutils',
            'ftp' => 'inetutils',
            'sftp' => 'openssh',
            'cu' => 'uucp',
            'screen' => 'screen',
            'minicom' => 'minicom',
            'expect' => 'expect',
            'socat' => 'socat',
            'keepassxc-cli' => 'keepassxc',
            'x3270' => 'x3270'
        }
    );
    
    my $package_map = $package_maps{$distro} || $package_maps{'ubuntu'}; # fallback to ubuntu
    my @missing_packages = ();
    
    foreach my $tool (sort keys %$tools) {
        if (!$available_tools->{$tool} && $package_map->{$tool}) {
            push @missing_packages, $package_map->{$tool};
        }
    }
    
    if (@missing_packages) {
        # Remove duplicates
        my %seen = ();
        @missing_packages = grep { !$seen{$_}++ } @missing_packages;
        
        my $install_cmd;
        if ($distro =~ /^(ubuntu|debian)$/) {
            $install_cmd = "sudo apt-get install " . join(' ', @missing_packages);
        } elsif ($distro =~ /^(fedora|rhel|centos)$/) {
            $install_cmd = "sudo dnf install " . join(' ', @missing_packages);
        } elsif ($distro eq 'arch') {
            $install_cmd = "sudo pacman -S " . join(' ', @missing_packages);
        } elsif ($distro =~ /suse/) {
            $install_cmd = "sudo zypper install " . join(' ', @missing_packages);
        } else {
            $install_cmd = "# Install packages: " . join(' ', @missing_packages);
        }
        
        print STDERR "   $install_cmd\n";
    }
}

# END: Define PRIVATE CLASS functions
###################################################################

1;

__END__

=encoding utf8

=head1 NAME

PACMain.pm

=head1 SYNOPSIS

Creates the GTK application, main window, event handlers, and elements.

    $main = PACMain->new(@ARGV);

B<@ARGV> : List of command line parameters (perldoc asbrux-cm)

=head1 DESCRIPTION

=head2 Important Global Variables

    %RUNNING :  Table of PACTerminal Objects. $RUNNING{UUID}
                For a description of Terminal objects (perldoc PACTerminal.pm)

B<UUID> = 'asbru_PID' + I<pid number> + '_n' + I<Counter>

=head2 PACMain Internal Variables

    _APP            : Main Gtk object
    _CFG            : Reference tu structure object loaded by YAML::LoadFile
    _OPTS           : User options from command line
    _GUI            : Access to Gtk elements of the application (defined at _initGUI)
    _TABSINWINDOW   : 0 No , 1 Yes
    _UPDATING       : 0 No , 1 Yes
    _READONLY       : 0 No , 1 Yes
    _HAS_FOCUS      : VTE Object with the current focus
    _GUILOCKED      : 0 No , 1 Yes
    _PING           : Access to Net::Ping object

=head3 _CFG

Check asbru.yml for a reference for the complete list of options

    default         Access to global options
    environments    List of UUIDS in the nodes tree
    tmp             Access to temporary file references

    Example access:

    $$self{'_CFG'}{'defaults'}{'allow more instances'}
    $$self{'_CFG'}{'environments'}{$uuid}{'_protected'}

=head3 _GUI

Check _initGUI for object names

    Example access:

    $$self{'_GUI'}{object_name}      (as named in _initGUI)


=head2 sub new

    Creates a new instance of PACMain

=head2 sub DESTROY

    Destroys object when finished

=head2 sub start

    Start GTK application

=head2 sub _initGUI

Creates the main window and elements

=head2 sub _setupCallbacks

Sets up all callbacks to elements in the window

=head2 sub _lockAsbru

Locks the application to leave unattended.

Sets different objects property sesitive = 0

=head2 sub _unlockAsbru

Asks for a GUI password to unlock the application

If password OK, set sensitive = 1

=head2 sub __search (text,tree,where)

Search action over nodes : {CFG}{environments}{uuid}{name,ip,description}

    text    text to search
    tree    gtk tree object to search from
    where   name , host or desc

=head2 sub __treeBuildNodeName (uuid)

Gets node name as html tags applied with color depending on protected status

=head2 sub _hasProtectedChildren (@uuids[,search children])

Range over uuids to determine if node or any children are protected

=head2 sub __treeToggleProtection

Protects the full tree of nodes

=head2 sub _treeConnections_menu_lite (tree)

Creates a window popup menu for selected nodes

=head2 sub _treeConnections_menu

Create window popup on right click over connections tree

It will enable or disable options based on:

  * if there are elements selected
  * if there are elements to paste

=head2 sub _showAboutWindow

Shows about window

=head2 sub _startCluster (cluster name)

Start a cluster

    Finds all related nodes
    adds them to array @idx
    Calls _launchTerminals(\@ids), to start all toguether

=head2 sub _launchTerminals (@array_reference)

    Calls PACTerminal->new() for each $uuid in array_reference

=head2 sub _quitProgram

Execute quit program logic.

    Close terminals
    Ask for confirmations
    Gtk->main_quit

=head2 sub _saveConfiguration (_CFG)

Saves configuration data to $CFG_DIR

Saves Tree configuration

Last state en nfreez

=head2 sub _readConfiguration

Reads Configuraions into _CFG

=head2 sub _loadTreeConfiguration

Loads the last saved Tree Configuration using __recurLoadTree

=head2 sub __recurLoadTree

Recursively loads all tree configuration

=head2 sub _saveTreeExpanded

Saves configuration about node tree expanded in $CFG_FILE.tree

=head2 sub _loadTreeExpanded

Loas last information of expanded nodes from $CFG_FILE.tree

=head2 sub _saveGUIData

Saves general information about the GUI : x,y position and dimentions

=head2 sub _loadGUIData

Loads last saves GUI Data

=head2 sub _updateGUIWithUUID

Displays Welcome information in Message Area

=head2 sub _updateGUIPreferences

Update runtime GUI Preferences

=head2 sub _updateGUIFavourites

Updates GUI Favorites

Updates GUII Favorites

=head2 sub _updateGUIHistory

Updates information on History

=head2 sub _updateGUIClusters

Updates Clusters

=head2 sub _updateClustersList

Updates cluster List

=head2 sub _updateFavouritesList

Update Favourited List

=head2 sub _delNodes (@uuids)

Deletes all @uuids from the nodes tree

=head2 sub _showConnectionsList

Pending

=head2 sub _hideConnectionsList

Hides the Connections list

=head2 sub _toggleConnectionsList

Activates or deactivate the button to toggle the display of the connections list.

=head2 sub _doToggleConnectionsList

Actually show or hide the connections list.
Do not call this function directly but use _toggleConnectionsList that will also correctly
set the corresponding button state.

=head2 sub _copyNodes (cut [0,'cut'], parent, @selected_uuids)

For each uuid, execute __dupNodes()

This duplicates nodes in memory, storing the nodes in : $$self{_COPY}{'data'}

if cut == true { removes existing nodes from the tree }

=head2 sub _cutNodes ()

Event Handler

Gets Selected UUIDS, validates they are not protected

Calls _copyNodes('cut')

=head2 sub _pasteNodes (parent, uuid_to_copy, first)

Creates a new node on $parent root, then adds a node and possible children that come in : $$self{_COPY}{'data'}

Calls _pasteNodes for each children

=head2 sub __dupNodes (parent, uuid, cfg)

    Creates a copy of the existing uuid and assigns secuencial number to new node
    The copies are stored in $cfg which points to -> $$self{_COPY}{'data'}
    If node has children calls recusively to add children nodes, taking as parent the current new node
      $self->__dupNodes($new_txt_uuid, $child, $cfg);

=head2 sub __exportNodes

Exporst current nodes to file

Copy-first contract (crypt review #2): the payload is built with
_copyNodes()/dclone() BEFORE any transformation, and every transformation
(bulk substitution, decrypt/cipher, marker strip, YAML dump) runs on that
private copy only - the live configuration is never mutated, so a failure
anywhere leaves it exactly as it was (secrets still ciphertext with their
_crypt markers).  Copy building, transform and serialize/write all run
inside one eval, and the wait window is destroyed on every exit path -
including an exception from _copyNodes()/dclone() itself.  When the bulk
dialog's "Cipher secure strings" box is checked, the _cipherCFG() result
is checked: on an encryption failure the export is cancelled (no file is
written) and the user is notified; with the box unchecked the file holds
plaintext secrets by user choice (legacy parity).  Neither mode ever writes
_crypt markers into the file.

Return contract: 0 means the export was cancelled because a secret field
failed to encrypt (fail closed); 1 means the flow completed - note that a
failed file write still returns 1 (legacy caller parity: callers ignore
the return value, the user message carries the outcome).

=head2 sub __importNodes

Imports nodes from a previously generated AsbruX YAML export or backup file.

Optional leading arguments (F7 unified import wizard): C<($file, $parent_uuid)> -
with both given, neither the file chooser nor the tree selection is consulted.
Called without arguments, it stays a backward-compatible fallback (owner
decision OQ-8 variant A): the target is the selected tree node and the source
is picked through the YAML chooser.  The FULL-backup confirm/restart and the
partial-export paste branches behave identically in both forms.

=head2 sub _bulkEdit

Creates GUI for a bulk editing of common properties to all selected nodes

Returns four values (\%list, $all, $cipher, $cond): the field-change list,
whether sub-levels are included, the cipher checkbox state (undef when the
caller passed cipher=0), and the parsed 'field = value' condition (undef when
the condition row was absent, unchecked or not shown).  On cancel or an
invalid condition it returns undef alone - callers must check the first value.

=head2 sub _setCFGChanged

Updates runtime Configuration changes that affect the Main GUI: Readonly, Auto Save

=head2 sub _persistPreferenceChange

Persists a quick preference change with exactly one save pass:
_setCFGChanged() saves in auto-save mode, the explicit save covers
manual mode only; READ ONLY instances never write.  Always returns 1;
the save path reports its own failures, exceptions propagate.

=head2 sub _sendAppMessage

Pending

=head2 sub _getCurrentTree

Returns the currently selected tree (from the left menu)

=head2 sub _doFocusPage

Forces focus to the terminal inside the focused page
