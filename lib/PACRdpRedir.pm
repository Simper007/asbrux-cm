package PACRdpRedir;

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

use strict;
use warnings;
use utf8;

# Module's functions/variables to export
use Exporter 'import';
our @EXPORT_OK = qw(default_redir add_default next_share share_base safe_home ensure_dir);

=head1 NAME

PACRdpRedir - Default disk-redirect helpers shared by the RDP method editors

=head1 DESCRIPTION

The RDP connection editors (PACMethod_xfreerdp, PACMethod_rdesktop) offer an
optional default disk redirect: when a connection has no explicit disk
redirect, the editor shows a share of C<$HOME/RDP> under the current user
name. The logic lives here so both editors share one implementation and it
can be unit-tested without Gtk3/DISPLAY.

Everything except L</ensure_dir> is side-effect free (reads C<%ENV> only);
the option parsers of the method modules must never call the helpers that
touch the filesystem.

=cut

# Matches any disk-redirect token in a raw connection options string, so the
# default is never injected on top of an explicit configuration - including
# redirects the option parser could not map (e.g. '/drives:' or an xfreerdp
# path containing spaces).
my $DISK_OPTION_RE = qr{(?:^|\s)(?:/drive:|/drives(?::|\s|$)|-r\s+disk:)};

=head2 default_redir()

Returns C<($share, $path)> for the default disk redirect, or an empty list
when the environment does not allow one: HOME/USER missing or outside a
strict whitelist, or HOME is the filesystem root. The values end up in the
C</drive:share,path> / C<-r disk:share="path"> option syntax, in the
C<file://> URI built for the path widget and eventually in the shell command
line that runs the connection, so only unambiguous characters are accepted:
HOME must be an absolute path of C<[A-Za-z0-9._/+@-]> characters, USER of
C<[A-Za-z0-9._-]>; spaces, quotes, '=', ',', backslashes and shell
metacharacters (C<$>, C<`>, C<;>, C<&>, C<|>, C<#>, C<%>, ...) are rejected
instead of being escaped after the fact. Share names longer than the
8-character FreeRDP limit are truncated. USER is taken from C<$ENV{USER}>
only (no getpwuid fallback) so a stripped-down environment can disable the
default predictably.

=cut
sub default_redir {
    my $home = safe_home();
    my $user = $ENV{'USER'};
    return () unless defined $home;
    return () unless defined $user && $user =~ m{\A[A-Za-z0-9._\-]+\z};
    # FreeRDP/RDP share names are limited to 8 characters.
    return (substr($user, 0, 8), "$home/RDP");
}

=head2 safe_home()

Returns C<$ENV{HOME}> with trailing slashes stripped when it passes the same
whitelist L</default_redir> applies, or undef when HOME is missing or unsafe.
The editors' '+' button uses it so a manually added record never carries an
empty or unsafe path (which would be dropped on save and, for xfreerdp paths
containing spaces, break option parsing).

=cut
sub safe_home {
    my $home = $ENV{'HOME'};
    return undef unless defined $home && $home ne '';
    # Strict whitelist: see L</default_redir> for why arbitrary characters
    # are rejected instead of escaped.
    return undef unless $home =~ m{\A/[A-Za-z0-9._/+@\-]+\z};
    $home =~ s{/+$}{};
    return undef if $home eq '';
    return $home;
}

=head2 add_default($options_hashref, $cfg_string)

Injects the default disk redirect into the options hash returned by a method
module's C<_parseCfgToOptions>. Returns 1 when a record was added, 0
otherwise:

=over 4

=item * 0 if C<$options> is not a hash reference;

=item * 0 if C<redirDisk> exists but is not an array reference (corrupt
options are left untouched rather than dying on the push);

=item * 0 if the options already contain a disk redirect record;

=item * 0 if the raw C<$cfg_string> contains any disk-redirect token (guards
against records the parser could not map);

=item * 0 if L</default_redir> has nothing to offer.

=cut
sub add_default {
    my ($options, $cfg) = @_;
    return 0 unless ref $options eq 'HASH';
    if (exists $$options{'redirDisk'}) {
        return 0 unless ref $$options{'redirDisk'} eq 'ARRAY';
        return 0 if @{ $$options{'redirDisk'} };
    }
    return 0 if defined $cfg && $cfg =~ $DISK_OPTION_RE;
    my ($share, $path) = default_redir();
    return 0 unless defined $share;
    push @{ $$options{'redirDisk'} }, { redirDiskShare => $share, redirDiskPath => $path };
    return 1;
}

=head2 next_share($base, \@taken)

Returns the first free share name derived from C<$base>, or undef when none
is available. C<$base> is truncated to the 8-character FreeRDP share-name
limit first. Share names are compared case-insensitively (Windows/RDP
semantics). The plain C<$base> wins when free; otherwise numeric suffixes
2..99 are appended within the 8-character FreeRDP share-name limit,
truncating C<$base> when needed (C<abcdefgh> with the base taken yields
C<abcdefg2>).

=cut
sub next_share {
    my ($base, $taken) = @_;
    return undef unless defined $base && $base ne '';
    $base = substr($base, 0, 8);    # FreeRDP/RDP share-name limit
    $taken = [] unless ref $taken eq 'ARRAY';
    my %used = map { lc($_) => 1 } grep { defined $_ && $_ ne '' } @$taken;
    return $base unless $used{ lc $base };
    for my $suffix (2 .. 99) {
        my $maxlen = 8 - length $suffix;
        next if $maxlen < 1;
        my $name = substr($base, 0, $maxlen) . $suffix;
        return $name unless $used{ lc $name };
    }
    return undef;
}

=head2 share_base()

Returns a safe base name for new disk-redirect records: C<$ENV{USER}> when
it passes the same whitelist as L</default_redir> (truncated to the
8-character limit), or C<share> when USER is missing or unsafe. Unlike
L</default_redir> this never declines: the editors' '+' button must stay
usable in a stripped-down environment, where L</default_redir> simply offers
no default record.

=cut
sub share_base {
    my $user = $ENV{'USER'};
    return 'share' unless defined $user && $user =~ m{\A[A-Za-z0-9._\-]+\z};
    return substr($user, 0, 8);
}

=head2 ensure_dir($path)

Creates C<$path> with mode 0700 when it does not exist yet. Returns 1 on
success or when the directory already exists, 0 on failure (with a C<WARN:>
line on STDERR). Never dies, so a read-only home cannot break the editor.

The helper itself accepts any path; the "only the default path is ever
created" invariant is enforced by the callers, which compare each record
path against L</default_redir> before calling it.

=cut
sub ensure_dir {
    my ($path) = @_;
    return 0 unless defined $path && $path ne '';
    return 1 if -d $path;
    my $ok = mkdir $path, 0700;
    # Capture errno now: the -d re-check below may overwrite $! (ENOENT on a
    # path that still does not exist) and hide the real reason (EACCES,
    # ENOTDIR, ...).
    my $err = $!;
    return 1 if $ok;
    # Another process may have created it between the check and the mkdir:
    # that is success, not a warning.
    return 1 if -d $path;
    print STDERR "WARN: Cannot create RDP share directory '$path': $err\n";
    return 0;
}

# END: PACRdpRedir

1;