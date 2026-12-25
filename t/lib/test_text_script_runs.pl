#!/usr/bin/perl
#
# Test PACUtils::split_text_script_runs() and PACUtils::plan_text_layout(),
# the pure helpers behind the experimental "auto-layout" clipboard typing into
# embedded RDP sessions (PACTerminal::_sendRdpAutoLayoutClipboardText).
#
# Both helpers are pure string functions (no GTK/X/I-O); the only reason this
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

# Neutral-only plan: every run has toggle undef (typed in the active layout)
{
    my @runs = PACUtils::split_text_script_runs('12345 !?');
    my @plan = PACUtils::plan_text_layout(\@runs, 'cyrillic');
    is(scalar(grep { defined $_->{toggle} } @plan), 0,
       'neutral-only plan has no toggles');
}

# Simulation invariant: applying the toggles to the mirror yields the wanted
# script at every script run (the layout is always right when the plan is right).
{
    foreach my $initial ('cyrillic', 'latin') {
        my $input = 'абв ghi жэ klm опр';
        my @runs = PACUtils::split_text_script_runs($input);
        my @plan = PACUtils::plan_text_layout(\@runs, $initial);
        my $mirror = $initial;
        my $ok = 1;
        foreach my $step (@plan) {
            next if $step->{script} eq 'neutral';
            $mirror = $step->{script} if $step->{toggle};
            $ok = 0 if $mirror ne $step->{script};
        }
        ok($ok, "simulation: mirror matches wanted script (initial $initial)");
    }
}

done_testing();
