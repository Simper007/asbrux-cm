#!/usr/bin/env perl
# Tests for PACConfigDir: config dir default, migration-choice gates and the
# profile copy helper.  Pure File::Temp fixtures; never touches the real
# ~/.config and never launches GUI programs.

use strict; use warnings; use utf8;
use FindBin qw($RealBin);
use lib "$RealBin/../../lib";
use Test::More;
use Cwd ();
use File::Temp qw(tempdir);
use File::Spec;
use PACConfigDir qw(default_dir config_dir legacy_profile_dir
                    profile_migration_choice copy_profile_dir);

sub write_file {
    my ($path, $content) = @_;
    open my $fh, '>', $path or die "cannot write $path: $!";
    print $fh $content;
    close $fh or die "cannot close $path: $!";
}

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or die "cannot read $path: $!";
    local $/; my $data = <$fh>;
    close $fh;
    return $data;
}

subtest 'default_dir / config_dir / legacy_profile_dir' => sub {
    my $home = tempdir(CLEANUP => 1);
    {
        local $ENV{HOME} = $home;
        like(default_dir(), qr{/\.config/asbrux-cm$},
             'default_dir ends with .config/asbrux-cm');
        like(legacy_profile_dir(), qr{/\.config/asbru$},
             'legacy_profile_dir ends with .config/asbru');
        is(config_dir(), "$home/.config/asbrux-cm",
           'config_dir falls back to default when ASBRU_CFG unset');
    }
    {
        local $ENV{HOME}   = $home;
        my $custom = tempdir(CLEANUP => 1);
        local $ENV{ASBRU_CFG} = $custom;
        is(config_dir(), $custom, 'config_dir honors ASBRU_CFG');
    }
    {
        local $ENV{HOME}   = $home;
        local $ENV{ASBRU_CFG} = '';
        is(config_dir(), "$home/.config/asbrux-cm",
           'config_dir ignores empty ASBRU_CFG');
    }
};

subtest 'profile_migration_choice gate order' => sub {
    my $home   = tempdir(CLEANUP => 1);
    mkdir "$home/.config", 0700;
    my $legacy = "$home/.config/asbru";
    mkdir $legacy, 0700;
    write_file("$legacy/asbru.yml", "defaults: {}\n");
    my $target = "$home/.config/asbrux-cm";

    is_deeply([profile_migration_choice(cfg_dir => $target, cfg_explicit => 1,
                                         legacy_dir => $legacy, interactive => 1)],
              [0, 'explicit-config-dir'], 'explicit config dir skips');
    is_deeply([profile_migration_choice(cfg_dir => $target, skip => 1,
                                         legacy_dir => $legacy, interactive => 1)],
              [0, 'skip-flag'], 'skip flag skips');
    # explicit beats skip and everything else
    is_deeply([profile_migration_choice(cfg_dir => $target, cfg_explicit => 1,
                                         skip => 1, cfg_dir_check => 1,
                                         legacy_dir => $legacy, interactive => 0)],
              [0, 'explicit-config-dir'], 'explicit outranks skip and no-display');

    mkdir $target, 0700;
    is_deeply([profile_migration_choice(cfg_dir => $target,
                                         legacy_dir => $legacy, interactive => 1)],
              [0, 'target-exists'], 'existing target dir skips');
    rmdir $target;

    is_deeply([profile_migration_choice(cfg_dir => $target,
                                         legacy_dir => "$home/.config/nope",
                                         interactive => 1)],
              [0, 'no-legacy-dir'], 'missing legacy dir skips');

    mkdir "$home/.config/empty", 0700;
    is_deeply([profile_migration_choice(cfg_dir => $target,
                                         legacy_dir => "$home/.config/empty",
                                         interactive => 1)],
              [0, 'no-legacy-profile'],
              'legacy dir without asbru.yml/nfreeze skips');

    is_deeply([profile_migration_choice(cfg_dir => $target,
                                         legacy_dir => $legacy, interactive => 0)],
              [0, 'no-display'], 'no display skips');

    is_deeply([profile_migration_choice(cfg_dir => $target,
                                         legacy_dir => $legacy, interactive => 1)],
              [1, 'legacy-profile-found'], 'legacy profile found: ask');

    # asbru.nfreeze alone also counts as a profile
    mkdir "$home/.config/legacy2", 0700;
    write_file("$home/.config/legacy2/asbru.nfreeze", "frozen\n");
    is_deeply([profile_migration_choice(cfg_dir => $target,
                                         legacy_dir => "$home/.config/legacy2",
                                         interactive => 1)],
              [1, 'legacy-profile-found'], 'nfreeze-only legacy profile asks');
};

subtest 'copy_profile_dir copies tree, keeps src intact' => sub {
    my $home = tempdir(CLEANUP => 1);
    my $src  = "$home/asbru";
    my $dst  = "$home/asbrux-cm";
    mkdir $src, 0700;
    mkdir "$src/tmp", 0700;
    mkdir "$src/scripts", 0700;
    write_file("$src/asbru.yml",    "defaults:\n  language: ru\n");
    write_file("$src/asbru.tree",   "tree-data\n");
    write_file("$src/scripts/sample1.pl", "#!/usr/bin/perl\n1;\n");
    chmod 0755, "$src/scripts/sample1.pl";
    symlink("$src/asbru.yml", "$src/link.yml");

    my $n = copy_profile_dir($src, $dst);
    is($n, 3, 'three regular files copied');
    ok(-f "$dst/asbru.yml", 'yml copied');
    is(slurp("$dst/asbru.yml"), slurp("$src/asbru.yml"), 'contents match');
    is(slurp("$dst/asbru.tree"), "tree-data\n", 'tree file copied');
    ok(-d "$dst/tmp", 'empty subdir created');
    ok(-d "$dst/scripts", 'scripts subdir created');
    ok(!-l "$dst/link.yml", 'symlink skipped');
    is((stat("$dst/scripts/sample1.pl"))[2] & 0777, 0755,
       'executable bit preserved');
    is((stat($dst))[2] & 0777, 0700, 'dst dir is 0700') if $^O eq 'linux';

    # source untouched
    ok(-f "$src/asbru.yml", 'src yml still present');
    ok(-l "$src/link.yml", 'src symlink still present');
    is(slurp("$src/asbru.yml"), "defaults:\n  language: ru\n",
       'src contents unchanged');

    # re-run with existing dst: die, dst not overwritten
    eval { copy_profile_dir($src, $dst) };
    like($@, qr/already exists/, 'existing dst dies');
    is(slurp("$dst/asbru.yml"), "defaults:\n  language: ru\n",
       'dst not overwritten on failure');

    # missing source dies
    eval { copy_profile_dir("$home/nope", "$home/dst2") };
    like($@, qr/does not exist/, 'missing src dies');
};

subtest 'copy_profile_dir skips FIFOs' => sub {
    plan skip_all => 'mkfifo unavailable'
        unless $^O !~ /MSWin/ && eval { require POSIX; POSIX->can('mkfifo') };
    my $home = tempdir(CLEANUP => 1);
    my $src  = "$home/src";
    my $dst  = "$home/dst";
    mkdir $src, 0700;
    write_file("$src/real.yml", "x\n");
    POSIX::mkfifo("$src/fifo", 0600) or die "mkfifo failed: $!";

    my $n = copy_profile_dir($src, $dst);
    is($n, 1, 'only the regular file copied');
    ok(!-e "$dst/fifo", 'FIFO not present in dst');
};

subtest 'copy_profile_dir removes partial dst on failure' => sub {
    plan skip_all => 'running as root; chmod 000 would not block reads'
        if $< == 0;
    my $home = tempdir(CLEANUP => 1);
    my $src  = "$home/src";
    my $dst  = "$home/dst";
    mkdir $src, 0700;
    write_file("$src/aaa.yml",    "ok\n");
    write_file("$src/zzz-locked.yml", "secret\n");
    chmod 0000, "$src/zzz-locked.yml";

    my $ok = eval { copy_profile_dir($src, $dst); 1 };
    ok(!$ok, 'copy fails on unreadable file');
    like($@, qr/copy_profile_dir/, 'error mentions copy_profile_dir');
    ok(!-d $dst, 'partial dst tree removed');

    chmod 0644, "$src/zzz-locked.yml" if -e "$src/zzz-locked.yml";
};

subtest 'launcher default stays in sync with PACConfigDir' => sub {
    # brittle by design: the launcher needs the default inside BEGIN before
    # 'use lib', so it duplicates default_dir() as an inline string; this
    # scan keeps the two copies aligned.
    my $launcher = File::Spec->catfile($RealBin, '..', '..', 'asbrux-cm');
    open my $fh, '<', $launcher or die "cannot open $launcher: $!";
    local $/; my $code = <$fh>;
    close $fh;
    like($code,
         qr/\$ENV\{"ASBRU_CFG"\}\s*=\s*"\$ENV\{'HOME'\}\/\.config\/asbrux-cm"/,
         'launcher inline default points to .config/asbrux-cm');
    unlike($code,
           qr/\$ENV\{"ASBRU_CFG"\}\s*=\s*"\$ENV\{'HOME'\}\/\.config\/asbru"/,
           'old shared default is gone from the launcher');
};

subtest 'launcher wires --fresh-profile / ASBRU_MIGRATE' => sub {
    # brittle by design, like the sync scan above: pins the CLI wiring.
    my $launcher = File::Spec->catfile($RealBin, '..', '..', 'asbrux-cm');
    open my $fh, '<', $launcher or die "cannot open $launcher: $!";
    local $/; my $code = <$fh>;
    close $fh;
    like($code, qr/--fresh-profile/, 'launcher documents --fresh-profile');
    like($code, qr/ASBRU_MIGRATE/,   'launcher honors ASBRU_MIGRATE');
};

subtest 'launcher migration block wiring' => sub {
    # brittle by design: the migration dialog/copy live in the launcher.
    my $launcher = File::Spec->catfile($RealBin, '..', '..', 'asbrux-cm');
    open my $fh, '<', $launcher or die "cannot open $launcher: $!";
    local $/; my $code = <$fh>;
    close $fh;
    like($code, qr/profile_migration_choice/, 'launcher consults profile_migration_choice');
    like($code, qr/copy_profile_dir/,         'launcher uses copy_profile_dir');
    like($code, qr/_wConfirm\(undef,/,        'migration dialog is standalone (undef parent)');
    like($code, qr/ASBRU_CFG_EXPLICIT/,       'launcher passes the explicit-dir flag');
    like($code, qr/eq PACConfigDir::default_dir\(\)/,
         'pac auto-migration gated on the fork default dir');
};

done_testing();
