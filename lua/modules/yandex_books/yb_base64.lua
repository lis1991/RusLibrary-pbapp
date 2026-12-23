--[[
yb_base64.lua — base64 (RFC 4648) encode/decode, чистый Lua 5.1/LuaJIT.

Зачем: ключ из metadata_secret Яндекс Книг приходит в base64; фикстуры
тестов тоже собираются в base64. Декодер игнорирует пробелы/переводы
строк и принимает оба алфавита (+/ и -_ — выгрузки бывают URL-safe).
]]
local M = {}

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local rev = {}
for i = 1, #B64 do rev[B64:sub(i, i)] = i - 1 end
rev["-"] = 62 -- URL-safe алфавит
rev["_"] = 63

function M.encode(data)
    data = tostring(data or "")
    local out = {}
    local n = #data
    for i = 1, n, 3 do
        local a, b, c = data:byte(i, i + 2)
        out[#out + 1] = B64:sub(math.floor(a / 4) + 1, math.floor(a / 4) + 1)
        if b then
            out[#out + 1] = B64:sub((a % 4) * 16 + math.floor(b / 16) + 1,
                (a % 4) * 16 + math.floor(b / 16) + 1)
            if c then
                out[#out + 1] = B64:sub((b % 16) * 4 + math.floor(c / 64) + 1,
                    (b % 16) * 4 + math.floor(c / 64) + 1)
                out[#out + 1] = B64:sub(c % 64 + 1, c % 64 + 1)
            else
                out[#out + 1] = B64:sub((b % 16) * 4 + 1, (b % 16) * 4 + 1)
                out[#out + 1] = "="
            end
        else
            out[#out + 1] = B64:sub((a % 4) * 16 + 1, (a % 4) * 16 + 1)
            out[#out + 1] = "=="
        end
    end
    return table.concat(out)
end

function M.decode(text)
    text = tostring(text or ""):gsub("%s", "")
    local out = {}
    local acc, bits = 0, 0
    for i = 1, #text do
        local ch = text:sub(i, i)
        local v = rev[ch]
        if v then
            acc = acc * 64 + v
            bits = bits + 6
            while bits >= 8 do
                bits = bits - 8
                local denom = 2 ^ bits
                out[#out + 1] = string.char(math.floor(acc / denom) % 256)
                acc = acc % denom
            end
        elseif ch ~= "=" then
            return nil, "некорректный символ base64: " .. ch
        end
    end
    return table.concat(out)
end

return M
