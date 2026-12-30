#!/usr/bin/env perl
###############################################################################
# B13 review follow-up: every logical_icon declared by a context menu in
# lib/**/*.pm must resolve to a real icon through the PACIcons candidate
# chain -- bundled theme file first, then the system icon theme.  Before the
# data-only table fix, 18 of the 36 declared names fell through to the
# image-missing fallback, which with set_always_show_image(1) is worse than
# having no icon at all.
#
# Pure source inspection (same pattern as test_popup_menu_icons.pl): PACIcons
# is NOT loaded (it does `use Gtk3 '-init'`), no DISPLAY needed.  The candidate
# chain of PACIcons::_create_icon_pixbuf is re-implemented here against:
#   * %ICON_FILE_ALIASES, %ICON_MAP and the %generic_fallbacks literal, parsed
#     out of the lib/PACIcons.pm source,
#   * a FILE_INDEX rebuilt from res/themes/default with the same normalisation
#     as PACIcons::_norm_icon_name / _build_file_index (SVG preferred),
#   * %ALLOWLIST_THEME: system-theme icon names verified present on the
#     reference environment (ALT Linux 11 + WSLg) by the 2026-12-30 candidate
#     and resolution probes.  network-disconnect is verified ABSENT there and
#     must stay out of the list.
###############################################################################

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Spec;
use File::Find;

my $ROOT       = File::Spec->catdir($RealBin, '..', '..');
my $icons_path = File::Spec->catfile($ROOT, 'lib', 'PACIcons.pm');

ok(-f $icons_path, 'PACIcons.pm source found') or BAIL_OUT("missing $icons_path");
open my $fh, '<', $icons_path or BAIL_OUT("cannot read $icons_path: $!");
my $icons = do { local $/; <$fh> };
close $fh;
ok(length $icons, 'PACIcons.pm readable');

# --- icon tables parsed out of the source -------------------------------------
my ($aliases_src) = $icons =~ /our %ICON_FILE_ALIASES = \((.*?)^\);/sm;
my ($map_src)     = $icons =~ /our %ICON_MAP = \((.*?)^\);/sm;
my ($gen_src)     = $icons =~ /my %generic_fallbacks = \((.*?)^\s*\);/sm;
ok(defined $aliases_src && defined $map_src && defined $gen_src,
    'icon tables extracted from PACIcons.pm source');

sub parse_string_pairs {
    my ($src) = @_;
    my @flat = $src =~ /'([^']+)'\s*=>\s*'([^']+)'/g;
    my (%h, @dup);
    while (@flat) {
        my ($k, $v) = (shift @flat, shift @flat);
        push @dup, $k if exists $h{$k};
        $h{$k} = $v;
    }
    return (\%h, \@dup);
}

sub parse_array_pairs {
    my ($src) = @_;
    my (%h, @dup);
    while ($src =~ /'([^']+)'\s*=>\s*\[([^\]]*)\]/g) {
        my ($k, $inner) = ($1, $2);
        push @dup, $k if exists $h{$k};
        $h{$k} = [ $inner =~ /'([^']+)'/g ];
    }
    return (\%h, \@dup);
}

my ($ALIASES, $alias_dup) = parse_string_pairs($aliases_src);
my ($MAP, $map_dup)       = parse_string_pairs($map_src);
my ($GEN, $gen_dup)       = parse_array_pairs($gen_src);

is_deeply($alias_dup, [], 'no duplicate keys in %ICON_FILE_ALIASES');
is_deeply($map_dup, [], 'no duplicate keys in %ICON_MAP');
is_deeply($gen_dup, [], 'no duplicate keys in %generic_fallbacks');

# --- B13 data-only fix: the 17 new table entries ------------------------------
my @new_aliases = (
    ['about_action', 'asbru-about'],
    ['help_action',  'asbru-help'],
);
my @new_map = (
    ['copy_action',     'edit-copy'],
    ['cut_action',      'edit-cut'],
    ['paste_action',    'edit-paste'],
    ['delete_action',   'edit-delete'],
    ['execute_action',  'system-run'],
    ['home_action',     'go-home'],
    ['jump_to',         'go-jump'],
    ['media_record',    'media-record'],
    ['media_play',      'media-playback-start'],
    ['media_stop',      'media-playback-stop'],
    ['stop_action',     'media-playback-stop'],
    ['new',             'document-new'],
    ['question_action', 'dialog-question'],
    ['zoom_fit',        'zoom-fit-best'],
);
foreach my $e (@new_aliases) {
    is($ALIASES->{$e->[0]}, $e->[1], "alias $e->[0] => $e->[1]");
}
foreach my $e (@new_map) {
    is($MAP->{$e->[0]}, $e->[1], "map $e->[0] => $e->[1]");
}
is_deeply($GEN->{disconnect}, ['network-offline'],
    'generic fallback disconnect => network-offline');
is($MAP->{disconnect}, 'network-disconnect',
    'pre-existing map disconnect => network-disconnect kept untouched');

# --- audit outcome pins (D-3a): the misleading fullscreen/leave_fullscreen
# declarations (Detach/Attach items) were removed, so map entries for them
# would be dead data and must not come back.
ok(!exists $MAP->{'fullscreen'},
    "'fullscreen' not in %ICON_MAP (audit D-3a: no declarations left)");
ok(!exists $MAP->{'leave_fullscreen'},
    "'leave_fullscreen' not in %ICON_MAP (audit D-3a: no declarations left)");

# --- bundled theme index, same normalisation as PACIcons ----------------------
sub norm_icon_name {
    my ($name) = @_;
    return '' unless defined $name && length $name;
    $name = lc $name;
    $name =~ s/\.(?:svg|png)$//i;
    $name =~ s/[\s_\-]+//g;
    $name =~ s/\d+x\d+$//;
    $name =~ s/[^\w]//g;
    return $name;
}

my $theme_dir = File::Spec->catdir($ROOT, 'res', 'themes', 'default');
ok(-d $theme_dir, 'bundled theme directory res/themes/default found')
    or BAIL_OUT("missing $theme_dir");
my %FILE_INDEX;
opendir(my $dh, $theme_dir) or BAIL_OUT("cannot read $theme_dir: $!");
while (my $f = readdir($dh)) {
    next unless $f =~ /\.(?:svg|png)$/i;
    my $key = norm_icon_name($f);
    next unless length $key;
    if (!exists $FILE_INDEX{$key} || $f =~ /\.svg$/i) {
        $FILE_INDEX{$key} = $f;    # prefer SVG (scales cleanly) over PNG
    }
}
closedir($dh);
cmp_ok(scalar(keys %FILE_INDEX), '>', 0, 'bundled file index built');

# --- system-theme names verified present on the reference environment ---------
# (candidate + resolution probes, 2026-12-30, ALT Linux 11 / WSLg, 16x16).
# network-disconnect is verified ABSENT there and must not be added.
my %ALLOWLIST_THEME = map { $_ => 1 } qw(
    document-new document-open document-save document-save-as
    dialog-question edit-copy edit-cut edit-delete edit-paste
    folder-remote go-home go-jump input-keyboard media-playback-start
    media-playback-stop media-record network-offline process-stop
    system-run user-home view-fullscreen view-refresh view-restore
    window-close zoom-fit-best
);

# --- candidate-chain simulation of PACIcons::_create_icon_pixbuf --------------
# Per candidate: bundled file first (via the _find_theme_file name/alias/map
# expansion, incl. the "asbru" prefix rule), then the system theme (plain name,
# then -symbolic, like load_icon_from_theme).
sub find_theme_file_sim {
    my ($name) = @_;
    return undef unless defined $name && length $name;
    for my $cand ($name, $ALIASES->{$name}, $MAP->{$name}) {
        next unless defined $cand && length $cand;
        my $key = norm_icon_name($cand);
        next unless length $key;
        return $FILE_INDEX{$key} if $FILE_INDEX{$key};
        return $FILE_INDEX{"asbru$key"} if $FILE_INDEX{"asbru$key"};
    }
    return undef;
}

sub resolve_sim {
    my ($logical, $stock) = @_;
    my @cands;
    push @cands, $logical if defined $logical && length $logical;
    push @cands, $MAP->{$logical} if defined $logical && $MAP->{$logical};
    push @cands, $stock if defined $stock && length $stock;
    push @cands, @{ $GEN->{$logical} } if defined $logical && $GEN->{$logical};
    foreach my $c (@cands) {
        next unless defined $c && length $c;
        my $file = find_theme_file_sim($c);
        return "bundled($file)" if $file;
        return "theme($c)" if $ALLOWLIST_THEME{$c} || $ALLOWLIST_THEME{"$c-symbolic"};
    }
    return undef;
}

# --- declared names: scan lib/**/*.pm recursively ------------------------------
my %declared;
sub record_decl {
    my ($logical, $stock, $file) = @_;
    $declared{$logical}{stock} //= $stock;
    push @{ $declared{$logical}{files} }, $file
        unless grep { $_ eq $file } @{ $declared{$logical}{files} // [] };
}

my ($raw_occurrences, $hidden_occurrences) = (0, 0);
my @pm_files;
find({
        wanted => sub {
            push @pm_files, $File::Find::name if -f $_ && /\.pm$/;
        },
    },
    File::Spec->catdir($ROOT, 'lib'));
@pm_files = sort @pm_files;
ok(scalar(@pm_files) > 0, 'lib/**/*.pm scan found modules');

foreach my $path (@pm_files) {
    open(my $fm, '<', $path) or next;
    my $src = do { local $/; <$fm> };
    close $fm;
    # Completeness census (TODO 1415): every raw occurrence, and the ones the
    # literal-form regexes below cannot see (non-quote char after `=>`).
    $raw_occurrences += () = $src =~ /logical_icon\s*=>/g;
    while ($src =~ /logical_icon\s*=>\s*(.)/gs) {
        $hidden_occurrences++ unless $1 eq q{'};
    }
    # logical_icon first, stockicon adjacent (may be on the next line)
    while ($src =~ /logical_icon\s*=>\s*'([^']+)'\s*,\s*stockicon\s*=>\s*'([^']+)'/g) {
        record_decl($1, $2, $path);
    }
    # stockicon first, logical_icon adjacent
    while ($src =~ /stockicon\s*=>\s*'([^']+)'\s*,\s*logical_icon\s*=>\s*'([^']+)'/g) {
        record_decl($2, $1, $path);
    }
    # logical_icon without an adjacent stockicon
    while ($src =~ /logical_icon\s*=>\s*'([^']+)'\s*,\s*(?!stockicon)/g) {
        record_decl($1, undef, $path);
    }
}

# PACTerminal.pm uses a ternary for the send-string item:
#   logical_icon => (defined $$self{_SEND_STRING} ? 'stop_action' : 'media_play')
# No plain regex sees it; media_play resolves through %ICON_MAP alone.
$declared{'media_play'}{stock} //= undef;
push @{ $declared{'media_play'}{files} }, 'PACTerminal.pm (ternary)';

ok(!exists $declared{'fullscreen'},
    'no menu declares fullscreen any more (D-3a removals)');
ok(!exists $declared{'leave_fullscreen'},
    'no menu declares leave_fullscreen any more (D-3a removals)');
# --- scanner completeness guards (TODO 1415) -----------------------------------
# The regexes above only see literal `logical_icon => 'name',` declarations,
# and a `>= N` count does not prove the inventory is complete.  Pin (a) the
# exact declared-name set and (b) the raw occurrence census, so a declaration
# in an unparseable format -- or a removed/renamed one -- fails here instead
# of silently dropping out of the resolution check below.
my @expected_declared = qw(
    about_action add close cluster connect copy_action cut_action delete
    delete_action disconnect edit edit-paste execute_action find_action
    help_action home_action input-keyboard jump_to media_play media_record
    media_stop new open paste_action preferences question_action quit_action
    refresh save save_as sftp shell spell_check stop_action zoom_fit
);
is_deeply([sort keys %declared], [sort @expected_declared],
    'declared-name inventory pinned: exactly the 35 expected names');
is(scalar(@expected_declared), 35, 'inventory pin lists 35 names');
is($raw_occurrences, 118,
    'raw logical_icon => census pinned: 117 literal + 1 ternary occurrences');
is($hidden_occurrences, 1,
    'exactly one non-literal declaration form (PACTerminal media ternary)');

# --- every declared name must resolve ------------------------------------------
my @unresolved;
foreach my $logical (sort keys %declared) {
    my $via = resolve_sim($logical, $declared{$logical}{stock});
    ok(defined $via,
        "$logical resolves" . (defined $via ? " via $via" : ' -- UNRESOLVED, renders no icon'))
        or push @unresolved, $logical;
}
is_deeply(\@unresolved, [],
    'every declared logical_icon resolves via bundled file or system theme');

# --- control: the simulation can actually fail ----------------------------------
is(resolve_sim('zzz_not_an_icon', undef), undef,
    'control: unknown icon name does not resolve (test is not vacuous)');

done_testing();
