# AsbruX Connection Manager — ALT Linux (p10/p11) package spec.
#
# STATUS: not tested on a real ALT installation yet (no ALT build environment
# was available while preparing 1.0.0; the package was validated in rpm
# 4.11/4.13/4.14 containers instead). All dependency package names below
# were verified against the p10 and p11 branch package listings on
# ftp.altlinux.org (x86_64 + noarch) on 2026-12-21; pure-Perl modules live
# in the noarch repository, XS/compiled ones in x86_64, and both are pulled
# in by name; xdotool (added 2026-12-25) had its package name checked
# against the p11 classic repository via apt on an ALT p11 system (name
# only - the package was neither built nor installed there). The output
# format is pinned to a legacy header + gzip below.
#
# Build a smoke package with dist/alt/build_alt.sh (plain rpmbuild) or feed
# this spec through the regular ALT gear/hasher workflow.
%{!?_bashcompletiondir:%global _bashcompletiondir %(pkg-config --variable=completionsdir bash-completion 2>/dev/null || echo %{_datadir}/bash-completion/completions)}
%{!?_version:%global _version 1.0.2}
%{!?_release:%global _release alt1}
# Legacy-compatible output format. Modern rpmbuild (6.x) defaults to _rpmformat
# 6 — a new header layout plus a zstd payload. rpm 4.13 on ALT p10/p11 (and
# rpm 4.11 on el7) cannot read that header: 4.11.3 fails to unpack it with
# "cpio: Bad magic", a fmt6 install on ALT's 4.13.0.1 segfaults rpm, and file
# managers on ALT reported the package as corrupt. Pin the pre-6 header
# (_rpmformat 4) and the gzip codec so one package installs on ALT 10 and 11;
# the fmt4 header is the layout rpm 4.x and libarchive have read for years.
# Older rpm simply ignores the _rpmformat macro; _binary_payload explicitly
# selects gzip, which every rpm 4.x reads (older rpmbuild defaulted to it).
# Warning: keep macro-definition tokens out of comments and the changelog;
# rpm 6 re-reads a definition found in either place and mis-parses it.
%define _binary_payload w9.gzdio
%define _rpmformat 4

Name:       asbrux-cm
Version:    %{_version}
Release:    %{_release}
Summary:    A user interface that helps organizing remote terminal sessions and automating repetitive tasks.
License:    GPLv3+
URL:        https://github.com/Simper007/asbrux-cm
Source0:    asbrux-cm-%{_version}.tar.gz
BuildArch:  noarch
# ALT's rpm does not resolve perl(...) virtual provides for us, so the
# dependencies below are real ALT package names (verified in p10 and p11).
Autoreq:    no

# --- Perl runtime -----------------------------------------------------------
# perl-base carries /usr/bin/perl and the core modules used by the app
# (Carp, Storable, Time::HiRes, Data::Dumper, MIME::Base64, POSIX, Socket,
# IO::Socket, IO::Handle, Sys::Hostname, FindBin, Exporter, File::Basename,
# File::Copy, Getopt::Long). Encode is a separate package in ALT.
Requires:   perl-base
Requires:   perl-Encode
Requires:   perl-JSON-PP
Requires:   perl-Gtk3
Requires:   perl-Gtk3-SimpleList
Requires:   perl-Glib
Requires:   perl-Pango
Requires:   perl-YAML
Requires:   perl-YAML-LibYAML
Requires:   perl-Expect
Requires:   perl-IO-Tty
Requires:   perl-IO-Socket-SSL
Requires:   perl-Net-SSLeay
Requires:   perl-Net-Ping
Requires:   perl-Net-DBus
Requires:   perl-Net-ARP
Requires:   perl-Data-UUID
Requires:   perl-XML-Parser
Requires:   perl-Locale-gettext
Requires:   perl-File-Which
Requires:   perl-Crypt-CBC
Requires:   perl-Crypt-PBKDF2
Requires:   perl-Crypt-Blowfish
Requires:   perl-Crypt-Rijndael
# CryptX provides Crypt::Cipher::AES (PACCrypto, KeePass)
Requires:   perl-CryptX
Requires:   perl-Compress-Raw-Zlib
Requires:   perl-Digest-SHA
# NOTE: Socket6 is intentionally absent — PACNetworking.pm replaced it with
# the core Socket module. Cairo is unused by this fork as well.

# --- GUI runtime ------------------------------------------------------------
Requires:   libgtk+3
# Gtk-3.0 / Vte-2.91 typelibs for GI introspection (PACVte, Gtk3::Builder)
Requires:   libgtk+3-gir
Requires:   libvte3
Requires:   libvte3-gir
Requires:   icon-theme-adwaita
Requires:   librsvg
Requires:   xdg-desktop-portal
Requires:   libcanberra-gtk3

# --- External tools ---------------------------------------------------------
Requires:   bash
Requires:   openssh-clients
# ALT's nmap package provides /usr/bin/ncat (port forwarding helper)
Requires:   nmap

Recommends: keepassxc
Recommends: fonts-ttf-google-noto-emoji
# DejaVu Sans and DejaVu Sans Mono (the default terminal font set in
# PACUtils) cover Cyrillic; libgtk+3 pulls no Cyrillic font by itself, so
# the localized (ru) UI renders as tofu boxes on a bare ALT install.
Recommends: fonts-ttf-dejavu
Recommends: wl-clipboard
# xdotool drives the "Send key combinations" button of embedded RDP
# sessions: CTRL+ALT+DEL and clipboard-text injection via XTEST, for the
# common case where the clipboard redirection channel is blocked by policy
# on the remote host. The app degrades gracefully when it is missing.
Recommends: xdotool
# Tray icon on SNI-capable desktops; the app falls back to Gtk3::StatusIcon
Suggests:   libayatana-appindicator3-gir
Suggests:   libappindicator-gtk3
Suggests:   freerdp3
Suggests:   rdesktop
Suggests:   tigervnc
Suggests:   telnet
Suggests:   mosh

# BuildRequires are skipped when smoke-building on non-ALT systems
# (build_alt.sh passes --define 'skip_br 1'); on ALT/gear they are enforced.
%if 0%{!?skip_br:1}
BuildRequires: pkgconfig
BuildRequires: bash-completion
BuildRequires: desktop-file-utils
%endif

%description
AsbruX Connection Manager is a user interface that helps organizing remote terminal sessions and automating repetitive tasks.
This independent fork targets ALT Linux with KDE Plasma; it is GTK 3 based
(VTE 2.91) and runs through XWayland on Wayland sessions.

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
* Sat Dec 26 2026 Artem Naumov <simper@outlook.com> 1.0.2-alt1
- Версия 1.0.2: новый контрастный набор логотипов и иконок — сплэш и
  «О программе» подбирают логотип под активную палитру; полировка темы
  asbru-dark (ровные поверхности кнопок, чистые полосы вокруг вкладок);
  переведённый запрос переноса профиля (ru, it); собственный D-Bus
  application id (org.asbrux-cm.main) для параллельной работы с
  оригинальным asbru-cm; ускоренное сохранение (нетронутые секреты не
  шифруются повторно, массовое редактирование расшифровывает только
  изменённые поля, быстрые настройки сохраняются за один проход); RDP:
  кнопка «Отправить сочетания клавиш», экспериментальный переносчик
  текста из буфера с авто-раскладкой и кириллицей, «Закрыть терминалы
  справа»; исправлены лишние символы ^[[O в начале Windows SSH-сессий;
  настройка эмодзи интерфейса действует в запущенном приложении.
  Нумерация ревизии сброшена на alt1 (предыдущая — alt5 версии 1.0.1).
* Fri Dec 25 2026 Artem Naumov <simper@outlook.com> 1.0.1-alt5
- Recommends: xdotool — кнопка «Отправить сочетания клавиш» во встроенных
  сеансах RDP: CTRL+ALT+DEL и ввод текста из буфера обмена клавиатурными
  событиями (xdotool XTEST), когда буферный канал заблокирован политикой на
  удалённом хосте. Имя пакета сверено по репозиторию ALT p11
  (xdotool-20160805.1-alt1, x86_64, classic) 2026-12-25.
* Thu Dec 24 2026 Artem Naumov <simper@outlook.com> 1.0.1-alt4
- Recommends: fonts-ttf-dejavu — на голой установке ALT без кириллического
  шрифта локализованный (ru) интерфейс рисуется «квадратиками»: libgtk+3
  сам кириллический шрифт не тянет, а дефолтный шрифт терминала приложения
  — DejaVu Sans Mono (PACUtils). Имя пакета сверено по листингам p10 и p11
  (fonts-ttf-dejavu 2.37-alt2, noarch) 2026-12-24.
* Tue Dec 22 2026 Artem Naumov <simper@outlook.com> 1.0.1-alt3
- Версия 1.0.1: отдельный каталог конфигурации ~/.config/asbrux-cm с
  интерактивным переносом старого профиля; расшифровка секретов по
  требованию (быстрый запуск и сохранение, формат на диске не изменился);
  атомарные и отменяемые сохранения конфигурации; усиление безопасности
  (KeePassXC, legacy-дампер, временные файлы, права 0700); диск-редирект
  ~/RDP по умолчанию для RDP-методов; исправления run_cmd (deadlock,
  timeout) и валидация имён логов и скриптов; gzip+fmt4 контракт RPM
  и включение переводов в AppImage.
* Mon Dec 21 2026 Artem Naumov <simper@outlook.com> 1.0.0-alt3
- Легаси-формат заголовка пакета (_rpmformat 4): rpmbuild 6.x по умолчанию
  пишет новый формат заголовка, который старый rpm не читает — на ALT
  4.13.0.1 установка падает с ошибкой сегментирования, а файловые менеджеры
  на ALT сообщали о повреждении пакета. Заголовок теперь в классическом
  формате: пакет должен ставиться на ALT 10 и 11 и читается rpm 4.11 и
  более новыми версиями.
- gzip-payload сохранён (как в alt2).
* Mon Dec 21 2026 Artem Naumov <simper@outlook.com> 1.0.0-alt2
- Принудительный gzip-payload: rpm 4.13 в ALT p10/p11 не читает zstd,
  который современный rpmbuild включает по умолчанию, — один пакет теперь
  устанавливается и на ALT 10, и на ALT 11.
- Зависимости сверены по листингам p10 и p11 (x86_64 + noarch) 2026-12-21.
- Скриптлеты приведены к POSIX-sh (>/dev/null 2>&1 вместо &>).
* Fri Dec 18 2026 Artem Naumov <simper@outlook.com> 1.0.0-alt1
- Первая версия AsbruX Connection Manager 1.0.0: независимое ответвление
  Asbru CM 6.4.1 с целевой платформой ALT Linux 11.4 (KDE Plasma,
  GTK 3, VTE 2.91, XWayland); переименование в asbrux-cm, переводы
  ru/it, тёмная тема, исправления RDP/VNC, AppStream metainfo
