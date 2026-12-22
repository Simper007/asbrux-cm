#!/usr/bin/env perl
#
# Headless regression test for PACCompat::_applyTreeTheme() provider
# replacement (theme review follow-up C1).  A theme change re-applies the tree
# theme to the same widget; the previous run's CSS provider must be detached
# before the new one is attached.  Otherwise add_provider() stacks providers on
# the style context and the stale ones (same priority) keep applying their old
# rules on top of the new theme and leak.
#
# No GTK/display needed: the widget, its style context and the CSS provider
# factory are faked and the theme source is stubbed, so the test exercises
# exactly the replace-vs-stack logic and nothing else.
#
# Usage:
#   perl t/lib/test_tree_provider_replace.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;

eval { require PACCompat; 1 } or plan skip_all => "PACCompat not loadable: $@";

# Determinism: none of the environment overrides _applyTreeTheme() reads may be
# set, and the theme source is stubbed below so no GTK settings/Gdk probe runs.
delete local $ENV{ASBRU_FORCE_DARK};
delete local $ENV{GTK_THEME};
delete local $ENV{ASBRU_IS_APPIMAGE};
delete local $ENV{ASBRU_DEBUG};

# --- fakes -------------------------------------------------------------------

# A style context that records add_provider()/remove_provider() so the test can
# see whether a re-apply replaced the provider or stacked a second one.
{
    package FakeStyleContext;
    sub new { my ($class) = @_; return bless { providers => [] }, $class; }
    sub add_provider {
        my ($self, $provider, $priority) = @_;
        push @{ $self->{providers} }, $provider;
        return 1;
    }
    sub remove_provider {
        my ($self, $provider) = @_;
        my $id = $provider->{id};
        @{ $self->{providers} } = grep { $_->{id} != $id } @{ $self->{providers} };
        return 1;
    }
    sub count  { my ($self) = @_; return scalar @{ $self->{providers} }; }
    sub has_id { my ($self, $id) = @_; return scalar grep { $_->{id} == $id } @{ $self->{providers} }; }
}

# A stand-in TreeView: a blessed hashref (so _applyTreeTheme() can store
# _asbru_tree_css_provider on it) whose get_style_context() hands back one
# shared FakeStyleContext.
{
    package FakeTree;
    sub new { my ($class) = @_; return bless { _sc => FakeStyleContext->new() }, $class; }
    sub get_style_context { my ($self) = @_; return $self->{_sc}; }
}

# A stand-in widget whose style context is unavailable (review pass, minor):
# _applyTreeTheme() must fail cleanly instead of detaching the old provider
# and storing a new one it could never attach.
{
    package FakeNoContextTree;
    sub new { my ($class) = @_; return bless { }, $class; }
    sub get_style_context { return undef; }
}

# --- stubs -------------------------------------------------------------------

# The stubbed sub names appear only once in this file (the real calls live in
# PACCompat.pm), which would trip Perl's "used only once" heuristic.
no warnings 'once';

# Theme source: a fixed light theme, so tree_dark_decision() is deterministic
# and no GTK settings/Gdk probe runs.  is_dark is defined, so
# prefers_dark_theme() is never reached.
local *PACCompat::get_cached_theme_info = sub { return (is_dark => 0); };

# CSS provider factory: hand out uniquely-identified fake providers instead of
# real Gtk3::CssProvider objects (none is ever created, so no display is needed).
my $provider_seq = 0;
local *PACCompat::create_css_provider = sub {
    return bless { id => ++$provider_seq }, 'FakeCssProvider';
};
# CSS loading succeeds in the replacement scenarios below; the failure-path
# scenario overrides it locally.
local *PACCompat::load_css_from_data = sub { return 1; };

# --- tests ------------------------------------------------------------------

# A re-apply replaces the provider instead of stacking a second one.
{
    my $tree = FakeTree->new();
    my $sc   = $tree->get_style_context();

    ok(PACCompat::_applyTreeTheme($tree), 'the first apply succeeds');
    is($sc->count, 1, 'one provider is attached after the first apply');
    my $first = $tree->{_asbru_tree_css_provider};
    ok($first, 'the provider reference is stored on the widget');
    ok($sc->has_id($first->{id}), 'the attached provider is the stored one');

    # Theme change: _applyTreeTheme() runs again on the same widget.
    ok(PACCompat::_applyTreeTheme($tree), 'the re-apply succeeds');
    is($sc->count, 1, 'still exactly one provider after the re-apply (replaced, not stacked)');
    my $second = $tree->{_asbru_tree_css_provider};
    isnt($second->{id}, $first->{id}, 'the re-apply built a fresh provider');
    ok($sc->has_id($second->{id}), 'the new provider is attached');
    ok(!$sc->has_id($first->{id}), 'the previous provider was detached');
}

# Several theme changes in a row never accumulate providers.
{
    my $tree = FakeTree->new();
    my $sc   = $tree->get_style_context();
    PACCompat::_applyTreeTheme($tree) for 1 .. 5;
    is($sc->count, 1, 'five applies still leave exactly one provider');
}

# A re-apply whose CSS fails to load returns 0 and leaves the working provider
# attached (the detach happens only after the CSS loaded).
{
    my $tree = FakeTree->new();
    my $sc   = $tree->get_style_context();
    ok(PACCompat::_applyTreeTheme($tree), 'the baseline apply succeeds');
    my $kept = $tree->{_asbru_tree_css_provider};
    {
        local *PACCompat::load_css_from_data = sub { return 0; };
        is(PACCompat::_applyTreeTheme($tree), 0,
            'a re-apply whose CSS fails to load returns 0');
    }
    is($sc->count, 1, 'the failed re-apply did not change the provider count');
    is($tree->{_asbru_tree_css_provider}{id}, $kept->{id},
        'the working provider is still the stored one');
    ok($sc->has_id($kept->{id}), 'the original provider is still attached');
}

# A re-apply whose style context is unavailable returns 0 and leaves the
# working provider attached AND stored (review pass, minor): the old code
# detached the old provider, failed to attach the new one (no context) and
# stored the unattached provider instead.
{
    my $tree = FakeTree->new();
    my $sc   = $tree->get_style_context();
    ok(PACCompat::_applyTreeTheme($tree), 'the baseline apply succeeds');
    my $kept = $tree->{_asbru_tree_css_provider};
    {
        no warnings 'redefine';
        local *FakeTree::get_style_context = sub { return undef; };
        is(PACCompat::_applyTreeTheme($tree), 0,
            'a re-apply without a style context returns 0');
    }
    is($sc->count, 1, 'the working provider is still attached');
    is($tree->{_asbru_tree_css_provider}{id}, $kept->{id},
        'the working provider is still the stored one');
    ok($sc->has_id($kept->{id}), 'the original provider is still attached');
}

# A widget that never had a style context: the apply fails cleanly and stores
# nothing.
{
    my $tree = FakeNoContextTree->new();
    is(PACCompat::_applyTreeTheme($tree), 0,
        'a widget without a style context fails the apply cleanly');
    ok(!exists $tree->{_asbru_tree_css_provider},
        'no provider is stored for a widget that never got one');
}

done_testing();
