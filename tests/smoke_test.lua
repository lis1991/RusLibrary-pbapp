--[[
smoke_test.lua — дымовой тест автономного приложения БЕЗ C-хоста и без сети.

Проверяет на ПК (LuaJIT) то, что на устройстве делает связка
host (C) + shim/preload.lua + модули плагина:
  1. шимы ltn12/socketutil/ffi-util/luasettings/datastorage/lfs на месте;
  2. ssl.https-шим держит контракт LuaSec: (1, status, headers) | (nil, err);
  3. AuthorTodayClient:performRequest — сохранение cookie из set-cookie,
     ручная обработка 301/302 (location), Content-Length в POST;
  4. Storage: настройки пишутся и читаются из файла (формат "return {...}");
  5. импорт cookie-jar (Netscape) + веб-библиотека по фикстурам плагина;
  6. скачивание главы: JSON + reader-secret + расшифровка == эталону;
  7. сборка FB2 и fileName;
  8. app.lua грузится и отрабатывает EVT_INIT/EVT_SHOW на мок-хосте;
  9. pb_progress — мост прогресса к базе PocketBook (explorer-3.db):
     арбитраж «самый свежий», без эха, INSERT/UPDATE, cpage=0, выключатель.
  10. koshim/refresh — полная перерисовка каждый 20-й экран,
      после полного обнова счётчик с нуля, request_full при EVT_SHOW.

Запуск: luajit tests/smoke_test.lua
]]

local script_dir = arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
local root = script_dir .. "/.."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/framework/?.lua;" .. root .. "/lua/framework/shim/?.lua;" .. root .. "/lua/framework/koshim/?.lua;" .. root .. "/lua/modules/author_today/?.lua;" .. root .. "/lua/modules/yandex_books/?.lua;" .. root .. "/lua/modules/litres/?.lua;" .. root .. "/lua/modules/wb_books/?.lua;" .. package.path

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

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

------------------------------------------------------------------------
-- Мок C-хоста "host" (на устройстве его место занимает host/main.c)
------------------------------------------------------------------------

-- Каталог уникален не только по секунде: два одновременных запуска
-- (мутационный прогон в два шарда, соседний прогон на той же машине)
-- с одинаковым os.time() иначе стирают файлы друг друга — тесты «флакают»
-- (mkstemp-имя уникально; сам файл-метку удаляем; do…end — лимит 200
-- локальных в main-чанке)
local TMP
do
    local marker = os.tmpname()
    os.remove(marker)
    TMP = (os.getenv("TMPDIR") or "/tmp") .. "/at_sync_smoke_" .. tostring(os.time())
        .. "_" .. marker:match("[^/]+$")
end
os.execute("mkdir -p '" .. TMP .. "' 2>/dev/null")

local shell_lines = function(cmd)
    local marker = os.tmpname()
    os.execute(cmd .. " > '" .. marker .. "' 2>/dev/null")
    local lines = {}
    local f = io.open(marker, "r")
    if f then
        for line in f:lines() do lines[#lines + 1] = line end
        f:close()
    end
    os.remove(marker)
    return lines
end

local requests_seen = {} -- журнал запросов: { url, method, headers, body }

-- фикстуры вендорены из репозитория плагина (tests/fixtures)
local function plug(name) return readFile(root .. "/tests/fixtures/" .. name) end

local enc_fixture = plug("chapter_encrypted.json")
local READER_SECRET = "7c6901af934b3d2a6bf48e33b11d5e31"

-- общий ящик тестов v1 API глав (локалы главного чанка на лимите 200):
-- text_mode — режим мока /v1/work/{id}/chapter/{id}/text: off (API
-- недоступен — проверяем веб-фолбэк) | ok (шифротекст с key, расшифровка
-- == эталону) | locked (отказ по правам) | junk (нечитаемая шифровка,
-- как живой сервер 2026-12-22 — фолбэк обязан спасать);
-- many_url — последний URL many-texts (формат ids[i])
local v1 = { text_mode = "off", many_url = nil }

local mock_routes = {
    { pattern = "merchant/pay%-setting",
      response = function()
          return 200, {},
              '{"status":"Success","data":{"balance":150.5,"saveCard":true,' ..
              '"payMethods":[{"id":"Balance","isEnabled":true},' ..
              '{"id":"CreditCard","isEnabled":true},{"id":"Unitpay","isEnabled":false}]}}'
      end },
    { pattern = "merchant/saved%-cards",
      response = function()
          return 200, {},
              '{"status":"Success","data":[{"id":42,"cardType":"Visa",' ..
              '"first6":"411111","last4":"1234","expiryMonth":7,"expiryYear":2027}]}'
      end },
    { pattern = "merchant/create%-order",
      response = function(url, method, headers)
          -- шим передаёт заголовки строками "Key: value" — ищем Bearer перебором
          local has_bearer = false
          for _, h in pairs(headers or {}) do
              if tostring(h):find("Bearer ", 1, true) ~= nil then has_bearer = true end
          end
          requests_seen[#requests_seen + 1] = {
              url = url, method = method, has_bearer = has_bearer,
          }
          return 200, {}, '{"status":"Success","data":{"orderId":501}}'
      end },
    { pattern = "^.+//author%.today/$",
      response = function()
          return 200, { ["set-cookie"] = "LoginCookie=smoke_cookie_value; Path=/; HttpOnly" },
              plug("homepage_logged_in.html")
      end },
    { pattern = "redirect%-test",
      response = function(url, method, headers)
          return 302, { location = "https://author.today/final" }, ""
      end },
    { pattern = "^.+//author%.today/final$",
      response = function()
          return 200, { ["content-type"] = "application/json" }, '{"isSuccessful":true}'
      end },
    { pattern = "^.+//author%.today/u/testuser/library%?.*tab=",
      response = function(url)
          -- фикстура содержит rel="next": на второй странице мок ссылку
          -- убирает, чтобы пагинация клиента завершилась
          local html = plug("library_page.html")
          if url:find("page=", 1, true) then
              html = html:gsub('rel="next"', "")
          end
          return 200, { ["content-type"] = "text/html" }, html
      end },
    { pattern = "^.+//author%.today/reader/%d+/chapter%?id=",
      response = function()
          return 200,
              { ["content-type"] = "application/json", ["reader-secret"] = READER_SECRET },
              enc_fixture
      end },
    -- v1 API главы: шифротекст с key (как у живого сервера 2026-12-22) /
    -- отказ по правам / недоступность. «ok» отдаёт РЕАЛЬНЫЙ шифротекст из
    -- фикстуры — расшифровка key+userId обязана дать эталон
    { pattern = "api%.author%.today/v1/work/%d+/chapter/%d+/text",
      response = function()
          if v1.text_mode == "locked" then
              return 403, { ["content-type"] = "application/json" },
                  '{"code":"PurchaseRequired","message":"купите главу"}'
          elseif v1.text_mode == "ok" then
              local enc = enc_fixture:match('"text"%s*:%s*("(.-)")') or '""'
              return 200, { ["content-type"] = "application/json" },
                  '{"id":22,"title":"API глава","isDraft":false,"text":' .. enc
                  .. ',"key":"' .. READER_SECRET .. '"}'
          elseif v1.text_mode == "junk" then
              -- как живой сервер: base64-подобная шифровка, не расшифровываемая
              -- веб-схемой; строгая проверка обязана отсечь мусор
              local junk = string.rep("cW85p+nUnfFiBEcYzstOoxl7GCMXT3eoKpwLOc9YNAHkOOXA", 60)
              return 200, { ["content-type"] = "application/json" },
                  '{"id":22,"title":"API глава","isDraft":false,"text":"' .. junk
                  .. '","key":"' .. READER_SECRET .. '"}'
          end
          return 500, {}, "mock: api недоступен"
      end },
    { pattern = "api%.author%.today/v1/work/%d+/chapter/many%-texts",
      response = function(url)
          v1.many_url = url
          local enc = enc_fixture:match('"text"%s*:%s*("(.-)")') or '""'
          return 200, { ["content-type"] = "application/json" }, '[' ..
              '{"id":22,"title":"гл 22","text":' .. enc ..
              ',"key":"' .. READER_SECRET .. '","isSuccessful":true},' ..
              '{"id":23,"title":"гл 23","isSuccessful":false,' ..
              '"code":"PurchaseRequired","message":"нужно купить"}]'
      end },
    { pattern = "api%.author%.today/v1/work/%d+/content",
      response = function()
          return 200, { ["content-type"] = "application/json" },
              '[{"id":22,"workId":123,"title":"гл 22","sortOrder":1,' ..
              '"textLength":100,"isAvailable":true}]'
      end },
    -- поиск/каталог (патч 0014): страница 1 — фикстура списка + панель
    -- «Параметры поиска» (парсер списка игнорирует панель, парсер
    -- фильтров — список); страница 2 — без rel=next (пагинация сайта
    -- закончилась); запросы уходят в requests_seen — по ним проверяется
    -- %-кодирование кириллицы/пробела в q= и параметры фильтров
    { pattern = "author%.today/search%?category=works",
      response = function(url)
          requests_seen[#requests_seen + 1] = { url = url, method = "GET" }
          local html = plug("search_works_page.html")
              .. plug("search_filters_panel.html")
          if url:find("&page=", 1, true) then
              html = html:gsub(' rel="next"', "")
          end
          return 200, { ["content-type"] = "text/html" }, html
      end },
    -- вкладки универсального поиска (патч 0060): у каждой вкладки своя
    -- фикстура (список + панель «Параметры поиска» + пагинация); «Все» —
    -- сводка секций без панели и пагинации; страница 2 вкладки — без
    -- rel="next" (пагинация закончилась)
    { pattern = "author%.today/search%?category=authors",
      response = function(url)
          requests_seen[#requests_seen + 1] = { url = url, method = "GET" }
          local html = plug("search_authors_page.html")
          if url:find("&page=", 1, true) then
              html = html:gsub(' rel="next"', "")
          end
          return 200, { ["content-type"] = "text/html" }, html
      end },
    { pattern = "author%.today/search%?category=posts",
      response = function(url)
          requests_seen[#requests_seen + 1] = { url = url, method = "GET" }
          local html = plug("search_posts_page.html")
          if url:find("&page=", 1, true) then
              html = html:gsub(' rel="next"', "")
          end
          return 200, { ["content-type"] = "text/html" }, html
      end },
    { pattern = "author%.today/search%?category=arts",
      response = function(url)
          requests_seen[#requests_seen + 1] = { url = url, method = "GET" }
          local html = plug("search_arts_page.html")
          if url:find("&page=", 1, true) then
              html = html:gsub(' rel="next"', "")
          end
          return 200, { ["content-type"] = "text/html" }, html
      end },
    { pattern = "author%.today/search%?category=collections",
      response = function(url)
          requests_seen[#requests_seen + 1] = { url = url, method = "GET" }
          local html = plug("search_collections_page.html")
          if url:find("&page=", 1, true) then
              html = html:gsub(' rel="next"', "")
          end
          return 200, { ["content-type"] = "text/html" }, html
      end },
    { pattern = "author%.today/search%?category=all",
      response = function(url)
          requests_seen[#requests_seen + 1] = { url = url, method = "GET" }
          return 200, { ["content-type"] = "text/html" },
              plug("search_all_page.html")
      end },
    -- витрина главной (патч 0013): "/" — «Мои предпочтения», "/?view=all" —
    -- «Все книги»; маркер URL пишется в журнал, чтобы тест смены вкладки
    -- проверил адрес запроса
    { pattern = "author%.today/%?view%=all",
      response = function(url)
          requests_seen[#requests_seen + 1] = { url = url, method = "GET" }
          return 200, { ["content-type"] = "text/html" },
              plug("showcase_homepage.html")
      end },
    { pattern = "author%.today/$",
      response = function(url)
          requests_seen[#requests_seen + 1] = { url = url, method = "GET" }
          return 200, { ["content-type"] = "text/html" },
              plug("showcase_homepage.html")
      end },
}

local mock_state = { font = nil,       -- шрифт и т.п.
    -- журналы отрисовки (скетч-тесты карточек): строки draw_text и
    -- прямоугольники fill_area; поля mock_state — НЕ новые локалы чанка
    -- (лимит LuaJIT — 200 на главный чанк)
    draw_text_log = {}, fill_log = {} }
local update_log = {}             -- журнал host.update(mode): "full" | "partial"
local timer_armed = {}            -- журнал host.set_timer(ms): таймеры прошивки

-- объявлен ЗАРАНЕЕ: set_font_file ниже ссылается на mock_host.fs_mode из
-- замыкания, а внутри собственного конструктора таблицы local ещё не в scope
local mock_host
mock_host = {
    -- сеть
    http_request = function(url, method, headers, body, timeout)
        requests_seen[#requests_seen + 1] = { url = url, method = method, headers = headers, body = body }
        for _, route in ipairs(mock_routes) do
            if url:match(route.pattern) then
                local status, resp_headers, resp_body = route.response(url, method, headers, body)
                return status, resp_headers, resp_body
            end
        end
        print("  [mock] НЕТ МАРШРУТА: " .. url)
        return nil, "mock: нет маршрута"
    end,
    net_connect = function() return 0 end,
    net_disconnect = function() return 0 end,
    net_status = function() return 0 end,
    sleep = function() end,
    time = function() return os.time() end,
    -- одноразовый таймер прошивки (SetHardTimer в main.c): тик приходит в
    -- app.on_timer; тесты двигают дедлайны вручную (UIM._timers[].at)
    set_timer = function(ms)
        timer_armed[#timer_armed + 1] = ms
        return true
    end,
    quit = function() end,
    data_dir = function() return TMP end,
    exec_dir = function() return root end,
    log = function(...) print("  [host.log]", ...) end,
    -- экран: вызовы не падают; update(mode) пишет в журнал update_log
    screen_width = function() return 600 end,
    screen_height = function() return 800 end,
    clear_screen = function() end,
    fill_area = function(x, y, w, h)
        mock_state.fill_log[#mock_state.fill_log + 1] = { x = x, y = y, w = w, h = h }
    end,
    invert_area = function() end,
    set_font = function(name, size) mock_state.font = { name = name, size = size } end,
    -- эмуляция host.set_font_file (main.c): шрифт «открывается», только если
    -- файл существует — exec_dir в тесте указывает на корень репо, где в lua/
    -- лежат настоящие FreeSans.ttf и UnifontExMono.ttf
    set_font_file = function(name, size)
        if mock_host.fs_mode(name) == "file" then
            mock_state.font = { name = name, size = size }
            return true
        end
        return false
    end,
    font_height = function() return 24 end,
    draw_text = function(x, y, w, h, text)
        mock_state.draw_text_log[#mock_state.draw_text_log + 1] = tostring(text)
        -- координаты отдельно (п.6-11 ТЗ 2026-12-20: геометрия тулбара,
        -- слоты нижней строки карточки, поджатие автора под название)
        mock_state.draw_text_pos = mock_state.draw_text_pos or {}
        mock_state.draw_text_pos[#mock_state.draw_text_pos + 1] =
            { x = x, y = y, w = w, h = h, text = tostring(text) }
    end,
    text_height = function() return 24 end,
    -- «текущая мера шрифта» для est_title_lines (koshim/menu.lua): 14 px
    -- на UTF-8-СИМВОЛ (StringWidth меряет глифы, не байты — кириллица
    -- не должна стоить вдвое дороже латиницы) — как у FreeSansFull при
    -- font_height 24
    text_width = function(s)
        s = tostring(s)
        local _, cont = s:gsub("[\128-\191]", "")
        return (#s - cont) * 14
    end,
    update = function(mode) update_log[#update_log + 1] = mode or "full" end,
    update_done = function() end,
    hourglass = function() end,
    -- файлы через shell (как в run_tests.lua плагина)
    fs_list = function(dir) return shell_lines("ls -1A '" .. dir .. "'") end,
    fs_mode = function(p)
        local t = shell_lines("if [ -d '" .. p .. "' ]; then echo directory; elif [ -f '" .. p .. "' ]; then echo file; fi")
        return t[1] ~= "" and t[1] or nil
    end,
    fs_mtime = function(p)
        local t = shell_lines("stat -c %Y '" .. p .. "' 2>/dev/null")
        return t[1] ~= "" and tonumber(t[1]) or nil
    end,
    fs_size = function(p)
        local t = shell_lines("stat -c %s '" .. p .. "' 2>/dev/null")
        return t[1] ~= "" and tonumber(t[1]) or nil
    end,
    fs_mkdir = function(p) os.execute("mkdir '" .. p .. "' 2>/dev/null") end,
    fs_rmdir = function(p) os.execute("rmdir '" .. p .. "' 2>/dev/null") end,
    fs_remove = function(p) os.remove(p) end,

    -- ----------------------------------------------------------------
    -- Фейковая база explorer-3.db (системная библиотека PocketBook):
    -- folders/files/books_settings + профиль. Диспетчеризация по префиксу
    -- SQL из pb_progress.lua (тот же контракт, что у host/pbdb.c).
    -- ----------------------------------------------------------------
    current_profile = function() return "Basic" end,
}

local pb_db = {
    folders = {},                 -- [путь] = folder_id
    files = {},                   -- [folder_id .. "|" .. filename] = book_id
    profiles = { Basic = 1 },
    books = {},                   -- [book_id .. "|" .. profileid] = { cpage, npage, completed, opentime }
    books_impl = {},              -- [book_id] = { title, author, size, creationtime }
    sat = { booktogenre = {}, books_fast_hashes = {} }, -- спутники bookid
    no_tables = {},               -- [имя] = true — «таблицы нет» (старая прошивка)
    next_id = 5000,
    last_rowid = 0,
}

local function pb_key(bookid, pid)
    return tostring(bookid) .. "|" .. tostring(pid)
end

mock_host.db_open = function(path, busy)
    if path ~= "/mnt/ext1/system/explorer-3/explorer-3.db" then
        return nil, "mock: нет такой базы"
    end
    return { fake = true, busy = busy }
end
mock_host.db_close = function() end
mock_host.db_query = function(_, sql, ...)
    local params = { ... }
    if sql:find("SELECT f.book_id", 1, true) then
        local fid = pb_db.folders[params[1]]
        local id = fid and pb_db.files[fid .. "|" .. params[2]]
        return id and { { id } } or {}
    elseif sql:find("SELECT id FROM profiles", 1, true) then
        local id = pb_db.profiles[params[1]]
        return id and { { id } } or {}
    elseif sql:find("SELECT cpage", 1, true) then
        local row = pb_db.books[pb_key(params[1], params[2])]
        return row and { { row.cpage, row.npage, row.completed, row.opentime } } or {}
    elseif sql:find("SELECT npage", 1, true) then
        local row = pb_db.books[pb_key(params[1], params[2])]
        return row and { { row.npage } } or {}
    elseif sql:find("SELECT id FROM storages", 1, true) then
        return { { 1 } } -- InternalStorage (type=1), как в реальной базе
    elseif sql:find("SELECT id FROM folders", 1, true) then
        local fid = pb_db.folders[params[2]] -- (storageid, name)
        return fid and { { fid } } or {}
    elseif sql:find("SELECT last_insert_rowid", 1, true) then
        return { { pb_db.last_rowid } }
    elseif sql:find("SELECT name FROM sqlite_master", 1, true) then
        if pb_db.no_tables[params[1]] then return {} end
        return { { params[1] } }
    elseif sql:find("SELECT f.id, f.book_id, f.folder_id", 1, true) then
        -- чистка (forgetBook): (file_id, book_id, folder_id); file_id = book_id
        local fid = pb_db.folders[params[1]]
        local bookid = fid and pb_db.files[fid .. "|" .. params[2]]
        return bookid and { { bookid, bookid, fid } } or {}
    elseif sql:find("SELECT COUNT(*) FROM files", 1, true) then
        local n, prefix = 0, tostring(params[1]) .. "|"
        for key in pairs(pb_db.files) do
            if key:sub(1, #prefix) == prefix then n = n + 1 end
        end
        return { { n } }
    end
    return {}
end
mock_host.db_exec = function(_, sql, ...)
    local params = { ... }
    -- подготовленные отказы (тесты пути отказа): [подстрока SQL] = текст ошибки
    for pat, msg in pairs(pb_db.fail or {}) do
        if sql:find(pat, 1, true) then
            -- отказ COMMIT в SQLite тоже оставляет транзакцию открытой;
            -- вызывающий код обязан сделать ROLLBACK (проверяется тестом)
            return nil, msg
        end
    end
    -- транзакционность, как у SQLite: BEGIN делает снимок таблиц, ROLLBACK
    -- восстанавливает его (иначе тесты пути отказа видели бы строки, которых
    -- в настоящей базе после отката нет)
    if sql == "BEGIN IMMEDIATE" then
        pb_db.in_tx = true
        pb_db.snapshot = {}
        for _, name in ipairs({ "folders", "files", "books", "books_impl" }) do
            local copy = {}
            for k, v in pairs(pb_db[name]) do copy[k] = (type(v) == "table") and {} or v end
            if type(pb_db[name]) == "table" then
                for k, v in pairs(pb_db[name]) do
                    if type(v) == "table" then for k2, v2 in pairs(v) do copy[k][k2] = v2 end end
                end
            end
            pb_db.snapshot[name] = copy
        end
        pb_db.snapshot.next_id, pb_db.snapshot.last_rowid = pb_db.next_id, pb_db.last_rowid
    elseif sql == "COMMIT" then
        pb_db.in_tx = false
        pb_db.snapshot = nil
    elseif sql == "ROLLBACK" then
        pb_db.in_tx = false
        if pb_db.snapshot then
            for name, copy in pairs(pb_db.snapshot) do
                if type(pb_db[name]) == "table" then
                    for k in pairs(pb_db[name]) do pb_db[name][k] = nil end
                    for k, v in pairs(copy) do pb_db[name][k] = v end
                else
                    pb_db[name] = copy
                end
            end
        end
        pb_db.snapshot = nil
    end
    if sql:find("UPDATE books_settings", 1, true) then
        -- два варианта записи: cpage/completed/opentime (доля сервера или
        -- устройства) и cpage/npage/completed/opentime (пересчёт с оценкой
        -- пагинации нового файла). Диспетчер — по тексту SQL: порядок
        -- параметров до WHERE разный.
        local row, cpage, npage, completed, opentime
        if sql:find("npage = ?", 1, true) then
            row = pb_db.books[pb_key(params[5], params[6])]
            cpage, npage, completed, opentime = params[1], params[2], params[3], params[4]
        else
            row = pb_db.books[pb_key(params[4], params[5])]
            cpage, completed, opentime = params[1], params[2], params[3]
        end
        if not row then return 0 end
        row.cpage, row.completed, row.opentime = cpage, completed, opentime
        if npage then row.npage = npage end
        return 1
    elseif sql:find("INSERT INTO books_settings", 1, true) then
        pb_db.books[pb_key(params[1], params[2])] = {
            cpage = params[3], npage = params[4],
            completed = params[5], opentime = params[6],
        }
        return 1
    elseif sql:find("INSERT INTO folders", 1, true) then
        pb_db.next_id = pb_db.next_id + 1
        pb_db.last_rowid = pb_db.next_id
        pb_db.folders[params[2]] = pb_db.next_id
        return 1
    elseif sql:find("INSERT INTO books_impl", 1, true) then
        pb_db.next_id = pb_db.next_id + 1
        pb_db.last_rowid = pb_db.next_id
        pb_db.books_impl[pb_db.next_id] = {
            title = params[1], author = params[3],
            size = params[7], creationtime = params[8],
        }
        return 1
    elseif sql:find("INSERT INTO files", 1, true) then
        pb_db.files[tostring(params[2]) .. "|" .. params[4]] = params[3]
        pb_db.last_files_insert = params           -- fast_hash/ext — см. «pb B»
        return 1
    elseif sql:find("DELETE FROM books_settings", 1, true) then
        local prefix = tostring(params[1]) .. "|"
        for key in pairs(pb_db.books) do
            if key:sub(1, #prefix) == prefix then pb_db.books[key] = nil end
        end
        return 1
    elseif sql:find("DELETE FROM", 1, true) then
        -- спутники bookid (booktogenre, books_fast_hashes…), files/books_impl/folders
        local tbl = sql:match("^DELETE FROM ([%w_]+) WHERE")
        -- как SQLite: DELETE по отсутствующей таблице — ошибка, а не 0 строк
        if pb_db.no_tables[tbl] then
            return nil, "sqlite error: no such table: " .. tbl
        end
        local list = pb_db.sat[tbl]
        if list then list[params[1]] = nil; return 1 end
        if tbl == "files" then
            for key, bookid in pairs(pb_db.files) do
                if bookid == params[1] then pb_db.files[key] = nil end
            end
            return 1
        elseif tbl == "books_impl" then
            pb_db.books_impl[params[1]] = nil
            return 1
        elseif tbl == "folders" then
            for path, id in pairs(pb_db.folders) do
                if id == params[1] then pb_db.folders[path] = nil end
            end
            return 1
        end
        return 0
    end
    return 0 -- BEGIN IMMEDIATE / COMMIT / ROLLBACK и прочее
end

-- системная база «существует» только в моке
local real_fs_mode = mock_host.fs_mode
mock_host.fs_mode = function(p)
    if p == "/mnt/ext1/system/explorer-3/explorer-3.db" then return "file" end
    return real_fs_mode(p)
end

-- ----------------------------------------------------------------
-- Зашифрованное хранилище кук (cookievault, 0016): тот же контракт
-- host.db_*, своя in-memory таблица. Диспетчер — по тексту SQL, как у
-- books_settings выше: запросы cookievault фиксированы. do…end — лимит
-- LuaJIT: 200 локалов main-чанка.
-- ----------------------------------------------------------------
do
local vault_rows = {} -- [service|name|domain] = { service,name,domain,path,expiry,secure,iv,value,updated }
local real_db_open = mock_host.db_open
mock_host.db_open = function(path, busy)
    if tostring(path):find("cookies_vault%.db") then
        return { vault = true, busy = busy }
    end
    return real_db_open(path, busy)
end
local real_db_exec = mock_host.db_exec
mock_host.db_exec = function(h, sql, ...)
    local params = { ... }
    if sql:find("INSERT OR REPLACE INTO cookies", 1, true) then
        vault_rows[table.concat({ params[1], params[2], params[3] }, "|")] = params
        return 1
    elseif sql:find("DELETE FROM cookies", 1, true) then
        local n = 0
        for k, row in pairs(vault_rows) do
            if row[1] == params[1] then vault_rows[k] = nil; n = n + 1 end
        end
        return n
    elseif sql:find("CREATE TABLE", 1, true) then
        return 0
    end
    return real_db_exec(h, sql, ...)
end
local real_db_query = mock_host.db_query
mock_host.db_query = function(h, sql, ...)
    local params = { ... }
    if sql:find("FROM cookies WHERE service", 1, true) then
        local out = {}
        for _, row in pairs(vault_rows) do
            if row[1] == params[1] then
                out[#out + 1] = { row[2], row[3], row[4], row[5],
                    row[6], row[7], row[8], row[9] }
            end
        end
        -- как настоящий ORDER BY domain, name в cookievault.export_jar:
        -- одна и та же кук может лежать в двух доменах (файловый импорт
        -- «.author.today», jar-обновление «https://author.today») — при
        -- слиянии в vault_jar_load побеждает последняя строка
        table.sort(out, function(a, b)
            if tostring(a[2]) ~= tostring(b[2]) then
                return tostring(a[2]) < tostring(b[2])
            end
            return tostring(a[1]) < tostring(b[1])
        end)
        return out
    elseif sql:find("GROUP BY service", 1, true) then
        local agg, order = {}, {}
        for _, row in pairs(vault_rows) do
            local s = row[1]
            if agg[s] then
                agg[s][1] = agg[s][1] + 1
                agg[s][2] = math.max(agg[s][2], row[9])
            else
                agg[s] = { 1, row[9] }
                order[#order + 1] = s
            end
        end
        table.sort(order)
        local out = {}
        for _, s in ipairs(order) do
            out[#out + 1] = { s, agg[s][1], agg[s][2] }
        end
        return out
    end
    return real_db_query(h, sql, ...)
end
end -- do (vault-мок, лимит локалов)

-- маршруты POST-эндпоинтов прогресса/полки — чтобы клиент дошёл до записи
-- запроса в requests_seen без ретраев
mock_routes[#mock_routes + 1] = {
    pattern = "v1/reader/update%-progress$", -- API на api.author.today
    response = function() return 200, { ["content-type"] = "application/json" },
        '{"isSuccessful":true}' end,
}
mock_routes[#mock_routes + 1] = {
    pattern = "v1/account/update%-library%-state$",
    response = function() return 200, { ["content-type"] = "application/json" },
        '{"isSuccessful":true}' end,
}

package.loaded["host"] = mock_host -- дальше require("host") отдаёт мок

------------------------------------------------------------------------
-- 1. Шимы
------------------------------------------------------------------------

print("-- шимы")

local preload = require("shim.preload")
preload.install()

local ltn12 = require("ltn12")
local sink, sink_table = ltn12.sink.table({})
sink("abc")
check("ltn12.sink.table возвращает (sink, table) — контракт _fetchBody",
    type(sink) == "function" and sink_table[1] == "abc")

local socketutil = require("socketutil")
check("socketutil: константы таймаутов есть",
    type(socketutil.DEFAULT_TOTAL_TIMEOUT) == "number" and type(socketutil.FILE_TOTAL_TIMEOUT) == "number")

local ffiutil_ok, ffiutil = pcall(require, "ffi/util")
check("ffi/util: sleep на месте", ffiutil_ok and type(ffiutil.sleep) == "function")

local LuaSettings = require("luasettings")
local spath = TMP .. "/settings_check.lua"
local s = LuaSettings:open(spath)
s:saveSetting("works", { ["1"] = { id = 1, title = "тест \"кв\" \n переносы" } })
s:saveSetting("download_folder", TMP .. "/books")
s:flush()
local s2 = LuaSettings:open(spath)
check("luasettings: файловая персистентность + экранирование строк",
    s2:readSetting("works") and s2:readSetting("works")["1"].title == "тест \"кв\" \n переносы")

local datastorage = require("datastorage")
check("datastorage: каталоги созданы", mock_host.fs_mode(TMP .. "/settings") == "directory")

local lfs = require("libs/libkoreader-lfs")
check("lfs-шим: dir/attributes(mode) работают",
    type(lfs.dir(TMP)) == "function" and lfs.attributes(TMP, "mode") == "directory")

------------------------------------------------------------------------
-- 2. ssl.https-шим: контракт LuaSec
------------------------------------------------------------------------

print("-- ssl.https")

local https = require("ssl.https")
local resp, status, hdrs = https.request({ url = "https://author.today/", method = "GET" })
check("https.request: вернул (1, status, headers)", resp == 1 and status == 200 and type(hdrs) == "table")
check("https.request: set-cookie доходит как строка (склейка LuaSec)",
    type(hdrs and hdrs["set-cookie"]) == "string")

------------------------------------------------------------------------
-- 3. Клиент: cookies, редиректы
------------------------------------------------------------------------

print("-- AuthorTodayClient")

local Client = require("AuthorTodayClient")
local result = Client:performRequest({ url = "https://author.today/" })
check("performRequest: ok=true, status=200", result.ok == true and result.status == 200)
local jar = Client:_loadCookies()["https://author.today"] or {}
check("performRequest: cookie из set-cookie сохранена в jar",
    jar.LoginCookie == "smoke_cookie_value", tostring(jar.LoginCookie))

local rr = Client:performRequest({ url = "https://author.today/redirect-test" })
check("performRequest: 302 отрабатан вручную до 200", rr.ok == true and rr.status == 200)
check("performRequest: location использован", #requests_seen >= 2 and
    requests_seen[#requests_seen].url == "https://author.today/final")

------------------------------------------------------------------------
-- 4. Storage: путь настроек, запись/чтение
------------------------------------------------------------------------

print("-- Storage")

local Storage = require("AuthorTodayStorage")
Storage:write("smoke_key", { a = 1, b = "two" })
check("Storage: значение прочитано", Storage:read("smoke_key").b == "two")
check("Storage: файл настроек лежит в data_dir/settings",
    mock_host.fs_mode(TMP .. "/settings/author_today.lua") == "file")
check("Storage: getDownloadFolder по умолчанию = data_dir/author.today",
    Storage:getDownloadFolder() == TMP .. "/author.today", Storage:getDownloadFolder())

------------------------------------------------------------------------
-- 5. Cookie-jar импорт + веб-библиотека
------------------------------------------------------------------------

print("-- cookies + библиотека")

local import = Client:importCookieJar(plug("cookie_jar_netscape.txt"))
check("importCookieJar: ok, LoginCookie импортирован", import.ok == true and import.count == 5,
    tostring(import.count))

-- разбор главной: logoffForm в разметке есть У АНОНИМА (живая разметка
-- 2026-12-21), вход определяется ссылкой /u/{login}/library, а не строкой logoff.
-- Внутри do…end — новые локалы не расходуют лимит главного чанка (200)
do
local ATWebParse5 = require("ATWebParse")
local anon_login, anon_logged = ATWebParse5.parseHomepageLogin(plug("homepage_anonymous.html"))
check("parseHomepageLogin: аноним (logoffForm + регистрация) — не вошёл",
    anon_login == nil and anon_logged == false,
    tostring(anon_login) .. "/" .. tostring(anon_logged))
local cyr_login, cyr_logged =
    ATWebParse5.parseHomepageLogin('<a href="/u/ПапаКириллица/library">Моя библиотека</a>'
        .. '<form action="/account/logoff" method="post" id="logoffForm" class="hidden">')
check("parseHomepageLogin: кириллица в логине берётся",
    cyr_login == "ПапаКириллица" and cyr_logged == true, tostring(cyr_login))
local tab_login = ATWebParse5.parseHomepageLogin(
    '<a href="/u/testuser/library?tab=reading">Моя библиотека</a>')
check("parseHomepageLogin: суффикс ?tab= не мешает", tab_login == "testuser", tostring(tab_login))
local sq_login = ATWebParse5.parseHomepageLogin("<a href='/u/single.quote-dash/library'>Моя библиотека</a>")
check("parseHomepageLogin: одинарные кавычки, точка/дефис в логине",
    sq_login == "single.quote-dash", tostring(sq_login))
end

Storage:write("web_mode", true)
Storage:write("user_name", "testuser")
local lib = Client:getUserLibraryFromWeb()
check("getUserLibraryFromWeb: ok", lib.ok == true, tostring(lib.error))
check("getUserLibraryFromWeb: 4 карточки из фикстуры", #lib.works == 4, tostring(#lib.works))
check("getUserLibraryFromWeb: поля формата API (id/title/authorFIO)",
    lib.works[1] and lib.works[1].id ~= nil and lib.works[1].title ~= nil
        and lib.works[1].authorFIO ~= nil)

------------------------------------------------------------------------
-- 6. Глава: JSON + reader-secret + расшифровка == эталон
------------------------------------------------------------------------

print("-- глава")

local ATUtils = require("ATUtils")
local idx = ATUtils.parseReaderIndex(plug("reader_index_sample.html"))
check("parseReaderIndex: 46 глав, userId/workId есть",
    #idx.chapters == 46 and idx.userId ~= nil and idx.workId ~= nil)

-- og:image → coverUrl: обложка для фолбэка cookie-режима (жалоба
-- 2026-12-25 «у скачанных книг нет обложек» — последний фолбэк собирал
-- details со страницы ридера, не глядя на og:image)
do
    local idx_og = ATUtils.parseReaderIndex('<html><script>userId: 7, workId: 623310,</script>'
        .. '<meta property="og:image" content="https://cm.author.today/content/a.jpg?width=265"/>'
        .. '<script>chapters: [{"id": 1, "title": "Г1"}]</script></html>')
    check("parseReaderIndex: og:image → coverUrl (property → content)",
        idx_og ~= nil and idx_og.coverUrl == "https://cm.author.today/content/a.jpg?width=265",
        tostring(idx_og and idx_og.coverUrl))
    local idx_og2 = ATUtils.parseReaderIndex(
        '<meta content="https://cm.author.today/b.jpg" property="og:image"/>')
    check("parseReaderIndex: og:image → coverUrl (content → property)",
        idx_og2 ~= nil and idx_og2.coverUrl == "https://cm.author.today/b.jpg",
        tostring(idx_og2 and idx_og2.coverUrl))
    local idx_noog = ATUtils.parseReaderIndex('<html><script>workId: 5,</script></html>')
    check("parseReaderIndex: без og:image — coverUrl не выдумывается",
        idx_noog ~= nil and idx_noog.coverUrl == nil,
        tostring(idx_noog and idx_noog.coverUrl))
end

local ch = Client:fetchChapter(idx.workId, idx.chapters[1].id, idx.userId)
check("fetchChapter: расшифровка == эталону плагина",
    ch.ok == true and ch.html == plug("chapter_expected.html"), tostring(ch.error))

-- v1 API: текст главы зашифрован (key+userId, как на живом сервере),
-- фолбэки и батч many-texts (токен-режим как в секции pb_progress: без
-- него ensureApiToken уводит запрос в авторизацию и до мок-маршрута
-- дело не доходит; user_id нужен батчу — он берёт его из хранилища)
Storage:write("web_mode", false)
Storage:write("api_token", "smoke_token")
Storage:write("api_token_expires", "")
Storage:write("user_id", idx.userId)

v1.text_mode = "ok"
v1.ch_api = Client:fetchChapter(idx.workId, idx.chapters[1].id, idx.userId)
check("fetchChapter: v1 API — шифротекст расшифрован (key+userId) == эталону",
    v1.ch_api.ok and v1.ch_api.html == plug("chapter_expected.html"), tostring(v1.ch_api.error))

v1.text_mode = "locked"
v1.ch_locked = Client:fetchChapter(idx.workId, idx.chapters[1].id, idx.userId)
check("fetchChapter: отказ по правам (PurchaseRequired) — формат isLockedChapterError, без веб-фолбэка",
    not v1.ch_locked.ok
    and tostring(v1.ch_locked.error):find("недоступна: ", 1, true) ~= nil
    and tostring(v1.ch_locked.error):find("купите главу", 1, true) ~= nil,
    tostring(v1.ch_locked.error))

v1.text_mode = "off"
v1.ch_fb = Client:fetchChapter(idx.workId, idx.chapters[1].id, idx.userId)
check("fetchChapter: API недоступен (500) — веб-фолбэк даёт эталон расшифровки",
    v1.ch_fb.ok and v1.ch_fb.html == plug("chapter_expected.html"), tostring(v1.ch_fb.error))

v1.text_mode = "junk"
v1.ch_junk = Client:fetchChapter(idx.workId, idx.chapters[1].id, idx.userId)
check("fetchChapter: нечитаемая шифровка v1 (живой сервер 2026-12-22) — мусор отсечён, веб-фолбэк == эталону",
    v1.ch_junk.ok and v1.ch_junk.html == plug("chapter_expected.html"), tostring(v1.ch_junk.error))

v1.text_mode = "off"

v1.many = Client:getManyChapterTexts(idx.workId, { 22, 23 })
check("many-texts: URL в формате ids[0]=…&ids[1]=… (как у meta-info)",
    v1.many_url ~= nil
    and v1.many_url:find("ids[0]=22", 1, true) ~= nil
    and v1.many_url:find("ids[1]=23", 1, true) ~= nil,
    tostring(v1.many_url))
check("many-texts: успешная глава расшифрована == эталону",
    v1.many.ok and v1.many.texts["22"] and v1.many.texts["22"].ok
    and v1.many.texts["22"].html == plug("chapter_expected.html"),
    v1.many.texts["22"] and tostring(v1.many.texts["22"].error))
check("many-texts: отказ одной главы (PurchaseRequired) не валит батч",
    v1.many.ok and v1.many.texts["23"] and not v1.many.texts["23"].ok
    and tostring(v1.many.texts["23"].error):find("недоступна: ", 1, true) ~= nil,
    v1.many.texts["23"] and tostring(v1.many.texts["23"].error))

v1.content = Client:getWorkContent(idx.workId)
check("content: оглавление v1 разбирается (массив ChapterInfo)",
    v1.content.ok and #v1.content.chapters == 1
    and v1.content.chapters[1].id == 22 and v1.content.chapters[1].isAvailable == true,
    tostring(v1.content and v1.content.error))

-- вернуть исходный режим секции (web_mode=true) для последующих тестов
Storage:write("web_mode", true)
Storage:write("api_token", "")

------------------------------------------------------------------------
-- 7. FB2
------------------------------------------------------------------------

print("-- FB2")

local FB2 = require("AuthorTodayFB2")
local xml = FB2:build({
    id = tostring(idx.workId),
    title = idx.workTitle,
    author = idx.authorName,
    work_form = idx.workForm,
    tags = { "тест" },
    annotation_html = "<p>Аннотация smoke-теста.</p>",
    cover = { data = "COVERDATA", mime = "image/jpeg" },
}, { { id = idx.chapters[1].id, title = idx.chapters[1].title, html = ch.html } },
    { add_cover = true, add_images = false })
check("FB2:build даёт валидный FB2", ATUtils.looksLikeFb2(xml))
check("FB2:fileName без слэшей и с .fb2",
    FB2:fileName({ id = idx.workId, title = idx.workTitle, author = idx.authorName }):match("%.fb2$") ~= nil
        and not FB2:fileName({ id = idx.workId, title = idx.workTitle, author = idx.authorName }):find("/", 1, true))

-- путь скачивания: writeFile через Storage
local folder = Storage:getDownloadFolder()
Storage:ensureDir(folder)
local fpath = folder .. "/" .. FB2:fileName({ id = idx.workId, title = idx.workTitle, author = idx.authorName })
check("Storage:writeFile пишет файл", Storage:writeFile(fpath, xml) and mock_host.fs_size(fpath) == #xml)

------------------------------------------------------------------------
-- 8. app.lua на мок-хосте
------------------------------------------------------------------------

print("-- app.lua")

-- desktopreg (хук EVT_INIT) в тестах пишет во ВРЕМЕННЫЙ файл — не в
-- /mnt/ext1 тестовой машины (это касается и system/bin-входа: иначе тест
-- сделал бы mkdir /mnt/ext1/system/bin на ПК). Оверрайды ставим на ЕДИНЫЙ
-- экземпляр модуля (package.loaded), который подхватит app.lua; локалы —
-- в do-блоке (лимит LuaJIT: 200 локалов на чанк).
do
local DesktopReg = require("desktopreg")
os.remove(TMP .. "/view_app_hook.json")
os.remove(TMP .. "/view_app_hook.json.backup-ruslibrary")
os.remove(TMP .. "/sbin_hook/ruslibrary.app")
DesktopReg.view_json_path_override = TMP .. "/view_app_hook.json"
DesktopReg.system_bin_path_override = TMP .. "/sbin_hook/ruslibrary.app"
DesktopReg.exec_dir_override = "/mnt/ext1/applications/ruslibrary"
end

local app = require("app")
local ok_init, err_init = pcall(app.on_event, 21, 0, 0)   -- EVT_INIT
local ok_show, err_show = pcall(app.on_event, 23, 0, 0)   -- EVT_SHOW
check("app.on_event(EVT_INIT/EVT_SHOW) без падений", ok_init and ok_show,
    tostring(err_init or err_show))
check("ui: шрифт установлен на мок-хосте", mock_state.font and mock_state.font.size > 0)
-- Приоритет: слитный FreeSansFull.ttf (пер-глифовый фолбэк), если файл
-- лежит в lua/ (в патче 0021 бинарник не входит — его кладут отдельно),
-- без него цепочка падает на FreeSans.ttf (прежнее поведение).
local has_full = mock_host.fs_mode(root .. "/lua/FreeSansFull.ttf") == "file"
local want_font = has_full and "FreeSansFull%.ttf$" or "FreeSans%.ttf$"
check("ui: пакетный шрифт выбран по приоритету — " ..
          (has_full and "FreeSansFull.ttf" or "FreeSans.ttf"),
      mock_state.font and tostring(mock_state.font.name):match(want_font) ~= nil,
      mock_state.font and mock_state.font.name)
check("app: EVT_INIT/EVT_SHOW доводят отрисовку до host.update", #update_log > 0)
-- стартового «домашнего» экрана больше нет: EVT_INIT сразу открывает меню
-- плагина (раньше стек после EVT_INIT был пуст — домэкран рисовался мимо UIM)
local UIM_app = require("koshim.uimanager")
local FB2Lib15 = require("HTML2FB2Lib") -- для проверки base64 обложки в тесте 15
check("app: домашнего экрана нет — меню открыто сразу после EVT_INIT",
    not UIM_app:empty(),
    "empty=" .. tostring(UIM_app:empty()))
-- хук EVT_INIT сам прописал приложение в desktop view.json (файл временный)
do
local DesktopReg = require("desktopreg")
check("app: EVT_INIT прописал себя в desktop view.json (desktopreg)",
    DesktopReg.verify(TMP .. "/view_app_hook.json") ~= nil,
    tostring(TMP .. "/view_app_hook.json"))
end

-- тап по пункту «О приложении» не должен ломать экран
local ok_tap = pcall(app.on_event, 30, 100, 100) -- EVT_POINTERDOWN
check("app.on_event(EVT_POINTERDOWN) без падений", ok_tap)

-- закрыть меню приложения: следующие секции работают с пустым стеком,
-- как до отказа от домашнего экрана
UIM_app:close_all()

------------------------------------------------------------------------
-- 9. pb_progress: мост к базе PocketBook (explorer-3.db)
------------------------------------------------------------------------

print("-- pb_progress")

local function iso(t)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", t)
end

-- токен для ensureApiToken (web_mode=false + свежий api_token): без него
-- клиент уходит в авторизацию до POST и запрос не доходит до мок-маршрута
Storage:write("web_mode", false)
Storage:write("api_token", "smoke_token")
Storage:write("api_token_expires", iso(os.time() + 86400))

local PBProgress = require("pb_progress")
local BOOK_DIR = TMP .. "/author.today"
pb_db.folders[BOOK_DIR] = 7
pb_db.files["7|test.fb2"] = 1001
local book_path = BOOK_DIR .. "/test.fb2"
local work_id = "555"
-- 3 главы по 100 знаков: доля 0.5 -> глава 2 (50%), 0.667 -> глава 2 (100%),
-- 0.333 -> глава 1 (100%) — по формуле textLength (как WorkProgress сервера)
local chapters = {
    { id = 11, textLength = 100 },
    { id = 22, textLength = 100 },
    { id = 33, textLength = 100 },
}
local function last_req(url_pattern)
    for i = #requests_seen, 1, -1 do
        local r = requests_seen[i]
        if r.url:find(url_pattern, 1, true) then return r end
    end
    return nil
end
local function count_req(url_pattern)
    local n = 0
    for _, r in ipairs(requests_seen) do
        if r.url:find(url_pattern, 1, true) then n = n + 1 end
    end
    return n
end
local function clear_pushed()
    Storage:write("pb_progress_pushed", nil)
end

-- A. База свежее сервера (позиция от системной читалки/KOReader) -> на сервер
PBProgress.resetCache()
clear_pushed()
pb_db.books["1001|1"] = { cpage = 150, npage = 300, completed = 0, opentime = os.time() }
local rA = PBProgress.syncBook({ work_id = work_id, details = { chapters = chapters },
    path = book_path, lib_work = nil })
check("pb A: устройство новее — позиция отправлена", rA and rA.pushed == true and not rA.adopted)
local reqA = last_req("/v1/reader/update-progress")
check("pb A: POST update-progress с главой 2 и долей 0.5",
    reqA ~= nil and reqA.body:find('"chapterId":22', 1, true) ~= nil
        and reqA.body:find('"workProgress":0.5', 1, true) ~= nil,
    reqA and reqA.body)
check("pb A: полка «Читаю»", last_req("/v1/account/update-library-state") ~= nil
    and last_req("/v1/account/update-library-state").body:find('"state":"Reading"', 1, true) ~= nil)

-- B. Без эха: та же позиция не отправляется повторно
local n_before = count_req("/v1/reader/update-progress")
local rB = PBProgress.syncBook({ work_id = work_id, details = { chapters = chapters },
    path = book_path, lib_work = nil })
check("pb B: без изменений — повторной отправки нет",
    rB and not rB.pushed and not rB.adopted
        and count_req("/v1/reader/update-progress") == n_before)

-- C. Сервер новее — серверная позиция усыновляется базой
PBProgress.resetCache()
clear_pushed()
pb_db.books["1001|1"] = { cpage = 150, npage = 300, completed = 0, opentime = os.time() - 7200 }
local server_t = os.time() + 3600
local rC = PBProgress.syncBook({ work_id = work_id, details = { chapters = chapters },
    path = book_path,
    lib_work = { lastReadTime = iso(server_t), lastChapterId = 22, lastChapterProgress = 100 } })
check("pb C: сервер новее — позиция записана в базу",
    rC and rC.adopted == true and not rC.pushed)
local rowC = pb_db.books["1001|1"]
check("pb C: cpage = round(2/3 * 300) = 200, opentime = серверный штамп",
    rowC.cpage == 200 and rowC.opentime == server_t, tostring(rowC.cpage) .. "/" .. tostring(rowC.opentime))
check("pb C: позиция помечена «уже на сервере» (без эха)",
    math.abs((tonumber((Storage:read("pb_progress_pushed") or {})[work_id]) or 0) - 2 / 3) < 0.001)

-- D. Повтор без изменений: ничего ни в базу, ни на сервер
local n_upd, n_lib = count_req("/v1/reader/update-progress"), count_req("/v1/account/update-library-state")
local rD = PBProgress.syncBook({ work_id = work_id, details = { chapters = chapters },
    path = book_path,
    lib_work = { lastReadTime = iso(server_t), lastChapterId = 22, lastChapterProgress = 100 } })
check("pb D: без эха после усыновления",
    rD and not rD.pushed and not rD.adopted
        and count_req("/v1/reader/update-progress") == n_upd
        and count_req("/v1/account/update-library-state") == n_lib)

-- E. cpage = 0 («позиции нет») игнорируется, в начало не прыгаем
PBProgress.resetCache()
clear_pushed()
pb_db.books["1001|1"] = { cpage = 0, npage = 300, completed = 0, opentime = os.time() }
local rE = PBProgress.syncBook({ work_id = work_id, details = { chapters = chapters },
    path = book_path, lib_work = nil })
check("pb E: cpage=0 не отправляется", rE ~= nil and not rE.pushed and not rE.adopted)

-- F. Строки в books_settings нет — серверная позиция создаёт её (INSERT, npage=1000)
PBProgress.resetCache()
clear_pushed()
pb_db.books["1001|1"] = nil
local server_t2 = os.time() + 600
local rF = PBProgress.syncBook({ work_id = work_id, details = { chapters = chapters },
    path = book_path,
    lib_work = { lastReadTime = iso(server_t2), lastChapterId = 11, lastChapterProgress = 100 } })
local rowF = pb_db.books["1001|1"]
check("pb F: INSERT новой строки, npage=1000, cpage=round(1/3*1000)=333",
    rF and rF.adopted == true and rowF ~= nil and rowF.npage == 1000 and rowF.cpage == 333,
    rowF and ("cpage=" .. tostring(rowF.cpage) .. " npage=" .. tostring(rowF.npage)))

-- G. Книга не в библиотеке PocketBook — тихий пропуск без падений
PBProgress.resetCache()
clear_pushed()
local rG = PBProgress.syncBook({ work_id = work_id, details = { chapters = chapters },
    path = TMP .. "/nowhere/ghost.fb2",
    lib_work = { lastReadTime = iso(os.time() + 600), lastChapterId = 11, lastChapterProgress = 100 } })
check("pb G: файл вне базы — пропуск без ошибок",
    rG ~= nil and not rG.pushed and not rG.adopted)

-- H. Выключатель pb_sync_progress
PBProgress.resetCache()
Storage:write("pb_sync_progress", false)
local rH = PBProgress.syncBook({ work_id = work_id, details = { chapters = chapters },
    path = book_path, lib_work = nil })
check("pb H: настройка отключает мост", rH == nil)
Storage:write("pb_sync_progress", nil) -- вернуть умолчание (включено)

-- I. Гонка скачивания и скана (2026-12-25, «скачал — открылось с начала»,
--    work 536391): файла ещё нет в базе explorer — усыновление откладывается
--    с меткой pending, а не теряется. Функцией: лимит 200 локалов чанка.
local function run_pb_race_tests()
PBProgress.resetCache()
clear_pushed()
Storage:write("pb_progress_pending_adopt", nil)
local ghost_dir = TMP .. "/ghost_dir9"
local ghost_path = ghost_dir .. "/late.fb2"
local server_t9 = os.time() - 1800
local rI = PBProgress.syncBook({ work_id = "555", details = { chapters = chapters },
    path = ghost_path,
    lib_work = { lastReadTime = iso(server_t9), lastChapterId = 22, lastChapterProgress = 100 } })
check("pb I: файла нет в базе — усыновление отложено, метка pending поставлена",
    rI ~= nil and not rI.pushed and not rI.adopted
        and (Storage:read("pb_progress_pending_adopt") or {})["555"] ~= nil)
-- сканер догнал (папка+файл в базе), но читалка уже открыла книгу:
-- «начальная» строка — доля ~0, opentime свежий
pb_db.folders[ghost_dir] = 9
pb_db.files["9|late.fb2"] = 5551
pb_db.books["5551|1"] = { cpage = 1, npage = 3000, completed = 0, opentime = os.time() }
local rJ = PBProgress.syncBook({ work_id = "555", details = { chapters = chapters },
    path = ghost_path,
    lib_work = { lastReadTime = iso(server_t9), lastChapterId = 22, lastChapterProgress = 100 } })
check("pb J: сканер догнал — «начальная» строка перезаписана сервером",
    rJ ~= nil and rJ.adopted == true and not rJ.pushed)
local rowJ = pb_db.books["5551|1"]
check("pb J: в базе 2/3 с серверным штампом, pending снят, эха нет",
    rowJ ~= nil and rowJ.cpage == math.floor(2 / 3 * 3000 + 0.5)
        and rowJ.opentime == server_t9
        and (Storage:read("pb_progress_pending_adopt") or {})["555"] == nil
        and math.abs((tonumber((Storage:read("pb_progress_pushed") or {})["555"])
            or 0) - 2 / 3) < 0.001,
    rowJ and ("cpage=" .. tostring(rowJ.cpage) .. " opentime=" .. tostring(rowJ.opentime)))

-- K. Реальное чтение с начала (>0.5%) снимает pending: честный арбитраж
clear_pushed()
Storage:write("pb_progress_pending_adopt",
    { ["555"] = { percent = 2 / 3, at = os.time() } })
pb_db.books["5551|1"] = { cpage = 1000, npage = 3000, completed = 0, opentime = os.time() }
local rK = PBProgress.syncBook({ work_id = "555", details = { chapters = chapters },
    path = ghost_path,
    lib_work = { lastReadTime = iso(server_t9), lastChapterId = 22, lastChapterProgress = 100 } })
check("pb K: реально читали с начала — позиция ушла на сервер, pending снят",
    rK ~= nil and rK.pushed == true
        and (Storage:read("pb_progress_pending_adopt") or {})["555"] == nil)

-- L. adopt_only (добор перед открытием): пуша быть не должно
clear_pushed()
PBProgress.resetCache()
pb_db.books["5551|1"] = { cpage = 2400, npage = 3000, completed = 0, opentime = os.time() }
local n_upd_L = count_req("/v1/reader/update-progress")
local rL = PBProgress.syncBook({ work_id = "555", details = { chapters = chapters },
    path = ghost_path, adopt_only = true,
    lib_work = { lastReadTime = iso(server_t9), lastChapterId = 22, lastChapterProgress = 100 } })
check("pb L: adopt_only — устройство новее: ни пуша, ни записи",
    rL ~= nil and not rL.pushed and not rL.adopted
        and count_req("/v1/reader/update-progress") == n_upd_L)
PBProgress.resetCache()
pb_db.books["5551|1"] = nil
local rM = PBProgress.syncBook({ work_id = "555", details = { chapters = chapters },
    path = ghost_path, adopt_only = true,
    lib_work = { lastReadTime = iso(server_t9), lastChapterId = 22, lastChapterProgress = 100 } })
check("pb M: adopt_only — серверная позиция записана в пустую базу",
    rM ~= nil and rM.adopted == true and pb_db.books["5551|1"] ~= nil)

-- N. adoptBeforeOpen: манифест + кеш библиотеки + детали API → усыновление
--    в базу до старта читалки
Storage:saveWork({ id = "556", title = "Добор", path = ghost_path }, true)
Storage:write("library_cache", { works = { { id = "556", title = "Добор",
    lastReadTime = iso(server_t9 - 60), lastChapterId = 11, lastChapterProgress = 100 } } })
local ClientPB = require("AuthorTodayClient")
local orig_details9 = ClientPB.getWorkDetails
ClientPB.getWorkDetails = function(_, work_id)
    return { ok = true, details = { id = tonumber(work_id), title = "Добор",
        chapters = { { id = 11, textLength = 100 }, { id = 22, textLength = 100 },
            { id = 33, textLength = 100 } } } }
end
PBProgress.resetCache()
clear_pushed()
pb_db.books["5551|1"] = nil
local rN = PBProgress.adoptBeforeOpen(ghost_path)
check("pb N: adoptBeforeOpen — серверная позиция в базе до открытия (глава 1 = 1/3)",
    rN ~= nil and rN.adopted == true and pb_db.books["5551|1"] ~= nil
        and pb_db.books["5551|1"].cpage == 333,
    rN and ("adopted=" .. tostring(rN.adopted)) or "nil")
-- без деталей (нет сети) — тихий отказ, открытию не мешает
ClientPB.getWorkDetails = function() return { ok = false, error = "offline" } end
PBProgress.resetCache()
pb_db.books["5551|1"] = nil
local rN2 = PBProgress.adoptBeforeOpen(ghost_path)
check("pb N: без деталей — тихий отказ, книга открывается как раньше",
    rN2 == nil and pb_db.books["5551|1"] == nil)
ClientPB.getWorkDetails = orig_details9

-- O. Ручная прописка в базу (explorer-3.db): файл есть на диске, сканер
--    ещё не видел — ensureBook создаёт folders/books_impl/files, позиция
--    сервера пишется СРАЗУ (без ожидания рескана)
Storage:write("pb_progress_pending_adopt", nil)
Storage:saveWork({ id = "557", title = "Прописка тест", author = "Тест Автор",
    path = nil }, true) -- заменим путь ниже
local ensure_dir = TMP .. "/pb_ensure9"
local ensure_path = ensure_dir .. "/manual.fb2"
os.execute("mkdir -p '" .. ensure_dir .. "'")
local fh = io.open(ensure_path, "w"); fh:write("x"); fh:close()
local m557 = Storage:getWork("557")
m557.path = ensure_path
Storage:saveWork(m557, true)
PBProgress.resetCache()
clear_pushed()
local rO = PBProgress.syncBook({ work_id = "557", details = { chapters = chapters },
    path = ensure_path,
    lib_work = { lastReadTime = iso(server_t9), lastChapterId = 22, lastChapterProgress = 100 } })
local o_folder = pb_db.folders[ensure_dir]
local o_bookid = o_folder and pb_db.files[tostring(o_folder) .. "|manual.fb2"]
local o_meta = o_bookid and pb_db.books_impl[o_bookid]
check("pb O: ensureBook прописал папку/книгу/файл, позиция усыновлена сразу",
    rO ~= nil and rO.adopted == true and not rO.pushed
        and o_folder ~= nil and o_bookid ~= nil
        and o_meta ~= nil and o_meta.title == "Прописка тест"
        and o_meta.author == "Тест Автор",
    rO and ("adopted=" .. tostring(rO.adopted)) or "nil")
local rowO = pb_db.books[pb_key(o_bookid, 1)]
check("pb O: в books_settings доля 2/3 (cpage=667 из 1000)",
    rowO ~= nil and rowO.cpage == 667 and rowO.npage == 1000,
    rowO and ("cpage=" .. tostring(rowO.cpage)) or "nil")
-- повторный прогон: дублей строк нет (сканер тоже идемпотентен)
local ids_before = pb_db.next_id
PBProgress.syncBook({ work_id = "557", details = { chapters = chapters },
    path = ensure_path,
    lib_work = { lastReadTime = iso(server_t9), lastChapterId = 22, lastChapterProgress = 100 } })
check("pb O: повтор — без новых строк (идемпотентно)",
    pb_db.next_id == ids_before
        and pb_db.folders[ensure_dir] == o_folder)
-- уборка за кейсом O
os.remove(ensure_path)
os.execute("rmdir '" .. ensure_dir .. "'")
Storage:removeWork("557")
if o_folder then pb_db.folders[ensure_dir] = nil end
if o_bookid then
    pb_db.files[tostring(o_folder) .. "|manual.fb2"] = nil
    pb_db.books_impl[o_bookid] = nil
    pb_db.books[pb_key(o_bookid, 1)] = nil
end

-- P. Чистка базы при удалении книги (0011): forgetBook убирает
--    books_settings/спутников/files/books_impl; папка живёт, пока каталог
--    на диске (в ней другие книги), и уходит вместе с пустым каталогом
Storage:write("pb_progress_pending_adopt", nil)
Storage:saveWork({ id = "558", title = "Чистка тест", author = "Автор Чистка",
    path = nil }, true)
local forget_dir = TMP .. "/pb_forget11"
local forget_path = forget_dir .. "/forget.fb2"
os.execute("mkdir -p '" .. forget_dir .. "'")
fh = io.open(forget_path, "w"); fh:write("x"); fh:close()
local m558 = Storage:getWork("558")
m558.path = forget_path
Storage:saveWork(m558, true)
PBProgress.resetCache()
clear_pushed()
Storage:write("pb_progress_pushed", { ["558"] = 0.9 }) -- чужой штамп для чистки
Storage:write("pb_progress_pending_adopt", { ["558"] = { fraction = 0.4 } })
PBProgress.syncBook({ work_id = "558", details = { chapters = chapters },
    path = forget_path,
    lib_work = { lastReadTime = iso(server_t9), lastChapterId = 22, lastChapterProgress = 100 } })
local f_folder = pb_db.folders[forget_dir]
local f_bookid = f_folder and pb_db.files[tostring(f_folder) .. "|forget.fb2"]
check("pb P: книга создана (ensureBook), bookid получен",
    f_bookid ~= nil, "bookid=" .. tostring(f_bookid))
pb_db.sat.booktogenre[f_bookid] = true          -- как у сканера (2146 строк)
pb_db.sat.books_fast_hashes[f_bookid] = true    -- колонка book_id
local connP = PBProgress._conn()
local okF, errF = PBProgress.forgetBook(connP, forget_path)
check("pb P: forgetBook — строки книги удалены, папка и каталог живы",
    okF == true
        and pb_db.files[tostring(f_folder) .. "|forget.fb2"] == nil
        and pb_db.books_impl[f_bookid] == nil
        and pb_db.books[pb_key(f_bookid, 1)] == nil
        and pb_db.sat.booktogenre[f_bookid] == nil
        and pb_db.sat.books_fast_hashes[f_bookid] == nil
        and pb_db.folders[forget_dir] == f_folder,
    (okF and "ok" or tostring(errF)))
PBProgress.forgetWorkState(Storage, "558")
local pushed_after = Storage:read("pb_progress_pushed") or {}
local pending_after = Storage:read("pb_progress_pending_adopt") or {}
check("pb P: forgetWorkState — штамп отправки и pending удалены",
    pushed_after["558"] == nil and pending_after["558"] == nil)
-- P2: удаление пустой папки, когда каталога на диске больше нет
os.remove(forget_path)
os.execute("rmdir '" .. forget_dir .. "'")
pb_db.folders[forget_dir] = f_folder
pb_db.files[tostring(f_folder) .. "|forget.fb2"] = f_bookid
pb_db.books_impl[f_bookid] = { title = "x", author = "y" }
okF, errF = PBProgress.forgetBook(connP, forget_path)
check("pb P2: каталог удалён с диска — папка ушла из базы",
    okF == true and pb_db.folders[forget_dir] == nil
        and pb_db.files[tostring(f_folder) .. "|forget.fb2"] == nil,
    (okF and "ok" or tostring(errF)))
-- P3: книги нет в базе — успех без действий
okF, errF = PBProgress.forgetBook(connP, forget_path)
check("pb P3: forgetBook по отсутствующей книге — no-op успех",
    okF == true, (okF and "ok" or tostring(errF)))
-- P4: таблицы-спутники отсутствуют (старая прошивка) — чистка не падает
pb_db.folders[forget_dir] = f_folder
pb_db.files[tostring(f_folder) .. "|forget.fb2"] = f_bookid
pb_db.books_impl[f_bookid] = { title = "x", author = "y" }
pb_db.books[pb_key(f_bookid, 1)] = { cpage = 5, npage = 10 }
pb_db.no_tables.booktogenre = true
pb_db.no_tables.books_fast_hashes = true
pb_db.no_tables.social = true
okF, errF = PBProgress.forgetBook(connP, forget_path)
pb_db.no_tables.booktogenre = nil
pb_db.no_tables.books_fast_hashes = nil
pb_db.no_tables.social = nil
check("pb P4: нет таблиц-спутников — основное всё равно удалено",
    okF == true and pb_db.books_impl[f_bookid] == nil
        and pb_db.folders[forget_dir] == nil,
    (okF and "ok" or tostring(errF)))
-- уборка за кейсом P
Storage:removeWork("558")
Storage:write("pb_progress_pushed", nil)
Storage:write("pb_progress_pending_adopt", nil)
PBProgress.resetCache()

-- уборка за кейсами I–N
Storage:write("pb_progress_pending_adopt", nil)
Storage:removeWork("556")
Storage:write("library_cache", nil)
clear_pushed()
pb_db.books["5551|1"] = nil
pb_db.files["9|late.fb2"] = nil
pb_db.folders[ghost_dir] = nil
end
run_pb_race_tests()

-- Q. Регрессия «затухающая доля» (жалоба 2026-12-29, книга 671897,
--    ruslibrary.log): после довоза глав пересчёт срабатывал на КАЖДОМ синке
--    (доля 1,000 → 0,116 → 0,097 → 0,081 → 0,068, коэффициент
--    prev_total/total за синк) и каждый раз уезжал на сервер — книгу на
--    читалке не открывали, сервер был свежее записи устройства.
--    Правила: пересчёт — один раз на сборку файла; opentime записи при
--    пересчёте сохраняется (пересчёт — не чтение); на сервер уходит только
--    позиция, реально более свежая, чем серверная.
do
local T0 = os.time()
local DIR_Q = TMP .. "/pb_q_dir"
local PATH_Q = DIR_Q .. "/ongoing.fb2"
pb_db.folders[DIR_Q] = 11
pb_db.files["11|ongoing.fb2"] = 1002
local W = "671897"
local function sync_q(server_time, fraction_chapter, chapter_percent)
    return PBProgress.syncBook({ work_id = W, details = { chapters = chapters },
        path = PATH_Q, lib_work = { lastReadTime = iso(server_time),
            lastChapterId = fraction_chapter, lastChapterProgress = chapter_percent } })
end
local function row_q()
    local r = pb_db.books["1002|1"]
    return r and r.cpage / r.npage or nil, r
end
local base_q = { total = 1200, percent = 1.0, read = 1200, at = T0 - 1000,
    prev_total = 1000, prev_percent = 1.0, built_at = T0 - 1000 }
Storage:saveWork({ id = W, title = "Онгоинг", path = PATH_Q,
    progress_base = base_q }, true)
-- запись устройства: 100% СТАРОГО файла, читано за 2000 с до сих пор
pb_db.books["1002|1"] = { cpage = 300, npage = 300, completed = 1, opentime = T0 - 2000 }
PBProgress.resetCache()
clear_pushed()
Storage:write("pb_progress_pending_adopt", nil)

-- Q1. Сервер СТАРШЕ записи устройства (пользователь дочитал на телефоне
--     позже): nothing уходит на сервер, серверная позиция усыновляется
local n_upd_Q = count_req("/v1/reader/update-progress")
local rQ1 = sync_q(T0 - 500, 33, 100)
local frac_Q1 = row_q()
check("pb Q1: сервер свежее устройства — пересчитанная доля НЕ уходит на сервер",
    rQ1 ~= nil and rQ1.pushed == false
        and count_req("/v1/reader/update-progress") == n_upd_Q,
    rQ1 and ("pushed=" .. tostring(rQ1.pushed)) or "nil")
check("pb Q1: серверная позиция (100%) усыновлена — затухания нет",
    rQ1 and rQ1.adopted == true and frac_Q1 == 1.0,
    tostring(frac_Q1))

-- Q2. Устройство свежее сервера (читали на читалке после телефона):
--     пересчёт один раз (100% старого → 5/6 нового), cpage сохранён,
--     npage масштабирован, opentime записи — время ЧТЕНИЯ, не «сейчас».
--     Часы «идут» (каждый вызов os.time() — новая секунда): на устройстве
--     между записью блока 0 и финальным блоком syncBook проходят секунды
--     сети — из-за этого запись и оказывалась «старше» сдвинутого «at».
local real_os_time = os.time
local tick = T0 + 2000
os.time = function(t)
    if t ~= nil then return real_os_time(t) end -- разбор дат — настоящий
    tick = tick + 1
    return tick
end
pb_db.books["1002|1"] = { cpage = 300, npage = 300, completed = 1, opentime = T0 - 2000 }
Storage:saveWork({ id = W, title = "Онгоинг", path = PATH_Q,
    progress_base = { total = 1200, percent = 1.0, read = 1200, at = T0 - 1000,
        prev_total = 1000, prev_percent = 1.0, built_at = T0 - 1000 } }, true)
PBProgress.resetCache()
clear_pushed()
local rQ2 = sync_q(T0 - 3000, 33, 100)
local frac_Q2, rowQ2 = row_q()
check("pb Q2: устройство свежее — пересчёт 100% старого → 5/6 нового, отправлено один раз",
    rQ2 ~= nil and rQ2.pushed == true and frac_Q2 ~= nil
        and math.abs(frac_Q2 - 5 / 6) < 0.01,
    tostring(frac_Q2))
check("pb Q2: cpage не менялся (300), npage масштабирован (360), opentime = время чтения",
    rowQ2 and rowQ2.cpage == 300 and rowQ2.npage == 360
        and rowQ2.opentime == T0 - 2000,
    rowQ2 and ("cpage=" .. rowQ2.cpage .. " npage=" .. rowQ2.npage .. " t=" .. rowQ2.opentime))
local base_after = Storage:getWork(W).progress_base
check("pb Q2: база пересчёта израсходована (prev_total снят) — повторного пересчёта не будет",
    base_after ~= nil and base_after.prev_total == nil
        and math.abs((base_after.percent or 0) - 5 / 6) < 0.01,
    tostring(base_after and base_after.prev_total))

-- Q3. Серия повторных синков (как в логе): доля не меняется, эха на сервер нет
local n_upd_Q3 = count_req("/v1/reader/update-progress")
local stable = true
for i = 1, 6 do
    tick = T0 + 2000 + i * 600 -- очередной синк через 10 минут
    PBProgress.syncBook({ work_id = W, details = { chapters = chapters },
        path = PATH_Q, lib_work = { lastReadTime = iso(T0 - 3000 + i),
            lastChapterId = 33, lastChapterProgress = 50 } })
    local f = row_q()
    if f == nil or math.abs(f - 5 / 6) >= 0.01 then stable = false end
end
check("pb Q3: шесть синков подряд — доля не затухает (5/6), на сервер ничего не ушло",
    stable and count_req("/v1/reader/update-progress") == n_upd_Q3,
    tostring(row_q()))

-- Q4. Пользователь вернул 100% на телефоне ПОЗЖЕ чтения на устройстве:
--     сервер побеждает, усыновление; дальнейшие синки ничего не трогают
tick = T0 + 10000
local rQ4 = sync_q(T0 + 9000, 33, 100)
local frac_Q4, rowQ4 = row_q()
check("pb Q4: сервер свежее — 100% усыновлен, на сервер не отправлено",
    rQ4 and rQ4.adopted == true and rQ4.pushed == false and frac_Q4 == 1.0,
    tostring(frac_Q4))
local n_upd_Q4 = count_req("/v1/reader/update-progress")
tick = T0 + 11000
local rQ4b = sync_q(T0 + 9000, 33, 100)
check("pb Q4: повторный синк — без пуша и без записи",
    rQ4b and not rQ4b.pushed and not rQ4b.adopted
        and count_req("/v1/reader/update-progress") == n_upd_Q4
        and row_q() == 1.0,
    tostring(row_q()))
os.time = real_os_time

-- Q5. Манифест СТАРОГО формата (без built_at — писала версия с багом):
--     пересчёт не выполняется вовсе (нельзя отличить «уже пересчитано
--     много раз» от «ждёт пересчёта»), prev_total снимается
pb_db.books["1002|1"] = { cpage = 21, npage = 300, completed = 0, opentime = T0 - 2000 }
Storage:saveWork({ id = W, title = "Онгоинг", path = PATH_Q,
    progress_base = { total = 1200, percent = 0.07, read = 84, at = T0 - 1900,
        prev_total = 1000, prev_percent = 0.07 } }, true)
PBProgress.resetCache()
clear_pushed()
local n_upd_Q5 = count_req("/v1/reader/update-progress")
local rQ5 = sync_q(T0 - 3000, 33, 10)
check("pb Q5: база старого формата — без пересчёта, доля устройства не тронута",
    rQ5 ~= nil and row_q() ~= nil and math.abs(row_q() - 0.07) < 0.001
        and count_req("/v1/reader/update-progress") == n_upd_Q5 + 1,
    tostring(row_q()))
check("pb Q5: prev_total старого формата снят с манифеста",
    Storage:getWork(W).progress_base.prev_total == nil)

-- Q6. Читалка уже писала в НОВЫЙ файл (запись свежее сборки): пересчёта нет
pb_db.books["1002|1"] = { cpage = 150, npage = 300, completed = 0, opentime = T0 - 500 }
Storage:saveWork({ id = W, title = "Онгоинг", path = PATH_Q,
    progress_base = { total = 1200, percent = 0.5, read = 600, at = T0 - 1000,
        prev_total = 1000, prev_percent = 1.0, built_at = T0 - 1000 } }, true)
PBProgress.resetCache()
clear_pushed()
local rQ6 = sync_q(T0 - 3000, 11, 100)
check("pb Q6: запись свежее сборки — доля не пересчитывается (0.5 и осталось)",
    rQ6 ~= nil and rQ6.pushed == true and math.abs(row_q() - 0.5) < 0.001,
    tostring(row_q()))
check("pb Q6: npage записи не масштабировался (писан читалкой по новому файлу)",
    pb_db.books["1002|1"].npage == 300)

-- уборка за кейсом Q
Storage:removeWork(W)
pb_db.books["1002|1"] = nil
pb_db.files["11|ongoing.fb2"] = nil
pb_db.folders[DIR_Q] = nil
clear_pushed()
PBProgress.resetCache()
end

-- R. Путь отказа прописки книги в базу explorer (журнал 29.12, книга
--    685263: «INSERT books_impl failed»): транзакция обязана закрыться,
--    текст ошибки SQLite — попасть в журнал, усыновление — отложиться с
--    меткой pending и удаться на следующем синке (после устранения причины)
do
local DIR_R = TMP .. "/pb_r_dir"
local PATH_R = DIR_R .. "/late.fb2"
os.execute("mkdir -p '" .. DIR_R .. "'")
local fhR = io.open(PATH_R, "w"); fhR:write("x"); fhR:close()
Storage:saveWork({ id = "559", title = "Отказ прописки", author = "Автор R",
    path = PATH_R }, true)
Storage:write("pb_progress_pending_adopt", nil)
PBProgress.resetCache()
clear_pushed()
local server_tR = os.time() - 1800
local lib_R = { lastReadTime = iso(server_tR), lastChapterId = 22, lastChapterProgress = 100 }
-- подменяем журнал хоста, чтобы прочитать текст ошибки
local captured_R = {}
local real_log_R = mock_host.log
mock_host.log = function(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
    captured_R[#captured_R + 1] = table.concat(parts, " ")
end
pb_db.fail = { ["INSERT INTO books_impl"] = "sqlite error: NOT NULL constraint failed: books_impl.some_column" }
local rR = PBProgress.syncBook({ work_id = "559", details = { chapters = chapters },
    path = PATH_R, lib_work = lib_R })
mock_host.log = real_log_R
local logged_R = table.concat(captured_R, "\n")
check("pb R: отказ INSERT — синк не упал, усыновление отложено (pending)",
    rR ~= nil and not rR.pushed and not rR.adopted
        and (Storage:read("pb_progress_pending_adopt") or {})["559"] ~= nil,
    rR and tostring(rR.adopted))
check("pb R: текст ошибки SQLite попал в журнал",
    logged_R:find("INSERT books_impl failed: sqlite error: NOT NULL constraint failed", 1, true) ~= nil,
    logged_R:sub(1, 200))
check("pb R: транзакция закрыта откатом (база не осталась внутри транзакции)",
    pb_db.in_tx == false and pb_db.folders[DIR_R] == nil)
pb_db.fail = { ["COMMIT"] = "sqlite error: database is locked" }
PBProgress.resetCache()
local rR2 = PBProgress.syncBook({ work_id = "559", details = { chapters = chapters },
    path = PATH_R, lib_work = lib_R })
check("pb R: отказ COMMIT — транзакция закрыта, прописка не удалась, повтор возможен",
    rR2 ~= nil and not rR2.adopted and pb_db.in_tx == false
        and pb_db.folders[DIR_R] == nil,
    tostring(pb_db.in_tx) .. "/" .. tostring(pb_db.folders[DIR_R]))
-- причина устранена (сканер/база освободились): следующий синк succeeds
pb_db.fail = nil
PBProgress.resetCache()
local captured_R3 = {}
mock_host.log = function(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
    captured_R3[#captured_R3 + 1] = table.concat(parts, " ")
end
local rR3 = PBProgress.syncBook({ work_id = "559", details = { chapters = chapters },
    path = PATH_R, lib_work = lib_R })
mock_host.log = real_log_R
if os.getenv("PB_R_DEBUG") then print("R3:", rR3 and rR3.adopted, rR3 and rR3.pushed, table.concat(captured_R3, " | ")) end
check("pb R: после устранения причины книга прописана и позиция усыновлена",
    rR3 ~= nil and rR3.adopted == true and pb_db.in_tx == false
        and (Storage:read("pb_progress_pending_adopt") or {})["559"] == nil,
    rR3 and ("adopted=" .. tostring(rR3.adopted)))
-- уборка
os.remove(PATH_R)
os.execute("rmdir '" .. DIR_R .. "'")
local fidR = pb_db.folders[DIR_R]
if fidR then
    for key in pairs(pb_db.files) do
        if key:sub(1, #tostring(fidR) + 1) == tostring(fidR) .. "|" then pb_db.files[key] = nil end
    end
    pb_db.folders[DIR_R] = nil
end
Storage:removeWork("559")
Storage:write("pb_progress_pending_adopt", nil)
clear_pushed()
PBProgress.resetCache()
end

------------------------------------------------------------------------
-- B. Границы и запасные пути pb_progress (найдены мутационным анализом,
--    tools/mutation.lua: в этих строках типовые дефекты — «<=» вместо
--    «<», «0» вместо «1», «and» вместо «or» — не меняли результат тестов)
------------------------------------------------------------------------
print("-- pb: границы и запасные пути")
do
local T0B = os.time()
local conn_B = PBProgress._conn()

-- B1. staleDeviceFraction: каждое условие обязательно
local base_B = { total = 1200, prev_total = 1000, built_at = T0B - 1000 }
local cases_B = {
    { "total = 0", T0B - 2000, 1.0, { total = 0, prev_total = 1000, built_at = T0B - 1000 } },
    { "prev_total = 0", T0B - 2000, 1.0, { total = 1200, prev_total = 0, built_at = T0B - 1000 } },
    { "prev_total = total (файл не рос)", T0B - 2000, 1.0,
        { total = 1200, prev_total = 1200, built_at = T0B - 1000 } },
    { "нет built_at (база старого формата)", T0B - 2000, 1.0, { total = 1200, prev_total = 1000 } },
    { "fraction = 0 (позиции не было)", T0B - 2000, 0, base_B },
    { "запись ровно в момент сборки (уже новый файл)", T0B - 1000, 1.0, base_B },
    { "сдвиг меньше шума (0.2%)", T0B - 2000, 0.5, { total = 1200, prev_total = 1195, built_at = T0B - 1000 } },
}
for _, c in ipairs(cases_B) do
    check("pb B1: " .. c[1] .. " → без пересчёта",
        PBProgress.staleDeviceFraction(c[2], c[3], c[4]) == nil)
end
local resc_B = PBProgress.staleDeviceFraction(T0B - 2000, 0.5,
    { total = 1200, prev_total = 1185, built_at = T0B - 1000 })
check("pb B1: сдвиг больше шума (0.6%) → пересчёт = fraction·prev_total/total",
    resc_B ~= nil and math.abs(resc_B - 0.5 * 1185 / 1200) < 1e-12, tostring(resc_B))
check("pb B1: доля > 1 в базе (мусор) → результат ограничен 1",
    PBProgress.staleDeviceFraction(T0B - 2000, 2.0, { total = 1000, prev_total = 600, built_at = T0B - 1000 }) == 1)

-- B2. npageEstimate: границы
check("pb B2: npageEstimate — 300·1200/1000 = 360", PBProgress.npageEstimate({ npage = 300 }, base_B) == 360)
check("pb B2: npageEstimate — npage = 0 → nil", PBProgress.npageEstimate({ npage = 0 }, base_B) == nil)
check("pb B2: npageEstimate — оценка округляется в 0 → nil",
    PBProgress.npageEstimate({ npage = 1 }, { total = 1, prev_total = 1000 }) == nil)
check("pb B2: npageEstimate — без базы пересчёта → nil",
    PBProgress.npageEstimate({ npage = 300 }, nil) == nil)

-- B3. writeProgress: границы доли
local DIR_B = TMP .. "/pb_b_dir"
local PATH_B = DIR_B .. "/bounds.fb2"
pb_db.folders[DIR_B] = 21
pb_db.files["21|bounds.fb2"] = 2001
PBProgress.resetCache()
local okB, errB = PBProgress.writeProgress(conn_B, PATH_B, 0, 11111)
local rowB = pb_db.books["2001|1"]
check("pb B3: доля 0 — позиция «в начале»: cpage = 0, completed = 0, opentime из аргумента",
    okB == true and rowB ~= nil and rowB.cpage == 0 and rowB.completed == 0 and rowB.opentime == 11111,
    rowB and ("cpage=" .. tostring(rowB.cpage)) or tostring(errB))
check("pb B3: доля NaN — отказ «bad fraction» (NaN проходит сравнения 0..1)",
    select(2, PBProgress.writeProgress(conn_B, PATH_B, 0 / 0, 1)) == "bad fraction")
pb_db.books["2001|1"] = nil
PBProgress.writeProgress(conn_B, PATH_B, 0.979, 1)
check("pb B3: 0.979 — не завершена", pb_db.books["2001|1"].completed == 0)
PBProgress.writeProgress(conn_B, PATH_B, 0.98, 1)
check("pb B3: 0.98 — завершена (граница FINISHED_FRACTION)", pb_db.books["2001|1"].completed == 1)
local okP, errP = PBProgress.writeProgress(conn_B, "", 0.5, 1)
check("pb B3: пустой путь — отказ «книга не найдена»", okP == nil and errP ~= nil, tostring(errP))

-- B4. fast_hash прописанной книги: детерминированный вектор (bit) и запасной
--     путь без библиотеки bit. Мок файла — для фиксированного пути
local VEC_PATH = "/mnt/ext1/books/v.fb2"
local VEC_MTIME = 1700000000
local real_fs_mode_B = mock_host.fs_mode
mock_host.fs_mode = function(p)
    if p == VEC_PATH then return "file" end
    return real_fs_mode_B(p)
end
pb_db.folders["/mnt/ext1/books"] = nil
for key in pairs(pb_db.files) do
    if key:find("^%d+|v%.fb2$") then pb_db.files[key] = nil end
end
PBProgress.resetCache()
local bid_B = PBProgress.ensureBook(conn_B, VEC_PATH, { title = "Вектор", mtime = VEC_MTIME })
local hash_B = pb_db.last_files_insert and pb_db.last_files_insert[7]
local hex_B = hash_B and (hash_B:gsub(".", function(c) return string.format("%02x", c:byte()) end)) or "?"
check("pb B4: fast_hash — фиксированный вектор (4 раунда, имя + mtime), ext в нижнем регистре",
    bid_B ~= nil and hex_B == "51412a00e544eea4eb142f32784f9b97"
        and pb_db.last_files_insert[8] == "fb2",
    tostring(hex_B))
local saved_loaders, saved_searchers = package.loaders, package.searchers
local saved_bit = package.loaded.bit
package.loaders, package.searchers = {}, {}          -- require("bit") недоступен
package.loaded.bit = nil
pb_db.files[tostring(pb_db.folders["/mnt/ext1/books"]) .. "|v.fb2"] = nil
pb_db.folders["/mnt/ext1/books"] = nil
PBProgress.resetCache()
local bid_B2 = PBProgress.ensureBook(conn_B, VEC_PATH, { title = "Вектор", mtime = VEC_MTIME })
package.loaders, package.searchers = saved_loaders, saved_searchers
package.loaded.bit = saved_bit
check("pb B4: без библиотеки bit — запасной хэш из mtime и длины имени",
    bid_B2 ~= nil and pb_db.last_files_insert[7] == string.format("fh-%s-%d", tostring(VEC_MTIME), #VEC_PATH),
    tostring(pb_db.last_files_insert and pb_db.last_files_insert[7]))
mock_host.fs_mode = real_fs_mode_B
for key in pairs(pb_db.files) do
    if key:find("^%d+|v%.fb2$") then pb_db.files[key] = nil end
end
pb_db.folders["/mnt/ext1/books"] = nil
PBProgress.resetCache()

-- B5. forgetBook: отказ COMMIT закрывает транзакцию (тот же класс, что
--     «pb R» для ensureBook), отсутствие таблицы на старой прошивке —
--     не мешает чистке остальных
pb_db.fail = { ["COMMIT"] = "sqlite error: database is locked" }
local okF, errF = PBProgress.forgetBook(conn_B, PATH_B)
check("pb B5: forgetBook — отказ COMMIT: ошибка возвращена, транзакция закрыта",
    okF == nil and errF ~= nil and pb_db.in_tx == false,
    tostring(okF) .. "/" .. tostring(errF) .. "/in_tx=" .. tostring(pb_db.in_tx))
pb_db.fail = nil
pb_db.books_impl[2001] = { title = "Границы" }
pb_db.sat.booktogenre[2001] = true
pb_db.no_tables.books_fast_hashes = true
local okF2, errF2 = PBProgress.forgetBook(conn_B, PATH_B)
check("pb B5: forgetBook — нет таблицы books_fast_hashes: остальные строки удалены",
    okF2 == true and pb_db.files["21|bounds.fb2"] == nil and pb_db.books_impl[2001] == nil
        and pb_db.sat.booktogenre[2001] == nil and pb_db.in_tx == false,
    tostring(okF2) .. "/" .. tostring(errF2))
pb_db.no_tables.books_fast_hashes = nil
pb_db.folders[DIR_B] = nil
pb_db.books["2001|1"] = nil

-- B6. Запасной источник серверной позиции: reading-progress, когда книги
--     нет в библиотечном диффе (PB632). Клиент — подставной, пишет вызовы
local DIR_C = TMP .. "/pb_c_dir"
local PATH_C = DIR_C .. "/rp.fb2"
pb_db.folders[DIR_C] = 31
pb_db.files["31|rp.fb2"] = 3001
local calls_C = {}
local server_tC = T0B - 100
local client_C = {
    getReadingProgress = function(self, since)
        calls_C.rp = (calls_C.rp or 0) + 1
        return { ok = true, progress = { ["977"] = { lastReadTime = iso(server_tC),
            chapterId = 22, chapterProgress = 100 } } }
    end,
    updateProgress = function() calls_C.upd = (calls_C.upd or 0) + 1; return { ok = true } end,
    setLibraryState = function(self, ids, state) calls_C.state = state; return { ok = true } end,
}
Storage:write("pb_sync_progress", true)
Storage:write("pb_progress_pushed", nil)
Storage:write("pb_progress_pending_adopt", nil)
pb_db.books["3001|1"] = { cpage = 60, npage = 300, completed = 0, opentime = T0B - 5000 }
Storage:saveWork({ id = "977", title = "Reading-progress", path = PATH_C,
    progress_base = { total = 1000, percent = 0.2, read = 200, at = T0B } }, true)
PBProgress.resetCache()
local rC = PBProgress.syncBook({ work_id = "977", details = { chapters = chapters },
    path = PATH_C, lib_work = {}, client = client_C })
local rowC = pb_db.books["3001|1"]
check("pb B6: книги нет в диффе — серверная позиция взята из reading-progress и усыновлена",
    rC ~= nil and rC.adopted == true and rC.pushed == false and calls_C.rp == 1 and calls_C.upd == nil,
    rC and ("adopted=" .. tostring(rC.adopted) .. " rp=" .. tostring(calls_C.rp) .. " upd=" .. tostring(calls_C.upd)))
check("pb B6: усыновлена позиция серверной главы (22, 100%), npage чужого рендера сохранён",
    rowC ~= nil and rowC.cpage == math.floor(require("ATUtils").progressForChapter(chapters, 22, 100) * 300 + 0.5),
    rC and ("adopted=" .. tostring(rC.adopted) .. " rp=" .. tostring(calls_C.rp) .. " upd=" .. tostring(calls_C.upd) .. " cpage=" .. tostring(rowC and rowC.cpage)))
check("pb B6: opentime усыновленной записи — серверный штамп",
    rowC ~= nil and rowC.opentime == server_tC, rowC and tostring(rowC.opentime))

-- B7. Полка при отправке: «Прочитано» — только завершённой книге, иначе
--     «Читаю»; без повторной установки уже стоящего состояния
local function push_case(fraction, is_finished, state_before)
    calls_C.state = nil
    calls_C.upd = nil
    pb_db.books["3001|1"] = { cpage = math.floor(fraction * 300 + 0.5), npage = 300,
        completed = 0, opentime = T0B }
    Storage:write("pb_progress_pushed", nil)
    PBProgress.resetCache()
    local r = PBProgress.syncBook({ work_id = "977", details = { chapters = chapters, isFinished = is_finished },
        path = PATH_C, lib_work = { inLibraryState = state_before }, client = client_C })
    return r, calls_C.upd, calls_C.state
end
local r7a, upd7a, st7a = push_case(1.0, true, "Reading")
check("pb B7: дочитанная завершённая книга → полка «Finished»",
    r7a ~= nil and r7a.pushed == true and upd7a == 1 and st7a == "Finished", tostring(st7a))
local r7b, upd7b, st7b = push_case(0.5, true, nil)
check("pb B7: недочитанная (50%) → полка «Reading»", r7b ~= nil and r7b.pushed == true and st7b == "Reading", tostring(st7b))
local _, upd7c, st7c = push_case(1.0, false, nil)
check("pb B7: дочитанный ОНГОИНГ (isFinished = false) → «Reading», не «Finished»", upd7c == 1 and st7c == "Reading", tostring(st7c))
local _, upd7d, st7d = push_case(1.0, true, "Finished")
check("pb B7: состояние уже «Finished» — повторной установки нет", upd7d == 1 and st7d == nil, tostring(st7d))
local _, upd7e, st7e = push_case(0.98, true, "Reading")
check("pb B7: доля ровно 0.98 — книга считается дочитанной → «Finished»",
    upd7e == 1 and st7e == "Finished", tostring(st7e))
local _, upd7f, st7f = push_case(0.5, true, "Finished")
check("pb B7: полка не откатывается: перечитывание с 50% не ставит «Reading» поверх «Finished»",
    upd7f == 1 and st7f == nil, tostring(st7f))

-- B8. Границы арбитража: «свежее» с допуском 60 с; «не изменилась» — 0.5%
local function arb_case(device_dt, pushed_percent)
    pb_db.books["3001|1"] = { cpage = 150, npage = 300, completed = 0, opentime = device_dt }
    Storage:write("pb_progress_pushed", pushed_percent and { ["977"] = pushed_percent } or nil)
    PBProgress.resetCache()
    local r = PBProgress.syncBook({ work_id = "977", details = { chapters = chapters },
        path = PATH_C, lib_work = { lastReadTime = iso(T0B), lastChapterId = 22, lastChapterProgress = 100 },
        client = client_C })
    return r
end
local r8a = arb_case(T0B - 60, nil)
check("pb B8: запись устройства ровно на 60 с старше сервера — устройство ещё «свежее», уходит на сервер",
    r8a ~= nil and r8a.pushed == true and r8a.adopted == false, r8a and tostring(r8a.pushed))
local r8b = arb_case(T0B - 61, nil)
check("pb B8: запись устройства на 61 с старше — сервер свежее, усыновление без отправки",
    r8b ~= nil and r8b.adopted == true and r8b.pushed == false, r8b and tostring(r8b.adopted))
local r8c = arb_case(T0B, 0.504)
check("pb B8: сдвиг 0.4% от отправленного — не отправляется", r8c ~= nil and r8c.pushed == false, tostring(r8c and r8c.pushed))
local r8d = arb_case(T0B, 0.506)
check("pb B8: сдвиг 0.6% от отправленного — отправляется", r8d ~= nil and r8d.pushed == true, tostring(r8d and r8d.pushed))
local base_d = Storage:getWork("977").progress_base
check("pb B8: после отправки база манифеста = позиция устройства (percent 0.5, read = 500 из 1000)",
    base_d ~= nil and base_d.percent == 0.5 and base_d.read == 500 and base_d.total == 1000,
    base_d and (tostring(base_d.percent) .. "/" .. tostring(base_d.read)))
-- серверная позиция совпадает с устройством (в пределах 0.5%): записи нет
local same_frac = require("ATUtils").progressForChapter(chapters, 22, 50)
pb_db.books["3001|1"] = { cpage = math.floor(same_frac * 300 + 0.5), npage = 300, completed = 0, opentime = T0B - 5000 }
PBProgress.resetCache()
local r8e = PBProgress.syncBook({ work_id = "977", details = { chapters = chapters },
    path = PATH_C, lib_work = { lastReadTime = iso(T0B), lastChapterId = 22, lastChapterProgress = 50 },
    client = client_C })
check("pb B8: серверная позиция совпадает с устройством — без записи и без отправки",
    r8e ~= nil and r8e.adopted == false and r8e.pushed == false
        and pb_db.books["3001|1"].opentime == T0B - 5000,
    r8e and (tostring(r8e.adopted) .. "/" .. tostring(r8e.pushed)))

-- уборка
pb_db.folders[DIR_C] = nil
pb_db.files["31|rp.fb2"] = nil
pb_db.books["3001|1"] = nil
Storage:write("pb_progress_pushed", nil)
Storage:write("pb_progress_pending_adopt", nil)
PBProgress.resetCache()
end

------------------------------------------------------------------------
-- 10. koshim/refresh: полная перерисовка каждый 20-й экран
------------------------------------------------------------------------

print("-- refresh")

local Refresh = require("koshim.refresh")

-- детерминированный старт: форсированный полный обнов сбрасывает счётчик
update_log = {}
Refresh.request_full()
Refresh.after_paint()
check("refresh: request_full переключает ближайший экран на полный",
    update_log[1] == "full" and #update_log == 1)

update_log = {}
for _ = 1, 19 do Refresh.after_paint() end
local all_partial = true
for i = 1, 19 do if update_log[i] ~= "partial" then all_partial = false end end
check("refresh: 19 экранов подряд — частичные обновления",
    all_partial and #update_log == 19)
Refresh.after_paint()
check("refresh: каждый 20-й экран — полный (FullUpdate)",
    update_log[20] == "full" and #update_log == 20)

-- после полного обнова счётчик обнулён: цикл начинается заново
update_log = {}
for _ = 1, 20 do Refresh.after_paint() end
check("refresh: после полного цикл повторяется (partial…partial, full)",
    update_log[1] == "partial" and update_log[19] == "partial"
        and update_log[20] == "full" and #update_log == 20)

-- request_full форсирует только БЛИЖАЙШУЮ отрисовку
update_log = {}
Refresh.request_full()
for _ = 1, 3 do Refresh.after_paint() end
check("refresh: request_full — только ближайший экран полный",
    update_log[1] == "full" and update_log[2] == "partial"
        and update_log[3] == "partial" and #update_log == 3)

------------------------------------------------------------------------
-- 11. koshim/uimanager: отложенный кадр close() — один на событие
-- (лечит «мелькает главное меню» при связке close(меню)->show(новое))
------------------------------------------------------------------------

print("-- uimanager flush")

local UIM = require("koshim.uimanager")
local paint_log_widget = function() Refresh.after_paint() end
local wA = { paint = paint_log_widget }
local wB = { paint = paint_log_widget }
UIM.paint_home = paint_log_widget

-- чистый старт: любое «грязное» состояние от закрытия гасим кадром подложки
UIM:flush()

-- связка close(A) -> show(B) внутри одного события: show рисует B сразу,
-- flush() в конце события кадр НЕ дублирует (раньше между двумя кадрами
-- на секунду мелькала подложка — домашний экран)
UIM:show(wA)
update_log = {}
UIM:close(wA)
UIM:show(wB)
UIM:flush()
check("uim: close->show даёт один кадр, и это новое меню",
    #update_log == 1 and update_log[1] == "partial" and UIM:top() == wB,
    "кадров: " .. tostring(#update_log))

-- close() без последующего show: ровно один кадр подложки в конце события
update_log = {}
UIM:close(wB)
UIM:flush()
check("uim: close без show — один кадр подложки",
    #update_log == 1 and UIM:empty(), "кадров: " .. tostring(#update_log))

-- flush без предшествующего close — ничего не рисует
update_log = {}
UIM:flush()
check("uim: flush без close не рисует", #update_log == 0)

-- refreshMenu-паттерн: колбэк сам перерисовал экран после close() —
-- flush не добавляет второй кадр (serial изменился реальной отрисовкой)
UIM:show(wA)
update_log = {}
UIM:close(wA)
wA.paint()
UIM:flush()
check("uim: ручная перерисовка после close не дублируется",
    #update_log == 1 and UIM:empty(), "кадров: " .. tostring(#update_log))

------------------------------------------------------------------------
-- 12. UI 0025: футер-кнопки, UTF-8 вёрстка страниц, книга в 3 строки,
-- окна-представления с кнопкой, запоминание вида библиотеки
------------------------------------------------------------------------

print("-- ui 0025")

local ui25 = require("ui")
local InfoMessage25 = require("koshim.infomessage")
local Menu25 = require("koshim.menu")

-- a) ui.footer_buttons: три хит-зоны (край/край/центр)
local zones25 = ui25.footer_buttons("назад", "вперёд", "открыть список")
check("ui: footer_buttons даёт 3 хит-зоны",
    #zones25 == 3 and zones25[1].id == 1 and zones25[3].id == 3)
check("ui: hit_footer бьёт по координатам",
    ui25.hit_footer(zones25, 50, ui25.H() - ui25.FOOTER_H / 2) == 1
        and ui25.hit_footer(zones25, ui25.W() - 50, ui25.H() - 10) == 2
        and ui25.hit_footer(zones25, ui25.W() / 2, ui25.H() - 10) == 3
        and ui25.hit_footer(zones25, ui25.W() / 2, 10) == nil)

-- b) InfoMessage: постраничный перенос без порчи слов (старая оценка
-- считала байты — кириллица удваивалась и колонка сжималась вдвое)
local annotation25 = "Есть такой мир Марвел, в котором есть такой крайне " ..
    "многогранный и противоречивый персонаж: Виктор Фон Дум. Крутой парень!"
local long25 = annotation25
for _ = 1, 11 do long25 = long25 .. " " .. annotation25 end -- ~31 строка > 27/страницу
local pager25 = InfoMessage25:new{ text = long25 }
pager25:ensure_pages()
local words_orig, words_new = {}, {}
for w in long25:gmatch("%S+") do words_orig[#words_orig + 1] = w end
for w in table.concat(pager25._pages, "\n"):gmatch("%S+") do
    words_new[#words_new + 1] = w
end
local words_same = #words_orig == #words_new
for i = 1, #words_orig do
    if words_orig[i] ~= words_new[i] then words_same = false end
end
check("info: UTF-8 вёрстка не ломает слова", words_same and #words_orig > 60)
-- регрессия байтового подсчёта: строк должно быть заметно меньше, чем дала
-- бы старая оценка (#байт x 0.55 высоты/байт / ширина)
local old_byte_lines = math.ceil(#long25 * 0.55 * 24 / (600 - 32))
local lines25 = 0
for _, p in ipairs(pager25._pages) do
    lines25 = lines25 + 1 + select(2, p:gsub("\n", ""))
end
check("info: кириллица больше не сжимает колонку вдвое",
    lines25 < old_byte_lines / 1.5,
    string.format("строк %d, байтовая оценка дала бы %d", lines25, old_byte_lines))
pager25:paint()
check("info: листание — 2 кнопки в футере", #pager25._foot == 2)
pager25:handle_tap(ui25.W() - 50, ui25.H() - 10) -- «вперёд»
check("info: «вперёд» листает страницу", pager25._page == 2)

-- c) InfoMessage-окно-представление: кнопка в центре открывает список
local opened25 = false
local intro25 = InfoMessage25:new{
    text = "Описание подборки и сводка.",
    title = "Подборка — Тест",
    action_text = "открыть список",
    on_action = function() opened25 = true end,
}
intro25:paint()
check("info: окно-представление — кнопка в центре футера",
    #intro25._foot == 1 and intro25._foot[1].id == 3)
intro25:handle_tap(ui25.W() / 2, ui25.H() - 10)
check("info: тап по кнопке открывает список", opened25)

-- d) Menu: книга — блок из 3 строк (название/автор/объём), футер с
-- индикатором «N/M, пунктов: X», тап по книге открывает её
local tapped25 = false
local menu25 = Menu25:new{ title = "Подборка — Тест", item_table = {
    { text = "Книга один", subtitle = "Автор один",
      info = "100,00к зн. (2,50 а.л.)", callback = function() tapped25 = true end },
    { text = "Простой пункт", callback = function() end },
} }
menu25:paint()
check("menu: книга — блок с 2 доп. строками, обычный пункт отдельно",
    #menu25._blocks == 2 and #menu25._blocks[1].lines == 2
        and #menu25._blocks[2].lines == 0)
check("menu: индикатор «N/M, пунктов» в центре футера",
    ui25.hit_footer(menu25._foot, ui25.W() / 2, ui25.H() - 10) == 3)
menu25:handle_tap(10, menu25._blocks[1].y0 + 5)
check("menu: тап по книге вызывает её пункт", tapped25)

-- e2) koshim Menu: вид-карточки (4 книги на страницу — скетч),
-- полоса-переключатель,
-- пул обложек страницы в RAM (скачали — отрисовали — листнули — выкинули)
-- do..end: регистры локальных освобождаются (лимит LuaJIT — 200 на чанк)
do
local MenuCards = require("koshim.menu")
local card_items25 = {}
for i = 1, 5 do
    card_items25[#card_items25 + 1] = {
        text = "Книга " .. i,
        card = { cover_id = "k" .. i, lines = { "автор " .. i } },
        callback = function() end,
    }
end
local loader_seen25 = {}
local mc25 = MenuCards:new{ title = "Т", item_table = card_items25,
    card_page_fetch = function(card)
        loader_seen25[#loader_seen25 + 1] = card.cover_id
        return "BYTES-" .. card.cover_id
    end }
mc25:paint()
check("menu: карточки — 4 на страницу (скетч), пятая на следующей",
    mc25._npages == 2 and #mc25._blocks == 4
        and mc25._blocks[1].item.card ~= nil)
check("menu: пул докачал ровно книги страницы, байты у карточек",
    #loader_seen25 == 4
        and mc25._blocks[1].item.card.image_data == "BYTES-k1"
        and mc25._blocks[4].item.card.image_data == "BYTES-k4"
        and mc25._cover_pool.k5 == nil)
mc25:handle_tap(ui25.W() - 60, ui25.H() - 10) -- кнопка «вперёд» в футере
check("menu: карточки — листание на страницу 2",
    mc25._page == 2 and #mc25._blocks == 1)
check("menu: смена страницы — прошлый пул выкинут, новая докачана",
    #loader_seen25 == 5 and loader_seen25[5] == "k5"
        and mc25._cover_pool.k1 == nil and mc25._cover_pool.k5 == "BYTES-k5"
        and mc25._blocks[1].item.card.image_data == "BYTES-k5")
local repaint25 = #loader_seen25
mc25:paint()
check("menu: повторная отрисовка страницы сеть не дёргает (пул помнит)",
    #loader_seen25 == repaint25)
local toggled25 = nil
local mt25 = MenuCards:new{ title = "Т", item_table = {
        { text = "К", card = { cover_id = "k1" }, callback = function() end } },
    toggle = { text = "Вид: список", callback = function() toggled25 = true end } }
mt25:paint()
-- тулбар v1.4 (скетч 2026-12-20): «← Выход» — левая треть и есть у КАЖДОГО
-- меню, «Вид: …» — правая треть без пояснительных надписей; зоны начинаются
-- от y=0: шапка и полоса верхнего статуса продолжают кнопки (п.6 ТЗ)
check("menu: тулбар — выход в левой трети, вид в правой, зоны от y=0",
    type(mt25._toggle_zones) == "table" and #mt25._toggle_zones == 2
        and mt25._toggle_zones[1].id == 4 and mt25._toggle_zones[1].x0 == 0
        and mt25._toggle_zones[2].id == 5
        and mt25._toggle_zones[2].x0 == math.floor(ui25.W() * 2 / 3)
        and mt25._toggle_zones[1].y0 == 0
        and mt25._toggle_zones[1].y1 > ui25.HEADER_H)
check("menu: тап по зоне вида в шапке (п.6) переключает вид",
    mt25:handle_tap(mt25._toggle_zones[2].x1 - 5, 4) and toggled25 == true)
-- «Сортировка» — центральная треть, одно слово, только где задана (п.5)
local sorted25 = nil
local mso25 = MenuCards:new{ title = "Т", item_table = {
        { text = "К", card = { cover_id = "k9" }, callback = function() end } },
    sort = { callback = function() sorted25 = true end } }
mso25:paint()
check("menu: «Сортировка» центральной третью, тап открывает окно",
    #mso25._toggle_zones == 2 and mso25._toggle_zones[1].id == 4
        and mso25._toggle_zones[2].id == 6
        and mso25._toggle_zones[2].x0 == math.floor(ui25.W() / 3)
        and mso25:handle_tap(mso25._toggle_zones[2].x0 + 5,
            mso25._toggle_zones[2].y0 + 5)
        and sorted25 == true)
-- текст «Сортировки» может быть функцией (lazy-подпись «Запрос: …» у
-- поиска, 0062): при отрисовке вызывается — в кнопку идёт строка,
-- а не «function: 0x…» (фото устройства 2026-12-26)
local msl25 = MenuCards:new{ title = "Т", item_table = {
        { text = "К", card = { cover_id = "k7" }, callback = function() end } },
    sort = { text = function() return "Запрос: ведьмак" end,
        callback = function() end } }
for i = 1, #mock_state.draw_text_log do mock_state.draw_text_log[i] = nil end
msl25:paint()
local sort_label25, func_label25 = false, false
for _, v in ipairs(mock_state.draw_text_log) do
    if v == "Запрос: ведьмак" then sort_label25 = true end
    if tostring(v):find("function:", 1, true) == 1 then func_label25 = true end
end
check("menu: текст «Сортировки»-функция вычисляется при отрисовке",
    sort_label25 and not func_label25,
    table.concat(mock_state.draw_text_log, " | "))
-- back по умолчанию: меню без своей кнопки всё равно имеет «← Выход»,
-- тап работает как крестик шапки (close_callback)
local closed25 = nil
local mcl25 = MenuCards:new{ title = "Т", item_table = {
        { text = "К", callback = function() end } } }
mcl25.close_callback = function() closed25 = true end
mcl25:paint()
check("menu: «← Выход» у каждого меню, работает как close_callback",
    #mcl25._toggle_zones == 1 and mcl25._toggle_zones[1].id == 4
        and mcl25:handle_tap(5, 5) and closed25 == true)
check("menu: у нового виджета свой пул (если список не передал общий)",
    mt25._cover_pool ~= mc25._cover_pool)
local shared25 = {}
local ms25 = MenuCards:new{ title = "Т", item_table = {
        { text = "К", card = { cover_id = "s1" }, callback = function() end } },
    card_page_pool = shared25,
    card_page_fetch = function() return "S1" end }
ms25:paint()
check("menu: card_page_pool — байты складываются в переданный пул",
    shared25.s1 == "S1" and ms25._blocks[1].item.card.image_data == "S1")
end -- do (e2)

-- e3) скетч пользователя (нижняя строка карточки, v1.5): слоты ФИКСИРОВАННОЙ
-- ширины — [↓ скачана / плейсхолдер][✓ актуальна / ! на сервере новее /
-- плейсхолдер], дата, разница объёма; полоса прогресса — 5 px, поднята
do
local MenuSketch = require("koshim.menu")
for i = 1, #mock_state.draw_text_log do mock_state.draw_text_log[i] = nil end
for i = 1, #mock_state.fill_log do mock_state.fill_log[i] = nil end
local msk25 = MenuSketch:new{ title = "Т", item_table = {
    { text = "Название", callback = function() end, card = {
        author = "Автор", badges = "завершена | читаю | куплено",
        date = "05.03.26", downloaded = true, synced = true,
        size_label = "+80,00к зн.", progress = 42 } },
    { text = "Не синк", callback = function() end, card = {
        author = "Другой", date = "01.01.25", downloaded = true,
        synced = false, new_chapters = true } },
    { text = "Нет слота", callback = function() end, card = {
        author = "Третий", date = "02.02.25" } },
} }
msk25:paint()
local marks25, excl25, arrows25 = 0, 0, 0
local seen_date25, seen_badge25, seen_author25, seen_size25 = false, false, false, false
for _, v in ipairs(mock_state.draw_text_log) do
    if v == "✓" then marks25 = marks25 + 1
    elseif v == "!" then excl25 = excl25 + 1
    elseif v == "↓" then arrows25 = arrows25 + 1 end
    if v == "05.03.26" then seen_date25 = true end
    if v == "завершена | читаю | куплено" then seen_badge25 = true end
    if v == "Автор" then seen_author25 = true end
    if v == "+80,00к зн." then seen_size25 = true end
end
local bars25, holes25 = 0, 0
for _, r in ipairs(mock_state.fill_log) do
    if r.h == 5 and r.w > 9 then bars25 = bars25 + 1 end -- полоса: подложка+заливка
    if r.w == 9 and r.h == 9 then holes25 = holes25 + 1 end -- плейсхолдеры слотов
end
check("cards: слоты ↓/✓/!/плейсхолдер, «|»-статусы, ±к зн., полоса 5px",
    arrows25 == 2 and marks25 == 1 and excl25 == 1 and holes25 == 2
        and bars25 == 2 and seen_date25 and seen_badge25 and seen_author25
        and seen_size25,
    arrows25 .. "/" .. marks25 .. "/" .. excl25 .. "/" .. holes25 .. "/"
        .. bars25 .. "/" .. tostring(seen_date25) .. "/"
        .. tostring(seen_badge25) .. "/" .. tostring(seen_size25))
-- п.7: короткое название — автор поджат вверх на одну строку шрифта
local function author_y_for(title)
    for i = 1, #mock_state.draw_text_pos do mock_state.draw_text_pos[i] = nil end
    local m = MenuSketch:new{ title = "Т", item_table = {
        { text = title, callback = function() end,
          card = { author = "Автор", downloaded = true } } } }
    m:paint()
    for _, r in ipairs(mock_state.draw_text_pos) do
        if r.text == "Автор" then return r.y end
    end
    return nil
end
local line_h25 = mock_host.font_height()
local y_short25 = author_y_for("Короткий")
-- 74 символа: две строки по точной мере (text_width мока — 14 px/символ,
-- строка вмещает 40), автор на второй строке; прежний титул в 180 символов
-- после точной меры не оставлял автору места вовсе (теперь guard его
-- честно прячет) — тесту нужен случай «влезает ровно в две строки»
local y_long25 = author_y_for(string.rep("Очень длинное название ", 3) .. "конец")
check("cards: п.7 — короткое название: автор поджат вверх ровно на строку",
    y_short25 ~= nil and y_long25 ~= nil
        and (y_long25 - y_short25) == line_h25,
    tostring(y_short25) .. "/" .. tostring(y_long25) .. "/" .. tostring(line_h25))
-- простой вид (претензия 2026-12-20): карточка без источников обложки —
-- текст от левого поля, плейсхолдер обложки не рисуется
local function title_x_for(cover_id)
    for i = 1, #mock_state.draw_text_pos do mock_state.draw_text_pos[i] = nil end
    local m = MenuSketch:new{ title = "Т", item_table = {
        { text = "Название", callback = function() end,
          card = cover_id and { cover_id = cover_id, author = "А" }
              or { author = "А" } } } }
    m:paint()
    for _, r in ipairs(mock_state.draw_text_pos) do
        if r.text == "Название" then return r.x end
    end
    return nil
end
local x_nocover25 = title_x_for(nil)
local x_cover25 = title_x_for("c1")
check("cards: простой вид — текст от левого поля, с обложкой — правее",
    x_nocover25 == ui25.MARGIN and x_cover25 ~= nil
        and x_cover25 > x_nocover25,
    tostring(x_nocover25) .. "/" .. tostring(x_cover25))
-- ФИКС «наезжания текста» (окно скачанных книг, жалоба 2026-12-22):
-- 1) статусы и card.lines больше НЕ на одной строке (раньше бейджи
--    «завершена | читаю | куплено» рисовались ПОВЕРХ «глав: N» — курсор
--    после бейджей не сдвигался, а lines есть только у скачанных);
-- 2) нижняя строка: дата в левой половине, «±к зн.» в правой — боксы не
--    перекрываются при любой длине;
-- 3) строки, не влезающие до нижней полосы слотов, не рисуются вовсе.
do
for i = 1, #mock_state.draw_text_pos do mock_state.draw_text_pos[i] = nil end
local mo25 = MenuSketch:new{ title = "Т", item_table = {
    { text = "Понятная история", callback = function() end,
      card = { author = "Кто-то ОченьДлиннофамильный",
               badges = "онгоинг | читаю | цена: 149 руб.",
               lines = { "глав: 812", "синх. 20.12.26" },
               date = "20.12.26", downloaded = true, synced = true,
               size_label = "+80,00к зн.", progress = 42 } },
} }
mo25:paint()
local pos25 = {}
local function where25(text)
    for _, r in ipairs(mock_state.draw_text_pos) do
        if r.text == text then return r end
    end
    return nil
end
local b25 = where25("онгоинг | читаю | цена: 149 руб.")
local l125 = where25("глав: 812")
local l225 = where25("синх. 20.12.26")
local d25 = where25("20.12.26")
local s25 = where25("+80,00к зн.")
local bottom25 = mo25._blocks[1].y1 - line_h25 - 14 -- верх нижней полосы
local seg25 = {}
if b25 then seg25[#seg25 + 1] = "badges@" .. b25.y end
if l125 then seg25[#seg25 + 1] = "lines1@" .. l125.y end
if l225 then seg25[#seg25 + 1] = "lines2@" .. l225.y end
check("cards: статусы и «глав/синх» — РАЗНЫЕ строки, ни одна не лезет в слоты",
    b25 ~= nil and l125 ~= nil and b25.y ~= l125.y
        and b25.y + line_h25 <= bottom25 and l125.y + line_h25 <= bottom25
        and l225 == nil, -- «синх. …» после статусов и «глав» уже не влезает
    table.concat(seg25, " ") .. " bottom=" .. tostring(bottom25))
check("cards: дата и «±к зн.» — лево/право, боксы нижней строки без пересечений",
    d25 ~= nil and s25 ~= nil and d25.x + d25.w <= s25.x,
    tostring(d25 and d25.x + d25.w) .. "<=" .. tostring(s25 and s25.x))
-- guard автора/статусов: на объёмном названии (мера даёт 3 строки) место
-- кончается: не влезающие строки прячутся целиком, а не ложатся на слоты
for i = 1, #mock_state.draw_text_pos do mock_state.draw_text_pos[i] = nil end
local mt26 = MenuSketch:new{ title = "Т", item_table = {
    { text = string.rep("Слово", 15), callback = function() end,
      card = { author = "Автор", badges = "онгоинг",
               lines = { "глав: 5", "синх. 01.02.26" }, downloaded = true } },
} }
mt26:paint()
local a26, badge26 = where25("Автор"), where25("онгоинг")
local bottom26 = mt26._blocks[1].y1 - line_h25 - 14
local fits26 = function(r) return r ~= nil and r.y + line_h25 <= bottom26 end
check("cards: guard — не влезающие автор/статусы прячутся, не наезжают на слоты",
    fits26(a26) and (badge26 == nil or fits26(badge26)),
    tostring(a26 and a26.y) .. "/" .. tostring(badge26 and badge26.y)
        .. " bottom=" .. tostring(bottom26))
end -- do (фикс наездов)
end -- do (e3)

-- e) main.lua: книга в списках (цикл/подборка/автор) = общая карточка
-- cardForWork (класс плагина — author_today.lua; main.lua — дескриптор
-- загрузки { name, title, init, show } без методов меню)
local AuthorToday25 = require("author_today")
local plugin25 = AuthorToday25:new()
local row25 = plugin25:workRowCardItem(
    { id = 1, title = "Книга", author = "Автор", size = 100000 }, nil, false)
check("main: карточка книги из списка — cardForWork, простой вид без обложки",
    row25.text == "Книга" and type(row25.card) == "table"
        and row25.card.cover_id == nil and row25.card.cover_url == nil
        and row25.card.cover_path == nil
        and row25.card.author == "Автор"
        and type(row25.callback) == "function",
    tostring(row25.card))

-- f) вид библиотеки сохраняется и восстанавливается
local lib25 = plugin25:ensureLibraryState()
lib25.filter_status = "ongoing"
lib25.sort = "title"
plugin25:saveLibraryView()
local saved25 = Storage:read("library_view")
check("main: вид библиотеки записан",
    saved25 and saved25.filter_status == "ongoing" and saved25.sort == "title")
local lib2_25 = AuthorToday25:new():ensureLibraryState()
check("main: вид библиотеки восстановлен в новом экземпляре",
    lib2_25.filter_status == "ongoing" and lib2_25.sort == "title")

-- f2) вид-карточки: переключение вида, сохранение, пункты с обложкой
do
local plugin_f2 = AuthorToday25:new()
local lib25 = plugin_f2:ensureLibraryState()
lib25.view = "cards"
plugin_f2:saveLibraryView()
check("main: вид-карточки сохраняется",
    (Storage:read("library_view") or {}).view == "cards")
Storage:write("library_cache", { works = {
    { id = 501, title = "Онгоинг", authorFIO = "Автор", inLibraryState = "Reading" },
    { id = 502, title = "Прочитано", authorFIO = "Другой автор",
      inLibraryState = "Finished" },
}, cached_at = os.time() })
Storage:write("library_view", { view = "list" })
local list_items25 = AuthorToday25:new():buildLibraryListItems()
check("библиотека: вид «список» — ТА ЖЕ карточка без обложки и плейсхолдера",
    #list_items25 == 2 and type(list_items25[1].card) == "table"
        and list_items25[1].card.cover_id == nil
        and list_items25[1].card.cover_url == nil
        and list_items25[1].card.cover_path == nil
        and list_items25[1].card.author == "Автор"
        and tostring(list_items25[1].card.badges):find("читаю", 1, true) ~= nil)
Storage:write("library_view", { view = "cards" })
local card_rows25 = AuthorToday25:new():buildLibraryListItems()
check("библиотека: вид «карточки» — поле card (ключ+адрес обложки) у каждой",
    #card_rows25 == 2 and type(card_rows25[1].card) == "table"
        and card_rows25[1].card.cover_id == "501"
        and card_rows25[1].card.cover_url == nil -- адрес появится после синка
        and card_rows25[1].card.author == "Автор"
        and tostring(card_rows25[1].card.badges):find("читаю", 1, true) ~= nil
        and card_rows25[1].text == "Онгоинг"
        and type(card_rows25[1].callback) == "function")
Storage:write("library_view", {})
check("библиотека: подпись переключателя вида — «Вид: список» в списке",
    AuthorToday25:new():libraryViewToggleLabel():find("Вид: список", 1, true) ~= nil)
Storage:write("library_view", { view = "cards" })
check("библиотека: подпись переключателя — «Вид: обложки» в карточках",
    AuthorToday25:new():libraryViewToggleLabel():find("Вид: обложки", 1, true) ~= nil)
Storage:write("library_view", {})
end -- do (f2)

-- f3) локальный запасной источник обложки карточки (регрессия
-- «картинки пропали у модуля AT»: у старых записей кеша библиотеки не
-- было cover_url — страница из 4 карточек докачивала на устройстве
-- только 2–3): ATCovers.fetch_card читает cover.img скачанной книги
-- без сети и пишет каждый отказ в журнал (at_covers: …)
do
local jpeg_f3 = "\255\216\255\224\0\16JFIF\0\1\1\1\0\96\0\0\0\0"
local ATCovers_f3 = require("ATCovers")
Storage:saveWork({ id = 503, title = "Локальная", author = "Автор Три",
    path = TMP .. "/503.fb2", chapters = { { id = 1 } } })
Storage:ensureDir(Storage:getWorkCacheDir("503"))
Storage:writeFile(Storage:getWorkCacheDir("503") .. "/cover.img", jpeg_f3)
Storage:write("library_cache", { works = {
    { id = 503, title = "Локальная", authorFIO = "Автор Три",
      inLibraryState = "Reading", isFinished = true },
}, cached_at = os.time() })
Storage:write("library_view", { view = "cards" })
local card_f3 = AuthorToday25:new():buildLibraryListItems()[1]
check("обложки: карточке скачанной книги прокинут cover_path без адреса",
    card_f3.card and card_f3.card.cover_path ~= nil
        and card_f3.card.cover_url == nil)
check("обложки: fetch_card отдаёт локальные байты без сети",
    ATCovers_f3.fetch_card(card_f3.card) == jpeg_f3)
check("обложки: fetch_card без адреса и файла — nil (пул рисует заглушку)",
    ATCovers_f3.fetch_card({ cover_id = "599" }) == nil)
Storage:removeWork(503)
Storage:write("library_view", {})
end -- do (f3)

-- f4) удачная сетевая докачка для скачанной книги БЕЗ cover.img —
-- fetch_card сохраняет байты в cover.img (следующая сессия рисует
-- обложку без сети; журнал 2026-12-20 00:05: DNS не разрешает
-- cm.author.today, локальные обложки — единственный живой источник)
do
local ATCovers_f4 = require("ATCovers")
local ATClient_f4 = require("AuthorTodayClient")
local jpeg_f4 = "\255\216\255\224\0\16JFIF\0\1\1\1\0\96\0\0\0\0"
Storage:saveWork({ id = 504, title = "Из сети", author = "Автор Четыре",
    path = TMP .. "/504.fb2", chapters = { { id = 1 } } })
Storage:write("library_cache", { works = {
    { id = 504, title = "Из сети", authorFIO = "Автор Четыре",
      inLibraryState = "Reading", isFinished = true,
      coverUrl = "https://cm.author.today/x.jpg" },
}, cached_at = os.time() })
Storage:write("library_view", { view = "cards" })
local real_download_f4 = ATClient_f4.downloadImage
ATClient_f4.downloadImage = function(self, url)
    return { ok = true, data = jpeg_f4, mime = "image/jpeg", converted = false }
end
local card_f4 = AuthorToday25:new():buildLibraryListItems()[1]
check("обложки: cover_path у скачанной книги без cover.img",
    card_f4.card and card_f4.card.cover_path ~= nil
        and card_f4.card.cover_url ~= nil)
check("обложки: fetch_card вернул сетевые байты",
    ATCovers_f4.fetch_card(card_f4.card) == jpeg_f4)
check("обложки: сетевые байты сохранены в cover.img",
    Storage:readFile(card_f4.card.cover_path) == jpeg_f4)
ATClient_f4.downloadImage = real_download_f4
Storage:removeWork(504)
Storage:write("library_view", {})
end -- do (f4)

-- f5) карточка по претензиям 2026-12-20: статусы ОДНОЙ строкой через «|»,
-- финансовый индикатор = куплено / цена покупки / бесплатно (не «бесплатно»
-- всем!), разница объёма «+80,00к зн.»
do
Storage:saveWork({ id = 505, title = "Статусная", author = "Автор Пять",
    path = TMP .. "/505.fb2", chapters = { { id = 1 } },
    is_paid = true, price = 149, last_sync = os.time(),
    last_modification_time = "2026-12-01T10:00:00Z" })
Storage:saveWork({ id = 506, title = "Свежая на сервере",
    author = "Автор Шесть", path = TMP .. "/506.fb2",
    chapters = { { id = 1, textLength = 100000 } },
    is_paid = false, price = 0, last_sync = os.time(),
    last_modification_time = "2026-12-01T10:00:00Z" })
Storage:saveWork({ id = 508, title = "Купленная", author = "Автор Восемь",
    path = TMP .. "/508.fb2", chapters = { { id = 1 } },
    is_paid = false, price = 249, last_sync = os.time(),
    last_modification_time = "2026-12-01T10:00:00Z" })
Storage:write("library_cache", { works = {
    { id = 505, title = "Статусная", authorFIO = "Автор Пять",
      inLibraryState = "Reading", isFinished = true, size = 100000,
      lastUpdateTime = "2026-12-01T10:00:00Z" },
    { id = 506, title = "Свежая на сервере", authorFIO = "Автор Шесть",
      inLibraryState = "Saved", isFinished = false, size = 180000,
      lastUpdateTime = "2026-12-11T10:00:00Z" },
    { id = 507, title = "Не скачана", authorFIO = "Автор Семь",
      isFinished = nil },
    { id = 508, title = "Купленная", authorFIO = "Автор Восемь",
      inLibraryState = "Reading", isFinished = true },
    { id = 509, title = "Цена с сервера", authorFIO = "Автор Девять",
      isFinished = true, price = 99 },
}, cached_at = os.time() })
Storage:write("library_view", { view = "cards" })
local by_title_f5 = {}
for _, it in ipairs(AuthorToday25:new():buildLibraryListItems()) do
    if it.card then by_title_f5[tostring(it.text)] = it.card end
end
check("обложки: статусы одной строкой через | (завершена|читаю|цена)",
    by_title_f5["Статусная"].badges == "завершена | читаю | цена: 149 руб.",
    tostring(by_title_f5["Статусная"].badges))
check("обложки: изначально бесплатная — «бесплатно» (price=0)",
    by_title_f5["Свежая на сервере"].badges == "онгоинг | отложено | бесплатно",
    tostring(by_title_f5["Свежая на сервере"].badges))
check("обложки: купленная платная — «куплено» (is_paid=false, price>0)",
    by_title_f5["Купленная"].badges == "завершена | читаю | куплено",
    tostring(by_title_f5["Купленная"].badges))
check("обложки: не купленная платная — ЦЕНА ПОКУПКИ от сервера",
    by_title_f5["Цена с сервера"].badges == "завершена | цена: 99 руб.",
    tostring(by_title_f5["Цена с сервера"].badges))
check("обложки: у не скачанной без данных о цене слота денег нет",
    by_title_f5["Не скачана"].badges == nil
        and by_title_f5["Не скачана"].downloaded == false)
check("обложки: разница объёма — +80,00к зн. (масштаб как у sizeLabel)",
    by_title_f5["Свежая на сервере"].size_label == "+80,00к зн.",
    tostring(by_title_f5["Свежая на сервере"].size_label))
check("обложки: объёмы совпали — слот разницы пуст",
    by_title_f5["Статусная"].size_label == nil)
check("обложки: слоты синка — ✓ актуальная, ! сервер новее, ↓ у скачанных",
    by_title_f5["Статусная"].downloaded == true
        and by_title_f5["Статусная"].synced == true
        and by_title_f5["Свежая на сервере"].new_chapters == true
        and by_title_f5["Свежая на сервере"].synced == false)
Storage:removeWork(505)
Storage:removeWork(506)
Storage:removeWork(508)
Storage:write("library_view", {})
end -- do (f5)

-- f6) претензии 2026-12-20: окно «Сортировка» — параметры в своих вложенных
-- окнах; фильтры (статус/форма/жанр) переехали сюда из меню библиотеки;
-- «На главную» убрана; вид списков с сайта (row_list_view)
do
local sort_items25 = AuthorToday25:new():buildSortItems()
local texts25 = {}
for _, it in ipairs(sort_items25) do texts25[tostring(it.text)] = it end
check("сортировка: Ключ/Направление/Статус/Форма/Жанр — вложенные окна",
    texts25["Ключ: по последним прочитанным"] ~= nil
        and type(texts25["Ключ: по последним прочитанным"].callback) == "function"
        and texts25["Направление: по убыванию"] ~= nil
        and texts25["Статус: все"] ~= nil
        and texts25["Форма: любая"] ~= nil
        and texts25["Жанр: любой"] ~= nil,
    tostring(#sort_items25))
local radio_inside25 = false
for _, it in ipairs(sort_items25) do
    if tostring(it.text):find("●", 1, true) then radio_inside25 = true end
end
check("сортировка: радиострок в самом окне больше нет (каждое — в своём окне)",
    radio_inside25 == false)
local lib_rows25 = AuthorToday25:new():buildLibraryItems()
local moved25, polka25, na_glavnuyu25 = true, false, false
for _, it in ipairs(lib_rows25) do
    local t = tostring(it.text or "")
    if t:find("Сортировка:", 1, true) or t:find("Статус: ", 1, true)
        or t:find("Форма: ", 1, true) or t:find("Жанр: ", 1, true) then
        moved25 = false
    end
    if t:find("Полка: ", 1, true) then polka25 = true end
    if t:find("На главную", 1, true) then na_glavnuyu25 = true end
end
check("библиотека: строк сортировки/фильтров больше нет, полка осталась",
    moved25 and polka25 and not na_glavnuyu25)
check("списки сайта: вид по умолчанию — простой (та же карточка без обложки)",
    AuthorToday25:new():rowListView() == "list"
        and AuthorToday25:new():rowViewToggleLabel() == "Вид: список")
Storage:write("row_list_view", "cards")
check("списки сайта: подпись «Вид: обложки» после переключения",
    AuthorToday25:new():rowViewToggleLabel() == "Вид: обложки")
local row_card25 = plugin25:workRowCardItem(
    { id = 42, title = "Ряд", author = "Автор Ряда",
      cover_url = "https://cm.author.today/x.jpg", isFinished = false,
      inLibraryState = "Reading" }, "2. ", true)
check("списки сайта: карточка строки — обложка, префикс порядка, статусы «|»",
    row_card25.text == "2. Ряд"
        and row_card25.card.cover_id == "42"
        and row_card25.card.cover_url == "https://cm.author.today/x.jpg"
        and tostring(row_card25.card.badges):find("|", 1, true) ~= nil)
Storage:write("row_list_view", {})
end -- do (f6)
local lib_menu25 = AuthorToday25:new():buildLibraryItems()
local mass_marks25 = false
for _, it in ipairs(lib_menu25) do
    local t = tostring(it.text or "")
    if t:find("Отметить показанные", 1, true) or t:find("Снять все отметки", 1, true) then
        mass_marks25 = true
    end
end
check("библиотека: массовые отметки («Отметить показанные», «Снять все отметки») убраны",
    mass_marks25 == false)

-- g) скачанные книги — карточки, как во всех списках (претензия 2026-12-20)
Storage:saveWork({ id = 777, title = "Скачанная", author = "Писатель",
    path = "/tmp/x.fb2", in_library_state = "Reading",
    chapters = { { id = 1 }, { id = 2 }, { id = 3 } },
    pushed_percent = 42.4, last_sync = 1764000000 })
Storage:write("row_list_view", "list")
local dl25 = plugin25:buildDownloadedItems()
local dl_row = dl25[#dl25]
check("main: скачанная книга — карточка простого вида с манифестными строками",
    dl_row.text == "Скачанная" and type(dl_row.card) == "table"
        and dl_row.card.cover_id == nil and dl_row.card.cover_url == nil
        and dl_row.card.author == "Писатель"
        and dl_row.card.downloaded == true
        and type(dl_row.card.lines) == "table"
        and tostring(dl_row.card.lines[1]):find("глав: 3", 1, true) ~= nil
        and dl_row.card.progress == 42
        and type(dl_row.callback) == "function",
    tostring(dl_row.card and dl_row.card.lines))
Storage:write("row_list_view", {})
Storage:removeWork(777)

-- g2) сортировка скачанных книг (требование 2026-12-22: окно скачанных
-- обязано сортироваться, как в библиотеке) + окно «Ключ/Направление»
do
Storage:removeWork(901) Storage:removeWork(902) Storage:removeWork(903)
Storage:saveWork({ id = 901, title = "Азбука", author = "Бета",
    path = "/tmp/901.fb2", last_sync = "2026-01-05T10:00:00Z",
    last_modification_time = "2026-01-01T00:00:00Z",
    chapters = { { id = 1 } } })
Storage:saveWork({ id = 902, title = "Ясно", author = "Альфа",
    path = "/tmp/902.fb2", last_sync = "2026-03-05T10:00:00Z",
    last_modification_time = "2026-03-01T00:00:00Z",
    chapters = { { id = 1 } } })
Storage:saveWork({ id = 903, title = "Борзая", author = "Вега",
    path = "/tmp/903.fb2", last_sync = "2026-02-05T10:00:00Z",
    last_modification_time = "2026-02-01T00:00:00Z",
    chapters = { { id = 1 } } })
Storage:write("downloaded_sort", {})
local sort_pos = function()
    local pos = {}
    for i, it in ipairs(plugin25:buildDownloadedItems()) do
        pos[it.text] = i
    end
    return pos
end
local p26 = sort_pos()
check("sort: скачанные дефолт — по автору А→Я (как listWorks раньше)",
    p26["Ясно"] < p26["Азбука"] and p26["Азбука"] < p26["Борзая"],
    string.format("%d/%d/%d", p26["Ясно"], p26["Азбука"], p26["Борзая"]))
Storage:write("downloaded_sort", { key = "title", dir = "desc" })
p26 = sort_pos()
check("sort: «по названию» по убыванию — Я→А",
    p26["Ясно"] < p26["Борзая"] and p26["Борзая"] < p26["Азбука"])
Storage:write("downloaded_sort", { key = "synced" })
p26 = sort_pos()
check("sort: «по дате синхронизации» — дефолт по убыванию, новые сверху",
    p26["Ясно"] < p26["Борзая"] and p26["Борзая"] < p26["Азбука"])
Storage:write("downloaded_sort", { key = "updated", dir = "asc" })
p26 = sort_pos()
check("sort: «по дате обновления на сервере» по возрастанию — старые сверху",
    p26["Азбука"] < p26["Борзая"] and p26["Борзая"] < p26["Ясно"])
local sort_dlg26 = plugin25:buildListSortItems("downloaded_sort", {
    { value = "author",  label = "по автору" },
    { value = "title",   label = "по названию" },
    { value = "updated", label = "по дате обновления на сервере" },
    { value = "synced",  label = "по дате синхронизации" } })
check("sort: окно «Сортировка» — «Ключ/Направление» с текущими подписями",
    #sort_dlg26 == 2
        and sort_dlg26[1].text == "Ключ: по дате обновления на сервере"
        and sort_dlg26[2].text == "Направление: по возрастанию",
    tostring(sort_dlg26[1] and sort_dlg26[1].text) .. " / "
        .. tostring(sort_dlg26[2] and sort_dlg26[2].text))
Storage:write("downloaded_sort", {})
Storage:removeWork(901) Storage:removeWork(902) Storage:removeWork(903)
end -- do (g2: сортировка скачанных)

-- g3) desktopreg: саморегистрация в desktop view.json (требование
-- 2026-12-22: приложение само прописывает имя+иконку и ПРОВЕРЯЕТ наличие)
do
local vjson27 = TMP .. "/view_unit.json"
local backup27 = vjson27 .. ".backup-ruslibrary"
local sbin27 = TMP .. "/sbin_unit/ruslibrary.app"
local DesktopReg27 = require("desktopreg")
DesktopReg27.view_json_path_override = vjson27
DesktopReg27.system_bin_path_override = sbin27
DesktopReg27.exec_dir_override = "/mnt/ext1/applications/ruslibrary"
local jdecode27 = require("yb_json").decode
local function put27(text)
    local f = io.open(vjson27, "wb") f:write(text) f:close()
end
local function body27() return readFile(vjson27) end
-- 1) файла нет → минимальный конфиг с записью и ярлыком, verify прошёл;
--    прошивка без view.json = без плиточного десктопа → создан и
--    system/bin-вход (запасной вход в меню приложений)
os.remove(vjson27) os.remove(backup27) os.remove(sbin27)
local r27 = DesktopReg27.ensure_registered()
local cfg27 = body27() and jdecode27(body27())
local sbin_body27 = readFile(sbin27)
check("desktopreg: нет view.json — создан минимальный, запись+ярлык, verify ok",
    r27.status == "absent" and type(cfg27) == "table"
        and cfg27.applications.U_RusLibrary.path
            == "/mnt/ext1/applications/ruslibrary.app"
        and cfg27.applications.U_RusLibrary.title == "Rus.Library"
        and cfg27.applications.U_RusLibrary.icon.path
            == "applications/ruslibrary/icon.bmp"
        and cfg27.applications.U_RusLibrary.focused_icon.path
            == "applications/ruslibrary/icon_focused.bmp"
        and cfg27.view.groups[1].apps[1] == "U_RusLibrary"
        and DesktopReg27.verify() == true
        and sbin_body27 ~= nil
        and sbin_body27:find("^#!/bin/sh") ~= nil
        and sbin_body27:find("exec /mnt/ext1/applications/ruslibrary%.app",
                              1, false) ~= nil
        and sbin_body27:find("\r", 1, true) == nil,
    tostring(r27.status) .. "/" .. tostring(r27.message)
        .. "/sbin=" .. tostring(sbin_body27 ~= nil))
-- 1b) байты конфига — формат прошивки (образец с устройства, 2026-12-23):
--     только LF (ни одного CR), отступ табуляцией, ключи записи в порядке
--     рабочего образца (focused_icon → path → icon → title), иконки
--     относительные, «object path» — однострочники, файл кончается «}\n»
local bytes1b = body27()
local p_fi = bytes1b:find(
    '"focused_icon": { "path": "applications/ruslibrary/icon_focused.bmp" }',
    1, true)
local p_pa = bytes1b:find(
    '"path": "/mnt/ext1/applications/ruslibrary.app"', 1, true)
local p_ic = bytes1b:find(
    '"icon": { "path": "applications/ruslibrary/icon.bmp" }', 1, true)
local p_ti = bytes1b:find('"title": "Rus.Library"', 1, true)
check("desktopreg: байты — только LF, табы, порядок ключей рабочего образца",
    bytes1b:find("\r", 1, true) == nil
        and bytes1b:find("\t\t\"U_RusLibrary\": {", 1, true) ~= nil
        and p_fi ~= nil and p_pa ~= nil and p_ic ~= nil and p_ti ~= nil
        and p_fi < p_pa and p_pa < p_ic and p_ic < p_ti
        and bytes1b:sub(-2) == "}\n",
    "CR=" .. tostring(bytes1b:find("\r", 1, true) ~= nil)
        .. " fi/pa/ic/ti=" .. tostring(p_fi) .. "/" .. tostring(p_pa)
        .. "/" .. tostring(p_ic) .. "/" .. tostring(p_ti))
-- 2) идемпотентность: повтор — ok, файл бит-в-бит тот же; записей PB_* в
--    конфиге нет (десктоп не подтверждён) → system/bin-вход СОХРАНЁН
--    (на старой прошивке он и нужен; иначе первый же повтор удалил бы
--    то, что создал первый запуск)
local bytes27 = body27()
local r27b = DesktopReg27.ensure_registered()
check("desktopreg: повторный запуск — ok, файл не переписывался",
    r27b.status == "ok" and body27() == bytes27
        and readFile(sbin27) ~= nil)
-- 3) живой конфиг с PB-приложениями и _comment: нас добавили, чужое цело,
--    мы в первой группе, бэкап исходника появился
os.remove(vjson27) os.remove(backup27)
put27('{\n  "version": "8",\n  "applications": {\n    "_comment": '
    .. '["Fields", "U_ must prefix"],\n    "PB_Calc": { "title": "User calculator" }\n  },'
    .. '\n  "view": { "groups": ['
    .. '{ "title": "@General", "sort": "title", "apps": ["PB_AudioBooks", "PB_Calc"] },'
    .. '{ "title": "@Games", "apps": ["PB_Chess"] } ] }\n}\n')
local r27c = DesktopReg27.ensure_registered()
local cfg27c = jdecode27(body27())
check("desktopreg: живой конфиг — мы добавлены, чужое цело, бэкап есть",
    r27c.status == "registered"
        and cfg27c.applications.PB_Calc.title == "User calculator"
        and cfg27c.applications._comment[2] == "U_ must prefix"
        and cfg27c.applications.U_RusLibrary.title == "Rus.Library"
        and cfg27c.view.groups[1].apps[3] == "U_RusLibrary"
        and cfg27c.view.groups[2].apps[1] == "PB_Chess"
        and readFile(backup27) ~= nil
        and readFile(sbin27) == nil,
    tostring(r27c.status) .. "/" .. tostring(r27c.message)
        .. "/sbin удалён=" .. tostring(readFile(sbin27) == nil))
-- 4) stale запись (относительный путь старого формата, нет focused_icon)
--    → обновлена на правильную; повторная правка БЭКАП НЕ затирает
--    (он про исходное состояние)
os.remove(backup27)
put27('{"applications":{"U_RusLibrary":{"path":"old/app","title":"Old"}},'
    .. '"view":{"groups":[{"title":"@General","apps":["U_RusLibrary"]}]}}')
local r27d = DesktopReg27.ensure_registered()
local cfg27d = jdecode27(body27())
check("desktopreg: stale запись — обновлена (updated), verify ok",
    r27d.status == "updated"
        and cfg27d.applications.U_RusLibrary.path
            == "/mnt/ext1/applications/ruslibrary.app"
        and cfg27d.applications.U_RusLibrary.focused_icon.path
            == "applications/ruslibrary/icon_focused.bmp"
        and DesktopReg27.verify() == true,
    tostring(r27d.status))
-- 4b) миграция байт-в-байт в формат прошивки: в переписанном файле нет
--     ни одного CR, ключи записи — в порядке образца
local bytes4b = body27()
local q_fi = bytes4b:find('"focused_icon"', 1, true)
local q_pa = bytes4b:find('"path"', 1, true)
local q_ic = bytes4b:find('"icon"', 1, true)
local q_ti = bytes4b:find('"title"', 1, true)
check("desktopreg: переписанный файл — LF без CR, порядок ключей образца",
    bytes4b:find("\r", 1, true) == nil
        and q_fi ~= nil and q_pa ~= nil and q_ic ~= nil and q_ti ~= nil
        and q_fi < q_pa and q_pa < q_ic and q_ic < q_ti,
    "CR=" .. tostring(bytes4b:find("\r", 1, true) ~= nil))
-- 5) битый JSON — файл НЕ тронут
put27('{"applications": { БИТЫЙ')
local broken27 = body27()
local r27e = DesktopReg27.ensure_registered()
check("desktopreg: битый конфиг — corrupt, байты не изменились",
    r27e.status == "corrupt" and body27() == broken27)
-- 6) ЧУЖОЙ system/bin-файл при подтверждённом десктопе (PB_* есть):
--    не наш — не трогаем, регистрация при этом штатно завершается
local foreign27 = "#!/bin/sh\n# чужой скрипт — не наш\nexec /bin/true \"$@\"\n"
local f27 = io.open(sbin27, "wb") f27:write(foreign27) f27:close()
put27('{"applications":{"PB_Calc":{"title":"c"},'
    ..'"U_RusLibrary":{"path":"old/app","title":"Old"}},'
    ..'"view":{"groups":[{"title":"@General","apps":["U_RusLibrary"]}]}}')
local r27f = DesktopReg27.ensure_registered()
check("desktopreg: чужой system/bin — не тронут при подтверждённом десктопе",
    r27f.status == "updated" and readFile(sbin27) == foreign27,
    tostring(r27f.status))
-- 7) идемпотентный ok при подтверждённом десктопе — тот же отказ
local r27g = DesktopReg27.ensure_registered()
check("desktopreg: ok + подтверждённый десктоп — чужой system/bin цел",
    r27g.status == "ok" and readFile(sbin27) == foreign27,
    tostring(r27g.status))
-- 8) форма РЕАЛЬНОГО view.json 6.x: applications — только _comment и U_*,
--    имена PB_* живут в ЯРЛЫКАХ групп; наш файл (байт-в-бит скрипт v14)
--    удаляется и в этой форме
local ours27 = [[
#!/bin/sh
# system/bin-вход universal-пакета Rus.Library (как system_koreader.app у
# KOReader: system/bin/koreader.app -> applications/koreader.app). Прошивка
# показывает в меню приложений и system/bin/*.app, и applications/*.app —
# оба входа ведут в один лаунчер.
exec /mnt/ext1/applications/ruslibrary.app "$@"
]]
put27('{"applications":{"_comment":["x"],'
    ..'"U_RusLibrary":{"path":"old/app","title":"Old"}},'
    ..'"view":{"groups":[{"title":"@General","apps":["PB_AudioBooks","U_RusLibrary"]}]}}')
local f27b = io.open(sbin27, "wb") f27b:write(ours27) f27b:close()
local r27h = DesktopReg27.ensure_registered()
check("desktopreg: PB_* только в группах — десктоп подтверждён, наш system/bin удалён",
    r27h.status == "updated" and readFile(sbin27) == nil,
    tostring(r27h.status))
-- 8b) CRLF-вариант нашего шима (установка с Windows-копией desktopreg до
--     рантайм-гварда) тоже «наш»: сравнение по LF-нормализованным байтам —
--     при подтверждённом десктопе удаляется, как и LF-версия
local f27c = io.open(sbin27, "wb")
f27c:write((ours27:gsub("\n", "\r\n")))
f27c:close()
local r27i = DesktopReg27.ensure_registered()
check("desktopreg: CRLF-вариант нашего шима — тоже наш, удалён",
    r27i.status == "ok" and readFile(sbin27) == nil,
    tostring(r27i.status))
-- уборка и сброс оверрайдов (секция 8 пользуется своим путём)
os.remove(vjson27) os.remove(backup27) os.remove(sbin27)
DesktopReg27.view_json_path_override = nil
DesktopReg27.exec_dir_override = nil
DesktopReg27.system_bin_path_override = nil
end -- do (g3: desktopreg)

-- g4) поиск по сайту (требование 2026-12-22: «есть ли у ВСЕХ модулей
-- поиск» — у Author.Today поиска по сайту не было вовсе, только фильтр
-- по своей библиотеке)
do
local ATWebParse28 = require("ATWebParse")
local parsed28 = ATWebParse28.parseSearchWorksPage(plug("search_works_page.html"))
check("search: parseSearchWorksPage — 10 работ, поля первой строки, next_page",
    #parsed28.works == 10
        and parsed28.works[1].id == "110003"
        and parsed28.works[1].title == "Ведьмак"
        and parsed28.works[1].author == "Сахаров Василий"
        and parsed28.works[1].author_login == "avtor4"
        and parsed28.works[1].size == 584394
        and parsed28.works[1].price == 100
        and parsed28.works[1].status == "весь текст"
        and parsed28.works[1].finish_time ~= nil
        and tostring(parsed28.works[1].cover_url)
            :find("cm.author.today", 1, true) ~= nil
        and parsed28.next_page ~= nil
        and tostring(parsed28.next_page):find("page=2", 1, true) ~= nil,
    tostring(#parsed28.works) .. "/" .. tostring(parsed28.next_page))

-- клиент: страница 1 (rel=next в моке есть), кириллица и пробел в q=
-- %-кодируются; страница 2 — мок снимает rel=next, пагинация закончилась
local got28 = Client:getSiteSearchPage("ведьмак тест", 1)
local search_url28 = requests_seen[#requests_seen].url
check("search: клиент — ok, 10 работ; кириллица+пробел %-кодируются",
    got28.ok and #got28.search.works == 10 and got28.search.next_page ~= nil
        and search_url28:find("q=%%D0%%B2%%D0%%B5%%D0%%B4%%D1%%8C%%D0%%BC"
            .. "%%D0%%B0%%D0%%BA%%20%%D1%%82%%D0%%B5%%D1%%81%%D1%%82", 1, false) ~= nil,
    tostring(search_url28))
local got28b = Client:getSiteSearchPage("ведьмак", 2)
check("search: страница 2 без rel=next — next_page nil",
    got28b.ok and #got28b.search.works == 10 and got28b.search.next_page == nil)

-- пункт главного меню
local has_search28 = false
for _, it in ipairs(plugin25:buildMainMenuItems()) do
    if it.text == "Поиск" then has_search28 = true end
end
check("search: пункт «Поиск» в главном меню", has_search28)

-- окно результатов: тот же каркас, что у всех вкладок единого поиска
-- (строка запроса — первая строка; тулбар: «Вид» справа, «Фильтры» в
-- центре — сайтская сортировка параметр sorting), карточки с бейджами,
-- «Загрузить ещё»; фильтров нет — строки «Фильтры: …» не появляется
Storage:write("row_list_view", "cards")
Storage:write("site_catalog_filters", {})
Storage:write("site_search_query", "ведьмак тест")
local ok28, err28 = pcall(function() plugin25:openSearchTab("works") end)
local top28 = plugin25._menu_stack and plugin25._menu_stack[#plugin25._menu_stack]
local items28 = top28 and top28.build() or {}
check("search: вкладка «Произведения» — титул сайта, тулбар вид+фильтры, 10+1+запрос",
    ok28 and #plugin25._menu_stack > 0
        and tostring(top28.title) == "Поиск произведений"
        and top28.toggle ~= nil and top28.sort ~= nil
        and top28.sort.text == "Фильтры"
        and tostring(items28[1].text) == "Запрос: ведьмак тест"
        and #items28 == 12
        and tostring(items28[12].text):find("Загрузить ещё", 1, true) ~= nil,
    tostring(err28) .. "/" .. tostring(top28 and top28.title)
        .. "/items=" .. tostring(#items28)
        .. "/" .. tostring(top28 and top28.sort and top28.sort.text))
check("search: карточка результата — автор, обложка, «завершена» из статуса сайта",
    items28[2].card ~= nil
        and items28[2].card.author == "Сахаров Василий"
        and items28[2].card.cover_url ~= nil
        and tostring(items28[2].card.badges or ""):find("завершена", 1, true) ~= nil,
    tostring(items28[2].card and items28[2].card.author) .. "/"
        .. tostring(items28[2].card and items28[2].card.badges))
-- «Загрузить ещё»: страница 2 дописана (20 работ), пункт исчезает — конец
items28[12].callback()
local items28b = top28.build()
check("search: «Загрузить ещё» — 20 работ + запрос, пункта больше нет",
    #items28b == 21, tostring(#items28b))
plugin25:closeMenu()
Storage:write("row_list_view", {})
Storage:write("site_catalog_filters", {})
Storage:write("site_search_query", {})
end -- do (g4: поиск)

-- g5) витрина главной author.today (патч 0013): группы в порядке сайта,
-- пропуск JS-секций (спонсоры/рекомендации/«вы интересовались»), вкладки
-- «Мои предпочтения»/«Все книги» в центре тулбара вместо «Сортировки»,
-- списки групп без сортировки как бы её ни просили
do
    -- ATWebParse5 объявлен в чужом do-блоке — здесь свой require
    local ATWebParse_vt = require("ATWebParse")
    local sc_html = plug("showcase_homepage.html")
    local sc = ATWebParse_vt.parseShowcase(sc_html)
    local sc_titles = {}
    for _, g in ipairs(sc.groups) do
        sc_titles[#sc_titles + 1] = g.title
    end
    check("vt: парсер — 7 групп в порядке сайта, вкладки есть",
        sc.tabs == true and #sc.groups == 7
            and table.concat(sc_titles, "|") == "Популярное|Горячие новинки"
                .. "|Последние обновления|Бестселлеры 🌟|Новые поступления"
                .. "|Что сейчас читают|Читателям нравится",
        table.concat(sc_titles, "|"))
    check("vt: ссылки «показать все» — декодированы, у «Бестселлеров» нет",
        sc.groups[1].show_all == "/work/genre?sorting=popular"
            and sc.groups[2].show_all == "/work/genre?pub=3&sorting=popular"
            and sc.groups[5].show_all == "/work/genre?sorting=recent&pub=2"
            and sc.groups[4].show_all == nil,
        tostring(sc.groups[1].show_all) .. "/" .. tostring(sc.groups[4].show_all))
    local sc_card = sc.groups[1].works[1]
    check("vt: карточка — id/название(&quot;)/авторы(x2)/обложка(&amp;)/эксклюзив",
        sc_card.id == 706090
            and sc_card.title == "Наследник \"уровня XIV\""
            and sc_card.author == "Андрей Еслер, Сириус Дрейк"
            and tostring(sc_card.cover_url):find("width=153&height=200", 1, false)
                ~= nil
            and sc_card.exclusive == "Эксклюзив"
            and sc.groups[1].works[2].exclusive == nil,
        tostring(sc_card.title) .. "/" .. tostring(sc_card.author))
    check("vt: JS-секции (спонсоры/рекомендации/интересовались) — мимо",
        #sc.groups == 7
            and sc.groups[1].subtitle ~= nil
            and sc.groups[3].subtitle ~= nil,
        tostring(#sc.groups))
    -- анонимная главная: вкладок нет, группа одна
    local anon = ATWebParse_vt.parseShowcase(
        '<h2 class="section-title clearfix"><a data-pjax '
        .. 'href="/work/genre?sorting=popular">Популярное</a></h2>'
        .. '<div class="bookcard"><div class="bookcard-content">'
        .. '<div class="book-cover"><a data-pjax href="/work/111">'
        .. '<div class="cover-image"><img data-src="https://cm.author.today/x.jpg'
        .. '?width=153&amp;height=200"/></div></a></div></div>'
        .. '<div class="bookcard-footer"><div class="bookcard-title">'
        .. '<a href="/work/111">Тест-книга</a></div>'
        .. '<div class="bookcard-authors"><a data-pjax="" href="/u/t/works">'
        .. 'Тест Автор</a></div></div></div>')
    check("vt: анонимная главная — вкладок нет, группа разобрана",
        anon.tabs == false and #anon.groups == 1
            and anon.groups[1].works[1].id == 111
            and anon.groups[1].works[1].author == "Тест Автор",
        tostring(anon.tabs) .. "/" .. tostring(#anon.groups))

    -- клиент: вкладки ходят по разным адресам. Корень "/" уже замокирован
    -- ранее (проверка веб-сессии, фикстура 267 байт) — на время витринного
    -- блока ставим свой маршрут в начало списка и убираем после
    local vt_root_route = { pattern = "author%.today/$",
        response = function(url)
            requests_seen[#requests_seen + 1] = { url = url, method = "GET" }
            return 200, { ["content-type"] = "text/html" },
                plug("showcase_homepage.html")
        end }
    table.insert(mock_routes, 1, vt_root_route)
    local got_vt = Client:getShowcasePage("preferences")
    local url_pref = requests_seen[#requests_seen].url
    local got_vt_all = Client:getShowcasePage("all")
    local url_all = requests_seen[#requests_seen].url
    check("vt: клиент — ok, группы; адреса вкладок / и /?view=all",
        got_vt.ok and #got_vt.showcase.groups == 7 and got_vt.showcase.tabs
            and tostring(url_pref):find("author%.today/$") ~= nil
            and got_vt_all.ok and #got_vt_all.showcase.groups == 7
            and tostring(url_all):find("view%=all", 1, false) ~= nil,
        tostring(url_pref) .. "/" .. tostring(url_all))

    -- пункт главного меню
    local has_vt = false
    for _, it in ipairs(plugin25:buildMainMenuItems()) do
        if it.text == "Витрина сайта" then has_vt = true end
    end
    check("vt: пункт «Витрина сайта» в главном меню", has_vt)

    -- уровень групп: тулбар — переключатель вкладок (там, где у списков
    -- «Сортировка»), «Вида» нет; строки — группы с количеством
    Storage:write("row_list_view", "cards")
    local ok_vt = pcall(function() plugin25:openShowcase() end)
    local top_vt = plugin25._menu_stack and plugin25._menu_stack[#plugin25._menu_stack]
    local vt_items = top_vt and top_vt.build() or {}
    check("vt: окно «Витрина сайта» — кнопка вкладки с текстом, 7 групп",
        ok_vt and tostring(top_vt.title) == "Витрина сайта"
            and top_vt.sort ~= nil and top_vt.sort.text == "Мои предпочтения"
            and top_vt.toggle == nil
            and #vt_items == 7
            and tostring(vt_items[1].text) == "Популярное (3)",
        tostring(top_vt and top_vt.sort and top_vt.sort.text) .. "/"
            .. tostring(#vt_items))
    -- группа — отдельный список в порядке сайта: без «Сортировки» (sort nil),
    -- с переключателем вида и обложками; порядок не пересортировывается
    vt_items[1].callback()
    local top_g = plugin25._menu_stack[#plugin25._menu_stack]
    local g_items = top_g.build()
    check("vt: группа «Популярное» — список без сортировки, 3 карточки",
        tostring(top_g.title) == "Популярное"
            and top_g.sort == nil and top_g.toggle ~= nil
            and #g_items == 3
            and g_items[1].card ~= nil
            and g_items[1].card.author == "Андрей Еслер, Сириус Дрейк"
            and g_items[1].card.cover_url ~= nil,
        tostring(top_g.title) .. "/items=" .. tostring(#g_items))
    -- даже с заданным ключом сортировки порядок сайта не трогается
    Storage:write("row_list_sort", { key = "title", dir = "asc" })
    local g_items_sorted = top_g.build()
    check("vt: сортировка включена — витрина всё равно в порядке сайта",
        #g_items_sorted == 3
            and tostring(g_items_sorted[1].text) == "Наследник \"уровня XIV\""
            and tostring(g_items_sorted[3].text) == "Программист в мире магов. Том 1",
        tostring(g_items_sorted[1].text))
    Storage:write("row_list_sort", {})
    plugin25:popMenu()
    -- смена вкладки: окно из центра тулбара, выбор «Все книги» — новый
    -- адрес, подпись кнопки и группы обновились
    top_vt.sort.callback()
    local top_switch = plugin25._menu_stack[#plugin25._menu_stack]
    local switch_items = top_switch.build()
    check("vt: окно вкладок — два пункта, активный помечен",
        #switch_items == 2
            and tostring(switch_items[1].text) == "• Мои предпочтения"
            and tostring(switch_items[2].text) == "  Все книги",
        tostring(switch_items[1].text) .. "/" .. tostring(switch_items[2].text))
    switch_items[2].callback()
    local top_vt2 = plugin25._menu_stack[#plugin25._menu_stack]
    local vt2_items = top_vt2.build()
    check("vt: вкладка «Все книги» — адрес ?view=all, кнопка перерисована",
        tostring(top_vt2.sort.text) == "Все книги"
            and #vt2_items == 7
            and tostring(requests_seen[#requests_seen].url)
                :find("view%=all", 1, false) ~= nil,
        tostring(top_vt2.sort.text) .. "/"
            .. tostring(requests_seen[#requests_seen].url))
    plugin25:closeMenu()
    Storage:write("row_list_view", {})
    table.remove(mock_routes, 1) -- вернуть корневой маршрут веб-сессии
end -- do (g5: витрина)

-- g6) вкладка «Произведения» единого поиска (каркас 0060, страница
-- /search?category=works патча 0014): панель «Параметры поиска» —
-- справочники фильтров с той же страницы; окно «Фильтры произведений» —
-- тэги (до 5) / сайтская сортировка / жанры (до 3) / форма / формат /
-- поле / завершённость / сброс; параметры уходят в URL, дефолты
-- опускаются; сброс возвращает чистый URL
do
    -- mock-журнал пишет ВСЕ запросы (включая обложки при отрисовке после
    -- refreshMenu) — адрес последнего запроса каталога ищем с конца
    local function lastSearchUrl()
        for i = #requests_seen, 1, -1 do
            local u = tostring(requests_seen[i].url)
            if u:find("author.today/search?", 1, true) ~= nil then
                return u
            end
        end
        return ""
    end
    local ATWebParse_cat = require("ATWebParse")
    local panel = ATWebParse_cat.parseSearchFilters(
        plug("search_filters_panel.html"))
    local cat_titles = {}
    for _index, g in ipairs(panel.genres) do
        cat_titles[#cat_titles + 1] = g.title
    end
    check("cat: панель — 6 жанров, родители/поджанры, noindex снят",
        #panel.genres == 6
            and table.concat(cat_titles, "|")
                == "Боевик|Детектив|Исторический детектив|Фэнтези"
                    .. "|Темное фэнтези|Юмор"
            and panel.genres[1].is_parent == true
            and panel.genres[3].is_parent == false
            and panel.genres[4].is_parent == true
            and panel.genres[5].is_parent == false,
        table.concat(cat_titles, "|"))
    check("cat: панель — справочники forms/field/format/sorting",
        #panel.forms == 6 and panel.forms[1].value == "novel"
            and #panel.fields == 5 and panel.fields[2].value == "author"
            and #panel.formats == 3 and panel.formats[3].value == "audiobook"
            and #panel.sorting == 3 and panel.sorting[3].value == "trending",
        tostring(#panel.forms) .. "/" .. tostring(#panel.fields))

    -- клиент: все фильтры → все параметры в URL (в порядке добавления);
    -- панель идёт вместе с выдачей
    local got_cat = Client:getSiteSearchPage("ведьмак", 1, {
        field = "author", format = "ebook", forms = { "novel", "tale" },
        genres = { "fantasy", "action" }, finished = true,
        sorting = "recent",
    })
    local cat_url = requests_seen[#requests_seen].url
    check("cat: клиент — фильтры → URL, панель в ответе",
        got_cat.ok and #got_cat.search.works == 10
            and #got_cat.filters.genres == 6
            and cat_url:find("&field=author&format=ebook&forms=novel"
                .. "&forms=tale&genre=fantasy&genre=action&finished=true"
                .. "&sorting=recent", 1, true) ~= nil
            and cat_url:find("category=works&q=", 1, true) ~= nil,
        tostring(cat_url))

    -- клиент: дефолты (any/popular/пустые списки/finished=false) в URL
    -- не попадают — как «Очистить» на сайте («&q=» — единственный
    -- амперсанд, фильтровых параметров нет)
    Client:getSiteSearchPage("ведьмак", 1, {
        field = "any", format = "any", forms = {}, genres = {},
        finished = false, sorting = "popular",
    })
    local cat_url2 = requests_seen[#requests_seen].url
    check("cat: дефолтные параметры опущены",
        cat_url2:find("category=works&q=", 1, true) ~= nil
            and cat_url2:find("&field=", 1, true) == nil
            and cat_url2:find("&format=", 1, true) == nil
            and cat_url2:find("&forms=", 1, true) == nil
            and cat_url2:find("&genre=", 1, true) == nil
            and cat_url2:find("&finished=", 1, true) == nil
            and cat_url2:find("&sorting=", 1, true) == nil,
        tostring(cat_url2))

    -- вкладка «Произведения» единого поиска с сохранёнными фильтрами:
    -- титул сайта, строка запроса (пустой → «не задан»), строка
    -- «Фильтры: …» (названия жанров из панели), кнопка «Фильтры (2)»
    Storage:write("row_list_view", "cards")
    Storage:write("site_catalog_filters",
        { genres = { "fantasy" }, sorting = "recent" })
    Storage:write("site_search_query", "")
    local ok_cat = pcall(function() plugin25:openSearchTab("works") end)
    local top_cat = plugin25._menu_stack
        and plugin25._menu_stack[#plugin25._menu_stack]
    local cat_items = top_cat and top_cat.build() or {}
    check("cat: вкладка «Произведения» — титул сайта, запрос строкой, фильтры, кнопка (2)",
        ok_cat and tostring(top_cat.title) == "Поиск произведений"
            and tostring(cat_items[1].text) == "Запрос: не задан"
            and tostring(cat_items[2].text)
                :find("Фильтры: жанр: Фэнтези · сортировка: По дате "
                    .. "обновления", 1, true) ~= nil
            and top_cat.sort.text == "Фильтры (2)"
            and cat_items[3].card ~= nil,
        tostring(top_cat and top_cat.title) .. "/"
            .. tostring(cat_items[1].text) .. "/"
            .. tostring(top_cat and top_cat.sort and top_cat.sort.text))

    -- окно фильтров: 8 пунктов (тэги — первое поле панели сайта), значения
    -- текущие; жанры — из панели, выбранный помечен ●
    top_cat.sort.callback()
    local top_f = plugin25._menu_stack[#plugin25._menu_stack]
    local f_items = top_f.build()
    check("cat: окно фильтров — 8 пунктов, текущие значения",
        #f_items == 8
            and tostring(f_items[1].text) == "Тэги: нет"
            and tostring(f_items[2].text) == "Сортировка: По дате обновления"
            and tostring(f_items[3].text) == "Жанр: Фэнтези"
            and tostring(f_items[4].text) == "Форма: любая"
            and tostring(f_items[5].text) == "Формат: Электронная и аудио"
            and tostring(f_items[6].text) == "Поле поиска: По всем полям"
            and tostring(f_items[7].text) == "Только завершённые: нет"
            and tostring(f_items[8].text) == "Сбросить фильтры",
        tostring(f_items[1].text) .. "/" .. tostring(f_items[2].text))
    f_items[3].callback() -- окно жанров
    local top_g = plugin25._menu_stack[#plugin25._menu_stack]
    local g_items = top_g.build()
    check("cat: жанры — «Любой», панель страницы, выбранный ●",
        #g_items == 7
            and tostring(g_items[1].text) == "     Любой жанр"
            and tostring(g_items[5].text) == "●  Фэнтези"
            and tostring(g_items[4].text) == "  Исторический детектив",
        tostring(g_items[1].text) .. "/" .. tostring(g_items[5].text))
    -- тап по «Боевик»: второй жанр → URL genre=fantasy&genre=action,
    -- окна фильтров закрыты (2 pop), список перерисован
    g_items[2].callback()
    local cat_url3 = lastSearchUrl()
    local top_cat2 = plugin25._menu_stack[#plugin25._menu_stack]
    check("cat: второй жанр → URL с двумя genre, кнопка (2)",
        tostring(top_cat2.title) == "Поиск произведений"
            and cat_url3:find("&genre=fantasy&genre=action", 1, false) ~= nil
            and top_cat2.sort.text == "Фильтры (2)",
        tostring(top_cat2.title) .. "/" .. tostring(cat_url3))

    -- лимит сайта «не более трёх жанров»: три выбраны, четвёртый — отказ
    plugin25:closeMenu()
    Storage:write("site_catalog_filters",
        { genres = { "fantasy", "action", "humor" } })
    local ok_cat3 = pcall(function() plugin25:openSearchTab("works") end)
    local top_cat3 = plugin25._menu_stack[#plugin25._menu_stack]
    top_cat3.sort.callback()
    local top_f3 = plugin25._menu_stack[#plugin25._menu_stack]
    top_f3.build()[3].callback()
    local g_items3 = plugin25._menu_stack[#plugin25._menu_stack].build()
    local before = #requests_seen
    g_items3[6].callback() -- «Темное фэнтези» — четвёртый жанр
    check("cat: четвёртый жанр не добавляется (ограничение сайта)",
        #requests_seen == before
            and #plugin25._menu_stack[#plugin25._menu_stack].build() == 7,
        tostring(#requests_seen - before))
    plugin25:closeMenu()

    -- сброс фильтров: URL без параметров (запрос пуст), строка
    -- «Фильтры: …» исчезла, карточки на месте
    Storage:write("site_catalog_filters", { genres = { "fantasy" } })
    local ok_cat4 = pcall(function() plugin25:openSearchTab("works") end)
    local top_cat4 = plugin25._menu_stack[#plugin25._menu_stack]
    top_cat4.sort.callback()
    local f_items4 = plugin25._menu_stack[#plugin25._menu_stack].build()
    f_items4[8].callback() -- «Сбросить фильтры»
    local top_cat5 = plugin25._menu_stack[#plugin25._menu_stack]
    local cat_items5 = top_cat5.build()
    check("cat: сброс — URL без параметров, строка фильтров исчезла",
        tostring(top_cat5.title) == "Поиск произведений"
            and lastSearchUrl() == "https://author.today/search?category=works"
            and top_cat5.sort.text == "Фильтры"
            and cat_items5[2].card ~= nil,
        tostring(top_cat5.sort.text) .. "/" .. tostring(lastSearchUrl()))
    plugin25:closeMenu()
    Storage:write("row_list_view", {})
    Storage:write("site_catalog_filters", {})
    Storage:write("site_search_query", {})
end -- do (g6: поиск+каталог)

-- g7) универсальный поиск «как витрина» (патч 0060): сайт перекроил поиск
-- — вкладки сущностей (все/авторы/произведения/обсуждения/иллюстрации/
-- подборки), у каждой свои панель, список и фильтры; общий запрос —
-- тулбарная кнопка; параметры вкладок уходят в URL, дефолты опускаются
do
    -- mock-журнал пишет ВСЕ запросы — адрес последнего запроса поиска
    -- ищем с конца (тот же приём, что в g6)
    local function lastSearchUrl()
        for i = #requests_seen, 1, -1 do
            local u = tostring(requests_seen[i].url)
            if u:find("author.today/search?", 1, true) ~= nil then
                return u
            end
        end
        return ""
    end
    local ATWebParse_u = require("ATWebParse")

    -- парсеры вкладок на синтетических фикстурах (живая разметка)
    local u_authors = ATWebParse_u.parseSearchAuthorsPage(
        plug("search_authors_page.html"))
    check("usearch: авторы — оба варианта href, имя, статы из подсказок",
        #u_authors.authors == 2
            and u_authors.authors[1].login == "sakharov"
            and u_authors.authors[1].name == "Сахаров Василий"
            and u_authors.authors[1].subscribers == "47 378"
            and u_authors.authors[1].works == "287"
            and u_authors.authors[1].rating == "8 063 078"
            and u_authors.authors[2].login == "ordan"
            and u_authors.authors[2].rating == nil
            and u_authors.next_page ~= nil,
        tostring(u_authors.authors[1].login) .. "/"
            .. tostring(u_authors.authors[2].login))

    local u_posts = ATWebParse_u.parseSearchPostsPage(
        plug("search_posts_page.html"))
    check("usearch: обсуждения — запись/рецензия, тема, рейтинг, анонс",
        #u_posts.posts == 2
            and u_posts.posts[1].kind == "post"
            and u_posts.posts[1].id == 1028400
            and u_posts.posts[1].title == "А действительно ли несправедлив мир?"
            and u_posts.posts[1].author_login == "cobahwuf"
            and u_posts.posts[1].category == "Заметки на полях"
            and u_posts.posts[1].rating == "+3"
            and u_posts.posts[1].comments == "0"
            and #u_posts.posts[1].excerpt > 0
            and u_posts.posts[2].kind == "review"
            and u_posts.posts[2].id == 1025471
            and u_posts.posts[2].author_name == "Евгений Капба",
        tostring(u_posts.posts[1].kind) .. "/" .. tostring(u_posts.posts[2].kind))
    check("usearch: обсуждения — справочник тем из панели (числовые id)",
        #u_posts.categories == 6
            and u_posts.categories[1].value == "1"
            and u_posts.categories[1].title == "Личное"
            and u_posts.categories[5].value == "3",
        tostring(#u_posts.categories))

    local u_arts = ATWebParse_u.parseSearchArtsPage(
        plug("search_arts_page.html"))
    check("usearch: иллюстрации — id, заголовок, автор, статы",
        #u_arts.arts == 2
            and u_arts.arts[1].id == 41519
            and u_arts.arts[1].author_login == "mstanovoi"
            and u_arts.arts[1].views == "13K"
            and u_arts.arts[1].likes == "668"
            and u_arts.arts[1].comments == "543"
            and u_arts.arts[2].likes == "121",
        tostring(u_arts.arts[1].views) .. "/" .. tostring(u_arts.arts[1].likes))

    local u_cols = ATWebParse_u.parseSearchCollectionsPage(
        plug("search_collections_page.html"))
    check("usearch: подборки — id, заголовок, автор, счётчик работ",
        #u_cols.collections == 2
            and u_cols.collections[1].id == 177
            and u_cols.collections[1].title == "Бояръ-аниме"
            and u_cols.collections[1].author_login == "kuliavets"
            and u_cols.collections[1].works == "108",
        tostring(u_cols.collections[1].works))

    local u_all = ATWebParse_u.parseSearchAllPage(
        plug("search_all_page.html"))
    check("usearch: «все» — секции в порядке сайта, пустая пропущена",
        #u_all.sections == 4
            and u_all.sections[1].category == "authors"
            and u_all.sections[1].title == "Авторы"
            and u_all.sections[1].count == 9996
            and u_all.sections[3].category == "posts"
            and u_all.sections[3].title == "Записи в блогах"
            and u_all.sections[4].category == "collections",
        tostring(#u_all.sections))

    -- клиент: фильтры вкладок → URL; дефолты опускаются
    Client:getSiteSearchTab("authors", "ведьмак", 1,
        { sex = "male", sorting = "recent" })
    local u_url1 = requests_seen[#requests_seen].url
    check("usearch: клиент авторы — q, sex, sorting в URL",
        u_url1:find("category=authors&q=", 1, true) ~= nil
            and u_url1:find("&sex=male&sorting=recent", 1, true) ~= nil,
        tostring(u_url1))
    Client:getSiteSearchTab("authors", "", 1, { sex = "any", sorting = "popular" })
    check("usearch: клиент авторы — дефолты опущены (чистый URL)",
        requests_seen[#requests_seen].url
            == "https://author.today/search?category=authors",
        tostring(requests_seen[#requests_seen].url))
    Client:getSiteSearchTab("posts", "", 1, { kind = "reviews",
        categories = { "1", "3" }, tags = { "фэнтези" }, sorting = "popular" })
    local u_url2 = requests_seen[#requests_seen].url
    check("usearch: клиент обсуждения — kind, категории, тэги, sorting",
        u_url2:find("&kind=reviews", 1, true) ~= nil
            and u_url2:find("&categories=1&categories=3", 1, true) ~= nil
            and u_url2:find("&tags=", 1, true) ~= nil
            and u_url2:find("&sorting=popular", 1, true) ~= nil,
        tostring(u_url2))
    Client:getSiteSearchTab("posts", "", 1, {})
    check("usearch: клиент обсуждения — дефолт recent в URL не попадает",
        requests_seen[#requests_seen].url
            == "https://author.today/search?category=posts",
        tostring(requests_seen[#requests_seen].url))
    Client:getSiteSearchTab("arts", "", 1,
        { tags = { "fantasy", "humor" }, own = true })
    local u_url3 = requests_seen[#requests_seen].url
    check("usearch: клиент иллюстрации — тэги повторно, own=true",
        u_url3:find("&tags=fantasy&tags=humor&own=true", 1, true) ~= nil
            and u_url3:find("&sorting=", 1, true) == nil,
        tostring(u_url3))
    Client:getSiteSearchTab("collections", "", 1, { sorting = "recent" })
    local u_url4 = requests_seen[#requests_seen].url
    check("usearch: клиент подборки — sorting=recent, тэгов нет",
        u_url4:find("category=collections&sorting=recent", 1, true) ~= nil,
        tostring(u_url4))
    Client:getSiteSearchTab("all", "witcher", 1)
    local u_url5 = requests_seen[#requests_seen].url
    check("usearch: клиент «все» — сводка с запросом",
        u_url5:find("category=all&q=witcher", 1, true) ~= nil,
        tostring(u_url5))

    -- тэги произведений: в URL повторными параметрами (панель сайта —
    -- select2 «До 5 тэгов через запятую…»)
    Client:getSiteSearchPage("", 1, { tags = { "fantasy", "adventures" } })
    local u_url6 = requests_seen[#requests_seen].url
    check("usearch: клиент произведения — тэги в URL",
        u_url6:find("category=works&tags=fantasy&tags=adventures", 1, true)
            ~= nil,
        tostring(u_url6))

    -- экран вкладок «как витрина»: строки в порядке сайта, запрос тулбаром
    Storage:write("row_list_view", "cards")
    Storage:write("site_search_query", "ведьмак")
    local ok_u1 = pcall(function() plugin25:openSiteSearchTabs() end)
    local top_u1 = plugin25._menu_stack and plugin25._menu_stack[#plugin25._menu_stack]
    local u_items = top_u1 and top_u1.build() or {}
    check("usearch: экран вкладок — 6 строк в порядке сайта, кнопка запроса",
        ok_u1 and tostring(top_u1.title) == "Поиск"
            and top_u1.sort ~= nil
            and #u_items == 6
            and tostring(u_items[1].text) == "Все"
            and tostring(u_items[2].text) == "Авторы"
            and tostring(u_items[3].text) == "Произведения"
            and tostring(u_items[6].text) == "Подборки",
        tostring(top_u1 and top_u1.title) .. "/items=" .. tostring(#u_items))

    -- регрессия (фото устройства 2026-12-26): в центре тулбара экрана вкладок
    -- был «function: 0xa0945» — текст-функция слота «Сортировки» фреймворком
    -- не вызывался; подпись запроса теперь вычисляется при отрисовке
    for i = 1, #mock_state.draw_text_log do mock_state.draw_text_log[i] = nil end
    if plugin25._menu_widget then plugin25._menu_widget:paint() end
    local query_btn_u, func_btn_u = false, false
    for _, v in ipairs(mock_state.draw_text_log) do
        if v == "Запрос: ведьмак" then query_btn_u = true end
        if tostring(v):find("function:", 1, true) == 1 then func_btn_u = true end
    end
    check("usearch: кнопка запроса рисует «Запрос: …», а не «function: …»",
        query_btn_u and not func_btn_u,
        table.concat(mock_state.draw_text_log, " | "))

    -- ОДИН поиск: вкладка «Произведения» рисуется тем же каркасом, что и
    -- остальные (строка запроса первой, «Вид» справа, «Фильтры» в центре)
    u_items[3].callback()
    local top_w = plugin25._menu_stack[#plugin25._menu_stack]
    local w_items = top_w.build()
    check("usearch: вкладка «Произведения» — тот же каркас (запрос строкой, «Вид», «Фильтры»)",
        tostring(top_w.title) == "Поиск произведений"
            and tostring(w_items[1].text) == "Запрос: ведьмак"
            and top_w.toggle ~= nil and top_w.sort ~= nil
            and top_w.sort.text == "Фильтры",
        tostring(top_w.title) .. "/" .. tostring(w_items[1].text))
    plugin25:closeMenu()
    pcall(function() plugin25:openSiteSearchTabs() end)
    top_u1 = plugin25._menu_stack and plugin25._menu_stack[#plugin25._menu_stack]
    u_items = top_u1 and top_u1.build() or {}

    -- вкладка «Все»: секции-счётчики сайта, тап открывает вкладку
    u_items[1].callback()
    local top_all = plugin25._menu_stack[#plugin25._menu_stack]
    local all_items = top_all.build()
    check("usearch: вкладка «Все» — секции с счётчиками",
        tostring(top_all.title) == "Поиск по сайту"
            and #all_items == 4
            and tostring(all_items[1].text) == "Авторы · 9996"
            and tostring(all_items[3].text) == "Записи в блогах · 10000",
        tostring(top_all.title) .. "/" .. tostring(all_items[1].text))

    -- вкладка «Авторы»: строка запроса, строки сущностей, «Загрузить ещё»
    all_items[1].callback() -- секция «Авторы · 9996»
    local top_au = plugin25._menu_stack[#plugin25._menu_stack]
    local au_items = top_au.build()
    check("usearch: вкладка авторов — запрос строкой, авторы с числами, тулбар",
        tostring(top_au.title) == "Поиск авторов"
            and tostring(au_items[1].text) == "Запрос: ведьмак"
            and tostring(au_items[2].text)
                == "Сахаров Василий · подписчики: 47 378 · работ: 287"
            and tostring(au_items[3].text) == "Дорничев Дмитрий · подписчики: 1 234 · работ: 12"
            and tostring(au_items[4].text) == "Загрузить ещё"
            and top_au.sort ~= nil and top_au.sort.text == "Фильтры"
            and top_au.toggle == nil,
        tostring(top_au.title) .. "/" .. tostring(au_items[2].text))

    -- «Загрузить ещё»: страница 2 фикстуры без rel=next — авторы
    -- конкатенируются (2+2), пункта «Загрузить ещё» больше нет
    au_items[4].callback()
    local au_items2 = top_au.build()
    local au_more_ok = #au_items2 == 5
    for _i, it in ipairs(au_items2) do
        if tostring(it.text) == "Загрузить ещё" then au_more_ok = false end
    end
    check("usearch: авторы «Загрузить ещё» — конкатенация, пагинация кончилась",
        au_more_ok, tostring(#au_items2))

    -- окно фильтров авторов: пол/сортировка/сброс; выбор пола → URL
    top_au.sort.callback()
    local top_uf = plugin25._menu_stack[#plugin25._menu_stack]
    local uf_items = top_uf.build()
    check("usearch: окно фильтров авторов — 3 пункта, значения текущие",
        #uf_items == 3
            and tostring(uf_items[1].text) == "Пол: Любой"
            and tostring(uf_items[2].text) == "Сортировка: По популярности"
            and tostring(uf_items[3].text) == "Сбросить фильтры",
        tostring(uf_items[1].text) .. "/" .. tostring(uf_items[2].text))
    uf_items[1].callback() -- под-окно пола
    local usex_items = plugin25._menu_stack[#plugin25._menu_stack].build()
    check("usearch: пол автора — радио с маркером ●",
        #usex_items == 3
            and tostring(usex_items[1].text) == "●  Любой"
            and tostring(usex_items[3].text) == "     Мужской",
        tostring(usex_items[1].text))
    usex_items[3].callback() -- выбрать «Мужской» → перезагрузка
    local top_au2 = plugin25._menu_stack[#plugin25._menu_stack]
    check("usearch: пол выбран — URL sex=male, кнопка «Фильтры (1)»",
        tostring(top_au2.title) == "Поиск авторов"
            and lastSearchUrl():find("&sex=male", 1, true) ~= nil
            and top_au2.sort.text == "Фильтры (1)"
            and tostring(top_au2.build()[1].text) == "Запрос: ведьмак"
            and tostring(top_au2.build()[2].text) == "Фильтры: пол: Мужской",
        tostring(top_au2.sort.text) .. "/" .. tostring(lastSearchUrl()))

    -- сортировка авторов: recent → URL, строка фильтров обновилась
    top_au2.sort.callback()
    local uf2_items = plugin25._menu_stack[#plugin25._menu_stack].build()
    uf2_items[2].callback()
    local usort_items = plugin25._menu_stack[#plugin25._menu_stack].build()
    check("usearch: сортировка авторов — «По дате регистрации» в списке",
        #usort_items == 2
            and tostring(usort_items[1].text) == "●  По популярности"
            and tostring(usort_items[2].text) == "     По дате регистрации",
        tostring(usort_items[2].text))
    usort_items[2].callback()
    local top_au3 = plugin25._menu_stack[#plugin25._menu_stack]
    check("usearch: сортировка выбрана — URL sorting=recent",
        top_au3.sort.text == "Фильтры (2)"
            and lastSearchUrl():find("&sorting=recent", 1, true) ~= nil
            and tostring(top_au3.build()[2].text)
                == "Фильтры: пол: Мужской · сортировка: По дате регистрации",
        tostring(top_au3.sort.text))
    plugin25:closeMenu()

    -- вкладка обсуждений: тип/тэги/темы/сортировка в окне фильтров,
    -- темы — справочник панели страницы
    Storage:write("site_search_filters", {})
    local ok_u2 = pcall(function() plugin25:openSearchTab("posts") end)
    local top_po = plugin25._menu_stack[#plugin25._menu_stack]
    local po_items = top_po.build()
    check("usearch: вкладка обсуждений — запрос строкой, 2 строки, заголовок сайта",
        ok_u2 and tostring(top_po.title) == "Поиск записей в блогах"
            and #po_items == 4
            and tostring(po_items[1].text) == "Запрос: ведьмак"
            and tostring(po_items[2].text):find(
                    " — coba · Заметки на полях · +3 · 0 комм.", 1, true)
                ~= nil
            and tostring(po_items[3].text):find(
                    " — Евгений Капба · Рецензии · +7 · 4 комм.", 1, true)
                ~= nil
            and tostring(po_items[4].text) == "Загрузить ещё",
        tostring(top_po.title) .. "/" .. tostring(po_items[1].text))
    top_po.sort.callback()
    local po_f = plugin25._menu_stack[#plugin25._menu_stack].build()
    check("usearch: окно фильтров обсуждений — 5 пунктов в порядке сайта",
        #po_f == 5
            and tostring(po_f[1].text) == "Тип: Все"
            and tostring(po_f[2].text) == "Тэги: нет"
            and tostring(po_f[3].text) == "Тема: все"
            and tostring(po_f[4].text) == "Сортировка: По дате публикации"
            and tostring(po_f[5].text) == "Сбросить фильтры",
        tostring(po_f[1].text) .. "/" .. tostring(po_f[3].text))
    po_f[3].callback() -- окно тем
    local po_cat = plugin25._menu_stack[#plugin25._menu_stack].build()
    check("usearch: темы — «Все темы» и справочник панели",
        #po_cat == 7
            and tostring(po_cat[1].text) == "●  Все темы"
            and tostring(po_cat[5].text) == "     Заметки на полях",
        tostring(po_cat[1].text))
    po_cat[5].callback() -- выбрать «Заметки на полях» (id 9)
    local top_po2 = plugin25._menu_stack[#plugin25._menu_stack]
    check("usearch: тема выбрана — URL categories=9, строка фильтров",
        tostring(top_po2.title) == "Поиск записей в блогах"
            and lastSearchUrl():find("&categories=9", 1, true) ~= nil
            and top_po2.sort.text == "Фильтры (1)"
            and tostring(top_po2.build()[1].text) == "Запрос: ведьмак"
            and tostring(top_po2.build()[2].text)
                == "Фильтры: тема: Заметки на полях",
        tostring(top_po2.sort.text) .. "/" .. tostring(lastSearchUrl()))
    plugin25:closeMenu()

    -- вкладка иллюстраций: тэги через диалог, «Только авторские»
    Storage:write("site_search_filters", {})
    local ok_u3 = pcall(function() plugin25:openSearchTab("arts") end)
    local top_ar = plugin25._menu_stack[#plugin25._menu_stack]
    local ar_items = top_ar.build()
    check("usearch: вкладка иллюстраций — запрос строкой, строки со статами",
        ok_u3 and tostring(top_ar.title) == "Поиск иллюстраций"
            and tostring(ar_items[1].text) == "Запрос: ведьмак"
            and tostring(ar_items[2].text):find(
                    " — Marika Stanovoi · просмотры: 13K · нравится: 668"
                    .. " · 543 комм.", 1, true) ~= nil,
        tostring(top_ar.title) .. "/" .. tostring(ar_items[2].text))
    top_ar.sort.callback()
    local ar_f = plugin25._menu_stack[#plugin25._menu_stack].build()
    check("usearch: окно фильтров иллюстраций — 4 пункта",
        #ar_f == 4
            and tostring(ar_f[1].text) == "Тэги: нет"
            and tostring(ar_f[2].text) == "Только авторские: нет"
            and tostring(ar_f[3].text) == "Сортировка: По популярности"
            and tostring(ar_f[4].text) == "Сбросить фильтры",
        tostring(ar_f[1].text))
    ar_f[2].callback() -- «Только авторские» → перезагрузка
    local top_ar2 = plugin25._menu_stack[#plugin25._menu_stack]
    check("usearch: only авторские — URL own=true, кнопка (1)",
        top_ar2.sort.text == "Фильтры (1)"
            and lastSearchUrl():find("&own=true", 1, true) ~= nil
            and tostring(top_ar2.build()[1].text) == "Запрос: ведьмак"
            and tostring(top_ar2.build()[2].text)
                == "Фильтры: только авторские",
        tostring(top_ar2.sort.text))
    plugin25:closeMenu()

    -- вкладка подборок: тэги (диалог — мокается в Storage напрямую),
    -- сортировка по дате обновления
    Storage:write("site_search_filters", {})
    local ok_u4 = pcall(function() plugin25:openSearchTab("collections") end)
    local top_co = plugin25._menu_stack[#plugin25._menu_stack]
    check("usearch: вкладка подборок — заголовок, запрос строкой, строка с работами",
        ok_u4 and tostring(top_co.title) == "Поиск подборок"
            and tostring(top_co.build()[1].text) == "Запрос: ведьмак"
            and tostring(top_co.build()[2].text)
                == "Бояръ-аниме — Дима Кулявец · работ: 108",
        tostring(top_co.title))
    top_co.sort.callback()
    local co_f = plugin25._menu_stack[#plugin25._menu_stack].build()
    co_f[2].callback() -- сортировка
    local co_sort = plugin25._menu_stack[#plugin25._menu_stack].build()
    check("usearch: сортировка подборок — «По дате обновления»",
        #co_sort == 2
            and tostring(co_sort[2].text) == "     По дате обновления",
        tostring(co_sort[2].text))
    co_sort[2].callback()
    check("usearch: подборки — общий запрос и sorting=recent в URL",
        lastSearchUrl():find("category=collections&q=", 1, true) ~= nil
            and lastSearchUrl():find("&sorting=recent", 1, true) ~= nil,
        tostring(lastSearchUrl()))
    plugin25:closeMenu()

    -- сброс фильтров вкладки: фильтровые параметры исчезают, общий запрос
    -- остаётся (он не фильтр)
    Storage:write("site_search_filters",
        { authors = { sex = "male", sorting = "recent" } })
    pcall(function() plugin25:openSearchTab("authors") end)
    local top_rst = plugin25._menu_stack[#plugin25._menu_stack]
    top_rst.sort.callback()
    local rst_f = plugin25._menu_stack[#plugin25._menu_stack].build()
    rst_f[3].callback() -- «Сбросить фильтры»
    local rst_url = lastSearchUrl()
    check("usearch: сброс фильтров авторов — без фильтров, запрос на месте",
        plugin25._menu_stack[#plugin25._menu_stack].sort.text == "Фильтры"
            and rst_url:find("category=authors&q=", 1, true) ~= nil
            and rst_url:find("&sex=", 1, true) == nil
            and rst_url:find("&sorting=", 1, true) == nil,
        tostring(rst_url))
    plugin25:closeMenu()

    Storage:write("row_list_view", {})
    Storage:write("site_search_query", {})
    Storage:write("site_search_filters", {})
end -- do (g7: универсальный поиск)

-- g8) окно «О книге» — редизайн по скетчу 2026-12-26 (образец — страница
-- книги на сайте): шапка-карточка — обложка ~⅓ ширины (card.big), справа
-- название / автор / факты одной строкой «статус • обновлено • объём
-- (зн. и а.л.)»; цикл — ссылка; остальная информация — сплошные абзацы
-- text_block («как в ворде»), кликабельное — только действия
do
local ATWebParse_b = require("ATWebParse")
local web_page_b = ATWebParse_b.parseWorkPage(plug("work_page.html"))
check("book: parseWorkPage — название, автор+логин, жанры, статус",
    web_page_b.title == "Наследники Предтеч"
        and web_page_b.author == "Дмитрий Рус"
        and web_page_b.author_login == "dmitry-rus"
        and tostring(web_page_b.genres)
            :find("Роман / РеалРПГ, Постапокалипсис", 1, true) ~= nil
        and web_page_b.status == "в процессе",
    tostring(web_page_b.title) .. "/" .. tostring(web_page_b.author))
check("book: parseWorkPage — размер/а.л., цикл с томом, тэги, статистика",
    web_page_b.size == 165086 and web_page_b.sheets == 4.13
        and web_page_b.series_id == 12345
        and web_page_b.series_title == "Наследники Предтеч"
        and web_page_b.series_number == 1
        and #web_page_b.tags == 3
        and web_page_b.views == 95123 and web_page_b.likes == 1010
        and web_page_b.reviews_count == 2 and web_page_b.collections_count == 15
        and web_page_b.downloaded == 31091 and web_page_b.published_time ~= nil
        and #web_page_b.chapters == 3,
    tostring(web_page_b.size) .. "/" .. tostring(web_page_b.sheets)
        .. "/" .. tostring(#web_page_b.tags))

-- клиент мокается (details/stats), страница книги — фикстура
local Client_b = require("AuthorTodayClient")
local orig_details_b = Client_b.getWorkDetails
local orig_web_b = Client_b.getWorkWebPage
local orig_stats_b = Client_b.getWorkStats
Client_b.getWorkDetails = function(_, work_id)
    return { ok = true, details = { id = tonumber(work_id),
        title = "Наследники Предтеч", authorFIO = "Дмитрий Рус",
        isFinished = false, price = 169, isPurchased = false,
        lastUpdateTime = "2026-12-19T10:00:00+03:00",
        commentCount = 8, textLength = 165086 } }
end
Client_b.getWorkWebPage = function()
    return { ok = true, web = web_page_b }
end
Client_b.getWorkStats = function()
    return { ok = true, stats = { library_count = 4021,
        reading_count = 967, saved_count = 1303, finished_count = 218 } }
end
local lib_work_b = { id = "110003", title = "Наследники Предтеч",
    authorFIO = "Дмитрий Рус",
    coverUrl = "https://cm.author.today/texts/110003.jpeg",
    inLibraryState = "reading", lastChapterProgress = 42 }
local ok_b = pcall(function() plugin25:openBookInfoPage(lib_work_b) end)
local top_b = plugin25._menu_stack
    and plugin25._menu_stack[#plugin25._menu_stack]
local b_items = top_b and top_b.build() or {}
check("book: окно открыто — шапка-карточка «большая», без слотов, с обложкой",
    ok_b and tostring(top_b.title) == "О книге — Наследники Предтеч"
        and b_items[1].card ~= nil and b_items[1].card.big == true
        and b_items[1].card.no_slots == true
        and tostring(b_items[1].card.cover_url)
            :find("cm.author.today", 1, true) ~= nil
        and b_items[1].callback == nil,
    tostring(top_b and top_b.title) .. "/items=" .. tostring(#b_items))
check("book: шапка — название, автор, факты одной строкой (статус|обновлено|объём)",
    tostring(b_items[1].text) == "Наследники Предтеч"
        and tostring(b_items[1].card.author) == "Дмитрий Рус"
        and tostring(b_items[1].card.badges):find("онгоинг", 1, true) ~= nil
        and tostring(b_items[1].card.badges):find("обновлено:", 1, true) ~= nil
        and tostring(b_items[1].card.badges)
            :find("165,09к зн. (4,13 а.л.)", 1, true) ~= nil,
    tostring(b_items[1].card.badges))
check("book: цикл — ссылка под шапкой (том со страницы сайта)",
    tostring(b_items[2].text) == "Цикл: Наследники Предтеч (том 1)"
        and type(b_items[2].callback) == "function",
    tostring(b_items[2].text))

local function b_text_block(substr)
    for _, it in ipairs(b_items) do
        if type(it.text_block) == "string"
                and it.text_block:find(substr, 1, true) ~= nil then
            return true
        end
    end
    return false
end
check("book: «как в ворде» — жанры, тэги, факты и читатели абзацами text_block",
    b_text_block("Жанры: Роман / РеалРПГ, Постапокалипсис, Городское фэнтези")
        and b_text_block("Тэги: боевая фантастика")
        and b_text_block("Прогресс на сервере: 42%")
        and b_text_block("Нравится: 1010")
        and b_text_block("Просмотры: 95123")
        and b_text_block("Опубликовано:")
        and b_text_block("Читатели: в библиотеках: 4021 · читают: 967"),
    "text_blocks")
check("book: аннотация и примечания — сплошным текстом, без «(показать)»",
    b_text_block("Врачи сказали")
        and b_text_block("Первый цикл о Никите Соболеве")
        and not b_text_block("Аннотация (показать)"),
    "annotation")
local b_actions = {}
for _, it in ipairs(b_items) do
    if type(it.text) == "string" and type(it.callback) == "function" then
        b_actions[#b_actions + 1] = tostring(it.text)
    end
end
check("book: кликабельное — цикл, покупка и оглавление первыми действиями",
    b_actions[1] ~= nil and b_actions[1]:find("Цикл: Наследники Предтеч", 1, true) ~= nil
        and b_actions[2] ~= nil and b_actions[2]:find("Купить книгу", 1, true) ~= nil
        and b_actions[3] ~= nil and b_actions[3]:find("Оглавление (3)", 1, true) ~= nil,
    table.concat(b_actions, " | "))
plugin25:closeMenu()
Client_b.getWorkDetails = orig_details_b
Client_b.getWorkWebPage = orig_web_b
Client_b.getWorkStats = orig_stats_b
end -- do (g8: окно «О книге»)

-- h) платные книги: качаются только доступные главы (по требованию
-- пользователя) — бесплатные первые N; закрытые из манифеста не дёргаются
local paid_chapters = { { id = 1 }, { id = 2 }, { id = 3 }, { id = 4 } }
local only_free = plugin25:chaptersForSync(
    { price = 179, isPurchased = false, freeChapterCount = 2 }, paid_chapters, nil)
check("sync: платная некупленная — только первые бесплатные главы",
    #only_free == 2 and only_free[1].id == 1 and only_free[2].id == 2)
check("sync: купленная книга — все главы",
    #plugin25:chaptersForSync(
        { price = 179, isPurchased = true, freeChapterCount = 2 }, paid_chapters, nil) == 4)
check("sync: бесплатная книга — все главы",
    #plugin25:chaptersForSync({ price = 0 }, paid_chapters, nil) == 4)
local with_locked = plugin25:chaptersForSync(
    { price = 179, isPurchased = false, freeChapterCount = 4 }, paid_chapters,
    { locked_chapters = { ["2"] = "закрыта" }, locked_at = { ["2"] = os.time() } })
check("sync: закрытые главы из манифеста не запрашиваются снова",
    #with_locked == 3 and with_locked[1].id == 1 and with_locked[2].id == 3)
-- манифест без locked_at (старый): блокировка «остыла» — глава перепроверяется
local old_locked = plugin25:chaptersForSync(
    { price = 179, isPurchased = false, freeChapterCount = 4 }, paid_chapters,
    { locked_chapters = { ["2"] = "закрыта" } })
check("sync: старый манифест без locked_at — закрытая глава перепроверяется",
    #old_locked == 4)

-- i) покупка сохранённым на сервере способом: настройки, карты, заказ
Storage:write("api_token", "smoke_pay_token")
Storage:write("api_token_expires", "")
local pay25 = Client:getPaySettings()
check("pay: настройки оплаты — баланс, сохранённые карты, способы",
    pay25.ok and pay25.balance == 150.5 and pay25.save_card == true
        and #pay25.pay_methods == 2 and pay25.pay_methods[1] == "Balance",
    tostring(pay25.error))
local cards25 = Client:getSavedCards("CreditCard")
check("pay: сохранённая карта — маска и срок",
    cards25.ok and #cards25.cards == 1
        and tostring(cards25.cards[1].label):find("1234", 1, true) ~= nil
        and tostring(cards25.cards[1].label):find("07/27", 1, true) ~= nil,
    tostring(cards25.cards and cards25.cards[1] and cards25.cards[1].label))
local order25 = Client:createOrder(999, 179, "Balance", nil)
check("pay: заказ — успех без подтверждения, Bearer в заголовке",
    order25.ok and order25.needs_confirmation == false and order25.order_id == 501
        and #requests_seen > 0
        and requests_seen[#requests_seen].has_bearer == true
        and requests_seen[#requests_seen].method == "POST",
    tostring(order25.ok) .. "/" .. tostring(order25.needs_confirmation) .. "/"
        .. tostring(order25.order_id) .. "/" .. tostring(#requests_seen) .. "/"
        .. tostring(requests_seen[#requests_seen]
            and requests_seen[#requests_seen].method) .. "/"
        .. tostring(requests_seen[#requests_seen]
            and requests_seen[#requests_seen].has_bearer))
local method_items = plugin25:buildBuyMethodItems("999", "Книга", 179, pay25)
check("pay: экран способов — цена, баланс, подписи известных id",
    #method_items == 4
        and tostring(method_items[1].text):find("179", 1, true) ~= nil
        and tostring(method_items[2].text):find("150.5", 1, true) ~= nil
        and tostring(method_items[3].text):find("с баланса", 1, true) ~= nil,
    tostring(method_items[3] and method_items[3].text))

-- j) скачанный платный фрагмент: статус покупки в статусах карточки
-- («цена: 179 руб.» вместо значка ₽ — претензия 2026-12-20 «статус покупки
-- везде»); строки-дубликаты (buildLibraryBookRow) удалены — оба вида карточки
Storage:saveWork({ id = 888, title = "Платный фрагмент", author = "Автор",
    path = "/tmp/y.fb2", is_paid = true, price = 179, in_library_state = "Reading" })
local frag25 = plugin25:buildDownloadedItems()
local frag_row = frag25[#frag25]
check("main: скачанный фрагмент — «цена: 179 руб.» в статусах карточки",
    frag_row.card ~= nil
        and tostring(frag_row.card.badges):find("цена: 179 руб.", 1, true) ~= nil
        and tostring(frag_row.card.badges):find("читаю", 1, true) ~= nil,
    tostring(frag_row.card and frag_row.card.badges))
Storage:removeWork(888)

-- l) карточка библиотеки по скетчу: птичка синхронизации (last_sync),
-- точка новых глав (сервер новее синка), компактная дата, прогресс,
-- бейджи полки/онгоинга, выделение
do
local view_card25 = { id = 889, title = "Онгоинг", authorFIO = "Автор О",
    inLibraryState = "Reading", isFinished = false,
    lastUpdateTime = "2026-03-05T10:00:00", lastChapterProgress = 42.7 }
Storage:saveWork({ id = 889, title = "Онгоинг", path = "/tmp/o.fb2",
    last_sync = os.time(),
    last_modification_time = "2026-03-01T09:00:00" })
local card_a25 = plugin25:buildLibraryBookCard(view_card25, {})
check("cards: сервер новее синка — без птички, точка новых глав",
    card_a25.card.synced == false and card_a25.card.new_chapters == true
        and card_a25.card.date == "05.03.26" and card_a25.card.progress == 42
        and card_a25.card.author == "Автор О"
        and tostring(card_a25.card.badges):find("читаю", 1, true) ~= nil
        and tostring(card_a25.card.badges):find("онгоинг", 1, true) ~= nil,
    tostring(card_a25.card.synced) .. "/"
        .. tostring(card_a25.card.new_chapters) .. "/"
        .. tostring(card_a25.card.date) .. "/"
        .. tostring(card_a25.card.badges))
view_card25.lastUpdateTime = "2026-03-01T09:00:00"
local card_b25 = plugin25:buildLibraryBookCard(view_card25, {})
check("cards: синк не старее сервера — птичка без точки",
    card_b25.card.synced == true and card_b25.card.new_chapters == nil
        and card_b25.card.date == "01.03.26")
Storage:removeWork(889)
local card_c25 = plugin25:buildLibraryBookCard(view_card25, {})
check("cards: не скачана — слота птички нет, дата/прогресс остаются",
    card_c25.card.synced == nil and card_c25.card.new_chapters == nil
        and card_c25.card.date == "01.03.26" and card_c25.card.progress == 42)
local card_d25 = plugin25:buildLibraryBookCard(view_card25, { ["889"] = true })
check("cards: отметка выделения прокидывается в карточку (рамка)",
    card_d25.card.selected == true)
end

-- k) масштабирование позиции после довоза глав (требование пользователя):
--    100% старого файла + 20% нового объёма → ~83%, а не вечные 100%
local orig_rlp = Storage.readLocalProgress
local orig_wlp = Storage.writeLocalProgress
local sidecar_written = nil
local mock_percent = 1.0
Storage.readLocalProgress = function(self, path) return { percent = mock_percent } end
Storage.writeLocalProgress = function(self, path, fraction)
    sidecar_written = fraction
    return true
end
local rescaled_base = plugin25:rescaleProgressAfterBuild(777, "/tmp/x.fb2",
    { progress_base = { total = 1000, percent = 1.0, read = 1000, at = 1 } },
    { { html = string.rep("a", 1200) } })
check("sync: довоз 20% объёма при 100% — позиция ~83%, sidecar исправлен",
    rescaled_base ~= nil
        and math.abs(rescaled_base.percent - 1000 / 1200) < 0.001
        and math.abs(rescaled_base.read - 1000) < 0.001
        and rescaled_base.total == 1200
        and sidecar_written ~= nil
        and math.abs(sidecar_written - 1000 / 1200) < 0.001,
    tostring(rescaled_base and rescaled_base.percent) .. "/" .. tostring(sidecar_written))

-- частичное чтение: 50% старого из выросшего объёма → 500/1200 ≈ 41.7%
mock_percent = 0.5
sidecar_written = nil
local rescaled_half = plugin25:rescaleProgressAfterBuild(777, "/tmp/x.fb2",
    { progress_base = { total = 1000, percent = 0.5, read = 500, at = 1 } },
    { { html = string.rep("a", 1200) } })
check("sync: 50% старого файла → ~41.7% нового объёма",
    rescaled_half ~= nil
        and math.abs(rescaled_half.percent - 500 / 1200) < 0.001
        and math.abs(sidecar_written - 500 / 1200) < 0.001,
    tostring(rescaled_half and rescaled_half.percent) .. "/" .. tostring(sidecar_written))

-- без базы (книга старой версии): база только фиксируется, sidecar не трогается
mock_percent = 1.0
sidecar_written = nil
local baseline = plugin25:rescaleProgressAfterBuild(777, "/tmp/x.fb2", nil,
    { { html = string.rep("a", 800) } })
check("sync: книга без базы — база фиксируется, позиция не трогается",
    baseline ~= nil and baseline.total == 800 and baseline.percent == 1.0
        and baseline.read == 800 and sidecar_written == nil,
    tostring(baseline and baseline.percent) .. "/" .. tostring(sidecar_written))

-- файл не вырос (перекачка без изменений): доля и sidecar не меняются
sidecar_written = nil
local no_growth = plugin25:rescaleProgressAfterBuild(777, "/tmp/x.fb2",
    { progress_base = { total = 1200, percent = 1.0, read = 1200, at = 1 } },
    { { html = string.rep("a", 1200) } })
check("sync: файл не вырос — доля осталась, sidecar не пишется",
    no_growth ~= nil and no_growth.percent == 1.0 and sidecar_written == nil,
    tostring(no_growth and no_growth.percent) .. "/" .. tostring(sidecar_written))
Storage.readLocalProgress = orig_rlp
Storage.writeLocalProgress = orig_wlp

-- l) pb_progress: без меры роста (prev_total) запись устройства не
--    трогается никогда. Прежнее «исправление до base.percent» могло
--    сбросить несинхронизированное чтение (запись старше сборки, но новее
--    прошлой отправки) либо обнулить позицию (base.percent = 0).
check("pb: база без prev_total — запись устройства не трогается",
    PBProgress.staleDeviceFraction(100, 1.0,
        { total = 1200, percent = 0.833, read = 1000, at = 200 }) == nil)
check("pb: нет базы (книга не в манифесте) — не трогать",
    PBProgress.staleDeviceFraction(100, 1.0, nil) == nil)

-- l2) пересчёт после довоза глав с prev_total: доля устройства относится
--     к СТАРОМУ файлу; запись старше сборки (built_at) пересчитывается
--     один раз, запись нового файла не трогается
local base25 = { total = 1200, percent = 0.833, read = 1000, at = 200,
    prev_total = 1000, built_at = 200 }
check("pb: prev_total — 100% старого файла → 1000/1200 в новом",
    math.abs(PBProgress.staleDeviceFraction(100, 1.0, base25)
        - 1000 / 1200) < 0.001,
    tostring(PBProgress.staleDeviceFraction(100, 1.0, base25)))
check("pb: prev_total — 50% старого → пропорционально",
    math.abs(PBProgress.staleDeviceFraction(100, 0.5, base25)
        - 0.5 * 1000 / 1200) < 0.001)
check("pb: prev_total — читалка уже писала в новый файл (time >= built_at) — не трогать",
    PBProgress.staleDeviceFraction(300, 1.0, base25) == nil)
check("pb: prev_total — позиция у начала, сдвиг меньше дельты — не трогать",
    PBProgress.staleDeviceFraction(100, 0.02, base25) == nil)
check("pb: prev_total — база старого формата без built_at не пересчитывается",
    PBProgress.staleDeviceFraction(100, 1.0,
        { total = 1200, percent = 0.116, read = 139, at = 500, prev_total = 1000 }) == nil)
check("pb: npageEstimate — npage масштабируется отношением мер длины",
    PBProgress.npageEstimate({ npage = 1000 }, base25) == 1200
        and PBProgress.npageEstimate(nil, base25) == nil
        and PBProgress.npageEstimate({ npage = 0 }, base25) == nil)

-- l3) ATCovers.injectFb2Cover — чистая вставка обложки в серверный FB2
local ATCovers25 = require("ATCovers")
local fb2_no_cover25 = "<FictionBook><description><title-info>"
    .. "<book-title>Тест</book-title><sequence name=\"Цикл\"/>"
    .. "<lang>ru</lang></title-info></description><body/></FictionBook>"
local injected25 = ATCovers25.injectFb2Cover(fb2_no_cover25, "JPEGDATA", "image/jpeg")
check("covers: вставка — coverpage до sequence, binary перед </FictionBook>",
    injected25 ~= nil
        and injected25:find("<coverpage><image l:href=\"#cover.jpg\"/>", 1, true) ~= nil
        and injected25:find("<coverpage>", 1, true)
            < injected25:find("<sequence", 1, true)
        and injected25:find("<binary id=\"cover.jpg\" content-type=\"image/jpeg\">", 1, true) ~= nil
        and injected25:find("</binary></FictionBook>", 1, true) ~= nil)
check("covers: обложка уже есть — вставки нет",
    ATCovers25.injectFb2Cover(injected25, "JPEGDATA", "image/jpeg") == nil)
check("covers: не FB2 / без title-info — вставки нет",
    ATCovers25.injectFb2Cover("<html><body>x</body></html>", "D", "image/jpeg") == nil)
check("covers: webp не встраивается (читалки прошивки его не показывают)",
    ATCovers25.injectFb2Cover(fb2_no_cover25, "RIFFxxxxWEBP", "image/webp") == nil)

-- n) уведомления сайта: разбор элементов ленты (реальная схема проверена
--    живым аккаунтом, патч 0031), счётчики, лента, отметка, окно чтения поста
local n_work = Client.notificationFromItem({
    notificationId = "2d1dbef4-791d-4f3c-a024-6f70734b63ac",
    type = "NewWork",
    itemId = 689540,
    title = "Игрок, забравшийся на вершину. Том 12[Аудио]",
    annotation = "<p>2044 год. Мир игр давно изменился…</p>",
    authorFIO = "Leach23",
    workAuthorFIO = "Leach23",
    workInLibraryState = "None",
    coverUrl = "2026/11/21/d5791805252d47a6b981cb3f0771261f.jpg",
    creationTime = "2026-12-09T14:42:22.259834Z",
    isRead = false,
})
check("notif: NewWork — payload книги, work_id, текст, время",
    n_work ~= nil
        and n_work.work_id == 689540
        and n_work.work ~= nil and n_work.work.title ~= nil
        and n_work.work.inLibraryState == "None"
        and n_work.work.annotation:find("2044 год", 1, true) ~= nil
        and n_work.text:find("Новая книга: «", 1, true) ~= nil
        and n_work.text:find("Leach23", 1, true) ~= nil
        and n_work.id == "2d1dbef4-791d-4f3c-a024-6f70734b63ac"
        and n_work.read == false and n_work.epoch ~= nil,
    tostring(n_work and n_work.text))
local n_post = Client.notificationFromItem({
    notificationId = "3b2f6871-22ab-4e1b-a339-7810781caa9b",
    type = "NewPost",
    itemId = 1014053,
    title = "В деревне",
    previewText = "Погоды стояли <b>предсказанные</b>. Потом стало пожёстче:",
    authorFIO = "Любовь Федорова",
    creationTime = "2026-12-09T19:17:11.857942Z",
    isRead = false,
})
check("notif: NewPost — post_id, автор в строке, preview без тегов",
    n_post ~= nil and n_post.post_id == 1014053
        and n_post.text == "Любовь Федорова: новый пост «В деревне»"
        and n_post.preview ~= nil
        and n_post.preview:find("предсказанные", 1, true) ~= nil
        and n_post.preview:find("<", 1, true) == nil,
    tostring(n_post and n_post.text) .. "/" .. tostring(n_post and n_post.preview))
local n_comment = Client.notificationFromItem({
    type = "NewCommentReply",
    rootId = 671897, rootType = "Work",
    text = "Благодарю за внимание! 🤝&nbsp;",
    authorFIO = "Автор Книги",
    isRead = true,
})
check("notif: NewCommentReply — обсуждение книги → work_id, сущности убраны",
    n_comment ~= nil and n_comment.work_id == 671897
        and n_comment.text == "Автор Книги: Благодарю за внимание! 🤝"
        and n_comment.read == true,
    tostring(n_comment and n_comment.text))
local n_coll = Client.notificationFromItem({
    type = "CollectionUpdate",
    itemId = 1482,
    authorFIO = "Grizzliman",
    collectionTitle = "Монстр, моб, непись или владыка подземелья",
    isRead = false,
})
check("notif: CollectionUpdate — collection_id и название подборки",
    n_coll ~= nil and n_coll.collection_id == 1482
        and n_coll.text:find("обновление подборки «Монстр", 1, true) ~= nil,
    tostring(n_coll and n_coll.text))
local n_sys = Client.notificationFromItem({
    type = "SystemNotification",
    itemId = 0,
    text = "Вы успешно оплатили доступ к произведению. Спасибо за покупку!",
    isRead = false,
})
check("notif: SystemNotification — текст как есть, без переходов",
    n_sys ~= nil
        and n_sys.text:find("оплатили доступ", 1, true) ~= nil
        and n_sys.work_id == nil and n_sys.post_id == nil
        and n_sys.collection_id == nil,
    tostring(n_sys and n_sys.text))
check("notif: мусор без текста и ссылки → nil",
    Client.notificationFromItem("строка") == nil
        and Client.notificationFromItem({}) == nil)

local orig_getjson = Client.getJSON
local fail_next_getjson = false
Client.getJSON = function(self, url, headers)
    if fail_next_getjson then return { ok = false, error = "HTTP 500" } end
    if url:find("/v1/notification/check", 1, true) then
        return { ok = true, data = {
            UserNotificationCount = 3, UnreadCommentCount = 1, UnreadPMCount = 2 } }
    end
    return { ok = false, error = "HTTP 500" }
end
local counters_n = Client:getNotificationCounters()
check("notif: счётчики check → notifications/comments/pm",
    counters_n ~= nil and counters_n.notifications == 3
        and counters_n.comments == 1 and counters_n.pm == 2,
    tostring(counters_n))
fail_next_getjson = true
check("notif: ошибка сети → счётчики nil",
    Client:getNotificationCounters() == nil)
Client.getJSON = orig_getjson

local orig_ensure = Client.ensureApiToken
Client.ensureApiToken = function(self) return { ok = true } end
local orig_fetch_body = Client._fetchBody
local captured_urls = {}
Client.getJSON = function(self, url, headers)
    captured_urls[#captured_urls + 1] = url
    return { ok = true, data = { items = {
        { type = "NewWork", itemId = 689540, title = "Книга из ленты",
            workAuthorFIO = "Автор Ленты", isRead = false,
            creationTime = "2026-12-09T14:42:22Z" },
        { type = "SystemNotification", itemId = 0,
            text = "сообщение системы", isRead = true },
    }, more = true } }
end
local feed_n = Client:getNotifications()
check("notif: лента — take=20 по умолчанию, элементы разобраны (camelCase)",
    feed_n ~= nil and feed_n.ok == true and #feed_n.items == 2
        and feed_n.items[1].work_id == 689540
        and feed_n.items[2].text == "сообщение системы"
        and feed_n.more == true
        and captured_urls[1] and captured_urls[1]:find("take=20", 1, true) ~= nil,
    tostring(feed_n and #feed_n.items) .. "/" .. tostring(captured_urls[1]))
Client:getNotifications(99)
check("notif: take ограничен сверху 50",
    captured_urls[2] and captured_urls[2]:find("take=50", 1, true) ~= nil,
    tostring(captured_urls[2]))
Client.getJSON = orig_getjson

local captured_posts = {}
Client._fetchBody = function(self, opts)
    captured_posts[#captured_posts + 1] = opts
    return { ok = true, status = 200 }
end
local mark_n = Client:markAllNotificationsRead()
check("notif: отметить всё прочитанным — POST mark-all-as-read",
    mark_n ~= nil and mark_n.ok == true
        and captured_posts[1].method == "POST"
        and captured_posts[1].url:find("mark-all-as-read", 1, true) ~= nil,
    tostring(mark_n and mark_n.ok))
Client._fetchBody = orig_fetch_body
Client.ensureApiToken = orig_ensure

-- окно чтения поста: ATWebParse.parsePostPage + Client:fetchPostText
local ATWebParse = require("ATWebParse")
local post_html = [[
<html><head><title>Тест поста / Тест Автор @login. Опубликовано: 9 дек. 2026</title></head>
<body><article class="post full-post">
<div class="post-header"><h1>Тест поста</h1></div>
<div class="fr-view rich-content"><p>Первый абзац текста.</p>
<div class="gallery"><div><p>Абзац во вложенном div.</p></div></div>
<p><img src="s.jpg" class="emojione" alt="🙂"> смайл и текст.</p>
<p><img src="big.jpg"></p>
<p></p>
</div>
</article></body></html>
]]
local parsed_post = ATWebParse.parsePostPage(post_html)
check("notif: parsePostPage — заголовок, вложенные div, абзацы, иллюстрация",
    parsed_post.title == "Тест поста"
        and #parsed_post.paragraphs == 4
        and parsed_post.paragraphs[1] == "Первый абзац текста."
        and parsed_post.paragraphs[2] == "Абзац во вложенном div."
        and parsed_post.paragraphs[3] == "🙂 смайл и текст."
        and parsed_post.paragraphs[4] == "(иллюстрация)",
    tostring(parsed_post.title) .. "/" .. table.concat(parsed_post.paragraphs, "|"))
local orig_fetch_site = Client._fetchSitePage
Client._fetchSitePage = function(self, url)
    captured_urls[#captured_urls + 1] = url
    return { ok = true, html = post_html }
end
local post_text = Client:fetchPostText(1014053)
check("notif: fetchPostText — ok, заголовок и абзацы из страницы",
    post_text ~= nil and post_text.ok == true
        and post_text.title == "Тест поста" and #post_text.paragraphs == 4
        and captured_urls[#captured_urls]:find("/post/1014053", 1, true) ~= nil,
    tostring(post_text and post_text.ok))
Client._fetchSitePage = function(self, url)
    return { ok = true, html = "ddos-guard challenge page" }
end
check("notif: fetchPostText — заглушка DDoS-Guard → ошибка",
    Client:fetchPostText(1).ok == false)
Client._fetchSitePage = orig_fetch_site

-- экран уведомлений: кеш → счётчик меню, строки списка, действия
Storage:write("notification_cache", {
    counters = { notifications = 3, comments = 1, pm = 2 },
    items = {
        { id = "1", text = string.rep("гл", 200), epoch = os.time() - 3600,
            read = false, work_id = 777 },
        { id = "2", text = "Ответ на комментарий", epoch = os.time(), read = true },
    },
    fetched_at = os.time(),
})
check("notif: суммарный непрочитанный счётчик = 6",
    plugin25:notificationUnreadCount() == 6,
    tostring(plugin25:notificationUnreadCount()))
local notif_items = plugin25:buildNotificationsItems()
local notif_texts = {}
for _, it in ipairs(notif_items) do notif_texts[#notif_texts + 1] = tostring(it.text) end
local notif_joined = table.concat(notif_texts, "\n")
check("notif: экран — сводка, ● у непрочитанного, действия",
    notif_joined:find("Непрочитанные: уведомления 3", 1, true) ~= nil
        and notif_joined:find("● ", 1, true) ~= nil
        and notif_joined:find("Обновить уведомления", 1, true) ~= nil
        and notif_joined:find("Отметить всё прочитанным", 1, true) ~= nil,
    tostring(#notif_items) .. " строк")
check("notif: длинный текст уведомления обрезан без разрыва UTF-8",
    #notif_items[2].text <= 150 and notif_items[2].text:find("…", 1, true) ~= nil,
    tostring(#notif_items[2].text))
local main_menu_n = plugin25:buildMainMenuItems()
local menu_has_notif = false
for _, it in ipairs(main_menu_n) do
    if tostring(it.text):find("Уведомления сайта %(6%)") then menu_has_notif = true end
end
check("notif: пункт главного меню со счётчиком «Уведомления сайта (6)»",
    menu_has_notif)
plugin25:showNotificationDetails({ work_id = 777, text = "Новая глава" })
check("notif: тап по уведомлению книги открывает меню книги",
    plugin25._menu_stack ~= nil and #plugin25._menu_stack >= 1
        and tostring(plugin25._menu_stack[#plugin25._menu_stack].title)
            :find("Новая глава", 1, true) ~= nil,
    tostring(plugin25._menu_stack and plugin25._menu_stack[#plugin25._menu_stack].title))
plugin25:closeMenu()

------------------------------------------------------------------------
-- 15. таймер прошивки (закрытие InfoMessage), обложка серверных FB2,
--     картинки глав по центру страницы
------------------------------------------------------------------------

print("-- таймеры, обложка, картинки")

local UIM15 = require("koshim.uimanager")

-- a) одиночное сообщение: timeout=4 по умолчанию, подсказки «закроется
-- само…» убраны, UIM:show arm-ит таймер прошивки, тик закрывает окно
local msg15 = InfoMessage25:new{ text = "Сообщение, которое должно закрыться само." }
msg15:paint()
check("timer: одиночное сообщение получило timeout=4", msg15.timeout == 4,
    tostring(msg15.timeout))
check("timer: подсказки «закроется само…» убраны — футер пуст", #msg15._foot == 0,
    tostring(#msg15._foot))
local armed_before = #timer_armed
UIM15._timers = {} -- чистый лист: только таймер этого сообщения
UIM15:show(msg15)
local armed_ms = timer_armed[#timer_armed]
check("timer: UIM:show поставил таймер прошивки",
    #timer_armed == armed_before + 1 and armed_ms ~= nil
        and armed_ms >= 100 and armed_ms <= 4000,
    tostring(armed_ms))
local pager15 = InfoMessage25:new{ text = long25 }
pager15:ensure_pages()
check("timer: многостраничное окно не закрывается само",
    pager15.timeout == nil and #pager15._pages > 1,
    tostring(pager15.timeout) .. "/" .. tostring(#pager15._pages))
local err15 = InfoMessage25:new{ text = "Ошибка с явным таймаутом.", timeout = 10 }
err15:ensure_pages()
check("timer: явный timeout не перекрывается", err15.timeout == 10)
local stack15 = #UIM15._stack
UIM15._timers[#UIM15._timers].at = os.time() - 1 -- дедлайн в прошлое
check("timer: тик (app.on_timer) закрыл сообщение", pcall(function()
    app.on_timer()
end) and #UIM15._stack == stack15 - 1,
    "стек " .. tostring(#UIM15._stack) .. "/" .. tostring(stack15))

-- b) обложка серверных FB2: coverpage в title-info, binary в конец,
-- флаг в манифесте, идемпотентность
local tin_jpeg = "\255\216\255\224\0\16JFIF\0\1\1\0\0\1\0\1\0\0" -- JPEG-магия, >=12 байт
mock_routes[#mock_routes + 1] = {
    pattern = "images%.author%.today/cover%-test%.jpg",
    response = function()
        return 200, { ["content-type"] = "image/jpeg" }, tin_jpeg
    end,
}
Storage:write("add_cover", true)
local fb2_15 = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    .. '<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">'
    .. "<description><title-info><genre>network_literature</genre><book-title>Тест</book-title>"
    .. '<sequence name="Цикл"/><lang>ru</lang></title-info>'
    .. "<document-info><id>h2f2l_1</id><version>1.0</version></document-info></description>"
    .. "<body><section><p>Текст.</p></section></body></FictionBook>"
local cover_entry = { id = "888", server_built = true, path = TMP .. "/cover_test.fb2" }
Storage:writeFile(cover_entry.path, fb2_15)
-- (inject_server_cover — локальная функция main.lua; тест-хук _inject_server_cover)
local main_mod15 = require("main")
main_mod15._inject_server_cover(cover_entry,
    { id = 888, coverUrl = "https://images.author.today/cover-test.jpg?format=webp" })
local data15 = Storage:readFile(cover_entry.path)
local cp_at = data15 and data15:find('<coverpage><image l:href="#cover.jpg"/></coverpage>', 1, true)
local ti_at = data15 and data15:find("<title-info>", 1, true)
local seq_at = data15 and data15:find("<sequence", 1, true)
local lang_at = data15 and data15:find("<lang>", 1, true)
local bin_at = data15 and data15:find('<binary id="cover.jpg"', 1, true)
local fbend_at = data15 and data15:find("</FictionBook>", 1, true)
check("cover: coverpage вставлен в title-info до <sequence> (порядок схемы FB2)",
    cp_at and ti_at and seq_at and cp_at > ti_at and cp_at < seq_at,
    tostring(cp_at) .. "/" .. tostring(seq_at))
check("cover: binary обложки перед </FictionBook>",
    bin_at and fbend_at and bin_at < fbend_at
        and data15:find(FB2Lib15 and FB2Lib15.base64(tin_jpeg) or "", 1, true) ~= nil,
    tostring(bin_at) .. "/" .. tostring(fbend_at))
check("cover: манифест помечен cover_injected", cover_entry.cover_injected == true)
local size15 = #data15
local entry15b = { id = "888", server_built = true, path = cover_entry.path }
main_mod15._inject_server_cover(entry15b, { id = 888,
    coverUrl = "https://images.author.today/cover-test.jpg" })
check("cover: повторная вставка пропущена (файл не тронут)",
    entry15b.cover_injected == true and #Storage:readFile(cover_entry.path) == size15)

-- c) картинки глав: <p><img/></p> и <div><img/></div> → <image> напрямую
-- в section (читалка рендерит блоком по центру), смешанный абзац не тронут
local xml15 = FB2:build({
    id = "77", title = "Картинки", author = "Автор",
}, {
    { id = 1, title = "Глава", html = "<p>Текст до.</p>"
        .. '<p><img src="a.jpg"/></p>'
        .. '<div><img src="b.jpg"/></div>'
        .. "<p>Текст с картинкой <img src=\"c.jpg\"/> внутри.</p>" },
}, { add_cover = false, add_images = true, fetch_image = function(url)
        return { ok = true, data = "IMG:" .. url, mime = "image/jpeg" }
    end })
check("img: <p><image> больше не выводится — картинка вне абзаца",
    xml15:find("<p><image", 1, true) == nil)
check("img: картинка из <p> вынесена в section",
    xml15:find('<image l:href="#image1.jpg"></image>', 1, true) ~= nil)
check("img: картинка из div/figure вынесена в section",
    xml15:find('<image l:href="#image2.jpg"></image>', 1, true) ~= nil)
check("img: binary обеих картинок на месте",
    xml15:find('<binary content-type="image/jpeg" id="image1.jpg">', 1, true) ~= nil
        and xml15:find('<binary content-type="image/jpeg" id="image2.jpg">', 1, true) ~= nil)
check("img: смешанный абзац (текст+картинка) остался абзацем",
    xml15:find("Текст с картинкой", 1, true) ~= nil
        and xml15:find('<image l:href="#image3.jpg"></image>', 1, true) ~= nil)

------------------------------------------------------------------------
-- 16. Яндекс Книги v2.4: «← Назад» в полосе, сортировки, вид-карточки
------------------------------------------------------------------------

-- do..end: локальные секции освобождают регистры (лимит LuaJIT — 200
-- активных локальных на функцию, основной чанк теста уже на пределе)
do
local ybcovers25 = require("yb_covers")
local YBMenu25 = require("YandexBooksMenu")
check("yb: covers.sniff — jpeg/png/webp/короткое",
    ybcovers25.sniff(tin_jpeg) == "image/jpeg"
        and ybcovers25.sniff("\137PNG\r\n\26\n" .. string.rep("x", 8)) == "image/png"
        and ybcovers25.sniff("RIFFxxxxWEBPxyz") == "image/webp"
        and ybcovers25.sniff("коротко") == nil)

-- устойчивая сортировка: имя А→Я, автор без пропусков, прогресс
local briefs25 = {
    { name = "Ясно", authors = "Ажа", listeners = 5 },
    { name = "Берег", authors = nil, listeners = 50 },
    { name = "Ажур", authors = "Борис", listeners = nil },
}
local by_name25 = YBMenu25._test_apply_sort(briefs25,
    YBMenu25._test_sorters.brief, "name")
check("yb: сортировка по названию (А→Я)",
    by_name25[1].name == "Ажур" and by_name25[2].name == "Берег"
        and by_name25[3].name == "Ясно")
local by_author25 = YBMenu25._test_apply_sort(briefs25,
    YBMenu25._test_sorters.brief, "author")
check("yb: сортировка по автору — без автора в конец",
    by_author25[1].name == "Ясно" and by_author25[2].name == "Ажур"
        and by_author25[3].name == "Берег")
local lib_books25 = {
    { name = "Начатая", percent = 40 },
    { name = "Не открытая" },
    { name = "Дочитанная", finished = true },
}
local by_prog25 = YBMenu25._test_apply_sort(lib_books25,
    YBMenu25._test_sorters.library, "progress")
check("yb: сортировка по прогрессу — непрочитанные сверху, прочитанная в конец",
    by_prog25[1].name == "Не открытая" and by_prog25[2].name == "Начатая"
        and by_prog25[3].name == "Дочитанная")
check("yb: default — порядок не меняется",
    YBMenu25._test_apply_sort(briefs25, YBMenu25._test_sorters.brief, "default")[1].name
        == "Ясно")

-- список «Мои книги» целиком: строка сортировки, полоса (toggle+back),
-- строки книг; обложки без cover_url не дёргают сеть
local gql_calls25 = 0
local UIM_yb25 = require("koshim.uimanager")
local yb_ctx25 = { gql = {
    library = function(self, login, params)
        gql_calls25 = gql_calls25 + 1
        return { ok = true, items = {
            { kind = "TextBook", uuid = "yb_uuid_a", name = "Книга А",
              authors = "Автор А", available = true, in_library = true },
            { kind = "TextBook", uuid = "yb_uuid_b", name = "Книга Б",
              authors = "Автор Б", available = true, in_library = true },
        }, cursor = nil }
    end,
} }
-- library_page не использует self — вызов в стиле модуля
YBMenu25.library_page(nil, yb_ctx25, "login", "ALL", "", 1)
local yb_top25 = UIM_yb25._stack[#UIM_yb25._stack]
local yb_menu25 = yb_top25 and yb_top25[1]
check("yb: список библиотеки — «Сортировка: …» первой строкой",
    yb_menu25 and #yb_menu25.item_table >= 3
        and tostring(yb_menu25.item_table[1].text):find("Сортировка", 1, true) ~= nil)
check("yb: список библиотеки — тулбар: выход/сортировка/вид одной полосой",
    yb_menu25 and type(yb_menu25._toggle_zones) == "table"
        and #yb_menu25._toggle_zones == 3
        and yb_menu25._toggle_zones[1].id == 4
        and yb_menu25._toggle_zones[2].id == 6
        and yb_menu25._toggle_zones[3].id == 5
        and yb_menu25.back ~= nil and yb_menu25.back.text == "← Выход")
check("yb: строки книг — карточки простого вида (без обложки, автор в card)",
    yb_menu25.item_table[2].text == "Книга А"
        and type(yb_menu25.item_table[2].card) == "table"
        and yb_menu25.item_table[2].card.cover_id == nil
        and yb_menu25.item_table[2].card.cover_url == nil
        and yb_menu25.item_table[2].card.author == "Автор А")
check("yb: сеть при показе списка без cover_url не дёргалась (1 запрос gql)",
    gql_calls25 == 1)
-- карточки скетча: маппинг строки в card (птичка/точка/дата/прогресс —
-- что row_of не дал, слота нет) и процент lib_row в полосу
local yb_card25 = YBMenu25._test_brief_to_card(
    { text = "Книга А", subtitle = "Автор А", info = "в библиотеке",
      progress = 30 }, "http://cover", "yb_uuid_a")
check("yb: строка → карточка скетча (автор/бейджи/прогресс, слоты nil)",
    yb_card25.card.author == "Автор А"
        and yb_card25.card.badges == "в библиотеке"
        and yb_card25.card.progress == 30
        and yb_card25.card.cover_id == "yb_uuid_a"
        and yb_card25.card.cover_url == "http://cover"
        and yb_card25.card.synced == nil and yb_card25.card.date == nil)
check("yb: lib_row — процент в полосу, у дочитанной полосы нет",
    YBMenu25._test_lib_row({ name = "Н", percent = 40 }).progress == 40
        and YBMenu25._test_lib_row(
            { name = "Д", finished = true, percent = 100 }).progress == nil)
end -- do (секция 16)

------------------------------------------------------------------------
-- Секция 17: Book services API — перенос исследования (патч 0006):
-- YB REST v5 + витрины мобильного шлюза, клиент ЛитРес, клиент WB Книг.
-- Всё офлайн: маршруты мока + фикстуры (tests/fixtures/yandex_mobile).
------------------------------------------------------------------------
print("-- book services: перенос исследования")

-- тело секции — в функции: у главного чанка лимит LuaJIT — 200 локалов
local function smoke_section17()
local ATUtilsBS = require("ATUtils")
local jsoncBS = ATUtilsBS.json
local ybjsonBS = require("yb_json")

-- 17.1. Реестр: новые модули зарегистрированы
local registryBS = dofile(root .. "/lua/settings.lua")
local reg_names = {}
for _, m in ipairs(registryBS.modules) do reg_names[m.name] = m.title end
check("bs: ЛитРес и WB Книги в settings.lua", reg_names.litres == "ЛитРес"
    and reg_names.wb_books == "WB Книги")

-- 17.2. Дескрипторы модулей загружаются (main.lua → меню-файлы)
local lit_main_ok, lit_main = pcall(dofile,
    root .. "/lua/modules/litres/main.lua")
local wb_main_ok, wb_main = pcall(dofile,
    root .. "/lua/modules/wb_books/main.lua")
check("bs: дескрипторы модулей (name/title/show)",
    lit_main_ok and lit_main.name == "litres" and lit_main.title == "ЛитРес"
        and type(lit_main.show) == "function"
    and wb_main_ok and wb_main.name == "wb_books"
        and wb_main.title == "WB Книги"
        and type(wb_main.show) == "function")

-- 17.3. Мобильные операции: байт-в-байт с фикстурами (белый список шлюза)
local mobile_ops = require("yb_mobile_ops")
local mob_bad = 0
for _, op in ipairs({ "RootShowcases", "Showcase", "Section", "BookRelations" }) do
    local f = io.open(root .. "/tests/fixtures/yandex_mobile/"
        .. op .. ".json", "rb")
    local raw = f and f:read("*a") or nil
    if f then f:close() end
    local decoded = raw and jsoncBS.decode(raw) or nil
    if not (decoded and decoded.query == mobile_ops[op]) then
        mob_bad = mob_bad + 1
    end
end
check("bs: yb_mobile_ops == фикстурам байт-в-байт (4 операции)", mob_bad == 0)

-- 17.4. yb_json.array: пустой список ≠ пустой объект (схемы мобильного
-- шлюза требуют [], объекты ломают запрос — live-400 ловили в песочнице)
check("bs: yb_json.array({}) → []", ybjsonBS.encode(ybjsonBS.array({})) == "[]")
check("bs: yb_json.encode({}) → {} (bff-контракт сохранён)",
    ybjsonBS.encode({}) == "{}")

-- 17.5. YB REST v5: каталог, карточка, обязательный role у автора
mock_routes[#mock_routes + 1] = {
    pattern = "api%.bookmate%.ru/api/v5/catalog",
    response = function()
        return 200, {},
            '{"topics":[{"uuid":"T1","title":"Тема","subtopics":[]}]}'
    end,
}
mock_routes[#mock_routes + 1] = {
    pattern = "api%.bookmate%.ru/api/v5/books/AbCd1234$",
    response = function()
        return 200, {},
            '{"book":{"uuid":"AbCd1234","title":"Книга","authors":"Автор",'
            .. '"annotation":"Аннотация","can_be_read":true,"readers_count":10,'
            .. '"topics":[{"title":"Жанр"}],"publishers":[{"name":"Издательство"}]}}'
    end,
}
local bs_rest_auth_url
mock_routes[#mock_routes + 1] = {
    pattern = "api%.bookmate%.ru/api/v5/authors/[%w]+/books",
    response = function(url)
        bs_rest_auth_url = url
        return 200, {},
            '{"books":[{"uuid":"B1","title":"Т1","authors":"А"}]}'
    end,
}
local YBRest = require("YandexBooksRest")
local bs_rest = YBRest:new{}
local bs_cat = bs_rest:catalog()
check("bs: YB REST /catalog → topics", bs_cat.ok
    and bs_cat.data[1].uuid == "T1", bs_cat.error or "?")
local bs_book = bs_rest:book("AbCd1234")
check("bs: YB REST /books/{uuid} → карточка", bs_book.ok
    and bs_book.data.title == "Книга" and bs_book.data.can_be_read == true,
    bs_book.error or "?")
local bs_auth = bs_rest:author_books("AuTh0r", nil, 1, 5)
check("bs: YB REST автор — role=author подставлен сам", bs_auth.ok
    and bs_rest_auth_url:find("role=author", 1, true) ~= nil,
    bs_rest_auth_url or "?")

-- 17.6. ЛитРес: SID из Netscape-куков, types повторами, Drm3-Key ретрай
local BS_LIT_SID = "smoke_sid_value"
local bs_lit_cookie_text = ".litres.ru\tTRUE\t/\tTRUE\t0\tSID\t"
    .. BS_LIT_SID .. "\n"
local LitresClientBS = require("LitresClient")
local bs_lit = LitresClientBS:new{ cookies_text = bs_lit_cookie_text }
check("bs: ЛитРес — SID из cookies-текста", bs_lit:has_session())

local bs_lit_search_url, bs_lit_headers
mock_routes[#mock_routes + 1] = {
    pattern = "api%.litres%.ru/foundation/api/search",
    response = function(url, method, headers)
        bs_lit_search_url = url
        bs_lit_headers = headers
        return 200, {},
            '{"status":200,"error":null,"payload":{"data":[{'
            .. '"type":"text_book","instance":{"id":55339991,"title":"Дюна",'
            .. '"cover_url":"/pub/c/cover/55339991.jpg","persons":['
            .. '{"full_name":"Фрэнк Герберт","role":"author"}]}}]}}'
    end,
}
local bs_sr = bs_lit:search_books("дюна", 5, 0)
check("bs: ЛитРес поиск — books из {type, instance}", bs_sr.ok
    and #bs_sr.data == 1 and bs_sr.data[1].title == "Дюна",
    bs_sr.error or "?")
check("bs: ЛитРес поиск — types=text_book повторами в URL (не запятая)",
    bs_lit_search_url:find("types=text_book", 1, true) ~= nil
        and bs_lit_search_url:find("types=text_book%%2C", 1, false) == nil,
    bs_lit_search_url)
local bs_sid_header_ok = false
for _, h in ipairs(bs_lit_headers or {}) do
    -- plain-поиск: `%-` после символа в паттерне — ленивый квантификатор
    if tostring(h):find("Session-Id: " .. BS_LIT_SID, 1, true) then
        bs_sid_header_ok = true
    end
end
check("bs: ЛитРес — Session-Id из SID в заголовках", bs_sid_header_ok)

local bs_lit_novel_url
mock_routes[#mock_routes + 1] = {
    pattern = "api%.litres%.ru/foundation/api/arts/facets",
    response = function(url)
        bs_lit_novel_url = url
        return 200, {},
            '{"status":200,"error":null,"payload":{"data":[{"id":1,'
            .. '"title":"Н","cover_url":"/pub/c/cover/1.jpg"}]}}'
    end,
}
local bs_nov = bs_lit:novelties(3, 0)
check("bs: ЛитРес новинки — o=new с languages=ru (иначе 500)", bs_nov.ok
    and bs_lit_novel_url:find("languages=ru", 1, true) ~= nil
        and bs_lit_novel_url:find("o=new", 1, true) ~= nil,
    bs_lit_novel_url or "?")

mock_routes[#mock_routes + 1] = {
    pattern = "api%.litres%.ru/foundation/api/arts/55339991$",
    response = function()
        return 200, { ["Drm3-Key"] = "1700000000:deadbeef" },
            '{"status":200,"error":null,"payload":{"data":{"id":55339991,'
            .. '"title":"Дюна","html_annotation":"<p>Текст</p>"}}}'
    end,
}
local bs_art = bs_lit:art(55339991)
check("bs: ЛитРес карточка — Drm3-Key в заголовках ответа", bs_art.ok
    and bs_art.headers ~= nil, bs_art.error or "?")

-- файл: первая попытка без подписи → 422; клиент добирает Drm3-Key из
-- карточки и повторяет с timestamp/md5 → ссылка
local bs_link_calls = 0
mock_routes[#mock_routes + 1] = {
    pattern = "api%.litres%.ru/foundation/api/arts/files/900/link",
    response = function(url)
        bs_link_calls = bs_link_calls + 1
        if url:find("timestamp=", 1, true) then
            return 200, {},
                '{"status":200,"payload":{"data":{"link":"https://cdn.example/file"}}}'
        end
        return 422, {},
            '{"status":422,"error":{"title":"Validation error"}}'
    end,
}
local bs_link = bs_lit:file_link(900, nil, false, 55339991)
check("bs: ЛитРес file_link — ретрай с подписью Drm3-Key", bs_link.ok
    and bs_link.link == "https://cdn.example/file" and bs_link_calls == 2,
    bs_link.error or ("calls=" .. bs_link_calls))

-- 17.6.1. ЛитРес личный контур (HAR сайта v1-v4 2026-12-20): «Мои книги»
-- (курсор after не перекодируется), вкладка «Читаю», autobookmark,
-- «прочитана» (PUT finish), бейдж прогресса списка
mock_routes[#mock_routes + 1] = {
    pattern = "foundation/api/users/me$",
    response = function()
        return 200, {},
            '{"status":200,"error":null,"payload":{"data":{"id":36987954,'
            .. '"login":"smoke@test"}}}'
    end,
}
local bs_my_url
mock_routes[#mock_routes + 1] = {
    pattern = "foundation/api/users/me/arts%?",
    response = function(url)
        bs_my_url = url
        return 200, {},
            '{"status":200,"error":null,"payload":{"pagination":{"next_page"'
            .. ':"/api/users/me/arts?limit=24&after=PmR0OjIwMTYtMDctMzEgMjA6'
            .. 'MTE6MTF%2BaTo3MDEyNDI3"},"data":[{"id":644805,"title":"Девятый"'
            .. ',"read_percent":82,"is_finished":false,"purchased_at":'
            .. '"2016-08-01T13:49:01","prices":{"final_price":369.0,'
            .. '"currency":"RUB"},"persons":[{"full_name":"А. Каменистый",'
            .. '"role":"author"}]}]}}'
    end,
}
local bs_my = bs_lit:my_arts("purchased", {})
check("bs: ЛитРес «Мои книги» — список с личными полями", bs_my.ok
    and #bs_my.data == 1 and bs_my.data[1].read_percent == 82
    and bs_my.data[1].purchased_at ~= nil,
    bs_my.error or "?")
check("bs: ЛитРес «Мои книги» — курсор after из next_page",
    bs_my.next_after ~= nil
        and bs_my.next_after:find("%2B", 1, true) ~= nil,
    tostring(bs_my.next_after))
local bs_more = bs_lit:my_arts("purchased", { after = bs_my.next_after })
check("bs: ЛитРес «Мои книги» — after НЕ перекодирован повторно (%2B, не %252B)",
    bs_more.ok and bs_my_url ~= nil
        and bs_my_url:find("after=PmR0OjIwMTYtMDctMzEgMjA6MTE6MTF%2BaTo3MDEyNDI3",
            1, true) ~= nil
        and bs_my_url:find("%252B", 1, true) == nil,
    bs_my_url or "?")

local bs_ip_url
mock_routes[#mock_routes + 1] = {
    pattern = "foundation/api/users/me/arts/in%-progress",
    response = function(url)
        bs_ip_url = url
        return 200, {},
            '{"status":200,"error":null,"payload":{"pagination":{},"data":'
            .. '[{"id":17086721,"title":"Хроники","read_percent":82,'
            .. '"is_finished":false}]}}'
    end,
}
local bs_ip = bs_lit:my_arts("in_progress", {})
check("bs: ЛитРес вкладка «Читаю» — art_groups=0&limit=10 в URL", bs_ip.ok
    and bs_ip.data[1].read_percent == 82
    and bs_ip_url:find("arts/in-progress?art_groups=0&limit=10", 1, true)
        ~= nil,
    bs_ip.error or (bs_ip_url or "?"))

local bs_prog_url
mock_routes[#mock_routes + 1] = {
    pattern = "fb3/autobookmark",
    response = function(url)
        bs_prog_url = url
        return 200, {},
            '{"status":200,"error":null,"payload":{"data":{"id":'
            .. '"bd80b33a-7b1b-4cce-9d4f-db42a65b6c47","xpointer":"/1/3/42/1.314"'
            .. ',"is_epub":false,"percent":66.0,"created_at":"2019-11-28T13:08:20"}}}'
    end,
}
local bs_prog = bs_lit:progress(6113315)
check("bs: ЛитРес прогресс — autobookmark percent 66.0, is_epub=false в URL",
    bs_prog.ok and bs_prog.data.percent == 66.0
        and bs_prog.data.xpointer ~= nil
        and bs_prog_url:find("is_epub=false", 1, true) ~= nil,
    bs_prog.error or (bs_prog_url or "?"))

local bs_fin_url, bs_fin_method
mock_routes[#mock_routes + 1] = {
    pattern = "arts/6113315/finish",
    response = function(url, method)
        bs_fin_url, bs_fin_method = url, method
        return 204, {}, ""
    end,
}
local bs_fin = bs_lit:finish(6113315)
check("bs: ЛитРес «прочитана» — PUT /users/{id}/arts/{art}/finish → 204",
    bs_fin.ok and bs_fin_url ~= nil
        and bs_fin_url:find("/users/36987954/arts/6113315/finish", 1, true)
            ~= nil
        and bs_fin_method == "PUT",
    tostring(bs_fin_url) .. " / " .. tostring(bs_fin_method))

local LitresMenuBS = require("LitresMenu")
check("bs: ЛитРес бейдж прогресса — Читаю/Прочитана/нет",
    LitresMenuBS.progress_badge{ read_percent = 82 } == "Читаю 82%"
        and LitresMenuBS.progress_badge{
            read_percent = 99, is_finished = true } == "Прочитана"
        and LitresMenuBS.progress_badge{ read_percent = 0 } == nil,
    tostring(LitresMenuBS.progress_badge{ read_percent = 82 }))

-- 0012 (лог устройства 2026-12-24, 8 крашей «attempt to compare number
-- with nil»): API отдаёт final_price без discount_percent — book_row
-- должен показывать цену без скидки, а не падать
local lr_row_nodisc = LitresMenuBS.book_row{
    id = 55339991, title = "Без скидки", persons = {},
    prices = { final_price = 299, currency = "RUB" } }
local lr_row_disc = LitresMenuBS.book_row{
    id = 55339992, title = "Со скидкой", persons = {},
    prices = { final_price = 299, currency = "RUB", discount_percent = 25 } }
local lr_row_free = LitresMenuBS.book_row{
    id = 55339993, title = "Бесплатная", persons = {}, is_free = true }
local LitresClientBS = require("LitresClient")
local lr_row_cover = LitresMenuBS.book_row{
    id = 55339994, title = "С обложкой", persons = {},
    prices = { final_price = 100 },
    cover_url = "/pub/c/cover/55339994_5.jpg" }
check("bs: ЛитРес book_row без discount_percent — цена без скидки",
    lr_row_nodisc.info == "цена: 299 руб."
        and lr_row_nodisc.price_value == 299,
    tostring(lr_row_nodisc.info))
check("bs: ЛитРес book_row со скидкой — метка с процентом",
    lr_row_disc.info == "цена: 299 руб. (скидка 25%)",
    tostring(lr_row_disc.info))
check("bs: ЛитРес book_row is_free — «бесплатно»",
    lr_row_free.info == "бесплатно",
    tostring(lr_row_free.info))
check("bs: ЛитРес book_row cover_url — метод, путь на CDN",
    lr_row_cover.cover_url == LitresClientBS.COVER_HOST
        .. "/pub/c/cover/55339994_5.jpg",
    tostring(lr_row_cover.cover_url))

-- 17.7. WB Книги: антибот-498 человеческим текстом, POST тела поиска,
-- ids повторами, шард обложки с ведущим нулём
local WBClientBS = require("WBBooksClient")
local bs_wb_search_body
mock_routes[#mock_routes + 1] = {
    pattern = "books%.wildberries%.ru/api/wb%-api/v2/elastic/search/books",
    response = function(url, method, headers, body)
        bs_wb_search_body = body
        return 200, {},
            '{"books":[{"id":"id1","name":"Дюна","type":"book",'
            .. '"acquisition_model":"ppd","authors":[{"name":"Герберт"}],'
            .. '"cover":{"path":"vol0/cover/p/id1/max.webp"}}],'
            .. '"counters":{"total_count_read":1,"total_count_audio":0}}'
    end,
}
local bs_wb_498_hit = false
local bs_wb_root_calls = 0   -- было глобальной — luacheck «undefined variable»
mock_routes[#mock_routes + 1] = {
    pattern = "books%.wildberries%.ru/api/wb%-api/v1/catalog/books/short",
    response = function(url)
        bs_wb_498_hit = bs_wb_498_hit
            or url:find("ids=comma%%2Cstyle", 1, false) ~= nil
        return 200, {}, '{"data":[{"id":"id1","name":"Дюна"}],"total":1}'
    end,
}
mock_routes[#mock_routes + 1] = {
    pattern = "books%.wildberries%.ru/$",
    response = function(url, method, headers, body)
        -- первое обращение — антибот, второе — живой сайт (счётчик ниже)
        bs_wb_root_calls = bs_wb_root_calls + 1
        if bs_wb_root_calls == 1 then
            return 498, {}, "antibot challenge"
        end
        return 200, {}, '<html data-subbrand="Books"></html>'
    end,
}
local bs_wb = WBClientBS:new{ json = jsoncBS,
    cookies_text = ".wildberries.ru\tTRUE\t/\tTRUE\t0\tx_wbaas_token\ttok\n" }
local bs_wb_search = bs_wb:search("дюна", 20, 0)
check("bs: WB поиск — POST с телом {query,limit,offset}", bs_wb_search.ok
    and #(bs_wb_search.data.books or {}) == 1
    and bs_wb_search.data.books[1].name == "Дюна"
    and bs_wb_search_body:find('"query":"дюна"', 1, true) ~= nil
    and bs_wb_search_body:find('"limit":20', 1, true) ~= nil,
    bs_wb_search.error or bs_wb_search_body or "?")
local bs_shorts = bs_wb:books_short("id1", 1, 5, 0)
check("bs: WB books_short — ids одним параметром", bs_shorts.ok
    and #bs_shorts.data == 1, bs_shorts.error or "?")
local bs_wb_check = bs_wb:check()
check("bs: WB check — 498 → «переэкспортируйте куки»", not bs_wb_check.ok
    and tostring(bs_wb_check.error):find("переэкспортируйте", 1, true) ~= nil,
    bs_wb_check.error or "?")
local bs_wb_check2 = bs_wb:check()
check("bs: WB check — 200 + data-subbrand → живой сайт", bs_wb_check2.ok
    and bs_wb_check2.real_site == true, bs_wb_check2.error or "?")
check("bs: WB обложка — шард с ведущим нулём",
    bs_wb:cover_url("id1", 1):find("books-basket-01", 1, true) ~= nil,
    bs_wb:cover_url("id1", 1))

-- WB прогресс + «Мои книги» (site-API, HAR v2/v3 2026-12-20):
-- GET …/progress отдаёт {progress_data:{cfi}, progress_percent,
-- updated_at}; PUT …/progress — 200 с ПУСТЫМ телом; «Мои книги» —
-- /api/v2/catalog/book/my с book_type/category/limit/sort/offset.
local bs_wb_put_body, bs_wb_put_url, bs_wb_my_url
mock_routes[#mock_routes + 1] = {
    pattern = "books%.wildberries%.ru/api/v1/acc/bookshelf/book/id1/progress$",
    response = function(url)
        return 200, {},
            '{"progress_data":{"cfi":"c6NQB5TXKMIM.html!'
            .. '/2/4/2/206[IRkx1Rw4s8]:1"},"progress_percent":0.0336917136,'
            .. '"updated_at":"2026-12-20T21:07:24.918914+03:00"}'
    end,
}
mock_routes[#mock_routes + 1] = {
    pattern = "books%.wildberries%.ru/api/v1/acc/bookshelf/progress$",
    response = function(url, method, headers, body)
        bs_wb_put_url, bs_wb_put_body = url, body
        return 200, {}, ""
    end,
}
mock_routes[#mock_routes + 1] = {
    pattern = "books%.wildberries%.ru/api/v2/catalog/book/my",
    response = function(url)
        bs_wb_my_url = url
        return 200, {},
            '{"total_objects":1,"total_books":1,"total_audiobooks":0,'
            .. '"counts_by_category":{"0":1,"3":1},"books":[{"id":"id1",'
            .. '"name":"Дюна","type":"book","acquisition_model":"mix",'
            .. '"authors":[{"name":"Герберт"}],"categories":[3],'
            .. '"files":{"full":"vol5/book/id1/978.epub",'
            .. '"parsed":"vol5/book/id1/content.json"},'
            .. '"meta":{"sample":{"path":"vol5/book/id1/sample/content.json"}}}]}'
    end,
}
local bs_prog = bs_wb:get_progress("id1")
check("bs: WB get_progress — cfi, доля, штамп",
    bs_prog.ok and bs_prog.data.progress_percent == 0.0336917136
        and bs_prog.data.progress_data.cfi
            :find("c6NQB5TXKMIM%.html!", 1, false) ~= nil
        and bs_prog.data.updated_at ~= nil,
    bs_prog.error or "?")
local bs_bad_percent = bs_wb:save_progress("id1", "c1.html!/2/4/2/2", 1.5)
local bs_bad_cfi = bs_wb:save_progress("id1", "нет-cfi", 1)
check("bs: WB save_progress — валидация (percent вне 0..1, нет cfi)",
    bs_bad_percent and not bs_bad_percent.ok
        and bs_bad_cfi and not bs_bad_cfi.ok,
    tostring(bs_bad_percent and bs_bad_percent.error) .. "/"
        .. tostring(bs_bad_cfi and bs_bad_cfi.error))
local bs_saved = bs_wb:save_progress("id1", "c1.html!/2/4/2/2", 1)
check("bs: WB save_progress — PUT 200 с пустым телом → ok",
    bs_saved.ok and bs_saved.data == nil, bs_saved.error or "?")
local bs_put_decoded = jsoncBS.decode(bs_wb_put_body or "")
check("bs: WB save_progress — тело {book_id, progress_data, percent}",
    bs_put_decoded and bs_put_decoded.book_id == "id1"
        and bs_put_decoded.progress_data.cfi == "c1.html!/2/4/2/2"
        and bs_put_decoded.progress_percent == 1
        and bs_wb_put_url:find("/api/v1/acc/bookshelf/progress$", 1, false)
            ~= nil,
    bs_wb_put_body or "?")
local bs_my = bs_wb:my_books{}
check("bs: WB my_books — site-API, books[] с files.parsed",
    bs_my.ok and bs_my.data.total_books == 1
        and bs_my.data.books[1].files.parsed == "vol5/book/id1/content.json"
        and bs_my.data.books[1].categories[1] == 3,
    bs_my.error or "?")
check("bs: WB my_books — параметры окна /my-books",
    bs_wb_my_url ~= nil and bs_wb_my_url
        :find("book_type=book&category=0&limit=60"
            .. "&sort_dir=2&sort_val=2&offset=0", 1, false) ~= nil,
    bs_wb_my_url or "?")

-- GraphQL: неизвестная мобильная операция — понятная ошибка
local YBGraphQLBS = require("YandexBooksGraphQL")
local YBClientBS = require("YandexBooksClient")
local bs_gql = YBGraphQLBS:new{ http_client = YBClientBS.new{} }
local bs_badop = bs_gql:gql_mobile("NoSuchOp", {})
check("bs: gql_mobile — неизвестная операция без сети", not bs_badop.ok
    and tostring(bs_badop.error):find("неизвестная мобильная операция") ~= nil)

end
smoke_section17()

------------------------------------------------------------------------
-- 18. Cookievault (шифрованное хранилище кук) + sanitize_ncx (0016).
-- do…end: лимит LuaJIT — 200 локалов main-чанка, секция не добавляет
-- локалов верхнего уровня.
------------------------------------------------------------------------

do
local function smoke_section18()
print("-- cookievault (шифрованное хранилище)")

-- 18.1 AES: вектор openssl (ключ/IV/шифртекст зафиксированы байт-в-байт)
local aes = require("aes_cipher")
local key = string.char(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
    16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31)
local iv = string.char(16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28,
    29, 30, 31)
local aes_plain = "LoginCookie=secret_value_12345; x_wbaas_token=abc.def.ghi"
local aes_ct = aes.cbc_encrypt(aes_plain, key, iv)
local aes_expect = "\xc9\x86\xb2\xbd\x09\xc8\x29\x92\xca\xe4\x13\x60"
    .. "\x03\x89\xa7\xdc\x7f\x6e\xb3\xc5\x01\x56\x58\x40\x33\x8c\x5c\x45"
    .. "\x1b\x14\x2a\xef\x5b\xb6\xbc\x22\x4c\x22\x40\xca\xf6\x51\x17\xb8"
    .. "\xb3\x00\x11\xc0\x48\x22\x76\xb2\xa7\xf2\xc0\x81\x91\x0f\x2c\xd8"
    .. "\x9e\x63\x70\x43"
check("aes_cipher: openssl-вектор AES-256-CBC", aes_ct == aes_expect,
    "len=" .. #aes_ct)
local ybaes = require("yb_aes")
check("aes_cipher: round-trip через yb_aes.cbc_decrypt",
    ybaes.cbc_decrypt(iv .. aes_ct, key) == aes_plain)
check("aes_cipher: много-блочный round-trip",
    ybaes.cbc_decrypt(iv .. aes.cbc_encrypt(("Укрытие — тест "):rep(40),
        key, iv), key) == ("Укрытие — тест "):rep(40))

-- 18.2 Хранилище: импорт -> шифрование -> экспорт -> удаление
mock_host.fs_mkdir(TMP .. "/settings")
local Vault = require("cookievault")
local sample = table.concat({
    ".litres.ru\tTRUE\t/\tTRUE\t1798980939\tSID\tsid_secret_123",
    "www.litres.ru\tFALSE\t/\tFALSE\t1798980939\tf_partition\toff",
    "www.litres.ru\tFALSE\t/\tFALSE\t0\tTemporarySID\ttemp_cookie",
}, "\n") .. "\n"
local imported = Vault.import_text("litres", sample)
check("vault: импорт 3 кук", imported == 3, tostring(imported))
check("vault: база создана",
    mock_host.fs_mode(Vault._vault_path()) == "file",
    Vault._vault_path())
check("vault: ключ создан",
    mock_host.fs_mode(Vault.settings_dir() .. "/vault.key") == "file")

local raw = Vault._debug_raw_rows("litres")
check("vault: сырые строки — IV hex 32 символа", raw and #raw == 3
    and #raw[1][6] == 32, raw and #raw)
local plain_hex = ("sid_secret_123"):gsub(".", function(c)
    return ("%02x"):format(c:byte())
end)
check("vault: значения НЕ открытым текстом (hex+AES)", raw
    and not raw[1][7]:find(plain_hex, 1, true) and #raw[1][7] >= 32)

local jar = Vault.export_jar("litres")
local sid_value
for _, c in ipairs(jar) do
    if c.name == "SID" then sid_value = c.value end
end
check("vault: экспорт расшифровывает SID", sid_value == "sid_secret_123",
    tostring(sid_value))
local exp_text = Vault.export_text("litres")
check("vault: export_text обратно парсится (3 кук)",
    exp_text and #Vault._parse_netscape(exp_text) == 3)

-- ручной импорт файла (путь окна Cookies): import_text + удаление исходника
local src = TMP .. "/wb_cookies_manual.txt"
local wf = io.open(src, "wb")
wf:write("books.wildberries.ru\tTRUE\t/\tTRUE\t1798980939\tx_wbaas_token\twbaas_tok\n"
    .. "books.wildberries.ru\tTRUE\t/\tTRUE\t1798980939\twbid-sdk-access-token\tjwt_tok\n")
wf:close()
local mf = io.open(src, "rb")
local mtext = mf and mf:read("*a") or ""
if mf then mf:close() end
local mcount = Vault.import_text("wb_books", mtext)
os.remove(src)
check("vault: import_text импортировал 2, исходник удалён",
    mcount == 2 and mock_host.fs_mode(src) == nil, tostring(mcount))

local svcs = Vault.services()
local litres_row, wb_row
for _, s in ipairs(svcs) do
    if s.service == "litres" then litres_row = s end
    if s.service == "wb_books" then wb_row = s end
end
check("vault: services() видит оба сервиса с счётчиками",
    litres_row and litres_row.count == 3 and wb_row and wb_row.count == 2)

check("vault: remove() удаляет сервис", Vault.remove("litres") == 3)
local empty_jar = Vault.export_jar("litres")
check("vault: после remove() экспорт пуст", type(empty_jar) == "table"
    and #empty_jar == 0)

-- 18.3 Миграция AT-кук из настроек (открытый текст) в хранилище
local ATClient = require("AuthorTodayClient")
local ATStorage = require("AuthorTodayStorage")
Vault.remove("author_today") -- чистим то, что попало из секций 3/5
ATClient.cookies = nil
ATStorage:write("cookies", {
    ["https://author.today"] = { LoginCookie = "migrated_cookie_42" },
})
local at_jar = ATClient:_loadCookies()
check("vault: AT-jar мигрировал в шифрованное хранилище",
    at_jar["https://author.today"]
        and at_jar["https://author.today"].LoginCookie == "migrated_cookie_42",
    tostring(at_jar["https://author.today"]
        and at_jar["https://author.today"].LoginCookie))
local at_rows = Vault._debug_raw_rows("author_today")
check("vault: AT-куки в базе и не в открытом виде", at_rows and #at_rows >= 1
    and at_rows[1][7] ~= "migrated_cookie_42")
local st_cookies = ATStorage:read("cookies")
local st_empty = not st_cookies or next(st_cookies) == nil
check("vault: копия в настройках стёрта", st_empty)

-- 18.3b Прямая запись import_jar: значения с \t/\n/пустые — БЕЗ порчи.
-- Раньше jar гонялся через Netscape-текст и парсер резал значения по табу/
-- переносу ("a\tb" -> "a", "a\nb" -> "a"), пустые терялись (репро 2026-12-21).
Vault.remove("author_today")
local direct = Vault.import_jar("author_today", {
    ["https://author.today"] = {
        LoginCookie = "tab\tvalue", multiline = "a\nb", empty = "",
    },
})
check("vault: import_jar 3 кук (таб/перенос/пусто)", direct == 3, tostring(direct))
local djar = Vault.export_jar("author_today")
local dmap = {}
for _, c in ipairs(djar or {}) do dmap[c.name] = c.value end
check("vault: import_jar — таб не порчен", dmap.LoginCookie == "tab\tvalue",
    tostring(dmap.LoginCookie))
check("vault: import_jar — перенос не порчен", dmap.multiline == "a\nb",
    tostring(dmap.multiline))
check("vault: import_jar — пустое значение живо", dmap.empty == "",
    tostring(dmap.empty))

-- 18.3c Ключ потерян (power-off сразу после импорта: vault.key не дожил,
-- строки в базе остались): export отдаёт строки с value=nil, клиент
-- vault_jar_load обязан вернуть nil — иначе пустой non-nil jar съедает
-- fallback в Storage и куки теряются молча (PB632 2026-12-21).
os.remove(Vault.settings_dir() .. "/vault.key") -- ключ «пропал»
ATStorage:write("cookies", {
    ["https://author.today"] = { LoginCookie = "rescued_from_storage" },
})
ATClient.cookies = nil
local rescued = ATClient:_loadCookies()["https://author.today"] or {}
check("vault: потерянный ключ — fallback в Storage спасает старый jar",
    rescued.LoginCookie == "rescued_from_storage",
    tostring(rescued.LoginCookie))
local dead_rows = Vault.export_jar("author_today")
local dead_lc
for _, c in ipairs(dead_rows or {}) do
    if c.name == "LoginCookie" then dead_lc = c.value end
end
-- мёртвые строки с другими именами остаются (PK не совпадает) — важна
-- именно LoginCookie: перезаписана новым ключом при перемиграции
check("vault: после перезаписи LoginCookie жива (перемиграция)",
    dead_lc == "rescued_from_storage", tostring(dead_lc))

-- 18.3d JSON-выгрузка расширения браузера («Cookie-Editor»/«EditThisCookie»):
-- единое окно и vault.import_text принимают JSON — массив, одиночный объект
-- и обёртку {"cookies":[…]}; expirationDate дробный -> floor, сессионная кук
-- без срока -> 0, таб внутри значения живёт (JSON несёт строки как есть)
Vault.remove("author_today")
local ce_json = '[{"name":"LoginCookie","value":"json_sess_42","domain":".author.today",'
    .. '"path":"/","secure":true,"httpOnly":true,"expirationDate":1798980939.5},'
    .. '{"name":"TemporarySID","value":"tab\\tval","domain":".author.today",'
    .. '"path":"/","secure":false,"session":true},'
    .. '{"name":"f_partition","value":"off","domain":".litres.ru"}]'
local jcount = Vault.import_text("author_today", ce_json)
check("vault: JSON-выгрузка импортирована (3 кук)", jcount == 3, tostring(jcount))
local jjar = Vault.export_jar("author_today")
local jmap, jexp = {}, {}
for _, c in ipairs(jjar or {}) do jmap[c.name] = c.value; jexp[c.name] = c.expiry end
check("vault: JSON — LoginCookie расшифрован", jmap.LoginCookie == "json_sess_42",
    tostring(jmap.LoginCookie))
check("vault: JSON — expirationDate дробный -> floor",
    jexp.LoginCookie == 1798980939, tostring(jexp.LoginCookie))
check("vault: JSON — сессионная без срока -> expiry 0",
    jexp.TemporarySID == 0, tostring(jexp.TemporarySID))
check("vault: JSON — таб в значении не режется", jmap.TemporarySID == "tab\tval",
    tostring(jmap.TemporarySID))
local jpath = TMP .. "/ce_export.json"
local jf = io.open(jpath, "wb")
jf:write(ce_json)
jf:close()
local CI = require("cookieimport")
local jcheck, jerr = CI._inspect_file(jpath, "author_today")
check("cookieimport: JSON-файл принимается окном импорта (3 кук, без warn)",
    jcheck and jcheck.count == 3 and not jcheck.warn,
    tostring(jcheck and jcheck.count) .. "/" .. tostring(jerr))
os.remove(jpath)
check("vault: JSON-обёртка {cookies:[…]}",
    Vault.import_text("author_today",
        '{"cookies":[{"name":"LoginCookie","value":"wrapped","domain":".author.today"}]}')
        == 1)
check("vault: JSON-одиночная кук-выгрузка",
    Vault.import_text("author_today",
        '{"name":"LoginCookie","value":"single","domain":".author.today"}') == 1)
local wrap_jar = Vault.export_jar("author_today")
local wrap_val
for _, c in ipairs(wrap_jar or {}) do
    if c.name == "LoginCookie" then wrap_val = c.value end
end
check("vault: последний JSON-импорт перезаписал строку (PK service,name,domain)",
    wrap_val == "single", tostring(wrap_val))
ATClient.cookies = nil
check("AT: importCookieJar принимает JSON",
    ATClient:importCookieJar(ce_json).ok == true)
ATClient.cookies = nil
local at_json_pull = ATClient:_loadCookies()["https://author.today"] or {}
check("AT: JSON-куки дотянулись из vault",
    at_json_pull.LoginCookie == "json_sess_42", tostring(at_json_pull.LoginCookie))

-- 18.4 Единое окно импорта: реестр сервисов
local CookieImport = require("cookieimport")
check("cookieimport: 4 сервиса в реестре", #CookieImport.SERVICES == 4)
check("cookieimport: AT требует LoginCookie",
    CookieImport._service_by_id("author_today").required[1] == "LoginCookie")

-- 18.4.1 Автопоиск выгрузок *.txt/*.json в каталоге данных: выбор файла
-- списком вместо ввода имени с памяти (имя выгрузки заранее не известно)
local CDUMP = TMP .. "/cookie_dumps"
os.execute("rm -rf '" .. CDUMP .. "'; mkdir -p '" .. CDUMP .. "/folder.json'")
local function wdump(name, data, mtime)
    local p = CDUMP .. "/" .. name
    local f = io.open(p, "wb")
    f:write(data or "x")
    f:close()
    if mtime then os.execute("touch -d '" .. mtime .. "' '" .. p .. "'") end
    return p
end
wdump("dump_old.txt", "# Netscape HTTP Cookie File", "2026-12-01 10:00")
wdump("author.today (2026-12-21).json", ce_json, "2026-12-21 12:00")
wdump("DUMP.TXT", "anything", "2026-12-20 09:00")
wdump("notes.log", "log line")       -- не выгрузка: расширение .log
wdump(".hidden.json", "{}")          -- скрытые не предлагаем
wdump("page_dump.html", "<html>")    -- дампы разметки — не cookies
local dumps = CI.candidate_files(CDUMP)
local dnames = {}
for _, d in ipairs(dumps) do dnames[#dnames + 1] = d.name end
local djoined = table.concat(dnames, "\n")
check("cookieimport: автопоиск — .txt/.json найдены, регистр не важен",
    #dumps == 3, table.concat(dnames, ", "))
check("cookieimport: автопоиск — свежие сверху",
    (dumps[1] and dumps[1].name) == "author.today (2026-12-21).json"
        and (dumps[3] and dumps[3].name) == "dump_old.txt",
    table.concat(dnames, " | "))
check("cookieimport: автопоиск — служебные пропущены (log/html/каталог/dotfile)",
    not djoined:find("notes%.log") and not djoined:find("page_dump")
        and not djoined:find("folder%.json") and not djoined:find("hidden"),
    djoined)
check("cookieimport: автопоиск — полный путь и размер файла",
    (dumps[1] and dumps[1].path) == CDUMP .. "/author.today (2026-12-21).json"
        and (dumps[1] and dumps[1].size or 0) > 0)
check("cookieimport: автопоиск без аргумента — каталог данных по умолчанию",
    type(CI.candidate_files()) == "table")
local picked, refreshed
local pitems = CI._picker_items(dumps, {
    on_pick = function(p) picked = p end,
}, function() refreshed = true end)
check("cookieimport: пикер — файлы сверху + ручной ввод + обновить",
    #pitems == 5 and pitems[4].text == "Указать путь вручную…"
        and pitems[5].text == "Обновить список",
    tostring(#pitems))
pitems[1].callback()
check("cookieimport: пикер — выбор файла -> on_pick(полный путь)",
    picked == CDUMP .. "/author.today (2026-12-21).json", tostring(picked))
pitems[5].callback()
check("cookieimport: пикер — «Обновить список» перезапускает скан",
    refreshed == true)
os.execute("rm -rf '" .. CDUMP .. "'")

-- 18.4.2 Реальный тап по файлу в пикере: вся цепочка виджетов, как на
-- устройстве: M.show -> «Импортировать cookies…» -> список выгрузок ->
-- тап по файлу -> подтверждение. Раньше замыкание on_pick в path_screen
-- ссылалось на opts ДО объявления `local opts`: opts в нём была глобаль-
-- ной, тап по файлу падал молча («attempt to index global 'opts'",
-- cookieimport.lua:444, ruslibrary.log 2026-12-21), при том что юнит-тесты
-- пикера (18.4.1, прямой вызов _picker_items) проходили.
local UIM_ci = require("koshim.uimanager")
local lit_tap = TMP .. "/litres_tap_dump.txt"
local tf42 = io.open(lit_tap, "wb")
tf42:write("# Netscape HTTP Cookie File\n"
    .. ".litres.ru\tTRUE\t/\tTRUE\t1798980939\tSID\tsid_tap_1\n")
tf42:close()
Vault.remove("litres")
local base_depth = #UIM_ci._stack
local ci_root = CookieImport.show{ service = "litres" }
check("cookieimport: тап-цепочка — корневое окно показано",
    ci_root ~= nil and #UIM_ci._stack > base_depth)
local ci_import
for _, it in ipairs(ci_root[1].item_table) do
    if tostring(it.text):find("Импортировать", 1, true) then ci_import = it end
end
check("cookieimport: тап-цепочка — пункт импорта найден", ci_import ~= nil)
ci_import.callback() -- -> path_screen -> choose_file: список выгрузок
local ci_picker = UIM_ci._stack[#UIM_ci._stack]
local ci_pmenu = ci_picker and ci_picker[1]
local ci_file
for _, it in ipairs(ci_pmenu and ci_pmenu.item_table or {}) do
    if tostring(it.text):find("litres_tap_dump", 1, true) then ci_file = it end
end
check("cookieimport: тап-цепочка — выгрузка в списке найдена",
    ci_file ~= nil,
    ci_pmenu and tostring(#ci_pmenu.item_table) or "нет меню")
ci_file.callback() -- -> import_flow -> ConfirmBox поверх списка
local ci_box = UIM_ci._stack[#UIM_ci._stack]
check("cookieimport: тап-цепочка — подтверждение показано",
    ci_box ~= nil and type(ci_box.ok_callback) == "function")
ci_box.ok_callback() -- «Да»: импорт в vault + удаление исходника
local tap_jar = Vault.export_jar("litres") or {}
local sid_tap_ok = false
for _, c in ipairs(tap_jar) do
    if c.name == "SID" and c.value == "sid_tap_1" then sid_tap_ok = true end
end
check("cookieimport: тап-цепочка — SID в хранилище, файл удалён",
    sid_tap_ok and mock_host.fs_mode(lit_tap) == nil,
    tostring(#tap_jar) .. "/" .. tostring(mock_host.fs_mode(lit_tap)))
UIM_ci:close_all()
os.remove(lit_tap)

-- 18.4.3 Цепочка vault -> jar -> Cookie-заголовок на форме РЕАЛЬНОЙ
-- выгрузки «Cookie-Editor» (16 кук, LoginCookie 667 символов; PB632
-- 2026-12-22 «не могу обновить библиотеку»: лог говорил «кук в jar=16»,
-- но в vault лежал вчерашний сеанс — свежий файл до импорта не дошёл).
-- До сих пор все тестовые значения были <= 16 байт (один AES-блок),
-- длинные значения не покрывались ничем.
do
    local aes_enc = require("aes_cipher")
    local aes_dec = require("yb_aes")
    math.randomseed(20261222)
    local function alnum(n)
        local abc = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        local t = {}
        for _ = 1, n do
            local k = math.random(1, #abc)
            t[#t + 1] = abc:sub(k, k)
        end
        return table.concat(t)
    end
    local vkey = alnum(32)
    local aes_all = true
    for _, n in ipairs({ 0, 1, 15, 16, 17, 31, 32, 33, 64, 197, 500, 667, 668 }) do
        local s = alnum(n)
        local iv = alnum(16)
        local dec = aes_dec.cbc_decrypt(iv .. aes_enc.cbc_encrypt(s, vkey, iv), vkey)
        if dec ~= s then aes_all = false end
    end
    check("vault: aes roundtrip на длинах 0..700 (в т.ч. 667 = LoginCookie)",
        aes_all)

    -- форма выгрузки пользователя: имена как в Cookie-Editor
    local lc667 = alnum(667)
    local names = { "LoginCookie", "ngLoginCookie", "CSRFToken", "ngSessnCookie",
        "AT_RRG", "cw_conversation", "cw_user_iceBueRdCca74pdneiseQc4A",
        "backend_route", "country_code",
        "mobile-mode", "__ddg1_", "__ddg8_", "__ddg9_", "__ddg10_",
        "at.lib.other.so", "at.lib.reading.so" }
    local vals = { lc667 }
    for i = 2, #names do vals[i] = alnum(3 + (i * 13) % 90) end
    local parts = {}
    for i, nm in ipairs(names) do
        parts[#parts + 1] = string.format(
            '{"name":"%s","value":"%s","domain":"author.today","path":"/",'
            .. '"secure":true,"httpOnly":true,"hostOnly":true,"session":false}',
            nm, vals[i])
    end
    Vault.remove("author_today")
    local ce_n = Vault.import_text("author_today",
        "[" .. table.concat(parts, ",") .. "]")
    check("vault: JSON на 16 кук (LoginCookie=667) импортируется целиком",
        ce_n == 16, tostring(ce_n))
    ATClient.cookies = nil
    Client:performRequest({ url = "https://author.today/" })
    local hdr_cookie
    for i = #requests_seen, 1, -1 do
        local r = requests_seen[i]
        if r.url == "https://author.today/" and type(r.headers) == "table" then
            for _, h in ipairs(r.headers) do
                if tostring(h):find("^Cookie: ", 1, false) then hdr_cookie = h end
            end
            if hdr_cookie then break end
        end
    end
    check("vault: Cookie-заголовок присутствует в запросе", hdr_cookie ~= nil)
    local sent_body = hdr_cookie and hdr_cookie:sub(9) or ""
    local sent_pairs = 0
    for _ in sent_body:gmatch("[^;]+") do sent_pairs = sent_pairs + 1 end
    check("vault: в заголовке все 16 кук", sent_pairs == 16, tostring(sent_pairs))
    check("vault: LoginCookie=667 уходит в запрос без порчи",
        sent_body:find("LoginCookie=" .. lc667, 1, true) ~= nil)
    Vault.remove("author_today")
    ATClient.cookies = nil
end

-- 18.4.4 Замена сеанса при импорте: точная последовательность читалки
-- (PB632 2026-12-22, «импортировал свежий файл — Обновить всё равно
-- аноним»). Раньше import_text/import_jar делали только INSERT OR
-- REPLACE (ключ service+name+domain): jar-сохранения клиента с доменом
-- «https://author.today» переживали свежий импорт из файла
-- («author.today»/«.author.today»), и при слиянии в vault_jar_load
-- (ORDER BY domain) старые строки шли последними — в jar оставался
-- вчерашний LoginCookie (39 байт вместо 667).
do
    Vault.remove("author_today")
    Vault.import_jar("author_today", {
        ["https://author.today"] = { LoginCookie = "OLD_SESSION_DEAD_21DEC",
            ngLoginCookie = "OLD_NG", CSRFToken = "OLD_CSRF" },
    })
    -- свежая выгрузка из списка — БЕЗ remove(): как на устройстве
    Vault.import_text("author_today",
        '[{"name":"LoginCookie","value":"' .. ("F"):rep(667)
            .. '","domain":"author.today","path":"/"}]')
    local stale = false
    for _, r in ipairs(Vault.export_jar("author_today") or {}) do
        if r.value == "OLD_SESSION_DEAD_21DEC" then stale = true end
    end
    check("vault: import_text заменяет сеанс — старые строки «https://…» стёрты",
        not stale)
    ATClient.cookies = nil
    Client:performRequest({ url = "https://author.today/" })
    local hdr44
    for i = #requests_seen, 1, -1 do
        local r = requests_seen[i]
        if r.url == "https://author.today/" and type(r.headers) == "table" then
            for _, h in ipairs(r.headers) do
                if tostring(h):find("^Cookie: ", 1, false) then hdr44 = h end
            end
            if hdr44 then break end
        end
    end
    check("vault: после импорта в запрос уходит СВЕЖИЙ LoginCookie",
        hdr44 ~= nil
            and hdr44:find("LoginCookie=" .. ("F"):rep(667), 1, true) ~= nil
            and hdr44:find("OLD_SESSION_DEAD_21DEC", 1, true) == nil)
    -- пустой jar — «сохранить нечего»: строки хранилища не стираются
    local before44 = #(Vault.export_jar("author_today") or {})
    local empty44 = Vault.import_jar("author_today", {})
    local after44 = #(Vault.export_jar("author_today") or {})
    check("vault: пустой import_jar не стирает хранилище",
        empty44 == nil and after44 == before44 and after44 > 0,
        tostring(after44) .. "/" .. tostring(before44))
    Vault.remove("author_today")
    ATClient.cookies = nil
end

-- 18.5 sanitize_ncx: fixtoc-заглушки не попадают в оглавление
local ybopf = require("yb_opf")
local ncx_in = plug("yandex/fixtoc.ncx")
local function count_np(s)
    local n = 0
    for _ in s:gmatch("<navPoint%s") do n = n + 1 end
    return n
end
local ncx_out = ybopf.sanitize_ncx(ncx_in, "Укрытие. Книга 1. Иллюзия")
check("sanitize_ncx: 95 -> 90 точек (5 fixtoc-заглушек удалено)",
    count_np(ncx_in) == 95 and count_np(ncx_out) == 90,
    count_np(ncx_out))
check("sanitize_ncx: метки-имена файлов исчезли",
    ncx_out:find("ucsj9s75", 1, true) == nil
        and ncx_out:find("egqbt5j7", 1, true) == nil)
check("sanitize_ncx: главы сохранились",
    ncx_out:find("Часть первая. Холстон", 1, true) ~= nil
        and ncx_out:find("Примечания", 1, true) ~= nil)
check("sanitize_ncx: docTitle — название книги",
    ncx_out:find("Укрытие%. Книга 1%. Иллюзия</text>", 1, false) ~= nil)
check("sanitize_ncx: пустой navMap остаётся как есть",
    ybopf.sanitize_ncx("<ncx><navMap></navMap></ncx>")
        == "<ncx><navMap></navMap></ncx>")
end
smoke_section18()
end -- do (лимит локалов main-чанка)

------------------------------------------------------------------------

-- тело секции — в функции: у главного чанка лимит LuaJIT — 200 локалов
local function smoke_section19()
print("-- wb books: ридер-контур (HAR сессии чтения 2026-12-20)")
os.execute("mkdir -p " .. TMP)
local AT19 = require("ATUtils")
local json19 = AT19.json
local b64_19 = require("yb_base64")
local WBContent19 = require("WBBooksContent")
local WBClient19 = require("WBBooksClient")

-- 19.1 Пути публикации из карточки: files.parsed (SSR-форма),
-- meta.files, вывод полной книги из sample-пути (short-карточки
-- files не отдают — проверено HAR-ом site-API)
check("wb_reader: files.parsed (SSR-форма)",
    WBContent19.content_path_from_card{
        files = { parsed = "vol5/book/A1/content.json" } }
        == "vol5/book/A1/content.json")
check("wb_reader: meta.files.parsed",
    WBContent19.content_path_from_card{
        meta = { files = { parsed = "vol1/book/B2/content.json" } } }
        == "vol1/book/B2/content.json")
check("wb_reader: полная книга выводится из sample-пути",
    WBContent19.content_path_from_card{
        meta = { sample = { path = "vol9/book/C3/sample/content.json" } } }
        == "vol9/book/C3/content.json")
check("wb_reader: карточка без путей → nil",
    WBContent19.content_path_from_card{ id = "D4" } == nil)
check("wb_reader: sample_path — SSR и meta формы",
    WBContent19.sample_path_from_card{
        sample = { path = "vol1/book/E5/sample/content.json" } }
            == "vol1/book/E5/sample/content.json"
        and WBContent19.sample_path_from_card{
            meta = { sample = { path = "vol1/book/F6/sample/content.json" } } }
            == "vol1/book/F6/sample/content.json")

-- 19.2 id из ссылки/id и из пути публикации; имя файла
check("wb_reader: parse_book_id",
    WBContent19.parse_book_id(
        "https://books.wildberries.ru/ebook/QZIlhwx4xp/gore-ot-uma")
            == "QZIlhwx4xp"
    and WBContent19.parse_book_id(
        "books.wildberries.ru/book/AbCdEf1234") == "AbCdEf1234"
    and WBContent19.parse_book_id("QZIlhwx4xp") == "QZIlhwx4xp"
    and WBContent19.parse_book_id("абв") == nil
    and WBContent19.parse_book_id("") == nil)
check("wb_reader: book_id_from_path (в т.ч. sample)",
    WBContent19.book_id_from_path(
        "vol5/book/QZIlhwx4xp/sample/content.json") == "QZIlhwx4xp"
    and WBContent19.book_id_from_path("мусор") == nil)
check("wb_reader: safe_filename",
    WBContent19.safe_filename('А: "Б"/В?') == "А_ _Б__В_"
    and WBContent19.safe_filename("") == "book")

-- 19.3 Манифест: разбор, отсечение не-OPF (страница антибота)
check("wb_reader: манифест без base_path — ошибка",
    WBContent19.parse_manifest('{"toc":"","content":""}', json19) == nil)
local bad_ok19, bad_err19 = WBContent19.parse_manifest(
    '{"toc":"' .. b64_19.encode("<ncx><navMap></navMap></ncx>") .. '",'
    .. '"content":"' .. b64_19.encode("<html>антибот</html>") .. '",'
    .. '"base_path":"vol1/book/X/content"}', json19)
check("wb_reader: content без <package> отсекается", not bad_ok19
    and tostring(bad_err19):find("OPF", 1, true) ~= nil,
    tostring(bad_err19))

-- 19.4 Сквозное скачивание: мок контент-эндпоинта отдаёт манифест,
-- главу и PNG (все посты на один URL — адресация в теле {"path": …})
local ncx19 = '<ncx xmlns="http://www.daisy.org/z3986/ncx/" version="2005-1">'
    .. '<docTitle><text>Иное название</text></docTitle><navMap>'
    .. '<navPoint id="n1" playOrder="1"><navLabel><text>Глава раз</text>'
    .. '</navLabel><content src="ch1.html"></content></navPoint>'
    .. '</navMap></ncx>'
local opf19 = '<package version="2.0" unique-identifier="bookid" '
    .. 'xmlns="http://www.idpf.org/2007/opf"><metadata '
    .. 'xmlns:dc="http://purl.org/dc/elements/1.1/">'
    .. '<dc:identifier>WBid99</dc:identifier>'
    .. '<dc:title>Тестовая книга</dc:title><dc:creator>Автор Тест</dc:creator>'
    .. '<dc:language>ru-RU</dc:language></metadata>'
    .. '<manifest><item id="ch1" href="ch1.html" media-type="text/html">'
    .. '</item><item id="pic1" href="img/pic1.png" media-type="image/png">'
    .. '</item></manifest><spine><itemref idref="ch1"></itemref></spine>'
    .. '</package>'
local man19 = json19.encode({
    toc = b64_19.encode(ncx19),
    content = b64_19.encode(opf19),
    size = b64_19.encode('{"ch1.html": 100}'),
    base_path = "vol5/book/WBid99/content",
})
local png19 = string.char(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)
    .. string.char(0, 0, 0, 13) .. "IHDR"
local bs19_fail_png = false
local bs19_fail_manifest = false
local bs19_paths = {}
mock_routes[#mock_routes + 1] = {
    pattern = "books%.wildberries%.ru/api/v2/content/book",
    response = function(url, method, headers, body)
        local req = json19.decode(body or "")
        local p = type(req) == "table" and tostring(req.path or "") or ""
        bs19_paths[#bs19_paths + 1] = p
        if bs19_fail_manifest then return 498, {}, "antibot challenge" end
        if p:find("content%.json$") then
            return 200, {}, man19
        elseif p:find("ch1%.html$") then
            return 200, {}, "<html><body><p>Текст главы.</p></body></html>"
        elseif p:find("pic1%.png$") then
            if bs19_fail_png then return 404, {}, "no such file" end
            return 200, {}, png19
        end
        return 404, {}, "not found"
    end,
}
local wb19 = WBClient19:new{ json = json19,
    cookies_text = ".wildberries.ru\tTRUE\t/\tTRUE\t0\tx_wbaas_token\ttok\n" }
local pc19 = wb19:postContent("vol5/book/WBid99/content.json")
check("wb_reader: postContent — сырое тело манифеста", pc19.ok
    and pc19.body == man19, tostring(pc19.error))

local st19_n = 0
bs19_paths = {} -- manual postContent has already made its way into the log
local ok19, info19 = WBContent19.download_book(wb19,
    "vol5/book/WBid99/content.json", {
        out_path = TMP .. "/wb_reader_test.epub",
        on_status = function(_, _) st19_n = st19_n + 1 end,
    })
check("wb_reader: скачивание ok (главы/иллюстрации/title/id)",
    ok19 and info19.chapters == 1 and info19.images == 1
    and info19.title == "Тестовая книга"
    and info19.book_id == "WBid99"
    and info19.base_path == "vol5/book/WBid99/content"
    and st19_n > 0, tostring(not ok19 and info19 or "steps=" .. st19_n))
check("wb_reader: адресация ресурсов base_path/href",
    bs19_paths[1] == "vol5/book/WBid99/content.json"
    and bs19_paths[2] == "vol5/book/WBid99/content/ch1.html"
    and bs19_paths[3] == "vol5/book/WBid99/content/img/pic1.png",
    table.concat(bs19_paths, " | "))
local ep19 = readFile(TMP .. "/wb_reader_test.epub")
check("wb_reader: EPUB — PK, mimetype первый и STORE",
    ep19 and ep19:sub(1, 2) == "PK"
    and ep19:sub(31, 38) == "mimetype"
    and ep19:sub(9, 10) == "\x00\x00"
    and ep19:sub(39, 58) == "application/epub+zip",
    ep19 and ("len=" .. #ep19) or "нет файла")
check("wb_reader: в архиве контейнер/OPF/NCX/глава/PNG",
    ep19 ~= nil
    and ep19:find("META-INF/container.xml", 1, true) ~= nil
    and ep19:find("OEBPS/content.opf", 1, true) ~= nil
    and ep19:find("OEBPS/toc.ncx", 1, true) ~= nil
    and ep19:find("OEBPS/ch1.html", 1, true) ~= nil
    and ep19:find("OEBPS/img/pic1.png", 1, true) ~= nil
    and ep19:find("Текст главы.", 1, true) ~= nil
    and ep19:find(png19, 1, true) ~= nil)
check("wb_reader: docTitle NCX заменён названием книги",
    ep19 ~= nil and ep19:find("Тестовая книга</text>", 1, true) ~= nil
    and ep19:find("Иное название", 1, true) == nil)

-- 19.5 Пропуск картинки не фатален, 498 манифеста — человеческий текст
bs19_fail_png = true
local ok20, info20 = WBContent19.download_book(wb19,
    "vol5/book/WBid99/content.json",
    { out_path = TMP .. "/wb_reader_miss.epub" })
check("wb_reader: пропуск иллюстрации — skipped, images=0", ok20
    and info20 ~= nil and #(info20.skipped or {}) == 1
    and info20.skipped[1] == "img/pic1.png" and info20.images == 0,
    tostring(ok20 and table.concat(info20.skipped or {}, ",") or info20))
bs19_fail_png = false
bs19_fail_manifest = true
local ok21, err21 = WBContent19.download_book(wb19,
    "vol5/book/WBid99/content.json", {})
check("wb_reader: 498 манифеста — «переэкспортируйте»", not ok21
    and tostring(err21):find("переэкспортируйте", 1, true) ~= nil,
    tostring(err21))
bs19_fail_manifest = false
end
smoke_section19()

------------------------------------------------------------------------
-- AT: суточная перепроверка закрытых глав платной некупленной книги не
-- должна пересобирать файл (2026-12-25, «Хтонь мохнатый»: 15 закрытых
-- глав, текст не менялся с 14 декабря, а файл пересобирался ежедневно)

local function smoke_section_at_probe()
print("-- AuthorToday: probe-only перепроверка закрытых глав")
local ATprobe = require("author_today"):new()
local entry_same = { built_add_cover = true, built_add_images = false }
local D = "2026-12-14T09:00:00+00:00"
local function probe(opts, entry)
    return ATprobe:rebuildAfterProbe(entry or entry_same, opts)
end
local inc = { mode = "incremental", file_ok = true,
    remote_date = D, local_date = D, add_cover = true, add_images = false }

check("probe-only: ничего не скачалось, всё то же — файл не трогаем",
    probe({ fetched_ok = 0, mode = "incremental", file_ok = true,
        remote_date = D, local_date = D, add_cover = true, add_images = false }) == false,
    "ожидали false (не пересобирать)")
check("probe-only: главы скачались — пересобираем",
    probe({ fetched_ok = 2, mode = "incremental", file_ok = true,
        remote_date = D, local_date = D, add_cover = true, add_images = false }) == true,
    "ожидали true")
check("probe-only: режим «полная перекачка» — пересобираем",
    probe({ fetched_ok = 0, mode = "full", file_ok = true,
        remote_date = D, local_date = D, add_cover = true, add_images = false }) == true,
    "ожидали true")
check("probe-only: файла книги нет — пересобираем",
    probe({ fetched_ok = 0, mode = "incremental", file_ok = false,
        remote_date = D, local_date = D, add_cover = true, add_images = false }) == true,
    "ожидали true")
check("probe-only: дата книги новее (правка без изменения глав) — пересобираем",
    probe({ fetched_ok = 0, mode = "incremental", file_ok = true,
        remote_date = "2026-12-20T10:00:00+00:00", local_date = D,
        add_cover = true, add_images = false }) == true,
    "ожидали true")
check("probe-only: даты неизвестны (cookie-режим) — файл не трогаем",
    probe({ fetched_ok = 0, mode = "incremental", file_ok = true,
        remote_date = nil, local_date = nil, add_cover = true, add_images = false }) == false,
    "ожидали false")
check("probe-only: сменились настройки сборки — пересобираем",
    probe({ fetched_ok = 0, mode = "incremental", file_ok = true,
        remote_date = D, local_date = D, add_cover = false, add_images = false }) == true,
    "ожидали true")
check("probe-only: \\uXXXX-артефакты в манифесте — пересобираем",
    probe({ fetched_ok = 0, mode = "incremental", file_ok = true,
        remote_date = D, local_date = D, add_cover = true, add_images = false },
        { built_add_cover = true, built_add_images = false,
          title = "Книга \\u0412тест" }) == true,
    "ожидали true")
check("probe-only: книги ещё нет в манифесте — пересобираем",
    ATprobe:rebuildAfterProbe(nil, { fetched_ok = 0, mode = "incremental",
        file_ok = false, remote_date = D, local_date = nil,
        add_cover = true, add_images = false }) == true,
    "ожидали true")
end
smoke_section_at_probe()

------------------------------------------------------------------------
-- AT: итог синхронизации — какие книги обновлены, ±знаки, ±главы
-- (запрос 2026-12-25; знаки считаем по textLength сайта)

local function smoke_section_at_summary()
print("-- AuthorToday: итог синхронизации (±знаки, ±главы)")
local ATsum = require("author_today"):new()
local AU = require("ATUtils")

check("groupDigits: разряды", AU.groupDigits(1234567) == "1 234 567"
    and AU.groupDigits(999) == "999" and AU.groupDigits(1000) == "1 000"
    and AU.groupDigits(0) == "0" and AU.groupDigits(-340) == "-340",
    AU.groupDigits(1234567))
check("pluralRu: формы 1/2/5/11/21/0", AU.pluralRu(1, "глава", "главы", "глав") == "глава"
    and AU.pluralRu(2, "глава", "главы", "глав") == "главы"
    and AU.pluralRu(5, "глава", "главы", "глав") == "глав"
    and AU.pluralRu(11, "глава", "главы", "глав") == "глав"
    and AU.pluralRu(21, "глава", "главы", "глав") == "глава"
    and AU.pluralRu(0, "глава", "главы", "глав") == "глав", "формы множественных")
check("формат: новая книга", ATsum:formatBookUpdateLine{ fresh = true,
    title = "Книга", chars_total = 512000, chapters_total = 29 }
    == "• Книга: 512 000 знаков, 29 глав",
    ATsum:formatBookUpdateLine{ fresh = true, title = "Книга",
        chars_total = 512000, chapters_total = 29 })
check("формат: +знаки +главы", ATsum:formatBookUpdateLine{ title = "Онгоинг",
    chars_delta = 12340, chapters_added = 2 }
    == "• Онгоинг: +12 340 знаков, +2 главы",
    ATsum:formatBookUpdateLine{ title = "Онгоинг", chars_delta = 12340, chapters_added = 2 })
check("формат: −знаки −глава (автор убрал)", ATsum:formatBookUpdateLine{ title = "Роман",
    chars_delta = -340, chapters_removed = 1 } == "• Роман: -340 знаков, -1 глава",
    ATsum:formatBookUpdateLine{ title = "Роман", chars_delta = -340, chapters_removed = 1 })
check("формат: главы в обе стороны", ATsum:formatBookUpdateLine{ title = "К2",
    chars_delta = 0, chapters_added = 3, chapters_removed = 1 } == "• К2: +3/-1 главы",
    ATsum:formatBookUpdateLine{ title = "К2", chars_delta = 0,
        chapters_added = 3, chapters_removed = 1 })
check("формат: знаки неизвестны (старый кеш)", ATsum:formatBookUpdateLine{ title = "К3",
    chars_delta = 0, chars_known = false, chapters_added = 1 }
    == "• К3: знаки: неизвестно, +1 глава",
    ATsum:formatBookUpdateLine{ title = "К3", chars_delta = 0,
        chars_known = false, chapters_added = 1 })
local ok_sum, res_sum = pcall(function()
    return ATsum:buildSyncSummary({ failed = 0, updated = 1, fresh = 0,
        unchanged = 3, locked = 0,
        book_updates = { { title = "Тестовая", chars_delta = 0,
            chapters_added = 2, chapters_removed = 0, chars_known = true } } }, {})
end)
check("итог: сводка со списком книг", ok_sum
    and res_sum:find("обновлено книг: 1", 1, true) ~= nil
    and res_sum:find("без изменений: 3", 1, true) ~= nil
    and res_sum:find("• Тестовая: +2 главы", 1, true) ~= nil,
    tostring(res_sum))
local ok_sum2, res_sum2 = pcall(function()
    return ATsum:buildSyncSummary({ failed = 0, updated = 0, fresh = 0,
        unchanged = 4, locked = 0 }, {})
end)
check("итог: всё актуально — списка нет", ok_sum2
    and res_sum2:find("актуальны", 1, true) ~= nil
    and res_sum2:find("•", 1, true) == nil,
    tostring(res_sum2))
end
smoke_section_at_summary()

------------------------------------------------------------------------
-- AT: настройки книги (обложка/картинки/режим) — доступны с момента
-- отметки для синхронизации (ДО скачивания), а их смена на скачанной
-- книге — повод перескачивания. 2026-12-25: «опции мёртвые»: меню было
-- только у скачанных, setWorkSetting молча терял выбор для нескачанных,
-- а серверная FB2 не запоминала обложку — смена «Обложка» давала
-- «без изменений» вместо перекачивания.

local function smoke_section_at_settings()
print("-- AuthorToday: настройки книги до скачивания и пересборка по смене")
local ATst = require("author_today"):new()
local Storage20 = require("AuthorTodayStorage")
local Client20 = require("AuthorTodayClient")
local Trapper20 = require("ui/trapper")
Trapper20.info = function() return true end

-- A. Переопределения работают до скачивания: записи манифеста нет
Storage20:write("works", {})
Storage20:write("work_settings", nil)
Storage20:write("add_cover", true)
Storage20:write("add_images", false)
Storage20:setWorkSetting("700", "add_images", true)
check("настройки: у нескачанной книги переопределение сохранено",
    select(1, Storage20:workSetting("700", "add_images")) == true
        and select(2, Storage20:workSetting("700", "add_images")) == true)
Storage20._settings = nil -- форсируем перечитывание файла настроек
check("настройки: переживают перезапуск (файл, а не память)",
    select(1, Storage20:workSetting("700", "add_images")) == true)
Storage20:setWorkSetting("700", "add_images", nil)
check("настройки: сброс возвращает глобальное",
    select(1, Storage20:workSetting("700", "add_images")) == false
        and select(2, Storage20:workSetting("700", "add_images")) == false)

-- legacy: старые версии хранили переопределения в записи манифеста
Storage20:saveWork({ id = "701", title = "Легаси", add_images = true }, true)
check("настройки: legacy-поле манифеста читается",
    select(1, Storage20:workSetting("701", "add_images")) == true)
Storage20:setWorkSetting("701", "add_images", false)
check("настройки: новое переопределение сильнее legacy-поля",
    select(1, Storage20:workSetting("701", "add_images")) == false)
Storage20:setWorkSetting("701", "add_images", nil)
check("настройки: сброс чистит и legacy-поле манифеста",
    select(1, Storage20:workSetting("701", "add_images")) == false
        and Storage20:getWork("701").add_images == nil)
Storage20:removeWork("701")

-- B. Меню книги: настройки — у любой книги, открыть/удалить — при файле
local function texts20(items)
    local t = {}
    for _, it in ipairs(items) do t[#t + 1] = tostring(it.text) end
    return table.concat(t, "|")
end
local fresh_texts = texts20(ATst:buildWorkActionItems(
    { id = "801", title = "Новая книга" }))
check("меню: нескачанная книга — есть «Настройки книги»",
    fresh_texts:find("Настройки книги", 1, true) ~= nil, fresh_texts)
check("меню: нескачанная книга — нет «Открыть» и заглушки «после скачивания»",
    fresh_texts:find("Открыть книгу", 1, true) == nil
        and fresh_texts:find("доступны после скачивания", 1, true) == nil,
    fresh_texts)
check("меню: подменю настроек нескачанной книги строится (4 пункта)",
    #ATst:buildBookSettingsItems("801", "Новая книга") == 4)
Storage20:saveWork({ id = "802", title = "Скачанная",
    path = TMP .. "/menu802.fb2" }, true)
local dl_texts = texts20(ATst:buildWorkActionItems(
    { id = "802", title = "Скачанная" }))
check("меню: скачанная книга — открыть/настройки/удалить",
    dl_texts:find("Открыть книгу", 1, true) ~= nil
        and dl_texts:find("Настройки книги", 1, true) ~= nil
        and dl_texts:find("Удалить скачанный файл", 1, true) ~= nil,
    dl_texts)
Storage20:removeWork("802")

-- C. workUnchangedSince: серверная ветка учитывает и обложку
local D20 = "2026-12-01T10:00:00+00:00"
local srv_path = TMP .. "/srv_unchanged.fb2"
local f20 = io.open(srv_path, "wb"); f20:write("FB2"); f20:close()
local det20 = { lastModificationTime = D20 }
local entry_srv = { id = "900", server_built = true, path = srv_path,
    server_without_images = true, built_add_cover = true,
    last_modification_time = D20 }
check("сервер: та же обложка, картинки выкл — без изменений",
    ATst:workUnchangedSince(entry_srv, det20, true, "incremental", true, false) == true)
check("сервер: сменили «Обложка» — пересборка",
    ATst:workUnchangedSince(entry_srv, det20, true, "incremental", false, false) == false)
check("сервер: сменили «Картинки» — пересборка",
    ATst:workUnchangedSince(entry_srv, det20, true, "incremental", true, true) == false)
local entry_legacy = { id = "901", server_built = true, path = srv_path,
    server_without_images = true, last_modification_time = D20 }
check("сервер legacy: обложка не влияет (факт о файле неизвестен)",
    ATst:workUnchangedSince(entry_legacy, det20, true, "incremental", false, false) == true)
check("сервер legacy: картинки влияют",
    ATst:workUnchangedSince(entry_legacy, det20, true, "incremental", true, true) == false)

-- D. Полный syncOneWork (серверный путь): опции до скачивания и
-- смена опций на скачанной книге
local orig_details = Client20.getWorkDetails
local orig_fb2 = Client20.downloadWorkFB2
local orig_status = ATst.syncReadingStatus
local fb2_calls = {} -- without_images каждого вызова
Client20.getWorkDetails = function(_, work_id)
    return { ok = true, details = { id = tonumber(work_id),
        title = "Опции книги", authorFIO = "Автор Тест",
        coverUrl = "", lastModificationTime = D20, chapters = {} } }
end
Client20.downloadWorkFB2 = function(_, work_id, without_images)
    fb2_calls[#fb2_calls + 1] = without_images
    return { ok = true, data = "FB2DATA-" .. tostring(work_id) }
end
ATst.syncReadingStatus = function() return nil end
local function stats20()
    return { updated = 0, fresh = 0, unchanged = 0, failed = 0, locked = 0 }
end

-- D1: настройки заданы ДО первого скачивания: картинки вкл, обложка выкл
Storage20:setWorkSetting("910", "add_images", true)
Storage20:setWorkSetting("910", "add_cover", false)
local st_d1 = stats20()
local ok_d1 = ATst:syncOneWork({ id = "910", title = "Опции книги" }, st_d1)
check("sync: новая книга скачана с опциями, заданными ДО скачивания",
    ok_d1 == true and st_d1.fresh == 1 and #fb2_calls == 1 and fb2_calls[1] == false,
    "fb2_calls=" .. #fb2_calls .. " без_картинок=" .. tostring(fb2_calls[1]))
local entry_d1 = Storage20:getWork("910")
check("sync: манифест помнит состав серверного файла",
    entry_d1 ~= nil and entry_d1.server_built == true
        and entry_d1.server_without_images == false
        and entry_d1.built_add_cover == false,
    entry_d1 and (tostring(entry_d1.server_without_images) .. "/"
        .. tostring(entry_d1.built_add_cover)) or "нет записи")
check("sync: файл скачан на место", entry_d1 ~= nil
    and ATst:fileExists(entry_d1.path))

-- D2: смена «Обложка» на скачанной — перескачивание (раньше: «без изменений»)
Storage20:setWorkSetting("910", "add_cover", true)
local st_d2 = stats20()
local ok_d2 = ATst:syncOneWork({ id = "910", title = "Опции книги" }, st_d2)
check("sync: смена «Обложка» перекачивает серверную книгу",
    ok_d2 == true and st_d2.updated == 1 and #fb2_calls == 2,
    "fb2_calls=" .. #fb2_calls)
check("sync: манифест записал новую обложку",
    (Storage20:getWork("910") or {}).built_add_cover == true)

-- D3: опции те же, дата та же — без перескачивания
local st_d3 = stats20()
local ok_d3 = ATst:syncOneWork({ id = "910", title = "Опции книги" }, st_d3)
check("sync: без изменений — файл не перекачивается",
    ok_d3 == true and st_d3.unchanged == 1 and st_d3.updated == 0
        and #fb2_calls == 2, "fb2_calls=" .. #fb2_calls)

-- D4: legacy-серверная запись (без built_add_cover): пропуск ставит штамп
local srv_path2 = TMP .. "/srv_legacy.fb2"
local f20b = io.open(srv_path2, "wb"); f20b:write("FB2"); f20b:close()
Storage20:saveWork({ id = "911", title = "Опции книги", server_built = true,
    path = srv_path2, server_without_images = true,
    last_modification_time = D20, chapters = {} }, true)
local st_d4 = stats20()
local ok_d4 = ATst:syncOneWork({ id = "911", title = "Опции книги" }, st_d4)
check("sync: legacy-серверная книга — без изменений, но со штампом обложки",
    ok_d4 == true and st_d4.unchanged == 1 and #fb2_calls == 2
        and (Storage20:getWork("911") or {}).built_add_cover == true,
    "fb2_calls=" .. #fb2_calls)
-- после штампа смена обложки у вчерашней записи перекачивает
Storage20:setWorkSetting("911", "add_cover", false)
local st_d5 = stats20()
local ok_d5 = ATst:syncOneWork({ id = "911", title = "Опции книги" }, st_d5)
check("sync: смена обложки у legacy-записи после штампа перекачивает",
    ok_d5 == true and st_d5.updated == 1 and #fb2_calls == 3
        and (Storage20:getWork("911") or {}).built_add_cover == false,
    "fb2_calls=" .. #fb2_calls)

-- вернуть моки и настройки (секция последняя — но порядок не гарантируем)
Client20.getWorkDetails = orig_details
Client20.downloadWorkFB2 = orig_fb2
ATst.syncReadingStatus = orig_status
Storage20:write("works", {})
Storage20:write("work_settings", nil)
Storage20:write("add_cover", true)
Storage20:write("add_images", false)
end
smoke_section_at_settings()

------------------------------------------------------------------------
-- Модуль «OPDS-каталоги»: xmlparse + OPDSClient (перенос PokOPDS +
-- Pocketbook-OPDSClient) — без сети, транспорт и JSON на моках
------------------------------------------------------------------------

-- пути модулей OPDS/WebDAV — как у остальных (см. шапку файла)
package.path = root .. "/lua/modules/opds/?.lua;" .. root
    .. "/lua/modules/webdav/?.lua;" .. package.path

local function smoke_section_new_modules()
do
    local xmlparse = require("xmlparse")
    local OPDSClient = require("OPDSClient")
    -- xmlparse: Atom + сущности + CDATA + ошибки
    local x = xmlparse.parse('<feed><title>a &amp; b &#171;к&#187;</title>'
        .. '<entry><![CDATA[x < y]]></entry>'
        .. '<link rel="next" href="/n?x=1&amp;y=2"/>'
        .. '<self/><empty></empty></feed>')
    check("xmlparse: корень и дети", x ~= nil and x.name == "feed"
        and #x.kids == 5)
    check("xmlparse: сущности именованные и числовые",
        xmlparse.node_text(xmlparse.find_first(x, "title"))
            == "a & b «к»")
    check("xmlparse: CDATA", xmlparse.node_text(
        xmlparse.find_first(x, "entry")) == "x < y")
    check("xmlparse: атрибуты с &amp;",
        xmlparse.find_first(x, "link").attrs.href == "/n?x=1&y=2")
    check("xmlparse: локальное имя NS-тега",
        xmlparse.local_name("d:getlastmodified") == "getlastmodified")
    local bad, bad_reason = xmlparse.parse("<a><b></a>")
    check("xmlparse: несбалансированный тег -> nil+причина",
        bad == nil and type(bad_reason) == "string" and bad_reason ~= "")

    -- resolve_url (аналог xmlBuildURI из parser.c)
    local R = function(base, href) return OPDSClient.resolve_url(base, href) end
    check("opds: resolve_url — относительный в каталоге",
        R("https://h.org/a/b/c.xml", "d.xml") == "https://h.org/a/b/d.xml")
    check("opds: resolve_url — ../",
        R("https://h.org/a/b/", "../x/y.xml") == "https://h.org/a/x/y.xml")
    check("opds: resolve_url — корневой",
        R("https://h.org/a/", "/root.xml") == "https://h.org/root.xml")
    check("opds: resolve_url — только query",
        R("https://h.org/a/b/c.xml", "?p=2") == "https://h.org/a/b/?p=2")
    check("opds: resolve_url — абсолютный не трогаем",
        R("https://h.org/a/", "https://o.io/z.xml") == "https://o.io/z.xml")

    -- форматы: kepub раньше epub (parser.c), fb2.zip -> FB2
    check("opds: формат kepub раньше epub",
        OPDSClient.format_name{ type = "application/epub+zip",
            href = "/kepub-book.epub" } == "KEPUB")
    check("opds: формат fb2 по MIME и расширению",
        OPDSClient.format_name{ type = "application/x-fb2+zip" } == "FB2"
            and OPDSClient.format_name{ href = "/b.fb2.zip" } == "FB2")
    check("opds: расширение файла для сохранения",
        OPDSClient.format_ext({ type = "application/epub+zip" }, "EPUB")
            == "epub"
            and OPDSClient.format_ext({ href = "/b.fb2.zip" }, "FB2")
                == "zip")
    check("opds: приоритет EPUB > PDF > FB2 > прочее", function()
        local sorted = OPDSClient.sort_acquisitions{
            { href = "/b.txt", label = "TXT" },
            { href = "/b.fb2.zip", label = "FB2" },
            { href = "/b.epub", label = "EPUB" },
            { href = "/b.pdf", label = "PDF" },
            { href = "/b.acsm", label = "ACSM" },
        }
        return sorted[1].label == "EPUB" and sorted[2].label == "PDF"
            and sorted[3].label == "FB2" and sorted[#sorted].label == "ACSM"
    end and true)

    -- Atom-фид: OPDS 1
    local atom = table.concat({
        '<?xml version="1.0" encoding="utf-8"?>',
        '<feed xmlns="http://www.w3.org/2005/Atom">',
        '<title>Каталог</title>',
        '<link rel="self" href="/index.xml"/>',
        '<link rel="next" href="/index.xml?page=2"/>',
        '<link rel="up" href="/" title="Корень"/>',
        '<link rel="search" type="application/atom+xml"',
        ' href="/search?query={searchTerms}"/>',
        '<entry><title>Книга</title>',
        '<author><name>Автор Один</name><name>Лишний узел</name></author>',
        '<summary>Аннотация</summary>',
        '<link rel="http://opds-spec.org/image" href="/c.png" type="image/png"/>',
        '<link rel="http://opds-spec.org/image/thumbnail" href="/ct.png"/>',
        '<link rel="http://opds-spec.org/acquisition" href="/b.epub"',
        ' type="application/epub+zip"/>',
        '</entry>',
        '<entry><title>Раздел</title>',
        '<link rel="subsection" type="application/atom+xml" href="/sec.xml"/>',
        '</entry>',
        '</feed>' }, "\n")
    local feed, perr = OPDSClient.parse_feed(atom, "https://h.org/index.xml")
    check("opds: Atom — разбор без ошибок", feed ~= nil, tostring(perr))
    check("opds: Atom — заголовок и rel-ссылки",
        feed and feed.title == "Каталог"
            and feed.next_url == "https://h.org/index.xml?page=2"
            and feed.up_url == "https://h.org/" and feed.up_title == "Корень")
    check("opds: Atom — прямой шаблон поиска",
        feed and feed.search_url == "https://h.org/search?query={searchTerms}")
    check("opds: Atom — публикация: авторы, файлы, обложки",
        feed and feed.entries[1].publication
            and feed.entries[1].author == "Автор Один"
            and #feed.entries[1].acquisitions == 1
            and feed.entries[1].image == "https://h.org/c.png"
            and feed.entries[1].thumbnail == "https://h.org/ct.png")
    check("opds: Atom — навигационная запись",
        feed and not feed.entries[2].publication
            and feed.entries[2].url == "https://h.org/sec.xml")

    -- OpenSearch Description -> шаблон -> URL с запросом
    local osd = '<OpenSearchDescription>'
        .. '<Url type="text/html" template="https://h.org/html?q={searchTerms}"/>'
        .. '<Url type="application/atom+xml" template="https://h.org/os?q={searchTerms}&amp;limit=20"/>'
        .. '</OpenSearchDescription>'
    local tmpl = OPDSClient.parse_opensearch(osd,
        "https://h.org/osd.xml")
    check("opds: OpenSearch — Url с atom+xml выбран",
        tmpl == "https://h.org/os?q={searchTerms}&limit=20",
        tostring(tmpl))
    local surl = OPDSClient.build_search_url(tmpl, "а б/с")
    check("opds: подстановка запроса с процент-кодированием",
        surl == "https://h.org/os?q=%D0%B0%20%D0%B1%2F%D1%81&limit=20",
        tostring(surl))
    -- необязательные списки {?a,searchTerms} (PokOPDS searchTemplate)
    local opt_tmpl = OPDSClient.search_template(
        "https://h.org/s{?q,lang}", nil)
    check("opds: шаблон с {?…} превращается в ?q={searchTerms}",
        opt_tmpl == "https://h.org/s?q={searchTerms}", tostring(opt_tmpl))

    -- OPDS 2 (JSON)
    local opds2 = '{"metadata":{"title":"Каталог 2"},'
        .. '"links":[{"rel":"next","href":"/p2"},{"rel":"search",'
        .. '"href":"/osd.xml","type":"application/opensearchdescription+xml"}],'
        .. '"navigation":[{"href":"/nav","title":"Новинки"}],'
        .. '"publications":[{"metadata":{"title":"Книга 2",'
        .. '"author":[{"name":"Автор Два"}],"description":"<p>Аннот.</p>"},'
        .. '"links":[{"rel":"http://opds-spec.org/acquisition/open-access",'
        .. '"href":"/2.epub","type":"application/epub+zip"},'
        .. '{"rel":"http://opds-spec.org/image","href":"/2.png"}]}]}'
    local feed2, jerr = OPDSClient.parse_feed(opds2,
        "https://h.org/catalog.json")
    check("opds: OPDS 2 — разбор без ошибок", feed2 ~= nil, tostring(jerr))
    check("opds: OPDS 2 — навигация и публикация",
        feed2 and feed2.title == "Каталог 2"
            and feed2.next_url == "https://h.org/p2"
            and feed2.entries[1].url == "https://h.org/nav"
            and feed2.entries[2].title == "Книга 2"
            and feed2.entries[2].author == "Автор Два"
            and feed2.entries[2].summary == "Аннот."
            and feed2.entries[2].publication
            and feed2.entries[2].acquisitions[1].label == "EPUB"
            and feed2.entries[2].image == "https://h.org/2.png")

    -- автовыбор формата: Content-Type сильнее первого байта (спека OPDS:
    -- opds+json → OPDS 2, atom+xml → OPDS 1), запасной путь — первый
    -- непробельный символ; BOM до JSON-тела срезается
    local feed_ct = OPDSClient.parse_feed(opds2, "https://h.org/catalog.json",
        "application/opds+json; charset=utf-8")
    check("opds: автовыбор по Content-Type opds+json",
        feed_ct ~= nil and feed_ct.title == "Каталог 2",
        tostring(feed_ct and feed_ct.title))
    local feed_ct_xml = OPDSClient.parse_feed(atom, "https://h.org/index.xml",
        "application/atom+xml;profile=opds-catalog")
    check("opds: автовыбор по Content-Type atom+xml",
        feed_ct_xml ~= nil and feed_ct_xml.title == "Каталог")
    local feed_ct_json_body = OPDSClient.parse_feed('{"x":1}', "https://h.org/",
        "application/atom+xml;profile=opds-catalog")
    check("opds: hint atom+xml уводит {…}-тело в Atom-парсер (отказ)",
        feed_ct_json_body == nil, tostring(feed_ct_json_body))
    local feed_bom2 = OPDSClient.parse_feed("\xEF\xBB\xBF" .. opds2,
        "https://h.org/catalog.json")
    check("opds: BOM до OPDS 2 JSON не ломает разбор",
        feed_bom2 ~= nil and feed_bom2.title == "Каталог 2")

    -- OPDS 2.1 groups — живой случай Open Library (2026-12-29):
    -- верхнеуровневые publications ПУСТЫ, книги только в группах;
    -- формат borrow-линка — в properties.indirectAcquisition; манифестные
    -- ссылки (opds-publication+json) в файлы книги не попадают
    local opds2_groups = '{"metadata":{"title":"Open Library"},'
        .. '"links":[{"rel":"next","href":"?page=2"},{"rel":"search",'
        .. '"href":"/opds/search{?query,language,mode}",'
        .. '"type":"application/opds+json"}],'
        .. '"navigation":[{"href":"/opds/search?category=classics",'
        .. '"title":"Classics"}],"publications":[],'
        .. '"groups":['
        .. '{"metadata":{"title":"Reading interests"},'
        .. '"navigation":[{"href":"/opds/interests/history",'
        .. '"title":"History"}]},'
        .. '{"metadata":{"title":"Trending books"},'
        .. '"links":[{"rel":"next","href":"/opds/trending?page=2"}],'
        .. '"publications":['
        .. '{"metadata":{"title":"Pride and Prejudice",'
        .. '"author":[{"name":"Jane Austen"}]},'
        .. '"links":[{"rel":"self","href":"/opds/books/1",'
        .. '"type":"application/opds-publication+json"},'
        .. '{"rel":"http://opds-spec.org/acquisition/open-access",'
        .. '"href":"https://standardebooks.org/ebooks/pnp.epub",'
        .. '"type":"application/epub+zip","properties":'
        .. '{"availability":"available","indirectAcquisition":'
        .. '[{"type":"application/epub+zip"}]}}]},'
        .. '{"metadata":{"title":"The Art of War",'
        .. '"author":[{"name":"Sunzi"}]},'
        .. '"links":[{"rel":"http://opds-spec.org/acquisition/borrow",'
        .. '"href":"https://archive.org/loan/2","properties":'
        .. '{"indirectAcquisition":[{"type":"application/pdf"}]}}]},'
        .. '{"metadata":{"title":"Только заимствование"},'
        .. '"links":[{"rel":"http://opds-spec.org/acquisition/borrow",'
        .. '"href":"/webpub/3","type":"application/opds-publication+json"}]}'
        .. ']}]}'
    local feed3, gerr = OPDSClient.parse_feed(opds2_groups,
        "https://openlibrary.org/opds/")
    check("opds: OPDS 2.1 groups — разбор без ошибок",
        feed3 ~= nil, tostring(gerr))
    check("opds: OPDS 2.1 groups — категории, навигация и книги группы",
        feed3
            and feed3.next_url == "https://openlibrary.org/opds/?page=2"
            and feed3.entries[1].url
                == "https://openlibrary.org/opds/search?category=classics"
            and feed3.entries[2].title == "History"
            and feed3.entries[2].url
                == "https://openlibrary.org/opds/interests/history"
            and feed3.entries[3].title == "Pride and Prejudice"
            and feed3.entries[3].author == "Jane Austen"
            and feed3.entries[3].publication
            and feed3.entries[3].acquisitions[1].href
                == "https://standardebooks.org/ebooks/pnp.epub"
            and feed3.entries[3].acquisitions[1].label == "EPUB"
            and feed3.entries[4].title == "The Art of War"
            and feed3.entries[4].acquisitions[1].label == "PDF"
            and feed3.entries[4].acquisitions[1].ext == "pdf"
            and feed3.entries[5].title == "Только заимствование"
            and not feed3.entries[5].publication
            and #feed3.entries[5].acquisitions == 0,
        tostring(feed3 and feed3.entries[1] and feed3.entries[1].url))
    check("opds: OPDS 2 — поиск по URI-Template {?query,…}",
        feed3 and feed3.search_url
            == "https://openlibrary.org/opds/search?query={searchTerms}",
        tostring(feed3 and feed3.search_url))
    -- ссылки группы не перебивают верхнеуровневую пагинацию: next группы
    -- заполняет только пустой слот (проверка — next уже занят корнем)
    check("opds: OPDS 2.1 — next группы не перебивает next корня",
        feed3 and feed3.next_url == "https://openlibrary.org/opds/?page=2")

    -- соответствие стандарту (OPDS 1.2 / OPDS 2.0, specs.opds.io):
    -- голый rel="acquisition" старых каталогов — тоже файл книги
    local atom_plain_rel = OPDSClient.parse_feed(
        '<feed xmlns="http://www.w3.org/2005/Atom"><title>t</title>'
        .. '<entry><title>Книга</title>'
        .. '<link rel="acquisition" type="application/epub+zip"'
        .. ' href="/b.epub"/></entry></feed>', "https://h.org/")
    check("opds: голый rel=acquisition — файл книги",
        atom_plain_rel and #atom_plain_rel.entries == 1
            and atom_plain_rel.entries[1].acquisitions[1].label == "EPUB",
        tostring(atom_plain_rel and #atom_plain_rel.entries))
    -- OPDS 1.2: формат borrow-линка — в дочернем <opds:indirectAcquisition>
    local atom_indirect = OPDSClient.parse_feed(
        '<feed xmlns="http://www.w3.org/2005/Atom" '
        .. 'xmlns:opds="http://opds-spec.org/2010/catalog">'
        .. '<title>t</title><entry><title>Книга</title>'
        .. '<link rel="http://opds-spec.org/acquisition/borrow" '
        .. 'type="application/atom+xml;profile=opds-catalog;'
        .. 'kind=acquisition" href="/b.epub">'
        .. '<opds:indirectAcquisition type="application/epub+zip"/>'
        .. '</link></entry></feed>', "https://h.org/")
    check("opds: OPDS 1.2 indirectAcquisition — EPUB из дочернего узла",
        atom_indirect and #atom_indirect.entries == 1
            and atom_indirect.entries[1].acquisitions[1].label == "EPUB"
            and atom_indirect.entries[1].acquisitions[1].ext == "epub",
        tostring(atom_indirect and #atom_indirect.entries))
    -- OPDS 2: borrow best practice — type text/html, формат в
    -- properties.indirectAcquisition; обложки — коллекция images
    -- (RWPM §2.3): cover — первая, thumbnail — самый мелкий
    local opds2_images = OPDSClient.parse_feed('{"metadata":{"title":"i"},'
        .. '"publications":[{"metadata":{"title":"Книга"},'
        .. '"images":[{"href":"/big.png","type":"image/png",'
        .. '"width":800,"height":1200},'
        .. '{"href":"/small.png","type":"image/png",'
        .. '"width":160,"height":240}],'
        .. '"links":[{"rel":"http://opds-spec.org/acquisition/borrow",'
        .. '"href":"/borrow","type":"text/html","properties":'
        .. '{"indirectAcquisition":[{"type":"application/epub+zip"}]}}]}]}',
        "https://h.org/")
    check("opds: OPDS 2 borrow text/html — формат из indirectAcquisition",
        opds2_images and #opds2_images.entries == 1
            and opds2_images.entries[1].acquisitions[1].label == "EPUB",
        tostring(opds2_images and opds2_images.entries[1]
            and opds2_images.entries[1].acquisitions[1].label))
    check("opds: обложки RWPM images — cover и thumbnail",
        opds2_images and opds2_images.entries[1].image == "https://h.org/big.png"
            and opds2_images.entries[1].thumbnail == "https://h.org/small.png",
        tostring(opds2_images and opds2_images.entries[1].image))
    -- одиночная обложка работает в обоих видах (перенос parser.c:
    -- thumb_url/cover_url резервируют друг друга)
    local atom_one_cover = OPDSClient.parse_feed(
        '<feed xmlns="http://www.w3.org/2005/Atom"><title>t</title>'
        .. '<entry><title>Книга</title>'
        .. '<link rel="http://opds-spec.org/image/thumbnail"'
        .. ' type="image/png" href="/c.png"/></entry></feed>',
        "https://h.org/")
    check("opds: одиночная обложка — thumbnail и cover совпадают",
        atom_one_cover and atom_one_cover.entries[1].image
            == "https://h.org/c.png"
            and atom_one_cover.entries[1].thumbnail == "https://h.org/c.png",
        tostring(atom_one_cover and atom_one_cover.entries[1].image))

    -- load(): фетч+разбор+догрузка OpenSearch на моке транспорта
    local opds_routes = {
        ["https://h.org/index2.xml"] = { 200,
            atom:gsub('/search%-description%.xml', '/index.xml?page=9') },
        ["https://h.org/osd.xml"] = { 200, osd },
    }
    local mock_https = {
        request = function(req)
            local route = opds_routes[req.url]
            if not route then
                print("[opds-mock] НЕТ МАРШРУТА: " .. tostring(req.url))
                return nil, "mock: нет маршрута", nil
            end
            local sink = req.sink
            sink(route[2])
            return 1, route[1], {}
        end,
    }
    local cl = OPDSClient:new{ https = mock_https }
    local loaded, lerr = cl:load("https://h.org/index2.xml")
    check("opds: client:load — фетч и разбор на моке",
        loaded ~= nil and loaded.title == "Каталог", tostring(lerr))

    -- ЖИВЫЕ грабли (прогон по открытым каталогам 2026-12-29)
    -- BOM: PHP-фиды некоторых каталогов начинаются с EF BB BF
    local feed_bom = OPDSClient.parse_feed("\xEF\xBB\xBF" .. atom,
        "https://h.org/index.xml")
    check("opds: BOM не ломает разбор фида",
        feed_bom ~= nil and feed_bom.title == "Каталог")
    -- windows-1251: старые каталоги; «Азбука» из cp1251-байтов -> UTF-8
    local feed_1251 = OPDSClient.parse_feed(
        '<?xml version="1.0" encoding="windows-1251"?><feed><title>'
        .. string.char(0xC0, 0xE7, 0xE1, 0xF3, 0xEA, 0xE0)
        .. "</title></feed>", "https://h.org/")
    check("opds: windows-1251 -> UTF-8 по прологу",
        feed_1251 ~= nil
            and feed_1251.title == "\xD0\x90\xD0\xB7\xD0\xB1\xD1\x83"
                .. "\xD0\xBA\xD0\xB0")
    check("xmlparse: to_utf8 — utf-8 не перекодируется",
        xmlparse.to_utf8('<?xml encoding="utf-8"?><a>к</a>')
            == '<?xml encoding="utf-8"?><a>к</a>')
    -- data:URI и // — RFC 3986 (миниатюры Гутенберга — data:)
    check("opds: resolve_url — data:URI не перекраивается",
        R("https://h.org/", "data:image/png;base64,iVBOR")
            == "data:image/png;base64,iVBOR")
    check("opds: resolve_url — // наследует схему базы",
        R("https://h.org/a/", "//cdn.h.org/x.epub")
            == "https://cdn.h.org/x.epub")
    -- прямой шаблон поиска сильнее описателя: f-w.in помечает ОБА своих
    -- линка поиска как opensearchdescription, у флибусты шаблон вторым
    local feed_two = OPDSClient.parse_feed(
        '<feed xmlns="http://www.w3.org/2005/Atom"><title>t</title>'
        .. '<link href="/osd.xml" rel="search"'
        .. ' type="application/opensearchdescription+xml"/>'
        .. '<link href="/opds/search?searchTerm={searchTerms}" rel="search"'
        .. ' type="application/atom+xml"/></feed>', "https://h.org/opds")
    check("opds: шаблон поиска берётся, даже если описатель первый",
        feed_two ~= nil and feed_two.search_url
            == "https://h.org/opds/search?searchTerm={searchTerms}",
        tostring(feed_two and feed_two.search_url))

    -- редиректы: парс против финального URL, креды только своему хосту
    local function redirect_mock(routes)
        local seen = { urls = {}, auth = {}, n = 0 }
        return seen, {
            request = function(req)
                seen.urls[#seen.urls + 1] = req.url
                seen.n = seen.n + 1
                seen.auth[seen.n] = (req.headers or {}).Authorization ~= nil
                local route = routes[req.url]
                if not route then
                    print("[opds-redirect] НЕТ МАРШРУТА: "
                        .. tostring(req.url))
                    return nil, "mock: нет маршрута", nil
                end
                if route.body then req.sink(route.body) end
                return 1, route.status, route.headers or {}
            end,
        }
    end
    do
        local seen, https = redirect_mock{
            ["https://a.org/old.xml"] = { status = 301,
                headers = { location = "/new.xml" } },
            ["https://a.org/new.xml"] = { status = 200, body =
                '<feed xmlns="http://www.w3.org/2005/Atom"><title>N</title>'
                .. '<entry><title>Раздел</title>'
                .. '<link rel="subsection" type="application/atom+xml"'
                .. ' href="sub.xml"/></entry></feed>' },
        }
        local rcl = OPDSClient:new{ https = https,
            user = "u", password = "p" }
        local rfeed, rerr = rcl:load("https://a.org/old.xml")
        check("opds: редирект — фид парсится, ссылка против финального URL",
            rfeed ~= nil and rfeed.entries[1] ~= nil
                and rfeed.entries[1].url == "https://a.org/sub.xml",
            tostring(rerr) .. " / " .. tostring(rfeed and rfeed.entries[1]
                and rfeed.entries[1].url))
        check("opds: редирект в пределах хоста — Authorization живёт",
            seen.auth[1] == true and seen.auth[2] == true)
    end
    do
        local seen, https = redirect_mock{
            ["https://a.org/x"] = { status = 302,
                headers = { location = "https://b.org/y" } },
            ["https://b.org/y"] = { status = 200, body =
                '<feed xmlns="http://www.w3.org/2005/Atom">'
                .. "<title>B</title></feed>" },
        }
        local acl = OPDSClient:new{ https = https,
            user = "u", password = "p" }
        acl:load("https://a.org/x")
        check("opds: Authorization не уходит на чужой хост",
            seen.auth[1] == true and seen.auth[2] ~= true)
    end
    do
        local seen, https = redirect_mock{
            ["https://a.org/p"] = { status = 301,
                headers = { location = "//b.org/q" } },
            ["https://b.org/q"] = { status = 200, body =
                '<feed xmlns="http://www.w3.org/2005/Atom">'
                .. "<title>Q</title></feed>" },
        }
        local qcl = OPDSClient:new{ https = https }
        qcl:load("https://a.org/p")
        check("opds: Location //host — схема наследуется",
            seen.urls[2] == "https://b.org/q", tostring(seen.urls[2]))
    end
    -- data:URI-обложка декодируется без сети ("hello" -> aGVsbG8=)
    local dmime, dbytes = OPDSClient.decode_data_uri(
        "data:text/plain;base64,aGVsbG8=")
    check("opds: data:URI обложки — декодирование",
        dmime == "text/plain" and dbytes == "hello",
        tostring(dmime) .. "/" .. tostring(dbytes))
    check("opds: data:URI — мусор и nil молча отклоняются",
        OPDSClient.decode_data_uri("data:image/png") == nil
            and OPDSClient.decode_data_uri(nil) == nil)
    -- адрес каталога без схемы (диалог добавления)
    check("opds: normalize_url — https дописывается",
        OPDSClient.normalize_url("flibusta.is/opds")
            == "https://flibusta.is/opds")
    check("opds: normalize_url — схема не задваивается, пробелы снимаются",
        OPDSClient.normalize_url(" http://a.b/c ") == "http://a.b/c")
    -- понятные причины отказа каталога
    check("opds: 401 подсказывает про логин",
        OPDSClient.status_hint(401, "HTTP 401"):find("логин", 1, true)
            ~= nil)
    check("opds: 403 подсказывает про блокировку",
        OPDSClient.status_hint(403, "HTTP 403"):find("доступ", 1, true)
            ~= nil)
    check("opds: прочий статус — текст без приписок",
        OPDSClient.status_hint(500, "HTTP 500") == "HTTP 500")

    -- готовые каталоги (OPDSPresets.lua): данные и чистая функция
    -- добавления — без сети и без экрана
    do
        local Presets = require("OPDSPresets")
        check("opds: пресеты — список не пуст", type(Presets.list) == "table"
            and #Presets.list >= 3)
        local ok_data, seen, dup = true, {}, nil
        for _, preset in ipairs(Presets.list) do
            local url = tostring(preset.url or "")
            if type(preset.name) ~= "string" or preset.name == ""
                or (url:sub(1, 8) ~= "https://" and url:sub(1, 7) ~= "http://")
                or preset.user or preset.password then
                ok_data = false
            end
            if seen[url] then dup = url end
            seen[url] = true
        end
        check("opds: пресеты — имя, http(s)-адрес, без логинов", ok_data)
        check("opds: пресеты — адреса без дублей", dup == nil, dup)
        local list, added = Presets.add({}, Presets.list[1])
        check("opds: пресет добавляется — имя и адрес, без пароля",
            #list == 1 and added == true
                and list[1].name == Presets.list[1].name
                and list[1].url == Presets.list[1].url
                and list[1].user == nil and list[1].password == nil)
        local list2, again = Presets.add(list, Presets.list[1])
        check("opds: повторное добавление пресета не дублирует",
            #list2 == 1 and again == false)
        local list3, second = Presets.add(list2, Presets.list[2])
        check("opds: второй пресет добавляется рядом с первым",
            #list3 == 2 and second == true
                and list3[2].url == Presets.list[2].url)
    end

    -- полка скачанного (bookshelf): регистрация/сортировка/удаление.
    -- «Источник» — название каталога — пишется у каждой книги
    do
        local Bookshelf = require("bookshelf")
        local list = Bookshelf.register(nil, {
            path = "/mnt/ext1/opds/А/Б.epub", title = "Б",
            author = "Автор Б", source = "Каталог 2", time = 200,
        })
        list = Bookshelf.register(list, {
            path = "/mnt/ext1/opds/А/а.epub", title = "А",
            author = "Автор А", source = "Каталог 1", time = 100,
        })
        check("полка: регистрация двух книг", #list == 2)
        list = Bookshelf.register(list, {
            path = "/mnt/ext1/opds/А/а.epub", title = "А (v2)",
            author = "Автор А", source = "Каталог 1", time = 300,
        })
        check("полка: перекачка заменяет запись по пути",
            #list == 2 and list[#list].title == "А (v2)")
        local by_time = Bookshelf.sort_items(list, "time", "desc")
        check("полка: сортировка по дате — свежие сверху",
            by_time[1].path == "/mnt/ext1/opds/А/а.epub")
        local by_title = Bookshelf.sort_items(list, "title", "asc")
        check("полка: сортировка по названию",
            by_title[1].title == "А (v2)" and by_title[2].title == "Б")
        list = Bookshelf.register(list, {
            path = "/mnt/ext1/opds/В/в.epub", title = "В",
            source = "Каталог 1", time = 400,
        })
        local by_author = Bookshelf.sort_items(list, "author", "asc")
        check("полка: книга без автора — в конце списка",
            by_author[#by_author].title == "В")
        local key1, dir1 = Bookshelf.pick_sort("title", "asc", "title")
        check("полка: повторный выбор ключа меняет направление",
            key1 == "title" and dir1 == "desc")
        local key2, dir2 = Bookshelf.pick_sort("title", "desc", "time")
        check("полка: новый ключ — направление по умолчанию",
            key2 == "time" and dir2 == "desc")
        local removed
        list, removed = Bookshelf.remove_by_path(list,
            "/mnt/ext1/opds/А/а.epub")
        check("полка: удаление по пути",
            #list == 2 and removed ~= nil and removed.title == "А (v2)")
        check("полка: чистка базы на ПК (базы нет) — не ошибка",
            Bookshelf.forget_book_db("/mnt/ext1/opds/А/а.epub") == true)
    end
end

------------------------------------------------------------------------
-- Модуль «WebDAV»: клиент PROPFIND/GET и чистая логика
-- синка (перенос webdav_sync2.app v1.4)
------------------------------------------------------------------------

do
    local WebDavSync = require("WebDavSync")

    -- пути и расширения
    check("webdav: url_decode",
        WebDavSync.url_decode("/a%20b/%D0%BA.epub") == "/a b/к.epub")
    check("webdav: rel_of срезает SERVER_PATH",
        WebDavSync.rel_of("/dav/pb/x.epub", "/dav/pb/") == "x.epub"
            and WebDavSync.rel_of("/other/y.epub", "/dav/pb/") == "/other/y.epub")
    check("webdav: расширение — только в конце имени",
        WebDavSync.is_book_file("a/book.fb2.zip",
            WebDavSync.split_extensions(WebDavSync.DEFAULT_EXTENSIONS))
            and not WebDavSync.is_book_file("a/x.sdr/metadata.epub.lua",
                WebDavSync.split_extensions(WebDavSync.DEFAULT_EXTENSIONS))
            and not WebDavSync.is_book_file("a/Книга.fb2.sdr",
                WebDavSync.split_extensions(WebDavSync.DEFAULT_EXTENSIONS))
            and WebDavSync.is_book_file("a/Book.EPUB",
                WebDavSync.split_extensions(WebDavSync.DEFAULT_EXTENSIONS)))

    -- план: штампы, legacy, удаление
    local exts = WebDavSync.split_extensions(WebDavSync.DEFAULT_EXTENSIONS)
    local server_files = {
        { href = "/dav/pb/новый.epub", lm = "Mon, 27 Jul 2026 10:00:00 GMT", size = 10 },
        { href = "/dav/pb/тот%20же.epub", lm = "Mon, 27 Jul 2026 11:00:00 GMT", size = 20 },
        { href = "/dav/pb/обновлён.epub", lm = "Mon, 27 Jul 2026 12:00:00 GMT", size = 30 },
        { href = "/dav/pb/подпапка/глубоко.fb2", lm = "Mon, 27 Jul 2026 13:00:00 GMT", size = 40 },
        -- legacy: скачан старым webdav_sync2.app (штампа в state нет),
        -- но на сервере ЕСТЬ — решает If-Modified-Since
        { href = "/dav/pb/старый_с_диска.epub", lm = "Mon, 01 Jun 2026 00:00:00 GMT", size = 50 },
    }
    local local_files = { "тот же.epub", "обновлён.epub",
        "старый_с_диска.epub", "лишняя.epub",
        "мусор.sdr/metadata.epub.lua", "сайд.fb2.sdr" }
    local state = { ["тот же.epub"] = "Mon, 27 Jul 2026 11:00:00 GMT|20",
        ["обновлён.epub"] = "Sun, 01 Feb 2026 00:00:00 GMT|25" }
    local plan = WebDavSync.plan{
        server_files = server_files, local_files = local_files,
        state = state, device_path = "/mnt/ext1/webdav/",
        server_path = "/dav/pb/", extensions = exts,
        local_mt = { ["старый_с_диска.epub"] = 1770000000 },
    }
    local hrefs = {}
    for _, d in ipairs(plan.downloads) do hrefs[d.rel] = d end
    check("webdav: план — штамп совпал -> не качаем",
        hrefs["тот же.epub"] == nil and plan.unchanged == 1)
    check("webdav: план — штамп сменился -> качаем",
        hrefs["обновлён.epub"] ~= nil
            and hrefs["обновлён.epub"].if_modified_since == nil)
    check("webdav: план — legacy-файл идёт с If-Modified-Since",
        hrefs["старый_с_диска.epub"] ~= nil
            and hrefs["старый_с_диска.epub"].if_modified_since
                == WebDavSync.http_date(1770000000),
        tostring(hrefs["старый_с_диска.epub"]
            and hrefs["старый_с_диска.epub"].if_modified_since))
    check("webdav: план — новые файлы без If-Modified-Since",
        hrefs["новый.epub"] ~= nil
            and hrefs["новый.epub"].if_modified_since == nil
            and hrefs["подпапка/глубоко.fb2"] ~= nil
            and hrefs["подпапка/глубоко.fb2"].local_path
                == "/mnt/ext1/webdav/подпапка/глубоко.fb2")
    check("webdav: план — сайдкары не в удалении, лишняя книга там",
        table.concat(plan.deletes, ",") == "лишняя.epub",
        table.concat(plan.deletes, ","))

    -- http_date: RFC 1123 GMT
    check("webdav: http_date формат",
        WebDavSync.http_date(0) == "Thu, 01 Jan 1970 00:00:00 GMT",
        WebDavSync.http_date(0))

    -- walk_local + find_empty_dirs на реальной временной папке
    local wd = (os.getenv("TMPDIR") or "/tmp") .. "/webdav_smoke_"
        .. tostring(os.time())
    os.execute("mkdir -p '" .. wd .. "/подпапка/глубже' '" .. wd
        .. "/пустая/внутри' 2>/dev/null")
    local f1 = io.open(wd .. "/корень.epub", "wb"); f1:write("EPUB"); f1:close()
    local f2 = io.open(wd .. "/подпапка/глубоко.fb2", "wb"); f2:write("FB2"); f2:close()
    local files, dirs = WebDavSync.walk_local(wd .. "/")
    table.sort(files)
    check("webdav: walk_local — файлы относительными путями",
        files and #files == 2 and files[1] == "корень.epub"
            and files[2] == "подпапка/глубоко.fb2",
        files and table.concat(files, ","))
    check("webdav: walk_local — папки абсолютными",
        dirs and #dirs == 4 and dirs[1] == wd .. "/подпапка",
        dirs and table.concat(dirs, ","))
    local empty = WebDavSync.find_empty_dirs(wd .. "/")
    check("webdav: find_empty_dirs находит только пустые",
        empty and #empty == 2
            and empty[1] == wd .. "/подпапка/глубже/"
            and empty[2] == wd .. "/пустая/внутри/",
        empty and table.concat(empty, ","))
    os.execute("rm -rf '" .. wd .. "'")

    -- клиент: PROPFIND на моке транспорта
    local propfind_body = table.concat({
        '<?xml version="1.0" encoding="utf-8"?>',
        '<D:multistatus xmlns:D="DAV:">',
        '<d:response>',
        '<d:href>/dav/pb/</d:href>',
        '<d:propstat><d:prop><d:resourcetype><d:collection/>',
        '</d:resourcetype></d:prop></d:propstat>',
        '</d:response>',
        '<d:response>',
        '<d:href>/dav/pb/Книга%20одна.epub</d:href>',
        '<d:propstat><d:prop><d:resourcetype/>',
        '<d:getlastmodified>Mon, 27 Jul 2026 10:00:00 GMT</d:getlastmodified>',
        '<d:getcontentlength>1234</d:getcontentlength>',
        '</d:prop></d:propstat>',
        '</d:response>',
        '<d:response>',
        '<d:href>/dav/pb/recycle/trash.epub</d:href>',
        '<d:propstat><d:prop><d:resourcetype/>',
        '</d:prop></d:propstat>',
        '</d:response>',
        '<d:response>',
        '<d:href>/dav/pb/папка/</d:href>',
        '<d:propstat><d:prop><d:resourcetype><d:collection/>',
        '</d:resourcetype></d:prop></d:propstat>',
        '</d:response>',
        '</D:multistatus>' }, "\n")
    local seen = {}
    local dav_https = {
        request = function(req)
            seen[#seen + 1] = { url = req.url, method = req.method,
                headers = req.headers }
            if req.method == "PROPFIND" then
                local sink = req.sink
                sink(propfind_body)
                return 1, 207, {}
            end
            if req.url:find("Книга%%20одна", 1, true)
                or req.url:find("/dav/pb/") then
                local sink = req.sink
                sink("BOOKBYTES")
                return 1, 200, { ["last-modified"] =
                    "Mon, 27 Jul 2026 10:00:00 GMT" }
            end
            return 1, 401, {}
        end,
    }
    local dav = require("WebDavClient"):new{
        https = dav_https, host = "https://dav.example.org",
        path = "/dav/pb/", user = "user", password = "pass",
    }
    local resp = dav:propfind("/dav/pb/")
    check("webdav: PROPFIND 207 — разбор",
        resp.ok and #resp.items == 2, resp.ok and #resp.items or "?")
    check("webdav: PROPFIND — корень и recycle выкинуты, папка помечена",
        resp.items[1].href == "/dav/pb/Книга%20одна.epub"
            and resp.items[1].size == 1234
            and resp.items[1].dir == false
            and resp.items[2].dir == true)
    check("webdav: PROPFIND — тело запроса и Basic-заголовок",
        seen[1].method == "PROPFIND"
            and seen[1].url == "https://dav.example.org/dav/pb/"
            and type(seen[1].headers) == "table")
    -- Depth: 1 обязателен: без заголовка Angie/nginx dav_ext отвечают
    -- Depth: infinity — всё поддерево разом (живой сервер 2026-12-29:
    -- 119 элементов вместо 84, каталог «плоский»)
    check("webdav: PROPFIND — заголовок Depth: 1",
        seen[1].headers and seen[1].headers["Depth"] == "1",
        seen[1].headers and tostring(seen[1].headers["Depth"]))
    -- сам-ресурс выкидывается и тогда, когда href закодирован/абсолютный,
    -- а путь профиля сырой (кириллица в SERVER_PATH): иначе в каталоге
    -- появляется «фантомная» папка, ссылающаяся сама на себя
    do
        local body_self = table.concat({
            '<?xml version="1.0" encoding="utf-8"?>',
            '<D:multistatus xmlns:D="DAV:">',
            '<d:response>',
            '<d:href>https://dav.example.org/dav/%D0%BA%D0%BD%D0%B8%D0%B3%D0%B8/</d:href>',
            '<d:propstat><d:prop><d:resourcetype><d:collection/>',
            '</d:resourcetype></d:prop></d:propstat>',
            '</d:response>',
            '<d:response>',
            '<d:href>/dav/%D0%BA%D0%BD%D0%B8%D0%B3%D0%B8/%D0%9A%D0%BD%D0%B8%D0%B3%D0%B0.fb2.zip</d:href>',
            '<d:propstat><d:prop><d:resourcetype/>'
                .. '<d:getcontentlength>77</d:getcontentlength>'
                .. '</d:prop></d:propstat>',
            '</d:response>',
            '</D:multistatus>' }, "\n")
        local raw_path = "/dav/книги/"
        local dav_self = require("WebDavClient"):new{
            https = { request = function(req)
                if req.method == "PROPFIND" then
                    req.sink(body_self)
                    return 1, 207, {}
                end
                return 1, 200, {}
            end }, host = "https://dav.example.org", path = raw_path,
            user = "", password = "" }
        local r_self = dav_self:propfind(raw_path)
        check("webdav: сам-ресурс (абсолютный+закодированный href) выкинут",
            r_self.ok and #r_self.items == 1
                and r_self.items[1].href
                    == "/dav/%D0%BA%D0%BD%D0%B8%D0%B3%D0%B8/%D0%9A%D0%BD%D0%B8%D0%B3%D0%B0.fb2.zip"
                and r_self.items[1].size == 77,
            r_self.ok and #r_self.items or "?")
    end
    -- ДВОЙНОЕ КОДИРОВАНИЕ: href из PROPFIND уже закодирован — URL должен
    -- уйти с ним как есть (%D0%9A…), а не с %25D0%259A… (иначе сервер
    -- декодирует один раз и получает «%D0%9A…» в имени файла: 404).
    -- Сырой кириллический путь, наоборот, кодируется один раз.
    do
        local seen_url
        local dav_enc = require("WebDavClient"):new{
            https = { request = function(req)
                seen_url = req.url
                req.sink('<D:multistatus xmlns:D="DAV:"/>')
                return 1, 207, {}
            end }, host = "https://dav.example.org", path = "/dav/pb/",
            user = "", password = "" }
        dav_enc:propfind("/dav/pb/%D0%9A%D0%BD%D0%B8%D0%B3%D0%B8/")
        check("webdav: закодированный href не кодируется повторно",
            seen_url == "https://dav.example.org"
                .. "/dav/pb/%D0%9A%D0%BD%D0%B8%D0%B3%D0%B8/",
            tostring(seen_url))
        dav_enc:propfind("/dav/pb/Книги/")
        check("webdav: сырой путь кодируется один раз",
            seen_url == "https://dav.example.org"
                .. "/dav/pb/%D0%9A%D0%BD%D0%B8%D0%B3%D0%B8/",
            tostring(seen_url))
    end
    local dl = dav:download("/dav/pb/Книга%20одна.epub")
    check("webdav: GET 200 — тело и last-modified",
        dl.ok and dl.body == "BOOKBYTES"
            and dl.last_modified == "Mon, 27 Jul 2026 10:00:00 GMT")
    local dav2 = require("WebDavClient"):new{
        https = { request = function(req)
            if req.method == "GET" then return 1, 304, {} end
            return 1, 207, {}
        end }, host = "https://x", path = "/", user = "", password = "" }
    local dl304 = dav2:download("/x.epub")
    check("webdav: GET 304 — unchanged (замена --time-cond)",
        dl304.ok and dl304.unchanged == true)
    local dav401 = require("WebDavClient"):new{
        https = { request = function() return 1, 401, {} end },
        host = "https://x", path = "/", user = "", password = "" }
    local r401 = dav401:propfind("/")
    check("webdav: 401 — «доступ запрещён», как в скрипте",
        not r401.ok and tostring(r401.error):find("запрещ") ~= nil,
        tostring(r401.error))

    -- конфиг webdav.conf парсится как в скрипте (KEY=значение)
    local WebDavMenu = require("WebDavMenu")
    local conf_path = (os.getenv("TMPDIR") or "/tmp")
        .. "/webdav_conf_smoke.conf"
    local cfh = io.open(conf_path, "w")
    cfh:write("SERVER_HOST=https://dav.example.org\n"
        .. "SERVER_PATH=/dav/pb/\nSERVER_USER=me\nSERVER_PASS=secret\n"
        .. "DEVICE_PATH=/mnt/ext1/webdav/\nDELETE_MODE=on\n"
        .. "SYNC_SUBFOLDERS=true\n")
    cfh:close()
    local imported = WebDavMenu._import_conf_file(conf_path)
    check("webdav: импорт webdav.conf — поля, как у скрипта",
        imported and imported.host == "https://dav.example.org"
            and imported.path == "/dav/pb/" and imported.user == "me"
            and imported.password == "secret"
            and imported.device_path == "/mnt/ext1/webdav/"
            and imported.delete_mode == "on"
            and imported.sync_subfolders == true)
    os.remove(conf_path)
    check("webdav: импорт — файла нет -> nil (тихо)",
        WebDavMenu._import_conf_file("/nonexistent/webdav.conf") == nil)

    -- форма добавления сервера: дефолты нейтральные (никаких чужих
    -- адресов/путей в коде быть не должно — серверы добавляет человек)
    do
        local path_field
        for _, f in ipairs(WebDavMenu._profile_fields(nil)) do
            if f.key == "path" then path_field = f end
        end
        check("webdav: форма сервера — путь по умолчанию нейтральный",
            path_field ~= nil and path_field.value == "/dav/"
                and path_field.hint == "/dav/")
    end

    -- приватность (требование владельца 2026-12-28): адрес сервера не
    -- попадает в журнал и в тексты. Клиент: ошибка сети без имени хоста.
    do
        local fail_https = { request = function()
            return nil, "curl: Could not resolve host: dav.example.org"
        end }
        local fail_dav = require("WebDavClient"):new{
            https = fail_https, host = "https://dav.example.org",
            path = "/dav/pb/", user = "user", password = "pass" }
        local fail_resp = fail_dav:propfind("/dav/pb/")
        check("webdav: ошибка сети — адрес сервера вырезан из текста",
            fail_resp and not fail_resp.ok
                and fail_resp.error:find("dav.example.org", 1, true) == nil
                and fail_resp.error:find("(адрес)", 1, true) ~= nil,
            fail_resp and fail_resp.error)
    end

    -- приватность: shim (ssl.https) с hide_url не пишет адрес в журнал
    do
        package.loaded["shim.socketutil_state"] = { block = 30, total = 120 }
        local shimlog, fail_arg = {}, nil
        local fake_host = {
            log = function(...)
                local parts = {}
                for i = 1, select("#", ...) do
                    parts[#parts + 1] = tostring((select(i, ...)))
                end
                shimlog[#shimlog + 1] = table.concat(parts, "\t")
            end,
            http_request = function(_, url, method, hdrs, body, quiet)
                fail_arg = { url = url, method = method, quiet = quiet }
                return nil, "curl: Could not resolve host: dav.example.org"
            end,
        }
        local https = require("framework/shim/preload")
            ._ssl_https_factory(fake_host)
        local ltn12 = require("ltn12")
        local sink = ltn12.sink.table({})
        https.request{ url = "https://dav.example.org/dav/pb/",
            method = "PROPFIND", headers = { ["Content-Type"] = "text/xml" },
            sink = sink, hide_url = true }
        local logged = table.concat(shimlog, "\n")
        check("webdav: shim hide_url — в журнале «(адрес скрыт)», quiet в C",
            fail_arg and fail_arg.quiet == true
                and logged:find("dav.example.org", 1, true) == nil
                and logged:find("(адрес скрыт)", 1, true) ~= nil
                and logged:find("PROPFIND", 1, true) ~= nil,
            table.concat(shimlog, " | "))
    end
end
end
smoke_section_new_modules()

------------------------------------------------------------------------
-- ОБЩАЯ полка скачанного (bookshelf 2.0): общее хранилище
-- (settings/downloads.lua), провайдеры модулей-владельцев, миграция
------------------------------------------------------------------------

local function smoke_section_shelf()
    local Bookshelf = require("bookshelf")
    local LuaSettings = require("luasettings")
    local DataStorage = require("datastorage")

    -- чистое общее хранилище (файл живёт между запусками теста)
    local shared = Bookshelf.shared()
    shared:saveSetting("downloads", {})
    shared:flush()

    check("полка: запись отклоняется без пути",
        Bookshelf.record{ title = "нет пути" } == false
            and Bookshelf.record("строка") == false)

    Bookshelf.record{ path = "/mnt/ext1/books/ат.epub",
        title = "АТ", source = "Author.Today", kind = "author_today" }
    Bookshelf.record{ path = "/mnt/ext1/books/опдс.epub",
        title = "ОПДС", source = "Флибуста", kind = "opds",
        url = "https://example.org/dl/1", time = 500 }
    Bookshelf.record{ path = "/mnt/ext1/books/опдс.epub",
        title = "ОПДС v2", source = "Флибуста", kind = "opds",
        url = "https://example.org/dl/1", time = 600 }
    local list = Bookshelf.shared_list()
    check("полка: общее хранилище — перекачка заменяет запись по пути",
        Bookshelf.count() == 2
            and Bookshelf.find_by_path(list,
                "/mnt/ext1/books/опдс.epub").title == "ОПДС v2")
    check("полка: время скачивания проставляется автоматически",
        type(Bookshelf.find_by_path(list,
            "/mnt/ext1/books/ат.epub").time) == "number")

    -- провайдеры модулей-владельцев: update/delete по kind
    local calls = { update = 0, delete = 0 }
    Bookshelf.set_provider("test_kind", {
        update = function()
            calls.update = calls.update + 1
            return true, "обновлено"
        end,
        delete = function()
            calls.delete = calls.delete + 1
        end,
    })
    check("полка: провайдер находится по kind и только по нему",
        Bookshelf.provider_for{ kind = "test_kind" } ~= nil
            and Bookshelf.provider_for{ kind = "нет_такого" } == nil
            and Bookshelf.provider_for("строка") == nil)
    check("полка: обновление — только url + провайдер с update",
        Bookshelf.can_update{ kind = "test_kind", url = "https://x" }
            and not Bookshelf.can_update{ kind = "test_kind" }
            and not Bookshelf.can_update{ kind = "нет_такого",
                url = "https://x" }
            and not Bookshelf.can_update{ kind = "author_today",
                url = "https://x" }) -- у AT заявлен только delete
    local p = Bookshelf.provider_for{ kind = "test_kind" }
    p.update{}; p.delete{}
    check("полка: колбэки провайдера вызываются",
        calls.update == 1 and calls.delete == 1)

    -- миграция старого личного списка модуля в общую полку
    local legacy = LuaSettings:open(
        DataStorage.getSettingsDir() .. "/opds.lua")
    legacy:saveSetting("downloads", {
        { path = "/mnt/ext1/opds/старая.epub", title = "Старая",
          source = "Каталог", time = 1 },
        { path = "/mnt/ext1/opds/старая2.epub", title = "Старая 2" },
        "мусор",
    })
    legacy:flush()
    local moved = Bookshelf.migrate("opds", legacy)
    check("полка: миграция переносит записи и помечает kind",
        moved == 2
            and Bookshelf.find_by_path(Bookshelf.shared_list(),
                "/mnt/ext1/opds/старая.epub").kind == "opds"
            and legacy:readSetting("downloads") == nil)
    check("полка: миграция повторно — no-op",
        Bookshelf.migrate("opds", legacy) == 0)
    check("полка: миграция без настроек — no-op",
        Bookshelf.migrate("opds", nil) == 0)

    Bookshelf.shared_remove("/mnt/ext1/books/ат.epub")
    check("полка: shared_remove убирает запись",
        Bookshelf.find_by_path(Bookshelf.shared_list(),
            "/mnt/ext1/books/ат.epub") == nil)

    -- каждый зарегистрированный модуль имеет загружаемый main.lua
    -- (ловит опечатки вида "--[ain.lua" вместо "--[[main.lua")
    local app_settings = dofile(root .. "/lua/settings.lua")
    local broken
    for _, mod in ipairs(app_settings.modules) do
        local chunk, err = loadfile(
            root .. "/lua/" .. mod.path .. "/main.lua")
        if not chunk then broken = mod.name .. ": " .. tostring(err) end
    end
    check("модули: main.lua каждого модуля разбирается", broken == nil,
        broken)
    check("модули: полка зарегистрирована последним пунктом",
        app_settings.app.version == "1.4.2"
            and app_settings.modules[#app_settings.modules].name == "shelf")

    -- SQLite хоста — с FTS5: база прошивки содержит FTS5-таблицу search, и
    -- триггеры на INSERT/DELETE books_impl пишут в неё. Без модуля прописка
    -- и чистка книг на устройстве падают «no such module: fts5» (журнал
    -- 29.12) — а на ПК это никак не проявляется, оба места сборки — под стражей
    local function has_fts5(path)
        local f = io.open(root .. "/" .. path, "r")
        if not f then return false end
        local text = f:read("*a")
        f:close()
        return text:find("SQLITE_ENABLE_FTS5", 1, true) ~= nil
    end
    check("сборка: SQLite компилируется с FTS5 (Makefile и workflow)",
        has_fts5("Makefile") and has_fts5(".github/workflows/pocketbook-build.yml"))
end
smoke_section_shelf()

------------------------------------------------------------------------
-- Кеш модулей: единое собственное расширение (жалоба 2026-12-31: кеш с
-- именем, похожим на html, PocketBook принимает за книгу)
------------------------------------------------------------------------

local function smoke_section_cache_ext()
local StorageCE = require("AuthorTodayStorage")
local ATUtilsCE = require("ATUtils")
local ext = ATUtilsCE.CACHE_EXT
check("cache: расширение кеша задано и не похоже на html",
    type(ext) == "string" and #ext >= 3 and ext:match("^%l[%l%d]+$") ~= nil
        and not ext:lower():find("htm", 1, true),
    tostring(ext))
local ccp = ATUtilsCE.chapterCachePath("/cache/author_today", 42, 777)
check("cache: путь главы кеша заканчивается новым расширением, без «html»",
    ccp == "/cache/author_today/42/777." .. ext and not ccp:lower():find("html", 1, true),
    ccp)
check("cache: имя файла кеша снимает старые суффиксы",
    ATUtilsCE.cacheFileName("123") == "123." .. ext
        and ATUtilsCE.cacheFileName("123.html") == "123." .. ext
        and ATUtilsCE.cacheFileName("123.html.cache") == "123." .. ext,
    ATUtilsCE.cacheFileName("123.html.cache"))

-- миграция старого кеша: {id}.html и {id}.html.cache → {id}.<ext>;
-- при конфликте имён выигрывает уже существующий новый файл
local cache_root_ce = StorageCE:getCacheDir()
local work_ce = cache_root_ce .. "/ce_migrate"
StorageCE:ensureDir(work_ce)
StorageCE:writeFile(work_ce .. "/101.html", "chapter-101")
StorageCE:writeFile(work_ce .. "/102.html.cache", "chapter-102")
StorageCE:writeFile(work_ce .. "/103.rlcache", "chapter-103-new")
StorageCE:writeFile(work_ce .. "/103.html", "chapter-103-old")
StorageCE:writeFile(work_ce .. "/meta.json", "{}")
StorageCE:writeFile(work_ce .. "/cover.img", "img")
local renamed_ce = StorageCE:migrateChapterExtensions("ce_migrate")
check("cache: миграция переименовала старые главы кеша",
    renamed_ce == 3
        and StorageCE:readFile(work_ce .. "/101." .. ext) == "chapter-101"
        and StorageCE:readFile(work_ce .. "/102." .. ext) == "chapter-102"
        and not StorageCE:fileExists(work_ce .. "/101.html")
        and not StorageCE:fileExists(work_ce .. "/102.html.cache"),
    "renamed=" .. tostring(renamed_ce))
check("cache: при конфликте имён новый файл не затёрт, старый удалён",
    StorageCE:readFile(work_ce .. "/103." .. ext) == "chapter-103-new"
        and not StorageCE:fileExists(work_ce .. "/103.html"))
check("cache: meta.json и cover.img не тронуты",
    StorageCE:readFile(work_ce .. "/meta.json") == "{}"
        and StorageCE:readFile(work_ce .. "/cover.img") == "img")
check("cache: повторная миграция — нечего переименовывать",
    StorageCE:migrateChapterExtensions("ce_migrate") == 0)
-- обход всего кеша (книги, которые больше не синхронизируются)
StorageCE:ensureDir(cache_root_ce .. "/ce_migrate2")
StorageCE:writeFile(cache_root_ce .. "/ce_migrate2/201.html", "chapter-201")
local all_ce = StorageCE:migrateAllCacheExtensions()
check("cache: обход всего кеша переименовывает главы всех книг",
    all_ce == 1
        and StorageCE:readFile(cache_root_ce .. "/ce_migrate2/201." .. ext) == "chapter-201",
    "all=" .. tostring(all_ce))
StorageCE:removeWorkCache("ce_migrate")
StorageCE:removeWorkCache("ce_migrate2")

-- страж по исходникам: в коде lua/ (вне комментариев) нет строковых
-- литералов с кешевыми именами, похожими на html
local offenders = {}
local function scan_dir(dir)
    for _, name in ipairs(StorageCE:listDir(dir) or {}) do
        local full = dir .. "/" .. name
        if StorageCE:isDir(full) then
            scan_dir(full)
        elseif name:match("%.lua$") then
            local text = StorageCE:readFile(full) or ""
            -- грубая очистка комментариев: блоки --[[ ]] и строки «--»
            text = text:gsub("%-%-%[%[.-]%]", " ")
            text = text:gsub("%-%-.-\n", "\n")
            for literal in text:gmatch('"[^"\n]*"') do
                -- «%.html» — Lua-шаблон (поиск/очистка старых имён), не имя
                -- файла: литералы с экранированиями не считаются
                local is_pattern = literal:find("%%", 1, true) ~= nil
                if not is_pattern
                    -- имя файла с непустым основанием («page.html»), конкатенация
                    -- с ".html" в конце имени или старое «.html.cache»; просто
                    -- расширение ".html" (список книжных форматов) — не имя
                    and (literal:find("html.cache", 1, true)
                        or literal:match('^"[^"/]+%.html"$')
                        or literal:match('^"[^"/]+%.html%."$')
                        or literal:find('".html"..', 1, true)) then
                    offenders[#offenders + 1] = full .. ": " .. literal
                end
            end
        end
    end
end
scan_dir(root .. "/lua")
check("cache: в коде lua/ нет кешевых имён, похожих на html",
    #offenders == 0, table.concat(offenders, "\n"))
end
smoke_section_cache_ext()

------------------------------------------------------------------------
-- «Скачанные книги» Author.Today: строка статуса ЕДИНООБРАЗНА у каждой
-- книги (жалоба 2026-12-31: где-то «читаю», где-то «онгоинг», где-то
-- «онгоинг | читаю | цена»)
------------------------------------------------------------------------

local function smoke_section_downloaded_status()
local ATds = require("author_today")
local plugin_ds = ATds:new()
local old_lib = Storage:read("library_cache")
local old_push = Storage:read("push_reading_status")
local old_view = Storage:read("library_view")
Storage:write("push_reading_status", false) -- синк статуса не нужен
Storage:write("library_view", { view = "list" })
-- манифесты разной полноты — как у реальной установки
local works_ds = {
    -- полная запись (новые версии)
    { id = 901, title = "Полная", author = "А", path = TMP .. "/901.fb2",
        in_library_state = "Reading", is_finished = false, is_paid = true,
        price = 149, chapter_count = 12, last_sync = os.time() },
    -- старый манифест без завершённости/цены/статуса покупки — факты есть
    -- только в кеше библиотеки
    { id = 902, title = "Старый с кешем", author = "Б", path = TMP .. "/902.fb2",
        in_library_state = "Reading", chapters = { { id = 1 }, { id = 2 } },
        last_sync = os.time() },
    -- старый манифест, книги нет и в кеше библиотеки: факты неизвестны
    { id = 903, title = "Старый без кеша", author = "В", path = TMP .. "/903.fb2",
        last_sync = os.time() },
    -- бесплатная книга
    { id = 904, title = "Бесплатная", author = "Г", path = TMP .. "/904.fb2",
        in_library_state = "Finished", is_finished = true, is_paid = false,
        chapter_count = 3, last_sync = os.time() },
    -- купленная платная
    { id = 905, title = "Купленная", author = "Д", path = TMP .. "/905.fb2",
        in_library_state = "Reading", is_finished = true, is_paid = false,
        price = 249, is_purchased = true, chapter_count = 5, last_sync = os.time() },
}
for _, w in ipairs(works_ds) do Storage:saveWork(w, true) end
Storage:write("library_cache", { works = {
    { id = 902, title = "Старый с кешем", inLibraryState = "Reading",
        isFinished = false, isPurchased = true },
}, cached_at = os.time() })
local by_title_ds = {}
for _, it in ipairs(plugin_ds:buildDownloadedItems()) do
    if it.card then by_title_ds[tostring(it.text)] = it.card end
end
local function segments(text)
    local n = 0
    for _ in tostring(text):gmatch(" | ") do n = n + 1 end
    return n
end
check("downloaded: полная запись — онгоинг | читаю | цена",
    by_title_ds["Полная"] and by_title_ds["Полная"].badges == "онгоинг | читаю | цена: 149 руб.",
    tostring(by_title_ds["Полная"] and by_title_ds["Полная"].badges))
check("downloaded: старый манифест дополняется кешем библиотеки (онгоинг | читаю | куплено)",
    by_title_ds["Старый с кешем"]
        and by_title_ds["Старый с кешем"].badges == "онгоинг | читаю | куплено",
    tostring(by_title_ds["Старый с кешем"] and by_title_ds["Старый с кешем"].badges))
check("downloaded: неизвестные факты — «—», а не пропуск сегмента",
    by_title_ds["Старый без кеша"]
        and by_title_ds["Старый без кеша"].badges == "— | — | —",
    tostring(by_title_ds["Старый без кеша"] and by_title_ds["Старый без кеша"].badges))
check("downloaded: бесплатная — завершена | прочитано | бесплатно",
    by_title_ds["Бесплатная"]
        and by_title_ds["Бесплатная"].badges == "завершена | прочитано | бесплатно",
    tostring(by_title_ds["Бесплатная"] and by_title_ds["Бесплатная"].badges))
check("downloaded: купленная — завершена | читаю | куплено",
    by_title_ds["Купленная"]
        and by_title_ds["Купленная"].badges == "завершена | читаю | куплено",
    tostring(by_title_ds["Купленная"] and by_title_ds["Купленная"].badges))
local uniform = true
local nonuniform
for _, w in ipairs(works_ds) do
    local card = by_title_ds[w.title]
    if not card or segments(card.badges) ~= 2 then
        uniform = false
        nonuniform = w.title .. "=" .. tostring(card and card.badges)
    end
end
check("downloaded: у КАЖДОЙ книги строка статуса из трёх сегментов",
    uniform, nonuniform)
check("downloaded: «глав: N» есть и у серверных книг (chapter_count)",
    by_title_ds["Полная"] and by_title_ds["Полная"].lines
        and by_title_ds["Полная"].lines[1] == "глав: 12"
        and by_title_ds["Купленная"].lines[1] == "глав: 5",
    tostring(by_title_ds["Полная"] and by_title_ds["Полная"].lines
        and by_title_ds["Полная"].lines[1]))

-- неизменённая книга: манифест после синка получает снимок details
-- (раньше поля оставались пустыми навсегда)
local details_ds = { id = 902, title = "Старый с кешем", isFinished = false,
    price = 149, isPurchased = false, freeChapterCount = 3,
    coverUrl = "https://cm.author.today/x.jpg", workForm = "Novel",
    tags = { "фэнтези" }, lastModificationTime = "2026-12-01T00:00:00Z",
    chapters = { { id = 1 }, { id = 2 } } }
local prev_ds = Storage:getWork("902")
plugin_ds:finishWorkUnchanged("902", details_ds,
    { id = 902, title = "Старый с кешем", inLibraryState = "Reading" },
    prev_ds, nil, true)
local after_ds = Storage:getWork("902")
check("downloaded: finishWorkUnchanged дополняет манифест снимком details",
    after_ds.is_finished == false and after_ds.is_paid == true
        and after_ds.price == 149 and after_ds.is_purchased == false
        and after_ds.free_chapter_count == 3 and after_ds.cover_url == "https://cm.author.today/x.jpg"
        and after_ds.tags[1] == "фэнтези" and #after_ds.chapters == 2,
    tostring(after_ds.is_finished) .. "/" .. tostring(after_ds.price) .. "/" .. tostring(after_ds.is_paid))
for _, w in ipairs(works_ds) do Storage:removeWork(w.id) end
Storage:write("library_cache", old_lib)
Storage:write("push_reading_status", old_push)
Storage:write("library_view", old_view)
end
smoke_section_downloaded_status()

------------------------------------------------------------------------
-- Общая полка: авторегистрация книг, уже имеющихся у модулей (жалоба
-- 2026-12-31: «общее окно скачанных книг должно автоматически
-- регистрировать имеющиеся файлы книг у модулей»)
------------------------------------------------------------------------

local function smoke_section_shelf_discover()
local StorageCE = require("AuthorTodayStorage")

local BookshelfD = require("bookshelf")
local DataStorageD = require("datastorage")
local shared = BookshelfD.shared()
local saved_list = shared:readSetting("downloads")
shared:saveSetting("downloads", {})
shared:flush()

-- scan_folder: книги по расширению, «Автор - Название», скрытые пропущены,
-- рекурсия, источник по подпапке
local rootD = DataStorageD.getDataDir() .. "/discover_test"
StorageCE:ensureDir(rootD .. "/Каталог Флибуста")
StorageCE:writeFile(rootD .. "/Иванов - Сборник стихов.epub", "epub")
StorageCE:writeFile(rootD .. "/book.fb2", "fb2")
StorageCE:writeFile(rootD .. "/cover.jpg", "jpg")
StorageCE:writeFile(rootD .. "/.hidden.pdf", "pdf")
StorageCE:writeFile(rootD .. "/Каталог Флибуста/Толстой - Война и мир.pdf", "pdf")
local foundD = BookshelfD.scan_folder(rootD, { recursive = true,
    source = function(rel) return rel:match("^([^/]+)") or "OPDS" end })
local by_pathD = {}
for _, b in ipairs(foundD) do by_pathD[b.path] = b end
check("discover: книги найдены по расширению, картинки и скрытые файлы пропущены",
    by_pathD[rootD .. "/Иванов - Сборник стихов.epub"] ~= nil
        and by_pathD[rootD .. "/book.fb2"] ~= nil
        and by_pathD[rootD .. "/Каталог Флибуста/Толстой - Война и мир.pdf"] ~= nil
        and by_pathD[rootD .. "/cover.jpg"] == nil
        and by_pathD[rootD .. "/.hidden.pdf"] == nil
        and #foundD == 3,
    "n=" .. tostring(#foundD))
local ivanov = by_pathD[rootD .. "/Иванов - Сборник стихов.epub"]
check("discover: «Автор - Название» разобранось на автора и название",
    ivanov and ivanov.author == "Иванов" and ivanov.title == "Сборник стихов"
        and ivanov.ext == "epub" and ivanov.source == "OPDS"
        and type(ivanov.time) == "number",
    ivanov and (tostring(ivanov.author) .. "/" .. tostring(ivanov.title) .. "/" .. tostring(ivanov.time)))
check("discover: источник — имя подпапки каталога",
    by_pathD[rootD .. "/Каталог Флибуста/Толстой - Война и мир.pdf"].source == "Каталог Флибуста")
check("discover: без рекурсии подпапки не обходятся",
    #BookshelfD.scan_folder(rootD) == 2)
-- тире внутри названия — не разделитель автора; «Лев Толстой - …» — автор
local namesD = StorageCE:getCacheDir() .. "/discover_names"
StorageCE:ensureDir(namesD)
StorageCE:writeFile(namesD .. "/Маги - это наш профиль!.fb2", "fb2")
StorageCE:writeFile(namesD .. "/Лев Толстой - Война и мир.epub", "epub")
StorageCE:writeFile(namesD .. "/война и мир - роман.epub", "epub")
local by_nameD = {}
for _, b in ipairs(BookshelfD.scan_folder(namesD)) do
    by_nameD[b.path:match("([^/]+)$")] = b
end
check("discover: тире внутри названия («Маги - это наш профиль!») не разбивает на автора",
    by_nameD["Маги - это наш профиль!.fb2"] ~= nil
        and by_nameD["Маги - это наш профиль!.fb2"].author == nil
        and by_nameD["Маги - это наш профиль!.fb2"].title == "Маги - это наш профиль!"
        and by_nameD["война и мир - роман.epub"].author == nil,
    tostring(by_nameD["Маги - это наш профиль!.fb2"] and by_nameD["Маги - это наш профиль!.fb2"].author))
check("discover: «Лев Толстой - Война и мир» — автор из двух слов",
    by_nameD["Лев Толстой - Война и мир.epub"].author == "Лев Толстой"
        and by_nameD["Лев Толстой - Война и мир.epub"].title == "Война и мир",
    tostring(by_nameD["Лев Толстой - Война и мир.epub"].author))
StorageCE:removeDir(namesD)
check("discover: несуществующая папка — пусто, без ошибок",
    #BookshelfD.scan_folder("/nonexistent/dir/for/discover") == 0)

-- discover_all: провайдер перечисляет книги — на полке появляются только
-- новые; существующие записи (с адресом обновления) не трогаются
-- файл без собственной пометки источника (обход без source) — получит
-- пометку провайдера
StorageCE:writeFile(rootD .. "/plain.txt", "txt")
foundD[#foundD + 1] = { path = rootD .. "/plain.txt", title = "Заметки" }
BookshelfD.record{ path = rootD .. "/book.fb2", title = "Старая запись с адресом",
    ext = "fb2", source = "OPDS", kind = "opds", url = "https://x/y.fb2", time = 123 }
BookshelfD.set_provider("discover_test", {
    source = "Тестовый модуль",
    discover = function() return foundD end,
})
BookshelfD.set_provider("discover_broken", {
    discover = function() error("модуль сломался") end,
})
local addedD = BookshelfD.discover_all()
local listD = BookshelfD.shared_list()
local n_test = 0
for _, b in ipairs(listD) do if b.kind == "discover_test" then n_test = n_test + 1 end end
check("discover: книги модуля зарегистрированы на полке (кроме уже известных)",
    addedD == 3 and n_test == 3, "added=" .. tostring(addedD) .. " n=" .. tostring(n_test))
local existingD = BookshelfD.find_by_path(listD, rootD .. "/book.fb2")
check("discover: существующая запись не перезаписана (адрес обновления сохранён)",
    existingD and existingD.title == "Старая запись с адресом"
        and existingD.url == "https://x/y.fb2" and existingD.kind == "opds",
    existingD and tostring(existingD.title))
local ivanov_shelf = BookshelfD.find_by_path(listD, rootD .. "/Иванов - Сборник стихов.epub")
local tolstoy_shelf = BookshelfD.find_by_path(listD, rootD .. "/Каталог Флибуста/Толстой - Война и мир.pdf")
local plain_shelf = BookshelfD.find_by_path(listD, rootD .. "/plain.txt")
check("discover: новая запись — владелец модуль, источник свой (каталог) или модуля по умолчанию",
    ivanov_shelf and ivanov_shelf.source == "OPDS"
        and ivanov_shelf.kind == "discover_test" and ivanov_shelf.author == "Иванов"
        and tolstoy_shelf and tolstoy_shelf.source == "Каталог Флибуста"
        and plain_shelf and plain_shelf.source == "Тестовый модуль"
        and plain_shelf.kind == "discover_test",
    tostring(ivanov_shelf and ivanov_shelf.source) .. "/" .. tostring(plain_shelf and plain_shelf.source))
check("discover: повторный вызов ничего не добавляет",
    BookshelfD.discover_all() == 0 and #BookshelfD.shared_list() == #listD)
-- файл, которого нет на диске, не регистрируется
BookshelfD.set_provider("discover_ghost", {
    discover = function()
        return { { path = "/nonexistent/ghost.epub", title = "Призрак" } }
    end,
})
check("discover: отсутствующий на диске файл не регистрируется",
    BookshelfD.discover_all() == 0
        and BookshelfD.find_by_path(BookshelfD.shared_list(), "/nonexistent/ghost.epub") == nil)

-- провайдер реального модуля Author.Today: манифест → полка
local atD = Storage:getWorkCacheDir("discover_at")
StorageCE:ensureDir(atD)
StorageCE:writeFile(atD .. "/Онгоинг.fb2", "fb2")
Storage:saveWork({ id = "discover_at", title = "Онгоинг", author = "Автор Теста",
    path = atD .. "/Онгоинг.fb2" }, true)
local beforeD = #BookshelfD.shared_list()
BookshelfD.discover_all()
local recD = BookshelfD.find_by_path(BookshelfD.shared_list(), atD .. "/Онгоинг.fb2")
check("discover: Author.Today — книга из манифеста попадает на полку с названием и автором",
    recD ~= nil and recD.kind == "author_today" and recD.source == "Author.Today"
        and recD.title == "Онгоинг" and recD.author == "Автор Теста"
        and #BookshelfD.shared_list() == beforeD + 1,
    recD and (tostring(recD.kind) .. "/" .. tostring(recD.source) .. "/" .. tostring(recD.title)))

-- уборка
Storage:removeWork("discover_at")
StorageCE:removeWorkCache("discover_at")
StorageCE:removeDir(rootD)
shared:saveSetting("downloads", saved_list or {})
shared:flush()
end
smoke_section_shelf_discover()

------------------------------------------------------------------------
-- Полка: границы чистой логики и эвристики разбора имени файла (найдены
-- мутационным анализом bookshelf.lua — tools/mutation.lua)
------------------------------------------------------------------------

do -- do…end: в main-чанке лимит LuaJIT 200 локальных переменных
local function smoke_section_shelf_edges()
    local BookshelfE = require("bookshelf")
    local StorageE = require("AuthorTodayStorage")
    local DataStorageE = require("datastorage")
    local rootE = DataStorageE.getDataDir() .. "/shelf_edges"
    StorageE:ensureDir(rootE .. "/sub")

    check("shelf edges: register с записью без пути или строкой — список не меняется",
        #BookshelfE.register({ "a" }, { path = "" }) == 1
            and #BookshelfE.register({ "a" }, "строка") == 1
            and #BookshelfE.register(nil, {}) == 0)
    local listE = { { title = "b", time = 20 }, { title = "a" }, { title = "c", time = 10 } }
    local asc = BookshelfE.sort_items(listE, "time", "asc")
    local desc = BookshelfE.sort_items(listE, "time", "desc")
    check("shelf edges: сортировка по времени asc/desc; запись без времени — как 0",
        asc[1].title == "a" and asc[2].title == "c" and asc[3].title == "b"
            and desc[1].title == "b" and desc[3].title == "a",
        asc[1].title .. asc[2].title .. asc[3].title)
    local by_src = BookshelfE.sort_items({ { source = "b" }, { source = "a" }, {} }, "source", "asc")
    check("shelf edges: сортировка по источнику; пустое поле — в конце",
        by_src[1].source == "a" and by_src[2].source == "b" and by_src[3].source == nil)
    local by_author_d = BookshelfE.sort_items({ { author = "Б" }, { author = "А" } }, "author", "desc")
    check("shelf edges: сортировка по автору по убыванию",
        by_author_d[1].author == "Б" and by_author_d[2].author == "А")
    check("shelf edges: метка сортировки — ▼ для убывания, ▲ для возрастания",
        BookshelfE.sort_label("title", "desc"):find("▼", 1, true) ~= nil
            and BookshelfE.sort_label("title", "asc"):find("▲", 1, true) ~= nil
            and BookshelfE.sort_label("нет_такого", "asc"):find("▼", 1, true) ~= nil,
        BookshelfE.sort_label("title", "desc"))

    -- каждое расширение из BOOK_EXTS сканер папок распознаёт как книгу
    local exts = {}
    for ext in pairs(BookshelfE.BOOK_EXTS) do exts[#exts + 1] = ext end
    table.sort(exts)
    for i, ext in ipairs(exts) do StorageE:writeFile(rootE .. "/book" .. i .. ext, "x") end
    StorageE:writeFile(rootE .. "/cache.rlcache", "x")
    StorageE:writeFile(rootE .. "/noext", "x")
    StorageE:writeFile(rootE .. "/sub/deep.pdf", "x")
    local found = BookshelfE.scan_folder(rootE, {})
    local n_books, ext_ok = 0, true
    for _, b in ipairs(found) do
        if b.path:find("/book", 1, true) then
            n_books = n_books + 1
            local want = b.path:match("book%d+(%..*)$"):sub(2)
            if b.ext ~= want then ext_ok = false end
        end
    end
    check("shelf edges: все расширения BOOK_EXTS распознаны; кеш .rlcache, файл без расширения и подпапка — нет",
        n_books == #exts and ext_ok and #found == #exts,
        n_books .. "/" .. #exts .. "/" .. #found)
    local only_pdf = BookshelfE.scan_folder(rootE, { recursive = true, exts = { [".pdf"] = true } })
    local deep_pdf = 0
    for _, b in ipairs(only_pdf) do
        if b.path == rootE .. "/sub/deep.pdf" and b.ext == "pdf" then deep_pdf = deep_pdf + 1 end
    end
    check("shelf edges: свой список расширений — только pdf, рекурсия заходит в подпапку",
        deep_pdf == 1 and #only_pdf == (BookshelfE.BOOK_EXTS[".pdf"] and 2 or 1),
        #only_pdf .. "/" .. deep_pdf)
    check("shelf edges: несуществующая папка и пустой путь — пустой список",
        #BookshelfE.scan_folder(rootE .. "/нет_такой", {}) == 0
            and #BookshelfE.scan_folder("", {}) == 0 and #BookshelfE.scan_folder(nil, {}) == 0)

    -- «Автор - Название»: разбор только при уверенности
    local cases = {
        { "Раз Два Три Четыре - Название.epub", "Раз Два Три Четыре - Название", nil }, -- автор из 4 слов
        { "иванов - Название.epub", "иванов - Название", nil },                          -- автор со строчной
        { "Иванов - название со строчной.epub", "Иванов - название со строчной", nil },  -- название со строчной
        { "Иванов -  Название.fb2", "Название", "Иванов" },                              -- двойной пробел после тире
        { "A B - Title.epub", "Title", "A B" },                                          -- латиница
        { "Иванов - Ёж.fb2.zip", "Ёж", "Иванов" },                                       -- Ё — прописная; .fb2.zip целиком
        { "Маги - это наш профиль!.epub", "Маги - это наш профиль!", nil },              -- тире внутри названия
    }
    local parsed_ok, parsed_detail = true, ""
    for i, c in ipairs(cases) do
        local dir = rootE .. "/case" .. i
        StorageE:ensureDir(dir)
        StorageE:writeFile(dir .. "/" .. c[1], "x")
        local b = BookshelfE.scan_folder(dir,
            { exts = { [".epub"] = true, [".fb2"] = true, [".fb2.zip"] = true } })
        local mine = b[1]
        local want_ext = c[1]:match("%.(%w+%.%w+)$") or c[1]:match("%.(%w+)$")
        if not mine or mine.title ~= c[2] or mine.author ~= c[3] or mine.ext ~= want_ext then
            parsed_ok = false
            parsed_detail = parsed_detail .. c[1] .. "→" .. tostring(mine and mine.title) .. "/" .. tostring(mine and mine.author) .. "/" .. tostring(mine and mine.ext) .. "; "
        end
    end
    check("shelf edges: «Автор - Название» разбирается только в уверенных случаях", parsed_ok, parsed_detail)

    StorageE:removeDir(rootE)
end
smoke_section_shelf_edges()
end

------------------------------------------------------------------------
-- «Произведения автора» → «Загрузить ещё» (luacheck: замыкание ссылалось
-- на глобальную state — локальная объявлялась в собственном инициализаторе
-- и внутри него ещё не была видна)
------------------------------------------------------------------------

local function smoke_section_author_works_more()
local pluginAW = require("author_today"):new()
local ClientAW = require("AuthorTodayClient")
local orig_aw = ClientAW.getAuthorWorksPage
ClientAW.getAuthorWorksPage = function(_, login, page)
    local works, base = {}, ((page or 1) - 1) * 2
    for i = 1, 2 do
        works[i] = { id = base + i, title = "Произведение " .. (base + i), authorFIO = "Автор" }
    end
    return { ok = true, page = { works = works,
        next_page = (page or 1) < 3 and (page or 1) + 1 or nil } }
end
local works_item
for _, it in ipairs(pluginAW:buildAuthorItems({ name = "login" }, "login")) do
    if it.text == "Произведения автора" then works_item = it end
end
local ok_open, err_open = pcall(function() works_item.callback() end)
local top_aw = pluginAW._menu_stack and pluginAW._menu_stack[#pluginAW._menu_stack]
local function count_more(rows)
    local n = 0
    for _, it in ipairs(rows) do
        if tostring(it.text):find("Загрузить ещё", 1, true) then n = n + 1 end
    end
    return n
end
local rows_aw = top_aw and top_aw.build() or {}
check("author works: первая страница — 2 произведения и «Загрузить ещё»",
    ok_open and #rows_aw == 3 and count_more(rows_aw) == 1,
    tostring(err_open) .. "/rows=" .. tostring(#rows_aw) .. "/more=" .. tostring(count_more(rows_aw)))
local ok_more, err_more = pcall(function()
    for _, it in ipairs(rows_aw) do
        if tostring(it.text):find("Загрузить ещё", 1, true) then it.callback() end
    end
end)
local rows_aw2 = top_aw.build()
check("author works: «Загрузить ещё» дописывает вторую страницу (4 произведения)",
    ok_more and #rows_aw2 == 5 and count_more(rows_aw2) == 1,
    tostring(err_more) .. "/rows=" .. tostring(#rows_aw2) .. "/more=" .. tostring(count_more(rows_aw2)))
for _, it in ipairs(rows_aw2) do
    if tostring(it.text):find("Загрузить ещё", 1, true) then it.callback() end
end
local rows_aw3 = top_aw.build()
check("author works: третья страница — 6 произведений, пагинация кончилась",
    #rows_aw3 == 6 and count_more(rows_aw3) == 0,
    "rows=" .. tostring(#rows_aw3) .. "/more=" .. tostring(count_more(rows_aw3)))
ClientAW.getAuthorWorksPage = orig_aw
pluginAW:closeMenu()
end
smoke_section_author_works_more()

------------------------------------------------------------------------
-- Экраны списков с сортировкой (ЛитРес, Яндекс Книги): выбор порядка в
-- экране сортировки пересобирает список. Luacheck: замыкание вызывало
-- глобальную render — локальная была объявлена ниже замыкания.
------------------------------------------------------------------------

local function smoke_section_list_sort()
local UIMSB = require("koshim.uimanager")
local LuaSettingsSB = require("luasettings")
-- (литры строк не хватает: помощник один на оба модуля)
local function pick_sort(container, needle)
    local menu = container and container[1]
    for _, it in ipairs(menu and menu.item_table or {}) do
        if tostring(it.text):find(needle, 1, true) then return it end
    end
    return nil
end
-- ЛитРес
local LitresMenuSB = require("LitresMenu")
UIMSB:close_all()
local sSB = LuaSettingsSB:open(TMP .. "/lr_sort_test.lua")
local entriesSB = { { id = 1, title = "Бета", persons = {} },
    { id = 2, title = "Альфа", persons = {} } }
local contSB = LitresMenuSB._show_books(sSB, "Тест", entriesSB, function() end)
check("list sort: ЛитРес — список открыт, первая строка «Сортировка»",
    contSB ~= nil and pick_sort(contSB, "Сортировка") ~= nil
        and contSB[1].item_table[2].text == "Бета",
    tostring(contSB and contSB[1] and contSB[1].item_table[1].text))
pick_sort(contSB, "Сортировка").callback()
local sort_contSB = UIMSB:top()
local pickedSB = pick_sort(sort_contSB, "по названию")
local okSB, errSB = pcall(function() pickedSB.callback() end)
local topSB = UIMSB:top()
check("list sort: ЛитРес — выбор «по названию» пересобирает список без ошибки (Альфа, Бета)",
    pickedSB ~= nil and okSB and topSB ~= nil
        and tostring(topSB[1].item_table[1].text) == "Сортировка: по названию (А→Я)"
        and topSB[1].item_table[2].text == "Альфа"
        and topSB[1].item_table[3].text == "Бета",
    tostring(errSB) .. "/" .. tostring(topSB and topSB[1] and topSB[1].item_table[1].text)
        .. "/" .. tostring(topSB and topSB[1] and topSB[1].item_table[2] and topSB[1].item_table[2].text))
UIMSB:close_all()
-- Яндекс Книги
local YBSB = require("YandexBooksMenu")
-- сортировщик «brief» сравнивает поле name — как в записях каталога API
local contY = YBSB._test_show_list("Тест", { { name = "Бета" }, { name = "Альфа" } },
    function(e) return e.name end, function() end, nil,
    { sorters = YBSB._test_sorters.brief, sort_key = "sorttest" })
local sortY = pick_sort(contY, "Сортировка")
local ok_pickY = false
if sortY then ok_pickY = pcall(function() sortY.callback() end) end
local pickedY = pick_sort(UIMSB:top(), "названию")
local okY, errY = pcall(function() pickedY.callback() end)
local topY = UIMSB:top()
check("list sort: Яндекс — выбор сортировки пересобирает список без ошибки",
    contY ~= nil and sortY ~= nil and ok_pickY and pickedY ~= nil and okY
        and topY ~= nil and #topY[1].item_table >= 3
        and tostring(topY[1].item_table[2].text) == "Альфа"
        and tostring(topY[1].item_table[3].text) == "Бета",
    tostring(errY) .. "/" .. tostring(topY and topY[1] and topY[1].item_table[2] and topY[1].item_table[2].text))
UIMSB:close_all()
end
smoke_section_list_sort()

------------------------------------------------------------------------
-- WB Книги: скачивание из карточки (luacheck: card_download вызывала
-- глобальную authors_line — локальная была объявлена ниже)
------------------------------------------------------------------------

local function smoke_section_wb_card_download()
local WBCD = require("WBBooksMenu")
local orig_dl = WBCD.download_book_online
local captured
WBCD.download_book_online = function(s, client, content_path, author)
    captured = { path = content_path, author = author }
end
local bookCD = { id = "B1", files = { parsed = "vol5/book/B1/content.json" },
    authors = { { name = "Автор Один" }, { name = "Автор Два" } } }
local okCD, errCD = pcall(WBCD._card_download, {}, {}, bookCD, false)
check("wb: скачивание из карточки доходит до загрузки (путь публикации и авторы)",
    okCD and captured ~= nil and captured.path == "vol5/book/B1/content.json"
        and captured.author == "Автор Один, Автор Два",
    tostring(errCD) .. "/" .. tostring(captured and captured.path) .. "/"
        .. tostring(captured and captured.author))
WBCD.download_book_online = orig_dl
end
smoke_section_wb_card_download()

------------------------------------------------------------------------

print(string.format("\nИтого: %d ok, %d fail", passed, failed))
-- вывод идёт в пайп (CI): os.exit() терял бы ещё не сброшенный буфер —
-- хвост отчёта пропадал вместе с FAIL-строками
io.stdout:flush()
os.exit(failed == 0 and 0 or 1)
