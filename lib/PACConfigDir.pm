package PACConfigDir;

###############################################################################
# This file is part of AsbruX Connection Manager
#
# Copyright (C) 2026 Artem Naumov <simper@outlook.com>
#
# AsbruX Connection Manager is free software: you can redistribute it and/or
# modify it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# AsbruX Connection Manager is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License version 3
# along with AsbruX Connection Manager.
# If not, see <http://www.gnu.org/licenses/gpl-3.0.html>.
###############################################################################

# Single source of truth for the configuration directory (1.0.1 split): the
# fork defaults to ~/.config/asbrux-cm and no longer shares ~/.config/asbru
# with upstream asbru-cm.  Pure Perl (no Gtk3) so the launcher and utility
# scripts can use it without pulling in the GUI stack.
#
# NOTE: the launcher (asbrux-cm) duplicates default_dir() as an inline string
# inside its BEGIN block, because it needs the default before 'use lib'.
# Keep the two in sync; t/lib/test_config_dir.pl checks this.

use strict;
use warnings;
use utf8;

use Carp;
use Cwd ();
use Exporter 'import';
use File::Copy ();
use File::Find;
use File::Path qw(remove_tree);
use File::Spec;

our @EXPORT_OK = qw(
    default_dir
    config_dir
    legacy_profile_dir
    profile_migration_choice
    copy_profile_dir
);

our $VERSION = '1.0.1';

# Fork-specific default configuration directory (since the 1.0.1 split).
sub default_dir {
    return "$ENV{HOME}/.config/asbrux-cm";
}

# Effective configuration directory: ASBRU_CFG (set by the environment or by
# --config-dir) when present, otherwise the fork default.
sub config_dir {
    return $ENV{ASBRU_CFG} if defined $ENV{ASBRU_CFG} && $ENV{ASBRU_CFG} ne '';
    return default_dir();
}

# Directory used by upstream asbru-cm and by pre-split AsbruX installs.
sub legacy_profile_dir {
    return "$ENV{HOME}/.config/asbru";
}

# Decide whether to offer the one-time profile migration dialog.
# Returns ($ask, $reason).  Gate order is stable; tests rely on it:
#   explicit-config-dir -> skip-flag -> target-exists -> no-legacy-dir
#   -> no-legacy-profile -> no-display -> legacy-profile-found
sub profile_migration_choice {
    my (%o) = @_;

    my $cfg_dir      = $o{cfg_dir};
    my $cfg_explicit = $o{cfg_explicit} ? 1 : 0;
    my $skip         = $o{skip} ? 1 : 0;
    my $legacy_dir   = defined $o{legacy_dir} ? $o{legacy_dir} : legacy_profile_dir();
    my $interactive  = $o{interactive} ? 1 : 0;

    return (0, 'explicit-config-dir') if $cfg_explicit;
    return (0, 'skip-flag')           if $skip;
    return (0, 'target-exists')       if defined $cfg_dir && -e $cfg_dir;
    return (0, 'no-legacy-dir')       if !defined $legacy_dir || !-d $legacy_dir;
    return (0, 'no-legacy-profile')
        if !-e "$legacy_dir/asbru.yml" && !-e "$legacy_dir/asbru.nfreeze";
    return (0, 'no-display') if !$interactive;

    return (1, 'legacy-profile-found');
}

# Recursively copy a profile directory.  $src is only ever read: it is never
# moved, modified or deleted.  Symlinks, sockets, FIFOs and devices are
# skipped; regular files keep their permission bits (& 0777); directories are
# created 0700.  Relative $src/$dst resolve against the cwd on entry; both
# are absolutised before the copy, because File::Find chdirs during the
# traversal and a relative destination would otherwise resolve against the
# changed cwd (it could even write inside $src).  Any warning raised while
# walking or copying counts as a failure - File::Find warns and skips
# subtrees it cannot read, which would otherwise mean a silent partial
# migration.  On any error the freshly created $dst tree is removed and
# die() is raised with the reason and the cleanup status, so callers can
# fall back to a clean start.  Returns the number of regular files copied.
sub copy_profile_dir {
    my ($src, $dst) = @_;

    croak "copy_profile_dir: missing source or destination path"
        if !defined $src || !defined $dst || $src eq '' || $dst eq '';
    croak "copy_profile_dir: source directory '$src' does not exist"
        if !-d $src;
    croak "copy_profile_dir: destination '$dst' already exists"
        if -e $dst;
    croak "copy_profile_dir: source and destination must differ"
        if File::Spec->rel2abs($src) eq File::Spec->rel2abs($dst);

    # Walk absolute paths only (see the comment above).
    my $src_abs = File::Spec->rel2abs($src);
    my $dst_abs = File::Spec->rel2abs($dst);
    my $copied  = 0;
    my $cwd     = Cwd::getcwd();

    my @walk_warns;
    my $ok = eval {
        # Only die-worthy operations run inside the block; anything that
        # warns (e.g. File::Find's "Can't cd to" on an unreadable subtree)
        # means the copy may be incomplete, so fail instead of silently
        # migrating half a profile.
        local $SIG{__WARN__} = sub { push @walk_warns, $_[0] };
        _make_dir_priv($dst_abs, 0700);
        find(
            {
                follow => 0,    # never follow symlinks out of the profile
                wanted => sub {
                    my $path = $File::Find::name;
                    return if -l $path;    # symlinks: skip entirely
                    if (-d _) {           # directories
                        my $target = _target_path($path, $src_abs, $dst_abs);
                        _make_dir_priv($target, 0700) if !-d $target;
                        return;
                    }
                    return unless -f _;    # sockets/FIFOs/devices: skip
                    my $target = _target_path($path, $src_abs, $dst_abs);
                    File::Copy::copy($path, $target)
                        or die "copy_profile_dir: copy '$path' -> '$target' failed: $!";
                    my @st = stat($path)
                        or die "copy_profile_dir: stat '$path' failed: $!";
                    chmod(($st[2] & 0777), $target)
                        or die "copy_profile_dir: chmod '$target' failed: $!";
                    $copied++;
                },
            },
            $src_abs,
        );
        1;
    };
    # File::Find chdirs during the traversal and may leave the process inside
    # the walked tree when it dies; restore the caller's directory.
    chdir($cwd) if defined $cwd && -d $cwd;
    if (!$ok || @walk_warns) {
        my $err = $@ || '';
        if (@walk_warns) {
            my $detail = join("\n  ", @walk_warns);
            $err = "copy_profile_dir: traversal warned, copy incomplete:\n  $detail"
                 . ($err ne '' ? "\n  $err" : '');
        }
        $err = 'copy_profile_dir: unknown error' if $err eq '';
        # Remove only the tree this call created; $src was never modified.
        # $dst_abs, because cwd may have been left inside the walked tree.
        if (-d $dst_abs && !-l $dst_abs) {
            my $rm_errors;
            my $rm_died = !eval { remove_tree($dst_abs, { error => \$rm_errors }); 1 };
            my $rm_err  = $@;    # capture now, before anything can clobber it
            my @rm = ref $rm_errors eq 'ARRAY' ? @$rm_errors : ();
            # The -d post-check is the version-independent authority: it also
            # catches a fatal die inside remove_tree (the error option does
            # not trap those) and a File::Path that would only carp.
            if ($rm_died || @rm || -d $dst_abs) {
                my $why = @rm
                    ? join('; ',
                           map { my ($f, $m) = %$_; ($f ne '' ? "$f: $m" : $m) } @rm)
                    : ($rm_err || 'unknown error');
                $err .= "\nCleanup of the partial destination failed: $why";
                # Only claim a leftover tree when one is actually there:
                # remove_tree can die after having removed everything.
                $err .= "; partial profile left at '$dst_abs'" if -d $dst_abs;
            }
        }
        die $err;
    }

    return $copied;
}

# Map a walked source path onto the destination tree.
sub _target_path {
    my ($path, $src_abs, $dst) = @_;
    my $rel = File::Spec->abs2rel($path, $src_abs);
    return File::Spec->catfile($dst, $rel);
}

# mkdir -p with an explicit mode, independent of the process umask.
sub _make_dir_priv {
    my ($dir, $mode) = @_;
    croak "_make_dir_priv: empty directory" if !defined $dir || $dir eq '';
    return 1 if -d $dir;
    my @parts = File::Spec->splitdir($dir);
    pop @parts;
    my $parent = File::Spec->catdir(@parts);
    _make_dir_priv($parent, $mode) if $parent ne '' && !-d $parent;
    mkdir($dir, $mode) or die "copy_profile_dir: mkdir '$dir' failed: $!";
    chmod($mode, $dir) or die "copy_profile_dir: chmod '$dir' failed: $!";
    return 1;
}

1;

__END__

=head1 NAME

PACConfigDir - configuration directory default and profile migration helpers

=head1 DESCRIPTION

Single source of truth for where AsbruX Connection Manager keeps its
profile.  Since the 1.0.1 config-dir split the fork defaults to
C<~/.config/asbrux-cm> and no longer shares C<~/.config/asbru> with
upstream asbru-cm.  The module is pure Perl (no Gtk3) so the launcher and
utility scripts can use it without loading the GUI stack.

The launcher (F<asbrux-cm>) duplicates L</default_dir> as an inline string
inside its C<BEGIN> block because it needs the default before C<use lib>.
Keep the two in sync; F<t/lib/test_config_dir.pl> checks this.

=head1 FUNCTIONS

=head2 default_dir

Returns the fork default: C<$ENV{HOME}/.config/asbrux-cm>.

=head2 config_dir

Returns C<$ENV{ASBRU_CFG}> when set and non-empty, otherwise
L</default_dir>.  This is the effective configuration directory.

=head2 legacy_profile_dir

Returns C<$ENV{HOME}/.config/asbru>: the directory used by upstream
asbru-cm and by pre-split AsbruX installs.

=head2 profile_migration_choice(%options)

Returns C<($ask, $reason)> telling the launcher whether to offer the
one-time migration dialog.  Options: C<cfg_dir>, C<cfg_explicit>,
C<skip>, C<legacy_dir>, C<interactive>.  Reasons (in gate order):
C<explicit-config-dir>, C<skip-flag>, C<target-exists>,
C<no-legacy-dir>, C<no-legacy-profile>, C<no-display>,
C<legacy-profile-found>.

=head2 copy_profile_dir($src, $dst)

Recursively copies a profile directory.  C<$src> is only read; symlinks,
sockets, FIFOs and devices are skipped; regular files keep their mode
(C<& 0777>); directories are created 0700.  Relative C<$src>/C<$dst>
resolve against the cwd on entry and are absolutised before the copy, so
the destination can never resolve against File::Find's changed cwd.  Any
warning raised while walking the source counts as a failure (a skipped
subtree would otherwise mean a silent partial migration).  On error the
freshly created C<$dst> tree is removed and C<die> is raised with the
reason and the cleanup status; if the cleanup itself fails, the message
says so and names the leftover directory.  Returns the number of regular
files copied.

=head1 AUTHOR

AsbruX Connection Manager team.

=head1 LICENSE

GPL-3.0-or-later.

=cut
