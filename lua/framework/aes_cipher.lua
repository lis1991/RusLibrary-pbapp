--[[
aes_cipher.lua — AES-CBC шифрование и расшифровка (128/192/256), чистый
Lua 5.1/LuaJIT. «Фреймворковая» половина пары к yb_aes.lua (там — только
decrypt для OPF/NCX Яндекс Книг): cookievault шифрует значения кук.

Математика та же, что у yb_aes.lua (FIPS-197, S-box строится программно),
но направление прямое: SubBytes/ShiftRows/MixColumns + CBC с PKCS7.

Проверки (tests/smoke_test.lua):
  - вектор openssl: ключ/IV/шифртекст зафиксированы байт-в-байт;
  - round-trip: cbc_encrypt → yb_aes.cbc_decrypt == исходный текст.
]]
local M = {}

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

-- GF(2^8), полином x^8+x^4+x^3+x+1 (0x11b) — как в yb_aes.lua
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

local sbox = {}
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
        sbox[i] = bxor(bxor(bxor(bxor(bxor(t, rotl8(t, 1)), rotl8(t, 2)),
            rotl8(t, 3)), rotl8(t, 4)), 0x63)
    end
end

local RCON = { 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36 }

-- Расширение ключа — то же, что в yb_aes.lua (общий формат round key)
local ctx_cache = {}
local function expand(key)
    local cached = ctx_cache[key]
    if cached then return cached end

    local Nk = #key / 4
    if Nk ~= 4 and Nk ~= 6 and Nk ~= 8 then
        error("aes_cipher: длина ключа должна быть 16/24/32 байта, получено "
            .. #key, 0)
    end
    local Nr = Nk + 6
    local w = {}
    for i = 0, Nk - 1 do
        w[i] = { key:byte(4 * i + 1, 4 * i + 4) }
    end
    for i = Nk, 4 * Nr + 3 do
        local t1, t2, t3, t4 = w[i - 1][1], w[i - 1][2], w[i - 1][3], w[i - 1][4]
        if i % Nk == 0 then
            t1, t2, t3, t4 = sbox[t2], sbox[t3], sbox[t4], sbox[t1]
            t1 = bxor(t1, RCON[i / Nk])
        elseif Nk > 6 and i % Nk == 4 then
            t1, t2, t3, t4 = sbox[t1], sbox[t2], sbox[t3], sbox[t4]
        end
        w[i] = { bxor(w[i - Nk][1], t1), bxor(w[i - Nk][2], t2),
                 bxor(w[i - Nk][3], t3), bxor(w[i - Nk][4], t4) }
    end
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

local function shift_rows(s)
    local out = {}
    for r = 0, 3 do
        for c = 0, 3 do
            out[r + 4 * c + 1] = s[r + 4 * ((c + r) % 4) + 1]
        end
    end
    return out
end

local function sub_bytes(s)
    local out = {}
    for i = 1, 16 do out[i] = sbox[s[i]] end
    return out
end

local function add_round_key(s, rk)
    local out = {}
    for i = 1, 16 do out[i] = bxor(s[i], rk[i]) end
    return out
end

local function mix_columns(s)
    local out = {}
    for c = 0, 3 do
        local s0, s1, s2, s3 = s[4 * c + 1], s[4 * c + 2], s[4 * c + 3], s[4 * c + 4]
        out[4 * c + 1] = bxor(bxor(bxor(gmul(s0, 2), gmul(s1, 3)), s2), s3)
        out[4 * c + 2] = bxor(bxor(bxor(s0, gmul(s1, 2)), gmul(s2, 3)), s3)
        out[4 * c + 3] = bxor(bxor(bxor(s0, s1), gmul(s2, 2)), gmul(s3, 3))
        out[4 * c + 4] = bxor(bxor(bxor(gmul(s0, 3), s1), s2), gmul(s3, 2))
    end
    return out
end

-- Прямой шифр одного блока (FIPS-197 Cipher)
local function cipher(block, ctx)
    local s = add_round_key(block, ctx.rk[0])
    for round = 1, ctx.Nr - 1 do
        s = sub_bytes(s)
        s = shift_rows(s)
        s = mix_columns(s)
        s = add_round_key(s, ctx.rk[round])
    end
    s = sub_bytes(s)
    s = shift_rows(s)
    return add_round_key(s, ctx.rk[ctx.Nr])
end

function M.pad_pkcs7(plain)
    local n = 16 - #plain % 16
    return plain .. string.char(n):rep(n)
end

-- CBC-шифрование БЕЗ IV: возвращает только шифртекст (длина кратна 16).
-- iv16 — 16 байт; ключ — бинарная строка 16/24/32 байта.
function M.cbc_encrypt(plain, key, iv16)
    if #iv16 ~= 16 then
        error("aes_cipher: IV должен быть 16 байт", 0)
    end
    local ctx = expand(key)
    local data = M.pad_pkcs7(tostring(plain))
    local prev = { iv16:byte(1, 16) }
    local out = {}
    for pos = 1, #data, 16 do
        local blk = { data:byte(pos, pos + 15) }
        for i = 1, 16 do blk[i] = bxor(blk[i], prev[i]) end
        blk = cipher(blk, ctx)
        local raw = {}
        for i = 1, 16 do
            raw[i] = string.char(blk[i])
            prev[i] = blk[i]
        end
        out[#out + 1] = table.concat(raw)
    end
    return table.concat(out)
end

return M
