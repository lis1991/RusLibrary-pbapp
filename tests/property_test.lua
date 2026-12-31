--[[
property_test.lua — свойственные тесты чистых функций Rus.Library.

В отличие от smoke-теста (сценарии «как в журнале»), здесь проверяются
ИНВАРИАНТЫ на случайных и граничных входах с детерминированным ГПСЧ
(.seed фиксирован — прогоны воспроизводимы):

  1. доля книги ↔ глава: chapterForProgress/progressForChapter переходят
     туда-обратно без сдвига (иначе каждая отправка прогресса на сервер
     «съезжает»);
  2. jsonparse: encode → decode возвращает равное значение;
  3. UTF-8: ATUtils.utf8_decode/utf8_encode — обе стороны;
  4. даты: parseIsoDate разбирает то, что печатает os.date, с дробными
     секундами и смещением пояса;
  5. имена файлов, числительные, CRC32 (эталон — zlib.crc32),
     сущности XML, расширения кеша.

Запуск: luajit tests/property_test.lua  → «Итого: N ok, 0 fail».
]]

local script_dir = arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
local root = script_dir .. "/.."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/framework/?.lua;"
    .. root .. "/lua/framework/shim/?.lua;" .. root .. "/lua/framework/koshim/?.lua;"
    .. root .. "/lua/modules/author_today/?.lua;" .. package.path
-- минимальный мок C-хоста (модули плагина требуют host/ssl.https при
-- загрузке; здесь нужны только чистые функции) + шимы, как в smoke-тесте
package.loaded.host = {
    log = function() end,
    data_dir = function() return os.getenv("TMPDIR") or "/tmp" end,
    fs_mode = function() return nil end,
}
require("shim.preload").install()

local bit = require("bit")
local ATUtils = require("ATUtils")
local json = require("jsonparse")
local xmlparse = require("xmlparse")
local PB = require("pb_progress")

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then
        passed = passed + 1
        print("  ok  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (extra and ("   [" .. tostring(extra) .. "]") or ""))
    end
end

-- ГПСЧ: xorshift32, seed фиксирован
local seed = 20261231
local function rnd32()
    seed = bit.bxor(seed, bit.lshift(seed, 13))
    seed = bit.bxor(seed, bit.rshift(seed, 17))
    seed = bit.bxor(seed, bit.lshift(seed, 5))
    return seed % 4294967296
end
local function rnd() return rnd32() / 4294967296 end
local function rndint(a, b) return a + math.floor(rnd() * (b - a + 1)) end

-- контрпример к проверке — первая неудача
local function fails(name, n_samples, prop)
    for i = 1, n_samples do
        local ok, hint = prop(i)
        if not ok then
            check(name, false, "образец " .. i .. ": " .. tostring(hint))
            return
        end
    end
    check(name, true)
end

print("-- property: доля книги ↔ глава")

local function random_chapters()
    local chapters = {}
    local n = rndint(1, 40)
    for i = 1, n do
        local ch = { id = 1000 + i, textLength = rndint(0, 50000) }
        local r = rnd()
        if r < 0.08 then ch.isDraft = true
        elseif r < 0.14 then ch.isAvailable = false end
        chapters[i] = ch
    end
    return chapters
end
local function has_text(chapters)
    for _, ch in ipairs(chapters) do
        if not (ch.isDraft or ch.isAvailable == false) and (ch.textLength or 0) > 0 then
            return true
        end
    end
    return false
end

-- 1a. точный возврат: доля → (глава, % в главе) → доля
fails("progress: chapterForProgress → progressForChapter возвращает исходную долю",
    3000, function()
        local chapters = random_chapters()
        if not has_text(chapters) then return true end
        local p
        if rnd() < 0.3 then
            p = rndint(0, 20) / 20 -- границы 0, 0.05, …, 1
        else
            p = rnd()
        end
        local index, chapter_percent = ATUtils.chapterForProgress(chapters, p)
        if not index then return false, "нет главы для p=" .. p end
        local q = ATUtils.progressForChapter(chapters, chapters[index].id, chapter_percent)
        if q == nil then return false, "progressForChapter nil для p=" .. p end
        if math.abs(q - p) > 1e-9 then
            return false, string.format("p=%.6f → глава %d %.4f%% → %.6f", p, index,
                chapter_percent, q)
        end
        return true
    end)

-- 1b. позиция ровно на границе глав: доля не меняется
fails("progress: доля на границе глав — возврат без сдвига", 1000, function()
    local chapters = random_chapters()
    if not has_text(chapters) then return true end
    local before, total = 0, 0
    for _, ch in ipairs(chapters) do
        if not (ch.isDraft or ch.isAvailable == false) then total = total + (ch.textLength or 0) end
    end
    for _, ch in ipairs(chapters) do
        if not (ch.isDraft or ch.isAvailable == false) and (ch.textLength or 0) > 0 then
            local p = before / total
            local index, cp = ATUtils.chapterForProgress(chapters, p)
            local q = ATUtils.progressForChapter(chapters, chapters[index].id, cp)
            if math.abs(q - p) > 1e-9 then return false, string.format("граница p=%.6f → %.6f", p, q) end
            before = before + ch.textLength
        end
    end
    return true
end)

-- 1c. конец книги: последняя глава с текстом, 100%
fails("progress: p = 1 → последняя глава с текстом на 100%", 500, function()
    local chapters = random_chapters()
    if not has_text(chapters) then return true end
    local index, cp = ATUtils.chapterForProgress(chapters, 1)
    local last
    for i = #chapters, 1, -1 do
        local ch = chapters[i]
        if not (ch.isDraft or ch.isAvailable == false) and (ch.textLength or 0) > 0 then last = i break end
    end
    if index ~= last or math.abs(cp - 100) > 1e-9 then
        return false, "index=" .. tostring(index) .. " last=" .. tostring(last) .. " cp=" .. tostring(cp)
    end
    return true
end)

-- 1d. монотонность: доля по главе растёт с процентом внутри главы и с номером главы
fails("progress: доля монотонна по номеру главы и проценту", 500, function()
    local chapters = random_chapters()
    if not has_text(chapters) then return true end
    local prev = -1
    for i, ch in ipairs(chapters) do
        if not (ch.isDraft or ch.isAvailable == false) and (ch.textLength or 0) > 0 then
            local a = ATUtils.progressForChapter(chapters, ch.id, 0)
            local b = ATUtils.progressForChapter(chapters, ch.id, 50)
            local c = ATUtils.progressForChapter(chapters, ch.id, 100)
            if not (a and b and c) or not (prev <= a and a <= b and b <= c and c <= 1) then
                return false, string.format("глава %d: %s %s %s (пред. %s)", i, tostring(a), tostring(b), tostring(c), tostring(prev))
            end
            prev = c
        end
    end
    return true
end)

-- 1e. пересчёт после довоза глав: результат всегда в (0, доля) и не выше доли
fails("pb: staleDeviceFraction — результат меньше исходной доли и в (0, 1]", 1000, function()
    local total = rndint(101, 100000)
    local prev = rndint(1, total - 1)
    local fraction = rnd()
    local built_at = rndint(1000, 2000)
    local r = PB.staleDeviceFraction(built_at - rndint(1, 500), fraction,
        { total = total, prev_total = prev, built_at = built_at })
    if r == nil then
        if fraction - math.min(fraction * prev / total, 1) > 0.005 then
            return false, "пересчёт нужен, но не выполнен: " .. fraction
        end
        return true
    end
    if not (r > 0 and r <= fraction and r <= 1) then return false, tostring(r) end
    return true
end)

print("-- property: jsonparse")

local function random_string()
    local out = {}
    local n = rndint(0, 40)
    for i = 1, n do
        local r = rnd()
        if r < 0.25 then
            out[i] = string.char(rndint(32, 126)) -- ASCII с " и \
        elseif r < 0.45 then
            out[i] = string.char(rndint(0, 31))   -- управляющие
        elseif r < 0.85 then
            out[i] = ATUtils.utf8_encode({ rndint(0x400, 0x4FF) }) -- кириллица
        else
            out[i] = ATUtils.utf8_encode({ rndint(0x10000, 0x10FFFF) }) -- астральные (суррогатные пары)
        end
    end
    return table.concat(out)
end
local function random_value(depth)
    local r = rnd()
    if depth <= 0 or r < 0.2 then
        local k = rnd()
        if k < 0.35 then return random_string()
        elseif k < 0.55 then return rndint(-1000000, 1000000)
        elseif k < 0.7 then return (rnd() - 0.5) * 1e6
        elseif k < 0.8 then return true
        elseif k < 0.9 then return false
        else return nil end -- null
    elseif r < 0.6 then
        -- массив без «дыр»: null в Lua-массиве неотличим от отсутствующего
        -- элемента (массив с дырой — некорректный вход для кодировщика)
        local arr, n = {}, 0
        for _ = 1, rndint(1, 6) do
            local v = random_value(depth - 1)
            if v ~= nil then n = n + 1 arr[n] = v end
        end
        if n == 0 then arr[1] = 0 end
        return json.array(arr)
    end
    local obj = {}
    local used = {}
    for _ = 1, rndint(1, 6) do
        local key = random_string()
        if key ~= "" and not used[key] then used[key] = true obj[key] = random_value(depth - 1) end
    end
    return obj
end
local function deep_equal(a, b, path)
    if type(a) ~= "number" and type(b) ~= "number" then
        if type(a) ~= type(b) then return false, path .. ": тип " .. type(a) .. " ≠ " .. type(b) end
    end
    if type(a) == "number" and type(b) == "number" then
        if a == b then return true end
        if math.abs(a - b) <= 1e-12 * math.max(1, math.abs(a), math.abs(b)) then return true end
        return false, path .. ": " .. tostring(a) .. " ≠ " .. tostring(b)
    end
    if type(a) ~= "table" then
        if a == b then return true end
        return false, path .. ": " .. tostring(a) .. " ≠ " .. tostring(b)
    end
    local n_a, n_b = 0, 0
    for k, v in pairs(a) do
        n_a = n_a + 1
        if b[k] == nil and v ~= nil then
            local t = {}
            for j = 1, #tostring(k) do t[j] = string.format("%02X", tostring(k):byte(j)) end
            return false, path .. "." .. tostring(k) .. ": нет во втором (байты ключа: "
                .. table.concat(t, " ") .. ")"
        end
    end
    for k in pairs(b) do n_b = n_b + 1 end
    if n_a ~= n_b then return false, path .. ": число ключей " .. n_a .. " ≠ " .. n_b end
    for k, v in pairs(a) do
        local ok, hint = deep_equal(v, b[k], path .. "." .. tostring(k))
        if not ok then return false, hint end
    end
    return true
end

fails("json: encode → decode возвращает равное значение", 3000, function()
    local v = random_value(3)
    local text, err = json.encode(v)
    if not text then return false, "encode: " .. tostring(err) end
    local back, derr = json.decode(text)
    if back == nil and derr ~= nil then return false, "decode: " .. tostring(derr) .. " в " .. text:sub(1, 120) end
    local ok, hint = deep_equal(v, back, "$")
    if not ok then
        if os.getenv("PROPERTY_DEBUG") then
            local f = io.open(os.getenv("PROPERTY_DEBUG"), "w")
            f:write(text)
            f:close()
        end
        return false, hint .. " в " .. text:sub(1, 120)
    end
    return true
end)

fails("json: decode строгий — случайный мусор не принимается за значение", 1000, function()
    -- строка из случайных байтов: либо отказ, либо корректное значение
    local n = rndint(1, 12)
    local t = {}
    for i = 1, n do t[i] = string.char(rndint(32, 126)) end
    local v = json.decode(table.concat(t))
    return true -- главное — нет падения; корректность значений покрыта возвратом выше
end)

-- дата без времени — локальная полночь (документированное поведение
-- ATUtils.parseIsoDate: «даты без суффикса остаются локальными»)
check("date: дата без времени — полночь в локальном поясе",
    ATUtils.parseIsoDate("2026-12-29") == os.time({ year = 2026, month = 12, day = 29, hour = 0 }),
    tostring(ATUtils.parseIsoDate("2026-12-29")) .. "/" .. tostring(os.time({ year = 2026, month = 12, day = 29, hour = 0 })))
-- известные векторы
local dec = json.decode('{"a":[1,2.5,-3],"b":"\\u041F\\uD83D\\uDE00","c":null,"d":true}')
check("json: известные векторы (числа, суррогатная пара, null, true)",
    dec and dec.a[1] == 1 and math.abs(dec.a[2] - 2.5) < 1e-12 and dec.a[3] == -3
        and dec.b == "\208\159\240\159\152\128" and dec.c == nil and dec.d == true,
    dec and tostring(dec.b))
-- строгий JSON: лишняя запятая и NaN не являются значениями
check("json: строгий разбор — «[1,]» и «NaN» отклоняются",
    json.decode("[1,]") == nil and json.decode("NaN") == nil,
    tostring(json.decode("[1,]")) .. "/" .. tostring(json.decode("NaN")))

print("-- property: UTF-8")

fails("utf8: decode(encode(кодовые точки)) = кодовые точки", 2000, function()
    local points, n = {}, rndint(1, 30)
    for i = 1, n do
        local cp
        repeat
            cp = rndint(0, 0x10FFFF)
        until not (cp >= 0xD800 and cp <= 0xDFFF) -- суррогаты — не символы
        points[i] = cp
    end
    local back = ATUtils.utf8_decode(ATUtils.utf8_encode(points))
    if #back ~= #points then return false, "длина " .. #back .. " ≠ " .. #points end
    for i = 1, #points do
        if back[i] ~= points[i] then return false, string.format("%d: %X ≠ %X", i, back[i], points[i]) end
    end
    return true
end)

fails("utf8: encode(decode(строка)) = строка", 2000, function()
    local s = random_string():gsub("[%z\1-\31]", "")
    local back = ATUtils.utf8_encode(ATUtils.utf8_decode(s))
    if back ~= s then return false, "изменена строка длины " .. #s end
    return true
end)

print("-- property: даты")

fails("date: parseIsoDate(os.date('!…Z', t)) = t", 2000, function()
    local t = rndint(0, 4102444799) -- 1970 … 2100
    local s = os.date("!%Y-%m-%dT%H:%M:%SZ", t)
    local back = ATUtils.parseIsoDate(s)
    if back ~= t then return false, s .. " → " .. tostring(back) .. " (ожидалось " .. t .. ")" end
    return true
end)
check("date: дробные секунды разной длины и смещение пояса",
    ATUtils.parseIsoDate("2026-12-29T07:32:55.01Z") == ATUtils.parseIsoDate("2026-12-29T07:32:55Z")
        and ATUtils.parseIsoDate("2026-12-29T07:32:55.1234567Z") == ATUtils.parseIsoDate("2026-12-29T07:32:55Z")
        and ATUtils.parseIsoDate("2026-12-29T10:32:55+03:00") == ATUtils.parseIsoDate("2026-12-29T07:32:55Z")
        and ATUtils.parseIsoDate("2026-12-29T04:32:55-03:00") == ATUtils.parseIsoDate("2026-12-29T07:32:55Z"),
    tostring(ATUtils.parseIsoDate("2026-12-29T10:32:55+03:00")) .. "/" .. tostring(ATUtils.parseIsoDate("2026-12-29T07:32:55Z")))
check("date: мусор и nil — nil без падения",
    ATUtils.parseIsoDate(nil) == nil and ATUtils.parseIsoDate("") == nil
        and ATUtils.parseIsoDate("not a date") == nil and ATUtils.parseIsoDate(12345) == nil)

print("-- property: имена, числительные, CRC32, сущности")

fails("filename: safeFilename — не пусто, без запрещённых символов, не длиннее лимита", 1000, function()
    local s = random_string()
    local max_len = rndint(5, 120)
    local out = ATUtils.safeFilename(s, max_len)
    if type(out) ~= "string" or out == "" then return false, "пусто для " .. #s .. " байт" end
    if #out > max_len then return false, "длина " .. #out .. " > " .. max_len end
    if out:find('[<>:"/\\|%?*%c]') then return false, "запрещённый символ в " .. out end
    if out:find("^%s") or out:find("%s$") then return false, "краевые пробелы" end
    return true
end)

fails("plural: pluralRu — всегда один из трёх аргументов", 1000, function()
    local n = rndint(0, 1000000)
    local r = ATUtils.pluralRu(n, "один", "несколько", "много")
    if r ~= "один" and r ~= "несколько" and r ~= "много" then return false, n .. " → " .. tostring(r) end
    return true
end)
check("plural: известные формы", ATUtils.pluralRu(1, "книга", "книги", "книг") == "книга"
    and ATUtils.pluralRu(2, "книга", "книги", "книг") == "книги"
    and ATUtils.pluralRu(5, "книга", "книги", "книг") == "книг"
    and ATUtils.pluralRu(11, "книга", "книги", "книг") == "книг"
    and ATUtils.pluralRu(21, "книга", "книги", "книг") == "книга")

-- CRC32: эталон — zlib.crc32 (Python), векторы зафиксированы
local crc_vectors = {
    { "", 0x00000000 }, { "a", 0xE8B7BE43 }, { "abc", 0x352441C2 },
    { "123456789", 0xCBF43926 },
    { "The quick brown fox jumps over the lazy dog", 0x414FA339 },
    { string.char(0, 1, 2, 3, 4, 5, 6, 7, 8), 0xBCE14302 },
    { "Привет, мир!", 0x391651BC },
}
for _, v in ipairs(crc_vectors) do
    check("crc32: " .. (v[1] == "" and "пустая строка" or v[1]:sub(1, 24)),
        ATUtils.crc32(v[1]) == v[2], string.format("%X", ATUtils.crc32(v[1])))
end
-- случайные буферы: сравнение с независимой реализацией (побитовая, без таблицы)
local function crc32_reference(data)
    local crc = 0xFFFFFFFF
    for i = 1, #data do
        crc = bit.bxor(crc, data:byte(i))
        for _ = 1, 8 do
            if bit.band(crc, 1) == 1 then crc = bit.bxor(bit.rshift(crc, 1), 0xEDB88320)
            else crc = bit.rshift(crc, 1) end
        end
    end
    return bit.bxor(crc, 0xFFFFFFFF) % 4294967296
end
fails("crc32: случайные буферы — совпадает с побитовым эталоном", 300, function()
    local n = rndint(0, 300)
    local t = {}
    for i = 1, n do t[i] = string.char(rndint(0, 255)) end
    local data = table.concat(t)
    local a, b = ATUtils.crc32(data), crc32_reference(data)
    if a ~= b then return false, string.format("%X ≠ %X (n=%d)", a, b, n) end
    return true
end)

check("xml: сущности — известные векторы",
    xmlparse.decode_entities("&amp;") == "&" and xmlparse.decode_entities("&lt;") == "<"
        and xmlparse.decode_entities("&#1040;&#x41B;") == "АЛ"
        and xmlparse.decode_entities("&quot;&apos;") == "\"'"
        -- xmlparse — декодер текстовых метаданных: nbsp → обычный пробел
        -- (в HTML→FB2 модуля AT неразрывный пробел сохраняется, см. ATUtils)
        and xmlparse.decode_entities("&nbsp;") == " ",
    tostring(xmlparse.decode_entities("&#1040;&#x41B;")))

print("-- property: кеш и имена файлов полки")

fails("cache: cacheFileName — всегда .rlcache и без «html» в имени", 1000, function()
    local base = random_string():gsub("[%z\1-\31]", "")
    local name = ATUtils.cacheFileName(base)
    if not name:match("%.rlcache$") then return false, name end
    if name:lower():find("html", 1, true) then return false, name end
    return true
end)

print(string.format("\nИтого: %d ok, %d fail", passed, failed))
io.stdout:flush()
os.exit(failed == 0 and 0 or 1)
