--[[
cookieimport.lua — ЕДИНОЕ окно импорта cookies для всех сервисов
Rus.Library (решение пользователя 2026-12-20: «унифицируй окно импорта
куков — общее на все сервисы»).

Пункты:
  «Импортировать cookies…» — выбор сервиса → путь к выгрузке
    (Netscape cookies.txt из браузера) → проверка файла → сохранение в
    зашифрованное хранилище (cookievault) → ИСХОДНЫЙ ФАЙЛ УДАЛЯЕТСЯ.
  «Хранилище cookies…» — список сервисов с числом кук и датой обновления,
    удаление сервиса из хранилища.

Модули открывают окно с предвыбранным сервисом:
  require("cookieimport").show{ service = "yandex_books" }
Из корневого меню Rus.Library — без сервиса (выбор в окне).

Окно — те же виджеты koshim, что и в модулях (InputDialog с клавиатурой,
ConfirmBox, Menu-списки).
]]
local M = { VERSION = "1.0.0" }

local ok_uim, UIM = pcall(require, "koshim.uimanager")
local ok_menu, Menu = pcall(require, "koshim.menu")
local ok_input, InputDialog = pcall(require, "koshim.inputdialog")
local ok_info, InfoMessage = pcall(require, "koshim.infomessage")
local ok_confirm, ConfirmBox = pcall(require, "koshim.confirmbox")
local ok_container, Container = pcall(require, "koshim.container")
local ok_dev, device = pcall(require, "device")
local Screen = ok_dev and device and device.screen or nil

local Vault = require("cookievault")

-- Описание сервисов: id = идентификатор модуля в settings.lua.
-- domains — по ним судим, что выгрузка от нужного сайта (warning, не ошибка:
-- части кук бывают на родительском домене).
local SERVICES = {
    {
        id = "author_today", title = "Author.Today",
        domains = { "author.today" },
        required = { "LoginCookie" },
        hint = "Войдите на author.today в браузере компьютера, выгрузите "
            .. "cookies.txt (расширение «Get cookies.txt») или JSON-выгрузку "
            .. "(«Cookie-Editor») и скопируйте файл на читалку.",
    },
    {
        id = "yandex_books", title = "Яндекс Книги",
        domains = { ".yandex.ru", "books.yandex.ru" },
        hint = "Войдите на books.yandex.ru в браузере, выгрузите cookies.txt "
            .. "для books.yandex.ru и скопируйте файл на читалку.",
    },
    {
        id = "litres", title = "ЛитРес",
        domains = { "litres.ru" },
        required = { "SID" },
        hint = "Войдите на www.litres.ru в браузере, выгрузите cookies.txt "
            .. "и скопируйте файл на читалку. Хранилище заберёт куку SID.",
    },
    {
        id = "wb_books", title = "WB Книги",
        domains = { "wildberries.ru" },
        required = { "x_wbaas_token" },
        hint = "Войдите на books.wildberries.ru в браузере, выгрузите "
            .. "cookies.txt (нужны x_wbaas_token и wbid-sdk-*) и скопируйте "
            .. "файл на читалку.",
    },
}
M.SERVICES = SERVICES

local function service_by_id(id)
    for _, s in ipairs(SERVICES) do
        if s.id == id then return s end
    end
end
M._service_by_id = service_by_id

-- ------------------------------------------------------------------
-- Виджеты
-- ------------------------------------------------------------------
local function pop(container)
    if container and UIM then
        UIM:close(container)
    end
end

local function show_info(text, timeout)
    if UIM and InfoMessage then
        UIM:show(InfoMessage:new{ text = text, timeout = timeout or 8 })
    else
        print("[cookieimport] " .. tostring(text))
    end
end

local function show_list(title, items)
    if not (UIM and Menu and Container and Screen) then
        for _, it in ipairs(items) do
            print("[cookieimport]", it.text)
        end
        return nil
    end
    local container
    local list = Menu:new{
        title = title,
        item_table = items,
        is_enable_shortcut = false,
        is_borderless = true,
        is_popout = false,
        back = { text = "← Выход", callback = function()
            if container then UIM:close(container) end
        end },
    }
    list.close_callback = function()
        if container then UIM:close(container) end
    end
    container = Container.centercontainer{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    table.insert(container, list)
    UIM:show(container)
    return container
end

local function show_dialog(opts)
    if not (UIM and InputDialog) then
        print("[cookieimport] no InputDialog")
        return
    end
    local dialog
    dialog = InputDialog:new{
        title = opts.title,
        input = opts.input or "",
        description = opts.description,
        buttons = { {
            {
                text = "Отмена",
                callback = function()
                    UIM:close(dialog)
                    if opts.on_cancel then opts.on_cancel() end
                end,
            },
            {
                text = opts.ok_text or "ОК",
                callback = function()
                    local value = (dialog:getInputText() or ""):gsub("%s+$", "")
                    UIM:close(dialog)
                    if opts.on_ok then opts.on_ok(value) end
                end,
            },
        } },
    }
    UIM:show(dialog)
    dialog:onShowKeyboard()
end

local function show_confirm(text, on_ok)
    if UIM and ConfirmBox then
        UIM:show(ConfirmBox:new{
            text = text,
            ok_text = "Да",
            cancel_text = "Нет",
            ok_callback = on_ok,
        })
    else
        on_ok() -- тестовая среда без виджетов: решаем «да»
    end
end

-- ------------------------------------------------------------------
-- Автопоиск выгрузок *.txt / *.json в каталоге данных
-- ------------------------------------------------------------------
-- Пользователь не обязан помнить точное имя файла выгрузки: cookies.txt —
-- только пример, реальные имена у расширений свои («Get cookies.txt
-- LOCALLY» пишет имя сайта, «Cookie-Editor» — дату и т.п.). Сканируем
-- каталог данных (на устройстве /mnt/ext1/ruslibrary — папка ruslibrary
-- на накопителе, видном с компьютера как диск: D:\ruslibrary и т.п.) и
-- показываем найденное списком, свежие сверху.

-- Хост: на устройстве — глобальная таблица от C-хоста, в тестах —
-- package.loaded["host"] (мок). Учтены оба способа.
local function host_tbl()
    if type(host) == "table" then return host end
    local ok, h = pcall(require, "host")
    if ok and type(h) == "table" then return h end
    return nil
end

-- Дата/время в списках (пикер, хранилище) — один формат на всё окно
local function fmt_dt(epoch)
    return os.date("%d.%m.%Y %H:%M", epoch)
end

local function candidate_files(dir)
    local h = host_tbl()
    if not (h and type(h.fs_list) == "function") then return {} end
    if not dir and type(h.data_dir) == "function" then
        dir = h.data_dir()
    end
    if not dir then return {} end
    local names = h.fs_list(dir)
    if not names then return {} end
    local files = {}
    for _, name in ipairs(names) do
        local low = name:lower()
        if name:sub(1, 1) ~= "."
            and (low:sub(-4) == ".txt" or low:sub(-5) == ".json") then
            local path = dir .. "/" .. name
            -- fs_mode: "file" | "directory" | nil — контракт
            -- lfs.attributes(path, "mode"), его держат и C-хост, и мок
            if h.fs_mode and h.fs_mode(path) == "file" then
                files[#files + 1] = {
                    name = name,
                    path = path,
                    mtime = tonumber(h.fs_mtime and h.fs_mtime(path)) or 0,
                    size = tonumber(h.fs_size and h.fs_size(path)) or 0,
                }
            end
        end
    end
    table.sort(files, function(a, b)
        if a.mtime ~= b.mtime then return a.mtime > b.mtime end
        return a.name < b.name
    end)
    return files
end
M.candidate_files = candidate_files

-- ------------------------------------------------------------------
-- Выбор файла выгрузки: список найденного + ручной ввод + обновление
-- ------------------------------------------------------------------
-- Элементы списка — отдельная функция (юнит-тесты): порядок «файлы
-- (свежие сверху) → ручной ввод → обновление списка».
local function picker_items(files, o, refresh)
    local items = {}
    for _, f in ipairs(files) do
        local when = f.mtime > 0 and fmt_dt(f.mtime) or "дата неизвестна"
        local kb = math.floor((f.size or 0) / 1024 + 0.5)
        items[#items + 1] = {
            text = ("%s — %s, %s"):format(f.name, when,
                kb > 0 and kb .. " КБ" or "< 1 КБ"),
            callback = function()
                if o.on_pick then o.on_pick(f.path) end
            end,
        }
    end
    items[#items + 1] = {
        text = "Указать путь вручную…",
        callback = function()
            show_dialog{
                title = o.title or "Путь к файлу выгрузки",
                input = o.manual_default or "",
                description = o.manual_hint,
                ok_text = "Выбрать",
                on_ok = function(value)
                    if value ~= "" and o.on_pick then o.on_pick(value) end
                end,
            }
        end,
    }
    items[#items + 1] = {
        text = "Обновить список",
        callback = refresh,
    }
    return items
end
M._picker_items = picker_items

-- Окно выбора файла выгрузки cookies. o:
--   title          — заголовок окна;
--   manual_default — начальное значение ручного ввода пути;
--   manual_hint    — подсказка в ручном вводе;
--   on_pick(path)  — что делать с выбранным файлом.
-- После открытия o._container = контейнер окна: path_screen передаёт его
-- в import_flow, чтобы после успешного импорта закрыть окно выбора.
function M.choose_file(o)
    o = o or {}
    local h = host_tbl()
    local dir = h and type(h.data_dir) == "function" and h.data_dir()
    local files = candidate_files(dir)
    local container
    local items = picker_items(files, o, function()
        if container then pop(container) end
        M.choose_file(o)
    end)
    container = show_list(o.title or "Файл выгрузки cookies", items)
    o._container = container
    if #files == 0 then
        show_info("В папке нет файлов *.txt / *.json:\n" .. tostring(dir)
            .. "\n\nСкопируйте выгрузку cookies на читалку в эту папку "
            .. "(с компьютера она видна как каталог ruslibrary на накопителе) "
            .. "и выберите «Обновить список», либо укажите путь вручную.", 14)
    end
    return container
end

-- ------------------------------------------------------------------
-- Проверка файла перед импортом -> { ok, lines, warn, error }
-- ------------------------------------------------------------------
local function inspect_file(path, service)
    local f = io.open(path, "rb")
    if not f then
        return nil, "Файл не найден:\n" .. path
    end
    local text = f:read("*a")
    f:close()
    if not text or text == "" then
        return nil, "Файл пустой:\n" .. path
    end
    local jar = Vault.parse_cookie_file(text)
    if #jar == 0 then
        return nil, "Не удалось разобрать ни одной кукис-строки.\n"
            .. "Ожидается выгрузка Netscape cookies.txt (расширение "
            .. "«Get cookies.txt» / «EditThisCookie») или JSON-выгрузка "
            .. "(«Cookie-Editor»).\n\nФайл:\n" .. path
    end
    local svc = service_by_id(service)
    local warn
    if svc then
        local matched = 0
        for _, c in ipairs(jar) do
            for _, d in ipairs(svc.domains) do
                if c.domain:find(d, 1, true) then
                    matched = matched + 1
                    break
                end
            end
        end
        if matched == 0 then
            warn = "В файле нет кук доменов " .. table.concat(svc.domains, ", ")
                .. " — похоже, выгрузка от другого сайта."
        end
        -- без обязательной куки сервис не заработает — импорт отклоняем
        -- (файл НЕ удаляется: пользователь повторит выгрузку)
        if svc.required then
            local have = {}
            for _, c in ipairs(jar) do have[c.name] = true end
            local missing = {}
            for _, name in ipairs(svc.required) do
                if not have[name] then missing[#missing + 1] = name end
            end
            if #missing > 0 then
                return nil, "В файле нет обязательных кук: "
                    .. table.concat(missing, ", ")
                    .. "\nВойдите на сайте заново и выгрузите cookies.txt "
                    .. "полностью (не частичную выгрузку).\n\nФайл НЕ удалён:\n"
                    .. path
            end
        end
    end
    return { jar = jar, count = #jar, warn = warn }, nil
end
M._inspect_file = inspect_file -- для тестов

-- Импорт одного файла с удалением исходника (после подтверждения)
local function import_flow(parent, service, path)
    local check, err = inspect_file(path, service)
    if not check then
        show_info(err, 12)
        return
    end
    local svc = service_by_id(service)
    local summary = ("Найдено кук: %d\nФайл: %s\n\nСохранить в зашифрованное "
        .. "хранилище и УДАЛИТЬ исходный файл?"):format(check.count, path)
    if check.warn then
        summary = check.warn .. "\n\n" .. summary
    end
    show_confirm(summary, function()
        local f = io.open(path, "rb")
        if not f then
            show_info("Файл исчез (удалён или накопитель отмонтирован):\n"
                .. path, 10)
            return
        end
        local text = f:read("*a")
        f:close()
        local count, ierr = Vault.import_text(service, text)
        if not count then
            show_info("Импорт не выполнен:\n" .. tostring(ierr)
                .. "\n\nФайл остался на месте.", 12)
            return
        end
        os.remove(path)
        pop(parent)
        show_info(("Готово: кук %d (%s).\nХранилище: %s\nИсходный файл удалён.")
            :format(count, svc and svc.title or service,
                Vault._vault_path()), 12)
    end)
end

-- ------------------------------------------------------------------
-- Публичное окно
-- ------------------------------------------------------------------
-- show{ service = "yandex_books" }  |  show{}  — с выбором сервиса
function M.show(o)
    o = o or {}
    local container -- объявлен до пунктов: замыкания на него ссылаются

    local function storage_screen(parent)
        local rows, err = Vault.services()
        if not rows then
            show_info("Хранилище недоступно:\n" .. tostring(err), 10)
            return
        end
        if #rows == 0 then
            show_info("Хранилище пустое.\n\nИмпортируйте cookies через "
                .. "«Импортировать cookies…».", 8)
            return
        end
        local items = {}
        for _, row in ipairs(rows) do
            local when = row.updated_at > 0 and fmt_dt(row.updated_at) or "?"
            items[#items + 1] = {
                text = ("%s — кук: %d (обновлено %s)"):format(
                    row.title, row.count, when),
                callback = function()
                    show_confirm(("Удалить cookies «%s» из хранилища?")
                        :format(row.title), function()
                        local n, derr = Vault.remove(row.service)
                        if not n then
                            show_info("Не удалось:\n" .. tostring(derr), 10)
                            return
                        end
                        show_info(("Удалено кук: %d (%s).")
                            :format(n, row.title), 8)
                    end)
                end,
            }
        end
        show_list("Хранилище cookies (" .. Vault._vault_path() .. ")", items)
    end

    local function path_screen(parent, service)
        local svc = service_by_id(service)
        -- автопоиск: показываем выгрузки *.txt/*.json из каталога данных
        -- списком (свежие сверху) — вводить имя файла с памяти не нужно;
        -- ручной ввод остался пунктом «Указать путь вручную…»
        -- opts объявляем ДО таблицы: замыкание on_pick ссылается на
        -- opts._container (choose_file кладёт контейнер окна после
        -- открытия). Если написать `local opts = { on_pick = …opts… }`,
        -- замыкание скомпилируется раньше локали и opts в нём станет
        -- ГЛОБАЛЬНОЙ: тап по файлу падал молча («attempt to index global
        -- 'opts'», ruslibrary.log 2026-12-21). Как container выше.
        local opts
        opts = {
            title = "Файл cookies — " .. (svc and svc.title or service),
            manual_default = Vault.default_file_path(service),
            manual_hint = "Путь к выгрузке cookies.txt на читалке.\n\n"
                .. (svc and svc.hint or ""),
            on_pick = function(path)
                -- успешный импорт закрывает окно выбора (opts._container):
                -- под ним остаётся корневое меню, где видно «Хранилище»
                import_flow(opts._container or parent, service, path)
            end,
        }
        M.choose_file(opts)
    end

    local function service_screen(parent)
        local items = {}
        for _, svc in ipairs(SERVICES) do
            items[#items + 1] = {
                text = svc.title,
                callback = function()
                    path_screen(parent, svc.id)
                end,
            }
        end
        show_list("Импорт cookies — выберите сервис", items)
    end

    local items = {}
    if o.service then
        items[#items + 1] = {
            text = "Импортировать cookies ("
                .. (service_by_id(o.service).title) .. ")…",
            callback = function()
                path_screen(container, o.service)
            end,
        }
    else
        items[#items + 1] = {
            text = "Импортировать cookies…",
            callback = function()
                service_screen(container)
            end,
        }
    end
    items[#items + 1] = {
        text = "Хранилище cookies…",
        callback = function()
            storage_screen(container)
        end,
    }
    items[#items + 1] = {
        text = "Как это работает",
        callback = function()
            show_info("Куки хранятся в зашифрованном sqlite-файле\n"
                .. Vault._vault_path()
                .. "\n\nЗначения каждой кукис шифруются AES-256 со своим "
                .. "случайным IV; ключ — в settings/vault.key.\n\n"
                .. "Окно импорта само находит выгрузки *.txt и *.json "
                .. "в папке данных (ruslibrary на накопителе) — имя файла "
                .. "не важно, свежие показываются сверху.\n\n"
                .. "После импорта исходный cookies.txt удаляется: открытых "
                .. "паролей на накопителе не остаётся.\n\nИмпорт — только "
                .. "по вашему выбору: какой файл, какому сервису и когда — "
                .. "решаете вы. Ничего не подхватывается само; старые файлы "
                .. "с прежними именами видны в том же списке.", 14)
        end,
    }

    container = show_list("Cookies — вход по сайтам", items)
    return container
end

return M
