#!/usr/bin/env perl
#
# Wiring tests for the sandboxed legacy-dumper config load in
# PACMain::_readConfiguration(): a legitimate asbru.dumper must become
# _CFG (and be persisted to asbru.nfreeze), while a crafted dump must be
# rejected without executing any code.
#
# Usage:
#   perl t/lib/test_dumper_config_load.pl
#

use strict;
use warnings;
use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib", "$RealBin/../../lib/ex",
        "$RealBin/../../lib/edit", "$RealBin/../../lib/method";
use Test::More;
use File::Temp qw(tempdir);
use Storable qw(retrieve);
use Data::Dumper;
use Cwd qw(abs_path);

# PACEdit/PACMethod resolve lib/method modules through FindBin's $RealBin,
# which would otherwise point at this test's directory (t/lib) instead of
# the repo root.  Override the FindBin globals before PACMain is compiled.
# ASBRU_CFG must point into a temp dir BEFORE PACMain is loaded: the config
# file paths ($CFG_FILE_DUMPER & friends) are lexicals computed from it at
# module load time and cannot be reassigned afterwards.
my $tmp;
BEGIN {
    $FindBin::RealBin = abs_path("$RealBin/../..") or die "cannot resolve repo root";
    $FindBin::Bin     = $FindBin::RealBin;
    require File::Temp;
    $tmp = File::Temp::tempdir('asbru_dumper_wiring_XXXXXX', TMPDIR => 1, CLEANUP => 1);
    $ENV{ASBRU_CFG} = $tmp;
}

# Hard require on purpose: wrapping this in eval + skip_all would silently
# skip the whole file whenever PACMain fails to load, masking real
# regressions instead of reporting them.
require PACMain;

my $DUMPER = "$tmp/asbru.dumper";
my $NFREEZE = "$tmp/asbru.nfreeze";

sub write_dumper {
    my ($content) = @_;
    open(my $fh, '>:utf8', $DUMPER) or die "cannot write $DUMPER: $!";
    print {$fh} $content;
    close $fh;
}

sub run_read_configuration {
    my ($self) = @_;
    my $stderr = '';
    {
        local *STDERR;
        open(STDERR, '>', \$stderr) or die "cannot capture STDERR: $!";
        $self->_readConfiguration(0);    # 0 = no splash screen
    }
    return $stderr;
}

unlink($NFREEZE);

###################################################################
# Legitimate dumper: loads, becomes _CFG and is persisted
###################################################################
{
    local $Data::Dumper::Indent = 1;
    local $Data::Dumper::Purity = 1;
    my $cfg = {
        defaults => { language => 'ru', theme => 'asbru-dark' },
        environments => {
            'uuid-1' => { name => 'Srv', method => 'ssh', ip => '10.0.0.1' },
        },
        tmp => {},
    };
    write_dumper(Dumper($cfg));

    my $self = bless {}, 'PACMain';
    my $stderr = run_read_configuration($self);

    like($stderr, qr/INFO: Used config file .*asbru\.dumper/, 'INFO line names the dumper file');
    unlike($stderr, qr/ERROR: Could not load config file/, 'no load error reported');
    ok(ref($self->{_CFG}) eq 'HASH', '_CFG is a hash');
    is($self->{_CFG}{defaults}{language}, 'ru', 'user value survives the load');
    is($self->{_CFG}{environments}{'uuid-1'}{name}, 'Srv', 'connection record survives');
    ok(-f $NFREEZE, 'loaded config was persisted to asbru.nfreeze');
    my $stored = retrieve($NFREEZE);
    is($stored->{environments}{'uuid-1'}{name}, 'Srv', 'persisted config holds the connection');
}

###################################################################
# Crafted dumper: rejected, no code execution, no config persisted
###################################################################
{
    unlink($NFREEZE);
    my $pwned = "$tmp/PWNED";
    write_dumper(qq{\$VAR1 = { defaults => { language => 'ru' } };\nsystem('touch $pwned');\n\$VAR1\n});

    my $self = bless {}, 'PACMain';
    my $stderr = run_read_configuration($self);

    like($stderr, qr/ERROR: Could not load config file from .*asbru\.dumper/, 'ERROR line names the dumper file');
    ok(!-e $pwned, 'payload code was not executed');
    ok(!-f $NFREEZE, 'rejected dump was not persisted');
    ok(ref($self->{_CFG}) eq 'HASH', 'failed load leaves an empty config for fresh creation');
}

###################################################################
# Garbage dumper: reported as a load failure, startup continues
###################################################################
{
    unlink($NFREEZE);
    write_dumper("this is not a dumper file\n");

    my $self = bless {}, 'PACMain';
    my $stderr = run_read_configuration($self);

    like($stderr, qr/ERROR: Could not load config file from/, 'garbage dump reports a load error');
    like($stderr, qr/No configuration file found/, 'startup continues with a fresh config');
    ok(!-f $NFREEZE, 'garbage dump was not persisted');
}

###################################################################
# Oversized dumper: rejected before slurp, startup continues
###################################################################
{
    unlink($NFREEZE);
    write_dumper(Dumper({ defaults => { language => 'ru' }, padding => 'x' x 500 }));

    my $self = bless {}, 'PACMain';
    my $stderr;
    {
        # The limit is a package variable, so the wiring test can lower it
        # instead of writing a 10 MiB file.
        no warnings 'once';
        local $PACSafe::DUMPER_MAX_BYTES = 256;
        $stderr = run_read_configuration($self);
    }

    like($stderr, qr/ERROR: Could not load config file from .*asbru\.dumper.*too large/s,
         'oversized dump reports a load error');
    ok(!-f $NFREEZE, 'oversized dump was not persisted');
    ok(ref($self->{_CFG}) eq 'HASH', 'oversized dump leaves an empty config');
}

done_testing();
