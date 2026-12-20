--[[
yb_opf.lua — минимальный разбор content.opf (EPUB) Lua-паттернами.

Зачем: после расшифровки metadata/v4 нужен spine (порядок глав),
manifest (href/типы), заголовок книги и обложка. Полноценный XML-парсер
на Lua без зависимостей — лишний код; этот формат известен и стабилен,
поэтому ограничиваемся паттернами. Формат предназначен ТОЛЬКО для OPF
Яндекс Книг — на произвольном XML не рассчитывать.
]]
local M = {}

local function attr_value(tag, name)
    -- паттерн-эскейп имени: media-type содержит дефис
    local pat = name:gsub("(%W)", "%%%1")
    return tag:match(pat .. '%s*=%s*"([^"]*)"')
        or tag:match(pat .. "%s*=%s*'([^']*)'")
end

local NAMED = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

function M.unescape_xml(s)
    s = s or ""
    -- числовые ссылки, затем имена, &amp; — последним
    s = s:gsub("&#(%d+);", function(num)
        local code = tonumber(num)
        if code and code > 0 and code < 256 then return string.char(code) end
        return ""
    end)
    s = s:gsub("&([%a]+);", function(name)
        return NAMED[name] or name
    end)
    s = s:gsub("&amp;", "&")
    return s
end

--[[
parse(opf_xml) -> {
    manifest_list = { { id, href, media_type } },
    manifest_map  = { [id] = { href, media_type } },
    spine         = { href, ... },     -- порядок чтения, пустые idref пропускаются
    title, uid, cover_href,
}
]]
function M.parse(opf_xml)
    opf_xml = tostring(opf_xml or "")

    local manifest_list, manifest_map = {}, {}
    local manifest_text = opf_xml:match("<manifest[^>]*>(.-)</manifest>") or ""
    for tag in manifest_text:gmatch("<item%s[^>]*>") do
        local id = attr_value(tag, "id")
        local href = attr_value(tag, "href")
        local media_type = attr_value(tag, "media-type") or ""
        if id and href then
            local entry = { id = id, href = href, media_type = media_type }
            manifest_list[#manifest_list + 1] = entry
            manifest_map[id] = entry
        end
    end

    local spine = {}
    local spine_text = opf_xml:match("<spine[^>]*>(.-)</spine>") or ""
    for tag in spine_text:gmatch("<itemref[^>]*>") do
        local idref = attr_value(tag, "idref")
        local entry = idref and manifest_map[idref]
        if entry and entry.href then
            spine[#spine + 1] = entry.href
        end
    end

    local title = M.unescape_xml(
        opf_xml:match("<dc:title[^>]*>(.-)</dc:title>")
        or opf_xml:match("<title[^>]*>(.-)</title>"))
    local uid = M.unescape_xml(
        opf_xml:match("<dc:identifier[^>]*>(.-)</dc:identifier>")
        or opf_xml:match("<identifier[^>]*>(.-)</identifier>"))

    local cover_href
    local metadata_text = opf_xml:match("<metadata[^>]*>(.-)</metadata>") or ""
    for tag in metadata_text:gmatch("<meta%s[^>]*>") do
        if attr_value(tag, "name") == "cover" then
            local cover_id = attr_value(tag, "content")
            local entry = cover_id and manifest_map[cover_id]
            if entry then cover_href = entry.href end
        end
    end

    return {
        manifest_list = manifest_list,
        manifest_map = manifest_map,
        spine = spine,
        title = (title or ""):match("^%s*(.-)%s*$"),
        uid = uid or "",
        cover_href = cover_href,
    }
end

-- ------------------------------------------------------------------
-- Чистка toc.ncx перед упаковкой EPUB (жалоба 2026-12-20: «картинки в
-- начале книги попадают в оглавление со ссылками»)
-- ------------------------------------------------------------------

-- Серверный конвейер (bookmate-бэкенд) дописывает в navMap записи-заглушки
-- id="fixtoc-N" для страниц БЕЗ заголовков: обложка-картинка, титул,
-- копирайт, посвящение. Подписью служит ИМЯ ФАЙЛА ("ucsj9s75"), поэтому в
-- оглавлении читалки появляется мусор вида «ucsj9s75 → картинка».
-- Заглушкой считаем точку, у которой:
--   - id начинается с "fixtoc", ИЛИ
--   - подпись пустая, ИЛИ
--   - подпись совпадает с именем целевого файла (с/без .html).
-- Обычные главы («Часть первая…», «1», «2») не совпадают ни с одним
-- признаком и остаются. Если после чистки не осталось ни одной точки —
-- возвращаем исходный файл (валидность EPUB дороже чистоты).

local function xml_escape(s)
    return (s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
end

local function trim(s)
    return (s or ""):match("^%s*(.-)%s*$")
end

-- Разбор сегмента на навигационные точки ВЕРХНЕГО уровня: возвращает
-- { { body = "<navPoint…>…</navPoint>" }, … } с учётом вложенности.
local function split_navpoints(seg)
    local out, depth, start = {}, 0, nil
    local pos = 1
    while true do
        local open_at, open_end = seg:find("<navPoint[%s>]", pos)
        local close_at, close_end = seg:find("</navPoint>", pos)
        if not open_at and not close_at then break end
        if open_at and (not close_at or open_at < close_at) then
            if depth == 0 then start = open_at end
            depth = depth + 1
            pos = open_end + 1
        else
            depth = depth - 1
            if depth == 0 and start then
                out[#out + 1] = { body = seg:sub(start, close_end) }
                start = nil
            end
            pos = close_end + 1
        end
    end
    return out
end

local function navpoint_is_stub(body)
    local id = body:match('<navPoint[^>]*id%s*=%s*"([^"]*)"')
    if id and id:match("^fixtoc") then return true end
    local label = trim(body:match("<navLabel>%s*<text[^>]*>(.-)</text>%s*</navLabel>"))
    if label == "" then return true end
    local src = body:match('<content[^>]*src%s*=%s*"([^"]*)"')
    if src and label then
        local bare = src:match("^(.-)#") or src
        local fname = bare:match("([^/]+)$") or bare
        fname = fname:gsub("%.x?html?$", "")
        if label == fname or label == bare then return true end
    end
    return false
end

-- Рекурсивная чистка: точки-заглушки выбрасываются целиком (с детьми),
-- у остальных детей чистка продолжается. Возвращает собранный фрагмент.
local function filter_points(seg, removed)
    local kept, out = {}, {}
    for _, np in ipairs(split_navpoints(seg)) do
        if navpoint_is_stub(np.body) then
            removed[#removed + 1] = trim(np.body
                :match("<navLabel>%s*<text[^>]*>(.-)</text>") or "?")
        else
            kept[#kept + 1] = np
        end
    end
    for _, np in ipairs(kept) do
        local body = np.body
        -- дети идут после <content …/>; перестраиваем точку из трёх частей:
        -- заголовок (navPoint+navLabel), строка <content/>, дети + </navPoint>
        local content_at = body:find("<content[^>]*/>")
        if content_at then
            local head = body:sub(1, content_at - 1) -- до <content, без него
            local tail = body:sub(content_at)        -- <content…/> … </navPoint>
            local tag = tail:match("^.-/>")          -- сама строка <content …/>
            local inner = tail:match("^.-/>%s*(.-)</navPoint>%s*$")
            if tag and inner then
                local cleaned = filter_points(inner, removed)
                body = head .. tag .. "\n" .. cleaned .. "</navPoint>"
            end
        end
        out[#out + 1] = body
    end
    return table.concat(out, "\n")
end

--[[ sanitize_ncx(ncx_xml[, title]) -> новый ncx | исходный
Убирает точки-заглушки (см. выше), перенумеровывает playOrder и подставляет
название книги в docTitle (сервер отдаёт «Без названия»). title уже
расшифрованный текст OPF (не XML-экранированный). ]]
function M.sanitize_ncx(ncx_xml, title)
    ncx_xml = tostring(ncx_xml or "")
    local map_open_at, map_open_end = ncx_xml:find("<navMap>%s*")
    local close_at, close_end = ncx_xml:find("</navMap>")
    if not map_open_at or not close_at or close_at < map_open_end then
        return ncx_xml
    end
    local inner = ncx_xml:sub(map_open_end + 1, close_at - 1)

    local removed = {}
    local cleaned = filter_points(inner, removed)
    if cleaned == "" then return ncx_xml end

    -- перенумерация playOrder подряд (1..N в порядке следования)
    local order = 0
    cleaned = cleaned:gsub('playOrder%s*=%s*"%d+"', function()
        order = order + 1
        return 'playOrder="' .. order .. '"'
    end)

    local out = ncx_xml:sub(1, map_open_end) .. "\n" .. cleaned .. "\n  "
        .. ncx_xml:sub(close_at)

    -- docTitle: сервер шлёт «Без названия» — ставим настоящее имя книги
    if title and title ~= "" and out:find("<docTitle>", 1, true) then
        out = out:gsub("(<docTitle>%s*<text[^>]*>)(.-)(</text>%s*</docTitle>)",
            function(open_t, _, close_t)
                return open_t .. xml_escape(title) .. close_t
            end, 1)
    end
    return out
end

return M
