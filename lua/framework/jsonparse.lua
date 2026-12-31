--[[
jsonparse.lua — компактный JSON-кодек фреймворка на чистом Lua
(Lua 5.1/LuaJIT), без внешних зависимостей. Живёт рядом с xmlparse.lua:
XML парсит xmlparse, JSON — jsonparse.

Потребители: OPDS 2 (OPDSClient), desktopreg (view.json), cookievault
(импорт cookies JSON), ЛитРес и WB-Books (site-API), Яндекс.Книги
(мобильный шлюз; их старый модульный yb_json.lua — тонкая обёртка над
этим файлом и оставлен ради обратной совместимости require'ов).

decode(text) -> значение | nil, ошибка
  объекты/массивы/строки/числа/true/false/null; \uXXXX с суррогатными
  парами -> UTF-8.

encode(value) -> строка | nil, ошибка
  таблицы: массивы -> массивы, словари -> объекты (порядка пар нет —
  как в любом JSON-кодеке Lua); рекурсия ограничена depth_guard.

Формат чисел: целые без точки, дробные через %.14g — тела запросов
GraphQL/шлюзов содержат только строки/булевы/списки, так что запаса
хватает.
]]
local M = {}

-- ------------------------------------------------------------------
-- decode
-- ------------------------------------------------------------------

-- Lua 5.1 не знает оператора '//': целочисленное деление через math.floor
local function floor_div(a, b) return math.floor(a / b) end

local function utf8_encode_cp(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        local b1 = 0xC0 + floor_div(cp, 0x40)
        return string.char(b1, 0x80 + (cp % 0x40))
    elseif cp < 0x10000 then
        -- 3 байта: E0|cp>>12, 80|(cp>>6)&3F, 80|cp&3F
        return string.char(0xE0 + floor_div(cp, 0x1000),
            0x80 + (floor_div(cp, 0x40) % 0x40),
            0x80 + (cp % 0x40))
    end
    -- 4 байта: F0|cp>>18, 80|(cp>>12)&3F, 80|(cp>>6)&3F, 80|cp&3F
    return string.char(0xF0 + floor_div(cp, 0x40000),
        0x80 + (floor_div(cp, 0x1000) % 0x40),
        0x80 + (floor_div(cp, 0x40) % 0x40),
        0x80 + (cp % 0x40))
end

local parser

local ESCAPES = {
    ['"'] = '"', ['\\'] = '\\', ["/"] = "/",
    b = "\b", f = "\f", n = "\n", r = "\r", t = "\t",
}

local HEX = {}
for i = 0, 9 do HEX[string.byte("0") + i] = i end
for i = 0, 5 do HEX[string.byte("a") + i] = 10 + i end
for i = 0, 5 do HEX[string.byte("A") + i] = 10 + i end

local function parse_string(text, pos)
    -- pos указывает на открывающую кавычку; возвращает строку и новую позицию
    local buf = {}
    local i = pos + 1
    local n = #text
    while i <= n do
        local byte = string.byte(text, i)
        if byte == 0x22 then -- '"' конец строки
            return table.concat(buf), i + 1
        elseif byte == 0x5C then -- '\'
            local esc = text:sub(i + 1, i + 1)
            if ESCAPES[esc] then
                buf[#buf + 1] = ESCAPES[esc]
                i = i + 2
            elseif esc == "u" then
                local hex = text:sub(i + 2, i + 5)
                if #hex < 4 or not hex:match("^%x%x%x%x$") then
                    return nil, "некорректная \\u-последовательность на позиции " .. i
                end
                local cp = tonumber(hex, 16)
                i = i + 6
                if cp >= 0xD800 and cp <= 0xDBFF then
                    -- старшая половина суррогатной пары: ждём \uDC00-\uDFFF
                    local low_hex = text:match("^\\u(%x%x%x%x)", i)
                    if low_hex then
                        local low = tonumber(low_hex, 16)
                        if low >= 0xDC00 and low <= 0xDFFF then
                            cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
                            i = i + 6
                        end
                    end
                end
                if cp >= 0xD800 and cp <= 0xDFFF then
                    cp = 0xFFFD -- одиночная половина пары: символ замены
                end
                buf[#buf + 1] = utf8_encode_cp(cp)
            else
                return nil, "неизвестный escape '\\" .. esc .. "' на позиции " .. i
            end
        elseif byte < 0x20 then
            return nil, "управляющий символ внутри строки на позиции " .. i
        else
            -- обычный символ: копируем «куски» до следующего \ или "
            local chunk_end = text:find('[%z\1-\31"\\]', i + 1) or n + 1
            buf[#buf + 1] = text:sub(i, chunk_end - 1)
            i = chunk_end
        end
    end
    return nil, "строка не закрыта"
end

local function skip_ws(text, pos)
    local _, e = text:find("^[ \t\r\n]+", pos)
    return (e or pos - 1) + 1
end

local function parse_number(text, pos)
    local num_str = text:match("^%-?%d+%.?%d*[eE][+-]?%d+", pos)
        or text:match("^%-?%d+%.%d+", pos)
        or text:match("^%-?%d+", pos)
    if not num_str then return nil, "некорректное число на позиции " .. pos end
    -- RFC 8259: ведущие нули запрещены ("01", "-007" — не JSON)
    if num_str:match("^%-?0%d") then
        return nil, "ведущий нуль в числе запрещён (RFC 8259) на позиции " .. pos
    end
    local value = tonumber(num_str)
    if value == nil then return nil, "не удалось разобрать число " .. num_str end
    return value, pos + #num_str
end

-- forward declaration для взаимной рекурсии
parser = {}

function parser.parse_value(text, pos, depth)
    if depth > 64 then return nil, "слишком глубокая вложенность JSON" end
    pos = skip_ws(text, pos)
    local ch = text:sub(pos, pos)
    if ch == "{" then
        return parser.parse_object(text, pos, depth)
    elseif ch == "[" then
        return parser.parse_array(text, pos, depth)
    elseif ch == '"' then
        return parse_string(text, pos)
    elseif ch == "t" then
        if text:sub(pos, pos + 3) == "true" then return true, pos + 4 end
        return nil, "некорректный литерал на позиции " .. pos
    elseif ch == "f" then
        if text:sub(pos, pos + 4) == "false" then return false, pos + 5 end
        return nil, "некорректный литерал на позиции " .. pos
    elseif ch == "n" then
        if text:sub(pos, pos + 3) == "null" then return nil, pos + 4 end
        return nil, "некорректный литерал на позиции " .. pos
    elseif ch == "" then
        return nil, "неожиданный конец JSON"
    else
        return parse_number(text, pos)
    end
end

function parser.parse_object(text, pos, depth)
    local obj = {}
    pos = pos + 1 -- '{'
    pos = skip_ws(text, pos)
    if text:sub(pos, pos) == "}" then return obj, pos + 1 end
    while true do
        pos = skip_ws(text, pos)
        if text:sub(pos, pos) ~= '"' then
            return nil, "ожидался ключ объекта на позиции " .. pos
        end
        local key
        key, pos = parse_string(text, pos)
        if key == nil then return nil, pos end
        pos = skip_ws(text, pos)
        if text:sub(pos, pos) ~= ":" then
            return nil, "ожидался ':' после ключа на позиции " .. pos
        end
        local value
        value, pos = parser.parse_value(text, pos + 1, depth + 1)
        if type(pos) ~= "number" then return nil, pos end
        obj[key] = value
        pos = skip_ws(text, pos)
        local sep = text:sub(pos, pos)
        if sep == "}" then return obj, pos + 1 end
        if sep ~= "," then
            return nil, "ожидался ',' или '}' на позиции " .. pos
        end
        pos = pos + 1
    end
end

function parser.parse_array(text, pos, depth)
    local arr = {}
    pos = pos + 1 -- '['
    pos = skip_ws(text, pos)
    if text:sub(pos, pos) == "]" then return arr, pos + 1 end
    local i = 0
    while true do
        local value
        value, pos = parser.parse_value(text, pos, depth + 1)
        if type(pos) ~= "number" then return nil, pos end
        i = i + 1
        arr[i] = value
        pos = skip_ws(text, pos)
        local sep = text:sub(pos, pos)
        if sep == "]" then return arr, pos + 1 end
        if sep ~= "," then
            return nil, "ожидался ',' или ']' на позиции " .. pos
        end
        pos = pos + 1
    end
end

function M.decode(text)
    if type(text) ~= "string" or text == "" then
        return nil, "пустой или некорректный JSON-текст"
    end
    local value, pos = parser.parse_value(text, 1, 0)
    if type(pos) ~= "number" then return nil, pos end
    pos = skip_ws(text, pos)
    if pos <= #text then
        return nil, "лишние данные после JSON на позиции " .. pos
    end
    return value
end

-- ------------------------------------------------------------------
-- encode
-- ------------------------------------------------------------------

local function encode_string(s)
    local out = { '"' }
    local i = 1
    local n = #s
    while i <= n do
        local byte = string.byte(s, i)
        local ch = s:sub(i, i)
        if byte == 0x22 then
            out[#out + 1] = '\\"'
            i = i + 1
        elseif byte == 0x5C then
            out[#out + 1] = "\\\\"
            i = i + 1
        elseif byte == 0x0A then
            out[#out + 1] = "\\n"; i = i + 1
        elseif byte == 0x0D then
            out[#out + 1] = "\\r"; i = i + 1
        elseif byte == 0x09 then
            out[#out + 1] = "\\t"; i = i + 1
        elseif byte == 0x08 then
            out[#out + 1] = "\\b"; i = i + 1
        elseif byte == 0x0C then
            out[#out + 1] = "\\f"; i = i + 1
        elseif byte < 0x20 then
            out[#out + 1] = string.format("\\u%04x", byte)
            i = i + 1
        else
            -- копируем кусок до следующего спецсимвола. NUL (байт 0) обязан
            -- входить в класс остановки: без него быстрый путь копировал его
            -- как есть, и на выходе получался недопустимый JSON (свойственный
            -- тест encode → decode)
            local nxt = s:find('["\\%z\1-\31]', i + 1) or n + 1
            out[#out + 1] = s:sub(i, nxt - 1)
            i = nxt
        end
    end
    out[#out + 1] = '"'
    return table.concat(out)
end

local function is_array(t)
    -- Явный маркер массива: пустую Lua-таблицу нельзя отличить от пустого
    -- объекта, а схемам GraphQL нужен именно массив (notificationFilters,
    -- contentFilter в телах мобильного шлюза). jsonparse.array({}) кодирует
    -- такой список как [], без маркера — как {} (см. комментарий ниже).
    local mt = getmetatable(t)
    if mt and mt.__jsontype == "array" then return true end
    local i = 0
    for _ in pairs(t) do
        i = i + 1
        if t[i] == nil then return false end
    end
    -- Пустая таблица кодируется как объект {}: в Lua {} и [] неразличимы,
    -- но тела GraphQL-запросов — всегда объекты («variables»: {} в HAR),
    -- а Apollo отвергает массив 400-й «`variables` in a POST body must be
    -- an object if provided» — реальный bff-400 (121 байт) с устройства,
    -- лог и скриншот 2026-12-16 08:40; до фикса encode({}) давал [].
    if i == 0 then return false end
    return true
end

local function encode_value(value, depth)
    if depth > 64 then return nil, "слишком глубокая вложенность" end
    local vtype = type(value)
    if value == nil then return "null" end
    if vtype == "boolean" then return tostring(value) end
    if vtype == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            return nil, "число не представимо в JSON"
        end
        if value % 1 == 0 and math.abs(value) < 2 ^ 53 then
            return string.format("%d", value)
        end
        return string.format("%.14g", value)
    end
    if vtype == "string" then return encode_string(value) end
    if vtype == "table" then
        if is_array(value) then
            local parts = {}
            for i = 1, #value do
                local piece, err = encode_value(value[i], depth + 1)
                if piece == nil then return nil, err end
                parts[i] = piece
            end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local parts = {}
        for k, v in pairs(value) do
            if type(k) ~= "string" then
                return nil, "ключ объекта должен быть строкой"
            end
            local piece, err = encode_value(v, depth + 1)
            if piece == nil then return nil, err end
            parts[#parts + 1] = encode_string(k) .. ":" .. piece
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return nil, "значение типа " .. vtype .. " нельзя закодировать"
end

function M.encode(value)
    local text, err = encode_value(value, 0)
    if text == nil then return nil, err end
    return text
end

-- Пустой массив в JSON: Lua-таблица {} без содержимого кодируется
-- объектом (см. is_array), схема GraphQL ждёт список. Помеченная этой
-- функцией таблица кодируется как [] даже пустой.
function M.array(list)
    return setmetatable(list or {}, { __jsontype = "array" })
end

return M
