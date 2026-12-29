-- tests/opds_e2e_test.lua — сквозной прогон OPDS-модуля против
-- виртуального OPDS-сервера (tests/opds_test_server.py).
--
-- Один и тот же корпус книг отдан сервером в двух форматах — OPDS 1.2
-- (Atom) и OPDS 2.0 (JSON/RWPM); модуль ходит по каталогу как живой
-- клиент: корень → раздел → пагинация → поиск → выбор формата →
-- скачивание файла. Плюс краевые случаи: нет Content-Type, BOM,
-- редирект 302, 401/500, пустое и битое тело, facet-линк, относительные
-- ссылки, indirectAcquisition в обоих форматах, обложки images (RWPM).
--
-- Транспорт — curl БЕЗ follow-redirect: редиректы ведёт сам OPDSClient,
-- как на устройстве (host.http_request идёт с FOLLOWLOCATION=0).
-- Нужны: python3 (сервер) и curl.
--
-- Запуск: luajit tests/opds_e2e_test.lua   (или lua 5.1)
-- Порт:   OPDS_TEST_PORT=8899 (по умолчанию)

local script_path = (arg and arg[0]) or "tests/opds_e2e_test.lua"
local ROOT = script_path:match("^(.*)/tests/")
if not ROOT then
    ROOT = script_path:match("^(.*)[/\\]tests[/\\]") or "."
    if ROOT == "" then ROOT = "." end
end

package.path = ROOT .. "/lua/framework/?.lua;"
    .. ROOT .. "/lua/modules/opds/?.lua;" .. package.path

local PORT = tonumber(os.getenv("OPDS_TEST_PORT") or "8899")
local BASE = "http://127.0.0.1:" .. PORT
local SERVER_LOG = "/tmp/opds_e2e_server.log"
local SERVER_PID = "/tmp/opds_e2e_server.pid"

-- ---------------------------------------------------------- счёт

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then
        passed = passed + 1
        print("  ok  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name
            .. (extra and ("   [" .. tostring(extra) .. "]") or ""))
    end
end

-- ---------------------------------------------------------- сервер

local function server_up()
    local fh = io.popen("curl -s -m 2 '" .. BASE .. "/health' 2>/dev/null")
    local out = fh and fh:read("*a") or ""
    if fh then fh:close() end
    return out:find("opds-test-server", 1, true) ~= nil
end

if not server_up() then
    os.execute("python3 '" .. ROOT .. "/tests/opds_test_server.py' --port "
        .. PORT .. " > '" .. SERVER_LOG .. "' 2>&1 & echo $! > '"
        .. SERVER_PID .. "'")
    -- ждём готовности: curl сам долбится до успеха (--retry-connrefused)
    os.execute("curl -s -m 40 --retry 30 --retry-delay 1 "
        .. "--retry-connrefused '" .. BASE .. "/health' >/dev/null 2>&1")
    if not server_up() then
        print("FAIL  виртуальный OPDS-сервер не поднялся (лог: "
            .. SERVER_LOG .. ")")
        os.exit(1)
    end
end

local function stop_server()
    local fh = io.open(SERVER_PID)
    if not fh then return end
    local pid = (fh:read("*l") or ""):match("^%s*(.-)%s*$")
    fh:close()
    if pid ~= "" then
        os.execute("kill " .. pid .. " 2>/dev/null")
        os.remove(SERVER_PID)
    end
end

-- ---------------------------------------------------------- транспорт

-- мини-ltn12 (как в shim/preload.lua): sink.table -> (sink, таблица)
package.preload["ltn12"] = function()
    local ltn12 = { sink = {}, source = {} }
    function ltn12.sink.table(t)
        t = t or {}
        return function(chunk)
            if chunk ~= nil then t[#t + 1] = chunk end
        end, t
    end
    function ltn12.source.string(s)
        local done = false
        return function()
            if done then return nil end
            done = true
            return s
        end
    end
    return ltn12
end

local curl_seq = 0
local function run_curl(req)
    curl_seq = curl_seq + 1
    local base = "/tmp/opds_e2e_curl_" .. tostring(curl_seq)
    local cfg, body, hdr, w = base .. ".cfg", base .. ".body",
        base .. ".hdr", base .. ".w"
    local f = assert(io.open(cfg, "w"))
    f:write("silent\nmax-time = 60\nmax-redirs = 0\n")
    f:write('request = "', tostring(req.method or "GET"), '"\n')
    f:write('url = "', tostring(req.url), '"\n')
    for k, v in pairs(req.headers or {}) do
        f:write('header = "', k, ": ", tostring(v), '"\n')
    end
    f:write('output = "', body, '"\n')
    f:write('dump-header = "', hdr, '"\n')
    f:write('write-out = "%{http_code}"\n')
    f:close()
    os.execute("curl -K '" .. cfg .. "' > '" .. w .. "' 2>/dev/null")
    local wf = io.open(w)
    local status = tonumber(wf and wf:read("*l") or nil)
    if wf then wf:close() end
    os.remove(cfg)
    os.remove(w)
    if not status then
        os.remove(body)
        os.remove(hdr)
        return nil, nil, nil, body, hdr
    end
    return status, hdr, body
end

local function parse_headers(path)
    local headers = {}
    local fh = io.open(path)
    if not fh then return headers end
    for line in fh:lines() do
        local clean = (line:gsub("%s+$", ""))
        local name, value = clean:match("^([^:]+):%s*(.*)$")
        if name then
            name = name:lower()
            if headers[name] then
                headers[name] = headers[name] .. ", " .. value
            else
                headers[name] = value
            end
        end
    end
    fh:close()
    os.remove(path)
    return headers
end

-- Транспорт в контракте LuaSec: 1, status, headers | nil, err
local transport = {}
function transport.request(req)
    local status, hdr_path, body_path = run_curl(req)
    if not status then
        if body_path then os.remove(body_path) end
        if hdr_path then os.remove(hdr_path) end
        return nil, "curl failed", nil
    end
    local headers = parse_headers(hdr_path)
    if req.sink then
        local fh = io.open(body_path, "rb")
        local chunk = fh and fh:read(65536)
        while chunk do
            req.sink(chunk)
            chunk = fh and fh:read(65536)
        end
        if fh then fh:close() end
    end
    os.remove(body_path)
    return 1, status, headers
end

-- ---------------------------------------------------------- клиент

local OPDSClient = require("OPDSClient")
local jsonparse = require("jsonparse")
local client = OPDSClient:new({ https = transport, json = jsonparse })

local function titles(feed)
    local out = {}
    for i, entry in ipairs(feed.entries) do out[i] = entry.title end
    return table.concat(out, "|")
end

-- ========================================================== OPDS 1 (Atom)

print("== OPDS 1.2 (Atom): корень, разделы, поиск ==")
local root, rerr = client:load(BASE .. "/opds1/root.xml")
check("opds1: корень открылся", root ~= nil, tostring(rerr))
check("opds1: заголовок каталога",
    root and root.title == "Тестовый каталог OPDS 1 (Atom)",
    root and root.title)
check("opds1: два раздела",
    root and #root.entries == 2
        and root.entries[1].title == "Новинки"
        and root.entries[1].url == BASE .. "/opds1/new.xml"
        and root.entries[2].url == BASE .. "/opds1/all.xml",
    root and titles(root))
check("opds1: поиск — прямой шаблон",
    root and root.search_url == BASE .. "/opds1/search.atom?q={searchTerms}",
    root and tostring(root.search_url))
check("opds1: поиск — описатель OpenSearch",
    root and root.search_descriptor_url == BASE .. "/opensearch.xml",
    root and tostring(root.search_descriptor_url))
check("opds1: rel=start",
    root and root.start_url == BASE .. "/opds1/root.xml",
    root and tostring(root.start_url))

print("== OPDS 1.2 (Atom): acquisition-фид, форматы, обложки ==")
local newf, nerr = root and client:load(root.entries[1].url) or nil
check("opds1: раздел «Новинки» открылся", newf ~= nil, tostring(nerr))
check("opds1: 4 записи", newf and #newf.entries == 4, newf and #newf.entries)
local e1 = newf and newf.entries[1]
check("opds1: facet-линк не стал ни навигацией, ни файлом",
    e1 and e1.url == nil and #e1.acquisitions == 3,
    e1 and (tostring(e1.url) .. "/" .. tostring(#e1.acquisitions)))
check("opds1: обложки entry1 — cover и thumbnail по rel",
    e1 and e1.image == BASE .. "/covers/1.png"
        and e1.thumbnail == BASE .. "/covers/1_thumb.png",
    e1 and tostring(e1.image))
check("opds1: аннотация — HTML снят, переносы сохранены",
    e1 and e1.summary
        and e1.summary:find("1812 года.\nКлассика.", 1, true) ~= nil
        and not e1.summary:find("<", 1, true),
    e1 and tostring(e1.summary))
local sorted1 = e1 and OPDSClient.sort_acquisitions(e1.acquisitions) or {}
check("opds1: лучший формат entry1 — EPUB",
    #sorted1 == 3 and sorted1[1].label == "EPUB"
        and sorted1[1].href == BASE .. "/books/1.epub",
    table.concat((function()
        local t = {}
        for i, a in ipairs(sorted1) do t[i] = a.label end
        return t
    end)(), ","))
local e2 = newf and newf.entries[2]
check("opds1: сущность &#171; → « в аннотации",
    e2 and e2.summary and e2.summary:find("«Классика»", 1, true) ~= nil,
    e2 and tostring(e2.summary))
local e3 = newf and newf.entries[3]
check("opds1: indirectAcquisition (borrow) — EPUB из дочернего узла",
    e3 and #e3.acquisitions == 1
        and e3.acquisitions[1].label == "EPUB"
        and e3.acquisitions[1].ext == "epub"
        and e3.acquisitions[1].href == BASE .. "/books/3.epub",
    e3 and tostring(e3.acquisitions[1] and e3.acquisitions[1].label))
check("opds1: единственная обложка работает в обоих видах (cover)",
    e3 and e3.image == BASE .. "/covers/3.png"
        and e3.thumbnail == BASE .. "/covers/3.png",
    e3 and tostring(e3.image))
local e4 = newf and newf.entries[4]
check("opds1: pdf без rel распознан как второй формат",
    e4 and #e4.acquisitions == 2
        and e4.acquisitions[1].label == "EPUB"
        and e4.acquisitions[2].label == "PDF",
    e4 and tostring(#e4.acquisitions))
check("opds1: единственная обложка работает в обоих видах (thumbnail)",
    e4 and e4.image == BASE .. "/covers/4_thumb.png"
        and e4.thumbnail == BASE .. "/covers/4_thumb.png",
    e4 and tostring(e4.image))
check("opds1: up-ссылка раздела",
    newf and newf.up_url == BASE .. "/opds1/root.xml"
        and newf.up_title == "Тестовый каталог OPDS 1 (Atom)",
    newf and tostring(newf.up_url))

print("== OPDS 1.2 (Atom): пагинация и поиск ==")
local all, aerr = client:load(BASE .. "/opds1/all.xml")
check("opds1: страница 1 — две книги и rel=next",
    all and #all.entries == 2 and all.entries[1].title == "Тихий Дон"
        and all.next_url == BASE .. "/opds1/all-2.xml",
    all and tostring(all.next_url))
check("opds1: first/last на странице 1",
    all and all.first_url == BASE .. "/opds1/all.xml"
        and all.last_url == BASE .. "/opds1/all-2.xml",
    all and tostring(all.last_url))
local page2, p2err = all and client:load(all.next_url) or nil
check("opds1: страница 2 — rel=previous назад и две книги",
    page2 and #page2.entries == 2 and page2.entries[1].title == "Отцы и дети"
        and page2.previous_url == BASE .. "/opds1/all.xml",
    page2 and tostring(page2.previous_url))

local search1, serr = root and OPDSClient.build_search_url(root.search_url,
    "Каренина") and client:load(
    OPDSClient.build_search_url(root.search_url, "Каренина")) or nil
check("opds1: поиск по названию — одна книга",
    search1 and search1.title == "Поиск: Каренина"
        and #search1.entries == 1
        and search1.entries[1].title == "Анна Каренина"
        and search1.entries[1].author == "Лев Толстой",
    search1 and titles(search1))
local search1b = root and client:load(
    OPDSClient.build_search_url(root.search_url, "Гоголь")) or nil
check("opds1: поиск по автору",
    search1b and #search1b.entries == 1
        and search1b.entries[1].title == "Мёртвые души",
    search1b and titles(search1b))

print("== OPDS 1.2 (Atom): поиск через OpenSearch Description ==")
local root2, r2err = client:load(BASE .. "/opds1/root2.xml")
check("opds1: описатель → шаблон поиска без прямого линка",
    root2 and root2.search_descriptor_url == BASE .. "/opensearch.xml"
        and root2.search_url == BASE .. "/opds1/search.atom?q={searchTerms}",
    root2 and tostring(root2.search_url))
local search2 = root2 and client:load(
    OPDSClient.build_search_url(root2.search_url, "Пушкин")) or nil
check("opds1: поиск по шаблону из описателя",
    search2 and #search2.entries == 1
        and search2.entries[1].title == "Евгений Онегин",
    search2 and titles(search2))

-- ========================================================== скачивание

print("== скачивание файла книги ==")
local dl = e1 and client:fetch(BASE .. "/books/1.epub") or nil
check("скачивание: файл книги пришёл целиком",
    dl and dl.ok and dl.body:find("FAKEBOOK id=1", 1, true) == 1
        and #dl.body > 2000,
    dl and tostring(#dl.body or 0))
check("скачивание: Content-Type файла",
    dl and dl.ok and dl.headers["content-type"] == "application/epub+zip",
    dl and tostring(dl.headers and dl.headers["content-type"]))

-- ========================================================== OPDS 2 (JSON)

print("== OPDS 2.0/2.1 (JSON): корень, группы, обложки images ==")
local root3, r3err = client:load(BASE .. "/opds2/root.json")
check("opds2: корень открылся", root3 ~= nil, tostring(r3err))
check("opds2: заголовок каталога",
    root3 and root3.title == "Тестовый каталог OPDS 2 (JSON)",
    root3 and root3.title)
check("opds2: навигация + группы = 5 записей в порядке следования",
    root3 and titles(root3)
        == "Новинки|Все книги|Лев Толстой|Война и мир|Преступление и наказание",
    root3 and titles(root3))
check("opds2: группы — навигация разделом",
    root3 and root3.entries[3].url == BASE .. "/opds2/byauthor.json",
    root3 and tostring(root3.entries[3] and root3.entries[3].url))
local g1 = root3 and root3.entries[4]
check("opds2: обложки из images (RWPM §2.3): cover — первая",
    g1 and g1.image == BASE .. "/covers/1.png", g1 and tostring(g1.image))
check("opds2: обложки из images: thumbnail — самый мелкий",
    g1 and g1.thumbnail == BASE .. "/covers/1_thumb.png",
    g1 and tostring(g1.thumbnail))
check("opds2: автор публикации — metadata.author.name",
    g1 and g1.author == "Лев Толстой" and g1.publication,
    g1 and tostring(g1.author))
local g2 = root3 and root3.entries[5]
check("opds2: обложки по rel-ссылкам (равноправный с images способ)",
    g2 and g2.image == BASE .. "/covers/2.png"
        and g2.thumbnail == BASE .. "/covers/2_thumb.png",
    g2 and tostring(g2.image))
check("opds2: поиск — прямой шаблон",
    root3 and root3.search_url == BASE .. "/opds2/search.json?q={searchTerms}",
    root3 and tostring(root3.search_url))

print("== OPDS 2 (JSON): публикации, indirectAcquisition, манифесты ==")
local new2, n2err = client:load(BASE .. "/opds2/new.json")
check("opds2: 4 публикации", new2 and #new2.entries == 4,
    new2 and #new2.entries)
local p1 = new2 and new2.entries[1]
check("opds2: все форматы публикации отсортированы и в priorities",
    p1 and #p1.acquisitions == 3
        and OPDSClient.sort_acquisitions(p1.acquisitions)[1].label == "EPUB",
    p1 and tostring(#p1.acquisitions))
local p3 = new2 and new2.entries[3]
check("opds2: borrow — формат из properties.indirectAcquisition",
    p3 and #p3.acquisitions == 1
        and p3.acquisitions[1].label == "EPUB"
        and p3.acquisitions[1].href == BASE .. "/books/3.epub",
    p3 and tostring(p3.acquisitions[1] and p3.acquisitions[1].label))
check("opds2: манифест-ссылка (opds-publication+json) не файл книги",
    p3 and #p3.acquisitions == 1,
    p3 and tostring(#p3.acquisitions))
local p4 = new2 and new2.entries[4]
check("opds2: публикация без обложек — поля пустые",
    p4 and p4.image == nil and p4.thumbnail == nil,
    p4 and tostring(p4.image))
check("opds2: аннотация OPDS 2 — HTML снят",
    p4 and p4.summary and p4.summary:find("Роман в стихах", 1, true) ~= nil
        and not p4.summary:find("<", 1, true),
    p4 and tostring(p4.summary))

print("== OPDS 2 (JSON): пагинация и поиск ==")
local all2 = client:load(BASE .. "/opds2/books.json")
check("opds2: страница 1 — next на страницу 2",
    all2 and #all2.entries == 2 and all2.entries[1].title == "Тихий Дон"
        and all2.next_url == BASE .. "/opds2/books-2.json",
    all2 and tostring(all2.next_url))
local page22 = all2 and client:load(all2.next_url) or nil
check("opds2: страница 2 — previous назад",
    page22 and #page22.entries == 2 and page22.entries[1].title == "Отцы и дети"
        and page22.previous_url == BASE .. "/opds2/books.json",
    page22 and tostring(page22.previous_url))
local search3 = root3 and client:load(
    OPDSClient.build_search_url(root3.search_url, "Каренина")) or nil
check("opds2: поиск по названию",
    search3 and search3.title == "Поиск: Каренина"
        and #search3.entries == 1
        and search3.entries[1].title == "Анна Каренина",
    search3 and titles(search3))

print("== равенство содержимого OPDS 1 и OPDS 2 ==")
check("новинки: те же книги в том же порядке в обоих форматах",
    newf and new2 and titles(newf) == titles(new2),
    tostring(newf and titles(newf)) .. " vs "
        .. tostring(new2 and titles(new2)))

-- ========================================================== краевые случаи

print("== краевые случаи ==")
local e1f = client:load(BASE .. "/edge1/root.xml")
check("edge: Atom без Content-Type опознан по первому байту",
    e1f and e1f.title == "Edge: Atom без Content-Type"
        and e1f.entries[1].url == BASE .. "/edge1/sub.xml",
    e1f and tostring(e1f.title))
local e1s = e1f and client:load(e1f.entries[1].url) or nil
check("edge: ../ в acquisition-ссылке резолвится против фида",
    e1s and e1s.entries[1].acquisitions[1].href == BASE .. "/books/1.epub",
    e1s and tostring(e1s.entries[1].acquisitions[1].href))
local e2f = client:load(BASE .. "/edge2/root.json")
check("edge: JSON при octet-stream опознан по первому байту",
    e2f and e2f.title == "Edge: JSON без Content-Type"
        and e2f.entries[1].url == BASE .. "/opds2/new.json",
    e2f and tostring(e2f.title))
local e3f = client:load(BASE .. "/edge3/root.json")
check("edge: BOM до JSON-тела срезан",
    e3f and e3f.title == "Edge: BOM", e3f and tostring(e3f.title))
local e4f = client:load(BASE .. "/edge4/root.xml")
check("edge: 302 ведёт сам клиент, ссылки — против финального URL",
    e4f and e4f.title == "Тестовый каталог OPDS 1 (Atom)"
        and e4f.entries[1].url == BASE .. "/opds1/new.xml",
    e4f and tostring(e4f and e4f.title))
local e5, e5err = client:load(BASE .. "/edge5/root.xml")
check("edge: 401 — понятное сообщение про логин",
    e5 == nil and e5err and e5err:find("логин", 1, true) ~= nil,
    tostring(e5err))
local e6, e6err = client:load(BASE .. "/edge6/root.xml")
check("edge: 500 — ошибка наверх, не молчание",
    e6 == nil and e6err and e6err:find("500", 1, true) ~= nil,
    tostring(e6err))
local e7, e7err = client:load(BASE .. "/edge7/root.xml")
check("edge: пустое тело — «пустой ответ каталога»",
    e7 == nil and e7err == "пустой ответ каталога", tostring(e7err))
local e9, e9err = client:load(BASE .. "/edge9/root.xml")
check("edge: битый XML — отказ с причиной",
    e9 == nil and type(e9err) == "string" and e9err ~= ""
        and e9err ~= "пустой ответ каталога",
    tostring(e9err))

-- ---------------------------------------------------------- итог

stop_server()

print(string.format("\nИтого: %d ok, %d fail", passed, failed))
if failed > 0 then os.exit(1) end
