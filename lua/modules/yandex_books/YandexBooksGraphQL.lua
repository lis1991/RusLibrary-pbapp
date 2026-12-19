--[[
YandexBooksGraphQL.lua — GraphQL-клиент Яндекс Книг (фаза 2: поиск и доступ).

Особенности сервера (установлены по HAR и живым захватам 2026-12-15/16):
  - POST https://books.yandex.ru/node-api/p-graphql/ — основной эндпоинт,
    тело с extensions.clientLibrary (как у @apollo/client 4.x);
  - POST https://books.yandex.ru/node-api/bff-graphql-api/ — для операций
    с директивой @bff (RootPreload); Apollo-Require-Preflight и extensions
    НЕ требуются (проверено живым POST 2026-12-16);
  - POST https://books.yandex.ru/graphql-proxy — операции из раздела
    «Мои книги» сайта (GetUserLibrary); x-csrf-token НЕ требуется
    (проверено живым POST без него, 2026-12-16).
  - БЕЛЫЙ СПИСОК: принимаются только тексты операций сайта, сверка
    байт-в-байт ("Whitelist: query not found"). Тексты — в yb_ops.lua,
    менять их нельзя. Интроспекция закрыта этим же списком.
  - Заголовки: только Content-Type + Cookie; кастомные заголовки не
    требуются сервером и создают лишние риски на шиме читалки.

Модуль делегирует HTTP транспорту YandexBooksClient (cookies, UA,
редиректы уже там), поэтому создаётся поверх него:
  local gql = GraphQL.new{ http_client = YandexBooksClient.new{…} }

Методы (всё проверено живыми запросами, фикстуры — tests/fixtures):
  :search(text, cursor)  — поисковая выдача (книги/аудио/серии/полки),
                           курсор следующей страницы в поле cursor;
  :search_tabs(text)     — подтипы выдачи (Книги/Аудиокниги/Авторы…);
  :auth_state()          — RootPreload@bff: authenticated, sessionStatus,
                           login (нужен для URL «Моих авторов»).
  :library(login, params)— «Мои книги» (GetUserLibrary на graphql-proxy):
                           постранично шагом step (у сайта 20); cursor —
                           НЕПРОЗРАЧНЫЙ токен сервера (строка-JSON, не
                           число! передаётся обратно как есть); в HAR от
                           2026-12-15 был числом "40" — модуль не зависит
                           от формата. Конец списка — cursor == "".

Каталог и «Мои авторы» через GraphQL недоступны (эти операции сайт
шлёт только с сервера) — их берут из SSR-страниц (yb_ssr.lua).
]]
local ybjson = require("yb_json")
local ybcookies = require("yb_cookies")
local ops = require("yb_ops")
local ybssr = require("yb_ssr")

local ATUtils_ok, ATUtils = pcall(require, "ATUtils")
local logger = ATUtils_ok and ATUtils.logger or nil

local M = {
    P_GRAPHQL = "https://books.yandex.ru/node-api/p-graphql/",
    P_BFF = "https://books.yandex.ru/node-api/bff-graphql-api/",
    P_PROXY = "https://books.yandex.ru/graphql-proxy",
    ORIGIN = "https://books.yandex.ru",
    APOLLO_EXT = { clientLibrary = { name = "@apollo/client", version = "4.0.12" } },
}
M.__index = M

-- Названия операций -> особый эндпоинт (остальные — по директиве @bff
-- в тексте или p-graphql по умолчанию).
local OPS_ENDPOINT = {
    GetUserLibrary = "https://books.yandex.ru/graphql-proxy",
}

function M:new(o)
    o = o or {}
    setmetatable(o, M)
    o.http = o.http_client
        or error("YandexBooksGraphQL: нужен opts.http_client (YandexBooksClient)", 0)
    return o
end

local function endpoint_for(op_name, query_text)
    if OPS_ENDPOINT[op_name] then return OPS_ENDPOINT[op_name] end
    if query_text:find("@bff", 1, true) then
        return M.P_BFF
    end
    return M.P_GRAPHQL
end

-- Ядро: выполнить операцию из yb_ops с переменными.
-- Возвращает { ok, data } | { ok = false, status?, error, errors? }
function M:gql(op_name, variables)
    local query_text = ops[op_name]
    if not query_text then
        return { ok = false, error = "неизвестная операция " .. tostring(op_name) }
    end
    local endpoint = endpoint_for(op_name, query_text)

    -- Тело: extensions (@apollo/client) шлём ТОЛЬКО на p-graphql —
    -- именно такие комбинации проверены живым сервером 2026-12-16
    -- (bff и graphql-proxy отвечают 200 без extensions).
    local payload = {
        operationName = op_name,
        variables = variables or {},
        query = query_text,
    }
    if endpoint == M.P_GRAPHQL then payload.extensions = M.APOLLO_EXT end
    local body = ybjson.encode(payload)
    if not body then
        return { ok = false, error = "не удалось закодировать тело запроса" }
    end

    -- Минимум заголовков: Content-Type + Cookie (кладёт транспорт).
    -- Проверено живым сервером: Origin/Referer/Accept/App-Language/
    -- Apollo-Require-Preflight/x-csrf-token не требуются ни на одном
    -- из трёх эндпоинтов; лишние заголовки — лишние точки отказа на
    -- шиме читалки (см. комментарий в YandexBooksClient.performRequest).
    local headers = {
        ["Content-Type"] = "application/json",
    }

    local result, resp_body = self.http:performRequest({
        url = endpoint,
        method = "POST",
        headers = headers,
        body = body,
    })
    if not result.ok then
        -- Тело ошибки показываем в сообщении и в журнал: с устройства
        -- (лог atsync, 2026-12-16) пришёл bff-400 с телом 121 байт,
        -- которое нигде не сохранялось — причина осталась невидимой.
        -- В журнал и в текст ошибки идут первые 200 байт тела.
        local snippet = tostring(resp_body or "")
        snippet = snippet:gsub("[\r\n\t]+", " "):sub(1, 200)
        if logger and logger.err then
            logger.err("YandexBooks:", "GraphQL", op_name, "->",
                tostring(result.status), snippet ~= "" and snippet or "(тела нет)")
        end
        return { ok = false, status = result.status,
                 error = result.error
                     or ("HTTP " .. tostring(result.status)
                         .. (snippet ~= "" and (": " .. snippet) or "")) }
    end

    local decoded, derr = ybjson.decode(resp_body)
    if decoded == nil then
        return { ok = false, error = "некорректный JSON в ответе: " .. tostring(derr) }
    end
    if type(decoded.errors) == "table" and #decoded.errors > 0 then
        local messages = {}
        for i, e in ipairs(decoded.errors) do
            messages[i] = type(e) == "table" and tostring(e.message) or tostring(e)
        end
        return { ok = false, status = result.status,
                 error = "GraphQL: " .. table.concat(messages, "; ") }
    end
    if type(decoded.data) ~= "table" then
        return { ok = false, error = "в ответе нет поля data" }
    end
    return { ok = true, data = decoded.data }
end

-- ------------------------------------------------------------------
-- Поиск (живо проверен, fixture search.json — реальный ответ)
-- ------------------------------------------------------------------

-- search.page -> список книг/серии/полки (yb_ssr.book_brief одинаков
-- для SSR-витрин и поисковой выдачи)
function M:search(text, cursor)
    if not text or text:gsub("%s", "") == "" then
        return { ok = false, error = "пустой поисковый запрос" }
    end
    local resp = self:gql("Search", {
        search = tostring(text),
        cursor = cursor or "",
        noMisspell = false,
    })
    if not resp.ok then return resp end
    local search = resp.data.search
    if type(search) ~= "table" then
        return { ok = false, error = "в ответе нет search" }
    end
    local items = {}
    for _, item in ipairs(search.page or {}) do
        local brief = ybssr.book_brief(item)
        if brief then items[#items + 1] = brief end
    end
    -- cursor вида "1,25" — пропускать его как «первую страницу» не нужно:
    -- пустой cursor у сайта означает конец выдачи
    return { ok = true, items = items, cursor = search.cursor, raw = search }
end

-- Подтипы выдачи: {filter_type=…} список (КНИГИ/АУДИОКНИГИ/…)
function M:search_tabs(text)
    local resp = self:gql("SearchTabs", {
        search = tostring(text or ""),
        noMisspell = false,
    })
    if not resp.ok then return resp end
    local tabs = resp.data.searchTabs
    local filter_types = {}
    if type(tabs) == "table" and type(tabs.rankedFilter) == "table" then
        for _, f in ipairs(tabs.rankedFilter) do
            filter_types[#filter_types + 1] = f.filterType
        end
    end
    return { ok = true, filter_types = filter_types }
end

-- ------------------------------------------------------------------
-- Доступ (RootPreload@bff — работает и с обычными cookies сессии)
-- ------------------------------------------------------------------

function M:auth_state()
    local resp = self:gql("RootPreload", {})
    if not resp.ok then return resp end
    local meta = resp.data.userMeta or {}
    local profile = resp.data.userProfile or {}
    return {
        ok = true,
        authenticated = meta.authenticated == true,
        session_status = meta.sessionStatus,
        login = profile.login,
        name = profile.name,
        profile_id = profile.id,
    }
end

-- ------------------------------------------------------------------
-- Библиотека («Мои книги», страница /@me/books/all)
-- GetUserLibrary на /graphql-proxy. Хват из HAR v2 (2026-12-15) и
-- живого POST (2026-12-16): params = {cursor, step=20, contentFilter,
-- state}; cursor — НЕПРОЗРАЧНЫЙ токен сервера (строка; в HAR был
-- числом "40", живой сервер вернул JSON-токен) — проходит туда-обратно
-- без интерпретации; конец списка — "". csrf не нужен (см. шапку).
-- Элемент page: {__typename, availability{state{__typename,...}},
-- progress{inLibrary, finished, progress}, book{uuid, initUuid, name,
-- authors[{name, hidden, roles}...], cover, ...}, readersCount}.
-- ------------------------------------------------------------------

function M:library(user_login, params)
    params = params or {}
    local resp = self:gql("GetUserLibrary", {
        userLogin = tostring(user_login or ""),
        params = {
            cursor = tostring(params.cursor or ""),
            step = tonumber(params.step) or 20,
            contentFilter = params.contentFilter, -- nil | "TEXTBOOK" | ...
            state = params.state or "ALL",        -- ALL | OPENED
        },
    })
    if not resp.ok then return resp end

    local user = type(resp.data) == "table" and resp.data.user or nil
    local books = user and type(user.library) == "table"
        and type(user.library.books) == "table" and user.library.books or nil
    if not books then
        return { ok = false, error = "в ответе нет user.library.books" }
    end
    local page = type(books.page) == "table" and books.page or {}

    local items = {}
    for _, it in ipairs(page) do
        local book = type(it.book) == "table" and it.book or nil
        if book and (book.initUuid or book.uuid) then
            local authors = {}
            if type(book.authors) == "table" then
                for _, a in ipairs(book.authors) do
                    if type(a) == "table" and a.name and a.name ~= ""
                        and not a.hidden then
                        authors[#authors + 1] = a.name
                    end
                end
            end
            local avail = type(it.availability) == "table"
                and type(it.availability.state) == "table"
                and it.availability.state.__typename or nil
            local prog = type(it.progress) == "table" and it.progress or {}
            local p = tonumber(prog.progress) or 0
            items[#items + 1] = {
                kind = it.__typename or "TextBook",
                uuid = book.initUuid or book.uuid,
                name = book.name or "?",
                authors = #authors > 0 and table.concat(authors, ", ") or nil,
                available = avail == "Available",
                finished = prog.finished == true,
                -- progress — доля 0..1; в бейдж переводим только осмысленное
                percent = (p > 0 and p < 1) and math.floor(p * 100 + 0.5) or nil,
                in_library = prog.inLibrary ~= false,
                -- адрес обложки (FBook несёт cover.url) — для вида-карточек
                cover_url = (type(book.cover) == "table" and book.cover.url) or nil,
            }
        end
    end
    return { ok = true, items = items, cursor = books.cursor,
             raw = books }
end

return M
