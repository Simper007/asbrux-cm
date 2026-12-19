#!/usr/bin/perl
#
# Test that PACConfigData works without JSON::PP installed.
#
# Usage:
#   perl t/lib/test_configdata_json.pl
#

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use File::Spec;

my $root = File::Spec->rel2abs(File::Spec->catdir($Bin, '..', '..'));
unshift @INC, File::Spec->catdir($root, 'lib');

# Test 1: Module loads successfully
my $loaded = eval { require PACConfigData; PACConfigData->import(qw(clone_data serialize_data deserialize_data load_yaml_config save_yaml_config)); 1 };
ok($loaded, "PACConfigData loads successfully") or diag("Load error: $@");

# Test 2: YAML round-trip works (doesn't need JSON::PP)
my $tmpdir = tempdir(CLEANUP => 1);
my $yaml_file = File::Spec->catfile($tmpdir, 'test.yaml');
my $test_data = { defaults => { version => '1.0' }, environments => { uuid1 => { name => 'Test' } } };

my $saved = PACConfigData::save_yaml_config($test_data, $yaml_file);
ok($saved, "save_yaml_config works");

my $loaded_data = PACConfigData::load_yaml_config($yaml_file);
ok(defined $loaded_data, "load_yaml_config works");
is_deeply($loaded_data, $test_data, "YAML round-trip preserves data");

# Test 3: JSON serialize/deserialize works if JSON::PP is available
my $has_json = eval { require JSON::PP; 1 };
SKIP: {
    skip "JSON::PP not installed", 2 unless $has_json;
    
    my $json_str = PACConfigData::serialize_data($test_data, 'json');
    ok(defined $json_str, "serialize_data json works");
    
    # deserialize_data uses eval internally; check it doesn't die
    my $decoded = eval { PACConfigData::deserialize_data($json_str, 'json') };
    ok(defined $decoded, "deserialize_data json works") or diag("Deserialize error: $@");
}

# Test 4: Subprocess test — block JSON::PP and verify module still loads
my $libdir = File::Spec->catdir($root, 'lib');
my $child_code = <<'PERL';
use strict;
use warnings;
use lib '__LIBDIR__';

# Block JSON::PP from loading by intercepting require
BEGIN {
    unshift @INC, sub {
        my ($subclass, $filename) = @_;
        return undef unless defined $filename;
        if ($filename =~ m{JSON/PP\.pm$}i) {
            die "JSON::PP blocked for test\n";
        }
        return undef;
    };
}

# Try to load PACConfigData
my $ok = eval { require PACConfigData; 1 };
if (!$ok) {
    print "FAIL: PACConfigData failed to load: $@\n";
    exit 1;
}

# YAML operations should still work
my $data = { test => 123 };
my $yaml = eval { PACConfigData::serialize_data($data, 'yaml') };
if (!defined $yaml) {
    print "FAIL: YAML serialize failed: $@\n";
    exit 1;
}

# JSON operations should fail gracefully (return undef/0)
my $json = PACConfigData::serialize_data($data, 'json');
if (defined $json) {
    print "FAIL: JSON serialize should return undef when JSON::PP blocked\n";
    exit 1;
}

print "OK\n";
exit 0;
PERL

# Replace __LIBDIR__ with actual path
$child_code =~ s/__LIBDIR__/$libdir/g;

my $tmp_script = File::Spec->catfile($tmpdir, 'child_test.pl');
open my $fh, '>', $tmp_script or die "Cannot write test script: $!";
print $fh $child_code;
close $fh;

my $result = system($^X, $tmp_script);
is($result, 0, "PACConfigData works without JSON::PP (subprocess test)");

done_testing();
