--[[
cookievault.lua — зашифрованное хранилище кук всех сервисов (решение
пользователя 2026-12-20: «все импортированные куки — в шифрованный sqlite,
после импорта исходный файл удаляется»).

Формат: sqlite-файл {settings}/cookies_vault.db (host.db_*, статический
sqlite3, как pbdb) + ключ {settings}/vault.key (32 случайных байта,
/dev/urandom). Значения кук шифруются AES-256-CBC (framework/aes_cipher),
случайный IV на значение; в базе лежат HEX-строки (биндинг host.db_* —
текстовый: значения с \0 через column_text искажались бы). Имена/домены
кук не секрет и хранятся открытым текстом — по ним модули ищут нужное.

Ключ — рядом с базой, не в ней: на FAT-накопителе PocketBook прав нет, а
разделение файлов защищает от «скопировали vault отдельно». Честная
оговорка: у скопировавшего ВСЮ папку данных ключ будет тоже — это
шифрование при хранении, а не защита от владельца устройства.

API:
  import_text(service, text)  -> count | nil, err   — Netscape cookies.txt
  import_jar(service, jar)    -> count | nil, err   — прямая запись jar-таблицы
  export_text(service)        -> text | nil         — для клиентов модулей
  services()                  -> { {service,count,oldest}, … }
  remove(service)             -> count | nil, err
  migrate_file(service, path) -> count, deleted | nil, err
        файл читается, кукис уходят в vault, ИСХОДНИК УДАЛЯЕТСЯ
  migrate_known_files()       — все стандартные файлы всех сервисов

Сервисы (идентификаторы совпадают с id модулей в settings.lua):
  author_today, yandex_books, litres, wb_books
]]
local M = {}

local ok_data, DataStorage = pcall(require, "datastorage")

-- Журнал хоста (ruslibrary.log): vault молчал даже когда данные в базе
-- становились нечитаемыми (PB632 2026-12-21: строки есть, значения не
-- расшифровываются — пользователь видит «база есть, не дотягивается»).
local function vlog(...)
    local ok_host, host = pcall(require, "host")
    if ok_host and type(host.log) == "function" then
        host.log("vault:", ...)
    end
end

local SERVICE_TITLES = {
    author_today = "Author.Today",
    yandex_books = "Яндекс Книги",
    litres = "ЛитРес",
    wb_books = "WB Книги",
}
M.SERVICE_TITLES = SERVICE_TITLES

function M.data_dir()
    if ok_data and DataStorage.getDataDir then
        return DataStorage.getDataDir()
    end
    return "/mnt/ext1/ruslibrary"
end

function M.settings_dir()
    if ok_data and DataStorage.getSettingsDir then
        return DataStorage.getSettingsDir()
    end
    return M.data_dir() .. "/settings"
end

local function vault_path()
    return M.settings_dir() .. "/cookies_vault.db"
end

local function key_path()
    return M.settings_dir() .. "/vault.key"
end

M._vault_path = vault_path -- для тестов/диагностики

-- ------------------------------------------------------------------
-- Ключ: 32 байта из /dev/urandom; если недоступен — микс os.time/os.clock
-- (слабее, но читалка без /dev/urandom не встречается)
-- ------------------------------------------------------------------
local function read_urandom(n)
    local f = io.open("/dev/urandom", "rb")
    if not f then return nil end
    local data = f:read(n)
    f:close()
    if data and #data == n then return data end
    return nil
end

local function fallback_key()
    local t = tostring(os.time()) .. tostring(os.clock())
        .. tostring(math.random(1, 1e9)) .. "ruslibrary-vault"
    -- микс байт строки в 32 «случайных» байта (не крипто, только запасной путь)
    local out = {}
    for i = 1, 32 do
        local b = (t:byte((i % #t) + 1) * 31 + i * 7 + #t) % 256
        out[i] = string.char(b)
    end
    return table.concat(out)
end

local function ensure_key()
    local f = io.open(key_path(), "rb")
    local had_key = f ~= nil
    if f then
        local hex = f:read("*l") or ""
        f:close()
        local bin = hex:gsub("%s+", "")
        if #bin == 64 and bin:match("^%x+$") then
            return (bin:gsub("%x%x", function(cc)
                return string.char(tonumber(cc, 16))
            end))
        end
        -- Ключ есть, но нечитаем: перегенерация оставит строки в базе
        -- навсегда нерасшифровываемыми — сказать прямо, а не молчать.
        vlog("ключ", key_path(), "повреждён (" .. #bin
            .. " байт) — строки в базе НЕ расшифровать, нужен повторный импорт кук")
    end
    local raw = read_urandom(32) or fallback_key()
    local hex = (raw:gsub(".", function(c)
        return ("%02x"):format(c:byte())
    end))
    local mk = io.open(key_path(), "wb")
    if not mk then
        return nil, "не удалось создать файл ключа " .. key_path()
    end
    mk:write(hex, "\n")
    mk:close()
    -- Новый ключ при живой базе = старые строки мертвы. При самом первом
    -- запуске (базы ещё нет) строка безвредна.
    vlog("ключ", had_key and "пересоздан" or "создан", "—", key_path())
    return raw
end

-- ------------------------------------------------------------------
-- База: пустой файл sqlite открывается host.db_open (READWRITE без
-- CREATE — пустой файл считается новой базой)
-- ------------------------------------------------------------------
local dbh

local function open_db()
    if dbh then return dbh end
    local host_ok, host = pcall(require, "host")
    if not host_ok or not host.db_open then
        return nil, "host.db_* недоступны (нет C-хоста или мока)"
    end
    local path = vault_path()
    local f = io.open(path, "ab")
    if not f then
        return nil, "не удалось создать файл хранилища " .. path
    end
    f:close()

    local h, err = host.db_open(path, 2000)
    if not h then
        return nil, "db_open: " .. tostring(err)
    end
    local _, eerr = host.db_exec(h, [[
        CREATE TABLE IF NOT EXISTS cookies (
            service    TEXT    NOT NULL,
            name       TEXT    NOT NULL,
            domain     TEXT    NOT NULL,
            path       TEXT    NOT NULL DEFAULT '/',
            expiry     INTEGER NOT NULL DEFAULT 0,
            secure     INTEGER NOT NULL DEFAULT 0,
            iv_hex     TEXT    NOT NULL,
            value_hex  TEXT    NOT NULL,
            updated_at INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (service, name, domain)
        )]])
    if eerr then
        host.db_close(h)
        return nil, "db_exec(CREATE): " .. tostring(eerr)
    end
    dbh = h
    return dbh
end

function M.close()
    if dbh then
        local ok_host, host = pcall(require, "host")
        if ok_host and host.db_close then host.db_close(dbh) end
        dbh = nil
    end
end

-- ------------------------------------------------------------------
-- HEX-утилиты (значения с \0 через текстовый биндинг не проходят)
-- ------------------------------------------------------------------
local function to_hex(s)
    return (s:gsub(".", function(c) return ("%02x"):format(c:byte()) end))
end

local function from_hex(h)
    if not h or #h % 2 ~= 0 then return nil end
    return (h:gsub("%x%x", function(cc)
        return string.char(tonumber(cc, 16))
    end))
end

-- ------------------------------------------------------------------
-- Импорт/экспорт
-- ------------------------------------------------------------------
local function parse_netscape(text)
    local ok, ybcookies = pcall(require, "yb_cookies")
    if ok and ybcookies.parse_text then
        return ybcookies.parse_text(text)
    end
    -- запасной разбор (те же правила, что yb_cookies) — если модуль
    -- Яндекс Книг недоступен (порядок загрузки), чтобы общее окно работало
    local jar = {}
    for line in (text or ""):gmatch("[^\r\n]+") do
        if line:sub(1, 10) == "#HttpOnly_" then line = line:sub(11) end
        if line:sub(1, 1) ~= "#" and line ~= "" then
            local parts = {}
            for field in line:gmatch("[^\t]+") do
                parts[#parts + 1] = field
            end
            if #parts == 7 then
                jar[#jar + 1] = {
                    domain = parts[1], path = parts[3],
                    secure = parts[4] == "TRUE",
                    expiry = tonumber(parts[5]) or 0,
                    name = parts[6], value = parts[7],
                }
            end
        end
    end
    return jar
end
M._parse_netscape = parse_netscape

-- JSON-выгрузка расширения браузера («Cookie-Editor», «EditThisCookie»,
-- «Get cookies.txt LOCALLY»): массив { name, value, domain, path, secure,
-- expirationDate|expiry|expires, session } — или одиночный объект, или
-- {"cookies":[…]}: у выгрузок бывает и обёртка. Декодер — ATUtils.json
-- (уже в package.path на устройстве, см. app.lua) или любой модуль с
-- .decode. Возвращает тот же список строк, что parse_netscape, либо nil
-- (не JSON / кук нет) — тогда вызывающий падает в Netscape-разбор.
local function parse_json_cookies(text)
    local trimmed = (text or ""):match("^%s*(.-)%s*$")
    if trimmed:sub(1, 1) ~= "[" and trimmed:sub(1, 1) ~= "{" then
        return nil
    end
    local decoders = {}
    local ok_at, at = pcall(require, "ATUtils")
    if ok_at and type(at) == "table" and type(at.json) == "table"
        and type(at.json.decode) == "function" then
        decoders[#decoders + 1] = at.json.decode
    end
    for _, name in ipairs({ "json", "dkjson", "cjson" }) do
        local ok_m, m = pcall(require, name)
        if ok_m and type(m) == "table" and type(m.decode) == "function" then
            decoders[#decoders + 1] = m.decode
        end
    end
    local data
    for _, dec in ipairs(decoders) do
        local okd, decoded = pcall(dec, trimmed)
        if okd then data = decoded break end
    end
    if type(data) ~= "table" then return nil end
    if type(data.cookies) == "table" then data = data.cookies end
    if type(data.name) == "string" and data.value ~= nil
        and type(data.domain) == "string" then
        data = { data } -- одиночная кук-выгрузка { name, value, domain }
    end
    if type(data) ~= "table" or #data == 0 then return nil end
    local out = {}
    for _, e in ipairs(data) do
        if type(e) == "table" and type(e.name) == "string" and e.value ~= nil
            and type(e.domain) == "string" and e.domain ~= "" then
            out[#out + 1] = {
                domain = e.domain,
                path = tostring(e.path or "/"),
                secure = e.secure == true,
                -- Cookie-Editor отдаёт expirationDate дробным числом секунд;
                -- сессионная кук без срока — expiry 0 (всегда активна)
                expiry = math.floor(tonumber(
                    e.expirationDate or e.expiry or e.expires) or 0),
                name = e.name,
                value = tostring(e.value),
            }
        end
    end
    if #out == 0 then return nil end
    return out
end
M._parse_json = parse_json_cookies

-- parse_cookie_file(text) — общий вход окон импорта: JSON-выгрузка ИЛИ
-- Netscape cookies.txt.
function M.parse_cookie_file(text)
    return parse_json_cookies(text) or parse_netscape(text)
end

-- import_text(service, text) -> count | nil, err
-- text — Netscape cookies.txt или JSON-выгрузка расширения браузера.
function M.import_text(service, text)
    local jar = parse_json_cookies(text) or parse_netscape(text)
    if type(jar) ~= "table" or #jar == 0 then
        return nil, "в файле нет разобранных кук (ожидался Netscape "
            .. "cookies.txt или JSON-выгрузка расширения «Cookie-Editor»)"
    end
    local db, err = open_db()
    if not db then return nil, err end
    local key, kerr = ensure_key()
    if not key then return nil, kerr end
    local aes_ok, aes = pcall(require, "aes_cipher")
    if not aes_ok then return nil, "aes_cipher: " .. tostring(aes) end

    local host = require("host")
    local now = os.time()
    local count = 0
    for _, c in ipairs(jar) do
        local iv = read_urandom(16) or fallback_key():sub(1, 16)
        local enc = aes.cbc_encrypt(tostring(c.value or ""), key, iv)
        local _, eerr = host.db_exec(db,
            "INSERT OR REPLACE INTO cookies (service,name,domain,path,expiry,"
                .. "secure,iv_hex,value_hex,updated_at) "
                .. "VALUES (?,?,?,?,?,?,?,?,?)",
            service, c.name, c.domain, c.path or "/",
            math.floor(tonumber(c.expiry) or 0),
            c.secure and 1 or 0,
            to_hex(iv), to_hex(enc), now)
        if eerr then return nil, "db_exec(INSERT): " .. tostring(eerr) end
        count = count + 1
    end
    return count
end

-- import_jar(service, jar) -> count | nil, err
-- jar = { [domain] = { имя = значение } } — прямая запись строк в базу.
-- Клиенты раньше гоняли jar через Netscape-текст (import_text), и значения
-- с табом/переносом резались парсером строк, пустые — терялись (репро
-- 2026-12-21: "a\tb" -> "a", "a\nb" -> "a", "" -> кук нет). Здесь значение
-- уходит в базу как есть.
function M.import_jar(service, jar)
    local db, err = open_db()
    if not db then return nil, err end
    local key, kerr = ensure_key()
    if not key then return nil, kerr end
    local aes_ok, aes = pcall(require, "aes_cipher")
    if not aes_ok then return nil, "aes_cipher: " .. tostring(aes) end
    local host = require("host")
    local now = os.time()
    local count = 0
    for domain, cookies in pairs(jar or {}) do
        for name, value in pairs(cookies or {}) do
            local iv = read_urandom(16) or fallback_key():sub(1, 16)
            local enc = aes.cbc_encrypt(tostring(value or ""), key, iv)
            local _, eerr = host.db_exec(db,
                "INSERT OR REPLACE INTO cookies (service,name,domain,path,expiry,"
                    .. "secure,iv_hex,value_hex,updated_at) "
                    .. "VALUES (?,?,?,?,?,?,?,?,?)",
                service, tostring(name), tostring(domain), "/",
                0, 1, to_hex(iv), to_hex(enc), now)
            if eerr then return nil, "db_exec(INSERT): " .. tostring(eerr) end
            count = count + 1
        end
    end
    if count == 0 then return nil, "в jar нет кук" end
    return count
end

-- export_jar(service) -> { {name,domain,path,expiry,secure,value}, … } | nil, err
function M.export_jar(service)
    local db, err = open_db()
    if not db then return nil, err end
    local key, kerr = ensure_key()
    if not key then return nil, kerr end
    local ok_aes, ybaes = pcall(require, "yb_aes")
    if not ok_aes then return nil, "yb_aes: " .. tostring(ybaes) end
    local host = require("host")
    local rows, qerr = host.db_query(db,
        "SELECT name,domain,path,expiry,secure,iv_hex,value_hex,updated_at "
            .. "FROM cookies WHERE service=? ORDER BY domain, name", service)
    if not rows then return nil, "db_query: " .. tostring(qerr) end
    local out = {}
    for _, r in ipairs(rows) do
        -- порядок колонок: name,domain,path,expiry,secure,iv_hex,value_hex,updated_at
        local iv = from_hex(r[6])
        local enc = from_hex(r[7])
        local value
        if iv and enc then
            -- IV+шифртекст через проверенный decrypt (PKCS7 снимается там)
            local ok_dec, dec = pcall(ybaes.cbc_decrypt, iv .. enc, key)
            value = ok_dec and dec or nil
        end
        out[#out + 1] = {
            name = r[1], domain = r[2], path = r[3],
            expiry = tonumber(r[4]) or 0, secure = (tonumber(r[5]) or 0) == 1,
            value = value, updated_at = tonumber(r[8]) or 0,
        }
    end
    return out
end

-- ТЕСТ-ХУК: сырые строки (без расшифровки) — проверка «в базе нет
-- открытого текста» и сверок макета.
function M._debug_raw_rows(service)
    local db, err = open_db()
    if not db then return nil, err end
    local host = require("host")
    local rows, qerr = host.db_query(db,
        "SELECT name,domain,path,expiry,secure,iv_hex,value_hex,updated_at "
            .. "FROM cookies WHERE service=? ORDER BY domain, name", service)
    if not rows then return nil, "db_query: " .. tostring(qerr) end
    return rows
end

-- export_text(service) -> Netscape cookies.txt | nil, err
function M.export_text(service)
    local jar, err = M.export_jar(service)
    if not jar then return nil, err end
    if #jar == 0 then return nil, "в хранилище нет кук сервиса " .. tostring(service) end
    local lines = { "# Netscape HTTP Cookie File (выгрузка cookievault "
        .. os.date("%Y-%m-%d %H:%M") .. ")", "# НЕ редактировать вручную" }
    for _, c in ipairs(jar) do
        lines[#lines + 1] = table.concat({
            c.domain, "TRUE", c.path or "/",
            c.secure and "TRUE" or "FALSE",
            tostring(math.floor(tonumber(c.expiry) or 0)),
            c.name, c.value or "",
        }, "\t")
    end
    return table.concat(lines, "\n") .. "\n"
end

-- services() -> { {service, title, count, updated_at}, … }
function M.services()
    local db, err = open_db()
    if not db then return nil, err end
    local host = require("host")
    local rows, qerr = host.db_query(db,
        "SELECT service, COUNT(*), MAX(updated_at) FROM cookies "
            .. "GROUP BY service ORDER BY service")
    if not rows then return nil, "db_query: " .. tostring(qerr) end
    local out = {}
    for _, r in ipairs(rows) do
        out[#out + 1] = {
            service = r[1],
            title = SERVICE_TITLES[r[1]] or r[1],
            count = tonumber(r[2]) or 0,
            updated_at = tonumber(r[3]) or 0,
        }
    end
    return out
end

-- remove(service) -> count | nil, err
function M.remove(service)
    local db, err = open_db()
    if not db then return nil, err end
    local host = require("host")
    local n, eerr = host.db_exec(db, "DELETE FROM cookies WHERE service=?", service)
    if not n then return nil, "db_exec(DELETE): " .. tostring(eerr) end
    return n
end

-- ------------------------------------------------------------------
-- Импорт из файла с ОБЯЗАТЕЛЬНЫМ удалением исходника
-- ------------------------------------------------------------------
-- -> count, deleted | nil, err
function M.migrate_file(service, path)
    local f = io.open(path, "rb")
    if not f then
        return nil, "файл не найден: " .. tostring(path)
    end
    local text = f:read("*a")
    f:close()
    local count, err = M.import_text(service, text)
    if not count then
        return nil, err .. " (файл " .. tostring(path) .. " НЕ удалён)"
    end
    os.remove(path)
    return count, true
end

-- Стандартные места старых plain-файлов: мигрируются при старте модулей.
M.DEFAULT_FILES = {
    author_today = "at_cookies.txt",
    yandex_books = "yandex_books_cookies.txt",
    litres = "litres_cookies.txt",
    wb_books = "books_wildberries_cookies.txt",
}

function M.default_file_path(service)
    return M.data_dir() .. "/" .. (M.DEFAULT_FILES[service] or "cookies.txt")
end

-- -> { service=imported_count, … }, { service=deleted, … } (молча)
function M.migrate_known_files(extra_paths)
    local imported, deleted = {}, {}
    local paths = extra_paths or {}
    for service, file in pairs(M.DEFAULT_FILES) do
        paths[service] = paths[service] or M.default_file_path(service)
    end
    for service, path in pairs(paths) do
        if path and io.open(path, "rb") then
            local count, err = M.migrate_file(service, path)
            if count then
                imported[service] = count
                deleted[service] = true
            else
                imported[service] = nil
                deleted[service] = tostring(err)
            end
        end
    end
    return imported, deleted
end

return M
