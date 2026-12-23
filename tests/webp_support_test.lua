--[[ webp_support_test.lua — webp-поддержка Lua-слоя: гейт возможности
хоста, конвертация для FB2 и приём webp-обложек карточками.

Прошивка webp не декодирует, поэтому ВСЕ webp-ветки Lua обязаны
проверять host.webp_to_png: на новом бинаре (вендоренная libwebp,
host/webp_conv.c) webp проходит в карточки и конвертируется в PNG для
FB2; на старом бинаре (Lua обновлён без пересборки) — прежнее поведение
(заглушка/отказ). Здесь обе ветки проверяются на моках.

Реальный декод libwebp проверяется настольным прогоном C-части
(см. DEVELOPMENT.md, «WebP»); здесь только Lua-логика.

Запуск: python3 scripts/run_smoke_repo.py tests/webp_support_test.lua
]]

local script_dir = arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
local root = script_dir .. "/.."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/framework/?.lua;"
    .. root .. "/lua/framework/shim/?.lua;" .. root .. "/lua/framework/koshim/?.lua;"
    .. root .. "/lua/modules/author_today/?.lua;"
    .. root .. "/lua/modules/yandex_books/?.lua;" .. package.path

local TMP = (os.getenv("TMPDIR") or "/tmp") .. "/webp_test_" .. tostring(os.time())
os.execute("mkdir -p '" .. TMP .. "' 2>/dev/null")

local failed = 0
local function check(name, cond, extra)
    if cond then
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

local function writeFile(path, data)
    local f = io.open(path, "wb")
    f:write(data)
    f:close()
end

------------------------------------------------------------------
-- Мок host: с webp_to_png и без (ветка старого бинаря)
------------------------------------------------------------------
local function make_host(with_webp)
    local calls = { png = {}, log = {} }
    local h = {
        log = function(...) calls.log[#calls.log + 1] = ... end,
        data_dir = function() return TMP end,
    }
    if with_webp then
        h.webp_to_png = function(data, max_dim)
            calls.png[#calls.png + 1] = { len = #data, max_dim = max_dim }
            -- «декодированный PNG» мока: валидная подпись, отличная от webp
            return "\137PNG\r\n\26\nMOCKPNG:" .. #data
        end
    end
    return h, calls
end

------------------------------------------------------------------
-- Фикстуры: настоящий webp (lossless RGBA 40x30) + jpeg-заглушка
------------------------------------------------------------------
local webp = readFile(root .. "/tests/fixtures/tiny_real.webp")
check("фикстура webp читается", type(webp) == "string" and #webp > 12)
check("фикстура — RIFF....WEBP",
    webp and webp:sub(1, 4) == "RIFF" and webp:sub(9, 12) == "WEBP")

------------------------------------------------------------------
-- ATImageConv: сниффер и адаптация URL (чистые функции)
------------------------------------------------------------------
local ATImageConv = require("ATImageConv")
check("sniffMime(webp) = image/webp", ATImageConv.sniffMime(webp) == "image/webp")
check("isWebp(webp) = true", ATImageConv.isWebp(webp) == true)
local jpeg_head = "\255\216\255\224" .. string.rep("x", 16)
check("sniffMime(jpeg) = image/jpeg", ATImageConv.sniffMime(jpeg_head) == "image/jpeg")
check("adaptImageUrl: format=webp вырезается, для .webp пути добавится jpeg",
    ATImageConv.adaptImageUrl("https://a/i.webp?format=webp&w=1")
        == "https://a/i.webp?w=1&format=jpeg")
check("adaptImageUrl: .webp получает format=jpeg",
    ATImageConv.adaptImageUrl("https://a/i.webp") == "https://a/i.webp?format=jpeg")

------------------------------------------------------------------
-- ensureEmbeddable: ветка capability (host.webp_to_png есть)
------------------------------------------------------------------
local host_ok, calls_ok = make_host(true)
package.loaded["host"] = host_ok
local conv = ATImageConv.ensureEmbeddable(webp, "image/webp")
check("ensureEmbeddable: webp конвертирован", conv.converted == true)
check("ensureEmbeddable: mime стал image/png", conv.mime == "image/png")
check("ensureEmbeddable: данные — PNG-мок",
    conv.data and conv.data:sub(1, 8) == "\137PNG\r\n\26\n")
check("ensureEmbeddable: max_dim = PNG_MAX_DIM (800)",
    calls_ok.png[1] and calls_ok.png[1].max_dim == ATImageConv.PNG_MAX_DIM,
    tostring(calls_ok.png[1] and calls_ok.png[1].max_dim))
check("ensureEmbeddable: jpeg проходит без конвертации",
    ATImageConv.ensureEmbeddable(jpeg_head, "image/jpeg").converted == false)

------------------------------------------------------------------
-- ensureEmbeddable: ветка старого бинаря (host.webp_to_png нет)
------------------------------------------------------------------
local host_old, calls_old = make_host(false)
package.loaded["host"] = host_old
local conv2 = ATImageConv.ensureEmbeddable(webp, "image/webp")
check("ensureEmbeddable (старый бинарь): webp остаётся как есть",
    conv2.converted == false and conv2.data == webp and conv2.mime == "image/webp")
check("ensureEmbeddable (старый бинарь): webp_to_png не звался",
    #calls_old.png == 0)

------------------------------------------------------------------
-- ATCovers: модуль захватывает host при загрузке (как в приложении —
-- модуль один и тот же на всё время жизни процесса), поэтому «старый
-- бинарь» имитируем мутацией той же таблицы: webp_to_png = nil.
------------------------------------------------------------------
package.loaded["ATCovers"] = nil
package.loaded["host"] = host_ok -- ATCovers захватит этот host
local ATCovers = require("ATCovers")
local xml = '<?xml version="1.0"?><FictionBook><title-info><author>'
    .. "<first-name>А</first-name></author></title-info><body/></FictionBook>"

local injected = ATCovers.injectFb2Cover(xml, webp, "image/webp")
check("injectFb2Cover: webp встроен через конвертацию", injected ~= nil)
check("injectFb2Cover: content-type image/png",
    injected and injected:find('content-type="image/png"', 1, true) ~= nil)
check("injectFb2Cover: coverpage вставлен",
    injected and injected:find("<coverpage>", 1, true) ~= nil)

-- «старый бинарь»: та же таблица host без webp_to_png
local saved_webp = host_ok.webp_to_png
host_ok.webp_to_png = nil
check("injectFb2Cover: без webp-декодера — отказ (старое поведение)",
    ATCovers.injectFb2Cover(xml, webp, "image/webp") == nil)
check("injectFb2Cover: jpeg встраивается как раньше",
    ATCovers.injectFb2Cover(xml, jpeg_head, "image/jpeg") ~= nil)
host_ok.webp_to_png = saved_webp -- восстановили «новый бинарь»

------------------------------------------------------------------
-- ATCovers.fetch_card: локальный cover.img webp при capability
------------------------------------------------------------------
local Storage = require("AuthorTodayStorage")
local cover_path = TMP .. "/cover_webp.img"
writeFile(cover_path, webp)
local card = { cover_id = 7, cover_path = cover_path }
check("fetch_card: локальный webp отдаётся при capability",
    ATCovers.fetch_card(card) == webp)
host_ok.webp_to_png = nil -- снова «старый бинарь»
check("fetch_card: webp из cover.img без capability — nil (заглушка)",
    ATCovers.fetch_card(card) == nil)
check("fetch_card: jpeg из cover.img отдаётся без capability",
    (function()
        writeFile(cover_path, jpeg_head)
        return ATCovers.fetch_card(card) == jpeg_head
    end)())
host_ok.webp_to_png = saved_webp -- восстановили «новый бинарь»

------------------------------------------------------------------
-- yb_covers: глобальный host, клиент-мок, webp/не-webp
------------------------------------------------------------------
package.loaded["host"] = nil
host = host_ok -- luaL_register создаёт host глобалью — имитируем
local YBCovers = require("yb_covers")
local fake_client = { _fetchBody = function(_, req)
    return { ok = true }, webp
end }
check("yb_covers.fetch: webp проходит при capability",
    YBCovers.fetch(fake_client, "uuid-1", "https://av/x") == webp)
host = host_old
check("yb_covers.fetch: webp отбрасывается без capability",
    YBCovers.fetch(fake_client, "uuid-2", "https://av/x") == nil)
check("yb_covers.fetch: jpeg проходит всегда",
    (function()
        local jpeg_client = { _fetchBody = function()
            return { ok = true }, jpeg_head
        end }
        return YBCovers.fetch(jpeg_client, "uuid-3", "https://av/x") == jpeg_head
    end)())
check("yb_covers.fetch: сетевая неудача — nil",
    (function()
        local bad_client = { _fetchBody = function()
            return { ok = false }, nil
        end }
        return YBCovers.fetch(bad_client, "uuid-4", "https://av/x") == nil
    end)())

------------------------------------------------------------------
print("")
if failed > 0 then
    print("ПРОВАЛЕНО проверок: " .. failed)
    os.exit(1)
end
print("Все проверки webp-поддержки прошли")
