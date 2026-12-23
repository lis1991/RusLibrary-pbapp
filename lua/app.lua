--[[
app.lua — точка входа Rus.Library: ЗАГРУЗЧИК МОДУЛЕЙ.

  host (inkview + LuaJIT, C) → settings.lua (реестр модулей)
  → framework (shim: сеть/файлы/KOReader-утилиты; koshim: UI-слой KOReader)
  → modules/<имя>/main.lua — стартовый файл КАЖДОГО модуля из реестра
  → корневое меню Rus.Library: строка на модуль + «Выход».

Модули (Author.Today, Яндекс Книги) — равноправные: каждый лежит в своей
папке, подключается одной строкой в settings.lua и возвращает дескриптор
{ name, title, init?, show }. Правка app.lua при добавлении модуля не
нужна. Взаимные мосты модулей (пункт «Яндекс Книги» внутри меню AT)
убраны: модуль открывается из корневого меню Rus.Library.

Здесь осталось только платформенное: чтение settings.lua и поиск main.lua
модулей, стартовые init-хуки (каждый — под pcall: один сломанный модуль
не роняет приложение), корневое меню, разбор событий inkview, полоса
прогресса HTTP (0006). ЕДИНОЕ ПРАВИЛО ЗАКРЫТИЯ: в любом модуле крестик
шапки, строка «Закрыть <модуль>» и BACK возвращают в корневое меню
(UIManager.paint_home — см. ниже); из корневого меню крестик, BACK и
«Выход» закрывают приложение, HOME — из любого места.
]]
local host = require("host")

--[[ Базовый каталог приложения: C-хост ставит package.path =
"<exec_dir>/lua/?.lua;<exec_dir>/?.lua;<старый>". Ищем первый каталог,
где лежит settings.lua, — тот же порядок разрешения имён, что у require.
settings.lua именно в папке приложения (рядом с app.lua). ]]
local base_dir = nil
for entry in package.path:gmatch("[^;]+") do
    local dir = entry:match("^(.*)%?%.lua$") or entry:match("^(.*)/%?$")
    if dir then
        dir = dir:gsub("/+$", "") -- «…/lua/?.lua» -> «…/lua/» — срезаем слеш
        if dir == "" then dir = "." end -- путь вида «?.lua» — текущий каталог
        local f = io.open(dir .. "/settings.lua", "r")
        if f then f:close() base_dir = dir break end
    end
end
if not base_dir then
    error("app.lua: settings.lua не найден ни в одном каталоге package.path")
end

-- Реестр модулей (см. settings.lua): пути framework и модулей — в
-- package.path ДО остальных require: внутри модулей работают обычные
-- require("ИмяФайла") и require("koshim.menu").
local settings = dofile(base_dir .. "/settings.lua")
local path_parts = {}
if settings.framework and settings.framework.path then
    path_parts[#path_parts + 1] = base_dir .. "/" .. settings.framework.path .. "/?.lua"
end
for _, mod in ipairs(settings.modules or {}) do
    path_parts[#path_parts + 1] = base_dir .. "/" .. mod.path .. "/?.lua"
end
package.path = table.concat(path_parts, ";") .. ";" .. package.path

-- Инфраструктура (framework): порядок как раньше — shim первым делом,
-- затем koshim (он маппит KOReader-имена для плагинных копий).
local shims = require("shim.preload")
shims.install()

require("koshim.init").install()

local ui = require("ui")
local Refresh = require("koshim.refresh") -- e-ink: полный обнов каждый 20-й экран
local UIM = require("koshim.uimanager")
local Menu = require("koshim.menu")
local CenterContainer = require("koshim.container").centercontainer
local Screen = require("device").screen
local InfoMessage = require("koshim.infomessage")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")

-- Саморегистрация на рабочем столе (view.json: имя «Rus.Library», иконка,
-- ярлык в первой группе). Тихая и идемпотентная: при верной записи файл
-- не переписывается; о первой регистрации — одно сообщение на экране.
-- Под pcall: проблемы с конфигом десктопа не роняют приложение.
local function register_desktop_entry()
    local ok, desktopreg = pcall(require, "desktopreg")
    if not ok or type(desktopreg) ~= "table" then
        host.log("Rus.Library: desktopreg недоступен:", tostring(desktopreg))
        return
    end
    local ok_run, result = pcall(desktopreg.ensure_registered)
    if not ok_run then
        host.log("Rus.Library: регистрация в view.json упала:", tostring(result))
        return
    end
    result = type(result) == "table" and result or {}
    host.log("Rus.Library: view.json:", tostring(result.status))
    if result.status == "registered" or result.status == "absent" then
        UIM:show(InfoMessage:new{
            text = "Приложение прописано на рабочем столе («Rus.Library»).\n"
                .. "Имя и иконка появятся после перезапуска устройства.",
            timeout = 8 })
    elseif result.status == "error" and result.message then
        host.log("Rus.Library: view.json:", tostring(result.message))
    end
end

-- ------------------------------------------------------------------
-- Загрузка модулей: settings.lua -> <путь>/main.lua -> дескриптор
-- ------------------------------------------------------------------

--[[ Поиск стартового файла: в каждой папке модуля автоматически ищется
main.lua (имя можно переопределить полем main записи settings.lua).
Возвращает дескриптор { name, title, init?, show } или nil + причина. ]]
local function load_module(reg)
    local start_file = reg.main or "main"
    local ok, entry = pcall(require, reg.path .. "." .. start_file)
    if not ok then
        return nil, "ошибка загрузки: " .. tostring(entry)
    end
    if type(entry) ~= "table" or type(entry.show) ~= "function" then
        return nil, "main.lua не вернул дескриптор с show()"
    end
    if entry.name and entry.name ~= reg.name then
        host.log("Rus.Library: имя в main.lua («" .. tostring(entry.name)
            .. "») не совпадает с settings.lua («" .. tostring(reg.name)
            .. "») — берётся имя из settings.lua")
    end
    entry.name = reg.name
    entry.title = entry.title or reg.title or reg.name
    entry._path = reg.path
    return entry
end

local modules = {}
for _, reg in ipairs(settings.modules or {}) do
    local entry, err = load_module(reg)
    if not entry then
        host.log("Rus.Library: модуль «" .. tostring(reg.name) .. "» пропущен — "
            .. tostring(err))
    else
        modules[#modules + 1] = entry
    end
end

-- Стартовые init-хуки — под pcall: один сломанный модуль не роняет
-- приложение (в меню он останется; ошибка покажется при открытии).
for _, mod in ipairs(modules) do
    if type(mod.init) == "function" then
        local ok, err = pcall(mod.init)
        if not ok then
            mod._init_error = tostring(err)
            host.log("Rus.Library: init «" .. tostring(mod.name) .. "» упал:",
                tostring(err))
        end
    end
end

-- ------------------------------------------------------------------
-- Корневое меню Rus.Library
-- ------------------------------------------------------------------

--[[ Выход из приложения — ОДНА точка: сюда сходятся «Выход» и закрытие
корневого меню (крестик шапки, BACK). Guard от повторного host.quit:
BACK в корневом меню доходит сюда дважды — из close_callback меню и из
handle_key, который после закрытия видит пустой стек. ]]
local quitting = false
local function quit_app()
    if quitting then return end
    quitting = true
    host.quit()
end

--[[ Пункт модуля: show() под pcall — ошибка модуля не уносит приложение
(контракт onMenuSelect: callback выполняется, затем экран закрывается —
поверх остаётся сообщение об ошибке). ]]
local function module_item(mod)
    return {
        text = mod.title,
        callback = function()
            local ok, err = pcall(mod.show)
            if not ok then
                UIM:show(InfoMessage:new{
                    text = tostring(mod.title) .. ": ошибка открытия\n"
                        .. tostring(err), timeout = 10 })
            end
        end,
    }
end

local function show_root_menu()
    local items = {}
    for _, mod in ipairs(modules) do
        items[#items + 1] = module_item(mod)
    end
    if #items == 0 then
        items[#items + 1] = { text = "Модули не найдены (см. settings.lua)",
            callback = function() end }
    end
    -- Единое окно cookies (общее для всех сервисов): импорт выгрузки из
    -- браузера -> шифрованное хранилище -> исходный файл удаляется
    local ok_ci, CookieImport = pcall(require, "cookieimport")
    if ok_ci then
        items[#items + 1] = {
            text = "Cookies — вход по сайтам…",
            callback = function()
                local ok, err = pcall(CookieImport.show, {})
                if not ok then
                    UIM:show(InfoMessage:new{
                        text = "Cookies: ошибка открытия\n" .. tostring(err),
                        timeout = 10 })
                end
            end,
        }
    end
    items[#items + 1] = {
        text = "Выход",
        callback = function() quit_app() end,
    }
    local list = Menu:new{
        title = (settings.app and settings.app.name or "Rus.Library")
            .. (settings.app and settings.app.version
                and (" " .. settings.app.version) or ""),
        item_table = items,
        is_enable_shortcut = false,
        is_borderless = true,
        is_popout = false,
    }
    local container = CenterContainer:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    -- Контракт Menu:onMenuSelect: после КАЖДОГО пункта без sub_item_table
    -- вызывается close_callback — в том числе после открытия модуля.
    -- Отделяем настоящее закрытие окна (крестик шапки, BACK): только оно
    -- завершает приложение; после выбора модуля корень просто снимается
    -- со стека, и пользователь работает внутри модуля (тот же приём
    -- _menu_item_busy, что и в меню модулей).
    local item_busy = false
    for _, item in ipairs(items) do
        local callback = item.callback
        item.callback = function()
            item_busy = true
            callback()
        end
    end
    list.close_callback = function()
        local busy = item_busy
        item_busy = false
        UIM:close(container)
        if not busy then quit_app() end
    end
    table.insert(container, list)
    UIM:show(container)
end

--[[ Унифицированное закрытие (framework-поведение UIManager.paint_home):
когда стек окон опустел — «Закрыть Author.Today», «Закрыть Яндекс Книги»,
крестик шапки или BACK внутри модуля — корневое меню рисуется заново.
Раньше после опустошения стека не перерисовывалось ничего: экран
оставался с картинкой закрытого меню, ввод не обрабатывался — «программа
виснет». Выход отсюда один: крестик/BACK/«Выход» корневого меню
(quit_app) или клавиша HOME из любого места. ]]
UIM.paint_home = function()
    if not quitting then show_root_menu() end
end

-- ------------------------------------------------------------------
-- Платформенное: события inkview, полоса прогресса HTTP
-- ------------------------------------------------------------------

-- Настройки шрифта: прежний файл <data_dir>/settings/author_today.lua —
-- чтобы заданный на устройстве шрифт сохранился после реорганизации.
local function font_opts()
    local st = LuaSettings:open(DataStorage.getSettingsDir() .. "/author_today.lua")
    return {
        font_name = st:readSetting("font_name"),
        font_size = st:readSetting("font_size"),
    }
end

-- Полоса прогресса HTTP (патч 0006) поверх koshim-экранов: долгая
-- синхронизация (~2 минуты на большую библиотеку) видна как движение
-- статуса, а не «зависание». Рисуем частичным обновлением. Хук вызывается
-- из shim (ssl.https), см. framework/shim/preload.lua.
local req_count = 0
function _G.at_http_progress(url)
    if UIM:empty() then return end
    req_count = req_count + 1
    local path = (tostring(url or ""):gsub("^https?://[^/]+/", ""))
    if #path > 48 then path = path:sub(1, 45) .. "…" end
    local fh = host.font_height()
    host.fill_area(0, 0, ui.W(), fh + 8, 0x333333)
    host.draw_text(8, 4, ui.W() - 16, fh,
        string.format("запрос %d: %s", req_count, path),
        ui.ALIGN_LEFT + ui.VALIGN_MIDDLE, 0xffffff)
    host.update("partial")
end

local function handle_tap(x, y)
    if not UIM:empty() then
        UIM:on_tap(x, y)
        UIM:flush() -- отложенный кадр close(): один в конце события
        return
    end
    -- стек пуст: закрытие корневого меню уже вызвало quit_app (см.
    -- close_callback) — рисовать нечего, приложение завершается
end

--[[ Тик таймера прошивки (host.set_timer -> timer_trampoline в main.c):
выполняет созревшие таймеры UIManager (закрытие InfoMessage по timeout)
и, если закрытие оставило экран «грязным», рисует подложку. Входное
событие отсутствует, поэтому flush нужен явно. ]]
local function handle_timer()
    UIM:tick()
    UIM:flush()
end

local KEY_BACK, KEY_HOME = 0x1b, 0x1a
local function handle_key(code)
    if not UIM:empty() then
        if code == KEY_HOME then
            UIM:close_all() -- HOME всегда закрывает приложение из любого места
            quit_app()
            return
        end
        UIM:on_key(code)
        UIM:flush()
        -- BACK в корневом меню опустошает стек (close_callback уже вызвал
        -- quit_app); BACK в модуле возвращает в корень через paint_home
        if UIM:empty() then quit_app() end
        return
    end
    if code == KEY_BACK or code == KEY_HOME then quit_app() end
end

-- Таблица модуля. ОБЯЗАТЕЛЬНО до первого «function app.*» (0011): без неё
-- индексация global 'app' роняла ЗАГРУЗКУ app.lua на устройстве
-- («attempt to index global 'app' (a nil value)»). C-хост делает
-- «app = require('app')» и ищет ГЛОБАЛЬНУЮ 'app' (см. host/main.c).
local app = {}

function app.on_timer()
    handle_timer()
end

function app.on_event(evtype, par1, par2)
    if evtype == 21 then          -- EVT_INIT
        host.log("app: init (Rus.Library), data dir:", host.data_dir())
        ui.init(font_opts())
        show_root_menu()
        -- ПОСЛЕ корневого меню: сообщение о первой регистрации рисуется
        -- поверх него (InfoMessage — транзитный, закроется сам)
        register_desktop_entry()
    elseif evtype == 23 then      -- EVT_SHOW
        -- старт приложения / возврат из сна, системной читалки или
        -- клавиатуры: экран мог быть искажён чужой отрисовкой —
        -- ближайший paint идёт с полным обновом e-ink
        Refresh.request_full()
        local top = UIM:top()
        if top and top.paint then
            top:paint()
        else
            -- стек пуст: меню закрыты, приложение завершено (handle_key
            -- уже вызвал host.quit) — рисовать больше нечего
            host.quit()
        end
    elseif evtype == 29 then      -- EVT_POINTERUP (par1=x, par2=y). 29 одинаков
                                  -- в нумерации новых (DOWN=30/UP=29) и старых
                                  -- (DOWN=28/UP=29) прошивок.
        handle_tap(par1, par2)
    elseif evtype == 25 then      -- EVT_KEYPRESS (par1 = IV_KEY_*)
        handle_key(par1)
    elseif evtype == 256 then     -- EVT_NET_CONNECTED: на 6.x модальный
                                  -- NetConnect «съедает» его внутри своего
                                  -- окна; сеть живёт в koshim.networkmgr по rc.
        host.log("app: net connected")
    elseif evtype == 257 then     -- EVT_NET_DISCONNECTED
        host.log("app: net disconnected")
    elseif evtype == 22 then      -- EVT_EXIT
        host.log("app: exit")
    end
end

return app
