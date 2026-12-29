--[[
WBBooksClient.lua — клиент WB Книги (books.wildberries.ru) для Rus.Library.

Источник фактов: комплект исследования «Book services API» (2026-12-20) —
шлюз /api/wb-api вскрыт по JS-бандлам фронта и проверен живыми запросами
с куками пользователя; подробности и грабли — BOOK_SERVICES_API.md.
Ключевое:
  - все вызовы через ЕДИНЫЙ шлюз https://books.wildberries.ru/api/wb-api;
  - антибот WBaaS: без валидных кук x_wbaas_token/x_guardium_token домен
    отвечает 498 — куки экспортируются из браузера (Netscape-файл),
    User-Agent должен совпадать с тем, при котором куки получены;
    при 498 куки переэкспортируются;
  - platform_type — ТОЛЬКО ЦЕЛОЕ: ALL=0, MOBILE=1, WEB=2, IOS=3, ANDROID=4
    (строка "WEB" даёт bad_request);
  - POST /v2/elastic/search/books: тело {"query","limit","offset"} — схема
    тела строгая, неизвестные ключи верхнего уровня дают 400;
  - секции витрин отдают books/objects ТОЛЬКО при заданных limit/offset;
  - /v1/catalog/books/short: ids ПОВТОРЯЮЩИМСЯ параметром (ids=a&ids=b) —
    через запятую сервер молча вернёт пустой результат;
  - обложки — только webp (books-basket-NN.wbbasket.ru, ведущий ноль в
    шарде): прошивка webp не берёт, но хост декодирует webp сам
    (host.webp_to_png / draw_image_data, вендоренная libwebp); включение
    карточек в меню WB — отдельный шаг, пока списки рисуются
    без обложки (простой вид).

Личный контур (site-API /api — НЕ шлюз; HAR v2/v3 2026-12-20):
  - «Мои книги»: GET /api/v2/catalog/book/my?book_type=book&category=0
    &limit=60&sort_dir=2&sort_val=2&offset=0 → {total_objects,
    total_books, total_audiobooks, counts_by_category, books[]}; карточки
    несут files.parsed — путь полной публикации; категория 0 — все
    (категории 1..4 сайт тоже запрашивает; точная семантика вкладок
    не подтверждена);
  - прогресс: GET /api/v1/acc/bookshelf/book/{id}/progress →
    {progress_data:{cfi}, progress_percent, updated_at}; запись —
    PUT /api/v1/acc/bookshelf/progress, тело {book_id,
    progress_data:{cfi}, progress_percent}, 200 с ПУСТЫМ телом;
    percent — доля 0..1 (1 = дочитана; сайт шлёт так на финальной
    странице), cfi — «файл_главы.html!/2/4/2/2» (EPUB CFI относительно
    файла главы).

Использование — только со своим аккаунтом, для личных нужд. Транспорт
инъецируется (opts.https) — смок-тест гоняет клиент без сети.
]]
local https = require("ssl.https")
local ltn12 = require("ltn12")

local ATUtils_ok, ATUtils = pcall(require, "ATUtils")
-- jsonparse — общий кодек фреймворка (framework/jsonparse.lua)
local jsoncodec = require("jsonparse")
local ybcookies_ok, ybcookies = pcall(require, "yb_cookies")
local logger = ATUtils_ok and ATUtils.logger or nil

local function err_log(...)
    if logger and logger.err then return logger.err("WB:", ...) end
end

local M = {
    SITE = "https://books.wildberries.ru",
    GATEWAY = "https://books.wildberries.ru/api/wb-api",
    -- site-API: личный контур (прогресс, «Мои книги») — браузер зовёт
    -- /api/…, а не шлюз /api/wb-api/… (HAR окна /my-books 2026-12-20)
    SITE_API = "https://books.wildberries.ru/api",
    -- Ридер-контур (HAR сессии чтения 2026-12-20): публикация книги
    -- отдаётся файлами через POST {"path": …} НА САЙТОВЫЙ эндпоинт
    -- /api/v2/content/book — НЕ через шлюз /api/wb-api и не через
    -- file-storage.wb.ru (вариант из бандлов фронта не проверялся).
    -- Куки сессии те же (антибот WBaaS), CSRF/Bearer нет. См. WBBooksContent.lua.
    CONTENT_ENDPOINT = "https://books.wildberries.ru/api/v2/content/book",
    BASKET_TMPL = "https://books-basket-%s.wbbasket.ru",
    -- UA должен совпадать с тем, при котором экспортированы куки
    USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
        .. "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 "
        .. "Safari/537.36 YaBrowser/26.10.3.836",
    PLATFORM_WEB = 2,
    MAX_REDIRECTS = 5,
}
M.__index = M

function M:new(o)
    o = o or {}
    setmetatable(o, M)
    o._https = o.https or https
    o.json = o.json
        or (ATUtils_ok and ATUtils.json or nil)
        or jsoncodec
    if not o.json then
        error("WBBooksClient: не найден JSON-кодек (передайте opts.json)", 0)
    end
    o.jar = {}
    if o.cookies_text and ybcookies_ok and ybcookies.parse_text then
        o.jar = ybcookies.parse_text(o.cookies_text)
    end
    if o.cookies_file and not o.cookies_text then
        local file = io.open(o.cookies_file, "r")
        if file then
            local text = file:read("*a") or ""
            file:close()
            o.cookies_text = text
            if ybcookies_ok and ybcookies.parse_text then
                o.jar = ybcookies.parse_text(text)
            end
        end
    end
    return o
end

-- Cookie-заголовок для books.wildberries.ru: все действующие куки
-- домена (x_wbaas_token, x_guardium_token, wbid-sdk-*, session-id…).
-- Значения кук нигде не логируются.
function M:cookie_header()
    if type(self.jar) ~= "table" or #self.jar == 0 then return nil end
    local now = os.time()
    local parts = {}
    for _, c in ipairs(self.jar) do
        if (c.domain or ""):find("wildberries", 1, true)
            and c.name and c.value and c.value ~= "" then
            if c.expiry == nil or c.expiry == 0 or c.expiry > now then
                parts[#parts + 1] = c.name .. "=" .. c.value
            end
        end
    end
    return #parts > 0 and table.concat(parts, "; ") or nil
end

-- Диагностика антибота: 200 + data-subbrand="Books" — пущены;
-- 498 — куки просрочены (переэкспортировать из браузера).
function M:check()
    local result, body = self:performRequest({
        url = self.SITE .. "/", headers = self:base_headers() })
    if result.status == 498 then
        return { ok = false, error = "антибот WBaaS не пустил (498): "
            .. "переэкспортируйте куки из браузера" }
    end
    if not result.ok then
        return { ok = false, error = result.error
            or ("HTTP " .. tostring(result.status)) }
    end
    return {
        ok = true,
        -- plain-поиск (третий аргумент true): дефис в Lua-паттерне —
        -- ленивый квантификатор, `%-` после символа ему не эквивалентен
        real_site = (body or ""):find('data-subbrand="Books"', 1, true) ~= nil,
    }
end

function M:base_headers(extra)
    local headers = {
        ["Accept"] = "application/json, text/plain, */*",
        ["User-Agent"] = self.USER_AGENT,
        ["Origin"] = self.SITE,
        ["Referer"] = self.SITE .. "/",
    }
    local cookie = self:cookie_header()
    if cookie then headers["Cookie"] = cookie end
    for k, v in pairs(extra or {}) do headers[k] = v end
    return headers
end

function M:performRequest(opts, attempt)
    attempt = attempt or 1
    local sink, sink_table = ltn12.sink.table({})
    local request = {
        url = opts.url,
        method = opts.method or "GET",
        headers = opts.headers or {},
        sink = sink,
        source = opts.body and ltn12.source.string(opts.body) or nil,
        protocol = "any",
        options = "all",
    }
    local response, status, response_headers = self._https.request(request)

    if (status == 301 or status == 302 or status == 303 or status == 307 or status == 308)
        and type(response_headers) == "table" and response_headers.location then
        local location = response_headers.location
        if location:sub(1, 1) == "/" then
            local host = opts.url:match("^(https?://[^/]+)")
            location = host and (host .. location) or location
        end
        if attempt < self.MAX_REDIRECTS then
            opts.url = location
            return self:performRequest(opts, attempt + 1)
        end
    end

    if response == 1 then
        return { ok = status >= 200 and status < 300, status = status,
                 headers = response_headers }, table.concat(sink_table or {})
    end
    err_log("request failed", opts.url, tostring(status))
    return { ok = false, status = status,
             error = "Сеть недоступна или сервер не ответил ("
                 .. tostring(status) .. ")" },
        nil
end

-- Антибот: 498 — отдельная, человеческая ошибка (куки переэкспортировать).
local function antibot_guard(result)
    if result.status == 498 then
        return "антибот WBaaS не пустил (498): переэкспортируйте куки "
            .. "из браузера, User-Agent должен совпадать"
    end
    if result.status == 400 then
        return "сервер отверг запрос (400): схема тела строгая"
    end
    return result.error or ("HTTP " .. tostring(result.status))
end

-- query-строка из пар {имя, значение} (nil-значения пропускаются) —
-- общая для шлюза и site-API; повторяющиеся имена (ids, types) — списком
-- пар, НЕ через запятую
local function query_url(base, pairs_list)
    local parts = {}
    for _, pair in ipairs(pairs_list or {}) do
        if pair[2] ~= nil then
            parts[#parts + 1] = tostring(pair[1]) .. "="
                .. tostring(pair[2])
        end
    end
    return base .. (#parts > 0 and ("?" .. table.concat(parts, "&")) or "")
end

local function decode_json(self, body)
    local decoded, derr = self.json.decode(body)
    if decoded == nil then
        return { ok = false, error = "Некорректный ответ сервера: " .. tostring(derr) }
    end
    return { ok = true, data = decoded }
end

-- GET JSON по абсолютному URL (site-API). Шлюзовой getJSON ниже — тонкая
-- обёртка над этим.
function M:getJSONUrl(url, pairs_list)
    local result, body = self:performRequest({
        url = query_url(url, pairs_list), headers = self:base_headers() })
    if not result.ok then
        return { ok = false, status = result.status, error = antibot_guard(result) }
    end
    return decode_json(self, body)
end

function M:getJSON(path, pairs_list)
    return self:getJSONUrl(self.GATEWAY .. path, pairs_list)
end

-- PUT JSON по абсолютному URL. Ответ 200 бывает ПУСТЫМ (сохранение
-- прогресса отвечает 200 без тела) — decode только непустого тела.
function M:putJSONUrl(url, body_table)
    local body = self.json.encode(body_table)
    local result, resp_body = self:performRequest({
        url = url,
        method = "PUT",
        headers = self:base_headers({ ["Content-Type"] = "application/json" }),
        body = body,
    })
    if not result.ok then
        return { ok = false, status = result.status, error = antibot_guard(result) }
    end
    if resp_body == nil or resp_body == "" then
        return { ok = true, data = nil }
    end
    return decode_json(self, resp_body)
end

function M:postJSON(path, body_table)
    local url = self.GATEWAY .. path
    local body = self.json.encode(body_table)
    local result, resp_body = self:performRequest({
        url = url,
        method = "POST",
        headers = self:base_headers({ ["Content-Type"] = "application/json" }),
        body = body,
    })
    if not result.ok then
        return { ok = false, status = result.status, error = antibot_guard(result) }
    end
    return decode_json(self, resp_body)
end

-- POST CONTENT_ENDPOINT {"path": …} — СЫРОЙ ответ: тело бывает не только
-- JSON (манифест), но и text/html главы, image/png иллюстрации — decode
-- на вызывающей стороне. Lua-строки 8-битные, бинарные тела проходят
-- через ltn12.sink.table без порчи.
function M:postContent(path_param)
    local body = self.json.encode({ path = tostring(path_param or "") })
    local result, resp_body = self:performRequest({
        url = self.CONTENT_ENDPOINT,
        method = "POST",
        headers = self:base_headers({ ["Content-Type"] = "application/json" }),
        body = body,
    })
    if not result.ok then
        return { ok = false, status = result.status, error = antibot_guard(result) }
    end
    return { ok = true, body = resp_body or "", headers = result.headers }
end

-- ------------------------------------------------------------------
-- Каталог (platform_type — целое! WEB=2)
-- ------------------------------------------------------------------

-- POST /v2/elastic/search/books: {"query","limit","offset"} →
-- {books[], counters{total_count_read, total_count_audio}}.
-- Пустой query отдаёт дефолтную ленту.
function M:search(query, limit, offset)
    return self:postJSON("/v2/elastic/search/books", {
        query = tostring(query or ""),
        limit = tonumber(limit) or 20,
        offset = tonumber(offset) or 0,
    })
end

-- GET /v2/catalog/genre/list → data[]{id, name, genres[]{id, name,
-- parent_id, sef_url}}. Листинга книг по жанру в исследовании нет —
-- дерево служит справочником (названия/поджанры).
function M:genre_tree()
    local resp = self:getJSON("/v2/catalog/genre/list",
        { { "platform_type", self.PLATFORM_WEB } })
    if not resp.ok then return resp end
    return { ok = true, data = resp.data.data or {} }
end

-- GET /v1/catalog/page/all → pages[]{page_id: main|ebooks|audiobooks|
-- children|wb_bumaga, page_name, sef_url.slug}.
function M:pages()
    local resp = self:getJSON("/v1/catalog/page/all",
        { { "platform_type", self.PLATFORM_WEB } })
    if not resp.ok then return resp end
    return { ok = true, data = resp.data.pages or {} }
end

-- GET /v4/catalog/page/{page_id}/show_case → header + sections[].
function M:showcase(page_id)
    local resp = self:getJSON("/v4/catalog/page/"
        .. tostring(page_id or "main") .. "/show_case",
        { { "platform_type", self.PLATFORM_WEB } })
    if not resp.ok then return resp end
    return { ok = true, data = resp.data }
end

-- GET /v3/catalog/show_case/{section_id}?limit&offset — limit/offset
-- ОБЯЗАТЕЛЬНЫ, иначе objects приходит пустым (ловушка исследования).
function M:showcase_section(section_id, limit, offset)
    local resp = self:getJSON("/v3/catalog/show_case/" .. tostring(section_id),
        { { "limit", tonumber(limit) or 10 },
          { "offset", tonumber(offset) or 0 } })
    if not resp.ok then return resp end
    return { ok = true, data = resp.data.section or {} }
end

-- GET /v1/catalog/books/short?ids=…&limit&offset&book_type=1 — ids
-- ПОВТОРЯЮТСЯ (ids=a&ids=b); через запятую — МОЛЧИВЫЙ пустой результат.
function M:books_short(ids, book_type, limit, offset)
    local parts = {}
    local list = type(ids) == "table" and ids or { ids }
    for _, id in ipairs(list) do
        parts[#parts + 1] = { "ids", tostring(id) }
    end
    parts[#parts + 1] = { "limit", tonumber(limit) or 20 }
    parts[#parts + 1] = { "offset", tonumber(offset) or 0 }
    parts[#parts + 1] = { "book_type", tonumber(book_type) or 1 }
    local resp = self:getJSON("/v1/catalog/books/short", parts)
    if not resp.ok then return resp end
    return { ok = true, data = resp.data.data or {} }
end

-- GET /v5/catalog/book/{id} → data{model: text|audio, basket_id
-- (= шард обложки), cache_status}.
function M:book_meta(book_id)
    local resp = self:getJSON("/v5/catalog/book/" .. tostring(book_id), {})
    if not resp.ok then return resp end
    return { ok = true, data = resp.data.data or {} }
end

-- «Мои книги» — SITE-API, как окно /my-books сайта (HAR 2026-12-20):
-- GET /api/v2/catalog/book/my?book_type=book&category=0&limit=60
-- &sort_dir=2&sort_val=2&offset=0 → {total_objects, total_books,
-- total_audiobooks, counts_by_category, books[]}. Карточки books[] несут
-- files.parsed — путь полной публикации. Нужны JWT-куки
-- (wbid-sdk-access-token). Gateway-вариант /api/wb-api/v2/catalog/book/my
-- из исследования заменён: окно сайта ходит в site-API.
function M:my_books(o)
    o = o or {}
    return self:getJSONUrl(self.SITE_API .. "/v2/catalog/book/my", {
        { "book_type", o.book_type or "book" },
        { "category", tonumber(o.category) or 0 },   -- 0 = все; 1..4 — вкладки окна
        { "limit", tonumber(o.limit) or 60 },
        { "sort_dir", tonumber(o.sort_dir) or 2 },
        { "sort_val", tonumber(o.sort_val) or 2 },
        { "offset", tonumber(o.offset) or 0 },
    })
end

-- ------------------------------------------------------------------
-- Прогресс чтения (site-API, не шлюз; HAR v2/v3 2026-12-20)
-- ------------------------------------------------------------------

-- GET /api/v1/acc/bookshelf/book/{id}/progress → {progress_data:{cfi},
-- progress_percent (доля 0..1, 1 = дочитана), updated_at}.
function M:get_progress(book_id)
    return self:getJSONUrl(self.SITE_API
        .. "/v1/acc/bookshelf/book/" .. tostring(book_id or "")
        .. "/progress", {})
end

-- GET /api/v1/acc/bookshelf/book/{id} → {entries[]{bookshelf_category,
-- bookshelf_name, book_id}} — полки книги («Буду читать»/«Читаю»).
function M:bookshelf_book(book_id)
    return self:getJSONUrl(self.SITE_API
        .. "/v1/acc/bookshelf/book/" .. tostring(book_id or ""), {})
end

-- PUT /api/v1/acc/bookshelf/progress, тело {book_id, progress_data:{cfi},
-- progress_percent} — 200 с ПУСТЫМ телом. percent — доля 0..1
-- (1 = дочитана — так сайт помечает финальную страницу), cfi — EPUB CFI
-- относительно файла главы («cXXXX.html!/2/4/2/2»; сайт шлёт и элементные
-- уточнения «!/2/4/2/206[elemId]:1» — мы пишем старт главы).
function M:save_progress(book_id, cfi, percent)
    percent = tonumber(percent)
    if not percent or percent < 0 or percent > 1 then
        return { ok = false, error = "progress_percent — доля 0..1" }
    end
    cfi = tostring(cfi or "")
    if cfi == "" or cfi:find("%.html!") == nil then
        return { ok = false, error = "cfi — «файл_главы.html!/путь»" }
    end
    return self:putJSONUrl(self.SITE_API .. "/v1/acc/bookshelf/progress", {
        book_id = tostring(book_id or ""),
        progress_data = { cfi = cfi },
        progress_percent = percent,
    })
end

-- Маркеры карточек (Бесплатно/Новинка/...): data[]{id, text, bg_color}.
function M:markers()
    return self:getJSON("/v1/catalog/marker/all", {})
end

-- Обложка (webp) — по формуле исследования. СНАРУЖИ пока не используется
-- (вид-карточек у WB ещё не включён), декодер webp в хосте уже есть —
-- включение карточек разблокировано; оставлена для справки/отладки.
function M:cover_url(book_id, basket_id)
    local shard = string.format("%02d", tonumber(basket_id) or 1)
    return (self.BASKET_TMPL):format(shard)
        .. "/vol0/cover/p/" .. tostring(book_id) .. "/max.webp"
end

return M
