#!/usr/bin/env perl
###############################################################################
# C15 (OQ-6 review item "Runtime-gettext subtest in suite" + B12 MINOR-1(b)):
# the tracked compiled catalogs must not just be bytes on disk - gettext has
# to resolve them, and the .mo layout must keep the binary-search precondition
# that glibc/libintl relies on when no hash table is present (po/build-mo.py
# emits hash_size=0, so readers fall back to bsearch over the msgid table).
#
# Two parts:
#   1. Always-on: pure-Perl .mo structure check (magic, revision, table
#      ranges, NUL termination, strictly increasing msgids = bsearch
#      precondition, header entry) plus full po<->mo agreement: every
#      non-fuzzy, non-empty .po entry must appear in the .mo with identical
#      bytes, and nothing else may (fuzzy/untranslated entries are skipped
#      by the compiler, later duplicates override - both mirrored here).
#   2. SKIP-able: real runtime lookup through Locale::gettext against
#      res/locale - switches LC_MESSAGES between ru_RU.utf8 and it_IT.utf8
#      and pins dgettext() results, the unknown-msgid fallback and the
#      locale-switch round trip.  Skipped wholesale when Locale::gettext is
#      unavailable or the locales are not installed.
#
# Headless: no Gtk3, no dialogs, no real programs.
###############################################################################

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use Test::More;
use Encode qw(encode decode);

binmode STDOUT, ':utf8';

my $ROOT = "$RealBin/../..";
my @CATS = (['ru', 'ru_RU.utf8'], ['it', 'it_IT.utf8']);

###############################################################################
# .po parsing (mirrors po/build-mo.py: continuation lines, fuzzy flag,
# msgctxt drops; the catalogs carry no plurals)
###############################################################################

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

sub parse_po_entries {
    my ($path) = @_;
    open my $fh, '<:encoding(UTF-8)', $path or die "cannot open $path: $!";
    my (@entries, $cur, $field, $fuzzy, $pending_drop);
    while (my $line = <$fh>) {
        $line =~ s/\r?\n\z//;
        if ($line =~ /^#,.*\bfuzzy\b/) {
            $fuzzy = 1;                        # flag applies to the next entry
        } elsif ($line =~ /^msgctxt\s/) {
            push @entries, $cur
                if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
                   && !$cur->{drop};
            $cur = undef; $pending_drop = 1; $fuzzy = 0; $field = undef;
        } elsif ($line =~ /^(msgid_plural|msgstr\[\d+\])\s/) {
            $field = undef;                    # plurals: not in these catalogs
        } elsif ($line =~ /^(msgid|msgstr) "(.*)"$/) {
            my ($kw, $val) = ($1, po_unescape($2));
            if ($kw eq 'msgid' || !defined $cur) {
                push @entries, $cur
                    if $cur && exists $cur->{msgid} && exists $cur->{msgstr}
                       && !$cur->{drop};
                $cur = { msgid => $val, fuzzy => $fuzzy, drop => $pending_drop };
                $pending_drop = 0; $fuzzy = 0;
            } else {
                $cur->{msgstr} = $val;
            }
            $field = $kw;
        } elsif ($line =~ /^"(.*)"$/) {
            $cur->{$field} .= po_unescape($1) if defined $cur && defined $field;
        }
    }
    push @entries, $cur
        if $cur && exists $cur->{msgid} && exists $cur->{msgstr} && !$cur->{drop};
    return @entries;
}

###############################################################################
# .mo parsing (minimal layout from po/build-mo.py: little- or big-endian,
# revision 0, two (len,off) tables then NUL-terminated string data)
###############################################################################

sub parse_mo {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "cannot open $path: $!";
    my $blob = do { local $/; <$fh> };
    close $fh;
    my $len = length $blob;
    my $head = substr($blob, 0, 4);
    my ($le, $be) = ($head eq pack('V', 0x950412de),
                     $head eq pack('N', 0x950412de));
    my $u = sub {
        my ($o) = @_;
        return $le ? unpack('V', substr($blob, $o, 4))
                   : unpack('N', substr($blob, $o, 4));
    };
    my ($ver, $n, $oo, $to, $hsize) = ($u->(4), $u->(8), $u->(12),
                                       $u->(16), $u->(20));
    my (@orig, @trans, %map);
    for my $i (0 .. $n - 1) {
        my ($ol, $ooff) = unpack(($le ? 'V V' : 'N N'),
                                 substr($blob, $oo + $i * 8, 8));
        my ($tl, $toff) = unpack(($le ? 'V V' : 'N N'),
                                 substr($blob, $to + $i * 8, 8));
        push @orig,  [$ol, $ooff];
        push @trans, [$tl, $toff];
        $map{substr($blob, $ooff, $ol)} = substr($blob, $toff, $tl);
    }
    return { blob => $blob, len => $len, le => $le, be => $be, ver => $ver,
             n => $n, oo => $oo, to => $to, hsize => $hsize,
             orig => \@orig, trans => \@trans, map => \%map };
}

###############################################################################
# 1. Catalog structure + po<->mo agreement (always on)
###############################################################################

for my $cat (@CATS) {
    my ($lang, $locale) = @$cat;
    my $po_rel = "po/$lang.po";
    my $mo_rel = "res/locale/$lang/LC_MESSAGES/asbru-cm.mo";
    my $po_path = "$ROOT/$po_rel";
    my $mo_path = "$ROOT/$mo_rel";

    ok(-f $mo_path, "$mo_rel exists (tracked compiled catalog)");
    next unless -f $mo_path;
    my $mo = parse_mo($mo_path);

    ok($mo->{le} || $mo->{be}, "$mo_rel has valid MO magic");
    next unless $mo->{le} || $mo->{be};
    is($mo->{ver}, 0, "$mo_rel MO revision 0");
    is($mo->{hsize}, 0,
        "$mo_rel carries no hash table (bsearch path is the one readers use)");
    ok($mo->{n} > 0, "$mo_rel has a non-empty string table");
    next unless $mo->{n} > 0;

    # Table layout and string data must fit the file, every string NUL-
    # terminated; msgids strictly increasing is the bsearch precondition.
    my $tables_fit = $mo->{oo} == 28
                  && $mo->{to} == 28 + $mo->{n} * 8
                  && $mo->{to} + $mo->{n} * 8 <= $mo->{len};
    ok($tables_fit, "$mo_rel tables sit at the documented offsets and fit");

    my ($oob, $no_nul, $sorted) = (0, 0, 1);
    my $prev;
    for my $i (0 .. $mo->{n} - 1) {
        for my $pair ([$mo->{orig}[$i], $mo->{len}], [$mo->{trans}[$i], $mo->{len}]) {
            my ($entry, $max) = @$pair;
            $oob = 1 if $entry->[1] + $entry->[0] > $max;
            $no_nul = 1 if substr($mo->{blob}, $entry->[1] + $entry->[0], 1) ne "\0";
        }
        my $msgid = substr($mo->{blob}, $mo->{orig}[$i][1], $mo->{orig}[$i][0]);
        $sorted = 0 if defined $prev && ($prev cmp $msgid) >= 0;
        $prev = $msgid;
    }
    ok(!$oob,  "$mo_rel every string offset+length is inside the file");
    ok(!$no_nul, "$mo_rel every string is NUL-terminated");
    ok($sorted, "$mo_rel msgids strictly increase (glibc bsearch precondition)");

    # The header entry (msgid "") sorts first and carries the charset.
    my $header = $mo->{map}{''};
    ok(defined $header && $header =~ /charset=UTF-8/,
        "$mo_rel header entry present with charset=UTF-8");

    # Full po<->mo agreement, mirroring build-mo.py: fuzzy and untranslated
    # entries are skipped, later duplicates override, the header is kept.
    # Compared in raw-byte space: the .mo tables hold UTF-8 bytes while the
    # .po parser hands back characters, and a hash lookup across the two
    # would silently miss every non-ASCII msgid (a UTF8-flagged string never
    # matches its byte-string twin), so encode the expected side up front.
    my %expected;
    for my $e (parse_po_entries($po_path)) {
        next if $e->{fuzzy} || $e->{drop};
        my ($mid, $mstr) = ($e->{msgid}, $e->{msgstr} // '');
        next if $mid ne '' && $mstr eq '';
        $expected{encode('UTF-8', $mid)} = encode('UTF-8', $mstr);
    }
    my @diff;
    for my $mid (sort keys %expected) {
        my $got = $mo->{map}{$mid};
        push @diff, $mid if !defined $got || $got ne $expected{$mid};
    }
    for my $mid (sort keys %{ $mo->{map} }) {
        push @diff, "extra:$mid" unless exists $expected{$mid};
    }
    is_deeply(\@diff, [],
        "$mo_rel matches $po_rel entry-for-entry (rebuilt, not stale)");
}

###############################################################################
# 2. Runtime gettext lookup (skipped when Locale::gettext / locales are
#    unavailable)
###############################################################################

my %RU = (Connect => 'Подключить', Cancel => 'Отмена', Import => 'Импорт',
          Close => 'Закрыть', Save => 'Сохранить', Quit => 'Выход');
my %IT = (Connect => 'Connetti', Cancel => 'Annulla', Import => 'Importa',
          Close => 'Chiudi', Save => 'Salva', Quit => 'Esci');
my $RT_TESTS = 6 * 2 + 2;    # 6 msgids x 2 locales + fallback + switch round

# Mirror PACUtils::_t's decode step: dgettext hands back bytes in the bound
# UTF-8 codeset, the app upgrades them to characters before display.  Comparing
# the raw bytes against the (character) expected literals would false-fail on
# any non-ASCII translation while vacuously passing on ASCII ones.
sub rt_gettext {
    my ($msgid) = @_;
    return decode('UTF-8',
        Locale::gettext::dgettext('asbru-cm', encode('UTF-8', $msgid)));
}

my ($rt_ready, $rt_why, $saved);
eval {
    require Locale::gettext;
    Locale::gettext->import(qw(dgettext bindtextdomain
                               bind_textdomain_codeset textdomain));
    require POSIX;
    POSIX->import(qw(setlocale LC_MESSAGES));
    1;
} or $rt_why = "Locale::gettext/POSIX unavailable: $@";

if (!$rt_why) {
    $saved = POSIX::setlocale(POSIX::LC_MESSAGES(), '');
    my $ru = POSIX::setlocale(POSIX::LC_MESSAGES(), $CATS[0][1]);
    my $it = POSIX::setlocale(POSIX::LC_MESSAGES(), $CATS[1][1]);
    POSIX::setlocale(POSIX::LC_MESSAGES(), $saved);
    if ($ru && $it) {
        $rt_ready = 1;
    } else {
        $rt_why = "$CATS[0][1] / $CATS[1][1] not installed";
    }
}

SKIP: {
    skip $rt_why || 'runtime gettext unavailable', $RT_TESTS unless $rt_ready;

    Locale::gettext::bindtextdomain('asbru-cm', "$ROOT/res/locale");
    Locale::gettext::bind_textdomain_codeset('asbru-cm', 'UTF-8');
    Locale::gettext::textdomain('asbru-cm');

    POSIX::setlocale(POSIX::LC_MESSAGES(), $CATS[0][1]);
    for my $m (sort keys %RU) {
        is(rt_gettext($m), $RU{$m}, "ru: dgettext('$m') resolves from the .mo");
    }
    POSIX::setlocale(POSIX::LC_MESSAGES(), $CATS[1][1]);
    for my $m (sort keys %IT) {
        is(rt_gettext($m), $IT{$m}, "it: dgettext('$m') resolves from the .mo");
    }

    is(rt_gettext('no_such_msgid_zz9'), 'no_such_msgid_zz9',
        'unknown msgid falls through unchanged');

    # Switching LC_MESSAGES must reload the catalog, not cache the first.
    POSIX::setlocale(POSIX::LC_MESSAGES(), $CATS[0][1]);
    my $a = rt_gettext('Connect');
    POSIX::setlocale(POSIX::LC_MESSAGES(), $CATS[1][1]);
    my $b = rt_gettext('Connect');
    POSIX::setlocale(POSIX::LC_MESSAGES(), $CATS[0][1]);
    my $c = rt_gettext('Connect');
    ok($a ne $b && $a eq $c,
        'locale switch reloads the catalog (ru != it, ru again == ru)');

    POSIX::setlocale(POSIX::LC_MESSAGES(), $saved);   # leave no trace
}

done_testing();