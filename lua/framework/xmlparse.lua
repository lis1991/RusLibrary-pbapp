--[[xmlparse.lua — минимальный XML-парсер фреймворка Rus.Library.

Нужен модулям, которые получают от серверов XML (OPDS-фиды, WebDAV
PROPFIND): в LuaJIT-хосте внешнего XML-парсера нет, тянуть libxml ради
двух форматов избыточно. Чистый Lua, без зависимостей.

xmlparse.parse(text) -> корневой узел | nil, причина.

Узел: { name  = "d:response",    -- имя КАК В ДОКУМЕНТЕ (с префиксом NS)
        attrs = { href = "..." },-- атрибуты, ключи без префикса NS
        kids  = { узел, ... },
        text  = "..." }          -- конкатенация текста/CDATA узла

Хватает ровно того, что нужно OPDS/WebDAV: вложенность, атрибуты,
самозакрытые теги, комментарии, CDATA, декодирование сущностей.
Пространства имён НЕ резолвятся — сравнение по локальному имени
(local_name/find_all), как в парсере j2robin через local-name() XPath.
Структурные мелочи прощаются (рековер-семантика на кривых фидах);
полная нечитаемость — nil + причина.
]]
local M = {}

-- UTF-8 кодирование кодовой точки (LuaJIT 5.1 — utf8-библиотеки нет).
local function utf8_char(n)
    if n < 0x80 then return string.char(n) end
    if n < 0x800 then
        return string.char(0xC0 + math.floor(n / 64), 0x80 + n % 64)
    end
    if n < 0x10000 then
        return string.char(0xE0 + math.floor(n / 4096),
            0x80 + math.floor(n / 64) % 64, 0x80 + n % 64)
    end
    return string.char(0xF0 + math.floor(n / 262144),
        0x80 + math.floor(n / 4096) % 64, 0x80 + math.floor(n / 64) % 64,
        0x80 + n % 64)
end
M.utf8_char = utf8_char

-- windows-1251 -> UTF-8: 0xC0..0xFF — русские буквы подряд
-- (cp = 0x410 + байт - 0xC0), остальные байты — по таблице.
local CP1251 = {}
do
    local special = {
        [0x80] = 0x0402, [0x81] = 0x0403, [0x82] = 0x201A,
        [0x83] = 0x0453, [0x84] = 0x201E, [0x85] = 0x2026,
        [0x86] = 0x2020, [0x87] = 0x2021, [0x88] = 0x20AC,
        [0x89] = 0x2030, [0x8A] = 0x0409, [0x8B] = 0x2039,
        [0x8C] = 0x040A, [0x8D] = 0x040C, [0x8E] = 0x040B,
        [0x8F] = 0x040F, [0x90] = 0x0452, [0x91] = 0x2018,
        [0x92] = 0x2019, [0x93] = 0x201C, [0x94] = 0x201D,
        [0x95] = 0x2022, [0x96] = 0x2013, [0x97] = 0x2014,
        [0x98] = 0xFFFD, -- не определена в cp1251 — знак замены
        [0x99] = 0x2122, [0x9A] = 0x0459, [0x9B] = 0x203A,
        [0x9C] = 0x045A, [0x9D] = 0x045C, [0x9E] = 0x045B,
        [0x9F] = 0x045F, [0xA0] = 0x00A0, [0xA1] = 0x040E,
        [0xA2] = 0x045E, [0xA3] = 0x0408, [0xA4] = 0x00A4,
        [0xA5] = 0x0490, [0xA6] = 0x00A6, [0xA7] = 0x00A7,
        [0xA8] = 0x0401, [0xA9] = 0x00A9, [0xAA] = 0x0404,
        [0xAB] = 0x00AB, [0xAC] = 0x00AC, [0xAD] = 0x00AD,
        [0xAE] = 0x00AE, [0xAF] = 0x0407, [0xB0] = 0x00B0,
        [0xB1] = 0x00B1, [0xB2] = 0x0406, [0xB3] = 0x0456,
        [0xB4] = 0x0491, [0xB5] = 0x00B5, [0xB6] = 0x00B6,
        [0xB7] = 0x00B7, [0xB8] = 0x0451, [0xB9] = 0x2116,
        [0xBA] = 0x0454, [0xBB] = 0x00BB, [0xBC] = 0x0458,
        [0xBD] = 0x0405, [0xBE] = 0x0455, [0xBF] = 0x0457,
    }
    for byte, cp in pairs(special) do CP1251[byte] = utf8_char(cp) end
    for cp = 0x410, 0x44F do
        CP1251[0xC0 + cp - 0x410] = utf8_char(cp)
    end
end

-- Перекодировка в UTF-8 по прологу <?xml encoding=...?>. Без пролога
-- или для utf-8 текст идёт как есть; windows-1251 — по таблице; прочие
-- кодировки не поддерживаем (не притворяемся, что умеем).
function M.to_utf8(text)
    if type(text) ~= "string" then return text end
    local encoding = text:match('encoding%s*=%s*"([^"]+)"')
        or text:match("encoding%s*=%s*'([^']+)'")
    if not encoding then return text end
    encoding = encoding:lower()
    if encoding == "utf-8" or encoding == "utf8" then return text end
    if encoding ~= "windows-1251" and encoding ~= "cp1251"
        and encoding ~= "1251" then
        return text
    end
    return (text:gsub("[\128-\255]", function(ch)
        return CP1251[ch:byte()] or ch
    end))
end

local NAMED = {
    ["&amp;"] = "&", ["&lt;"] = "<", ["&gt;"] = ">",
    ["&quot;"] = '"', ["&apos;"] = "'", ["&nbsp;"] = " ",
}

-- Декодирование сущностей: именованные + &#NNN; / &#xHHHH;
function M.decode_entities(s)
    s = tostring(s or "")
    if s:find("&", 1, true) == nil then return s end
    s = s:gsub("&#x([%x]+);", function(h)
        local n = tonumber(h, 16)
        return (n and n > 0 and n < 0x110000) and utf8_char(n) or ""
    end)
    s = s:gsub("&#(%d+);", function(d)
        local n = tonumber(d)
        return (n and n > 0 and n < 0x110000) and utf8_char(n) or ""
    end)
    return (s:gsub("&[%w#]+;", NAMED))
end

-- Локальное имя тега/атрибута: "d:getlastmodified" -> "getlastmodified"
function M.local_name(name)
    return tostring(name or ""):match("[^:]+$") or ""
end

-- Текст узла вместе с текстом потомков (для узлов-обёрток).
function M.node_text(node)
    if type(node) ~= "table" then return "" end
    local parts = { node.text or "" }
    for _, kid in ipairs(node.kids or {}) do
        parts[#parts + 1] = M.node_text(kid)
    end
    return table.concat(parts)
end

-- Все потомки (рекурсивно) с локальным именем name; NS-префикс игнорируется.
-- Порядок — «родитель раньше потомка» на каждом уровне.
function M.find_all(node, name)
    local out = {}
    if type(node) ~= "table" then return out end
    for _, kid in ipairs(node.kids or {}) do
        if M.local_name(kid.name) == name then out[#out + 1] = kid end
        for _, deep in ipairs(M.find_all(kid, name)) do
            out[#out + 1] = deep
        end
    end
    return out
end

-- Первый потомок с локальным именем name (рекурсивно) | nil.
function M.find_first(node, name)
    return (M.find_all(node, name))[1]
end

-- Атрибуты заголовка тега (без "<" и ">"): name="v", name='v'
-- или редко name=v (без кавычек, до пробела).
local function parse_tag_attrs(header)
    local attrs = {}
    local pos = 1
    while pos <= #header do
        local _, after, name = header:find("([%w_.:%-]+)%s*=%s*", pos)
        if not after then break end
        local q = header:sub(after + 1, after + 1)
        if q == "\"" or q == "'" then
            local v_end = header:find(q, after + 2, true)
            if not v_end then break end
            attrs[M.local_name(name)] = M.decode_entities(
                header:sub(after + 2, v_end - 1))
            pos = v_end + 1
        else
            local v_end = header:find("%s", after + 1) or #header + 1
            attrs[M.local_name(name)] = M.decode_entities(
                header:sub(after + 1, v_end - 1))
            pos = v_end
        end
    end
    return attrs
end

-- Основной разбор. Возвращает корневой узел или nil, причину.
function M.parse(text)
    if type(text) ~= "string" or text == "" then
        return nil, "пустой XML"
    end
    local s = text
    -- BOM до пролога (PHP-фиды иногда ставят EF BB BF)
    if s:sub(1, 3) == "\xEF\xBB\xBF" then s = s:sub(4) end
    -- не-UTF-8 кодировка из пролога (старые каталоги — windows-1251)
    s = M.to_utf8(s)
    -- пролог, DOCTYPE, комментарии — вне дерева
    s = s:gsub("<%?xml[^>]*%?>", "")
    s = s:gsub("<!%-%-.-%-%->", "")
    s = s:gsub("<!DOCTYPE[^>]*%[.-%]", "")
    s = s:gsub("<!DOCTYPE[^>]*>", "")

    local root = nil
    local stack = {}
    local pos = 1
    while pos <= #s do
        local lt = s:find("<", pos, true)
        if not lt then
            local tail = s:sub(pos)
            if #stack > 0 and tail:match("%S") then
                local top = stack[#stack]
                top.text = (top.text or "") .. M.decode_entities(tail)
            end
            break
        end
        local chunk = s:sub(pos, lt - 1)
        if #stack > 0 and chunk:match("%S") then
            local top = stack[#stack]
            top.text = (top.text or "") .. M.decode_entities(chunk)
        elseif #stack == 0 and chunk:match("%S") then
            return nil, "текст вне корневого элемента"
        end

        -- заголовок тега: до ">", но ">" внутри кавычек атрибута не считается
        local close = nil
        local in_quote = nil
        for i = lt + 1, #s do
            local ch = s:sub(i, i)
            if in_quote then
                if ch == in_quote then in_quote = nil end
            elseif ch == "\"" or ch == "'" then
                in_quote = ch
            elseif ch == ">" then
                close = i
                break
            end
        end
        if not close then return nil, "незакрытый тег" end
        local header = s:sub(lt + 1, close - 1)
        pos = close + 1

        if header:sub(1, 8) == "![CDATA[" then      -- CDATA до "]]>"
            local endpos = s:find("]]>", lt, true)
            if not endpos then return nil, "незакрытый CDATA" end
            if #stack > 0 then
                local top = stack[#stack]
                top.text = (top.text or "") .. s:sub(lt + 9, endpos - 1)
            end
            pos = endpos + 3
        elseif header:sub(1, 1) == "/" then          -- закрывающий тег
            local name = header:sub(2):match("^%s*(.-)%s*$")
            local top = table.remove(stack)
            if not top then
                return nil, "лишний закрывающий тег: " .. tostring(name)
            end
            if M.local_name(top.name) ~= M.local_name(name) then
                return nil, "несбалансированный тег: " ..
                    tostring(top.name) .. " / " .. tostring(name)
            end
            if #stack > 0 then
                table.insert(stack[#stack].kids, top)
            else
                root = root or top -- первый завершённый корневой элемент
            end
        elseif header:sub(-1) == "/" then            -- самозакрытый тег
            local name = header:sub(1, -2):match("^%s*([%w_.:%-]+)")
            if not name then return nil, "кривой тег: " .. header end
            local node = { name = name, attrs = parse_tag_attrs(header),
                           kids = {} }
            if #stack > 0 then
                table.insert(stack[#stack].kids, node)
            else
                root = root or node
            end
        else                                         -- открывающий тег
            local name = header:match("^%s*([%w_.:%-]+)")
            if not name then return nil, "кривой тег: " .. header end
            table.insert(stack, { name = name,
                                  attrs = parse_tag_attrs(header),
                                  kids = {} })
        end
    end
    if #stack > 0 then
        return nil, "незакрытый элемент: " .. tostring(stack[#stack].name)
    end
    if not root then return nil, "корневой элемент не найден" end
    return root
end

return M
