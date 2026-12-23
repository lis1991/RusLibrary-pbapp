--[[
yb_aes.lua — AES-CBC расшифровка (128/192/256), чистый Lua 5.1/LuaJIT.

Зачем: OPF/NCX/container в metadata/v4 Яндекс Книг зашифрованы AES-CBC,
IV — первые 16 байт данных, паддинг PKCS7 (так работает и
YandexBooksExtractor: aesDecrypt). Ключ из metadata_secret — base64
строка в 44 символа = 32 байта, т.е. фактически AES-256.

Только decrypt: шифровать нечего, поэтому половина стандарта
(encrypt-раунды) не реализована — меньше кода, меньше поверхность ошибок.
S-box строится программно (мультиобратный элемент в GF(2^8) + аффинное
преобразование), а не вписывается таблицей — исключены опечатки в данных.
Корректность гарантируют офлайн-тесты: фикстуры, зашифрованные openssl
(aes-128/192/256-cbc), расшифровка обязана совпасть байт-в-байт.
]]
local M = {}

-- XOR: на LuaJIT используем bit.bxor, на чистом Lua — поразрядный фолбэк
local ok_bit, bit = pcall(require, "bit")
local bxor
if ok_bit and bit and bit.bxor then
    bxor = bit.bxor
else
    bxor = function(a, b)
        local res, power = 0, 1
        for _ = 1, 8 do
            local aa, bb = a % 2, b % 2
            if aa ~= bb then res = res + power end
            a = (a - aa) / 2
            b = (b - bb) / 2
            power = power * 2
        end
        return res
    end
end

-- GF(2^8), полином x^8+x^4+x^3+x+1 (0x11b)
local function xtime(a)
    local a2 = a * 2
    if a2 > 255 then a2 = a2 - 256 end
    if a >= 128 then a2 = bxor(a2, 0x1b) end
    return a2
end

local function gmul(a, b)
    local res = 0
    for _ = 1, 8 do
        if b % 2 == 1 then res = bxor(res, a) end
        b = math.floor(b / 2)
        if b == 0 then break end
        a = xtime(a)
    end
    return res
end

-- S-box: s(x) = affine(inv(x)); строится один раз
local sbox, rsbox = {}, {}
do
    local inv = { [0] = 0 }
    for a = 1, 255 do
        for b = a, 255 do
            if gmul(a, b) == 1 then
                inv[a] = b
                inv[b] = a
                break
            end
        end
    end
    local function rotl8(b, n)
        return (b * 2 ^ n) % 256 + math.floor(b / 2 ^ (8 - n))
    end
    for i = 0, 255 do
        local t = inv[i]
        local s = bxor(bxor(bxor(bxor(bxor(t, rotl8(t, 1)), rotl8(t, 2)),
            rotl8(t, 3)), rotl8(t, 4)), 0x63)
        sbox[i] = s
        rsbox[s] = i
    end
end

local RCON = { 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36 }

-- Расширение ключа (Nk = 4/6/8 слов, Nr = Nk + 6). Результат кешируется
-- по строке ключа: в одном скачивании ключ один на три расшифровки.
local ctx_cache = {}
local function expand(key)
    local cached = ctx_cache[key]
    if cached then return cached end

    local Nk = #key / 4
    if Nk ~= 4 and Nk ~= 6 and Nk ~= 8 then
        error("yb_aes: длина ключа должна быть 16/24/32 байта, получено " .. #key, 0)
    end
    local Nr = Nk + 6
    local w = {}
    for i = 0, Nk - 1 do
        w[i] = { key:byte(4 * i + 1, 4 * i + 4) }
    end
    for i = Nk, 4 * Nr + 3 do
        local t1, t2, t3, t4 = w[i - 1][1], w[i - 1][2], w[i - 1][3], w[i - 1][4]
        if i % Nk == 0 then
            -- RotWord + SubWord + Rcon
            t1, t2, t3, t4 = sbox[t2], sbox[t3], sbox[t4], sbox[t1]
            t1 = bxor(t1, RCON[i / Nk])
        elseif Nk > 6 and i % Nk == 4 then
            t1, t2, t3, t4 = sbox[t1], sbox[t2], sbox[t3], sbox[t4]
        end
        w[i] = { bxor(w[i - Nk][1], t1), bxor(w[i - Nk][2], t2),
                 bxor(w[i - Nk][3], t3), bxor(w[i - Nk][4], t4) }
    end
    -- round key r — плоский массив 16 байт в том же порядке, что у state:
    -- state-байт (4*c + j + 1) ключится словом w[4*r + c][j + 1]
    local rk = {}
    for r = 0, Nr do
        local bytes = {}
        for c = 0, 3 do
            local word = w[4 * r + c]
            bytes[#bytes + 1] = word[1]
            bytes[#bytes + 1] = word[2]
            bytes[#bytes + 1] = word[3]
            bytes[#bytes + 1] = word[4]
        end
        rk[r] = bytes
    end

    cached = { rk = rk, Nr = Nr }
    ctx_cache[key] = cached
    return cached
end

local function inv_shift_rows(s)
    local out = {}
    for r = 0, 3 do
        for c = 0, 3 do
            out[r + 4 * c + 1] = s[r + 4 * ((c - r) % 4) + 1]
        end
    end
    return out
end

local function inv_sub_bytes(s)
    local out = {}
    for i = 1, 16 do out[i] = rsbox[s[i]] end
    return out
end

local function add_round_key(s, rk)
    local out = {}
    for i = 1, 16 do out[i] = bxor(s[i], rk[i]) end
    return out
end

local function inv_mix_columns(s)
    local out = {}
    for c = 0, 3 do
        local s0, s1, s2, s3 = s[4 * c + 1], s[4 * c + 2], s[4 * c + 3], s[4 * c + 4]
        out[4 * c + 1] = bxor(bxor(bxor(gmul(s0, 0x0e), gmul(s1, 0x0b)),
            gmul(s2, 0x0d)), gmul(s3, 0x09))
        out[4 * c + 2] = bxor(bxor(bxor(gmul(s0, 0x09), gmul(s1, 0x0e)),
            gmul(s2, 0x0b)), gmul(s3, 0x0d))
        out[4 * c + 3] = bxor(bxor(bxor(gmul(s0, 0x0d), gmul(s1, 0x09)),
            gmul(s2, 0x0e)), gmul(s3, 0x0b))
        out[4 * c + 4] = bxor(bxor(bxor(gmul(s0, 0x0b), gmul(s1, 0x0d)),
            gmul(s2, 0x09)), gmul(s3, 0x0e))
    end
    return out
end

-- Обратный шифр одного блока (FIPS-197 InvCipher)
local function inv_cipher(block, ctx)
    local s = {}
    for i = 1, 16 do s[i] = bxor(block[i], ctx.rk[ctx.Nr][i]) end
    for round = ctx.Nr - 1, 1, -1 do
        s = inv_shift_rows(s)
        s = inv_sub_bytes(s)
        s = add_round_key(s, ctx.rk[round])
        s = inv_mix_columns(s)
    end
    s = inv_shift_rows(s)
    s = inv_sub_bytes(s)
    s = add_round_key(s, ctx.rk[0])
    return s
end

function M.unpad_pkcs7(plain)
    local n = plain:byte(-1)
    if not n or n < 1 or n > 16 or #plain < n then
        return nil, "неверный PKCS7-паддинг (ключ или данные не совпадают)"
    end
    for i = #plain - n + 1, #plain do
        if plain:byte(i) ~= n then
            return nil, "неверный PKCS7-паддинг (ключ или данные не совпадают)"
        end
    end
    return plain:sub(1, #plain - n)
end

-- data = IV (16 байт) + ciphertext; key = 16/24/32 байт бинарной строкой.
-- Возвращает открытый текст (PKCS7 снят) или nil, err.
function M.cbc_decrypt(data, key)
    if type(data) ~= "string" or #data < 32 or (#data - 16) % 16 ~= 0 then
        return nil, "некорректная длина данных (ожидается IV + кратные 16 байт)"
    end
    local ctx = expand(key)
    local prev = { data:byte(1, 16) }
    local out = {}
    for pos = 17, #data, 16 do
        local blk = { data:byte(pos, pos + 15) }
        local dec = inv_cipher(blk, ctx)
        for i = 1, 16 do
            out[#out + 1] = string.char(bxor(dec[i], prev[i]))
        end
        prev = blk
    end
    return M.unpad_pkcs7(table.concat(out))
end

return M
