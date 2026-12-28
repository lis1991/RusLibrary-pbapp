THIRD_PARTY.md — сторонние источники: заимствованная логика, компоненты
пакета и референсы. Лицензия проекта целиком — GNU AGPL-3.0 (LICENSE).

## 1. Перенесённая логика (производные работы)

- **PokOPDS** — https://github.com/realcnbs/PokOPDS — GNU AGPL-3.0.
  Перенос: логика OPDS-каталогов в lua/modules/opds/OPDSClient.lua —
  нормализация «навигация vs публикации», rel-ссылки
  (next/prev/first/last/up/start), шаблоны OpenSearch
  {?a,searchTerms}/{&a,searchTerms}. Именно этот перенос определяет
  лицензию проекта (AGPL-3.0).

- **Pocketbook-OPDSClient** — https://github.com/j2robin/Pocketbook-OPDSClient
  — MIT License, Copyright (c) 2026 j2robin.
  Перенос: подписи форматов файлов (kepub проверяется раньше epub),
  pdf без acquisition-rel, OpenSearch Description -> шаблон поиска,
  ограничение редиректов до 5 (тот же файл OPDSClient.lua).

- **AuthorTodayExtractor и HTML2FB2Lib.js v0.12.2** — Ox90 — MIT License
  (указано в шапках портов: «Original work and this port are distributed
  under the MIT License»).
  Перенос: lua/modules/author_today/HTML2FB2Lib.lua (Lua-порт
  HTML2FB2Lib.js, дополнен поддержкой обложки) и AuthorTodayFB2.lua
  (порт логики AuthorTodayExtractor).

- **pocketbooktools.koplugin** — https://github.com/reuerendo/pocketbooktools.koplugin
  — GNU GPL-3.0.
  Модифицированная копия живёт в проекте как
  pocketbook_sync2sided.koplugin (синхронизация позиции чтения с базой
  PocketBook, см. SYNC_SPEC.md). Часть остаётся под GPL-3.0; объединение
  с AGPL-3.0-частью проекта — по §13 обеих лицензий.

- **webdav_sync2.app v1.4** — POSIX-sh скрипт синхронизации папки
  устройства с WebDAV.
  Перенос: lua/modules/webdav/ (WebDavClient.lua, WebDavSync.lua,
  WebDavMenu.lua). Автор и лицензия исходного скрипта в файле не
  указаны, публичный репозиторий не найден. Известное происхождение
  (со слов владельца проекта): скрипт дорабатывался несколькими
  людьми и передавался из рук в руки — получен файлом в Telegram;
  по имеющимся сведениям, изначально код публиковался на форуме
  (чаще всего называют MobileRead — подтверждения не найдено).
  Полученную версию владелец проекта практически полностью переписал
  (приведение к единым стандартам, вынос настроек в отдельный файл,
  журнал), после чего логика была перенесена в lua-модуль — уже не
  слепая синхронизация, а навигация по каталогу с выборочным
  скачиванием. Если автор оригинала объявится, атрибуция и его
  условия будут выполнены (вплоть до переписывания оставшихся мест
  с нуля).

Предок модуля author_today — собственный плагин проекта
(https://github.com/lis1991/author_today.koplugin), сторонним
заимствованием не является.

## 2. Компоненты, входящие в поставляемый пакет

- **LuaJIT** — https://luajit.org — MIT License. Статически слинкован
  (make luajit).
- **SQLite** — https://sqlite.org — Public Domain (амальгамация).
- **libwebp** — https://github.com/webmproject/libwebp — BSD-3-Clause.
  Декод обложек (make webp).
- **libcurl** — https://curl.se — curl license. HTTPS-транспорт.
- **FreeSansFull.ttf** — сборка из FreeSans (GNU FreeFont,
  https://www.gnu.org/software/freefont/ — GNU GPL v3 или новее с
  GNU Font Embedding Exception) и UnifontExMono (см. ниже); собирается
  tools/build_freesans_full.py, поставляется в lua/FreeSansFull.ttf.
- **UnifontExMono** (UnifontEX) — https://github.com/stgiga/UnifontEX —
  наследует условия GNU Unifont: GNU GPL v2 или новее с font embedding
  exception, также SIL OFL 1.1. GNU Unifont — Roman Czyborra, Paul Hardy
  и др. (https://unifoundry.com/unifont/).
- **ca-cert.pem** — Mozilla CA certificate bundle — MPL-2.0.

## 3. Референсы (без переноса кода)

- **KOReader** — https://github.com/koreader/koreader — AGPL-3.0:
  референс флагов сборки LuaJIT под PocketBook (koreader-base) и
  приёмов отрисовки/перекодирования картинок (ATImageConv.lua).
- **PbDbFixer** — референс схемы и инвариантов системной базы
  explorer-3.db (модуль pb_progress).

## Правовая сводка

AGPL-3.0 (проект) + GPL-3.0 (koplugin, объединение по §13) + шрифты
GPL с font embedding exception (встраивание шрифта в приложение
исключением разрешено) + MIT/BSD/Public Domain/curl/MPL-2.0
(перечисленные условия сохраняются для соответствующих частей —
см. тексты у первоисточников). Условия MIT (j2robin, Ox90) сохранены
настоящим файлом; при поставке пакета настоящий файл и LICENSE
входят в распространение вместе с ним. Единственный источник без
лицензии — webdav_sync2.app v1.4 (п. 1): обстоятельства происхождения
задокументированы там же; при явке автора его условия будут
выполнены.
