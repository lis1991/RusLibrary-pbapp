--[[
pb_progress.lua — мост между приложением AT и системной базой PocketBook
/mnt/ext1/system/explorer-3/explorer-3.db (таблица books_settings).

Зачем: позицию чтения скачанной FB2 пишет в books_settings системная
читалка PocketBook (нативно) и KOReader через плагин pocketbooktools.
Приложение читает позицию из базы (устройство → сервер, POST
/v1/reader/update-progress) и пишет туда серверную (сервер → устройство):
после синхронизации системная читалка продолжает с места сервера.
Контракт обмена — SYNC_SPEC.md: позиция между рендерами переносится как
ДОЛЯ книги cpage/npage (пагинации не совпадают, абсолютные страницы — нет),
штамп свежести — opentime (unix-секунды).

Арбитраж — «самый свежий», те же правила, что у syncReadingStatus main.lua
(сервер ↔ sidecar): допуск ±60 сек на расхождение часов, изменённость —
дельта ≥ 0.5% (0.005), полка двигается только вперёд, «Прочитано» — только
завершённым книгам (правило онгоинга). Sidecar-лег KOReader в автономном
приложении мертва (нет DocSettings), поэтому база здесь — единственный
«локальный» участник синхронизации статуса чтения.

Вызов: app.lua оборачивает AuthorToday.syncReadingStatus — для каждой
скачанной книги, уже проверенной движком плагина, вызывается syncBook.

Ограничения (см. README «Синхронизация прогресса»):
  - если книга открыта в системной читалке прямо сейчас, читалка перезапишет
    нашу запись при закрытии (синк AT во время чтения — гонка, как и в
    pocketbooktools);
  - доля страниц ≈ доля текста только приближённо (±1-2 страницы);
  - cpage = 0 («позиции нет») не принимается и не записывается.
]]

local host = require("host")
local Client = require("AuthorTodayClient")
local Storage = require("AuthorTodayStorage")
local ATUtils = require("ATUtils")

local PB = {}

-- Путь системной базы. PB.db_path — тест/debug-хук: подмена пути до первого
-- вызова (на устройстве всегда умолчание).
local DB_PATH = "/mnt/ext1/system/explorer-3/explorer-3.db"
PB.db_path = nil
local BUSY_TIMEOUT_MS = 2000
local NEWER_TOLERANCE = 60    -- сек, расхождение часов (как в main.lua)
local CHANGED_DELTA = 0.005   -- 0.5%: «с позиции не читали» (как в main.lua)
local FINISHED_FRACTION = 0.98 -- «дочитана» для completed/полки (как в main.lua)
local DEFAULT_NPAGE = 1000     -- npage для INSERT: строку ещё никто не писал

--[[
Устаревшая ли доля устройства после довоза глав (требование пользователя)?
Манифест хранит progress_base { total, percent, read, at } — позицию,
пересчитанную В МОМЕНТ ПОЛУЧЕНИЯ глав («100% старого файла + 20% нового
объёма → ~83%»). Если в базе устройства доля БОЛЬШЕ пересчитанной и её
запись СТАРШЕ базы (читали до пересчёта, файл потом вырос) — устройство
держит долю старого файла; читалка после переразбивки открывает по ней
конец нового файла («прыжок в новые главы»).

Условия (все обязательны):
  - база валидна (total > 0, percent — число);
  - в базе устройства была реальная позиция (fraction > 0);
  - запись базы устройства СТАРШЕ момента пересчёта (db_time < base.at):
    чтение ПОСЛЕ синхронизации даёт db_time > base.at и не трогается;
  - с prev_total (файл вырос): пересчитанная доля fraction * prev_total /
    total меньше устройства на ≥ CHANGED_DELTA (иначе шум);
  - без prev_total (старый контракт): доля базы больше пересчитанной на
    ≥ CHANGED_DELTA, возвращаем base.percent.
Возвращает исправленную долю (0..1) или nil.
]]
function PB.staleDeviceFraction(db_time, db_fraction, base)
    if type(base) ~= "table" then return nil end
    local total = tonumber(base.total)
    local base_percent = tonumber(base.percent)
    local base_at = tonumber(base.at)
    if not total or total <= 0 then return nil end
    if not base_percent or not base_at then return nil end
    local fraction = tonumber(db_fraction)
    local time = tonumber(db_time)
    if not fraction or fraction <= 0 or not time then return nil end
    -- ПЕРЕСЧЁТ ПОСЛЕ ДОВОЗА ГЛАВ (base.prev_total пишет
    -- rescaleProgressAfterBuild, файл ВЫРОС): доля устройства относится к
    -- старому файлу целиком; честная позиция в новом = fraction *
    -- prev_total / total (мера длины одна и та же). Запись должна быть
    -- старше пересчёта (time < base.at): чтение ПОСЛЕ синхронизации
    -- значит, что читалка уже открыла новый файл и её доля честная.
    -- Раньше пересчёт фактически не работал: guard «time >= base.at»
    -- отсекал любое чтение между синками, и старая доля 100% уезжала в
    -- конец выросшего файла — курсор «прыгал» в новые главы (жалоба
    -- 2026-12: после выхода двух глав курсор — «в середине 2-й новой»).
    local prev_total = tonumber(base.prev_total)
    if prev_total and prev_total > 0 and prev_total < total then
        if time >= base_at then return nil end -- новый файл уже читан
        local rescaled = math.min(fraction * prev_total / total, 1)
        -- файл вырос на пару абзацев — не трогаем базу ради шума
        if fraction - rescaled <= CHANGED_DELTA then return nil end
        return rescaled
    end
    if fraction <= base_percent + CHANGED_DELTA then return nil end
    if time >= base_at then return nil end
    if base_percent < 0 or base_percent > 1 then return nil end
    return base_percent
end

--[[ Оценка пагинации нового файла: npage в books_settings принадлежит
СТАРОЙ разбивке (её писала читалка по прежнему файлу), а cpage без
пропорционального npage даёт смещённую позицию у читалок, восстанавливающих
абсолютную страницу. Масштаб — отношение мер длины из progress_base.
nil — пересчёта не было или npage устройства неизвестен. ]]
function PB.npageEstimate(db, base)
    local prev_total = base and tonumber(base.prev_total)
    local total = base and tonumber(base.total)
    if not prev_total or prev_total <= 0 or not total or total <= 0 then
        return nil
    end
    if not db or not db.npage or db.npage <= 0 then return nil end
    local est = math.floor(db.npage * total / prev_total + 0.5)
    if est <= 0 then return nil end
    return est
end

-- ------------------------------------------------------------------
-- Соединение: одно на жизнь приложения, ошибки не фатальны
-- ------------------------------------------------------------------

local db_handle = nil
local db_error = nil

function PB.available()
    -- host.db_open есть в C-хосте (pbdb.c); в тестах/на ПК — мок
    if type(host.db_open) ~= "function" then return false end
    -- база создаётся прошивкой; её отсутствие = нет системной библиотеки
    if type(host.fs_mode) == "function"
        and host.fs_mode(PB.db_path or DB_PATH) ~= "file" then
        return false
    end
    return true
end

function PB._conn()
    if db_error then return nil, db_error end
    if db_handle then return db_handle end
    if not PB.available() then
        db_error = "host.db недоступен"
        return nil, db_error
    end
    local conn, err = host.db_open(PB.db_path or DB_PATH, BUSY_TIMEOUT_MS)
    if not conn then
        db_error = tostring(err or "db_open failed")
        host.log("pb_progress: база не открылась:", db_error)
        return nil, db_error
    end
    db_handle = conn
    return db_handle
end

-- ------------------------------------------------------------------
-- Путь файла -> (папка, имя) тем же алгоритмом, что у pocketbooktools
-- (_getFolderFile): папка = каталог файла БЕЗ хвостового слэша — именно
-- в таком виде каталог лежит в folders.name.
-- ------------------------------------------------------------------

local function folderFile(path)
    if type(path) ~= "string" or path == "" then return nil, nil end
    local dir, file = path:match("^(.*/)([^/]+)$")
    if not dir or file == "" then return nil, nil end
    return dir:sub(1, -2), file
end

-- bookid кешируем на файл: в цикле синхронизации книга встречается один раз,
-- но repeat-сценарии (тесты/повтор) не должны спамить базу. ПРОМАХ НЕ
-- КЕШИРУЕМ: после скачивания файл появляется в базе explorer, когда её
-- догонит сканер (2026-12-25, «скачал — открылось с начала»: закешированное
-- «нет» на всю сессию отменяло повтор добора даже после скана)
local bookid_cache = {}

local function bookId(conn, path)
    local cached = bookid_cache[path]
    if cached ~= nil then return cached or nil end
    local folder, file = folderFile(path)
    if not folder or folder == "" or not file or file == "" then
        return nil
    end
    local rows = host.db_query(conn,
        "SELECT f.book_id FROM files f JOIN folders d ON d.id = f.folder_id"
        .. " WHERE d.name = ? AND f.filename = ? LIMIT 1", folder, file)
    local id = rows and rows[1] and tonumber(rows[1][1]) or nil
    if id then bookid_cache[path] = id end
    return id
end

-- profileid: имя профиля через inkview GetCurrentProfile (dlsym в pbdb.c),
-- на прошивке без профилей/символа — профиль 1 (как в pocketbooktools)
local function profileId(conn)
    if type(host.current_profile) ~= "function" then return 1 end
    local name = host.current_profile()
    if not name or name == "" then return 1 end
    local rows = host.db_query(conn, "SELECT id FROM profiles WHERE name = ? LIMIT 1", name)
    return (rows and rows[1] and tonumber(rows[1][1])) or 1
end

-- ------------------------------------------------------------------
-- Чтение и запись прогресса (контракт SYNC_SPEC.md)
-- ------------------------------------------------------------------

--[[
Позиция файла в books_settings. Возвращает
  { fraction = 0..1, time = opentime, npage = n, completed = 0|1 }
или nil: файла нет в библиотеке, строки нет, cpage = 0 («позиции нет» —
прыгать в начало нельзя) или npage <= 0 (мусорная строка).
]]
function PB.readProgress(conn, path)
    local bookid = bookId(conn, path)
    if not bookid then return nil end
    local rows = host.db_query(conn,
        "SELECT cpage, npage, completed, opentime FROM books_settings"
        .. " WHERE bookid = ? AND profileid = ? LIMIT 1", bookid, profileId(conn))
    if not rows or not rows[1] then return nil end
    local cpage = tonumber(rows[1][1]) or 0
    local npage = tonumber(rows[1][2]) or 0
    local completed = tonumber(rows[1][3]) or 0
    local opentime = tonumber(rows[1][4]) or 0
    if npage <= 0 or cpage <= 0 then return nil end
    return {
        fraction = math.min(cpage / npage, 1),
        time = opentime,
        npage = npage,
        completed = completed,
    }
end

--[[
Записать позицию (доля 0..1) в books_settings. npage_override (число) —
оценка пагинации НОВОГО файла (PB.npageEstimate): пишется и в npage
(UPDATE), чтобы позиция была согласована у любых читалок — и считающих
долю cpage/npage, и восстанавливающих абсолютную страницу. Без override
npage существующей строки НЕ переписывается (сохраняем пагинацию чужого
рендера, меняем только cpage/opentime/completed); если строки нет
(SELECT не нашёл) — INSERT, npage = override или DEFAULT_NPAGE.
opentime — штамп источника позиции (серверное время при усыновлении),
не «сейчас»: по нему арбитрируют все три писателя базы.
Возвращает true | nil, errmsg.
]]
function PB.writeProgress(conn, path, fraction, opentime, npage_override)
    fraction = tonumber(fraction)
    if not fraction or fraction < 0 or fraction > 1 then return nil, "bad fraction" end
    opentime = tonumber(opentime) or os.time()
    local override = tonumber(npage_override)
    override = override and override > 0 and math.floor(override) or nil

    local bookid = bookId(conn, path)
    if not bookid then return nil, "книга не найдена в базе PocketBook" end
    local pid = profileId(conn)

    local existing = host.db_query(conn,
        "SELECT npage FROM books_settings WHERE bookid = ? AND profileid = ? LIMIT 1",
        bookid, pid)
    local npage = (existing and existing[1] and tonumber(existing[1][1])) or 0
    if override then npage = override end
    if npage <= 0 then npage = DEFAULT_NPAGE end

    local cpage = math.floor(fraction * npage + 0.5)
    if fraction > 0 and cpage == 0 then cpage = 1 end
    if cpage > npage then cpage = npage end
    local completed = fraction >= FINISHED_FRACTION and 1 or 0

    if existing and existing[1] then
        local changes
        if override then
            changes = host.db_exec(conn,
                "UPDATE books_settings SET cpage = ?, npage = ?,"
                .. " completed = ?, opentime = ?"
                .. " WHERE bookid = ? AND profileid = ?",
                cpage, npage, completed, opentime, bookid, pid)
        else
            changes = host.db_exec(conn,
                "UPDATE books_settings SET cpage = ?, completed = ?, opentime = ?"
                .. " WHERE bookid = ? AND profileid = ?",
                cpage, completed, opentime, bookid, pid)
        end
        if not changes then return nil, "UPDATE books_settings failed" end
        return true
    end

    local changes = host.db_exec(conn,
        "INSERT INTO books_settings (bookid, profileid, cpage, npage, completed, opentime)"
        .. " VALUES (?, ?, ?, ?, ?, ?)",
        bookid, pid, cpage, npage, completed, opentime)
    if not changes then return nil, "INSERT books_settings failed" end
    return true
end

function PB.resetCache()
    bookid_cache = {}
    db_error = nil
end

-- ------------------------------------------------------------------
-- Двусторонняя синхронизация одной книги (сервер ↔ books_settings)
-- ------------------------------------------------------------------

--[[
Двусторонний мост для одной скачанной книги. Вызывается из обёртки
syncReadingStatus в app.lua — ПОСЛЕ движка плагина (он обрабатывает
сервер ↔ sidecar, в автономном приложении эта лег мертва, но ничего
не ломает). ctx:
  { work_id, details, path, lib_work,
    client?, storage? } — подмена клиента/хранилища для тестов.

Возвращает запись для журнала { pushed = bool, adopted = bool } или nil.
]]
function PB.syncBook(ctx)
    ctx = ctx or {}
    local client = ctx.client or Client
    local storage = ctx.storage or Storage
    local work_id = ctx.work_id
    local details = ctx.details or {}
    local path = ctx.path
    local lib_work = ctx.lib_work or {}

    if not work_id or type(path) ~= "string" or path == "" then return nil end
    if not storage:read("pb_sync_progress", true) then return nil end
    local conn = PB._conn()
    if not conn then return nil end

    local chapters = details.chapters
    local server_read_time = lib_work.lastReadTime
        and ATUtils.parseIsoDate(lib_work.lastReadTime) or nil
    -- доля книги по серверной позиции: та же формула textLength, что и у
    -- WorkProgress на сервере (ATUtils.progressForChapter)
    local server_fraction = (lib_work.lastChapterId ~= nil and chapters)
        and ATUtils.progressForChapter(chapters, lib_work.lastChapterId,
            lib_work.lastChapterProgress) or nil
    local server_source = lib_work.lastReadTime and "library-diff" or nil

    -- Инцидент PB632, узел 1: библиотечный дифф — НЕ единственный источник
    -- серверной позиции. Если книги в диффе нет (устаревший
    -- library_api_sync: любой прошлый синк двигает штамп вперёд, а чтение
    -- на телефоне могло случиться позже), server_read_time пуст и
    -- устройство выигрывает по умолчанию — «начальная» строка чужого
    -- рендера уезжает на сервер. Добираем позицию прямым запросом
    -- reading-progress; снимок может быть кэшированным (устаревание до
    -- нескольких минут — PB632/узел 4), поэтому источник пишем в журнал:
    -- расхождение «строка ≠ сервер» после усыновления — повод проверить
    -- свежесть снимка.
    if not server_read_time then
        local rp = type(client.getReadingProgress) == "function"
            and client:getReadingProgress("2000-01-01T00:00:00Z") or nil
        if type(rp) == "table" and rp.ok and type(rp.progress) == "table" then
            local at = rp.progress[tostring(work_id)] or rp.progress[work_id]
            if type(at) == "table" and at.lastReadTime then
                server_read_time = ATUtils.parseIsoDate(at.lastReadTime)
                server_fraction = (at.chapterId ~= nil and chapters)
                    and ATUtils.progressForChapter(chapters, at.chapterId,
                        at.chapterProgress) or nil
                server_source = "reading-progress"
            end
        end
    end

    -- «уже отправлено» — свои счётчики (у движка плагина свои, sidecar-ные).
    -- Штамп отправки не нужен для арбитража: у записи базы всегда есть
    -- opentime, а от повторной отправки неизменившейся позиции защищает
    -- дельта CHANGED_DELTA. Храним отдельным ключом настроек, а не в
    -- манифесте книги: мост обязан работать и для книг, которых в манифесте
    -- нет (setWorkSetting молча игнорирует их).
    local pushed_store = storage:read("pb_progress_pushed") or {}
    local pushed_percent = tonumber(pushed_store[tostring(work_id)])
    local result = { pushed = false, adopted = false }
    local new_pushed = nil
    -- Недоданное усыновление (см. блок 0a): серверная позиция, которую не
    -- удалось записать в базу, пока сканер explorer не проиндексировал файл
    local pending_store = storage:read("pb_progress_pending_adopt") or {}
    local pending = pending_store[tostring(work_id)]
    local pending_changed = false
    local function pending_set(value)
        local key = tostring(work_id)
        if value == nil then
            if pending_store[key] ~= nil then
                pending_store[key] = nil
                pending_changed = true
            end
        else
            pending_store[key] = value
            pending_changed = true
        end
    end

    local db = PB.readProgress(conn, path)
    -- причина, по которой пуш на сервер не состоялся (для журнала).
    -- Инцидент PB632, узел 3: «нет позиции» склеивала разные случаи —
    -- файл ещё не просканирован explorer'ом (гонка скачивания, запись
    -- откладывается до следующего синка) и строка без позиции (ридер ещё
    -- не открывал файл). Разводим честно: по первому лог видно, что
    -- синхронизацию надо ПОВТОРИТЬ после скана.
    local skip_reason
    if not db then
        if bookId(conn, path) then
            skip_reason = "строки books_settings нет или cpage=0 (файл не открыт читалкой)"
        else
            skip_reason = "файла ещё нет в базе explorer (скан не догнал скачивание) — повторить синхронизацию"
        end
    end

    -- ------------------------------------------------------------------
    -- 0. Пересчёт после довоза глав (требование пользователя): манифест
    --    хранит progress_base — позицию, пересчитанную В МОМЕНТ ПОЛУЧЕНИЯ
    --    глав. Доля в базе устройства, записанная ДО пересчёта (100% старого
    --    файла), устарела — исправляем её до пересчитанной, иначе на сервер
    --    уйдут вечные 100% (см. PB.staleDeviceFraction).
    -- ------------------------------------------------------------------
    local manifest = nil
    if type(storage.getWork) == "function" then
        manifest = storage:getWork(tostring(work_id))
    end
    local corrected = nil
    if db then
        corrected = PB.staleDeviceFraction(db.time, db.fraction,
            manifest and manifest.progress_base or nil)
        if corrected ~= nil then
            -- npage масштабируем пропорционально росту файла: у читалок с
            -- абсолютной страницей несоответствие cpage/npage = смещение
            local npage_est = PB.npageEstimate(db,
                manifest and manifest.progress_base or nil)
            local ok, err = PB.writeProgress(conn, path, corrected, os.time(),
                npage_est)
            if ok then
                db = PB.readProgress(conn, path) or db
                result.rescaled = corrected
            else
                host.log("pb_progress: не удалось записать пересчитанную долю:",
                    tostring(err), path)
            end
        end
    end

    -- ------------------------------------------------------------------
    -- 0a. Добор недоданного усыновления (фикс «скачал — открылось с
    --     начала», 2026-12-25, work 536391). Если при скачивании позицию
    --     сервера не удалось записать (файла ещё нет в базе explorer —
    --     скан не догнал), читалка, открывшая книгу до добора, пишет
    --     «начальную» строку: доля ~0, opentime свежий. Формально она
    --     «свежее сервера» — по правилу «самое свежее» такая строка
    --     уехала бы на сервер и затёрла чтение с телефона. Доля
    --     <= CHANGED_DELTA («с позиции не читали») считается артефактом
    --     открытия — перезаписываем серверной позицией. Если устройство
    --     реально читало с начала (>= CHANGED_DELTA) — метка снимается,
    --     работает честный арбитраж («перечитывание» уходит на сервер).
    -- ------------------------------------------------------------------
    if pending and db and db.fraction <= CHANGED_DELTA
        and server_fraction and server_read_time
        and db.time and db.time + NEWER_TOLERANCE >= server_read_time then
        local ok, err = PB.writeProgress(conn, path, server_fraction,
            server_read_time,
            PB.npageEstimate(db, manifest and manifest.progress_base or nil))
        if ok then
            db = PB.readProgress(conn, path) or db
            result.adopted = true
            -- сервер уже знает эту позицию: помечаем «отправленной»,
            -- чтобы направление 1 не отправило её обратно
            new_pushed = { percent = server_fraction, at = server_read_time }
            pending_set(nil)
        else
            host.log("pb_progress: добор усыновления не удался:",
                tostring(err), path)
        end
    elseif pending and db and db.fraction > CHANGED_DELTA then
        pending_set(nil) -- устройство реально читало с начала — арбитраж как обычно
    end

    -- ------------------------------------------------------------------
    -- 1. Устройство прочитало свежее сервера → позицию базы на сервер.
    --    Источник записи в базе: системная читалка и/или KOReader
    --    (pocketbooktools) — оба пишут opentime = момент чтения.
    --    adopt_only (добор перед открытием книги) пушит НЕЛЬЗЯ: читалка
    --    ещё не стартовала, и её «начальная» строка могла бы затереть
    --    позицию сервера. И когда в этом прогоне уже усыновили позицию
    --    сервера (0a/направление 2) — она и так на сервере, пуш вернул бы
    --    только что принятую позицию обратно (эхо).
    -- ------------------------------------------------------------------
    if db and db.fraction > 0 and not ctx.adopt_only and not result.adopted then
        local device_newer
        if server_read_time then
            device_newer = db.time + NEWER_TOLERANCE >= server_read_time
        else
            device_newer = true -- серверной позиции не знаем вовсе
        end
        local changed = pushed_percent == nil
            or math.abs(db.fraction - pushed_percent) >= CHANGED_DELTA
        -- Правило арбитража — выигрывает САМАЯ СВЕЖАЯ позиция, включая
        -- откат к началу (перечитывание): свежая запись базы уходит на
        -- сервер как есть. Инцидент PB632 закрывается не запретом отката,
        -- а тем, что обе стороны теперь известны (fallback reading-progress
        -- выше): старая строка проигрывает свежему серверу по opentime и
        -- лечится усыновлением, а не попадает на сервер.
        if pending and db.fraction <= CHANGED_DELTA then
            skip_reason = "начальная строка после недоданного усыновления —"
                .. " не отправляем (добор при следующем синке/открытии)"
        elseif not device_newer then
            skip_reason = "сервер свежее устройства (дельта часов > 60 сек)"
        elseif not changed then
            skip_reason = string.format(
                "позиция не изменилась с прошлой отправки (fraction=%.3f, pushed=%s)",
                db.fraction,
                pushed_percent and string.format("%.3f", pushed_percent) or "nil")
        else
            -- БЕЗ «and ... or»: idiom обрезал бы второй результат
            -- (проценты внутри главы)
            local index, chapter_percent
            if chapters then
                index, chapter_percent = ATUtils.chapterForProgress(chapters, db.fraction)
            end
            if not index then
                skip_reason = chapters
                    and "позиция не отображается на список глав"
                    or "нет списка глав (details.chapters)"
            else
                local chapter = chapters[index]
                -- Фикс «залипшего» прогресса: результат отправки проверяется.
                -- Раньше неудачный POST всё равно помечал позицию отправленной
                -- (pb_progress_pushed), и она не ретраилась, пока доля не
                -- сдвинется на 0.5% книги.
                local push_result = client:updateProgress(
                    work_id, chapter.id, db.fraction, chapter_percent or 0)
                if type(push_result) == "table" and push_result.ok then
                    result.pushed = true
                    new_pushed = { percent = db.fraction, at = os.time() }
                    -- Полка — те же правила, что в syncReadingStatus: «Прочитано»
                    -- только завершённым книгам (правило онгоинга), полка не
                    -- откатывается.
                    local is_finished = details.isFinished
                    if is_finished == nil then is_finished = lib_work.isFinished end
                    local current_state = lib_work.inLibraryState
                    if db.fraction >= FINISHED_FRACTION and is_finished == true then
                        if current_state ~= "Finished" then
                            client:setLibraryState({ work_id }, "Finished")
                        end
                    elseif current_state ~= "Reading" and current_state ~= "Finished" then
                        client:setLibraryState({ work_id }, "Reading")
                    end
                else
                    skip_reason = "update-progress не отправлен: "
                        .. tostring(type(push_result) == "table"
                            and push_result.error or push_result)
                    host.log("pb_progress:", tostring(work_id), skip_reason)
                end
            end
        end
    end

    -- ------------------------------------------------------------------
    -- 2. Сервер прочитан свежее устройства → позицию сервера в базу.
    --    opentime = серверный штамп: по нему читалки и следующий прогон
    --    видят, когда позиция стала актуальной.
    -- ------------------------------------------------------------------
    if server_fraction and server_read_time then
        local device_newer = db and db.time and (db.time + NEWER_TOLERANCE >= server_read_time)
        if not device_newer then
            local same = db and math.abs(server_fraction - db.fraction) < CHANGED_DELTA
            if not same then
                local ok, err = PB.writeProgress(conn, path, server_fraction,
                    server_read_time,
                    PB.npageEstimate(db, manifest and manifest.progress_base or nil))
                if ok then
                    result.adopted = true
                    -- сервер уже знает эту позицию: помечаем «отправленной»,
                    -- чтобы направление 1 не отправило её обратно на сервер
                    new_pushed = { percent = server_fraction, at = server_read_time }
                    pending_set(nil)
                else
                    host.log("pb_progress: запись позиции не удалась:",
                        tostring(err), path)
                    if tostring(err):find("не найдена в базе", 1, true) then
                        -- гонка скачивания и скана: файл появится в базе,
                        -- когда сканер догонит; до добора «начальную» строку
                        -- читалки на сервер не пускает блок 0a
                        pending_set({ percent = server_fraction, at = os.time() })
                    end
                end
            end
        end
    end

    if new_pushed then
        pushed_store[tostring(work_id)] = new_pushed.percent
        storage:write("pb_progress_pushed", pushed_store)
    end
    if pending_changed then
        storage:write("pb_progress_pending_adopt", pending_store)
    end
    -- база расчёта позиции в манифесте: держим её равной фактической позиции
    -- устройства после этого прогона (отправили/усыновили/исправили) —
    -- следующий пересчёт после довоза глав масштабирует от свежей точки
    if manifest and type(manifest.progress_base) == "table"
        and (result.pushed or result.adopted or corrected ~= nil) then
        local total = tonumber(manifest.progress_base.total)
        local final_fraction = result.adopted and server_fraction
            or (db and db.fraction) or nil
        if total and total > 0 and final_fraction and final_fraction > 0 then
            if final_fraction > 1 then final_fraction = 1 end
            manifest.progress_base.percent = final_fraction
            manifest.progress_base.read = final_fraction * total
            manifest.progress_base.at = os.time()
            if type(storage.saveWork) == "function" then
                storage:saveWork(manifest, true)
            end
        end
    end
    -- Диагностика «молчаливых» пропусков: без этой строки журнал не отвечает
    -- на вопрос «почему позиция этой книги не ушла на сервер».
    -- Телеметрия арбитража (инцидент PB632, узел 5): в каждой строке
    -- решения — обе стороны и источник серверных данных, чтобы «почему
    -- так» читалось из одного лога.
    local arb_info = string.format(
        "[сервер=%s источник=%s устройство=%s]",
        server_fraction and string.format("%.3f@%s", server_fraction,
            tostring(server_read_time)) or "нет",
        server_source or "нет",
        db and string.format("%.3f@%s", db.fraction, tostring(db.time)) or "нет")
    if not result.pushed and not result.adopted and skip_reason then
        host.log("pb_progress:", tostring(work_id), "skip:", skip_reason, arb_info)
    end
    if result.pushed or result.adopted then
        local parts = { "pb_progress:", tostring(work_id) }
        if result.pushed then
            parts[#parts + 1] = string.format("pushed %.3f", (db and db.fraction) or 0)
        end
        if result.adopted then
            parts[#parts + 1] = string.format("adopted %.3f", server_fraction or 0)
        end
        parts[#parts + 1] = arb_info
        host.log(unpack(parts))
    end
    return result
end

-- ------------------------------------------------------------------
-- Добор серверной позиции ПЕРЕД открытием книги
-- ------------------------------------------------------------------

-- Запись манифеста по пути файла (открытие знает только путь).
local function manifestForPath(storage, path)
    if type(storage.listWorks) ~= "function" then return nil end
    for _, work in ipairs(storage:listWorks()) do
        if work.path == path then return work end
    end
    return nil
end

--[[
Добор серверной позиции перед стартом читалки (фикс «скачал — открылось
с начала», 2026-12-25, work 536391). Усыновление при синхронизации не
состоялось, пока сканер explorer не проиндексировал свежий файл; окно до
следующего синка пользователь закрыл открытием — и получил начало книги,
а «начальная» строка читалки затем уехала бы на сервер. Здесь, ДО
host.open_book (читалка ещё не стартовала и ничего не перезапишет),
записываем серверную позицию в books_settings.

lib_work берётся из кеша библиотеки (lastReadTime/lastChapterId), длины
глав — из API getWorkDetails (в манифесте chapters пуст; meta.json хранит
длины без порядка сервера, а доля считается по порядку). Один запрос; без
сети или без данных книга молча открывается как раньше — добор повторится
при следующей синхронизации (метка pending защищает позицию сервера).
]]
function PB.adoptBeforeOpen(path)
    if type(path) ~= "string" or path == "" then return nil end
    local manifest = manifestForPath(Storage, path)
    if not manifest or not manifest.id then return nil end
    local work_id = tostring(manifest.id)
    local lib_work = {}
    local cache = Storage:read("library_cache")
    if cache and type(cache.works) == "table" then
        for _, work in ipairs(cache.works) do
            if tostring(work.id) == work_id then lib_work = work break end
        end
    end
    local details
    pcall(function()
        local result = Client:getWorkDetails(manifest.id)
        if type(result) == "table" and result.ok then details = result.details end
    end)
    if not details then
        host.log("pb_progress: добор перед открытием отменён —",
            "детали книги недоступны (сеть?), повтор при синхронизации")
        return nil
    end
    return PB.syncBook({ work_id = work_id, path = path, details = details,
        lib_work = lib_work, adopt_only = true })
end

return PB
