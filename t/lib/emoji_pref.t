use strict;
use utf8;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../../lib";

my $have_pacutils = eval { require PACUtils; 1 };
if (!$have_pacutils) {
	plan skip_all => 'PACUtils could not be loaded (Gtk3 not available in test env)';
}
PACUtils->import();

plan tests => 10;

ok($have_pacutils, 'PACUtils loaded');

# Simulate main config presence
$PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'ui emojis'} = 1;

is(PACUtils::emoji('X'), 'X', 'emoji() passes through when enabled');
like(PACUtils::_maybe_strip_emojis('🚀 Start ✨'), qr/Start/, '_maybe_strip_emojis leaves text intact when enabled');

$PACMain::FUNCS{_MAIN}{_CFG}{'defaults'}{'ui emojis'} = 0;

is(PACUtils::emoji('X'), '', 'emoji() returns empty when disabled');
my $stripped = PACUtils::_maybe_strip_emojis('🚀 Start ✨ ✅');
like($stripped, qr/^\s*Start\s*$/, '_maybe_strip_emojis strips emojis when disabled');

# Production stores the blessed PACMain object in $PACMain::FUNCS{_MAIN}
# (ref() yields 'PACMain', not 'HASH'), so the config lookup must cope
# with that shape and not only with the unblessed hashrefs above.
{
	local $PACMain::FUNCS{_MAIN} = bless { _CFG => { defaults => { 'ui emojis' => 0 } } }, 'PACMain';
	local $ENV{ASBRU_EMOJI_MODE} = 1; # the config value must win over the env override
	is(PACUtils::emojis_enabled(), 0, 'the blessed main config disables emojis and beats ASBRU_EMOJI_MODE');
	is(PACUtils::emoji('X'), '', 'emoji() honours the blessed main config');
}
{
	# A main object without a usable config must not die; fall through.
	local $PACMain::FUNCS{_MAIN} = bless {}, 'PACMain';
	local $ENV{ASBRU_EMOJI_MODE} = 0;
	is(PACUtils::emojis_enabled(), 0, 'blessed main without config falls back to the env override');
}
{
	local $PACMain::FUNCS{_MAIN} = bless {}, 'PACMain';
	local $ENV{ASBRU_EMOJI_MODE};
	delete $ENV{ASBRU_EMOJI_MODE};
	is(PACUtils::emojis_enabled(), 1, 'blessed main without config or env defaults to enabled');
}

pass('emoji preference tests completed');
