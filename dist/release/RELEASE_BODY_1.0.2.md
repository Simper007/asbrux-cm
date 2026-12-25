# AsbruX Connection Manager 1.0.2

Обновление: новый облик, более быстрое сохранение и удобная работа с RDP.

## Главное

- **Новый логотип и иконки.** Контрастный логотип одинаково хорошо
  читается на светлой и тёмной теме. Окно запуска и страница «О программе»
  подбирают логотип под активную тему.
- **Полировка тёмной темы.** Элементы темы asbru-dark теперь ровные: без
  цветных пятен за подписями кнопок и светлых полос вокруг вкладок.
- **Быстрое сохранение.** Настройки и пароли сохраняются за один проход;
  уже зашифрованные пароли не шифруются повторно, а массовое редактирование
  расшифровывает только изменённые поля.
- **Параллельно с оригинальным Ásbrú.** AsbruX и оригинальный Ásbrú
  Connection Manager могут работать одновременно. Важно: перед обновлением
  завершите любой запущенный AsbruX 1.0.1 или более ранний, иначе две копии
  могут править один профиль.
- **Переведённый запрос переноса.** При первом запуске предложение скопировать
  старый профиль теперь на русском и итальянском и предупреждает, что копия
  большого профиля может занимать время.
- **Удобный RDP.** Кнопка «Отправить сочетания клавиш» во встроенном RDP
  (CTRL+ALT+DEL и другие). Как эксперимент — ввод текста из буфера обмена в
  встроенное окно RDP с корректной раскладкой, включая русскую. В меню
  вкладки — «Закрыть терминалы справа».
- **Исправлены лишние символы.** Лишние служебные символы больше не
  появляются в начале Windows SSH-сессий.
- **Русский интерфейс на ALT Linux.** Пакет теперь рекомендует шрифт с
  кириллицей: русский интерфейс рисуется корректно даже на минимальной
  установке.
- **Мелочи интерфейса.** Настройка эмодзи теперь действует сразу, без
  перезапуска; подсказка ярлыка в меню Пуск — по-русски.

## Загрузки

- AppImage: `AsbruX-CM.AppImage`
- DEB: `asbrux-cm_1.0.2-1_all.deb`
- RPM: `asbrux-cm-1.0.2-1.noarch.rpm`; для ALT Linux —
  `asbrux-cm-1.0.2-alt1.noarch.rpm`

## Замечания

- GTK 3 — поддерживаемый тулкит; сессии Wayland работают через XWayland.
- Подробный список изменений — в файле CHANGELOG.md.

---

An update with a new look, faster saving and more convenient RDP work.

## Highlights

- **New logo and icons.** A high-contrast logo that reads well on light and
  dark themes alike. The splash window and the About page pick the logo
  matching the active theme.
- **Polished dark theme.** asbru-dark controls are uniform: no coloured
  patches behind button captions and no light strips around tab names.
- **Faster saving.** Preferences and password changes save in a single pass;
  already encrypted secrets are not encrypted again, and bulk edits decrypt
  only the fields they change.
- **Parallel operation with the original Ásbrú.** AsbruX and the original
  Ásbrú Connection Manager can run at the same time. Please quit any running
  AsbruX 1.0.1 or older before upgrading, otherwise two copies may edit the
  same profile.
- **Translated migration prompt.** The first-start prompt to copy an old
  profile is now in Russian and Italian and warns that copying a large
  profile takes time.
- **Convenient RDP.** A "Send key combinations" button (CTRL+ALT+DEL and
  others) in embedded RDP sessions; as an experiment, clipboard text is typed
  into the embedded RDP window with the correct layout, Cyrillic included;
  "Close terminals to the right" in the tab menu.
- **Fixed stray characters.** Stray service characters no longer appear at
  the start of Windows SSH sessions.
- **Russian UI on ALT Linux.** The package now recommends a
  Cyrillic-capable font, so the Russian interface renders correctly on
  minimal installs.
- **Interface touches.** The emojis preference now takes effect immediately
  without a restart; the start-menu shortcut tooltip is in Russian.

## Downloads

- AppImage: `AsbruX-CM.AppImage`
- DEB: `asbrux-cm_1.0.2-1_all.deb`
- RPM: `asbrux-cm-1.0.2-1.noarch.rpm`; for ALT Linux —
  `asbrux-cm-1.0.2-alt1.noarch.rpm`

## Notes

- GTK 3 is the supported toolkit; Wayland sessions run through XWayland.
- The full list of changes is in CHANGELOG.md.
