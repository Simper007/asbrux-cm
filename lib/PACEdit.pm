package PACEdit;

###############################################################################
# This file is part of AsbruX Connection Manager
#
# Copyright (C) 2026 Artem Naumov <simper@outlook.com>
# Copyright (C) 2017-2022 Ásbrú Connection Manager team (https://asbru-cm.net)
# Copyright (C) 2010-2016 David Torrejon Vaquerizas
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

use FindBin qw ($RealBin $Bin $Script);
use lib $RealBin . '/lib/edit';

# Standard
use strict;
use warnings;

use YAML qw (LoadFile DumpFile);
use Storable qw (dclone nstore_fd fd_retrieve);
use File::Temp qw(tempfile);  # short-lived decrypted snapshot for 'Get Command line'
use Encode;
use Glib::IO; # GSettings

use Config;

# GTK
use Gtk3 '-init';
use Gtk3::SimpleList;
use PACIcons; # Modern symbolic icon mapping

# PAC modules
use PACUtils;
use PACMethod;
use PACExpectEntry;
use PACExecEntry;
use PACPrePostEntry;
use PACVarEntry;
use PACTermOpts;
use PACKeePass;
use PACCompat;
use PACCryptStore;  # Lazy-crypt store: decrypt the editor's secrets on demand
use PACConfigDir;   # config dir resolution with a safe default (never empty)

# END: Import Modules
###################################################################

###################################################################
# Define GLOBAL CLASS variables

my $APPNAME = $PACUtils::APPNAME;
my $APPVERSION = $PACUtils::APPVERSION;
my $RES_DIR = "$RealBin/res";
my $AUTOSTART_FILE = "$RES_DIR/asbru_start.desktop";
my $THEME_DIR = "$RES_DIR/themes/default";
my $GLADE_FILE = "$RES_DIR/asbru.glade";
my $INIT_CFG_FILE = "$RES_DIR/asbru.yml";
my $CFG_DIR = PACConfigDir::config_dir();
my $CFG_FILE = "$CFG_DIR/asbru.yml";

# END: Define GLOBAL CLASS variables
###################################################################

###################################################################
# START: Define PUBLIC CLASS methods

sub new {
    my $class = shift;
    my $self = {};

    $self->{_CFG} = shift;

    $self->{_UUID} = undef;

    $self->{_GLADE} = undef;

    $self->{EMBED} = 0;

    $self->{_IS_NEW} = 0;
    $self->{_WINDOWEDIT} = undef;
    $self->{_SPECIFIC} = undef;
    $self->{_PRE_EXEC} = undef;
    $self->{_POST_EXEC} = undef;
    $self->{_EXPECT_EXEC} = undef;
    $self->{_MACROS} = undef;
    $self->{_LOCAL_EXEC} = undef;
    $self->{_TXTOPTSBUFFER} = undef;

    if ($$self{_CFG}{defaults}{theme}) {
        $THEME_DIR = "$RES_DIR/themes/$$self{_CFG}{defaults}{theme}";
    }

    # Setup known connection methods
    %{$$self{_METHODS}} = _getMethods($self,$THEME_DIR);

    # Build the GUI
    _initGUI($self) or return 0;

    # Setup callbacks
    _setupCallbacks($self);

    bless($self, $class);
    return $self;
}

# DESTRUCTOR
sub DESTROY {
    my $self = shift;
    undef $self;
    return 1;
}

# Start GUI
sub show {
    my $self = shift;
    $$self{_UUID} = shift;
    $$self{_IS_NEW} = shift // 0;

    $self->_updateGUIPreferences();

    my $title;
    if ($$self{_IS_NEW} eq 'quick') {
        _($self, 'btnSaveEdit')->set_label(_t('_Start Connection'));
    _($self, 'btnSaveEdit')->set_image(PACIcons::icon_image('quick','system-run'));
        _($self, 'btnCloseEdit')->set_label(_t('_Cancel Quick connect'));
    _($self, 'btnCloseEdit')->set_image(PACIcons::icon_image('close','window-close'));
        $title = sprintf(_t('Quick Connect : %s (v%s)'), $APPNAME, $APPVERSION);
    } else {
        _($self, 'btnSaveEdit')->set_label(_t('_Save and Close'));
    _($self, 'btnSaveEdit')->set_image(PACIcons::icon_image('save','document-save'));
        _($self, 'btnCloseEdit')->set_label(_t('_Close without saving'));
    _($self, 'btnCloseEdit')->set_image(PACIcons::icon_image('close','window-close'));
        $title = sprintf(_t("Editing '%s' : %s (v%s)"), $PACMain::FUNCS{_MAIN}{_CFG}{'environments'}{$$self{_UUID}}{'name'}, $APPNAME, $APPVERSION);
    }

    $$self{_WINDOWEDIT}->set_title($title);

    if ($$self{_IS_NEW}) {
        _($self, 'nbProps')->set_current_page(0);
        _($self, 'entryIP')->grab_focus;
        _($self, 'nbDetails')->set_current_page(0);
    }

    $$self{_WINDOWEDIT}->set_modal(1);

    return 1;
}

# END: Define PUBLIC CLASS methods
###################################################################

###################################################################
# START: Define PRIVATE CLASS functions

sub _initGUI {
    my $self = shift;

    # Load XML Glade file
    defined $$self{_GLADE} or $$self{_GLADE} = _gladeBuilder($GLADE_FILE) or die "ERROR: Could not load GLADE file '$GLADE_FILE' ($!)";

    # Save main, about and add windows
    $$self{_WINDOWEDIT} = $$self{_GLADE}->get_object('windowEdit');
    $$self{_WINDOWEDIT}->set_size_request(-1, 550);

    _($self, 'imgBannerEditIcon')->set_from_file($THEME_DIR . '/asbru-edit.svg');
    _($self, "linkHelpConn1")->set_label('');
    _($self, "linkHelpConn1")->set_image(PACIcons::icon_image('help_link','help-browser'));
    _($self, "linkHelpNetwokSettings")->set_label('');
    _($self, "linkHelpNetwokSettings")->set_image(PACIcons::icon_image('help_link','help-browser'));

    # Normalize styling for help link buttons (flat, theme-aware)
    _styleHelpLinks($self);

    # Clear icon cache to ensure fresh KeePass icons
    PACIcons::clear_cache();
    
    _($self, 'btnEditNetworkSettingsCheckKPX')->set_label('');
    _($self, 'btnEditNetworkSettingsCheckKPX')->set_image(PACIcons::icon_image('keepass','dialog-password'));

    $$self{_SPECIFIC} = PACMethod->new();
    _($self, 'alignSpecific')->add($PACMethod::CONTAINER);
    _($self, 'alignTermOpts')->add(($$self{_TERMOPTS} = PACTermOpts->new())->{container});
    _($self, 'imgTermOpts')->set_from_icon_name('utilities-terminal','button');
    _($self, 'alignVar')->add(($$self{_VARIABLES} = PACVarEntry->new())->{container});
    _($self, 'alignPreExec')->add(($$self{_PRE_EXEC} = PACPrePostEntry->new())->{container});
    _($self, 'alignPostExec')->add(($$self{_POST_EXEC} = PACPrePostEntry->new())->{container});
    _($self, 'alignMacros')->add(($$self{_MACROS} = PACExecEntry->new(undef, undef, 'cremote'))->{container});
    _($self, 'alignLocal')->add(($$self{_LOCAL_EXEC} = PACExecEntry->new(undef, undef, 'clocal'))->{container});
    _($self, 'alignExpect')->add(($$self{_EXPECT_EXEC} = PACExpectEntry->new())->{container});
    _($self, 'nbProps')->show_all();

    # Apply consistent, theme-based icons to left pane (tabs) similar to Preferences
    _applyLeftPaneIcons($self);
    # Ensure connection method icons use dialog size
    _resizeMethodIcons($self, 'dialog');
    # Ensure the connection options glyph is a themed gear, not the method icon
    _applyConnOptionsGlyph($self, 'dialog');
    # Add/refresh icons for frame label boxes in the left pane
    _applyLeftPaneLabelIcons($self);

    # Populate 'Method' combobox
    my $i = 0;
    foreach my $method (sort {$a cmp $b} keys %{$$self{_METHODS}}) {
        _($self, 'comboMethod')->append_text($method);
        $$self{_METHODS}{$method}{'position'} = $i++;
    }

    # Initialize main window
    $$self{_WINDOWEDIT}->set_icon_name('asbru-app-big');
    $$self{_WINDOWEDIT}->set_position('center');

    $$self{cbShowHidden} = Gtk3::CheckButton->new_with_mnemonic(_t('Show _hidden files'));
    _($self, 'fileCfgPublicKey')->set_extra_widget($$self{cbShowHidden});

    $$self{cbLogsShowHidden} = Gtk3::CheckButton->new_with_mnemonic(_t('Show _hidden files'));
    _($self, 'btnEditSaveSessionLogs')->set_extra_widget($$self{cbLogsShowHidden});

    _($self, 'btnCheckKPX')->set_image(PACIcons::icon_image('keepass','dialog-password'));
    _($self, 'btnCheckKPX')->set_label('');

    _($self, 'btnSaveEdit')->set_use_underline(1);
    _($self, 'btnCloseEdit')->set_use_underline(1);
    _($self, 'btnCheckKPX')->set_sensitive($$self{'_CFG'}{'defaults'}{'keepass'}{'use_keepass'});

    return 1;
}

# Ensure Connection Editor help link buttons render consistently across themes.
sub _styleHelpLinks {
    my ($self) = @_;
    my @ids = qw(linkHelpConn1 linkHelpNetwokSettings);

    my $css = join "\n", (
        ".asbru-help-link {",
        "  background-color: transparent;",
        "  padding: 0;",
        "}",
        ".asbru-help-link:backdrop {",
        "  background-color: transparent;",
        "}",
    );
    my $prov = eval { PACCompat::create_css_provider() };
    eval { $prov && PACCompat::load_css_from_data($prov, $css); };

    for my $id (@ids) {
        my $w = eval { _($self, $id) } or next;
        eval { $w->set_relief('none') if $w->can('set_relief'); };
        eval { $w->set_always_show_image(1) if $w->can('set_always_show_image'); };
        if ($prov) {
            my $ctx = eval { $w->get_style_context };
            eval { $ctx && $ctx->add_class('asbru-help-link'); };
            eval { PACCompat::add_css_provider_to_widget($w, $prov, PACCompat::STYLE_PROVIDER_PRIORITY_APPLICATION()); };
        }
    }
}

# Set consistent icons for Connection Editor tabs (left pane) using theme icons, dialog size
sub _applyLeftPaneIcons {
    my ($self) = @_;
    my $nb = eval { _($self, 'nbProps') } or return;
    return unless eval { $nb->can('get_n_pages') };

    my $n = eval { $nb->get_n_pages } // 0;
    for my $i (0 .. $n-1) {
        my $page = eval { $nb->get_nth_page($i) } or next;
        my $tab = eval { $nb->get_tab_label($page) } or next;
        next unless ref($tab) eq 'Gtk3::Box';

        # Find the label text and existing image (if any)
        my ($label_widget, $image_widget);
        for my $child (eval { $tab->get_children } ) {
            if (eval { $child->isa('Gtk3::Label') }) { $label_widget = $child; }
            if (eval { $child->isa('Gtk3::Image') }) { $image_widget = $child; }
        }
        next unless $label_widget;
        my $text = eval { $label_widget->get_text } // '';

        # Map tab text to a suitable system icon name
        my $icon_name;
        if ($text =~ /^(Connection)\b/i && $text !~ /specific options/i) {
            # General connection tab
            $icon_name = 'applications-internet';
        } elsif ($text =~ /Terminal Options/i) {
            $icon_name = 'utilities-terminal';
        } elsif ($text =~ /Variables|User Variables/i) {
            $icon_name = 'folder-documents';
        } elsif ($text =~ /Pre\s*Exec/i) {
            $icon_name = 'system-run';
        } elsif ($text =~ /Post\s*Exec/i) {
            $icon_name = 'system-run';
        } elsif ($text =~ /Expect/i) {
            # Prefer modern spelling-check icon; fallbacks handled below
            $icon_name = 'tools-check-spelling';
        } elsif ($text =~ /Remote\s*Macros/i) {
            $icon_name = 'network-server';
        } elsif ($text =~ /Local\s*Macros/i) {
            $icon_name = 'text-x-script';
        } elsif ($text =~ /Network Settings/i) {
            $icon_name = 'network-wired';
        } elsif ($text =~ /Connection specific options/i) {
            $icon_name = 'preferences-other';
        } else {
            next; # unknown tab; skip without forcing
        }

        # Load themed pixbuf at dialog size with fallbacks for broader theme support
        my @candidates = grep { $_ } (
            $icon_name,
            ($icon_name && $icon_name eq 'applications-internet') ? 'preferences-system-network' : undef,
            ($icon_name && $icon_name eq 'applications-internet') ? 'network-workgroup' : undef,
            ($icon_name && $icon_name eq 'tools-check-spelling') ? 'gtk-spell-check' : undef,
            'edit-find'
        );
        my $pixbuf;
        for my $cand (@candidates) {
            $pixbuf = eval { PACIcons::load_icon_from_theme($cand, 'dialog') };
            last if $pixbuf;
        }
        # Fallbacks if needed
        if (!$pixbuf) {
            $pixbuf = eval { PACIcons::get_fallback_icon('dialog') };
        }
        next unless $pixbuf;

        if ($image_widget) {
            eval { $image_widget->set_from_pixbuf($pixbuf) };
        } else {
            # Create and pack an image before the label
            my $img = Gtk3::Image->new_from_pixbuf($pixbuf);
            eval { $tab->pack_start($img, 0, 0, 0); $tab->reorder_child($img, 0); $tab->show_all; };
        }
    }
}

# Resize method icons in Connection Editor to match dialog size for consistency
sub _resizeMethodIcons {
    my ($self, $size_label) = @_;
    $size_label ||= 'dialog';
    my $size = $size_label;
    if (exists $PACIcons::ICON_SIZES{$size_label}) { $size = $PACIcons::ICON_SIZES{$size_label}; }
    $size = 48 if !$size || $size !~ /^\d+$/;

    for my $id (qw(imageMethod imageConnOptions)) {
        my $img = eval { _($self, $id) } or next;
        my $pix = eval { $img->get_pixbuf } or next;
        my $scaled = eval { $pix->scale_simple($size, $size, 'hyper') };
        eval { $img->set_from_pixbuf($scaled) } if $scaled;
    }
}

# Inject icons into frame label boxes on the left pane (consistent size and theme)
sub _applyLeftPaneLabelIcons {
    my ($self) = @_;
    my %map = (
        labelPreExec        => ['system-run'],
        labelPostExec       => ['system-run'],
        labelExpect         => ['tools-check-spelling', 'gtk-spell-check', 'edit-find-replace', 'edit-find'],
        labelRemoteMacros   => ['network-server', 'system-run'],
        labelLocalMacros    => ['text-x-script', 'system-run'],
        labelVariables      => ['folder-documents', 'document-properties'],
        labelConnOptions    => ['preferences-other', 'applications-utilities'],
        labelTerminalOptions=> ['utilities-terminal'],
    );

    for my $id (keys %map) {
        my $box = eval { _($self, $id) } or next;
        next unless ref($box) eq 'Gtk3::Box';

        # Locate label and image children
        my ($label_widget, $image_widget);
        for my $child (eval { $box->get_children }) {
            if (eval { $child->isa('Gtk3::Label') }) { $label_widget = $child; }
            if (eval { $child->isa('Gtk3::Image') }) { $image_widget = $child; }
        }
        # Pick the first available icon from candidates
        my $pixbuf;
        CAND: for my $cand (@{ $map{$id} }) {
            $pixbuf = eval { PACIcons::load_icon_from_theme($cand, 'dialog') };
            last CAND if $pixbuf;
        }
        $pixbuf ||= eval { PACIcons::get_fallback_icon('dialog') };
        next unless $pixbuf;

        if ($image_widget) {
            eval { $image_widget->set_from_pixbuf($pixbuf) };
        } else {
            my $img = Gtk3::Image->new_from_pixbuf($pixbuf);
            # Prepend image before label if a label exists; else just pack at start
            eval {
                $box->pack_start($img, 0, 0, 0);
                $box->reorder_child($img, 0);
                $box->show_all;
            };
        }
    }
}

# Force the Options glyph in the Connection Editor to a consistent themed gear at dialog size
sub _applyConnOptionsGlyph {
    my ($self, $size_label) = @_;
    $size_label ||= 'dialog';
    my @cands = qw(preferences-other preferences-system applications-utilities settings);
    my $pixbuf;
    for my $c (@cands) {
        $pixbuf = eval { PACIcons::load_icon_from_theme($c, $size_label) };
        last if $pixbuf;
    }
    $pixbuf ||= eval { PACIcons::get_fallback_icon($size_label) };
    my $img = eval { _($self, 'imageConnOptions') };
    eval { $img->set_from_pixbuf($pixbuf) } if $img && $pixbuf;
}

sub __checkRBAuth {
    my $self = shift;

    if (_($self, 'comboMethod')->get_active_text() =~ /SSH|SFTP/i) {
        _($self, 'entryCfgJumpConnPass')->set_sensitive(1);
        _($self, 'entryCfgJumpConnPass')->set_visible(1);
        _($self, 'lblJumpPass')->set_sensitive(1);
        _($self, 'lblJumpPass')->set_visible(1);
        if(_($self, 'rbCfgAuthManual')->get_active()) {
            _($self, 'frameExpect')->set_sensitive(0);
            _($self, 'labelExpect')->set_sensitive(0);
            _($self, 'labelExpect')->set_tooltip_text(_t("Authentication is set to Manual.\nExpect disabled."));
            _($self, 'alignExpect')->set_tooltip_text(_t("Authentication is set to Manual.\nExpect disabled."));
        }
        else{
            _($self, 'frameExpect')->set_sensitive(1);
            _($self, 'labelExpect')->set_sensitive(1);
            _($self, 'labelExpect')->set_tooltip_text(_t("EXPECT remote patterns AND-THEN-EXECUTE remote commands"));
            _($self, 'alignExpect')->set_has_tooltip(0);

        }
        my $status = _($self, 'rbUseProxyJump')->get_active();
        _($self, 'rbUseProxyJump')->set_sensitive(1);
        _($self, 'rbUseProxyJump')->set_tooltip_text(_t("If selected, use a SSH jump host for this connection.\n\nAn alternative to SSH tunneling to access internal machines through gateway."));
        _($self, 'vboxJumpCfgOptions')->set_sensitive(_($self, 'rbUseProxyJump')->get_active());
        _($self, 'vboxJumpCfgOptions')->set_sensitive($status);
        _($self, 'vboxJumpCfg')->set_visible(1);
        _($self, 'vboxCfgManualProxyConn')->set_visible(1);
    } elsif (_($self, 'comboMethod')->get_active_text() =~ /RDP|VNC/) {
        _($self, 'rbUseProxyJump')->set_sensitive(1);
        _($self, 'vboxJumpCfgOptions')->set_sensitive(1);
        _($self, 'rbUseProxyJump')->set_tooltip_text(_t("If selected, use a SSH tunnel to simulate a jump host for this connection."));
        _($self, 'vboxJumpCfgOptions')->set_sensitive(_($self, 'rbUseProxyJump')->get_active());
        _($self, 'vboxJumpCfg')->set_visible(1);
        _($self, 'entryCfgJumpConnPass')->set_sensitive(0);
        _($self, 'entryCfgJumpConnPass')->set_visible(0);
        _($self, 'vboxCfgManualProxyConn')->set_visible(1);
        _($self, 'lblJumpPass')->set_sensitive(0);
        _($self, 'lblJumpPass')->set_visible(0);
        _($self, 'entryCfgJumpConnPass')->set_text('');
    } else {
        if (_($self, 'rbUseProxyJump')->get_active()) {
            _($self, 'rbUseProxyIfCFG')->set_active(1);
        }
        _($self, 'vboxJumpCfg')->set_visible(0);
        _($self, 'rbUseProxyJump')->set_sensitive(0);
        _($self, 'vboxJumpCfgOptions')->set_sensitive(0);
        _($self, 'rbUseProxyJump')->set_tooltip_text(_t("If selected, use a SSH tunnel to simulate a jump host for this connection."));
        _($self, 'vboxJumpCfgOptions')->set_sensitive(_($self, 'rbUseProxyJump')->get_active());
        _($self, 'vboxCfgManualProxyConn')->set_visible(0);
    }

    _($self, 'alignUserPass')->set_sensitive(_($self, 'rbCfgAuthUserPass')->get_active() || _($self, 'rbCfgAuthManual')->get_active());
    _($self, 'alignPublicKey')->set_sensitive(_($self, 'rbCfgAuthPublicKey')->get_active());
    _($self, 'hboxAuthPassword')->set_sensitive(!_($self, 'rbCfgAuthManual')->get_active());

    return 1;
}

sub _setupCallbacks {
    my $self = shift;

    # Capture 'Show hidden files' checkbox for private key files
    $$self{cbShowHidden}->signal_connect('toggled' => sub {
        _($self, 'fileCfgPublicKey')->set_show_hidden($$self{cbShowHidden}->get_active());
    });

    # Capture 'Show hidden files' checkbox for session log files
    $$self{cbLogsShowHidden}->signal_connect('toggled' => sub {
        _($self, 'btnEditSaveSessionLogs')->set_show_hidden($$self{cbLogsShowHidden}->get_active());
    });

    # Capture 'Method' changed
    _($self, 'comboMethod')->signal_connect('changed' => sub {
        my $method = _($self, 'comboMethod')->get_active_text();

        my $installed = &{$$self{_METHODS}{$method}{'installed'}};
        _($self, 'btnSaveEdit')->set_sensitive($installed eq '1');
        $installed ne '1' and _wMessage($$self{_WINDOWEDIT}, $installed);

        &{$$self{_METHODS}{$method}{'updateGUI'}}($$self{_CFG}{'environments'}{$$self{_UUID}});
        $$self{_SPECIFIC}->change($method, $$self{_CFG}{'environments'}{$$self{_UUID}});
        $$self{_WINDOWEDIT}->show_all(); # Without this line, $$self{_SPECIFIC} widgets WILL NOT BE SHOWN!!!!!!!!!
        __checkRBAuth($self);
    _resizeMethodIcons($self, 'dialog');
    _applyConnOptionsGlyph($self, 'dialog');
    });

    # Capture "User/Pass" connection radiobutton state change
    _($self, 'rbCfgAuthUserPass')->signal_connect(toggled => sub {$self->__checkRBAuth();});
    _($self, 'rbCfgAuthPublicKey')->signal_connect(toggled => sub {$self->__checkRBAuth();});
    _($self, 'rbCfgAuthManual')->signal_connect(toggled => sub {$self->__checkRBAuth();});

    # Capture 'show password' checkbox toggled state
    _($self, 'cbConnShowPass')->signal_connect('toggled' => sub {
        _($self, 'entryPassword')->set_visibility(_($self, 'cbConnShowPass')->get_active());
    });

    # Capture 'show passphrase' checkbox toggled state
    _($self, 'cbConnShowPassphrase')->signal_connect('toggled' => sub {
        _($self, 'entryPassphrase')->set_visibility(_($self, 'cbConnShowPassphrase')->get_active());
    });

    # Capture 'save' button clicked
    _($self, 'btnSaveEdit')->signal_connect('clicked' => sub {
        if ($$self{_IS_NEW} eq 'quick') {
            $self->_saveConfiguration or return 1;
            $self->_closeConfiguration();
            $PACMain::FUNCS{_MAIN}->_launchTerminals([['__PAC__QUICK__CONNECT__'] ]);
        } else {
            $self->_saveConfiguration or return 1;
            $self->_closeConfiguration();
        }
    });

    # Capture 'programatically send string' checkbox toggled state
    _($self, 'cbEditSendString')->signal_connect('toggled' => sub {
        _($self, 'hboxEditSendString')->set_sensitive(_($self, 'cbEditSendString')->get_active());
    });

    # Capture 'open folder' button clicked
    _($self, 'btnEditOpenSessionLogs')->signal_connect('clicked' => sub {
        my $folder = _($self, 'btnEditSaveSessionLogs')->get_current_folder();
        if (!-e $folder) {
            $folder = "$CFG_DIR/session_logs";
            _($self, 'btnEditSaveSessionLogs')->get_current_folder($folder);
        }
    PACUtils::open_path($folder) if $folder && -e $folder;
    });

    # Capture 'Get Command line' button clicked
    _($self, 'btnEditGetCMD')->signal_connect('clicked' => sub {
        return $self->_getCommandLine();
    });

    # Capture "Save session logs" checkbox
    _($self, 'cbEditSaveSessionLogs')->signal_connect(toggled => sub {
        _($self, 'vboxEditSaveSessionLogs')->set_sensitive(_($self, 'cbEditSaveSessionLogs')->get_active());
    });

    # Capture "Prepend command" checkbox
    _($self, 'cbEditPrependCommand')->signal_connect(toggled => sub {
        _($self, 'entryEditPrependCommand')->set_sensitive(_($self, 'cbEditPrependCommand')->get_active());
        _($self, 'cbCfgQuoteCommand')->set_sensitive(_($self, 'cbEditPrependCommand')->get_active());
    });

    # Capture "Postpend command" checkbox
    _($self, 'cbEditPostpendCommand')->signal_connect(toggled => sub {
        _($self, 'entryEditPostpendCommand')->set_sensitive(_($self, 'cbEditPostpendCommand')->get_active());
        _($self, 'cbCfgQuotePostCommand')->set_sensitive(_($self, 'cbEditPostpendCommand')->get_active());
    });

    # Capture 'check keepassx' button clicked
    _($self, 'btnCheckKPX')->signal_connect('clicked' => sub {
        # Lazy-crypt: decrypt the defaults secrets before using the KeePass
        # master password (may still be ciphertext in lazy mode).
        PACCryptStore::decrypt_defaults($$self{_CFG});
        if (!$PACMain::FUNCS{_KEEPASS}->hasMasterPassword() && $$self{_CFG}{defaults}{keepass}{password}) {
            $PACMain::FUNCS{_KEEPASS}->setMasterPassword($$self{_CFG}{defaults}{keepass}{password});
        }
        my $selection = $PACMain::FUNCS{_KEEPASS}->listEntries($$self{_WINDOWEDIT});
        if ($selection) {
            # Commented for the time being, until keepassxc-cli team implements get the UUID
            # Feature request at https://github.com/keepassxreboot/keepassxc/issues/4112
            # Feature request at https://github.com/keepassxreboot/keepassxc/issues/4113
            #my ($title,$ok) = $PACMain::FUNCS{_KEEPASS}->getFieldValue('Uuid',$selection);

            # For the time being, we will use the full path
            my $title = $selection;
            if ($title) {
                _($self, 'entryIP')->set_text("<url|$title>");
                if (_($self, 'rbCfgAuthUserPass')->get_active) {
                    _($self, 'entryUser')->set_text("<username|$title>");
                    _($self, 'entryPassword')->set_text("<password|$title>");
                } elsif (_($self, 'rbCfgAuthPublicKey')->get_active) {
                    _($self, 'entryUserPassphrase')->set_text("<username|$title>");
                    _($self, 'entryPassphrase')->set_text("<password|$title>");
                }
            }
        }
        return 1;
    });

    # Capture 'close' button clicked
    _($self, 'btnCloseEdit')->signal_connect('clicked' => sub {
        $self->_closeConfiguration();
    });

    # Capture right mouse click to show custom context menu on "Programatically send string"
    _($self, "entryEditSendString")->signal_connect('button_press_event' => sub {
        my ($widget, $event) = @_;

        return 0 unless $event->button eq 3;

        my @menu_items;

        # Populate with user defined variables
        my @variables_menu;
        my $i = 0;
        foreach my $value (map{$_->{txt} // ''} @{$self->{_VARIABLES}->{cfg}}) {
            my $j = $i;
            push(@variables_menu, {
                label => "<V:$j> ($value)",
                code => sub {_($self, "entryEditSendString")->insert_text("<V:$j>", -1, _($self, "entryEditSendString")->get_position);}
            });
            ++$i;
        }
        push(@menu_items, {
            label => _t('User variables...'),
            sensitive => scalar @{$self->{_VARIABLES}->{cfg}},
            submenu => \@variables_menu
        });

        # Populate with global defined variables
        # Lazy-crypt: GV values may still be ciphertext in lazy mode; decrypt
        # them in place (shared cfg) so the menu shows clear text.
        PACCryptStore::decrypt_global_variables($$self{_CFG});
        my @global_variables_menu;
        foreach my $var (sort {$a cmp $b} keys %{$PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'}}) {
            my $val = $PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'}{$var}{'value'};
            push(@global_variables_menu, {
                label => "<GV:$var> ($val)",
                code => sub {_($self, "entryEditSendString")->insert_text("<GV:$var>", -1, _($self, "entryEditSendString")->get_position);}
            });
        }
        push(@menu_items, {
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
            push(@environment_menu, {
                label => "<ENV:" . __($key) . ">",
                tooltip => "$key=$value",
                code => sub {_($self, "entryEditSendString")->insert_text("<ENV:$key>", -1, _($self, "entryEditSendString")->get_position);}
            });
        }
        push(@menu_items, {
            label => _t('Environment variables...'),
            submenu => \@environment_menu
        });

        # Populate with <CMD:*> special string
        push(@menu_items, {
            label => _t('Use a command output as value'),
            tooltip => _t('The given command line will be locally executed, and its output (both STDOUT and STDERR) will be used to replace this value'),
            code => sub {
                my $pos = _($self, "entryEditSendString")->get_property('cursor_position');
                _($self, "entryEditSendString")->insert_text('<CMD:command to launch>', -1, _($self, "entryEditSendString")->get_position);
                _($self, "entryEditSendString")->select_region($pos + 5, $pos + 22);
            }
        });

        _wPopUpMenu(\@menu_items, $event);

        return 1;
    });

    # Capture proxy usage change
    _($self, 'rbUseProxyAlways')->signal_connect('toggled' => sub {
        _($self, 'vboxCfgManualProxyConnOptions')->set_sensitive(_($self, 'rbUseProxyAlways')->get_active());
        _updateCfgProxyKeePass($self);
    });

    # Capture jump host change
    _($self, 'rbUseProxyJump')->signal_connect('toggled' => sub {
        _($self, 'vboxJumpCfgOptions')->set_sensitive(_($self, 'rbUseProxyJump')->get_active());
        _updateCfgProxyKeePass($self);
    });

    _($self, 'btnEditClearJumpPrivateKey')->signal_connect('clicked' => sub {
        _($self, 'entryCfgJumpConnKey')->set_uri("file://$ENV{'HOME'}");
        _($self, 'entryCfgJumpConnKey')->unselect_uri("file://$ENV{'HOME'}");
    });

    _($self, 'btnEditClearPrivateKey')->signal_connect('clicked' => sub {
        _($self, 'fileCfgPublicKey')->set_uri("file://$ENV{'HOME'}");
        _($self, 'fileCfgPublicKey')->unselect_uri("file://$ENV{'HOME'}");
    });

    # Capture right mouse click to show custom context menu
    foreach my $w ('IP', 'Port', 'User', 'Password', 'EditPrependCommand', 'EditPostpendCommand', 'TabWindowTitle', 'UserPassphrase', 'Passphrase','CfgProxyConnUser','CfgProxyConnPassword','CfgJumpConnUser','CfgJumpConnPass','CfgProxyConnIP','CfgJumpConnIP') {_($self, "entry$w")->signal_connect('button_press_event' => sub {
            my ($widget, $event) = @_;

            return 0 unless $event->button eq 3;

            my @menu_items;

            # Populate with <<ASK_PASS>> special string
            push(@menu_items, {
                label => _t('Interactive Password input'),
                code => sub {_($self, "entry$w")->delete_text(0, -1); _($self, "entry$w")->insert_text('<<ASK_PASS>>', -1, 0);}
            }) if $w eq 'Password';

            # Populate with user defined variables
            my @variables_menu;
            my $i = 0;
            foreach my $value (map{$_->{txt} // ''} @{$self->{_VARIABLES}->{cfg}}) {
                my $j = $i;
                push(@variables_menu, {
                    label => "<V:$j> ($value)",
                    code => sub {_($self, "entry$w")->insert_text("<V:$j>", -1, _($self, "entry$w")->get_position);}
                });
                ++$i;
            }
            push(@menu_items, {
                label => _t('User variables...'),
                sensitive => scalar @{$self->{_VARIABLES}->{cfg}},
                submenu => \@variables_menu
            });

            # Populate with global defined variables
            # Lazy-crypt: GV values may still be ciphertext in lazy mode; decrypt
            # them in place (shared cfg) so the menu shows clear text.
            PACCryptStore::decrypt_global_variables($$self{_CFG});
            my @global_variables_menu;
            foreach my $var (sort {$a cmp $b} keys %{$PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'}}) {
                my $val = $PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'global variables'}{$var}{'value'};
                push(@global_variables_menu, {
                    label => "<GV:$var> ($val)",
                    code => sub {_($self, "entry$w")->insert_text("<GV:$var>", -1, _($self, "entry$w")->get_position);}
                });
            }
            push(@menu_items, {
                label => _t('Global variables...'),
                sensitive => scalar(@global_variables_menu),
                submenu => \@global_variables_menu
            });

            # Populate with environment variables
            my @environment_menu;
            foreach my $key (sort {$a cmp $b} keys %ENV) {
                my $value = $ENV{$key};
                push(@environment_menu, {
                    label => "<ENV:" . __($key) . ">",
                    tooltip => "$key=$value",
                    code => sub {_($self, "entry$w")->insert_text("<ENV:$key>", -1, _($self, "entry$w")->get_position);}
                });
            }

            push(@menu_items, {
                label => _t('Environment variables...'),
                submenu => \@environment_menu
            });

            # Populate with <ASK:#> special string
            push(@menu_items, {
                label => _t('Interactive user input'),
                tooltip => _t('User will be prompted to provide a value with a text box (free data type)'),
                code => sub {
                    my $pos = _($self, "entry$w")->get_property('cursor_position');
                    _($self, "entry$w")->insert_text('<ASK:number>', -1, _($self, "entry$w")->get_position);
                    _($self, "entry$w")->select_region($pos + 5, $pos + 11);
                }
            }) unless ($w eq 'Password' || $w eq 'TabWindowTitle');

            # Populate with <ASK:*|> special string
            push(@menu_items, {
                label => _t('Interactive user choose from list'),
                tooltip => _t('User will be prompted to choose a value form a user defined list separated with "|" (pipes without quotes)'),
                code => sub {
                    my $pos = _($self, "entry$w")->get_property('cursor_position');
                    _($self, "entry$w")->insert_text('<ASK:descriptive line|opt1|opt2|...|optN>', -1, _($self, "entry$w")->get_position);
                    _($self, "entry$w")->select_region($pos + 5, $pos + 40);
                }
            }) unless $w eq 'TabWindowTitle';

            # Populate with <CMD:*> special string
            push(@menu_items, {
                label => _t('Use a command output as value'),
                tooltip => _t('The given command line will be locally executed, and its output (both STDOUT and STDERR) will be used to replace this value'),
                code => sub {
                    my $pos = _($self, "entry$w")->get_property('cursor_position');
                    _($self, "entry$w")->insert_text('<CMD:command to launch>', -1, _($self, "entry$w")->get_position);
                    _($self, "entry$w")->select_region($pos + 5, $pos + 22);
                }
            });

            if ($w eq 'IP' || $w =~ /ConnIP/) {
                $PACMain::FUNCS{_KEEPASS}->setRigthClickMenuEntry($PACMain::FUNCS{_EDIT}{_WINDOWEDIT},'url',_($self, "entry$w"),\@menu_items);
            } elsif ($w =~ /ConnUser/) {
                $PACMain::FUNCS{_KEEPASS}->setRigthClickMenuEntry($PACMain::FUNCS{_EDIT}{_WINDOWEDIT},'username',_($self, "entry$w"),\@menu_items);
            } elsif ($w =~ /ConnPass/) {
                $PACMain::FUNCS{_KEEPASS}->setRigthClickMenuEntry($PACMain::FUNCS{_EDIT}{_WINDOWEDIT},'password',_($self, "entry$w"),\@menu_items);
            }

            _wPopUpMenu(\@menu_items, $event);

            return 1;
        });
    }

    # Capture window closing
    $$self{_WINDOWEDIT}->signal_connect('delete_event' => sub {
        $self->_closeConfiguration();
        return 1;
    });

    $$self{_WINDOWEDIT}->signal_connect('key_press_event' => sub {
        my ($widget, $event) = @_;
        # Capture 'Esc' keypress to close window
        if ($event->keyval == 65307) {
            $self->_closeConfiguration();
        }
        return 0;
    });

    # Capture 'startup script' checkbutton changed
    _($self, 'cbStartScript')->signal_connect(toggled => sub {
        _($self, 'comboStartScript')->set_sensitive(_($self, 'cbStartScript')->get_active());
        _($self, 'cbStartScript')->get_active() and _($self, 'comboStartScript')->popup();
    });

    # Associated proxy settings to KeePass entries
    _($self, 'btnEditNetworkSettingsCheckKPX')->signal_connect('clicked' => sub {
        # User selects an entry in KeePass
        my $title = $PACMain::FUNCS{_KEEPASS}->listEntries($$self{_WINDOWEDIT});

        if ($title) {
            if (_($self, 'rbUseProxyAlways')->get_active) {
                _($self, 'entryCfgProxyConnIP')->set_text("<url|$title>");
                _($self, 'entryCfgProxyConnUser')->set_text("<username|$title>");
                _($self, 'entryCfgProxyConnPassword')->set_text("<password|$title>");
            } elsif (_($self, 'rbUseProxyJump')->get_active) {
                _($self, 'entryCfgJumpConnIP')->set_text("<url|$title>");
                _($self, 'entryCfgJumpConnUser')->set_text("<username|$title>");
                _($self, 'entryCfgJumpConnPass')->set_text("<password|$title>");
            }
        }
    });

    return 1;
}

# Build a short-lived DECRYPTED, marker-free snapshot of the configuration for
# the 'Get Command line' subprocess. asbru_conn reads the cfg file but never
# decrypts it, so handing it the raw on-disk asbru.nfreeze made it see
# ciphertext: the KeePass seed (defaults/keepass/password) failed with a
# misleading 'Unable to find entry', and the printed command line contained
# ciphertext secrets.
#
# Only 'defaults', the edited connection and 'tmp' are copied - the same shape
# PACTerminal snapshots for asbru_conn - so the cost does not scale with the
# number of other profiles. decrypt_all()/strip() run on the dclone copy; the
# live _CFG keeps its lazy state. A '_crypt' marker surviving decrypt_all()
# means a field could not be decrypted (PACCryptStore keeps ciphertext + marker
# on failure), so the caller fails closed instead of passing ciphertext on.
sub _getCMDSnapshot {
    my ($self, $uuid) = @_;

    my $cfg = $$self{_CFG};
    return (undef, 'missing_env')
        unless ref $cfg->{'environments'}{$uuid} eq 'HASH';

    my %snap;
    my $copy_ok = eval {
        $snap{'defaults'} = dclone($cfg->{'defaults'})
            if ref $cfg->{'defaults'} eq 'HASH';
        $snap{'environments'}{$uuid} = dclone($cfg->{'environments'}{$uuid});
        if (ref $cfg->{'tmp'} eq 'HASH') {
            $snap{'tmp'} = dclone($cfg->{'tmp'});
            # xid/width/height/randomSocksTunnel belong to the LIVE editor
            # session (embedded-window parent/geometry, the session's socks
            # tunnel port); handing them to asbru_conn would attach the shown
            # command to the wrong window or a stale tunnel. asbru_conn still
            # gets the keys it reads: uuid, 'log file', 'socket', 'socket exec'.
            # It also reads xid/width/height (RDP/VNC window embedding) and
            # randomSocksTunnel (SSH SOCKS -D) conditionally: without them the
            # shown command is the non-embedded, tunnel-less variant, which is
            # the right preview for a command line (review pass, minor).
            delete @{$snap{'tmp'}}{qw(xid width height randomSocksTunnel)};
        }
        1;
    };
    if (!$copy_ok) {
        # dclone() can throw (e.g. blessed/circular structures); log the text
        # only and fail closed - never hand a half-built snapshot to asbru_conn.
        my $err = $@;
        chomp $err;
        print STDERR "ERROR: Get Command line: snapshot failed for '$uuid': <$err>\n";
        return (undef, 'snapshot');
    }

    my $ok = eval { PACCryptStore::decrypt_all(\%snap); 1 };
    if (!$ok) {
        # Log the real reason (exception text only, never field values) so the
        # handler's STDERR line is diagnosable; the user still gets the generic
        # decrypt error and the call fails closed.
        my $err = $@;
        chomp $err;
        print STDERR "ERROR: Get Command line: decrypt_all failed for '$uuid': <$err>\n";
    }
    return (undef, 'decrypt')
        if !$ok || PACCryptStore::has_markers(\%snap);

    PACCryptStore::strip(\%snap);
    return (\%snap, undef);
}

# 'Get Command line' handler: run asbru_conn on a decrypted, marker-free
# snapshot instead of the raw on-disk asbru.nfreeze (see _getCMDSnapshot).
sub _getCommandLine {
    my ($self) = @_;
    my $uuid = $$self{_UUID};

    # Lazy-crypt: defaults/keepass/password may still be ciphertext in lazy
    # mode; decrypt the defaults secrets before handing the master password
    # to KeePass (idempotent; re-encrypted on save).
    PACCryptStore::decrypt_defaults($$self{_CFG});

    my ($snap, $why) = $self->_getCMDSnapshot($uuid);
    if (!defined $snap) {
        print STDERR "ERROR: Get Command line: no decrypted snapshot for '$uuid' ($why)\n";
        my $msg;
        if ($why eq 'missing_env') {
            $msg = _t('ERROR: Could not find the connection configuration - the command line was not generated.');
        } elsif ($why eq 'decrypt') {
            $msg = _t('ERROR: Could not decrypt the connection secrets - the command line was not generated. Please try again.');
        } else {
            # 'snapshot' (or anything unknown): generic retry message
            $msg = _t('ERROR: Could not get the command line. Please try again.');
        }
        _wMessage($$self{_WINDOWEDIT}, $msg, 1, 1, 'w-error');
        return 1;
    }

    # DevNote: please make sure to keep double quotes in "$RealBin/lib/asbru_conn" since it might be replaced by packagers (see RPM spec)
    if (!$PACMain::FUNCS{_KEEPASS}->hasMasterPassword() && $PACMain::FUNCS{_KEEPASS}->hasKeePassField($$self{_CFG},$uuid)) {
        if ($$self{_CFG}{defaults}{keepass}{password}) {
            $PACMain::FUNCS{_KEEPASS}->setMasterPassword($$self{_CFG}{defaults}{keepass}{password});
        } else {
            my $kpxc = PACKeePass->new(0, $$self{_CFG}{defaults}{keepass});
            $kpxc->getMasterPassword($$self{_WINDOWEDIT});
        }
    }

    # Write the snapshot to a short-lived temp file (File::Temp: O_EXCL, random
    # name, owner-only 0600) that asbru_conn reads by path. The handle from
    # tempfile() is written directly via nstore_fd() - never close + reopen by
    # name - so the file cannot be swapped between creation and write (TOCTOU);
    # the file is removed right after the synchronous run below.
    # Resolve the config dir at call time: PACConfigDir falls back to
    # $HOME/.config/asbrux-cm when ASBRU_CFG is unset/empty, so the snapshot
    # can never land in the system /tmp through an empty DIR.
    my $cfg_dir = PACConfigDir::config_dir();
    my ($fh, $path);
    my $write_ok = eval {
        ($fh, $path) = tempfile('getcmd_XXXXXX', DIR => "$cfg_dir/tmp", UNLINK => 0);
        die "tempfile failed: $!" unless defined $fh && defined $path;
        binmode($fh);
        my $bytes = nstore_fd($snap, $fh);
        # Storable does not set $! here; report what it actually returned
        # (review pass, nit).
        die sprintf('nstore_fd wrote no byte count (returned %s)',
            defined $bytes ? $bytes : 'undef')
            unless defined $bytes && $bytes > 0;
        my $closed = close($fh);
        my $close_err = $!;    # capture $! BEFORE the handle is released
        $fh = undef;    # close() releases the handle even on failure
        die "could not close the temp cfg handle: $close_err" unless $closed;
        1;
    };
    if (!$write_ok) {
        my $err = $@;
        chomp $err;
        print STDERR "ERROR: Get Command line: cannot write temp cfg: $err\n";
        # Release the handle before unlinking so removal also works on
        # platforms that lock open files (a handle already closed by the
        # write block is undef and skipped - closing it again would just
        # re-error over a dead fd).  tempfile() already created the file,
        # so a defined $path means there is something to remove; say so
        # loudly if it survives (plaintext).
        close($fh) if defined $fh;
        if (defined $path && !unlink $path) {
            warn "WARN: Get Command line: could not remove temp cfg '$path': $!\n";
        }
        _wMessage($$self{_WINDOWEDIT},
            _t('ERROR: Could not prepare the connection configuration - the command line was not generated. Please try again.'),
            1, 1, 'w-error');
        return 1;
    }
    undef $snap;   # drop the plaintext copy from scope before spawning

    my ($cmd, $cerr, $ccode);
    my $run_ok = eval {
        ($cmd, $cerr, $ccode) = PACUtils::run_cmd({
            argv => [$^X, "$RealBin/lib/asbru_conn", $path, $uuid, '0', '1'],
            env  => PACUtils::_external_env_hash(),
        });
        1;
    };
    my $run_exc = $@;

    # run_cmd is synchronous, so asbru_conn has exited and the plaintext temp
    # file can be removed before anything is shown. If the unlink fails the
    # snapshot (plaintext secrets) would linger on disk - warn loudly.
    if (defined $path && !unlink $path) {
        warn "WARN: Get Command line: could not remove temp snapshot '$path': $!\n";
    }

    if (!$run_ok) {
        chomp $run_exc;
        print STDERR "ERROR: Get Command line: run_cmd failed: $run_exc\n";
        _wMessage($$self{_WINDOWEDIT},
            _t('ERROR: Could not get the command line. Please try again.'),
            1, 1, 'w-error');
        return 1;
    }

    # run_cmd() does not die when the child fails; it returns its exit status.
    # A non-zero code means asbru_conn could not build the command line (e.g.
    # 'Unable to find entry'). Show the generic error rather than an empty or
    # ciphertext-risk info box, and keep asbru_conn's stderr - which can carry
    # connection details - on STDERR only, never in the user dialog.
    if (!defined $ccode || $ccode != 0) {
        my $why = (defined $cerr && length $cerr) ? $cerr : 'no stderr from asbru_conn';
        chomp $why;
        print STDERR "ERROR: Get Command line: asbru_conn exited with code "
            . (defined $ccode ? $ccode : 'undef') . ": $why\n";
        _wMessage($$self{_WINDOWEDIT},
            _t('ERROR: Could not get the command line. Please try again.'),
            1, 1, 'w-error');
        return 1;
    }

    # Escape: the command line comes from asbru_conn and may carry markup
    # characters (<, &, ") that set_markup would otherwise parse.
    _wMessage($$self{_WINDOWEDIT}, __($cmd // ''), 1, 1, 'w-info');
    return 1;
}

sub _updateGUIPreferences {
    my $self = shift;
    my $uuid = $$self{_UUID};

    # Lazy-crypt: this editor shows the connection's password, passphrase,
    # expect-send and hidden variable values in clear text; decrypt them in
    # place (idempotent - fields without a _crypt marker are left untouched).
    # The save path re-encrypts via cipher_pending(), so the live cfg stays lazy.
    PACCryptStore::decrypt_env($$self{_CFG}, $uuid);

    ####################################
    # General options
    ####################################

    if (!defined $$self{_CFG}{'environments'}{$uuid}{'use proxy'}) {
        $$self{_CFG}{'environments'}{$uuid}{'use proxy'} = 0;
    }
    # Test for missing folders, wrong migrations paths, alternate config paths
    if (!$$self{_CFG}{'environments'}{$uuid}{'session logs folder'} || !-d $$self{_CFG}{'environments'}{$uuid}{'session logs folder'}) {
        $$self{_CFG}{'environments'}{$uuid}{'session logs folder'} = "$CFG_DIR/session_logs";
    }
    _($self, 'rbUseProxyIfCFG')->set_active($$self{_CFG}{'environments'}{$uuid}{'use proxy'} == 0);
    _($self, 'rbUseProxyAlways')->set_active($$self{_CFG}{'environments'}{$uuid}{'use proxy'} == 1);
    _($self, 'rbUseProxyNever')->set_active($$self{_CFG}{'environments'}{$uuid}{'use proxy'} == 2);
    _($self, 'rbUseProxyJump')->set_active($$self{_CFG}{'environments'}{$uuid}{'use proxy'} == 3);
    _($self, 'vboxCfgManualProxyConnOptions')->set_sensitive(_($self, 'rbUseProxyAlways')->get_active());
    # SOCKS Proxy
    _($self, 'entryCfgProxyConnIP')->set_text($$self{_CFG}{'environments'}{$uuid}{'proxy ip'} // '');
    _($self, 'entryCfgProxyConnPort')->set_value($$self{_CFG}{'environments'}{$uuid}{'proxy port'} // 8080);
    _($self, 'entryCfgProxyConnUser')->set_text($$self{_CFG}{'environments'}{$uuid}{'proxy user'} // '');
    _($self, 'entryCfgProxyConnPassword')->set_text($$self{_CFG}{'environments'}{$uuid}{'proxy pass'} // '');
    # Jump Server
    _($self, 'entryCfgJumpConnIP')->set_text($$self{_CFG}{'environments'}{$uuid}{'jump ip'} // '');
    _($self, 'entryCfgJumpConnPort')->set_range(0, 65536);
    _($self, 'entryCfgJumpConnPort')->set_value($$self{_CFG}{'environments'}{$uuid}{'jump port'} // 22);
    _($self, 'entryCfgJumpConnUser')->set_text($$self{_CFG}{'environments'}{$uuid}{'jump user'} // '');
    _($self, 'entryCfgJumpConnPass')->set_text($$self{_CFG}{'environments'}{$uuid}{'jump pass'} // '');
    _($self, 'chkPseudoJumpServer')->set_active($$self{_CFG}{'environments'}{$uuid}{'pseudo jump'} // 0);
    if ((defined $$self{_CFG}{'environments'}{$uuid}{'jump key'})&&($$self{_CFG}{'environments'}{$uuid}{'jump key'} ne '')) {
        _($self, 'entryCfgJumpConnKey')->set_uri("file://$$self{_CFG}{'environments'}{$uuid}{'jump key'}");
    } else {
        _($self, 'entryCfgJumpConnKey')->set_uri("file://$ENV{'HOME'}");
        _($self, 'entryCfgJumpConnKey')->unselect_uri("file://$ENV{'HOME'}");
    }
    _($self, 'vboxJumpCfgOptions')->set_sensitive(_($self, 'rbUseProxyJump')->get_active());

    _($self, 'cbEditUseSudo')->set_active($$self{_CFG}{'environments'}{$uuid}{'use sudo'});
    _($self, 'cbEditSaveSessionLogs')->set_active($$self{_CFG}{'environments'}{$uuid}{'save session logs'});
    _($self, 'cbEditPrependCommand')->set_active($$self{_CFG}{'environments'}{$uuid}{'use prepend command'} // 0);
    _($self, 'entryEditPrependCommand')->set_text($$self{_CFG}{'environments'}{$uuid}{'prepend command'} // '');
    _($self, 'entryEditPrependCommand')->set_sensitive(_($self, 'cbEditPrependCommand')->get_active());
    _($self, 'cbEditPostpendCommand')->set_active($$self{_CFG}{'environments'}{$uuid}{'use postpend command'} // 0);
    _($self, 'entryEditPostpendCommand')->set_text($$self{_CFG}{'environments'}{$uuid}{'postpend command'} // '');
    _($self, 'entryEditPostpendCommand')->set_sensitive(_($self, 'cbEditPostpendCommand')->get_active());
    _($self, 'cbCfgQuoteCommand')->set_active($$self{_CFG}{'environments'}{$uuid}{'quote command'} // 0);
    _($self, 'cbCfgQuoteCommand')->set_sensitive(_($self, 'cbEditPrependCommand')->get_active());
    _($self, 'cbCfgQuotePostCommand')->set_active($$self{_CFG}{'environments'}{$uuid}{'quotepost command'} // 0);
    _($self, 'cbCfgQuotePostCommand')->set_sensitive(_($self, 'cbEditPostpendCommand')->get_active());
    _($self, 'vboxEditSaveSessionLogs')->set_sensitive($$self{_CFG}{'environments'}{$uuid}{'save session logs'});
    _($self, 'entryEditLogFileName')->set_text($$self{_CFG}{'environments'}{$uuid}{'session log pattern'});
    _($self, 'btnEditSaveSessionLogs')->set_current_folder($$self{_CFG}{'environments'}{$uuid}{'session logs folder'});
    _($self, 'spEditSaveSessionLogs')->set_value($$self{_CFG}{'environments'}{$uuid}{'session logs amount'} // 10);
    _($self, 'entryUserPassphrase')->set_text($$self{_CFG}{'environments'}{$uuid}{'passphrase user'} // '');
    _($self, 'entryPassphrase')->set_text($$self{_CFG}{'environments'}{$uuid}{'passphrase'} // '');
    if  (($$self{_CFG}{'environments'}{$uuid}{'public key'})&&(!-d $$self{_CFG}{'environments'}{$uuid}{'public key'})&& (-e $$self{_CFG}{'environments'}{$uuid}{'public key'})) {
        _($self, 'fileCfgPublicKey')->set_uri("file://$$self{_CFG}{'environments'}{$uuid}{'public key'}");
    } else {
        _($self, 'fileCfgPublicKey')->set_uri("file://$ENV{'HOME'}");
        _($self, 'fileCfgPublicKey')->unselect_uri("file://$ENV{'HOME'}");
    }
    _($self, 'entryIP')->set_text($$self{_CFG}{'environments'}{$uuid}{'ip'});
    _($self, 'entryPort')->set_value($$self{_CFG}{'environments'}{$uuid}{'port'});
    my $cfg_user = $$self{_CFG}{'environments'}{$uuid}{'user'} // '';
    if ($cfg_user eq '' && ($$self{_CFG}{'environments'}{$uuid}{'auth type'} // '') ne 'publickey') {
        # No user configured: default to the current local account.
        $cfg_user = _currentUsername();
    }
    _($self, 'entryUser')->set_text($cfg_user);
    _($self, 'entryPassword')->set_text($$self{_CFG}{'environments'}{$uuid}{'pass'});
    _($self, 'cbCfgAuthFallback')->set_active(! $$self{_CFG}{'environments'}{$uuid}{'auth fallback'});
    _($self, 'comboMethod')->set_active($$self{_METHODS}{$$self{_CFG}{'environments'}{$uuid}{'method'}}{'position'} // 4);
    require PACIcons; my $img_method = PACIcons::icon_image($$self{_CFG}{'environments'}{$uuid}{'method'}, 'asbru-' . $$self{_CFG}{'environments'}{$uuid}{'method'}); _($self, 'imageMethod')->set_from_pixbuf($img_method->get_pixbuf) if $img_method->get_storage_type eq 'pixbuf';
    # F2: the card's single TITLE field shows the node name; name wins over a
    # legacy divergent title, which converges on save.
    my $card_title = ($$self{_CFG}{'environments'}{$uuid}{'name'} // '') ne ''
        ? $$self{_CFG}{'environments'}{$uuid}{'name'}
        : ($$self{_CFG}{'environments'}{$uuid}{'title'} // '');
    _($self, 'entryTabWindowTitle')->set_text($card_title);
    _($self, 'cbEditSendString')->set_active($$self{_CFG}{'environments'}{$uuid}{'send string active'});
    _($self, 'hboxEditSendString')->set_sensitive($$self{_CFG}{'environments'}{$uuid}{'send string active'});
    _($self, 'cbEditSendStringIntro')->set_active($$self{_CFG}{'environments'}{$uuid}{'send string intro'});
    _($self, 'cbSendStringOnlyWhenIdle')->set_active($$self{_CFG}{'environments'}{$uuid}{'send string only when idle'});
    _($self, 'entryEditSendString')->set_text($$self{_CFG}{'environments'}{$uuid}{'send string txt'} // '');
    _($self, 'entryEditSendStringSeconds')-> set_value($$self{_CFG}{'environments'}{$uuid}{'send string every'} // 0);
    _($self, 'cbCfgAutoreconnect')->set_active($$self{_CFG}{'environments'}{$uuid}{'autoreconnect'} // 0);
    _($self, 'cbCfgStartupLaunch')->set_active($$self{_CFG}{'environments'}{$uuid}{'startup launch'} // 0);
    _($self, 'sbCfgSendSlow')->set_value($$self{_CFG}{'environments'}{$uuid}{'send slow'} // 0);
    _($self, 'cbAutossh')->set_active($$self{_CFG}{'environments'}{$uuid}{'autossh'} // 0);
    _($self, 'entryUUID')->set_text($uuid);
    _($self, 'cbCfgRemoveCtrlChars')->set_active($$self{_CFG}{'environments'}{$uuid}{'remove control chars'});
    _($self, 'cbCfgLogTimestamp')->set_active($$self{_CFG}{'environments'}{$uuid}{'log timestamp'});

    # Populate 'comboStartScript' combobox
    _($self, 'comboStartScript')->remove_all();
    my $i = my $j = -1;
    foreach my $script (sort {lc($a) cmp lc($b)} $PACMain::FUNCS{_SCRIPTS}->scriptsList) {
        ++$i;
        _($self, 'comboStartScript')->append_text($script);
        next unless defined $$self{_CFG}{'environments'}{$uuid}{'startup script name'};
        $$self{_CFG}{'environments'}{$uuid}{'startup script name'} eq $script and $j = $i;
    }
    _($self, 'comboStartScript')->set_active($j >= 0 ? $j : ($i >= 0 ? 0 : -1) );
    _($self, 'comboStartScript')->set_sensitive(($$self{_CFG}{'environments'}{$uuid}{'startup script'} // 0) && ($j >= 0) );
    _($self, 'cbStartScript')->set_active(($$self{_CFG}{'environments'}{$uuid}{'startup script'} // 0) && ($j >= 0) );


    if (_($self, 'rbCfgAuthPublicKey')->get_active()) {
        _($self, 'entryPassphrase')->get_chars(0, -1) or _($self, 'entryPassphrase')->set_text(_($self, 'entryPassword')->get_chars(0, -1) );
    }

    ##################
    # Specific options
    ##################
    $$self{_SPECIFIC}->update($$self{_CFG}{'environments'}{$uuid});
    $$self{_TERMOPTS}->update($$self{_CFG}{'environments'}{$uuid}{'terminal options'});
    $$self{_VARIABLES}->update($$self{_CFG}{'environments'}{$uuid}{'variables'});
    $$self{_PRE_EXEC}->update($$self{_CFG}{'environments'}{$uuid}{'local before'}, $$self{_CFG}{'environments'}{$uuid}{'variables'});
    $$self{_POST_EXEC}->update($$self{_CFG}{'environments'}{$uuid}{'local after'}, $$self{_CFG}{'environments'}{$uuid}{'variables'});
    $$self{_MACROS}->update($$self{_CFG}{'environments'}{$uuid}{'macros'}, $$self{_CFG}{'environments'}{$uuid}{'variables'}, 'remote', $uuid);
    $$self{_LOCAL_EXEC}->update($$self{_CFG}{'environments'}{$uuid}{'local connected'}, $$self{_CFG}{'environments'}{$uuid}{'variables'}, 'local', $uuid);
    _($self, 'frameExpect')->set_sensitive(! _($self, 'rbCfgAuthManual')->get_active());
    _($self, 'labelExpect')->set_sensitive(! _($self, 'rbCfgAuthManual')->get_active());
    $$self{_EXPECT_EXEC}->update($$self{_CFG}{'environments'}{$uuid}{'expect'}, $$self{_CFG}{'environments'}{$uuid}{'variables'});

    &{$$self{_METHODS}{_($self, 'comboMethod')->get_active_text()}{'updateGUI'}}($$self{_CFG}{'environments'}{$$self{_UUID}});

    ##########################################################################################################
    $$self{_WINDOWEDIT}->show_all(); # Without this line, $$self{_SPECIFIC} widgets WILL NOT BE SHOWN!!!!!!!!!
    $$self{_WINDOWEDIT}->present();
    ##########################################################################################################
    _($self, 'rbCfgAuthUserPass')->set_active($$self{_CFG}{'environments'}{$uuid}{'auth type'} eq 'userpass');
    _($self, 'rbCfgAuthPublicKey')->set_active($$self{_CFG}{'environments'}{$uuid}{'auth type'} eq 'publickey');
    _($self, 'rbCfgAuthManual')->set_active($$self{_CFG}{'environments'}{$uuid}{'auth type'} eq 'manual');
    $self->__checkRBAuth();

    if ($$self{_CFG}{'environments'}{$uuid}{'_protected'}) {
    require PACIcons; my $img_prot = PACIcons::icon_image('protected','asbru-protected'); _($self, 'imgProtectedEdit')->set_from_pixbuf($img_prot->get_pixbuf) if $img_prot->get_storage_type eq 'pixbuf';
        _($self, 'btnSaveEdit')->set_sensitive(0);
        _($self, 'lblProtectedEdit')->set_markup(_t('Connection is <b><span foreground="#E60023">PROTECTED</span></b> against changes. You <b>can not</b> save changes.'));
    } else {
    require PACIcons; my $img_unprot = PACIcons::icon_image('lock_off','asbru-unprotected'); _($self, 'imgProtectedEdit')->set_from_pixbuf($img_unprot->get_pixbuf) if $img_unprot->get_storage_type eq 'pixbuf';
        _($self, 'btnSaveEdit')->set_sensitive(1);
        _($self, 'lblProtectedEdit')->set_markup(_t('Connection is <b><span foreground="#04C100">UNPROTECTED</span></b> against changes. You <b>can</b> save changes.'));
    }

    # Show Jump options in network settings (only for SSH method)
    if ($$self{_CFG}{'environments'}{$uuid}{'method'} =~ /SSH|SFTP/i) {
        # Control SSH capabilities
    my ($ssh, $e, $c) = PACUtils::run_cmd({ argv => ['ssh','-V'] });
        $ssh =~ s/\n//g;
        $ssh =~ s/[ \t][ \t]+/ /g;
        if ($ssh =~ /-J /) {
            # Enable Jump Host
            _($self, 'rbUseProxyJump')->set_tooltip_text(_t("If selected, use a jump host for this connection.\n\nAn alternative to SSH tunneling to access internal machines through gateway."));
        } else {
            # Jump Host cannot be used, will need to create a SSH tunnel to simulate
            _($self, 'rbUseProxyJump')->set_tooltip_text(_t("If selected, use a SSH tunnel to simulate a jump host for this connection."));
        }
        _($self, 'vboxJumpCfg')->set_visible(1);
        _($self, 'rbUseProxyJump')->set_sensitive(1);
        _($self, 'vboxJumpCfgOptions')->set_sensitive(_($self, 'rbUseProxyJump')->get_active());
    } elsif ($$self{_CFG}{'environments'}{$uuid}{'method'} =~ /VNC|RDP/) {
        _($self, 'vboxJumpCfg')->set_visible(1);
        _($self, 'rbUseProxyJump')->set_sensitive(1);
        _($self, 'rbUseProxyJump')->set_tooltip_text(_t("If selected, use a SSH tunnel to simulate a jump host for this connection."));
        _($self, 'vboxJumpCfgOptions')->set_sensitive(_($self, 'rbUseProxyJump')->get_active());
    } else {
        _($self, 'vboxJumpCfg')->set_visible(0);
        _($self, 'rbUseProxyJump')->set_sensitive(0);
        _($self, 'vboxJumpCfgOptions')->set_sensitive(0);
    }

    _updateCfgProxyKeePass($self);

    return 1;
}

sub _saveConfiguration {
    my $self = shift;
    my $uuid = $$self{_UUID};

    ##################################################################################
    # Before saving, check that the data is valid/enough for this connection method...
    ##################################################################################
    my @faults = &{$$self{_METHODS}{_($self, 'comboMethod')->get_active_text()}{'checkCFG'}}($$self{_CFG}{'environments'}{$$self{_UUID}});
    $$self{_SPECIFIC}->get_cfg =~ /^CONFIG ERROR: (.+)/go and push(@faults, $1);
    if (scalar(@faults) ) {
        _wMessage($$self{_WINDOWEDIT}, _t('<b>Please, check:</b>') . "\n\n" . (join("\n", @faults) ) . "\n\n" . _t('<b>before saving this connection data!!</b>'));
        return 0;
    }

    # Check if proxy ip and port are defined in case "force use proxy" is checked
    if ((_($self, 'rbUseProxyAlways')->get_active() == 1) && (!_($self,'entryCfgProxyConnIP')->get_chars(0,-1) || ! _($self, 'entryCfgProxyConnPort')->get_chars(0,-1))) {
        _wMessage($$self{_WINDOWEDIT}, _t("<b>Please, check:</b>\n\nSOCKS IP / PORT can't be empty\n\n<b>before saving this connection data!!</b>"));
        return 0;
    }

    ##############################
    # IP, Port, User, Pass, ...
    ##############################

    if (_($self, 'rbUseProxyIfCFG')->get_active()) {
        $$self{_CFG}{'environments'}{$uuid}{'use proxy'} = 0;
    } elsif (_($self, 'rbUseProxyAlways')->get_active()) {
        $$self{_CFG}{'environments'}{$uuid}{'use proxy'} = 1;
    } elsif (_($self, 'rbUseProxyJump')->get_active()) {
        $$self{_CFG}{'environments'}{$uuid}{'use proxy'} = 3;
    } else {
        $$self{_CFG}{'environments'}{$uuid}{'use proxy'} = 2;
    }
    # SOCKS Proxy
    $$self{_CFG}{'environments'}{$uuid}{'proxy ip'} = _($self, 'entryCfgProxyConnIP')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'proxy port'} = _($self, 'entryCfgProxyConnPort')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'proxy user'} = _($self, 'entryCfgProxyConnUser')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'proxy pass'} = _($self, 'entryCfgProxyConnPassword')->get_chars(0, -1);
    # Jump server
    $$self{_CFG}{'environments'}{$uuid}{'jump ip'} = _($self, 'entryCfgJumpConnIP')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'jump port'} = _($self, 'entryCfgJumpConnPort')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'jump user'} = _($self, 'entryCfgJumpConnUser')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'jump pass'} = _($self, 'entryCfgJumpConnPass')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'pseudo jump'} = _($self, 'chkPseudoJumpServer')->get_active();
    if (_($self, 'rbCfgAuthUserPass')->get_active()) {
        $$self{_CFG}{'environments'}{$uuid}{'auth type'} = 'userpass';
    } elsif (_($self, 'rbCfgAuthPublicKey')->get_active()) {
        $$self{_CFG}{'environments'}{$uuid}{'auth type'} = 'publickey';
    } elsif (_($self, 'rbCfgAuthManual')->get_active()) {
        $$self{_CFG}{'environments'}{$uuid}{'auth type'} = 'manual';
    }
    if ($$self{_CFG}{'environments'}{$uuid}{'use proxy'} == 3) {
        $$self{_CFG}{'environments'}{$uuid}{'jump key'} = _($self, 'entryCfgJumpConnKey')->get_filename() // '';
    } else {
        $$self{_CFG}{'environments'}{$uuid}{'jump key'} = '';
    }


    $$self{_CFG}{'environments'}{$uuid}{'passphrase user'} = _($self, 'entryUserPassphrase')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'passphrase'} = _($self, 'entryPassphrase')->get_chars(0, -1);
    my $keyfile = _($self, 'fileCfgPublicKey')->get_filename();
    if  (($keyfile)&&(!-d $keyfile)&& (-e $keyfile)) {
        $$self{_CFG}{'environments'}{$uuid}{'public key'} = $keyfile;
    } else {
        $$self{_CFG}{'environments'}{$uuid}{'public key'} = '';
    }
    $$self{_CFG}{'environments'}{$uuid}{'use prepend command'} = _($self, 'cbEditPrependCommand')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'prepend command'} = _($self, 'entryEditPrependCommand')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'use postpend command'} = _($self, 'cbEditPostpendCommand')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'postpend command'} = _($self, 'entryEditPostpendCommand')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'quote command'} = _($self, 'cbCfgQuoteCommand')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'quotepost command'} = _($self, 'cbCfgQuotePostCommand')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'use sudo'} = _($self, 'cbEditUseSudo')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'save session logs'} = _($self, 'cbEditSaveSessionLogs')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'session log pattern'} = _($self, 'entryEditLogFileName')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'session logs folder'} = _($self, 'btnEditSaveSessionLogs')->get_current_folder();
    $$self{_CFG}{'environments'}{$uuid}{'session logs amount'} = _($self, 'spEditSaveSessionLogs')->get_text();
    $$self{_CFG}{'environments'}{$uuid}{'ip'} = _($self, 'entryIP')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'port'} = _($self, 'entryPort')->get_chars(0, -1);
    my $cfg_user = _($self, 'entryUser')->get_chars(0, -1);
    if ($cfg_user eq '') {
        # Empty user name means "use the current local user".
        $cfg_user = _currentUsername();
    }
    $$self{_CFG}{'environments'}{$uuid}{'user'} = $cfg_user;
    $$self{_CFG}{'environments'}{$uuid}{'pass'} = _($self, 'entryPassword')->get_property('text');
    $$self{_CFG}{'environments'}{$uuid}{'method'} = _($self, 'comboMethod')->get_active_text();
    # F2: the card's single TITLE field is the node name.  Write 'name' and
    # 'title' together (asbru_conn reads them as separate values) and keep an
    # auto-generated description in sync.  An empty field never clears the
    # name: it leaves the current name/title untouched.  Quick Connect is a
    # throwaway placeholder node, so it keeps its legacy title-only write.
    my $card_title = _($self, 'entryTabWindowTitle')->get_chars(0, -1);
    $card_title =~ s/^\s+//go;
    $card_title =~ s/\s+$//go;
    my $old_name = $$self{_CFG}{'environments'}{$uuid}{'name'};
    my $renamed = 0;
    if ($uuid eq '__PAC__QUICK__CONNECT__') {
        $$self{_CFG}{'environments'}{$uuid}{'title'} = $card_title ne '' ? $card_title : ($old_name // '');
    } elsif ($card_title ne '') {
        $$self{_CFG}{'environments'}{$uuid}{'name'} = $card_title;
        $$self{_CFG}{'environments'}{$uuid}{'title'} = $card_title;
        _syncAutoDescription($$self{_CFG}, $uuid, $old_name);
        $renamed = (!defined $old_name || $old_name ne $card_title);
    }
    $$self{_CFG}{'environments'}{$uuid}{'auth fallback'} = ! _($self, 'cbCfgAuthFallback')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'send string active'} = _($self, 'cbEditSendString')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'send string txt'} = _($self, 'entryEditSendString')->get_chars(0,-1);
    $$self{_CFG}{'environments'}{$uuid}{'send string intro'} = _($self, 'cbEditSendStringIntro')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'send string only when idle'} = _($self, 'cbSendStringOnlyWhenIdle')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'send string every'} = _($self, 'entryEditSendStringSeconds')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'autoreconnect'} = _($self, 'cbCfgAutoreconnect')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'startup launch'} = _($self, 'cbCfgStartupLaunch')->get_active();
    $$self{_CFG}{'environments'}{$uuid}{'send slow'} = _($self, 'sbCfgSendSlow')->get_chars(0, -1);
    $$self{_CFG}{'environments'}{$uuid}{'startup script'} = _($self, 'cbStartScript')->get_active && _($self, 'comboStartScript')->get_active_text;
    $$self{_CFG}{'environments'}{$uuid}{'startup script name'} = _($self, 'comboStartScript')->get_active_text;
    $$self{_CFG}{'environments'}{$uuid}{'autossh'} = _($self, 'cbAutossh')->get_active;
    $$self{_CFG}{'environments'}{$uuid}{'remove control chars'} = _($self, 'cbCfgRemoveCtrlChars')->get_active;
    $$self{_CFG}{'environments'}{$uuid}{'log timestamp'} = _($self, 'cbCfgLogTimestamp')->get_active;

    # Remove lefovers from user in : network connections and authentication
    if ($$self{_CFG}{'environments'}{$uuid}{'auth type'} eq 'userpass') {
        $$self{_CFG}{'environments'}{$uuid}{'passphrase user'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'passphrase'} = '';
    } elsif ($$self{_CFG}{'environments'}{$uuid}{'auth type'} eq 'publickey') {
        $$self{_CFG}{'environments'}{$uuid}{'user'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'pass'} = '';
    } else {
        $$self{_CFG}{'environments'}{$uuid}{'passphrase user'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'passphrase'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'pass'} = '';
    }

    if ($$self{_CFG}{'environments'}{$uuid}{'use proxy'} == 1) {
        # Use proxy
        $$self{_CFG}{'environments'}{$uuid}{'jump ip'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'jump user'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'jump pass'} = '';
    } elsif ($$self{_CFG}{'environments'}{$uuid}{'use proxy'} == 3) {
        # Jump Server
        $$self{_CFG}{'environments'}{$uuid}{'proxy ip'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'proxy user'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'proxy pass'} = '';
    } else {
        # Global or direct connection
        $$self{_CFG}{'environments'}{$uuid}{'proxy ip'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'proxy user'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'proxy pass'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'jump ip'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'jump user'} = '';
        $$self{_CFG}{'environments'}{$uuid}{'jump pass'} = '';
    }
    ##################
    # Other options...
    ##################
    $$self{_CFG}{'environments'}{$uuid}{'options'} = $$self{_SPECIFIC}->get_cfg();
    $$self{_CFG}{'environments'}{$uuid}{'connection options'} = $$self{_SPECIFIC}->get_cfg_array();
    $$self{_CFG}{'environments'}{$uuid}{'terminal options'} = $$self{_TERMOPTS}->get_cfg();
    $$self{_CFG}{'environments'}{$uuid}{'variables'} = $$self{_VARIABLES}->get_cfg();
    $$self{_CFG}{'environments'}{$uuid}{'local before'} = $$self{_PRE_EXEC}->get_cfg();
    $$self{_CFG}{'environments'}{$uuid}{'local after'} = $$self{_POST_EXEC}->get_cfg();
    $$self{_CFG}{'environments'}{$uuid}{'expect'} = $$self{_EXPECT_EXEC}->get_cfg();
    $$self{_CFG}{'environments'}{$uuid}{'macros'} = $$self{_MACROS}->get_cfg();
    $$self{_CFG}{'environments'}{$uuid}{'local connected'} = $$self{_LOCAL_EXEC}->get_cfg();

    $$self{_CFG}{'environments'}{$uuid}{'embed'} = $$self{_SPECIFIC}->embed();

    return 1 if $$self{_IS_NEW} eq 'quick';

    $PACMain::FUNCS{_MAIN}->_setCFGChanged(1);

    # Send a signal to every started terminal for this $uuid to realize the new CFG
    map {eval {$$_{'terminal'}->_updateCFG;};} (values %PACMain::RUNNING);

    # Update the connection icon
    my $selection = $PACMain::FUNCS{_MAIN}{_GUI}{treeConnections}->get_selection();
    my $modelsort = $PACMain::FUNCS{_MAIN}{_GUI}{treeConnections}->get_model();
    my $model = $modelsort->get_model();
    my ($path) = _getSelectedRows($selection);

    $model->set($modelsort->convert_iter_to_child_iter($modelsort->get_iter($path) ), 0, $$self{_METHODS}{$$self{_CFG}{'environments'}{$uuid}{'method'}}{'icon'});

    # F2: a rename through the card must refresh the tree label, the tray
    # menu and the description pane, not just the method icon.
    if ($renamed) {
        my $tree = $PACMain::FUNCS{_MAIN}{_GUI}{treeConnections};
        my $node_path = $tree->_getPath($uuid);
        if (defined $node_path) {
            my $node_modelsort = $tree->get_model();
            my $node_model = $node_modelsort->get_model();
            $node_model->set($node_modelsort->convert_iter_to_child_iter($node_modelsort->get_iter($node_path)), 1,
                $PACMain::FUNCS{_MAIN}->__treeBuildNodeName($uuid));
        }
        $PACMain::FUNCS{_TRAY}->set_tray_menu();
        $PACMain::FUNCS{_MAIN}->_updateGUIWithUUID($uuid);
    }

    return 1;
}

sub _closeConfiguration {
    my $self = shift;

    $$self{_WINDOWEDIT}->hide();
}

sub _updateCfgProxyKeePass {
    my $self = shift;

    _($self, 'btnEditNetworkSettingsCheckKPX')->set_sensitive($$self{'_CFG'}{'defaults'}{'keepass'}{'use_keepass'} && (_($self, 'rbUseProxyAlways')->get_active() || _($self, 'rbUseProxyJump')->get_active()));
}

# END: Define PRIVATE CLASS functions
###################################################################

1;
