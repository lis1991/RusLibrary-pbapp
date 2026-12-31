--[[
LitresMenu.lua — модуль «ЛитРес» Rus.Library: каталог, поиск, карточки,
«Мои книги», скачивание доступных книг (foundation JSON API, см.
LitresClient.lua и BOOK_SERVICES_API.md).

Личный контур (HAR сайта v1-v4 2026-12-20): «Мои книги» — вкладки окна
/my-books (Читаю/Куплено/Прочитано/Архив), пагинация курсорная (after из
pagination.next_page передаётся как есть); прогресс чтения каждой книги
лежит прямо в списке (read_percent, is_finished, purchased_at), точная
позиция — GET fb3/autobookmark в карточке; «Отметить прочитанной» —
PUT /users/{id}/arts/{art}/finish.

Экраны построены на том же koshim.Menu, что и остальные модули: тулбар
«← Выход / Сортировка / Вид» рисуется фреймворком, списки книг имеют
вид-карточек с обложками (jpg/png с cdn.litres.ru — их берут декодеры
прошивки), пул обложек — в оперативке, как у Яндекс Книг.

Вход: sid из cookies-файла (data_dir/litres_cookies.txt) или
«Вход по логину и паролю» (POST /auth/login) — sid сохраняется в
settings/litres.lua. Скачивание — только книг, доступных вашему аккаунту
(куплено/подписка/бесплатно): подписанная ссылка из API, файл кладётся в
{download_folder} и открывается стандартной читалкой.

Использование — только со своим аккаунтом, для личных нужд.
]]
local UIM = require("koshim.uimanager")
local Menu = require("koshim.menu")
local InputDialog = require("koshim.inputdialog")
local InfoMessage = require("koshim.infomessage")
local ConfirmBox = require("koshim.confirmbox")
local ReaderUI = require("koshim.readerui")
local NetworkMgr = require("koshim.networkmgr")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
local Vault = require("cookievault")
local CookieImport = require("cookieimport")
local Screen = require("device").screen
local CenterContainer = require("koshim.container").centercontainer

local LitresClient = require("LitresClient")
local Bookshelf = require("bookshelf")

local ATUtils_ok, ATUtils = pcall(require, "ATUtils")

local M = { VERSION = "2.0.0" }

-- ------------------------------------------------------------------
-- Настройки и клиент
-- ------------------------------------------------------------------

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/litres.lua")
end

local function default_cookies_path()
    return DataStorage.getDataDir() .. "/litres_cookies.txt"
end

local function default_download_folder()
    return DataStorage.getDataDir() .. "/litres"
end

-- Каталог скачивания (настройка или умолчание) — для авторегистрации уже
-- скачанных файлов на общей полке (Bookshelf.discover_all)
function M.download_folder(s)
    return s:readSetting("download_folder") or default_download_folder()
end

local function open_client(s)
    -- куки — из шифрованного хранилища (SID вытащится из них); нет —
    -- настройка sid или старый cookies-файл
    local ok_text, text = pcall(Vault.export_text, "litres")
    if ok_text and text then
        return LitresClient:new{
            cookies_text = text,
            json = ATUtils_ok and ATUtils.json or nil,
        }
    end
    return LitresClient:new{
        sid = s:readSetting("sid"),
        cookies_file = s:readSetting("cookies_path") or default_cookies_path(),
        json = ATUtils_ok and ATUtils.json or nil,
    }
end

local function show_info(text, timeout)
    UIM:show(InfoMessage:new{ text = text, timeout = timeout })
end

-- Транзитные InfoMessage под полноэкранным меню не живут (тот же приём,
-- что у Яндекс Книг): вычищаем перед показом каждого меню.
local function pop_transients()
    while UIM:top() and UIM._stack[#UIM._stack]._transient do
        UIM:close(UIM:top())
    end
end

-- mkdir по сегментам (как в YandexBooksMenu): lfs-шим — mkdir(2) без рекурсии
local function ensure_dir(path)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs and lfs.mkdir then
        local acc = ""
        for seg in path:gmatch("[^/]+") do
            acc = acc .. "/" .. seg
            pcall(lfs.mkdir, acc)
        end
    end
end

-- Все сетевые потоки идут через framework (как у Яндекс Книг).
local function online_flow(s, fn)
    NetworkMgr.runWhenConnected(function()
        local client = open_client(s)
        fn(client)
    end)
end

-- ------------------------------------------------------------------
-- Списки: каркас как у Яндекс Книг (тулбар рисует koshim.Menu)
-- ------------------------------------------------------------------

local function show_items(title, items, opts)
    opts = opts or {}
    local container
    local list = Menu:new{
        title = title,
        item_table = items,
        is_enable_shortcut = false,
        is_borderless = true,
        is_popout = false,
        back = opts.back ~= false and {
            text = "← Выход",
            callback = function()
                if container then UIM:close(container) end
            end,
        } or nil,
        sort = opts.sort,
        card_page_pool = opts.card_page_pool,
        card_page_fetch = opts.card_page_fetch,
    }
    list.close_callback = function()
        UIM:close(container)
    end
    pop_transients()
    container = CenterContainer:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    table.insert(container, list)
    UIM:show(container)
    return container
end

-- Сортировки списков книг: по названию / автору / цене.
local function lower_or(v)
    return tostring(v or ""):lower()
end

local BOOK_SORTERS = {
    { id = "default", label = "как на сервере" },
    { id = "name", label = "по названию (А→Я)",
      cmp = function(a, b) return lower_or(a.title) < lower_or(b.title) end },
    { id = "author", label = "по автору (А→Я)",
      cmp = function(a, b)
          local fa = lower_or(a.authors_line)
          local fb = lower_or(b.authors_line)
          if fa == "" and fb ~= "" then return false end
          if fb == "" and fa ~= "" then return true end
          return fa < fb
      end },
    { id = "price", label = "по цене (сначала дешевле)",
      cmp = function(a, b)
          return (tonumber(a.price_value) or math.huge)
              < (tonumber(b.price_value) or math.huge)
      end },
}

local function sorter_label(sort_id)
    for _, e in ipairs(BOOK_SORTERS) do
        if e.id == sort_id then return e.label end
    end
    return BOOK_SORTERS[1].label
end

-- Устойчивая сортировка копии (как у Яндекс Книг).
local function apply_sort(entries, sort_id)
    if not sort_id or sort_id == "default" then return entries end
    for _, e in ipairs(BOOK_SORTERS) do
        if e.id == sort_id and e.cmp then
            local copy, order = {}, {}
            for i, v in ipairs(entries) do copy[i] = v order[v] = i end
            local ok = pcall(table.sort, copy, function(a, b)
                if e.cmp(a, b) then return true end
                if e.cmp(b, a) then return false end
                return (order[a] or 0) < (order[b] or 0)
            end)
            return ok and copy or entries
        end
    end
    return entries
end

-- Бейдж прогресса чтения из личных полей списка (read_percent 0..100,
-- is_finished — HAR v1 2026-12-20): «Прочитана» / «Читаю N%» / nil.
-- Экспортируется для смок-теста (без экрана).
local function progress_badge(art)
    if type(art) ~= "table" then return nil end
    local rp = tonumber(art.read_percent) or 0
    if art.is_finished == true or rp >= 100 then return "Прочитана" end
    if rp > 0 then
        return string.format("Читаю %d%%", math.floor(rp + 0.5))
    end
    return nil
end
M.progress_badge = progress_badge

-- Строка списка → поля карточки: обложка/автор/статусы. Статус покупки —
-- по правилу «куплено → цена / бесплатное → бесплатно» (см. book_row);
-- для книг своей библиотеки (purchased_at) цена уже оплачена — вместо
-- неё «куплено» и бейдж прогресса чтения.
local function book_row(art)
    local authors = LitresClient.persons_authors(art.persons)
    local price_value, price_label
    if art.is_free then
        price_label = "бесплатно"
        price_value = 0
    elseif type(art.prices) == "table"
        and type(art.prices.final_price) == "number" then
        price_value = art.prices.final_price
        if art.prices.currency and art.prices.currency ~= "RUB" then
            price_label = string.format("цена: %.0f %s",
                art.prices.final_price, tostring(art.prices.currency))
        else
            price_label = string.format("цена: %.0f руб.",
                art.prices.final_price)
        end
        -- API не всегда отдаёт discount_percent (лог устройства 2026-12-24:
        -- «attempt to compare number with nil» — 8 крашей списка «читаю»)
        local discount = tonumber(art.prices.discount_percent)
        if discount and discount > 0 then
            price_label = price_label
                .. " (скидка " .. tostring(art.prices.discount_percent) .. "%)"
        end
    end
    local info = {}
    if tonumber(art.art_type) == 1 then info[#info + 1] = "аудио" end
    if art.purchased_at then
        info[#info + 1] = "куплено"
    elseif price_label then
        info[#info + 1] = price_label
    end
    if type(art.rating) == "table"
        and type(art.rating.rating_value) == "number" then
        info[#info + 1] = string.format("оценка %.1f", art.rating.rating_value)
    end
    local series = type(art.series) == "table" and art.series or {}
    if type(series[1]) == "table" and series[1].name
        and series[1].name ~= "" then
        info[#info + 1] = series[1].name
    end
    local pb = progress_badge(art)
    if pb then info[#info + 1] = pb end
    return {
        text = art.title or "?",
        subtitle = authors,
        info = #info > 0 and table.concat(info, " · ") or nil,
        -- cover_url — метод (:): точечный вызов терял self и всегда
        -- возвращал nil — обложки в этом списке не показывались вовсе
        cover_url = LitresClient:cover_url(art.cover_url),
        cover_id = tostring(art.id),
        price_value = price_value,
        authors_line = authors or "",
    }
end
-- Экспорт для смок-теста (без экрана), как progress_badge
M.book_row = book_row

-- Список книг: строка сортировки + тулбарная «Сортировка», вид-карточек
-- с обложками (RAM-пул, как у Яндекс Книг), «Ещё…» от вызывающего.
local function show_books(s, title, entries, on_pick, extras)
    local sort_id = s:readSetting("lr_sort_books") or "default"
    local client, cover_pool, container, sort_container
    local show_sort_screen
    -- прямое объявление: экран сортировки (ниже) вызывает render из своего
    -- замыкания, а «local function render» ниже замыкания в него не виден —
    -- выбор сортировки падал с «attempt to call global 'render'»
    local render

    show_sort_screen = function()
        local sort_items = {}
        for _, e in ipairs(BOOK_SORTERS) do
            sort_items[#sort_items + 1] = {
                text = (e.id == sort_id and "●  " or "     ") .. e.label,
                callback = function()
                    sort_id = e.id
                    s:saveSetting("lr_sort_books", e.id)
                    s:flush()
                    if sort_container then UIM:close(sort_container) end
                    if container then UIM:close(container) end
                    render(apply_sort(entries, sort_id))
                end,
            }
        end
        sort_container = show_items(title .. " — сортировка", sort_items,
            { back = true })
    end

    -- докачка байтов одной обложки (RAM-only, как у Яндекс Книг)
    local function cover_fetch(card)
        if not (card.cover_url and card.cover_id) then return nil end
        if client == nil then client = open_client(s) end
        local resp = client:download_url(card.cover_url)
        if resp.ok and resp.data and #resp.data > 0 then
            return resp.data
        end
        return nil
    end

    render = function(list)
        local items = {}
        items[#items + 1] = {
            text = "Сортировка: " .. sorter_label(sort_id),
            callback = function() show_sort_screen() end,
        }
        for _, art in ipairs(list) do
            local row = book_row(art)
            local item = {
                text = row.text,
                card = {
                    cover_id = row.cover_id,
                    cover_url = row.cover_url,
                    author = row.subtitle,
                    badges = row.info,
                },
                callback = function() on_pick(art) end,
            }
            items[#items + 1] = item
        end
        for _, extra in ipairs(extras or {}) do
            items[#items + 1] = extra
        end
        container = show_items(title, items, {
            sort = { callback = function() show_sort_screen() end },
            card_page_pool = cover_pool,
            card_page_fetch = cover_fetch,
        })
    end

    render(apply_sort(entries, sort_id))
    return container
end
M._show_books = show_books -- тест-хук: экран списка с сортировкой

-- «Ещё…» для offset-листингов: каждая страница — новый экран списка.
local function more_extras(s, title, fetch_page, next_offset, limit, on_pick)
    if not next_offset then return {} end
    return { {
        text = "Ещё…",
        callback = function()
            show_info("Загружаем ещё…")
            local resp = fetch_page(next_offset, limit)
            if not resp.ok or #(resp.data or {}) == 0 then
                show_info("Дальше ничего нет.", 8)
                return
            end
            show_books(s, title .. " (дальше)", resp.data, on_pick,
                more_extras(s, title, fetch_page, next_offset + limit,
                    limit, on_pick))
        end,
    } }
end

-- ------------------------------------------------------------------
-- Аннотация: HTML → читаемый текст (мини-обработка без парсера)
-- ------------------------------------------------------------------

local ENTITIES = {
    ["&nbsp;"] = " ", ["&amp;"] = "&", ["&lt;"] = "<", ["&gt;"] = ">",
    ["&quot;"] = '"', ["&#39;"] = "'", ["&laquo;"] = "«", ["&raquo;"] = "»",
    ["&mdash;"] = "—", ["&ndash;"] = "–", ["&hellip;"] = "…",
}

local function strip_html(html)
    if type(html) ~= "string" then return nil end
    local text = html:gsub("<br%s*/?>", "\n"):gsub("</p>", "\n\n")
        :gsub("<[^>]*>", "")
    for ent, ch in pairs(ENTITIES) do
        text = text:gsub(ent, ch)
    end
    text = text:gsub("&#(%d+);", function(n)
        local code = tonumber(n)
        if code and code > 31 and code < 0x10FFFF then
            return (utf8 and utf8.char and utf8.char(code)) or ""
        end
        return ""
    end)
    text = text:gsub("\n\n\n+", "\n\n")
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- ------------------------------------------------------------------
-- Карточка книги и скачивание
-- ------------------------------------------------------------------

-- Статус покупки одной строкой: бесплатное → «бесплатно», остальное —
-- цена; купленное аккаунтом показывает сервер в card.purchased_at.
local function access_line(art)
    if art.is_free then return "бесплатно" end
    if type(art.prices) == "table"
        and type(art.prices.final_price) == "number" then
        return string.format("цена: %.0f руб.", art.prices.final_price)
    end
    return nil
end

-- Скачивание: список файлов книги → подписанная ссылка → файл на диск.
-- Ссылка выдаётся ТОЛЬКО для книг в доступе аккаунта (куплено/подписка/
-- бесплатно); «нужна подпись (422)» после обеих попыток значит «книга
-- не в вашем доступе».
local function download_file_flow(s, client, art_id, art_title, authors)
    show_info("Получаем список файлов…")
    local files = client:art_files(art_id)
    if not files.ok or #(files.data or {}) == 0 then
        show_info("Файлы не получены:\n" .. tostring(files.error or "пусто"), 12)
        return
    end
    local items = {}
    for _, f in ipairs(files.data) do
        local label = f.filename or tostring(f.id)
        local size_kb = tonumber(f.size) and math.ceil(f.size / 1024) or nil
        if size_kb then
            label = label .. string.format(" (%d КБ", size_kb)
            if tonumber(f.pages) then
                label = label .. ", " .. f.pages .. " стр."
            end
            label = label .. ")"
        end
        items[#items + 1] = {
            text = label,
            callback = function()
                show_info("Получаем подписанную ссылку…")
                local link = client:file_link(f.id, nil, false, art_id)
                if not link.ok then
                    show_info("Книга недоступна аккаунту — нужна покупка "
                        .. "или подписка на сайте:\n" .. tostring(link.error), 14)
                    return
                end
                show_info("Скачиваем…")
                local dl = client:download_url(link.link)
                if not dl.ok or not dl.data or #dl.data == 0 then
                    show_info("Скачивание не удалось:\n"
                        .. tostring(dl.error or "пустой ответ"), 12)
                    return
                end
                local folder = M.download_folder(s)
                ensure_dir(folder)
                local safe = tostring(art_title or f.filename or art_id)
                    :gsub('[%c/\\:*?"<>|]', "_")
                local ext = tostring(f.filename or "book.zip"):match("%.([%w]+)$")
                    or "zip"
                local path = folder .. "/" .. safe .. "." .. ext
                local fh = io.open(path, "wb")
                if not fh then
                    show_info("Не удалось записать файл:\n" .. path, 12)
                    return
                end
                fh:write(dl.data)
                fh:close()
                s:saveSetting("last_download", path)
                s:flush()
                -- ОБЩАЯ полка скачанного (bookshelf фреймворка): пометка
                -- источника — «ЛитРес». Обновления нет: ссылка подписанная
                -- и одноразовая, поэтому url не сохраняем.
                Bookshelf.record{
                    path = path,
                    title = art_title,
                    author = authors,
                    ext = ext,
                    source = "ЛитРес",
                    kind = "litres",
                    size = #dl.data,
                    time = os.time(),
                }
                UIM:show(ConfirmBox:new{
                    text = "Скачано: " .. path .. "\n\nОткрыть сейчас?",
                    ok_text = "Открыть",
                    cancel_text = "Позже",
                    ok_callback = function()
                        pcall(function()
                            ReaderUI.showReader(ReaderUI, path)
                        end)
                    end,
                })
            end,
        }
    end
    show_items("Файлы: " .. tostring(art_title or art_id), items, { back = true })
end

-- Экран «О книге»: факты + аннотация + скачивание.
local function book_card(s, client, art)
    show_info("Загружаем карточку…")
    local card = art
    if art.id then
        local full = client:art(art.id)
        if full.ok and type(full.data) == "table" then
            card = full.data
        end
    end
    local items = {}
    local authors = LitresClient.persons_authors(card.persons)
        or LitresClient.persons_authors(art.persons)
    items[#items + 1] = { text_block = tostring(card.title or art.title or "?")
        .. (authors and ("\n" .. authors) or "") }

    local function row(text)
        if text and text ~= "" then
            items[#items + 1] = { text_block = text }
        end
    end
    row(access_line(card))
    if type(card.purchased_at) == "string" and card.purchased_at ~= "" then
        row("Книга куплена этим аккаунтом")
    end
    local genres = type(card.genres) == "table" and card.genres or {}
    local names = {}
    for _, g in ipairs(genres) do
        names[#names + 1] = type(g) == "table" and (g.name or "?") or tostring(g)
    end
    if #names > 0 then row("Жанры: " .. table.concat(names, ", ")) end
    local series = type(card.series) == "table" and card.series or {}
    if type(series[1]) == "table" and series[1].name
        and series[1].name ~= "" then
        row("Серия: " .. series[1].name)
    end
    if type(card.rating) == "table"
        and type(card.rating.rating_value) == "number" then
        row(string.format("Оценка читателей: %.1f", card.rating.rating_value))
    end
    if tonumber(card.symbols_count) then
        row(string.format("Объём: %d зн.", card.symbols_count))
    end
    if type(card.is_drm) == "boolean" and card.is_drm then
        row("Файлы с DRM-защитой (читаются в приложениях ЛитРес)")
    end

    items[#items + 1] = {
        text = "Скачать файл книги…",
        callback = function()
            online_flow(s, function(cl)
                download_file_flow(s, cl, card.id or art.id,
                    card.title or art.title, authors)
            end)
        end,
    }

    -- прогресс чтения: позиция сайта (fb3/autobookmark, HAR v3/v4
    -- 2026-12-20) — точный процент и xpointer; для книг не из аккаунта
    -- сервис честно ответит, что позиции нет
    items[#items + 1] = {
        text = "Прогресс чтения (ЛитРес)…",
        callback = function()
            show_info("Загружаем прогресс…")
            local resp = client:progress(card.id or art.id)
            if not resp.ok or type(resp.data) ~= "table"
                or tonumber(resp.data.percent) == nil then
                show_info("Прогресс ЛитРес не получен: у сервиса нет "
                    .. "позиции для этой книги.", 12)
                return
            end
            show_info(string.format(
                "Прогресс ЛитРес: %d%%\nОбновлён: %s\nПозиция: %s",
                math.floor(tonumber(resp.data.percent) + 0.5),
                tostring(resp.data.created_at or "неизвестно"),
                tostring(resp.data.xpointer or "—")), 14)
        end,
    }

    -- «прочитана» (HAR v4 2026-12-20): PUT /users/{id}/arts/{art}/finish
    -- — тот же жест, что кнопка завершения сайта; только для книг своей
    -- библиотеки (личные поля purchased_at/my_art_status в карточке)
    if card.purchased_at or card.my_art_status or art.purchased_at
        or art.my_art_status then
        items[#items + 1] = {
            text = "Отметить прочитанной…",
            callback = function()
                UIM:show(ConfirmBox:new{
                    text = "Отметить «"
                        .. tostring(card.title or art.title or "?")
                        .. "» прочитанной в ЛитРес?",
                    ok_text = "Отметить",
                    cancel_text = "Отмена",
                    ok_callback = function()
                        show_info("Отправляем…")
                        local fin = client:finish(card.id or art.id)
                        if fin.ok then
                            show_info("Готово: в ЛитРес отмечено "
                                .. "«Прочитана».", 10)
                        else
                            show_info("Не отправилось:\n"
                                .. tostring(fin.error), 12)
                        end
                    end,
                })
            end,
        }
    end

    local annotation = strip_html(card.html_annotation)
    if annotation and annotation ~= "" then
        row("Аннотация")
        local start = 1
        while start <= #annotation do
            local nl = annotation:find("\n", start, true)
            local para = nl and annotation:sub(start, nl - 1)
                or annotation:sub(start)
            para = para:gsub("%s+$", "")
            if para ~= "" then items[#items + 1] = { text_block = para } end
            if nl then start = nl + 1 else break end
        end
    end

    items[#items + 1] = {
        text = "← Назад",
        callback = function() end,
    }
    return show_items("О книге — " .. tostring(card.title or art.title or "?"),
        items, { back = true })
end

-- ------------------------------------------------------------------
-- Потоки: поиск, жанры, ленты, подборки, вход
-- ------------------------------------------------------------------

function M.search_flow(s, client)
    local dialog
    dialog = InputDialog:new{
        title = "Поиск в ЛитРес",
        input = "",
        input_hint = "автор, название…",
        buttons = { {
            {
                text = "Отмена",
                callback = function() UIM:close(dialog) end,
            },
            {
                text = "Найти",
                callback = function()
                    local value = (dialog:getInputText() or "")
                        :gsub("^%s*(.-)%s*$", "%1")
                    UIM:close(dialog)
                    if value == "" then return end
                    show_info("Ищем «" .. value .. "»…")
                    local resp = client:search_books(value, 20, 0)
                    if not resp.ok then
                        show_info("Ошибка поиска:\n" .. tostring(resp.error), 12)
                        return
                    end
                    if #(resp.data or {}) == 0 then
                        show_info("Ничего не найдено.", 8)
                        return
                    end
                    show_books(s, "Поиск: " .. value, resp.data,
                        function(art) book_card(s, client, art) end,
                        more_extras(s, "Поиск: " .. value, function(offset, limit)
                            return client:search_books(value, limit, offset)
                        end, 20, 20,
                        function(art) book_card(s, client, art) end))
                end,
            },
        } },
    }
    UIM:show(dialog)
    dialog:onShowKeyboard()
end

-- Жанры: корневые (is_root) — список; внутри — книги жанра (offset).
function M.genres_flow(s, client)
    show_info("Загружаем жанры…")
    local resp = client:genres(100, 0)
    if not resp.ok or #(resp.data or {}) == 0 then
        show_info("Жанры не получены:\n" .. tostring(resp.error or "пусто"), 12)
        return
    end
    local roots = {}
    for _, g in ipairs(resp.data) do
        if g.is_root then roots[#roots + 1] = g end
    end
    if #roots == 0 then roots = resp.data end
    local function open_genre(genre)
        show_info("Загружаем «" .. tostring(genre.name) .. "»…")
        local books = client:genre_books(genre.id, "popular", 20, 0)
        if not books.ok or #(books.data or {}) == 0 then
            show_info("Книги жанра не получены:\n"
                .. tostring(books.error or "пусто"), 12)
            return
        end
        local title = "Жанр: " .. tostring(genre.name)
        local pick = function(art) book_card(s, client, art) end
        show_books(s, title, books.data, pick,
            more_extras(s, title, function(offset, limit)
                return client:genre_books(genre.id, "popular", limit, offset)
            end, 20, 20, pick))
    end
    local items = {}
    for _, genre in ipairs(roots) do
        items[#items + 1] = {
            text = tostring(genre.name)
                .. (tonumber(genre.arts_count)
                    and ("  ·  " .. genre.arts_count .. " книг") or ""),
            callback = function() open_genre(genre) end,
        }
    end
    show_items("Жанры ЛитРес", items, { back = true })
end

-- Лента каталога: o=popular / o=new (новинки — с languages=ru, иначе 500).
local function facets_flow(s, client, o, title)
    show_info("Загружаем «" .. title .. "»…")
    local limit = 20
    local first
    if o == "new" then
        first = client:novelties(limit, 0)
    else
        first = client:popular(limit, 0)
    end
    if not first.ok or #(first.data or {}) == 0 then
        show_info("Лента не получена:\n" .. tostring(first.error or "пусто"), 12)
        return
    end
    local pick = function(art) book_card(s, client, art) end
    show_books(s, title, first.data, pick,
        more_extras(s, title, function(offset, _limit)
            if o == "new" then
                return client:novelties(_limit, offset)
            end
            return client:popular(_limit, offset)
        end, limit, limit, pick))
end

function M.popular_flow(s, client)
    facets_flow(s, client, "popular", "Популярное")
end

function M.novelties_flow(s, client)
    facets_flow(s, client, "new", "Новинки")
end

-- Подборки: список (offset-пагинация); у каждой — top_arts из списка.
function M.collections_flow(s, client)
    show_info("Загружаем подборки…")
    local limit = 20
    local resp = client:collections(limit, 0)
    if not resp.ok or #(resp.data or {}) == 0 then
        show_info("Подборки не получены:\n" .. tostring(resp.error or "пусто"), 12)
        return
    end
    local function open_collection(collection)
        local arts = type(collection.top_arts) == "table"
            and collection.top_arts or {}
        if #arts == 0 then
            show_info("Книги этой подборки сайт отдаёт постранично — "
                .. "в списке их нет.", 10)
            return
        end
        show_books(s, "Подборка: " .. tostring(collection.name or "?"),
            arts, function(art) book_card(s, client, art) end, nil)
    end
    local function render(list, next_offset)
        local items = {}
        for _, collection in ipairs(list) do
            items[#items + 1] = {
                text = tostring(collection.name or "?")
                    .. (tonumber(collection.arts_count)
                        and ("  ·  " .. collection.arts_count) or ""),
                callback = function() open_collection(collection) end,
            }
        end
        if next_offset then
            items[#items + 1] = {
                text = "Ещё…",
                callback = function()
                    show_info("Загружаем ещё…")
                    local next_resp = client:collections(limit, next_offset)
                    if not next_resp.ok or #(next_resp.data or {}) == 0 then
                        show_info("Дальше ничего нет.", 8)
                        return
                    end
                    render(next_resp.data,
                        tonumber(next_resp.pagination.next_page) or nil)
                end,
            }
        end
        show_items("Подборки ЛитРес ("
            .. tostring(resp.counters.all or "?") .. ")", items, { back = true })
    end
    render(resp.data, tonumber(resp.pagination.next_page) or nil)
end

-- «Мои книги» (HAR v1 2026-12-20): вкладки окна /my-books сайта.
-- Прогресс каждой книги уже в карточках списка (read_percent/
-- is_finished/purchased_at) — отдельных GET на книгу не нужно.
function M.my_books_flow(s, client)
    local tabs = {
        { list = "in_progress", label = "Читаю…",
          title = "Читаю (ЛитРес)" },
        { list = "purchased", label = "Купленные…",
          title = "Мои книги ЛитРес" },
        { list = "finished", label = "Прочитанные…",
          title = "Прочитанные (ЛитРес)" },
        { list = "archive", label = "Архив…",
          title = "Архив (ЛитРес)" },
    }
    local items = {}
    for _, tab in ipairs(tabs) do
        items[#items + 1] = {
            text = tab.label,
            callback = function() M.my_books_tab(s, client, tab) end,
        }
    end
    return show_items("Мои книги ЛитРес", items, { back = true })
end

-- Вкладка «Моих книг»: список с курсорной пагинацией — «Ещё…» передаёт
-- after из pagination.next_page КАК ЕСТЬ (курсор уже закодирован
-- сервером; повторное кодирование ломает %2B → %252B).
function M.my_books_tab(s, client, tab)
    show_info("Загружаем «"
        .. tab.label:gsub("…$", "") .. "»…")
    local first = client:my_arts(tab.list, {})
    if not first.ok or #(first.data or {}) == 0 then
        show_info("Список пуст или не получен:\n"
            .. tostring(first.error or "книг нет"), 12)
        return
    end
    local pick = function(art) book_card(s, client, art) end
    local after = first.next_after
    local function more()
        if not after then return nil end
        return { {
            text = "Ещё…",
            callback = function()
                show_info("Загружаем ещё…")
                local resp = client:my_arts(tab.list, { after = after })
                if not resp.ok or #(resp.data or {}) == 0 then
                    show_info("Дальше ничего нет.", 8)
                    return
                end
                after = resp.next_after
                show_books(s, tab.title .. " (дальше)", resp.data, pick,
                    more())
            end,
        } }
    end
    show_books(s, tab.title, first.data, pick, more())
end

-- Вход по логину и паролю: POST /auth/login → sid → settings.
-- Запасной путь — cookies-файл SID (см. README).
function M.login_flow(s, client)
    local dialog
    dialog = InputDialog:new{
        title = "Вход в ЛитРес",
        input = "",
        input_hint = "email или телефон",
        buttons = { {
            { text = "Отмена", callback = function() UIM:close(dialog) end },
            { text = "Дальше", callback = function()
                local login_v = dialog:getInputText() or ""
                UIM:close(dialog)
                if login_v:gsub("%s", "") == "" then return end
                local pass_dialog
                pass_dialog = InputDialog:new{
                    title = "Пароль ЛитРес",
                    input = "",
                    text_type = "password",
                    buttons = { {
                        { text = "Отмена",
                          callback = function() UIM:close(pass_dialog) end },
                        { text = "Войти", callback = function()
                            local password = pass_dialog:getInputText() or ""
                            UIM:close(pass_dialog)
                            if password == "" then return end
                            show_info("Входим…")
                            local sid, err = client:login(login_v, password)
                            if not sid then
                                show_info("Вход не удался:\n" .. tostring(err), 14)
                                return
                            end
                            s:saveSetting("sid", sid)
                            s:flush()
                            show_info("Вход выполнен. sid сохранён "
                                .. "в настройках приложения.", 8)
                        end } },
                    },
                }
                UIM:show(pass_dialog)
                pass_dialog:onShowKeyboard()
            end } },
        },
    }
    UIM:show(dialog)
    dialog:onShowKeyboard()
end

-- ------------------------------------------------------------------
-- Корневое меню модуля
-- ------------------------------------------------------------------

function M.show(o)
    o = o or {}
    local s = settings()
    local probe = open_client(s)
    local items = {}

    items[#items + 1] = {
        text = "Закрыть ЛитРес",
        callback = function()
            if o.on_close then o.on_close() end
        end,
    }
    items[#items + 1] = {
        text = "Поиск книг…",
        callback = function()
            online_flow(s, function(client) M.search_flow(s, client) end)
        end,
    }
    items[#items + 1] = {
        text = "Жанры…",
        callback = function()
            online_flow(s, function(client) M.genres_flow(s, client) end)
        end,
    }
    items[#items + 1] = {
        text = "Популярное…",
        callback = function()
            online_flow(s, function(client) M.popular_flow(s, client) end)
        end,
    }
    items[#items + 1] = {
        text = "Новинки…",
        callback = function()
            online_flow(s, function(client) M.novelties_flow(s, client) end)
        end,
    }
    items[#items + 1] = {
        text = "Подборки…",
        callback = function()
            online_flow(s, function(client) M.collections_flow(s, client) end)
        end,
    }
    items[#items + 1] = {
        text = "Мои книги…",
        callback = function()
            online_flow(s, function(client) M.my_books_flow(s, client) end)
        end,
    }
    items[#items + 1] = {
        text = "Вход по логину и паролю…"
            .. (probe:has_session() and "  (сессия уже есть)" or ""),
        callback = function()
            online_flow(s, function(client) M.login_flow(s, client) end)
        end,
    }

    items[#items + 1] = {
        text = "Импорт cookies…",
        callback = function()
            CookieImport.show{ service = "litres" }
        end,
    }

    show_items("ЛитРес", items, { back = false })
end

return M
