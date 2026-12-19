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

return M
