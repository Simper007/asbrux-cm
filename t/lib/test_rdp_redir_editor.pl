#!/usr/bin/perl
#
# Editor integration tests for the default RDP disk redirect (PACRdpRedir).
#
# Covers the widget side of PACMethod_xfreerdp / PACMethod_rdesktop:
#   - the default $HOME/RDP share is shown for a connection without an
#     explicit redirect and its directory is created (mode 0700);
#   - an explicit redirect is never augmented with the default record;
#   - the '+' button picks the next free share name (USER, USER2, ...);
#   - deleting a record does not re-inject the default;
#   - the _suppressRedirDefault flag keeps a rebuilt config clean.
#
# HOME/USER are localized to a temp directory, so the real ~/RDP is never
# touched and no user-facing program is launched.
#
# Usage:
#   DISPLAY=:0 prove -Ilib t/lib/test_rdp_redir_editor.pl
#

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use File::Temp qw(tempdir);

# Skip if no display (the method editors initialize Gtk3)
if (!$ENV{DISPLAY} && !$ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (the method editors initialize Gtk3)';
}

use lib "$Bin/../../lib", "$Bin/../../lib/ex", "$Bin/../../lib/method";

use Gtk3 '-init';
require PACMethod_xfreerdp;
require PACMethod_rdesktop;

for my $case (
    [ 'PACMethod_xfreerdp', ' /cert:ignore /drive:workdir,%s/workdir' ],
    [ 'PACMethod_rdesktop',  qq{ -5 -r disk:workdir="%s/workdir"} ],
) {
    my ($mod, $explicit_tpl) = @$case;

    # Localize HOME/USER per module: the tests must never see (or create) the
    # real ~/RDP, and each module gets a fresh home so the "directory not
    # created for explicit config" check is independent of the other module.
    my $home = tempdir(CLEANUP => 1);
    local $ENV{HOME} = $home;
    local $ENV{USER} = 'redir';

    my $default_path = "$home/RDP";
    # Explicit redirect under the temp home; created so the folder choosers
    # open on an existing path.
    my $explicit_path = "$home/workdir";
    mkdir $explicit_path, 0700 or die "mkdir $explicit_path: $!";
    my $explicit = sprintf($explicit_tpl, $home);

    my $container = Gtk3::VBox->new(0, 0);
    my $obj = $mod->new($container);

    # Explicit configuration: no default record on top of it, and the default
    # directory is not created for a non-default path.
    $obj->update($explicit);
    is(scalar @{ $obj->{listRedir} }, 1, "$mod: explicit record kept without default injection");
    is($obj->{listRedir}[0]{entryRedirShare}->get_chars(0, -1), 'workdir', "$mod: explicit share shown");
    ok(!-d $default_path, "$mod: default directory not created for explicit config");

    # Empty configuration: the default ~/RDP share appears and is created.
    $obj->update('');
    is(scalar @{ $obj->{listRedir} }, 1, "$mod: default record shown for empty config");
    is($obj->{listRedir}[0]{entryRedirShare}->get_chars(0, -1), 'redir', "$mod: default share is USER");
    is($obj->{listRedir}[0]{fcForwardPath}->get_uri, "file://$default_path", "$mod: default path is HOME/RDP");
    ok(-d $default_path, "$mod: default share directory created");
    is((stat $default_path)[2] & 0777, 0700, "$mod: default share directory mode is 0700");

    # get_cfg round-trips the widget state back into an options string.
    my $cfg_out = $obj->get_cfg;
    if ($mod eq 'PACMethod_xfreerdp') {
        like($cfg_out, qr{/drive:redir,\Q$default_path\E}, "$mod: get_cfg keeps the default record");
    } else {
        like($cfg_out, qr{-r disk:redir="\Q$default_path\E"}, "$mod: get_cfg keeps the default record");
    }

    # The '+' button adds the next free share name: the default entry already
    # occupies 'redir', so the new record must be 'redir2'.
    $obj->{gui}{btnadd}->signal_emit('clicked');
    is(scalar @{ $obj->{listRedir} }, 2, "$mod: '+' adds a second record");
    is($obj->{listRedir}[1]{entryRedirShare}->get_chars(0, -1), 'redir2', "$mod: '+' avoids the duplicate share name");

    # Deleting the default record keeps it deleted (no re-injection).
    $obj->{listRedir}[0]{btn}->signal_emit('clicked');
    is(scalar @{ $obj->{listRedir} }, 1, "$mod: delete removes one record");
    is($obj->{listRedir}[0]{entryRedirShare}->get_chars(0, -1), 'redir2', "$mod: remaining record is the added one");

    # The suppression flag (used by the internal update() callers) prevents
    # the injection entirely.
    $obj->{_suppressRedirDefault} = 1;
    $obj->update('');
    is(scalar @{ $obj->{listRedir} }, 0, "$mod: suppression flag prevents injection");
    $obj->{_suppressRedirDefault} = 0;
}

done_testing();
