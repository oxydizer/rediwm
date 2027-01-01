# Translating RediWM

RediWM uses English source messages and compiled PO catalogs. The initial
languages are Spanish (`es`), Brazilian Portuguese (`pt_BR`), German (`de`),
French (`fr`) and Russian (`ru`). `pt` falls back to `pt_BR`; regional tags
fall back to their language. English and unknown languages use the source text.
`qps` is an expanded pseudo-language for layout testing, hidden from the picker.

## Status and review

All five initial catalogs are **machine drafts that have not had native-speaker
review**. New RediFonts, RediLogs, RediFlow and RediDrop messages fall back to English until translated. The maintainer had the `fuzzy`
flags removed, on 2026-10-22 and for the later entries on 2026-12-23, so all of
them reach the UI, installed desktop files and polkit policy.
The picker lists each catalog language by name with no status suffix, and
choosing one applies it immediately. Untranslated messages still show English.

| Catalog | Native name | Address | Review status |
| --- | --- | --- | --- |
| es | Español | tú; neutral vocabulary, no voseo | Draft; native and screenshot review pending |
| pt_BR | Português (Brasil) | você | Draft; native and screenshot review pending |
| de | Deutsch | du | Draft; native and screenshot review pending |
| fr | Français | vous; infinitive button labels | Draft; native and screenshot review pending |
| ru | Русский | вы | Draft; native and screenshot review pending |
| zh_CN | 简体中文 | 你 | Draft; the most important texts corrected by native speakers in #568 |

Simplified Chinese (`zh_CN`) came later. In #568 and on the Arch Linux Chinese
forum, lilydjwg, pengshp, RocketMaDev and LinmingXHL corrected texts from the lock
screen, the authentication dialog, deleting files, power and networking. The
maintainer had it switched on, on 2026-12-24; the rest is still an unreviewed
draft. It covers `zh` and `zh_SG`; Traditional Chinese (`zh_TW`, `zh_HK`) needs a
catalog of its own and stays in English until then.

The bundled fonts have no Chinese, Japanese or Korean characters, and such a font
stays an optional dependency. When none is installed, RediWM shows English and
Settings → Region & Language says why.

Run `zig build i18n-check` for current coverage. The picker lists catalog
languages even without a generated system locale. A native reviewer should
re-add `fuzzy` to any entry they find wrong. Set `X-RediWM-Reviewed: yes` only
after the whole catalog, screenshots, and the manual security-dialog checklist
have been reviewed, and record the reviewer's name, date and revision here. No
such review has happened yet.

### Notice for users

Native speakers are asked to report wrong translations. Put this notice in the
notes of the release that first shows all drafts. Repeat it in later releases
while any catalog in the table above is still a draft, without announcing the
languages as new again:

> **RediWM now speaks Spanish, Brazilian Portuguese, German, French, Russian and
> Simplified Chinese.** Choose yours in Settings → Region & Language. These are
> machine translations. Native speakers have corrected some of the Chinese, and
> nobody has checked the others yet, so some wording may be wrong or awkward.
> Chinese needs an installed font that covers it, such as Noto Sans CJK. If you spot something, please
> [open an issue](https://github.com/oxydizer/rediwm/issues) with your language,
> where you saw it, and what it should say. A screenshot helps.

When a report comes in:

* Fix texts about deleting files, passwords, permissions and power first.
* Look for the same term elsewhere in the catalog, and keep a message that
  names a button in step with that button's label.
* Check that the new text still fits its space.
* One corrected text is not a review: leave `X-RediWM-Reviewed` unset.

The UI catalog needs no installed glibc locale. Dates, sorting and other apps
may need one: enable the suggested `xx_XX.UTF-8` locale in the distribution's
locale settings. RediWM does not edit system locale files or run privileged
locale-generation commands.

## Workflow

1. Run `zig build i18n-extract` after changing user-facing source strings.
2. Translate `po/<tag>.po` with a PO editor. Preserve `msgctxt`, English
   `msgid`, named `{placeholders}`, strftime directives in the `date` context,
   and desktop-entry keyword semicolons. Put draft translations behind `fuzzy`.
3. Run `zig build i18n-check` and `zig build i18n-lint`. The checker rejects
   stale IDs, placeholder mismatches, malformed plurals and French U+202F.
   Use U+00A0, the no-break space supported by the bundled font, in French.
4. Build with `zig build`. Select `[region] language = "<tag>"` in a scratch
   configuration. For draft review, remove `fuzzy` in a separate local review
   copy; do not silently publish that copy as reviewed.
5. Run `python3 scripts/i18n-screens.py <tag> --out /tmp/rediwm-<tag>-review`.
   It starts an isolated headless session, captures the shell, Settings and
   apps, and writes a review report of text wider than its widget. Inspect
   ellipsized labels, long unbroken words and dialogs at normal and fractional
   scale. Run the same walk for `qps` after UI changes.
   `python3 scripts/i18n-cutoffs.py <tag>` does this in a private copy with the
   drafts switched on, and marks each translation that was cut with "…" on its
   screenshot. It does not see overlapping text or text clipped without "…".
6. Review lock, greeter and authentication screens through the existing
   isolated lock/polkit fixtures and a test login. Production policy deliberately
   denies pixel-reading IPC while locked; the screenshot walk does not bypass
   it. Security buttons need a second review for meaning and action.
7. Build Debug and ReleaseSafe, run `zig build test`, `python3 tests/i18n.py`,
   and affected integration suites. Submit the PO and review record in a PR.

New catalogs may supply `X-RediWM-Native-Name`, `X-RediWM-Locale` and
`X-RediWM-Reviewed` headers. The build discovers `.po` files automatically.
A new plural family needs a rule in `src/i18n/mod.zig` and the matching compiler
validation in `tools/i18n.zig`; add examples to the tests. Review metadata is
not evidence by itself: link the actual review in this document.

## Source conventions

Use `i18n.tr("Cancel")`, `trc("menu", "Open")` or
`trn("{n} item", "{n} items", n)`. `i18n.fmt`/`allocPrint` substitute named
arguments and allow reordering. Preformat numbers when precision or units need
special handling. `fmtZ` and `trZ` serve APIs requiring a trailing NUL.
`i18n.msg("Label")` stores a prehashed message in a static descriptor;
`.get()` resolves it when building UI. Never retain a slice to a local array
of runtime translations in a widget tree.

Widget names, IPC/config keys, filesystem names, commands, MIME values,
logs and external messages are not translated. Add `// i18n:` comments above
ambiguous UI messages; they are copied to the template. `po/lint-files` lists
files checked for untranslated UI literals; `// i18n: raw` documents an
intentional exception. Broaden that list with each reviewed conversion.

Catalog lookup never reads files, changes the process locale, allocates,
hashes a source string at runtime, or starts a timer. Language reload rebuilds
shell UI; app clients resolve the launch environment and change on relaunch.
Root helpers keep returning codes, with wording owned by the unprivileged UI.

## Working glossary

These terms are a starting point for reviewers. Keep RediWM and protocol/
product names intact; translate app names as ordinary words. Prefer a short,
clear label over a literal English construction.

| English | es | pt_BR | de | fr | ru | zh_CN |
| --- | --- | --- | --- | --- | --- | --- |
| Window | Ventana | Janela | Fenster | Fenêtre | Окно | 窗口 |
| Workspace | Espacio de trabajo | Área de trabalho | Arbeitsfläche | Espace de travail | Рабочее пространство | 工作区 |
| Desktop | Escritorio | Área de trabalho | Schreibtisch | Bureau | Рабочий стол | 桌面 |
| Dock | Dock | Dock | Dock | Dock | Док | 程序坞 |
| Taskbar | Barra de tareas | Barra de tarefas | Taskleiste | Barre des tâches | Панель задач | 任务栏 |
| Tile | Mosaico | Lado a lado | Kachel | Mosaïque | Плитка | 平铺 |
| Lock screen | Pantalla de bloqueo | Tela de bloqueio | Sperrbildschirm | Écran de verrouillage | Экран блокировки | 锁屏 |
| Control Center | Centro de control | Central de configurações | Kontrollzentrum | Centre de contrôle | Центр управления | 控制中心 |
| Settings | Configuración | Configurações | Einstellungen | Paramètres | Настройки | 设置 |
| Files | Archivos | Arquivos | Dateien | Fichiers | Файлы | 文件 |
| Images | Imágenes | Imagens | Bilder | Images | Изображения |  |
| Editor | Editor | Editor | Editor | Éditeur | Редактор |  |
| Calculator | Calculadora | Calculadora | Rechner | Calculatrice | Калькулятор | 计算器 |
| System Monitor | Monitor del sistema | Monitor do sistema | Systemmonitor | Moniteur système | Системный монитор | 系统监视器 |
| Transfers | Transferencias | Transferências | Übertragungen | Transferts | Передачи | 传输 |
| File | Archivo | Arquivo | Datei | Fichier | Файл | 文件 |
| Folder | Carpeta | Pasta | Ordner | Dossier | Папка | 文件夹 |
| Home | Carpeta personal | Pasta pessoal | Persönlicher Ordner | Dossier personnel | Домашняя папка | 家目录 |
| Trash | Papelera | Lixeira | Papierkorb | Corbeille | Корзина | 回收站 |
| Open | Abrir | Abrir | Öffnen | Ouvrir | Открыть | 打开 |
| Close | Cerrar | Fechar | Schließen | Fermer | Закрыть | 关闭 |
| Save | Guardar | Salvar | Speichern | Enregistrer | Сохранить | 保存 |
| Save As | Guardar como | Salvar como | Speichern unter | Enregistrer sous | Сохранить как | 另存为 |
| Cancel | Cancelar | Cancelar | Abbrechen | Annuler | Отмена | 取消 |
| Apply | Aplicar | Aplicar | Anwenden | Appliquer | Применить | 应用 |
| Delete | Eliminar | Excluir | Löschen | Supprimer | Удалить | 删除 |
| Remove | Quitar | Remover | Entfernen | Retirer | Убрать | 移除 |
| Discard | Descartar | Descartar | Verwerfen | Abandonner | Отбросить | 丢弃 |
| Rename | Cambiar nombre | Renomear | Umbenennen | Renommer | Переименовать | 重命名 |
| Copy | Copiar | Copiar | Kopieren | Copier | Копировать | 复制 |
| Cut | Cortar | Recortar | Ausschneiden | Couper | Вырезать | 剪切 |
| Paste | Pegar | Colar | Einfügen | Coller | Вставить | 粘贴 |
| Undo | Deshacer | Desfazer | Rückgängig | Annuler l’action | Отменить действие | 撤销 |
| Search | Buscar | Pesquisar | Suchen | Rechercher | Поиск | 搜索 |
| Filter | Filtrar | Filtrar | Filtern | Filtrer | Фильтр |  |
| Sort | Ordenar | Ordenar | Sortieren | Trier | Сортировка |  |
| Name | Nombre | Nome | Name | Nom | Имя | 名称 |
| Size | Tamaño | Tamanho | Größe | Taille | Размер | 大小 |
| Modified | Modificado | Modificado | Geändert | Modifié | Изменён | 修改时间 |
| Properties | Propiedades | Propriedades | Eigenschaften | Propriétés | Свойства | 属性 |
| Permissions | Permisos | Permissões | Berechtigungen | Permissions | Права доступа | 权限 |
| User | Usuario | Usuário | Benutzer | Utilisateur | Пользователь | 用户 |
| Password | Contraseña | Senha | Passwort | Mot de passe | Пароль | 密码 |
| Authenticate | Autenticar | Autenticar | Authentifizieren | S’authentifier | Подтвердить личность | 验证 |
| Lock | Bloquear | Bloquear | Sperren | Verrouiller | Заблокировать | 锁定 |
| Unlock | Desbloquear | Desbloquear | Entsperren | Déverrouiller | Разблокировать | 解锁 |
| Log Out | Cerrar sesión | Sair da sessão | Abmelden | Fermer la session | Выйти из системы | 注销 |
| Restart | Reiniciar | Reiniciar | Neustarten | Redémarrer | Перезагрузить | 重启 |
| Suspend | Suspender | Suspender | Bereitschaft | Mettre en veille | Приостановить | 睡眠 |
| Power Off | Apagar | Desligar | Ausschalten | Éteindre | Выключить | 关机 |
| Network | Red | Rede | Netzwerk | Réseau | Сеть | 网络 |
| Connect | Conectar | Conectar | Verbinden | Connecter | Подключить | 连接 |
| Disconnect | Desconectar | Desconectar | Trennen | Déconnecter | Отключить | 断开连接 |
| Display | Pantalla | Tela | Bildschirm | Écran | Экран | 显示器 |
| Sound | Sonido | Som | Klang | Son | Звук |  |
| Volume | Volumen | Volume | Lautstärke | Volume | Громкость | 音量 |
| Keyboard | Teclado | Teclado | Tastatur | Clavier | Клавиатура |  |
| Shortcut | Atajo de teclado | Atalho de teclado | Tastenkombination | Raccourci clavier | Сочетание клавиш |  |
| Language | Idioma | Idioma | Sprache | Langue | Язык | 语言 |
| Region | Región | Região | Region | Région | Регион | 地区 |
| Time zone | Zona horaria | Fuso horário | Zeitzone | Fuseau horaire | Часовой пояс | 时区 |
| Printer | Impresora | Impressora | Drucker | Imprimante | Принтер | 打印机 |
| Print | Imprimir | Imprimir | Drucken | Imprimer | Печать | 打印 |
| Queue | Cola | Fila | Warteschlange | File d’attente | Очередь | 队列 |
| Notifications | Notificaciones | Notificações | Benachrichtigungen | Notifications | Уведомления |  |

Integer plural examples: `es`/`de`: 1 versus 0/2; `pt_BR`/`fr`: 0/1 versus
2; `ru`: 1/21, 2/22, 5/11/12/25/111. Check each `trn` entry in all forms,
especially Russian few. French uses U+00A0 before `:;!?` and within guillemets.
