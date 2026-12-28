--[[
WebDavSync.lua — чистая логика синхронизации WebDAV (без сети и UI).

Перенос алгоритма webdav_sync2.app v1.4 с исправлением двух шероховатостей
исходника (важно понять, что именно отличается):

1. РАСШИРЕНИЯ. В скрипте фильтр расширений совпадал «в любом месте пути»
   (sed /re/p), из-за чего в списке удаления оказывались KOReader-сайдкары
   (X.sdr/metadata.epub.lua — «.epub» внутри имени) и папки X.fb2.sdr.
   Здесь расширение проверяется В КОНЦЕ имени — кандидат на удаление
   только книга (или другой синхронизируемый файл).
2. «ФАЙЛ ИЗМЕНИЛСЯ». curl --time-cond/--remote-time сравнивал mtime файла
   на устройстве с сервером и переписывал mtime после скачивания. В Lua
   mtime файла не выставить без shell-костылей, поэтому хранится штамп
   «getlastmodified|размер» каждого скачанного файла (state, файл
   настроек модуля): совпал — пропустить, изменился — перекачать. Для
   файлов, скачанных СТАРЫМ скриптом (штампа нет), шлём If-Modified-Since
   по локальному mtime — сервер ответит 304, и файл не перекачивается;
   после первой же такой проверки файл получает штамп и дальше ходит по
   общей схеме.

Остальное — как в скрипте: подпапки рекурсивно (SYNC_SUBFOLDERS), режимы
удаления off/dry_run/on, корзина (recycle) и корень пути не участвуют,
пустые папки на устройстве подчищаются (кроме корня).
]]
local M = {}

-- Расширения по умолчанию — как FILES_EXTENSIONS в webdav_sync2.app v1.4
M.DEFAULT_EXTENSIONS = "pdf,epub,cbr,cbz,txt,mobi,fb2,htm,html,doc,mp3,"
    .. "m4b,docx,jpg,jpeg,png,tiff,prc,zip,djvu"

-- ------------------------------------------------------------------
-- Пути и имена
-- ------------------------------------------------------------------

-- URL-decode (%XX; плюс как в скрипте — не трогаем "+")
function M.url_decode(s)
    if type(s) ~= "string" then return s end
    return (s:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

-- Относительный путь файла на сервере: href без SERVER_PATH (скрипт:
-- file_local = cut -c$((server_path_len + 1))-)
function M.rel_of(href, server_path)
    if type(href) ~= "string" then return nil end
    if server_path and #server_path > 0 and href:sub(1, #server_path)
        == server_path then
        return href:sub(#server_path + 1)
    end
    return href
end

-- Локальный путь: DEVICE_PATH + относительный (скрипт: ${DEVICE_PATH}${...})
function M.local_path_of(device_path, rel)
    return device_path .. rel
end

-- ------------------------------------------------------------------
-- Расширения
-- ------------------------------------------------------------------

-- "pdf,epub,…" -> {"pdf","epub",…} — нормализуем к нижнему регистру
function M.split_extensions(csv)
    local exts = {}
    for ext in tostring(csv or ""):gmatch("[^,%s]+") do
        exts[#exts + 1] = ext:lower()
    end
    return exts
end

-- Книга ли это (или другой синхронизируемый файл). Расширение — В КОНЦЕ
-- имени: исправление «сойдёт где угодно» из скрипта (см. шапку).
function M.is_book_file(path, exts)
    if type(path) ~= "string" then return false end
    local name = path:match("[^/\\]+$") or path
    local ext = name:match("%.(%w+)$")
    if not ext then return false end
    ext = ext:lower()
    for _, e in ipairs(exts or {}) do
        if e == ext then return true end
    end
    return false
end

-- Разбор PROPFIND-списка: файлы с нужными расширениями и папки
-- (скрипт: get_files_from_resources / get_folders_from_resources).
-- Возвращает files, folders.
function M.split_resources(items, exts)
    local files, folders = {}, {}
    for _, item in ipairs(items or {}) do
        if item.dir then
            folders[#folders + 1] = item
        elseif M.is_book_file(item.href, exts) then
            files[#files + 1] = item
        end
    end
    return files, folders
end

-- ------------------------------------------------------------------
-- Локальная файловая система (lfs-шим фреймворка)
-- ------------------------------------------------------------------

local function lfs_or_nil()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs and lfs.dir then return lfs end
    return nil
end

-- Рекурсивный обход папки устройства (скрипт: find DEVICE_PATH -print).
-- files — относительные пути файлов, dirs — ПОЛНЫЕ пути папок.
-- Возврат files, dirs | nil, причина.
function M.walk_local(root)
    local lfs = lfs_or_nil()
    if not lfs then return nil, "lfs недоступен" end
    root = tostring(root or "")
    if root:sub(-1) ~= "/" then root = root .. "/" end
    local files, dirs = {}, {}

    local function walk(dir)
        local entries = {}
        local ok, iter = pcall(lfs.dir, dir)
        if not ok or not iter then return end
        for name in iter do
            if name ~= "." and name ~= ".." then
                entries[#entries + 1] = name
            end
        end
        table.sort(entries) -- детерминированный порядок (и для тестов)
        for _, name in ipairs(entries) do
            local path = dir .. name
            local mode = lfs.attributes(path, "mode")
            if mode == "directory" then
                dirs[#dirs + 1] = path
                walk(path .. "/")
            elseif mode == "file" then
                files[#files + 1] = path:sub(#root + 1)
            end
        end
    end
    walk(root)
    return files, dirs
end

-- mtime файла (epoch) | nil. Для If-Modified-Since legacy-файлов.
function M.file_mtime(path)
    local lfs = lfs_or_nil()
    if not lfs or not lfs.attributes then return nil end
    local ok, mtime = pcall(lfs.attributes, path, "modification")
    if ok and type(mtime) == "number" then return mtime end
    return nil
end

-- epoch -> RFC 1123 (UTC): "Tue, 28 Jul 2026 01:02:03 GMT"
function M.http_date(epoch)
    return os.date("!%a, %d %b %Y %H:%M:%S GMT", epoch)
end

-- Пустые ПРЯМО СЕЙЧАС папки (кроме корня) — кандидаты на rmdir.
-- Каскад «пустая папка в пустой папке» подхватят следующие проходы
-- меню: после фактического rmdir родитель станет пустым при следующей
-- проверке. Возврат список | nil, причина.
function M.find_empty_dirs(root)
    local lfs = lfs_or_nil()
    if not lfs then return nil, "lfs недоступен" end
    root = tostring(root or "")
    if root:sub(-1) ~= "/" then root = root .. "/" end
    local out = {}

    local function walk(dir)
        local entries = {}
        local ok, iter = pcall(lfs.dir, dir)
        if not ok or not iter then return end
        for name in iter do
            if name ~= "." and name ~= ".." then
                entries[#entries + 1] = name
            end
        end
        if #entries == 0 then
            out[#out + 1] = dir
        else
            for _, name in ipairs(entries) do
                local path = dir .. name
                local mode = lfs.attributes(path, "mode")
                if mode == "directory" then walk(path .. "/") end
            end
        end
    end
    walk(root)
    return out
end

-- ------------------------------------------------------------------
-- План синхронизации
-- ------------------------------------------------------------------

-- Штамп ресурса: "getlastmodified|размер" — идентификатор версии файла.
function M.stamp_of(item)
    return tostring(item.lm or "") .. "|" .. tostring(item.size or "")
end

-- План. opts:
--   server_files — файлы сервера ({href, lm, size}, уже отфильтрованные
--                  по расширениям, из split_resources);
--   local_files  — относительные пути файлов на устройстве (walk_local);
--   local_mt     — rel -> mtime (epoch), из walk_local-обёртки меню;
--   state        — rel -> штамп (из настроек модуля);
--   device_path, server_path, extensions.
-- Возврат:
--   downloads = { {href, rel, local_path, stamp, if_modified_since?} }
--   unchanged = N
--   deletes   = { rel }            — файлов на устройстве без сервера
function M.plan(opts)
    local state = opts.state or {}
    local device_path = opts.device_path or ""
    local exts = opts.extensions or M.split_extensions(M.DEFAULT_EXTENSIONS)

    local downloads, unchanged = {}, 0
    local server_rels = {}

    for _, item in ipairs(opts.server_files or {}) do
        local rel = M.url_decode(M.rel_of(item.href, opts.server_path)
            or item.href)
        server_rels[rel] = true
        local local_path = M.local_path_of(device_path, rel)
        local stamp = M.stamp_of(item)
        local exists = false
        for _, lf in ipairs(opts.local_files or {}) do
            if lf == rel then exists = true break end
        end
        if exists and state[rel] == stamp then
            unchanged = unchanged + 1
        elseif exists and state[rel] ~= nil then
            -- штамп сменился — файл на сервере обновился
            downloads[#downloads + 1] = { href = item.href, rel = rel,
                local_path = local_path, stamp = stamp }
        elseif exists then
            -- legacy-файл (скачан старым скриптом, штампа нет):
            -- If-Modified-Since по локальному mtime, решение за сервером
            local mtime = opts.local_mt and opts.local_mt[rel] or nil
            downloads[#downloads + 1] = { href = item.href, rel = rel,
                local_path = local_path, stamp = stamp,
                if_modified_since = mtime and M.http_date(mtime) or nil }
        else
            downloads[#downloads + 1] = { href = item.href, rel = rel,
                local_path = local_path, stamp = stamp }
        end
    end

    local deletes = {}
    for _, rel in ipairs(opts.local_files or {}) do
        if not server_rels[rel] and M.is_book_file(rel, exts) then
            deletes[#deletes + 1] = rel
        end
    end
    table.sort(deletes)

    return { downloads = downloads, unchanged = unchanged, deletes = deletes }
end

return M
