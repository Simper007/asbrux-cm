#!/usr/bin/perl
#
# Test PACUtils::split_text_script_runs(), PACUtils::plan_text_layout(),
# PACUtils::rdp_char_keyseq() and the rdp_key_chunks() /
# rdp_normalize_line_endings() helpers - the pure functions behind the
# experimental "auto-layout" clipboard typing into embedded RDP sessions
# (PACTerminal::_sendRdpAutoLayoutClipboardText).
#
# All helpers are pure string functions (no GTK/X/I-O); the only reason this
# test needs a display is that loading PACUtils initialises Gtk3.
#
# Usage:
#   perl t/lib/test_text_script_runs.pl
#

use strict;
use warnings;
use utf8;
use Test::More;
use FindBin qw($Bin);

# Skip if no display (PACUtils initializes Gtk3)
if (!$ENV{DISPLAY} && !$ENV{WAYLAND_DISPLAY}) {
    plan skip_all => 'DISPLAY is not set (PACUtils initializes Gtk3)';
}

use lib "$Bin/../../lib", "$Bin/../../lib/ex", "$Bin/../../lib/method";

use PACUtils;
use Encode qw(encode);

# Render a run list as a compact ASCII-safe string for comparisons.
sub runs_str {
    my (@runs) = @_;
    return join(' | ', map { "$_->{script}:<<$_->{text}>>" } @runs);
}

# Render a plan list the same way, carrying the planner's layout/toggle
# fields: "script/layout:<<text>>:toggle".
sub plan_str {
    my (@plan) = @_;
    return join(' | ',
                map { "$_->{script}/$_->{layout}:<<$_->{text}>>:$_->{toggle}" }
                @plan);
}

# ---------------------------------------------------------------- splitter ---

# undef / empty input
is(runs_str(PACUtils::split_text_script_runs(undef)), '', 'undef yields no runs');
is(runs_str(PACUtils::split_text_script_runs('')), '', 'empty string yields no runs');

# Pure Latin -> single latin run
is(runs_str(PACUtils::split_text_script_runs('hello world')),
   'latin:<<hello world>>', 'pure latin is one latin run');

# Pure Cyrillic -> single cyrillic run
is(runs_str(PACUtils::split_text_script_runs('привет мир')),
   'cyrillic:<<привет мир>>', 'pure cyrillic is one cyrillic run');

# Digits / punctuation only -> single neutral run
is(runs_str(PACUtils::split_text_script_runs('12345 ,.!?"')),
   'neutral:<<12345 ,.!?">>', 'digits and punctuation only is one neutral run');

# Neutral chars merge into the surrounding script run (no gratuitous toggles)
is(runs_str(PACUtils::split_text_script_runs('привет, мир! 2')),
   'cyrillic:<<привет, мир! 2>>', 'cyrillic with punctuation/spaces/digits stays one run');
is(runs_str(PACUtils::split_text_script_runs('hello, world! 2')),
   'latin:<<hello, world! 2>>', 'latin with punctuation/spaces/digits stays one run');

# Alternating scripts split at boundaries; trailing neutrals merge forward
is(runs_str(PACUtils::split_text_script_runs('abc жэ rty')),
   'latin:<<abc >> | cyrillic:<<жэ >> | latin:<<rty>>',
   'alternating scripts split at boundaries, trailing space merges');

# Leading neutral chars attach to the first script run
is(runs_str(PACUtils::split_text_script_runs("  \n123 hello")),
   "latin:<<  \n123 hello>>", 'leading neutrals attach to the first latin run');

# Cyrillic-Latin-Cyrillic without spaces
is(runs_str(PACUtils::split_text_script_runs('abcПРИВЕТdef')),
   'latin:<<abc>> | cyrillic:<<ПРИВЕТ>> | latin:<<def>>',
   'script boundary without spaces splits cleanly');

# Ё/ё are Cyrillic
is(runs_str(PACUtils::split_text_script_runs('Ёлка')),
   'cyrillic:<<Ёлка>>', 'Cyrillic Yo (U+0401) is cyrillic');

# Greek / CJK / emoji are neutral (documented, out of scope)
is(runs_str(PACUtils::split_text_script_runs('αβγ')),
   'neutral:<<αβγ>>', 'Greek letters are neutral');

# Invariants: reconstruction and no adjacent same non-neutral script
{
    my $input = "Смешанный текст 42 with latin and\nпереносы + αβγ";
    my @runs = PACUtils::split_text_script_runs($input);
    is(join('', map { $_->{text} } @runs), $input, 'joining runs reproduces the input');
    is(encode('UTF-8', join('', map { $_->{text} } @runs)),
       encode('UTF-8', $input), 'UTF-8 byte round-trip holds');
    my $prev = '';
    my $ok = 1;
    foreach my $r (@runs) {
        next if $r->{script} eq 'neutral';
        $ok = 0 if $r->{script} eq $prev;
        $prev = $r->{script};
    }
    ok($ok, 'no two adjacent runs share a non-neutral script');
}

# ---------------------------------------------------------------- planner ----

# [cyr, lat, cyr] starting on cyrillic: type, toggle, toggle
{
    my @runs = PACUtils::split_text_script_runs('привет hello мир');
    my @plan = PACUtils::plan_text_layout(\@runs, 'cyrillic');
    is(runs_str(@plan),
       'cyrillic:<<привет >> | latin:<<hello >> | cyrillic:<<мир>>',
       'planner keeps script/text of each run');
    is(join(',', map { $_->{toggle} } @plan), '0,1,1',
       'initial cyrillic: toggles are 0,1,1');
    is(join(',', map { $_->{layout} } @plan), 'cyrillic,latin,cyrillic',
       'borrow-free plan: layout tracks the script run');
}

# Same input starting on latin: toggle before every run
{
    my @runs = PACUtils::split_text_script_runs('привет hello мир');
    my @plan = PACUtils::plan_text_layout(\@runs, 'latin');
    is(join(',', map { $_->{toggle} } @plan), '1,1,1',
       'initial latin: toggles are 1,1,1');
}

# [lat, cyr] starting on latin: no toggle first, then one
{
    my @runs = PACUtils::split_text_script_runs('hello мир');
    my @plan = PACUtils::plan_text_layout(\@runs, 'latin');
    is(join(',', map { $_->{toggle} } @plan), '0,1',
       'initial latin with latin-first text: toggles are 0,1');
}

# Neutral-only plan of characters SHARED by both tables: one step in the
# baseline (home) layout, toggle always defined (0 - the remote already has
# that layout at the start of a run).  Neutral characters only the OTHER
# table carries are covered by the borrowing section below.
{
    my @runs = PACUtils::split_text_script_runs('12345 !?');
    my @plan = PACUtils::plan_text_layout(\@runs, 'cyrillic');
    is(plan_str(@plan), 'neutral/cyrillic:<<12345 !?>>:0',
       'neutral-only plan: one home-layout step, toggle 0');
    @plan = PACUtils::plan_text_layout(\@runs, 'latin');
    is(plan_str(@plan), 'neutral/latin:<<12345 !?>>:0',
       'neutral-only plan follows the baseline layout');
}

# ------------------------------------------------------------ borrowing ----

# The live regression: '#' is script-neutral, so the splitter attaches it to
# the surrounding Cyrillic run, and RU ЙЦУКЕН has no '#'.  The planner splits
# the run around it: type up to '#', switch to EN for the cluster, switch
# back to RU for the digits.  Borrow-free plans stay byte-identical to the
# pre-borrow ones (the tests above are unchanged for that reason).
{
    my $input = 'Собран: 18 июля 2021 г. 11:40 в задании #279549';
    my @runs = PACUtils::split_text_script_runs($input);
    my @plan = PACUtils::plan_text_layout(\@runs, 'cyrillic');
    is(plan_str(@plan),
       'cyrillic/cyrillic:<<Собран: 18 июля 2021 г. 11:40 в задании >>:0'
       . ' | cyrillic/latin:<<#>>:1'
       . ' | cyrillic/cyrillic:<<279549>>:1',
       'live regression: # borrows EN inside a Cyrillic run, digits return');
    is(PACUtils::rdp_char_keyseq('#', 'latin'), 'shift+12',
       'live regression: EN # = Shift+kc12');
    @plan = PACUtils::plan_text_layout(\@runs, 'latin');
    is(join(',', map { $_->{toggle} } @plan), '1,1,1',
       'live regression on a latin baseline: every segment toggles');
}

# Consecutive borrowed characters merge into ONE segment (one toggle pair);
# a leading neutral char rides the first script run and can open the plan
# with a borrowed segment.
{
    my @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('цена $&@ всего') ], 'cyrillic');
    is(plan_str(@plan),
       'cyrillic/cyrillic:<<цена >>:0'
       . ' | cyrillic/latin:<<$&@>>:1'
       . ' | cyrillic/cyrillic:<< всего>>:1',
       'consecutive borrowed characters merge into one segment');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('#привет') ], 'cyrillic');
    is(plan_str(@plan), 'cyrillic/latin:<<#>>:1 | cyrillic/cyrillic:<<привет>>:1',
       'borrow at run start: the plan opens with the borrowed segment');
}

# A run ending on a borrowed segment leaves the mirror on the other layout;
# the next run may repeat that layout without a toggle - alternation is a
# per-run property, across run boundaries toggle=0 is legitimate.
{
    my @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('привет#hello') ], 'cyrillic');
    is(plan_str(@plan),
       'cyrillic/cyrillic:<<привет>>:0 | cyrillic/latin:<<#>>:1'
       . ' | latin/latin:<<hello>>:0',
       'borrowed segment at run end: the next latin run needs no toggle');
    is(join(',', map { $_->{toggle} } @plan), '0,1,0',
       'cross-run: toggles are 0,1,0 (no redundant switch)');
}

# The No-sign (U+2116) is RU-only: it borrows RU inside an EN run, and in an
# all-neutral text it borrows whenever the baseline lacks it.
{
    my @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('abc №5') ], 'latin');
    is(plan_str(@plan),
       'latin/latin:<<abc >>:0 | latin/cyrillic:<<№>>:1'
       . ' | latin/latin:<<5>>:1',
       'No-sign borrows RU inside an EN run');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('№') ], 'latin');
    is(plan_str(@plan), 'neutral/cyrillic:<<№>>:1',
       'all-neutral text borrows RU for the No-sign on a latin baseline');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('№') ], 'cyrillic');
    is(plan_str(@plan), 'neutral/cyrillic:<<№>>:0',
       'all-neutral No-sign on a cyrillic baseline needs no toggle');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('#') ], 'cyrillic');
    is(plan_str(@plan), 'neutral/latin:<<#>>:1',
       'all-neutral text borrows EN for # on a cyrillic baseline');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('#') ], 'latin');
    is(plan_str(@plan), 'neutral/latin:<<#>>:0',
       'all-neutral # on a latin baseline needs no toggle');
}

# Characters absent from BOTH tables (emoji, Greek, Cyrillic letters outside
# RU ЙЦУКЕН) are absorbed into the surrounding segment: an open segment takes
# them; before the first typeable character of a run they buffer until a
# segment opens.  They are skipped and counted by the typing path, and the
# reconstruction invariant holds.
{
    my @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('а😀#б') ], 'cyrillic');
    is(plan_str(@plan),
       'cyrillic/cyrillic:<<а😀>>:0 | cyrillic/latin:<<#>>:1'
       . ' | cyrillic/cyrillic:<<б>>:1',
       'untypeable emoji rides the open segment (absorption)');
    is(join('', map { $_->{text} } @plan), 'а😀#б',
       'absorption keeps the reconstruction invariant');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('а#😀') ], 'cyrillic');
    is(plan_str(@plan), 'cyrillic/cyrillic:<<а>>:0 | cyrillic/latin:<<#😀>>:1',
       'trailing untypeable char rides the borrowed segment');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('привет 😀 мир') ], 'cyrillic');
    is(plan_str(@plan), 'cyrillic/cyrillic:<<привет 😀 мир>>:0',
       'a lone emoji inside a run does not split it');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('😀α') ], 'cyrillic');
    is(plan_str(@plan), 'neutral/cyrillic:<<😀α>>:0',
       'all-untypeable neutral text: one home step, everything skipped');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('😀а') ], 'cyrillic');
    is(plan_str(@plan), 'cyrillic/cyrillic:<<😀а>>:0',
       'leading untypeable char rides the first home segment');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('😀#а') ], 'cyrillic');
    is(plan_str(@plan),
       'cyrillic/latin:<<😀#>>:1 | cyrillic/cyrillic:<<а>>:1',
       'pending untypeable char rides the segment that opens after it');
}

# An all-untypeable SCRIPT run (table-exotic letters such as the Ukrainian
# ї, absent from both tables) emits one segment in the ACTIVE layout: those
# characters cannot be typed anywhere, so no toggle is spent and the remote
# stays where it was.
{
    my @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('ї') ], 'latin');
    is(plan_str(@plan), 'cyrillic/latin:<<ї>>:0',
       'all-untypeable script run: mirror layout, toggle 0');
    @plan = PACUtils::plan_text_layout(
        [ PACUtils::split_text_script_runs('hello ї') ], 'cyrillic');
    is(plan_str(@plan),
       'latin/latin:<<hello >>:1 | cyrillic/latin:<<ї>>:0',
       'all-untypeable script run after a latin run: no switch back');
}

# The most important correctness invariant over a borrow-heavy corpus, both
# baselines: (a) the plan reproduces the input; (b) every character of every
# step is typeable in the step's layout or absent from BOTH tables - the
# planner must never park a borrowable character in a layout that cannot
# type it; (c) adjacent steps of one run differ in layout; (d) no empty step;
# (e) the toggle flags align the remote-layout mirror with every step's
# layout (the planner is the single source of truth for all layout
# decisions: script switches AND borrow switches).
{
    my @corpus = (
        'абв ghi жэ klm опр',
        'Собран: 18 июля 2021 г. 11:40 в задании #279549',
        'цена $&@ всего',
        'abc №5',
        'привет#hello',
        'а#😀б$',
        'hello ї',
        '12345 !?',
        '😀α',
        "Смешанный текст 42 with latin and\nпереносы + αβγ",
    );
    foreach my $initial ('cyrillic', 'latin') {
        foreach my $input (@corpus) {
            my @runs = PACUtils::split_text_script_runs($input);
            my @plan = PACUtils::plan_text_layout(\@runs, $initial);
            is(join('', map { $_->{text} } @plan), $input,
               "corpus ($initial): plan reproduces the input");
            my ($bad_char, $empty, $adjacent, $mirror_ok) = (0, 0, 0, 1);
            my ($prev_script, $prev_layout);
            my $mirror = $initial;
            foreach my $step (@plan) {
                $empty++ unless length $step->{text};
                if (defined $prev_script
                    && $step->{script} eq $prev_script
                    && $step->{layout} eq $prev_layout) {
                    $adjacent++;
                }
                ($prev_script, $prev_layout) = ($step->{script}, $step->{layout});
                $mirror_ok = 0
                    if $step->{toggle} != (($mirror ne $step->{layout}) ? 1 : 0);
                $mirror = $step->{layout} if $step->{toggle};
                $mirror_ok = 0 if $mirror ne $step->{layout};
                foreach my $ch (split //, $step->{text}) {
                    next if defined PACUtils::rdp_char_keyseq($ch, $step->{layout});
                    $bad_char++ unless !defined PACUtils::rdp_char_keyseq($ch, 'cyrillic')
                                    && !defined PACUtils::rdp_char_keyseq($ch, 'latin');
                }
            }
            is($bad_char, 0,
               "corpus ($initial): every char typeable in its step or absent from both tables");
            is($empty, 0, "corpus ($initial): no empty step");
            is($adjacent, 0,
               "corpus ($initial): adjacent steps within a run differ in layout");
            ok($mirror_ok,
               "corpus ($initial): toggles align the mirror with each layout");
        }
    }
}

# An empty run list yields an empty plan (the caller never gets here with
# empty text: the splitter returns no runs and the sender returns early).
{
    is(scalar(PACUtils::plan_text_layout([], 'cyrillic')), 0,
       'empty run list yields an empty plan');
}

# ------------------------------------------------------ char => keycode table ---

# rdp_char_keyseq(): one decoded character -> 'xdotool key' sequence for the
# REMOTE layout ($layout 'cyrillic'|'latin').  The tables are generated from
# the authoritative XKB files (ru winkeys / us basic) and pinned; the
# spot-checks below plus the coverage invariants guard them against edits.

# RU (ЙЦУКЕН, Windows punctuation): letters, punctuation, control keys.
# Descriptions stay ASCII (U+ notation) to keep TAP output warning-free.
is(PACUtils::rdp_char_keyseq('а', 'cyrillic'),   '41',       'RU: U+0430 = kc41');
is(PACUtils::rdp_char_keyseq('А', 'cyrillic'),   'shift+41', 'RU: U+0410 = Shift+kc41');
is(PACUtils::rdp_char_keyseq('й', 'cyrillic'),   '24',       'RU: U+0439 = kc24');
is(PACUtils::rdp_char_keyseq('Ж', 'cyrillic'),   'shift+47', 'RU: U+0416 = Shift+kc47');
is(PACUtils::rdp_char_keyseq('№', 'cyrillic'),   'shift+12', 'RU: U+2116 = Shift+kc12');
is(PACUtils::rdp_char_keyseq(';', 'cyrillic'),   'shift+13', 'RU: ; = Shift+kc13');
is(PACUtils::rdp_char_keyseq(':', 'cyrillic'),   'shift+15', 'RU: : = Shift+kc15');
is(PACUtils::rdp_char_keyseq(',', 'cyrillic'),   'shift+61', 'RU: , = Shift+kc61');
is(PACUtils::rdp_char_keyseq('.', 'cyrillic'),   '61',       'RU: . = kc61');
is(PACUtils::rdp_char_keyseq('/', 'cyrillic'),   'shift+51', 'RU: / = Shift+kc51');
is(PACUtils::rdp_char_keyseq('\\', 'cyrillic'),  '51',       'RU: backslash = kc51');
is(PACUtils::rdp_char_keyseq(' ', 'cyrillic'),   '65',       'RU: space = kc65');
is(PACUtils::rdp_char_keyseq("\n", 'cyrillic'),  '36',       'RU: LF = Return kc36');
is(PACUtils::rdp_char_keyseq("\r", 'cyrillic'),  '36',       'RU: CR = Return kc36');
is(PACUtils::rdp_char_keyseq("\t", 'cyrillic'),  '23',       'RU: tab = kc23');

# RU genuinely cannot type these (no simple position in Windows RU ЙЦУКЕН):
# the planner borrows EN for them (see the borrowing tests above); the raw
# table still refuses, which is what the borrow decision relies on.
is(PACUtils::rdp_char_keyseq('a', 'cyrillic'), undef, 'RU: Latin letter refuses');
is(PACUtils::rdp_char_keyseq('@', 'cyrillic'), undef, 'RU: @ refuses');
is(PACUtils::rdp_char_keyseq('#', 'cyrillic'), undef, 'RU: # refuses');
is(PACUtils::rdp_char_keyseq('|', 'cyrillic'), undef, 'RU: | refuses');

# EN (us basic): the same characters plus the ones RU lacks.
is(PACUtils::rdp_char_keyseq('a', 'latin'), '38',       'EN: a = kc38');
is(PACUtils::rdp_char_keyseq('A', 'latin'), 'shift+38', 'EN: A = Shift+kc38');
is(PACUtils::rdp_char_keyseq('@', 'latin'), 'shift+11', 'EN: @ = Shift+kc11');
is(PACUtils::rdp_char_keyseq('#', 'latin'), 'shift+12', 'EN: # = Shift+kc12');
is(PACUtils::rdp_char_keyseq(',', 'latin'), '59',       'EN: , = kc59');
is(PACUtils::rdp_char_keyseq('.', 'latin'), '60',       'EN: . = kc60');
is(PACUtils::rdp_char_keyseq('/', 'latin'), '61',       'EN: / = kc61');
is(PACUtils::rdp_char_keyseq('?', 'latin'), 'shift+61', 'EN: ? = Shift+kc61');
is(PACUtils::rdp_char_keyseq('|', 'latin'), 'shift+51', 'EN: | = Shift+kc51');
is(PACUtils::rdp_char_keyseq(' ', 'latin'), '65',       'EN: space = kc65');
is(PACUtils::rdp_char_keyseq("\r", 'latin'), '36',      'EN: CR = Return kc36');
is(PACUtils::rdp_char_keyseq('ж', 'latin'), undef,      'EN: Cyrillic refuses');

# Coverage invariant: the EN table covers every printable ASCII character.
{
    my $missing = 0;
    for my $cp (0x20 .. 0x7E) {
        $missing++ unless defined PACUtils::rdp_char_keyseq(chr($cp), 'latin');
    }
    is($missing, 0, 'EN table covers every printable ASCII character');
}

# Table sizes pinned to the verified generation (regenerate => update both).
{
    my %n = (cyrillic => 0, latin => 0);
    for my $cp (0x09, 0x0A, 0x0D, 0x20 .. 0x7E,
                0x410 .. 0x42F, 0x430 .. 0x44F, 0x401, 0x451, 0x2116) {
        for my $layout (keys %n) {
            $n{$layout}++ if defined PACUtils::rdp_char_keyseq(chr($cp), $layout);
        }
    }
    is($n{cyrillic}, 98, 'RU table size pinned at 98 entries');
    is($n{latin},    98, 'EN table size pinned at 98 entries');
}

# The borrowable sets pinned exactly over the same scan range: RU-lacking
# but EN-present (borrow candidates inside Cyrillic runs) and EN-lacking
# but RU-present (inside EN runs).  67 + 67 + 31 shared = 165 codepoints,
# consistent with the 98/98 table sizes pinned above.
{
    my (@ru_missing, @en_missing, $shared);
    for my $cp (0x09, 0x0A, 0x0D, 0x20 .. 0x7E,
                0x410 .. 0x42F, 0x430 .. 0x44F, 0x401, 0x451, 0x2116) {
        my $ru = PACUtils::rdp_char_keyseq(chr($cp), 'cyrillic');
        my $en = PACUtils::rdp_char_keyseq(chr($cp), 'latin');
        if    (!defined $ru && defined $en) { push @ru_missing, $cp }
        elsif (defined $ru && !defined $en) { push @en_missing, $cp }
        elsif (defined $ru && defined $en) { $shared++ }
    }
    is(join(' ', map { sprintf('U+%04X', $_) } sort { $a <=> $b } @ru_missing),
       join(' ', map { sprintf('U+%04X', $_) }
            (0x23, 0x24, 0x26, 0x27, 0x3C, 0x3E, 0x40,
             0x41 .. 0x5A, 0x5B, 0x5D, 0x5E, 0x60,
             0x61 .. 0x7A, 0x7B, 0x7C, 0x7D, 0x7E)),
       'RU-lacking set pinned: 15 punctuation + 52 Latin letters, all EN-present');
    is(join(' ', map { sprintf('U+%04X', $_) } sort { $a <=> $b } @en_missing),
       join(' ', map { sprintf('U+%04X', $_) }
            (0x401, 0x410 .. 0x42F, 0x430 .. 0x44F, 0x451, 0x2116)),
       'EN-lacking set pinned: 66 Cyrillic letters + No-sign, all RU-present');
    is($shared, 31, 'shared set pinned at 31 (tab/LF/CR + 28 printable ASCII)');
}

# Shape invariant: every defined sequence is '[shift+]<keycode 1..255>',
# exactly what 'xdotool key' accepts.
{
    my $bad = 0;
    for my $layout ('cyrillic', 'latin') {
        for my $cp (0x09, 0x0A, 0x0D, 0x20 .. 0x7E,
                    0x410 .. 0x42F, 0x430 .. 0x44F, 0x401, 0x451, 0x2116) {
            my $seq = PACUtils::rdp_char_keyseq(chr($cp), $layout);
            next unless defined $seq;
            $bad++ unless $seq =~ /^(?:shift\+)?(\d+)$/ && $1 >= 1 && $1 <= 255;
        }
    }
    is($bad, 0, 'every defined sequence is a valid xdotool keysequence');
}

# Bad inputs refuse rather than guess (the caller skips and warns).
is(PACUtils::rdp_char_keyseq('a', 'neutral'), undef, 'neutral is not a layout');
is(PACUtils::rdp_char_keyseq('a', undef),     undef, 'undef layout refuses');
is(PACUtils::rdp_char_keyseq('a', ''),        undef, 'empty layout refuses');
is(PACUtils::rdp_char_keyseq('ab', 'latin'),  undef, 'multi-char input refuses');
is(PACUtils::rdp_char_keyseq('',  'latin'),   undef, 'empty input refuses');
is(PACUtils::rdp_char_keyseq(undef, 'latin'), undef, 'undef input refuses');

# ------------------------------------------------- chunking / line endings ---

# rdp_normalize_line_endings(): clipboard text from Windows tools carries
# \r\n, and both \r and \n map to Return in the key tables - the typing path
# normalises BEFORE splitting, otherwise every line break types two Returns.
is(PACUtils::rdp_normalize_line_endings("a\r\nb"),    "a\nb",  'CRLF becomes LF');
is(PACUtils::rdp_normalize_line_endings("a\rb"),      "a\nb",  'lone CR becomes LF');
is(PACUtils::rdp_normalize_line_endings("a\nb"),      "a\nb",  'LF stays LF');
is(PACUtils::rdp_normalize_line_endings("a\r\n\r\nb"), "a\n\nb", 'consecutive CRLFs become consecutive LFs');
is(PACUtils::rdp_normalize_line_endings("l1\r\nl2\r\n"), "l1\nl2\n", 'trailing CRLF becomes LF');
is(PACUtils::rdp_normalize_line_endings(""),          '',     'empty string stays empty');
is(PACUtils::rdp_normalize_line_endings(undef),       undef,  'undef stays undef');
{
    my $once = PACUtils::rdp_normalize_line_endings("a\r\nb\rc\n");
    is($once, PACUtils::rdp_normalize_line_endings($once),
       'normalisation is idempotent');
    unlike($once, qr/\r/, 'no CR survives normalisation');
}
# Integration with the splitter: a normalised CRLF inside mixed text stays one
# cyrillic run (the LF is a neutral char that attaches to the script run) - no
# doubled Return can reach the typing path.
is(runs_str(PACUtils::split_text_script_runs(
       PACUtils::rdp_normalize_line_endings("привет\r\nмир"))),
   'cyrillic:<<привет' . "\n" . 'мир>>',
   'normalised CRLF yields one run with a single LF');

# rdp_key_chunks(): slice the per-character keysequences of one run into
# chunks of at most $size entries, so every 'xdotool key' invocation stays
# short enough for a meaningful per-chunk timeout and focus re-check.
{
    my @seqs = map { "kc$_" } (1 .. 400);

    # Degenerate inputs yield NO chunks: the caller must not invoke xdotool.
    is(scalar @{ PACUtils::rdp_key_chunks([], 200) }, 0,
       'empty seqs yield no chunks');
    is(scalar @{ PACUtils::rdp_key_chunks(undef, 200) }, 0,
       'undef seqs yield no chunks');
    is(scalar @{ PACUtils::rdp_key_chunks(\@seqs, 0) }, 0,
       'zero chunk size yields no chunks');
    is(scalar @{ PACUtils::rdp_key_chunks(\@seqs, -1) }, 0,
       'negative chunk size yields no chunks');
    is(scalar @{ PACUtils::rdp_key_chunks(\@seqs, undef) }, 0,
       'undef chunk size yields no chunks');

    # The size must be a positive integer: a fractional or non-numeric size
    # would mis-slice the loop (fractional indices, or ~N/epsilon iterations);
    # $seqs must be an array ref, not a string or hash that dies on deref.
    is(scalar @{ PACUtils::rdp_key_chunks(\@seqs, 2.5) }, 0,
       'fractional chunk size yields no chunks');
    is(scalar @{ PACUtils::rdp_key_chunks(\@seqs, '200 keys') }, 0,
       'non-numeric chunk size yields no chunks');
    is(scalar @{ PACUtils::rdp_key_chunks(\@seqs, '0') }, 0,
       'string zero chunk size yields no chunks');
    is(scalar @{ PACUtils::rdp_key_chunks(\@seqs, '10') }, 40,
       'numeric-string chunk size slices normally');
    is(scalar @{ PACUtils::rdp_key_chunks('not an array ref', 200) }, 0,
       'string seqs yields no chunks');
    is(scalar @{ PACUtils::rdp_key_chunks({}, 200) }, 0,
       'hashref seqs yields no chunks');

    # Boundaries around the production chunk size (200).
    my @c1 = @{ PACUtils::rdp_key_chunks([ '41' ], 200) };
    is(scalar @c1, 1, 'one seq yields one chunk');
    is(scalar @{ $c1[0] }, 1, 'the chunk holds the single seq');

    my @c199 = @{ PACUtils::rdp_key_chunks([ @seqs[0 .. 198] ], 200) };
    is(scalar @c199, 1, '199 seqs stay in one chunk');
    is(scalar @{ $c199[0] }, 199, 'the single chunk holds all 199');

    my @c200 = @{ PACUtils::rdp_key_chunks([ @seqs[0 .. 199] ], 200) };
    is(scalar @c200, 1, '200 seqs stay in one chunk (exact fit)');
    is(scalar @{ $c200[0] }, 200, 'the chunk holds exactly 200');

    my @c201 = @{ PACUtils::rdp_key_chunks([ @seqs[0 .. 200] ], 200) };
    is(scalar @c201, 2, '201 seqs split into two chunks');
    is(scalar @{ $c201[0] }, 200, 'first chunk is full (200)');
    is(scalar @{ $c201[1] }, 1,   'second chunk holds the remainder (1)');

    my @c400 = @{ PACUtils::rdp_key_chunks(\@seqs, 200) };
    is(scalar @c400, 2, '400 seqs split into two full chunks');
    is(scalar @{ $c400[0] }, 200, 'first of 400 is full');
    is(scalar @{ $c400[1] }, 200, 'second of 400 is full');

    # Chunk size 1: every seq in its own chunk, order preserved.
    my @c1s = @{ PACUtils::rdp_key_chunks([ 'a', 'b', 'c' ], 1) };
    is(scalar @c1s, 3, 'chunk size 1 yields one chunk per seq');
    is_deeply(\@c1s, [ [ 'a' ], [ 'b' ], [ 'c' ] ], 'chunk size 1 keeps order');

    # Content invariant: flattening the chunks reproduces the input exactly
    # (no seq lost, none reordered, none duplicated).
    my @flat = map { @$_ } @{ PACUtils::rdp_key_chunks(\@seqs, 200) };
    is(scalar @flat, 400, 'flattened chunks hold all 400 seqs');
    is($flat[0], 'kc1', 'first seq intact');
    is($flat[399], 'kc400', 'last seq intact');
    is(join(',', @flat), join(',', @seqs), 'flattening reproduces the input');
}

done_testing();
