# Модуль «OPDS-каталоги»

OPDS-клиент для Rus.Library: каталоги книг по протоколу OPDS (OPDS 1 /
Atom и OPDS 2 / JSON) — навигация по разделам, поиск, карточка книги,
скачивание файла книги и открытие в читалке.

## Файлы

| Файл | Зона ответственности |
|---|---|
| `main.lua` | дескриптор модуля `{ name, title, show }` (контракт settings.lua) |
| `OPDSClient.lua` | транспорт (ssl.https, инъекция `opts.https`), резолв относительных URL, разбор Atom/JSON-фидов, OpenSearch (шаблоны + Description), форматы файлов и их приоритет |
| `OPDSMenu.lua` | экраны koshim: список каталогов, навигация с стеком «← Назад», «Ещё…» (rel=next), поиск, карточка и скачивание |

## Скачанные книги (общая полка)

Всё скачанное регистрируется в ЕДИНОЙ полке приложения «Скачанные
книги» (пункт корневого меню, `lua/modules/shelf/`; хранилище —
`lua/framework/bookshelf.lua`, файл `settings/downloads.lua`), а не в
отдельном меню этого модуля: у каждой книги — пометка «Источник:
<название каталога>», у OPDS-книг — `kind = "opds"`. Сортировка
«по источнику» группирует полку по сервисам.

Обновление OPDS-книг в общей полке ведёт этот модуль: в `main.lua`
зарегистрирован провайдер `update` (перекачка того же acquisition-файла,
если каталог ещё в списке). «Удалить» в полке — файл, запись и строки в
системной базе PocketBook (`pb_progress.forgetBook` — та же чистка, что
у Author.Today). Старый личный список модуля переносится в общую полку
при первом запуске (`Bookshelf.migrate`).

## Несколько каталогов

Список хранится в настройках модуля (`settings/opds.lua`, ключ
`catalogs`): `{ { name = "…", url = "…", user = nil, password = nil } }`.
Каталогов может быть сколько угодно; логин/пароль (HTTP Basic) —
опционально, только для закрытых каталогов. Добавление/редактирование/удаление
— из меню модуля, без правки файлов.

## Откуда логика

Перенос из двух открытых OPDS-клиентов (см. комментарии в OPDSClient.lua):

- [PokOPDS](https://github.com/realcnbs/PokOPDS) (KOReader) —
  `catalog_service.lua`: нормализация фида, rel-ссылки
  (next/prev/up/start/search), навигация vs публикации, обложки,
  OpenSearch-шаблоны с `{?var,searchTerms}`, разбор OPDS 2;
- [Pocketbook-OPDSClient](https://github.com/j2robin/Pocketbook-OPDSClient)
  — `parser.c`: подписи форматов, kepub раньше epub, pdf без rel,
  OpenSearch Description → шаблон.

XML разбирает `lua/framework/xmlparse.lua` (общий для модулей).

## Приоритет форматов при скачивании

EPUB/KEPUB → PDF → FB2 → MOBI → DJVU → CBZ/CBR → TXT/DOC → HTML;
ACSM (DRM) — в конец списка. Файл кладётся в
`{download_folder}/opds/<каталог>/<книга>.<ext>` и предлагается открыть
сразу (стандартная читалка).

## Тесты

Секция «Модуль OPDS-каталоги» в `tests/smoke_test.lua`: xmlparse,
resolve_url, форматы, Atom, OPDS 2, OpenSearch, `client:load` на моке
транспорта — без сети.
