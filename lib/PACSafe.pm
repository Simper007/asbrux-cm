package PACSafe;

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

use File::Spec;
use File::Temp qw(tempfile);
use IO::Handle ();
use Storable ();
use Safe ();
use Scalar::Util qw(blessed reftype refaddr);

# Module's functions to export
use Exporter 'import';
our @EXPORT_OK = qw(sh_quote atomic_write atomic_nstore log_relpath_clean valid_script_name load_legacy_dumper);

=head1 NAME

PACSafe - Small, side-effect-free (or clearly side-effecting) safety primitives

=head1 DESCRIPTION

Helpers shared across the AsbruX modules so that the same, reviewed
implementation is used everywhere instead of ad-hoc string manipulation:

=over 4

=item * L</sh_quote> - shell-quote a single word for inclusion in a command
string that must go through C<sh -c>.

=item * L</atomic_write> / L</atomic_nstore> - write a file (text or Storable)
through a temporary file in the same directory followed by C<rename>, so a
crash or a full disk cannot truncate the target file. New files are created
with mode 0600.

=item * L</log_relpath_clean> / L</valid_script_name> - reject names that
could escape the directory they are joined with (C<..>, absolute paths, NUL,
path separators) before they reach C<open>.

=item * L</load_legacy_dumper> - evaluate an old C<Data::Dumper> config dump
inside a L<Safe> compartment (size-limited, time-limited and operator-restricted)
and verify the result is pure data, so a crafted dump file cannot run code
while loading the config.

=back

The module has no Gtk3 dependency and must stay testable headless
(C<prove -Ilib t/lib/test_pacsafe.pl> works without a display).

=cut

=head2 sh_quote($word)

Returns C<$word> quoted for the shell: wrapped in single quotes with every
embedded single quote replaced by C<'\\''>. The result is a single argument
for C<sh -c> whatever it contains (spaces, C<$>, backticks, C<;>, ...).
An undefined or empty word becomes C<''>.

=cut
sub sh_quote {
    my ($word) = @_;
    return "''" unless defined $word;
    $word =~ s/'/'\\''/g;
    return "'$word'";
}

=head2 atomic_write($path, $content, %opt)

Writes C<$content> to C<$path> atomically: a temporary file is created in the
same directory, filled, set to mode C<$opt{mode}> (default 0600) and renamed
over C<$path>. On any failure the temporary file is removed and the original
file (if any) is left untouched.

Options:

=over 4

=item layer - Perl open layer for the content, default C<:utf8>.

=item mode - file mode for the result, default 0600.

=back

Returns C<(1, '')> on success or C<(0, $error)> on failure. Callers are
expected to report C<$error> (C<WARN:/ERROR:> on STDERR or a dialog).

=cut
sub atomic_write {
    my ($path, $content, %opt) = @_;
    return (0, 'No target path given') unless defined $path && $path ne '';
    $content = '' unless defined $content;

    my $layer = defined $opt{layer} ? $opt{layer} : ':utf8';
    my $mode  = defined $opt{mode}  ? $opt{mode}  : 0600;

    my ($vol, $dir) = File::Spec->splitpath($path);
    $dir = File::Spec->catdir($vol, $dir);
    $dir = '.' if $dir eq '';

    my ($fh, $tmp);
    my $created = eval {
        ($fh, $tmp) = tempfile('.pacsafe_XXXXXX', DIR => $dir, UNLINK => 0);
        1;
    };
    unless ($created && defined $fh) {
        my $err = $@ || "Cannot create a temporary file in '$dir': $!";
        chomp $err;
        return (0, $err);
    }

    my $ok  = 1;
    my $err = '';
    binmode($fh, $layer);
    if (!print {$fh} $content) {
        $ok  = 0;
        $err = "Cannot write to '$tmp': $!";
    }
    if ($ok && !close($fh)) {
        $ok  = 0;
        $err = "Cannot close '$tmp': $!";
    }
    unless ($ok) {
        unlink $tmp;
        return (0, $err);
    }

    chmod $mode, $tmp or print STDERR "WARN: Cannot set mode $mode on '$tmp': $!\n";

    unless (rename $tmp, $path) {
        my $e = $!;
        unlink $tmp;
        return (0, "Cannot rename '$tmp' to '$path': $e");
    }
    return (1, '');
}

=head2 atomic_nstore($ref, $path)

Serialises C<$ref> with L<Storable/nstore> into a temporary file in the same
directory (mode 0600) and renames it over C<$path>. Before the rename the
temporary file is fsync'ed (best effort: a failed fsync only warns on STDERR
and the save continues, because the file stays atomically intact - just not
crash-durable). Returns C<(1, '')> or C<(0, $error)>; the target file is
never left half-written. Note that the directory entry itself is not
fsync'ed after the rename (a documented follow-up).

=cut
sub atomic_nstore {
    my ($ref, $path) = @_;
    return (0, 'No data given') unless defined $ref;
    return (0, 'No target path given') unless defined $path && $path ne '';

    my ($vol, $dir) = File::Spec->splitpath($path);
    $dir = File::Spec->catdir($vol, $dir);
    $dir = '.' if $dir eq '';

    my ($fh, $tmp);
    my $created = eval {
        ($fh, $tmp) = tempfile('.pacsafe_XXXXXX', DIR => $dir, UNLINK => 0);
        1;
    };
    unless ($created && defined $fh) {
        my $err = $@ || "Cannot create a temporary file in '$dir': $!";
        chomp $err;
        return (0, $err);
    }
    # nstore() opens by name; the handle only reserves the name.
    close($fh);

    my $ok = eval { Storable::nstore($ref, $tmp); 1 };
    unless ($ok) {
        my $err = $@ || 'unknown Storable error';
        chomp $err;
        unlink $tmp;
        return (0, "Storable::nstore to '$tmp' failed: $err");
    }

    # nstore() closed the file itself, so the data may still sit in the page
    # cache: push it to the disk before the rename makes it visible. Best
    # effort - aborting here would turn a writable disk into a failed save,
    # while the file stays atomically intact either way. IO::Handle's sync()
    # method is used rather than POSIX::fsync(), which some Perl builds do not
    # implement; it returns a defined value on success and undef on failure.
    if (open(my $sfh, '+<', $tmp)) {
        # Branch on the eval result, not on $@: an eval BLOCK leaves a stale
        # $@ from the caller untouched on success, which would otherwise be
        # misreported as a dying fsync().
        my $synced;
        my $sync_died = !eval { $synced = $sfh->sync; 1 };
        if ($sync_died) {
            my $e = $@; chomp $e;
            print STDERR "WARN: PACSafe: fsync died for '$tmp': $e\n";
        } elsif (!defined $synced) {
            print STDERR "WARN: PACSafe: fsync failed for '$tmp': $!\n";
        }
        close($sfh);
    } else {
        print STDERR "WARN: PACSafe: cannot reopen '$tmp' for fsync: $!\n";
    }

    chmod 0600, $tmp or print STDERR "WARN: Cannot set mode 0600 on '$tmp': $!\n";

    unless (rename $tmp, $path) {
        my $e = $!;
        unlink $tmp;
        return (0, "Cannot rename '$tmp' to '$path': $e");
    }
    return (1, '');
}

=head2 log_relpath_clean($name)

Validates a file name (possibly containing subdirectories) that will be joined
with a log folder: returns the cleaned relative path, or undef when C<$name>
is empty, absolute, contains a C<..> component, a NUL byte or a newline.
Used for the session log pattern before C<open()>, so a crafted pattern
cannot write outside the configured folder.

=cut
sub log_relpath_clean {
    my ($name) = @_;
    return undef unless defined $name;
    return undef if $name eq '';
    return undef if $name =~ m/\0/;
    return undef if $name =~ m/[\r\n]/;
    return undef if $name =~ m{\A/};            # absolute path
    return undef if $name =~ m/\A[A-Za-z]:/;    # Windows drive (defensive)
    for my $part (split m{/}, $name) {
        return undef if $part eq '..';
        next if $part eq '' || $part eq '.';    # harmless duplicates
    }
    $name =~ s{\A\./}{};
    $name =~ s{/\.(?=/|$)}{}g;
    return $name;
}

=head2 valid_script_name($name)

Normalises a user-typed script name: strips one trailing C<.pl> and returns
the name when it consists only of letters, digits, C<_> and C<-> and does not
start with C<->, or undef otherwise. The result is safe to join with
C<$SCRIPTS_DIR> (no separators, no C<..>, no leading dot).

=cut
sub valid_script_name {
    my ($name) = @_;
    return undef unless defined $name;
    $name =~ s/\.pl\z//;
    return undef if $name eq '';
    return undef if $name =~ m/\A-/;
    return undef unless $name =~ m/\A[A-Za-z0-9_\-]+\z/;
    return $name;
}

# Maximum nesting depth accepted in a config dump (real configs stay far
# below this; the limit only stops pathological/crafted input, and stays
# under Perl's "Deep recursion" warning threshold so the check is silent).
my $PURE_DATA_MAX_DEPTH = 50;

# Hard limits for the legacy-dumper loader (SEC-04/BUG-09): best-effort
# bounds against a crafted asbru.dumper burning CPU or memory - see the
# load_legacy_dumper POD for the attack classes they do not cover. They
# are package variables so tests can lower them and PACMain can pre-check
# the file size before slurping it; real config dumps stay far below both.
our $DUMPER_MAX_BYTES    = 10 * 1024 * 1024;    # dump text size, bytes
our $DUMPER_LOAD_TIMEOUT = 10;                  # seconds per evaluation

=head2 load_legacy_dumper($content)

Evaluates a legacy C<Data::Dumper> configuration dump (the old
C<asbru.dumper> format written by C<PACConfig::_exporter>) inside a L<Safe>
compartment and returns the structure it stores in C<$VAR1>.

The compartment runs under Safe's C<:default> operator mask, which excludes
C<:base_io>: the evaluated code cannot start a process or touch the
filesystem through Perl's built-ins. Calling subroutines inside the
compartment is still allowed (C<entersub> is part of the core mask); what
keeps that harmless is that the compartment root also appears as C<main::>
to the evaluated code, so the real C<main::> symbol table is out of reach
and no installed subroutine can be called by name. On top of that the
loader denies the operators the default mask still allows on current
Perls (C<:base_loop>, C<repeat>, C<sprintf>, C<tie>, C<untie>,
C<dbmopen>, C<dbmclose>, C<pipe_op>, C<sockpair>), refuses dumps
larger than C<$PACSafe::DUMPER_MAX_BYTES> bytes and caps a single
evaluation at C<$PACSafe::DUMPER_LOAD_TIMEOUT> seconds via C<alarm>.
Data::Dumper output uses none of the denied operators and calls no
subroutines, so legitimate dumps (circular references included) load
unchanged. The denies are best-effort: if an operator name ever stops
existing, the post-load check below still rejects anything that is not
plain data. Note that the loader measures the C<$DUMPER_MAX_BYTES> limit
against the C<length> of the decoded string (characters), while PACMain's
C<-s> pre-check measures bytes; for the ASCII output Data::Dumper
produces the two agree. The pre-check is only a cheap early reject
before slurping: a dump swapped or grown between the two checks can
still be read in full and caught by the loader afterwards (an attacker
doing so already needs write access to the config directory, the same
precondition as the residual classes below).

One memory-attack class stays open by design: C<range> cannot be denied
effectively. On Perl 5.38 denying it traps no range form - runtime and
constant ranges, in list, array-reference and scalar context, all load -
because C<[1..$n]> rides on C<anonlist> (which legitimate dumps need for
C<[...]> literals) and constant ranges are folded at compile time. A tiny
dump can therefore still request a huge allocation, which the size cap
and the C<alarm> do not stop (Perl's own C<:base_mem> documentation
acknowledges the same). Closing it fully needs a fork-isolated loader
with a memory rlimit or the move to a non-eval data format (C<asbru.yml>).

The C<alarm> and the size cap are likewise best-effort, not a complete DoS
guarantee. Three further classes survive the deny list on current Perls:
deep recursion through anonymous subroutines (C<entersub>/C<anoncode> are
core-mask operators, and a self-calling closure can emulate a loop);
regex backtracking (C<match>, C<split> and C<qr> are allowed, and a small
dump can carry an exponential-backtracking pattern - Perl's regex engine
does not check for pending signals while matching, so the alarm handler
may not run until the match completes); and lvalue-C<substr> growth
(C<substr> is allowed and can allocate huge amounts of memory from a tiny
dump). All of them need the attacker to already control the dump file -
the same write access to the config directory as the C<range> class
above. Closing every class fully needs the fork-isolated loader mentioned
above.

Safe's default operator mask is documented as not fully guaranteed across
Perl versions, so the result is checked again after evaluation: it must be
a plain hash reference whose values are only hashes, arrays, scalar
references and undef - no blessed objects, code references, globs or other
reference types - nested at most C<50> levels deep. Cycles are allowed.

Returns C<($data, '')> on success or C<(undef, $error)> when the content is
too large, does not evaluate, does not evaluate to a defined plain hash, or
contains anything but pure data. The caller reports C<$error> (C<ERROR:> on
STDERR or a dialog). Note: a trapped operation makes C<reval> return undef
without setting C<$@>, so an undef result counts as a failure too.

=cut
sub load_legacy_dumper {
    my ($content) = @_;
    return (undef, 'No data given') unless defined $content;
    if (length($content) > $DUMPER_MAX_BYTES) {
        return (undef, 'config dump is too large (' . length($content)
                     . ' bytes, limit ' . $DUMPER_MAX_BYTES . ' bytes)');
    }

    my $safe = Safe->new;
    # range is intentionally not denied: on Perl 5.38 it traps no range
    # form, so denying it would only imply protection that does not exist
    # (see the load_legacy_dumper POD).
    for my $op (qw(:base_loop repeat sprintf
                   tie untie dbmopen dbmclose pipe_op sockpair)) {
        my $denied = eval { $safe->deny($op); 1 };
        warn "WARN: PACSafe: could not deny op '$op' in the dumper compartment: $@"
            unless $denied;
    }

    # The leading ';' on its own line terminates whatever the dump ended
    # with (a semicolon-less expression, a comment, ...), then $VAR1 is
    # returned as the evaluation result. The alarm is a last-resort net
    # for the spinners the denied operators do not catch; it is not a
    # complete DoS guarantee (see the load_legacy_dumper POD). Any alarm
    # the caller had pending is cancelled and restored around the eval.
    my $result;
    {
        local $SIG{ALRM} = sub { die "timed out after ${DUMPER_LOAD_TIMEOUT}s\n" };
        my $prev_remain = alarm(0);
        if ($DUMPER_LOAD_TIMEOUT > 0) {
            alarm($DUMPER_LOAD_TIMEOUT);
        } else {
            warn "WARN: PACSafe: DUMPER_LOAD_TIMEOUT is not positive; evaluating without the alarm net";
        }
        $result = eval { $safe->reval($content . "\n;\$VAR1\n") };
        alarm(0);
        alarm($prev_remain) if $prev_remain;
    }
    if ($@) {
        my $err = $@;
        chomp $err;
        return (undef, "sandboxed evaluation failed: $err");
    }
    unless (defined $result) {
        return (undef, 'dump did not evaluate to a defined value '
                     . '(trapped operation, syntax error or empty dump)');
    }
    unless (ref($result) eq 'HASH') {
        return (undef, 'dump root is not a plain hash reference'
                     . (blessed($result) ? ' (blessed object)' : ''));
    }
    my $err = _pure_data_check($result, 0, {});
    return (undef, $err) if $err ne '';
    return ($result, '');
}

=head2 _pure_data_check($val, $depth, $seen)

Private helper for L</load_legacy_dumper>: recursively verifies that C<$val>
holds only pure data (plain scalars, undef, hashes, arrays, scalar
references), rejecting blessed objects, code references, globs and other
reference types. C<$depth> limits nesting; C<$seen> remembers already-walked
references so circular structures terminate. Returns C<''> when everything
is fine, or a human-readable error otherwise.

=cut
sub _pure_data_check {
    my ($val, $depth, $seen) = @_;
    return "config data nests deeper than $PURE_DATA_MAX_DEPTH levels"
        if $depth > $PURE_DATA_MAX_DEPTH;
    return '' unless ref $val;
    return 'blessed objects are not allowed in config data' if blessed($val);
    my $type = reftype($val) || '';
    unless ($type eq 'HASH' || $type eq 'ARRAY' || $type eq 'SCALAR') {
        return "unsupported reference type '$type' in config data";
    }
    my $key = "$type:" . refaddr($val);
    return '' if $seen->{$key}++;
    if ($type eq 'HASH') {
        for my $item (values %$val) {
            my $err = _pure_data_check($item, $depth + 1, $seen);
            return $err if $err ne '';
        }
    }
    elsif ($type eq 'ARRAY') {
        for my $item (@$val) {
            my $err = _pure_data_check($item, $depth + 1, $seen);
            return $err if $err ne '';
        }
    }
    else {    # SCALAR
        return _pure_data_check($$val, $depth + 1, $seen);
    }
    return '';
}

1;
