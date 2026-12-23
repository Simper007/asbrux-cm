#!/usr/bin/env perl
#
# Regression tests for the asbru-dark theme CSS (res/themes/asbru-dark/asbru.css).
#
# Covers the three visual defects reported from ALT Linux 10.4:
#   1. light strips around notebook tab names (blue on ALT): the tab label
#      is a box [label, icon] that the generic 'box' rule painted the panel
#      gray on top of the tab fill;
#   2. on button hover (Wake-on-LAN) the inner [icon, label] box kept the
#      panel gray while the button fill changed;
#   3. the same box on the disabled "Auto saving ACTIVE" button read
#      lighter than the button fill.
# The fix makes control interiors transparent so the control's own state
# fill shows through, and resets the tab decoration properties
# (background-image, box-shadow, outline, ...) that the desktop GTK theme
# may leak onto tab states.
#
# The tests load the REAL theme CSS the same way the app does (screen
# provider, priority 600) and check computed backgrounds via style
# contexts. Note: the synthetic 'tab' CSS node of a GtkNotebook is drawn
# by the notebook itself and is not reachable from widget style contexts
# (the label box's context parent is the notebook), so the tab FILL
# colours cannot be probed here; the fix does not change them anyway.
#
# No menuitem fixture: every menu item this app builds is a plain label
# (Gtk3::MenuItem whose child is an AccelLabel - this GTK build has no
# inner box), so the 'menuitem box' rule in asbru.css is defensive for
# icon+caption menu items that do not exist yet and cannot be pinned
# with a real widget shape.
#
# Needs a GTK display (style contexts need a screen); skip when none.
#
# Usage:
#   DISPLAY=:0 prove -Ilib t/lib/test_theme_dark_css.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use Test::More;

# Guard BEFORE Gtk3 loads: 'use Gtk3 -init' runs at compile time and needs
# a display (pattern: t/lib/test_rdp_redir_editor.pl).
BEGIN {
    if (!$ENV{DISPLAY} && !$ENV{WAYLAND_DISPLAY}) {
        plan skip_all => 'DISPLAY is not set (the CSS style contexts need a GTK display)';
    }
    eval { require Gtk3; 1 } or plan skip_all => "Gtk3 not loadable: $@";
}

use Gtk3 '-init';

my $css_path = "$RealBin/../../res/themes/asbru-dark/asbru.css";
ok(-f $css_path, 'asbru-dark theme CSS exists');

# Load exactly like the app (lib/PACMain.pm: screen provider, priority
# 600). Collect parse errors so a CSS typo cannot pass silently.
my @parse_errors;
my $provider = Gtk3::CssProvider->new();
$provider->signal_connect('parsing-error' => sub {
    my ($prov, $section, $error) = @_;
    push @parse_errors, (eval { $error->message } // "$error");
});
$provider->load_from_path($css_path);
Gtk3::StyleContext::add_provider_for_screen(
    Gtk3::Gdk::Screen::get_default(), $provider, 600);

is(scalar @parse_errors, 0, 'asbru.css parses without errors')
    or diag(join('; ', @parse_errors));

# --- helpers -------------------------------------------------------------

# Decode a Gdk::RGBA into (r,g,b,a) in 0..1. perl-Gtk3 exposes the colour
# as accessor methods (verified on perl 5.40 / GTK 3.24). Dies on an
# undecodable colour so a broken helper can never masquerade as a
# transparent fill.
sub rgba_parts {
    my ($c) = @_;
    die 'rgba_parts: undefined colour' unless defined $c;
    my @v;
    for my $m (qw(red green blue alpha)) {
        my $x = eval { $c->$m() };
        die "rgba_parts: ->$m failed: $@" if $@;
        push @v, 0 + $x;
    }
    return @v;
}

sub hex_of {
    my ($c) = @_;
    my ($r, $g, $b) = rgba_parts($c);
    return sprintf '#%02x%02x%02x',
        int(0.5 + 255 * $r), int(0.5 + 255 * $g), int(0.5 + 255 * $b);
}

sub bg_of {
    my ($ctx, $state) = @_;
    return eval { $ctx->get_background_color($state) };
}

sub is_bg {
    my ($ctx, $state, $hex, $msg) = @_;
    is(hex_of(bg_of($ctx, $state)), $hex, $msg);
}

sub is_transparent_bg {
    my ($ctx, $state, $msg) = @_;
    my $alpha = (rgba_parts(bg_of($ctx, $state)))[3];
    ok($alpha == 0, "$msg (state=$state, alpha=$alpha)");
}

# First descendant widget (breadth-first) whose Perl class is Gtk3::Box
# (or subclass) - the inner container of an icon+caption button.
# perl-Gtk3 dispatches introspected Gtk methods through
# AUTOLOAD, which UNIVERSAL::can() cannot see, so the child getters are
# called through eval instead of being probed with can().
sub find_inner_box {
    my ($widget) = @_;
    my @queue = ($widget);
    while (@queue) {
        my $w = shift @queue;
        return $w if eval { $w->isa('Gtk3::Box') };
        my @kids = eval { $w->get_children };
        @kids = grep { ref $_ } @kids;
        push @queue, @kids;
        my $one = eval { $w->get_child };
        push @queue, $one if !@kids && defined $one && ref($one);
    }
    return undef;
}

# --- fixtures and assertions ---------------------------------------------

# Defects 2+3. Button with icon and caption (saveBtn/wolBtn pattern,
# lib/PACMain.pm:1418-1421, 1456-1459): the inner box must be transparent
# so the button's own fill (hover #3f3f3f, disabled #2b2b2b) shows through.
my $btn = Gtk3::Button->new_with_label('Auto saving ACTIVE');
$btn->set_image(Gtk3::Image->new_from_icon_name('gtk-save', 'button'));
$btn->set_always_show_image(1);
my $btn_ctx = $btn->get_style_context;
my $btn_box = find_inner_box($btn);
ok(defined $btn_box, 'icon+caption button has an inner box');
SKIP: {
    skip 'inner box not found - GTK structure changed, revisit "button box"', 4
        unless $btn_box;
    my $box_ctx = $btn_box->get_style_context;

    $btn->set_sensitive(0);
    is_bg($btn_ctx, 'insensitive', '#2b2b2b',
        'disabled button fill is @asbru_dark_bg_alt');
    is_transparent_bg($box_ctx, 'insensitive',
        'disabled button: caption box is transparent');

    $btn->set_sensitive(1);
    is_bg($btn_ctx, 'prelight', '#3f3f3f',
        'hovered button fill is @asbru_dark_btn_hover');
    is_transparent_bg($box_ctx, 'prelight',
        'hovered button: caption box is transparent');
}

# Defect 1. Notebook tab label: a box [label, icon] as built in PACMain.pm (Info
# tab, ~1349-1358). It must be transparent in every tab state, or it
# paints a strip of panel gray around the tab name.
my $nb = Gtk3::Notebook->new;
my $tablbl = Gtk3::HBox->new(0, 0);
$tablbl->pack_start(Gtk3::Label->new('Info '), 0, 1, 0);
$tablbl->pack_start(Gtk3::Image->new_from_icon_name('dialog-information', 'menu'), 0, 1, 0);
$nb->append_page(Gtk3::Label->new('page'), $tablbl);
$nb->set_current_page(0);
my $tablbl_ctx = $tablbl->get_style_context;
for my $st (qw(normal checked prelight)) {
    is_transparent_bg($tablbl_ctx, $st, 'tab label box is transparent');
}

# Terminal session tabs (lib/PACTerminal.pm:3223-3230) nest the caption
# in an EventBox inside the label box; that EventBox must be transparent
# too, or it paints the panel gray over the tab fill.
my $nb2 = Gtk3::Notebook->new;
my $tablbl2 = Gtk3::Box->new('horizontal', 0);
my $eblbl = Gtk3::EventBox->new;
$eblbl->add(Gtk3::Label->new('session'));
$tablbl2->pack_start($eblbl, 1, 1, 0);
$nb2->append_page(Gtk3::Label->new('page'), $tablbl2);
$nb2->set_current_page(0);
my $eblbl_ctx = $eblbl->get_style_context;
for my $st (qw(normal checked prelight)) {
    is_transparent_bg($eblbl_ctx, $st, 'terminal tab EventBox is transparent');
}

# Control: a plain box OUTSIDE any control must keep the container gray -
# the generic 'box' rule still has to work (guards against over-broad
# transparency).
my $plain = Gtk3::HBox->new(0, 0);
is_bg($plain->get_style_context, 'normal', '#333333',
    'plain box outside controls keeps @asbru_dark_bg');

# No combobox fixture here: in this GTK build a GtkComboBox has no GtkBox
# widget child at all (its child is a CellView), so there is nothing for
# the "button box" rule to match inside a combobox. That rule is placed
# after "combobox box" and "popover box" (same specificity, later wins)
# so a button's interior stays transparent even inside those controls.

done_testing();
