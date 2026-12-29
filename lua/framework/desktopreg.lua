--[[
desktopreg.lua — саморегистрация Rus.Library в конфиге рабочего стола
PocketBook (<накопитель>/system/config/desktop/view.json).

Зачем: без записи в view.json пользовательское приложение показывается
на рабочем столе системным именем и без своей иконки (либо не показывается
вовсе). Формат конфига — прошивка 6.x, «version»: "8": таблица
"applications" — ключи "PB_*" (системные приложения) и "U_*"
(пользовательские: обязательны path и title; icon — путь к bmp или имя
иконки темы), "view"."groups" — группы ярлыков рабочего стола. Формат
подтверждён образцом конфига с устройства пользователя
(D:\system\config\desktop\view.json — это /mnt/ext1/system/config/desktop/view.json).

Что делает ensure_registered():
  1) находит накопитель по exec_dir приложения (…/applications/<имя> →
     корень накопителя; не похоже на applications/<имя> — умолчание
     /mnt/ext1, как у всей раскладки пакета);
  2) читает и разбирает JSON (jsonparse — чистый Lua, работает и на ПК в
     тестах). БИТЫЙ файл не трогает: чинить чужой конфиг «перепишу как
     думаю» нельзя — только журнал;
  3) записи U_RusLibrary нет или она устарела (другой path/title/icon/
     focused_icon) — добавляет/обновляет (миграция старого формата тоже
     отсюда). Перед ПЕРВОЙ записью оригинал копируется в
     view.json.backup-ruslibrary (ровно один раз: повторные запуски не
     затирают бэкап своей «свежей» версией);
  4) если ни одна группа "view"."groups" не ссылается на U_RusLibrary —
     дописывает приложение в первую группу (обычно «@General»);
  5) ПРОВЕРЯЕТ результат перечитыванием файла с диска: запись обязана
     декодироваться с нужным path. Не сошлось — возвращает файл из
     памяти (байты до правки) и пишет ошибку в журнал;
  6) system/bin/ruslibrary.app — запасной вход для прошивок БЕЗ
     «плиточного» десктопа (v15 не возит его в ZIP). Прошивка с view.json
     показывает в меню приложений и applications/*.app, и
     system/bin/*.app — второй вход там дубль. Поэтому: view.json НЕ БЫЛО
     (прошивка без десктопа) — создаём system/bin-вход сами
     (mkdir/chmod через os.execute); плиточный десктоп ПОДТВЕРЖДЁН
     (в конфиге есть ссылки PB_* на приложения прошивки — в applications
     или в ярлыках групп) — наш system/bin-файл лишний и удаляется, но
     ТОЛЬКО если его содержимое — ровно наш скрипт (из v14 ZIP или
     созданный нами). Чужой/изменённый файл не трогаем.
Регистрация идемпотентна и тиха: при уже верной записи ни один байт
конфига не переписывается.

На рабочем столе имя/иконка появятся после перезапуска прошивки (десктоп
читает view.json при старте, перечитывать его из работающего приложения
нечем) — об этом приложение говорит один раз сообщением при первой
регистрации (см. app.lua).
]]

local M = {}

-- Тестовые крюки (как PB.db_path в pb_progress.lua): подмена пути/каталога
-- ДО первого вызова. На устройстве всегда умолчания.
M.exec_dir_override = nil
M.view_json_path_override = nil
M.system_bin_path_override = nil

local APP_KEY = "U_RusLibrary"
local APP_TITLE = "Rus.Library"
local DEFAULT_ROOT = "/mnt/ext1"

-- Формат записи — из РАБОЧЕГО образца пользователя (плитка стартует).
-- path — АБСОЛЮТНЫЙ: живой прогон 2026-12-23 (видео с устройства) —
-- запись с относительным path («applications/ruslibrary.app») прошивка
-- читает (плитка с именем и нашей иконкой появляется), но ПО ЗАПУСКУ
-- относительный path не резолвит: тап, дефолтная иконка — и возврат на
-- стол; лога нет, т.е. приложение даже не стартовало (из меню
-- «Приложения» тот же лаунчер запускается). У KOReader на том же
-- поколении устройств path в view.json тоже абсолютный
-- (jjrrw174/PocketBook-Desktop-and-App-Customizations).
-- Иконки — ОТНОСИТЕЛЬНЫЕ (от корня накопителя с конфигом): именно так в
-- рабочем образце пользователя и в примерах _comment самого view.json
-- (форма «object path»: { "path": "applications/icons/…bmp" }).
-- focused_icon ОБЯЗАТЕЛЕН: без него прошивка при тапе рисует дефолтную
-- иконку из темы («моргает дефолтом»), хотя обычная icon — наша.
-- Порядок ключей записи — как в рабочем образце: focused_icon, path,
-- icon, title; писатель encode() сериализует таблицу с метатаблицей
-- __entry ровно в этом порядке.
-- Вход пакета: лаунчер applications/ruslibrary.app (pbapp.sh — выбор
-- payload по float-ABI); icon — наша иконка задачи, focused_icon — её
-- инвертированная копия (стиль «нажатой» плитки: светлый фон → тёмный,
-- рисунок → светлый; тот же приём в паре koreader.bmp / _f.bmp у
-- KOReader). Обе иконки обязаны быть в ZIP (Makefile/workflow).
local ENTRY_KEY_ORDER = { "focused_icon", "path", "icon", "title" }

local function app_entry(root)
    local dir = "applications/ruslibrary"
    return setmetatable({
        focused_icon = { path = dir .. "/icon_focused.bmp" },
        path = root .. "/applications/ruslibrary.app",
        icon = { path = dir .. "/icon.bmp" },
        title = APP_TITLE,
    }, { __entry = ENTRY_KEY_ORDER })
end

local host = require("host")

-- Корень накопителя: exec_dir = …/applications/ruslibrary → срезаем два
-- сегмента. Не похоже на пакетную раскладку (запуск вручную из другого
-- места, тесты) — умолчание /mnt/ext1.
local function storage_root()
    local exec = M.exec_dir_override
    if not exec and type(host.exec_dir) == "function" then
        exec = host.exec_dir()
    end
    exec = tostring(exec or "")
    local root = exec:match("^(.*)/applications/[^/]+$")
    if root and root ~= "" then return root end
    return DEFAULT_ROOT
end

function M.view_json_path()
    if M.view_json_path_override then return M.view_json_path_override end
    return storage_root() .. "/system/config/desktop/view.json"
end

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

local function write_file(path, data)
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(data)
    f:close()
    return true
end

-- system/bin-вход: содержимое — ровно скрипт из v14 ZIP
-- (host/pbapp-system.sh, бит-в-бит: и созданный нами, и оставшийся от
-- старой установки файл неотличим — это и есть признак «наш» при уборке).
-- Длинная строка начинается с перевода строки: Lua его съедает, байты
-- совпадают с файлом (в конце "$@"\n).
-- Long-bracket тянет переводы строк БАЙТАМИ из исходника: из CRLF-копии
-- desktopreg.lua (Windows поверх без пере-чекейта после .gitattributes)
-- шим вышел бы CRLF — а прошивка исполняет sh только с LF (shebang
-- «#!/bin/sh\r» не находится). Нормализация при определении — шим всегда
-- LF; gsub в скобках — один результат, без счётчика.
local SYSTEM_BIN_BODY = ([[
#!/bin/sh
# system/bin-вход universal-пакета Rus.Library (как system_koreader.app у
# KOReader: system/bin/koreader.app -> applications/koreader.app). Прошивка
# показывает в меню приложений и system/bin/*.app, и applications/*.app —
# оба входа ведут в один лаунчер.
exec /mnt/ext1/applications/ruslibrary.app "$@"
]]):gsub("\r", "")

function M.system_bin_path()
    if M.system_bin_path_override then return M.system_bin_path_override end
    return storage_root() .. "/system/bin/ruslibrary.app"
end

-- Для нестандартного корня — тот же скрипт с переписанным путём (на
-- устройстве root == /mnt/ext1 → байты совпадают с SYSTEM_BIN_BODY).
local function system_bin_body(root)
    if root == DEFAULT_ROOT then return SYSTEM_BIN_BODY end
    return (SYSTEM_BIN_BODY:gsub("/mnt/ext1/applications/ruslibrary%.app",
        root .. "/applications/ruslibrary.app"))
end

local function is_our_system_bin(data)
    -- По LF-нормализованным байтам: CRLF-шим от старой установки (исходник
    -- desktopreg был в CR LF до рантайм-гварда) тоже «наш» — при
    -- подтверждённом десктопе удалится, а не останется мёртвым входом.
    data = (data:gsub("\r", ""))
    return data == SYSTEM_BIN_BODY
        or data == system_bin_body(storage_root())
end

-- Создать system/bin-вход (прошивка без view.json). Best-effort: неудача
-- не валит регистрацию — это лишь дополнительный вход в меню приложений.
local function create_system_bin()
    local path = M.system_bin_path()
    local data = read_file(path)
    if data ~= nil then
        if is_our_system_bin(data) then return true end
        host.log("desktopreg: system/bin занят чужим файлом — не трогаю: "
            .. path)
        return false
    end
    local dir = path:match("^(.*)/[^/]+$") or "."
    os.execute("mkdir -p '" .. dir .. "'")
    if not write_file(path, system_bin_body(storage_root())) then
        host.log("desktopreg: system/bin вход не записался: " .. path)
        return false
    end
    os.execute("chmod 755 '" .. path .. "'")
    host.log("desktopreg: создан system/bin вход (view.json у прошивки не "
        .. "было): " .. path)
    return true
end

-- Убрать наш system/bin-вход (плиточный десктоп подтверждён записями PB_*
-- в конфиге). Удаляем только байт-в-бит свой скрипт; чужой — журнал и нет.
local function remove_system_bin()
    local path = M.system_bin_path()
    local data = read_file(path)
    if data == nil then return true end
    if not is_our_system_bin(data) then
        host.log("desktopreg: system/bin файл не наш — не трогаю: " .. path)
        return false
    end
    os.remove(path)
    host.log("desktopreg: лишний system/bin вход удалён (десктоп есть): "
        .. path)
    return true
end

-- Плиточный десктоп подтверждён: в конфиге есть ссылки на приложения
-- прошивки PB_* — в таблице applications ИЛИ в ярлыках групп. (В реальном
-- view.json 6.x applications содержит только _comment и пользовательские
-- U_* — имена PB_* перечислены в группах; наш минимальный конфиг не имеет
-- ни того ни другого, поэтому freshly-созданный нами файл старую прошивку
-- не «докажет».)
local function firmware_desktop_confirmed(config)
    local apps = type(config) == "table" and config.applications
    if type(apps) == "table" then
        for key in pairs(apps) do
            if type(key) == "string" and key:find("^PB_") then return true end
        end
    end
    local view = type(config) == "table" and config.view
    local groups = type(view) == "table" and view.groups
    if type(groups) ~= "table" then return false end
    for _, group in ipairs(groups) do
        local gapps = type(group) == "table" and group.apps
        if type(gapps) == "table" then
            for _, key in ipairs(gapps) do
                if type(key) == "string" and key:find("^PB_") then
                    return true
                end
            end
        end
    end
    return false
end

-- Наша запись в формате конфига: path и title (обязательны), icon и
-- focused_icon — объекты { path } (форма «object path» из _comment
-- самого view.json), пути иконок — относительные. visible не пишем —
-- по умолчанию "1".
local function our_entry()
    return app_entry(storage_root())
end

-- Запись верна (идемпотентный случай): path, title, icon и focused_icon
-- совпадают с текущим форматом. Старая запись (относительные пути,
-- нет focused_icon) НЕ совпадает → «updated» → перезаписывается при
-- первом запуске новой версии.
local function entry_matches(entry, root)
    local want = app_entry(root)
    return type(entry) == "table"
        and entry.path == want.path
        and entry.title == want.title
        and type(entry.icon) == "table" and entry.icon.path == want.icon.path
        and type(entry.focused_icon) == "table"
        and entry.focused_icon.path == want.focused_icon.path
end

-- Группа, в которую допишем ярлык: первая из "view"."groups" (обычно
-- «@General»). nil — групп нет вовсе (конфиг без view — валидно).
local function first_group(config)
    local view = config and config.view
    if type(view) ~= "table" then return nil end
    local groups = view.groups
    if type(groups) ~= "table" or type(groups[1]) ~= "table" then return nil end
    return groups[1]
end

local function referenced_by_any_group(config)
    local view = config and config.view
    local groups = type(view) == "table" and view.groups
    if type(groups) ~= "table" then return false end
    for _, group in ipairs(groups) do
        local apps = type(group) == "table" and group.apps
        if type(apps) == "table" then
            for _, key in ipairs(apps) do
                if key == APP_KEY then return true end
            end
        end
    end
    return false
end

--[[
Вся регистрация одним входом. Возвращает
  { status = "ok" | "registered" | "updated" | "absent" | "corrupt" | "error",
    message = string? }
  ok         — запись уже верна, файл не переписывался;
  registered — записи не было, добавили (первая регистрация, есть бэкап);
  updated    — запись была, но stale (другой path/title/icon/focused_icon)
               — обновили;
  absent     — файла нет: создали минимальный с одним приложением;
  corrupt    — файл не декодируется: НЕ тронут;
  error      — запись/проверка не удались, файл откатен (или не создан).
]]
function M.ensure_registered()
    local path = M.view_json_path()
    local root = storage_root()
    local original = read_file(path)

    if original == nil then
        -- Конфига нет: прошивка его ещё не создавала. Собираем минимальный
        -- валидный (тот же формат «version 8») с одним нашим приложением.
        local config = {
            version = "8",
            applications = { [APP_KEY] = our_entry() },
            view = {
                groups = {
                    { title = "@General", sort = "title",
                      apps = { APP_KEY } },
                },
            },
        }
        local text = M.encode(config)
        if not text then
            return { status = "error", message = "encode failed (минимальный конфиг)" }
        end
        if not write_file(path, text) then
            return { status = "error", message = "write failed: " .. path }
        end
        local check = M.verify(path)
        if check then
            -- прошивки без view.json = без плиточного десктопа: fallback
            create_system_bin()
            return { status = "absent" }
        end
        -- не подтвердилось — не оставляем полусозданный файл
        pcall(os.remove, path)
        return { status = "error", message = "verify после создания не прошёл" }
    end

    local json = require("jsonparse")
    local config = json.decode(original)
    if type(config) ~= "table" then
        host.log("desktopreg: view.json не декодируется — НЕ трогаю ("
            .. path .. ")")
        return { status = "corrupt",
            message = "view.json не декодируется, файл не изменён" }
    end

    if type(config.applications) ~= "table" then config.applications = {} end
    local current = config.applications[APP_KEY]
    local status
    if entry_matches(current, root) then
        -- идемпотентный случай: байт в файл не пишем
        local group_ok = true
        local view = config.view
        local groups = type(view) == "table" and view.groups
        -- верной записи достаточно, только если ярлык где-то виден (или
        -- групп нет вовсе — тогда desktop сам решает, что показывать)
        if type(groups) == "table" and #groups > 0 then
            group_ok = referenced_by_any_group(config)
        end
        if group_ok then
            if firmware_desktop_confirmed(config) then remove_system_bin() end
            return { status = "ok" }
        end
        status = "updated"
    elseif type(current) ~= "table" then
        status = "registered"
    else
        status = "updated"
    end

    local entry = our_entry()
    -- Диагностика «дефолтной иконки»: файлы иконок обязаны существовать —
    -- иначе прошивка покажет дефолт, и это будет видно только в журнале.
    -- Пути иконок в записи ОТНОСИТЕЛЬНЫЕ — на диск смотрим от корня.
    for _, icon in ipairs({ entry.icon.path, entry.focused_icon.path }) do
        local disk = icon:sub(1, 1) == "/" and icon or root .. "/" .. icon
        if read_file(disk) == nil then
            host.log("desktopreg: иконки нет на диске: " .. tostring(disk)
                .. " — десктоп покажет дефолтную")
        end
    end
    config.applications[APP_KEY] = entry
    local group = first_group(config)
    if group and not referenced_by_any_group(config) then
        local apps = group.apps
        if type(apps) ~= "table" then apps = {} group.apps = apps end
        apps[#apps + 1] = APP_KEY
    end

    local text = M.encode(config)
    if not text then
        return { status = "error", message = "encode: " .. tostring(text) }
    end

    -- бэкап — один раз, только исходника (первая регистрация); повторные
    -- правки бэкап не затирают: он нужен от НАЧАЛЬНОГО состояния
    local backup_path = path .. ".backup-ruslibrary"
    if status == "registered" and read_file(backup_path) == nil then
        if not write_file(backup_path, original) then
            host.log("desktopreg: бэкап не записался — правку отменяю")
            return { status = "error", message = "бэкап не записался: " .. backup_path }
        end
    end

    -- атомарно: tmp в том же каталоге + rename
    local tmp_path = path .. ".tmp-ruslibrary"
    if not write_file(tmp_path, text) then
        return { status = "error", message = "tmp write failed: " .. tmp_path }
    end
    if not os.rename(tmp_path, path) then
        pcall(os.remove, tmp_path)
        return { status = "error", message = "rename failed: " .. tmp_path }
    end

    if M.verify(path) then
        if firmware_desktop_confirmed(config) then remove_system_bin() end
        return { status = status }
    end
    -- перечитанное не совпало — откат к исходным байтам
    write_file(path, original)
    host.log("desktopreg: ПРОВЕРКА после записи не прошла — файл откатен")
    return { status = "error", message = "verify после записи не прошёл, файл откатен" }
end

-- Проверка наличия себя: перечитать файл с диска и декодировать запись.
function M.verify(path)
    path = path or M.view_json_path()
    local data = read_file(path)
    if not data then return false end
    local json = require("jsonparse")
    local config = json.decode(data)
    local entry = type(config) == "table" and config.applications
    return entry_matches(type(entry) == "table" and entry[APP_KEY] or nil,
        storage_root())
end

-- ------------------------------------------------------------------
-- Запись конфига байтами прошивки. Формат — рабочий образец с устройства
-- пользователя (и view.json KOReader того же поколения устройств,
-- jjrrw174/PocketBook-Desktop-and-App-Customizations):
--   * ТОЛЬКО LF: сырое \r в файл не попадает никогда (пользователь 2026-12-23:
--     конфиг с CR LF прошивка не принимает); \r внутри строковых значений
--     уходит «\r»-последовательностью — экранирование делает jsonparse;
--   * отступ — табуляция, члены «"ключ": значение», файл кончается «}\n»;
--   * «object path» ({ "path": … }) — однострочники, как в _comment;
--   * массивы объектов — со слитной «[{» (как «groups» в образце),
--     массивы скаляров — по элементу на строку, пустой массив — «[]»;
--   * ключи нашей записи (метатаблица __entry) — в порядке рабочего
--     образца (focused_icon, path, icon, title); прочие объекты — по
--     алфавиту: байты детерминированы, повторная правка даёт тот же файл.
-- jsonparse остаётся кодеком DECODE (verify) и экранирования скаляров —
-- раскладку байтов конфига он не задаёт (там компактный однострочник).
-- ------------------------------------------------------------------

local function scalar_json(value)
    local json = require("jsonparse")
    return json.encode(value)
end

-- Пустая таблица — [] (как «apps»: [] в образце), таблица с [1] —
-- массив, остальное — объект.
local function is_array(t)
    return t[1] ~= nil or next(t) == nil
end

-- «object path» из _comment: объект с единственным строковым "path".
local function is_path_object(t)
    if type(t) ~= "table" or t[1] ~= nil then return false end
    local count = 0
    for k, v in pairs(t) do
        if k ~= "path" or type(v) ~= "string" then return false end
        count = count + 1
    end
    return count == 1
end

local function sorted_keys(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b)
        local ta, tb = type(a), type(b)
        if ta ~= tb then return ta < tb end
        return a < b
    end)
    return keys
end

-- Ключи записи: __entry (порядок образца) первыми, незнакомые ключи
-- дописываются по алфавиту — данные не теряются.
local function entry_keys(t)
    local order = getmetatable(t).__entry
    local keys, seen = {}, {}
    for _, k in ipairs(order) do
        if rawget(t, k) ~= nil then
            keys[#keys + 1] = k
            seen[k] = true
        end
    end
    for _, k in ipairs(sorted_keys(t)) do
        if not seen[k] then keys[#keys + 1] = k end
    end
    return keys
end

local function enc(value, depth)
    if depth > 64 then return nil, "слишком глубокая вложенность" end
    if type(value) ~= "table" then return scalar_json(value) end
    if is_path_object(value) then
        local piece, err = scalar_json(value.path)
        if piece == nil then return nil, err end
        return '{ "path": ' .. piece .. ' }'
    end
    local ind = string.rep("\t", depth)
    local closing = string.rep("\t", depth - 1)
    if is_array(value) then
        local pieces = {}
        for i = 1, #value do
            local piece, err = enc(value[i], depth + 1)
            if piece == nil then return nil, err end
            pieces[i] = piece
        end
        if #pieces == 0 then return "[]" end
        if type(value[1]) == "table" then
            -- массив объектов: «[{» слитно, как «groups» в образце
            local out = { "[" .. pieces[1] }
            for i = 2, #pieces do
                out[#out + 1] = ",\n" .. ind .. pieces[i]
            end
            out[#out + 1] = "\n" .. closing .. "]"
            return table.concat(out)
        end
        for i = 1, #pieces do pieces[i] = ind .. pieces[i] end
        return "[\n" .. table.concat(pieces, ",\n") .. "\n" .. closing .. "]"
    end
    local mt = getmetatable(value)
    local keys = mt and mt.__entry and entry_keys(value) or sorted_keys(value)
    local members = {}
    for i, k in ipairs(keys) do
        local piece, err = enc(value[k], depth + 1)
        if piece == nil then return nil, err end
        members[i] = ind .. scalar_json(k) .. ": " .. piece
    end
    return "{\n" .. table.concat(members, ",\n") .. "\n" .. closing .. "}"
end

function M.encode(config)
    local text, err = enc(config, 1)
    if text == nil then return nil, err end
    return text .. "\n"
end

return M
