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
| WB Книги (шлюз /api/wb-api + ридер) | `lua/modules/wb_books/WBBooksClient.lua`, ридер — `WBBooksContent.lua` | модуль «WB Книги»: поиск, витрины, «Мои книги», скачивание EPUB |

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
| `/users/me` | профиль: `payload.data.id` — user_id для PUT finish (HAR v1 2026-12-20) |
| `/users/me/arts?limit=24[&after=…]` | «Мои книги» (куплённые); пагинация КУРСОРНАЯ: `pagination.next_page` = `/api/users/me/arts?limit=24&after=PmR0…%2B…` — курсор передавать КАК ЕСТЬ (повторное кодирование ломает %2B); карточки несут личные поля `purchased_at`, `read_percent` (0..100), `is_finished`, `my_art_status`, `read_at` |
| `/users/me/arts/in-progress?art_groups=0&limit=10` | вкладка «Читаю»; те же личные поля |
| `/users/me/arts/finished?limit` · `/users/me/arts/archive?limit` | вкладки «Прочитано» и «Архив» окна /my-books |
| `/users/me/arts/{art}/fb3/autobookmark?is_epub=false` | позиция чтения: `{id, xpointer:"/1/3/42/1.314", percent:66.0 (0..100, ДРОБНЫЙ — в списках read_percent целые), created_at, is_epub:false, version, device_name}`; запись — POST того же пути `{id:uuid, created_at, percent, version, xpointer, is_epub:false, device_name:"web"}` (пишет ридер сайта) |
| `PUT /users/{user_id}/arts/{art}/finish` | «Прочитана»: 200/204 с ПУСТЫМ телом; user_id из `/users/me` (HAR v4 2026-12-20) |

Обложки: `cover_url` — путь относительно `https://cdn.litres.ru`
(`/pub/c/cover/{id}.jpg|png`) — jpg/png, прошивка рисует их в карточках.
По подписанной ссылке файл качается с CDN АНОНИМНО (куки не отправлять).
Файлы выдаются только для книг в доступе аккаунта (куплено/подписка/
бесплатно). Старый catalit V1 (XML читалок) закрыт в 2026; легаси-путь
`www.litres.ru/download_book_subscr/{art}/{file}/{fmt}/{name}` живёт
с Cookie SID (в модуле не используется — подписанной ссылки достаточно).

Ридер-контур сайта (HAR v2-v4 2026-12-20): читалка
/static/reader/text/index.html тянет текст срезами —
`GET /arts/files/{file_id}/link?resource=toc.js|000.js|001.js|…&is_trial=false`
→ `content.litres.ru/download_book?real_url=/fb2/{шард}/{file}/json/{NNN}.js
&expires=…&art_id=…&file_id=…&md5=…&mimetype=application/json&fname=….zip`.
«Листание до конца» — те же подписанные ссылки по одному срезу
(у одной книги 000..053.js + toc.js), отдельного «списка страниц» нет.
Полный файл книги — тот же file_link без resource. Сайт шлёт и заголовок
`supersid` — не обязателен (пробы проходят без него);
`POST /auth/onetime-sid` даёт одноразовый sid для внешних ссылок (otsid) —
в модуле не используется.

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
| `GET /v2/catalog/book/my?platform_type=2&offset=0` | «Мои книги» (JWT) — форма шлюза из исследования; окно сайта и приложение ходят в site-API (см. ниже) |
| `GET /v1/catalog/marker/all` | маркеры (Бесплатно/Новинка/…) |

Обложки — только webp:
`https://books-basket-{NN}.wbbasket.ru/vol0/cover/p/{id}/max.webp`,
шард `NN` — из `basket_id`, с ВЕДУЩИМ НУЛЁМ (`books-basket-01`). Прошивка
PocketBook webp не декодирует — приложение вендорит libwebp (только декод)
в C-хост и рисует webp-обложки само; вид-карточек для WB пока не включён,
списки рисуются простым видом.
`platform_type` — ТОЛЬКО ЦЕЛОЕ (ALL=0, MOBILE=1, WEB=2, IOS=3, ANDROID=4);
строка "WEB" даёт `bad_request: strconv.Atoi`.

### Ридер-контур WB Книг (реализовано; HAR сессии чтения 2026-12-20)

Веб-ридер — EPUB.js поверх file-storage; публикация отдаётся ПО ФАЙЛАМ и
собирается в EPUB тем же конвейером, что у Яндекс Книг
(yb_opf.parse → ресурсы → yb_zip.build). Реализация:
`lua/modules/wb_books/WBBooksContent.lua`; в меню — «Скачать книгу
(EPUB)…», «Скачать фрагмент (проба)…» (карточка), «Скачать книгу по
ссылке/id…» (корень модуля).

Факты из HAR (открытие ридера + перелистывание «Горя от ума»,
QZIlhwx4xp):

- контент-эндпоинт — САЙТОВЫЙ: `POST
  https://books.wildberries.ru/api/v2/content/book`, тело `{"path": …}`;
  куки сессии те же (антибот WBaaS), CSRF/Bearer нет. Гипотезы разведки
  не подтвердились: ни `file-storage.wb.ru/v2/content/book`, ни прокси
  `/api/file-storage/v2/content/book` браузер НЕ звал;
- путь публикации приходит В КАРТОЧКЕ: `files.parsed` — полная книга
  (`vol5/book/{id}/content.json`), `files.full` — цельный EPUB
  (`vol{N}/book/{id}/{isbn}.epub`; ридером не запрашивался — не проверен),
  sample-фрагмент — `vol{N}/book/{id}/sample/content.json` (в
  short-карточках site-API — `meta.sample.path`; поля `files` в них НЕТ).
  vol{N} — шард из ответа API, у книг одного листинга разный
  (vol1/vol5/vol9). Приложение выводит путь полной книги из sample-пути
  («/sample/content.json» → «/content.json») — соотношение подтверждено
  на одной книге, при ошибке манифеста показывается сообщение;
- манифест `{"path": …content.json}` → JSON `{toc, content, size,
  base_path}`: toc/content — base64 NCX и OPF; base_path — префикс
  ресурсов (`vol5/book/{id}/content`); `size` — карта размеров глав,
  смысл которой неясен (числа не равны фактическим байтам, картинки не
  перечислены) — не используется; container.xml сервер не отдаёт —
  генерируем сами;
- ресурсы — тем же POST: `{"path": base_path + "/" + href из манифеста
  OPF}` (`cXXXXXXX.html`, `img/x.png`), ответ — сырой text/html или
  image/png (у фронта — responseType blob). В семпле: 8 глав html,
  2 иллюстрации PNG; meta[name=cover] в OPF нет — обложка книги является
  первой страницей spine с картинкой из манифеста;
- листание до конца (HAR v2: непрерывное чтение с перелистыванием
  до финальной страницы, 70 сек): главы ридер тянет ТОМИ ЖЕ POST
  /api/v2/content/book, ЛЕНИВО — по мере доскролла до следующей главы
  (в начале — текущая + соседняя; возврат назад — повторный POST той же
  главы). Отдельного «списка страниц»/батча НЕТ — все файлы spine
  равноценны, финальный файл в этой книге буквально называется
  `c3JZE5ETJMN6.html` с `<title>end</title>`. Для сборки EPUB это
  подтверждает: скачать ВСЕ spine-файлы манифеста подряд — ровно то же,
  что делает браузер при дочитывании до конца;
- прогресс чтения (site-API; HAR v2/v3 2026-12-20):
  - чтение: `GET /api/v1/acc/bookshelf/book/{id}/progress` →
    `{"progress_data":{"cfi":"cXXXXXXX.html!/2/4/2/206[elemId]:1"},
    "progress_percent":0.0336917136,
    "updated_at":"2026-12-20T21:07:24.918914+03:00"}` — EPUB CFI
    относительно файла главы (файл + путь, элемент с [elemId] — уточнение
    внутри главы); progress_percent — ДОЛЯ 0..1;
  - запись: `PUT /api/v1/acc/bookshelf/progress`, тело
    `{"book_id":"…","progress_data":{"cfi":"…"},
    "progress_percent":0.0843}` → 200 с ПУСТЫМ телом (не JSON — decode
    пустого ответа сломал бы парсер). Дочитывание до конца сайт фиксирует
    ровно этим же вызовом с `progress_percent: 1` и cfi последней главы —
    отдельного «отметить прочитанной» НЕТ;
  - cfi пишется с уточнением элемента («!/2/4/2/2[elemId]:1»); приём
    пути БЕЗ [elemId] («!/2/4/2/2» — старт главы) HAR-ом НЕ подтверждён —
    приложение пишет старт главы и при отказе показывает ответ сервиса;
  - полки книги: `GET /api/v1/acc/bookshelf/book/{id}` →
    `{"entries":[{"bookshelf_category":1,"bookshelf_name":"Буду читать"},
    {"bookshelf_category":2,"bookshelf_name":"Читаю"}]}`;
  - доступ к книге: `GET /api/v1/purchase/book/{id}` →
    `{"book_purchased":…}`;
  - в приложении (WBBooksClient.get_progress/save_progress/bookshelf_book,
    WBBooksMenu): «Мои книги» показывает статусы («Читаю N%»/«Прочитана»,
    по GET на книгу), в карточке — «Прогресс чтения (WB)…» и
    «Отметить прочитанной (прогресс 100%)…» (PUT percent=1, cfi последнего
    файла spine — приближение старта главы). Двусторонний перенос позиции
    «устройство ↔ WB» пока не сделан (см. «Дальше» ниже).

### Окно «Мои книги» (HAR v3 2026-12-20)

Окно /my-books — Next.js SSR; данные браузер берёт НЕ из шлюза wb-api,
а из site-API:

- `GET https://books.wildberries.ru/api/v2/catalog/book/my?book_type=book
  &category=0&limit=60&sort_dir=2&sort_val=2&offset=0` →
  `{"total_objects":1,"total_books":1,"total_audiobooks":0,
  "counts_by_category":{"0":1,"3":1},"books":[…]}`. Карточка books[] —
  полная форма: `id`, `isbn`, `cover.path` (`vol0/cover/p/{id}/max.webp`
  — относительный путь обложки), `name`, `description`, `price`,
  `publisher`, `meta{reading_time, age_rating, pages_count,
  sample.path}`, `authors[]`, `genres[]`, `files{full, parsed}`,
  `rating`, `plans[]`, `acquisition_model` (в списке встречается `mix`),
  `format`, `sef_url{slug}`, `notices[]`, `categories[]`, `can_review`.
  files.parsed здесь есть ВСЕГДА (в отличие от short-карточек) — полная
  публикация качается без вывода пути из sample;
- категории: сайт запрашивает category=0..4 (0 — «все»); в ответе
  счётчики counts_by_category (наблюдение: {"0":N,"3":N}) и
  categories[] на каждой книге (наблюдение: [3]); точная семантика
  вкладок не подтверждена. Сортировка — sort_val/sort_dir (наблюдение:
  2/2 и 3/2). Прогресса в списке НЕТ — только отдельным GET на книгу;
- gateway-вариант `/api/wb-api/v2/catalog/book/my` (исследование,
  platform_type&offset) в приложении ЗАМЕНЁН site-API-формой: окно сайта
  ходит именно в неё; старая форма осталась в git-истории и в этом
  справочнике как проверенная альтернатива.

### Дальше (не сделано)

- двусторонний перенос позиции «устройство ↔ WB»: доля устройства —
  books_settings (SYNC_SPEC.md), отображение «доля → глава → cfi» по
  размерам скачанных глав (мосту нужен spine/размеры глав из
  download_book — кешировать в настройках при сборке EPUB);
- обложки в списках («Мои книги» отдаёт cover.path — остаётся шард
  books-basket-NN: в HAR окно брал с books-basket-01, vol-префикс —
  из cover.path).

## Общие правила

- приватные API без гарантий стабильности: пути и белые списки меняются
  без уведомлений — рядом с каждым вызовом храните дату проверки;
- повторяющиеся query-параметры (types у ЛитРес, ids у WB) — всегда
  списком пар, не через запятую;
- ошибки читайте в теле: ЛитРес/WB пишут точную причину
  (`code`/`title`/`detail`), Яндекс — в `errors[0].message` при HTTP 200;
- куки — только свои аккаунты, файлы Netscape; использование — для
  личных нужд, в рамках подписки и условий сервисов.
