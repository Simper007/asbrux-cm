#!/usr/bin/perl
#
# Editor integration tests for the default RDP disk redirect (PACRdpRedir).
#
# Covers the widget side of PACMethod_xfreerdp / PACMethod_rdesktop:
#   - the default $HOME/RDP share is shown for a connection without an
#     explicit redirect and its directory is created (mode 0700);
#   - an explicit redirect is never augmented with the default record, and
#     no directory is created for an explicit (non-default) path;
#   - the '+' button picks the next free share name (USER, USER2, ...) and
#     stays usable when USER is missing or unsafe (fallback 'share');
#   - a USER longer than the 8-char share limit is truncated;
#   - deleting a record does not re-inject the default;
#   - the _suppressRedirDefault flag keeps a rebuilt config clean.
#
# HOME/USER are localized to a temp directory and ASBRU_CFG to a temp
# directory as well, so the real ~/RDP and the real configuration are never
# touched. A stub xfreerdp on PATH keeps get_cfg() from spawning the real
# client (AGENTS.md: no real user-facing programs in tests).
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

# Stub xfreerdp BEFORE anything loads: get_cfg() runs
# PACUtils::xfreerdp_modernize_options(), which detects the installed client
# via which_cached('xfreerdp') + 'xfreerdp /version'. The stub reports a
# FreeRDP 3.x version so the detection is deterministic and no real program
# is spawned.
my $stubdir = tempdir(CLEANUP => 1);
{
    open(my $stub, '>', "$stubdir/xfreerdp") or die "open stub: $!";
    print {$stub} "#!/bin/sh\necho 'This is xfreerdp version 3.9.0'\nexit 0\n";
    close $stub or die "close stub: $!";
    chmod 0755, "$stubdir/xfreerdp";
}
local $ENV{PATH} = "$stubdir:" . ($ENV{PATH} // '');
# PACUtils reads ASBRU_CFG into $CFG_DIR at load time, so set it before the
# method modules (and PACUtils) are required.
local $ENV{ASBRU_CFG} = tempdir(CLEANUP => 1);

use Gtk3 '-init';
require PACMethod_xfreerdp;
require PACMethod_rdesktop;

for my $case (
    [ 'PACMethod_xfreerdp', ' /cert:ignore /drive:workdir,%s/other' ],
    [ 'PACMethod_rdesktop',  qq{ -5 -r disk:workdir="%s/other"} ],
) {
    my ($mod, $explicit_tpl) = @$case;

    # Localize HOME/USER per module: the tests must never see (or create) the
    # real ~/RDP, and each module gets a fresh home so the "directory not
    # created for explicit config" check is independent of the other module.
    my $home = tempdir(CLEANUP => 1);
    local $ENV{HOME} = $home;
    local $ENV{USER} = 'redir';

    my $default_path = "$home/RDP";
    # Explicit redirect pointing at a path that does NOT exist: the editor
    # must not create it (only the default path is ever created).
    my $explicit_path = "$home/other";
    my $explicit = sprintf($explicit_tpl, $home);

    my $container = Gtk3::VBox->new(0, 0);
    my $obj = $mod->new($container);

    # Explicit configuration: no default record on top of it, and no
    # directory is created for the explicit path.
    $obj->update($explicit);
    is(scalar @{ $obj->{listRedir} }, 1, "$mod: explicit record kept without default injection");
    is($obj->{listRedir}[0]{entryRedirShare}->get_chars(0, -1), 'workdir', "$mod: explicit share shown");
    ok(!-d $explicit_path, "$mod: explicit path not created by the editor");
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

# A USER longer than the 8-character FreeRDP share limit is truncated in the
# default record.
for my $mod ('PACMethod_xfreerdp', 'PACMethod_rdesktop') {
    my $home = tempdir(CLEANUP => 1);
    local $ENV{HOME} = $home;
    local $ENV{USER} = 'longusername';
    my $obj = $mod->new(Gtk3::VBox->new(0, 0));
    $obj->update('');
    is($obj->{listRedir}[0]{entryRedirShare}->get_chars(0, -1), 'longuser',
        "$mod: long USER truncated to the 8-char share limit");
}

# An unsafe USER (spaces, shell metacharacters, ...) blocks the default
# injection entirely; nothing is created.
for my $mod ('PACMethod_xfreerdp', 'PACMethod_rdesktop') {
    my $home = tempdir(CLEANUP => 1);
    local $ENV{HOME} = $home;
    local $ENV{USER} = 'a b';
    my $obj = $mod->new(Gtk3::VBox->new(0, 0));
    $obj->update('');
    is(scalar @{ $obj->{listRedir} }, 0, "$mod: unsafe USER blocks default injection");
    ok(!-d "$home/RDP", "$mod: no directory created for unsafe USER");
}

# Missing USER: no default record, but the '+' button still works and falls
# back to the 'share' base name.
for my $mod ('PACMethod_xfreerdp', 'PACMethod_rdesktop') {
    my $home = tempdir(CLEANUP => 1);
    local $ENV{HOME} = $home;
    local $ENV{USER};
    my $obj = $mod->new(Gtk3::VBox->new(0, 0));
    $obj->update('');
    is(scalar @{ $obj->{listRedir} }, 0, "$mod: missing USER shows no default record");
    $obj->{gui}{btnadd}->signal_emit('clicked');
    is(scalar @{ $obj->{listRedir} }, 1, "$mod: '+' still works without USER");
    is($obj->{listRedir}[0]{entryRedirShare}->get_chars(0, -1), 'share',
        "$mod: '+' falls back to the 'share' base name");
}

# Missing HOME: no default record, and the '+' button must not create a
# broken record either (an empty path would be dropped on save). The click
# is reported on STDERR instead of dying or emitting warnings.
for my $mod ('PACMethod_xfreerdp', 'PACMethod_rdesktop') {
    local $ENV{HOME};
    local $ENV{USER} = 'redir';
    my $obj = $mod->new(Gtk3::VBox->new(0, 0));
    $obj->update('');
    is(scalar @{ $obj->{listRedir} }, 0, "$mod: missing HOME shows no default record");
    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "reopen STDERR: $!";
        $obj->{gui}{btnadd}->signal_emit('clicked');
    }
    is(scalar @{ $obj->{listRedir} }, 0, "$mod: '+' does not add a record without HOME");
    like($stderr, qr/WARN: Cannot add a disk redirect record/, "$mod: '+' warns instead of failing silently");
}

# An unsafe HOME (spaces, shell metacharacters, ...) blocks the default
# record, and the '+' button refuses to add a record with an unsafe path;
# an existing explicit record must survive the refused click.
for my $mod ('PACMethod_xfreerdp', 'PACMethod_rdesktop') {
    my $explicit = $mod eq 'PACMethod_xfreerdp'
        ? ' /drive:workdir,/srv/data'
        : qq{ -5 -r disk:workdir="/srv/data"};
    local $ENV{HOME} = '/home/a b';
    local $ENV{USER} = 'redir';
    my $obj = $mod->new(Gtk3::VBox->new(0, 0));
    $obj->update($explicit);
    is(scalar @{ $obj->{listRedir} }, 1, "$mod: unsafe HOME still shows the explicit record");
    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "reopen STDERR: $!";
        $obj->{gui}{btnadd}->signal_emit('clicked');
    }
    is(scalar @{ $obj->{listRedir} }, 1, "$mod: '+' refuses to add a record with an unsafe HOME");
    is($obj->{listRedir}[0]{entryRedirShare}->get_chars(0, -1), 'workdir',
        "$mod: the explicit record survives the refused '+'");
    like($stderr, qr/WARN: Cannot add a disk redirect record/, "$mod: refusal reported on STDERR");
}

done_testing();
