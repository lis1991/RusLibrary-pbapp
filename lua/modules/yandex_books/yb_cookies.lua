--[[
yb_cookies.lua — чтение Netscape cookies.txt и сборка Cookie-заголовка.

Формат строки (7 полей, разделитель — табуляция):
  domain  \t includeSubdomains \t path \t secure \t expiry \t name \t value
Строки с "#" — комментарии; вариант "#HttpOnly_" содержит домен после
префикса и разбирается как обычная строка.

Правила соответствия домену:
  ".yandex.ru"   — кука для всех поддоменов yandex.ru;
  "books.yandex.ru" — только для указанного хоста (host-only).
Срок действия проверяется по os.time(); expiry == 0 — сессионная кука,
считается действующей. Дубликаты по имени: выигрывает кука с поздним
expiry. Значения кук нигде не логируются.
]]
local M = {}

function M.parse_text(text)
    local jar = {}
    for line in (text or ""):gmatch("[^\r\n]+") do
        if line:sub(1, 10) == "#HttpOnly_" then
            line = line:sub(11)
        end
        if line:sub(1, 1) ~= "#" and line ~= "" then
            local parts = {}
            for field in line:gmatch("[^\t]+") do
                parts[#parts + 1] = field
            end
            if #parts == 7 then
                local domain, _flag, path, _secure, expiry, name, value = unpack(parts)
                jar[#jar + 1] = {
                    domain = domain,
                    path = path,
                    secure = _secure == "TRUE",
                    expiry = tonumber(expiry) or 0,
                    name = name,
                    value = value,
                }
            end
        end
    end
    return jar
end

function M.load(path)
    local file = io.open(path, "rb")
    if not file then return nil, "не удалось открыть файл cookies: " .. path end
    local text = file:read("*a")
    file:close()
    if not text or text == "" then return nil, "файл cookies пуст: " .. path end
    return M.parse_text(text)
end

local function domain_matches(cookie_domain, host)
    if cookie_domain:sub(1, 1) == "." then
        -- домен с точкой покрывает сам домен и все поддомены
        local bare = cookie_domain:sub(2)
        return host == bare or host:sub(-#bare - 1) == "." .. bare
    end
    return host == cookie_domain
end

--[[
header_for(jar, host, path, now) -> "n1=v1; n2=v2" или nil.
Дубликаты по имени: поздний expiry; при равном — встреченный позже.
Порядок в заголовке — по алфавиту имён (детерминированность для тестов).
]]
function M.header_for(jar, host, path, now)
    now = now or os.time()
    path = path or "/"
    local best = {}
    for _, c in ipairs(jar) do
        local active = c.expiry == 0 or c.expiry > now
        if active and domain_matches(c.domain, host)
            and (path:sub(1, #c.path) == c.path) then
            local cur = best[c.name]
            if not cur or c.expiry >= cur.expiry then
                best[c.name] = c
            end
        end
    end
    local names = {}
    for name in pairs(best) do names[#names + 1] = name end
    table.sort(names)
    local parts = {}
    for _, name in ipairs(names) do
        parts[#parts + 1] = name .. "=" .. best[name].value
    end
    if #parts == 0 then return nil end
    return table.concat(parts, "; ")
end

return M
