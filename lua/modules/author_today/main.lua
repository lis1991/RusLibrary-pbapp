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
    PBProgress.syncBook (позиция устройство ↔ сервер), а перед открытием
    книги выполняется добор серверной позиции (adoptBeforeOpen —
    «скачал — открылось с начала», когда скан не догнал скачивание);
  - обложка для серверных FB2 (сервер отдаёт файл без coverpage).
Пункт «Яндекс Книги…» в меню AT больше НЕ встраивается: Яндекс Книги —
отдельный модуль Rus.Library (корневое меню приложения).
]]
local host = require("host")
local AuthorToday = require("author_today")
local Storage = require("AuthorTodayStorage")
local PBProgress = require("pb_progress")
local ATCovers = require("ATCovers")
local ATUtils = require("ATUtils")
local Bookshelf = require("bookshelf")

local plugin = nil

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

--[[ Добор серверной позиции ПЕРЕД открытием книги (pb_progress:adoptBeforeOpen):
усыновление при синхронизации могло не состояться (файл ещё не был в базе
explorer — скан не догнал скачивание), и книга открылась бы с начала,
а «начальная» строка читалки потом уехала бы на сервер. Ошибка добора
(нет сети/данных) открытию не мешает. ]]
local function install_open_bridge(plugin)
    local orig_open = plugin.openBook
    plugin.openBook = function(self, path, title, already_confirmed)
        local ok, err = pcall(PBProgress.adoptBeforeOpen, path)
        if not ok then
            host.log("pb_progress: adoptBeforeOpen failed:", tostring(err))
        end
        return orig_open(self, path, title, already_confirmed)
    end
end

--[[ Обложка для серверных FB2 (фикс «обложки нет у всех книг»). Сервер
/v1/work/{id}/download отдаёт файл БЕЗ coverpage и без binary обложки —
а ветка сборки из глав (author_today.lua) обложку кладёт только для книг,
скачанных через расшифровку глав. Начиная с вида-карточек сборка тоже
вставляет обложку сама (author_today.lua, через ATCovers.injectFb2Cover —
прямо при записи файла, URL берётся из details.coverUrl); этот мост
добивает книги, скачанные РАНЬШЕ, при следующих синхронизациях.

После syncOneWork: если книга собрана сервером (server_built) и в её FB2
нет <coverpage>, качаем картинку (coverUrl из записи библиотеки или
cover_url из манифеста; кеш — хранилище карточек ATCovers и cover.img
сборщика) и строковой вставкой добавляем <coverpage> в title-info и
<binary> в конец FB2 — саму вставку делает ATCovers.injectFb2Cover
(единая реализация с тестами). Повтор не нужен: entry.cover_injected
пишется в манифест книги. ]]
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
    -- URL: из записи библиотеки, запасной — cover_url манифеста (пишется
    -- сборкой из details.coverUrl и не зависит от кеша библиотеки)
    local url = (lib_work and lib_work.coverUrl) or entry.cover_url or nil
    if not url then return end -- URL появится при синке полной библиотеки
    if url:find("format=webp", 1, true) then url = url:gsub("%?.*$", "") end
    -- картинка: кеш сборщика cover.img (заготовка встраивания в файл книги
    -- — не кеш карточек; пул карточек живёт только в оперативке), при
    -- промахе — сервер
    local cache_cover = Storage:getWorkCacheDir(work_id) .. "/cover.img"
    local img = Storage:readFile(cache_cover)
    local mime = img and image_mime(img) or nil
    if not img or not mime then
        img = ATCovers.fetch(url)
        if not img then
            -- без флага: попытка повторится при следующей синхронизации
            host.log("cover: скачать не удалось (повторим при синке):", url)
            return
        end
        mime = image_mime(img) or "image/jpeg"
        Storage:writeFile(cache_cover, img)
    end
    local xml = Storage:readFile(entry.path)
    local injected = xml and ATCovers.injectFb2Cover(xml, img, mime) or nil
    if not injected then
        -- файл не FB2, <coverpage> уже есть (вставила сборка) или в файле
        -- нет title-info — вставлять нечего, помечаем «обработано»
        entry.cover_injected = true
        return
    end
    if Storage:writeFile(entry.path, injected) then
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
                -- ОБЩАЯ полка «Скачанные книги»: работа появляется там
                -- наравне с OPDS/WebDAV/ЛитРес (пометка источника —
                -- «Author.Today»), независимо от судьбы обложки
                pcall(Bookshelf.record, {
                    path = entry.path,
                    title = entry.title or (lib_work and lib_work.title),
                    author = entry.author or (lib_work and lib_work.author),
                    ext = entry.path and entry.path:match("%.(%w+)$"),
                    source = "Author.Today",
                    kind = "author_today",
                })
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

--[[ Чистка системной базы после удаления книги в приложении (0011).
confirmRemoveWork убирает файл/кеш/манифест, а строки explorer-3.db
(files/books_impl/books_settings и спутники bookid) оставались до скана
и PbDbFixer — база копила мусор за программой. Мост оборачивает
after-колбэк: чистка (PBProgress.forgetBook + forgetWorkState) выполняется
уже ПОСЛЕ os.remove в ok_callback, ошибки чистки удаление не роняют. ]]
local function install_delete_bridge(plugin)
    local orig_remove = plugin.confirmRemoveWork
    plugin.confirmRemoveWork = function(self, work, after)
        if not (work and work.path and work.id) then
            return orig_remove(self, work, after)
        end
        return orig_remove(self, work, function()
            local ok, err = pcall(function()
                PBProgress.resetCache() -- сброс sticky db_error/кеша bookid
                local conn = PBProgress._conn()
                if conn then PBProgress.forgetBook(conn, work.path) end
                PBProgress.forgetWorkState(Storage, tostring(work.id))
                -- запись убирается и из ОБЩЕЙ полки приложения
                Bookshelf.shared_remove(work.path)
            end)
            if not ok then
                host.log("pb_progress: cleanup after delete failed:",
                    tostring(err))
            end
            if after then after() end
        end)
    end
end

-- Провайдер общей полки для книг этого модуля: при удалении из «Скачанных
-- книг» убрать и состояние работы (манифест + кеш глав + forgetWorkState);
-- файл и строки базы PocketBook убирает сама полка.
Bookshelf.set_provider("author_today", {
    source = "Author.Today",
    -- книги, скачанные до появления общей полки (или без записи в ней):
    -- манифест модуля знает путь, название и автора каждой книги
    discover = function()
        local out = {}
        for _, work in ipairs(Storage:listWorks() or {}) do
            if type(work.path) == "string" and work.path ~= "" then
                out[#out + 1] = { path = work.path, title = work.title,
                    author = work.author }
            end
        end
        return out
    end,
    delete = function(book)
        for _, work in ipairs(Storage:listWorks() or {}) do
            if work.path == book.path and work.id then
                Storage:removeWork(tostring(work.id))
                pcall(PBProgress.forgetWorkState, Storage,
                    tostring(work.id))
                break
            end
        end
    end,
})

--[[ Кеш глав старых имён ({id}.html, {id}.html.cache) — под единое
расширение кеша (ATUtils.CACHE_EXT). При старте модуля и по всему кешу:
так переименовываются и книги, которые больше не синхронизируются. ]]
local function migrate_cache_ext()
    local ok, renamed = pcall(Storage.migrateAllCacheExtensions, Storage)
    if ok and tonumber(renamed) and renamed > 0 then
        host.log("AT: кеш глав переименован в ." .. ATUtils.CACHE_EXT .. ":", renamed)
    end
end

-- Дескриптор модуля (контракт Rus.Library).
local M = {
    name = "author_today",
    title = "Author.Today",

    init = function()
        plugin = AuthorToday:new()
        install_progress_bridge(plugin)
        install_open_bridge(plugin)
        install_cover_bridge(plugin)
        install_delete_bridge(plugin)
        plugin:init()
        migrate_cache_ext()
    end,

    show = function()
        if not plugin then
            plugin = AuthorToday:new()
            install_progress_bridge(plugin)
            install_open_bridge(plugin)
            install_cover_bridge(plugin)
            install_delete_bridge(plugin)
            plugin:init()
            migrate_cache_ext()
        end
        plugin:onOpenAuthorTodayMenu()
    end,
}

-- Тест-хук (smoke_test.lua): вставка обложки — локальная функция модуля,
-- наружу выставляется только для проверки на ПК.
M._inject_server_cover = inject_server_cover

return M
