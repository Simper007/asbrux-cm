#!/usr/bin/env perl
###############################################################################
# B13: context-menu items that declare a logical_icon get a real 16x16 image
# from PACIcons, because the GTK3 stock-id path through UIManager/ActionGroup
# renders no pixbuf at all (stock items were removed from GTK3, and GtkAction
# only mirrors stock-id into the widget when use-action-appearance is on).
#
# UIManager creates a GtkImageMenuItem proxy for every <menuitem action=...>
# (gtkaction.c menu_item_type = GTK_TYPE_IMAGE_MENU_ITEM), so _wPopUpMenu can
# call set_image() + set_always_show_image() on them; probe F0 on ALT Linux 11
# (GTK 3.24.51) confirmed both methods exist on the created widgets.
#
# Pure source inspection: PACUtils is NOT loaded, no Gtk3 init, no DISPLAY
# needed (same pattern as test_import_warning_mapping.pl).
###############################################################################

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Spec;

my $ROOT       = File::Spec->catdir($RealBin, '..', '..');
my $utils_path = File::Spec->catfile($ROOT, 'lib', 'PACUtils.pm');

ok(-f $utils_path, 'PACUtils.pm source found') or BAIL_OUT("missing $utils_path");
open my $fh, '<', $utils_path or BAIL_OUT("cannot read $utils_path: $!");
my $utils = do { local $/; <$fh> };
close $fh;
ok(length $utils, 'PACUtils.pm readable');

# POD and the __END__ tail are documentation, not code.
(my $code = $utils) =~ s{^=[a-zA-Z]\w*\b.*?^=cut\b[^\n]*\n}{}msg;
$code =~ s{^__END__\b.*\z}{}ms;

# The closing brace of _wPopUpMenu is indented (" }"; the nested _buildMenuData
# and _pos close further in), so a "\n}" boundary would overshoot into the next
# top-level sub.  Stop at the first top-level sub after a blank line instead.
my ($popup) = $code =~ /sub _wPopUpMenu\s*\{(.*?)\n(?=\nsub |\z)/s;
ok(defined $popup && length $popup, '_wPopUpMenu body extracted');
like($popup, qr/sub _buildMenuData/,
    '_buildMenuData is nested inside the extracted _wPopUpMenu body');
unlike($popup, qr/\nsub _wMessage/,
    'extraction stops before the next top-level sub (no overshoot)');

# The nested _buildMenuData closes with an indented brace; take everything up
# to the next nested sub (_pos).
my ($menu) = $popup =~ /sub _buildMenuData\s*\{(.*?)\n    sub _pos/s;
ok(defined $menu && length $menu, '_buildMenuData body extracted');

# --- collector: _buildMenuData takes the icons hash as its 5th parameter ----
like($menu,
    qr/my \$menu_array = shift;\s*my \$mref = shift;\s*my \$props = shift;\s*my \$path = shift \/\/ '';\s*my \$icons = shift;/,
    '_buildMenuData shifts the icons collector as its 5th parameter');

# --- collector: leaf items that declare logical_icon are recorded -----------
like($menu,
    qr/if \(\$\$m\{logical_icon\}\) \{\s*\$\$icons\{\$path\}\{logical\} = \$\$m\{logical_icon\};\s*\$\$icons\{\$path\}\{stock\}\s*= \$\$m\{stockicon\};\s*\}/,
    'leaf items record logical+stock icon names, keyed by menu path');

# --- collector: the submenu recursion forwards it ---------------------------
like($menu,
    qr/_buildMenuData\(\$menu_array, \$\$m\{submenu\}, \$props, \$path, \$icons\)/,
    'submenu recursion forwards the icons collector');

# --- collector: submenu parents declaring logical_icon are recorded too ------
like($menu,
    qr/\$\$props\{\$path\}\{use_underline\} = 0;\s*if \(\$\$m\{logical_icon\}\) \{\s*\$\$icons\{\$path\}\{logical\} = \$\$m\{logical_icon\};\s*\$\$icons\{\$path\}\{stock\}\s*= \$\$m\{stockicon\};\s*\}\s*\$xml \.= _buildMenuData/,
    'submenu parents record logical+stock icon names before the recursion');
my $icon_records = () = $menu =~ /\$\$icons\{\$path\}\{logical\} = \$\$m\{logical_icon\};/g;
is($icon_records, 2, 'exactly two collector sites: leaf items + submenu parents');

# --- the add_actions payload stays untouched (stockicon arg kept) -----------
like($menu,
    qr/push\(\@\{\$menu_array\}, \[\s*"MenuItem\$label:\$jari:EndMenuItem",\s*\$\$m\{stockicon\},\s*\$label_orig, \$\$m\{shortcut\},/,
    'add_actions payload unchanged (harmless stockicon arg kept)');

# --- hook: _wPopUpMenu declares the collector and passes it in --------------
like($popup, qr/my %props;\s*my %icons;/,
    '_wPopUpMenu declares the icons collector next to %props');
like($popup, qr/_buildMenuData\(\\\@array, \$mref, \\%props, '', \\%icons\)/,
    '_wPopUpMenu passes the collector into _buildMenuData');

# --- hook: lazy require PACIcons, never a file-scope use --------------------
like($popup, qr/require PACIcons;/,
    '_wPopUpMenu lazily requires PACIcons');
unlike($code, qr/^use PACIcons;/m,
    'PACIcons is not imported at file scope (lazy require only)');

# --- hook: per-item guard, PACIcons image, forced visibility ----------------
like($popup, qr/\$ui->get_widget\('\/Menu' \. \$path\)/,
    'hook looks the item widget up by /Menu.<path> like the props loop');
like($popup, qr/next unless defined \$w && \$w->can\('set_image'\)/,
    'hook skips widgets without set_image (defensive guard)');
like($popup, qr/\$w->set_image\(PACIcons::icon_image\(\$icons\{\$path\}\{logical\}, \$icons\{\$path\}\{stock\}, 'menu'\)\)/,
    'hook installs PACIcons::icon_image(logical, stock, size=menu 16px)');
like($popup, qr/\$w->set_always_show_image\(1\) if \$w->can\('set_always_show_image'\)/,
    'hook forces the image visible regardless of gtk-menu-images');

# --- hook: eval guard -- a PACIcons failure must not break the menu ----------
like($popup,
    qr/eval \{.*?require PACIcons;.*?\} or do \{.*?print STDERR "WARN: could not apply popup-menu icons/s,
    'hook is wrapped in eval { } or do { print STDERR WARN } (menu stays usable without icons)');

# --- hook placement: after add_ui_from_string + props loop, before show ----
my $i_ui      = index($popup, 'add_ui_from_string');
my $i_props   = index($popup, 'foreach my $path (keys %props)');
my $i_require = index($popup, 'require PACIcons;');
my $i_show    = index($popup, '$WIDGET_POPUP->show_all()');
ok($i_ui >= 0 && $i_props > $i_ui && $i_require > $i_props && $i_show > $i_require,
    'hook runs after add_ui_from_string and the props loop, before show_all()');

# --- no pseudo keys leak into the blindly ->set() props loop ----------------
unlike($code, qr/\$\$props\{\$path\}\{(?:icon|image|logical|stock)/,
    'no icon pseudo-keys are written into %props (would g_warning in the props loop)');
like($popup, qr/\$ui->get_widget\('\/Menu' \. \$path\)->set\(\$prop, \$props\{\$path\}\{\$prop\}\);/,
    'props loop kept intact');

done_testing();
