--[[
shim/preload.lua — заменяет KOReader-модули, которые использует
author_today.koplugin вне KOReader. Цель: плагинные Lua-файлы работают
БЕЗ ИЗМЕНЕНИЙ и внутри нативного inkview-хоста (LuaJIT), и на ПК в тестах.

Что чем заменяется:
  ssl.https        -> HTTP через host.http_request (curl в C-хосте; в тестах — мок)
  ltn12            -> минимальный ltn12; ВАЖНО: sink.table возвращает (sink, table) —
                      AuthorTodayClient так вызывает (см. _fetchBody)
  socketutil       -> константы таймаутов + set_timeout/reset_timeout;
                      значение total уходит в host.http_request
  ffi/util         -> sleep через host.sleep (nanosleep в C)
  luasettings      -> файловые настройки (формат KOReader: "return {...}")
  datastorage      -> каталог данных приложения (host.data_dir())
  libs/libkoreader-lfs -> host.fs_* (dir/attributes/mkdir/rmdir)

Порядок: app.lua первым делом вызывает require("shim.preload").install().
"host" — C-модуль хоста; в тестах пакет.loaded["host"] подменяют моком ДО install().
]]

local M = {}

local function shim_ssl_https(host)
    local https = {}

    -- текущий таймаут (меняется через shim socketutil)
    local state = require("shim.socketutil_state")

    local function flatten_headers(headers)
        local arr = {}
        if type(headers) ~= "table" then return arr end
        for k, v in pairs(headers) do
            if type(k) == "string" and v ~= nil then
                arr[#arr + 1] = k .. ": " .. tostring(v)
            end
        end
        return arr
    end

    -- Контракт LuaSec https.request(request_table):
    --   request: { url, method, headers, source (ltn12), sink (ltn12), protocol, options }
    --   возвращает: 1, status, response_headers (ключи в нижнем регистре,
    --   повторы склеены ", ") | nil, err
    function https.request(req)
        local body = nil
        if req.source then
            local chunks = {}
            while true do
                local chunk = req.source()
                if not chunk then break end
                chunks[#chunks + 1] = chunk
            end
            body = table.concat(chunks)
        end

        -- Диагностика в общий журнал: без этих строк транспортная ошибка
        -- (curl) видна на устройстве только как «Сеть недоступна или сервер
        -- не отвечает» — performRequest из плагина сообщение curl теряет
        -- (лог 2026-12-06 19:19: третий запрос подряд падал мгновенно).
        -- URL в журнал не всегда: WebDAV-сервер пользователя приватен
        -- (требование владельца 2026-12-28) — у запроса может стоять
        -- hide_url = true, тогда вместо адреса пишется пометка.
        local log_url = req.hide_url and "(адрес скрыт)" or req.url
        host.log("HTTP", req.method or "GET", log_url)

        -- Прогресс на экран загрузки (хук ставит app.lua, см. draw_loading):
        -- большая библиотека — 30+ запросов на пару минут, и без обновления
        -- статуса экран выглядит зависшим (лог 2026-12-06 19:49).
        if _G.at_http_progress then pcall(_G.at_http_progress, req.url) end

        local status, resp_headers, resp_body =
            host.http_request(req.url, req.method or "GET",
                flatten_headers(req.headers), body, state.total,
                req.hide_url and true or false)

        if not status then
            -- resp_headers здесь — сообщение об ошибке curl из host.http_request
            local detail = tostring(resp_headers or "network error")
            if req.hide_url then
                -- curl-текст содержит имя хоста («Could not resolve
                -- host: …») — вырезаем, сервер в журнал не попадает
                local host_name = tostring(req.url)
                    :match("^%a[%w+.-]*://([^/]+)")
                if host_name and host_name ~= "" then
                    detail = detail:gsub(
                        host_name:gsub("([%W])", "%%%1"), "(адрес)")
                end
            end
            host.log("HTTP FAIL:", log_url, "->", detail)
            return nil, resp_headers or "network error", nil
        end

        host.log("HTTP <-", status, "(" .. tostring(resp_body and #resp_body or 0) .. " b)")

        if req.sink and resp_body and #resp_body > 0 then
            -- отдаём тело кусками, как приходит из сети
            local pos, step = 1, 65536
            while pos <= #resp_body do
                req.sink(resp_body:sub(pos, pos + step - 1))
                pos = pos + step
            end
        end

        return 1, status, resp_headers
    end

    return https
end

-- Фабрика экспортирована для смок-теста: маска hide_url проверяется
-- на моке host без установки всех шимов разом.
M._ssl_https_factory = shim_ssl_https

function M.install()
    local host = require("host")

    -- состояние таймаутов (общее для socketutil и ssl.https)
    package.loaded["shim.socketutil_state"] = {
        block = 30, total = 120,
    }

    if not package.loaded["ssl.https"] then
        package.preload["ssl.https"] = function() return shim_ssl_https(host) end
    end

    package.preload["ltn12"] = function()
        local ltn12 = { sink = {}, source = {} }
        -- Отличие от стокового luasocket: возвращает (sink, таблицу) —
        -- AuthorTodayClient:_fetchBody рассчитывает на это.
        function ltn12.sink.table(t)
            t = t or {}
            return function(chunk)
                if chunk ~= nil then t[#t + 1] = chunk end
            end, t
        end
        function ltn12.source.string(s)
            s = tostring(s or "")
            local done = false
            return function()
                if done then return nil end
                done = true
                return s
            end
        end
        return ltn12
    end

    package.preload["socketutil"] = function()
        local state = require("shim.socketutil_state")
        return {
            -- ориентиры таймаутов (в KOReader то же семантическое место);
            -- шиму важен контракт set_timeout(block, total), а не точные числа
            DEFAULT_BLOCK_TIMEOUT = 30,
            DEFAULT_TOTAL_TIMEOUT = 120,
            FILE_BLOCK_TIMEOUT = 60,
            FILE_TOTAL_TIMEOUT = 600,
            set_timeout = function(_, block, total)
                state.block = tonumber(block) or state.block
                state.total = tonumber(total) or state.total
            end,
            reset_timeout = function(_)
                state.block, state.total = 30, 120
            end,
        }
    end

    package.preload["ffi/util"] = function()
        -- template: как KOReader ffi/util.template — %1..%9 по порядку
        -- аргументов, %% литерально. Нужен main.lua (local T = FFIUtil.template);
        -- тот же алгоритм продублирован в koshim/gettext.lua.
        local function template(text, ...)
            local args = { ... }
            return (tostring(text or ""):gsub("%%([%d%%])", function(spec)
                if spec == "%" then return "%" end
                local v = args[tonumber(spec)]
                if v == nil then return "" end
                return tostring(v)
            end))
        end
        return {
            sleep = function(s) host.sleep(tonumber(s) or 0) end,
            template = template,
        }
    end

    package.preload["luasettings"] = function()
        local LuaSettings = {}

        -- сериализация в Lua-литерал (совместимо с форматом KOReader
        -- "return {...}": KOReader-файл читается нашим loadfile, наш файл —
        -- KOReader-овым dofile)
        local function dump_value(v, depth)
            depth = depth or 0
            if depth > 12 then return "nil" end
            local t = type(v)
            if t == "string" then return string.format("%q", v) end
            if t == "number" then return tostring(v) end
            if t == "boolean" then return v and "true" or "false" end
            if t == "table" then
                local parts = {}
                for k, val in pairs(v) do
                    local key
                    if type(k) == "string" then
                        key = "[" .. string.format("%q", k) .. "]"
                    elseif type(k) == "number" then
                        key = "[" .. tostring(k) .. "]"
                    else
                        key = nil -- нечисловые нестроковые ключи не поддерживаем
                    end
                    if key then
                        parts[#parts + 1] = key .. " = " .. dump_value(val, depth + 1)
                    end
                end
                return "{" .. table.concat(parts, ", ") .. "}"
            end
            return "nil"
        end

        function LuaSettings:open(path)
            local o = { path = path, data = {} }
            local file = io.open(path, "r")
            if file then
                file:close()
                local ok, saved = pcall(dofile, path)
                if ok and type(saved) == "table" then o.data = saved end
            end
            function o:readSetting(key) return self.data[key] end
            function o:saveSetting(key, value)
                if value == nil then self.data[key] = nil else self.data[key] = value end
            end
            function o:delSetting(key) self.data[key] = nil end
            function o:flush()
                local file = io.open(self.path, "w")
                if file then
                    file:write("return " .. dump_value(self.data))
                    file:close()
                end
            end
            return o
        end
        return LuaSettings
    end

    package.preload["datastorage"] = function()
        local host = require("host")
        local data_dir = host.data_dir()
        -- каталоги создаём рекурсивно по уровням (mkdir(2) — один уровень)
        local function mkdirs(path)
            local acc = ""
            for seg in path:gmatch("[^/]+") do
                acc = acc .. "/" .. seg
                host.fs_mkdir(acc)
            end
        end
        mkdirs(data_dir .. "/settings")
        return {
            getDataDir = function() return data_dir end,
            getSettingsDir = function() return data_dir .. "/settings" end,
            getHistoryDir = function() return data_dir .. "/history" end,
        }
    end

    package.preload["libs/libkoreader-lfs"] = function()
        local host = require("host")
        local lfs = {}
        function lfs.attributes(path, kind)
            if kind == "mode" then return host.fs_mode(path) end
            if kind == "modification" then return host.fs_mtime(path) end
            return nil
        end
        function lfs.dir(path)
            local entries = host.fs_list(path)
            local index = 0
            return function()
                index = index + 1
                return entries[index]
            end
        end
        function lfs.mkdir(path) host.fs_mkdir(path) return true end
        function lfs.rmdir(path) host.fs_rmdir(path) return true end
        return lfs
    end
end

return M
