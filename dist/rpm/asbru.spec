%{!?_bashcompletiondir:%global _bashcompletiondir %(pkg-config --variable=completionsdir bash-completion 2>/dev/null || echo %{_datadir}/bash-completion/completions)}
%{!?_version:%global _version 1.0.2}
%{!?_release:%global _release 1}
# Legacy-compatible output format: rpm 6 defaults to a zstd payload plus a
# header format that rpm 4.11 (el7) and rpm 4.13 (ALT p10/p11) cannot read.
# _binary_payload forces gzip on every rpmbuild (older rpmbuild already
# defaulted to gzip); _rpmformat 4 selects the pre-6 header format and is
# ignored by rpm versions that do not know the macro.
%define _binary_payload w9.gzdio
%define _rpmformat 4

Name:       asbrux-cm
Version:    %{_version}
Release:    %{_release}%{?dist}
Summary:    A user interface that helps organizing remote terminal sessions and automating repetitive tasks.
License:    GPLv3+
URL:        https://github.com/Simper007/asbrux-cm
Source0:    asbrux-cm-%{_version}.tar.gz
BuildArch:  noarch
Autoreq:    no
Requires:   perl
Requires:   perl(Carp)
Requires:   perl(Compress::Raw::Zlib)
Requires:   perl(Crypt::Blowfish)
Requires:   perl(Crypt::CBC)
Requires:   perl(Crypt::Cipher::AES)
Requires:   perl(Crypt::PBKDF2)
Requires:   perl(Crypt::Rijndael)
Requires:   perl(Data::Dumper)
Requires:   perl(Data::UUID)
Requires:   perl(Digest::SHA)
Requires:   perl(DynaLoader)
Requires:   perl(Encode)
Requires:   perl(Expect)
Requires:   perl(Exporter)
Requires:   perl(File::Basename)
Requires:   perl(File::Copy)
Requires:   perl(FindBin)
Requires:   perl(Glib)
Requires:   perl(Gtk3)
Requires:   perl(Gtk3::SimpleList)
Requires:   perl(IO::Handle)
Requires:   perl(IO::Socket)
Requires:   perl(IO::Socket::INET)
Requires:   perl(JSON::PP)
Requires:   perl(Locale::gettext)
Requires:   perl(MIME::Base64)
Requires:   perl(Net::ARP)
Requires:   perl(Net::DBus)
Requires:   perl(Net::Ping)
Requires:   perl(Net::SSLeay)
Requires:   perl(Pango)
Requires:   perl(POSIX)
Requires:   perl(Socket)
Requires:   perl(Storable)
Requires:   perl(Sys::Hostname)
Requires:   perl(Time::HiRes)
Requires:   perl(XML::Parser)
Requires:   perl(YAML)
Requires:   perl(YAML::XS)
Requires:   perl(constant)
Requires:   perl(lib)
Requires:   perl(strict)
Requires:   perl(utf8)
Requires:   perl(vars)
Requires:   perl(warnings)
Requires:   vte291
Requires:   adwaita-icon-theme
Requires:   librsvg2
Requires:   bash
# F4: sftp client for the file-transfer window
Requires:   openssh-clients
Requires:   perl-IO-Tty
Requires:   perl-IO-Stty
%if 0%{?suse_version}
Requires:   libwnck-3-0
%else
Requires:   libwnck3
%endif
Requires:   nmap-ncat
%if 0%{?el7}
Requires: telnet
Requires: ftp
%else
Recommends: keepassxc
%if 0%{?suse_version}
Recommends: noto-coloremoji-fonts
%else
Recommends: google-noto-color-emoji-fonts
%endif
Suggests: freerdp or rdesktop
Suggests: tigervnc or tightvnc
Suggests: mosh
Suggests: cu
Suggests: x3270-x11
Suggests: tn5250
Suggests: telnet
Suggests: ftp
Suggests: perl-X11-GUITest
%endif
# BuildRequires are skipped when building on Debian-based systems without RPM db
%if 0%{!?skip_br:1}
BuildRequires: pkgconfig
BuildRequires: bash-completion
BuildRequires: desktop-file-utils
%endif
BuildRoot:  %{_topdir}/tmp/%{name}-%{version}-%{release}-root

%description
AsbruX Connection Manager is a user interface that helps organizing remote terminal sessions and automating repetitive tasks.

%prep
%setup -q -n asbrux-cm-%{_version}
sed -ri -e "s|\\\$RealBin[ ]*\.[ ]*'|'%{_datadir}/%{name}/lib|g" lib/asbru_conn
sed -ri -e "s|\\\$RealBin,|'%{_datadir}/%{name}/lib',|g" lib/asbru_conn
sed -ri -e "s|\\\$RealBin/\.\./|%{_datadir}/%{name}/|g" lib/asbru_conn
sed -ri -e "s|\\\$RealBin/|%{_datadir}/%{name}/lib/|g" lib/asbru_conn
find . -not -path './utils/*' -type f -exec sed -i \
  -e "s|\$RealBin[ ]*\.[ ]*'|'%{_datadir}/%{name}|g" \
  -e 's|"\$RealBin/|"%{_datadir}/%{name}/|g' \
  -e 's|/\.\.\(/\)|\1|' \
  '{}' \+


%build


%check
desktop-file-validate res/asbrux-cm.desktop


%install
rm -rf %{buildroot}
mkdir -p %{buildroot}%{_mandir}/man1
mkdir -p %{buildroot}%{_bindir}
mkdir -p %{buildroot}%{_datadir}/%{name}/lib
mkdir -p %{buildroot}%{_datadir}/%{name}/res
mkdir -p %{buildroot}%{_datadir}/%{name}/utils
mkdir -p %{buildroot}%{_datadir}/applications
mkdir -p %{buildroot}%{_datadir}/metainfo
mkdir -p %{buildroot}%{_bashcompletiondir}
mkdir -p %{buildroot}%{_datadir}/icons/hicolor/24x24/apps
mkdir -p %{buildroot}%{_datadir}/icons/hicolor/64x64/apps
mkdir -p %{buildroot}%{_datadir}/icons/hicolor/256x256/apps
mkdir -p %{buildroot}%{_datadir}/icons/hicolor/scalable/apps

install -m 755 asbrux-cm %{buildroot}/%{_bindir}/%{name}

echo Bashcompletion Directory %{_bashcompletiondir}

cp -a res/asbrux-cm.desktop %{buildroot}/%{_datadir}/applications/%{name}.desktop
cp -a res/asbrux-cm.1 %{buildroot}/%{_mandir}/man1/%{name}.1
cp -a res/asbrux_bash_completion %{buildroot}/%{_bashcompletiondir}/%{name}
cp -a res/org.asbru.cm.appdata.xml %{buildroot}/%{_datadir}/metainfo/

# Copy the icons over to /usr/share/icons/
cp -a res/asbru-logo-24.png %{buildroot}/%{_datadir}/icons/hicolor/24x24/apps/%{name}.png
cp -a res/asbru-logo-64.png %{buildroot}/%{_datadir}/icons/hicolor/64x64/apps/%{name}.png
cp -a res/asbru-logo-256.png %{buildroot}/%{_datadir}/icons/hicolor/256x256/apps/%{name}.png
cp -a res/asbru-logo.svg %{buildroot}/%{_datadir}/icons/hicolor/scalable/apps/%{name}.svg

# Copy the remaining resources and libraries
# Copy the whole res tree: themes, icons, the default configuration and the
# compiled translations (res/locale/<lang>/LC_MESSAGES/asbru-cm.mo).
cp -ar res/. %{buildroot}/%{_datadir}/%{name}/res/
cp -a lib/* %{buildroot}/%{_datadir}/%{name}/lib/
cp -a utils/*.pl %{buildroot}/%{_datadir}/%{name}/utils/

%files
%doc README.md
%license LICENSE COPYRIGHT
%{_mandir}/man1/%{name}*
%{_datadir}/metainfo/org.asbru.cm.appdata.xml
%{_datadir}/%{name}/
%{_datadir}/applications/%{name}.desktop
%{_datadir}/icons/hicolor/*/apps/%{name}.*
%{_bashcompletiondir}/%{name}*
%{_bindir}/%{name}*


%post
/bin/touch --no-create %{_datadir}/icons/hicolor >/dev/null 2>&1 || :


%postun
if [ $1 -eq 0 ] ; then
    /bin/touch --no-create %{_datadir}/icons/hicolor >/dev/null 2>&1 || :
    /usr/bin/gtk-update-icon-cache %{_datadir}/icons/hicolor >/dev/null 2>&1 || :
fi


%posttrans
/usr/bin/gtk-update-icon-cache %{_datadir}/icons/hicolor >/dev/null 2>&1 || :


%changelog
* Sat Dec 26 2026 Artem Naumov <simper@outlook.com> 1.0.2-1
- Version 1.0.2: new high-contrast logo and icon set; the splash screen
  and the about dialog pick the logo matching the active palette;
  asbru-dark theme polish (uniform button surfaces, clean tab strips);
  translated first-start migration prompt (ru, it); own D-Bus
  application id (org.asbrux-cm.main) so AsbruX runs in parallel with
  upstream asbru-cm; faster saves (already-encrypted secrets are not
  re-encrypted, bulk edits decrypt only touched fields, quick
  preferences save once); RDP: "Send key combinations" button,
  experimental auto-layout clipboard sender with Cyrillic, "Close
  terminals to the right"; fixed stray ^[[O characters at the start of
  Windows SSH sessions; the UI-emojis preference takes effect in the
  running app.
* Tue Dec 22 2026 Artem Naumov <simper@outlook.com> 1.0.1-2
- Version 1.0.1: configuration directory split (~/.config/asbrux-cm) with
  interactive migration, on-demand secret decryption (faster startup and
  saving, unchanged on-disk format), atomic and cancellable config saves,
  security hardening (KeePassXC, legacy dumper, temp files, directory
  permissions), default ~/RDP disk redirect for RDP methods, run_cmd
  deadlock and timeout fixes, session log and script name validation, the
  RPM gzip+fmt4 packaging contract and AppImage translation bundling
* Mon Dec 21 2026 Artem Naumov <simper@outlook.com> 1.0.0-2
- Force gzip payload and legacy header format (rpmformat 4) so the package
  installs on el7-era rpm readers (4.11) as well as rpm 4.13/4.14 and 6.x;
  modern rpmbuild defaults to a zstd payload that these older readers reject
- Scriptlets made POSIX-sh safe (>/dev/null 2>&1 instead of &>)
* Fri Dec 18 2026 Artem Naumov <simper@outlook.com> 1.0.0
- First release of AsbruX Connection Manager, a fork of Asbru CM 6.4.1
  targeting Alt Linux 11.4 KDE Plasma (GTK 3, VTE 2.91, XWayland)
- Rebranded as AsbruX Connection Manager (AsbruX-CM)
- New package and command name: asbrux-cm
- Russian/Italian translations, full-window dark theme, RDP/VNC fixes
- Ship AppStream metainfo; GPLv3 LICENSE and COPYRIGHT notice
* Sun Nov 13 2022 Ásbrú Project Team <contact@asbru-cm.net> 6.4.0
- 6.4.0 Release
* Sat May 21 2022 Ásbrú Project Team <contact@asbru-cm.net> 6.3.3
- 6.3.3 Release
* Sat Feb 27 2021 Ásbrú Project Team <contact@asbru-cm.net> 6.3.2
- 6.3.2 Release
* Mon Feb 22 2021 Ásbrú Project Team <contact@asbru-cm.net> 6.3.1
- 6.3.1 Release
* Tue Feb 16 2021 Ásbrú Project Team <contact@asbru-cm.net> 6.3.0
- 6.3.0 Release
* Sat Nov 07 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.2.2
- 6.2.2 release
- Moved repositories from Packagecloud to Cloudsmith
* Sat Jun 06 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.2.1
- 6.2.1 release
* Fri May 15 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.2.0
- 6.2.0 release
* Tue Apr 28 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.1.3
- 6.1.3 release
* Sun Apr 12 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.1.2
- 6.1.2 release
* Fri Mar 27 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.1.0
- 6.1.0 release
* Sat Mar 14 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.1.0rc2
- 6.1.0rc2 release
* Sun Mar 01 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.1.0rc1
- 6.1.0rc1 release
* Tue Feb 04 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.0.4
- 6.0.4 release
* Fri Jan 17 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.0.3
- 6.0.3 release
* Sat Jan 11 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.0.2
- 6.0.2 release
* Sat Jan 04 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.0.1
- 6.0.1 release
* Thu Jan 02 2020 Ásbrú Project Team <contact@asbru-cm.net> 6.0.0
- 6.0.0 release
* Tue Oct 15 2019 Ásbrú Project Team <contact@asbru-cm.net> 5.2.1
- 5.2.1 release
* Fri Apr 19 2019 Ásbrú Project Team <contact@asbru-cm.net> 5.2.0
- 5.2.0 release
* Mon Jul 23 2018 Ásbrú Project Team <contact@asbru-cm.net> 5.1.0
- 5.1.0 release
* Fri Dec 29 2017 Ásbrú Project Team <contact@asbru-cm.net> 5.0.0
- Final 5.0.0 release
* Sat Nov 4 2017 Ásbrú Project Team <contact@asbru-cm.net> 5.0.0
- Initial packaging of Ásbrú Connection Manager RPM
