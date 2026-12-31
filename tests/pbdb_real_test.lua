--[[pbdb_real_test.lua — SQL синхронизации прогресса против РЕАЛЬНОЙ базы
устройства (PocketBook 632, explorer-3.db) через настоящий host/pbdb.c.

Мок из smoke-теста проверяет логику, но не схему: здесь та же схема, те же
триггеры прошивки и тот же биндинг параметров, что на устройстве. В
репозитории базы нет (личные данные) — нужен файл в PB_DB; тест работает с
КОПИЕЙ (+ -wal/-shm рядом, если есть: последние записи живут в WAL),
оригинал не меняется.

Сценарии:
  1. схема: каждая книга имеет строку FTS search (инвариант прошивки);
  2. прописка новой книги (ensureBook) — тот самый INSERT, что падал на
     устройстве 29.12 (журнал: «INSERT books_impl failed», книга 685263):
     строка books_impl + files, триггер пишет в search, повторный вызов
     идемпотентен, папка не дублируется;
  3. позиция (readProgress/writeProgress): INSERT с npage по умолчанию,
     UPDATE, штамп completed_ts от триггера;
  4. файл, уже проиндексированный сканером: bookid находится, ничего не
     вставляется;
  5. forgetBook: строки книги и её FTS-строка удалены, чужие не тронуты;
  6. все реальные названия/авторы из базы проходят через INSERT (триггер
     FTS не спотыкается на кавычках, скобках, пустом авторе).

Запуск:
    make pbdb-host-test LUAJIT_INC=… LUAJIT_LIB=… SQLITE_DIR=…
    PB_DB=/tmp/explorer-3.db build/pbdb-host-test tests/pbdb_real_test.lua
]]
local db_src = os.getenv("PB_DB")
assert(type(db_src) == "string" and db_src ~= "", "нужна PB_DB=<путь к explorer-3.db> (работает копия)")
local root = (arg[0]:match("^(.*)[/\\][^/\\]+$") or ".") .. "/.."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/framework/?.lua;"
    .. root .. "/lua/framework/shim/?.lua;" .. root .. "/lua/framework/koshim/?.lua;"
    .. root .. "/lua/modules/author_today/?.lua;" .. package.path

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

-- копия базы во временном каталоге
local tmp = os.tmpname()
os.remove(tmp)
os.execute("mkdir -p '" .. tmp .. "'")
for _, suffix in ipairs({ "", "-wal", "-shm" }) do
    os.execute("cp '" .. db_src .. suffix .. "' '" .. tmp .. "/explorer-3.db" .. suffix .. "' 2>/dev/null")
end
local db_path = tmp .. "/explorer-3.db"

-- host: настоящие db_* из драйвера + моки файла/журнала. Пути книг —
-- «как на устройстве» (/mnt/ext1/ruslibrary/author.today/…): файлов на ПК
-- нет, fs_mode для них отвечает «file», база лежит по реальному пути
local FAKE_DIR = "/mnt/ext1/ruslibrary/author.today"
local pbdb = pbdb_host
local host = {
    log = function() end,
    db_open = pbdb.db_open, db_query = pbdb.db_query, db_exec = pbdb.db_exec,
    db_close = pbdb.db_close,
    data_dir = function() return tmp end,
    fs_mode = function(p)
        if p == db_path or p == tmp or p:sub(1, #FAKE_DIR) == FAKE_DIR then return "file" end
        return nil
    end,
    fs_size = function() return 179232 end,
    fs_mtime = function() return 1798174168 end,
}
package.loaded.host = host
require("shim.preload").install()

local PB = require("pb_progress")
PB.db_path = db_path
local conn = PB._conn()
assert(conn, "база не открылась: " .. tostring(PB._conn()))

local function one(sql, ...)
    local rows = host.db_query(conn, sql, ...)
    return rows and rows[1] and rows[1][1] or nil, rows
end
local function counts()
    local c = {}
    for _, t in ipairs({ "books_impl", "files", "folders", "books_settings", "search", "books_fast_hashes" }) do
        c[t] = one("SELECT COUNT(*) FROM " .. t)
    end
    return c
end
local function quote(s) return "'" .. tostring(s):gsub("'", "''") .. "'" end

print("-- реальная база: " .. db_path)
local c0 = counts()
check("база открыта, в ней есть книги (books_impl = " .. tostring(c0.books_impl) .. ")",
    (c0.books_impl or 0) > 0 and c0.files > 0)
check("схема прошивки: search — FTS5, строка FTS есть у каждой книги",
    (one("SELECT sql FROM sqlite_master WHERE name = 'search'") or ""):find("fts5", 1, true) ~= nil
        and c0.search == c0.books_impl, tostring(c0.search) .. "/" .. tostring(c0.books_impl))
check("профиль устройства: profiles.id = 1 (fallback, как на прошивке без GetCurrentProfile)",
    one("SELECT id FROM profiles WHERE name = 'default'") == 1)
for _, t in ipairs({ "books_settings", "bookshelfs_books", "booktogenre", "social", "books_fast_hashes" }) do
    check("таблица " .. t .. " существует (чистка forgetBook)", one("SELECT COUNT(*) FROM " .. t) ~= nil)
end

-- 2. Прописка новой книги: файл 685263 после пересборки (новое имя, в базе
--    его нет — как 29.12). Мета — как у серверной сборки
local PATH = FAKE_DIR .. "/Александр ''Котобус'' Горбов - Маги - это наш профиль!.fb2"
-- мета — как у syncBook: title/author из манифеста, size/mtime от хоста
local META = { title = "Маги - это наш профиль!", author = "Александр «Котобус» Горбов",
    size = host.fs_size(PATH), mtime = host.fs_mtime(PATH) }
local id, created = PB.ensureBook(conn, PATH, META)
if not id then
    -- та же ошибка, что в журнале устройства, но с текстом SQLite
    host.log = function(...) io.write("     [host.log] ", table.concat({ ... }, " "), "\n") end
    PB.ensureBook(conn, PATH, META)
end
check("прописка новой книги: INSERT books_impl + files прошёл (книга 685263 из журнала 29.12)",
    id ~= nil and created == true, tostring(id) .. "/" .. tostring(created))
if id then
    local row = host.db_query(conn,
        "SELECT title, first_title_letter, author, firstauthor, first_author_letter, sort_title,"
        .. " size, creationtime, updated, hidden, typeof(creationtime) FROM books_impl WHERE id = ?", id)
    local r = row and row[1]
    check("books_impl: колонки как у сканера — заголовок, первые буквы, size = размеру файла, hidden = 0",
        r ~= nil and r[1] == META.title and r[2] == "М" and r[3] == META.author and r[4] == META.author
            and r[5] == "А" and r[6] == META.title and r[7] == 179232 and r[9] == 0 and r[10] == 0
            and r[11] == "integer",
        r and table.concat(r, "|"))
    local f = host.db_query(conn,
        "SELECT d.name, f.filename, f.ext, typeof(f.fast_hash), length(f.fast_hash), f.size, f.modification_time"
        .. " FROM files f JOIN folders d ON d.id = f.folder_id WHERE f.book_id = ?", id)
    local fr = f and f[1]
    check("files: папка /mnt/ext1/ruslibrary/author.today (уже была — не дублировалась), ext строчными, fast_hash 16 байт",
        fr ~= nil and fr[1] == FAKE_DIR and fr[2] == PATH:match("[^/]+$") and fr[3] == "fb2"
            and fr[5] == 16 and fr[6] == 179232 and fr[7] == 1798174168,
        fr and table.concat(fr, "|"))
    check("триггер прошивки: строка FTS search создана для новой книги",
        one("SELECT COUNT(*) FROM search WHERE book_id = ?", id) == 1)
    local c1 = counts()
    check("счётчики: +1 books_impl, +1 files, +1 search; папки и настройки не тронуты",
        c1.books_impl == c0.books_impl + 1 and c1.files == c0.files + 1 and c1.search == c0.search + 1
            and c1.folders == c0.folders and c1.books_settings == c0.books_settings,
        c1.books_impl .. "/" .. c1.files .. "/" .. c1.search .. "/" .. c1.folders)
    local id2, created2 = PB.ensureBook(conn, PATH, META)
    check("повторная прописка того же файла: та же книга, ничего не вставляется",
        id2 == id and created2 == false and counts().books_impl == c1.books_impl, tostring(id2) .. "/" .. tostring(created2))
    local kind_ours = one("SELECT typeof(fast_hash) FROM files WHERE book_id = ?", id)
    local kind_scanner = one("SELECT typeof(fast_hash) FROM files WHERE book_id <> ? LIMIT 1", id)
    print(string.format("     наблюдение: fast_hash у программы — %s, у сканера — %s (сканер пересчитает при рескане)",
        tostring(kind_ours), tostring(kind_scanner)))
end

-- 3. Позиция: усыновление серверной позиции в только что прописанную книгу
if id then
    check("readProgress: строки нет → nil (позиции нет)", PB.readProgress(conn, PATH) == nil)
    local ok, err = PB.writeProgress(conn, PATH, 0.0, 1794762371)
    local row = host.db_query(conn,
        "SELECT cpage, npage, opentime, completed, completed_ts IS NOT NULL, typeof(opentime) FROM books_settings WHERE bookid = ?", id)
    local r = row and row[1]
    check("writeProgress 0.0 (усиновление 0%, как 30.12 в журнале): cpage 0, npage по умолчанию 1000,"
        .. " opentime = серверный штамп, completed_ts проставлен триггером",
        ok == true and r ~= nil and r[1] == 0 and r[2] == 1000 and r[3] == 1794762371 and r[4] == 0 and r[5] == 1 and r[6] == "integer",
        tostring(ok) .. " " .. (r and table.concat(r, "|") or tostring(err)))
    check("readProgress: cpage = 0 → nil («позиции нет»)", PB.readProgress(conn, PATH) == nil)
    ok = PB.writeProgress(conn, PATH, 0.42, 1798300000, 367)
    r = (host.db_query(conn, "SELECT cpage, npage, opentime, completed, completed_ts FROM books_settings WHERE bookid = ?", id) or {})[1]
    check("writeProgress 0.42 с оценкой пагинации 367: cpage 154, npage 367, opentime обновлён, completed_ts не тронут",
        ok == true and r ~= nil and r[1] == 154 and r[2] == 367 and r[3] == 1798300000 and r[4] == 0,
        r and table.concat(r, "|"))
    local prog = PB.readProgress(conn, PATH)
    check("readProgress: доля 154/367, время и npage считаны",
        prog ~= nil and math.abs(prog.fraction - 154 / 367) < 1e-12 and prog.time == 1798300000 and prog.npage == 367,
        prog and tostring(prog.fraction))
    local ts_before = r and r[5]
    os.execute("sleep 1.2") -- completed_ts от триггера — с точностью до секунды
    ok = PB.writeProgress(conn, PATH, 1.0, 1798300500, 367)
    r = (host.db_query(conn, "SELECT cpage, completed, completed_ts FROM books_settings WHERE bookid = ?", id) or {})[1]
    check("writeProgress 1.0: completed = 1, триггер completed_ts поставил новый штамп",
        ok == true and r ~= nil and r[1] == 367 and r[2] == 1 and ts_before ~= nil and r[3] > ts_before,
        r and table.concat(r, "|"))
end

-- 4. Файл, проиндексированный сканером: bookid находится, вставок нет
do
    local rows = host.db_query(conn,
        "SELECT d.name || '/' || f.filename, f.book_id FROM files f JOIN folders d ON d.id = f.folder_id"
        .. " WHERE f.ext = 'fb2' AND d.name LIKE '/mnt/ext1/ruslibrary/%' LIMIT 1")
    local real_path, real_id = rows and rows[1] and rows[1][1], rows and rows[1] and rows[1][2]
    local before = counts()
    local got, was_created = PB.ensureBook(conn, real_path, { title = "x", author = "y" })
    local after = counts()
    check("файл сканера: найден его bookid, ничего не вставлено и не изменено",
        got == real_id and was_created == false and after.books_impl == before.books_impl
            and after.files == before.files and after.search == before.search,
        tostring(got) .. "/" .. tostring(real_id) .. "/" .. tostring(was_created))
end

-- 5. forgetBook: книга и её FTS-строка удалены, папка жива, счётчики исходные
if id then
    local okF, errF = PB.forgetBook(conn, PATH)
    local c2 = counts()
    check("forgetBook: books_impl/files/books_settings/search книги удалены — счётчики как до прописки",
        okF == true and c2.books_impl == c0.books_impl and c2.files == c0.files
            and c2.books_settings == c0.books_settings and c2.search == c0.search
            and one("SELECT COUNT(*) FROM folders WHERE name = ?", FAKE_DIR) == 1,
        tostring(okF) .. " " .. tostring(errF) .. " " .. c2.books_impl .. "/" .. c2.files .. "/" .. c2.search)
end

-- 6. Все реальные названия и авторы — через тот же INSERT (триггер FTS,
--    кавычки, пустой автор, недопустимый UTF-8 в first_*_letter)
do
    local rows = host.db_query(conn, "SELECT title, author FROM books_impl ORDER BY id")
    local n, failures, first_fail = 0, 0, nil
    for i, r in ipairs(rows or {}) do
        local p = FAKE_DIR .. "/fuzz-" .. i .. ".fb2"
        local fid = PB.ensureBook(conn, p, { title = r[1], author = r[2], size = 1, mtime = 1 })
        local okF = fid and PB.forgetBook(conn, p)
        n = n + 1
        if not (fid and okF) then
            failures = failures + 1
            first_fail = first_fail or (i .. ": " .. tostring(fid) .. "/" .. tostring(okF))
        end
    end
    check("все " .. n .. " реальных (название, автор) прописаны и удалены без ошибок", n > 0 and failures == 0,
        tostring(failures) .. " " .. tostring(first_fail))
    local c3 = counts()
    check("после прогона база в исходном состоянии (books_impl/files/search/settings)",
        c3.books_impl == c0.books_impl and c3.files == c0.files and c3.search == c0.search
            and c3.books_settings == c0.books_settings,
        c3.books_impl .. "/" .. c3.files .. "/" .. c3.search .. "/" .. c3.books_settings)
end

host.db_close(conn)
os.execute("rm -rf '" .. tmp .. "'")
print(string.format("\nИтого: %d ok, %d fail", passed, failed))
os.exit(failed == 0 and 0 or failed)
