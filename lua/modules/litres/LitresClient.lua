--[[
LitresClient.lua — клиент ЛитРес (foundation JSON API) для Rus.Library.

Источник фактов: комплект исследования «Book services API» (2026-12-20),
живые пробы анонимных вызовов и вызовов с SID пользователя; подробности и
грабли — BOOK_SERVICES_API.md в корне репозитория. Ключевое:
  - база https://api.litres.ru/foundation/api; заголовки веб-фронта
    обязательны (App-Id: 115, Client-host, ui-currency, accept-version: 2);
  - сессия — sid: из POST /auth/login {login,password} или из куки SID
    браузера (Netscape-файл); sid кладётся и в Cookie (www.litres.ru),
    и в заголовок Session-Id (api.litres.ru);
  - /search: параметр types ПОВТОРЯЕТСЯ (types=a&types=b); запятая даёт
    422 ParamValidationError;
  - ответ всегда {"status":N,"error":…,"payload":…}: в /search книга
    завёрнута в {type, instance}, в фасетах и жанровых листингах — прямо
    в payload.data[];
  - o=new без languages отдаёт 500 — новинки запрашиваем с languages=ru;
  - файлы книги: GET /arts/{id}/files → список; ссылка —
    GET /arts/files/{file_id}/link (без подписи может быть 422: подпись
    timestamp:md5 берём из заголовка Drm3-Key ответа GET /arts/{id});
    по подписанной ссылке CDN качается АНОНИМНО (куки не отправлять);
  - личный контур (HAR сайта v1-v4 2026-12-20): «Мои книги» —
    GET /users/me/arts?limit=24 (+ вкладки in-progress/finished/archive);
    пагинация КУРСОРНАЯ — pagination.next_page содержит after=…,
    курсор передаётся КАК ЕСТЬ (повторное кодирование ломает %2B);
    в карточках списков лежат личные поля read_percent (0..100),
    is_finished, purchased_at, my_art_status; позиция чтения —
    GET /users/me/arts/{art}/fb3/autobookmark?is_epub=false
    (percent 0..100, дробный; xpointer); «прочитана» —
    PUT /users/{user_id}/arts/{art}/finish → 204 (id — из /users/me).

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
    if logger and logger.err then return logger.err("Litres:", ...) end
end

local M = {
    API = "https://api.litres.ru/foundation/api",
    SITE = "https://www.litres.ru",
    COVER_HOST = "https://cdn.litres.ru",
    USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
        .. "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36",
    MAX_REDIRECTS = 5,
    -- types для /search: повторяющимися параметрами, НЕ через запятую
    SEARCH_TYPES = { "text_book", "audiobook" },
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
        error("LitresClient: не найден JSON-кодек (передайте opts.json)", 0)
    end
    if o.cookies_text and not o.sid then
        o.sid = self.sid_from_cookies_text(o.cookies_text)
    end
    if o.cookies_file and not o.sid then
        local file = io.open(o.cookies_file, "r")
        if file then
            local text = file:read("*a") or ""
            file:close()
            o.sid = self.sid_from_cookies_text(text)
        end
    end
    return o
end

-- SID из Netscape cookies.txt (www.litres.ru): строка с кукой SID.
function M.sid_from_cookies_text(text)
    if not text or text == "" then return nil end
    if ybcookies_ok and ybcookies.parse_text then
        for _, c in ipairs(ybcookies.parse_text(text)) do
            if c.name == "SID" and c.value and c.value ~= "" then
                return c.value
            end
        end
        return nil
    end
    -- запасной разбор: 7 таб-полей Netscape-строки
    for line in (text):gmatch("[^\r\n]+") do
        if line:sub(1, 10) == "#HttpOnly_" then line = line:sub(11) end
        if line:sub(1, 1) ~= "#" and line ~= "" then
            local parts = {}
            for field in line:gmatch("[^\t]+") do
                parts[#parts + 1] = field
            end
            if #parts == 7 and parts[6] == "SID" and parts[7] ~= "" then
                return parts[7]
            end
        end
    end
    return nil
end

function M:has_session()
    return self.sid ~= nil and self.sid ~= ""
end

-- percent-encode значения query (как YandexBooksCatalog:percent_encode)
local function percent_encode(text)
    return (tostring(text):gsub("[^%w%-%._~]", function(ch)
        return string.format("%%%02X", string.byte(ch))
    end))
end

-- query из списка пар {name, value}: повторяющиеся параметры сохраняются
local function build_query(pairs_list)
    local parts = {}
    for _, pair in ipairs(pairs_list) do
        if pair[2] ~= nil then
            parts[#parts + 1] = percent_encode(pair[1])
                .. "=" .. percent_encode(pair[2])
        end
    end
    return #parts > 0 and ("?" .. table.concat(parts, "&")) or ""
end

-- Заголовки запроса: базовые фронтовые + сессия. На api.litres.ru —
-- Session-Id, на www.litres.ru — Cookie: SID (если есть).
function M:headers_for(url, extra)
    local headers = {
        ["Accept"] = "application/json, text/plain, */*",
        ["User-Agent"] = self.USER_AGENT,
        ["App-Id"] = "115",
        ["Client-host"] = "www.litres.ru",
        ["Ui-Language-Code"] = "ru",
        ["ui-currency"] = "RUB",
        ["accept-version"] = "2",
    }
    if self:has_session() then
        if url:find("api%.litres%.ru", 1, false) then
            headers["Session-Id"] = self.sid
        elseif url:find("litres%.ru", 1, false) then
            headers["Cookie"] = "SID=" .. self.sid
        end
    end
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

-- Разбор {"status":N,"error":…,"payload":{...}}: payload.data либо сам
-- payload (у /collections рядом с data лежат pagination/counters).
function M:unwrap(j)
    if type(j) ~= "table" then
        return nil, "некорректный ответ сервера"
    end
    if type(j.error) == "table" then
        local e = j.error
        local message = e.title or e.detail or e.message
        return nil, message and tostring(message)
            or ("ошибка API (" .. tostring(j.status) .. ")")
    end
    local payload = j.payload
    if type(payload) ~= "table" then return nil, "в ответе нет payload" end
    if payload.data ~= nil then return payload.data, nil end
    return payload, nil
end

-- GET {API}{path}?query — JSON API: { ok, data, raw } | { ok = false, … }
function M:apiGET(path, pairs_list)
    local url = self.API .. path .. build_query(pairs_list or {})
    local result, body = self:performRequest({
        url = url, headers = self:headers_for(url) })
    if not result.ok then
        return { ok = false, status = result.status,
                 error = result.error
                     or ("HTTP " .. tostring(result.status)) }
    end
    local decoded, derr = self.json.decode(body)
    if decoded == nil then
        return { ok = false, error = "Некорректный ответ сервера: " .. tostring(derr) }
    end
    local data, err = self:unwrap(decoded)
    if data == nil then
        return { ok = false, status = decoded.status, error = err }
    end
    return { ok = true, data = data, raw = decoded }
end

-- ------------------------------------------------------------------
-- Вход (логин/пароль) — POST /auth/login → payload.data.sid
-- ------------------------------------------------------------------

function M:login(login, password)
    local url = self.API .. "/auth/login"
    local body = self.json.encode({ login = tostring(login),
                                    password = tostring(password) })
    local result, resp_body = self:performRequest({
        url = url,
        method = "POST",
        headers = self:headers_for(url, { ["Content-Type"] = "application/json" }),
        body = body,
    })
    if not result.ok then
        return nil, "HTTP " .. tostring(result.status)
            .. (result.error and (" (" .. result.error .. ")") or "")
    end
    local decoded = self.json.decode(resp_body)
    if type(decoded) ~= "table"
        or type(decoded.payload) ~= "table"
        or type(decoded.payload.data) ~= "table"
        or not decoded.payload.data.sid then
        return nil, "сервер не вернул sid (проверьте логин и пароль)"
    end
    self.sid = decoded.payload.data.sid
    return self.sid
end

-- ------------------------------------------------------------------
-- Поиск (types ПОВТОРАМИ — фикс 422)
-- ------------------------------------------------------------------

-- Результат: список {type=…, instance=…} (книга внутри instance).
function M:search(q, types, limit, offset)
    local params = { { "q", q }, { "limit", limit or 20 },
                     { "offset", offset or 0 } }
    for _, t in ipairs(types or self.SEARCH_TYPES) do
        params[#params + 1] = { "types", t }  -- ТОЛЬКО повторами
    end
    return self:apiGET("/search", params)
end

-- Книги (text_book) поиска: список instance.
function M:search_books(q, limit, offset)
    local resp = self:search(q, { "text_book" }, limit, offset)
    if not resp.ok then return resp end
    local out = {}
    for _, item in ipairs(resp.data or {}) do
        if item.type == "text_book" and type(item.instance) == "table" then
            out[#out + 1] = item.instance
        end
    end
    return { ok = true, data = out }
end

-- ------------------------------------------------------------------
-- Ленты каталога (фасеты): книга лежит прямо в payload.data[]
-- ------------------------------------------------------------------

-- o=new без languages=ru отдаёт 500 (проверено 2026-12-20) — поэтому
-- новинки запрашиваются с languages=ru.
function M:facets(o, limit, offset, languages, genres)
    local params = { { "o", o or "popular" }, { "limit", limit or 20 },
                     { "offset", offset or 0 }, { "is_for_pda", "false" } }
    if languages then params[#params + 1] = { "languages", languages } end
    if genres then params[#params + 1] = { "genres", tostring(genres) } end
    return self:apiGET("/arts/facets", params)
end

function M:popular(limit, offset)
    return self:facets("popular", limit, offset)
end

function M:novelties(limit, offset)
    return self:facets("new", limit, offset, "ru")
end

-- ------------------------------------------------------------------
-- Жанры и книги жанра
-- ------------------------------------------------------------------

-- GET /genres → payload.data[]: {id, name, is_root, arts_count, url,
-- subgenres[], cover_url}.
function M:genres(limit, offset)
    return self:apiGET("/genres",
        { { "limit", limit or 100 }, { "offset", offset or 0 } })
end

-- GET /genres/{id}/arts/facets — книги жанра.
function M:genre_books(genre_id, o, limit, offset)
    return self:apiGET("/genres/" .. tostring(genre_id) .. "/arts/facets",
        { { "o", o or "popular" }, { "limit", limit or 20 },
          { "offset", offset or 0 }, { "is_for_pda", "false" },
          { "show_unavailable", "false" } })
end

-- ------------------------------------------------------------------
-- Подборки: {ok, data=список, pagination, counters}
-- ------------------------------------------------------------------

function M:collections(limit, offset)
    local resp = self:apiGET("/collections",
        { { "limit", limit or 20 }, { "offset", offset or 0 } })
    if not resp.ok then return resp end
    local raw = resp.raw and resp.raw.payload or {}
    return { ok = true, data = resp.data or {},
             pagination = raw.pagination or {},
             counters = raw.counters or {} }
end

-- ------------------------------------------------------------------
-- Карточка, файлы, ссылки
-- ------------------------------------------------------------------

-- GET /arts/{id}: { ok, data=<карточка>, headers } — заголовок Drm3-Key
-- нужен для подписи ссылок на файлы (см. file_link).
function M:art(art_id)
    local url = self.API .. "/arts/" .. tostring(art_id)
    local result, body = self:performRequest({
        url = url, headers = self:headers_for(url) })
    if not result.ok then
        return { ok = false, status = result.status,
                 error = result.error or ("HTTP " .. tostring(result.status)) }
    end
    local decoded = self.json.decode(body)
    if decoded == nil then
        return { ok = false, error = "Некорректный ответ сервера" }
    end
    local data, err = self:unwrap(decoded)
    if data == nil then
        return { ok = false, status = decoded.status, error = err }
    end
    return { ok = true, data = data, headers = result.headers }
end

-- GET /arts/{id}/files → список файлов: {id, filename, mime, pages,
-- size, seconds, ...}.
function M:art_files(art_id)
    return self:apiGET("/arts/" .. tostring(art_id) .. "/files", {})
end

-- Подпись из заголовка Drm3-Key ответа GET /arts/{id}: "timestamp:md5".
function M:drm_params(art_id)
    local resp = self:art(art_id)
    if not resp.ok then return {} end
    local key = type(resp.headers) == "table"
        and (resp.headers["Drm3-Key"] or resp.headers["drm3-key"]) or nil
    if not key then return {} end
    local ts, md5 = tostring(key):match("^(%d+):(.+)$")
    if ts and md5 and md5 ~= "" then
        return { timestamp = ts, md5 = md5 }
    end
    return {}
end

-- GET /arts/files/{file_id}/link → payload.data.link (ссылка на CDN,
-- качается анонимно). Без подписи сервер может ответить 422 — тогда
-- берём Drm3-Key из карточки art_id и повторяем.
function M:file_link(file_id, resource, is_trial, art_id)
    local params = { { "is_trial", is_trial and "true" or "false" } }
    if resource then params[#params + 1] = { "resource", resource } end
    local link, err = self:_file_link_request(file_id, params)
    if link == nil and art_id then
        local drm = self:drm_params(art_id)
        if drm.timestamp and drm.md5 then
            params[#params + 1] = { "timestamp", drm.timestamp }
            params[#params + 1] = { "md5", drm.md5 }
            link, err = self:_file_link_request(file_id, params)
        end
    end
    if link == nil then
        return { ok = false, error = err or "не удалось получить ссылку" }
    end
    return { ok = true, link = link }
end

function M:_file_link_request(file_id, params)
    local url = self.API .. "/arts/files/" .. tostring(file_id) .. "/link"
        .. build_query(params)
    local result, body = self:performRequest({
        url = url, headers = self:headers_for(url) })
    if result.status == 422 then
        return nil, "нужна подпись (422)"
    end
    if not result.ok then
        return nil, result.error or ("HTTP " .. tostring(result.status))
    end
    local decoded = self.json.decode(body)
    if type(decoded) ~= "table" or type(decoded.payload) ~= "table"
        or type(decoded.payload.data) ~= "table" then
        return nil, "в ответе нет ссылки"
    end
    return decoded.payload.data.link, nil
end

-- Свой профиль по SID: GET /users/me/detailed (списки покупок research
-- не покрывает — см. BOOK_SERVICES_API.md).
function M:me()
    return self:apiGET("/users/me/detailed", {})
end

-- id пользователя: GET /users/me → payload.data.id — нужен для PUT finish.
-- Кешируется: аккаунт в сессии не меняется.
function M:me_id()
    if self._user_id then
        return { ok = true, id = self._user_id }
    end
    local resp = self:apiGET("/users/me", {})
    if not resp.ok or type(resp.data) ~= "table" then
        return { ok = false, error = resp.error or "в ответе нет профиля" }
    end
    if not tonumber(resp.data.id) then
        return { ok = false, error = "в профиле нет id" }
    end
    self._user_id = resp.data.id
    return { ok = true, id = self._user_id }
end

-- «Мои книги» (личный контур, HAR v1 2026-12-20): список книг аккаунта.
-- list = "purchased" | "in_progress" | "finished" | "archive" (вкладки
-- окна /my-books сайта). Пагинация курсорная: сервер возвращает
-- pagination.next_page вида "/api/users/me/arts?limit=24&after=PmR0…%2B…" —
-- курсор (после=…) передаётся в след. вызов КАК ЕСТЬ, без повторного
-- процент-кодирования (build_query искажает %2B → %252B). Ответ:
-- { ok, data = карточки[], next_after } — next_after готов к передаче.
function M:my_arts(list, o)
    o = o or {}
    local tail
    if list == "in_progress" then
        tail = "/users/me/arts/in-progress?art_groups=0&limit="
            .. tostring(tonumber(o.limit) or 10)
    else
        tail = "/users/me/arts"
        if list == "finished" or list == "archive" then
            tail = tail .. "/" .. list
        end
        tail = tail .. "?limit=" .. tostring(tonumber(o.limit) or 24)
    end
    local after = tostring(o.after or "")
    if after ~= "" then
        -- курсор уже закодирован сервером — appended вербатимно
        tail = tail .. "&after=" .. after
    end
    local url = self.API .. tail
    local result, body = self:performRequest({
        url = url, headers = self:headers_for(url) })
    if not result.ok then
        return { ok = false, status = result.status,
                 error = result.error
                     or ("HTTP " .. tostring(result.status)) }
    end
    local decoded, derr = self.json.decode(body)
    if type(decoded) ~= "table" or type(decoded.payload) ~= "table" then
        return { ok = false, error = "Некорректный ответ сервера: "
            .. tostring(derr) }
    end
    local data, err = self:unwrap(decoded)
    if data == nil then
        return { ok = false, status = decoded.status, error = err }
    end
    local next_after
    local pag = decoded.payload.pagination
    local np = type(pag) == "table" and pag.next_page or nil
    if type(np) == "string" then
        next_after = np:match("after=([^&]+)")
    end
    return { ok = true, data = data, next_after = next_after }
end

-- Позиция чтения: GET /users/me/arts/{art}/fb3/autobookmark?is_epub=false
-- → {id, xpointer ("/1/3/42/1.314"), percent (0..100, дробный 66.0),
-- created_at, version, device_name, is_epub:false}. Прогресс пишет сам
-- сайт на страницах чтения — приложение его только ЧИТАЕТ.
function M:progress(art_id)
    return self:apiGET("/users/me/arts/" .. tostring(art_id)
        .. "/fb3/autobookmark", { { "is_epub", "false" } })
end

-- «Прочитана» (HAR v4 2026-12-20): PUT /users/{user_id}/arts/{art}/finish
-- → 200/204 с ПУСТЫМ телом. user_id — из GET /users/me (кеш).
function M:finish(art_id)
    if not self._user_id then
        local me = self:me_id()
        if not me.ok then
            return { ok = false, error = me.error
                or "не удалось получить id пользователя (вход?)" }
        end
    end
    local url = self.API .. "/users/" .. tostring(self._user_id)
        .. "/arts/" .. tostring(art_id) .. "/finish"
    local result = self:performRequest({
        url = url, method = "PUT", headers = self:headers_for(url) })
    if not result.ok then
        return { ok = false, status = result.status,
                 error = result.error
                     or ("HTTP " .. tostring(result.status)) }
    end
    return { ok = true, data = nil }
end

-- Обложка: cover_url в ответах — путь относительно cdn.litres.ru
-- (/pub/c/cover/75280296.png).
function M:cover_url(path)
    if not path or path == "" then return nil end
    if path:sub(1, 4) == "http" then return path end
    return self.COVER_HOST .. path
end

-- Скачивание по готовому URL (подписанная ссылка CDN): байты без кук —
-- куки в запрос к CDN не отправлять, они сбивают подпись.
function M:download_url(url)
    local result, body = self:performRequest({ url = url })
    if not result.ok then
        return { ok = false, status = result.status,
                 error = result.error or ("HTTP " .. tostring(result.status)) }
    end
    return { ok = true, data = body, headers = result.headers }
end

-- Строка авторов из persons (role=author первыми).
function M.persons_authors(persons)
    if type(persons) ~= "table" then return nil end
    local authors, others = {}, {}
    for _, p in ipairs(persons) do
        local name = p and (p.full_name or p.name)
        if name and name ~= "" then
            if p.role == "author" then
                authors[#authors + 1] = name
            else
                others[#others + 1] = name
            end
        end
    end
    local out = table.concat(authors, ", ")
    if out == "" and #others > 0 then out = table.concat(others, ", ") end
    return out ~= "" and out or nil
end

return M
