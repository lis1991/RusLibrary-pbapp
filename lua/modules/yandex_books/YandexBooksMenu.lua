--[[
YandexBooksMenu.lua — меню «Яндекс Книги» для автономного PocketBook-
приложения (форк author-today-pbapp / koshim-слой). Стиль повторяет
меню Author.Today (стек/колбэки — по контракту Menu:onMenuSelect).

v2 (фаза 2): к скачиванию по uuid добавлены
  - Поиск книг…            GraphQL Search (точный текст операции из yb_ops);
  - Каталог…               SSR-страницы: категории → секции → книги;
  - Мои авторы…            login из RootPreload@bff → SSR-список → книги автора;
  - Мои книги / Читаю…     GetUserLibrary@graphql-proxy, прокрутка шагом 20
                           (HAR v2 2026-12-15), бейджи доступности/прогресса;
  - Проверка доступа       RootPreload@bff (authenticated/sessionStatus).

v2.3: выбор книги в списках больше НЕ запускает скачивание — открывается
экран «Подробнее о книге» (как страница /work/{id} у Author.Today):
авторы, серия, жанры, издательство, язык, возраст, страницы, статистика
читателей, доступ, книги автора/серии и ПОЛНАЯ аннотация прямо на экране;
«Скачать книгу (EPUB)…» — отдельное действие внутри. Данные — публичная
SSR-страница /books/{uuid} (yb_ssr.parse_book: oldBook + textBook +
emotionRating, запасной путь JSON-LD); для аудио/комикс-uuid сайт карточки
не отдаёт — тогда экран строится из данных списка.
Выбор книги в списках запускает экран карточки; прежний EPUB-поток v1
  metadata_secret → metadata/v4 → AES-256-CBC → contents → ZIP
остался без изменений (кнопка в карточке и «Скачать по ссылке…»).

v2.3.1: карточка не закрывается по тапу на некликабельном контенте.
Факты («Жанры», «Страниц»…) и подписи «Аннотация»/«Примечание издателя»
были строками меню с пустым callback: по контракту onMenuSelect тап по
ЛЮБОЙ строке закрывает экран, под карточкой ничего нет (выбор книги из
списка закрывает список), и случайный тап по аннотации выбрасывал в
главное меню. Теперь весь некликабельный контент карточки — text_block
(тапы глотает handle_tap), закрывают карточку только действия и «← Назад».

v2.3.2: сеть включает framework (koshim/networkmgr), а не модуль и не
Author.Today: каждый сетевой поток идёт через run_online →
NetworkMgr.runWhenConnected — есть сеть, выполняется сразу; нет — прошивка
показывает свой диалог Wi-Fi, не вышло — сообщение «Wi-Fi недоступен».
Раньше соединение поднимал только модуль Author.Today: пока в него не
зайдёшь, Яндекс Книги отвечали «Сеть недоступна или сервер не ответил».

v2.4 (по пожеланиям с устройства):
  - «← Назад» в КАЖДОМ списке и карточке — в полосе под шапкой (слева):
    раньше назад была только последней строкой хвоста списка, на списке
    в сотни строк её не находили;
  - сортировки списков книг: строка «Сортировка: …» в начале списка
    (название/автор/читатели; в «Моих книгах» ещё и прогресс —
    непрочитанные сверху), выбор запоминается отдельно для каждого
    типа списка; сортируется текущая страница (подгруженные «Ещё…»
    страницы сортируются при появлении);
  - вид-карточки: обложка слева, название и строки справа, ~3 книги на
    экран — вольная интерпретация вида родной библиотеки; переключение
    полосой под шапкой («нажал — переключил»), вид запоминается;
    обложки ({uuid}.img в {data}/cache/yandex_books/covers) докачиваются
    при показе карточек — повторный показ экрана сеть не дёргает.

Подключение (см. README_YB_EMBED.md): файлы в lua/ приложения; пункт в
корневом меню Author.Today добавляется патчем app.lua (обёртка
buildMainMenuItems): require("YandexBooksMenu").show{}

Настройки: data_dir/settings/yandex_books.lua (формат KOReader LuaSettings):
  cookies_path     — Netscape cookies.txt для .yandex.ru
  download_folder  — каталог для EPUB
  last_book        — последняя скачанная книга (для «Открыть»)
]]
local host = require("host")
local UIM = require("koshim.uimanager")
local Menu = require("koshim.menu")
local InputDialog = require("koshim.inputdialog")
local InfoMessage = require("koshim.infomessage")
local ConfirmBox = require("koshim.confirmbox")
local ReaderUI = require("koshim.readerui")
local NetworkMgr = require("koshim.networkmgr")
local LuaSettings = require("luasettings")
local DataStorage = require("datastorage")
-- device/container — как в main.lua плагина: Screen:getSize() для
-- полноэкранного контейнера (полный e-ink-обнов при перерисовке меню)
local Screen = require("device").screen
local CenterContainer = require("koshim.container").centercontainer

local Client = require("YandexBooksClient")
local Bookshelf = require("bookshelf")
local GraphQL = require("YandexBooksGraphQL")
local Catalog = require("YandexBooksCatalog")
local Rest = require("YandexBooksRest")
local Covers = require("yb_covers")
local ybssr = require("yb_ssr")
local Vault = require("cookievault")
local CookieImport = require("cookieimport")

local M = { VERSION = "2.5.0" }

-- ------------------------------------------------------------------
-- Настройки и клиенты
-- ------------------------------------------------------------------

local function settings()
    return LuaSettings:open(DataStorage.getSettingsDir() .. "/yandex_books.lua")
end

local function default_cookies_path()
    return DataStorage.getDataDir() .. "/yandex_books_cookies.txt"
end

local function default_download_folder()
    return DataStorage.getDataDir() .. "/yandex_books"
end

-- Каталог скачивания (настройка или умолчание) — для авторегистрации уже
-- скачанных файлов на общей полке (Bookshelf.discover_all)
function M.download_folder(s)
    return s:readSetting("download_folder") or default_download_folder()
end

local function ensure_dir(path)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs and lfs.mkdir then
        -- mkdir(2) создаёт один уровень — идём по сегментам, как datastorage-шим
        local acc = ""
        for seg in path:gmatch("[^/]+") do
            acc = acc .. "/" .. seg
            pcall(lfs.mkdir, acc)
        end
    end
end

local function open_client(s)
    -- куки — из шифрованного хранилища; нет (или host.db_* недоступен) —
    -- старый путь по файлу, как до vault
    local opts = { request_delay = tonumber(s:readSetting("request_delay")) or 0 }
    local ok_text, text = pcall(Vault.export_text, "yandex_books")
    if ok_text and text then
        opts.cookies_text = text
    else
        opts.cookies_path = s:readSetting("cookies_path") or default_cookies_path()
    end
    local ok, client_or_err = pcall(Client.new, Client, opts)
    if not ok then
        return nil, tostring(client_or_err)
    end
    return client_or_err
end

-- связка: транспорт v1 + GraphQL + SSR-каталог на одном cookie-jar
-- (конструкторы объявлены через «function M:new(o)» — только двоеточие)
local function open_all(s)
    local client, cerr = open_client(s)
    if not client then return nil, nil, cerr end
    local gql = GraphQL:new{ http_client = client }
    local cat = Catalog:new{ http_client = client }
    -- REST v5 (анонимный каталог без cookies) — карточка книги, витрины:
    -- см. YandexBooksRest.lua и BOOK_SERVICES_API.md
    local rest = Rest:new{}
    return client, { gql = gql, cat = cat, rest = rest }, nil
end

local function show_info(text, timeout)
    UIM:show(InfoMessage:new{ text = text, timeout = timeout })
end

--[[ Транзитные InfoMessage под полноэкранным меню не нужны: UIM:show
выталкивает их только перед transient-виджетом (koshim/uimanager), поэтому
перед показом меню вычищаем их сами — иначе после закрытия меню BACK
попадает в устаревшее сообщение вместо предыдущего экрана. ]]
local function pop_transients()
    while UIM:top() and UIM._stack[#UIM._stack]._transient do
        UIM:close(UIM:top())
    end
end

--[[ Сеть — задача framework (koshim/networkmgr), модуль сам соединение не
трогает: runWhenConnected при живой сети выполняет поток сразу, при
выключенном Wi-Fi вызывает host.net_connect() (на 6.x это блокирующий
модальный вызов — системный диалог Wi-Fi показывает сама прошивка), при
неудаче показывает сообщение «Wi-Fi недоступен» и поток не запускает.
Все сетевые пункты меню и скачивание идут через эти обёртки. ]]
local function run_online(fn)
    NetworkMgr.runWhenConnected(fn)
end

-- Сетевой поток с клиентом: сеть (framework) → клиент/контекст → действие.
local function online_flow(s, fn)
    run_online(function()
        local client, ctx, cerr = open_all(s)
        if not client then
            show_info("Клиент не создан:\n" .. cerr, 10)
            return
        end
        fn(ctx)
    end)
end

-- ------------------------------------------------------------------
-- Скачивание (поток v1 без изменений)
-- ------------------------------------------------------------------

-- Скачивание: сеть поднимает framework. Точка вызывается из двух мест —
-- карточки книги и «Скачать по ссылке…» (карточка открывается только из
-- онлайн-списков, но runWhenConnected в обоих случаях безопасен: при живой
-- сети callback выполняется сразу).
function M.download_book(s, uuid)
    run_online(function()
        M.download_book_online(s, uuid)
    end)
end

function M.download_book_online(s, uuid)
    local client, cerr = open_client(s)
    if not client then
        show_info("Клиент не создан:\n" .. cerr, 10)
        return
    end

    local folder = M.download_folder(s)
    ensure_dir(folder)
    local tmp_path = folder .. "/.yandex_" .. uuid .. ".epub.part"

    show_info("Яндекс Книги: запрашиваем книгу…")
    local ok, info = client:download_epub(uuid, {
        out_path = tmp_path,
        -- транзитные InfoMessage сменяют друг друга на каждом шаге
        on_status = function(text)
            show_info("Яндекс Книги: " .. text)
        end,
    })
    if not ok then
        os.remove(tmp_path)
        show_info("Ошибка скачивания:\n" .. tostring(info), 12)
        return
    end

    local final_path = folder .. "/" .. Client.safe_filename(info.title) .. ".epub"
    os.remove(final_path)
    os.rename(tmp_path, final_path)
    s:saveSetting("last_book", final_path)
    s:saveSetting("last_title", info.title)
    s:flush()
    -- ОБЩАЯ полка скачанного (bookshelf фреймворка): пометка источника —
    -- «Яндекс Книги». Обновления нет: EPUB собирается из личной страницы
    -- книги аккаунта, стабильного адреса файла у сервиса нет.
    Bookshelf.record{
        path = final_path,
        title = info.title,
        ext = "epub",
        source = "Яндекс Книги",
        kind = "yandex_books",
        size = info.size,
        time = os.time(),
    }

    local summary = string.format(
        "Книга скачана: %s\nГлав: %d. Размер: %d КБ.%s\n\nОткрыть её сейчас?",
        info.title, info.chapters, math.ceil(info.size / 1024),
        #info.skipped > 0
            and ("\nПропущено файлов (обложка/картинки): " .. #info.skipped) or "")
    UIM:show(ConfirmBox:new{
        text = summary,
        ok_text = "Да",
        cancel_text = "Нет",
        ok_callback = function()
            -- книга открывается системной читалкой (inkview OpenBook)
            local ok_open, err = pcall(ReaderUI.showReader, ReaderUI, final_path)
            if not ok_open then
                show_info("Не удалось открыть файл:\n" .. tostring(err)
                    .. "\n\nФайл: " .. final_path, 12)
            end
        end,
    })
end

function M.download_flow(s)
    local dialog
    dialog = InputDialog:new{
        title = "Скачивание книги Яндекс Книги",
        input = "",
        input_hint = "books.yandex.ru/reader/{uuid}, /books/{uuid} или {uuid}",
        description = "Вставьте адрес страницы книги (…/reader/{uuid}, "
            .. "…/books/{uuid}) или uuid.\n"
            .. "uuid — короткий код из букв и цифр.",
        buttons = { {
            {
                text = "Отмена",
                callback = function() UIM:close(dialog) end,
            },
            {
                text = "Скачать",
                callback = function()
                    local value = dialog:getInputText() or ""
                    UIM:close(dialog)
                    local uuid = Client.parse_book_uuid(value)
                    if not uuid then
                        show_info("Не удалось распознать uuid книги.\n"
                            .. "Пример: books.yandex.ru/reader/AbC123xyz", 8)
                        return
                    end
                    M.download_book(s, uuid)
                end,
            },
        } },
    }
    UIM:show(dialog)
    dialog:onShowKeyboard()
end

-- ------------------------------------------------------------------
-- Списки результатов: единый конструктор подменю
-- ------------------------------------------------------------------

-- Вид списка книг: "list" (строки) | "cards" (карточки с обложками,
-- ~3 на экран). Одно состояние на весь модуль, переключается полосой
-- под шапкой прямо в списке; выбор переживает перезапуск (settings).
local function cards_enabled(s)
    return s:readSetting("view_mode") == "cards"
end

-- Полоса-переключатель вида: одна строка тулбара, подпись БЕЗ пояснений
-- (п.4 ТЗ: «Вид: список»/«Вид: обложки»); тап — переключил; после
-- переключения on_switch перерисовывает список (старый контейнер списка
-- закрывает вызывающая сторона — см. show_list).
local function view_toggle(s, on_switch)
    return {
        text = function()
            return cards_enabled(s) and "Вид: обложки" or "Вид: список"
        end,
        callback = function()
            s:saveSetting("view_mode", cards_enabled(s) and "list" or "cards")
            s:flush()
            on_switch()
        end,
    }
end

-- Готовый полноэкранный список из собранных пунктов (v2.3): пункт с
-- callback при выборе закрывается (close_callback → UIM:close),
-- text_block тапы глотает (см. koshim/menu.lua handle_tap). Вынесено из
-- show_list для экрана карточки книги, где пункты разнородные.
-- opts.toggle — полоса-переключатель вида (koshim Menu: toggle);
-- opts.back — кнопка «← Выход» в левой трети тулбара: закрывает экран
-- (UIM перерисует верх стека). Видна сразу, в отличие от пункта «← Назад»
-- в хвосте, до которого на длинном списке не долистать.
-- opts.sort — кнопка «Сортировка» в центре тулбара (koshim Menu: sort).
-- opts.card_page_pool / opts.card_page_fetch — пул и докачка обложек
-- вида-карточек (только оперативка; см. koshim/menu.lua).
local function show_items(title, items, opts)
    opts = opts or {}
    local container
    local list = Menu:new{
        title = title,
        item_table = items,
        is_enable_shortcut = false,
        is_borderless = true,
        is_popout = false,
        toggle = opts.toggle,
        back = opts.back and {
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
    -- как renderMenu() плагина: CenterContainer с covers_fullscreen —
    -- перерисовка полным рефрешем, без «призраков» прошлого экрана
    pop_transients()
    container = CenterContainer:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    table.insert(container, list)
    UIM:show(container)
    return container
end

-- ------------------------------------------------------------------
-- Сортировки списков (v2.4)
-- ------------------------------------------------------------------

local function lower_or(v)
    return tostring(v or ""):lower()
end

-- Сравнения nil-безопасны: отсутствующее поле — в конец списка.
local brief_author_cmp = function(a, b)
    local fa, fb = lower_or(a.authors), lower_or(b.authors)
    if fa == "" and fb ~= "" then return false end
    if fb == "" and fa ~= "" then return true end
    return fa < fb
end

-- Поиск/каталог/раздел/серия/автор: книги-брифы с name/authors/listeners.
local BRIEF_SORTERS = {
    { id = "default", label = "как на сайте" },
    { id = "name", label = "по названию (А→Я)",
      cmp = function(a, b) return lower_or(a.name) < lower_or(b.name) end },
    { id = "author", label = "по автору (А→Я)", cmp = brief_author_cmp },
    { id = "listeners", label = "по читателям (популярные сверху)",
      cmp = function(a, b)
          return (tonumber(b.listeners) or -1) < (tonumber(a.listeners) or -1)
      end },
}

-- «Мои книги»: с прогрессом — непрочитанные сверху, прочитанные в конец.
local LIBRARY_SORTERS = {
    { id = "default", label = "как в библиотеке сайта" },
    { id = "name", label = "по названию (А→Я)",
      cmp = function(a, b) return lower_or(a.name) < lower_or(b.name) end },
    { id = "author", label = "по автору (А→Я)", cmp = brief_author_cmp },
    { id = "progress", label = "по прогрессу (непрочитанные сверху)",
      cmp = function(a, b)
          local pa = (a.finished == true) and 101 or (tonumber(a.percent) or 0)
          local pb = (b.finished == true) and 101 or (tonumber(b.percent) or 0)
          return pa < pb
      end },
}

-- «Мои авторы» (персоны).
local PERSON_SORTERS = {
    { id = "default", label = "как на сайте" },
    { id = "name", label = "по имени (А→Я)",
      cmp = function(a, b) return lower_or(a.name) < lower_or(b.name) end },
}

local function sorter_label(sorters, sort_id)
    for _, e in ipairs(sorters or {}) do
        if e.id == sort_id then return e.label end
    end
    return (sorters and sorters[1] and sorters[1].label) or ""
end

--[[ Устойчивая сортировка КОПИИ списка (table.sort нестабилен — тай-брейк
по исходному порядку); сбой сравнения не роняет экран — исходный порядок. ]]
local function apply_sort(entries, sorters, sort_id)
    if not (sorters and sort_id) then return entries end
    for _, e in ipairs(sorters) do
        if e.id == sort_id then
            if not e.cmp then return entries end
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

-- Строка row_of → пункт вида-карточек (скетч пользователя): автор и
-- бейджи — из полей строки; структурные поля нижней строки карточки —
-- птичка синхронизации, точка новых глав, дата, прогресс — row_of отдаёт
-- как row.synced / row.new_chapters / row.date / row.progress. Что не
-- задано — слот в карточке не рисуется (nil = «нет данных», не «нет»).
local function brief_to_card_item(row, cover_url, uuid)
    return {
        text = row.text,
        card = {
            cover_id = uuid,
            cover_url = cover_url,
            author = row.subtitle,
            badges = row.info,
            synced = row.synced,
            new_chapters = row.new_chapters,
            date = row.date,
            progress = row.progress,
        },
    }
end

--[[ Единый конструктор списков (v2.4):
  show_list(title, entries, row_of, on_pick, extra_items, opts)
    opts.sorters  — варианты сортировки: строка «Сортировка: …» в начале
                    списка; выбор — радиосписок; сортируется ТЕКУЩУЮ
                    страница (подгруженные «Ещё…» — при появлении);
    opts.sort_key — ключ запоминания выбора (yb_sort_<key> в settings);
    opts.covers   — списку книг доступен вид-карточки: полоса-переключатель
                    вида; обложки карточек — ТОЛЬКО в оперативке: пул
                    cover_pool одного показа списка, байты недостающих
                    докачивает меню перед отрисовкой страницы
                    (koshim Menu: card_page_fetch), при смене страницы
                    пул чистится — скачали, отрисовали, листнули, выкинули.
  «← Назад» — в полосе под шапкой каждого списка. ]]
local function show_list(title, entries, row_of, on_pick, extra_items, opts)
    opts = opts or {}
    local s = settings()
    local sorters = opts.sorters
    local sort_id = sorters
        and (s:readSetting("yb_sort_" .. tostring(opts.sort_key or "list"))
             or "default") or nil

    local container, sort_container
    local show_sort_screen
    -- прямое объявление: экран сортировки (ниже) вызывает render из своего
    -- замыкания, а «local function render» ниже замыкания в него не виден —
    -- выбор сортировки падал с «attempt to call global 'render'»
    local render
    -- пул обложек текущего списка: один на все перерисовки списка
    -- (сортировка/переключение вида), умирает вместе со списком
    local cover_pool = {}

    -- докачка байтов одной обложки (RAM-only): клиент создаётся лениво и
    -- только если карточки реально включены; webp fetch не возвращает
    local cover_client
    local function cover_fetch(card)
        if not (card.cover_url and card.cover_id) then return nil end
        if cover_client == nil then cover_client = open_client(s) end
        if not cover_client then return nil end
        return Covers.fetch(cover_client, card.cover_id, card.cover_url)
    end

    show_sort_screen = function()
        local items = {}
        for _, e in ipairs(sorters or {}) do
            items[#items + 1] = {
                text = (e.id == sort_id and "●  " or "     ") .. e.label,
                callback = function()
                    sort_id = e.id
                    s:saveSetting(
                        "yb_sort_" .. tostring(opts.sort_key or "list"), e.id)
                    s:flush()
                    UIM:close(sort_container)
                    UIM:close(container)
                    render(apply_sort(entries, sorters, sort_id))
                end,
            }
        end
        sort_container = show_items(title .. " — сортировка", items,
            { back = true })
    end

    render = function(list)
        local items = {}
        if sorters then
            items[#items + 1] = { text = "Сортировка: "
                .. sorter_label(sorters, sort_id), callback = function()
                show_sort_screen()
            end }
        end
        local as_cards = opts.covers and cards_enabled(s)
        for i, entry in ipairs(list) do
            local row = row_of(entry, i)
            local item
            if type(row) == "table" then
                if as_cards then
                    item = brief_to_card_item(row, entry.cover_url,
                        entry.uuid or entry.init_uuid)
                else
                    -- ПРОСТОЙ ВИД (претензия 2026-12-20, оба модуля): та же
                    -- карточка БЕЗ обложки и без плейсхолдера — koshim рисует
                    -- её от левого края, места под обложку не резервирует
                    item = brief_to_card_item(row, nil, nil)
                end
            else
                item = { text = tostring(row) }
            end
            item.callback = function() on_pick(entry) end
            items[#items + 1] = item
        end
        for _, extra in ipairs(extra_items or {}) do
            items[#items + 1] = extra
        end
        container = show_items(title, items, {
            toggle = opts.covers and view_toggle(s, function()
                UIM:close(container)
                render(list)
            end) or nil,
            back = true,
            sort = sorters and { callback = function()
                show_sort_screen()
            end } or nil,
            card_page_pool = cover_pool,
            card_page_fetch = as_cards and cover_fetch or nil,
        })
    end

    render(apply_sort(entries, sorters, sort_id))
    return container
end

local function kind_badge(brief)
    local badges = {
        TextBook = "[книга]",
        AudioBook = "[аудио]",
        ComicBook = "[комикс]",
        TextSerial = "[сериал]",
        Series = "[серия]",
        Bookshelf = "[полка]",
        Topic = "[тема]",
        Person = "[автор]",
        User = "[пользователь]",
        Publisher = "[издатель]",
    }
    return badges[brief.kind] or "[" .. tostring(brief.kind) .. "]"
end

-- строка книги для списков: название + автор + объём (3 строки в меню)
local function brief_row(brief)
    local who = brief.authors or brief.narrators
    local info = {}
    if brief.kind and brief.kind ~= "TextBook" then
        info[#info + 1] = kind_badge(brief)
    end
    if brief.listeners then
        info[#info + 1] = string.format("%d читателей", brief.listeners)
    end
    if brief.price then info[#info + 1] = tostring(brief.price) end
    if brief.in_library then info[#info + 1] = "в библиотеке" end
    return {
        text = brief.name or "?",
        subtitle = (who and who ~= "") and tostring(who) or nil,
        info = #info > 0 and table.concat(info, " · ") or nil,
    }
end

-- ------------------------------------------------------------------
-- Выбор результата поиска/каталога: что делать с найденным
-- ------------------------------------------------------------------

local DOWNLOADABLE = {
    TextBook = true, AudioBook = true, ComicBook = true, TextSerial = true,
}

local function pick_found_item(s, ctx, brief)
    if brief.kind == "Person" then
        show_info("Книги автора " .. (brief.name or "?") .. "…")
        local author, aerr = ctx.cat:author_books(brief.uuid)
        if not author then
            show_info("Ошибка:\n" .. tostring(aerr), 10)
            return
        end
        show_list("Книги: " .. (author.name or brief.name or "?"), author.books,
            brief_row,
            function(book) M.book_card(s, ctx, book) end,
            nil, { sorters = BRIEF_SORTERS, sort_key = "author", covers = true })
    elseif DOWNLOADABLE[brief.kind] and (brief.init_uuid or brief.uuid) then
        -- книги/аудио/комиксы: не качаем сразу — карточка с описанием
        -- (v2.3), скачивание — действие внутри карточки
        M.book_card(s, ctx, brief)
    else
        show_info("Тип «" .. tostring(brief.kind) .. "» пока только для просмотра:\n"
            .. tostring(brief.name), 8)
    end
end

-- ------------------------------------------------------------------
-- Карточка книги («Подробнее», v2.3 — как страница /work/{id} в AT)
-- ------------------------------------------------------------------

-- «Автор» / «Авторы» по числу перечисленных имён
local function authors_label(authors)
    if not authors or authors == "" then return nil end
    local n = 1
    for _ in tostring(authors):gmatch(",%s*") do n = n + 1 end
    return (n > 1 and "Авторы: " or "Автор: ") .. tostring(authors)
end

-- Коды языков страницы книги -> подпись; неизвестный код показываем как есть
local LANG_LABELS = {
    ru = "русский", en = "английский", uk = "украинский",
    be = "белорусский", kk = "казахский", es = "испанский",
    fr = "французский", de = "немецкий", it = "итальянский",
    ja = "японский", zh = "китайский",
}

-- Абзацы аннотации: пустая строка — отбивка (как splitIntroParagraphs AT;
-- одиночные \n сохраняются — DrawTextRect переносит и по ним, и по ширине)
local function split_paragraphs(text)
    local out = {}
    for chunk in (tostring(text) .. "\n\n"):gmatch("(.-)\n\n") do
        local para = tostring(chunk):gsub("^%s+", ""):gsub("%s+$", "")
        if para:match("%S") then out[#out + 1] = para end
    end
    return out
end

-- Жанры в строки по 3 (как pushTagRows у Author.Today: длинную строку
-- draw_text молча обрежет — не урезаем, а переносим)
local function push_tag_rows(add_row, tags)
    for start = 1, #tags, 3 do
        local chunk = {}
        for i = start, math.min(start + 2, #tags) do
            chunk[#chunk + 1] = tags[i]
        end
        add_row((start == 1 and "Жанры: " or "         ")
            .. table.concat(chunk, ", "))
    end
end

--[[ Карточка REST v5 (YandexBooksRest:book/audiobook) → поля экрана
«О книге»: у SSR-парсера и REST разные формы (title vs name, темы —
объекты, серии — series_list). Проверено живьём 2026-12-20 (см.
BOOK_SERVICES_API.md); отсутствующее поле остаётся nil — экран честно
пропустит строку. Нужен как запасной источник: SSR-страница аудио-uuid —
SPA-заглушка, а REST отвечает JSON и для аудио. ]]
local function rest_card_to_info(card)
    local topics = {}
    for _, t in ipairs(type(card.topics) == "table" and card.topics or {}) do
        if type(t) == "table" and t.title then topics[#topics + 1] = t.title end
    end
    local series, series_count
    local series_list = type(card.series_list) == "table" and card.series_list or {}
    if type(series_list[1]) == "table" then
        series = series_list[1].title or series_list[1].name
        series_count = series_list[1].parts_count
    end
    local publishers = type(card.publishers) == "table" and card.publishers or {}
    local narrators = {}
    for _, n in ipairs(type(card.narrators) == "table" and card.narrators or {}) do
        if type(n) == "table" and n.name then narrators[#narrators + 1] = n.name end
    end
    local authors = card.authors
    if type(authors) == "table" then
        local names = {}
        for _, a in ipairs(authors) do
            names[#names + 1] = (type(a) == "table" and a.name or tostring(a))
        end
        authors = table.concat(names, ", ")
    end
    local author_uuid
    local ao = type(card.authors_objects) == "table" and card.authors_objects or {}
    if type(ao[1]) == "table" and ao[1].uuid then author_uuid = ao[1].uuid end
    local available
    if card.can_be_read ~= nil then available = card.can_be_read == true end
    return {
        name = card.title or card.name,
        authors = authors,
        author_uuid = author_uuid,
        narrators = #narrators > 0 and table.concat(narrators, ", ") or nil,
        annotation = card.annotation,
        editor_annotation = card.editor_annotation,
        topics = topics,
        series = series,
        series_count = series_count,
        in_series = {},
        publisher = type(publishers[1]) == "table" and publishers[1].name or nil,
        language = card.language,
        age = type(card.age_restriction) == "table"
            and (card.age_restriction.name or card.age_restriction.value)
            or card.age_restriction,
        pages = card.paper_pages,
        readers = card.readers_count,
        available = available,
    }
end

--[[
book_card(s, ctx, brief) — экран «Подробнее о книге». brief — то, что было
известно из списка ({uuid|init_uuid, name, authors, narrators, kind,
in_library, available}; unavailable/available=false — «Мои книги» сказали,
что книга недоступна аккаунту, это главнее публичной страницы). Данные
карточки: ctx.cat:book(uuid) — публичная SSR-страница /books/{uuid}; без
ответа (аудио/комикс-uuid, изменённый формат) — REST v5 (анонимно,
YandexBooksRest); без REST — экран строится из brief.

Контракт koshim/menu.lua на этом экране:
  - { text_block = … } — ВЕСЬ некликабельный контент (шапка, факты,
    подписи «Аннотация»/«Примечание издателя», текст аннотации): тапы
    глотаются (handle_tap), длинный текст раскладывается по страницам
    кнопками «стр. назад»/«вперёд». v2.3.1: факты и подписи были строками
    с пустым callback — по контракту onMenuSelect тап по любой строке
    ЗАКРЫВАЕТ экран, под карточкой пусто (выбор книги из списка закрывает
    список), и случайный тап по аннотации выбрасывал в главное меню;
  - действия («Скачать…», «Книги автора…») и «← Назад» — единственные
    строки-кнопки: callback закрывает экран и открывает InfoMessage/список
    поверх, как выбор книги из списка.
]]
function M.book_card(s, ctx, brief)
    brief = brief or {}
    local uuid = brief.init_uuid or brief.uuid
    if not uuid then
        show_info("Не удалось определить uuid книги.", 8)
        return
    end

    show_info("Загружаем карточку книги…")
    local info, ierr = ctx.cat:book(uuid)
    if not info and ctx.rest then
        -- REST v5 — запасной источник карточки (аудио-uuid SSR не отдаёт)
        local rest_resp = (brief.kind == "AudioBook")
            and ctx.rest:audiobook(uuid) or ctx.rest:book(uuid)
        if rest_resp.ok and type(rest_resp.data) == "table" then
            info = rest_card_to_info(rest_resp.data)
            info.uuid = info.uuid or uuid
            info.init_uuid = info.init_uuid or uuid
            info.kind = brief.kind
            info.load_error = nil
        end
    end
    if not info then
        info = {
            name = brief.name,
            uuid = uuid,
            init_uuid = uuid,
            kind = brief.kind,
            load_error = ierr,
        }
    end
    -- нормализация источников (SSR full / JSON-LD / запасной из списка):
    -- коллекции всегда таблицы — сборщик пунктов ниже не проверяет на nil
    info.topics = info.topics or {}
    info.in_series = info.in_series or {}
    -- склейка со списком: аннотации в списке нет, зато там были авторы,
    -- читатели, цена и личная доступность
    if not info.authors and (brief.authors or brief.narrators) then
        info.authors = brief.authors or brief.narrators
    end
    if info.in_library == nil and brief.in_library ~= nil then
        info.in_library = brief.in_library
    end
    if info.name == nil or info.name == "?" then info.name = brief.name or uuid end
    local blocked = brief.unavailable == true or brief.available == false

    local items = {}

    -- шапка: название и авторы полным текстом — длинное название в шапке
    -- меню обрезается одной строкой, поэтому дублируем блоком
    items[#items + 1] = { text_block = info.name
        .. (info.authors and ("\n" .. tostring(info.authors)) or "") }

    -- факты: один факт — один text_block (v2.3.1: не строки-кнопки! тап по
    -- строке закрывает экран по контракту onMenuSelect — см. контракт выше)
    local function row(text)
        if text and text ~= "" then
            items[#items + 1] = { text_block = text }
        end
    end
    row(authors_label(info.authors))
    if brief.kind == "AudioBook" and brief.narrators and brief.narrators ~= "" then
        row("Читают: " .. tostring(brief.narrators))
    end
    if info.series then
        -- «Серия: X (3 книги)» / «(5 книг)» / «(1 книга)» — если список
        -- серии пришёл на той же странице
        local n_label
        if info.series_count then
            local n = info.series_count
            local word = "книг"
            if n % 10 == 1 and n % 100 ~= 11 then word = "книга"
            elseif n % 10 >= 2 and n % 10 <= 4
                and (n % 100 < 12 or n % 100 > 14) then word = "книги" end
            n_label = string.format("%d %s", n, word)
        end
        row("Серия: " .. info.series
            .. (n_label and (" (" .. n_label .. ")") or ""))
    end
    push_tag_rows(row, info.topics or {})
    row(info.publisher and ("Издательство: " .. info.publisher) or nil)
    local lang = info.language and (LANG_LABELS[info.language] or info.language)
    row(lang and ("Язык: " .. lang) or nil)
    row(info.age and info.age ~= "" and ("Возраст: " .. info.age) or nil)
    row(info.pages and ("Страниц: " .. tostring(info.pages)) or nil)
    row(info.readers and ("Читателей: " .. tostring(info.readers)) or nil)
    local counters = {}
    if info.emotions then counters[#counters + 1] = "реакций: " .. info.emotions end
    if info.quotes then counters[#counters + 1] = "цитат: " .. info.quotes end
    row(#counters > 0 and ("Оценки читателей — " .. table.concat(counters, " · ")) or nil)
    if info.linked_audio and info.linked_audio > 0 and brief.kind ~= "AudioBook" then
        row("Есть аудиоверсия")
    end
    -- доступ: слово «Моих книг» (brief) главнее публичной страницы (SSR)
    local access
    if blocked then
        access = "недоступна аккаунту (проверьте подписку)"
    elseif info.available ~= nil then
        access = info.available and "доступна" or "недоступна аккаунту"
        if info.available_full then access = access .. " (полная версия)" end
    elseif info.can_be_read then
        access = "доступна для чтения"
    end
    row(access and ("Доступ: " .. access) or nil)
    if info.in_library then
        row("В библиотеке"
            .. (info.percent and (" — прочитано " .. info.percent .. "%") or ""))
    end
    row(info.load_error and ("Данные страницы книги недоступны ("
        .. tostring(info.load_error) .. ")") or nil)

    -- действия
    if blocked then
        row("Скачивание недоступно: книга закрыта для аккаунта")
    else
        items[#items + 1] = {
            text = "Скачать книгу (EPUB)…",
            callback = function() M.download_book(s, uuid) end,
        }
    end
    if info.author_uuid then
        items[#items + 1] = {
            text = "Книги автора…",
            callback = function()
                show_info("Книги автора…")
                local author, aerr = ctx.cat:author_books(info.author_uuid)
                if not author then
                    show_info("Ошибка:\n" .. tostring(aerr), 10)
                    return
                end
                show_list("Книги: " .. (author.name or info.authors or "?"),
                    author.books, brief_row,
                    function(book) M.book_card(s, ctx, book) end,
                    nil, { sorters = BRIEF_SORTERS, sort_key = "author", covers = true })
            end,
        }
    end
    if #info.in_series > 0 then
        items[#items + 1] = {
            text = "Книги серии: " .. (info.series or "?") .. "…",
            callback = function()
                -- список пришёл на той же странице книги — запроса не нужно
                show_list("Серия: " .. (info.series or "?"), info.in_series,
                    brief_row,
                    function(book) M.book_card(s, ctx, book) end,
                    nil, { sorters = BRIEF_SORTERS, sort_key = "series", covers = true })
            end,
        }
    end
    if ctx.gql then
        -- Похожие и продолжение серии (BookRelations, мобильный шлюз —
        -- анонимно; REST-пути рекомендаций не существует)
        items[#items + 1] = {
            text = "Похожие и в серии…",
            callback = function()
                M.related_flow(s, ctx, info.name, uuid)
            end,
        }
    end

    -- аннотация: полный текст прямо на карточке (как вкладка «Аннотация»
    -- на странице книги сайта); пагинация меню разложит длинный текст
    local annotation = info.annotation
    if annotation and annotation ~= "" then
        row("Аннотация")
        for _, para in ipairs(split_paragraphs(annotation)) do
            items[#items + 1] = { text_block = para }
        end
        if info.editor_annotation and info.editor_annotation ~= "" then
            row("Примечание издателя")
            for _, para in ipairs(split_paragraphs(info.editor_annotation)) do
                items[#items + 1] = { text_block = para }
            end
        end
    elseif not info.load_error then
        row("Аннотации на странице книги нет.")
    end

    items[#items + 1] = {
        text = "← Назад",
        callback = function() end, -- закрытие делает close_callback
    }
    return show_items("О книге — " .. tostring(info.name), items, { back = true })
end

-- ------------------------------------------------------------------
-- Поиск
-- ------------------------------------------------------------------

function M.search_flow(s, ctx, seed_query)
    local dialog
    dialog = InputDialog:new{
        title = "Поиск в Яндекс Книгах",
        input = seed_query or "",
        input_hint = "автор, название, серия…",
        description = "Поиск идёт тем же запросом, что и сайт "
            .. "(операция Search, выдача: книги, аудио, серии, полки).",
        buttons = { {
            {
                text = "Отмена",
                callback = function() UIM:close(dialog) end,
            },
            {
                text = "Найти",
                callback = function()
                    local value = (dialog:getInputText() or ""):gsub("^%s*(.-)%s*$", "%1")
                    UIM:close(dialog)
                    if value == "" then return end
                    show_info("Ищем «" .. value .. "»…")
                    local resp = ctx.gql:search(value, "")
                    if not resp.ok then
                        show_info("Ошибка поиска:\n" .. tostring(resp.error), 12)
                        return
                    end
                    if #resp.items == 0 then
                        show_info("Ничего не найдено по запросу «" .. value .. "».", 8)
                        return
                    end
                    -- «Ещё»: курсор следующей страницы (у сайта "1,25" и т.п.)
                    local extras = {}
                    if resp.cursor and resp.cursor ~= "" then
                        extras[#extras + 1] = {
                            text = "Ещё (страница 2)…",
                            callback = function()
                                show_info("Ищем ещё…")
                                local next_resp = ctx.gql:search(value, resp.cursor)
                                if not next_resp.ok or #next_resp.items == 0 then
                                    show_info("Дальше ничего нет.", 8)
                                    return
                                end
                            show_list("Поиск: " .. value .. " (стр. 2)",
                                next_resp.items, brief_row,
                                function(brief)
                                    pick_found_item(s, ctx, brief)
                                end,
                                nil, { sorters = BRIEF_SORTERS,
                                       sort_key = "search", covers = true })
                            end,
                        }
                    end
                    show_list("Поиск: " .. value, resp.items, brief_row,
                        function(brief) pick_found_item(s, ctx, brief) end,
                        extras, { sorters = BRIEF_SORTERS, sort_key = "search",
                                  covers = true })
                end,
            },
        } },
    }
    UIM:show(dialog)
    dialog:onShowKeyboard()
end

-- ------------------------------------------------------------------
-- Каталог: категории → витрина → полный список раздела
-- ------------------------------------------------------------------

function M.catalog_flow(s, ctx)
    show_info("Загружаем категории…")
    local ok, result = pcall(ctx.cat.categories, ctx.cat)
    if not ok or not result then
        show_info("Ошибка каталога:\n" .. tostring(result), 12)
        return
    end
    show_list("Каталог Яндекс Книг", result.categories,
        function(cat) return cat.name or cat.uuid end,
        function(cat)
            show_info("Открываем «" .. (cat.name or "?") .. "»…")
            local showcase, serr = ctx.cat:showcase(cat.slug, cat.uuid)
            if not showcase then
                show_info("Ошибка витрины:\n" .. tostring(serr), 12)
                return
            end
            -- в витрине по 10 книг на раздел: собрать общий список
            local entries = {}
            for _, sec in ipairs(showcase.sections) do
                for _, book in ipairs(sec.books) do
                    entries[#entries + 1] = book
                end
            end
            local extras = {}
            for _, sec in ipairs(showcase.sections) do
                if sec.slug and sec.cursor and sec.cursor ~= "" then
                    extras[#extras + 1] = {
                        text = "Весь раздел: " .. sec.name .. "…",
                        callback = function()
                            M.section_flow(s, ctx, sec, sec.cursor)
                        end,
                    }
                end
            end
            show_list("Каталог: " .. (showcase.name or cat.name or "?"),
                entries, brief_row,
                function(brief) pick_found_item(s, ctx, brief) end,
                extras, { sorters = BRIEF_SORTERS, sort_key = "catalog",
                          covers = true })
        end)
end

-- Полный список раздела с пагинацией «?cursor=N»
function M.section_flow(s, ctx, sec, cursor)
    show_info("Загружаем список…")
    local list, lerr = ctx.cat:section(sec.slug, sec.uuid, cursor)
    if not list then
        show_info("Ошибка списка:\n" .. tostring(lerr), 12)
        return
    end
    local extras = {}
    if list.cursor and list.cursor ~= "" then
        extras[#extras + 1] = {
            text = "Ещё (следующая страница)…",
            callback = function()
                M.section_flow(s, ctx, sec, list.cursor)
            end,
        }
    end
    show_list("Раздел: " .. (list.name or sec.name or "?"), list.books,
        brief_row,
        function(brief) pick_found_item(s, ctx, brief) end,
        extras, { sorters = BRIEF_SORTERS, sort_key = "section", covers = true })
end

-- ------------------------------------------------------------------
-- Витрины главной (мобильный шлюз, анонимно; Book services API 2026-12-20)
-- ------------------------------------------------------------------

-- Раздел витрины: у SimpleSection/TopSection/FeaturedSection первая
-- страница книг ВШИТА в ответ Showcase (sec.items.page) — показываем её
-- без второго запроса; «Ещё…» добирает операцией Section с курсором
-- раздела (у FeaturedSection / Secion дальше пусто — «Ещё» тогда просто
-- ничего не добавит). У секций без вшитых книг список берём запросом.
function M.showcase_section_flow(s, ctx, sec)
    local briefs = {}
    local embedded = type(sec.items) == "table" and sec.items.page or {}
    for _, item in ipairs(embedded) do
        local brief = ybssr.book_brief(item)
        if brief then briefs[#briefs + 1] = brief end
    end
    local extras = {}
    if type(sec.items) == "table" and sec.items.cursor
        and sec.items.cursor ~= "" then
        extras[#extras + 1] = {
            text = "Ещё…",
            callback = function()
                M.section_more(s, ctx, sec, sec.items.cursor)
            end,
        }
    end
    if #briefs == 0 then
        show_info("Загружаем раздел…")
        local resp = ctx.gql:section(sec.uuid)
        if not resp.ok or #resp.items == 0 then
            show_info("Раздел пуст или недоступен:\n"
                .. tostring(resp.error or "книг нет"), 10)
            return
        end
        if resp.cursor and resp.cursor ~= "" then
            extras[#extras + 1] = {
                text = "Ещё…",
                callback = function()
                    M.section_more(s, ctx, sec, resp.cursor)
                end,
            }
        end
        briefs = resp.items
    end
    show_list("Раздел: " .. tostring(sec.name or "?"), briefs, brief_row,
        function(brief) pick_found_item(s, ctx, brief) end,
        extras, { sorters = BRIEF_SORTERS, sort_key = "showcase", covers = true })
end

-- «Ещё» в разделе витрины (курсор секции — непрозрачная строка).
function M.section_more(s, ctx, sec, cursor)
    show_info("Загружаем ещё…")
    local resp = ctx.gql:section(sec.uuid, cursor)
    if not resp.ok or #resp.items == 0 then
        show_info("Дальше ничего нет.", 8)
        return
    end
    local extras = {}
    if resp.cursor and resp.cursor ~= "" then
        extras[#extras + 1] = {
            text = "Ещё…",
            callback = function() M.section_more(s, ctx, sec, resp.cursor) end,
        }
    end
    show_list("Раздел: " .. tostring(sec.name or "?") .. " (дальше)",
        resp.items, brief_row,
        function(brief) pick_found_item(s, ctx, brief) end,
        extras, { sorters = BRIEF_SORTERS, sort_key = "showcase", covers = true })
end

-- Корневые витрины главной: RootShowcases → Showcase (разделы с вшитыми
-- первыми страницами). Показываю список витрин, если их несколько.
function M.showcases_flow(s, ctx)
    show_info("Загружаем витрины…")
    local roots = ctx.gql:root_showcases()
    if not roots.ok or #roots.items == 0 then
        show_info("Ошибка витрин:\n" .. tostring(roots.error or "пусто"), 12)
        return
    end
    local function open_showcase(sh)
        show_info("Открываем «" .. tostring(sh.name or "?") .. "»…")
        local resp = ctx.gql:showcase(sh.uuid)
        if not resp.ok or #resp.items == 0 then
            show_info("Разделов не получено:\n"
                .. tostring(resp.error or "пусто"), 12)
            return
        end
        show_list("Витрина: " .. tostring(resp.name or sh.name or "?"),
            resp.items,
            function(sec)
                local embedded = type(sec.items) == "table"
                    and #sec.items.page or 0
                local label = sec.name or sec.uuid or "?"
                if embedded > 0 then
                    label = label .. "  ·  книг: " .. embedded
                end
                return label
            end,
            function(sec) M.showcase_section_flow(s, ctx, sec) end,
            nil, nil)
    end
    if #roots.items == 1 then
        open_showcase(roots.items[1])
        return
    end
    show_list("Витрины Яндекс Книг", roots.items,
        function(sh) return sh.name or sh.uuid end,
        function(sh) open_showcase(sh) end,
        nil, nil)
end

-- Похожие книги и продолжение серии (BookRelations мобильного шлюза,
-- анонимно): элементы той же формы {__typename, book}, что и в поиске —
-- брифы строятся общим book_brief. «В серии» идёт первым блоком.
function M.related_flow(s, ctx, name, uuid)
    show_info("Ищем похожие книги…")
    local resp = ctx.gql:book_relations(uuid)
    if not resp.ok then
        show_info("Ошибка похожих:\n" .. tostring(resp.error), 12)
        return
    end
    local entries = {}
    for _, brief in ipairs(resp.in_series) do entries[#entries + 1] = brief end
    for _, brief in ipairs(resp.recommendations) do entries[#entries + 1] = brief end
    if #entries == 0 then
        show_info("Сервер не вернул похожих книг для «"
            .. tostring(name or "?") .. "».", 8)
        return
    end
    show_list("Похожие: " .. tostring(name or "?"), entries, brief_row,
        function(brief) pick_found_item(s, ctx, brief) end,
        nil, { sorters = BRIEF_SORTERS, sort_key = "related", covers = true })
end

-- ------------------------------------------------------------------
-- «Мои авторы»
-- ------------------------------------------------------------------

function M.my_authors_flow(s, ctx)
    show_info("Определяем профиль…")
    local auth = ctx.gql:auth_state()
    if not auth.ok then
        show_info("Ошибка профиля:\n" .. tostring(auth.error)
            .. "\n\nПроверьте cookies (пункт «Проверить доступ»).", 12)
        return
    end
    if not auth.authenticated then
        show_info("Сессия не активна (sessionStatus: "
            .. tostring(auth.session_status) .. ").\nОбновите cookies.txt.", 12)
        return
    end
    show_info("Загружаем «Мои авторы»…")
    local authors, aerr = ctx.cat:my_authors(auth.login)
    if not authors then
        show_info("Ошибка:\n" .. tostring(aerr), 12)
        return
    end
    if #authors.persons == 0 then
        show_info("Список подписок на авторов пуст.", 8)
        return
    end
    show_list("Мои авторы (" .. #authors.persons .. ")",
        authors.persons,
        function(person)
            return (person.hidden and "[скрыт] " or "") .. (person.name or "?")
                .. (person.roles and (" · " .. person.roles) or "")
        end,
        function(person)
            pick_found_item(s, ctx, {
                kind = "Person",
                uuid = person.uuid,
                name = person.name,
            })
        end,
        nil, { sorters = PERSON_SORTERS, sort_key = "persons" })
end

-- ------------------------------------------------------------------
-- Проверка доступа (v2: RootPreload@bff + metadata_secret)
-- ------------------------------------------------------------------

local function check_access(s)
    show_info("Яндекс Книги: проверяем доступ…")
    local client, ctx, cerr = open_all(s)
    if not client then
        show_info("Ошибка:\n" .. tostring(cerr), 12)
        return
    end
    local auth = ctx.gql:auth_state()
    local auth_line
    if auth.ok then
        auth_line = auth.authenticated
            and ("сессия активна (sessionStatus: " .. tostring(auth.session_status)
                .. ", login: " .. tostring(auth.login) .. ")")
            or ("GraphQL отвечает, но сессия НЕ активна ("
                .. tostring(auth.session_status) .. ")")
    else
        auth_line = "RootPreload@bff: " .. tostring(auth.error)
    end
    local ok, msg = client:check_auth()
    if ok then
        show_info("Доступ есть.\n" .. msg .. "\n" .. auth_line, 14)
    else
        show_info("Доступа нет:\n" .. tostring(msg)
            .. "\n" .. auth_line
            .. "\n\nПоложите выгрузку cookies.txt (расширение «Get cookies.txt» "
            .. "для books.yandex.ru) по пути, указанному в настройках модуля.", 14)
    end
end

-- ------------------------------------------------------------------
-- «Мои книги» — библиотека (GetUserLibrary на /graphql-proxy, HAR v2)
-- ------------------------------------------------------------------

-- строка книги библиотеки: название + автор + бейджи состояния
local function lib_row(book)
    local info = {}
    if book.kind and book.kind ~= "TextBook" then
        info[#info + 1] = kind_badge(book)
    end
    if not book.available then info[#info + 1] = "недоступна" end
    if book.finished then
        info[#info + 1] = "прочитана"
    elseif book.percent then
        info[#info + 1] = string.format("прочитано %d%%", book.percent)
    end
    if not book.in_library then info[#info + 1] = "не в библиотеке" end
    return {
        text = book.name or "?",
        subtitle = book.authors,
        info = #info > 0 and table.concat(info, " · ") or nil,
        -- процент чтения — в полосу прогресса карточки (скетч); в виде
        -- списка остаётся текстом в info
        progress = (not book.finished and tonumber(book.percent)) or nil,
    }
end

-- одна страница библиотеки; cursor — смещение-строка ("", "20", "40"…)
function M.library_page(s, ctx, login, state, cursor, page_no)
    show_info("Загружаем список…")
    local resp = ctx.gql:library(login, {
        state = state,            -- ALL | OPENED (как вкладки сайта)
        contentFilter = "TEXTBOOK", -- текстовые: их и скачиваем
        cursor = cursor or "",
        step = 20,
    })
    if not resp.ok then
        show_info("Ошибка библиотеки:\n" .. tostring(resp.error), 12)
        return
    end
    if #resp.items == 0 and page_no > 1 then
        show_info("Список закончился.", 6)
        return
    end
    local title = (state == "OPENED") and "Читаю" or "Мои книги"
    if page_no > 1 then title = title .. " (стр. " .. page_no .. ")" end

    local extras = {}
    if resp.cursor and resp.cursor ~= "" and #resp.items > 0 then
        extras[#extras + 1] = {
            text = "Ещё (стр. " .. (page_no + 1) .. ")…",
            callback = function()
                M.library_page(s, ctx, login, state, resp.cursor, page_no + 1)
            end,
        }
    end
    show_list(title, resp.items, lib_row, function(book)
        if book.kind ~= "TextBook" then
            show_info("«" .. book.name .. "» — не текстовая книга:\n"
                .. "скачивание рассчитано на тексты.", 8)
            return
        end
        -- v2.3: карточка с описанием; недоступные аккаунту книги карточка
        -- пометит и без кнопки скачивания (brief.available главнее SSR)
        M.book_card(s, ctx, book)
    end, extras, { sorters = LIBRARY_SORTERS, sort_key = "library",
                   covers = true })
end

function M.library_flow(s, ctx, state)
    show_info("Определяем профиль…")
    local auth = ctx.gql:auth_state()
    if not auth.ok then
        show_info("Ошибка профиля:\n" .. tostring(auth.error)
            .. "\n\nПроверьте cookies (пункт «Проверить доступ»).", 12)
        return
    end
    if not auth.authenticated then
        show_info("Сессия не активна (sessionStatus: "
            .. tostring(auth.session_status) .. ").\nОбновите cookies.txt.", 12)
        return
    end
    M.library_page(s, ctx, auth.login, state, "", 1)
end

-- ------------------------------------------------------------------
-- Меню
-- ------------------------------------------------------------------

function M.show(o)
    o = o or {}
    local s = settings()
    local menu, container, busy -- объявлены ДО пунктов: замыкания ссылаются на них

    local items = {}
    items[#items + 1] = {
        text = "Закрыть Яндекс Книги",
        callback = function()
            UIM:close(container)
            if o.on_close then o.on_close() end
        end,
    }
    items[#items + 1] = {
        text = "Поиск книг…",
        callback = function()
            online_flow(s, function(ctx) M.search_flow(s, ctx) end)
        end,
    }
    items[#items + 1] = {
        text = "Каталог…",
        callback = function()
            online_flow(s, function(ctx) M.catalog_flow(s, ctx) end)
        end,
    }
    items[#items + 1] = {
        text = "Витрины (главная сайта)…",
        callback = function()
            online_flow(s, function(ctx) M.showcases_flow(s, ctx) end)
        end,
    }
    items[#items + 1] = {
        text = "Мои авторы…",
        callback = function()
            online_flow(s, function(ctx) M.my_authors_flow(s, ctx) end)
        end,
    }
    items[#items + 1] = {
        text = "Мои книги…",
        callback = function()
            online_flow(s, function(ctx) M.library_flow(s, ctx, "ALL") end)
        end,
    }
    items[#items + 1] = {
        text = "Читаю…",
        callback = function()
            online_flow(s, function(ctx) M.library_flow(s, ctx, "OPENED") end)
        end,
    }
    items[#items + 1] = {
        text = "Скачать книгу по ссылке…",
        callback = function() M.download_flow(s) end,
    }

    local last_book = s:readSetting("last_book")
    if last_book then
        items[#items + 1] = {
            text = "Открыть последнюю: "
                .. tostring(s:readSetting("last_title") or last_book),
            callback = function()
                local ok_open, err = pcall(ReaderUI.showReader, ReaderUI, last_book)
                if not ok_open then
                    show_info("Не удалось открыть:\n" .. tostring(err)
                        .. "\n\nФайл: " .. last_book, 10)
                end
            end,
        }
    end

    items[#items + 1] = {
        text = "Проверить доступ и cookies",
        callback = function()
            run_online(function() check_access(s) end)
        end,
    }

    local folder = M.download_folder(s)
    items[#items + 1] = {
        text = "Папка загрузок: " .. folder,
        callback = function()
            local dialog
            dialog = InputDialog:new{
                title = "Папка загрузок",
                input = folder,
                description = "Куда сохранять EPUB (на карте памяти устройства).",
                buttons = { {
                    {
                        text = "Отмена",
                        callback = function() UIM:close(dialog) end,
                    },
                    {
                        text = "Сохранить",
                        callback = function()
                            local value = (dialog:getInputText() or ""):gsub("%s+$", "")
                            UIM:close(dialog)
                            if value ~= "" then
                                s:saveSetting("download_folder", value)
                                s:flush()
                            end
                        end,
                    },
                } },
            }
            UIM:show(dialog)
            dialog:onShowKeyboard()
        end,
    }
    -- ЕДИНОЕ окно импорта cookies (общее для всех сервисов Rus.Library):
    -- файл → шифрованное хранилище → исходник удаляется
    items[#items + 1] = {
        text = "Импорт cookies…",
        callback = function()
            CookieImport.show{ service = "yandex_books" }
        end,
    }
    items[#items + 1] = {
        text = "О модуле",
        callback = function()
            show_info("Яндекс Книги v" .. M.VERSION
                .. "\n\nСеть включается сама при первом сетевом действии."
                .. "\n\nПоиск и «Мои книги» — GraphQL "
                .. "(тексты операций как у сайта, сервер держит белый список).\n"
                .. "Каталог и «Мои авторы» — разбор SSR-страниц "
                .. "(сайт отдаёт данные прямо в HTML).\n"
                .. "«Подробнее о книге» — публичная SSR-страница /books/{uuid}: "
                .. "авторы, серия, жанры, аннотация, статистика; скачивание — "
                .. "кнопкой в карточке.\n"
                .. "Списки: «← Назад» в полосе под шапкой; сортировка "
                .. "(запоминается для каждого списка); вид-карточки "
                .. "с обложками — переключение той же полосой.\n"
                .. "Скачивание: metadata_secret → metadata/v4 → AES-256-CBC "
                .. "→ contents → ZIP.\n\nРаботает через неофициальные "
                .. "интерфейсы сервиса: соблюдайте его условия и подписку "
                .. "аккаунта.", 16)
        end,
    }

    for _, item in ipairs(items) do
        local cb = item.callback
        item.callback = function()
            busy = true -- пункт обрабатывается — меню не закрывать (как в AT)
            cb()
        end
    end

    -- как renderMenu() плагина: Menu внутри CenterContainer с
    -- covers_fullscreen (полный рефреш), show_parent — контейнер
    container = CenterContainer:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    menu = Menu:new{
        title = "Яндекс Книги",
        item_table = items,
        is_enable_shortcut = false,
        is_borderless = true,
        is_popout = false,
        show_parent = container,
    }
    menu.close_callback = function()
        if busy then
            busy = false
            return
        end
        UIM:close(container)
        if o.on_close then o.on_close() end
    end
    table.insert(container, menu)
    pop_transients()
    UIM:show(container)
    return container
end

-- Тест-хуки (smoke_test.lua): сортировки и устойчивая сортировка —
-- локальные сущности модуля, наружу выставлены только для проверки на ПК.
M._test_show_list = show_list
M._test_sorters = { brief = BRIEF_SORTERS, library = LIBRARY_SORTERS,
                    persons = PERSON_SORTERS }
M._test_apply_sort = apply_sort
-- тест-хуки скетча карточек: маппинг строки в card и процент lib_row
M._test_brief_to_card = brief_to_card_item
M._test_lib_row = lib_row

return M
