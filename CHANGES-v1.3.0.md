# Изменения в этой сборке (v1.3.0)

Два новых модуля Rus.Library — интеграция сторонних наработок по тем же
правилам, что у Author.Today / ЛитРес / Яндекс Книг: папка в
`lua/modules/<имя>/` с `main.lua`, одна строка в `lua/settings.lua`,
транспорт `ssl.https` (инъекция для тестов), UI на koshim. Ни один
существующий файл не переписан; изменения точечные.

## 1. Модуль «OPDS-каталоги» (`lua/modules/opds/`)

Интеграция двух открытых OPDS-клиентов:

- https://github.com/realcnbs/PokOPDS — логика каталога
  (`catalog_service.lua`: фиды OPDS 1/2, rel-ссылки, OpenSearch,
  обложки) перенесена в `OPDSClient.lua` (Lua, xmlparse вместо
  libxml/socket.url);
- https://github.com/j2robin/Pocketbook-OPDSClient — из `parser.c`
  взяты определение форматов (kepub раньше epub), pdf без acquisition-rel,
  OpenSearch Description → шаблон поиска.

Возможности: несколько каталогов (список в настройках, опциональный
HTTP Basic), навигация с стеком «← Назад», страницы «Ещё…» (rel=next),
поиск по OpenSearch-шаблону, карточка книги, выбор формата по приоритету
(EPUB → PDF → FB2 → MOBI → …), скачивание в
`<данные>/opds/<каталог>/` и открытие в читалке. Детали —
`lua/modules/opds/README.md`.

## 2. Модуль «WebDAV синхронизация» (`lua/modules/webdav/`)

Перенос скрипта `webdav_sync2.app` v1.4 (источник —
https://t.me/pocketbook_rus/376): PROPFIND/GET с Basic-аутентификацией,
рекурсивное чтение сервера, докачка только изменившихся файлов, режимы
удаления off/dry_run/on, журнал webdav_sync.log. Несколько серверов;
старый `webdav.conf` импортируется при первом запуске. Два исправления
логики исходника (расширения «только в конце имени» — сайдкары KOReader
больше не кандидат на удаление; штамп версии вместо curl
`--time-cond/--remote-time`) описаны в `lua/modules/webdav/README.md`.

## 3. Фреймворк и прочее

- `lua/framework/xmlparse.lua` — НОВЫЙ: минимальный XML-парсер (чистый
  Lua) для OPDS и WebDAV; NS-префиксы игнорируются, есть CDATA,
  сущности, самозакрытые теги.
- `lua/settings.lua` — регистрация двух модулей, версия приложения
  1.2.0 → 1.3.0.
- `tests/smoke_test.lua` — две новые секции (OPDS + WebDAV, 46 проверок):
  xmlparse, разбор Atom/OPDS 2/OpenSearch, resolve_url, форматы,
  PROPFIND/304/401, план синка (штампы, legacy, удаление), walk_local,
  импорт webdav.conf. Прогон: `luajit tests/smoke_test.lua`
  → «Итого: 513 ok, 0 fail».
