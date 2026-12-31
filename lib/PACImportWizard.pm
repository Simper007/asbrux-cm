package PACImportWizard;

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
###############################################################################

###############################################################################
# F7: unified import wizard.
#
# ONE entry point (PACConfig::_importWizard) for every connection import
# source: AsbruX's own YAML exports/backups, PuTTY .reg, SuperPutty
# Sessions.XML and Remmina *.remmina folders.  Replaces the two legacy tree
# menu items ("Import connection(s)..." and "Import from PuTTY / SuperPutty
# / Remmina..."); the settings footer button leads here as well.
#
# Built as a Gtk3::Dialog + Gtk3::Notebook (no Glade changes; NOT
# Gtk3::Assistant - deprecated upstream, NOT Gtk3::Stack - not available in
# the Gtk3 version this fork targets).  Four pages:
#
#   0. Format  - radio list of the four formats (owner decision OQ-2).
#   1. Source  - file chooser (YAML / PuTTY / SuperPutty) or folder chooser
#                (Remmina ONLY, owner decision OQ-7, closes bug B2); the
#                pick is validated headlessly by PACImport::plan_import_
#                source().  A format/file mismatch is an error with a hint,
#                NEVER an automatic format switch (owner decision OQ-3).
#   2. Summary - YAML: full/partial kind + element counts from
#                classify_asbru_export().  External: parse preview (sessions,
#                skipped entries, dropped passwords, warnings trimmed via
#                trim_warnings) plus the PuTTY-only ProxyPassword opt-in
#                checkbox shown when passwords were dropped (F6 OQ-5
#                contract, unchanged).
#   3. Result  - external formats only (owner decision OQ-4): what _doImport
#                added.  The YAML branch never reaches this page.
#
# Routing (architect plan, owner decisions 2026-12-29):
#   - YAML: the wizard DESTROYS ITSELF before calling
#     PACMain::__importNodes($path, $parent_uuid) so the legacy FULL-confirm/
#     restart and partial-paste sequences run with no modal on top.  Only the
#     two optional __importNodes arguments are new; its branches are untouched.
#   - External: PACConfig::_doImport() does the work and returns a result
#     hash; page 3 renders it (the apply path never builds a message itself).
#
# Secrets policy is unchanged from F6: secrets are never imported by default,
# the checkbox is the only opt-in, secret values are never logged.
#
# B9 (2026-12-30): every dialog response id is an INTEGER constant (RESP_*
# below).  Gtk3 does not know the old string nicks 'back'/'next'/'import'/
# 'noop': they collapsed to 0 (XS) or failed marshalling (GI), all buttons
# shared response 0 and the wizard never left the first page.
###############################################################################

use strict;
use warnings;
use utf8;

# PACConfig is the only loader and has already run "use Gtk3 '-init'" before
# loading this module, so a plain "use Gtk3" here just pulls in the classes.
use Gtk3;
use PACUtils;    # _t, __, _wMessage (default exports)
use PACImport qw(classify_asbru_export plan_import_source trim_warnings);

# Short human names of the formats, for the mismatch error messages.
my %FORMAT_SHORT = (
    'asbru_yml'      => 'AsbruX YAML',
    'putty_reg'      => 'PuTTY',
    'superputty_xml' => 'SuperPutty',
    'remmina_ini'    => 'Remmina',
);

# B9: dialog response ids must be INTEGERS.  The GTK values are the
# GtkResponseType enum as the GI typelib of libgtk3-perl 0.038 defines it
# (that binding does NOT export Gtk3::Dialog::RESPONSE_* as Perl constants,
# hence the literals here; the XS bindings agree on the ids that matter:
# delete-event=-4, cancel=-6, close=-7).  Wizard actions stay positive and
# unique: 0/negative responses are only ever GTK-generated (or XS-coerced
# garbage from an unknown string nick), so the run loop can treat anything
# <= 0 as terminal without ever colliding with a button.
use constant {
    RESP_GTK_NONE         => -1,
    RESP_GTK_REJECT       => -2,
    RESP_GTK_ACCEPT       => -3,
    RESP_GTK_DELETE_EVENT => -4,
    RESP_GTK_OK           => -5,
    RESP_GTK_CANCEL       => -6,
    RESP_GTK_CLOSE        => -7,
    RESP_GTK_YES          => -8,
    RESP_GTK_NO           => -9,
    RESP_GTK_APPLY        => -10,
    RESP_GTK_HELP         => -11,
    RESP_BACK             => 1,     # wizard actions: positive, unique, never 0
    RESP_NEXT             => 2,
    RESP_IMPORT           => 3,
    RESP_NOOP             => 4,     # page-1 default w/o source: NO button carries it
};

# B9: run() hands back INTEGER ids (XS always; GI for ids outside the enum,
# e.g. the wizard's 1-4) or GTK nick STRINGS for enum ids (GI: 'cancel',
# 'close', 'delete-event', ...).  Normalize to one integer; undef means "not
# an action" - the callers treat it as terminal, so an unknown string can
# never loop the wizard or fake a button press.  Lives next to the constants
# (review minor) so every response id stays in one place and no caller can
# ever see an empty %NICK_TO_RESP at module-load time.
my %NICK_TO_RESP = (
    'none'         => RESP_GTK_NONE,
    'reject'       => RESP_GTK_REJECT,
    'accept'       => RESP_GTK_ACCEPT,
    'delete-event' => RESP_GTK_DELETE_EVENT,
    'ok'           => RESP_GTK_OK,
    'cancel'       => RESP_GTK_CANCEL,
    'close'        => RESP_GTK_CLOSE,
    'yes'          => RESP_GTK_YES,
    'no'           => RESP_GTK_NO,
    'apply'        => RESP_GTK_APPLY,
    'help'         => RESP_GTK_HELP,
);

sub _respId {
    my ($raw) = @_;
    return undef unless defined $raw;
    # [0-9], not \d: under Unicode semantics \d could match a non-ASCII digit,
    # int() would then warn "isn't numeric" and return 0 (harmless - 0 is
    # terminal - but noisy).  GTK never returns such values anyway.
    return int($raw) if $raw =~ /\A-?[0-9]+\z/;    # integer or numeric string
    return $NICK_TO_RESP{$raw} if exists $NICK_TO_RESP{$raw};
    return undef;
}

###############################################################################
# Construction
###############################################################################

sub new {
    my ($class, %opts) = @_;
    my $self = {
        config        => $opts{'config'},        # PACConfig object (window, _CFG, parse/apply)
        parent_uuid   => $opts{'parent_uuid'} // '__PAC__ROOT__',
        format        => 'asbru_yml',            # default selection on page 0
        path          => undef,                  # validated source (page 1)
        plan          => undef,                  # plan_import_source result for $path
        yaml_class    => undef,                  # classify_asbru_export result (YAML)
        summary       => undef,                  # parse preview (external formats)
        include_proxy => 0,                      # ProxyPassword opt-in (PuTTY)
        result        => undef,                  # _doImport result hash (page 3)
        page          => 0,
    };
    die "PACImportWizard: a PACConfig object is required\n"
        unless (ref $self->{'config'} // '') eq 'PACConfig';
    return bless $self, $class;
}

###############################################################################
# Dialog skeleton and the run loop
###############################################################################

sub run {
    my ($self) = @_;
    my $cfg    = $self->{'config'};
    my $window = $cfg->{'_WINDOWCONFIG'};

    my $dlg = Gtk3::Dialog->new_with_buttons(
        _t('Import connections...'),
        $window,
        # C12 (NIT-7): enum params stay GI nick strings - GI 0.038 rejects
        # integer GtkDialogFlags (Gtk3.pm:1136), so B9's numeric scheme for
        # response ids cannot be reused for enum parameters.  See TODO.md.
        'modal',
    );
    $dlg->set_border_width(5);
    $dlg->set_icon_name('asbru-app-big');
    $self->{'dlg'} = $dlg;

    my $notebook = Gtk3::Notebook->new();
    $dlg->get_content_area->pack_start($notebook, 1, 1, 0);
    $self->{'notebook'} = $notebook;
    # The flow is strictly linear (review major): hide the tab strip so a tab
    # click can never desynchronise $self->{'page'} from the visible page and
    # leave stale summary state behind.  Navigation is Back/Next/Import/Close.
    $notebook->set_show_tabs(0);

    $notebook->append_page($self->_buildFormatPage(), Gtk3::Label->new(_t('Format')));
    $notebook->append_page($self->_buildSourcePage(), Gtk3::Label->new(_t('Source')));
    $self->{'summary_box'} = Gtk3::VBox->new(0, 5);
    $notebook->append_page($self->{'summary_box'}, Gtk3::Label->new(_t('Summary')));
    $self->{'result_box'} = Gtk3::VBox->new(0, 5);
    $notebook->append_page($self->{'result_box'}, Gtk3::Label->new(_t('Result')));

    # Action buttons: all added once, shown/hidden per page by _syncButtons().
    # B9: integer response ids only - string nicks collapse to 0 / fail.
    # C12 (NIT-6): leading '_' marks the Alt mnemonic.  Keep the letters
    # unique among the buttons visible on one page: GTK cycles focus between
    # duplicate mnemonics but never activates them (C12 ui review: Alt+C was
    # a dead key while Cancel and Choose both took 'C' - Choose uses 'f').
    # Translations must preserve this; Cancel/Close never share a page.
    $self->{'btn_cancel'} = $self->_actionButton($dlg, RESP_GTK_CANCEL, _t('_Cancel'));
    $self->{'btn_back'}   = $self->_actionButton($dlg, RESP_BACK,       _t('_Back'));
    $self->{'btn_next'}   = $self->_actionButton($dlg, RESP_NEXT,       _t('_Next'));
    $self->{'btn_import'} = $self->_actionButton($dlg, RESP_IMPORT,     _t('_Import'));
    $self->{'btn_close'}  = $self->_actionButton($dlg, RESP_GTK_CLOSE,  _t('_Close'));

    $self->_updateSourceUi();
    $dlg->show_all();
    $self->_syncButtons();

    my $yaml_go = 0;
    my $done    = 0;
    while (!$done) {
        my $resp = _respId($dlg->run());
        # B9: terminal condition is numeric.  Everything GTK itself generates
        # (cancel/close on their pages, delete-event from the window manager's
        # X button, none), undef (an unknown string) and 0 (XS-coerced garbage)
        # end the loop; positive ids belong to the action buttons only.
        if (!defined $resp || $resp <= 0) {
            $done = 1;
            next;
        }

        my $page = $self->{'page'};
        if ($resp == RESP_BACK) {
            $self->{'page'} = $page - 1 if $page > 0;

        } elsif ($resp == RESP_NEXT) {
            if ($page == 0) {
                $self->{'page'} = 1;
            } elsif ($page == 1) {
                # Validate the source again (it may have moved since choosing)
                # and build the summary data; on failure stay on page 1 and
                # refresh the buttons (the source may no longer be ready).
                if (!$self->_prepareSummary()) {
                    $self->_syncButtons();
                    next;
                }
                $self->{'page'} = 2;
                $self->_rebuildSummaryPage();
            }

        } elsif ($resp == RESP_IMPORT && $page == 2) {
            # Defensive (review major): never hand an undefined path to
            # __importNodes (legacy chooser fallback) or _doImport.
            if (!$self->_sourceReady()) {
                _wMessage($window, _t('The selected source is no longer available. Choose a source first.'));
                $self->_syncButtons();
                next;
            }
            if ($self->{'format'} eq 'asbru_yml') {
                # Hand over to the legacy YAML import AFTER the dialog is
                # gone (plan: the wizard must not stay modal on top of the
                # FULL-confirm/restart or partial-paste sequence).
                $yaml_go = 1;
                $done    = 1;
                next;
            }
            # Read the opt-in checkbox BEFORE any widget goes away.
            $self->{'include_proxy'} =
                ($self->{'cb_proxy'} && $self->{'cb_proxy'}->get_active()) ? 1 : 0;
            my $res = $cfg->_doImport(
                $self->{'path'}, $self->{'format'},
                $self->{'include_proxy'}, $self->{'parent_uuid'},
            );
            if ((ref $res // '') ne 'HASH' || !$res->{'ok'}) {
                $self->_importFailMessage($res);
                next;    # stay on the summary page
            }
            $self->{'result'} = $res;
            $self->{'page'}   = 3;
            $self->_rebuildResultPage();
        } else {
            # B9 (review nit): fail-closed - with the five buttons above no
            # unknown positive response is reachable, but should a binding
            # ever invent one, end the loop instead of re-showing the dialog.
            $done = 1;
            next;
        }

        $notebook->set_current_page($self->{'page'});
        $self->_syncButtons();
    }

    $dlg->destroy();

    if ($yaml_go) {
        my $main = $PACMain::FUNCS{_MAIN};
        if (defined $main && defined $main->can('__importNodes')) {
            $main->__importNodes($self->{'path'}, $self->{'parent_uuid'});
        } else {
            print STDERR "ERROR: import wizard - main window unavailable, YAML import skipped\n";
        }
    }
    return 1;
}

sub _actionButton {
    my ($self, $dlg, $id, $label) = @_;
    # C12 (NIT-6): new_with_mnemonic() parses the leading '_' into the Alt
    # binding; plain new()+set_label() leaves the underscore visible and
    # binds nothing (probe 2026-12-31).  Same pattern as PACPCC/PACTerminal.
    my $btn = Gtk3::Button->new_with_mnemonic($label);
    # B9: add_action_widget() does not mark buttons as default-capable;
    # without this, set_default_response() triggers:
    # Gtk-CRITICAL: gtk_widget_grab_default: assertion
    # 'gtk_widget_get_can_default (widget)' failed   (cf. PACUtils::_wConfirm).
    $btn->set_can_default(1);
    $btn->set_receives_default(1);
    $dlg->add_action_widget($btn, $id);
    return $btn;
}

# Show/hide the action buttons and set the default response for the current
# page.  Called after show_all() and after every page change.  The optional
# second argument (default 1) allows suppressing the focus move: the format
# radios' toggled handler passes 0 so arrow-key navigation keeps focus on the
# radio group (B9 UI re-review: an unconditional grab_focus broke Down-arrow
# selection after the first toggle).
sub _syncButtons {
    my ($self, $grab) = @_;
    $grab //= 1;
    my $page = $self->{'page'};

    # B9 (UI review): once the import has run, Cancel is meaningless - the
    # result page offers Close only.
    $self->{'btn_cancel'}->set_visible($page <= 2);
    $self->{'btn_back'}->set_visible($page >= 1 && $page <= 2);
    $self->{'btn_next'}->set_visible($page <= 1);
    $self->{'btn_next'}->set_sensitive($page == 0 || $self->_sourceReady());
    $self->{'btn_import'}->set_visible($page == 2);
    $self->{'btn_close'}->set_visible($page == 3);

    my $default;
    if    ($page == 3)    { $default = RESP_GTK_CLOSE; }
    elsif ($page == 2)    { $default = RESP_IMPORT; }
    # Page 1 without a ready source: Enter must not advance.  RESP_NOOP is
    # carried by no action button, so the dialog ends up without a default
    # widget - unlike RESP_NEXT (a misleading "not found" from
    # _prepareSummary) and unlike RESP_GTK_CANCEL (that would close the
    # wizard).  An Enter that lands on no button is then ignored; focus may
    # still sit on Choose, which opens the chooser - harmless.
    elsif ($page == 1)    { $default = $self->_sourceReady() ? RESP_NEXT : RESP_NOOP; }
    else                  { $default = RESP_NEXT; }   # page 0: pick a format
    $self->{'dlg'}->set_default_response($default);

    # B9 (UI review): GtkDialog activates the FOCUSED button on Enter, not
    # the default response, so move focus onto the button that carries the
    # page default.  Without this, focus stays on "Choose file..." after a
    # pick and Enter re-opens the chooser instead of advancing.  Page 1
    # without a ready source keeps the current focus - Enter then does
    # nothing (the NOOP default / the insensitive Next button).
    my $focus;
    if    ($page == 0)                           { $focus = $self->{'btn_next'}; }
    elsif ($page == 1 && $self->_sourceReady()) { $focus = $self->{'btn_next'}; }
    elsif ($page == 2)                           { $focus = $self->{'btn_import'}; }
    elsif ($page == 3)                           { $focus = $self->{'btn_close'}; }
    $focus->grab_focus() if $grab && defined $focus;
}

sub _sourceReady {
    my ($self) = @_;
    return defined $self->{'path'}
        && (ref $self->{'plan'} // '') eq 'HASH'
        && $self->{'plan'}->{'ok'};
}

###############################################################################
# Page 0: format selection
###############################################################################

sub _buildFormatPage {
    my ($self) = @_;
    my $vbox = Gtk3::VBox->new(0, 5);
    $vbox->set_border_width(5);

    my $intro = Gtk3::Label->new();
    $intro->set_line_wrap(1);
    $intro->set_xalign(0);
    $intro->set_markup(_t('Choose the kind of export you want to import:'));
    $vbox->pack_start($intro, 0, 0, 0);

    # Radio list (owner decision OQ-2).  Direct _t() literals so xgettext
    # extracts every label; the YAML format is the default selection.
    my @formats = (
        { key => 'asbru_yml',      label => _t('AsbruX connections (YAML export or backup)') },
        { key => 'putty_reg',      label => _t('PuTTY (registry export, .reg)') },
        { key => 'superputty_xml', label => _t('SuperPutty (Sessions.XML)') },
        { key => 'remmina_ini',    label => _t('Remmina (folder of *.remmina files)') },
    );
    my $first;
    for my $f (@formats) {
        my $rb = $first
            ? Gtk3::RadioButton->new_with_label($first, $f->{'label'})
            : Gtk3::RadioButton->new_with_label(undef,  $f->{'label'});
        $first = $rb unless defined $first;
        $rb->set_active(1) if $f->{'key'} eq $self->{'format'};
        $rb->signal_connect('toggled' => sub {
            return 1 unless $rb->get_active();
            $self->{'format'} = $f->{'key'};
            # A source validated for another format is meaningless now.
            $self->{'path'}       = undef;
            $self->{'plan'}       = undef;
            $self->{'summary'}    = undef;
            $self->{'yaml_class'} = undef;
            $self->_updateSourceUi();
            # Clearing the source may disable Next (review critical).  Pass
            # 0: no focus move - the radio group keeps the arrow keys.
            $self->_syncButtons(0);
            return 1;
        });
        $vbox->pack_start($rb, 0, 0, 0);
    }

    return $vbox;
}

###############################################################################
# Page 1: source selection (file, or folder for Remmina only)
###############################################################################

sub _buildSourcePage {
    my ($self) = @_;
    my $vbox = Gtk3::VBox->new(0, 5);
    $vbox->set_border_width(5);

    $self->{'lbl_source_info'} = Gtk3::Label->new();
    $self->{'lbl_source_info'}->set_line_wrap(1);
    $self->{'lbl_source_info'}->set_xalign(0);
    # C12 (TODO: wizard layout): cap the hint's natural width so a long
    # translation wraps instead of stretching the dialog.  60 chars keeps
    # the current EN/RU/IT hints on one line (probe 2026-12-31); longer
    # ones wrap.
    $self->{'lbl_source_info'}->set_max_width_chars(60);
    $vbox->pack_start($self->{'lbl_source_info'}, 0, 0, 0);

    # C12 (NIT-6): mnemonic-enabled shell; _updateSourceUi() swaps in the
    # 'Choose _file...'/'Choose _folder...' label via set_label(), which
    # re-parses the '_' because new_with_mnemonic() set use_underline.
    # The mnemonic is 'f', not 'c': Cancel owns 'C' on this page and a
    # duplicate would leave Alt+C a focus-only dead key (C12 ui review).
    $self->{'btn_choose'} = Gtk3::Button->new_with_mnemonic('');
    $self->{'btn_choose'}->signal_connect('clicked' => sub {
        $self->_chooseSource();
        return 1;
    });
    $vbox->pack_start($self->{'btn_choose'}, 0, 0, 0);

    # The chosen path goes in via set_text() - no markup, nothing to escape.
    $self->{'lbl_path'} = Gtk3::Label->new();
    $self->{'lbl_path'}->set_line_wrap(1);
    $self->{'lbl_path'}->set_xalign(0);
    $vbox->pack_start($self->{'lbl_path'}, 0, 0, 0);

    return $vbox;
}

# Refresh the per-format hint and the choose button (file vs folder).
sub _updateSourceUi {
    my ($self) = @_;
    my $format    = $self->{'format'};
    my $is_folder = ($format eq 'remmina_ini');
    $self->{'btn_choose'}->set_label($is_folder ? _t('Choose _folder...') : _t('Choose _file...'));
    $self->{'lbl_source_info'}->set_text($self->_sourceHint($format));
    $self->_updatePathLabel();
}

# Direct _t() literals (xgettext extraction), one per format.  B9 (UI
# review): _updateSourceUi calls this as a method, so the invocant comes
# first - without it every comparison below fails and the Remmina fallback
# hint wins for every format.
sub _sourceHint {
    my ($self, $format) = @_;
    return _t('Choose an AsbruX YAML export or backup file.')   if $format eq 'asbru_yml';
    return _t('Choose a PuTTY registry export file (.reg).')    if $format eq 'putty_reg';
    return _t('Choose a SuperPutty Sessions.XML file.')         if $format eq 'superputty_xml';
    return _t('Choose a folder containing *.remmina files (all of them are imported).');
}

sub _updatePathLabel {
    my ($self) = @_;
    $self->{'lbl_path'}->set_text($self->{'path'} // '');
}

# Per-format chooser filters.  B3: GTK globs are case-sensitive on Linux, so
# every extension gets an upper-case variant next to the lower-case one; the
# YAML format additionally accepts the .yaml spelling (F7 plan).
sub _filtersFor {
    my ($self, $format) = @_;
    return (
        [ _t('AsbruX YAML files'),       ['*.yml', '*.YML', '*.yaml', '*.YAML'] ],
    ) if $format eq 'asbru_yml';
    return (
        [ _t('PuTTY registry export'),    ['*.reg', '*.REG'] ],
    ) if $format eq 'putty_reg';
    return (
        [ _t('SuperPutty sessions file'), ['*.xml', '*.XML'] ],
    ) if $format eq 'superputty_xml';
    return ();    # remmina_ini: folder chooser, no file filters
}

# Open the nested chooser, validate the pick headlessly, store it on success.
sub _chooseSource {
    my ($self) = @_;
    my $cfg      = $self->{'config'};
    my $window   = $cfg->{'_WINDOWCONFIG'};
    my $format   = $self->{'format'};
    my $is_folder = ($format eq 'remmina_ini');

    my $chooser = Gtk3::FileChooserDialog->new(
        ($is_folder ? _t('Choose a Remmina folder') : _t('Choose a file to import')),
        $self->{'dlg'},
        # C12 (NIT-7): the action stays a GI enum nick string - GI 0.038
        # rejects integer GtkFileChooserAction values (Gtk3.pm:1190), so the
        # numeric scheme B9 uses for response ids cannot be reused for enum
        # parameters.  XS-side marshalling is unverified locally: TODO.md.
        ($is_folder ? 'GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER' : 'GTK_FILE_CHOOSER_ACTION_OPEN'),
        # B9: integer response ids here too - the string 'GTK_RESPONSE_*'
        # nicks are GI-only accidents; XS coerces them to 0 like any other.
        _t('Choose'), RESP_GTK_ACCEPT,
        _t('Cancel'), RESP_GTK_CANCEL,
    );
    $chooser->set_current_folder($ENV{'HOME'} // '/tmp');
    if (!$is_folder) {
        for my $spec ($self->_filtersFor($format)) {
            my $filter = Gtk3::FileFilter->new();
            $filter->set_name($spec->[0]);
            $filter->add_pattern($_) for @{ $spec->[1] };
            $chooser->add_filter($filter);
        }
    }

    my $out  = _respId($chooser->run());
    my $path = $chooser->get_filename();
    $chooser->destroy();
    if (defined $out && $out == RESP_GTK_ACCEPT && defined $path && length $path) {
        my $plan = plan_import_source($format, $path);
        if (!$plan->{'ok'}) {
            # Owner decision OQ-3: report and stay - never switch formats, never
            # import a mismatched source.
            _wMessage($window, $self->_sourceErrorMessage($plan, $format));
        } else {
            $self->{'path'}       = $path;
            $self->{'plan'}       = $plan;
            $self->{'summary'}    = undef;
            $self->{'yaml_class'} = undef;
            $self->_updatePathLabel();
        }
    }
    # The pick (or its failure) may change Next's sensitivity - recalculate
    # (review critical: without this the wizard sticks on page 1).
    $self->_syncButtons();
}

# Translate a plan_import_source error code into a user message.  Direct _t()
# literals per code so xgettext extracts them all.
sub _sourceErrorMessage {
    my ($self, $plan, $format) = @_;
    my $code = $plan->{'error'} // '';

    return _t('Unknown import format.')                      if $code eq 'unknown_format';
    return _t('The selected file or folder does not exist.') if $code eq 'not_found';

    if ($code eq 'bad_target_for_format') {
        # Remmina takes a folder (OQ-7); every other format takes a file.
        return _t('The Remmina import takes a FOLDER: choose a folder containing *.remmina files.')
            if $format eq 'remmina_ini';
        return _t('This import format takes a single file - choose a file, not a folder.');
    }

    return _t('The selected file is not a valid AsbruX export or backup.') if $code eq 'yaml_invalid';

    if ($code eq 'looks_like_yaml') {
        return _t("This file looks like an AsbruX YAML export.\nSelect the AsbruX YAML format to import it.");
    }

    if ($code eq 'format_mismatch') {
        my $detected = $FORMAT_SHORT{ $plan->{'detected'} // '' } // ($plan->{'detected'} // '');
        return sprintf(
            _t("The file does not match the selected format.\nDetected: %s.\nChoose a matching format or select a different file."),
            $detected,
        );
    }

    if ($code eq 'not_recognized') {
        # Remmina folders: detect_format() needs at least one *.remmina file
        # to call a folder remmina_ini, so an empty/wrong folder lands here
        # (review minor: the generic message talks about "files").
        return _t('No *.remmina files found in the selected folder.')
            if $format eq 'remmina_ini';
        return _t('The selected file is not a recognized import source.');
    }
    return _t('The import source could not be validated.');
}

###############################################################################
# Page 2: summary
###############################################################################

# Called on Next from page 1: re-validate the source, gather the summary data.
# Returns 0 (stay on page 1) when the source is no longer importable.
sub _prepareSummary {
    my ($self) = @_;
    my $cfg    = $self->{'config'};
    my $window = $cfg->{'_WINDOWCONFIG'};
    my $format = $self->{'format'};
    my $path   = $self->{'path'};

    my $plan = plan_import_source($format, $path // '');
    if (!$plan->{'ok'}) {
        _wMessage($window, $self->_sourceErrorMessage($plan, $format));
        $self->{'path'} = undef;
        $self->{'plan'} = undef;
        $self->_updatePathLabel();
        return 0;
    }
    $self->{'plan'} = $plan;

    if ($format eq 'asbru_yml') {
        # plan_import_source classified the file already and carries the
        # result, so this step does not classify the (possibly large)
        # backup a second time; the fallback only fires if that contract
        # ever changes.
        my $class = $plan->{'class'} // classify_asbru_export($path);
        if (($class->{'kind'} // '') eq 'invalid') {
            # plan_import_source already vetted this file; reaching here
            # means it changed or vanished in the meantime.
            _wMessage($window, _t('The selected file is not a valid AsbruX export or backup.'));
            $self->{'path'} = undef;
            $self->{'plan'} = undef;
            $self->_updatePathLabel();
            return 0;
        }
        $self->{'yaml_class'} = $class;
        return 1;
    }

    # External: preview parse WITHOUT proxy passwords (F6 OQ-5 default).
    my $summary = $cfg->_parseImportFile($path, $format, 0);
    if (!@{ $summary->{'sessions'} // [] }) {
        _wMessage($window, $cfg->_importNoSessionsMessage($path, $summary));
        return 0;
    }
    $self->{'summary'} = $summary;
    return 1;
}

# (Re)fill the summary page.  Called only when _prepareSummary succeeded.
sub _rebuildSummaryPage {
    my ($self) = @_;
    my $box = $self->{'summary_box'};
    for my $child ($box->get_children()) { $child->destroy(); }
    $self->{'cb_proxy'} = undef;

    if ($self->{'format'} eq 'asbru_yml') {
        my $class = $self->{'yaml_class'} // {};
        my $lbl = Gtk3::Label->new();
        $lbl->set_line_wrap(1);
        $lbl->set_xalign(0);
        if (($class->{'kind'} // '') eq 'full') {
            $lbl->set_markup(sprintf(
                _t("Full configuration backup:\n<b>%d</b> connection(s), <b>%d</b> group(s).\nImporting it will SUBSTITUTE the current configuration and RESTART the application."),
                $class->{'connections'} // 0,
                $class->{'groups'} // 0,
            ));
        } else {
            $lbl->set_markup(sprintf(
                _t("Partial export:\n<b>%d</b> element(s) will be added to the target group."),
                $class->{'elements'} // 0,
            ));
        }
        $box->pack_start($lbl, 0, 0, 0);
        # B9 (UI review): the page box is shown before it is refilled, and
        # children packed into a visible container stay hidden unless shown
        # explicitly - without this the summary page renders empty.
        $box->show_all();
        return;
    }

    my $summary  = $self->{'summary'} // {};
    my @sessions = @{ $summary->{'sessions'} // [] };

    my $lbl = Gtk3::Label->new();
    $lbl->set_line_wrap(1);
    $lbl->set_xalign(0);
    # Dynamic parts (path) escaped with __() as elsewhere in the codebase.
    $lbl->set_markup(sprintf(
        _t("Source: <b>%s</b>\n\nSessions to import: <b>%d</b>\nEntries skipped: <b>%d</b>\nPasswords not imported: <b>%d</b>"),
        __($self->{'path'} // ''),
        scalar @sessions,
        $summary->{'skipped'} // 0,
        $summary->{'secrets_skipped'} // 0,
    ));
    $box->pack_start($lbl, 0, 0, 0);

    # Warnings: shared display cap, translated via _importWarningText (OQ-6),
    # escaped, overflow counted.
    my ($shown, $more) = trim_warnings($summary->{'warnings'}, 5);
    if (@$shown || $more) {
        my $wlbl = Gtk3::Label->new();
        $wlbl->set_line_wrap(1);
        $wlbl->set_xalign(0);
        $wlbl->set_markup(join("\n", map { __(_importWarningText($_)) } @$shown)
            . (($more) ? "\n" . sprintf(_t('...and %d more warning(s).'), $more) : ''));
        $box->pack_start($wlbl, 0, 0, 0);
    }

    # F6 OQ-5 opt-in: PuTTY only, and only when passwords were dropped.
    if ($self->{'format'} eq 'putty_reg' && ($summary->{'secrets_skipped'} // 0) > 0) {
        $self->{'cb_proxy'} = Gtk3::CheckButton->new(_t('Also import the proxy passwords (ProxyPassword)'));
        $box->pack_start($self->{'cb_proxy'}, 0, 0, 5);
    }
    $box->show_all();    # B9 (UI review): see the YAML branch above
}

###############################################################################
# Page 3: result (external formats only)
###############################################################################

sub _rebuildResultPage {
    my ($self) = @_;
    my $box = $self->{'result_box'};
    for my $child ($box->get_children()) { $child->destroy(); }

    my $res = $self->{'result'} // {};
    my $lbl = Gtk3::Label->new();
    $lbl->set_line_wrap(1);
    $lbl->set_xalign(0);
    # The group name is dynamic markup content: escape it with __().
    $lbl->set_markup(sprintf(
        _t("Import finished:\n<b>%d</b> session(s) added to group <b>%s</b>."),
        $res->{'added'} // 0,
        __($res->{'container_name'} // ''),
    ));
    $box->pack_start($lbl, 0, 0, 0);

    my ($shown, $more) = trim_warnings($res->{'warnings'}, 5);
    if (@$shown || $more) {
        my $wlbl = Gtk3::Label->new();
        $wlbl->set_line_wrap(1);
        $wlbl->set_xalign(0);
        $wlbl->set_markup(join("\n", map { __(_importWarningText($_)) } @$shown)
            . (($more) ? "\n" . sprintf(_t('...and %d more warning(s).'), $more) : ''));
        $box->pack_start($wlbl, 0, 0, 0);
    }

    if (($res->{'secrets_skipped'} // 0) > 0) {
        my $slbl = Gtk3::Label->new();
        $slbl->set_line_wrap(1);
        $slbl->set_xalign(0);
        $slbl->set_markup(sprintf(_t('%d password(s) were NOT imported.'), $res->{'secrets_skipped'}));
        $box->pack_start($slbl, 0, 0, 0);
    }
    $box->show_all();    # B9 (UI review): see _rebuildSummaryPage
}

# Defensive failure from _doImport (the wizard pre-checks both cases on page 2).
sub _importFailMessage {
    my ($self, $res) = @_;
    my $window = $self->{'config'}{'_WINDOWCONFIG'};
    my $err    = (ref $res // '') eq 'HASH' ? ($res->{'error'} // '') : '';
    if ($err eq 'no_sessions') {
        _wMessage($window, $self->{'config'}->_importNoSessionsMessage(
            $self->{'path'} // '', { 'warnings' => $res->{'warnings'} }));
    } elsif ($err eq 'no_main') {
        _wMessage($window, _t('Import failed: the main window is not available.'));
    } else {
        _wMessage($window, _t('Import failed.'));
    }
}

1;