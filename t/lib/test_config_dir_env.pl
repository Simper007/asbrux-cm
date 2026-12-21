#!/usr/bin/env perl
# Modules that resolve config paths must honor $ENV{ASBRU_CFG} (set by the
# environment or --config-dir) and otherwise fall back to the fork default
# ~/.config/asbrux-cm - never the old shared ~/.config/asbru.  Several
# modules evaluate the config dir at load time, so every check runs in a
# subprocess with a controlled environment and a private HOME.

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use IPC::Open3;
use Symbol qw(gensym);

my $root = File::Spec->rel2abs(File::Spec->catdir($RealBin, '..', '..'));
my $lib  = File::Spec->catdir($root, 'lib');

# Run a perl snippet with HOME/ASBRU_CFG controlled; returns (stdout, stderr, $?);
sub run_perl {
    my ($snippet, %env) = @_;
    my %run = %ENV;
    delete $run{ASBRU_CFG};
    delete $run{HOME};
    @run{keys %env} = values %env;
    local %ENV = %run;
    my $errfh = gensym;
    my $pid = open3(undef, my $outfh, $errfh, $^X, "-I$lib", '-e', $snippet);
    my $stdout = do { local $/; <$outfh> };
    my $stderr = do { local $/; <$errfh> };
    close $outfh;
    close $errfh;
    waitpid($pid, 0);
    return ($stdout // '', $stderr // '', $?);
}

# Run a utility script itself (not -e) with HOME/ASBRU_CFG controlled;
# returns (stdout, stderr, $?); $args is an optional arrayref.
sub run_script {
    my ($script, $args, %env) = @_;
    $args ||= [];
    my %run = %ENV;
    delete $run{ASBRU_CFG};
    delete $run{HOME};
    @run{keys %env} = values %env;
    local %ENV = %run;
    my $errfh = gensym;
    my $pid = open3(undef, my $outfh, $errfh, $^X, $script, @$args);
    my $stdout = do { local $/; <$outfh> };
    my $stderr = do { local $/; <$errfh> };
    close $outfh;
    close $errfh;
    waitpid($pid, 0);
    return ($stdout // '', $stderr // '', $?);
}

subtest 'PACSecurityConfig honors ASBRU_CFG and the fork default' => sub {
    # PACSecurityConfig resolves $CONFIG_DIR at load time and its default
    # config calls _t() (resolved through main:: in the real launcher), so
    # stub the helper inside the child before loading the module.
    my $snippet = q{
        BEGIN { *PACSecurityConfig::_t = sub { return $_[0] } }
        use PACSecurityConfig;
        PACSecurityConfig::load_security_config();
        print "loaded";
    };

    my $home = tempdir(CLEANUP => 1);
    my $cfg  = tempdir(CLEANUP => 1);
    my ($out, $err, $status) = run_perl($snippet, HOME => $home, ASBRU_CFG => $cfg);
    is($status, 0, 'explicit: subprocess exits cleanly') or diag($err);
    ok(-f File::Spec->catfile($cfg, 'security.yml'),
       'explicit: security.yml written under ASBRU_CFG');
    ok(!-e File::Spec->catdir($home, '.config', 'asbru'),
       'explicit: shared ~/.config/asbru untouched');
    ok(!-e File::Spec->catdir($home, '.config', 'asbrux-cm'),
       'explicit: fork default not created when ASBRU_CFG is set');

    my $home2 = tempdir(CLEANUP => 1);
    my ($out2, $err2, $status2) = run_perl($snippet, HOME => $home2);
    is($status2, 0, 'default: subprocess exits cleanly') or diag($err2);
    ok(-f File::Spec->catfile($home2, '.config', 'asbrux-cm', 'security.yml'),
       'default: security.yml written under ~/.config/asbrux-cm');
    ok(!-e File::Spec->catdir($home2, '.config', 'asbru'),
       'default: shared ~/.config/asbru not created');
};

subtest 'PACTLS honors ASBRU_CFG and the fork default' => sub {
    # PACTLS resolves the certificate dir at load time; store_certificate()
    # with a stub cert object (no Crypt::X509 needed) proves where the PEM
    # actually lands.
    my $snippet = q{
        { package StubCert; sub new { bless {}, shift } sub as_string { "stub-cert" } }
        use PACTLS;
        my $ok = PACTLS::store_certificate(StubCert->new, 1);
        print $ok ? "stored" : "failed";
    };

    my $home = tempdir(CLEANUP => 1);
    my $cfg  = tempdir(CLEANUP => 1);
    my ($out, $err, $status) = run_perl($snippet, HOME => $home, ASBRU_CFG => $cfg);
    is($status, 0, 'explicit: subprocess exits cleanly') or diag($err);
    is($out, 'stored', 'explicit: store_certificate returned true');
    ok(-f File::Spec->catfile($cfg, 'certificates', 'trusted.pem'),
       'explicit: trusted.pem written under ASBRU_CFG');
    ok(!-e File::Spec->catdir($home, '.config', 'asbru'),
       'explicit: shared ~/.config/asbru untouched');
    ok(!-e File::Spec->catdir($home, '.config', 'asbrux-cm'),
       'explicit: fork default not created when ASBRU_CFG is set');

    my $home2 = tempdir(CLEANUP => 1);
    my ($out2, $err2, $status2) = run_perl($snippet, HOME => $home2);
    is($status2, 0, 'default: subprocess exits cleanly') or diag($err2);
    ok(-f File::Spec->catfile($home2, '.config', 'asbrux-cm', 'certificates', 'trusted.pem'),
       'default: trusted.pem written under ~/.config/asbrux-cm');
    ok(!-e File::Spec->catdir($home2, '.config', 'asbru'),
       'default: shared ~/.config/asbru not created');
};

subtest 'PACCompatConfig honors ASBRU_CFG and the fork default' => sub {
    # get_compatibility_config_file() resolves the dir at call time.
    my $snippet = q{
        use PACCompatConfig;
        print PACCompatConfig::get_compatibility_config_file();
    };

    my $home = tempdir(CLEANUP => 1);
    my $cfg  = tempdir(CLEANUP => 1);
    my ($out, $err, $status) = run_perl($snippet, HOME => $home, ASBRU_CFG => $cfg);
    is($status, 0, 'explicit: subprocess exits cleanly') or diag($err);
    is($out, File::Spec->catfile($cfg, 'compatibility.yml'),
       'explicit: path points under ASBRU_CFG');

    my $home2 = tempdir(CLEANUP => 1);
    my ($out2, $err2, $status2) = run_perl($snippet, HOME => $home2);
    is($status2, 0, 'default: subprocess exits cleanly') or diag($err2);
    is($out2, File::Spec->catfile($home2, '.config', 'asbrux-cm', 'compatibility.yml'),
       'default: path points under ~/.config/asbrux-cm');
    unlike($out2, qr{/\.config/asbru/}, 'default: path never uses the shared dir');
};

subtest 'utils/migrate_encryption.pl honors ASBRU_CFG and the fork default' => sub {
    # With no profile present the utility dies with the resolved paths in
    # the error message, which proves which directory it inspected.
    my $script = File::Spec->catfile($root, 'utils', 'migrate_encryption.pl');

    my $home = tempdir(CLEANUP => 1);
    my $cfg  = tempdir(CLEANUP => 1);
    my ($out, $err, $status) = run_script($script, undef, HOME => $home, ASBRU_CFG => $cfg);
    isnt($status, 0, 'explicit: exits non-zero when no profile exists');
    like($err, qr/\Q$cfg\E/, 'explicit: error mentions the ASBRU_CFG directory');
    unlike($err, qr/\Q$home\E/, 'explicit: error never mentions the private HOME');

    my $home2 = tempdir(CLEANUP => 1);
    my ($out2, $err2, $status2) = run_script($script, undef, HOME => $home2);
    isnt($status2, 0, 'default: exits non-zero when no profile exists');
    like($err2, qr/\Q$home2\E\/\.config\/asbrux-cm/,
         'default: error mentions ~/.config/asbrux-cm');
    unlike($err2, qr/\Q$home2\E\/\.config\/asbru\//,
           'default: error never mentions the shared dir');

    # --config-file override must keep working after the change.
    my $home3  = tempdir(CLEANUP => 1);
    my $cfg3   = tempdir(CLEANUP => 1);
    my $custom = File::Spec->catfile($cfg3, 'custom.yml');
    my ($out3, $err3, $status3) =
        run_script($script, ['--config-file', $custom], HOME => $home3);
    isnt($status3, 0, 'override: exits non-zero when the custom profile is missing');
    like($err3, qr/\Q$custom\E/, 'override: error mentions the --config-file path');
    unlike($err3, qr/\Q$home3\E/, 'override: error never mentions the private HOME');
};

done_testing();