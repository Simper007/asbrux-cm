#!/usr/bin/env perl
#
# Regression tests for the send-keys / auto-layout clipboard strings:
#   - the English msgids must stay byte-identical between PACTerminal.pm
#     and the catalogs (po/asbru-cm.pot, po/ru.po, po/it.po): gettext
#     matches msgids exactly, so any drift silently reverts the menu and
#     the error dialogs to English;
#   - the Russian/Italian translations must exist, be non-empty and
#     non-fuzzy (gettext ignores fuzzy entries);
#   - the dialog-era msgids (the auto-layout menu item that opened a
#     layout-question dialog, the dialog's two labels and its
#     "Russian layout"/"English layout" options) must be gone from the
#     code and from the live catalog entries: the baseline now comes from
#     the "Send text from clipboard" submenu items ("as key presses
#     (EN/RU on remote PC)"), so a lingering dialog string would be dead
#     weight and the generic "Russian"/"English" pair must never come back
#     (the gendered translations belong to the layout context only);
#   - the flat "...with RU/EN layout (experimental)" menu-item msgids must
#     be gone too: the clipboard variants now live in that submenu, so the
#     old wording is dead weight;
#   - the pre-borrow skip warning ("...skipped %d character(s) the layout
#     cannot type") must be gone too: the planner now borrows the other
#     layout for characters the active one lacks, so only characters
#     absent from BOTH tables are skipped and the replacement msgid
#     ('...no layout can type') says exactly that;
#   - the tracked compiled catalogs (res/locale/*/LC_MESSAGES/*.mo) must
#     exist and contain the msgid and the translated bytes, i.e. not be
#     stale .po edits, AND must not contain the removed msgids (a stale
#     .mo would still carry them).  .mo strings are NUL-terminated, so
#     the search is anchored on the trailing NUL: several msgids are
#     prefixes of others ('as key presses' of the EN/RU variants, the
#     short timeout / stop-focus notices of the longer ones), and a bare
#     substring would false-pass on a catalog that only carries the
#     longer form.
#
# Usage:
#   perl t/lib/test_send_keys_i18n.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use Test::More;
use Cwd qw(abs_path);
use Encode qw(encode);

my $ROOT = abs_path("$RealBin/../..") or die "cannot resolve repo root";

# The exact English msgids, as they appear in PACTerminal.pm and in every
# catalog.
my $MSGID_KEYPRESS
                  = 'as key presses';
my $MSGID_KEYPRESS_EN
                  = 'as key presses (EN on remote PC)';
my $MSGID_KEYPRESS_RU
                  = 'as key presses (RU on remote PC)';
my $MSGID_SWITCHERR = 'ERROR: Failed to switch the keyboard layout in the embedded RDP session';
my $MSGID_SKIPPED   = 'RDP auto-layout: skipped %d character(s) no layout can type';
my $MSGID_TIMEOUT   = 'Timed out sending the clipboard text';
my $MSGID_STOPFOCUS = 'Stopped sending the clipboard text: the embedded RDP session lost focus';
my $MSGID_STOPFOCUSPT
                  = 'Stopped sending the clipboard text: the embedded RDP session lost focus; part of it may have been typed';
my $MSGID_PLAIN     = 'Send text from clipboard';
my $MSGID_FOCUSERR  = 'ERROR: The embedded RDP window could not be focused';

# The dialog-era msgids that must be gone (code + live catalog entries +
# compiled catalogs), plus the pre-borrow skip warning: with layout
# borrowing, a character the active layout lacks is typed by temporarily
# switching to the other one, so only characters absent from BOTH tables
# are skipped and the old wording ('the layout cannot type') misleads.
# The flat "...with RU/EN layout (experimental)" item msgids are gone too:
# the clipboard variants now live in the "Send text from clipboard"
# submenu ("as key presses ..."), so the old wording is dead weight.
my @GONE_MSGIDS = (
    'Send text from clipboard with auto-layout (experimental)',
    'Send text from clipboard with RU layout (experimental)',
    'Send text from clipboard with EN layout (experimental)',
    'Russian layout',
    'English layout',
    'Russian',
    'English',
    'RDP auto-layout: skipped %d character(s) the layout cannot type',
);
# The dialog labels carried real newlines (double-quoted _t() literals in
# the source); checked as source-level text below.
my @GONE_SRC_STRINGS = (
    '<b>Auto-layout (experimental)</b>\nIf the local and remote keyboard layouts differ,\npart of the text may be garbled or lost.',
    'Which keyboard layout is currently active in the remote (RDP) session?\nWhile typing, the remote layout is switched as needed with Alt+Shift.',
);

# Minimal PO/POT parser: unfolds "msgid ""/msgstr "" continuation blocks
# and unescapes \n \t \" \\. Enough for the entries under test; it does
# not model plural semantics - plural entries are dropped cleanly.  A
# msgctxt entry is dropped WITH its msgid/msgstr (the msgid that follows
# the msgctxt line belongs to the dropped entry), so a contextual entry
# can never masquerade as a plain one in find_entry().  Obsolete (#~)
# entries are comments and are ignored, so the gone-msgid checks below
# look at live entries only.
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
        # Composite flag lists (e.g. "#, perl-format, fuzzy") must count
        # as fuzzy too, not just a bare "#, fuzzy".
        if ($line =~ /^#,.*\bfuzzy\b/) {
            $fuzzy = 1;                    # flag applies to the next entry
        } elsif ($line =~ /^msgctxt\s/) {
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
                push @entries, $cur
                    if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
                       && !$cur->{drop};
                $cur = { msgid => po_unescape($val),
                         fuzzy => ($fuzzy ? 1 : 0),
                         drop  => ($cur && $cur->{drop} ? 1 : 0) };
                $fuzzy = 0;
            } else {
                $cur->{msgstr} = po_unescape($val);
            }
            $field = $kw;
        } elsif ($line =~ /^"(.*)"$/) {
            $cur->{$field} .= po_unescape($1) if $cur && defined $field;
        }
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

my @MSGIDS = ($MSGID_KEYPRESS, $MSGID_KEYPRESS_EN, $MSGID_KEYPRESS_RU,
              $MSGID_SWITCHERR, $MSGID_SKIPPED, $MSGID_TIMEOUT,
              $MSGID_STOPFOCUS, $MSGID_STOPFOCUSPT, $MSGID_PLAIN,
              $MSGID_FOCUSERR);

###################################################################
# 1. PACTerminal.pm passes the msgids as literals; the dialog-era
#    strings are gone
###################################################################

my $term = do {
    open my $tfh, '<:encoding(UTF-8)', "$ROOT/lib/PACTerminal.pm"
        or die "cannot open PACTerminal.pm: $!";
    local $/; <$tfh>;
};

for my $msgid (@MSGIDS) {
    like($term, qr/\b_t\(\s*'\Q$msgid\E'\s*\)/,
         "PACTerminal passes '$msgid' as one _t() literal");
}
# The baseline must come from the menu item parameter, not from a dialog,
# and the argument must match the item's OWN label: a swapped pair would
# type every run in the wrong layout.  Capture the argument of the FIRST
# _sendRdpAutoLayoutClipboardText call after each label - the item's code
# sits between the two, so the lazy match cannot reach into the other
# item even if the arguments were exchanged.  The plain item must wire to
# the plain sender, and the parent must be a submenu parent (the three
# variants live under "Send text from clipboard", not flat in the menu).
ok($term =~ /label => _t\('\Q$MSGID_PLAIN\E'\).*?submenu => \[/s,
   "the '$MSGID_PLAIN' item is a submenu parent");
ok($term =~ /label => _t\('\Q$MSGID_KEYPRESS\E'\).*?_sendRdpClipboardText\(\)/s,
   "the '$MSGID_KEYPRESS' item wires to the plain sender");
for my $pair (
    [$MSGID_KEYPRESS_EN, 'latin'],
    [$MSGID_KEYPRESS_RU, 'cyrillic'],
) {
    my ($label, $want) = @$pair;
    if ($term =~ /label => _t\('\Q$label\E'\).*?_sendRdpAutoLayoutClipboardText\('(\w+)'\)/s) {
        is($1, $want, "the '$label' menu item passes the '$want' baseline");
    } else {
        fail("the '$label' menu item passes a baseline to _sendRdpAutoLayoutClipboardText");
    }
}
# Pin the submenu ORDER: the three children must appear under the submenu
# parent in the user-specified sequence plain, EN, RU.  The wiring checks
# above match lazily per label, so they would still pass if the items were
# reordered; this pins their relative positions (the first occurrence of
# each exact _t() literal - the EN/RU literals carry their own closing
# quote, so they cannot match inside the plain one or vice versa).
my $i_sub   = index($term, 'submenu => [');
my $i_plain = index($term, "_t('$MSGID_KEYPRESS')");
my $i_en    = index($term, "_t('$MSGID_KEYPRESS_EN')");
my $i_ru    = index($term, "_t('$MSGID_KEYPRESS_RU')");
ok($i_sub >= 0 && $i_sub < $i_plain && $i_plain < $i_en && $i_en < $i_ru,
   "the submenu parent opens before the children, which appear in the order plain, EN, RU");
# The dialog-era strings must not linger anywhere in the source.
for my $s (@GONE_SRC_STRINGS) {
    ok(index($term, $s) < 0,
       'PACTerminal no longer contains the dialog string "'
         . substr($s, 0, 40) . '..."');
}
for my $msgid (@GONE_MSGIDS) {
    unlike($term, qr/\b_t\(\s*'\Q$msgid\E'\s*\)/,
           "PACTerminal no longer passes the gone msgid '$msgid'");
}

###################################################################
# 2. Every catalog carries each msgid exactly once; the gone ones are
#    absent from the live entries
###################################################################

for my $cat ('po/asbru-cm.pot', 'po/ru.po', 'po/it.po') {
    for my $msgid (@MSGIDS) {
        my @hits = find_entry("$ROOT/$cat", $msgid);
        is(scalar @hits, 1, "$cat contains '$msgid' exactly once");
    }
    for my $old (@GONE_MSGIDS) {
        my @stale = find_entry("$ROOT/$cat", $old);
        is(scalar @stale, 0, "$cat no longer carries the gone msgid '$old'");
    }
}

###################################################################
# 3. Translations are sane (ru, it)
###################################################################

# Phrase checks per msgid.  The '%d' entry for the skip warning guards the
# sprintf placeholder: a translation that drops or rewords it would print the
# skipped-character count wrong at runtime.
my %lang_checks = (
    'po/ru.po' => {
        $MSGID_KEYPRESS     => ['как нажатие клавиш'],
        $MSGID_KEYPRESS_EN  => ['как нажатие клавиш', 'EN на удаленном ПК'],
        $MSGID_KEYPRESS_RU  => ['как нажатие клавиш', 'RU на удаленном ПК'],
        $MSGID_SWITCHERR => ['переключить раскладку'],
        $MSGID_SKIPPED   => ['Автоматическая раскладка RDP', 'пропущено',
                             'ни одна раскладка', '%d'],
        $MSGID_TIMEOUT   => ['Превышено время отправки'],
        $MSGID_FOCUSERR  => ['установить фокус'],
    },
    'po/it.po' => {
        $MSGID_KEYPRESS     => ['pressione dei tasti'],
        $MSGID_KEYPRESS_EN  => ['pressione dei tasti', 'EN sul PC remoto'],
        $MSGID_KEYPRESS_RU  => ['pressione dei tasti', 'RU sul PC remoto'],
        $MSGID_SWITCHERR => ['cambiare il layout'],
        $MSGID_SKIPPED   => ['Layout automatico RDP', 'ignorati',
                             'nessun layout', '%d'],
        $MSGID_TIMEOUT   => ['Tempo scaduto'],
        $MSGID_FOCUSERR  => ['assegnare il focus'],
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
    }
}

###################################################################
# 4. The tracked compiled catalogs exist and are current
###################################################################

for my $pair (['po/ru.po', 'res/locale/ru/LC_MESSAGES/asbru-cm.mo'],
              ['po/it.po', 'res/locale/it/LC_MESSAGES/asbru-cm.mo']) {
    my ($cat, $mo_rel) = @$pair;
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
    for my $msgid (@MSGIDS) {
        my ($entry) = find_entry("$ROOT/$cat", $msgid);
        # One assertion: entry present, translation non-empty, AND both
        # the msgid and the translated bytes in the .mo (a missing entry
        # must fail, not vacuously pass).  The trailing NUL anchors the
        # match: .mo strings are NUL-terminated, and several msgids are
        # prefixes of others ('as key presses' of the EN/RU variants, the
        # short timeout / stop-focus notices of the longer ones), so a
        # bare substring would false-pass on a stale catalog that only
        # carries the longer form.  The length guard rejects an empty
        # translation (index of '' is always >= 0).
        ok($entry && defined $entry->{msgstr} && length($entry->{msgstr}) > 0
           && index($blob, encode('UTF-8', $msgid) . "\0") >= 0
           && index($blob, encode('UTF-8', $entry->{msgstr}) . "\0") >= 0,
           "$mo_rel contains the msgid and translated bytes for '$msgid' (catalog rebuilt)");
    }
    # A stale .mo would still carry the dialog-era msgids; their absence
    # proves the catalog was rebuilt from the dialog-free .po.  Safe for
    # the generic 'Russian'/'English' too: no catalog entry (msgid or
    # msgstr, verified with msgunfmt) is exactly those words, so the
    # NUL-anchored search cannot false-positive on an unrelated string.
    for my $old (@GONE_MSGIDS) {
        ok(index($blob, encode('UTF-8', $old) . "\0") < 0,
           "$mo_rel no longer carries the gone msgid '$old' (rebuilt, not stale)");
    }
}

done_testing();
