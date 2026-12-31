# Rus.Library — для разработчиков

Этот файл — про сборку, архитектуру и тесты. Если вы просто хотите поставить приложение на читалку — смотрите [README.md](README.md).

## Как устроено приложение

Приложение состоит из двух слоёв:

**C-хост (`host/`)** — небольшой бинарь для PocketBook, который запускается прошивкой и исполняет весь интерфейс:

- `main.c` — цикл событий InkView, рисование, декодирование картинок через декодеры прошивки (`LoadImageToFormat`/`LoadJPEG`/`LoadPNGStretch`); webp сюда не попадает — прошивка его не берёт, для него отдельный путь;
- `webp_conv.c` — декод WebP вендоренной libwebp (только декод, вендорится статически, как SQLite — `make webp` / шаг CI). Два выхода:
  - **карточки**: `draw_image_data` для webp-данных вызывает `webp_decode_bitmap(data, len, w, h)` — декод СРАЗУ в 8-битный серый битмап в размер ячейки (`use_scaling`, полный RGBA-буфер не выделяется: обложка 1540x2200 обходится ~30 КБ вместо ~13 МБ), прозрачность — композит на белый, временный файл не нужен. Память под битмап — прошивочный `NewBitmapWithFormat` (dlsym), fallback — ручная сборка `ibitmap`;
  - **FB2**: `host.webp_to_png(data, max_dim)` — PNG (RGBA, без потерь). Deflate — `compress2` через dlsym, если в процессе есть zlib; иначе stored-блоки (несжатый, но валидный PNG). CRC32/Adler32 считаются сами, зависимости от libz нет;
  - Lua-слой проверяет наличие `host.webp_to_png` перед webp-ветками (ATCovers, yb_covers, ATImageConv): Lua можно обновить без пересборки бинаря — старое поведение сохранится.
- `host.text_width(text)` — ширина строки ТЕКУЩИМ шрифтом (inkview `StringWidth`); точная мера для вёрстки карточек: `koshim/menu.lua` имитирует ею перенос названия по словам (как у `DrawTextRect`). Lua-слой работает и без биндинга — по средней ширине глифа (0.62 высоты строки; старые 0.58 ошибались на названиях КАПСОМ — буква капса до 0.73 высоты).
- `http.c` — вся сеть на libcurl (статическая, с mbedTLS и zlib);
- `pbdb.c` — доступ к системной базе PocketBook (SQLite, `explorer-3.db`) для двустороннего моста прогресса чтения;
- `crashlog.c` — общий журнал приложения;
- иконка задачи встроена в бинарь (`icon_bitmap.h`) — арт «раскрытая книга»; файл и встроенный fallback генерируются одним скриптом `scripts/make_icon_header.py` (строки текста на арте ложатся по наклону страниц геометрически — интерполяция кантов; скрипт умеет брать арт и из готового PNG, как первая версия из favicon.png Author.Today).

**Lua-код (`lua/`)** — всё остальное: интерфейс, модули библиотек, синхронизация.

- `app.lua` — загрузчик: читает реестр модулей, расставляет пути `package.path`, строит корневое меню;
- `settings.lua` — реестр модулей (единственное место, где они перечислены);
- `framework/ui.lua` — рисование и события inkview, шрифты;
- `framework/pb_progress.lua` — мост прогресса чтения с системной базой PocketBook (позиция устройство ↔ сервер, правила арбитража — в [SYNC_SPEC.md](SYNC_SPEC.md));
- `framework/bookshelf.lua` — общая полка «Скачанные книги»: хранение, провайдеры модулей (`update`/`delete`/`discover`/`source`), авторегистрация книг, уже имеющихся у модулей (`discover_all`, `scan_folder`);
- `framework/desktopreg.lua` — саморегистрация на рабочем столе: при старте (хук EVT_INIT в `app.lua`) дописывает в `<накопитель>/system/config/desktop/view.json` запись `U_RusLibrary` (имя «Rus.Library», иконка `applications/ruslibrary/icon.bmp`) и ярлык в первую группу; тихая и идемпотентная — при верной записи файл не переписывается, перед первой правкой создаётся `view.json.backup-ruslibrary`, после записи файл перечитывается (verify), битый JSON не трогается. Имя/иконка на десктопе появляются после перезапуска прошивки — десктоп читает конфиг только при старте;
- `framework/koshim/` — UI-слой KOReader, приспособленный к inkview-хосту (Menu, UIManager, диалоги, NetworkMgr). Сеть включается только здесь: модули вызывают `NetworkMgr:runWhenConnected`;
- `framework/shim/` — заменители KOReader-модулей, которых в standalone-приложении нет (datastorage, DocSettings и т.д.);
- `modules/<имя>/` — модули: Author.Today, Яндекс Книги, ЛитРес, WB Книги.

Каждый модуль — папка со стартовым файлом `main.lua`, который возвращает дескриптор:

```lua
return {
    name  = "my_module",          -- совпадает с записью в settings.lua
    title = "Мой модуль",         -- пункт корневого меню
    init  = function() end,       -- необязательно: при старте приложения
    show  = function() end,       -- открытие из корневого меню
}
```

Новый модуль = папка с `main.lua` и одна строка в `modules` в `lua/settings.lua`. Остальной код приложения при этом не меняется.

Справочник по API книжных сервисов (хосты, авторизация, грабли, что где
реализовано) — [BOOK_SERVICES_API.md](BOOK_SERVICES_API.md). Там же —
происхождение знаний: комплект исследования «Book services API»
(2026-12-20) и карта сообщества and-vin/yandex-books-bookmate-api.

## Сборка

### Через CI (основной путь)

Сборка идёт вручную: вкладка **Actions → «PocketBook build (manual)» → Run workflow**.

- `target` — `universal` (по умолчанию) собирает ОБА payload за один прогон (матрица softfp + hardfloat) и пакует ОДИН ZIP, который ставится на любую читалку; `softfp` или `hardfloat` — только выбранное ABI (отладка). Цели несовместимы: приложение динамически линкуется с `libinkview.so` прошивки, у softfp- и hardfloat-библиотек разный float-ABI — поэтому payload'ов два, а не один общий бинарь.
- Универсальный пакет устроен как у YBX («один app — два payload»): `applications/ruslibrary.app` — shell-лаунчер `host/pbapp.sh`, который пробным запуском с `--abi-probe` (ответ «abi-ok», добавлен в `main.c` до `InkViewMain`) выбирает между `applications/ruslibrary/ruslibrary-softfp` и `ruslibrary-hardfloat`; бинарь чужого ABI падает ещё на загрузке библиотек, до `main()`. (Вход `system/bin/ruslibrary.app` из ZIP убран: на прошивке 6.x это лишний дубль в меню приложений — плитка десктопа из `view.json` и меню «Приложения» используют один и тот же `applications/ruslibrary.app`. Для прошивок БЕЗ плиточного десктопа (нет `view.json`) вход создаёт сам `desktopreg` при первом запуске — тот же скрипт, что возил v14; при подтверждённом десктопе (в конфиге есть `PB_*` прошивки) наш файл удаляется, чужой — не трогается.) Каталог Lua (`exec_dir`) в `main.c` берётся первым существующим из `<dirname>/<base>` и `dirname(/proc/self/exe)` — раскладка payload'ов внутри каталога приложения обрабатывается автоматически. Для справки: KOReader делает иначе — два отдельных ZIP под каждое ABI (jobs `pocketbook`/`pocketbookhf`).
- `release` — по умолчанию выключен: ZIP остаётся **артефактом прогона** (Actions → запуск → Assets) — скачайте, попробуйте на устройстве; для релиза запустите прогон ещё раз из `main` с включённым чекбоксом. Включённый: после обязательного **smoke-гейта** (Lua-тесты в том же прогоне обязаны дать «Итого: N ok, 0 fail»; упали — run красный, релиза нет, артефакт остаётся для отладки) создаётся **Release** с тегом `v<дата>-r<номер>`: ZIP + `checksums.sha256`, в описании — commit, строка «Итого» smoke и пометка, что ZIP релиза и артефакт — один и тот же файл. Релиз разрешён только из `main` и только для `target=universal` (шаг «Release preflight» отказывает раньше упаковки) — в релиз попадает проверенная рабочая копия, а не тестовая сборка.
- Результат — ZIP: всегда артефакт на странице прогона; Release — только при включённом `release` (см. выше; до v16 каждый прогон безусловно публиковал rolling-релиз `continuous_N`).

Внутри workflow: docker-образ `koreader/kopb`, тулчейны koxtoolchain, LuaJIT 2.1 (тот же коммит, что пиннит koreader-base), заголовок и стаб inkview из `koreader/pocketbook-inkview` (SDK 6.12, каталог `612`), статические zlib 1.3.1 + mbedTLS 3.5.2 + curl 8.6.0 и SQLite-амальгамация. Подробности и история фиксов — в шапке `.github/workflows/pocketbook-build.yml`.

### Локально

```sh
make luajit  PBSDK=<путь к SDK-B288>   # LuaJIT 2.1 для ARM (клон + кросс-сборка)
make sqlite                            # SQLite-амальгамация (скачивает)
make webp                              # libwebp 1.5.0, только декод (скачивает)
PBSDK=<путь к SDK-B288> make pb        # кросс-компиляция C-хоста
PBSDK=<путь к SDK-B288> make package   # ruslibrary.zip
```

- Компилятор — `arm-obreey-linux-gnueabi-gcc` из PocketBook SDK (B288). Docker-образ с готовым SDK есть у форка pocketbook-coolreader — SDK можно не ставить вовсе.
- curl линкуется статически: готовый под PocketBook curl вендорится форком pocketbook-coolreader (в его репозитории это `tools/docker/inputs.json`), положите его в `CURL_DIR` (`include/` + `lib/libcurl.a`).
- `make package` собирает `applications/ruslibrary/` (бинарь + весь `lua/`, включая поставляемые шрифты, иконки `icon.bmp`/`icon_focused.bmp` для десктопа) и лаунчер `applications/ruslibrary.app`; ZIP распаковывается в корень `/mnt/ext1`.
- `ca-cert.pem` — CA-бандл Mozilla, вендорен в корне репозитория (источник `curl.se/ca/cacert.pem`; проверен живыми TLS-handshake к author.today и литрес). Пакуется рядом с приложением (его ищет `host/http.c` через `CURLOPT_CAINFO`); обновлять раз в полгода-год. Без него HTTPS работает в MVP-режиме — без проверки цепочки.
- `assets/icon.bmp` — иконка задачи 128×128, 8-бит градации серого, арт «раскрытая книга» — общий источник с встроенным fallback `host/icon_bitmap.h` (`scripts/make_icon_header.py`). CI и `make package` кладут её в пакет рядом с бинарем; `main.c` грузит на EVT_INIT через `LoadBitmap()`.
- `assets/icon_focused.bmp` — та же картинка с инвертированной тональностью: «нажатое» состояние плитки рабочего стола (`view.json`: `focused_icon`; без него прошивка при тапе рисует дефолтную иконку из темы). Стиль — как в паре `koreader.bmp`/`koreader_f.bmp` у KOReader.
- Проверка синтаксиса C на ПК без SDK: `make desktop-check LUAJIT_INC=<src LuaJIT> CURL_INC=<include curl> [SQLITE_DIR=<амальгамация>]`.
- SQLite для `host/pbdb.c` собирается с `SQLITE_DEFS` (Makefile) — обязательно `-DSQLITE_ENABLE_FTS5`: база прошивки содержит FTS5-таблицу `search` с триггерами на INSERT/DELETE `books_impl` (см. «Тесты», `tests/pbdb_real_test.lua`). Workflow собирает sqlite3.c с тем же define.

### Концы строк — только LF

В корне репозитория лежит `.gitattributes`: все текстовые файлы — LF на любой платформе (включая чекаут на Windows с `core.autocrlf=true` — явное правило сильнее autocrlf), бинарники (иконки, шрифт, картинки, ZIP) не нормализуются никогда. Причина: устройство — Linux, шелл-лаунчер и конфиги прошивки (`view.json`) читаются построчно, CR их ломает (прогон 2026-12-23). Страховка на случай чужого CR всё равно есть: `desktopreg` пишет `view.json` только LF, а экранирование строк уводит `\r` из значений в «\r»-последовательность.

## Тесты

- **Смоук** (на ПК, LuaJIT): `luajit tests/smoke_test.lua` — проверки клиента Author.Today, мостов к C-хосту, тулбара и карточек, клиентов Яндекс Книг (REST v5 + мобильные витрины), ЛитРес и WB Книг (включая ридер-контур: публикация → EPUB офлайн-моком);
- **OPDS E2E** (на ПК, LuaJIT): `luajit tests/opds_e2e_test.lua` — Lua-модуль против виртуального OPDS-сервера (`tests/opds_test_server.py`): один корпус книг в OPDS 1.2 (Atom) и OPDS 2.0 (JSON) — навигация, пагинация, поиск, обложки, indirectAcquisition, скачивание и краевые случаи; сервер тест поднимает сам (нужны python3 и curl);
- **E2E обложек**: `luajit tests/at_covers_e2e.lua` — сквозная проверка на настоящих байтах обложки (`fixtures/at_cover_real.jpeg`);
- **webp-поддержка Lua-слоя**: `luajit tests/webp_support_test.lua` — гейт `host.webp_to_png` (новый бинарь/старый), конвертация для FB2, приём webp-обложек карточками (`fixtures/tiny_real.webp`). Сам декод libwebp проверяется настольным прогоном C-части (обе ветки deflate — zlib и stored — сверены с PIL пиксель-в-пиксель);
- `make desktop-check` — синтаксис C-хоста (включая `webp_conv.c`; без скачанной libwebp компилируется через `__has_include` с ручными объявлениями API).
- Внутри smoke: регрессии по журналам устройства — «затухающая доля» прогресса после довоза глав (`pb Q1–Q6`: пересчёт один раз на сборку, `opentime` записи сохраняется, при свежем сервере ничего не уходит на сервер), отказы системной базы (`pb R`: INSERT отклонён → позиция ждёт следующего синка, текст SQLite в журнале; COMMIT отклонён → транзакция закрыта ROLLBACK), единообразная строка статуса в «Скачанных книгах» AT (`downloaded:`), авторегистрация книг модулей на общей полке (`discover:`), единое расширение кеша и миграция старого кеша (`cache:`, включая страж по исходникам); регрессии на «глобальные вместо локальных» — `author works:` («Загрузить ещё»), `list sort:` (сортировка списков ЛитРес и Яндекс Книг), `wb: скачивание из карточки`.
- **Свойственные тесты** (на ПК, LuaJIT): `luajit tests/property_test.lua` — инварианты чистых функций на случайных входах (детерминированный ГПСЧ): доля прогресса ↔ глава «туда-обратно», JSON encode → decode, строгий разбор JSON, UTF-8, даты ISO, имена файлов, CRC32 против zlib и побитовой реализации, сущности XML.
- **Покрытие строк** (на ПК, LuaJIT): `luajit tools/coverage.lua [--all]` — какие строки `lua/` хоть раз выполняются тестами (отчёт `tools/coverage-report.txt` со списками непокрытых интервалов). Меню-экраны без мока устройства покрыты слабо — это карта слепых зон, а не цель «100%».
- **Мутационное тестирование** (на ПК, LuaJIT): `luajit tools/mutation.lua --count`, затем `--shard 0/2` и `--shard 1/2` параллельно и `--summarize` — какую долю типовых дефектов (перепутанное сравнение, `and`/`or`, арифметика, константы) ловят тесты; выжившие мутанты в `tools/mutation-report.txt` разбираются вручную (эквивалентный или слепая зона). Тесты выполняются на копии репозитория в `/tmp`, рабочая копия не трогается.
- **Против реальной базы устройства** (на ПК): `tests/pbdb_real_test.lua` под драйвером `tests/pbdb_host_test.c` — настоящий `host/pbdb.c` (биндинг параметров, чтение колонок) и SQLite, собранная с теми же define'ами, что для устройства, на **копии** `explorer-3.db` (`PB_DB=<путь>`; в репозитории её нет — личные данные). Проверяет схему и триггеры прошивки: прописку новой книги, позицию, чистку и все реальные названия/авторы через INSERT. Сборка: `make pbdb-host-test LUAJIT_INC=<src LuaJIT> SQLITE_DIR=<амальгамация>`, запуск: `PB_DB=… build/pbdb-host-test tests/pbdb_real_test.lua`. Находка этого теста: база прошивки держит полнотекстовый индекс в FTS5-таблице `search`, и триггеры на INSERT/DELETE `books_impl` пишут в неё — SQLite хоста **обязана** быть собрана с `-DSQLITE_ENABLE_FTS5` (`SQLITE_DEFS` в Makefile и шаг сборки в workflow; без него прописка и чистка книг на устройстве падают «no such module: fts5», а на ПК это не видно — страж в smoke-тесте).
- **Статический анализ**: `luacheck lua/ tests/ tools/` (отдельная утилита LuaRocks) — главный класс находок: обращение к неопределённой переменной и запись в глобальную. В Lua локальная переменная видна только **после** своего объявления, поэтому замыкание, объявленный раньше (или внутри инициализатора `local t = { f = function() … t … end }`), молча попадает на глобальную `nil` — перед использованием объявляйте через forward-declaration (`local render` … `render = function`) или переносите помощник выше.

## Обновление Lua-кода на устройстве без пересборки

Lua-код не требует пересборки: скопируйте содержимое папки `lua` репозитория в `/mnt/ext1/applications/ruslibrary/lua/` — C-хост ищет код и рядом с бинарем, и в `lua/`.

## Каталоги на устройстве

- Приложение: `/mnt/ext1/applications/ruslibrary` (макросы `AT_APP_DIR`, `AT_DEFAULT_DATA_DIR` — в Makefile и workflow).
- Данные: `/mnt/ext1/ruslibrary` — книги, кеш, настройки, журнал `ruslibrary.log` (обрезается при превышении 1 МБ). Перекрывается переменной окружения `AT_DATA_DIR`.
- Старые каталоги прежних имён (`/mnt/ext1/atsync`, `/mnt/ext1/author_today_sync`) не удаляются автоматически: содержимое живой папки переносится в `/mnt/ext1/ruslibrary` один раз вручную.

Файлы данных (см. также таблицу в README):

| Файл | Что это |
|---|---|
| `<data>/author.today/` | скачанные FB2 (по умолчанию; меняется настройкой `download_folder`) |
| `<data>/cache/author_today/{id}/{chapter}.rlcache` | кеш глав. Единое расширение кеша — `ATUtils.CACHE_EXT` (`.rlcache`): имя кеша не должно быть похоже на html, иначе сканер книг PocketBook принимает его за книгу. Старые имена (`{id}.html`, `{id}.html.cache`) переименовываются при старте модуля и при синхронизации книги. Страж в smoke-тесте не позволяет вернуть html-подобные имена в код `lua/` |
| `<data>/settings/downloads.lua` | общая полка «Скачанные книги» (ключ `downloads`); при открытии полки книги, уже имеющиеся у модулей, регистрируются автоматически (`Bookshelf.discover_all`) |
| `<data>/yandex_books/` | скачанные EPUB (настройка `download_folder` в `settings/yandex_books.lua`) |
| `<data>/*.txt`, `<data>/*.json` (любое имя) | выгрузки кук: единое окно показывает их списком (cookieimport, свежие сверху); у AT самая свежая подходит при старте — импорт в vault и удаление файла (`main.lua` try_import_cookies) |
| `<data>/yandex_books_cookies.txt` | вход Яндекс Книг |
| `<data>/litres_cookies.txt` | вход ЛитРес по cookie-файлу (или логин/пароль → sid в settings) |
| `<data>/litres/` | скачанные файлы ЛитРес |
| `<data>/settings/cookies_vault.db` | шифрованное хранилище кук ВСЕХ сервисов (sqlite + AES-256, см. «Cookievault») |
| `<data>/settings/vault.key` | ключ хранилища (32 байта, /dev/urandom) |
| `<data>/settings/author_today.lua` | настройки модуля AT и шрифт (`font_name`, `font_size`) |
| `<data>/settings/yandex_books.lua` | `cookies_path`, `download_folder`, `last_book`, `request_delay` |
| `<data>/settings/litres.lua` | `sid`, `download_folder` |
| `<data>/settings/wb_books.lua` | `cookies_path`, `user_agent` |
| `<data>/ruslibrary.log` | общий журнал (C + Lua) |

## Структура репозитория

```
host/                     C-хост: main.c, http.c, pbdb.c, crashlog.c
lua/                      app.lua, settings.lua, framework/, modules/
pocketbook_sync2sided.koplugin   плагин двустороннего синка прогресса для KOReader
tests/                    smoke_test.lua, opds_e2e_test.lua + opds_test_server.py (виртуальный OPDS), at_covers_e2e.lua, fixtures/
tools/                    вспомогательные скрипты
SYNC_SPEC.md              спецификация синхронизации прогресса чтения
BOOK_SERVICES_API.md      справочник API Яндекс Книг / ЛитРес / WB Книг
```

## Cookievault: шифрованное хранилище кук (0016)

Все импортируемые куки (AT, Яндекс Книги, ЛитРес, WB Книги) живут в одном
sqlite-файле `{settings}/cookies_vault.db`; исходные cookies.txt после
импорта удаляются — открытым текстом на накопителе ничего не остаётся.

- **Крипто** — `framework/aes_cipher.lua`: прямой шифр AES-256-CBC + PKCS7
  (чистый Lua, математика зеркальна проверенному `yb_aes.lua`). Ключ —
  32 байта из `/dev/urandom`, файл `{settings}/vault.key`. Значение каждой
  кукис шифруется со своим случайным IV; в базе лежат HEX-строки: биндинг
  `host.db_*` текстовый (`column_text` + `pushstring` резал бы бинарные
  значения по `\0`). Имена/домены кук не секрет и не шифруются.
- **Хранилище** — `framework/cookievault.lua`: `import_text` / `export_text`
  (Netscape-формат, совместим со всеми клиентами), `services()`, `remove()`,
  `migrate_file()` (импорт + ОБЯЗАТЕЛЬНОЕ удаление исходника). Схема:
  `cookies(service, name, domain, path, expiry, secure, iv_hex, value_hex,
  updated_at, PK(service, name, domain))`. Открывается через `host.db_open`:
  пустой файл SQLite считается новой базой, CREATE идёт при первом открытии.
- **Ограничение честности**: ключ лежит рядом с базой (на FAT прав нет,
  keychain в прошивке тоже). Это шифрование при хранении и защита от
  копирования одного файла, а не от владельца устройства.
- **Единое окно** — `framework/cookieimport.lua`: выбор сервиса → путь к
  выгрузке → проверка (парсинг, домены, обязательные куки: AT —
  `LoginCookie`, ЛитРес — `SID`, WB — `x_wbaas_token`) → ConfirmBox →
  импорт + удаление файла. Открывается из корневого меню
  («Cookies — вход по сайтам…») и из меню модулей (`show{service=...}`).
- **Клиенты**: YB/WB/ЛитРес берут `cookies_text` из vault (фолбэк — старый
  файл/настройки, если `host.db_*` недоступен); AT — jar через
  `AuthorTodayClient:_loadCookies/_persistCookies` (формат jar прежний,
  разовый перенос из настроек при старте). Миграция старых plain-файлов —
  `Vault.migrate_file` при открытии модуля.
- **Тесты**: секция 18 `tests/smoke_test.lua` — вектор openssl (зафиксирован
  байт-в-байт), round-trip через `yb_aes`, импорт/экспорт/удаление файла,
  «в базе нет открытого текста», миграция AT из настроек, реестр сервисов;
  мок `host.db_*` для vault — диспетчер по фиксированным SQL-строкам
  (см. блок «vault-мок» в smoke_test.lua). Оглавление EPUB: `yb_opf.sanitize_ncx`
  чистит fixtoc-заглушки серверного NCX (фикстура `tests/fixtures/yandex/fixtoc.ncx`
  — реальный toc.ncx книги с картинками-титулами).

## Заметки о совместимости

- LuaJIT — ванильный, без патчей KOReader; Lua-код совместим с LuaJIT 5.1.
- `RTLD_DEFAULT` в тулчейне PocketBook (glibc 2.9) объявлен только под
  `__USE_GNU`: в КАЖДОМ host/*.c, где используется `dlsym`, `#define
  _GNU_SOURCE` должен стоять ДО первого системного include (main.c,
  pbdb.c, webp_conv.c). Настольная glibc 2.34+ декларирует его всегда —
  `make desktop-check` этот пропуск НЕ ловит (0017: webp_conv.c упал в CI
  на ARM именно поэтому).
- Заголовок SDK 6.12: используйте только функции, доступные в целевой прошивке. При проблемах на старых устройствах смените `INKVIEW_VER` на 610/611 (каталоги есть в pocketbook-inkview).
- Сборки softfp и hardfloat взаимно несовместимы (см. «Сборка»): один бинарь на оба ABI сделать нельзя, поэтому universal-пакет несёт ДВА payload (`ruslibrary-softfp`, `ruslibrary-hardfloat`) и лаунчер `host/pbapp.sh`, выбирающий нужный пробным запуском `--abi-probe`.
