--[[
yb_zip.lua — сборка ZIP-архива методом STORE (без сжатия), чистый Lua.

Зачем: EPUB — это ZIP. mimetype обязан идти первой записью и быть
несжатым (требование EPUB-спецификации); остальные записи тоже можно
хранить несжатыми — файл крупнее, чем с DEFLATE, но полностью валиден
(проверяется python zipfile / unzip -t в тестах). DEFLATE на чистом Lua
не реализуем разумно, а внешние зависимости (zlib через ffi) — лишняя
связность для v1.

CRC32 — стандартный zlib-полином 0xEDB88320 (алгоритм тот же, что в
ATUtils.crc32; в тестах результаты сверяются).
]]
local M = {}

-- 32-битный XOR: на LuaJIT bit.bxor, на чистом Lua — поразрядный фолбэк
local ok_bit, bit = pcall(require, "bit")
local bxor32
if ok_bit and bit and bit.bxor then
    bxor32 = bit.bxor
else
    bxor32 = function(a, b)
        local res, power = 0, 1
        for _ = 1, 32 do
            local aa, bb = a % 2, b % 2
            if aa ~= bb then res = res + power end
            a = (a - aa) / 2
            b = (b - bb) / 2
            power = power * 2
        end
        return res
    end
end

-- результат bit.bxor — signed int32: нормализуем в 0..2^32-1
local function norm32(v) return v % 4294967296 end

local crc32_table
local function build_crc32_table()
    local t = {}
    for n = 0, 255 do
        local c = n
        for _ = 1, 8 do
            if c % 2 == 1 then
                c = norm32(bxor32(math.floor(c / 2), 0xEDB88320))
            else
                c = math.floor(c / 2)
            end
        end
        t[n] = c
    end
    return t
end

-- zlib-crc32. Эталон: crc32("123456789") == 0xCBF43926.
function M.crc32(data)
    crc32_table = crc32_table or build_crc32_table()
    local c = 0xFFFFFFFF
    for i = 1, #data do
        local index = bxor32(c % 256, data:byte(i)) % 256
        c = norm32(bxor32(math.floor(c / 256), crc32_table[index]))
    end
    return norm32(bxor32(c, 0xFFFFFFFF)) -- финальная инверсия, обязательна
end

local function u16(v)
    return string.char(v % 256, math.floor(v / 256) % 256)
end

local function u32(v)
    return string.char(v % 256, math.floor(v / 256) % 256,
        math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
end

--[[
build(entries) -> бинарная строка ZIP.
entries: упорядоченный массив { name = "OEBPS/…", data = "строка байтов" }.
Все записи STORE (метод 0), флаг UTF-8 имён (0x0800), время/дата DOS = 0.
]]
function M.build(entries)
    local locals_, centrals = {}, {}
    local offset = 0
    for _, e in ipairs(entries) do
        local name = tostring(e.name or "")
        local data = e.data or ""
        local crc = M.crc32(data)
        local local_header =
            u32(0x04034b50) .. u16(20) .. u16(0x0800) .. u16(0) .. -- сигнатура, версия, флаги, метод=0
            u16(0) .. u16(0) ..                                     -- время, дата DOS
            u32(crc) .. u32(#data) .. u32(#data) ..                 -- crc, сжатый и несжатый размер
            u16(#name) .. u16(0) ..                                 -- длина имени, доп. поля
            name .. data
        locals_[#locals_ + 1] = local_header

        centrals[#centrals + 1] =
            u32(0x02014b50) .. u16(20) .. u16(20) .. u16(0x0800) .. u16(0) ..
            u16(0) .. u16(0) ..
            u32(crc) .. u32(#data) .. u32(#data) ..
            u16(#name) .. u16(0) .. u16(0) .. u16(0) .. u16(0) ..
            u32(0) .. u32(offset) ..
            name

        offset = offset + #local_header
    end

    local central_dir = table.concat(centrals)
    local eocd =
        u32(0x06054b50) .. u16(0) .. u16(0) ..
        u16(#entries) .. u16(#entries) ..
        u32(#central_dir) .. u32(offset) .. u16(0)

    return table.concat(locals_) .. central_dir .. eocd
end

return M
