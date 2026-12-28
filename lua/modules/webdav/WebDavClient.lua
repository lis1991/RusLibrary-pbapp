--[[
WebDavClient.lua — клиент WebDAV модуля «WebDAV»
Rus.Library. Перенос сетевой части скрипта webdav_sync2.app (curl):
  - PROPFIND Depth:1 с телом <D:propfind><D:allprop/> — список файлов и
    папок одного каталога (как get_webdav_resources_in_path);
  - GET с Basic-аутентификацией — скачивание файла (как curl --user);
  - коды 200/207 — успех, 401/403 — «доступ запрещён», прочие — ошибка
    сервера (та же карта ошибок, что в скрипте).

Отличия от скрипта: парсинг XML честный (xmlparse фреймворка — скрипт
вытаскивал <d:href> sed'ом), из ответа берутся ещё и getlastmodified /
getcontentlength — по ним синк решает «файл изменился», это замена
curl --time-cond/--remote-time (см. WebDavSync.lua). Транспорт
(ssl.https, curl внутри C-хоста) инъецируется (opts.https) — смок-тест
гоняет клиент без сети.

Ресурс после propfind:
  { href = "/dav/books/a.epub",        -- путь БЕЗ хоста (как в ответе,
                                        -- закодированный; абсолютный href
                                        -- обрезается до пути)
    dir  = false,                      -- true для папок (<D:collection/>)
    lm   = "Tue, 28 Jul 2026 01:02:03 GMT",  -- getlastmodified, как есть
    size = 123 }                       -- getcontentlength, может быть nil
]]
local xmlparse = require("xmlparse")

local M = {
    -- Тело PROPFIND (как в скрипте: allprop)
    PROPFIND_BODY = '<?xml version="1.0" encoding="utf-8"?>'
        .. '<D:propfind xmlns:D="DAV:"><D:allprop/></D:propfind>',
}
M.__index = M

local function percent_encode_path(path)
    return (tostring(path or ""):gsub("[^%w%-%._~/]", function(ch)
        return string.format("%%%02X", string.byte(ch))
    end))
end
M.percent_encode_path = percent_encode_path

-- Пути приходят в двух видах: сырые от пользователя (корень) и уже
-- закодированные href из PROPFIND (подпапки). Двойное кодирование %XX
-- -> %25XX ломает URL — сервер декодирует один раз и получает путь с
-- «%D0%…» в имени файла: 404 (живой кейс 2026-12-29). ВНИМАНИЕ: find
-- с plain=true ищет ЛИТЕРАЛЬНУЮ подстроку, поэтому «%%» там — это два
-- символа процента, а не один; одиночный % ищем паттерном «%%».
local function ensure_encoded(path)
    path = tostring(path or "")
    if path:find("%%") then return path end
    return percent_encode_path(path)
end

-- href из ответа бывает АБСОЛЮТНЫМ («https://host/dav/…», так делают
-- Nextcloud и др.): для построения URL и сравнения нужен только путь
local function strip_host(href)
    return tostring(href):match("^%a[%w+.-]*://[^/]+(/.*)$")
        or tostring(href)
end
M.strip_host = strip_host

-- percent-decode (%XX; плюс, как в скрипте, не трогаем): путь профиля —
-- сырой, href ответа — закодированный
local function percent_decode(s)
    return (tostring(s or ""):gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end
M.percent_decode = percent_decode

-- Сам запрошенный ресурс не должен попасть в список как «фантомная
-- папка»: href и путь могут различаться хостом (абсолютный href) и
-- кодированием (сырой кириллический путь профиля vs href ответа).
local function is_self(href, path)
    local tail = strip_host(href)
    if tail == tostring(path) then return true end
    return percent_decode(tail) == percent_decode(path)
end
M.is_self = is_self

function M:new(o)
    o = o or {}
    setmetatable(o, M)
    o._https = o.https or require("ssl.https")
    -- host/path — как SERVER_HOST/SERVER_PATH в webdav.conf:
    -- host без слэша на конце, path со слэшами с обоих концов
    o.host = tostring(o.host or ""):gsub("/+$", "")
    if o.path and o.path ~= "" and o.path:sub(1, 1) ~= "/" then
        o.path = "/" .. o.path
    end
    return o
end

function M:headers_for(extra)
    local headers = {
        ["Content-Type"] = "application/xml",
        ["User-Agent"] = "RusLibrary WebDAV/1.0",
    }
    if self.user and self.user ~= "" then
        -- Basic-аутентификация (в скрипте --user USER:PASS);
        -- yb_base64 — кросс-модульный require, как LitresClient -> yb_cookies
        local ok_b64, yb_base64 = pcall(require, "yb_base64")
        if ok_b64 and yb_base64 and yb_base64.encode then
            headers["Authorization"] = "Basic " .. yb_base64.encode(
                tostring(self.user) .. ":" .. tostring(self.password or ""))
        end
    end
    for k, v in pairs(extra or {}) do headers[k] = v end
    return headers
end

-- HTTP-запрос: { ok, status, headers, body } | { ok = false, error }
-- (REDIRECTS не следуем: WebDAV-серверы обычно отдают коды напрямую)
-- hide_url: сервер пользователя приватен (требование владельца
-- 2026-12-28) — транспорт не пишет адрес в журнал; в текстах ошибок
-- имя хоста вырезается (curl-сообщения его содержат).
local function escape_pattern(text)
    return (tostring(text):gsub("([%W])", "%%%1"))
end

function M:request(method, url, body, extra_headers)
    local ltn12 = require("ltn12")
    local sink, sink_table = ltn12.sink.table({})
    local response, status, response_headers = self._https.request({
        url = url,
        method = method,
        headers = self:headers_for(extra_headers),
        sink = sink,
        source = body and ltn12.source.string(body) or nil,
        protocol = "any",
        options = "all",
        hide_url = true,
    })
    if response == 1 then
        return { ok = status == 200 or status == 207, status = status,
                 headers = response_headers,
                 body = table.concat(sink_table or {}) }
    end
    local message = tostring(status or "network error")
    local host_name = tostring(url):match("^%a[%w+.-]*://([^/]+)")
    if host_name and host_name ~= "" then
        message = message:gsub(escape_pattern(host_name), "(адрес)")
    end
    return { ok = false, status = nil,
             error = "Сеть недоступна или сервер не ответил ("
                 .. message .. ")" }
end

-- Карта ошибок скрипта: 401/403 → «доступ запрещён», прочие → сервер.
local function status_error(status)
    if status == 401 or status == 403 then
        return "Доступ запрещён (HTTP " .. tostring(status) .. ")"
    end
    return "Ошибка сервера (HTTP " .. tostring(status) .. ")"
end

-- PROPFIND одного каталога. Возврат:
--   { ok = true,  items = {ресурс…}, status = 207 }
--   { ok = false, error = "…", status = N }
-- Из списка выкинуты: корзина (recycle — как в скрипте) и сам запрошенный
-- путь (элемент-папка; href и путь могут различаться хостом и
-- кодированием — сравнение после снятия хоста и percent-decode).
function M:propfind(path)
    path = strip_host(path)
    local url = self.host .. ensure_encoded(path)
    -- Depth: 1 ОБЯЗАТЕЛЕН. Без заголовка серверы (Angie/nginx dav_ext)
    -- отвечают по умолчанию Depth: infinity — всё поддерево разом:
    -- каталог становится «плоским» (в корне — файлы всех подпапок), а
    -- рекурсия синхронизации получает одни и те же файлы с каждого
    -- уровня и качает их многократно.
    local resp = self:request("PROPFIND", url, M.PROPFIND_BODY,
        { ["Depth"] = "1" })
    if resp.status == nil then
        return { ok = false, error = resp.error }
    end
    if not (resp.status == 200 or resp.status == 207) then
        return { ok = false, status = resp.status,
                 error = status_error(resp.status) }
    end
    -- проверка тела (скрипт: тело должно быть XML)
    if type(resp.body) ~= "string" or not resp.body:find("<", 1, true) then
        return { ok = false, status = resp.status,
                 error = "Некорректный ответ сервера" }
    end
    local root, err = xmlparse.parse(resp.body)
    if not root then
        return { ok = false, status = resp.status,
                 error = "Некорректный ответ сервера: " .. tostring(err) }
    end

    local items = {}
    for _, response_node in ipairs(xmlparse.find_all(root, "response")) do
        local href_node = xmlparse.find_first(response_node, "href")
        if href_node then
            local href = xmlparse.node_text(href_node)
            if href and href ~= "" then
                local dir = xmlparse.find_first(response_node, "collection")
                    ~= nil
                local lm_node =
                    xmlparse.find_first(response_node, "getlastmodified")
                local size_node =
                    xmlparse.find_first(response_node, "getcontentlength")
                items[#items + 1] = {
                    href = strip_host(href),
                    dir = dir,
                    lm = lm_node and xmlparse.node_text(lm_node) or nil,
                    size = size_node and tonumber(
                        xmlparse.node_text(size_node)) or nil,
                }
            end
        end
    end

    -- фильтры скрипта: корзина и сам запрошенный путь
    local filtered = {}
    for _, item in ipairs(items) do
        if not item.href:find("recycle", 1, true)
            and not is_self(item.href, path) then
            filtered[#filtered + 1] = item
        end
    end
    return { ok = true, items = filtered, status = resp.status }
end

-- Скачивание файла. opts.if_modified_since — RFC 1123 дата локального
-- файла: сервер ответит 304 и тело не придёт (замена curl --time-cond).
-- Возврат: { ok = true, status, body, last_modified } |
--          { ok = true, unchanged = true, status = 304 } |
--          { ok = false, error, status }
function M:download(href, opts)
    opts = opts or {}
    local headers = {}
    if opts.if_modified_since then
        headers["If-Modified-Since"] = opts.if_modified_since
    end
    local url = href:match("^%a[%w+.-]*://") and href
        or (self.host .. ensure_encoded(href))
    local resp = self:request("GET", url, nil, headers)
    if resp.status == nil then
        return { ok = false, error = resp.error }
    end
    if resp.status == 304 then
        return { ok = true, unchanged = true, status = resp.status }
    end
    if resp.status ~= 200 then
        return { ok = false, status = resp.status,
                 error = status_error(resp.status) }
    end
    local lm_headers = type(resp.headers) == "table" and resp.headers or {}
    return { ok = true, status = resp.status, body = resp.body,
             last_modified = lm_headers["last-modified"]
                 or lm_headers["Last-Modified"] }
end

-- Проверка подключения (в скрипте — nc-проба перед началом работы).
function M:check()
    local probe = self:propfind(self.path or "/")
    if probe.ok then return { ok = true } end
    return { ok = false, error = probe.error
        or "Ошибка подключения к серверу" }
end

return M
