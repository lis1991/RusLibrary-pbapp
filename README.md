# Author.Today Sync — автономное приложение для PocketBook

Автономная сборка плагина [author_today.koplugin](https://github.com/lis1991/author_today.koplugin)
(KOReader) в виде отдельного приложения PocketBook: **нативный inkview-хост
(C) со встроенной LuaJIT VM**, внутри — Lua-модули плагина **без изменений**.

Формула: `LuaJIT VM + inkview + тот же Lua-код плагина` — то, что в прошлом
сравнении называлось «уровень 2 (гибрид)».

---

## Архитектура

```
PocketBook прошивка
└── applications/author_today_sync/
    ├── author_today_sync        ← C-хост (inkview + LuaJIT), ~70 КБ
    ├── ca-cert.pem              ← CA-бандл для curl (если положить)
    └── lua/
        ├── app.lua              ← загрузчик: шимы → koshim → main.lua (~130 строк)
        ├── ui.lua               ← примитивы рисования поверх host.* (новое)
        ├── shim/preload.lua     ← заменяет KOReader-модули (новое)
        │     ssl.https   → host.http_request (curl в C)
        │     ltn12       → минимальный ltn12 (sink.table → (sink, table))
        │     socketutil  → таймауты (уходят в curl через шим)
        │     ffi/util    → sleep через host.sleep + template
        │     luasettings → файловые настройки ("return {...}", формат KOReader)
        │     datastorage → каталоги данных приложения
        │     libs/libkoreader-lfs → host.fs_* (dir/attributes/mkdir/rmdir)
        ├── koshim/              ← UI-слой KOReader поверх host.* (новое, 0007):
        │     UIManager (стек виджетов), Menu (пагинация), InfoMessage,
        │     ConfirmBox, InputDialog (клавиатура — системная OpenKeyboard), Trapper
        │     (корутины), NetworkMgr, Dispatcher, gettext, device,
        │     readerui (книгу открывает системная читалка: host.open_book
        │     = inkview OpenBook, dlsym с откатом — как iv_sleep)
        │
        └── 9 модулей плагина — БЕЗ ИЗМЕНЕНИЙ (копии, sha256 совпадают):
              main.lua, ATUtils.lua, ATHTMLParser.lua, ATWebParse.lua,
              HTML2FB2Lib.lua, AuthorTodayFB2.lua, AuthorTodayStorage.lua,
              AuthorTodayClient.lua, ATImageConv.lua
```

События: `main.c` получает колбэк inkview (`EVT_INIT/SHOW/HIDE/KEYPRESS/
POINTERDOWN/NET_CONNECTED/EXIT`) и передаёт в Lua `app.on_event(type, par1,
par2)`. Lua рисует через биндинги `host.*` (экран/шрифты/обновление e-ink)
и синхронизирует по сети через `host.http_request` (curl, статически).

C-API inkview ограничен функциями, сверенными с официальным заголовком
`pocketbook/SDK_6.3.0` (ветка 6.5, SDK-B288) — `InkViewMain`, `CloseApp`,
`ScreenWidth/Height`, `ClearScreen`, `FillArea`, `InvertArea`, `OpenFont/
CloseFont/SetFont`, `DrawTextRect`, `TextRectHeight`, `FullUpdate/
PartialUpdate/FullUpdateHQ`, `WaitForUpdateComplete`, `ShowHourglass/
HideHourglass`, `NetConnect/NetDisconnect/QueryNetwork` — и подмножеством,
которое использует KOReader (`koreader-base/ffi-cdecl/inkview_decl.c`).
Ни одного «выдуманного» вызова.

`main.c` ожидает контракт `typedef int (*iv_handler)(int, int, int)` —
как в SDK 6.x. Для multi-touch устройств новее 6.10 KOReader читает координаты
через `GetTouchInfoI()` — v1 работает по одиночным тапам (`par1/par2` = x/y),
расширение при необходимости делается по образцу `koreader-base/ffi/input_pocketbook.lua`.

## Синхронизация прогресса чтения (explorer-3.db)

С патча pb-progress приложение двусторонне синхронизирует позицию чтения
скачанных книг с системной базой PocketBook
`/mnt/ext1/system/explorer-3/explorer-3.db` (таблица `books_settings`) —
той же, куда пишет системная читалка и KOReader
(комплектный плагин для KOReader описан в следующем разделе). Контракт обмена — SYNC_SPEC.md: позиция переносится как
ДОЛЯ книги `cpage/npage` (пагинации рендеров не совпадают), штамп свежести —
`opentime`.

Цикл:

```
сервер AT ──► приложение (syncBook) ──► books_settings ──► системная читалка / KOReader
системная читалка / KOReader ──► books_settings ──► приложение (syncBook) ──► сервер AT
```

- **Устройство новее сервера** — позиция из базы уходит на сервер
  (POST `/v1/reader/update-progress`, глава/проценты — через
  `ATUtils.chapterForProgress`, та же формула textLength, что у WorkProgress
  на сервере); полка «Читаю»/«Прочитано» — по тем же правилам, что в
  `syncReadingStatus` плагина (полка не откатывается, «Прочитано» — только
  завершённым книгам).
- **Сервер новее устройства** — серверная позиция записывается в базу
  (UPDATE + INSERT, не REPLACE), `opentime` = серверный штамп: системная
  читалка откроет книгу с места сервера.
- Арбитраж — «самый свежий» (допуск ±60 с, дельта ≥ 0.5%, как в плагине);
  эхо-циклы исключены. `cpage = 0` («позиции нет») не принимается и не пишется.
- Выключатель — настройка `pb_sync_progress` (по умолчанию включено).

Технически: `host/pbdb.c` — биндинг SQLite3 для LuaJIT (`host.db_open/
db_query/db_exec/db_close/current_profile`, параметры биндятся, busy_timeout
2000 мс); SQLite 3.50.4 (амальгамация, PUBLIC DOMAIN) линкуется статически.
Lua-слой — `lua/pb_progress.lua`; вызывается обёрткой `syncReadingStatus`
в `app.lua` (main.lua плагина остаётся байт-в-байт копией).

Ограничения: если книга открыта в читалке в момент синка AT, читалка
перезапишет нашу запись при закрытии — синк до открытия или после закрытия;
доля страниц ≈ доля текста приближённо (±1–2 страницы).

## KOReader: синхронизация прогресса (комплектный плагин)

Таблица `books_settings` общая: её читают и пишут системная читалка,
автономное приложение и KOReader. Если вы читаете скачанные книги в
KOReader и хотите, чтобы позиция чтения не расходилась с остальными,
воспользуйтесь входящим в репозиторий плагином
[pocketbook_sync2sided.koplugin](https://github.com/lis1991/author-today-pbapp/tree/main/pocketbook_sync2sided.koplugin).

Установка: скопируйте папку `pocketbook_sync2sided.koplugin` в каталог
плагинов KOReader (обычно `/mnt/ext1/.adds/koreader/plugins/`) и
перезапустите KOReader. Плагин — доработанная версия штатного
`pocketbooktools`: если тот уже установлен, оставьте что-то одно.

Как работает:

- KOReader записывает позицию в `books_settings` при закрытии книги,
  выходе и уходе в сон — так же, как системная читалка.
- При открытии книги плагин забирает из базы позицию, если её штамп
  свежее последней записи KOReader — например, базу обновило это
  приложение, подтянув прогресс с сервера Author.Today, либо системная
  читалка. Переносится доля книги (`cpage/npage`): страницы разных
  рендеров не совпадают.
- Импорт из базы отключается в меню плагина: `PocketBook Tools →
  Import progress from PocketBook Library` (запись в базу при этом
  остаётся включённой).
- Книга должна числиться в библиотеке PocketBook (быть в
  `explorer-3.db`) — иначе плагину не с чем сопоставить файл.
- Дополнительно: действие «Show book summary» по окончании книги,
  удаление прочитанной книги из выбранной коллекции, стиль PocketBook
  для диалогов.

## Обновление e-ink экрана

Каждый переход экрана не «мигает»: 19 экранов подряд обновляются
частично (`PartialUpdate` — быстро, без вспышки), а каждый 20-й —
полностью (`FullUpdate`), снимая накопленные фантомные следы. Логика —
в `lua/koshim/refresh.lua`; полный обнов также форсируется при
EVT_SHOW (старт приложения, возврат из сна, системной читалки или
клавиатуры), после него счётчик начинается заново. Полоса прогресса
HTTP счётчик не двигает — она перерисовывает одну и ту же полосу.

## Что проверено (без устройства и SDK)

| Проверка | Результат |
|---|---|
| Родной тест-сьют плагина (`tests/run_tests.lua` репозитория плагина) на LuaJIT 2.1 | **401 passed, 0 failed** |
| Модули в `lua/` байт-в-байт с плагином (sha256) | 8/8 SAME (pb_progress.lua — новый, отдельный) |
| Smoke-тест проекта: шимы, контракт `ssl.https` (1, status, headers), cookies, ручные 301/302, файловые настройки, импорт cookie-jar, веб-библиотека по фикстурам, расшифровка главы == эталону, сборка FB2, запись файла, `app.lua` EVT_INIT/EVT_SHOW/тап, **мост pb_progress (арбитраж/эхо/INSERT/cpage=0/выключатель)**, **режим обновления e-ink (каждый 20-й экран — полный)** | **45 passed, 0 failed** (`luajit tests/smoke_test.lua`) |
| E2E-моста на настоящем SQLite: `host/pbdb.c` + sqlite3.c + LuaJIT 2.1 против fabricated `explorer-3.db` (INSERT/UPDATE, int64 bookid round-trip, межсоединенная видимость, устойчивость к инъекции) | 10 passed, 0 failed |
| `gcc -fsyntax-only -Wall` C-хоста (стаб inkview + настоящие заголовки LuaJIT 2.1, curl 8.14 и SQLite) | 0 ошибок, 0 предупреждений |

Не проверено на этой стадии (по-честному): кросс-компиляция и запуск на
устройстве — это следующий этап (см. «Сборка»).

## Сборка

SDK на компьютере можно не держать — так же, как в форке
pocketbook-coolreader: docker-образ с SDK берётся из его
`tools/docker/inputs.json` / `tools/docker-build-pocketbook.sh`.

Локально (если SDK есть):

```sh
# 1. проверка синтаксиса на ПК (SDK не нужен)
make desktop-check LUAJIT_INC=/путь/к/luajit-2.1/src CURL_INC=/путь/к/curl/include

# 2. LuaJIT 2.1 для ARM (мягкий флоат ABI прошивки PocketBook)
make luajit PBSDK=/путь/к/SDK-B288

# 2b. SQLite-амальгамация для pbdb.c (PUBLIC DOMAIN, один sqlite3.c)
make sqlite

# 3. хост
PBSDK=/путь/к/SDK-B288 make pb CURL_DIR=/путь/к/pocketbook-curl

# 4. пакет author_today_sync.zip
make package PBSDK=/путь/к/SDK-B288 CURL_DIR=/путь/к/pocketbook-curl
```

- **curl** линкуется статически. Собранный под PocketBook curl 8.23.0 уже
  вендорится форком pocketbook-coolreader (`tools/docker/inputs.json`) —
  возьмите оттуда include/ + lib/libcurl.a в `CURL_DIR`.
- **LuaJIT**: рабочая конфигурация кросс-сборки под PocketBook — в
  `koreader-base` (LuaJIT job таргета pocketbook); сверьте флаги ABI
  (softfp) там.
- **CA-бандл**: положите `ca-cert.pem` (например, с curl.se/ca/cacert.pem)
  рядом с бинарем — curl начнёт проверять цепочку TLS. Без бандла
  `http.c` работает в MVP-режиме (VERIFYPEER=0) — помечено в коде как
  «заменить на бандл».

## Установка и данные

`author_today_sync.zip` распаковать в корень `/mnt/ext1`:

```
/mnt/ext1/applications/author_today_sync/   бинарь + lua/ + ca-cert.pem
/mnt/ext1/system/bin/author_today_sync.app  ярлык для книжной полки
```

Формат пакета тот же, что у KOReader и форка кулредера.

Данные приложения:

| Путь | Что там |
|---|---|
| `/mnt/ext1/author_today_sync/settings/author_today.lua` | настройки (формат совместим с KOReader `LuaSettings`) |
| `/mnt/ext1/author_today_sync/cookies.txt` | выгрузка кук из браузера — импортируется при старте, файл переименовывается в `cookies.imported` |
| `/mnt/ext1/author_today_sync/at_sync.log` | журнал (host.log + ошибки Lua) |
| `/mnt/ext1/author_today_sync/author.today/` | скачанные FB2 (меняется ключом `download_folder`) |

Вход: файл кук (`LoginCookie` — выгрузка «Get cookies.txt»/«EditThisCookie»
после входа на author.today) **или** `login`/`password` в настройках. Все
режимы входа реализованы в самом плагине (password/токен/2FA/cookie) и
работают через `AuthorTodayClient` без изменений.

Ключи настроек: `download_folder`, `font_name` (по умолчанию `Liberation`),
`font_size` (26), остальные — внутренние плагина (`web_mode`, `api_token`,
`cookies`, `works`, `request_delay` и т.д.).

## Ограничения v1 (честно)

1. **Скачивание — только готовая FB2 с сервера** (`/v1/work/{id}/download`,
   без картинок в главах). Обложку сервер в файл не кладёт — приложение
   докачивает её само (coverUrl из библиотеки) и вклеивает `<coverpage>` +
   `<binary>` в готовый FB2 (см. `install_cover_bridge` в `app.lua`). Если
   сервер не отдал файл (платная/защищённая книга), сборка идёт из глав
   силами плагина. Сборка FB2 из расшифрованных глав
   (fallback из `main.lua` плагина) — этап 2: все детали уже в `lua/`
   (ATWebParse + ATUtils.decryptChapterText + AuthorTodayFB2:build), нужно
   перенести цикл из main.lua в app.lua.
2. UI минимальный: списки + тапы + клавиша Back. Нет текстового ввода на
   устройстве (пароль только через settings-файл/файл кук с ПК).
3. HTTP синхронный (курсор-песочные часы на время запроса). Асинхронность
   (`EVT_ASYNC_TASK_FINISHED`) — этап 3.
4. Картинки в главах не конвертируются: `ATImageConv.convertToPng` требует
   KOReader BlitBuffer и в автономной сборке деградирует (pcall-защита в
   самом плагине; URL-трюк `format=jpeg` против webp работает и так).
   Картинки глав выводятся в FB2 элементом `<image>` НАПРЯМУЮ в section
   (вне `<p>`): читалка рендерит их блоком по центру страницы, а не абзацем
   с красной строкой.
5. Нет OTA — обновление перепаковкой zip (по образцу staging/rollback
   форка можно добавить позже).

## Тесты

```sh
# дымовой тест проекта (мок C-хоста, фикстуры плагина)
luajit tests/smoke_test.lua

# полный сьют логики плагина — в репозитории плагина
git clone https://github.com/lis1991/author_today.koplugin && cd author_today.koplugin
luajit tests/run_tests.lua
```

## Версионные оговорки

- inkview-контракт сверён с SDK-B288 ветки 6.5 (`inkview.h`); для старых
  прошивок (< 6.x) могут отличаться `NetConnect*`/события — проверяйте по
  своему SDK. Уточните модель и версию прошивки (`U632.6.11.2001` → PB632,
  Touch HD 3) — от этого зависит таргет сборки.
- LuaJIT v2.1 (roll), 5.1 API: `luaL_register`, без `luaL_tolstring` (5.3+).
- curl: любой 8.x; контракт повторяет LuaSec-склейку заголовков через `", "`.
