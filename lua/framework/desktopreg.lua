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
  2) читает и разбирает JSON (yb_json — чистый Lua, работает и на ПК в
     тестах). БИТЫЙ файл не трогает: чинить чужой конфиг «перепишу как
     думаю» нельзя — только журнал;
  3) записи U_RusLibrary нет или она устарела (другой path/title/icon) —
     добавляет/обновляет. Перед ПЕРВОЙ записью оригинал копируется в
     view.json.backup-ruslibrary (ровно один раз: повторные запуски не
     затирают бэкап своей «свежей» версией);
  4) если ни одна группа "view"."groups" не ссылается на U_RusLibrary —
     дописывает приложение в первую группу (обычно «@General»);
  5) ПРОВЕРЯЕТ результат перечитыванием файла с диска: запись обязана
     декодироваться с нужным path. Не сошлось — возвращает файл из
     памяти (байты до правки) и пишет ошибку в журнал.
Приложение запускается пользователями и через ярлык прошивки, и напрямую
(системный system/bin/ruslibrary.app) — регистрация идемпотентна и тиха:
при уже верной записи ни один байт конфига не переписывается.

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

local APP_KEY = "U_RusLibrary"
local APP_TITLE = "Rus.Library"
-- Вход пакета: лаунчер applications/ruslibrary.app (pbapp.sh — выбор
-- payload по float-ABI), иконка задачи рядом с бинарями. Пути в view.json —
-- ОТНОСИТЕЛЬНО корня накопителя (пример из документации конфига:
-- "path": "applications/my_app.app").
local APP_PATH = "applications/ruslibrary.app"
local APP_ICON = "applications/ruslibrary/icon.bmp"
local DEFAULT_ROOT = "/mnt/ext1"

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

-- Наша запись в формате конфига: ровно те поля, что документированы в
-- самом view.json (_comment): path (обязателен), title (обязателен),
-- icon (объект { path }). visible не пишем — по умолчанию "1".
local function our_entry()
    return {
        path = APP_PATH,
        title = APP_TITLE,
        icon = { path = APP_ICON },
    }
end

-- Запись верна (идемпотентный случай): и path, и title, и icon совпадают.
local function entry_matches(entry)
    return type(entry) == "table"
        and entry.path == APP_PATH
        and entry.title == APP_TITLE
        and type(entry.icon) == "table" and entry.icon.path == APP_ICON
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
  updated    — запись была, но stale (другой path/title/icon) — обновили;
  absent     — файла нет: создали минимальный с одним приложением;
  corrupt    — файл не декодируется: НЕ тронут;
  error      — запись/проверка не удались, файл откатен (или не создан).
]]
function M.ensure_registered()
    local path = M.view_json_path()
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
            return { status = "absent" }
        end
        -- не подтвердилось — не оставляем полусозданный файл
        pcall(os.remove, path)
        return { status = "error", message = "verify после создания не прошёл" }
    end

    local json = require("yb_json")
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
    if entry_matches(current) then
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
            return { status = "ok" }
        end
        status = "updated"
    elseif type(current) ~= "table" then
        status = "registered"
    else
        status = "updated"
    end

    config.applications[APP_KEY] = our_entry()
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
    local json = require("yb_json")
    local config = json.decode(data)
    local entry = type(config) == "table" and config.applications
    return entry_matches(type(entry) == "table" and entry[APP_KEY] or nil)
end

function M.encode(config)
    local json = require("yb_json")
    return json.encode(config)
end

return M
