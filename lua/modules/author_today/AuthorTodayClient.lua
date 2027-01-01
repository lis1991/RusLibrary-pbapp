--[[
AuthorTodayClient.lua — HTTP-клиент Author.Today для плагина author_today.koplugin.

Работа с сервисом построена по образцу:
  - веб-ридер https://author.today/reader/{workId}/chapter?id={chapterId} —
    JSON с зашифрованным текстом главы и ключом в заголовке reader-secret
    (порт логики AuthorTodayExtractor by Ox90, MIT);
  - мобильный API https://api.author.today (Bearer-токен):
    /v1/account/login-by-password, /v1/account/current-user,
    /v1/account/user-library?page=&pageSize=, /v1/work/{id}/details,
    /v1/account/refresh-token, /v1/work/{id}/content,
    /v1/work/{workId}/chapter/{chapterId}/text,
    /v1/work/{workId}/chapter/many-texts?ids[0]=…&ids[1]=…;
  - обмен токена на веб-cookie: GET /account/login-cookie-by-token?token=...

Поддерживаются три способа входа: логин+пароль (включая 2FA-код из письма),
ручной ввод Bearer-токена и вход по cookie-файлу — выгрузка кук author.today
из браузера (расширения «Get cookies.txt»/«EditThisCookie»). В cookie-режиме
полки читаются со страниц /u/{login}/library (ATWebParse), userId для
расшифровки — из app.init("profileLibrary", …); тексты глав сначала пробуем
мобильным API (ensureApiToken выпишет Bearer по кукам), при сбое —
веб-эндпоинтами с кукой LoginCookie. Между запросами выдерживается пауза
(request_delay, по умолчанию 0.8 c) — сервис ограничивает частоту обращений.
]]

-- Общие KOReader-модули: логгер — из ATUtils (единая заглушка вне KOReader);
-- socketutil/ffi/util — необязательные, с локальными заглушками.
local ATUtils = require("ATUtils")
local logger = ATUtils.logger
local socketutil_ok, socketutil = pcall(require, "socketutil")
local ffiutil_ok, ffiutil = pcall(require, "ffi/util")
if not ffiutil_ok then ffiutil = { sleep = function(s) end } end

local https = require("ssl.https")
local ltn12 = require("ltn12")

local ATWebParse = require("ATWebParse")
local ATImageConv = require("ATImageConv")
local Storage = require("AuthorTodayStorage")

local AuthorTodayClient = {
    WEB = "https://author.today",
    API = "https://api.author.today",
    WEB_JAR_KEY = "https://author.today",  -- ключ jar куки для сайта (domainOf(WEB))
    USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
    REQUEST_RETRIES = 3,
    LIBRARY_PAGE_SIZE = 20,
    LIBRARY_MAX_PAGES = 60,
    LIBRARY_WEB_MAX_PAGES = 40,  -- ~30 книг на страницу сайта
}

-- ------------------------------------------------------------------
-- Диагностика в общий журнал хоста (ruslibrary.log)
-- ------------------------------------------------------------------

-- В standalone KOReader-логгер — заглушка (require("logger") не
-- резолвится, см. ATUtils.logger): logger.err/dbg пропадают, и в журнале
-- устройства остаются только HTTP-строки хоста. Исход разбора главной
-- (parseHomepageLogin) виден не был — PB632, 2026-12-21. Пишем напрямую
-- в host.log (стиль ui.lua/pb_progress.lua: с проверкой наличия).
local function atlog(...)
    if type(host) == "table" and type(host.log) == "function" then
        host.log("AT:", ...)
    end
end

-- Дамп страницы при провале определения логина/userId: реальная разметка
-- ляжет в <data dir>/<name>.<CACHE_EXT> (расширение кеша, не html — иначе
-- сканер книг PocketBook принимает дамп за книгу) — по ней чинится парсер
-- (гадать по размеру ответа нельзя: у анонима и у вошедшего главная ~228 КБ).
local function dumpPage(name, html)
    if not (type(host) == "table" and type(host.data_dir) == "function") then
        return nil
    end
    local path = host.data_dir() .. "/" .. name
    local f = io.open(path, "w")
    if not f then
        atlog("дамп", name, "не удался (нет доступа к data dir)")
        return nil
    end
    f:write(html)
    f:close()
    atlog("дамп разметки:", path, "(" .. tostring(#html) .. " б)")
    return path
end

-- ------------------------------------------------------------------
-- HTTP-ядро
-- ------------------------------------------------------------------

-- Куки AT — в шифрованном хранилище (cookievault: sqlite + AES-256);
-- host.db_* недоступны (нестандартная сборка) — прежнее место, ключ
-- «cookies» в author_today.lua. Формат jar прежний:
-- { [WEB_JAR_KEY] = { имя = значение } }.
local vault_ok, CookieVault = pcall(require, "cookievault")

AuthorTodayClient.cookies = nil   -- domain -> { name = value }
AuthorTodayClient._last_request = nil

local function vault_jar_load()
    if not vault_ok then return nil end
    local ok, rows = pcall(CookieVault.export_jar, "author_today")
    if not ok then
        atlog("vault: экспорт не удался:", tostring(rows))
        return nil
    end
    if type(rows) ~= "table" or #rows == 0 then return nil end
    local jar = {}
    local n_ok, n_bad = 0, 0
    for _, r in ipairs(rows) do
        -- общий импорт хранит домен "author.today(…)"; jar AT индексируется
        -- ключом WEB_JAR_KEY — сходятся по подстроке
        local key = (r.domain or ""):find("author%.today", 1, false)
            and AuthorTodayClient.WEB_JAR_KEY or (r.domain or "")
        jar[key] = jar[key] or {}
        if r.value ~= nil then
            jar[key][r.name] = r.value
            n_ok = n_ok + 1
        else
            n_bad = n_bad + 1
        end
    end
    -- Строки в базе есть, а значений нет — ключ vault.key сменился/потерян
    -- (PB632 2026-12-21: «база есть, куки не дотягиваются»; power-off сразу
    -- после импорта не даёт записи ключа дожить до перезагрузки). Раньше
    -- здесь возвращался jar {[WEB_JAR_KEY] = {}} — он НЕ nil и съедал
    -- fallback в Storage, оставляя клиента без кук молча.
    if n_ok == 0 then
        atlog("vault: кук в базе", #rows, ", расшифровалось 0 — ключ потерян/",
            "сменён, нужен повторный импорт кук")
        return nil
    end
    if n_bad > 0 then
        atlog("vault: кук в базе", #rows, ", расшифровалось", n_ok,
            "— битые строки пропущены")
    end
    return jar
end

local function vault_jar_save(jar)
    if not vault_ok then return false end
    -- Прямая запись jar-таблицы: через Netscape-текст значения с табом/
    -- переносом резались парсером, пустые терялись.
    local ok, count = pcall(CookieVault.import_jar, "author_today", jar)
    if not ok then
        atlog("vault: запись не удалась:", tostring(count))
        return false
    end
    return (tonumber(count) or 0) > 0
end

function AuthorTodayClient:_loadCookies()
    if self.cookies == nil then
        self.cookies = vault_jar_load()
    end
    if self.cookies == nil then
        self.cookies = Storage:read("cookies")
    end
    if self.cookies ~= nil and next(self.cookies) ~= nil then
        -- разовый перенос из настроек (открытый текст) в шифрованное
        -- хранилище; из настроек запись стирается
        if vault_jar_save(self.cookies) then
            Storage:write("cookies", {})
        end
    end
    self.cookies = self.cookies or {}
    return self.cookies
end

function AuthorTodayClient:_persistCookies()
    if not vault_jar_save(self.cookies or {}) then
        Storage:write("cookies", self.cookies or {})
    end
end

-- Разбор строки Set-Cookie (LuaSec склеивает несколько заголовков через ", ").
-- Возвращает список { name = ..., value = ... }.
local function parseSetCookie(set_cookie_value)
    local parts = {}
    local in_expires, buffer = false, ""
    for part in set_cookie_value:gmatch("[^,;]+") do
        local trimmed = part:match("^%s*(.-)%s*$")
        if trimmed:lower():find("^expires=") then
            in_expires = true
            buffer = trimmed
        elseif in_expires then
            buffer = buffer .. "," .. trimmed
            if trimmed:find(" ") then
                parts[#parts + 1] = buffer
                in_expires, buffer = false, ""
            end
        else
            parts[#parts + 1] = trimmed
        end
    end
    if buffer ~= "" then parts[#parts + 1] = buffer end

    local params = { domain = true, expires = true, httponly = true, ["max-age"] = true,
        partioned = true, path = true, samesite = true, secure = true }
    local cookies, current = {}, nil
    for _, part in ipairs(parts) do
        local name, value = part:match("([^=]+)=?(.*)")
        name = name and ATUtils.trim(name) or part
        if value ~= nil and value ~= "" and not params[name:lower()] then
            if current then cookies[#cookies + 1] = current end
            current = { name = name, value = ATUtils.trim(value) }
        end
    end
    if current then cookies[#cookies + 1] = current end
    return cookies
end

-- Ключ эндпоинта для лимитов: путь без query, числовые сегменты -> {id}
-- (принцип InkToday RateLimiter::endpointKey: у одного эндпоинта один лимит).
local function endpointKey(url)
    local path = url:match("^https?://[^/]+([^?]*)") or url
    return (path:gsub("/%d+", "/{id}"))
end

local function domainOf(url)
    return url:match("^(https?://[^/]+)")
end

--[[
Выполняет запрос с телом-приёмником по умолчанию и возвращает
{ result, body }: result — ответ performRequest, body — собранная строка.
Общая обёртка для всех GET/POST-вызовов с текстовым ответом.
]]
function AuthorTodayClient:_fetchBody(opts)
    local sink, sink_table = ltn12.sink.table({})
    opts.sink = opts.sink or sink
    local result = self:performRequest(opts)
    return result, table.concat(sink_table or {})
end

--[[
Ожидание после 429 (секунды) из тела ответа author.today:
  retryAfter — «подождите N с», period — окно лимита (Second/Minute/Hour).
  Принцип InkToday (learn): сервер — единственный источник настоящего лимита.
  Неразбираемое тело: прежняя пауза в 1 с.
]]
function AuthorTodayClient:_rateLimitWait(body)
    local ok, decoded = pcall(function() return ATUtils.json.decode(body or "") end)
    if not ok or type(decoded) ~= "table" then return 1 end
    local retryAfter = tonumber(decoded.retryAfter) or 0
    local periodSec = ({ Second = 1, Minute = 60, Hour = 3600 })[tostring(decoded.period or "")] or 0
    return math.max(1, retryAfter, periodSec)
end

function AuthorTodayClient:_sleepBeforeRequest()
    local delay = tonumber(Storage:read("request_delay")) or 0.8
    -- разрешение os.time() — 1 сек; пауза округляется вверх до целой секунды
    local wait = math.max(1, math.ceil(delay))
    if wait > 0 and self._last_request then
        local elapsed = os.time() - self._last_request
        if elapsed < wait then ffiutil.sleep(wait - elapsed) end
    end
    self._last_request = os.time()
end

--[[
Выполняет HTTPS-запрос с повторами, cookie и обработкой редиректов.
opts: { url, method, headers, body (строка), sink (ltn12), binary }
Возвращает { ok, status, headers, body? }.
]]
function AuthorTodayClient:performRequest(opts, attempt)
    attempt = attempt or 1
    -- opts.retries — потолок попыток для конкретного запроса: обложки
    -- карточек ходят ОДНОЙ попыткой (пул меню запоминает провал, а три
    -- повтора с паузами замораживали экран ~10 с на страницу, журнал
    -- 2026-12-20 00:05). По умолчанию — как раньше.
    local retries = tonumber(opts.retries) or self.REQUEST_RETRIES
    -- Блокировка эндпоинта после 429 (принцип InkToday blockUntil): короткий
    -- остаток окна — подождать; окно больше минуты — честный отказ сразу,
    -- синхронный sleep дольше минуты заморозил бы экран (обложки карточек
    -- уже жаловались на ~10 с, журнал 2026-12-20).
    if opts.url and opts.url:find(self.API, 1, true) then
        self._blockedUntil = self._blockedUntil or {}
        local untilTs = self._blockedUntil[endpointKey(opts.url)]
        if untilTs then
            local rest = untilTs - os.time()
            if rest > 0 then
                if rest > 60 then
                    logger.err("author_today.koplugin: 429 window too long", opts.url)
                    return { ok = false, status = 429,
                             error = "Слишком много запросов, попробуйте позже." }
                end
                ffiutil.sleep(rest)
            end
            self._blockedUntil[endpointKey(opts.url)] = nil
        end
    end
    self:_sleepBeforeRequest()

    local headers = {}
    for k, v in pairs(opts.headers or {}) do headers[k] = v end
    headers["User-Agent"] = headers["User-Agent"] or self.USER_AGENT

    local cookies = self:_loadCookies()[domainOf(opts.url)]
    if cookies and next(cookies) then
        local parts = {}
        for name, value in pairs(cookies) do parts[#parts + 1] = name .. "=" .. value end
        if parts[1] then headers["Cookie"] = table.concat(parts, "; ") end
    end

    if opts.body then
        headers["Content-Length"] = tostring(#opts.body)
    end

    local sink = opts.sink or ltn12.sink.table({})
    -- первые байты тела: 429 author.today несёт лимит в JSON-теле
    -- (rateLimit/period/retryAfter — как у InkToday ApiError)
    local probe = {}
    do
        local inner_sink = sink
        sink = function(chunk)
            if chunk and #probe < 8192 then probe[#probe + 1] = chunk end
            return inner_sink(chunk)
        end
    end
    local request = {
        url = opts.url,
        method = opts.method or "GET",
        headers = headers,
        sink = sink,
        source = opts.body and ltn12.source.string(opts.body) or nil,
        protocol = "any",
        options = "all",
    }

    if socketutil_ok and socketutil.set_timeout then
        if opts.binary then
            socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
        else
            socketutil:set_timeout(socketutil.DEFAULT_BLOCK_TIMEOUT, socketutil.DEFAULT_TOTAL_TIMEOUT)
        end
    end

    logger.dbg("author_today.koplugin: request", opts.method or "GET", opts.url)
    local response, status, response_headers = https.request(request)

    if socketutil_ok and socketutil.reset_timeout then socketutil:reset_timeout() end

    -- сохраняем cookie из ответа
    if type(response_headers) == "table" and response_headers["set-cookie"] then
        local domain = domainOf(opts.url)
        local jar = self:_loadCookies()
        jar[domain] = jar[domain] or {}
        for _, cookie in ipairs(parseSetCookie(response_headers["set-cookie"])) do
            jar[domain][cookie.name] = cookie.value
        end
        self:_persistCookies()
    end

    -- 429: лимит узнаётся из ответа сервера (принцип InkToday ApiClient):
    -- rateLimit/period/retryAfter из тела; ждём именно его окно, а не глухие
    -- секунды; окно >60 с — отказ вместо парковки запроса
    if status == 429 and opts.url and opts.url:find(self.API, 1, true) then
        local wait = self:_rateLimitWait(table.concat(probe))
        self._blockedUntil = self._blockedUntil or {}
        self._blockedUntil[endpointKey(opts.url)] = os.time() + wait
        if wait <= 60 and attempt < retries then
            ffiutil.sleep(wait)
            return self:performRequest(opts, attempt + 1)
        end
        logger.err("author_today.koplugin: 429", opts.url, "wait", wait)
        return { ok = false, status = 429,
                 error = "Слишком много запросов, попробуйте позже." }
    end

    -- редиректы 301/302
    if (status == 301 or status == 302) and response_headers and response_headers.location then
        local location = response_headers.location
        if location:sub(1, 1) == "/" then
            location = domainOf(opts.url) .. location
        end
        if attempt < retries then
            opts.url = location
            return self:performRequest(opts, attempt + 1)
        end
    end

    -- 401 от мобильного API: токен истёк. Cookie-режим — выдача нового
    -- токена по веб-сессии (/account/bearer-token), токен-режим — refresh.
    -- Повторяем запрос один раз, только если токен реально поменялся.
    if status == 401 and opts.url and opts.url:find(self.API, 1, true)
        and not opts.auth_retried and attempt <= retries then
        local prepared = self:ensureApiToken()
        if prepared.ok and prepared.changed then
            opts.auth_retried = true
            return self:performRequest(opts, attempt + 1)
        end
    end

    if response == 1 then
        return { ok = status >= 200 and status < 300, status = status, headers = response_headers }
    end

    if attempt < retries then
        ffiutil.sleep(1)
        return self:performRequest(opts, attempt + 1)
    end

    logger.err("author_today.koplugin: request failed", opts.url, tostring(status))
    return { ok = false, status = status, error = "Сеть недоступна или сервер не отвечает" }
end

function AuthorTodayClient:getJSON(url, headers)
    local result, body = self:_fetchBody({ url = url, headers = headers })
    if not result.ok then
        return { ok = false, status = result.status, error = result.error or ("HTTP " .. tostring(result.status)) }
    end
    local decoded, _, err = ATUtils.json.decode(body)
    if not decoded then
        -- страница с защитой DDoS-Guard приходит как HTML
        -- (литеральный поиск: «ddos-guard» без паттерн-эскейпа, см. ATWebParse)
        if body:find("ddos-guard", 1, true) or body:find("Just a moment", 1, true) then
            return { ok = false, error = "Запрос заблокирован защитой сайта (DDoS-Guard). Попробуйте позже." }
        end
        return { ok = false, error = "Некорректный ответ сервера: " .. tostring(err) }
    end
    return { ok = true, data = decoded, body = body }
end

-- ------------------------------------------------------------------
-- Авторизация
-- ------------------------------------------------------------------

function AuthorTodayClient:apiHeaders()
    local token = Storage:read("api_token")
    return {
        ["Authorization"] = token and token ~= "" and ("Bearer " .. token) or "Bearer guest",
        ["Content-Type"] = "application/json",
        ["Accept"] = "application/json",
    }
end

-- Сохраняет данные пользователя после успешного входа (общий шаг для
-- всех способов входа). login — имя входа сайта (для адресов /u/{login}),
-- оно же user_name в cookie-режиме.
function AuthorTodayClient:_saveUserInfo(user)
    Storage:write("user_id", user.id)
    Storage:write("user_name", user.name)
    if user.login then Storage:write("user_login", user.login) end
end

--[[
Вход по логину и паролю. code — код из письма при двухфакторной проверке.
Результат: { ok, user } | { ok = false, need_code = true, twoFactorType } | { ok = false, error }
]]
function AuthorTodayClient:loginPassword(login, password, code)
    local payload = { login = login, password = password }
    if code then payload.code = code end
    local trusted = Storage:read("trusted_code")
    if trusted and trusted ~= "" then payload.trustedCode = trusted end

    local request_result, response_body = self:_fetchBody({
        url = self.API .. "/v1/account/login-by-password",
        method = "POST",
        headers = {
            ["Authorization"] = "Bearer guest",
            ["Content-Type"] = "application/json",
            ["Accept"] = "application/json",
        },
        body = ATUtils.json.encode(payload),
    })
    if not request_result.ok then
        return { ok = false, error = "Ошибка входа (HTTP " .. tostring(request_result.status) .. ")" }
    end
    local decoded, _, err = ATUtils.json.decode(response_body)
    if not decoded then
        return { ok = false, error = "Некорректный ответ при входе: " .. tostring(err) }
    end

    if not decoded.token then
        if decoded.twoFactorEnabled then
            return { ok = false, need_code = true, twoFactorType = decoded.twoFactorType or "Email" }
        end
        return { ok = false, error = decoded.message or "Вход не выполнен. Проверьте логин и пароль." }
    end

    Storage:write("api_token", decoded.token)
    if decoded.trustedCode then Storage:write("trusted_code", decoded.trustedCode) end

    local user_result = self:getCurrentUser()
    if user_result.ok then
        self:_saveUserInfo(user_result.user)
        Storage:write("login", login)
        if password then Storage:write("password", password) end
        return { ok = true, user = user_result.user }
    end
    return { ok = true }
end

--[[
Вход по готовому Bearer-токену (например, скопированному из Android-приложения).
Значение можно вставлять целиком — «сырым» куском: из JSON-обёртки
({"access_token":…,"refresh_token":…}), URL-encoded формы
(access_token=…&refresh_token=…) или полной строки куки at-token=…
access_token извлекается автоматически. Чистый токен используется как есть.
]]

-- URL-decode для «сырых» вставок (куки и формы приходят percent-encoded).
local function urlDecode(value)
    return (value:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end):gsub("+", " "))
end

-- URL-encode параметра запроса: всё кроме unreserved (RFC 3986) — по байтам
-- UTF-8. Нужно поисковому запросу /search?q=… (кириллица, пробелы, «&»).
local function urlEncode(value)
    return (tostring(value):gsub("[^%w%-_%.~]", function(ch)
        return string.format("%%%02X", string.byte(ch))
    end))
end

-- Пытается найти access_token в произвольной вставке. Возвращает nil,
-- если распознать не удалось (тогда вставка используется как есть).
local function extractAccessToken(raw)
    if type(raw) ~= "string" then return nil end
    local value = ATUtils.trim(raw)
    if value == "" then return nil end

    -- 1) JSON целиком: {"access_token":"…","refresh_token":"…","expires_in":…}
    --    или страница /account/bearer-token: {"userId":…,"token":"…","expires":…}
    local ok, decoded = pcall(ATUtils.json.decode, value)
    if ok and type(decoded) == "table" then
        if type(decoded.access_token) == "string" and decoded.access_token ~= "" then
            return decoded.access_token
        end
        if type(decoded.token) == "string" and decoded.token ~= "" then
            return decoded.token
        end
    end

    -- 2) URL-encoded форма или кука: access_token=…&refresh_token=…
    local unescaped = value:find("%%", 1, true) and urlDecode(value) or value
    local token = unescaped:match("access_token=([^&;%s]+)")
    if token and ATUtils.trim(token) ~= "" then
        return ATUtils.trim(token)
    end

    -- 3) кусок выгрузки кук: …at-token=<значение>… — рекурсивно разбираем значение
    local cookie_value = value:match("at%-token%s*=%s*([^;%s]+)")
    if cookie_value and cookie_value ~= value then
        return extractAccessToken(cookie_value) or cookie_value
    end
    return nil
end

function AuthorTodayClient:loginWithToken(token)
    local raw = token
    local extracted = extractAccessToken(raw)
    if extracted then token = extracted end
    -- срок действия — из JSON-обёртки (страница /account/bearer-token:
    -- {"userId":…,"token":"…","expires":"…"} или OAuth-ответ с .expires):
    -- по нему плагин заранее обновляет токен (см. ensureApiToken)
    local ok, decoded = pcall(ATUtils.json.decode, ATUtils.trim(tostring(raw)))
    local expires = ok and type(decoded) == "table" and decoded.expires or nil
    Storage:write("api_token_expires", type(expires) == "string" and expires ~= "" and expires or nil)
    Storage:write("api_token", token)
    local user_result = self:getCurrentUser()
    if not user_result.ok then
        Storage:write("api_token", "")
        return { ok = false, error = user_result.error or "Токен не принят сервером" }
    end
    self:_saveUserInfo(user_result.user)
    return { ok = true, user = user_result.user }
end

function AuthorTodayClient:refreshToken()
    local token = Storage:read("api_token")
    if not token or token == "" then return { ok = false, error = "Нет токена" } end
    local result, response_body = self:_fetchBody({
        url = self.API .. "/v1/account/refresh-token",
        method = "POST",
        headers = self:apiHeaders(),
        body = "{}",
    })
    if not result.ok then return { ok = false, error = "Не удалось обновить токен" } end
    local decoded = ATUtils.json.decode(response_body)
    if decoded and decoded.token then
        Storage:write("api_token", decoded.token)
        if decoded.expires then
            Storage:write("api_token_expires", decoded.expires)
        end
        return { ok = true, token = decoded.token }
    end
    return { ok = false, error = "Сервер не вернул новый токен" }
end

--[[
Истёк ли сохранённый Bearer-токен (поле expires со страницы bearer-token /
refresh-token). Без известного срока считаем токен живым — протухший
обновит ветка 401.
]]
function AuthorTodayClient:apiTokenExpired()
    local expires = Storage:read("api_token_expires")
    if not expires or expires == "" then return false end
    local t = ATUtils.parseIsoDate(expires)
    if not t then return false end
    return os.time() >= t
end

--[[
Bearer-токен по веб-сессии (куки): GET author.today/account/bearer-token
возвращает готовый AccessToken { userId, token, issued, expires } — каждый
запрос выдаёт свежий токен сроком на 24 часа. Благодаря этому cookie-вход
получает полный доступ к мобильному API: даты чтения/обновления, циклы,
жанры и формы библиотеки, готовая FB2 с сервера.
]]
function AuthorTodayClient:fetchBearerTokenByCookies()
    local result, body = self:_fetchBody({
        url = self.WEB .. "/account/bearer-token",
        headers = { ["Accept"] = "application/json" },
    })
    if not result.ok then
        return { ok = false,
            error = "Не удалось открыть страницу bearer-токена: "
                .. (result.error or ("HTTP " .. tostring(result.status)))
                .. " (проверьте куки)" }
    end
    local decoded = ATUtils.json.decode(body)
    if not (type(decoded) == "table" and type(decoded.token) == "string"
        and decoded.token ~= "") then
        return { ok = false, error = "Страница bearer-токена не вернула токен — веб-сессия истекла, импортируйте куки заново" }
    end
    Storage:write("api_token", decoded.token)
    Storage:write("api_token_expires", decoded.expires)
    if decoded.userId then Storage:write("user_id", decoded.userId) end
    return { ok = true, token = decoded.token, expires = decoded.expires }
end

--[[
Рабочий Bearer-токен перед запросом к API: в cookie-режиме — выдача токена
по кукам (если его нет или срок истёк), в токен-режиме — refresh по
истечении срока. changed = true — токен поменялся, запрос стоит повторить.
]]
function AuthorTodayClient:ensureApiToken()
    if Storage:read("web_mode") then
        if (Storage:read("api_token") or "") ~= "" and not self:apiTokenExpired() then
            return { ok = true, changed = false }
        end
        local result = self:fetchBearerTokenByCookies()
        if result.ok then return { ok = true, changed = true } end
        return result
    end
    if (Storage:read("api_token") or "") == "" then
        return { ok = false, error = "Не выполнен вход — нет Bearer-токена" }
    end
    if self:apiTokenExpired() then
        local refreshed = self:refreshToken()
        if refreshed.ok then return { ok = true, changed = true } end
        return refreshed
    end
    return { ok = true, changed = false }
end

function AuthorTodayClient:getCurrentUser()
    local result = self:getJSON(self.API .. "/v1/account/current-user", self:apiHeaders())
    if not result.ok then
        -- код ошибки API приходит в поле code/message JSON-конверта
        local code = result.data and result.data.code
        return { ok = false, error = (type(code) == "string" and code or result.error) }
    end
    return { ok = true, user = {
        id = result.data.id,
        name = result.data.fio or result.data.userName or result.data.login,
        login = result.data.userName or result.data.login,
    } }
end

-- Проверяет авторизацию, при необходимости обновляет токен. Данные логина/пароля
-- не хранятся в памяти клиента — всё читается из Storage.
function AuthorTodayClient:ensureAuth()
    -- cookie-режим: авторизация — это живая веб-сессия по кукам
    if Storage:read("web_mode") then
        local check = self:checkWebSession()
        if check.ok then return { ok = true, user = check.user } end
        return { ok = false, error = check.error }
    end
    local user = self:getCurrentUser()
    if user.ok then
        self:_saveUserInfo(user.user)
        return { ok = true, user = user.user }
    end
    local refreshed = self:refreshToken()
    if refreshed.ok then
        user = self:getCurrentUser()
        if user.ok then
            self:_saveUserInfo(user.user)
            return { ok = true, user = user.user }
        end
    end
    local login = Storage:read("login")
    local password = Storage:read("password")
    if login ~= "" and password ~= "" then
        local logged = self:loginPassword(login, password)
        if logged.ok then return { ok = true, user = logged.user } end
        if logged.need_code then
            return { ok = false, need_code = true, error = "Требуется код двухфакторной проверки" }
        end
        return { ok = false, error = logged.error }
    end
    return { ok = false, error = "Нет активного входа. Выполните вход в настройках плагина." }
end

function AuthorTodayClient:logout()
    Storage:write("api_token", "")
    Storage:write("trusted_code", "")
    Storage:write("web_mode", nil)
    Storage:write("user_id", nil)
    Storage:write("user_name", nil)
    self.cookies = {}
    Storage:write("cookies", {})
end

-- ------------------------------------------------------------------
-- Веб-сессия (cookies) и страницы ридера
-- ------------------------------------------------------------------

--[[
Готовит веб-cookie: тёпл-up запрос главной (DDoS-Guard) и обмен API-токена
на cookie через /account/login-cookie-by-token. В cookie-режиме (вход по
файлу кук) токен не нужен — достаточно куки LoginCookie в jar.
]]
function AuthorTodayClient:ensureWebSession()
    local home = self:performRequest({ url = self.WEB .. "/" })
    if not home.ok then
        return { ok = false, error = "Сайт author.today недоступен" }
    end
    local token = Storage:read("api_token")
    if not token or token == "" then
        local jar = self:_loadCookies()[self.WEB_JAR_KEY] or {}
        if jar.LoginCookie and Storage:read("web_mode") then
            return { ok = true }
        end
        return { ok = false, error = "Нет токена API для получения веб-сессии" }
    end
    local result = self:performRequest({
        url = self.WEB .. "/account/login-cookie-by-token?token=" .. token,
        headers = { ["Accept"] = "application/json" },
    })
    if not result.ok then
        return { ok = false, error = "Не удалось получить веб-сессию (HTTP " .. tostring(result.status) .. ")" }
    end
    return { ok = true }
end

-- Главная страница ридера: содержит userId, список глав и метаданные книги.
function AuthorTodayClient:fetchReaderPage(work_id)
    local result, html = self:_fetchBody({
        url = string.format("%s/reader/%s", self.WEB, tostring(work_id)),
        headers = { ["Accept"] = "text/html" },
    })
    if not result.ok then
        return { ok = false, error = "Страница книги недоступна (HTTP " .. tostring(result.status) .. ")" }
    end
    return { ok = true, html = html }
end

-- ------------------------------------------------------------------
-- Вход по cookie-файлу (веб-сессия без токена API)
-- ------------------------------------------------------------------

-- GET HTML-страницы сайта; куки подставляются из jar автоматически.
function AuthorTodayClient:fetchWebPage(url)
    local result, html = self:_fetchBody({
        url = url,
        headers = {
            ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        },
    })
    if not result.ok then
        return nil, result.error or ("HTTP " .. tostring(result.status))
    end
    return html
end

--[[
Импорт выгрузки куки author.today (Netscape или JSON). Требуется кука
LoginCookie — веб-сессия сайта. Куки сохраняются в jar и Storage.
]]
function AuthorTodayClient:importCookieJar(text)
    local parsed = ATWebParse.parseCookieJar(text)
    if not parsed.ok then
        return { ok = false, error = parsed.error or "Не удалось разобрать файл кук" }
    end
    if not parsed.has_login then
        return { ok = false,
            error = "В файле нет куки LoginCookie — войдите на сайте в браузере и выгрузите куки заново" }
    end
    local jar = self:_loadCookies()
    jar[self.WEB_JAR_KEY] = parsed.cookies
    self:_persistCookies()
    logger.dbg("author_today.koplugin: imported cookie jar,", parsed.count, "cookies")
    return { ok = true, count = parsed.count }
end

--[[
Проверка веб-сессии по кукам и определение пользователя: логин — с главной
страницы (ссылка «Моя библиотека»), userId — со страницы библиотеки
(app.init "profileLibrary"); userId нужен для расшифровки глав.
]]
function AuthorTodayClient:checkWebSession()
    local home_html, home_err = self:fetchWebPage(self.WEB .. "/")
    if not home_html then
        atlog("проверка сессии: главная недоступна:", tostring(home_err))
        return { ok = false, error = "Сайт author.today недоступен (" .. tostring(home_err) .. ")" }
    end
    local login, logged_in = ATWebParse.parseHomepageLogin(home_html)
    -- Те же факты, по которым parseHomepageLogin решает исход, — наружу:
    -- по строке видно, какая ветка сработала (или почему ни одна).
    local jar_cookies = self:_loadCookies()[self.WEB_JAR_KEY] or {}
    local n_cookies = 0
    local lens = {}
    for name, value in pairs(jar_cookies) do
        n_cookies = n_cookies + 1
        lens[#lens + 1] = name .. "=" .. #tostring(value)
    end
    table.sort(lens)
    -- Когда кукис в хранилище импортировали последний раз — сразу видно,
    -- лежит ли в vault свежая выгрузка или старый сеанс (PB632 2026-12-22:
    -- «кук в jar=16» выглядело как «куки на месте», а в vault был вчерашний
    -- сеанс — свежий файл до импорта не дошёл). Значения в лог не пишем —
    -- только длины: их достаточно, чтобы сверить jar с файлом выгрузки.
    local jar_source
    if vault_ok and CookieVault.services then
        local ok_svc, svc_rows = pcall(CookieVault.services)
        if ok_svc and type(svc_rows) == "table" then
            for _, row in ipairs(svc_rows) do
                if row.service == "author_today"
                    and row.updated_at and row.updated_at > 0 then
                    jar_source = "куки импортированы "
                        .. os.date("%Y-%m-%d %H:%M", row.updated_at)
                end
            end
        end
    end
    jar_source = jar_source
        or "куки вне хранилища (старый перенос из настроек)"
    atlog(string.format(
        "проверка сессии: главная %d б, кук в jar=%d [%s], %s; /u/{login}/library=%s, logoff=%s, register=%s, recovery=%s -> login=%s, logged_in=%s",
        #home_html, n_cookies, table.concat(lens, " "), jar_source,
        tostring(login ~= nil),
        tostring(home_html:find("account/logoff", 1, true) ~= nil),
        tostring(home_html:find("account/register", 1, true) ~= nil),
        tostring(home_html:find("account/recovery", 1, true) ~= nil),
        tostring(login or "-"), tostring(logged_in)))
    if not logged_in then
        dumpPage("at_homepage." .. ATUtils.CACHE_EXT, home_html)
        return { ok = false,
            error = "Куки не авторизуют: сессия сайта истекла. Войдите на сайте "
                .. "в браузере, выгрузите куки заново и импортируйте их "
                .. "(Cookies — вход по сайтам…). " .. jar_source }
    end

    local lib_url = login and (self.WEB .. "/u/" .. login .. "/library") or nil
    if not lib_url then
        dumpPage("at_homepage." .. ATUtils.CACHE_EXT, home_html)
        return { ok = false, error = "Не удалось определить логин по кукам" }
    end
    local lib_html, lib_err = self:fetchWebPage(lib_url)
    if not lib_html then
        atlog("проверка сессии: страница библиотеки недоступна:", tostring(lib_err))
        return { ok = false, error = "Страница библиотеки недоступна (" .. tostring(lib_err) .. ")" }
    end
    local parsed = ATWebParse.parseLibraryPage(lib_html)
    if not parsed.user_id then
        dumpPage("at_library." .. ATUtils.CACHE_EXT, lib_html)
        return { ok = false, error = "Не удалось определить userId по кукам" }
    end

    atlog("проверка сессии: ok, login=" .. tostring(login) .. ", userId=" .. tostring(parsed.user_id))

    Storage:write("web_mode", true)
    self:_saveUserInfo({ id = parsed.user_id, name = login, login = login })
    return { ok = true, user = { id = parsed.user_id, name = login, login = login } }
end

-- ------------------------------------------------------------------
-- Главы
-- ------------------------------------------------------------------

-- Коды отказа мобильного API (ChapterTextBatchResult.code), при которых
-- глава недоступна по правам (купить/войти/черновик). В отличие от сбоя
-- сети повторять запрос или уходить в веб-фолбэк бессмысленно: права у
-- веб-контура и мобильного API общие.
local LOCKED_CODES = {
    PurchaseRequired = true,
    AuthorizationRequired = true,
    AccessOnlyForFriends = true,
    AccessOnlyForSubscribers = true,
    ChapterIsDraft = true,
    SalesSuspended = true,
}

-- Сообщение об отказе ChapterText/ChapterTextBatchResult. Код прав
-- оформляется как ошибка «недоступна: …» — по этой подстроке цикл
-- синхронизации (isLockedChapterError) относит главу к закрытым платным.
local function chapterTextError(item, fallback)
    local code = type(item) == "table" and item.code or nil
    local message = type(item) == "table" and item.message or nil
    if code and LOCKED_CODES[code] then
        return "Глава недоступна: " .. (message or code)
    end
    if code then
        return "Текст главы (API): " .. tostring(code)
            .. (message and (": " .. tostring(message)) or "")
    end
    return fallback or "Текст главы недоступен (API)"
end

--[[
Расшифровка ChapterText (v1): text приходит ЗАШИФРОВАННЫМ — base64-строка
над бинарной шифровкой (проверено живым сервером 2026-12-22: внутри
base64 чистый алфавит, а декодированные байты — не utf8-текст и не HTML;
веб-схема rev(secret).."@_@"..userId на них не даёт читаемого текста,
точная производная ключа в мобильном приложении не документирована).
Поэтому пробуем штатную расшифровку key+userId и СТРОГО проверяем
результат: ≥95% печатных юнитов в начале и закрывающие абзацы «</p>» —
XOR не «падает» и статистически в 30+ КБ мусора всегда найдётся одиночный
«<», одной подстроки недостаточно. Не прошедший проверку текст не попадает
в кеш читалки — fetchChapter уходит на веб-фолбэк (transport = true).
]]
local function decryptChapterItem(item, user_id)
    if type(item.key) ~= "string" or item.key == "" then
        return { ok = false, transport = true,
            error = "Сервер не передал ключ расшифровки главы (ChapterText.key)" }
    end
    if not user_id then
        return { ok = false, transport = true,
            error = "Не известен userId для расшифровки текста" }
    end
    local ok, html = pcall(ATUtils.decryptChapterText, item.text, item.key, tostring(user_id))
    if not ok then
        return { ok = false, transport = true,
            error = "Ошибка расшифровки главы: " .. tostring(html) }
    end
    if type(html) ~= "string" or html:find("</p>", 1, true) == nil then
        return { ok = false, transport = true,
            error = "Расшифрованный текст главы не похож на HTML главы" }
    end
    local n, printable = 0, 0
    for _, cp in ipairs(ATUtils.utf8_decode(html)) do
        n = n + 1
        if (cp >= 0x20 and cp ~= 0x7F) or cp == 0x09 or cp == 0x0A
            or cp == 0x0D or cp >= 0xA0 then
            printable = printable + 1
        end
        if n >= 500 then break end
    end
    if n == 0 or printable / n < 0.95 then
        return { ok = false, transport = true,
            error = "Расшифрованный текст главы не читается (схема шифрования v1)" }
    end
    return { ok = true, html = html, title = item.title }
end

--[[
Текст главы мобильным API: GET /v1/work/{workId}/chapter/{chapterId}/text
(Bearer). Ответ — ChapterText { id, title, text, key, … }; расшифровка —
decryptChapterItem (ключ key + userId из аргумента или хранилища; без
него остаётся веб-фолбэк).
]]
function AuthorTodayClient:getChapterTextV1(work_id, chapter_id, user_id)
    local prepared = self:ensureApiToken()
    if not prepared.ok then
        return { ok = false, transport = true,
            error = prepared.error or "Нет Bearer-токена для API" }
    end
    local result, body = self:_fetchBody({
        url = string.format("%s/v1/work/%s/chapter/%s/text",
            self.API, tostring(work_id), tostring(chapter_id)),
        headers = self:apiHeaders(),
    })
    if not result.ok then
        -- код отказа приходит телом ответа (JSON-конверт {code, message})
        local decoded = ATUtils.json.decode(body or "")
        if type(decoded) == "table" and (decoded.code or decoded.message) then
            return { ok = false, error = chapterTextError(decoded) }
        end
        return { ok = false, transport = true,
            error = "Текст главы (API): HTTP " .. tostring(result.status) }
    end
    local item = ATUtils.json.decode(body or "")
    if type(item) ~= "table" or type(item.text) ~= "string" or item.text == "" then
        return { ok = false, transport = true,
            error = chapterTextError(item, "Пустой текст главы (API)") }
    end
    if not user_id then
        user_id = Storage:read("user_id")
    end
    return decryptChapterItem(item, user_id)
end

--[[
Тексты глав батчем: GET /v1/work/{workId}/chapter/many-texts?ids[0]=…
(Bearer, формат ids[i] — как в проверенном meta-info). Ответ — массив
ChapterTextBatchResult: у каждой главы свой isSuccessful/code, ошибка одной
главы не валит остальные; тексты зашифрованы (key + userId из хранилища,
decryptChapterItem). Возвращает { ok, texts = { [id] = {ok, html} |
{ok=false, error} } }; id — строкой, как ключи кеша глав.
]]
function AuthorTodayClient:getManyChapterTexts(work_id, chapter_ids)
    local prepared = self:ensureApiToken()
    if not prepared.ok then
        return { ok = false, error = prepared.error or "Нет Bearer-токена для API" }
    end
    local parts = {}
    for index, id in ipairs(chapter_ids or {}) do
        local number = tonumber(id)
        if number then parts[#parts + 1] = "ids[" .. (index - 1) .. "]=" .. tostring(number) end
    end
    if #parts == 0 then return { ok = true, texts = {} } end
    local result, body = self:_fetchBody({
        url = string.format("%s/v1/work/%s/chapter/many-texts?%s",
            self.API, tostring(work_id), table.concat(parts, "&")),
        headers = self:apiHeaders(),
    })
    if not result.ok then
        local decoded = ATUtils.json.decode(body or "")
        if type(decoded) == "table" and (decoded.code or decoded.message) then
            return { ok = false, error = chapterTextError(decoded) }
        end
        return { ok = false, error = "many-texts: HTTP " .. tostring(result.status) }
    end
    local decoded = ATUtils.json.decode(body or "")
    if type(decoded) ~= "table" then
        return { ok = false, error = "Некорректный ответ many-texts" }
    end
    local texts = {}
    local user_id = Storage:read("user_id")
    for _, item in ipairs(decoded) do
        if type(item) == "table" and item.id ~= nil then
            if item.isSuccessful and type(item.text) == "string" and item.text ~= "" then
                texts[tostring(item.id)] = decryptChapterItem(item, user_id)
            else
                texts[tostring(item.id)] = {
                    ok = false,
                    error = chapterTextError(item, "Пустой текст главы (API)"),
                }
            end
        end
    end
    return { ok = true, texts = texts }
end

--[[
Скачивает и расшифровывает главу веб-эндпоинтом. Возвращает { ok, html } —
HTML-фрагмент главы. Резервный путь fetchChapter: работает по кукам
веб-сессии, текст приходит зашифрованным (reader-secret + userId).
]]
function AuthorTodayClient:fetchChapterWeb(work_id, chapter_id, user_id)
    local url = string.format("%s/reader/%s/chapter?id=%s&_=%d",
        self.WEB, tostring(work_id), tostring(chapter_id), os.time() * 1000)
    local result, body = self:_fetchBody({
        url = url,
        headers = {
            ["Accept"] = "application/json, text/javascript, */*; q=0.01",
            ["X-Requested-With"] = "XMLHttpRequest",
            ["Referer"] = string.format("%s/reader/%s", self.WEB, tostring(work_id)),
        },
    })
    if not result.ok then
        return { ok = false, error = "Глава недоступна (HTTP " .. tostring(result.status) .. ")" }
    end
    local decoded, _, err = ATUtils.json.decode(body)
    if not decoded then
        return { ok = false, error = "Некорректный ответ при скачивании главы: " .. tostring(err) }
    end
    if not decoded.isSuccessful then
        local message = type(decoded.messages) == "table" and decoded.messages[1] or nil
        if message and message:lower() == "unadulted" then
            return { ok = false, error = "Контент 18+: подтвердите возраст на сайте (откройте главу в браузере)" }
        end
        return { ok = false, error = "Глава недоступна: " .. (message or "сервер отказал в доступе") }
    end
    local secret = result.headers and result.headers["reader-secret"]
    if not secret then
        return { ok = false, error = "Сервер не передал ключ расшифровки (reader-secret)" }
    end
    if not user_id then
        user_id = Storage:read("user_id")
    end
    if not user_id then
        return { ok = false, error = "Не известен userId для расшифровки текста" }
    end
    local ok, html = pcall(ATUtils.decryptChapterText, decoded.data.text, secret, tostring(user_id))
    if not ok then
        return { ok = false, error = "Ошибка расшифровки главы: " .. tostring(html) }
    end
    return { ok = true, html = html }
end

--[[
Глава для читалки: сначала мобильный API (готовый HTML без расшифровки,
работает и в cookie-режиме — ensureApiToken выпишет Bearer по кукам), при
сбое транспорта/пустом тексте — веб-эндпоинт с расшифровкой. Отказ по
правам («недоступна: …») не дублируем веб-запросом: права у контуров общие.
]]
function AuthorTodayClient:fetchChapter(work_id, chapter_id, user_id)
    local via_api = self:getChapterTextV1(work_id, chapter_id)
    if via_api.ok then
        return via_api
    end
    if not via_api.transport then
        return via_api
    end
    return self:fetchChapterWeb(work_id, chapter_id, user_id)
end

--[[
Живая ли веб-сессия: страница /reader/{workId} встраивает в JS-состояние
userId: <число> для авторизованной сессии и userId: null — для
неавторизованной. Проверено на сайте 2026-12-16: протухшие куки из
браузера давали «userId: null» и отказ «Unauthorized» на КУПЛЕННУЮ
платную главу — при этом страницы библиотеки рендерились с именем
пользователя. На этом строится честная диагностика закрытых глав.
]]
function AuthorTodayClient:readerSessionAlive(work_id)
    local url = string.format("%s/reader/%s", self.WEB, tostring(work_id))
    local result, body = self:_fetchBody({
        url = url,
        headers = { ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" },
    })
    if not result.ok then
        return { ok = false,
            error = "Страница ридера недоступна (HTTP " .. tostring(result.status) .. ")" }
    end
    local index = ATUtils.parseReaderIndex(body or "")
    if index and index.userId then
        return { ok = true, user_id = tostring(index.userId) }
    end
    return { ok = false, error = "сервер не признаёт сессию (userId: null)" }
end

-- ------------------------------------------------------------------
-- Библиотека и метаданные книги (мобильный API)
-- ------------------------------------------------------------------

--[[
Библиотека через инкрементальный diff (/v1/account/user-library-diff):
первый вызов (без library_api_sync) возвращает все книги, дальше — только
изменения с прошлого раза. В отличие от /user-library не обрезается на 500
записях и несёт все поля WorkMetaInfo — даты чтения/обновления/добавления,
цикл, жанры, форму, завершённость (это источник данных для сортировок и
фильтров библиотеки).
]]
function AuthorTodayClient:getLibraryDiff(last_sync_iso)
    local prepared = self:ensureApiToken()
    if not prepared.ok then
        return { ok = false, error = prepared.error or "Нет рабочего Bearer-токена" }
    end
    local result = self:getJSON(string.format(
        "%s/v1/account/user-library-diff?lastSyncTime=%s",
        self.API, last_sync_iso or "2000-01-01T00:00:00Z"), self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить библиотеку" }
    end
    local data = result.data or {}
    return {
        ok = true,
        works = data.updatedWorksInLibrary or {},
        deleted_ids = data.deletedWorkIds or {},
    }
end

--[[
Библиотека в cookie-режиме: страницы /u/{login}/library?tab=… (вход по кукам),
полки tab=reading|saved|finished (нижний регистр состояния), пагинация по
rel="next" (параметр tab в ссылке сайт не сохраняет — дописываем сами).
Формат элементов тот же, что у мобильного API:
{ id, title, authorFIO, coverUrl, inLibraryState }.
]]
function AuthorTodayClient:getUserLibraryFromWeb()
    local login = Storage:read("user_name")
    if not login or login == "" then
        return { ok = false, error = "Неизвестен логин (сначала выполните вход по кукам)" }
    end

    local works_by_id = {}
    for _, state in ipairs({ "Reading", "Saved", "Finished" }) do
        local tab = state:lower()
        local url = string.format("%s/u/%s/library?tab=%s", self.WEB, login, tab)
        for _ = 1, self.LIBRARY_WEB_MAX_PAGES do
            local html, err = self:fetchWebPage(url)
            if not html then
                return { ok = false,
                    error = "Не удалось загрузить страницу библиотеки (" .. tostring(err) .. ")" }
            end
            local parsed = ATWebParse.parseLibraryPage(html)
            for _, work in ipairs(parsed.works) do
                local key = tostring(work.id)
                if not works_by_id[key] then
                    works_by_id[key] = {
                        id = work.id,
                        title = work.title,
                        authorFIO = work.authors,
                        coverUrl = work.cover_url,
                        inLibraryState = ATWebParse.shelfFromState(work.state) or state,
                    }
                end
            end
            if not parsed.next_page then break end
            url = parsed.next_page:sub(1, 1) == "/" and (self.WEB .. parsed.next_page) or parsed.next_page
            if not url:find("tab=", 1, true) then
                url = url .. (url:find("?", 1, true) and "&" or "?") .. "tab=" .. tab
            end
        end
    end

    local works = {}
    for _, work in pairs(works_by_id) do works[#works + 1] = work end
    table.sort(works, function(a, b) return tostring(a.id) < tostring(b.id) end)
    return { ok = true, works = works }
end

-- Сырой GET (скачивание файлов сервера): { ok, status, body }.
function AuthorTodayClient:getRaw(url, headers)
    local result, body = self:_fetchBody({ url = url, headers = headers })
    if not result.ok then
        return { ok = false,
            status = result.status,
            error = result.error or ("HTTP " .. tostring(result.status)) }
    end
    return { ok = true, status = result.status, body = body }
end

--[[
Каталог жанров сайта: GET /v1/work/genres (один запрос, кешируется в
genres_cache). Ответ — { id, parentId, title, code, workCount }; для фильтра
библиотеки нужны id и названия.
]]
function AuthorTodayClient:getGenres()
    local result = self:getJSON(string.format("%s/v1/work/genres", self.API), self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить список жанров" }
    end
    local genres = {}
    for _, genre in ipairs(type(result.data) == "table" and result.data or {}) do
        if type(genre) == "table" and genre.id and genre.title then
            genres[#genres + 1] = { id = tonumber(genre.id) or genre.id, title = tostring(genre.title) }
        end
    end
    return { ok = true, genres = genres }
end

--[[
Готовая FB2-книга с сервера: GET /v1/work/{id}/download?type=fb2 (один запрос
вместо скачивания всех глав). withoutImages=true — без картинок в главах.
Платную/недоступную книгу сервер не отдаст — тогда вызывающий код собирает
файл из глав сам. Ответ проверяется на FB2-XML: страницей отказа сервер
подменяет файл.
]]
function AuthorTodayClient:downloadWorkFB2(work_id, without_images)
    local url = string.format("%s/v1/work/%s/download?type=fb2&withoutImages=%s",
        self.API, tostring(work_id), without_images and "true" or "false")
    local result = self:getRaw(url, self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Сервер не отдал готовую FB2" }
    end
    if not ATUtils.looksLikeFb2(result.body) then
        return { ok = false, error = "Сервер вернул не FB2 — соберём файл из глав сами" }
    end
    return { ok = true, data = result.body }
end

function AuthorTodayClient:getWorkDetails(work_id)
    local result = self:getJSON(string.format("%s/v1/work/%s/details?recommendationsCount=0",
        self.API, tostring(work_id)), self:apiHeaders())
    if not result.ok then
        local data = result.data
        if type(data) == "table" and data.code == "NotFound" then
            return { ok = false, error = "Книга не найдена (id " .. tostring(work_id) .. ")" }
        end
        return { ok = false, error = result.error or "Не удалось получить данные книги" }
    end
    return { ok = true, details = result.data }
end

--[[
Оглавление книги: GET /v1/work/{id}/content — массив ChapterInfo (id, title,
sortOrder, textLength, isAvailable, даты). Дешевле /details (без аннотации,
тегов и рекомендаций) и не зависит от вёрстки веб-страницы: фолбэк списка
глав, когда /details недоступен.
]]
function AuthorTodayClient:getWorkContent(work_id)
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local result = self:getJSON(string.format("%s/v1/work/%s/content",
        self.API, tostring(work_id)), self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить оглавление" }
    end
    if type(result.data) ~= "table" then
        return { ok = false, error = "Некорректный ответ оглавления" }
    end
    return { ok = true, chapters = result.data }
end

-- ------------------------------------------------------------------
-- Покупка книги (web API v2 — те же запросы, что кнопка «Купить» на сайте)
-- ------------------------------------------------------------------

--[[
Настройки оплаты: баланс аккаунта и включённые сервером способы.
Сайт шлёт GET /api/v2/merchant/pay-setting?saveCard=true&balance=true&mode=work
с Bearer-токеном; ответ — конверт {status:"Success", data:{balance, saveCard,
payMethods:[{id, isEnabled, …]}}}. Именно здесь берётся «сохранённый на
сервере метод оплаты»: баланс и признак сохранённых карт (saveCard).
]]
function AuthorTodayClient:getPaySettings()
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local result = self:getJSON(
        self.WEB .. "/api/v2/merchant/pay-setting?saveCard=true&balance=true&mode=work",
        self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить настройки оплаты" }
    end
    local envelope = type(result.data) == "table" and result.data or {}
    if envelope.status ~= "Success" or type(envelope.data) ~= "table" then
        return { ok = false, error = envelope.message or "Настройки оплаты недоступны" }
    end
    local pay = envelope.data
    local methods = {}
    if type(pay.payMethods) == "table" then
        for _, method in ipairs(pay.payMethods) do
            if method.isEnabled and method.id then methods[#methods + 1] = method.id end
        end
    end
    return {
        ok = true,
        balance = tonumber(pay.balance),
        save_card = pay.saveCard == true,
        pay_methods = methods,
    }
end

--[[
Сохранённые карты способа оплаты: GET /api/v2/merchant/saved-cards?payMethod={id}.
Ответ — список {id, cardType, first6, last4, expiryMonth, expiryYear};
возвращаем {id, label} с меткой вида «карта •••• 1234 (до 07/27)».
]]
function AuthorTodayClient:getSavedCards(pay_method)
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local result = self:getJSON(
        self.WEB .. "/api/v2/merchant/saved-cards?payMethod=" .. tostring(pay_method),
        self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить сохранённые карты" }
    end
    local envelope = type(result.data) == "table" and result.data or {}
    local list = envelope.status == "Success" and type(envelope.data) == "table" and envelope.data or nil
    local cards = {}
    if list then
        for _, card in ipairs(list) do
            if card.id ~= nil then
                local label = card.last4
                    and ("карта •••• " .. tostring(card.last4))
                    or ("карта " .. tostring(card.cardType or card.id))
                local month = tonumber(card.expiryMonth)
                local year = tonumber(card.expiryYear)
                if month and year then
                    label = label .. string.format(" (до %02d/%02d)", month, year % 100)
                end
                cards[#cards + 1] = { id = card.id, label = label }
            end
        end
    end
    return { ok = true, cards = cards }
end

--[[
Оформление покупки: POST /api/v2/merchant/create-order — payload сайта
{itemId, payMethod, savePaymentMethod, mode:"work", price, savedCardId?}.
Ответ {status, data:{orderId, url?, method?}}: есть url — платёж требует
подтверждения у платёжной системы (внешний браузер); url нет — покупка
завершена сервером сохранённым способом (баланс / сохранённая карта).
]]
function AuthorTodayClient:createOrder(work_id, price, pay_method, saved_card_id)
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local order = {
        itemId = tonumber(work_id) or work_id,
        payMethod = pay_method,
        savePaymentMethod = false, -- новые карты не сохраняем без явного спроса
        mode = "work",
        price = tonumber(price),
    }
    if saved_card_id ~= nil then order.savedCardId = saved_card_id end
    local result, body = self:_fetchBody({
        url = self.WEB .. "/api/v2/merchant/create-order",
        method = "POST",
        headers = self:apiHeaders(),
        body = ATUtils.json.encode(order),
    })
    if not result.ok then
        return { ok = false, status = result.status,
            error = "Оплата не выполнена (HTTP " .. tostring(result.status) .. ")" }
    end
    local decoded = ATUtils.json.decode(body or "")
    local envelope = type(decoded) == "table" and decoded or {}
    if envelope.status ~= "Success" then
        return { ok = false, error = envelope.message or "Оплата не выполнена" }
    end
    local data = type(envelope.data) == "table" and envelope.data or {}
    return {
        ok = true,
        order_id = data.orderId,
        needs_confirmation = data.url ~= nil,
        url = data.url,
        method = data.method,
    }
end

-- ------------------------------------------------------------------
-- Изображения (обложка и картинки в главах)
-- ------------------------------------------------------------------

function AuthorTodayClient:mimeFromHeaders(headers, url)
    local mime = headers and headers["content-type"] or nil
    if mime then mime = mime:match("([^;%s]+)") end
    if not mime or mime == "" then
        local ext = url:lower():match("%.(%a+)$")
        mime = ({ png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg",
            gif = "image/gif", webp = "image/webp", bmp = "image/bmp" })[ext or ""]
    end
    return mime or "image/jpeg"
end

--[[
Скачивает бинарный файл (обложку или картинку главы).

Порт метода AuthorTodayExtractor (Ox90, MIT): URL предварительно
адаптируется против webp (format=jpeg / вырезание format=webp), затем
скачанные байты сверяются по магическим байтам и webp конвертируется в PNG.
Возвращает { ok, data = "сырые байты", mime, converted? }.
]]
function AuthorTodayClient:downloadImage(url)
    url = ATImageConv.adaptImageUrl(url)
    local result, data = self:_fetchBody({
        url = url,
        headers = { ["Accept"] = ATImageConv.IMAGE_ACCEPT },
        binary = true,
        retries = 1, -- одна попытка: DNS-фолбэк делает host.http, пул запоминает провал
    })
    if not result.ok then
        return { ok = false, error = "Не удалось скачать изображение (HTTP " .. tostring(result.status) .. ")" }
    end
    if #data == 0 then return { ok = false, error = "Изображение пустое" } end
    local prepared = ATImageConv.ensureEmbeddable(data,
        self:mimeFromHeaders(result.headers, url), Storage:getCacheDir())
    return {
        ok = true,
        data = prepared.data,
        mime = prepared.mime,
        converted = prepared.converted,
    }
end

-- ------------------------------------------------------------------
-- Статус чтения (мобильный API)
-- ------------------------------------------------------------------

--[[
Ставит книги на полку — «статус чтения» в терминах сайта (WorkInLibraryState):
"Reading" («Читаю»), "Saved" («Отложено»), "Finished" («Прочитано»), "None"
(удалить из библиотеки). Не более 100 id за запрос (400 иначе).
]]
function AuthorTodayClient:setLibraryState(work_ids, state)
    local ids = {}
    for _, id in ipairs(work_ids or {}) do
        local number = tonumber(id)
        if number then ids[#ids + 1] = number end
    end
    if #ids == 0 then return { ok = false, error = "Нет id книг" } end
    if #ids > 100 then return { ok = false, error = "Не более 100 id за запрос" } end
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local result = self:_fetchBody({
        url = self.API .. "/v1/account/update-library-state",
        method = "POST",
        headers = self:apiHeaders(),
        body = ATUtils.json.encode({ workIds = ids, state = state }),
    })
    if not result.ok then
        return { ok = false, status = result.status,
            error = "Не удалось изменить полку (HTTP " .. tostring(result.status) .. ")" }
    end
    return { ok = true }
end

--[[
Прогресс чтения с сервера — только книги, читавшиеся после lastSyncTime (ISO UTC).
Возвращает { ok, progress = { [workId] = { chapterId, chapterProgress (%), lastReadTime } } }.
При синхронизации библиотеки те же поля (inLibraryState, lastReadTime,
lastChapterProgress) уже приходят в user-library-diff — этот метод для случаев,
когда нужна только позиция без полного списка.
]]
function AuthorTodayClient:getReadingProgress(last_sync_iso)
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local result = self:getJSON(string.format("%s/v1/account/reading-progress?lastSyncTime=%s",
        self.API, last_sync_iso or "2000-01-01T00:00:00Z"), self:apiHeaders())
    if not result.ok then
        -- 403 InvalidLocalTime — часы устройства опережают серверные
        return { ok = false, error = result.error or "Не удалось получить прогресс чтения" }
    end
    local progress = {}
    for _, item in ipairs(type(result.data) == "table" and result.data or {}) do
        if type(item) == "table" and item.workId ~= nil then
            progress[tostring(item.workId)] = {
                chapterId = item.chapterId,
                chapterProgress = tonumber(item.chapterProgress),
                lastReadTime = item.lastReadTime,
            }
        end
    end
    return { ok = true, progress = progress }
end

--[[
Отправляет позицию чтения книги (POST /v1/reader/update-progress).
work_progress — доля 0..1 по формуле сервера (сумма длин прочитанных частей к
сумме длин всех частей); chapter_progress — проценты 0..100, как в ответе
reading-progress (единица в запросе документацией не указана).
]]
function AuthorTodayClient:updateProgress(work_id, chapter_id, work_progress, chapter_progress)
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local result = self:_fetchBody({
        url = self.API .. "/v1/reader/update-progress",
        method = "POST",
        headers = self:apiHeaders(),
        body = ATUtils.json.encode({
            workId = tonumber(work_id),
            chapterId = tonumber(chapter_id),
            workProgress = work_progress,
            chapterProgress = chapter_progress,
        }),
    })
    if not result.ok then
        return { ok = false, error = "Не удалось отправить прогресс (HTTP " .. tostring(result.status) .. ")" }
    end
    return { ok = true }
end

-- ------------------------------------------------------------------
-- Уведомления сайта (колокольчик)
-- ------------------------------------------------------------------

--[[
Уведомления сайта — официальный API v1, документация
https://api.author.today/help («Методы API»):
  GET  /v1/notification/check   → счётчики (колокольчик / комментарии / ЛС);
  GET  /v1/notification/get?take=&category=&lastItemCreationTime= → лента
        { items, more, lastItemCreationTime, showUnread };
  POST /v1/notification/mark-all-as-read.
Реальный ответ ленты проверен живым аккаунтом (патч 0031): ключи camelCase
(в справке — PascalCase), элемент полиморфный:

  notificationId (guid), type, creationTime, isRead, authorFIO;
  type="NewPost"          → itemId = id поста, title, previewText, category;
  type="NewWork"          → itemId = id произведения + payload книги
                            (title, annotation, coverUrl, workAuthorFIO,
                            workInLibraryState, seriesTitle, status, price…);
  type="CollectionUpdate" → itemId = id подборки, collectionTitle, works;
  type="NewCommentReply"  → text = текст ответа, rootId/rootType
                            ("Work" → обсуждение произведения);
  type="SystemNotification" → text = сообщение (itemId = 0).

Своего текста уведомления сайт в этих типах не присылает — собираем сами.
]]

-- Счётчики уведомлений: { notifications, comments, pm } или nil (нет сети).
function AuthorTodayClient:getNotificationCounters()
    local result = self:getJSON(self.API .. "/v1/notification/check",
        self:apiHeaders())
    if not result.ok then return nil end
    local data = result.data or {}
    local function num(a, b)
        return tonumber(data[a] or data[b]) or 0
    end
    return {
        notifications = num("UserNotificationCount", "userNotificationCount"),
        comments = num("UnreadCommentCount", "unreadCommentCount"),
        pm = num("UnreadPMCount", "unreadPMCount"),
    }
end

local function notifStr(value)
    return type(value) == "string" and value or ""
end

-- Приводит элемент ленты к нашей записи. Возвращает nil, если элемент без
-- типа не несёт ни текста, ни заголовка (парсить нечего).
function AuthorTodayClient.notificationFromItem(item)
    if type(item) ~= "table" then return nil end
    local ntype = notifStr(item.type or item.Type)
    local item_id = tonumber(item.itemId or item.ItemId)
    local raw_text = notifStr(item.text or item.Text)
    local author = notifStr(item.authorFIO or item.AuthorFIO)
    if author == "" then author = notifStr(item.workAuthorFIO) end
    local title = notifStr(item.title or item.Title)
    local time = item.creationTime or item.CreationTime
    local read = item.isRead or item.IsRead or item.read
    local text
    local n = {
        id = item.notificationId and tostring(item.notificationId)
            or (item.id ~= nil and tostring(item.id) or nil),
        type = ntype ~= "" and ntype or nil,
        time = time ~= nil and tostring(time) or nil,
        epoch = ATUtils.parseIsoDate(time),
        read = read == true or read == 1,
    }
    -- запасные источники произведения (ответы без type: workId или url)
    n.work_id = tonumber(item.workId or item.WorkId)
    if not n.work_id then
        local url = notifStr(item.url or item.Url)
        n.work_id = tonumber(url:match("/work/(%d+)"))
    end
    if ntype == "NewWork" then
        n.work_id = item_id
        -- payload книги — для меню книги без похода в кеш библиотеки
        n.work = {
            id = item_id,
            title = title ~= "" and title or nil,
            authorFIO = author ~= "" and author or nil,
            inLibraryState = item.workInLibraryState,
            coverUrl = item.coverUrl,
            annotation = ATWebParse.htmlToText(item.annotation),
            seriesTitle = item.seriesTitle,
        }
        text = "Новая книга: «" .. (title ~= "" and title or tostring(item_id)) .. "»"
        if author ~= "" then text = text .. " — " .. author end
    elseif ntype == "NewPost" then
        n.post_id = item_id
        -- previewText — запасной текст окна чтения, если страница не скачается
        n.preview = ATWebParse.htmlToText(item.previewText or item.PreviewText)
        text = "новый пост «" .. (title ~= "" and title or tostring(item_id)) .. "»"
        if author ~= "" then text = author .. ": " .. text end
    elseif ntype == "CollectionUpdate" then
        n.collection_id = item_id
        text = "обновление подборки «"
            .. notifStr(item.collectionTitle or item.CollectionTitle) .. "»"
        if author ~= "" then text = author .. ": " .. text end
    elseif ntype == "NewCommentReply" then
        -- rootType="Work" → обсуждение произведения (rootId — id книги)
        if (item.rootType or item.RootType) == "Work" then
            n.work_id = tonumber(item.rootId or item.RootId)
        end
        text = raw_text ~= "" and raw_text or title
        if author ~= "" then text = author .. ": " .. text end
    else
        -- SystemNotification и неизвестные типы: пришедший текст как есть
        text = raw_text ~= "" and raw_text or title
        if text == "" then
            if item_id and item_id > 0 then
                text = ntype ~= "" and (ntype .. " (id " .. item_id .. ")")
                    or tostring(item_id)
            else
                return nil
            end
        end
    end
    -- текст может быть HTML'ем: теги срезаются, сущности декодируются
    n.text = ATWebParse.htmlToText(text)
    return n
end

--[[
Лента уведомлений: GET /v1/notification/get?take=… (take 1..50, сервер
требует параметр). last_epoch — «только уведомления после этого момента»
(unix-время; сериализуем в UTC ISO как в library-diff).
Возвращает { ok, items = [{id,type,text,preview,time,epoch,read,work_id,
post_id,collection_id,work}], more } или { ok = false, error }.
]]
function AuthorTodayClient:getNotifications(take, last_epoch)
    local prepared = self:ensureApiToken()
    if not prepared.ok then
        return { ok = false, error = prepared.error or "Нет рабочего Bearer-токена" }
    end
    take = math.floor(tonumber(take) or 20)
    if take < 1 then take = 1 end
    if take > 50 then take = 50 end
    local url = string.format("%s/v1/notification/get?take=%d", self.API, take)
    if last_epoch then
        url = url .. "&lastItemCreationTime=" ..
            os.date("!%Y-%m-%dT%H:%M:%SZ", last_epoch)
    end
    local result = self:getJSON(url, self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить уведомления" }
    end
    local data = result.data or {}
    local raw_items = data.Items or data.items or {}
    local items = {}
    for _, item in ipairs(type(raw_items) == "table" and raw_items or {}) do
        local n = self.notificationFromItem(item)
        if n then items[#items + 1] = n end
    end
    return {
        ok = true,
        items = items,
        more = data.More == true or data.more == true,
    }
end

-- Отметить все уведомления прочитанными (POST /v1/notification/mark-all-as-read).
function AuthorTodayClient:markAllNotificationsRead()
    local prepared = self:ensureApiToken()
    if not prepared.ok then
        return { ok = false, error = prepared.error or "Нет рабочего Bearer-токена" }
    end
    local result = self:_fetchBody({
        url = self.API .. "/v1/notification/mark-all-as-read",
        method = "POST",
        headers = self:apiHeaders(),
        body = "{}",
    })
    if not result.ok then
        return { ok = false, error = "Не удалось отметить уведомления (HTTP "
            .. tostring(result.status) .. ")" }
    end
    return { ok = true }
end

-- ------------------------------------------------------------------
-- Страницы сайта: книга, цикл, подборки, подписки (окна «О книге»)
-- ------------------------------------------------------------------

-- GET HTML-страницы сайта с разбором DDoS-Guard-заглушки: заглушка приходит
-- с HTTP 200, но контента в ней нет — сообщаем об этом явно, а не «пусто».
function AuthorTodayClient:_fetchSitePage(url)
    local html, err = self:fetchWebPage(url)
    if not html then
        return { ok = false, error = tostring(err or "страница недоступна") }
    end
    if ATWebParse.isChallengePage(html) then
        return { ok = false,
            error = "Запрос заблокирован защитой сайта (DDoS-Guard). Попробуйте позже." }
    end
    return { ok = true, html = html }
end

--[[
Текст поста для «окна чтения» уведомления-поста и поиска обсуждений:
GET /post/{id} (kind = «post», по умолчанию) или /review/{id} (kind =
«review» — рецензии из поиска; разметка страницы та же, разбор один —
ATWebParse.parsePostPage). Страницы общедоступны; в cookie-режиме идут
с куками. { ok, title, paragraphs = {…} } | { ok = false, error }.
]]
function AuthorTodayClient:fetchPostText(post_id, kind)
    local path = (kind == "review") and "/review/" or "/post/"
    local page = self:_fetchSitePage(
        string.format("%s%s%s", self.WEB, path, tostring(post_id)))
    if not page.ok then
        return { ok = false, error = page.error or "страница поста недоступна" }
    end
    local parsed = ATWebParse.parsePostPage(page.html)
    if (parsed.title or "") == "" and #parsed.paragraphs == 0 then
        return { ok = false, error = "Не удалось разобрать страницу поста" }
    end
    return { ok = true, title = parsed.title, paragraphs = parsed.paragraphs }
end

--[[
Страница книги /work/{id} (общедоступна): «Впервые опубликовано», «Скачали»,
просмотры, лайки, теги, аннотация, примечания автора — то, чего нет в
/v1/work/{id}/details. Разбор — ATWebParse.parseWorkPage.
]]
function AuthorTodayClient:getWorkWebPage(work_id)
    local page = self:_fetchSitePage(string.format("%s/work/%s", self.WEB, tostring(work_id)))
    if not page.ok then return page end
    return { ok = true, web = ATWebParse.parseWorkPage(page.html) }
end

--[[
Статистика чтения книги: GET author.today/work/work-stats?workId={id} —
тот же запрос, что делает вкладка «Статистика» страницы книги (публичный,
веб-домен, не мобильный API). Возвращает
{ totalCount, readingCount, savedCount, finishedCount, dislikedCount } —
«Добавили в библиотеку», «Читаю/слушаю», «Отложено на потом», «Прочитано»,
«Не интересно». «Скачали» этим запросом не отдаётся — только страница книги.
]]
function AuthorTodayClient:getWorkStats(work_id)
    local result = self:getJSON(string.format("%s/work/work-stats?workId=%s",
        self.WEB, tostring(work_id)),
        { ["Accept"] = "application/json, text/javascript, */*; q=0.01",
          ["X-Requested-With"] = "XMLHttpRequest" })
    if not result.ok then
        return { ok = false, error = result.error or "Статистика недоступна" }
    end
    local data = result.data and result.data.data or nil
    if result.data and result.data.isSuccessful == false then
        return { ok = false, error = "Сайт не отдал статистику книги" }
    end
    if type(data) ~= "table" then
        return { ok = false, error = "Некорректный ответ статистики" }
    end
    return { ok = true, stats = {
        library_count = tonumber(data.totalCount),
        reading_count = tonumber(data.readingCount),
        saved_count = tonumber(data.savedCount),
        finished_count = tonumber(data.finishedCount),
        disliked_count = tonumber(data.dislikedCount),
    } }
end

-- Страница цикла /work/series/{id} (разбор — ATWebParse.parseSeriesPage).
function AuthorTodayClient:getSeriesPage(series_id)
    local page = self:_fetchSitePage(
        string.format("%s/work/series/%s", self.WEB, tostring(series_id)))
    if not page.ok then return page end
    return { ok = true, series = ATWebParse.parseSeriesPage(page.html) }
end

-- Страница подборки /collection/{id} (page ≥ 2 → ?page=N).
function AuthorTodayClient:getCollectionPage(collection_id, page)
    local url = string.format("%s/collection/%s", self.WEB, tostring(collection_id))
    if page and page > 1 then url = url .. "?page=" .. tostring(page) end
    local result = self:_fetchSitePage(url)
    if not result.ok then return result end
    return { ok = true, collection = ATWebParse.parseCollectionPage(result.html) }
end

--[[
Подборки, в которые входит книга: /work/{id}/collections (страница книги,
вкладка «Подборки»). Карточки на ней — той же разметки «<div class="collection">»,
что и списки /u/{login}/collections, поэтому разбор — parseCollectionCards.
Пустая книга отвечает страницей «пока никто не добавил» — cards.collections
будет пуст, вызывающий код показывает это сообщением.
]]
function AuthorTodayClient:getWorkCollectionsPage(work_id)
    local result = self:_fetchSitePage(
        string.format("%s/work/%s/collections", self.WEB, tostring(work_id)))
    if not result.ok then return result end
    return { ok = true, cards = ATWebParse.parseCollectionCards(result.html) }
end

-- Страница пользователя: suffix — «collections», «user-collections»,
-- «following», «works», «series», «library?tab=…», «» (профиль).
function AuthorTodayClient:getUserPage(login, suffix, page)
    local url = string.format("%s/u/%s/%s", self.WEB, tostring(login),
        suffix or "")
    url = url:gsub("/+$", "")
    if page and page > 1 then
        url = url .. (url:find("?", 1, true) and "&" or "?") .. "page=" .. tostring(page)
    end
    return self:_fetchSitePage(url)
end

-- Карточки подборок автора/подписок: suffix «collections» (созданные) или
-- «user-collections» (подписки).
function AuthorTodayClient:getCollectionCards(login, suffix)
    local page = self:getUserPage(login, suffix)
    if not page.ok then return page end
    return { ok = true, cards = ATWebParse.parseCollectionCards(page.html) }
end

-- Подписки на людей /u/{login}/following (page ≥ 2 → ?page=N).
function AuthorTodayClient:getFollowingPage(login, page)
    local result = self:getUserPage(login, "following", page)
    if not result.ok then return result end
    return { ok = true, page = ATWebParse.parseFollowingPage(result.html) }
end

-- Профиль автора /u/{login}.
function AuthorTodayClient:getProfilePage(login)
    local result = self:getUserPage(login, "")
    if not result.ok then return result end
    return { ok = true, profile = ATWebParse.parseProfilePage(result.html) }
end

-- Произведения автора /u/{login}/works (page ≥ 2 → ?page=N).
function AuthorTodayClient:getAuthorWorksPage(login, page)
    local result = self:getUserPage(login, "works", page)
    if not result.ok then return result end
    return { ok = true, page = ATWebParse.parseAuthorWorksPage(result.html) }
end

--[[
Поиск по сайту: GET /search?category=works&q=<запрос> (page ≥ 2 → &page=N).
Категория «works» — полный список найденных работ со страницы поиска
(сводка /search?q= отдаёт лишь ~12 карточек без пагинации). Страница
общедоступна — работает и без входа (проверено на живом сайте 2026-12-22),
куки прикладываются штатно, если есть. Разбор — parseSearchWorksPage.
]]
--[[
Поиск, скрещённый с каталогом (патч 0014): страница /search?category=works
— пустой q отдаёт весь каталог (сотни страниц, сортировка popular),
панель «Параметры поиска» фильтрует запросом GET-параметрами. filters =
{ field=, format=, forms={"novel",…}, genres={"fantasy",…}, finished=true,
sorting="popular|recent|trending" } (слаги — из parseSearchFilters той же
страницы; жанров не более 3 — ограничение сайта). Дефолты (field=any,
format=any, sorting=popular, пустые жанры/формы, finished=false) в URL не
попадают — как «Очистить» на сайте. Живой проверкой 2026-12-26: выбор
жанра/сортировки отражается в select-панели и меняет выдачу, два жанра
принимаются, пагинация page=N с rel="next". Возврат { ok, search, filters
} — filters (ATWebParse.parseSearchFilters) — справочники панели той же
страницы (жанры и прочие select-ы), идут вместе с каждой выдачей.
]]
function AuthorTodayClient:getSiteSearchPage(query, page, filters)
    local url = string.format("%s/search?category=works", self.WEB)
    query = ATUtils.trim(query or "")
    if query ~= "" then url = url .. "&q=" .. urlEncode(query) end
    if type(filters) == "table" then
        if filters.field and filters.field ~= "any" then
            url = url .. "&field=" .. urlEncode(filters.field)
        end
        if filters.format and filters.format ~= "any" then
            url = url .. "&format=" .. urlEncode(filters.format)
        end
        for _index, form in ipairs(filters.forms or {}) do
            url = url .. "&forms=" .. urlEncode(form)
        end
        for _index, genre in ipairs(filters.genres or {}) do
            url = url .. "&genre=" .. urlEncode(genre)
        end
        for _index, tag in ipairs(filters.tags or {}) do
            url = url .. "&tags=" .. urlEncode(tag)
        end
        if filters.finished then url = url .. "&finished=true" end
        if filters.sorting and filters.sorting ~= "popular" then
            url = url .. "&sorting=" .. urlEncode(filters.sorting)
        end
    end
    if page and page > 1 then url = url .. "&page=" .. tostring(page) end
    local result = self:_fetchSitePage(url)
    if not result.ok then return result end
    return { ok = true,
        search = ATWebParse.parseSearchWorksPage(result.html),
        filters = ATWebParse.parseSearchFilters(result.html) }
end

--[[
Универсальный поиск — вкладки сущностей (патч 0060): сайт перекроил поиск,
теперь это одна страница /search?category={all|authors|posts|arts|
collections} (works — getSiteSearchPage с карточками книг) со своими
панелями «Параметры поиска». GET-параметры вкладок (живая проверка
2026-12-26, выбор отражается в select-панели и меняет выдачу):
  authors      — sex (any|female|male), sorting (popular — дефолт/recent);
  posts        — kind (all — дефолт/reviews/blogs), categories (числовые
                 id тем, несколько — select multi, отражается выбранными
                 option), tags (текстовые, как у произведений), sorting
                 (recent — дефолт!/popular);
  arts         — tags, own=true (только авторские), sorting (popular/
                 recent);
  collections  — tags, sorting (popular/recent).
Тэги — повторяющиеся параметры &tags=<текст>, значения текстовые (кириллица
принимается: tags=фэнтези отражается в панели). Дефолты в URL не попадают —
сервер сам нормализует (у arts sorting=popular снимается 302-редиректом).
Вкладка «Все» — сводка секций без панели и пагинации. Возврат
{ ok, tab } — разбор вкладки своим парсером (ATWebParse.parseSearch…Page).
]]
function AuthorTodayClient:getSiteSearchTab(category, query, page, filters)
    local url = string.format("%s/search?category=%s", self.WEB, category)
    query = ATUtils.trim(query or "")
    if query ~= "" then url = url .. "&q=" .. urlEncode(query) end
    filters = (type(filters) == "table") and filters or {}
    if category == "authors" then
        if filters.sex and filters.sex ~= "any" then
            url = url .. "&sex=" .. urlEncode(filters.sex)
        end
        if filters.sorting and filters.sorting ~= "popular" then
            url = url .. "&sorting=" .. urlEncode(filters.sorting)
        end
    elseif category == "posts" then
        if filters.kind and filters.kind ~= "all" then
            url = url .. "&kind=" .. urlEncode(filters.kind)
        end
        for _index, cat in ipairs(filters.categories or {}) do
            url = url .. "&categories=" .. urlEncode(cat)
        end
        for _index, tag in ipairs(filters.tags or {}) do
            url = url .. "&tags=" .. urlEncode(tag)
        end
        if filters.sorting and filters.sorting ~= "recent" then
            url = url .. "&sorting=" .. urlEncode(filters.sorting)
        end
    elseif category == "arts" then
        for _index, tag in ipairs(filters.tags or {}) do
            url = url .. "&tags=" .. urlEncode(tag)
        end
        if filters.own then url = url .. "&own=true" end
        if filters.sorting and filters.sorting ~= "popular" then
            url = url .. "&sorting=" .. urlEncode(filters.sorting)
        end
    elseif category == "collections" then
        for _index, tag in ipairs(filters.tags or {}) do
            url = url .. "&tags=" .. urlEncode(tag)
        end
        if filters.sorting and filters.sorting ~= "popular" then
            url = url .. "&sorting=" .. urlEncode(filters.sorting)
        end
    end
    if page and page > 1 then url = url .. "&page=" .. tostring(page) end
    local result = self:_fetchSitePage(url)
    if not result.ok then return result end
    local parsers = {
        authors = ATWebParse.parseSearchAuthorsPage,
        posts = ATWebParse.parseSearchPostsPage,
        arts = ATWebParse.parseSearchArtsPage,
        collections = ATWebParse.parseSearchCollectionsPage,
        all = ATWebParse.parseSearchAllPage,
    }
    local parse = parsers[category]
    return { ok = true, tab = parse and parse(result.html) or {} }
end

--[[
Витрина главной страницы (патч 0013): GET https://author.today/ — вкладка
«Мои предпочтения», GET /?view=all — «Все книги». Личные фильтры аккаунта
(любимые/нелюбимые жанры) сервер применяет сам — у залогиненной сессии
наборы карточек вкладок различаются (проверено живой страницей 2026-12-25);
отдельного API фильтров у сайта нет. В cookie-режиме запрос идёт с куками;
разбор — ATWebParse.parseShowcase. { ok, showcase = { tabs, groups } }.
]]
function AuthorTodayClient:getShowcasePage(view)
    local url = self.WEB .. "/"
    if view == "all" then url = url .. "?view=all" end
    local result = self:_fetchSitePage(url)
    if not result.ok then return result end
    return { ok = true, showcase = ATWebParse.parseShowcase(result.html) }
end

-- Циклы автора /u/{login}/series.
function AuthorTodayClient:getAuthorSeriesPage(login)
    local result = self:getUserPage(login, "series")
    if not result.ok then return result end
    return { ok = true, page = ATWebParse.parseAuthorSeriesPage(result.html) }
end

-- Библиотека пользователя /u/{login}/library?tab=… (разбор — parseLibraryPage).
function AuthorTodayClient:getUserLibrary(login, tab)
    local result = self:getUserPage(login, "library?tab=" .. tostring(tab or "reading"))
    if not result.ok then return result end
    return { ok = true, page = ATWebParse.parseLibraryPage(result.html) }
end

--[[
Мета-информация по списку книг одним запросом:
GET /v1/work/meta-info?ids[0]=…&ids[1]=… (документированный метод мобильного
API, модель WorkMetaInfo). Нужно окнам циклов/подборок: полка, статус,
автор, размер каждой книги — без запроса по каждой. До 100 id (как у
update-library-state — сервер ограничивает длину запроса).
]]
function AuthorTodayClient:getWorkMetaInfoBatch(ids)
    local prepared = self:ensureApiToken()
    if not prepared.ok then return prepared end
    local parts = {}
    for index, id in ipairs(ids or {}) do
        local number = tonumber(id)
        if number then parts[#parts + 1] = "ids[" .. (index - 1) .. "]=" .. tostring(number) end
    end
    if #parts == 0 then return { ok = false, error = "Нет id книг" } end
    if #parts > 100 then
        return { ok = false, error = "Не более 100 id за запрос" }
    end
    local result = self:getJSON(string.format("%s/v1/work/meta-info?%s",
        self.API, table.concat(parts, "&")), self:apiHeaders())
    if not result.ok then
        return { ok = false, error = result.error or "Не удалось получить данные книг" }
    end
    local works = {}
    for _, work in ipairs(type(result.data) == "table" and result.data or {}) do
        if type(work) == "table" and work.id ~= nil then
            works[tostring(work.id)] = work
        end
    end
    return { ok = true, works = works }
end

return AuthorTodayClient
