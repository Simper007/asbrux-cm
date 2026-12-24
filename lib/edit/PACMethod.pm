package PACMethod;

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

# Standard
use strict;
use warnings;

use FindBin qw ($RealBin $Bin $Script);

# GTK
use Gtk3 '-init';

use PACUtils;

# END: Import Modules
###################################################################

###################################################################
# Define GLOBAL CLASS variables

our $CONTAINER;      # Shared method-widget VBox; built on first use (see _build_methods)
my %METHODS;         # Method label -> method object; built on first use (see _build_methods)
my $METHODS_BUILT = 0;

no strict 'refs'; # Trick or treat!! ;)

# The shared container and every connection-method helper are built lazily on
# first use instead of at module load. Instantiating the helpers creates a large
# GTK widget tree, and doing that while this module is merely being compiled
# (for example under `perl -c`, or where no display is connected yet) aborts the
# process with a fatal GtkStyleContext error. PACEdit constructs a PACMethod
# object before touching $PACMethod::CONTAINER, so the lazy build is always
# complete by the time the container is used.
sub _build_methods {
    return if $METHODS_BUILT;

    $CONTAINER = Gtk3::VBox->new(0, 0);

    eval {require "$RealBin/lib/method/PACMethod_generic.pm";}; die $@ if $@;
    $METHODS{'Generic Command'} = "PACMethod_generic"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_ssh.pm";}; die $@ if $@;
    $METHODS{'SSH'} = "PACMethod_ssh"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_mosh.pm";}; die $@ if $@;
    $METHODS{'MOSH'} = "PACMethod_mosh"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_cadaver.pm";}; die $@ if $@;
    $METHODS{'WebDAV'} = "PACMethod_cadaver"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_sftp.pm";}; die $@ if $@;
    $METHODS{'SFTP'} = "PACMethod_sftp"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_ftp.pm";}; die $@ if $@;
    $METHODS{'FTP'} = "PACMethod_ftp"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_telnet.pm";}; die $@ if $@;
    $METHODS{'Telnet'} = "PACMethod_telnet"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_cu.pm";}; die $@ if $@;
    $METHODS{'Serial (cu)'} = "PACMethod_cu"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_remote_tty.pm";}; die $@ if $@;
    $METHODS{'Serial (remote-tty)'} = "PACMethod_remote_tty"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_3270.pm";}; die $@ if $@;
    $METHODS{'IBM 3270/5250'} = "PACMethod_3270"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_rdesktop.pm";}; die $@ if $@;
    $METHODS{'RDP (rdesktop)'} = "PACMethod_rdesktop"->new($CONTAINER);

    eval {require "$RealBin/lib/method/PACMethod_xfreerdp.pm";}; die $@ if $@;
    $METHODS{'RDP (xfreerdp)'} = "PACMethod_xfreerdp"->new($CONTAINER);

    my ($vhelp, $vherr, $vhcode) = PACUtils::run_cmd({ argv => ['vncviewer','--help'], env => PACUtils::_external_env_hash() });
    # TigerVNC prints its help to stderr and exits non-zero, so inspect both streams.
    my $vinfo = ($vhelp // '') . ($vherr // '');
    my $vflavor = PACUtils::vncviewer_flavor($vinfo);
    my $tigervnc = ($vflavor eq 'TigerVNC') ? $vinfo : '';
    my $realvnc = ($vflavor eq 'RealVNC') ? $vinfo : '';

    if ($tigervnc) {
        # Use TigerVNC
        eval {require "$RealBin/lib/method/PACMethod_tigervnc.pm";}; die $@ if $@;
        $METHODS{'VNC'} = "PACMethod_tigervnc"->new($CONTAINER);
    } elsif ($realvnc) {
        # Use RealVNC
        eval {require "$RealBin/lib/method/PACMethod_realvnc.pm";}; die $@ if $@;
        $METHODS{'VNC'} = "PACMethod_realvnc"->new($CONTAINER);
    } else {
        # Other VNC
        eval {require "$RealBin/lib/method/PACMethod_vncviewer.pm";}; die $@ if $@;
        $METHODS{'VNC'} = "PACMethod_vncviewer"->new($CONTAINER);
    }

    # Mark the build complete only after every helper is in place, so a failed
    # build is retried by the next new() instead of exposing a half-built
    # container.
    $METHODS_BUILT = 1;
}

use strict 'refs'; # Here we go!

# END: Define GLOBAL CLASS variables
###################################################################

###################################################################
# START: Public class methods

sub new {
    my $class = shift;

    _build_methods();

    my $self = {};

    $self->{container} = $CONTAINER;

    $self->{_METHOD} = undef;
    $self->{_CFG} = undef;

    bless($self, $class);
    return $self;
}

sub change {
    my $self = shift;
    my $method = shift;
    my $cfg = shift;

    $$self{_METHOD} = $method;

    if (defined $cfg) {
        $$self{_CFG} = $cfg;
    }

    $$self{container}->foreach(sub {$_[0]->destroy;});
    $METHODS{$$self{_METHOD}}->_buildGUI();
    $METHODS{$$self{_METHOD}}->update($$self{_CFG}{'options'}, $$self{_CFG}{"$$self{_METHOD} options"});

    return 1;
}

sub update {
    my $self = shift;
    my $cfg = shift;

    $$self{_CFG} = $cfg;
    $$self{_METHOD} = $$self{_CFG}{method};
    $$self{_METHOD} =~ s/-/_/go;

    if (! defined $$self{_CFG}{method} || ! defined $METHODS{$$self{_METHOD}}) {
        _wMessage($PACMain::{FUNCS}{_MAIN}{_WINDOWEDIT}, sprintf(_t("Sorry, but connection <b>'%s'</b> of type <b>'%s'</b>, which is not supported in your actual system state.\nPlease, try installing the proper package providing that functionality."), $$self{_CFG}{'name'}, $$self{_CFG}{'method'}));
        return 0;
    }

    $METHODS{$$self{_METHOD}}->update($$self{_CFG}{'options'}, $$self{_CFG}{'connection options'});

    return 1;
}

sub get_cfg_array {
    return $METHODS{$_[0]{_METHOD}}->get_cfg_array();
}

sub get_cfg {
    return $METHODS{$_[0]{_METHOD}}->get_cfg();
}

sub embed {
    return $METHODS{$_[0]{_METHOD}}->embed();
}

# END: Public class methods
###################################################################


# END: Private functions definitions
###################################################################

1;
