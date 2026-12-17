#!/usr/bin/env perl
use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use PACUtils;

subtest 'which_cached finds uname' => sub {
    my $u = PACUtils::which_cached('uname');
    ok(defined $u && $u ne '', 'uname found or cached');
};

subtest 'run_cmd captures stdout/stderr/exit' => sub {
    my ($out,$err,$code) = PACUtils::run_cmd({ argv => ['/bin/sh','-lc','echo ok; echo err 1>&2; exit 3'] });
    is($out, "ok\n", 'stdout captured');
    is($err, "err\n", 'stderr captured');
    is($code, 3, 'exit code captured');
};

subtest 'run_cmd stdin support' => sub {
    my ($out,$err,$code) = PACUtils::run_cmd({ argv => ['/bin/cat'], stdin => "hello" });
    is($out, 'hello', 'stdin piped to child');
    is($code, 0, 'exit code 0');
};

subtest 'cfg sanity check normalizes close to tray' => sub {
    my @cases = (
        [undef,    0, 'undef'],
        ['',       0, "''"],
        [0,        0, '0'],
        ['0',      0, "'0'"],
        [1,        1, '1'],
        ['1',      1, "'1'"],
        ['true',   1, "'true'"],
        ['yes',    1, "'yes'"],
        ['on',     1, "'on'"],
        ['false',  0, "'false'"],
        ['no',     0, "'no'"],
        ['off',    0, "'off'"],
        ['bogus',  0, "'bogus'"],
    );
    for my $case (@cases) {
        my ($input, $want, $label) = @$case;
        my $cfg = { defaults => { 'close to tray' => $input } };
        PACUtils::_cfgSanityCheck($cfg);
        is($cfg->{defaults}{'close to tray'}, $want,
            "close to tray $label -> $want");
    }
};

done_testing();
