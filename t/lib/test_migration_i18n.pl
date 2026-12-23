#!/usr/bin/env perl
#
# Regression tests for the first-start profile-migration dialog:
#   - the English msgid must stay byte-identical between the asbrux-cm
#     launcher and the catalogs (po/asbru-cm.pot, po/ru.po, po/it.po):
#     gettext matches msgids exactly, so any drift silently reverts the
#     dialog to English;
#   - the Russian/Italian translations must exist, be non-empty,
#     non-fuzzy, keep the three-paragraph structure and carry no raw
#     markup characters (_wConfirm() passes the message to Gtk3
#     set_markup());
#   - the tracked compiled catalogs (res/locale/*/LC_MESSAGES/*.mo) must
#     exist and contain the msgid and the translated bytes, i.e. not be
#     stale .po edits.
#
# Usage:
#   perl t/lib/test_migration_i18n.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use Test::More;
use Cwd qw(abs_path);
use Encode qw(encode);

my $ROOT = abs_path("$RealBin/../..") or die "cannot resolve repo root";

# The exact English msgid: as it appears in the launcher (with \n
# escapes) and, unescaped, in every catalog.
my $MSGID = "A configuration profile from a previous version of AsbruX Connection Manager was found.\n\nCopy it into the new configuration directory? The old directory will not be modified or deleted.\n\nWith a large number of connections, the migration may take some time.";

# Minimal PO/POT parser: unfolds "msgid ""/msgstr "" continuation blocks
# and unescapes \n \t \" \\. Enough for the single entry under test; it
# does not model msgctxt/plural semantics - such entries are dropped
# cleanly instead of corrupting the state machine.
sub po_unescape {
    my ($s) = @_;
    $s =~ s{\\(.)}{
        $1 eq 'n'  ? "\n"
      : $1 eq 't'  ? "\t"
      : $1 eq '"'  ? '"'
      : $1 eq '\\' ? '\\'
      : "\\$1"
    }geux;
    return $s;
}

sub parse_po {
    my ($path) = @_;
    open my $fh, '<:encoding(UTF-8)', $path or die "cannot open $path: $!";
    my (@entries, $cur, $field, $fuzzy);
    while (my $line = <$fh>) {
        $line =~ s/\r?\n\z//;
        if ($line =~ /^#\s*,\s*fuzzy/) {
            $fuzzy = 1;                    # flag applies to the next entry
        } elsif ($line =~ /^(msgid_plural|msgstr\[\d+\]|msgctxt)\s/) {
            $field = undef;                # drop plural/context entries
        } elsif ($line =~ /^(msgid|msgstr) "(.*)"$/) {
            my ($kw, $val) = ($1, $2);
            if ($kw eq 'msgid' || !$cur) {
                # a msgid keyword closes the previous entry (if complete)
                push @entries, $cur
                    if $cur && exists $cur->{msgid} && exists $cur->{msgstr};
                $cur = { msgid => po_unescape($val), fuzzy => ($fuzzy ? 1 : 0) };
                $fuzzy = 0;
            } else {
                # msgstr belongs to the current entry: switch field, but do
                # NOT reset $cur (that would drop the msgid built so far)
                $cur->{msgstr} = po_unescape($val);
            }
            $field = $kw;
        } elsif ($line =~ /^"(.*)"$/) {
            # continuation of the current block; inside a dropped
            # plural/context entry ($field undef) these are ignored
            $cur->{$field} .= po_unescape($1) if $cur && defined $field;
        }
        # other comments (#...) and blank lines are ignored
    }
    push @entries, $cur if $cur && exists $cur->{msgid} && exists $cur->{msgstr};
    close $fh;
    return @entries;
}

sub find_entry {
    my ($path) = @_;
    my @hits = grep { defined $_->{msgid} && $_->{msgid} eq $MSGID }
               parse_po($path);
    return wantarray ? @hits : $hits[0];
}

###################################################################
# 1. The launcher literal and the catalogs agree
###################################################################

my $launcher = "$ROOT/asbrux-cm";
my $code = do {
    open my $lfh, '<:encoding(UTF-8)', $launcher
        or die "cannot open $launcher: $!";
    local $/; <$lfh>;
};

# The msgid lives in the launcher as a single _t() literal with \n
# escapes; a split/concatenated literal would not be found here (and
# would break the catalog lookup too).  Whitespace around the literal
# is tolerated so a harmless reformat does not fail misleadingly.
my $escaped = $MSGID;
$escaped =~ s/\n/\\n/g;
like($code, qr/\b_t\(\s*"\Q$escaped\E"\s*\)/,
     'launcher passes the migration msgid as one _t() literal');

for my $cat ('po/asbru-cm.pot', 'po/ru.po', 'po/it.po') {
    my @hits = find_entry("$ROOT/$cat");
    is(scalar @hits, 1, "$cat contains the migration msgid exactly once");
}

###################################################################
# 2. Translations are sane (ru, it)
###################################################################

my %lang_checks = (
    'po/ru.po' => ['При большом количестве соединений', 'каталог'],
    'po/it.po' => ['Con un gran numero di connessioni', 'cartella'],
);

my $par_id = () = $MSGID =~ /\n\n/g;

for my $cat (sort keys %lang_checks) {
    my ($entry) = find_entry("$ROOT/$cat");
    ok($entry, "$cat: migration entry found");
    next unless $entry;
    ok(!$entry->{fuzzy},
       "$cat: migration entry is not fuzzy (gettext ignores fuzzy entries)");
    my $msgstr = $entry->{msgstr};
    isnt($msgstr, '', "$cat: translation is non-empty");
    isnt($msgstr, $MSGID, "$cat: translation differs from the msgid");
    my $par_msg = () = $msgstr =~ /\n\n/g;
    is($par_msg, $par_id, "$cat: paragraph structure preserved");
    unlike($msgstr, qr/[<>&]/, "$cat: no raw markup characters (set_markup safe)");
    like($msgstr, qr/AsbruX Connection Manager/, "$cat: product name kept");
    like($msgstr, qr/\Q$lang_checks{$cat}[0]\E/, "$cat: time-warning phrase present");
    like($msgstr, qr/\Q$lang_checks{$cat}[1]\E/, "$cat: established terminology used");
}

###################################################################
# 3. The tracked compiled catalogs exist and are current
###################################################################

# The .mo files are tracked in git and installed by the package specs, so
# a missing file is a checkout/packaging error, not an optional skip.
for my $pair (['po/ru.po', 'res/locale/ru/LC_MESSAGES/asbru-cm.mo'],
              ['po/it.po', 'res/locale/it/LC_MESSAGES/asbru-cm.mo']) {
    my ($cat, $mo_rel) = @$pair;
    my $mo_path = "$ROOT/$mo_rel";
    ok(-f $mo_path, "$mo_rel exists (tracked compiled catalog)");
    next unless -f $mo_path;
    my ($entry) = find_entry("$ROOT/$cat");
    my $blob = do {
        open my $mfh, '<:raw', $mo_path or die "cannot open $mo_path: $!";
        local $/; <$mfh>;
    };
    my $magic_ok = substr($blob, 0, 4) eq pack('V', 0x950412de)
                || substr($blob, 0, 4) eq pack('N', 0x950412de);
    ok($magic_ok, "$mo_rel has valid MO magic");
    # one assertion: entry present AND both its msgid and translated bytes
    # in the .mo (a missing entry must fail, not vacuously pass)
    ok($entry && defined $entry->{msgstr}
       && index($blob, encode('UTF-8', $MSGID)) >= 0
       && index($blob, encode('UTF-8', $entry->{msgstr})) >= 0,
       "$mo_rel contains the msgid and translated bytes (catalog rebuilt)");
}

done_testing();