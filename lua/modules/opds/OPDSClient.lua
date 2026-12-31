--[[
OPDSClient.lua — OPDS-клиент модуля «OPDS-каталоги» Rus.Library.

Перенос логики двух открытых OPDS-клиентов в архитектуру Rus.Library:
  - PokOPDS (KOReader), reader-shell/.../pokopds/catalog_service.lua —
    нормализация фида: навигация/публикации, rel-ссылки (next/prev/up/
    start/search), обложки, OpenSearch-шаблоны (включая {&var}-блоки),
    OPDS 1 (Atom) и OPDS 2 (JSON) в одной структуре;
  - Pocketbook-OPDSClient (j2robin), parser.c — определение формата файла
    по типу/ссылке/имени (kepub проверяется РАНЬШЕ epub), OpenSearch
    Description → шаблон поиска, pdf без acquisition-rel.

Отличия от источников: транспорт (ssl.https) инъецируется (opts.https) —
смок-тест гоняет клиент без сети; XML — xmlparse.lua фреймворка вместо
libxml/socket.url, JSON — jsonparse.lua (тоже фреймворк, рядом с
xmlparse); относительные ссылки резолвит свой resolve_url
(RFC 3986 в объёме OPDS-фидов). Формат фида (OPDS 1/OPDS 2) выбирается
автоматически: сначала Content-Type ответа (opds+json / atom+xml),
запасной путь — первый непробельный символ тела ({ или <).

Соответствие стандарту (OPDS 1.2 / OPDS 2.0, specs.opds.io):
  - acquisition-rel в любом виде: полные IRI (…/acquisition/open-access,
    …/borrow, …/buy), голый rel="acquisition", download/publication;
  - indirectAcquisition: OPDS 1.2 — дочерний узел линка (opds:),
    OPDS 2 — properties.indirectAcquisition;
  - обложки: rel-ссылки image/thumbnail (OPDS 1) и коллекция images
    (RWPM §2.3, OPDS 2);
  - группы OPDS 2.1 (navigation/publications внутри groups), пагинация
    next/previous/first/last, поиск rel="search" (шаблон + OpenSearch
    Description), фасеты намеренно игнорируются (нет в интерфейсе).

Структура фида после parse_feed / load:
  { title, entries = { { title, author, summary, publication,
      url = <навигация>, acquisitions = { {href, type, title, label, ext} },
      image, thumbnail }, ... },
    next_url, previous_url, first_url, last_url, up_url, up_title,
    start_url, search_url (шаблон с {searchTerms}), search_descriptor_url }
]]
local xmlparse = require("xmlparse")

local M = {
    USER_AGENT = "RusLibrary OPDS/1.0",
    MAX_REDIRECTS = 5,
    -- Приоритет форматов при выборе файла книги (PokOPDS Shell:
    -- preferredAcquisition; DRM-ный acsm — в самый хвост).
    FORMAT_RANK = {
        EPUB = 1, KEPUB = 1, PDF = 2, FB2 = 3, MOBI = 4, DJVU = 5,
        CBZ = 6, CBR = 7, TXT = 8, DOC = 9, HTML = 10,
    },
}
M.__index = M

-- Форматы книг: подпись + расширение файла. Порядок проверок ВАЖЕН:
-- "kepub" содержит "epub", поэтому проверяется первым (как в parser.c).
local FORMAT_PATTERNS = {
    { pat = "kepub", label = "KEPUB", ext = "kepub" },
    { pat = "application/epub", label = "EPUB", ext = "epub" },
    { pat = "application/pdf", label = "PDF", ext = "pdf" },
    { pat = "fb2", label = "FB2", ext = "fb2" },
    { pat = "mobipocket", label = "MOBI", ext = "mobi" },
    { pat = "%.mobi", label = "MOBI", ext = "mobi" },
    { pat = "djvu", label = "DJVU", ext = "djvu" },
    { pat = "%.cbz", label = "CBZ", ext = "cbz" },
    { pat = "%.cbr", label = "CBR", ext = "cbr" },
    { pat = "text/plain", label = "TXT", ext = "txt" },
    { pat = "%.txt", label = "TXT", ext = "txt" },
    { pat = "msword", label = "DOC", ext = "doc" },
    { pat = "%.html?", label = "HTML", ext = "html" },
    { pat = "%.acsm", label = "ACSM", ext = "acsm" },
}

-- Текст в читаемый вид: HTML-разметка → строки, сущности → символы.
local function plain_text(value)
    if type(value) ~= "string" or value == "" then return nil end
    local text = value:gsub("<br%s*/?>", "\n"):gsub("</p>", "\n\n")
        :gsub("<[^>]*>", "")
    text = xmlparse.decode_entities(text)
    text = text:gsub("\n\n\n+", "\n\n"):gsub("[ \t]+", " ")
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end
M.plain_text = plain_text

-- Автор записи: узлы <author><name>…</name></author> через запятую
-- (перенос authorName PokOPDS на дерево xmlparse).
local function author_names(entry)
    local names = {}
    for _, person in ipairs(xmlparse.find_all(entry, "author")) do
        local name_node = xmlparse.find_first(person, "name")
        local name = name_node and plain_text(xmlparse.node_text(name_node))
        if name and name ~= "" then names[#names + 1] = name end
    end
    return #names > 0 and table.concat(names, ", ") or nil
end

local function rel_list(value)
    if type(value) == "table" then return value end
    local out = {}
    for rel in tostring(value or ""):gmatch("%S+") do
        out[#out + 1] = rel
    end
    return out
end

local function has_rel(value, expected)
    for _, rel in ipairs(rel_list(value)) do
        if rel == expected then return true end
    end
    return false
end

-- Навигационная ссылка записи: type atom+xml + rel подраздела (PokOPDS
-- CATALOG_RELS; пустой rel тоже навигация — так живут каталоги без rel).
local NAV_RELS = {
    ["subsection"] = true,
    ["http://opds-spec.org/subsection"] = true,
    ["http://opds-spec.org/crawlable"] = true,
    ["http://opds-spec.org/sort/popular"] = true,
    ["http://opds-spec.org/sort/new"] = true,
}

local function is_nav_link(link)
    local media_type = (link.type or ""):lower()
    if not media_type:find("atom%+xml") then return false end
    local rel = link.rel
    if rel == nil or rel == "" then return true end
    for _, r in ipairs(rel_list(rel)) do
        if NAV_RELS[r] then return true end
    end
    return false
end

local function is_acquisition_rel(rel)
    for _, r in ipairs(rel_list(rel)) do
        -- «acquisition» ловит и полные IRI OPDS (…/acquisition/open-access,
        -- …/acquisition/borrow, …/acquisition/buy), и голый rel="acquisition"
        -- старых каталогов; download/publication — то, что брал parser.c
        if r:find("acquisition", 1, true) or r == "download"
            or r == "publication" then
            return true
        end
    end
    return false
end

function M:new(o)
    o = o or {}
    setmetatable(o, M)
    o._https = o.https or require("ssl.https")
    o.json = o.json or require("jsonparse")
    if not o.json then
        error("OPDSClient: не найден JSON-кодек (передайте opts.json)", 0)
    end
    return o
end

-- ------------------------------------------------------------------
-- Транспорт (контракт как у LitresClient.performRequest)
-- ------------------------------------------------------------------

local function percent_encode(text)
    return (tostring(text or ""):gsub("[^%w%-%._~]", function(ch)
        return string.format("%%%02X", string.byte(ch))
    end))
end
M.percent_encode = percent_encode

function M:headers_for(extra, no_auth)
    local headers = {
        ["Accept"] = "application/atom+xml, application/xml, "
            .. "application/opensearchdescription+xml, "
            .. "application/opds+json, application/json, */*",
        ["User-Agent"] = self.USER_AGENT,
    }
    if self.user and self.user ~= "" and not no_auth then
        -- Basic-аутентификация каталога (опциональна); yb_base64 —
        -- кросс-модульный require, как LitresClient -> yb_cookies
        local ok_b64, yb_base64 = pcall(require, "yb_base64")
        if ok_b64 and yb_base64 and yb_base64.encode then
            headers["Authorization"] = "Basic " .. yb_base64.encode(
                tostring(self.user) .. ":" .. tostring(self.password or ""))
        end
    end
    for k, v in pairs(extra or {}) do headers[k] = v end
    return headers
end

function M:performRequest(opts, attempt)
    attempt = attempt or 1
    local ltn12 = require("ltn12")
    local sink, sink_table = ltn12.sink.table({})
    local response, status, response_headers = self._https.request({
        url = opts.url,
        method = opts.method or "GET",
        headers = self:headers_for(opts.headers, opts.no_auth),
        sink = sink,
        source = opts.body and ltn12.source.string(opts.body) or nil,
        protocol = "any",
        options = "all",
    })

    if (status == 301 or status == 302 or status == 303 or status == 307
        or status == 308)
        and type(response_headers) == "table" and response_headers.location then
        local location = response_headers.location
        if location:sub(1, 2) == "//" then
            -- Location без схемы: схема текущего адреса
            location = (opts.url:match("^(%a[%w+.-]*):") or "https")
                .. ":" .. location
        elseif location:sub(1, 1) == "/" then
            local host = opts.url:match("^(%a[%w+.-]*://[^/]+)")
            location = host and (host .. location) or location
        end
        -- креды не наследуются чужому хосту (RFC 9110: кросс-доменный
        -- редирект не повторяет Authorization)
        local old_host = opts.url:match("^(%a[%w+.-]*://[^/]+)")
        local new_host = location:match("^(%a[%w+.-]*://[^/]+)")
        if new_host and old_host and new_host ~= old_host then
            opts.no_auth = true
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
    return { ok = false, status = status,
             error = "Сеть недоступна или сервер не ответил ("
                 .. tostring(status) .. ")" }, nil
end

-- GET по URL: { ok, status, headers, body } | { ok = false, ... }
function M:fetch(url)
    local opts = { url = url }
    local result, body = self:performRequest(opts)
    if not result.ok then
        return { ok = false, status = result.status,
                 error = result.error or ("HTTP " .. tostring(result.status)) }
    end
    -- финальный URL после редиректов: относительные ссылки фида
    -- резолвим против того адреса, откуда реально пришло тело
    -- (f-w.in, iknigi: http -> https, иначе каждая ссылка идёт через 301)
    return { ok = true, status = result.status,
             headers = result.headers, body = body, url = opts.url }
end

-- ------------------------------------------------------------------
-- URL: относительные ссылки и поиск
-- ------------------------------------------------------------------

-- RFC 3986 в объёме OPDS-фидов: абсолютные, //host, /путь, ./../,
-- ?query, #frag. Аналог xmlBuildURI (parser.c) / socket.url.absolute.
function M.resolve_url(base, href)
    if not href or href == "" then return nil end
    -- любая схема делает ссылку абсолютной (RFC 3986: двоеточие в
    -- первом сегменте): http(s), data: (миниатюры Гутенберга), urn:
    if href:match("^%a[%w+.-]*:") then return href end

    local scheme, hostpart, bpath_query =
        base:match("^(%a[%w+.-]*://)([^/?#]*)([^#]*)")
    if not scheme then return href end
    local bpath = bpath_query:match("^[^?#]*") or "/"

    -- протокол-относительная ссылка: схема наследуется от базы
    if href:sub(1, 2) == "//" then
        return (base:match("^(%a[%w+.-]*:)") or "http:") .. href
    end
    if href:sub(1, 1) == "#" then return base .. href end
    if href:sub(1, 1) == "?" then
        return scheme .. hostpart .. (bpath:match("^(.*/)[^/]*$") or "/")
            .. href
    end

    local merged
    if href:sub(1, 1) == "/" then
        merged = href
    else
        merged = (bpath:match("^(.*/)[^/]*$") or "/") .. href
    end
    -- нормализация ./ и ../
    local trailing = merged:sub(-1) == "/"
    local parts = {}
    for seg in merged:gmatch("[^/]+") do
        if seg == "." then
            -- сегмент исчезает
        elseif seg == ".." then
            parts[#parts] = nil
        else
            parts[#parts + 1] = seg
        end
    end
    local out = "/" .. table.concat(parts, "/")
    if trailing and out:sub(-1) ~= "/" then out = out .. "/" end
    return scheme .. hostpart .. out
end

-- OpenSearch-шаблон: {searchTerms} плюс необязательные списки
-- {?a,searchTerms} / {&a,searchTerms} (перенос searchTemplate PokOPDS).
-- Возвращает шаблон с живым {searchTerms} или nil, если поиска нет.
function M.search_template(template, source_url)
    template = tostring(template or "")
    if template == "" then return nil end
    if source_url then
        local prefix, expression = template:match("^(.-)(%b{})$")
        if prefix and expression then
            template = M.resolve_url(source_url, prefix) .. expression
        else
            template = M.resolve_url(source_url, template)
        end
    end
    template = template:gsub("%{([%?&])([^}]+)%}", function(operator, vars)
        for variable in vars:gmatch("[^,]+") do
            if variable == "searchTerms" or variable == "query"
                or variable == "q" then
                return operator .. variable .. "={searchTerms}"
            end
        end
        return ""
    end)
    return template:find("{searchTerms}", 1, true) and template or nil
end

-- Готовый URL поиска: подставляем закодированный запрос в шаблон,
-- хвостовые {var}-блоки вырезаем. Замена функцией: в закодированном
-- запросе есть %XX — строка-замена gsub читала бы их как захваты.
function M.build_search_url(template, query)
    if not template then return nil end
    local url = template:gsub("{searchTerms}",
        function() return percent_encode(query) end)
    return (url:gsub("%b{}", ""))
end

-- OpenSearch Description (rel="search" + type opensearchdescription+xml):
-- Url/@template с type atom+xml, запасной — первый Url с шаблоном.
function M.parse_opensearch(xml_text, source_url)
    local root, err = xmlparse.parse(xml_text)
    if not root then return nil, err or "OpenSearch не разобран" end
    local urls = xmlparse.find_all(root, "Url")
    local fallback = nil
    for _, node in ipairs(urls) do
        local template = node.attrs.template
        if template and template ~= "" then
            local url_type = (node.attrs.type or ""):lower()
            if url_type:find("atom%+xml") then
                return M.search_template(template, source_url)
            end
            fallback = fallback or template
        end
    end
    if fallback then return M.search_template(fallback, source_url) end
    return nil, "в OpenSearch нет Url/@template"
end

-- Понятная причина отказа каталога. Живой кейс: первый раздел Wolne
-- Lektury — приватный /opds/user/, без логина каталог «не открывается».
function M.status_hint(status, err)
    local text = tostring(err or ("HTTP " .. tostring(status)))
    if status == 401 then
        return text .. " — каталог требует логин и пароль "
            .. "(Настройки каталогов → Изменить)"
    end
    if status == 403 then
        return text .. " — сервер отказал в доступе "
            .. "(возможна блокировка по IP)"
    end
    return text
end

-- data:URI обложек: Гутенберг отдаёт миниатюры прямо в фиде
-- (data:image/png;base64,…) — качать нечего, байты уже там.
function M.decode_data_uri(uri)
    if type(uri) ~= "string" then return nil end
    local mime, data = uri:match("^data:([^;,]+)%s*;%s*base64,(.+)$")
    if not mime or data == "" then return nil end
    local ok_b64, yb_base64 = pcall(require, "yb_base64")
    if not (ok_b64 and yb_base64 and yb_base64.decode) then return nil end
    local ok, bytes = pcall(yb_base64.decode, (data:gsub("%s", "")))
    if not ok or type(bytes) ~= "string" or bytes == "" then return nil end
    return mime, bytes
end

-- Адрес каталога из диалога: без схемы -> https:// (curl без схемы
-- отвечает «URL rejected» — нечитаемо для человека)
function M.normalize_url(url)
    url = tostring(url or ""):gsub("^%s*(.-)%s*$", "%1")
    if url ~= "" and not url:match("^%a[%w+.-]*://") then
        url = "https://" .. url
    end
    return url
end

-- ------------------------------------------------------------------
-- Разбор фида: Atom (OPDS 1) и JSON (OPDS 2) в одну структуру
-- ------------------------------------------------------------------

-- Подпись и расширение формата: тип MIME, затем ссылка, затем title
-- (перенос parser.c: kepub раньше epub).
function M.format_name(acq)
    local hay = ((acq.type or "") .. " " .. (acq.href or "") .. " "
        .. (acq.title or "")):lower()
    for _, f in ipairs(FORMAT_PATTERNS) do
        if hay:find(f.pat) then return f.label end
    end
    return "FILE"
end

-- Расширение файла для сохранения: из MIME, запасной — из ссылки.
function M.format_ext(acq, label)
    local type_lower = (acq.type or ""):lower()
    for _, f in ipairs(FORMAT_PATTERNS) do
        if type_lower:find(f.pat) then return f.ext end
    end
    local ext = (acq.href or ""):match("%.(%w+)$")
    if ext and #ext <= 6 then return ext:lower() end
    return (label or "file"):lower()
end

-- Список файлов книги в порядке предпочтения (PokOPDS: preferredAcquisition).
function M.sort_acquisitions(acquisitions)
    local rank = M.FORMAT_RANK
    local copy = {}
    for i, a in ipairs(acquisitions or {}) do copy[i] = a end
    table.sort(copy, function(a, b)
        local ra = rank[a.label] or 20
        local rb = rank[b.label] or 20
        if ra ~= rb then return ra < rb end
        return (a.href or "") < (b.href or "")
    end)
    return copy
end

-- feed-уровень ссылок — общий для Atom и OPDS 2
local function apply_feed_links(result, links, resolve)
    for _, link in ipairs(links or {}) do
        local href = resolve(link.href)
        if href then
            local rel = link.rel or ""
            if has_rel(rel, "next") and not result.next_url then
                result.next_url = href
            elseif (has_rel(rel, "previous") or has_rel(rel, "prev"))
                and not result.previous_url then
                result.previous_url = href
            elseif has_rel(rel, "first") and not result.first_url then
                result.first_url = href
            elseif has_rel(rel, "last") and not result.last_url then
                result.last_url = href
            elseif has_rel(rel, "up") and not result.up_url then
                result.up_url = href
                result.up_title = link.title
            elseif has_rel(rel, "start") and not result.start_url then
                result.start_url = href
            elseif rel:find("search", 1, true) then
                -- собираем ОБА варианта: готовый шаблон дешевле описателя
                -- (без догрузки запрос экономится); f-w.in помечает оба
                -- своих линка поиска как opensearchdescription, у флибусты
                -- шаблон идёт вторым после описателя
                local media_type = (link.type or ""):lower()
                if media_type:find("opensearchdescription", 1, true) then
                    if not result.search_descriptor_url then
                        result.search_descriptor_url = href
                    end
                elseif not result.search_url then
                    result.search_url =
                        M.search_template(link.href, result.source_url)
                end
            end
        end
    end
end

local function finish_entry(item)
    for _, acq in ipairs(item.acquisitions) do
        acq.label = M.format_name(acq)
        acq.ext = M.format_ext(acq, acq.label)
    end
    item.publication = #item.acquisitions > 0
    -- одиночная обложка работает в обоих видах (перенос parser.c:
    -- thumb_url/cover_url резервируют друг друга)
    if item.image and not item.thumbnail then
        item.thumbnail = item.image
    end
    if item.thumbnail and not item.image then
        item.image = item.thumbnail
    end
    return item
end

-- OPDS 1.2 indirect acquisition: у borrow/buy-линка настоящий формат
-- файла — в дочернем <indirectAcquisition type="…"/> (в т.ч. в
-- пространстве имён opds:), сам link отдает страницу выдачи.
local function indirect_type(link_node)
    for _, kid in ipairs(link_node.kids or {}) do
        if xmlparse.local_name(kid.name) == "indirectAcquisition" then
            return kid.attrs and kid.attrs.type or nil
        end
    end
    return nil
end

-- Atom (OPDS 1): перенос parseAtom PokOPDS на xmlparse.
function M.parse_atom(xml_text, source_url)
    local root, err = xmlparse.parse(xml_text)
    if not root then return nil, err or "XML не разобран" end
    local feed = xmlparse.find_first(root, "feed") or root

    local result = {
        title = plain_text(xmlparse.node_text(
            xmlparse.find_first(feed, "title"))) or "Каталог",
        source_url = source_url,
        entries = {},
    }

    local feed_links = {}
    for _, node in ipairs(feed.kids or {}) do
        if xmlparse.local_name(node.name) == "link" then
            feed_links[#feed_links + 1] = node.attrs
        end
    end
    apply_feed_links(result, feed_links, function(href)
        return M.resolve_url(source_url, href)
    end)

    for _, entry in ipairs(xmlparse.find_all(feed, "entry")) do
        local item = {
            title = plain_text(xmlparse.node_text(
                xmlparse.find_first(entry, "title"))) or "Без названия",
            author = author_names(entry),
            acquisitions = {},
        }
        local content = xmlparse.find_first(entry, "content")
        local summary = xmlparse.find_first(entry, "summary")
        item.summary = plain_text(content and xmlparse.node_text(content))
            or plain_text(summary and xmlparse.node_text(summary))

        for _, node in ipairs(entry.kids or {}) do
            if xmlparse.local_name(node.name) == "link" then
                local link = node.attrs
                local href = M.resolve_url(source_url, link.href)
                local media_type = link.type or ""
                local rels_str = table.concat(rel_list(link.rel), " ")
                if href and is_nav_link(link) then
                    item.url = href
                elseif href and is_acquisition_rel(link.rel) then
                    item.acquisitions[#item.acquisitions + 1] =
                        { href = href,
                          type = indirect_type(node) or media_type,
                          title = link.title }
                elseif href and media_type:lower():find("application/pdf")
                    and link.rel ~= "subsection" then
                    -- pdf без acquisition-rel: парсер j2robin берёт такие
                    item.acquisitions[#item.acquisitions + 1] =
                        { href = href, type = media_type, title = link.title }
                elseif href and not item.thumbnail
                    and (rels_str:find("image/thumbnail", 1, true)
                        or link.rel == "x-stanza-cover-image-thumbnail") then
                    item.thumbnail = href
                elseif href and not item.image
                    and (rels_str:find("image", 1, true)
                        or link.rel == "x-stanza-cover-image") then
                    item.image = href
                end
            end
        end
        result.entries[#result.entries + 1] = finish_entry(item)
    end
    return result
end

-- Авторы публикации OPDS 2: metadata.author бывает массивом {name}
-- (Open Library), одиночным объектом {name} или просто строкой.
local function json_authors(pm)
    local raw = pm.author
    local names = {}
    if type(raw) == "string" then
        if raw ~= "" then names[1] = raw end
    elseif type(raw) == "table" then
        if raw.name then
            names[1] = tostring(raw.name)
        else
            for _, person in ipairs(raw) do
                if type(person) == "table" and person.name then
                    names[#names + 1] = tostring(person.name)
                end
            end
        end
    end
    return #names > 0 and table.concat(names, ", ") or nil
end

-- Манифесты OPDS 2 (OPDS Publication / Readium WebPub): тип говорит, что
-- за ссылкой — описание издания, а не файл книги. Скачивание отдало бы
-- JSON-текст; в список файлов книги такие ссылки не попадают (живой кейс:
-- borrow-ссылки Open Library на archive.org).
local function is_manifest_type(media_type)
    media_type = (media_type or ""):lower()
    -- plain-поиск: в типе встречаются «+», которые в Lua-паттерне — кванторы
    return media_type:find("opds-publication+json", 1, true) ~= nil
        or media_type:find("webpub+json", 1, true) ~= nil
end

-- Обложки OPDS 2 (RWPM §2.3 images): отдельная коллекция вместо rel-
-- ссылок. Первый image — основная обложка, thumbnail — самый мелкий по
-- метаданным width×height (без метрик — первый же, парсер j2robin в
-- этом случае сводит cover и thumbnail к одной картинке).
local function pub_images(pub, resolve)
    local image, thumbnail, thumb_area
    for _, img in ipairs(type(pub.images) == "table" and pub.images or {}) do
        if type(img) == "table" and type(img.href) == "string"
            and img.href ~= "" then
            local href = resolve(img.href)
            if href then
                image = image or href
                local w = tonumber(img.width) or 0
                local h = tonumber(img.height) or 0
                local area = w > 0 and h > 0 and w * h or math.huge
                if not thumb_area or area < thumb_area then
                    thumbnail, thumb_area = href, area
                end
            end
        end
    end
    return image, thumbnail
end

-- Публикация OPDS 2 ({ metadata, links }) → запись общей структуры.
local function parse_publication(pub, resolve)
    local pm = type(pub.metadata) == "table" and pub.metadata or {}
    local item = {
        title = pm.title or "Без названия",
        author = json_authors(pm),
        summary = plain_text(pm.description),
        acquisitions = {},
    }
    for _, link in ipairs(type(pub.links) == "table" and pub.links or {}) do
        local href = resolve(link.href)
        if href then
            if is_acquisition_rel(link.rel) then
                -- borrow/buy отдают «страницу» (text/html) или манифест:
                -- настоящий формат файла живёт в
                -- properties.indirectAcquisition; сама ссылка-манифест
                -- (opds-publication+json / webpub+json) — не файл книги.
                -- Манифестность решает исходный type линка, формат —
                -- indirectAcquisition (в приоритете перед link.type)
                if not is_manifest_type(link.type) then
                    local media_type = link.type or ""
                    local properties = type(link.properties) == "table"
                        and link.properties or nil
                    local indirect = properties
                        and type(properties.indirectAcquisition) == "table"
                        and properties.indirectAcquisition or nil
                    local first = indirect and indirect[1] or nil
                    if type(first) == "table"
                        and type(first.type) == "string"
                        and first.type ~= "" then
                        media_type = first.type
                    end
                    item.acquisitions[#item.acquisitions + 1] =
                        { href = href, type = media_type, title = link.title }
                end
            elseif not item.image
                and has_rel(link.rel, "http://opds-spec.org/image") then
                item.image = href
            elseif not item.thumbnail
                and has_rel(link.rel, "http://opds-spec.org/image/thumbnail") then
                item.thumbnail = href
            end
        end
    end
    if not item.image or not item.thumbnail then
        local pub_image, pub_thumb = pub_images(pub, resolve)
        item.image = item.image or pub_image
        item.thumbnail = item.thumbnail or pub_thumb
    end
    return finish_entry(item)
end

-- OPDS 2 (JSON): перенос parseJSON PokOPDS (без language-facets —
-- в интерфейсе Rus.Library они не показываются) плюс живые грабли
-- OPDS 2.1 (Open Library, 2026-12-29):
--  * groups — публикации только в группах (верхнеуровневые publications
--    пусты), без групп каталог показал бы одни категории;
--  * формат файла в properties.indirectAcquisition, когда у линка
--    acquisition сам type не указан (заимствование Internet Archive);
--  * ссылки с типом манифеста (opds-publication+json/webpub+json) — это
--    описание издания, а не файл книги: в скачивание не попадают.
-- JSON-кодек: явный третий аргумент (инъекция из new() — client.json),
-- иначе фреймворковый jsonparse. Раньше здесь читался self: все вызовы
-- статические (M.parse_json), self — глобальная nil, а при вызове методом
-- «:» сместились бы аргументы.
function M.parse_json(json_text, source_url, json_codec)
    if type(json_codec) ~= "table" then
        local ok, j = pcall(require, "jsonparse")
        json_codec = ok and j or nil
    end
    if not json_codec then return nil, "нет JSON-кодека" end
    local ok, doc_or_err = pcall(json_codec.decode, json_text)
    if not ok or type(doc_or_err) ~= "table" then
        return nil, "OPDS 2: " .. tostring(doc_or_err or "корень не объект")
    end
    local doc = doc_or_err
    local metadata = type(doc.metadata) == "table" and doc.metadata or {}

    local result = {
        title = metadata.title or "Каталог",
        source_url = source_url,
        entries = {},
    }
    local resolve = function(href) return M.resolve_url(source_url, href) end
    apply_feed_links(result, doc.links, resolve)
    if result.search_descriptor_url == nil and result.search_url == nil then
        for _, link in ipairs(type(doc.links) == "table" and doc.links or {}) do
            if has_rel(link.rel, "search")
                and (link.type or ""):lower():find("opensearchdescription") then
                result.search_descriptor_url =
                    M.resolve_url(source_url, link.href)
            end
        end
    end

    -- навигация и публикации одной секции: { navigation, publications }
    local function merge_section(section)
        for _, nav in ipairs(type(section.navigation) == "table"
            and section.navigation or {}) do
            if type(nav) == "table" and nav.href then
                result.entries[#result.entries + 1] = finish_entry({
                    title = nav.title or "Без названия",
                    url = resolve(nav.href),
                    acquisitions = {},
                })
            end
        end
        for _, pub in ipairs(type(section.publications) == "table"
            and section.publications or {}) do
            if type(pub) == "table" then
                result.entries[#result.entries + 1] =
                    parse_publication(pub, resolve)
            end
        end
    end
    merge_section(doc)
    -- группы OPDS 2.1: та же структура, что у фида (metadata, links,
    -- navigation, publications). Ссылки группы заполняют только пустые
    -- слоты пагинации/поиска — верхнеуровневые сильнее (у Open Library
    -- next корня продолжает весь каталог, включая его группы).
    for _, group in ipairs(type(doc.groups) == "table" and doc.groups
        or {}) do
        if type(group) == "table" then
            apply_feed_links(result, group.links, resolve)
            merge_section(group)
        end
    end
    return result
end

-- Точка входа разбора: тело ответа → структура фида. Формат — по
-- Content-Type (явные opds+json/atom+xml сильнее эвристики — они и есть
-- самообъявление сервера), запасной путь — первый непробельный символ
-- ({ — OPDS 2, иначе Atom). BOM до тела срезается: JSON-кодек его не
-- знает, xmlparse свой BOM обрабатывает сам.
function M.parse_feed(body, source_url, content_type, json_codec)
    if type(body) ~= "string" or body == "" then
        return nil, "пустой ответ каталога"
    end
    body = body:gsub("^\239\187\191", "")
    local hint = tostring(content_type or ""):lower()
    if hint:find("json", 1, true) then
        return M.parse_json(body, source_url, json_codec)
    end
    if hint:find("xml", 1, true) then
        return M.parse_atom(body, source_url)
    end
    local first = body:match("^%s*(%S)")
    if first == "{" then
        return M.parse_json(body, source_url, json_codec)
    end
    return M.parse_atom(body, source_url)
end

-- Фетч + разбор одним вызовом: feed = client:load(url)
function M:load(url)
    local resp = self:fetch(url)
    if not resp.ok then
        return nil, M.status_hint(resp.status, resp.error)
    end
    local source = resp.url or url
    -- Content-Type ответа — главный довод автовыбора формата (спека OPDS:
    -- opds+json → OPDS 2, atom+xml → OPDS 1); в ssl.https ключи строчными,
    -- на всякий случай ищем и без учёта регистра
    local headers = type(resp.headers) == "table" and resp.headers or {}
    local ctype = headers["content-type"]
    if not ctype then
        for k, v in pairs(headers) do
            if tostring(k):lower() == "content-type" then
                ctype = v
                break
            end
        end
    end
    local feed, err = M.parse_feed(resp.body, source, ctype)
    if not feed then return nil, err end
    -- OpenSearch Description догружаем только когда прямого шаблона нет:
    -- экономим один запрос на каждое открытие каталога
    if feed.search_descriptor_url and not feed.search_url then
        local descr = self:fetch(feed.search_descriptor_url)
        if descr.ok then
            feed.search_url = M.parse_opensearch(descr.body,
                feed.search_descriptor_url)
        end
    end
    return feed
end

return M
