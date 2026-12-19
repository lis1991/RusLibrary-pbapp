--[[
main.lua — стартовый файл модуля Author.Today (Rus.Library).

Контракт модуля Rus.Library (см. settings.lua): возвращает дескриптор
{ name, title, init, show }. Загрузчик ищет этот файл автоматически по
пути модуля из settings.lua.

Сам плагин — соседний файл author_today.lua: байт-в-байт копия main.lua
из author_today.koplugin (KOReader), переименована только для того,
чтобы стартовый файл модуля занимал имя main.lua. Внутри author_today.lua
никаких изменений: его require("ui/...", "gettext", ...) подменяются
shim/koshim (framework/), а require("AuthorToday*", "AT*") находят файлы
в этой же папке (путь модуля добавлен в package.path загрузчиком).

Здесь — только интеграция плагина с платформой (переехало из старого
app.lua без изменений логики):
  - импорт cookies.txt при старте;
  - мост прогресса чтения с системной базой PocketBook (pb_progress —
    framework/): каждая книга после движка плагина проходит через
    PBProgress.syncBook (позиция устройство ↔ сервер);
  - обложка для серверных FB2 (сервер отдаёт файл без coverpage).
Пункт «Яндекс Книги…» в меню AT больше НЕ встраивается: Яндекс Книги —
отдельный модуль Rus.Library (корневое меню приложения).
]]
local host = require("host")
local AuthorToday = require("author_today")
local Client = require("AuthorTodayClient")
local Storage = require("AuthorTodayStorage")
local PBProgress = require("pb_progress")
local FB2Lib = require("HTML2FB2Lib")

local plugin = nil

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

--[[ Двусторонний мост прогресса чтения с системной базой PocketBook
(explorer-3.db, books_settings): после движка плагина (сервер ↔ sidecar,
в автономном приложении эта лег мертва) каждая книга проходит через
PBProgress.syncBook — читает позицию, которую написали системная читалка
и/или KOReader (pocketbooktools), отправляет её на сервер, и наоборот
записывает серверную позицию в базу. Правила арбитража — см.
framework/pb_progress.lua и SYNC_SPEC.md. Обёртка на ЭКЗЕМПЛЯРЕ (не на
классе): author_today.lua остаётся байт-в-байт копией плагина. ]]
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

--[[ Обложка для серверных FB2 (фикс «обложки нет у всех книг»). Сервер
/v1/work/{id}/download отдаёт файл БЕЗ coverpage и без binary обложки —
а ветка сборки из глав (author_today.lua) обложку кладёт только для книг,
скачанных через расшифровку глав. Поэтому большинство книг (всё, что
скачано с сервера) приходит без обложки.

После syncOneWork: если книга собрана сервером (server_built) и в её FB2
нет <coverpage>, качаем картинку (coverUrl из записи библиотеки; кеш
cover.img — тот же файл, что использует сборщик из глав) и строковой
вставкой добавляем <coverpage> в title-info и <binary> в конец FB2.
Повтор не нужен: entry.cover_injected пишется в манифест книги. ]]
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

-- Дескриптор модуля (контракт Rus.Library).
local M = {
    name = "author_today",
    title = "Author.Today",

    init = function()
        try_import_cookies()
        plugin = AuthorToday:new()
        install_progress_bridge(plugin)
        install_cover_bridge(plugin)
        plugin:init()
    end,

    show = function()
        if not plugin then
            plugin = AuthorToday:new()
            install_progress_bridge(plugin)
            install_cover_bridge(plugin)
            plugin:init()
        end
        plugin:onOpenAuthorTodayMenu()
    end,
}

return M
