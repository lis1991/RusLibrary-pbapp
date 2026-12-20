# Book services API — перенос результатов исследования

Справочник по API трёх книжных сервисов (Яндекс Книги, ЛитРес, WB Книги),
перенесённый в программу из комплекта исследования «Book services API»
(выпуск 2, пробы живьём 2026-12-20) и карты сообщества
[and-vin/yandex-books-bookmate-api](https://github.com/and-vin/yandex-books-bookmate-api)
(REST-факты проверены анонимно; тела GraphQL — из примеров сообщества и
[stepan163s/yandex-book-api](https://github.com/stepan163s/yandex-book-api), MIT).

Где это реализовано в программе:

| Сервис | Клиент | Меню |
|---|---|---|
| Яндекс Книги (REST v5, мобильный шлюз) | `lua/modules/yandex_books/YandexBooksRest.lua`, `yb_mobile_ops.lua` (тела байт-в-байт), методы `gql_mobile` в `YandexBooksGraphQL.lua` | «Витрины (главная сайта)», «Похожие и в серии» в карточке, REST-фолбэк карточки |
| ЛитРес (foundation JSON API) | `lua/modules/litres/LitresClient.lua` | модуль «ЛитРес»: поиск, жанры, ленты, подборки, карточка, скачивание |
| WB Книги (шлюз /api/wb-api) | `lua/modules/wb_books/WBBooksClient.lua` | модуль «WB Книги»: поиск, витрины, «Мои книги» |

## Яндекс Книги

Хосты: REST v5 — `https://api.bookmate.ru/api/v5` (зеркало
`api.bookmate.yandex.net/api/v5`); мобильный GraphQL-шлюз —
`https://api-gateway.bookmate.yandex.net/graphql`; веб-шлюзы
`books.yandex.ru/node-api/p-graphql/`, `/graphql-proxy` — уже в модуле.
Каталог и карточки анонимны; личные данные требуют `Auth-Token`
(OAuth `y0_…`) и идут через существующий веб-контур с cookies.

REST v5 (анонимно, `x-verified: live 2026-12-20`):

| Путь | Примечание |
|---|---|
| `/catalog` | дерево тем: `topics[].uuid/title/slug/subtopics` |
| `/topics/{u}/books`, `/audiobooks` | пагинация `page`/`per_page` |
| `/books/{u}` | карточка: `title`, `authors` — СТРОКА, `authors_objects[]`, `annotation`, `cover.large`, `readers_count`, `series_list`, `topics[]`, `paper_pages`, `can_be_read`, `document_uuid` |
| `/audiobooks/{u}` | карточка аудио (SSR-страница аудио-uuid — SPA-заглушка, REST отвечает) |
| `/authors/{u}/books?role=…` | `role` ОБЯЗАТЕЛЕН: author/translator/narrator/illustrator/publisher — без него 422 |
| `/authors/{u}/grouped_works` | произведения по циклам: `grouped_works[].role/.works` |
| `/series/{u}`, `/series/{u}/parts?from=1&order=asc` | части: `parts[].resource` — полная карточка |
| `/popular_searches/{lang}` | сиды для поисковой строки |

Мобильный GraphQL: тело `{operationName, variables, query}` БЕЗ
`extensions.clientLibrary` (в отличие от p-graphql). Шлюз держит белый
список персистентных запросов и сверяет ТЕКСТ query байт-в-байт — менять
можно только variables. Готовые тела встроены в `yb_mobile_ops.lua`,
эталоны — `tests/fixtures/yandex_mobile/` (смок-тест сверяет байт-в-байт):

| Операция | Что отдаёт (анонимно) |
|---|---|
| `RootShowcases` | витрины главной: `data.rootShowcases.children[]` |
| `Showcase` | разделы витрины + ВШИТЫЕ первые страницы книг (`items.page` у каждой секции); `contentFilter`/`notificationFilters` — обязательные списки |
| `Section` | книги раздела; у FeaturedSection операция закономерно пуста (книги вшиты в ответ витрины) |
| `BookRelations` | `inSeries.page` + `recommendations.page` — элементы той же формы `{__typename, book}`, что и поисковая выдача |

Грабли:
- GraphQL-ошибки приходят внутри HTTP 200 — проверять `errors` всегда;
- пустые списки в variables — именно `[]`: пустая Lua-таблица в yb_json
  кодируется объектом, для массивов использовать `yb_json.array({})`;
- анонимный поиск не показывает состояние библиотеки (`progress: null`);
- 429 при скачивании глав — ретрай с паузой;
- личные (не проверенные нами) пути: `/profile/library_cards`,
  `POST /bookshelves`, `SubscribeToPerson` на `node-api/p-graphql/`
  (только заголовок `Auth-Token`, куки не работают).

## ЛитРес

База: `https://api.litres.ru/foundation/api`. Заголовки веб-фронта
обязательны: `App-Id: 115`, `Client-host: www.litres.ru`,
`Ui-Language-Code: ru`, `ui-currency: RUB`, `accept-version: 2`.
Сессия — `sid`: из `POST /auth/login {"login","password"}` →
`payload.data.sid`, или кука SID из браузера (Netscape-файл); sid идёт и
в `Cookie: SID` (www.litres.ru), и в заголовок `Session-Id` (api.litres.ru).
Ответ всегда `{"status":N,"error":…,"payload":…}`.

| Путь | Примечание |
|---|---|
| `/search?q=…&types=a&types=b&limit&offset&show_unavailable` | types ПОВТОРЯЮТСЯ — запятая даёт 422; книга завёрнута в `{type, instance}` |
| `/arts/facets?o=popular\|new&languages=ru&limit&offset` | книга прямо в `data[]`; `o=new` без `languages` отдаёт 500 |
| `/genres?limit&offset` | дерево: `id, name, is_root, arts_count, url, subgenres`; сервер может игнорировать limit |
| `/genres/{id}/arts/facets?o=popular` | книги жанра |
| `/collections?limit&offset` | `payload.counters.all`, `payload.pagination.next_page`; у подборки `top_arts[]` |
| `/arts/{id}` | полная карточка: `html_annotation`, `genres[]`, `series[]`, `prices.final_price/currency`, `persons[].full_name/role`, `is_free`, `is_drm`, `purchased_at` |
| `/arts/{id}/files` | список файлов: `id, filename, mime, pages, size` |
| `/arts/files/{file_id}/link?is_trial=false[&resource=…]` | подписанная ссылка `payload.data.link`; без подписи может быть 422 → подпись `timestamp:md5` из заголовка `Drm3-Key` ответа `GET /arts/{id}` |
| `/users/me/detailed` | свой профиль (SID) |

Обложки: `cover_url` — путь относительно `https://cdn.litres.ru`
(`/pub/c/cover/{id}.jpg|png`) — jpg/png, прошивка рисует их в карточках.
По подписанной ссылке файл качается с CDN АНОНИМНО (куки не отправлять).
Файлы выдаются только для книг в доступе аккаунта (куплено/подписка/
бесплатно). Старый catalit V1 (XML читалок) закрыт в 2026; легаси-путь
`www.litres.ru/download_book_subscr/{art}/{file}/{fmt}/{name}` живёт
с Cookie SID (в модуле не используется — подписанной ссылки достаточно).

## WB Книги

Единый шлюз: `https://books.wildberries.ru/api/wb-api`. Антибот WBaaS:
без кук `x_wbaas_token`/`x_guardium_token` домен отвечает 498 — куки
экспортируются из браузера, User-Agent должен совпадать с тем, при
котором куки получены; при 498 — переэкспорт (в модуле `check()` даёт
человеческую диагностику). JWT-куки `wbid-sdk-access-token` нужны только
личным вызовам. Поля: `id` — строка (`gJ0scoNlwR`), `authors[]`,
`blur` — короткое описание, `acquisition_model` (`ppd` — продажа).

| Путь | Примечание |
|---|---|
| `POST /v2/elastic/search/books` | тело `{"query","limit","offset"}` — схема строгая: неизвестные ключи верхнего уровня → 400; пустой query — дефолтная лента |
| `GET /v2/catalog/genre/list?platform_type=2` | дерево жанров; ЛИСТИНГА книг по жанру нет — жанровые slug не работают |
| `GET /v1/catalog/page/all?platform_type=2` | страницы каталога: main/ebooks/audiobooks/children/wb_bumaga |
| `GET /v4/catalog/page/{page_id}/show_case?platform_type=2` | витрина: `sections[]` |
| `GET /v3/catalog/show_case/{id}?limit=10&offset=0` | книги секции; limit/offset ОБЯЗАТЕЛЬНЫ — иначе пусто при заполненном total |
| `GET /v1/catalog/books/short?ids=a&ids=b&limit&offset&book_type=1` | короткие карточки; ids ПОВТОРЯЮТСЯ — через запятую сервер МОЛЧА вернёт пустой результат |
| `GET /v5/catalog/book/{id}` | метакарточка: `model` (text/audio), `basket_id` — шард обложки |
| `GET /v2/catalog/book/my?platform_type=2&offset=0` | «Мои книги» (JWT) |
| `GET /v1/catalog/marker/all` | маркеры (Бесплатно/Новинка/…) |

Обложки — только webp:
`https://books-basket-{NN}.wbbasket.ru/vol0/cover/p/{id}/max.webp`,
шард `NN` — из `basket_id`, с ВЕДУЩИМ НУЛЁМ (`books-basket-01`). Прошивка
PocketBook webp не декодирует — приложение вендорит libwebp (только декод)
в C-хост и рисует webp-обложки само; вид-карточек для WB пока не включён,
списки рисуются простым видом.
`platform_type` — ТОЛЬКО ЦЕЛОЕ (ALL=0, MOBILE=1, WEB=2, IOS=3, ANDROID=4);
строка "WEB" даёт `bad_request: strconv.Atoi`.

### Ридер-контур WB Книг (разведка 2026-12-20, чтение ещё НЕ реализовано)

Веб-ридер books.wildberries.ru/reader — **EPUB.js** поверх file-storage,
тот же паттерн, что у Яндекс Книг (OPF-публикация + файлы глав, из которых
можно собрать EPUB у себя):

- фронт: Next.js, бандлы на `books-basket-01.wbbasket.ru/vol0/front-assets/…`;
  в бандлах — epub.js, стори `BookReaderPage`/`BookReaderSettingsStore`;
- файлы публикации — `POST https://file-storage.wb.ru/v2/content/book`
  с телом `{"path": …}`; через антибот-домен работает и прокси
  `POST https://books.wildberries.ru/api/file-storage/v2/content/book`;
- первый запрос `{"path": contentPath}` возвращает JSON
  `{toc, size, content, base_path}` — база публикации и пути к OPF/NCX;
  дальше ресурсы постами `{"path": base_path + "/" + файл}` (responseType
  blob). Семпл: `vol{N}/book/{id}/sample/...`; для полных книг префикс тот же
  (`v2/content/book` — константа из фронтенда; семпл-вариант —
  `v2/content/book/{id}/sample`);
- **неизвестное**: формат `contentPath` для полной книги. Он выдаётся только
  SSR-страницей /reader/{id}, а HTML-страницы держатся антиботом WBaaS за
  JS-челленджем (токен x_wbaas_token привязан к IP/UA браузера; API-пути
  при этом проходят с куками из экспорта). Для закрытия вопроса достаточно
  HAR открытой страницы ридера из браузера — дальше собирается тот же
  конвейер, что у Яндекс Книг (yb_opf.parse → fetch → EPUB).

## Общие правила

- приватные API без гарантий стабильности: пути и белые списки меняются
  без уведомлений — рядом с каждым вызовом храните дату проверки;
- повторяющиеся query-параметры (types у ЛитРес, ids у WB) — всегда
  списком пар, не через запятую;
- ошибки читайте в теле: ЛитРес/WB пишут точную причину
  (`code`/`title`/`detail`), Яндекс — в `errors[0].message` при HTTP 200;
- куки — только свои аккаунты, файлы Netscape; использование — для
  личных нужд, в рамках подписки и условий сервисов.
