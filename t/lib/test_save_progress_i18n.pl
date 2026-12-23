#!/usr/bin/env perl
#
# Regression tests for the save progress dialog strings:
#   - the English msgids must stay byte-identical between PACMain.pm and
#     the catalogs (po/asbru-cm.pot, po/ru.po, po/it.po): gettext matches
#     msgids exactly, so any drift silently reverts the dialog to English;
#   - the Russian/Italian translations must exist, be non-empty and
#     non-fuzzy, and keep the markup tags (the label goes through
#     Gtk3 set_markup());
#   - the stale "%s (v%s) : Saving configuration" msgid (the old
#     double-prefixed title) must be gone from every catalog;
#   - the tracked compiled catalogs (res/locale/*/LC_MESSAGES/*.mo) must
#     exist and contain the msgid and the translated bytes, i.e. not be
#     stale .po edits.
#
# Usage:
#   perl t/lib/test_save_progress_i18n.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use Test::More;
use Cwd qw(abs_path);
use Encode qw(encode);

my $ROOT = abs_path("$RealBin/../..") or die "cannot resolve repo root";

# The exact English msgids, as they appear in PACMain.pm and in every
# catalog.
my $MSGID_TITLE = 'Saving configuration';
my $MSGID_LABEL = '<b>Saving configuration...</b>';
my $MSGID_ENC   = 'Encrypting connection secrets...';
my $MSGID_ERR   = 'ERROR: Could not encrypt all secrets - the configuration was NOT saved. Please try again.';
my $MSGID_OLD   = '%s (v%s) : Saving configuration';

# Minimal PO/POT parser: unfolds "msgid ""/msgstr "" continuation blocks
# and unescapes \n \t \" \\. Enough for the entries under test; it does
# not model plural semantics - plural entries are dropped cleanly.  A
# msgctxt entry is dropped WITH its msgid/msgstr (the msgid that follows
# the msgctxt line belongs to the dropped entry), so a contextual entry
# can never masquerade as a plain one in find_entry() (review follow-up).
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
        } elsif ($line =~ /^msgctxt\s/) {
            # Context entry: close whatever came before, then start an
            # entry marked 'drop' - its msgid/msgstr are never collected.
            push @entries, $cur
                if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
                   && !$cur->{drop};
            $cur   = { drop => 1 };
            $field = undef;
        } elsif ($line =~ /^(msgid_plural|msgstr\[\d+\])\s/) {
            $field = undef;                # drop plural forms
        } elsif ($line =~ /^(msgid|msgstr) "(.*)"$/) {
            my ($kw, $val) = ($1, $2);
            if ($kw eq 'msgid' || !$cur) {
                # a msgid keyword closes the previous entry (if complete)
                push @entries, $cur
                    if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
                       && !$cur->{drop};
                $cur = { msgid => po_unescape($val),
                         fuzzy => ($fuzzy ? 1 : 0),
                         drop  => ($cur && $cur->{drop} ? 1 : 0) };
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
    push @entries, $cur
        if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
           && !$cur->{drop};
    close $fh;
    return @entries;
}

sub find_entry {
    my ($path, $msgid) = @_;
    my @hits = grep { defined $_->{msgid} && $_->{msgid} eq $msgid }
               parse_po($path);
    return wantarray ? @hits : $hits[0];
}

###################################################################
# 1. The PACMain.pm literals and the catalogs agree
###################################################################

my $main = do {
    open my $mfh, '<:encoding(UTF-8)', "$ROOT/lib/PACMain.pm"
        or die "cannot open PACMain.pm: $!";
    local $/; <$mfh>;
};

# Each msgid lives in PACMain.pm as a single _t() literal; a
# split/concatenated literal would not be found here (and would break the
# catalog lookup too).  Whitespace around the literal is tolerated.
like($main, qr/\b_t\(\s*'\Q$MSGID_TITLE\E'\s*\)/,
     'PACMain passes the save title as one _t() literal');
like($main, qr/\b_t\(\s*'\Q$MSGID_LABEL\E'\s*\)/,
     'PACMain passes the save headline as one _t() literal');
unlike($main, qr/\Q$MSGID_OLD\E/,
     'the old double-prefixed title msgid is gone from PACMain');

for my $cat ('po/asbru-cm.pot', 'po/ru.po', 'po/it.po') {
    my @hits = find_entry("$ROOT/$cat", $MSGID_TITLE);
    is(scalar @hits, 1, "$cat contains the save title msgid exactly once");
    @hits = find_entry("$ROOT/$cat", $MSGID_LABEL);
    is(scalar @hits, 1, "$cat contains the save headline msgid exactly once");
    my @stale = find_entry("$ROOT/$cat", $MSGID_OLD);
    is(scalar @stale, 0, "$cat no longer carries the stale title msgid");
}

###################################################################
# 2. Translations are sane (ru, it)
###################################################################

my %lang_checks = (
    'po/ru.po' => {
        $MSGID_TITLE => ['Сохранение конфигурации'],
        $MSGID_LABEL => ['Идёт сохранение конфигурации'],
    },
    'po/it.po' => {
        $MSGID_TITLE => ['Salvataggio della configurazione'],
        $MSGID_LABEL => ['Salvataggio della configurazione in corso'],
        $MSGID_ENC   => ['Crittografia dei segreti di connessione'],
        $MSGID_ERR   => ['Impossibile criptare tutti i segreti'],
    },
);

for my $cat (sort keys %lang_checks) {
    for my $msgid (sort keys %{$lang_checks{$cat}}) {
        my ($entry) = find_entry("$ROOT/$cat", $msgid);
        ok($entry, "$cat: entry for '$msgid' found");
        next unless $entry;
        ok(!$entry->{fuzzy},
           "$cat: '$msgid' entry is not fuzzy (gettext ignores fuzzy entries)");
        my $msgstr = $entry->{msgstr};
        isnt($msgstr, '', "$cat: '$msgid' translation is non-empty");
        isnt($msgstr, $msgid, "$cat: '$msgid' translation differs from the msgid");
        for my $phrase (@{$lang_checks{$cat}{$msgid}}) {
            like($msgstr, qr/\Q$phrase\E/,
                 "$cat: '$msgid' translation carries the expected phrase");
        }
        # The label is rendered through set_markup(): the <b> tags must
        # survive; the plain title must not gain any.
        if ($msgid eq $MSGID_LABEL) {
            like($msgstr, qr/<b>.*<\/b>/,
                 "$cat: '$msgid' keeps the markup tags");
        } else {
            unlike($msgstr, qr/<\/?[a-zA-Z]/,
                   "$cat: '$msgid' carries no markup (plain title)");
        }
    }
}

# The encrypting-secrets and error strings must exist in the Italian
# catalog too (they were missing before this task).
for my $msgid ($MSGID_ENC, $MSGID_ERR) {
    my @hits = find_entry("$ROOT/po/it.po", $msgid);
    is(scalar @hits, 1, "po/it.po contains '$msgid' exactly once");
}

###################################################################
# 3. The tracked compiled catalogs exist and are current
###################################################################

# The .mo files are tracked in git and installed by the package specs, so
# a missing file is a checkout/packaging error, not an optional skip.
for my $pair (['po/ru.po', 'res/locale/ru/LC_MESSAGES/asbru-cm.mo',
               [$MSGID_TITLE, $MSGID_LABEL]],
              ['po/it.po', 'res/locale/it/LC_MESSAGES/asbru-cm.mo',
               [$MSGID_TITLE, $MSGID_LABEL, $MSGID_ENC, $MSGID_ERR]]) {
    my ($cat, $mo_rel, $msgid_list) = @$pair;
    my $mo_path = "$ROOT/$mo_rel";
    ok(-f $mo_path, "$mo_rel exists (tracked compiled catalog)");
    next unless -f $mo_path;
    my $blob = do {
        open my $mfh, '<:raw', $mo_path or die "cannot open $mo_path: $!";
        local $/; <$mfh>;
    };
    my $magic_ok = substr($blob, 0, 4) eq pack('V', 0x950412de)
                || substr($blob, 0, 4) eq pack('N', 0x950412de);
    ok($magic_ok, "$mo_rel has valid MO magic");
    # The stale double-prefixed title msgid must be gone from the compiled
    # catalog too - a partially rebuilt .mo would silently keep it (review
    # follow-up).
    ok(index($blob, encode('UTF-8', $MSGID_OLD)) < 0,
       "$mo_rel no longer contains the stale title msgid");
    for my $msgid (@$msgid_list) {
        my ($entry) = find_entry("$ROOT/$cat", $msgid);
        # one assertion: entry present AND both its msgid and translated
        # bytes in the .mo (a missing entry must fail, not vacuously pass)
        ok($entry && defined $entry->{msgstr}
           && index($blob, encode('UTF-8', $msgid)) >= 0
           && index($blob, encode('UTF-8', $entry->{msgstr})) >= 0,
           "$mo_rel contains the msgid and translated bytes for '$msgid' (catalog rebuilt)");
    }
}

done_testing();
