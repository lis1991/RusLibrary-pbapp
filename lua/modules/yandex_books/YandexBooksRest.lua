--[[
YandexBooksRest.lua — REST v5 клиент Яндекс Книг (api.bookmate.ru/api/v5).

Источник фактов: комплект исследования «Book services API» (2026-12-20) —
карта сообщества and-vin/yandex-books-bookmate-api (API.md + OpenAPI) с
живыми анонимными пробами; подробности и грабли — BOOK_SERVICES_API.md в
корне репозитория. Все перечисленные пути проверены анонимно (без токена
и cookies), 2026-12-20.

Факты сервера:
  - база https://api.bookmate.ru/api/v5 (зеркало api.bookmate.yandex.net);
    куки веб-сессии на этом хосте НЕ работают — только Auth-Token
    (OAuth y0_…), а каталог и так анонимный, поэтому клиент ходит без
    авторизации вовсе;
  - достаточно User-Agent мобильного клиента; Accept-Encoding НЕ ставим —
    C-хост распаковывает gzip сам (CURLOPT_ACCEPT_ENCODING);
  - редиректы обрабатываем вручную (location → абсолютный URL);
  - ошибки: 422/404 с телом {"error":{"code","message"}} или
    {"message","detail"} — сообщение показываем пользователю.

Здесь только ПУБЛИЧНОЕ (каталог, карточки, авторы, серии): личные данные
(библиотека, прогресс) требуют Auth-Token и живут в существующем
GraphQL-контуре веб-фронта.

Транспорт инъецируется (opts.https) — смок-тест гоняет модуль без сети.
]]
local https = require("ssl.https")
local ltn12 = require("ltn12")

local ybjson = require("yb_json")
local ATUtils_ok, ATUtils = pcall(require, "ATUtils")
local logger = ATUtils_ok and ATUtils.logger or nil
local ybjson_ok = ybjson ~= nil

local function err_log(...)
    if logger and logger.err then return logger.err("YB-REST:", ...) end
end

local M = {
    BASE = "https://api.bookmate.ru/api/v5",
    USER_AGENT = "okhttp/4.12.0",
    MAX_REDIRECTS = 5,
}
M.__index = M

function M:new(o)
    o = o or {}
    setmetatable(o, M)
    o._https = o.https or https
    o.json = o.json
        or (ATUtils_ok and ATUtils.json or nil)
        or (ybjson_ok and ybjson or nil)
    if not o.json then
        error("YandexBooksRest: не найден JSON-кодек (передайте opts.json)", 0)
    end
    return o
end

-- Человекочитаемое сообщение из тела ошибки REST v5 (формы:
-- {"error":{"message":…}} / {"message":…} / {"detail":…}).
local function rest_error_message(json_codec, body)
    if not body or body == "" or type(json_codec) ~= "table" then
        return nil
    end
    local ok, decoded = pcall(json_codec.decode, json_codec, body)
    if not ok or type(decoded) ~= "table" then return nil end
    local e = decoded.error
    if type(e) == "table" and (e.message or e.detail) then
        return tostring(e.message or e.detail)
    end
    if type(e) == "string" then return e end
    if decoded.message then return tostring(decoded.message) end
    if decoded.detail then return tostring(decoded.detail) end
    return nil
end

-- Ручные редиректы, как в YandexBooksClient.performRequest.
function M:performRequest(opts, attempt)
    attempt = attempt or 1
    local headers = {}
    for k, v in pairs(opts.headers or {}) do headers[k] = v end
    headers["User-Agent"] = headers["User-Agent"] or self.USER_AGENT

    local sink, sink_table = ltn12.sink.table({})
    local request = {
        url = opts.url,
        method = opts.method or "GET",
        headers = headers,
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

-- JSON GET {BASE}{path}: { ok, data } | { ok = false, status?, error }
function M:getJSON(path)
    local result, body = self:performRequest({ url = self.BASE .. path })
    if not result.ok then
        return { ok = false, status = result.status,
                 error = rest_error_message(self.json, body)
                     or result.error
                     or ("HTTP " .. tostring(result.status)) }
    end
    local decoded, err = self.json.decode(body)
    if decoded == nil then
        return { ok = false, error = "Некорректный ответ сервера: " .. tostring(err) }
    end
    return { ok = true, data = decoded }
end

-- ------------------------------------------------------------------
-- Каталог: темы/жанры (анонимно)
-- ------------------------------------------------------------------

-- GET /catalog → {"topics":[…]}: topics[].uuid, .title, .slug,
-- .subtopics[] (у подтем свой uuid).
function M:catalog()
    local resp = self:getJSON("/catalog")
    if not resp.ok then return resp end
    local topics = resp.data and resp.data.topics or {}
    return { ok = true, data = topics }
end

-- GET /topics/{uuid}/books?page&per_page (аудиоверсия — audiobooks=true).
function M:topic_books(uuid, page, per_page, audiobooks)
    local tail = audiobooks and "audiobooks" or "books"
    local q = ("?page=%d&per_page=%d"):format(tonumber(page) or 1,
        tonumber(per_page) or 20)
    return self:getJSON("/topics/" .. tostring(uuid) .. "/" .. tail .. q)
end

-- ------------------------------------------------------------------
-- Карточки (анонимно): books/{uuid}, audiobooks/{uuid}, series/{uuid}
-- ------------------------------------------------------------------

-- GET /books/{uuid} → {"book":{…}}: title, authors (СТРОКА),
-- authors_objects[], annotation, cover.large, readers_count,
-- series_list, topics[], paper_pages, age_restriction, can_be_read,
-- document_uuid, subscription_level.
function M:book(uuid)
    local resp = self:getJSON("/books/" .. tostring(uuid))
    if not resp.ok then return resp end
    return { ok = true, data = resp.data and resp.data.book or nil }
end

-- GET /audiobooks/{uuid} → карточка аудио (duration, narrators,
-- document_uuid); маппинг в карточку экрана делает вызывающий.
function M:audiobook(uuid)
    return self:getJSON("/audiobooks/" .. tostring(uuid))
end

-- GET /series/{uuid} → {"series":{…}}: title, parts_count, description,
-- authors[], cover.large, topics[].
function M:series(uuid)
    return self:getJSON("/series/" .. tostring(uuid))
end

-- GET /series/{uuid}/parts?from=1&order=asc → {"parts":[
--   {position, position_label, resource:<полная карточка>, resource_type, uuid}]}
function M:series_parts(uuid, from, order)
    local q = ("?from=%d&order=%s"):format(tonumber(from) or 1,
        order == "desc" and "desc" or "asc")
    local resp = self:getJSON("/series/" .. tostring(uuid) .. "/parts" .. q)
    if not resp.ok then return resp end
    return { ok = true, data = resp.data and resp.data.parts or {} }
end

-- ------------------------------------------------------------------
-- Авторы и циклы (анонимно)
-- ------------------------------------------------------------------

-- GET /authors/{uuid}/books?role=…&page&per_page. role ОБЯЗАТЕЛЕН:
-- author|translator|narrator|illustrator|publisher — без него 422.
function M:author_books(uuid, role, page, per_page)
    role = role or "author"
    local q = ("?role=%s&page=%d&per_page=%d"):format(role,
        tonumber(page) or 1, tonumber(per_page) or 20)
    return self:getJSON("/authors/" .. tostring(uuid) .. "/books" .. q)
end

-- GET /authors/{uuid}/grouped_works → {"grouped_works":[
--   {role, works:[<полные карточки>]}]} — произведения автора по циклам.
function M:author_grouped_works(uuid)
    local resp = self:getJSON("/authors/" .. tostring(uuid) .. "/grouped_works")
    if not resp.ok then return resp end
    return { ok = true, data = resp.data and resp.data.grouped_works or {} }
end

-- ------------------------------------------------------------------
-- Прочее публичное
-- ------------------------------------------------------------------

-- GET /popular_searches/{lang}?page=1 → popular_searches.resources[]
-- {title, url, deeplink} — сиды для поисковой строки.
function M:popular_searches(lang)
    local resp = self:getJSON("/popular_searches/"
        .. tostring(lang or "ru") .. "?page=1")
    if not resp.ok then return resp end
    return { ok = true,
             data = resp.data and resp.data.popular_searches or nil }
end

-- GET /comicbooks/{uuid}/related_books → {"books":[…]}.
function M:comicbook_related(uuid)
    local resp = self:getJSON("/comicbooks/" .. tostring(uuid) .. "/related_books")
    if not resp.ok then return resp end
    return { ok = true, data = resp.data and resp.data.books or {} }
end

return M
