--[[ atomicfile.lua — атомарная запись файла: данные -> path.part, flush+fsync,
атомарное перемещение поверх старого содержимого.

Зачем (сравнение 2027-01-01, scripts/compare/c1): прямая запись io.open+write+close
при обрыве процесса оставляет 13% обрезанных файлов (60 прогонов kill -9 по 200КБ
JSON); запись через .part + rename даёт 0. На устройстве обрыв питания доломает и
close()-без-fsync: буферы ядра не доливаются на FAT32 — поэтому fsync по
возможности.

Принцип заимствован из наблюдения InkToday (replaceFileSafely): .part -> fsync ->
.old -> rename -> удалить .old, восстановление .old при следующей записи после
обрыва между двумя rename. Код переизложен на Lua, копии C++ нет.

Три уровня в зависимости от окружения:
  1. LuaJIT + ffi (ПК и устройство): fopen/fwrite/fflush/fileno/fsync/fclose и
     rename/remove через libc — атомарный rename поверх существующего.
  2. os.rename/os.remove — обмен через .old (rename поверх не гарантирован).
  3. Без rename (не все сборки Lua, комментарий в AuthorTodayStorage) —
     запись напрямую, как раньше: лучше старое поведение, чем отказ.
]]

local M = {}

local ffi_ok, ffi = pcall(require, "ffi")
local C
if ffi_ok and ffi.os ~= "Windows" then
    ffi.cdef[[
        typedef struct _IO_FILE FILE;
        FILE *fopen(const char *path, const char *mode);
        size_t fwrite(const void *ptr, size_t size, size_t nmemb, FILE *stream);
        int fflush(FILE *stream);
        int fclose(FILE *stream);
        int fileno(FILE *stream);
        int fsync(int fd);
        int rename(const char *oldpath, const char *newpath);
        int remove(const char *path);
    ]]
    C = ffi.C
end

local function exists(path)
    local f = io.open(path, "rb")
    if f then f:close() return true end
    return false
end

local function removeAny(path)
    if C then
        if C.remove(path) == 0 then return true end
        return false
    end
    return os.remove(path) ~= nil or not exists(path)
end

local function renameAny(a, b)
    if C then return C.rename(a, b) == 0 end
    if os.rename and os.rename(a, b) then return true end
    -- os.rename не всегда доступен (не все сборки Lua, см. AuthorTodayStorage)
    local f = io.open(a, "rb")
    if not f then return false end
    local data = f:read("*a")
    f:close()
    local g = io.open(b, "wb")
    if not g then return false end
    g:write(data)
    g:close()
    removeAny(a)
    return true
end

-- Запись данных в path.part с flush и fsync (ffi), иначе flush+close.
-- Возвращает true | false, err.
local function writePart(part, data)
    if C then
        local f = C.fopen(part, "wb")
        if f == nil then return false, "fopen failed: " .. part end
        local ok = C.fwrite(data, 1, #data, f) == #data
            and C.fflush(f) == 0
            and C.fsync(C.fileno(f)) == 0
        local closed = C.fclose(f) == 0
        if not (ok and closed) then
            removeAny(part)
            return false, "write/fflush/fsync failed: " .. part
        end
        return true
    end
    local file, err = io.open(part, "wb")
    if not file then return false, err end
    file:write(data)
    file:flush()
    file:close()
    return true
end

--[[
Атомарная запись data в path. Порядок:
  1. восстановление после обрыва между rename: нет path, есть .old -> вернуть;
  2. чистка остатков (.part, .old);
  3. запись path.part (fsync);
  4. обмен: текущий path (если есть) -> path.old, part -> path, удалить old.
Возвращает true | false, err. Файл path после возврата валиден в любом случае:
либо старое содержимое, либо новое целиком.
]]
function M.write(path, data)
    if type(path) ~= "string" or path == "" then return false, "atomicfile: bad path" end
    if type(data) ~= "string" then return false, "atomicfile: data must be a string" end
    local part, old = path .. ".part", path .. ".old"

    -- 1. восстановление после обрыва между rename (целиком не дошли)
    if not exists(path) and exists(old) then
        if not renameAny(old, path) then return false, "atomicfile: cannot recover " .. old end
    end
    -- 2. остатки предыдущих обменов
    if exists(part) then removeAny(part) end
    if exists(old) then removeAny(old) end

    -- 3. данные целиком во временный файл
    local ok, err = writePart(part, data)
    if not ok then return false, err end

    -- 4. обмен поверх старого содержимого
    local hadOld = exists(path)
    if hadOld then
        if exists(old) then removeAny(old) end
        if not renameAny(path, old) then
            removeAny(part)
            return false, "atomicfile: cannot move old " .. path
        end
    end
    if not renameAny(part, path) then
        removeAny(part)
        if hadOld then renameAny(old, path) end -- вернуть старое на место
        return false, "atomicfile: cannot rename " .. part
    end
    if hadOld then removeAny(old) end
    return true
end

return M
