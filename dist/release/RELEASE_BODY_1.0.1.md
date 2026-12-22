# AsbruX Connection Manager 1.0.1

Обновление производительности, надёжности и безопасности.

## Главное

- **Быстрый запуск и сохранение.** Пароли и секреты расшифровываются по
  требованию: профиль на 200 подключений открывается меньше чем за секунду
  вместо десятков секунд. Формат файла конфигурации не изменился — старые
  профили открываются как есть.
- **Отдельная папка конфигурации.** Настройки теперь живут в
  `~/.config/asbrux-cm` и больше не пересекаются с оригинальным asbru-cm.
  При первом запуске программа предложит скопировать старый профиль;
  исходная папка не изменяется и не удаляется.
- **Надёжное сохранение.** Конфигурация пишется атомарно: сбой при
  сохранении больше не может повредить профиль. Исправлены зависания при
  подстановках переменных и при сохранении больших профилей.
- **Усиление безопасности.** Секреты (в том числе пароль KeePassXC) не
  попадают в переменные окружения и предсказуемые временные файлы; имена
  файлов логов и скриптов защищены от выхода за пределы папок; каталоги
  конфигурации создаются с правами 0700.
- **RDP.** Редактор автоматически предлагает диск-редирект `~/RDP` для
  xfreerdp и rdesktop; исправлен парсер rdesktop, терявший пути с дефисами.
- **Терминал.** Исправлены зависания терминальных команд; убрано лишнее
  предупреждение при каждом подключении.
- **Пакеты.** RPM устанавливается на ALT 10/11 и el7; AppImage содержит
  переводы интерфейса.

## Загрузки

- AppImage: `AsbruX-CM.AppImage`
- DEB: `asbrux-cm_1.0.1-1_all.deb`
- RPM: `asbrux-cm-1.0.1-1.noarch.rpm`; для ALT Linux —
  `asbrux-cm-1.0.1-alt1.noarch.rpm`

## Замечания

- GTK 3 — поддерживаемый тулкит; сессии Wayland работают через XWayland.
- Подробный список изменений — в файле CHANGELOG.md.

---

Performance, reliability and security update.

## Highlights

- **Faster startup and saving.** Passwords and secrets are decrypted on
  demand: a 200-connection profile opens in under a second instead of tens
  of seconds. The configuration file format is unchanged — existing
  profiles load as-is.
- **Separate configuration folder.** Settings now live in
  `~/.config/asbrux-cm` and no longer overlap with the original asbru-cm.
  On first start the program offers to copy the old profile; the original
  folder is never modified or deleted.
- **Reliable saving.** The configuration is written atomically: a failed
  save can no longer corrupt the profile. Fixed hangs during variable
  substitution and when saving large profiles.
- **Security hardening.** Secrets (including the KeePassXC master password)
  no longer end up in environment variables or predictable temp files; log
  and script file names are protected against path traversal; configuration
  directories are created with 0700 permissions.
- **RDP.** The editor automatically offers a `~/RDP` disk redirect for
  xfreerdp and rdesktop; fixed the rdesktop parser that dropped paths
  containing dashes.
- **Terminal.** Fixed terminal command hangs; removed a spurious warning on
  every connection.
- **Packages.** The RPM installs on ALT 10/11 and el7; the AppImage bundles
  the interface translations.

## Downloads

- AppImage: `AsbruX-CM.AppImage`
- DEB: `asbrux-cm_1.0.1-1_all.deb`
- RPM: `asbrux-cm-1.0.1-1.noarch.rpm`; for ALT Linux —
  `asbrux-cm-1.0.1-alt1.noarch.rpm`

## Notes

- GTK 3 is the supported toolkit; Wayland sessions run through XWayland.
- The full list of changes is in CHANGELOG.md.
