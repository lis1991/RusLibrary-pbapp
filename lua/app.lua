--[[
app.lua — точка входа. С патча 0007 приложение — ЗАГРУЗЧИК ПЛАГИНА:

  host (inkview + LuaJIT, C) → shim (сеть/файлы/KOReader-утилиты)
  → koshim (UI-слой KOReader: UIManager, Menu, InfoMessage, ConfirmBox,
    InputDialog, Trapper, NetworkMgr, Dispatcher, gettext, device)
  → main.lua из author_today.koplugin — КОПИЯ БЕЗ ИЗМЕНЕНИЙ.

Всё меню и все экраны плагина теперь живут в main.lua: правка кода в
KOReader-плагине автоматически попадает и сюда (это и есть цель враппера).
Здесь осталось только: прямой вход в меню плагина при старте (отдельного
«домашнего» экрана больше нет — по требованию пользователя приложение
сразу открывает меню Author.Today; BACK в корне меню закрывает
приложение), импорт cookies.txt при старте, разбор событий inkview в
koshim и полоса прогресса HTTP (0006) поверх экранов плагина. Экраны v1
(список/сообщение/подключение, fetch_library, download_book) удалены —
их заменило меню плагина.
]]
local host = require("host")
local ui = require("ui")
local Refresh = require("koshim.refresh") -- e-ink: полный обнов каждый 20-й экран

local shims = require("shim.preload")
shims.install()

require("koshim.init").install()

local UIM = require("koshim.uimanager")
local Client = require("AuthorTodayClient")
local Storage = require("AuthorTodayStorage")
local PBProgress = require("pb_progress")
local FB2Lib = require("HTML2FB2Lib")

-- main.lua плагина: та же строка-в-строку, что в KOReader-плагине
local AuthorToday = require("main")

--[[
Двусторонний мост прогресса чтения с системной базой PocketBook
(explorer-3.db, books_settings): после движка плагина (сервер ↔ sidecar,
в автономном приложении эта лег мертва) каждая книга проходит через
PBProgress.syncBook — читает позицию, которую написали системная читалка
и/или KOReader (pocketbooktools), отправляет её на сервер, и наоборот
записывает серверную позицию в базу. Правила арбитража — см. pb_progress.lua
и SYNC_SPEC.md. Обёртка на ЭКЗЕМПЛЯРЕ (не на классе): main.lua остаётся
байт-в-байт копией плагина.
]]
local function install_progress_bridge(plugin)
    local orig_sync = plugin.syncReadingStatus
    plugin.syncReadingStatus = function(self, work_id, details, path, current_state, prev_entry, lib_work)
        local result = orig_sync(self, work_id, details, path, current_state, prev_entry, lib_work)
        local ok, err = pcall(PBProgress.syncBook, {
            work_id = work_id,
            details = details,
            path = path,
            lib_work = lib_work,
        })
        if not ok then
            -- ошибки моста не роняют синхронизацию: книга уже скачана
            host.log("pb_progress: syncBook failed:", tostring(err))
        end
        return result
    end
end

--[[
Обложка для серверных FB2 (фикс «обложки нет у всех книг»). Сервер
/v1/work/{id}/download отдаёт файл БЕЗ coverpage и без binary обложки —
а ветка сборки из глав (main.lua) обложку кладёт только для книг,
скачанных через расшифровку глав. Поэтому большинство книг (всё, что
скачано с сервера) приходит без обложки.

После syncOneWork: если книга собрана сервером (server_built) и в её FB2
нет <coverpage>, качаем картинку (coverUrl из записи библиотеки; кеш
cover.img — тот же файл, что использует сборщик из глав) и строковой
вставкой добавляем <coverpage> в title-info и <binary> в конец FB2.
Повтор не нужен: entry.cover_injected пишется в манифест книги.
]]
local function image_mime(data)
    local sniffed = require("ATImageConv").sniffMime(data)
    if sniffed == "image/bmp" then return sniffed end
    return sniffed == "image/webp" and nil or sniffed
end

local function inject_server_cover(entry, lib_work)
    local work_id = tostring(entry.id)
    -- собранные из глав файлы обложку кладёт сам сборщик (add_cover);
    -- флаг в манифесте: «обработка обложки завершена, больше не читать файл»
    if entry.cover_injected or not entry.server_built then
        entry.cover_injected = true
        return
    end
    if not Storage:workSetting(work_id, "add_cover") then
        entry.cover_injected = true -- осознанно без обложки (настройка)
        return
    end
    local url = lib_work and lib_work.coverUrl or nil
    if not url then return end -- URL появится при синке полной библиотеки
    if url:find("format=webp", 1, true) then url = url:gsub("%?.*$", "") end
    local data = Storage:readFile(entry.path)
    if not data or not data:find("<FictionBook", 1, true)
        or data:find("<coverpage", 1, true) then
        entry.cover_injected = true -- файл не FB2 или обложка уже есть
        return
    end
    -- картинка: сначала кеш книги, при промахе — сервер
    local cache_path = Storage:getWorkCacheDir(work_id) .. "/cover.img"
    local img, mime = Storage:readFile(cache_path), nil
    if img then mime = image_mime(img) end
    if not img or not mime then
        local download = Client:downloadImage(url)
        if not download.ok or not download.data then
            -- без флага: попытка повторится при следующей синхронизации
            host.log("cover: скачать не удалось (повторим при синке):",
                tostring(download.error))
            return
        end
        img = download.data
        mime = download.mime or image_mime(img) or "image/jpeg"
        Storage:writeFile(cache_path, img)
    end
    local suffix = mime == "image/png" and ".png" or mime == "image/gif" and ".gif" or ".jpg"
    local id = "cover" .. suffix
    local binary = string.format('<binary id="%s" content-type="%s">', id, mime)
        .. FB2Lib.base64(img) .. "</binary>"
    local coverpage = string.format('<coverpage><image l:href="#%s"/></coverpage>', id)
    -- coverpage — внутрь title-info до <sequence>/<lang> (порядок схемы FB2:
    -- ... coverpage?, sequence*, lang?), binary — перед </FictionBook>
    local ti = data:find("<title-info>", 1, true)
    local ti_close = data:find("</title-info>", 1, true)
    local at = nil
    if ti and ti_close then
        local seq = data:find("<sequence", ti, true)
        local lang = data:find("<lang", ti, true)
        if seq and seq < ti_close then at = seq
        elseif lang and lang < ti_close then at = lang
        else at = ti_close end
    end
    if not at then
        entry.cover_injected = true
        host.log("cover: в файле нет title-info, вставка пропущена:", entry.path)
        return
    end
    data = data:sub(1, at - 1) .. coverpage .. data:sub(at)
    local fb_end = data:find("</FictionBook>", 1, true)
    if fb_end then
        data = data:sub(1, fb_end - 1) .. binary .. data:sub(fb_end)
    end
    if Storage:writeFile(entry.path, data) then
        entry.cover_injected = true
        Storage:saveWork(entry)
        host.log("cover: обложка добавлена в серверный FB2:", entry.path)
    end
end

-- Мост обложки: обёртка syncOneWork (запись манифеста уже сохранена
-- движком плагина — флаг cover_injected ляжет вместе с saveWork выше).
local function install_cover_bridge(plugin)
    local orig_sync_one = plugin.syncOneWork
    plugin.syncOneWork = function(self, lib_work, stats)
        local ok, err = orig_sync_one(self, lib_work, stats)
        if ok and lib_work and lib_work.id then
            local entry = Storage:getWork(tostring(lib_work.id))
            if entry then
                local ok_inject, err_inject = pcall(inject_server_cover, entry, lib_work)
                if not ok_inject then
                    -- ошибка вставки не роняет синхронизацию
                    host.log("cover: inject failed:", tostring(err_inject))
                end
            end
        end
        return ok, err
    end
end

local KEY_BACK, KEY_HOME = 0x1b, 0x1a

-- Таблица модуля. ОБЯЗАТЕЛЬНО до первого «function app.*» (0011): без неё
-- индексация global 'app' роняла ЗАГРУЗКУ app.lua на устройстве
-- («attempt to index global 'app' (a nil value)»), а return app возвращал
-- nil. Смоук теперь грузит настоящий app.lua — это покрытие.
local app = {}

local plugin = nil

-- Для смоук-теста: вставка обложки проверяется напрямую (полный цикл
-- syncOneWork в моке не прогоняется)
app.inject_server_cover = inject_server_cover

-- Импорт кук из data_dir/cookies.txt при старте. Файл НЕ удаляется:
-- после успешного импорта переименовывается в cookies.imported (раньше
-- его стирали и при ошибке авторизации циклились «скопируй заново»).
local function try_import_cookies()
    local dir = host.data_dir()
    local path = dir .. "/cookies.txt"
    local file = io.open(path, "r")
    if not file then return end
    local text = file:read("*a")
    file:close()
    if not text or text == "" then return end
    local result = Client:importCookieJar(text)
    if result.ok then
        os.rename(path, dir .. "/cookies.imported")
        host.log("cookie jar imported:", tostring(result.count),
            "cookies (cookies.txt -> cookies.imported)")
    else
        host.log("cookie import failed:", tostring(result.error))
    end
end

-- Полоса прогресса HTTP (патч 0006) поверх koshim-экранов: долгая
-- синхронизация (~2 минуты на большую библиотеку) видна как движение
-- статуса, а не «зависание». Рисуем частичным обновлением.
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
    -- стек пуст (все меню закрыты) — приложение уже завершено в handle_key
end

--[[ Тик таймера прошивки (host.set_timer -> timer_trampoline в main.c):
выполняет созревшие таймеры UIManager (закрытие InfoMessage по timeout)
и, если закрытие оставило экран «грязным», рисует подложку. Входное
событие отсутствует, поэтому flush нужен явно. ]]
function app.on_timer()
    UIM:tick()
    UIM:flush()
end

local function handle_key(code)
    if not UIM:empty() then
        if code == KEY_HOME then
            UIM:close_all() -- HOME всегда закрывает все меню приложения
        else
            UIM:on_key(code)
        end
        UIM:flush()
        -- BACK в корне меню (или HOME) опустошает стек — приложение закрыто:
        -- отдельного «домашнего» экрана больше нет
        if UIM:empty() then host.quit() end
        return
    end
    if code == KEY_BACK or code == KEY_HOME then host.quit() end
end

function app.on_event(evtype, par1, par2)
    if evtype == 21 then          -- EVT_INIT
        host.log("app: init (koshim), data dir:", host.data_dir())
        ui.init({
            font_name = Storage:read("font_name"),
            font_size = Storage:read("font_size"),
        })
        try_import_cookies()
        plugin = AuthorToday:new()
        install_progress_bridge(plugin)
        install_cover_bridge(plugin)
        plugin:init()
        -- стартового «домашнего» экрана больше нет: приложение сразу
        -- открывает меню плагина (требование пользователя)
        plugin:onOpenAuthorTodayMenu()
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
