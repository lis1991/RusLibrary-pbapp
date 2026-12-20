--[[
at_covers_e2e.lua — E2E-проверка AT-цепочки обложек вида-карточек
(регрессия «картинки пропали у модуля AT», декабрь 2026).

На устройстве (журнал 0008-сборки, 18:42) страница из 4 карточек
докачивала только 2–3 обложки: у старых записей кеша библиотеки не было
cover_url, и карточки честно рисовали заглушку. Смоук это не ловил: он
проверял присвоение card.image_data, но не вызов host.draw_image_data.

Проверяет на ПК (LuaJIT) ВЕСЬ путь до пикселей:
  library_cache (works с coverUrl и без) → buildLibraryBookCard
  (cover_id/cover_url/cover_path) → openLibraryList
  (card_page_fetch = ATCovers.fetch_card) → koshim Menu: пул страницы →
  сетевые байты (перехваченный Client:downloadImage отдаёт НАСТОЯЩИЙ
  jpeg обложки из tests/fixtures/at_cover_real.jpeg, 27 706 байт — та
  самая обложка из журнала устройства) И локальный cover.img скачанной
  книги → card.image_data → host.draw_image_data (мок-хост с журналом).

Запуск: python3 scripts/run_smoke_repo.py tests/at_covers_e2e.lua
]]

local script_dir = arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
local root = script_dir .. "/.."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/framework/?.lua;"
    .. root .. "/lua/framework/shim/?.lua;" .. root .. "/lua/framework/koshim/?.lua;"
    .. root .. "/lua/modules/author_today/?.lua;"
    .. root .. "/lua/modules/yandex_books/?.lua;" .. package.path

local TMP = (os.getenv("TMPDIR") or "/tmp") .. "/at_e2e_" .. tostring(os.time())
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

------------------------------------------------------------------
-- Мок C-хоста (по мотивам tests/smoke_test.lua + draw_image_data)
------------------------------------------------------------------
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

local requests_seen = {}
-- журналы — объявлены ДО мок-хоста (замыкания ссылаются на локаль чанка)
local image_log = {}
local text_log = {}
local mock_host = {
    http_request = function(url, method)
        requests_seen[#requests_seen + 1] = { url = url, method = method }
        print("  [mock] НЕТ МАРШРУТА: " .. url)
        return nil, "mock: нет маршрута"
    end,
    net_connect = function() return 0 end,
    net_disconnect = function() return 0 end,
    net_status = function() return 0 end,
    sleep = function() end,
    time = function() return os.time() end,
    set_timer = function() return true end,
    quit = function() end,
    data_dir = function() return TMP end,
    exec_dir = function() return root end,
    log = function(...) print("  [host.log]", ...) end,
    screen_width = function() return 600 end,
    screen_height = function() return 800 end,
    clear_screen = function() end,
    fill_area = function() end,
    invert_area = function() end,
    set_font = function() end,
    set_font_file = function() return true end,
    font_height = function() return 24 end,
    -- тулбар/карточки: координаты текста (проверки п.1-6, 9-11 ТЗ)
    draw_text = function(x, y, w, h, text)
        text_log[#text_log + 1] = { x = x, y = y, w = w, h = h,
            text = tostring(text) }
    end,
    text_height = function() return 24 end,
    update = function() end,
    update_done = function() end,
    hourglass = function() end,
    -- ГЛАВНОЕ отличие от смоук-хоста: draw_image_data существует (как в
    -- C-хосте 0009+) и ПИШЕТ ЖУРНАЛ — проверяем доведение байт до пикселей
    draw_image_data = function(data, x, y, w, h, gen)
        image_log[#image_log + 1] =
            { len = data and #data or 0, w = w, h = h, gen = gen }
        return true
    end,
    fs_list = function(dir) return shell_lines("ls -1A '" .. dir .. "'") end,
    fs_mode = function(p)
        local t = shell_lines(
            "if [ -d '" .. p .. "' ]; then echo directory; elseif [ -f '" .. p .. "' ]; then echo file; fi")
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
    fs_mkdir = function(p) os.execute("mkdir -p '" .. p .. "' 2>/dev/null") end,
    fs_rmdir = function(p) os.execute("rmdir '" .. p .. "' 2>/dev/null") end,
    fs_remove = function(p) os.remove(p) end,
    open_experiment = function() return nil end,
    set_task_parameters = function() end,
}
package.loaded["host"] = mock_host

local preload = require("shim.preload")
preload.install()
-- koshim: маппинг KOReader-имён (ui/widget/..., ui/uimanager, gettext…)
-- на koshim-модули — как это делает app.lua перед загрузкой pluginов
require("koshim.init").install()
require("ui").init({}) -- метрики экрана/шрифта (ui.MARGIN и пр.), как app.lua

------------------------------------------------------------------
-- Фикстуры: библиотека — книга С адресом (формат API) и БЕЗ
------------------------------------------------------------------
local Storage = require("AuthorTodayStorage")
local COVER_URL =
    "https://cm.author.today/content/2026/10/21/3a2b8b70e26d4446b1e7568c50864742.jpg?width=265&height=400&rmode=max"

Storage:write("library_view", { view = "cards" })
Storage:write("library_cache", { works = {
    { id = 501, title = "Онгоинг", authorFIO = "Автор Один",
      inLibraryState = "Reading", isFinished = false,
      coverUrl = COVER_URL, lastUpdateTime = "2026-12-10T10:00:00Z" },
    { id = 502, title = "Без адреса", authorFIO = "Автор Два",
      inLibraryState = "Reading", isFinished = true },
}, cached_at = os.time() })

------------------------------------------------------------------
-- Перехват Client:downloadImage — настоящие байты обложки
------------------------------------------------------------------
local ATClient = require("AuthorTodayClient")
local jpeg_bytes = readFile(root .. "/tests/fixtures/at_cover_real.jpeg")
check("фикстура: настоящая обложка AT прочитана (27706 байт, jpeg)",
    jpeg_bytes and #jpeg_bytes == 27706
        and jpeg_bytes:byte(1) == 0xFF and jpeg_bytes:byte(2) == 0xD8,
    jpeg_bytes and #jpeg_bytes or "nil")

local downloads_seen = {}
ATClient.downloadImage = function(self, url)
    downloads_seen[#downloads_seen + 1] = url
    return { ok = true, data = jpeg_bytes, mime = "image/jpeg", converted = false }
end

------------------------------------------------------------------
-- E2E: openLibraryList → пул меню → байты у карточек → draw_image_data
------------------------------------------------------------------
local AuthorToday = require("author_today")
local plugin = AuthorToday:new()

plugin:openLibraryList() -- UIManager:show уже отрисовывает первый экран
local menu = plugin._menu_widget
check("e2e: список открыт, виджет koshim Menu на месте",
    menu ~= nil and menu.item_table ~= nil, tostring(menu))
check("e2e: карточкам прокинут card_page_fetch (ATCovers.fetch_card)",
    type(menu.card_page_fetch) == "function")

local downloads_after_show = #downloads_seen
check("e2e: докачка на показе — ровно карточки страницы С адресом (1 из 2)",
    downloads_after_show == 1 and downloads_seen[1] == COVER_URL,
    tostring(downloads_seen[1]))
check("e2e: пул помнит байты под cover_id «501»",
    menu._cover_pool["501"] == jpeg_bytes)
check("e2e: неудача без адреса/файла запомнена как false (не долбим сеть)",
    menu._cover_pool["502"] == false)

local with_bytes = 0
for _, b in ipairs(menu._blocks) do
    if b.item.card and b.item.card.image_data == jpeg_bytes then
        with_bytes = with_bytes + 1
    end
end
check("e2e: card.image_data доезжает до блока отрисовки", with_bytes == 1)
check("e2e: draw_image_data ВЫЗВАН с этими байтами (пиксели!)",
    #image_log >= 1 and image_log[#image_log].len == 27706
        and image_log[#image_log].w > 0 and image_log[#image_log].h > 0,
    tostring(image_log[#image_log]))

menu:paint() -- перерисовка той же страницы: сеть не дёргается (пул)
check("e2e: повторная отрисовка страницы сеть не дёргает",
    #downloads_seen == downloads_after_show)

-- Тулбар (п.1-6 ТЗ 2026-12-20): в списке AT — «← Выход» (лев. треть) +
-- «Сортировка» (центр) + «Вид: …» (прав. треть, БЕЗ пояснений); зоны
-- начинаются от y=0 (шапка и верхний статус продолжают кнопки);
-- строк-дубликатов «← Назад»/«Закрыть»/«На главную» в списке больше нет
check("тулбар: выход/сортировка/вид одной полосой, зоны от y=0",
    type(menu._toggle_zones) == "table" and #menu._toggle_zones == 3
        and menu._toggle_zones[1].id == 4
        and menu._toggle_zones[2].id == 6
        and menu._toggle_zones[3].id == 5
        and menu._toggle_zones[1].y0 == 0)
local dup_rows_e2e = false
for _, it in ipairs(menu.item_table) do
    local t = tostring(it.text or "")
    if t:find("← Назад", 1, true) or t:find("Закрыть Author.Today", 1, true)
        or t:find("На главную", 1, true) then
        dup_rows_e2e = true
    end
end
check("тулбар: «← Назад»/«Закрыть»/«На главную» в списке нет",
    dup_rows_e2e == false)
local seen_exit_e2e, seen_sort_e2e, seen_view_e2e = false, false, false
for _, r in ipairs(text_log) do
    if r.text == "← Выход" then seen_exit_e2e = true
    elseif r.text == "Сортировка" then seen_sort_e2e = true
    -- фикстура включает вид «cards»; главное — короткая подпись без пояснений
    elseif r.text == "Вид: обложки" or r.text == "Вид: список" then
        seen_view_e2e = true
    end
end
local long_view_e2e = false
for _, r in ipairs(text_log) do
    if tostring(r.text):find("Нажмите", 1, true) then long_view_e2e = true end
end
check("тулбар: кнопки нарисованы, подпись вида без пояснений",
    seen_exit_e2e and seen_sort_e2e and seen_view_e2e and not long_view_e2e)

-- локальный запасной источник: книга без адреса, но СКАЧАННАЯ —
-- cover.img уже лежит в кеше работы (регрессия 2026-12-19).
-- Новый экземпляр = повторный вход в список: у него СВОЙ пул (пул
-- прошлого показа запомнил неудачу как false — до смены страницы)
local jpeg_local = "\255\216\255\224\0\16JFIF\0\1\1\1\0\96\0\0\0\0"
Storage:saveWork({ id = 502, title = "Без адреса", author = "Автор Два",
    path = TMP .. "/502.fb2", chapters = { { id = 1 } } })
Storage:ensureDir(Storage:getWorkCacheDir("502"))
Storage:writeFile(Storage:getWorkCacheDir("502") .. "/cover.img", jpeg_local)

local plugin3 = AuthorToday:new()
local downloads_before_local = #downloads_seen
plugin3:openLibraryList()
local menu3 = plugin3._menu_widget
local local_bytes_on_card = false
for _, b in ipairs(menu3._blocks) do
    local c = b.item.card
    if c and tostring(b.item.text) == "Без адреса" then
        check("e2e: карточке скачанной книги прокинут cover_path",
            c.cover_path ~= nil and c.cover_url == nil, tostring(c.cover_path))
        local_bytes_on_card = (c.image_data == jpeg_local)
    end
end
check("e2e: локальный cover.img докачан в пул и на карточке",
    menu3._cover_pool["502"] == jpeg_local and local_bytes_on_card)
check("e2e: локальная книга нарисовалась БЕЗ сети",
    #downloads_seen == downloads_before_local + 1
        and downloads_seen[#downloads_seen] == COVER_URL -- перекачка 501
        and image_log[#image_log].len == #jpeg_local,    -- 502 — локально
    tostring(image_log[#image_log]) .. " downloads: "
        .. tostring(#downloads_seen))

-- удачная сетевая докачка для скачанной книги БЕЗ cover.img: байты
-- рисуются И сохраняются в cover.img (следующая сессия — без сети,
-- как в первой итерации обложек)
Storage:saveWork({ id = 503, title = "Из сети", author = "Автор Три",
    path = TMP .. "/503.fb2", chapters = { { id = 1 } } })
Storage:write("library_cache", { works = {
    { id = 503, title = "Из сети", authorFIO = "Автор Три",
      inLibraryState = "Reading", isFinished = true, coverUrl = COVER_URL },
}, cached_at = os.time() })
local plugin4 = AuthorToday:new()
local downloads_before_503 = #downloads_seen
plugin4:openLibraryList()
local menu4 = plugin4._menu_widget
check("e2e: сетевая обложка скачанной книги дошла до карточки",
    menu4._cover_pool["503"] == jpeg_bytes
        and image_log[#image_log].len == 27706)
check("e2e: байты сохранены в cover.img для следующей сессии",
    Storage:readFile(Storage:getWorkCacheDir("503") .. "/cover.img")
        == jpeg_bytes)
check("e2e: сохранение не дёргает лишнюю сеть",
    #downloads_seen == downloads_before_503 + 1)
Storage:removeWork(503)

print("")
if failed == 0 then
    print("AT E2E: все проверки пройдены")
else
    print("AT E2E: ПРОВАЛОВ: " .. tostring(failed))
    os.exit(1)
end
