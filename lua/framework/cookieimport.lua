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
            local when = row.updated_at > 0 and os.date("%d.%m.%Y %H:%M",
                row.updated_at) or "?"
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
        local default = Vault.default_file_path(service)
        show_dialog{
            title = "Файл cookies — " .. (svc and svc.title or service),
            input = default,
            description = "Путь к выгрузке cookies.txt на читалке.\n\n"
                .. (svc and svc.hint or ""),
            ok_text = "Импорт",
            on_ok = function(value)
                if value == "" then
                    show_info("Путь пустой — импорт отменён.", 6)
                    return
                end
                import_flow(parent, service, value)
            end,
        }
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
                .. "После импорта исходный cookies.txt удаляется: открытых "
                .. "паролей на накопителе не остаётся.\n\nСтарые файлы "
                .. "модулей (yandex_books_cookies.txt и т.п.) переносится "
                .. "в хранилище при старте — тоже с удалением.", 14)
        end,
    }

    container = show_list("Cookies — вход по сайтам", items)
    return container
end

return M
