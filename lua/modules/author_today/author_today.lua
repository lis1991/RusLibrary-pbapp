--[[
main.lua — точка входа KOReader-плагина author_today.koplugin.

Возможности (по образцу AO3Downloader.koplugin):
  - меню «Author.Today» в главном меню KOReader;
  - «Моя библиотека» в два шага: сначала меню вида (без списка книг) —
    полка (все/«Читаю»/«Отложено»/«Прочитанные»/«Отмеченные»), сортировка
    (по последним прочитанным, дате обновления автором, дате добавления,
    названию, автору, циклу — с направлением по возрастанию/убыванию),
    фильтр по завершённости, фильтры по форме и жанру (жанры — каталог
    /v1/work/genres; обе — только при входе по паролю/токену), единый поиск
    по названию/автору/циклу, отметки книг для синхронизации; внизу кнопка
    «Открыть список» — и уже там чистый список книг без меню; тап по книге —
    сводка и действия;
  - библиотека через мобильный API: /v1/account/user-library-diff —
    полный список (без обрезки /user-library на 500 записях) с датами
    чтения/обновления/добавления, циклом, жанрами и формой; при входе
    по кукам Bearer-токен выдаётся по веб-сессии одним запросом
    (author.today/account/bearer-token), протухший токен обновляется
    автоматически (refresh-token / повторная выдача по кукам);
  - синхронизация: отмеченных книг — всегда с подтверждением и показом
    количества книг, «молча» ничего не скачивается (полки используются
    автосинком при старте и жестом «Author.Today: синхронизировать
    библиотеку»); при входе по паролю/токену книга сначала скачивается
    готовой FB2 с сервера (/v1/work/{id}/download?type=fb2), при отказе
    сервера — собирается из глав локально;
  - инкрементальные обновления: качаются только новые и изменённые главы
    (сравнение даты изменения главы и crc32 из кеша), FB2 пересобирается
    из кеша; HTML глав и обложки хранятся во временной папке кеша
    ({data}/cache/author_today) в файлах {chapterId}.rlcache — чтобы
    сканеры книг PocketBook не считали их книгами, метаданные глав —
    meta.json (crc32 + дата изменения), готовый FB2 — в обычной папке
    загрузки;
  - итог синхронизации: какие книги обновлены, ±знаков, ±глав — знаки
    считаются по textLength сайта (как в интерфейсе Author.Today); у
    платных некупленных книг суточная перепроверка закрытых глав НЕ
    пересобирает файл: если ничего не скачалось, книга попадает в
    «без изменений», а не в «обновлено» (раньше такие книги ежедневно
    пересобирались — жалоба 2026-12-25, «Хтонь мохнатый»);
  - изображения готовятся к встраиванию методом AuthorTodayExtractor
    (Ox90, MIT): у CDN запрашивается не-webp формат, скачанный webp
    перекодируется в PNG (порт FB2Image.convert);
  - per-book настройки (режим обновления, обложка, картинки) поверх глобальных;
  - список скачанных книг с действиями: открыть, обновить, настройки, удалить;
  - скачивание книги по URL/ID вне библиотеки (с подробной диагностикой ошибок);
  - плагин не «выбрасывает» пользователя: открытие книги в ридере всегда
    спрашивает «Операция потребует выхода из плагина — выполнить?»;
  - автосинхронизация при старте KOReader при наличии сети;
  - вход по логину+паролю (с 2FA), Bearer-токену (access_token извлекается
    автоматически — можно вставлять значение целиком) или cookie-файлу.

Навигация: все окна плагина — стек меню. На каждом уровне есть пункт
«← Назад», в корневом — «Закрыть Author.Today»; работает и штатная
кнопка закрытия окна (✕) в заголовке.

Расшифровка и сборка FB2 повторяют логику AuthorTodayExtractor by Ox90 (MIT).
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")
local FFIUtil = require("ffi/util")
local T = FFIUtil.template
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Menu = require("ui/widget/menu")
local CenterContainer = require("ui/widget/container/centercontainer")
local Event = require("ui/event")
local Dispatcher = require("dispatcher")
local Trapper = require("ui/trapper")
local Screen = require("device").screen

local Client = require("AuthorTodayClient")
local Storage = require("AuthorTodayStorage")
local FB2 = require("AuthorTodayFB2")
local ATUtils = require("ATUtils")
local ATWebParse = require("ATWebParse")
local ATCovers = require("ATCovers")
local ATImageConv = require("ATImageConv")

local AuthorToday = WidgetContainer:extend{
    name = "author_today",
    is_doc_only = false,
    _menu_stack = nil,      -- стек уровней меню: { { title, build } }
    _menu_container = nil,
    _menu_widget = nil,
    _menu_item_busy = nil,  -- true между выбором пункта и его close_callback
    _lib = nil,             -- состояние браузера библиотеки (фильтр, сортировка)
    _autosync_scheduled = false,
}

-- ------------------------------------------------------------------
-- Общие помощники
-- ------------------------------------------------------------------

-- Короткие обёртки сообщений (вместо повторов UIManager:show(InfoMessage…)).
local function showInfo(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 5 })
end

-- Сообщение об ошибке с единым префиксом плагина.
local function showError(error_text, timeout)
    showInfo(_("Author.Today: ") .. (error_text or "?"), timeout)
end

-- Неинтерактивная строка меню: заголовки секций, сводки, подсказки.
-- ВАЖНО: не называть параметры таких функций «_» — имя _ занято gettext
-- (см. «Ошибка построения меню» в buildSettingsItems).
local function infoItem(text)
    return { text = text, callback = function() end }
end

-- Форвард: масштаб «к зн.» (определение ниже, у строк книги) нужен и
-- карточкам библиотеки — разница объёма сервера и скачанного файла.
local formatCharCount

-- Обрезать длинный текст под ширину строки меню, не рвя UTF-8 (кириллица —
-- 2 байта на символ): срезаем по байтам и откусываем хвостовые байты
-- продолжения, если попали в середину символа.
local function clipText(text, max_bytes)
    if type(text) ~= "string" or #text <= max_bytes then return text end
    local cut = text:sub(1, max_bytes)
    while #cut > 0 and cut:byte(-1) >= 0x80 and cut:byte(-1) < 0xC0 do
        cut = cut:sub(1, -2)
    end
    if #cut > 0 and cut:byte(-1) >= 0x80 then cut = cut:sub(1, -2) end
    return cut .. "…"
end

-- Долгий текст (аннотация, примечания автора, описания цикла/подборки,
-- «О себе» автора, список ошибок синхронизации): окно фиксированной высоты
-- с прокруткой (закрытие — тап, timeout nil → не закрывается само).
-- ВАЖНО: InfoMessage без height на длинном тексте уходит в автоподбор шрифта
-- KOReader'а (кадр выше экрана → уменьшение шрифта по 1 с полной перевёрсткой
-- всего текста на каждый шаг); на части сборок это зависало интерфейс до
-- принудительного закрытия (нажатие «Описание подборки» 2026-12). Окно с
-- height рендерится через ScrollTextWidget — высота стабильна, текст
-- прокручивается свайпом, шрифт не уменьшается.
local function showLongInfo(text, timeout)
    UIManager:show(InfoMessage:new{
        text = text,
        height = Screen:getHeight() * 0.6,
        timeout = timeout,
    })
end

local function showTextInfo(text)
    showLongInfo(text)
end

--[[ Экран-меню ПЕРЕД списком (по требованию пользователя: меню и список —
ДВА отдельных уровня стека; никаких модальных окон поверх списка). Экран
содержит описание/сводку текстовыми блоками с переносом по словам
(пункты { text_block = … }, рендерит koshim/menu.lua), опциональные
пункты opts.items (фильтры, если у сущности они есть) и ПОСЛЕДНИМ пунктом
«Открыть список» — он добавляет в стек чистый список
(opts.list_title, opts.list_build). ]]

local INTRO_PARAGRAPH_MAX = 600 -- длиннее — абзац рвётся по предложениям

local MANY_TEXTS_BATCH = 50 -- глав за запрос many-texts (ToManyIds — сервер режет длинные списки)

local function splitIntroParagraphs(text)
    local paragraphs = {}
    -- абзацы: по пустой строке; одиночные \n внутри сохраняются
    -- (DrawTextRect переносит и по ним, и по ширине экрана)
    for raw in ((text or "") .. "\n\n"):gmatch("(.-)\n\n") do
        local para = ATUtils.trim(raw)
        if para ~= "" then
            if #para <= INTRO_PARAGRAPH_MAX then
                paragraphs[#paragraphs + 1] = para
            else
                -- редкая «простыня» без пустых строк: рвём по предложениям
                local buf = ""
                for sentence in para:gmatch("[^.]+%.?%s*") do
                    buf = buf .. sentence
                    if #buf >= INTRO_PARAGRAPH_MAX then
                        buf = ATUtils.trim(buf)
                        if buf ~= "" then paragraphs[#paragraphs + 1] = buf end
                        buf = ""
                    end
                end
                buf = ATUtils.trim(buf)
                if buf ~= "" then paragraphs[#paragraphs + 1] = buf end
            end
        end
    end
    return paragraphs
end

function AuthorToday:openListWithIntro(opts)
    self:openSubmenu(opts.title, function()
        local items = {}
        for _, para in ipairs(splitIntroParagraphs(opts.text)) do
            items[#items + 1] = { text_block = para }
        end
        for _, item in ipairs(opts.items or {}) do
            items[#items + 1] = item
        end
        items[#items + 1] = {
            text = _("Открыть список"),
            callback = function()
                -- list_opts — проводка уровня-списка (тулбар: сортировка
                -- подборок и т.п.); без неё — просто выход/вид по умолчанию
                self:openSubmenu(opts.list_title, opts.list_build, opts.list_opts)
            end,
        }
        return items
    end)
end

-- Распознаёт id книги из произвольной вставки: адрес страницы
-- (…/work/12345, …/reader/12345) или просто число.
local function parseWorkId(value)
    value = ATUtils.trim(value or "")
    if value == "" then return nil end
    return value:match("/work/(%d+)") or value:match("/reader/(%d+)")
        or value:match("^work/(%d+)") or value:match("^reader/(%d+)")
        or value:match("^%[?(%d+)%]?$")
end

-- Подписи полок Author.Today (inLibraryState / вкладки библиотеки сайта).
-- «Saved» на сайте называется «Сохранённые», в плагине — «Отложено» (как её
-- называет пользователь); «Отмеченные» — локальная полка из отметок
-- «синхронизировать отмеченные» (selected_works), на сервере её нет.
local SHELF_LABELS = {
    all = _("Все книги"),
    Reading = _("«Читаю»"),
    Saved = _("«Отложено»"),
    Finished = _("«Прочитанные»"),
    Marked = _("«Отмеченные»"),
}

local function shelfShortLabel(state)
    if state == "Reading" then return _("читаю")
    elseif state == "Saved" then return _("отложено")
    elseif state == "Finished" then return _("прочитано")
    elseif state == "Marked" then return _("отмечено") end
    return nil
end

-- Форма произведения (workForm мобильного API, см. WorkForm Author.Today).
local WORK_FORM_LABELS = {
    Novel = _("Роман"),
    Story = _("Рассказ"),
    StoryBook = _("Сборник"),
    Poetry = _("Стихи"),
    Translation = _("Перевод"),
    Tale = _("Повесть"),
    Any = _("Любая форма"),
}

local function workFormLabel(value)
    return value and WORK_FORM_LABELS[value] or value
end

local SORT_LABELS = {
    last_read = _("по последним прочитанным"),
    updated = _("по дате обновления автором"),
    added = _("по дате добавления в библиотеку"),
    title = _("по названию"),
    author = _("по автору"),
    series = _("по циклу"),
}

local SORT_KEYS = { "last_read", "updated", "added", "title", "author", "series" }

-- Список вариантов сортировки для меню библиотеки (и тестов).
local function sortEntries()
    local entries = {}
    for _, key in ipairs(SORT_KEYS) do
        entries[#entries + 1] = { value = key, label = SORT_LABELS[key] }
    end
    return entries
end

local STATUS_LABELS = {
    finished = _("Завершённые"),
    ongoing = _("Онгоинг"),
}

-- «2025-03-01T12:34:56» → «01.03.2025»; nil, если распознать не удалось.
local function formatIsoDate(value)
    local date = value and tostring(value):match("^(%d%d%d%d%-%d%d%-%d%d)") or nil
    if not date then return nil end
    local year, month, day = date:match("^(%d%d%d%d)-(%d%d)-(%d%d)$")
    return day .. "." .. month .. "." .. year
end

-- Компактная дата карточки (нижняя строка по скетчу): «01.03.25»; nil,
-- если распознать не удалось.
local function shortDate(value)
    local full = formatIsoDate(value)
    if not full then return nil end
    return full:sub(1, 6) .. full:sub(9, 10)
end

-- Карта id жанра → название из кеша каталога /v1/work/genres (Storage
-- genres_cache; загружается по кнопке в подменю «Жанр»).
local function genreTitlesById()
    local cache = Storage:read("genres_cache")
    local map = {}
    if cache and type(cache.items) == "table" then
        for _, genre in ipairs(cache.items) do
            map[tonumber(genre.id) or genre.id] = tostring(genre.title)
        end
    end
    return map
end

-- Жанры книги из мобильного API: идентификаторы genreId/firstSubGenreId/
-- secondSubGenreId приходят прямо в списке библиотеки (WorkMetaInfo) —
-- сопоставление с каталогом жанров не требует запросов по каждой книге.
local function workGenreIds(source)
    local ids = {}
    for _, key in ipairs({ "genreId", "firstSubGenreId", "secondSubGenreId" }) do
        local gid = tonumber(source[key])
        if gid then ids[#ids + 1] = gid end
    end
    return ids
end

-- Обогащает работу библиотеки данными манифеста (для скачанных книг плагин
-- знает форму/жанры/цикл/завершённость — они приходят с /work/{id}/details
-- при скачивании и нужны фильтрам даже в cookie-режиме). Возвращает копию,
-- кеш библиотеки не меняет.
local function enrichWork(work)
    local view = {}
    for key, value in pairs(work) do view[key] = value end
    local manifest = Storage:getWork(tostring(work.id))
    if manifest then
        view.seriesTitle = view.seriesTitle or manifest.series_title
        view.seriesOrder = view.seriesOrder or (manifest.series_order and manifest.series_order + 1)
        view.workForm = view.workForm or manifest.work_form
        if view.isFinished == nil and manifest.is_finished ~= nil then
            view.isFinished = manifest.is_finished
        end
        view.lastUpdateTime = view.lastUpdateTime or manifest.last_update_time
        if manifest.is_paid ~= nil then view.is_paid = manifest.is_paid end
        if manifest.price ~= nil then view.price = manifest.price end
        if manifest.tags and #manifest.tags > 0 then
            view.tags = manifest.tags
        end
    end
    -- жанры: из записи библиотеки; для скачанных книг — из манифеста
    local genre_ids = workGenreIds(work)
    if #genre_ids == 0 and manifest and type(manifest.genre_ids) == "table" then
        for _, gid in ipairs(manifest.genre_ids) do
            local num = tonumber(gid)
            if num then genre_ids[#genre_ids + 1] = num end
        end
    end
    view.genre_ids = genre_ids
    if #genre_ids > 0 then
        local by_id = genreTitlesById()
        local titles = {}
        for _, gid in ipairs(genre_ids) do
            if by_id[gid] then titles[#titles + 1] = by_id[gid] end
        end
        view.genre_titles = titles
    end
    return view
end

-- Полки, разрешённые для синхронизации (настройки пользователя).
-- У установок, сделанных до появления полки «Отмеченные», её флага в
-- настройках нет — считаем включённой (пользователь отмечает книги явно,
-- поэтому синхронизировать их по умолчанию безопасно и удобно).
local function allowedShelves()
    local shelves = Storage:read("shelves") or {}
    if shelves.Marked == nil then shelves.Marked = true end
    return shelves
end

-- Отметки «синхронизировать отмеченные»: { [workId] = true } (значение по
-- умолчанию — пустая таблица, см. Storage.defaults).
local function selectedWorks()
    return Storage:read("selected_works") or {}
end

-- Подпись книги в списках: «Автор — Название» (без автора, если пусто).
local function authorTitleLabel(author, title, fallback)
    return (author and author ~= "" and (author .. " — ") or "") .. (title or fallback or "")
end

-- Выполняет callback сразу при наличии сети, иначе — откладывает до
-- подключения (KOReader сам предложит включить Wi-Fi).
local function connectedOrWait(callback)
    local NetworkMgr = require("ui/network/manager")
    if not NetworkMgr:isConnected() then
        NetworkMgr:runWhenConnected(callback)
        return false
    end
    callback()
    return true
end

-- Сетевая операция в Trapper-обёртке: общая оболочка для всех действий,
-- ходящих в сеть (при отсутствии сети — откладывается до подключения).
local function networkJob(callback)
    connectedOrWait(function()
        Trapper:wrap(callback)
    end)
end

-- Однострочный диалог ввода (общий для настроек)
local function showInputDialog(title, value, hint, text_type, on_ok)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = value or "",
        input_hint = hint,
        text_type = text_type,
        buttons = {
            {
                {
                    text = _("Отмена"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Сохранить"),
                    is_enter_key = true,
                    callback = function()
                        local text = dialog:getInputText()
                        UIManager:close(dialog)
                        on_ok(text)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- ------------------------------------------------------------------
-- Регистрация плагина
-- ------------------------------------------------------------------

function AuthorToday:init()
    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    -- автосинхронизация при старте KOReader; проверяем файловый менеджер
    -- в колбэке: к этому моменту FileManager полностью инициализирован
    if not self._autosync_scheduled then
        self._autosync_scheduled = true
        UIManager:scheduleIn(15, function()
            self._autosync_scheduled = false
            if self.ui and self.ui.file_chooser then
                self:tryAutoSync()
            end
        end)
    end
end

-- Регистрация пункта меню: вызывается KOReader у всех модулей,
-- зарегистрированных через registerToMainMenu (см. kindlemodshelf.me/koreaderplugindev).
-- Без условий по контексту — пункт доступен и в файловом менеджере, и при открытой книге.
function AuthorToday:addToMainMenu(menu_items)
    menu_items.author_today = {
        text = _("Author.Today"),
        sorting_hint = "more_tools",
        callback = function()
            self:showMainMenu()
        end,
    }
end

function AuthorToday:onDispatcherRegisterActions()
    Dispatcher:registerAction("author_today_open_menu", {
        category = "none",
        event = "OpenAuthorTodayMenu",
        title = _("Author.Today: открыть меню"),
        general = true,
    })
    Dispatcher:registerAction("author_today_sync", {
        category = "none",
        event = "AuthorTodaySync",
        title = _("Author.Today: синхронизировать библиотеку"),
        general = true,
    })
end

function AuthorToday:onOpenAuthorTodayMenu()
    self:showMainMenu()
end

function AuthorToday:onAuthorTodaySync()
    self:syncLibrary()
end

-- ------------------------------------------------------------------
-- Движок меню: стек с навигацией «назад»
-- ------------------------------------------------------------------

--[[
Каждый уровень меню — запись { title, build } в self._menu_stack, где build —
функция, возвращающая таблицу пунктов. Такой подход даёт:
  - пункт «← Назад» на каждом уровне (в корне — «Закрыть Author.Today»);
  - автоматическое обновление списка после изменения настроек/отметок —
    достаточно self:refreshMenu(), пункты пересобираются функцией build;
  - защиту от «пустого окна»: построение пунктов обёрнуто в pcall, при
    ошибке вместо пустого списка показывается текст ошибки.

Полноэкранный виджет (каноничный паттерн KOReader, как в readerbookmark.lua):
  - CenterContainer на весь экран с covers_fullscreen = true — перерисовка
    выполняется полным рефрешем и на e-ink не остаётся «призраков» книги;
  - Menu без width/height — по умолчанию занимает весь экран;
  - список пунктов передаётся строго в item_table (поля items у Menu нет).

ВАЖНО про close_callback: Menu:onMenuSelect вызывает close_callback ПОСЛЕ
выбора любого пункта без sub_item_table (меню при этом остаётся на экране).
Без обёртки колбэков это закрывало бы плагин целиком при каждом действии,
уходящем в Trapper/диалоги (синхронизация, вход, поиск) — «выкидывает из
плагина». Поэтому каждый колбэк помечает _menu_item_busy, а close_callback
разбирает стек только при настоящем закрытии окна (кнопка ✕, свайп, тап
мимо меню) или когда колбэк сам уже перерисовал меню.
]]
function AuthorToday:renderMenu()
    self:closeMenuWidget()
    if not self._menu_stack or #self._menu_stack == 0 then return end
    local entry = self._menu_stack[#self._menu_stack]

    local items = {}
    -- «На главную» убрана абсолютно везде (претензия 2026-12-20): тулбарный
    -- «← Выход» поднимает на уровень выше, в корне закрывает модуль —
    -- отдельной строки-дубликата больше не нужно.

    local ok, built = pcall(entry.build, self)
    if not ok or type(built) ~= "table" then
        built = {
            infoItem(T(_("Ошибка построения меню: %1"),
                ok and "неверный формат пунктов" or tostring(built))),
        }
    end
    for _, item in ipairs(built) do
        -- обёртка колбэка: пункт обрабатывается — меню не закрывать
        if type(item.callback) == "function" then
            local callback = item.callback
            item.callback = function()
                self._menu_item_busy = true
                callback()
            end
        end
        items[#items + 1] = item
    end

    local menu_container = CenterContainer:new{
        dimen = Screen:getSize(),
        covers_fullscreen = true,
    }
    local menu = Menu:new{
        title = entry.title,
        item_table = items,
        is_enable_shortcut = false,
        is_borderless = true,
        is_popout = false,
        show_parent = menu_container,
        -- тулбар под шапкой: «← Выход» — на уровень вверх либо закрытие
        -- модуля в корне (кнопка есть в КАЖДОМ меню — тулбар koshim);
        -- «Сортировка» — только где список сортируется (entry.sort);
        -- переключатель вида — только у списков с картинками (entry.toggle);
        -- пул обложек карточек — общий на уровень стека (card_page_pool)
        back = {
            text = _("← Выход"),
            callback = #self._menu_stack > 1
                and function() self:popMenu() end
                or function() self:closeMenu() end,
        },
        sort = entry.sort,
        toggle = entry.toggle,
        card_page_pool = entry.card_page_pool,
        card_page_fetch = entry.card_page_fetch,
    }
    -- close_callback вызывается Menu: (а) после выбора пункта — см. выше;
    -- (б) при настоящем закрытии окна. Разбираем стек только в случае (б).
    menu.close_callback = function()
        local item_busy = self._menu_item_busy
        self._menu_item_busy = nil
        if self._menu_container ~= menu_container or item_busy then return end
        self._menu_container = nil
        self._menu_widget = nil
        self._menu_stack = nil
        UIManager:close(menu_container)
    end
    table.insert(menu_container, menu)
    self._menu_container = menu_container
    self._menu_widget = menu
    UIManager:show(menu_container)
end

function AuthorToday:closeMenuWidget()
    if self._menu_container then
        UIManager:close(self._menu_container)
        self._menu_container = nil
        self._menu_widget = nil
    end
end

-- Корневое меню плагина: очищает стек и рисует новый уровень.
function AuthorToday:showMenu(title, build, opts)
    self._menu_stack = { { title = title, build = build,
        toggle = opts and opts.toggle,
        sort = opts and opts.sort,
        card_page_pool = opts and opts.card_page_pool,
        card_page_fetch = opts and opts.card_page_fetch } }
    self:renderMenu()
end

-- Подменю: добавляет уровень поверх текущего (тулбарный «← Выход» поднимает
-- на уровень выше). card_page_pool — пул обложек карточек: один на уровень
-- стека, переживает refreshMenu (виджет пересоздаётся, пул остаётся) и
-- умирает с уровнем.
function AuthorToday:openSubmenu(title, build, opts)
    opts = opts or {}
    if opts.card_page_fetch and opts.card_page_pool == nil then
        opts.card_page_pool = {}
    end
    if not self._menu_stack or #self._menu_stack == 0 then
        return self:showMenu(title, build, opts)
    end
    self._menu_stack[#self._menu_stack + 1] = { title = title, build = build,
        toggle = opts.toggle,
        sort = opts.sort,
        card_page_pool = opts.card_page_pool,
        card_page_fetch = opts.card_page_fetch }
    self:renderMenu()
end

-- Вернуться на уровень выше.
function AuthorToday:popMenu()
    if not self._menu_stack or #self._menu_stack == 0 then
        self:closeMenu()
        return
    end
    table.remove(self._menu_stack)
    if #self._menu_stack == 0 then
        self:closeMenu()
        return
    end
    self:renderMenu()
end

-- Перерисовать текущий уровень (после изменения настроек/отметок/списков).
-- Безопасно вызывать из диалогов: если меню закрыто, ничего не рисует.
function AuthorToday:refreshMenu()
    if self._menu_stack and #self._menu_stack > 0 then
        self:renderMenu()
    end
end

-- Закрыть все окна плагина.
function AuthorToday:closeMenu()
    self:closeMenuWidget()
    self._menu_stack = nil
end

-- ------------------------------------------------------------------
-- Главное меню
-- ------------------------------------------------------------------

function AuthorToday:countSelectedWorks()
    local count = 0
    for _ in pairs(selectedWorks()) do count = count + 1 end
    return count
end

-- Список отмеченных книг: обогащаем данными из кеша библиотеки и манифеста,
-- чтобы в прогрессе синхронизации показывались названия, а не только id.
function AuthorToday:getSelectedWorksList()
    local by_id = {}
    local cache = Storage:read("library_cache")
    if cache and type(cache.works) == "table" then
        for _, work in ipairs(cache.works) do
            by_id[tostring(work.id)] = work
        end
    end
    local list = {}
    for work_id in pairs(selectedWorks()) do
        local work = by_id[work_id] or Storage:getWork(work_id) or {}
        list[#list + 1] = {
            id = work_id,
            title = work.title,
            authorFIO = work.authorFIO or work.author,
            inLibraryState = work.inLibraryState,
        }
    end
    return list
end

function AuthorToday:buildMainMenuItems()
    local items = {}
    local cache = Storage:read("library_cache")
    local lib_count = (cache and type(cache.works) == "table") and #cache.works or 0
    local downloaded_count = #Storage:listWorks()
    local selected_count = self:countSelectedWorks()

    items[#items + 1] = {
        text = T(_("Моя библиотека (%1)"), lib_count),
        callback = function()
            self:openLibraryBrowser()
        end,
    }
    items[#items + 1] = {
        text = T(_("Скачанные книги (%1)"), downloaded_count),
        callback = function()
            self:showDownloadedBooks()
        end,
    }
    items[#items + 1] = {
        text = _("Поиск"),
        callback = function()
            self:openSiteSearchTabs()
        end,
    }
    items[#items + 1] = {
        text = _("Витрина сайта"),
        callback = function()
            self:openShowcase()
        end,
    }
    local unread_notifications = self:notificationUnreadCount()
    items[#items + 1] = {
        text = unread_notifications > 0
            and T(_("Уведомления сайта (%1)"), unread_notifications)
            or _("Уведомления сайта"),
        callback = function()
            self:showNotifications()
        end,
    }
    items[#items + 1] = {
        text = _("Подборки (мои и подписки)"),
        callback = function()
            self:openCollectionsMenu()
        end,
    }
    items[#items + 1] = {
        text = _("Люди, на которых я подписан"),
        callback = function()
            self:openSubscriptionsMenu()
        end,
    }
    items[#items + 1] = {
        text = T(_("Синхронизировать отмеченные (%1)"), selected_count),
        callback = function()
            self:syncMarked()
        end,
    }
    items[#items + 1] = {
        text = _("Скачать книгу по URL/ID"),
        callback = function()
            self:downloadByInputDialog()
        end,
    }
    items[#items + 1] = {
        text = _("Настройки"),
        callback = function()
            self:openSubmenu(_("Настройки Author.Today"), self.buildSettingsItems)
        end,
    }
    return items
end

-- ------------------------------------------------------------------
-- Уведомления сайта (колокольчик author.today)
-- ------------------------------------------------------------------

--[[
Официальный API v1 (документация api.author.today/help):
  GET  /v1/notification/check        → счётчики непрочитанного;
  GET  /v1/notification/get?take=…   → лента уведомлений;
  POST /v1/notification/mark-all-as-read.
Кеш в настройках ("notification_cache"): счётчики + последние 50 уведомлений.
Обновление: пункт «Обновить уведомления» в экране уведомлений и тихое
автообновление после каждой успешной синхронизации книг. Реальная схема
элемента проверена живым аккаунтом (патч 0031, ключи camelCase, типы
NewWork/NewPost/CollectionUpdate/NewCommentReply/SystemNotification) — разбор
см. AuthorTodayClient.notificationFromItem.
]]

-- Суммарный непрочитанный счётчик из кеша (без сети): уведомления колокольчика
-- + комментарии + личные сообщения. Нет кеша — 0 (пункт меню без счётчика).
function AuthorToday:notificationUnreadCount()
    local cache = Storage:read("notification_cache")
    local counters = cache and cache.counters
    if not counters then return 0 end
    return (tonumber(counters.notifications) or 0)
        + (tonumber(counters.comments) or 0)
        + (tonumber(counters.pm) or 0)
end

function AuthorToday:showNotifications()
    self:openSubmenu(_("Уведомления сайта"), self.buildNotificationsItems)
end

--[[
Загрузить счётчики и ленту в кеш (2 GET). Вызывать при активной сети внутри
networkJob/Trapper: этот метод сам сеть НЕ открывает (чтобы не вкладывать
networkJob в networkJob при автообновлении после синка). silent — ошибки не
показываются (автообновление), иначе showError. Возвращает true при успехе.
]]
function AuthorToday:fetchNotifications(silent)
    local counters = Client:getNotificationCounters()
    local feed = Client:getNotifications(50)
    if not counters and not feed.ok then
        if not silent then
            showError(feed.error or "Не удалось получить уведомления", 6)
        end
        return false
    end
    local cache = Storage:read("notification_cache") or {}
    if counters then
        cache.counters = counters
        cache.fetched_at = os.time()
    end
    if feed.ok then
        cache.items = feed.items
        cache.fetched_at = os.time()
    end
    Storage:write("notification_cache", cache)
    Storage:flush()
    return true
end

-- Отметить все уведомления прочитанными (колокольчик) и освежить кеш.
function AuthorToday:markNotificationsRead()
    networkJob(function()
        local result = Client:markAllNotificationsRead()
        Trapper:reset()
        if not result.ok then
            showError(result.error, 6)
            return
        end
        -- перечитываем счётчики с сервера (ЛС и комментарии не входят в
        -- «отметить всё» — их сервер сам оставил как есть)
        pcall(self.fetchNotifications, self, true)
        local cache = Storage:read("notification_cache")
        if cache then
            for _, n in ipairs(cache.items or {}) do n.read = true end
            Storage:write("notification_cache", cache)
            Storage:flush()
        end
        self:refreshMenu()
        showInfo(_("Уведомления отмечены прочитанными."), 4)
    end)
end

-- Книга из кеша библиотеки по id (для перехода из уведомления в меню книги).
function AuthorToday:libraryWorkById(work_id)
    local cache = Storage:read("library_cache")
    if cache and type(cache.works) == "table" then
        for _, work in ipairs(cache.works) do
            if tonumber(work.id) == tonumber(work_id) then return work end
        end
    end
    return nil
end

--[[
«Окно чтения» уведомления-поста: страница /post/{id} → заголовок + текст
абзацами (Client:fetchPostText, ATWebParse.parsePostPage) — то же окно
с прокруткой, что у описаний (showLongInfo). Если страница не скачалась
(сеть/защита) — показываем то, что пришло в ленте (previewText), иначе
сообщение об ошибке.
]]
function AuthorToday:openNotificationPost(n)
    networkJob(function()
        local post = Client:fetchPostText(n.post_id)
        Trapper:reset()
        if post.ok then
            local lines = { (post.title and post.title ~= "") and post.title
                or (n.text or "") }
            if #post.paragraphs > 0 then
                lines[#lines + 1] = ""
                for _, para in ipairs(post.paragraphs) do
                    lines[#lines + 1] = para
                    lines[#lines + 1] = ""
                end
            end
            showLongInfo(table.concat(lines, "\n"))
        elseif n.preview and n.preview ~= "" then
            showLongInfo((n.text or "") .. "\n\n" .. n.preview)
        else
            showError(post.error, 6)
        end
    end)
end

-- Переход из уведомления: произведение → единое меню книги (данные — из
-- payload ленты, кеша библиотеки или просто id); пост → окно чтения текста
-- поста; подборка → существующее окно подборки; остальное → полный текст.
function AuthorToday:showNotificationDetails(n)
    if n.work_id then
        local work = (type(n.work) == "table" and n.work.id and n.work)
            or self:libraryWorkById(n.work_id)
            or { id = n.work_id, title = clipText(n.text, 60) }
        local title = work.title
            and T(_("Уведомление: %1"), clipText(work.title, 50))
            or T(_("Уведомление: книга %1"), tostring(n.work_id))
        self:openSubmenu(title, function()
            return self:buildLibraryWorkItems(work)
        end)
        return
    end
    if n.post_id then
        self:openNotificationPost(n)
        return
    end
    if n.collection_id then
        self:openCollectionWindow(n.collection_id)
        return
    end
    local lines = {}
    if n.epoch then
        lines[#lines + 1] = os.date("%d.%m.%Y %H:%M", n.epoch)
    end
    lines[#lines + 1] = n.text or ""
    showLongInfo(table.concat(lines, "\n"))
end

function AuthorToday:buildNotificationsItems()
    local items = {}
    local cache = Storage:read("notification_cache")
    local counters = cache and cache.counters
    if counters then
        local fetched = cache.fetched_at and os.date(" (обновлено %d.%m %H:%M)", cache.fetched_at) or ""
        items[#items + 1] = infoItem(T(_("Непрочитанные: уведомления %1, комментарии %2, личные сообщения %3%4"),
            counters.notifications or 0, counters.comments or 0,
            counters.pm or 0, fetched))
    end
    local list = (cache and cache.items) or {}
    if #list == 0 then
        items[#items + 1] = infoItem(
            _("Список пуст — выберите «Обновить уведомления» (нужна сеть)."))
    end
    for _, n in ipairs(list) do
        local dot = n.read and "" or "● "
        local when = n.epoch and os.date("%d.%m %H:%M", n.epoch)
            or clipText(n.time or "", 20)
        items[#items + 1] = {
            text = dot .. when .. " — " .. clipText(n.text, 120),
            callback = function()
                self:showNotificationDetails(n)
            end,
        }
    end
    items[#items + 1] = {
        text = _("Обновить уведомления"),
        callback = function()
            networkJob(function()
                self:fetchNotifications(false)
                self:refreshMenu()
            end)
        end,
    }
    items[#items + 1] = {
        text = _("Отметить всё прочитанным"),
        callback = function()
            self:markNotificationsRead()
        end,
    }
    return items
end

function AuthorToday:showMainMenu()
    local user_name = Storage:read("user_name")
    local title = user_name and T(_("Author.Today — %1"), user_name) or _("Author.Today")
    self:showMenu(title, self.buildMainMenuItems)
end

-- ------------------------------------------------------------------
-- Синхронизация: подготовка и общая механика
-- ------------------------------------------------------------------

--[[
Подготовка синхронизации: проверка входа и (по умолчанию) веб-сессии.
Вызывать внутри Trapper:wrap. При ошибке показывает сообщение, сбрасывает
Trapper и возвращает false.
]]
function AuthorToday:prepareSync(need_session)
    if need_session == nil then need_session = true end
    Trapper:info(_("Author.Today: проверка входа…"))
    local auth = Client:ensureAuth()
    if not auth.ok then
        Trapper:reset()
        showError(auth.error)
        return false
    end
    if not need_session then return true end
    Trapper:info(_("Author.Today: открытие веб-сессии…"))
    local session = Client:ensureWebSession()
    if not session.ok then
        Trapper:reset()
        showError(session.error)
        return false
    end
    return true
end

--[[
Загружает библиотеку аккаунта и кладёт её в кеш настроек: браузер библиотеки
открывается мгновенно и офлайн. Вызывать внутри Trapper:wrap.

Основной путь — мобильный API /v1/account/user-library-diff: полный список
при первом обновлении, дальше только изменения (все 1149+ книг без обрезки
/user-library на 500 записях, с датами чтения/обновления/добавления, циклом,
жанрами и формой — данные для сортировок и фильтров). Токен для API есть при
входе по паролю/токену; в cookie-режиме он выдаётся по кукам одним запросом
(author.today/account/bearer-token). Если и там не вышло (сессия истекла) —
fallback на страницы сайта, но в них нет дат и циклов, о чём сообщаем.
Возвращает { ok, works?, error? }.
]]
function AuthorToday:fetchLibrary()
    Trapper:info(_("Author.Today: загрузка библиотеки…"))
    local diff = Client:getLibraryDiff(Storage:read("library_api_sync"))
    local works
    if diff.ok then
        local cache = Storage:read("library_cache") or { works = {} }
        works = ATUtils.mergeLibraryDiff(cache.works, diff.works, diff.deleted_ids)
        -- отметка времени для следующего инкрементального запроса (UTC ISO)
        Storage:write("library_api_sync", os.date("!%Y-%m-%dT%H:%M:%SZ", os.time()))
        Trapper:info(T(_("Author.Today: библиотека через API (%1 книг)"), #works))
    elseif Storage:read("web_mode") then
        local web = Client:getUserLibraryFromWeb()
        if not web.ok then
            return { ok = false, error = diff.error or web.error }
        end
        works = web.works
        Trapper:info(_("Author.Today: библиотека со страниц сайта — без дат и циклов; проверьте куки, чтобы включить API"))
    else
        return { ok = false, error = diff.error }
    end
    Storage:write("library_cache", { works = works, cached_at = os.time() })
    if self._lib then self._lib.works = works end
    return { ok = true, works = works }
end

-- Синхронизирует список книг (таблицы с полями id, title, …).
-- Вызывать внутри Trapper:wrap. Возвращает статистику и список ошибок.
function AuthorToday:syncWorksList(works)
    local stats = { updated = 0, fresh = 0, unchanged = 0, failed = 0, locked = 0 }
    local failed_titles = {}
    local total = #works
    for index, lib_work in ipairs(works) do
        Trapper:info(T(_("Author.Today: книга %1/%2 — %3"),
            index, total, lib_work.title or tostring(lib_work.id)))
        local ok, err = self:syncOneWork(lib_work, stats)
        if not ok then
            stats.failed = stats.failed + 1
            failed_titles[#failed_titles + 1] =
                (lib_work.title or tostring(lib_work.id)) .. ": " .. (err or "?")
        end
    end
    -- манифест писался без flush (см. Storage:saveWork): сбрасываем файл один раз
    Storage:flush()
    return stats, failed_titles
end

function AuthorToday:buildSyncSummary(stats, failed_titles)
    local summary
    if stats.failed == 0 and stats.updated == 0 and stats.fresh == 0 then
        summary = T(_("Author.Today: все книги (%1) актуальны."), stats.unchanged)
    else
        local lines = {}
        if stats.fresh > 0 then lines[#lines + 1] = T(_("скачано книг: %1"), stats.fresh) end
        if stats.updated > 0 then lines[#lines + 1] = T(_("обновлено книг: %1"), stats.updated) end
        if stats.unchanged > 0 then lines[#lines + 1] = T(_("без изменений: %1"), stats.unchanged) end
        if stats.failed > 0 then lines[#lines + 1] = T(_("ошибок: %1"), stats.failed) end
        if stats.locked and stats.locked > 0 then
            lines[#lines + 1] = T(_("закрытых глав пропущено: %1 (ознакомительный фрагмент)"), stats.locked)
        end
        summary = _("Author.Today синхронизация завершена: ") .. table.concat(lines, ", ")
        -- Что именно изменилось: какие книги обновлены, ±знаков, ±глав
        -- (запрос 2026-12-25). Числа — по textLength сайта (как в
        -- интерфейсе Author.Today); для книг, у которых точных данных нет
        -- (старый кеш без meta.json / старый серверный манифест), честно
        -- пишем «неизвестно».
        local updates = stats.book_updates or {}
        if #updates > 0 then
            local MAX_LINES = 40
            local detail = {}
            for i, u in ipairs(updates) do
                if i > MAX_LINES then break end
                detail[#detail + 1] = self:formatBookUpdateLine(u)
            end
            if #updates > MAX_LINES then
                detail[#detail + 1] = T(_("…и ещё %1 книг"), #updates - MAX_LINES)
            end
            summary = summary .. "\n\n" .. table.concat(detail, "\n")
        end
        if failed_titles and #failed_titles > 0 then
            summary = summary .. "\n\n" .. table.concat(failed_titles, "\n")
        end
    end
    return summary
end

function AuthorToday:showSyncSummary(stats, failed_titles)
    Trapper:reset()
    local summary = self:buildSyncSummary(stats, failed_titles)
    -- Короткий итог — всплывающее окно с таймаутом; список ошибок с названиями
    -- — то же скроллируемое окно, что и описания (см. showLongInfo): без
    -- таймаута (успеть прочитать) и без автоподбора шрифта на длинном тексте.
    if (failed_titles and #failed_titles >= 3) or #summary > 400 then
        showLongInfo(summary)
    else
        showInfo(summary, (stats.failed or 0) > 0 and 10 or 5)
    end
end

-- ------------------------------------------------------------------
-- Синхронизация полок (автосинк и жест «синхронизировать библиотеку»)
-- ------------------------------------------------------------------

-- Единый запуск синхронизации списка книг: проверка входа → скачивание →
-- итоговое сообщение. mark_last_sync — обновлять дату синхронизации библиотеки
-- (для одиночных книг не обновляется).
function AuthorToday:runSyncJob(works, mark_last_sync)
    networkJob(function()
        if not self:prepareSync() then return end
        local stats, failed = self:syncWorksList(works)
        if mark_last_sync then
            Storage:write("library_last_sync", os.time())
        end
        -- уведомления сайта: тихо обновляем кеш, пока сеть активна — счётчик
        -- в главном меню будет свежим; ошибки не мешают итогу синхронизации
        pcall(self.fetchNotifications, self, true)
        self:refreshMenu()
        self:showSyncSummary(stats, failed)
    end)
end

-- Подтверждение запуска синхронизации: число книг видно до старта.
-- Используется и для отмеченных книг, и для полок (жест/автосинк).
function AuthorToday:confirmSyncJob(text, works, mark_last_sync)
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Синхронизировать"),
        cancel_text = _("Отмена"),
        ok_callback = function()
            self:runSyncJob(works, mark_last_sync)
        end,
    })
end

-- Книги на полках, разрешённых к синхронизации (настройки полок).
function AuthorToday:filterWorksByShelves(works)
    local shelves = allowedShelves()
    local marks = selectedWorks()
    local selected = {}
    for _, work in ipairs(works) do
        -- «Отмеченные» — локальная полка: книга попадает в синхронизацию,
        -- если стоит на одной из включённых полок сайта ИЛИ отмечена
        -- «синхронизировать отмеченные» (полка «Отмеченные» включена по
        -- умолчанию)
        if shelves[work.inLibraryState or "None"] or (shelves.Marked and marks[tostring(work.id)]) then
            selected[#selected + 1] = work
        end
    end
    return selected
end

--[[
Общая подготовка синхронизации полок: вход (без веб-сессии) → загрузка
библиотеки → выбор книг на разрешённых полках → сброс Trapper. При ошибке
или пустом выборе показывается сообщение (show_empty_message) и возвращается
{ ok = false }; при успехе — { ok = true, selected, shelves }.
Вызывать внутри Trapper:wrap.
]]
function AuthorToday:prepareShelfSync(show_empty_message)
    if not self:prepareSync(false) then return { ok = false } end
    local library = self:fetchLibrary()
    if not library.ok then
        Trapper:reset()
        showError(library.error, 6)
        return { ok = false }
    end
    local selected = self:filterWorksByShelves(library.works)
    Trapper:reset()
    if #selected == 0 then
        if show_empty_message then
            showInfo(_("В библиотеке нет книг на выбранных полках.\nПроверьте: Настройки → полки «Читаю/Отложено/Прочитанные/Отмеченные»."), 6)
        end
        return { ok = false }
    end
    return { ok = true, selected = selected, shelves = allowedShelves() }
end

--[[
Синхронизация полок: доступна как действие Dispatcher «Author.Today:
синхронизировать библиотеку» (жесты, профили) и как основа автосинхронизации
при старте. Сначала загружается список библиотеки, считаются книги на
выбранных полках, показывается подтверждение с числом книг — и только после
«Синхронизировать» начинается скачивание.
]]
function AuthorToday:syncLibrary()
    connectedOrWait(function()
        Trapper:wrap(function()
            local prep = self:prepareShelfSync(true)
            if not prep.ok then return end

            local shelf_names = {}
            for _, name in ipairs({ "Reading", "Saved", "Finished" }) do
                if prep.shelves[name] then shelf_names[#shelf_names + 1] = SHELF_LABELS[name] end
            end

            self:confirmSyncJob(T(_("Полки (%1): найдено книг — %2.\n\nБудут скачаны новые книги и догружены новые главы у уже скачанных. Ничего не удаляется.\n\nЗапустить синхронизацию?"),
                table.concat(shelf_names, ", "), #prep.selected), prep.selected, true)
        end)
    end)
end

-- ------------------------------------------------------------------
-- Синхронизация отмеченных книг
-- ------------------------------------------------------------------

--[[
«Синхронизировать отмеченные»: только книги, отмеченные в «Моя библиотека».
Тоже с подтверждением — число книг видно до запуска.
]]
function AuthorToday:syncMarked()
    local selected_list = self:getSelectedWorksList()
    if #selected_list == 0 then
        showInfo(_("Отмеченных книг нет.\nОтметьте их в «Моя библиотека»: тап по книге → «Отметить для синхронизации»."), 8)
        return
    end
    self:confirmSyncJob(T(_("Отмечено книг: %1.\n\nБудут скачаны новые книги и догружены новые главы у уже скачанных.\n\nЗапустить синхронизацию?"), #selected_list),
        selected_list, true)
end

-- Скачивает/обновляет одну книгу (из браузера библиотеки).
function AuthorToday:syncSingleWork(lib_work)
    self:runSyncJob({ lib_work })
end

-- ------------------------------------------------------------------
-- Браузер библиотеки
-- ------------------------------------------------------------------

function AuthorToday:ensureLibraryState()
    if self._lib == nil then
        local cache = Storage:read("library_cache")
        self._lib = {
            works = (cache and type(cache.works) == "table") and cache.works or {},
            filter = "all",         -- полка: all | Reading | Saved | Finished | Marked
            sort = "last_read",     -- см. SORT_KEYS
            sort_dir = nil,         -- направление: "asc" | "desc" (nil — по умолчанию)
            filter_form = nil,      -- workForm (nil = любая; только API-режим)
            filter_genre = nil,     -- id жанра из /v1/work/genres (nil = все; API-режим)
            filter_status = nil,    -- finished | ongoing (nil = все)
            query = nil,            -- единый поиск по названию/автору/циклу
            view = "list",          -- вид списка: "list" | "cards" (карточки с обложками)
        }
        -- Библиотека запоминает последний вид (по требованию пользователя):
        -- полка, сортировка, фильтры и поиск переживают перезапуск приложения.
        -- Снимок пишется при каждом изменении — см. saveLibraryView и вызовы
        -- в radio-колбэках build*Items.
        local saved = Storage:read("library_view")
        if type(saved) == "table" then
            self._lib.filter = saved.filter or self._lib.filter
            self._lib.sort = saved.sort or self._lib.sort
            self._lib.sort_dir = saved.sort_dir
            self._lib.filter_form = saved.filter_form
            self._lib.filter_genre = saved.filter_genre
            self._lib.filter_status = saved.filter_status
            self._lib.query = saved.query
            self._lib.view = saved.view
        end
    end
    return self._lib
end

-- Снимок вида библиотеки (полка/сортировка/фильтры/поиск/вид списка) в
-- настройки. Вызывается из каждого колбэка, меняющего lib.*, —
-- восстанавливается в ensureLibraryState при следующем запуске.
function AuthorToday:saveLibraryView()
    local lib = self._lib
    if not lib then return end
    Storage:write("library_view", {
        filter = lib.filter,
        sort = lib.sort,
        sort_dir = lib.sort_dir,
        filter_form = lib.filter_form,
        filter_genre = lib.filter_genre,
        filter_status = lib.filter_status,
        query = lib.query,
        view = lib.view,
    })
end

function AuthorToday:openLibraryBrowser()
    -- Меню библиотеки — сразу ОБЫЧНЫЙ уровень стека: описание/сводка сверху,
    -- фильтры, внизу «Открыть список» (buildLibraryItems). Отдельного окна
    -- перед ним больше нет: меню и список — два разных экрана. В тулбаре —
    -- «Сортировка» (то же окно, что у списка книг).
    self:openSubmenu(_("Моя библиотека"), self.buildLibraryItems,
        { sort = self:librarySortButton() })
end

-- Пункты-«радиокнопки»: маркер «●» у выбранного значения. Выбор устанавливает
-- значение (set_value) и по умолчанию возвращается на предыдущий уровень
-- меню; с on_pick вместо возврата выполняет его (строки-радио прямо в меню
-- библиотеки перерисовывают меню без возврата).
function AuthorToday:radioItems(entries, current, set_value, on_pick)
    local items = {}
    for _, entry in ipairs(entries) do
        items[#items + 1] = {
            text = (current == entry.value and "●  " or "     ") .. entry.label,
            callback = function()
                set_value(entry.value)
                if on_pick then on_pick() else self:popMenu() end
            end,
        }
    end
    return items
end

-- Направление сортировки: явный выбор пользователя или естественное значение
-- по ключу (даты — по убыванию «новые сверху», названия/авторы — А→Я).
function AuthorToday:effectiveSortDir(sort_key)
    if self._lib and self._lib.sort_dir then return self._lib.sort_dir end
    return (sort_key == "last_read" or sort_key == "updated" or sort_key == "added")
        and "desc" or "asc"
end

-- Подменю «Полка»: выбор возвращает в меню библиотеки (radioItems → popMenu).
function AuthorToday:buildShelfItems()
    local lib = self:ensureLibraryState()
    return self:radioItems({
        { value = "all", label = SHELF_LABELS.all },
        { value = "Reading", label = SHELF_LABELS.Reading },
        { value = "Saved", label = SHELF_LABELS.Saved },
        { value = "Finished", label = SHELF_LABELS.Finished },
        { value = "Marked", label = SHELF_LABELS.Marked },
    }, lib.filter, function(value) lib.filter = value self:saveLibraryView() end)
end

-- Окно «Сортировка» (претензия 2026-12-20, фото 152344): КАЖДЫЙ параметр,
-- у которого есть список значений, открывается в СВОЁМ вложенном окне
-- (радио-список: выбор → popMenu обратно сюда, подписи перечитываются).
-- Фильтры завершённости/формы/жанра переехали сюда из меню библиотеки
-- («фильтры улетают в сортировку»); окно одинаково открывается тулбаром
-- меню библиотеки, списка книг и подборок.
function AuthorToday:buildSortItems()
    local lib = self:ensureLibraryState()
    local items = {}
    items[#items + 1] = {
        text = T(_("Ключ: %1"), SORT_LABELS[lib.sort] or lib.sort),
        callback = function()
            self:openSubmenu(_("Ключ сортировки"), function()
                return self:radioItems(sortEntries(), lib.sort,
                    function(value) lib.sort = value self:saveLibraryView() end)
            end)
        end,
    }
    items[#items + 1] = {
        text = T(_("Направление: %1"),
            self:effectiveSortDir(lib.sort) == "desc"
                and _("по убыванию") or _("по возрастанию")),
        callback = function()
            self:openSubmenu(_("Направление сортировки"), function()
                return self:radioItems({
                    { value = "desc", label = _("По убыванию") },
                    { value = "asc", label = _("По возрастанию") },
                }, self:effectiveSortDir(lib.sort),
                    function(value) lib.sort_dir = value self:saveLibraryView() end)
            end)
        end,
    }
    -- фильтры (те же вложенные окна, что раньше были строками меню библиотеки)
    items[#items + 1] = {
        text = T(_("Статус: %1"), lib.filter_status == nil and _("все")
            or STATUS_LABELS[lib.filter_status]),
        callback = function()
            self:openSubmenu(_("Фильтр по завершённости"), self.buildStatusFilterItems)
        end,
    }
    -- форма и жанр приходят с мобильного API; строк не видно только когда
    -- веб-сессии нет вовсе (как раньше в меню библиотеки)
    if not Storage:read("web_mode") or (Storage:read("user_name") or "") ~= "" then
        items[#items + 1] = {
            text = T(_("Форма: %1"), lib.filter_form
                and tostring(workFormLabel(lib.filter_form) or lib.filter_form)
                or _("любая")),
            callback = function()
                self:openSubmenu(_("Фильтр по форме"), self.buildFormFilterItems)
            end,
        }
        local genre_label = _("любой")
        if lib.filter_genre then
            local titles = genreTitlesById()
            genre_label = titles[lib.filter_genre] or tostring(lib.filter_genre)
        end
        items[#items + 1] = {
            text = T(_("Жанр: %1"), genre_label),
            callback = function()
                self:openSubmenu(_("Фильтр по жанру"), self.buildGenreFilterItems)
            end,
        }
    end
    return items
end

function AuthorToday:buildStatusFilterItems()
    local lib = self:ensureLibraryState()
    -- сколько книг с известным статусом: с мобильного API (вход по паролю/
    -- токену) isFinished приходит для всех; при входе по кукам — только для
    -- скачанных книг (из манифеста). Честно предупреждаем об этом.
    local known, total = 0, 0
    for _, work in ipairs(lib.works) do
        total = total + 1
        if enrichWork(work).isFinished ~= nil then known = known + 1 end
    end
    local items = self:radioItems({
        { value = nil, label = _("Все") },
        { value = "finished", label = STATUS_LABELS.finished },
        { value = "ongoing", label = STATUS_LABELS.ongoing },
    }, lib.filter_status, function(value) lib.filter_status = value self:saveLibraryView() end)
    if known < total then
        table.insert(items, 2, infoItem(T(_("Статус известен для %1 из %2 книг: при входе по кукам — только для скачанных; выполните вход по паролю/токену (Аккаунт → Вход), чтобы узнать статусы всех книг."),
            known, total)))
    end
    return items
end

-- Формы произведения (WorkForm мобильного API): статический список, форма
-- приходит в каждой книге user-library, поэтому подменю никогда не бывает
-- пустой заглушкой. Показывается только в API-режиме.
local FORM_FILTERS = {
    { value = "Novel", label = _("Роман") },
    { value = "Story", label = _("Рассказ") },
    { value = "StoryBook", label = _("Сборник") },
    { value = "Poetry", label = _("Стихи") },
    { value = "Translation", label = _("Перевод") },
    { value = "Tale", label = _("Повесть") },
}

function AuthorToday:buildFormFilterItems()
    local lib = self:ensureLibraryState()
    local entries = { { value = nil, label = _("Любая форма") } }
    for _, form in ipairs(FORM_FILTERS) do
        entries[#entries + 1] = { value = form.value, label = form.label }
    end
    return self:radioItems(entries, lib.filter_form, function(value) lib.filter_form = value self:saveLibraryView() end)
end

--[[
Подменю «Жанр»: каталог жанров сайта (один запрос /v1/work/genres, кешируется
в genres_cache). Книги сопоставляются по genreId/firstSubGenreId/
secondSubGenreId из списка библиотеки — без запросов по каждой книге.
Пока каталог не загружен, подменю показывает одну явную кнопку загрузки:
никаких пустых списков-заглушек (пользователь должен сразу понимать, что
делать).
]]
function AuthorToday:buildGenreFilterItems()
    local lib = self:ensureLibraryState()
    local cache = Storage:read("genres_cache")
    if not (cache and type(cache.items) == "table" and #cache.items > 0) then
        return {
            infoItem(_("Список жанров загружается с сервера одним запросом — нажмите кнопку ниже.")),
            {
                text = _("Загрузить список жанров с сервера"),
                callback = function()
                    self:ensureGenresFromServer()
                end,
            },
        }
    end

    local sorted = {}
    for _, genre in ipairs(cache.items) do sorted[#sorted + 1] = genre end
    table.sort(sorted, function(a, b)
        return ATUtils.lower(tostring(a.title)) < ATUtils.lower(tostring(b.title))
    end)
    local entries = { { value = nil, label = _("Все жанры") } }
    for _, genre in ipairs(sorted) do
        entries[#entries + 1] = { value = tonumber(genre.id), label = tostring(genre.title) }
    end
    local items = self:radioItems(entries, lib.filter_genre,
        function(value) lib.filter_genre = value self:saveLibraryView() end)

    -- жанры самих книг приходят вместе со списком библиотеки: если кеш
    -- собран старой версией плагина, подсказываем обновить список
    local with_genre, total = 0, 0
    for _, work in ipairs(lib.works) do
        total = total + 1
        if #workGenreIds(work) > 0 then with_genre = with_genre + 1 end
    end
    if with_genre == 0 and total > 0 then
        table.insert(items, 2, infoItem(_("Жанры книг приходят при «Обновить список с сервера» — после этого фильтр начнёт находить книги.")))
    end
    return items
end

-- Загружает каталог жанров с сервера (1 запрос) и перерисовывает меню.
function AuthorToday:ensureGenresFromServer()
    networkJob(function()
        if not self:prepareSync(false) then return end
        Trapper:info(_("Author.Today: загрузка списка жанров"))
        local result = Client:getGenres()
        Trapper:reset()
        if not result.ok then
            showInfo(T(_("Не удалось загрузить жанры: %1"), tostring(result.error)), 4)
            return
        end
        Storage:write("genres_cache", { fetched_at = os.time(), items = result.genres })
        self:refreshMenu()
        showInfo(T(_("Список жанров получен: %1."), #result.genres), 3)
    end)
end

-- Единый поиск: название, автор, цикл.
function AuthorToday:editLibrarySearch()
    local lib = self:ensureLibraryState()
    showInputDialog(_("Поиск по библиотеке"),
        lib.query or "",
        "фрагмент названия, имени автора или цикла", nil, function(value)
        value = ATUtils.trim(value or "")
        lib.query = value ~= "" and ATUtils.lower(value) or nil
        self:saveLibraryView()
        self:refreshMenu()
    end)
end


-- Список работ, прошедших все фильтры и поиск (обогащённые копии),
-- отсортированный по текущему ключу и направлению сортировки.
function AuthorToday:filteredLibraryWorks()
    local lib = self:ensureLibraryState()
    -- полка «Отмеченные» — локальные отметки «синхронизировать отмеченные»
    local marks = lib.filter == "Marked" and selectedWorks() or nil
    local shown = {}
    for _, work in ipairs(lib.works) do
        if lib.filter == "all"
            or (marks ~= nil and marks[tostring(work.id)])
            or (marks == nil and (work.inLibraryState or "") == lib.filter) then
            local view = enrichWork(work)
            -- Статус известен не для всех книг: с мобильного API (вход по
            -- паролю/токену) приходит isFinished, при входе по кукам — только
            -- для скачанных (из манифеста). Неизвестный статус не считается
            -- ни «онгоингом», ни «завершённой» — иначе фильтр «онгоинг»
            -- показывал все книги подряд (регрессия «показывает 202»).
            local status_ok = true
            if lib.filter_status == "finished" then
                status_ok = view.isFinished == true
            elseif lib.filter_status == "ongoing" then
                status_ok = view.isFinished == false
            end
            -- форма и жанр приходят только с мобильного API; в cookie-режиме
            -- строки фильтров не показываются, значения фильтров всегда nil
            local form_ok = lib.filter_form == nil
                or (view.workForm or "") == lib.filter_form
            local genre_ok = true
            if lib.filter_genre ~= nil then
                genre_ok = false
                for _, gid in ipairs(view.genre_ids or {}) do
                    if gid == lib.filter_genre then genre_ok = true break end
                end
            end
            if status_ok and form_ok and genre_ok
                and ATUtils.workMatchesQuery(view, lib.query) then
                shown[#shown + 1] = view
            end
        end
    end
    -- ВАЖНО: sortWorks возвращает отсортированную копию (исходный список
    -- не меняет) — результат ОБЯЗАН быть присвоен, иначе сортировка не
    -- применяется вовсе (регрессия «сортировки так и не происходит»).
    shown = ATUtils.sortWorks(shown, lib.sort, self:effectiveSortDir(lib.sort))
    return shown
end

--[[
Меню библиотеки: выбор вида без списка книг (по требованию пользователя).
Полка и сортировка — подменю (встроенные строки-радио раздували меню на два
экрана), статус и поиск — подменю; внизу кнопка «Открыть список» ведёт в
чистый список книг (buildLibraryListItems).
]]
function AuthorToday:buildLibraryItems()
    local lib = self:ensureLibraryState()
    local shown_count = #self:filteredLibraryWorks()
    local items = {}

    local cache = Storage:read("library_cache")
    local cached_at = cache and cache.cached_at or nil
    local info = T(_("Книг: %1 • отмечено: %2"), #lib.works, self:countSelectedWorks())
    if cached_at then
        info = info .. T(_(" • список от %1"), os.date("%d.%m.%Y %H:%M", cached_at))
    end
    items[#items + 1] = infoItem(info)

    items[#items + 1] = {
        text = T(_("Полка: %1"), SHELF_LABELS[lib.filter] or lib.filter),
        callback = function()
            self:openSubmenu(_("Полка библиотеки"), self.buildShelfItems)
        end,
    }
    -- сортировка и фильтры (статус/форма/жанр) переехали в окно «Сортировка»
    -- тулбара (по требованию пользователя — фото 2026-12-20): здесь их строк
    -- больше нет, окно открывается кнопкой тулбара и из списка книг
    items[#items + 1] = {
        text = lib.query and T(_("Поиск: «%1» (нажмите, чтобы изменить)"), lib.query)
            or _("Поиск по названию / автору / циклу"),
        callback = function()
            self:editLibrarySearch()
        end,
    }
    if lib.query or lib.filter_status or lib.filter_form or lib.filter_genre
        or lib.filter ~= "all" then
        items[#items + 1] = {
            text = _("Сбросить поиск и фильтры"),
            callback = function()
                lib.query = nil
                lib.filter_status = nil
                lib.filter_form = nil
                lib.filter_genre = nil
                lib.filter = "all"
                self:saveLibraryView()
                self:refreshMenu()
            end,
        }
    end

    -- действия над списком
    items[#items + 1] = {
        text = _("Обновить список с сервера"),
        callback = function()
            self:refreshLibraryList()
        end,
    }
    -- Действия «Отметить показанные» и «Снять все отметки» убраны (по
    -- требованию пользователя — решение по массовому отмечанию ещё
    -- обдумывается). Одиночная отметка осталась в меню каждой книги:
    -- «Отметить для синхронизации» / «Снять отметку».

    -- внизу — переход к чистому списку книг
    items[#items + 1] = {
        text = T(_("Открыть список (%1)"), shown_count),
        callback = function()
            self:openLibraryList()
        end,
    }
    return items
end

-- Описание текущего вида библиотеки (информационная строка списка книг).
function AuthorToday:libraryViewLabel()
    local lib = self:ensureLibraryState()
    local label = SHELF_LABELS[lib.filter]
    if lib.filter_form then
        label = label .. T(_(" • форма: %1"), tostring(workFormLabel(lib.filter_form) or lib.filter_form))
    end
    if lib.filter_genre then
        local titles = genreTitlesById()
        label = label .. T(_(" • жанр: %1"), titles[lib.filter_genre] or tostring(lib.filter_genre))
    end
    if lib.filter_status then
        label = label .. " • " .. STATUS_LABELS[lib.filter_status]
    end
    if lib.query then
        label = label .. T(_(" • поиск: «%1»"), lib.query)
    end
    local dir = self:effectiveSortDir(lib.sort)
    return label .. T(_(" • %1, %2"), SORT_LABELS[lib.sort] or lib.sort,
        dir == "desc" and _("по убыванию") or _("по возрастанию"))
end

-- Подпись полосы-переключателя вида списка — БЕЗ поясняющей надписи
-- (п.4 ТЗ: «Вид: список» / «Вид: обложки», одно слово после двоеточия).
-- Функция: перечитывается при каждой перерисовке, поэтому после
-- переключения строка обновляется сама.
function AuthorToday:libraryViewToggleLabel()
    local lib = self:ensureLibraryState()
    if lib.view == "cards" then
        return _("Вид: обложки")
    end
    return _("Вид: список")
end

-- Кнопка «Сортировка» тулбара (п.5 ТЗ): одно слово, по нажатию —
-- универсальное окно настройки сортировки (параметры в своих вложенных
-- окнах). Окно общее для всех списков AT; варианты зависят от места
-- применения (у библиотеки — ключ+направление+фильтры, у подборок — свои).
function AuthorToday:librarySortButton()
    return { callback = function()
        self:openSubmenu(_("Сортировка"), self.buildSortItems)
    end }
end

-- Вид списков с сайта (цикл, произведения автора, подборка, скачанные):
-- один на все такие списки, хранится отдельно от вида библиотеки
-- (row_list_view). По умолчанию «list» — простой вид, та же карточка
-- без обложки; «cards» — с обложками.
function AuthorToday:rowListView()
    return Storage:read("row_list_view") == "cards" and "cards" or "list"
end

function AuthorToday:toggleRowListView()
    Storage:write("row_list_view",
        self:rowListView() == "cards" and "list" or "cards")
    self:refreshMenu()
end

function AuthorToday:rowViewToggleLabel()
    if self:rowListView() == "cards" then
        return _("Вид: обложки")
    end
    return _("Вид: список")
end

-- Тулбар окна списка с сайта: переключатель вида (есть у всех списков
-- книг — претензия 2026-12-20 «в любых списках») + докачка обложек.
-- Виду «обложки» нужен пул и fetch — всегда общий, как в библиотеке.
function AuthorToday:rowListToggle()
    return {
        text = function() return self:rowViewToggleLabel() end,
        callback = function() self:toggleRowListView() end,
    }
end

-- Переключить вид списка (список ⟷ карточки с обложками). Вид одного
-- переключателя в списке книг — по требованию пользователя: «нажал —
-- переключил». Сохраняется в library_view (переживает перезапуск).
-- Обложки карточек — только в оперативке: байты докачивает пул меню
-- (card_page_fetch) при отрисовке страницы, смена страницы — выкинули.
function AuthorToday:toggleLibraryView()
    local lib = self:ensureLibraryState()
    lib.view = lib.view == "cards" and "list" or "cards"
    self:saveLibraryView()
    self:refreshMenu()
end

-- Открыть чистый список книг (из меню библиотеки): сразу уровень списка,
-- без промежуточных окон; сводка вида — в заголовке. Полоса-переключатель
-- вида — под шапкой (koshim Menu: toggle), одной строкой. Пул обложек —
-- один на уровень списка (entry.cover_pool): переживает refreshMenu,
-- умирает вместе с уровнем; карточки без адреса — инициал названия.
function AuthorToday:openLibraryList()
    local shown = self:filteredLibraryWorks()
    self:openSubmenu(T(_("Список книг (%1)"), #shown), self.buildLibraryListItems,
        { toggle = {
            text = function() return self:libraryViewToggleLabel() end,
            callback = function() self:toggleLibraryView() end,
        },
          sort = self:librarySortButton(),
          card_page_fetch = function(card)
              return ATCovers.fetch_card(card)
          end })
end

-- Финансовый индикатор (претензия 2026-12-20, фото 151746: «бесплатно»
-- было у всех подряд): куплено → «куплено»; не куплено → ЦЕНА ПОКУПКИ
-- («цена: 149 руб.»); изначально бесплатная → «бесплатно»; ничего не
-- известно → слота нет вовсе (strict: «—»). Источники: манифест
-- (price/is_paid — снимок details при скачивании/синке; is_paid = платная
-- И НЕ купленная, paidNotOwned) и, если сервер прислал их прямо в списке
-- библиотеки, isPurchased/price. «Статус покупки — везде»: работает и для
-- скачанных, и для строк, где цена пришла с сервера.
-- is_paid == false при известном манифесте означает «не платная-некупленная»:
-- либо куплено, либо бесплатная — бесплатная книга тоже получает
-- индикатор, а не пустой слот.
local function moneyBadge(view, downloaded, strict)
    local price = tonumber(view.price)
    local paid_not_owned = view.is_paid
    local purchased = view.isPurchased == true
    if downloaded then
        -- манифест точнее: снимок details на момент скачивания/синхронизации
        price = tonumber(downloaded.price) or price
        paid_not_owned = downloaded.is_paid
        if downloaded.is_purchased == true then purchased = true end
    end
    -- is_paid=false у ПЛАТНОЙ книги = куплена (paidNotOwned был ложью)
    if price ~= nil and price > 0 and paid_not_owned == false then
        purchased = true
    end
    if purchased then return _("куплено") end
    if paid_not_owned == true then
        if price and price > 0 then return T(_("цена: %1 руб."), price) end
        return strict and _("платная") or nil
    end
    if paid_not_owned == false then return _("бесплатно") end
    if price == nil then return strict and _("—") or nil end
    if price == 0 then return _("бесплатно") end
    return T(_("цена: %1 руб."), price)
end

-- Словесные статусы карточки ОДНОЙ строкой через «|» (п.9 ТЗ, по скетчу
-- «ЗАВЕРШЕНА | ЧИТАЮ | КУПЛЕНО»): завершение | полка | финансовый индикатор.
-- strict (список скачанных; жалоба 2026-12-31: «где-то „читаю“, где-то
-- „онгоинг“, где-то полная строка»): строка ВСЕГДА из трёх сегментов в одном
-- порядке — неизвестный факт показывается как «—», а не пропускается.
local function cardStatusBadges(view, downloaded, strict)
    local parts = {}
    if view.isFinished == true then
        parts[#parts + 1] = _("завершена")
    elseif view.isFinished == false then
        parts[#parts + 1] = _("онгоинг")
    elseif strict then
        parts[#parts + 1] = _("—")
    end
    local shelf = shelfShortLabel(view.inLibraryState)
    if shelf then parts[#parts + 1] = shelf
    elseif strict then parts[#parts + 1] = _("—") end
    local money = moneyBadge(view, downloaded, strict)
    if money then parts[#parts + 1] = money
    elseif strict then parts[#parts + 1] = _("—") end
    return #parts > 0 and table.concat(parts, " | ") or nil
end

-- Общая карточка книги для ВСЕХ списков (библиотека, циклы, произведения
-- автора, подборки, скачанные) — по ТЗ 2026-12-20. with_cover=false —
-- ПРОСТОЙ ВИД: та же карточка без обложки и без плейсхолдера, текст от
-- левого края (рисует koshim/menu.lua). with_cover=true — вид-обложки.
function AuthorToday:cardForWork(view, downloaded, with_cover)
    local work_id = tostring(view.id)
    local synced, new_chapters
    if downloaded then
        synced = downloaded.last_sync ~= nil
        local server_upd = view.lastUpdateTime or view.lastModificationTime
        local local_upd = downloaded.last_modification_time
        if synced and local_upd and server_upd
                and tostring(server_upd) > tostring(local_upd) then
            synced, new_chapters = false, true
        end
    end
    -- разница объёма сервера и скачанного файла (п.11 ТЗ): «+80,00к зн.» —
    -- масштаб как у sizeLabel (formatCharCount). Локальный объём — сумма
    -- textLength глав манифеста; серверный — size (если нет — слот пуст).
    local size_label
    if downloaded then
        local server_size = tonumber(view.size)
        local local_size = 0
        for _, ch in ipairs(downloaded.chapters or {}) do
            local_size = local_size + (tonumber(ch.textLength) or 0)
        end
        if server_size and local_size > 0 and server_size ~= local_size then
            size_label = (server_size > local_size and "+" or "-")
                .. formatCharCount(math.abs(server_size - local_size))
        end
    end
    -- прогресс: серверный (список библиотеки) или наш push (манифест)
    local server_progress = tonumber(view.lastChapterProgress)
        or tonumber(view.pushed_percent)
    return {
        -- обложка — только в оперативке: ключ пула и адрес докачки; адрес —
        -- из данных списка (кеш библиотеки/парсер страницы) или из манифеста,
        -- запасной источник без сети — cover.img скачанной книги
        -- (cover_path, см. ATCovers.fetch_card); with_cover=false — всё nil:
        -- простой вид без обложки и без плейсхолдера
        cover_id = with_cover and work_id or nil,
        cover_url = with_cover
            and (view.coverUrl or (downloaded and downloaded.cover_url) or nil)
            or nil,
        cover_path = with_cover and downloaded
            and Storage:getWorkCacheDir(work_id) .. "/cover.img" or nil,
        author = (view.authorFIO and view.authorFIO ~= "")
            and view.authorFIO or _("автор не указан"),
        badges = cardStatusBadges(view, downloaded, downloaded ~= nil),
        downloaded = downloaded ~= nil,
        synced = synced,
        new_chapters = new_chapters,
        date = shortDate(view.lastUpdateTime or view.lastModificationTime),
        size_label = size_label,
        progress = server_progress and server_progress > 0
            and math.floor(server_progress) or nil,
    }
end

-- Карточка книги в виде с обложками (библиотека). Тап открывает то же
-- меню книги, что и строка списка.
function AuthorToday:buildLibraryBookCard(view, selected, with_cover)
    local work_id = tostring(view.id)
    local card = self:cardForWork(view, Storage:getWork(work_id), with_cover)
    card.selected = selected[work_id] or nil
    return {
        text = view.title or work_id,
        card = card,
        callback = function()
            self:openSubmenu(authorTitleLabel(view.authorFIO, view.title, work_id),
                function()
                    return self:buildLibraryWorkItems(view)
                end)
        end,
    }
end

--[[
Чистый список книг (по требованию пользователя — без меню управления):
информационная строка и книги текущего вида. Управление видом — в меню
библиотеки уровнем выше («← Назад»). Вид списка переключается полосой под
шапкой (openLibraryList): строки — как раньше, карточки — обложка и ~3
книги на экран.
]]
function AuthorToday:buildLibraryListItems()
    local lib = self:ensureLibraryState()
    local shown = self:filteredLibraryWorks()
    local selected = selectedWorks()
    -- здесь только книги и «ничего не найдено»; сводка вида — в заголовке
    -- списка (openLibraryList), фильтры — в меню библиотеки уровнем выше
    local items = {}
    if #shown == 0 then
        items[#items + 1] = infoItem(lib.works and #lib.works > 0
            and _("Ничего не найдено по текущим фильтрам и поиску.")
            or _("Список пуст. В меню библиотеки нажмите «Обновить список с сервера» (нужна сеть)."))
        return items
    end
    local as_cards = lib.view == "cards"
    -- ОБА вида — карточки (ТЗ/претензия 2026-12-20): «обложки» — с
    -- обложкой, «список» — ТА ЖЕ карточка без обложки и без плейсхолдера,
    -- текст от левого края (рисует koshim/menu.lua). Прежние 3-строчные
    -- строки книг в списках больше не используются.
    for _, view in ipairs(shown) do
        items[#items + 1] = self:buildLibraryBookCard(view, selected, as_cards)
    end
    return items
end

-- Ручной возврат онгоинга из «Прочитано» в «Читаю»: правило синхронизации
-- «Прочитано никогда не откатывается» не позволяет сделать это автоматически,
-- но книги, помеченные прочитанными старыми версиями плагина (до правила
-- онгоинга), пользователь может вернуть вручную. Показывается только для
-- онгоингов, стоящих в «Прочитанных».
function AuthorToday:ongoingRepairItem(view)
    if view.isFinished ~= false then return nil end
    if view.inLibraryState ~= "Finished" then return nil end
    local work_id = tostring(view.id)
    return {
        text = _("Вернуть в «Читаю» (книга ещё не завершена автором)"),
        callback = function()
            networkJob(function()
                local result = Client:setLibraryState({ work_id }, "Reading")
                Trapper:reset()
                if not result.ok then
                    showError(result.error or "Не удалось изменить полку", 6)
                    return
                end
                -- кеш библиотеки и манифест: чтобы списки сразу показали «Читаю»
                self:updateWorkShelfState(work_id, "Reading")
                self:refreshMenu()
                showInfo(_("Книга возвращена в «Читаю»."), 4)
            end)
        end,
    }
end

-- ------------------------------------------------------------------
-- Навигация и полка книги (общий блок меню книги)
-- ------------------------------------------------------------------

--[[
Полный список действий в меню каждой книги — где бы оно ни открывалось
(библиотека, список скачанных, окно цикла/подборки/список автора) —
по требованию пользователя включает и кнопки перехода:
  - к автору книги (authorUserName из details, запасной путь — страница книги);
  - к циклу (серии) книги;
  - к подборкам, в которые входит книга (/work/{id}/collections);
  - изменение полки на любую другую (Reading/Saved/Finished/убрать).
Кнопки идут после строки «О книге: подробная страница», перед действиями
скачивания. Данные для переходов берутся из сети только если их нет локально
(манифест/кеш библиотеки).
]]

-- Полки для «Изменить полку»: три полки сайта + снятие с полок («None»
-- — сервер удаляет книгу из библиотеки). Локальная полка «Отмеченные»
-- (selected_works) сюда не входит — ею управляют отметки синхронизации.
local WORK_SHELF_CHOICES = {
    { value = "Reading",  label = SHELF_LABELS.Reading },
    { value = "Saved",    label = SHELF_LABELS.Saved },
    { value = "Finished", label = SHELF_LABELS.Finished },
    { value = "None",     label = _("Убрать из библиотеки сайта") },
}

function AuthorToday:buildWorkNavigationItems(lib_work)
    local work_id = tostring(lib_work.id)
    local items = {}

    items[#items + 1] = {
        text = _("Перейти к автору"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: поиск автора книги…"))
                local login
                local details_result = Client:getWorkDetails(work_id)
                if details_result.ok and details_result.details.authorUserName then
                    login = details_result.details.authorUserName
                else
                    local web_result = Client:getWorkWebPage(work_id)
                    if web_result.ok then login = web_result.web.author_login end
                end
                Trapper:reset()
                if login and login ~= "" then
                    self:openAuthorWindow(login)
                else
                    showError(_("Не удалось определить автора книги."), 6)
                end
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Перейти к циклу (серии)"),
        callback = function()
            -- серия известна локально (манифест/кеш) — без сетевых запросов
            local manifest = Storage:getWork(work_id)
            local series_id = lib_work.seriesId
                or (manifest and manifest.series_id) or nil
            local series_title = lib_work.seriesTitle
                or (manifest and manifest.series_title) or nil
            if series_id then
                self:openCycleWindow(series_id, series_title, work_id)
                return
            end
            networkJob(function()
                Trapper:info(_("Author.Today: поиск цикла книги…"))
                local found_id, found_title
                local details_result = Client:getWorkDetails(work_id)
                if details_result.ok then
                    found_id = details_result.details.seriesId
                    found_title = details_result.details.seriesTitle
                end
                if not found_id then
                    local web_result = Client:getWorkWebPage(work_id)
                    if web_result.ok then
                        found_id = web_result.web.series_id
                        found_title = web_result.web.series_title
                    end
                end
                Trapper:reset()
                if found_id then
                    self:openCycleWindow(found_id, found_title, work_id)
                else
                    showInfo(_("У этой книги нет цикла."), 4)
                end
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Подборки, в которые входит книга"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка подборок книги…"))
                local result = Client:getWorkCollectionsPage(work_id)
                Trapper:reset()
                if not result.ok then
                    showError(result.error, 6)
                    return
                end
                if not (result.cards and result.cards.collections
                        and #result.cards.collections > 0) then
                    showInfo(_("Книга не входит ни в одну подборку."), 5)
                    return
                end
                self:openSubmenu(
                    T(_("Подборки с книгой «%1»"), lib_work.title or work_id),
                    function()
                        return self:buildCollectionCardItems(result.cards)
                    end)
            end)
        end,
    }

    items[#items + 1] = {
        text = T(_("Изменить полку: %1"),
            self:workShelfShortLabel(work_id, lib_work.inLibraryState)),
        callback = function()
            self:openSubmenu(T(_("Полка книги — %1"), lib_work.title or work_id),
                function()
                    return self:buildWorkShelfItems(work_id, lib_work.inLibraryState)
                end)
        end,
    }

    return items
end

-- Текущая полка книги: аргумент меню → манифест → кеш библиотеки.
-- current — состояние из строки списка (lib_work.inLibraryState), если кеша нет.
function AuthorToday:resolveWorkLibraryState(work_id, current)
    if current then return current end
    local manifest = Storage:getWork(work_id)
    if manifest and manifest.in_library_state then return manifest.in_library_state end
    local cache = Storage:read("library_cache")
    if cache and type(cache.works) == "table" then
        for _, work in ipairs(cache.works) do
            if tostring(work.id) == work_id then return work.inLibraryState end
        end
    end
    return nil
end

function AuthorToday:workShelfShortLabel(work_id, current)
    local state = self:resolveWorkLibraryState(work_id, current)
    local label = shelfShortLabel(state)
    return label or _("нет полки")
end

-- Подменю «Полка книги»: выбор меняет полку на сайте и обновляет локальные
-- данные; меню остаётся открытым — видно, что маркер переехал.
function AuthorToday:buildWorkShelfItems(work_id, current)
    return self:radioItems(WORK_SHELF_CHOICES, self:resolveWorkLibraryState(work_id, current),
        function(state) self:setWorkShelf(work_id, state) end,
        function() self:refreshMenu() end)
end

function AuthorToday:setWorkShelf(work_id, state)
    networkJob(function()
        local result = Client:setLibraryState({ work_id }, state)
        Trapper:reset()
        if not result.ok then
            showError(result.error or _("Не удалось изменить полку"), 6)
            return
        end
        -- «None» — книга снята с полок сайта (из локального кеша тоже уходит)
        self:updateWorkShelfState(work_id, state == "None" and nil or state)
        self:refreshMenu()
        showInfo(T(_("Полка изменена: %1"), state == "None"
            and _("убрана из библиотеки сайта")
            or (shelfShortLabel(state) or tostring(state))), 4)
    end)
end

-- Обновляет полку книги в кеше библиотеки и манифесте (без сети).
function AuthorToday:updateWorkShelfState(work_id, state)
    local cache = Storage:read("library_cache")
    if cache and type(cache.works) == "table" then
        for _, work in ipairs(cache.works) do
            if tostring(work.id) == work_id then work.inLibraryState = state end
        end
        Storage:write("library_cache", cache)
    end
    local manifest = Storage:getWork(work_id)
    if manifest then
        manifest.in_library_state = state
        Storage:saveWork(manifest)
    end
end

-- Общие действия над книгой: меню книги, «О книге», окна циклов/подборок/
-- списков автора. lib_work — таблица с id (и по возможности названием).
function AuthorToday:buildWorkActionItems(lib_work)
    local work_id = tostring(lib_work.id)
    local selected = selectedWorks()
    local downloaded = Storage:getWork(work_id)
    local items = {}

    items[#items + 1] = {
        text = downloaded and _("Синхронизировать (обновить книгу)") or _("Скачать книгу"),
        callback = function()
            self:syncSingleWork(lib_work)
        end,
    }
    items[#items + 1] = {
        text = selected[work_id]
            and _("Снять отметку синхронизации")
            or _("Отметить для синхронизации"),
        callback = function()
            local sel = selectedWorks()
            if sel[work_id] then sel[work_id] = nil else sel[work_id] = true end
            Storage:write("selected_works", sel)
            self:refreshMenu()
        end,
    }
    -- платная некупленная книга: покупка сохранённым на сервере способом
    -- (баланс / сохранённые карты); цена — из манифеста прошлой синхронизации
    local buy_view = enrichWork(lib_work)
    if buy_view.is_paid then
        items[#items + 1] = {
            text = buy_view.price
                and T(_("Купить книгу (%1 руб.)"), tostring(buy_view.price))
                or _("Купить книгу"),
            callback = function()
                self:openBuyWorkMenu(lib_work)
            end,
        }
    end
    -- «Открыть» и «Удалить» имеют смысл только при наличии файла;
    -- «Настройки книги» — для любой книги: переопределения (режим
    -- обновления, обложка, картинки) доступны с момента отметки для
    -- синхронизации, до и независимо от скачивания (первый же синк
    -- качает книгу уже с ними; смена настроек скачанной книги — повод
    -- пересборки, см. workUnchangedSince)
    local book_title = lib_work.title or (downloaded and downloaded.title)
    if downloaded then
        items[#items + 1] = {
            text = _("Открыть книгу (потребует выхода из плагина)"),
            callback = function()
                self:openBook(downloaded.path, downloaded.title)
            end,
        }
    end
    items[#items + 1] = {
        text = _("Настройки книги"),
        callback = function()
            self:openSubmenu(T(_("Настройки книги — %1"),
                book_title or work_id), function()
                return self:buildBookSettingsItems(work_id, book_title)
            end)
        end,
    }
    if downloaded then
        items[#items + 1] = {
            text = _("Удалить скачанный файл и кеш"),
            callback = function()
                self:confirmRemoveWork(downloaded, function() self:refreshMenu() end)
            end,
        }
    end
    return items
end

-- Меню одной книги — единый для всех списков, где бы книга ни открылась
-- (библиотека, окно цикла/подборки/автора, список скачанных): полный список
-- действий — «О книге», переходы к автору/циклу/подборкам, смена полки,
-- скачивание, отметка, действия скачанной книги.
function AuthorToday:buildLibraryWorkItems(lib_work)
    local items = {}

    -- страница «О книге» — первая строка меню (по требованию пользователя)
    items[#items + 1] = {
        text = _("О книге: подробная страница"),
        callback = function()
            self:openBookInfoPage(lib_work)
        end,
    }

    -- переходы: автор, цикл, подборки, полка (полный список — в каждом меню книги)
    for _, item in ipairs(self:buildWorkNavigationItems(lib_work)) do
        items[#items + 1] = item
    end

    -- возврат онгоинга в «Читаю» (книги, помеченные прочитанными раньше)
    local view = enrichWork(lib_work)
    local repair = self:ongoingRepairItem(view)
    if repair then items[#items + 1] = repair end

    for _, action in ipairs(self:buildWorkActionItems(lib_work)) do
        items[#items + 1] = action
    end
    return items
end

-- Обновление списка библиотеки с сервера (без скачивания книг).
function AuthorToday:refreshLibraryList()
    networkJob(function()
        if not self:prepareSync(false) then return end
        local library = self:fetchLibrary()
        Trapper:reset()
        if library.ok then
            self:refreshMenu()
            showInfo(T(_("Список библиотеки обновлён: %1 книг."), #library.works), 4)
        else
            showError(library.error, 6)
        end
    end)
end

-- ------------------------------------------------------------------
-- Страница книги («О книге»), циклы, подборки, подписки на авторов
-- ------------------------------------------------------------------

--[[
Новые окна (по требованию пользователя):

- «О книге» — отдельная страница из меню книги (первая строка-кнопка):
  форма, статус завершения, доступ, даты публикации/завершения, размер в
  знаках и авторских листах, теги, лайки/комментарии/награды, рецензии,
  аннотация, примечания автора, оглавление (независимо от скачивания),
  статистика чтения и переход в окно цикла.
  Данные: /v1/work/{id}/details (мобильный API) + публичная страница книги
  author.today/work/{id} («Впервые опубликовано», «Скачали», просмотры) +
  author.today/work/work-stats?workId= (счётчики «Добавили в библиотеку»,
  «Читаю/слушаю», «Отложено», «Прочитано» — тот же запрос, что делает
  вкладка «Статистика» страницы книги).
- Окно цикла /work/series/{id} — описание цикла, даты, список томов в
  порядке цикла; у каждой книги действия как в библиотеке.
- «Подборки (мои и подписки)» — /u/{login}/collections и
  /u/{login}/user-collections; окно подборки /collection/{id} — как окно
  цикла плюс сортировки (по автору и по порядку добавления, по возрастанию
  и по убыванию) и «Загрузить ещё» для пагинации сайта.
- «Люди, на которых я подписан» — /u/{login}/following; окно автора —
  описание о себе и кнопки: произведения, циклы, подборки, библиотека.

Страницы сайта публичны, поэтому запросы идут напрямую (куки сайта
подставляются автоматически); мобильный API — где есть токен.
]]

-- Авторские листы: на сайте 1 а.л. = 40 000 печатных знаков (на сайте
-- десятичная запятая — как на страницах author.today).
local function authorSheets(size)
    size = tonumber(size)
    if not size or size <= 0 then return nil end
    return (string.format("%.2f", size / 40000):gsub("%.", ","))
end

--[[
Объём книги в человеко-читаемом виде (по требованию пользователя):
  1…999          — «123 зн.»;
  1000…999949    — «1,00к зн.» … «999,95к зн.» (сотые доли через запятую);
  999950…        — «1,00м зн.» … (сотые доли через запятую).
Сотые — как у авторских листов («405,00к зн. (10,12 а.л.)» — нагляднее
целых тысяч: виден точный порядок и легко сопоставлять с а.л.).
Сопутствующий формат — авторские листы (см. authorSheets).
]]
function formatCharCount(size)
    size = tonumber(size)
    if not size or size <= 0 then return nil end
    if size >= 999950 then
        -- 999 949 → «999,95к зн.», 999 950 → «1,00м зн.» (без «1000,00к»)
        return (string.format("%.2f", size / 1000000):gsub("%.", ",")) .. "м зн."
    elseif size >= 1000 then
        return (string.format("%.2f", size / 1000):gsub("%.", ",")) .. "к зн."
    end
    return tostring(math.floor(size)) .. " зн."
end

-- Объём в двух форматах: «312,50к зн. (7,82 а.л.)» — число знаков с сотыми
-- плюс авторские листы; без а.л., если размер неизвестен. sheets — готовое
-- значение из парсера сайта (строкой или числом), иначе считается из размера.
local function sizeLabel(size, sheets)
    local chars = formatCharCount(size)
    if not chars then return nil end
    local sheets_text
    if type(sheets) == "number" then
        -- на сайте десятичная запятая — как в authorSheets
        sheets_text = (string.format("%.2f", sheets):gsub("%.", ","))
    else
        sheets_text = sheets and tostring(sheets) or authorSheets(size)
    end
    if sheets_text then return chars .. T(_(" (%1 а.л.)"), sheets_text) end
    return chars
end

-- Доступ из данных API: isPurchased/price (₽ на устройствах может не
-- отобразиться шрифтом — пишем «руб.»).
local function accessLabelOfDetails(d)
    if not d then return nil end
    local price = tonumber(d.price)
    if d.isPurchased then
        return price and price > 0 and T(_("оплачено (%1 руб.)"), price) or _("оплачено")
    end
    if price == nil then return nil end
    if price == 0 then return _("бесплатно") end
    local label = T(_("платно, %1 руб."), price)
    if tonumber(d.freeChapterCount) and d.freeChapterCount > 0 then
        label = label .. T(_(", бесплатных глав: %1"), d.freeChapterCount)
    end
    return label
end

-- Сортировка списков окон подборки: по порядку добавления и по автору,
-- оба направления. Ключ-тайбрейк по id — table.sort требует строгий порядок.
local COLLECTION_SORTS = {
    { value = "added_desc", label = _("по порядку добавления — новые сверху") },
    { value = "added_asc",  label = _("по порядку добавления — старые сверху") },
    { value = "author_asc", label = _("по автору — А→Я") },
    { value = "author_desc", label = _("по автору — Я→А") },
}

local function sortCollectionRows(rows, sort_value)
    local sorted = {}
    for _, row in ipairs(rows) do sorted[#sorted + 1] = row end
    local id_of = function(row) return tonumber(row.id) or 0 end
    local author_of = function(row)
        return ATUtils.lower(tostring(row.author or row.authorFIO or ""))
    end
    local added_of = function(row)
        return ATUtils.parseIsoDate(tostring(row.added_time or "")) or 0
    end
    if sort_value == "added_desc" then
        table.sort(sorted, function(a, b)
            if added_of(a) ~= added_of(b) then return added_of(a) > added_of(b) end
            return id_of(a) < id_of(b)
        end)
    elseif sort_value == "added_asc" then
        table.sort(sorted, function(a, b)
            if added_of(a) ~= added_of(b) then return added_of(a) < added_of(b) end
            return id_of(a) < id_of(b)
        end)
    elseif sort_value == "author_asc" then
        table.sort(sorted, function(a, b)
            if author_of(a) ~= author_of(b) then return author_of(a) < author_of(b) end
            return id_of(a) < id_of(b)
        end)
    elseif sort_value == "author_desc" then
        table.sort(sorted, function(a, b)
            if author_of(a) ~= author_of(b) then return author_of(a) > author_of(b) end
            return id_of(a) < id_of(b)
        end)
    end
    return sorted
end

-- ------------------------------------------------------------------
-- Сортировка «универсальных» списков книг (требование 2026-12-22: ЛЮБОЕ
-- окно, которое вызывает и наполняет список книг, — универсальный список
-- с двумя видами и сортировкой, как в «библиотеке»). Два вида у списков
-- уже были (rowListToggle — «список»/«обложки»), здесь недостающая
-- сортировка. Настройки — отдельно от библиотеки: «row_list_sort» — одна
-- на все списки сайта (цикл, произведения автора, библиотека автора),
-- «downloaded_sort» — для скачанных книг (у них свои факты: дата синка).
-- Структура окна — та же, что у библиотеки (buildSortItems): «Ключ: …» и
-- «Направление: …» — вложенные радио-окна, выбор возвращает обратно.
-- ------------------------------------------------------------------

local ROW_LIST_SORTS = {
    { value = "default", label = _("как на сервере (порядок загрузки)") },
    { value = "title",   label = SORT_LABELS.title },
    { value = "author",  label = SORT_LABELS.author },
    { value = "updated", label = _("по дате обновления") },
}

-- Витрина главной author.today (патч 0013): вкладки сайта над группами.
-- «Мои предпочтения» = "/" — сервер сам применяет личные фильтры аккаунта
-- (любимые/нелюбимые жанры, модал «Настроить мои предпочтения» на сайте);
-- «Все книги» = "/?view=all" — без фильтра. Отдельного API фильтров у
-- сайта нет (проверено живой страницей 2026-12-25: наборы карточек
-- групп между вкладками различаются во всех группах).
local SHOWCASE_VIEWS = {
    { view = "preferences", label = _("Мои предпочтения") },
    { view = "all",         label = _("Все книги") },
}

-- «По порядку добавления» у скачанных нет: манифесты не хранят штамп
-- добавления, а порядок пар Lua не детерминирован. Дефолт — «по автору»,
-- ровно то, что listWorks сортировала намертво до появления выбора.
local DOWNLOADED_SORTS = {
    { value = "author",  label = SORT_LABELS.author },
    { value = "title",   label = SORT_LABELS.title },
    { value = "updated", label = _("по дате обновления на сервере") },
    { value = "synced",  label = _("по дате синхронизации") },
}

-- Направление по умолчанию: даты — новые сверху, тексты — А→Я.
local function listSortDefaultDir(key)
    if key == "updated" or key == "synced" then return "desc" end
    return "asc"
end

local function listSortState(setting, default_key)
    local state = Storage:read(setting)
    if type(state) ~= "table" then state = {} end
    state.key = state.key or default_key
    return state
end

--[[
Сортировка копии списка (исходный список не трогается — как ATUtils.sortWorks).
rows — строки сайта ({ title, author/authorFIO/authors, update_time/
lastUpdateTime, id }) или записи манифеста ({ title, author,
last_modification_time, last_sync, id }). Равные ключи — порядок исходного
списка (id сортируются при равных текстах, как требует строгий table.sort).
Без даты — в конец при любом направлении (как в ATUtils.sortWorks).
]]
local function sortListRows(rows, key, dir)
    local sorted = {}
    for _, row in ipairs(rows) do sorted[#sorted + 1] = row end
    if key == nil or key == "default" then return sorted end
    local key_text = function(row)
        if key == "author" then
            return ATUtils.lower(tostring(row.author or row.authorFIO
                or row.authors or ""))
        end
        return ATUtils.lower(tostring(row.title or ""))
    end
    local title_text = function(row)
        return ATUtils.lower(tostring(row.title or ""))
    end
    local date_of = function(row)
        if key == "synced" then
            return ATUtils.parseIsoDate(tostring(row.last_sync or "")) or 0
        end
        return ATUtils.parseIsoDate(tostring(row.lastUpdateTime
            or row.last_modification_time or row.update_time or "")) or 0
    end
    if key == "updated" or key == "synced" then
        local desc = dir ~= "asc"
        table.sort(sorted, function(a, b)
            local da, db = date_of(a), date_of(b)
            if (da == 0) ~= (db == 0) then return da > db end -- без даты — в конец
            -- БЕЗ «desc and (da > db) or (da < db)»: idiom при desc=true и
            -- da<=db проваливался во вторую ветку и инвертировал направление
            -- (тот же rake, что в pb_progress «idiom обрезал бы результат»)
            if da ~= db then
                if desc then return da > db end
                return da < db
            end
            return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
        end)
    else
        local desc = dir == "desc"
        table.sort(sorted, function(a, b)
            local ta, tb = key_text(a), key_text(b)
            if ta ~= tb then
                if desc then return ta > tb end
                return ta < tb
            end
            -- равный ключ (автор) — довод по названию, как в ATUtils.sortWorks
            local sa, sb = title_text(a), title_text(b)
            if sa ~= sb then
                if desc then return sa > sb end
                return sa < sb
            end
            return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
        end)
    end
    return sorted
end

-- Кнопка «Сортировка» тулбара списка (подпись даёт koshim/menu.lua).
function AuthorToday:rowListSortButton()
    return { callback = function()
        self:openSubmenu(_("Сортировка"), function()
            return self:buildListSortItems("row_list_sort", ROW_LIST_SORTS)
        end)
    end }
end

function AuthorToday:downloadedSortButton()
    return { callback = function()
        self:openSubmenu(_("Сортировка"), function()
            return self:buildListSortItems("downloaded_sort", DOWNLOADED_SORTS)
        end)
    end }
end

-- Окно «Сортировка» списка: «Ключ: …» / «Направление: …» — вложенные
-- радио-окна, выбор возвращается сюда с перечитанными подписями
-- (radioItems → popMenu), сам список пересортируется при возврате к нему.
function AuthorToday:buildListSortItems(setting, entries)
    local state = listSortState(setting, entries[1].value)
    local effective_dir = state.dir or listSortDefaultDir(state.key)
    local labels = {}
    for _, entry in ipairs(entries) do labels[entry.value] = entry.label end
    local items = {}
    items[#items + 1] = {
        text = T(_("Ключ: %1"), labels[state.key] or tostring(state.key)),
        callback = function()
            self:openSubmenu(_("Ключ сортировки"), function()
                return self:radioItems(entries, state.key, function(value)
                    Storage:write(setting, { key = value, dir = state.dir })
                end)
            end)
        end,
    }
    items[#items + 1] = {
        text = T(_("Направление: %1"),
            effective_dir == "desc" and _("по убыванию") or _("по возрастанию")),
        callback = function()
            self:openSubmenu(_("Направление сортировки"), function()
                return self:radioItems({
                    { value = "desc", label = _("По убыванию") },
                    { value = "asc",  label = _("По возрастанию") },
                }, effective_dir, function(value)
                    Storage:write(setting, { key = state.key, dir = value })
                end)
            end)
        end,
    }
    return items
end

-- Карточка книги для списков с сайта («окно цикла/подборки/произведений
-- автора»): тап открывает меню книги с действиями библиотеки. Данные
-- строки сайта (id/название/автор/обложка/статусы) маппятся в общую
-- карточку cardForWork; prefix («1. ») сохраняет порядок цикла в названии.
function AuthorToday:workRowCardItem(row, prefix, with_cover)
    -- веб-строки (parseBookRow) несут статус текстом и доступ строкой —
    -- сводим к общим полям карточки: «весь текст»/«завершен» → завершена,
    -- «Цена 169 ₽» → price, «Свободный доступ» → бесплатно (price = 0)
    local is_finished = row.isFinished
    if is_finished == nil and row.status then
        local s = tostring(row.status)
        is_finished = (s == _("весь текст") or s == _("завершён") or s == _("завершен")) and true or nil
    end
    local price = row.price
    if price == nil and row.access then
        local digits = tostring(row.access):match("Цена%s*([%d%s]+)%s*₽")
        if digits then
            price = tonumber((digits:gsub("%s", "")))
        elseif tostring(row.access):find("Свободный доступ", 1, true) then
            price = 0
        end
    end
    local lib_work = {
        id = row.id,
        title = row.title,
        authorFIO = row.author or row.authorFIO,
        inLibraryState = row.inLibraryState,
        isFinished = is_finished,
        lastUpdateTime = row.lastUpdateTime or row.update_time,
        lastChapterProgress = row.lastChapterProgress,
        size = row.size,
        coverUrl = row.cover_url,
        price = price,
        isPurchased = row.isPurchased,
    }
    local work_id = tostring(row.id)
    return {
        text = (prefix or "") .. tostring(lib_work.title or row.id),
        card = self:cardForWork(lib_work, Storage:getWork(work_id), with_cover),
        callback = function()
            self:openSubmenu(lib_work.title or work_id, function()
                return self:buildLibraryWorkItems(lib_work)
            end)
        end,
    }
end

-- Список карточек книг с «Загрузить ещё» (страницы сайта отдают по ~20
-- книг). Вид — общий для всех списков сайта (претензия 2026-12-20:
-- «в любых списках книг»): «обложки» — с обложкой, «список» — та же
-- карточка БЕЗ обложки и без плейсхолдера; переключатель — в тулбаре окна.
local function buildRowListItems(rows, state, plugin)
    local items = {}
    if #rows == 0 then
        items[#items + 1] = infoItem(_("Список пуст."))
    end
    -- общий ключ сортировки списков сайта (тулбар «Сортировка»);
    -- «как на сервере» — порядок загрузки не трогается (у цикла это
    -- порядок книг в цикле, у подборки/автора — порядок страницы);
    -- витрина сайта (state.no_sort) списка не сортируется вовсе и
    -- сортировку не показывает — порядок отдаёт главная страница
    local sort_state = listSortState("row_list_sort", "default")
    if not (state and state.no_sort) then
        rows = sortListRows(rows, sort_state.key,
            sort_state.dir or listSortDefaultDir(sort_state.key == "default"
                and "title" or sort_state.key))
    end
    local with_cover = plugin:rowListView() == "cards"
    for _, row in ipairs(rows) do
        local prefix = ""
        if row.order then prefix = row.order .. ". " end
        items[#items + 1] = plugin:workRowCardItem(row, prefix, with_cover)
    end
    if state and state.next_page and state.load_more then
        items[#items + 1] = {
            text = T(_("Загрузить ещё (страница %1)"), (state.page or 1) + 1),
            -- load_more сам докачивает страницу, дописывает строки в свой
            -- список, обновляет state.next_page/state.page и перерисовывает меню
            callback = function()
                state.load_more()
            end,
        }
    end
    return items
end

-- ------------------------------------------------------------------
-- Поиск и каталог (страница /search, патч 0014)
-- ------------------------------------------------------------------

-- Справочники панели «Параметры поиска» /search — фиксированные наборы
-- сайта (живая страница 2026-12-26). Жанры — большой меняющийся каталог:
-- их список берётся с самой страницы поиска (parseSearchFilters).
local CATALOG_SORTINGS = {
    { value = "popular",  label = _("По популярности") },
    { value = "recent",   label = _("По дате обновления") },
    { value = "trending", label = _("Набирающие популярность") },
}
local CATALOG_FIELDS = {
    { value = "any",             label = _("По всем полям") },
    { value = "author",          label = _("Автор") },
    { value = "original-author", label = _("Автор оригинала") },
    { value = "translator",      label = _("Переводчик") },
    { value = "reciter",         label = _("Чтец") },
}
local CATALOG_FORMATS = {
    { value = "any",       label = _("Электронная и аудио") },
    { value = "ebook",     label = _("Электронная книга") },
    { value = "audiobook", label = _("Аудиокнига") },
}
local CATALOG_WORK_FORMS = {
    { value = "novel",       label = _("Роман") },
    { value = "tale",        label = _("Повесть") },
    { value = "story",       label = _("Рассказ") },
    { value = "story-book",  label = _("Сборник рассказов") },
    { value = "poetry",      label = _("Сборник поэзии") },
    { value = "translation", label = _("Перевод") },
}

-- label записи справочника по value (nil, если неизвестно).
local function catalogEntryLabel(entries, value)
    for _index, entry in ipairs(entries) do
        if entry.value == value then return entry.label end
    end
    return nil
end

-- Названия выбранных жанров: слаги → заголовки из панели страницы.
local function catalogGenreTitles(state)
    local by_slug = {}
    if state.panel then
        for _index, g in ipairs(state.panel.genres or {}) do
            by_slug[g.slug] = g.title
        end
    end
    local titles = {}
    for _index, slug in ipairs(state.filters.genres or {}) do
        titles[#titles + 1] = by_slug[slug] or slug
    end
    return table.concat(titles, ", ")
end

-- Диалог запроса универсального поиска: общий для всех вкладок (сайт
-- держит одну строку запроса над вкладками), хранится в Storage
-- («site_search_query»). on_done(query) — после закрытия диалога.
function AuthorToday:editSearchQuery(on_done)
    showInputDialog(_("Запрос поиска"),
        Storage:read("site_search_query") or "",
        "пусто — вся выдача вкладки; либо название / автор / тема", nil,
        function(value)
        local query = ATUtils.trim(value or "")
        Storage:write("site_search_query", query)
        if on_done then on_done(query) end
    end)
end

-- Диалог тэгов поиска (вкладки сайта с select2-тэгами: произведений,
-- обсуждений, иллюстраций, подборок): строка через запятую, до 5 —
-- подсказка сайта «До 5 тэгов через запятую…». Значения в
-- state.filters.tags — список строк; on_done() — после сохранения.
function AuthorToday:editSearchTags(state, on_done)
    showInputDialog(_("Тэги (до 5, через запятую)"),
        table.concat(state.filters.tags or {}, ", "),
        "тэги с сайта, например: фэнтези, попаданцы", nil,
        function(value)
        local tags = {}
        for raw in (value or ""):gmatch("[^,]+") do
            local tag = ATUtils.trim(raw)
            if tag ~= "" then tags[#tags + 1] = tag end
        end
        if #tags > 5 then
            showInfo(_("Сайт принимает не более пяти тэгов"), 6)
            return
        end
        state.filters.tags = (#tags > 0) and tags or nil
        if on_done then on_done() end
    end)
end

--[[
Поиск, скрещённый с каталогом (страница https://author.today/search?
category=works, живая проверка 2026-12-26). Один экран вместо двух:
пустой запрос — весь каталог сайта (сотни страниц, «Очистить» у сайта
ведёт на тот же адрес), непустой — поиск; панель «Параметры поиска»
фильтрует GET-параметрами: field (по всем полям/автор/автор оригинала/
переводчик/чтец), format (электронная/аудио), forms (роман/повесть/
рассказ/сборники/перевод — несколько), genre (слаги, до 3 — каталог
жанров идёт в самой странице), finished=true (только завершённые),
sorting (popular/recent/trending — сайтская сортировка вместо локальной
пересортировки: тулбарной «Сортировки» тут больше нет), page. Фильтры
хранятся в Storage («site_catalog_filters») и переживают сеанс. Тулбар:
«Фильтры» в центре (где у списков «Сортировка»; подпись «Фильтры (N)»
при активных), «Вид» справа; «Загрузить ещё» — пагинация сайта (~30
работ на страницу, rel="next").
]]
--[[
Поиск, скрещённый с каталогом (патч 0014, страница https://author.today/
search?category=works): с патча 0060 вкладка «Произведения» рисуется тем
же каркасом, что и остальные вкладки единого поиска — openSearchEntity
(см. «Универсальный поиск «как витрина»»): пустой q — весь каталог,
непустой — поиск; GET-параметры панели и дефолты — в getSiteSearchPage;
карточки с обложками («Вид» справа), окно «Фильтры произведений»
(buildCatalogFilterItems), фильтры в Storage («site_catalog_filters»),
строка запроса — первая строка списка.
]]

-- Окно «Фильтры каталога» (из центра тулбара, где у списков «Сортировка»):
-- тэги (ввод через запятую, до 5 — как на сайте), сайтская сортировка,
-- жанры (до 3, каталог из панели страницы), форма, формат, поле поиска,
-- завершённость, сброс. Выбор — тот же приём, что у радио-окон: значение
-- в filters, затем applySearchFilters (popMenu + refreshMenu).
function AuthorToday:buildCatalogFilterItems(state)
    local filters = state.filters
    local items = {}

    -- Тэги — первое поле панели сайта («До 5 тэгов через запятую…»);
    -- значения текстовые, сервер принимает кириллицу (проверено
    -- 2026-12-26: tags=фэнтези отражается в select-панели).
    items[#items + 1] = {
        text = #(filters.tags or {}) > 0
            and T(_("Тэги: %1"), table.concat(filters.tags, ", "))
            or _("Тэги: нет"),
        callback = function()
            self:editSearchTags(state, function()
                self:applySearchFilters(state, 1)
            end)
        end,
    }

    items[#items + 1] = {
        text = T(_("Сортировка: %1"), catalogEntryLabel(CATALOG_SORTINGS,
            filters.sorting or "popular")),
        callback = function()
            self:openSubmenu(_("Сортировка каталога"), function()
                return self:radioItems(CATALOG_SORTINGS,
                    filters.sorting or "popular",
                    function(value)
                        filters.sorting = (value ~= "popular") and value or nil
                    end,
                    function()
                        self:applySearchFilters(state, 2)
                    end)
            end)
        end,
    }

    local genres = catalogGenreTitles(state)
    items[#items + 1] = {
        text = T(_("Жанр: %1"), genres ~= "" and genres or _("любой")),
        callback = function()
            self:openSubmenu(_("Жанр каталога"), function()
                return self:buildCatalogGenreItems(state)
            end)
        end,
    }

    local form_labels = {}
    for _index, value in ipairs(filters.forms or {}) do
        local label = catalogEntryLabel(CATALOG_WORK_FORMS, value)
        if label then form_labels[#form_labels + 1] = label end
    end
    items[#items + 1] = {
        text = T(_("Форма: %1"),
            #form_labels > 0 and table.concat(form_labels, ", ")
                or _("любая")),
        callback = function()
            self:openSubmenu(_("Форма произведения"), function()
                return self:radioItems(CATALOG_WORK_FORMS,
                    filters.forms and filters.forms[1],
                    function(value)
                        filters.forms = { value }
                    end,
                    function()
                        self:applySearchFilters(state, 2)
                    end)
            end)
        end,
    }

    items[#items + 1] = {
        text = T(_("Формат: %1"), catalogEntryLabel(CATALOG_FORMATS,
            filters.format or "any")),
        callback = function()
            self:openSubmenu(_("Формат произведения"), function()
                return self:radioItems(CATALOG_FORMATS,
                    filters.format or "any",
                    function(value)
                        filters.format = (value ~= "any") and value or nil
                    end,
                    function()
                        self:applySearchFilters(state, 2)
                    end)
            end)
        end,
    }

    items[#items + 1] = {
        text = T(_("Поле поиска: %1"), catalogEntryLabel(CATALOG_FIELDS,
            filters.field or "any")),
        callback = function()
            self:openSubmenu(_("Поле поиска"), function()
                return self:radioItems(CATALOG_FIELDS,
                    filters.field or "any",
                    function(value)
                        filters.field = (value ~= "any") and value or nil
                    end,
                    function()
                        self:applySearchFilters(state, 2)
                    end)
            end)
        end,
    }

    items[#items + 1] = {
        text = filters.finished
            and _("Только завершённые: да")
            or _("Только завершённые: нет"),
        callback = function()
            filters.finished = not filters.finished or nil
            self:applySearchFilters(state)
        end,
    }

    items[#items + 1] = {
        text = _("Сбросить фильтры"),
        callback = function()
            state.filters = {}
            self:applySearchFilters(state)
        end,
    }

    return items
end

-- Жанры каталога из панели последней страницы поиска: «Любой» сбрасывает,
-- тап по жанру переключает его (множественный выбор, сайт принимает до 3);
-- поджанры отбиваются отступом, родители — как есть.
function AuthorToday:buildCatalogGenreItems(state)
    local filters = state.filters
    local items = {}
    local function genreIndex(slug)
        for _index, value in ipairs(filters.genres or {}) do
            if value == slug then return _index end
        end
        return nil
    end
    items[#items + 1] = {
        text = #(filters.genres or {}) == 0
            and "●  " .. _("Любой жанр") or "     " .. _("Любой жанр"),
        callback = function()
            filters.genres = nil
            self:applySearchFilters(state, 2)
        end,
    }
    local options = state.panel and state.panel.genres or {}
    if #options == 0 then
        items[#items + 1] = infoItem(
            _("Каталог жанров не получен — откройте каталог ещё раз."))
        return items
    end
    for _index, genre in ipairs(options) do
        local selected = genreIndex(genre.slug) ~= nil
        items[#items + 1] = {
            text = (selected and "●  " or (genre.is_parent and "" or "  "))
                .. genre.title,
            callback = function()
                local at = genreIndex(genre.slug)
                if at then
                    table.remove(filters.genres, at)
                    if #filters.genres == 0 then filters.genres = nil end
                else
                    if #(filters.genres or {}) >= 3 then
                        showInfo(_("Сайт принимает не более трёх жанров"), 6)
                        return
                    end
                    filters.genres = filters.genres or {}
                    filters.genres[#filters.genres + 1] = genre.slug
                end
                self:applySearchFilters(state, 2) -- из окна жанров на список
            end,
        }
    end
    return items
end

-- ------------------------------------------------------------------
-- Универсальный поиск «как витрина» (вкладки сущностей, патч 0060)
-- ------------------------------------------------------------------

--[[
Сайт перекроил поиск (живая страница https://author.today/search от
2026-12-26): он стал универсальным — справа вкладки сущностей «Все /
Авторы / Произведения / Обсуждения / Иллюстрации / Подборки»
(category=all|authors|works|posts|arts|collections), у каждой вкладки
своя панель «Параметры поиска» и свой список. В приложении — ОДИН поиск
«на манер витрины» (0013): уровень вкладок — строка на вкладку сайта в
порядке сайта, общий запрос — тулбарной кнопкой в центре (где у витрины
«чьи книги»), хранится в Storage («site_search_query»); все пять вкладок
рисует один каркас openSearchEntity (строка запроса — первая строка
каждого списка, «Фильтры (N)» в центре, «Загрузить ещё» — пагинация
сайта). «Произведения» — та же вкладка с карточками книг и окном
«Фильтры произведений» (0014: жанры/форма/формат/поле/завершённость,
фильтры в «site_catalog_filters»); «Все» — секции-счётчики сайта
(«Авторы · 9996 … показать всех»), тап открывает соответствующую вкладку;
у остальных вкладок строки-сущности и своё окно фильтров, фильтры
хранятся в Storage («site_search_filters» под-таблицей по категории).
]]

-- Вкладки поиска в порядке сайта (nav панели «Параметры поиска»).
local SEARCH_TABS = {
    { category = "all",         label = _("Все") },
    { category = "authors",     label = _("Авторы") },
    { category = "works",       label = _("Произведения") },
    { category = "posts",       label = _("Обсуждения") },
    { category = "arts",        label = _("Иллюстрации") },
    { category = "collections", label = _("Подборки") },
}

-- Заголовки списков вкладок — h1 страниц сайта (один поиск: «Произведения»
-- — та же вкладка, что и остальные, титул сайта «Поиск произведений»).
local SEARCH_CATEGORY_TITLES = {
    all = _("Поиск по сайту"),
    authors = _("Поиск авторов"),
    works = _("Поиск произведений"),
    posts = _("Поиск записей в блогах"),
    arts = _("Поиск иллюстраций"),
    collections = _("Поиск подборок"),
}

-- Окна фильтров вкладок (внутри — параметры панели сайта этой вкладки).
local SEARCH_FILTER_TITLES = {
    authors = _("Фильтры авторов"),
    works = _("Фильтры произведений"),
    posts = _("Фильтры обсуждений"),
    arts = _("Фильтры иллюстраций"),
    collections = _("Фильтры подборок"),
}

-- Сортировки вкладок — порядок и подписи сайта; дефолт — первый в списке
-- (у сайта это выбранный option пустой панели). У обсуждений дефолт
-- «По дате публикации», у остальных — «По популярности» (проверено
-- живыми страницами 2026-12-26).
local SEARCH_SORTINGS = {
    authors     = { { value = "popular", label = _("По популярности") },
                    { value = "recent",  label = _("По дате регистрации") } },
    posts       = { { value = "recent",  label = _("По дате публикации") },
                    { value = "popular", label = _("По популярности") } },
    arts        = { { value = "popular", label = _("По популярности") },
                    { value = "recent",  label = _("По дате публикации") } },
    collections = { { value = "popular", label = _("По популярности") },
                    { value = "recent",  label = _("По дате обновления") } },
}

-- Пол автора (панель вкладки «Авторы»).
local SEARCH_SEX = {
    { value = "any",    label = _("Любой") },
    { value = "female", label = _("Женский") },
    { value = "male",   label = _("Мужской") },
}

-- Тип обсуждений (панель вкладки «Обсуждения»; темы — из панели страницы).
local SEARCH_KINDS = {
    { value = "all",     label = _("Все") },
    { value = "reviews", label = _("Рецензии") },
    { value = "blogs",   label = _("Записи в блогах") },
}

-- Фильтры вкладки — под-таблица «site_search_filters» по категории;
-- у «Произведений» — прежний ключ «site_catalog_filters» (патч 0014,
-- чтобы сохранённые фильтры пережили объединение экранов).
function AuthorToday:searchFiltersFor(category)
    if category == "works" then
        return Storage:read("site_catalog_filters") or {}
    end
    local all = Storage:read("site_search_filters") or {}
    return all[category] or {}
end

local function saveSearchFilters(category, filters)
    if category == "works" then
        Storage:write("site_catalog_filters", filters)
        return
    end
    local all = Storage:read("site_search_filters") or {}
    all[category] = filters
    Storage:write("site_search_filters", all)
end

-- Строки вкладки из разбора страницы (по категории).
local function searchRows(category, tab)
    if category == "authors" then return tab.authors or {}
    elseif category == "posts" then return tab.posts or {}
    elseif category == "arts" then return tab.arts or {}
    elseif category == "collections" then return tab.collections or {} end
    return {}
end

-- Текст «занят» для вкладок поиска: с запросом — поиск «…», без запроса —
-- загрузка вкладки.
local function searchBusyText(category, query)
    return query ~= ""
        and T(_("Author.Today: поиск «%1»…"), query)
        or T(_("Author.Today: загрузка: %1"), SEARCH_CATEGORY_TITLES[category])
end

-- Загрузить страницу вкладки единого поиска: «Произведения» — клиент
-- поиска-каталога (карточки + справочники панели), остальные вкладки —
-- getSiteSearchTab; единый ответ { ok, rows, panel, next_page }.
function AuthorToday:searchFetch(category, query, page, filters)
    if category == "works" then
        local result = Client:getSiteSearchPage(query, page, filters)
        if not result.ok then return result end
        return { ok = true, rows = result.search.works or {},
            panel = result.filters, next_page = result.search.next_page }
    end
    local result = Client:getSiteSearchTab(category, query, page, filters)
    if not result.ok then return result end
    return { ok = true, rows = searchRows(category, result.tab),
        panel = result.tab, next_page = result.tab.next_page }
end

-- Текст строки автора: имя + точные числа из подсказок карточки сайта.
local function searchAuthorText(row)
    local parts = { row.name }
    if row.subscribers then
        parts[#parts + 1] = T(_("подписчики: %1"), row.subscribers)
    end
    if row.works then
        parts[#parts + 1] = T(_("работ: %1"), row.works)
    end
    return table.concat(parts, " · ")
end

-- Текст строки обсуждения: заголовок — автор · тема · рейтинг · комм.
local function searchPostText(row)
    local text = clipText(row.title ~= "" and row.title
        or _("(без названия)"), 60)
    if row.author_name ~= "" then
        text = T(_("%1 — %2"), text, row.author_name)
    end
    if row.category ~= "" then
        text = T(_("%1 · %2"), text, row.category)
    end
    if row.rating then
        text = T(_("%1 · %2"), text, row.rating)
    end
    if row.comments then
        text = T(_("%1 · %2"), text, T(_("%1 комм."), row.comments))
    end
    return text
end

-- Текст строки иллюстрации: заголовок — автор · просмотры/нравится/комм.
local function searchArtText(row)
    local text = clipText(row.title ~= "" and row.title
        or _("(без названия)"), 60)
    if row.author_name ~= "" then
        text = T(_("%1 — %2"), text, row.author_name)
    end
    local stats = {}
    if row.views ~= "" then
        stats[#stats + 1] = T(_("просмотры: %1"), row.views)
    end
    if row.likes ~= "" then
        stats[#stats + 1] = T(_("нравится: %1"), row.likes)
    end
    if row.comments then
        stats[#stats + 1] = T(_("%1 комм."), row.comments)
    end
    if #stats > 0 then
        text = T(_("%1 · %2"), text, table.concat(stats, " · "))
    end
    return text
end

-- Сводка иллюстрации для окна по тапу: картинку вкладка не показывает
-- (в приложении нет просмотра изображений сайта) — все данные + адрес.
local function searchArtInfo(row)
    return T(_("Иллюстрация %1\n%2\n\nАвтор: %3\nПросмотры: %4 · нравится: %5 · комментарии: %6\n\nСтраница: https://author.today/art/%1"),
        tostring(row.id), row.title ~= "" and row.title or _("без названия"),
        row.author_name ~= "" and row.author_name or _("неизвестный автор"),
        row.views ~= "" and row.views or "—",
        row.likes ~= "" and row.likes or "—",
        row.comments or "0")
end

-- Текст строки подборки: заголовок — автор · работ.
local function searchCollectionText(row)
    local text = T(_("%1 — %2"), row.title,
        row.author_name ~= "" and row.author_name or _("без автора"))
    if row.works then
        text = T(_("%1 · работ: %2"), text, row.works)
    end
    return text
end

-- Уровень вкладок поиска: одна строка — одна вкладка сайта, порядок сайта.
function AuthorToday:openSiteSearchTabs()
    self:openSubmenu(_("Поиск"), function()
        local items = {}
        for _index, tab in ipairs(SEARCH_TABS) do
            items[#items + 1] = {
                text = tab.label,
                callback = function()
                    self:openSearchTab(tab.category)
                end,
            }
        end
        return items
    end, {
        sort = {
            -- подпись читается при отрисовке: после диалога достаточно
            -- refreshMenu (запрос общий, хранится в Storage)
            text = function()
                local query = Storage:read("site_search_query") or ""
                return query ~= "" and T(_("Запрос: %1"), clipText(query, 40))
                    or _("Запрос: …")
            end,
            callback = function()
                self:editSearchQuery(function()
                    self:refreshMenu()
                end)
            end,
        },
    })
end

-- Открыть вкладку поиска: «Все» — секции-счётчики, остальные — один
-- каркас openSearchEntity («Произведения» отличается только карточками
-- и окном фильтров каталога внутри).
function AuthorToday:openSearchTab(category)
    if category == "all" then
        return self:openSearchAll()
    end
    return self:openSearchEntity(category)
end

-- Вкладка «Все»: секции-сводки сайта (название · счётчик, ссылка «показать
-- всех» ведёт на вкладку) — тап открывает соответствующую вкладку. Панели
-- фильтров у вкладки нет, пагинации тоже — сайт отдаёт сводку.
function AuthorToday:openSearchAll()
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка поиска…"))
        local result = Client:getSiteSearchTab("all",
            Storage:read("site_search_query") or "")
        Trapper:reset()
        if not result.ok then
            showError(result.error, 6)
            return
        end
        local sections = result.tab.sections or {}
        if #sections == 0 then
            showError(_("Ничего не найдено: сайт не отдал ни одной секции"), 6)
            return
        end
        self:openSubmenu(SEARCH_CATEGORY_TITLES.all, function()
            local items = {}
            for _index, section in ipairs(sections) do
                items[#items + 1] = {
                    text = T(_("%1 · %2"), section.title, section.count),
                    callback = function()
                        self:openSearchTab(section.category)
                    end,
                }
            end
            return items
        end)
    end)
end

-- Вкладка единого поиска (works/authors/posts/arts/collections): один
-- каркас для всех — строки в порядке сайта (state.no_sort), «Загрузить
-- ещё» — пагинация сайта (rel=next), строка запроса — первая строка
-- списка, тулбар: центр — «Фильтры»/«Фильтры (N)» (окно параметров
-- вкладки). У «Произведений» справа — «Вид» (карточки с обложками —
-- прежняя раскладка 0014), у остальных тулбарных кнопок нет.
function AuthorToday:openSearchEntity(category)
    local state = {
        category = category,
        query = Storage:read("site_search_query") or "",
        filters = self:searchFiltersFor(category),
        rows = {},
        page = 1,
        next_page = nil,
        panel = nil,
        _filters_btn = nil,
        load_more = nil,
        no_sort = true, -- порядок выдачи сайта не трогается
    }
    local function fetch_page(page, on_done)
        networkJob(function()
            Trapper:info(searchBusyText(category, state.query))
            local result = self:searchFetch(category, state.query, page,
                state.filters)
            Trapper:reset()
            if not result.ok then
                showError(result.error, 6)
                return
            end
            if page == 1 then
                state.rows = result.rows
                state.panel = result.panel
            else
                for _index, row in ipairs(result.rows) do
                    state.rows[#state.rows + 1] = row
                end
            end
            state.next_page = result.next_page
            state.page = page
            if on_done then on_done() end
        end)
    end
    state.fetch_page = fetch_page
    state.load_more = function()
        fetch_page((state.page or 1) + 1, function()
            self:refreshMenu()
        end)
    end
    fetch_page(1, function()
        state._filters_btn = {
            text = self:searchFiltersButtonText(state),
            callback = function()
                self:openSubmenu(SEARCH_FILTER_TITLES[category], function()
                    return self:buildSearchFilterItems(state)
                end)
            end,
        }
        local opts = {
            sort = state._filters_btn,
        }
        if category == "works" then
            -- карточки с обложками (когда выбран вид «карточки»): пул —
            -- один на уровень стека, дозагрузка байтов обложек — ATCovers
            opts.toggle = self:rowListToggle()
            opts.card_page_pool = {}
            opts.card_page_fetch = function(card)
                return ATCovers.fetch_card(card)
            end
        end
        self:openSubmenu(SEARCH_CATEGORY_TITLES[category], function()
            return self:buildSearchEntityItems(state)
        end, opts)
    end)
end

-- Число активных фильтров вкладки (для подписи «Фильтры (N)»); у
-- «Произведений» — прежний подсчёт каталога (жанры и формы — по одному
-- «пункту»).
local function searchFiltersCount(category, filters)
    local n = 0
    if category == "works" then
        if #(filters.genres or {}) > 0 then n = n + 1 end
        if #(filters.forms or {}) > 0 then n = n + 1 end
        if #(filters.tags or {}) > 0 then n = n + 1 end
        if filters.format and filters.format ~= "any" then n = n + 1 end
        if filters.field and filters.field ~= "any" then n = n + 1 end
        if filters.finished then n = n + 1 end
        if filters.sorting and filters.sorting ~= "popular" then n = n + 1 end
    elseif category == "authors" then
        if filters.sex and filters.sex ~= "any" then n = n + 1 end
        if filters.sorting then n = n + 1 end
    elseif category == "posts" then
        if filters.kind and filters.kind ~= "all" then n = n + 1 end
        if #(filters.categories or {}) > 0 then n = n + 1 end
        if #(filters.tags or {}) > 0 then n = n + 1 end
        if filters.sorting then n = n + 1 end
    elseif category == "arts" then
        if #(filters.tags or {}) > 0 then n = n + 1 end
        if filters.own then n = n + 1 end
        if filters.sorting then n = n + 1 end
    elseif category == "collections" then
        if #(filters.tags or {}) > 0 then n = n + 1 end
        if filters.sorting then n = n + 1 end
    end
    return n
end

-- Подпись тулбарной кнопки фильтров вкладки.
function AuthorToday:searchFiltersButtonText(state)
    local count = searchFiltersCount(state.category, state.filters)
    if count > 0 then return T(_("Фильтры (%1)"), count) end
    return _("Фильтры")
end

-- Строка активных фильтров вкладки для первой строки списка («Фильтры: …»).
local function searchFiltersLabel(state)
    local category = state.category
    local filters = state.filters or {}
    local parts = {}
    local function sorting_part(entries)
        if filters.sorting then
            parts[#parts + 1] = T(_("сортировка: %1"),
                catalogEntryLabel(entries, filters.sorting) or filters.sorting)
        end
    end
    local function tags_part()
        if #(filters.tags or {}) > 0 then
            parts[#parts + 1] = T(_("тэги: %1"),
                table.concat(filters.tags, ", "))
        end
    end
    if category == "works" then
        local genres = catalogGenreTitles(state)
        if genres ~= "" then
            parts[#parts + 1] = T(_("жанр: %1"), genres)
        end
        local forms = {}
        for _index, value in ipairs(filters.forms or {}) do
            local label = catalogEntryLabel(CATALOG_WORK_FORMS, value)
            if label then forms[#forms + 1] = label end
        end
        if #forms > 0 then
            parts[#parts + 1] = T(_("форма: %1"), table.concat(forms, ", "))
        end
        if filters.format and filters.format ~= "any" then
            parts[#parts + 1] = T(_("формат: %1"),
                catalogEntryLabel(CATALOG_FORMATS, filters.format)
                    or filters.format)
        end
        tags_part()
        if filters.field and filters.field ~= "any" then
            parts[#parts + 1] = T(_("поле: %1"),
                catalogEntryLabel(CATALOG_FIELDS, filters.field)
                    or filters.field)
        end
        if filters.finished then
            parts[#parts + 1] = _("только завершённые")
        end
        sorting_part(CATALOG_SORTINGS)
    elseif category == "authors" then
        if filters.sex and filters.sex ~= "any" then
            parts[#parts + 1] = T(_("пол: %1"),
                catalogEntryLabel(SEARCH_SEX, filters.sex) or filters.sex)
        end
        sorting_part(SEARCH_SORTINGS.authors)
    elseif category == "posts" then
        if filters.kind and filters.kind ~= "all" then
            parts[#parts + 1] = T(_("тип: %1"),
                catalogEntryLabel(SEARCH_KINDS, filters.kind) or filters.kind)
        end
        tags_part()
        local themes = {}
        if state.panel then
            for _index, entry in ipairs(state.panel.categories or {}) do
                for _i, value in ipairs(filters.categories or {}) do
                    if value == entry.value then
                        themes[#themes + 1] = entry.title
                    end
                end
            end
        end
        if #themes == 0 then
            for _index, value in ipairs(filters.categories or {}) do
                themes[#themes + 1] = value
            end
        end
        if #themes > 0 then
            parts[#parts + 1] = T(_("тема: %1"), table.concat(themes, ", "))
        end
        sorting_part(SEARCH_SORTINGS.posts)
    elseif category == "arts" then
        tags_part()
        if filters.own then
            parts[#parts + 1] = _("только авторские")
        end
        sorting_part(SEARCH_SORTINGS.arts)
    elseif category == "collections" then
        tags_part()
        sorting_part(SEARCH_SORTINGS.collections)
    end
    return table.concat(parts, " · ")
end

-- Применить фильтры вкладки: сохранить, перезагрузить выдачу с 1-й
-- страницы, закрыть окна фильтров (pops — сколько уровней поверх списка:
-- 1 из окна фильтров, 2 из под-окна параметра) и перерисовать список.
-- Единый приём для всех вкладок, включая «Произведения» (фильтры
-- сохраняются в «site_catalog_filters»).
function AuthorToday:applySearchFilters(state, pops)
    saveSearchFilters(state.category, state.filters)
    networkJob(function()
        Trapper:info(searchBusyText(state.category, state.query))
        local result = self:searchFetch(state.category, state.query, 1,
            state.filters)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 6)
            return
        end
        state.rows = result.rows
        state.panel = result.panel
        state.next_page = result.next_page
        state.page = 1
        state._filters_btn.text = self:searchFiltersButtonText(state)
        for _level = 1, (pops or 1) do
            self:popMenu() -- закрыть окно(а) фильтра поверх списка
        end
        self:refreshMenu() -- список, кнопка и строка фильтров — новые
    end)
end

-- Список вкладки: строка запроса (общий, как поле поиска сверху страницы
-- сайта; тап — диалог, выдача перезагружается), строка активных фильтров
-- (если есть), строки сущностей (тап — своё окно: карточки книг, автор,
-- обсуждение, сводка, подборка) + «Загрузить ещё».
function AuthorToday:buildSearchEntityItems(state)
    local items = {}
    local query = state.query or ""
    items[#items + 1] = {
        text = query ~= "" and T(_("Запрос: %1"), clipText(query, 40))
            or _("Запрос: не задан"),
        callback = function()
            self:editSearchQuery(function(new_query)
                state.query = new_query
                state.fetch_page(1, function()
                    self:refreshMenu()
                end)
            end)
        end,
    }
    local label = searchFiltersLabel(state)
    if label ~= "" then
        items[#items + 1] = infoItem(T(_("Фильтры: %1"), label))
    end
    if state.category == "works" then
        -- универсальные карточки прежнего поиска-каталога (0014): список
        -- или карточки с обложками по «Виду», «Загрузить ещё» — внутри
        for _index, item in ipairs(buildRowListItems(state.rows, state, self)) do
            items[#items + 1] = item
        end
        return items
    elseif state.category == "authors" then
        for _index, row in ipairs(state.rows) do
            items[#items + 1] = {
                text = searchAuthorText(row),
                callback = function()
                    self:openAuthorWindow(row.login)
                end,
            }
        end
    elseif state.category == "posts" then
        for _index, row in ipairs(state.rows) do
            items[#items + 1] = {
                text = searchPostText(row),
                callback = function()
                    self:openSearchPost(row)
                end,
            }
        end
    elseif state.category == "arts" then
        for _index, row in ipairs(state.rows) do
            items[#items + 1] = {
                text = searchArtText(row),
                callback = function()
                    showLongInfo(searchArtInfo(row))
                end,
            }
        end
    elseif state.category == "collections" then
        for _index, row in ipairs(state.rows) do
            items[#items + 1] = {
                text = searchCollectionText(row),
                callback = function()
                    self:openCollectionWindow(row.id)
                end,
            }
        end
    end
    if state.next_page and state.load_more then
        items[#items + 1] = {
            text = _("Загрузить ещё"),
            callback = state.load_more,
        }
    end
    return items
end

-- Окно чтения записи/рецензии из поиска: /post/{id} у записей, /review/{id}
-- у рецензий — разметка страниц одинакова (fr-view rich-content), разбор
-- один (parsePostPage). Если страница не скачалась — анонс из строки
-- списка, иначе сообщение об ошибке (как у уведомлений-постов).
function AuthorToday:openSearchPost(post)
    networkJob(function()
        local result = Client:fetchPostText(post.id, post.kind)
        Trapper:reset()
        if result.ok then
            local lines = { (result.title and result.title ~= "")
                and result.title or post.title }
            if #result.paragraphs > 0 then
                lines[#lines + 1] = ""
                for _index, para in ipairs(result.paragraphs) do
                    lines[#lines + 1] = para
                    lines[#lines + 1] = ""
                end
            end
            showLongInfo(table.concat(lines, "\n"))
        elseif post.excerpt and post.excerpt ~= "" then
            showLongInfo((post.title or "") .. "\n\n" .. post.excerpt)
        else
            showError(result.error, 6)
        end
    end)
end

-- Окно «Фильтры» вкладки — параметры панели сайта этой вкладки; каждый
-- параметр — своё под-окно (radioItems, выбор → applySearchFilters),
-- тэги — ввод через запятую (до 5), в конце — сброс. Порядок пунктов —
-- как в панели сайта. У «Произведений» — прежнее окно каталога (0014):
-- тэги, сортировка, жанры (до 3, каталог из панели), форма, формат,
-- поле поиска, завершённость, сброс.
function AuthorToday:buildSearchFilterItems(state)
    if state.category == "works" then
        return self:buildCatalogFilterItems(state)
    end
    local category = state.category
    local filters = state.filters
    local items = {}

    if category == "authors" then
        items[#items + 1] = {
            text = T(_("Пол: %1"), catalogEntryLabel(SEARCH_SEX,
                filters.sex or "any")),
            callback = function()
                self:openSubmenu(_("Пол автора"), function()
                    return self:radioItems(SEARCH_SEX, filters.sex or "any",
                        function(value)
                            filters.sex = (value ~= "any") and value or nil
                        end,
                        function()
                            self:applySearchFilters(state, 2)
                        end)
                end)
            end,
        }
    end

    if category == "posts" then
        items[#items + 1] = {
            text = T(_("Тип: %1"), catalogEntryLabel(SEARCH_KINDS,
                filters.kind or "all")),
            callback = function()
                self:openSubmenu(_("Тип обсуждений"), function()
                    return self:radioItems(SEARCH_KINDS, filters.kind or "all",
                        function(value)
                            filters.kind = (value ~= "all") and value or nil
                        end,
                        function()
                            self:applySearchFilters(state, 2)
                        end)
                end)
            end,
        }
    end

    if category == "posts" or category == "arts"
        or category == "collections" then
        items[#items + 1] = {
            text = #(filters.tags or {}) > 0
                and T(_("Тэги: %1"), table.concat(filters.tags, ", "))
                or _("Тэги: нет"),
            callback = function()
                self:editSearchTags(state, function()
                    self:applySearchFilters(state, 1)
                end)
            end,
        }
    end

    if category == "posts" then
        local themes = {}
        for _index, value in ipairs(filters.categories or {}) do
            local label = nil
            if state.panel then
                for _i, entry in ipairs(state.panel.categories or {}) do
                    if entry.value == value then label = entry.title end
                end
            end
            themes[#themes + 1] = label or value
        end
        items[#items + 1] = {
            text = #themes > 0 and T(_("Тема: %1"), table.concat(themes, ", "))
                or _("Тема: все"),
            callback = function()
                self:openSubmenu(_("Тема обсуждений"), function()
                    return self:buildSearchCategoryItems(state)
                end)
            end,
        }
    end

    if category == "arts" then
        items[#items + 1] = {
            text = filters.own
                and _("Только авторские: да")
                or _("Только авторские: нет"),
            callback = function()
                filters.own = not filters.own or nil
                self:applySearchFilters(state)
            end,
        }
    end

    if SEARCH_SORTINGS[category] then
        items[#items + 1] = {
            text = T(_("Сортировка: %1"), catalogEntryLabel(
                SEARCH_SORTINGS[category],
                filters.sorting or SEARCH_SORTINGS[category][1].value)),
            callback = function()
                self:openSubmenu(_("Сортировка"), function()
                    return self:radioItems(SEARCH_SORTINGS[category],
                        filters.sorting
                            or SEARCH_SORTINGS[category][1].value,
                        function(value)
                            -- дефолт (первый в списке сайта) в filters
                            -- не хранится — он и так не идёт в URL
                            filters.sorting =
                                (value ~= SEARCH_SORTINGS[category][1].value)
                                and value or nil
                        end,
                        function()
                            self:applySearchFilters(state, 2)
                        end)
                end)
            end,
        }
    end

    items[#items + 1] = {
        text = _("Сбросить фильтры"),
        callback = function()
            state.filters = {}
            self:applySearchFilters(state)
        end,
    }

    return items
end

-- Темы обсуждений из панели страницы (числовые id, мультивыбор без
-- ограничения сайта): «Все темы» сбрасывает, тап по теме переключает её
-- (выбранные помечаются ●) — тот же приём, что у жанров каталога.
function AuthorToday:buildSearchCategoryItems(state)
    local filters = state.filters
    local items = {}
    local function categoryIndex(value)
        for _index, cat in ipairs(filters.categories or {}) do
            if cat == value then return _index end
        end
        return nil
    end
    items[#items + 1] = {
        text = #(filters.categories or {}) == 0
            and "●  " .. _("Все темы") or "     " .. _("Все темы"),
        callback = function()
            filters.categories = nil
            self:applySearchFilters(state, 2)
        end,
    }
    local options = state.panel and state.panel.categories or {}
    if #options == 0 then
        items[#items + 1] = infoItem(
            _("Справочник тем не получен — откройте вкладку ещё раз."))
        return items
    end
    for _index, entry in ipairs(options) do
        local selected = categoryIndex(entry.value) ~= nil
        items[#items + 1] = {
            text = (selected and "●  " or "     ") .. entry.title,
            callback = function()
                local at = categoryIndex(entry.value)
                if at then
                    table.remove(filters.categories, at)
                    if #filters.categories == 0 then filters.categories = nil end
                else
                    filters.categories = filters.categories or {}
                    filters.categories[#filters.categories + 1] = entry.value
                end
                self:applySearchFilters(state, 2) -- из окна тем на список
            end,
        }
    end
    return items
end

-- ------------------------------------------------------------------
-- Витрина сайта (главная author.today, патч 0013)
-- ------------------------------------------------------------------

--[[
Витрина главной author.today «на наш манер»: список групп — «Популярное»,
«Горячие новинки», «Последние обновления», … — каждая группа отдельным
списком карточек, порядок группы ровно как отдал сайт (никаких
сортировок: тулбарной «Сортировки» нет ни на уровне групп, ни в списках).
В центре тулбара — там, где у списков стоит «Сортировка», — переключатель
витрины сайта: «Мои предпочтения» / «Все книги» (у сайта это вкладки над
группами). «Мои предпочтения» = адрес "/" — сервер сам фильтрует группы по
настройкам аккаунта («Настроить мои предпочтения» на сайте: любимые/
нелюбимые жанры); «Все книги» = "/?view=all". JS-секции сайта (спонсоры
«Ожидают вашего внимания», «Персональные рекомендации», «Вы
интересовались») в статическом HTML пусты — в витрину не попадают.
]]

-- Подпись активной вкладки витрины.
function AuthorToday:showcaseViewLabel(view)
    for _, v in ipairs(SHOWCASE_VIEWS) do
        if v.view == view then return v.label end
    end
    return SHOWCASE_VIEWS[1].label
end

-- Загрузить витрину вкладкой view и нарисовать уровень групп.
-- Таблица состояния переживает перерисовки: build читает groups на момент
-- отрисовки, смена вкладки обновляет state и перерисовывает этот уровень.
function AuthorToday:openShowcase(view)
    view = view or "preferences"
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка витрины…"))
        local result = Client:getShowcasePage(view)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 6)
            return
        end
        local groups = result.showcase.groups or {}
        if #groups == 0 then
            showError(_("Витрина пуста: сайт не отдал ни одной группы"), 6)
            return
        end
        local state = {
            view = view,
            tabs = result.showcase.tabs,
            groups = groups,
            -- кнопка тулбара одна на уровень; текст мутируем при смене
            -- вкладки (koshim перерисовывает при refreshMenu)
            _sort_btn = nil,
        }
        state._sort_btn = state.tabs and {
            text = self:showcaseViewLabel(view),
            callback = function()
                self:openSubmenu(_("Витрина — чьи книги"), function()
                    return self:buildShowcaseViewItems(state)
                end)
            end,
        } or nil
        self:openSubmenu(_("Витрина сайта"), function()
            return self:buildShowcaseItems(state)
        end, {
            sort = state._sort_btn,
            card_page_pool = {},
        })
    end)
end

-- Пункты выбора вкладки («Мои предпочтения» / «Все книги») — окно из
-- центра тулбара витрины. Выбор грузит новую вкладку, обновляет state
-- (группы, активная подпись кнопки) и перерисовывает уровень групп.
function AuthorToday:buildShowcaseViewItems(state)
    local items = {}
    -- переменная цикла не «_»: внутри используется gettext-функция _()
    for _index, v in ipairs(SHOWCASE_VIEWS) do
        items[#items + 1] = {
            text = v.view == state.view
                and T(_("• %1"), v.label) or T(_("  %1"), v.label),
            callback = function()
                if v.view == state.view then
                    self:popMenu()
                    return
                end
                networkJob(function()
                    Trapper:info(_("Author.Today: загрузка витрины…"))
                    local result = Client:getShowcasePage(v.view)
                    Trapper:reset()
                    if not result.ok then
                        showError(result.error, 6)
                        return
                    end
                    state.view = v.view
                    state.tabs = result.showcase.tabs
                    state.groups = result.showcase.groups or {}
                    if state._sort_btn then
                        state._sort_btn.text = self:showcaseViewLabel(v.view)
                    end
                    self:popMenu()      -- закрыть окно выбора вкладки
                    self:refreshMenu()  -- группы и подпись кнопки — новые
                end)
            end,
        }
    end
    return items
end

-- Уровень групп витрины: одна строка — одна группа сайта, порядок сайта.
-- Переменная цикла не «_»: внутри используется gettext-функция _().
function AuthorToday:buildShowcaseItems(state)
    local items = {}
    for _index, group in ipairs(state.groups) do
        items[#items + 1] = {
            text = T(_("%1 (%2)"), group.title, #group.works),
            callback = function()
                self:openShowcaseGroup(group)
            end,
        }
    end
    return items
end

-- Группа витрины — отдельный список карточек в порядке сайта: та же
-- раскладка, что у списков книг, но без «Сортировки» (state.no_sort).
function AuthorToday:openShowcaseGroup(group)
    self:openSubmenu(group.title, function()
        return buildRowListItems(group.works, { no_sort = true }, self)
    end, {
        toggle = self:rowListToggle(),
        card_page_pool = {},
        card_page_fetch = function(card)
            return ATCovers.fetch_card(card)
        end,
    })
end

-- ------------------------------------------------------------------
-- Поиск по сайту
-- ------------------------------------------------------------------

-- Логин текущего пользователя для адресов /u/{login}/… (public pages).
-- В cookie-режиме он уже в user_name; в токен-режиме сохраняется как
-- user_login при входе/проверке (getCurrentUser → _saveUserInfo).
function AuthorToday:ownSiteLogin()
    local login = Storage:read("user_login")
    if login and login ~= "" then return login end
    if Storage:read("web_mode") then
        local name = Storage:read("user_name")
        if name and name ~= "" then return name end
    end
    local auth = Client:ensureAuth()
    if auth.ok and auth.user and auth.user.login and auth.user.login ~= "" then
        return auth.user.login
    end
    return nil
end

-- ------------------------------------------------------------------
-- «О книге»: страница книги
-- ------------------------------------------------------------------

-- Открытие страницы книги: свежие данные (API + публичная страница +
-- статистика чтения). Страница книги и статистика публичны — работают
-- и в cookie-режиме; details доступен при рабочем токене API.
function AuthorToday:openBookInfoPage(lib_work)
    local work_id = tostring(lib_work.id)
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка страницы книги…"))
        local info = {
            work_id = work_id,
            lib_work = lib_work,
            view = enrichWork(lib_work),
        }
        local details_result = Client:getWorkDetails(work_id)
        if details_result.ok then info.details = details_result.details end
        local web_result = Client:getWorkWebPage(work_id)
        if web_result.ok then info.web = web_result.web end
        local stats_result = Client:getWorkStats(work_id)
        if stats_result.ok then info.stats = stats_result.stats end
        Trapper:reset()
        if not info.details and not info.web then
            showError(details_result.error or web_result.error
                or "Не удалось получить данные книги", 7)
            return
        end
        local title = (info.details and info.details.title)
            or (info.web and info.web.title)
            or lib_work.title or work_id
        self:openSubmenu(T(_("О книге — %1"), title), function()
            return self:buildBookInfoItems(info)
        end, {
            -- шапка окна — карточка с обложкой: байты докачиваются в пул
            -- страницы тем же механизмом, что у списков в виде «карточки»
            card_page_pool = {},
            card_page_fetch = function(card)
                return ATCovers.fetch_card(card)
            end,
        })
    end)
end

-- Строка сводки: соединяет непустые значения через « • ». Принимает
-- значения параметрами (а не таблицей): nil-«дыры» в конструкторе таблицы
-- обрывают ipairs, а select("#", ...) видит все аргументы.
local function joinedInfo(...)
    local values = {}
    for index = 1, select("#", ...) do
        local part = select(index, ...)
        if part and part ~= "" then values[#values + 1] = tostring(part) end
    end
    return #values > 0 and table.concat(values, " • ") or nil
end

--[[ Окно «О книге» — редизайн по скетчу пользователя (2026-12-26, образец
— страница книги на сайте): в левом верхнем углу обложка примерно в треть
экрана (card.big — рисует koshim/menu.lua), справа от неё сверху вниз —
название, автор, одна строка фактов «завершение | дата обновления | объём
(зн. и а.л.)»; цикл — отдельной ссылкой под шапкой. Ниже — вся та же
полная информация, но «как в ворде»: сплошные абзацы { text_block }
(переносятся и тапы глотают — окно не закрывается по случайному тапу на
факт, см. контракт koshim/menu.lua), вместо прежних строк-фактов по
одной на пункт. Кликабельное — только действия: цикл, покупка,
оглавление, действия книги. ]]
function AuthorToday:buildBookInfoItems(info)
    local d, web, st = info.details, info.web, info.stats
    local items = {}
    local view = info.view
    local manifest = Storage:getWork(info.work_id)

    -- --- Шапка: обложка ~⅓ ширины + название / автор / факты одной строкой
    local title = (d and d.title) or (web and web.title)
        or (info.lib_work and info.lib_work.title) or info.work_id
    local size = d and tonumber(d.textLength) or (web and web.size)
    local updated = d and (d.lastUpdateTime or d.lastModificationTime) or nil
    local status_line
    if d and d.isFinished ~= nil then
        status_line = d.isFinished and _("завершена") or _("онгоинг")
    elseif web and web.status then
        status_line = web.status
    end
    local author = (web and web.author and web.author ~= "" and web.author)
        or (view and view.authorFIO and view.authorFIO ~= "" and view.authorFIO)
        or _("автор не указан")
    items[#items + 1] = {
        text = title,
        card = {
            big = true, -- обложка в треть ширины, высота по пропорции 0.6
            no_slots = true, -- без библиотечных слотов/даты внизу карточки
            cover_id = info.work_id,
            cover_url = (view and view.coverUrl and view.coverUrl ~= "")
                and view.coverUrl
                or (manifest and manifest.cover_url) or nil,
            cover_path = manifest
                and Storage:getWorkCacheDir(info.work_id) .. "/cover.img"
                or nil,
            author = author,
            badges = joinedInfo(
                status_line,
                updated and T(_("обновлено: %1"),
                    shortDate(updated) or tostring(updated)),
                size and sizeLabel(size, web and web.sheets)
            ),
        },
        -- без callback: тап по шапке глотается, окно не закрывается
    }

    -- --- Цикл — ссылка (под шапкой, как на сайте)
    local series_id = d and d.seriesId or (web and web.series_id)
    local series_title = (d and d.seriesTitle) or (web and web.series_title)
    if series_id then
        local series_label = series_title
            and T(_("Цикл: %1"), series_title)
            or T(_("Цикл №%1"), series_id)
        if web and web.series_number then
            series_label = series_label .. T(_(" (том %1)"), web.series_number)
        end
        items[#items + 1] = {
            text = series_label,
            callback = function()
                self:openCycleWindow(series_id, series_title, info.work_id)
            end,
        }
    end

    -- --- Жанры (строка сайта «Форма / жанры») — абзац
    local form = d and d.workForm and workFormLabel(d.workForm) or nil
    if web and web.genres and web.genres ~= "" then
        items[#items + 1] = { text_block = T(_("Жанры: %1"), web.genres) }
    elseif form then
        items[#items + 1] = { text_block = T(_("Форма: %1"), form) }
    end

    -- --- Тэги — одним абзацем (text_block переносится, урезания нет)
    local tags = (d and d.tags and #d.tags > 0 and d.tags)
        or (web and web.tags and #web.tags > 0 and web.tags)
    if tags then
        local names = {}
        for _index, tag in ipairs(tags) do
            names[#names + 1] = tostring(tag)
        end
        items[#items + 1] = { text_block = T(_("Тэги: %1"),
            table.concat(names, ", ")) }
    end

    -- --- Остальные данные одним абзацем (« • » между фактами): доступ,
    -- даты публикации/завершения, библиотека (когда добавлена, читали,
    -- прогресс), реакции (нравится/комментарии/награды/рецензии/подборки/
    -- просмотры). Завершение/обновление/объём уже в шапке — не дублируем.
    local published = web and web.published_time
    local finish = d and d.finishTime or (web and web.finish_time)
    local likes = d and tonumber(d.likeCount) or (web and web.likes)
    local comments = d and tonumber(d.commentCount)
    local rewards = d and tonumber(d.rewardCount)
    local reviews = d and tonumber(d.reviewCount) or (web and web.reviews_count)
    local in_collections = d and tonumber(d.collectionCount)
        or (web and web.collections_count)
    local views = web and web.views
    local facts_paragraph = joinedInfo(
        accessLabelOfDetails(d) or (web and web.access
            and T(_("Доступ: %1"), web.access)),
        published and T(_("Опубликовано: %1"),
            formatIsoDate(published) or published),
        (d and d.isFinished == false)
            and _("дата завершения: — (книга не завершена)")
            or (finish and T(_("Весь текст опубликован: %1"),
                formatIsoDate(finish) or finish)),
        view.addedToLibraryTime and T(_("В библиотеке с %1"),
            formatIsoDate(view.addedToLibraryTime) or view.addedToLibraryTime),
        view.lastReadTime and T(_("Последнее чтение: %1"),
            formatIsoDate(view.lastReadTime) or view.lastReadTime),
        tonumber(view.lastChapterProgress) and view.lastChapterProgress > 0
            and T(_("Прогресс на сервере: %1%"),
                math.floor(view.lastChapterProgress)),
        likes and T(_("Нравится: %1"), likes),
        comments and T(_("Комментарии: %1"), comments),
        rewards and rewards > 0 and T(_("Награды: %1"), rewards),
        reviews and T(_("Рецензии: %1"), reviews),
        in_collections and T(_("В подборках: %1"), in_collections),
        views and T(_("Просмотры: %1"), views)
    )
    if facts_paragraph then
        items[#items + 1] = { text_block = facts_paragraph }
    end

    -- --- Статистика чтения (вкладка «Статистика» сайта + «Скачали») — абзац
    local stat_rows = {}
    if st then
        if st.library_count then stat_rows[#stat_rows + 1] = T(_("в библиотеках: %1"), st.library_count) end
        if st.reading_count then stat_rows[#stat_rows + 1] = T(_("читают: %1"), st.reading_count) end
        if st.saved_count then stat_rows[#stat_rows + 1] = T(_("отложено: %1"), st.saved_count) end
        if st.finished_count then stat_rows[#stat_rows + 1] = T(_("прочитано: %1"), st.finished_count) end
    end
    if web and web.downloaded then stat_rows[#stat_rows + 1] = T(_("скачали: %1"), web.downloaded) end
    if #stat_rows > 0 then
        items[#items + 1] = { text_block = T(_("Читатели: %1"),
            table.concat(stat_rows, " · ")) }
    end

    -- --- Аннотация и примечания автора — сплошным текстом («как в ворде»),
    -- без прежних окон «(показать)»: text_block переносится и листается
    -- страницами меню
    local annotation = (d and d.annotation
            and ATWebParse.htmlToText(d.annotation))
        or (web and web.annotation)
    if annotation and annotation ~= "" then
        items[#items + 1] = { text_block = _("Аннотация") }
        items[#items + 1] = { text_block = annotation }
    end
    local notes = (d and d.authorNotes
            and ATWebParse.htmlToText(d.authorNotes))
        or (web and web.author_notes)
    if notes and notes ~= "" then
        items[#items + 1] = { text_block = _("Примечания автора") }
        items[#items + 1] = { text_block = notes }
    end

    -- --- Платная некупленная книга: покупка прямо со страницы «О книге»
    -- (даже если книга ещё не скачана и манифеста с is_paid нет)
    if d and tonumber(d.price) and tonumber(d.price) > 0
            and d.isPurchased ~= true then
        items[#items + 1] = {
            text = T(_("Купить книгу (%1 руб.)"), tostring(tonumber(d.price))),
            callback = function()
                self:openBuyWorkMenu(info.lib_work
                    or { id = info.work_id, title = d.title })
            end,
        }
    end

    -- --- Оглавление: независимо от того, скачана книга или нет (details
    -- API → страница книги → манифест скачанной книги)
    local chapters = (d and d.chapters)
        or (web and web.chapters)
        or nil
    local chapter_count = chapters and #chapters
        or (manifest and manifest.chapters and #manifest.chapters)
    if chapter_count and chapter_count > 0 then
        items[#items + 1] = {
            text = T(_("Оглавление (%1)"), chapter_count),
            callback = function()
                self:openSubmenu(T(_("Оглавление — %1"),
                        info.lib_work.title or info.work_id),
                    function()
                        return self:buildBookTOCItems(info)
                    end)
            end,
        }
    end

    -- --- Возврат онгоинга в «Читаю» + общие действия книги
    local repair = self:ongoingRepairItem(info.view)
    if repair then items[#items + 1] = repair end
    for _, action in ipairs(self:buildWorkActionItems(info.lib_work)) do
        items[#items + 1] = action
    end
    return items
end

-- Оглавление книги: список глав с размером и признаками доступности.
function AuthorToday:buildBookTOCItems(info)
    local items = {}
    local chapters
    if info.details and info.details.chapters then
        chapters = info.details.chapters
    elseif info.web and info.web.chapters then
        chapters = info.web.chapters
    end
    if not (chapters and #chapters > 0) then
        -- запасной источник — манифест скачанной книги (только названия)
        local manifest = Storage:getWork(info.work_id)
        if manifest and manifest.chapters and #manifest.chapters > 0 then
            for index, chapter in ipairs(manifest.chapters) do
                items[#items + 1] = infoItem(T(_("%1. %2"), index, chapter.title or ""))
            end
            return items
        end
        return { infoItem(_("Оглавление недоступно.")) }
    end
    for index, chapter in ipairs(chapters) do
        local parts = { T(_("%1. %2"), index, chapter.title or "") }
        if tonumber(chapter.textLength) then
            -- объём главы человеко-читаемо (к/м зн. — как у размера книги)
            parts[#parts + 1] = formatCharCount(chapter.textLength)
        end
        if chapter.isDraft == true then parts[#parts + 1] = _("черновик") end
        if chapter.isAvailable == false then parts[#parts + 1] = _("недоступна") end
        items[#items + 1] = infoItem(table.concat(parts, " • "))
    end
    return items
end

-- ------------------------------------------------------------------
-- Окно цикла
-- ------------------------------------------------------------------

function AuthorToday:openCycleWindow(series_id, series_title, current_work_id)
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка цикла…"))
        local result = Client:getSeriesPage(series_id)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 7)
            return
        end
        local series = result.series
        -- полки/статусы книг цикла — одним запросом мобильного API (если
        -- токен работает; при неудаче остаются данные страницы цикла)
        if #series.works > 0 then
            local ids = {}
            if current_work_id then ids[#ids + 1] = current_work_id end
            for _, row in ipairs(series.works) do ids[#ids + 1] = row.id end
            local batch = Client:getWorkMetaInfoBatch(ids)
            if batch.ok then
                for _, row in ipairs(series.works) do
                    local meta = batch.works[tostring(row.id)]
                    if meta then
                        row.inLibraryState = meta.inLibraryState
                        row.isFinished = meta.isFinished
                        row.authorFIO = row.author or meta.authorFIO
                        row.lastUpdateTime = meta.lastUpdateTime
                    end
                end
            end
        end
        local state = {
            rows = series.works,
            page = 1,
            next_page = nil,       -- страница цикла отдаёт список целиком
        }
        local title = series.title or series_title or T(_("Цикл №%1"), series_id)
        -- Экран-меню ПЕРЕД списком (по требованию пользователя):
        -- сводка и описание цикла, внизу «Открыть список»; в самом списке
        -- остаются только навигация и книги.
        local info_lines = {}
        if series.status and series.status ~= "" then
            info_lines[#info_lines + 1] = T(_("Статус: %1"), series.status)
        end
        if series.published_time then
            info_lines[#info_lines + 1] = T(_("Опубликован: %1"),
                formatIsoDate(series.published_time) or series.published_time)
        end
        if series.updated_time then
            info_lines[#info_lines + 1] = T(_("Обновлён: %1"),
                formatIsoDate(series.updated_time) or series.updated_time)
        end
        info_lines[#info_lines + 1] = T(_("Книг в цикле: %1"), #series.works)
        local intro_text = table.concat(info_lines, "\n")
        if series.description and series.description ~= "" then
            intro_text = intro_text .. "\n\n" .. series.description
        end
        local list_title = T(_("Цикл — %1"), title)
        self:openListWithIntro{
            title = list_title,
            text = intro_text,
            list_title = list_title,
            list_build = function()
                local items = {}
                if series.author_login then
                    items[#items + 1] = {
                        text = _("Страница автора цикла"),
                        callback = function()
                            self:openAuthorWindow(series.author_login)
                        end,
                    }
                end
                for _, item in ipairs(buildRowListItems(state.rows, state, self)) do
                    items[#items + 1] = item
                end
                return items
            end,
            list_opts = {
                toggle = self:rowListToggle(),
                sort = self:rowListSortButton(),
                card_page_fetch = function(card)
                    return ATCovers.fetch_card(card)
                end,
            },
        }
    end)
end

-- ------------------------------------------------------------------
-- Подборки: мои и подписки
-- ------------------------------------------------------------------

function AuthorToday:openCollectionsMenu()
    networkJob(function()
        Trapper:info(_("Author.Today: определение логина…"))
        local login = self:ownSiteLogin()
        if not login then
            Trapper:reset()
            showError(_("Не удалось определить логин: выполните вход в настройках аккаунта."), 7)
            return
        end
        Trapper:info(_("Author.Today: загрузка подборок…"))
        local mine = Client:getCollectionCards(login, "collections")
        local subs = Client:getCollectionCards(login, "user-collections")
        Trapper:reset()
        if not mine.ok then
            showError(mine.error, 7)
            return
        end
        if not subs.ok then
            showError(subs.error, 7)
            return
        end
        self:openSubmenu(_("Подборки"), function()
            local items = {
                infoItem(T(_("Создано: %1 • подписок: %2"),
                    #mine.cards.collections, #subs.cards.collections)),
            }
            items[#items + 1] = {
                text = T(_("Созданные мной (%1)"), #mine.cards.collections),
                callback = function()
                    self:openSubmenu(_("Подборки, созданные мной"), function()
                        return self:buildCollectionCardItems(mine.cards)
                    end)
                end,
            }
            items[#items + 1] = {
                text = T(_("Подписки (%1)"), #subs.cards.collections),
                callback = function()
                    self:openSubmenu(_("Подписки на подборки"), function()
                        return self:buildCollectionCardItems(subs.cards)
                    end)
                end,
            }
            return items
        end)
    end)
end

-- Список карточек подборок (созданные / подписки).
function AuthorToday:buildCollectionCardItems(cards)
    local items = {}
    if #cards.collections == 0 then
        items[#items + 1] = infoItem(_("Подборок нет."))
        return items
    end
    for card_index, card in ipairs(cards.collections) do
        local label = T(_("%1 (%2)"), card.title ~= "" and card.title or ("Подборка " .. card.id),
            card.works_count or 0)
        if card.author and card.author ~= "" then
            label = label .. " • " .. card.author
        end
        items[#items + 1] = {
            text = label,
            callback = function()
                self:openCollectionWindow(card.id)
            end,
        }
    end
    return items
end

-- Окно подборки /collection/{id}: как окно цикла плюс сортировки списка
-- (по автору и по порядку добавления, по возрастанию и по убыванию)
-- и «Загрузить ещё» (страницы сайта).
function AuthorToday:openCollectionWindow(collection_id)
    local state = {
        collection_id = collection_id,
        rows = {},
        sort = "added_desc",
        page = 1,
        next_page = nil,
        loaded_pages = 0,
    }
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка подборки…"))
        local result = Client:getCollectionPage(collection_id, 1)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 7)
            return
        end
        state.title = result.collection.title
        state.description = result.collection.description
        state.tags = result.collection.tags
        -- создатель подборки — для кнопки перехода к автору
        state.author_login = result.collection.author_login
        state.author_name = result.collection.author_name
        state.rows = result.collection.works
        state.next_page = result.collection.next_page
        state.loaded_pages = 1
        state.load_more = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка подборки…"))
                local next_result = Client:getCollectionPage(collection_id, (state.page or 1) + 1)
                Trapper:reset()
                if not next_result.ok then
                    showError(next_result.error, 6)
                    return
                end
                for _, row in ipairs(next_result.collection.works or {}) do
                    state.rows[#state.rows + 1] = row
                end
                state.next_page = next_result.collection.next_page
                state.page = (state.page or 1) + 1
                state.loaded_pages = state.loaded_pages + 1
                self:refreshMenu()
            end)
        end
        -- Экран-меню ПЕРЕД списком (по требованию пользователя):
        -- описание, теги и сводка — тут; список открывается последним
        -- пунктом «Открыть список».
        local info_lines = {
            T(_("Книг загружено: %1"), #state.rows),
        }
        if state.loaded_pages > 0 then
            info_lines[#info_lines + 1] = T(_("страниц: %1"), state.loaded_pages)
        end
        if state.author_name and state.author_name ~= "" then
            info_lines[#info_lines + 1] = T(_("Составитель: %1"), state.author_name)
        end
        if state.tags and #state.tags > 0 then
            info_lines[#info_lines + 1] = T(_("Теги: %1"), table.concat(state.tags, ", "))
        end
        local intro_text = table.concat(info_lines, "\n")
        if state.description and state.description ~= "" then
            intro_text = intro_text .. "\n\n" .. state.description
        end
        local list_title = T(_("Подборка — %1"), state.title or tostring(collection_id))
        -- окно сортировки подборки — то же, что у строки «Сортировка: …»
        -- ниже (buildCollectionItems); здесь оно выведено в тулбар списка
        self:openListWithIntro{
            title = list_title,
            text = intro_text,
            list_title = list_title,
            list_build = function()
                return self:buildCollectionItems(state)
            end,
            list_opts = { sort = { callback = function()
                self:openSubmenu(_("Сортировка подборки"), function()
                    return self:radioItems(COLLECTION_SORTS, state.sort,
                        function(value) state.sort = value end)
                end)
            end },
              toggle = self:rowListToggle(),
              card_page_fetch = function(card)
                  return ATCovers.fetch_card(card)
              end },
        }
    end)
end

function AuthorToday:buildCollectionItems(state)
    local items = {}
    -- сводка, описание и теги — на экране-меню выше (openListWithIntro);
    -- здесь — автор, сортировка и книги
    if state.author_login and state.author_login ~= "" then
        items[#items + 1] = {
            text = state.author_name and state.author_name ~= ""
                and T(_("Страница автора подборки — %1"), state.author_name)
                or _("Страница автора подборки"),
            callback = function()
                self:openAuthorWindow(state.author_login)
            end,
        }
    end

    -- сортировка списка (радио-пункт с текущим значением)
    local sort_label
    for _, entry in ipairs(COLLECTION_SORTS) do
        if entry.value == state.sort then sort_label = entry.label end
    end
    items[#items + 1] = {
        text = T(_("Сортировка: %1"), sort_label or state.sort),
        callback = function()
            self:openSubmenu(_("Сортировка подборки"), function()
                return self:radioItems(COLLECTION_SORTS, state.sort, function(value)
                    state.sort = value
                end)
            end)
        end,
    }

    local sorted = sortCollectionRows(state.rows, state.sort)
    for _, item in ipairs(buildRowListItems(sorted, state, self)) do
        items[#items + 1] = item
    end
    return items
end

-- ------------------------------------------------------------------
-- Люди, на которых я подписан, и окно автора
-- ------------------------------------------------------------------

function AuthorToday:openSubscriptionsMenu()
    networkJob(function()
        Trapper:info(_("Author.Today: определение логина…"))
        local login = self:ownSiteLogin()
        if not login then
            Trapper:reset()
            showError(_("Не удалось определить логин: выполните вход в настройках аккаунта."), 7)
            return
        end
        Trapper:info(_("Author.Today: загрузка подписок…"))
        local result = Client:getFollowingPage(login, 1)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 7)
            return
        end
        local state = {
            login = login,
            users = result.page.users,
            page = 1,
            next_page = result.page.next_page,
        }
        self:openSubmenu(_("Люди, на которых я подписан"), function()
            local items = {
                infoItem(T(_("Подписок: %1"), #state.users)),
            }
            if #state.users == 0 then
                items[#items + 1] = infoItem(_("Подписок на людей нет."))
            end
            for user_index, user in ipairs(state.users) do
                local label = T(_("%1 (@%2)"), user.name ~= "" and user.name or user.login, user.login)
                local counters = joinedInfo(
                    user.rating and T(_("рейтинг %1"), user.rating),
                    user.subscribers and T(_("подписчиков %1"), user.subscribers),
                    user.works_count and T(_("произведений %1"), user.works_count)
                )
                if counters then label = label .. " • " .. counters end
                items[#items + 1] = {
                    text = label,
                    callback = function()
                        self:openAuthorWindow(user.login)
                    end,
                }
            end
            if state.next_page then
                items[#items + 1] = {
                    text = T(_("Загрузить ещё (страница %1)"), state.page + 1),
                    callback = function()
                        networkJob(function()
                            Trapper:info(_("Author.Today: загрузка подписок…"))
                            local next_result = Client:getFollowingPage(state.login, state.page + 1)
                            Trapper:reset()
                            if not next_result.ok then
                                showError(next_result.error, 6)
                                return
                            end
                            for _, user in ipairs(next_result.page.users) do
                                state.users[#state.users + 1] = user
                            end
                            state.next_page = next_result.page.next_page
                            state.page = state.page + 1
                            self:refreshMenu()
                        end)
                    end,
                }
            end
            return items
        end)
    end)
end

-- Окно автора: описание о себе + произведения, циклы, подборки, библиотека.
function AuthorToday:openAuthorWindow(login)
    networkJob(function()
        Trapper:info(_("Author.Today: загрузка профиля…"))
        local result = Client:getProfilePage(login)
        Trapper:reset()
        if not result.ok then
            showError(result.error, 7)
            return
        end
        local profile = result.profile
        self:openSubmenu(T(_("Автор — %1"), profile.name ~= "" and profile.name or login),
            function()
                return self:buildAuthorItems(profile, login)
            end)
    end)
end

function AuthorToday:buildAuthorItems(profile, login)
    local items = {}
    local profile_line = joinedInfo(
        profile.name ~= "" and T(_("@%1"), login),
        profile.rating and T(_("рейтинг автора %1"), profile.rating),
        profile.subscribers and T(_("подписчиков %1"), profile.subscribers),
        profile.friends and T(_("друзей %1"), profile.friends)
    )
    if profile_line then items[#items + 1] = infoItem(profile_line) end
    if profile.status and profile.status ~= "" then
        items[#items + 1] = infoItem(T(_("Статус: %1"), profile.status))
    end
    items[#items + 1] = {
        text = _("Базовое описание о себе (показать)"),
        callback = function()
            showTextInfo(profile.about ~= "" and profile.about
                or _("Автор не заполнил описание."))
        end,
    }

    items[#items + 1] = {
        text = _("Произведения автора"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка произведений автора…"))
                local result = Client:getAuthorWorksPage(login, 1)
                Trapper:reset()
                if not result.ok then
                    showError(result.error, 7)
                    return
                end
                local state = {
                    rows = result.page.works,
                    page = 1,
                    next_page = result.page.next_page,
                }
                -- load_more присваивается ПОСЛЕ объявления: внутри
                -- инициализатора «local state = {…}» имя state ещё не видно
                -- (локальная переменная входит в область действия после
                -- оператора) — замыкание ссылалось на глобальную state и
                -- «Загрузить ещё» падал с «attempt to index global 'state'»
                state.load_more = function()
                    networkJob(function()
                        Trapper:info(_("Author.Today: загрузка произведений автора…"))
                        local next_result = Client:getAuthorWorksPage(login, (state.page or 1) + 1)
                        Trapper:reset()
                        if not next_result.ok then
                            showError(next_result.error, 6)
                            return
                        end
                        for _, row in ipairs(next_result.page.works or {}) do
                            state.rows[#state.rows + 1] = row
                        end
                        state.next_page = next_result.page.next_page
                        state.page = (state.page or 1) + 1
                        self:refreshMenu()
                    end)
                end
                self:openSubmenu(_("Произведения автора"), function()
                    return buildRowListItems(state.rows, state, self)
                end, {
                    toggle = self:rowListToggle(),
                    sort = self:rowListSortButton(),
                    card_page_fetch = function(card)
                        return ATCovers.fetch_card(card)
                    end,
                })
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Циклы автора"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка циклов автора…"))
                local result = Client:getAuthorSeriesPage(login)
                Trapper:reset()
                if not result.ok then
                    showError(result.error, 7)
                    return
                end
                local series_list = result.page.series
                self:openSubmenu(_("Циклы автора"), function()
                    local sub_items = {}
                    if #series_list == 0 then
                        sub_items[#sub_items + 1] = infoItem(_("Циклов нет."))
                    end
                    for series_index, series in ipairs(series_list) do
                        local label = series.title ~= "" and series.title
                            or T(_("Цикл №%1"), series.id)
                        if series.status and series.status ~= "" then
                            label = label .. T(_(" • %1"), series.status)
                        end
                        sub_items[#sub_items + 1] = {
                            text = label,
                            callback = function()
                                self:openCycleWindow(series.id, series.title)
                            end,
                        }
                    end
                    return sub_items
                end)
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Подборки автора"),
        callback = function()
            networkJob(function()
                Trapper:info(_("Author.Today: загрузка подборок автора…"))
                local result = Client:getCollectionCards(login, "collections")
                Trapper:reset()
                if not result.ok then
                    showError(result.error, 7)
                    return
                end
                self:openSubmenu(_("Подборки автора"), function()
                    return self:buildCollectionCardItems(result.cards)
                end)
            end)
        end,
    }

    items[#items + 1] = {
        text = _("Его библиотека"),
        callback = function()
            self:openSubmenu(_("Библиотека автора"), function()
                return self:buildAuthorLibraryItems(login)
            end)
        end,
    }
    return items
end

-- Библиотека автора: полки сайта («Читаю»/«Отложено»/«Прочитанные»),
-- разбор — тот же parseLibraryPage, что и для своей библиотеки.
function AuthorToday:buildAuthorLibraryItems(login)
    local tabs = {
        { value = "reading",  label = SHELF_LABELS.Reading },
        { value = "saved",    label = SHELF_LABELS.Saved },
        { value = "finished", label = SHELF_LABELS.Finished },
    }
    local items = {
        infoItem(_("Полки библиотеки автора (библиотека должна быть открытой).")),
    }
    for tab_index, tab in ipairs(tabs) do
        items[#items + 1] = {
            text = tab.label,
            callback = function()
                networkJob(function()
                    Trapper:info(_("Author.Today: загрузка библиотеки автора…"))
                    local result = Client:getUserLibrary(login, tab.value)
                    Trapper:reset()
                    if not result.ok then
                        showError(result.error, 7)
                        return
                    end
                    local works = {}
                    for _, work in ipairs(result.page.works) do
                        works[#works + 1] = {
                            id = work.id,
                            title = work.title,
                            authorFIO = work.authors,
                            inLibraryState = ATWebParse.shelfFromState(work.state),
                        }
                    end
                    self:openSubmenu(T(_("Библиотека автора — %1"), tab.label), function()
                        local sub_items = { infoItem(T(_("Книг: %1"), #works)) }
                        if #works == 0 then
                            sub_items[#sub_items + 1] = infoItem(
                                _("Список пуст — возможно, библиотека закрыта настройками приватности."))
                        end
                        -- общий ключ сортировки списков сайта (тулбар «Сортировка»)
                        local sort_state = listSortState("row_list_sort", "default")
                        local sorted_works = sortListRows(works, sort_state.key,
                            sort_state.dir or listSortDefaultDir(sort_state.key == "default"
                                and "title" or sort_state.key))
                        -- тот же принцип, что во всех списках книг (претензия
                        -- 2026-12-20): карточки, «обложки»/простой вид тумблером
                        local with_cover = self:rowListView() == "cards"
                        for _, work in ipairs(sorted_works) do
                            sub_items[#sub_items + 1] =
                                self:workRowCardItem(work, nil, with_cover)
                        end
                        return sub_items
                    end, {
                        toggle = self:rowListToggle(),
                        sort = self:rowListSortButton(),
                        card_page_fetch = function(card)
                            return ATCovers.fetch_card(card)
                        end,
                    })
                end)
            end,
        }
    end
    return items
end

-- ------------------------------------------------------------------
-- Скачанные книги
-- ------------------------------------------------------------------

function AuthorToday:showDownloadedBooks()
    -- openSubmenu, а не showMenu: стек сохраняется, «← Назад» ведёт в корень
    self:openSubmenu(_("Скачанные книги"), self.buildDownloadedItems,
        { toggle = self:rowListToggle(),
          sort = self:downloadedSortButton(),
          card_page_fetch = function(card)
              return ATCovers.fetch_card(card)
          end })
end

function AuthorToday:buildDownloadedItems()
    local works = Storage:listWorks()
    -- сортировка по выбору (тулбар «Сортировка»): listWorks отдаёт
    -- автор→название, поверх неё применяется ключ пользователя
    local sort_state = listSortState("downloaded_sort", "author")
    works = sortListRows(works, sort_state.key,
        sort_state.dir or listSortDefaultDir(sort_state.key))
    local items = {}
    if #works == 0 then
        items[#items + 1] = infoItem(_("Скачанных книг пока нет — используйте «Моя библиотека» или «Скачать книгу по URL/ID»"))
        return items
    end
    -- ОБА вида — карточки, как во ВСЕХ списках книг (претензия 2026-12-20):
    -- «обложки» — обложка из манифеста (адрес с последнего синка) или
    -- cover.img кеша; «список» — та же карточка БЕЗ обложки. Прогресс —
    -- полоса (pushed_percent); факты, которых нет в общей схеме статусов
    -- (главы, дата синхронизации), — card.lines под статусами.
    -- имя `_` занято gettext: переменная цикла не должна её затенять
    -- (внутри цикла вызываются `_(...)` — см. infoItem в начале файла)
    local with_cover = self:rowListView() == "cards"
    -- пробелы манифестов старых версий (без завершённости/полки/цены)
    -- закрывает кеш библиотеки — записи API с теми же полями; после
    -- ближайшей синхронизации манифест становится полным сам
    -- (applyDetailsSnapshot), а строка статуса у всех книг — одинаковой
    local lib = {}
    local cache = Storage:read("library_cache")
    for _, lw in ipairs(cache and type(cache.works) == "table" and cache.works or {}) do
        lib[tostring(lw.id)] = lw
    end
    local function pick(a, b)
        if a ~= nil then return a end
        return b
    end
    for work_index, work in ipairs(works) do
        local title = tostring(work.title or work.id)
        local lw = lib[tostring(work.id)] or {}
        local view = {
            id = work.id,
            title = work.title,
            authorFIO = work.author,
            inLibraryState = pick(work.in_library_state, lw.inLibraryState),
            isFinished = pick(work.is_finished, lw.isFinished),
            lastUpdateTime = work.last_modification_time,
            lastChapterProgress = work.pushed_percent,
            size = pick(work.size, lw.size),
            price = pick(work.price, lw.price),
            is_paid = work.is_paid,
            isPurchased = pick(work.is_purchased, lw.isPurchased),
        }
        local card = self:cardForWork(view, work, with_cover)
        -- число глав — у всех книг, когда оно известно: у собранных из глав
        -- это кеш манифеста, у серверных — chapter_count снимка details
        local lines = {}
        local chapter_total = (work.chapters and #work.chapters > 0 and #work.chapters)
            or tonumber(work.chapter_count)
        if chapter_total and chapter_total > 0 then
            lines[#lines + 1] = T(_("глав: %1"), chapter_total)
        end
        local synced = formatIsoDate(work.last_sync)
        if synced then lines[#lines + 1] = T(_("синх. %1"), synced) end
        card.lines = #lines > 0 and lines or nil
        items[#items + 1] = {
            text = title,
            card = card,
            callback = function()
                self:openSubmenu(title, function()
                    return self:buildDownloadedWorkItems(work)
                end)
            end,
        }
    end
    return items
end

--[[
Подтверждение удаления скачанной книги: файл, кеш, запись манифеста.
after — что сделать после удаления (refreshMenu / popMenu в зависимости
от того, из какого списка удаляют).
]]
function AuthorToday:confirmRemoveWork(work, after)
    local work_id = tostring(work.id)
    UIManager:show(ConfirmBox:new{
        text = T(_("Удалить «%1» и её кеш?"), work.title or work_id),
        ok_text = _("Удалить"),
        ok_callback = function()
            pcall(os.remove, work.path)
            Storage:removeWorkCache(work_id)
            Storage:removeWork(work_id)
            if after then after() end
        end,
    })
end

-- ------------------------------------------------------------------
-- Покупка книги: сохранённый на сервере способ оплаты (баланс/карты)
-- ------------------------------------------------------------------

-- Подписи известных id способов оплаты (список отдаёт сервер в
-- pay-setting; неизвестные id показываются как есть).
local PAY_METHOD_LABELS = {
    Balance = _("с баланса"),
    CreditCard = _("банковская карта"),
    YaKassa = _("ЮKassa"),
    SberPay = _("SberPay"),
    Tinkoff = _("Т-Банк"),
    TinkoffCard = _("карта Т-Банка"),
    PaySelection = _("PaySelection"),
    CloudPayments = _("CloudPayments"),
    PayAnyWay = _("PayAnyWay"),
    Robokassa2 = _("Robokassa"),
    Unitpay = _("Unitpay"),
}

--[[
Покупка платной книги. Требования пользователя:
  1) ТОЛЬКО осознанное подтверждение: перед любым списанием — ConfirmBox
     с названием книги, ценой и способом; «тихих» списаний нет;
  2) «сохранённый на сервере метод оплаты» — баланс аккаунта и/или
     сохранённые карты (merchant/saved-cards), без ввода реквизитов.
Запросы — те же, что у кнопки «Купить» на сайте: pay-setting →
(saved-cards) → create-order с Bearer-токеном (см. AuthorTodayClient).
]]
function AuthorToday:openBuyWorkMenu(lib_work)
    local work_id = tostring(lib_work.id)
    networkJob(function()
        if not self:prepareSync(false) then return end
        Trapper:info(_("Author.Today: запрос настроек оплаты…"))
        local details_result = Client:getWorkDetails(work_id)
        if not details_result.ok then
            Trapper:reset()
            showError(details_result.error, 7)
            return
        end
        local d = details_result.details
        local price = tonumber(d.price)
        if d.isPurchased == true then
            Trapper:reset()
            showInfo(_("Книга уже куплена — покупка не требуется."))
            return
        end
        if not price or price <= 0 then
            Trapper:reset()
            showInfo(_("Книга бесплатна — покупка не требуется."))
            return
        end
        local pay = Client:getPaySettings()
        Trapper:reset()
        if not pay.ok then
            showError(pay.error, 7)
            return
        end
        local title = d.title or lib_work.title or work_id
        self:openSubmenu(T(_("Покупка — %1"), title), function()
            return self:buildBuyMethodItems(work_id, title, price, pay)
        end)
    end)
end

-- Экран выбора способа: книга и цена сверху, баланс, включённые сервером
-- способы. Если у способа есть сохранённые карты — выбор карты в подменю.
function AuthorToday:buildBuyMethodItems(work_id, title, price, pay)
    local items = {
        infoItem(T(_("Книга: %1 — цена %2 руб."), title, tostring(price))),
    }
    if pay.balance ~= nil then
        items[#items + 1] = infoItem(T(_("Баланс аккаунта: %1 руб."), tostring(pay.balance)))
    end
    -- имя `_` занято gettext (см. infoItem): внутри цикла вызывается `_(...)`
    for method_index, method_id in ipairs(pay.pay_methods or {}) do
        local label = PAY_METHOD_LABELS[method_id] or method_id
        items[#items + 1] = {
            text = T(_("Оплатить (%1)"), label),
            callback = function()
                if pay.save_card then
                    self:chooseSavedCard(work_id, title, price, method_id, label)
                else
                    self:confirmBuyWork(work_id, title, price, method_id, nil, label)
                end
            end,
        }
    end
    if #(pay.pay_methods or {}) == 0 then
        items[#items + 1] = infoItem(_("Сервер не включил ни одного способа оплаты."))
    end
    return items
end

-- Сохранённые карты выбранного способа: тап по карте — подтверждение
-- с её savedCardId; «Другая» — разовая оплата без сохранения.
function AuthorToday:chooseSavedCard(work_id, title, price, method_id, label)
    networkJob(function()
        if not self:prepareSync(false) then return end
        Trapper:info(_("Author.Today: сохранённые карты…"))
        local cards = Client:getSavedCards(method_id)
        Trapper:reset()
        if not cards.ok or #(cards.cards or {}) == 0 then
            self:confirmBuyWork(work_id, title, price, method_id, nil, label)
            return
        end
        self:openSubmenu(T(_("Оплата (%1): сохранённые карты"), label), function()
            local items = {}
            for _, card in ipairs(cards.cards) do
                items[#items + 1] = {
                    text = card.label,
                    callback = function()
                        self:confirmBuyWork(work_id, title, price, method_id,
                            card.id, label .. " — " .. card.label)
                    end,
                }
            end
            items[#items + 1] = {
                text = _("Другая (разовая оплата, без сохранения)"),
                callback = function()
                    self:confirmBuyWork(work_id, title, price, method_id, nil, label)
                end,
            }
            return items
        end)
    end)
end

-- ОСОЗНАННОЕ ПОДТВЕРЖДЕНИЕ перед списанием: книга, цена и способ — на
-- экране, «Оплатить» — только по явному тапу. После успеха приложение
-- предлагает сразу довоз фрагмента (полная синхронизация книги).
function AuthorToday:confirmBuyWork(work_id, title, price, method_id, saved_card_id, label)
    local text
    if saved_card_id then
        text = T(_("Купить «%1» за %2 руб.?\n\nСпособ: сохранённая карта (%3).\n\nСписание выполнит сервер Author.Today вашим сохранённым методом оплаты.\n\nПодтвердить покупку?"),
            title, tostring(price), label)
    else
        text = T(_("Купить «%1» за %2 руб.?\n\nСпособ: %3.\n\nСписание выполнит сервер Author.Today.\n\nПодтвердить покупку?"),
            title, tostring(price), label)
    end
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Оплатить"),
        cancel_text = _("Отмена"),
        ok_callback = function()
            networkJob(function()
                if not self:prepareSync(false) then return end
                Trapper:info(_("Author.Today: оформление оплаты…"))
                local result = Client:createOrder(work_id, price, method_id, saved_card_id)
                Trapper:reset()
                if not result.ok then
                    showError(result.error or "Оплата не выполнена", 8)
                    return
                end
                if result.needs_confirmation and result.url then
                    showLongInfo(T(_("Платёжная система требует подтверждения оплаты на своей стороне.\n\nСсылка для подтверждения:\n%1\n\nПосле оплаты запустите синхронизацию — все главы книги будут скачаны."),
                        result.url))
                    return
                end
                self:refreshMenu()
                UIManager:show(ConfirmBox:new{
                    text = T(_("Книга куплена (заказ %1).\n\nСкачать все главы сейчас?"),
                        tostring(result.order_id or "-")),
                    ok_text = _("Скачать"),
                    cancel_text = _("Позже"),
                    ok_callback = function()
                        self:syncSingleWork({ id = tonumber(work_id) or work_id, title = title })
                    end,
                })
            end)
        end,
    })
end

function AuthorToday:buildDownloadedWorkItems(work)
    -- тот же полный список действий, что и в библиотеке: «О книге», переходы
    -- к автору/циклу/подборкам, полка, обновление, отметка, открыть/настройки/
    -- удалить (buildWorkActionItems сам увидит скачанный манифест)
    return self:buildLibraryWorkItems({
        id = work.id,
        title = work.title,
        authorFIO = work.author,
        inLibraryState = work.in_library_state,
    })
end

--[[
Открывает скачанный FB2 в ридере KOReader. Открытие книги полностью заменяет
экран плагина, поэтому по требованию пользователя операция всегда
подтверждается: «операция потребует выхода из плагина — выполнить?».
already_confirmed=true используется, когда пользователь уже ответил «да»
на тот же вопрос сразу после скачивания.
]]
function AuthorToday:openBook(path, title, already_confirmed)
    if not already_confirmed then
        UIManager:show(ConfirmBox:new{
            text = T(_("Операция «Открыть книгу» потребует выхода из плагина.\n\nОткрыть «%1»?"),
                title or tostring(path)),
            ok_text = _("Да"),
            cancel_text = _("Нет"),
            ok_callback = function()
                self:openBook(path, title, true)
            end,
        })
        return
    end
    self:closeMenu()
    local ReaderUI_ok, ReaderUI = pcall(require, "apps/reader/readerui")
    local ok = ReaderUI_ok and pcall(function()
        ReaderUI:showReader(path)
    end)
    if not ok then
        showInfo(_("Не удалось открыть файл: ") .. tostring(path), 4)
    end
end

-- ------------------------------------------------------------------
-- Настройки книги (per-book поверх глобальных)
-- ------------------------------------------------------------------

-- Универсальный подменю-выбор значения per-book настройки: по выбору
-- значение сохраняется и происходит возврат к настройкам книги.
function AuthorToday:buildChoiceItems(work_id, key, choices)
    local current = select(1, Storage:workSetting(work_id, key))
    return self:radioItems(choices, current, function(value)
        Storage:setWorkSetting(work_id, key, value)
    end)
end

function AuthorToday:buildBookSettingsItems(work_id, fallback_title)
    local work = Storage:getWork(work_id)
    -- у нескачанной книги записи манифеста нет — название берём из списка,
    -- откуда открыли меню (библиотека/цикл/подборка/автор)
    local title = (work and work.title) or fallback_title or tostring(work_id)

    local mode_value = select(1, Storage:workSetting(work_id, "update_mode"))
    local cover_value = select(1, Storage:workSetting(work_id, "add_cover"))
    local images_value = select(1, Storage:workSetting(work_id, "add_images"))

    local mode_label = _("по умолчанию")
    if mode_value == "full" then mode_label = _("полная перекачка")
    elseif mode_value == "incremental" then mode_label = _("только новые главы") end
    local cover_label = cover_value == nil and _("по умолчанию")
        or (cover_value and _("вкл") or _("выкл"))
    local images_label = images_value == nil and _("по умолчанию")
        or (images_value and _("вкл") or _("выкл"))

    return {
        {
            text = T(_("Режим обновления: %1"), mode_label),
            callback = function()
                self:openSubmenu(T(_("Режим обновления — %1"), title), function()
                    return self:buildChoiceItems(work_id, "update_mode", {
                        { value = nil, label = _("По умолчанию (глобальный)") },
                        { value = "incremental", label = _("Только новые главы") },
                        { value = "full", label = _("Полная перекачка") },
                    })
                end)
            end,
        },
        {
            text = T(_("Обложка: %1"), cover_label),
            callback = function()
                self:openSubmenu(T(_("Обложка — %1"), title), function()
                    return self:buildChoiceItems(work_id, "add_cover", {
                        { value = nil, label = _("По умолчанию (глобальная настройка)") },
                        { value = true, label = _("Всегда качать") },
                        { value = false, label = _("Не качать") },
                    })
                end)
            end,
        },
        {
            text = T(_("Картинки в главах: %1"), images_label),
            callback = function()
                self:openSubmenu(T(_("Картинки в главах — %1"), title), function()
                    return self:buildChoiceItems(work_id, "add_images", {
                        { value = nil, label = _("По умолчанию (глобальная настройка)") },
                        { value = true, label = _("Всегда качать") },
                        { value = false, label = _("Не качать") },
                    })
                end)
            end,
        },
        {
            text = _("Сбросить настройки книги"),
            callback = function()
                Storage:setWorkSetting(work_id, "update_mode", nil)
                Storage:setWorkSetting(work_id, "add_cover", nil)
                Storage:setWorkSetting(work_id, "add_images", nil)
                self:refreshMenu()
            end,
        },
    }
end

-- ------------------------------------------------------------------
-- Скачивание по URL/ID
-- ------------------------------------------------------------------

function AuthorToday:downloadByInputDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Скачивание книги Author.Today"),
        input = "",
        input_hint = "https://author.today/work/12345 или 12345",
        description = _("Вставьте адрес страницы книги (…/work/12345, …/reader/12345) или числовой id."),
        buttons = {
            {
                {
                    text = _("Отмена"),
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Скачать"),
                    callback = function()
                        local value = dialog:getInputText() or ""
                        UIManager:close(dialog)
                        local work_id = parseWorkId(value)
                        if not work_id then
                            showInfo(_("Не удалось распознать id книги. Пример: author.today/work/12345"), 6)
                            return
                        end
                        self:downloadWorkById(work_id)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function AuthorToday:downloadWorkById(work_id)
    networkJob(function()
        if not self:prepareSync() then return end
        local stats, failed = self:syncWorksList({
            { id = tostring(work_id), title = T(_("Книга %1"), work_id) },
        })
        local ok = (stats.fresh + stats.updated + stats.unchanged) > 0
        if not ok then
            Trapper:reset()
            showInfo(_("Ошибка скачивания: ") .. (failed and failed[1] or "?"), 10)
            return
        end
        Trapper:reset()
        local work = Storage:getWork(work_id)
        self:refreshMenu()
        UIManager:show(ConfirmBox:new{
            text = T(_("Книга скачана: %1\n\nОткрыть её сейчас? Операция потребует выхода из плагина."),
                work and work.title or tostring(work_id)),
            ok_text = _("Да"),
            cancel_text = _("Нет"),
            ok_callback = function()
                if work and work.path then self:openBook(work.path, work.title, true) end
            end,
        })
    end)
end

-- ------------------------------------------------------------------
-- Настройки плагина
-- ------------------------------------------------------------------

function AuthorToday:buildSettingsItems()
    local has_login = (Storage:read("login") or "") ~= ""
    local user_name = Storage:read("user_name")

    local account_title = user_name
        and T(_("Аккаунт: %1"), user_name)
        or (has_login and _("Аккаунт: не проверен") or _("Аккаунт: не выполнен вход"))

    local items = {
        {
            text = account_title,
            callback = function()
                self:openSubmenu(_("Аккаунт Author.Today"), self.buildAccountItems)
            end,
        },
    }
    -- тумблеры четырёх полок: одинаковая логика, разные подписи (SHELF_LABELS).
    -- ВАЖНО: фиктивная переменная цикла «for _, …» затеняет gettext-«_» в теле
    -- (вызов _() падает: number is not callable), а «for key in ipairs» даёт
    -- индексы 1..3 вместо значений — получалось «Полка %1» без названия
    -- полки. Поэтому числовой цикл: значение берётся по индексу.
    local shelves = allowedShelves()
    local shelf_keys = { "Reading", "Saved", "Finished", "Marked" }
    for shelf_index = 1, #shelf_keys do
        local shelf_state = shelf_keys[shelf_index]
        items[#items + 1] = {
            text = T(_("Полка %1: %2"), SHELF_LABELS[shelf_state],
                shelves[shelf_state] and _("синхронизировать") or _("пропускать")),
            callback = function()
                shelves[shelf_state] = not shelves[shelf_state]
                Storage:write("shelves", shelves)
                self:refreshMenu()
            end,
        }
    end
    for _, item in ipairs({
        {
            text = T(_("Режим обновления: %1"),
                Storage:read("update_mode") == "full" and _("полная перекачка") or _("только новые главы")),
            callback = function()
                local new_mode = Storage:read("update_mode") == "full" and "incremental" or "full"
                Storage:write("update_mode", new_mode)
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Обложки: %1"), Storage:read("add_cover") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("add_cover", not Storage:read("add_cover"))
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Картинки в главах: %1"), Storage:read("add_images") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("add_images", not Storage:read("add_images"))
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Автосинк при старте приложения: %1"), Storage:read("autosync") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("autosync", not Storage:read("autosync"))
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Синхронизировать статус чтения (позиция и полка, обе стороны): %1"),
                Storage:read("push_reading_status") and _("вкл") or _("выкл")),
            callback = function()
                Storage:write("push_reading_status", not Storage:read("push_reading_status"))
                self:refreshMenu()
            end,
        },
        {
            text = T(_("Папка загрузки: %1"), Storage:getDownloadFolder()),
            callback = function()
                self:editDownloadFolder()
            end,
        },
        {
            text = T(_("Пауза между запросами: %1 c"), tostring(Storage:read("request_delay"))),
            callback = function()
                self:editRequestDelay()
            end,
        },
    }) do
        items[#items + 1] = item
    end

    return items
end

function AuthorToday:buildAccountItems()
    return {
        {
            text = _("Войти по логину и паролю"),
            callback = function()
                self:editLoginPassword()
            end,
        },
        {
            text = _("Ввести код 2FA (если запрошен сайтом)"),
            callback = function()
                self:edit2FACode()
            end,
        },
        {
            text = _("Войти по Bearer-токену API (можно вставить значение целиком)"),
            callback = function()
                self:editApiToken()
            end,
        },
        {
            text = _("Войти по cookie-файлу (выгрузка из браузера)"),
            callback = function()
                self:loginByCookieFile()
            end,
        },
        {
            text = _("Проверить вход"),
            callback = function()
                networkJob(function()
                    Trapper:info(_("Author.Today: проверка входа…"))
                    local auth = Client:ensureAuth()
                    Trapper:reset()
                    if auth.ok then
                        self:refreshMenu()
                        showInfo(T(_("Вход выполнен: %1 (id %2)"),
                            auth.user and auth.user.name or "?",
                            auth.user and tostring(auth.user.id) or "?"), 5)
                    else
                        showInfo(_("Ошибка входа: ") .. (auth.error or "?"), 6)
                    end
                end)
            end,
        },
        {
            text = _("Выйти из аккаунта"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = _("Выйти из аккаунта Author.Today на этом устройстве?"),
                    ok_callback = function()
                        Client:logout()
                        self:refreshMenu()
                    end,
                })
            end,
        },
    }
end

function AuthorToday:editLoginPassword()
    showInputDialog(_("Логин Author.Today"), Storage:read("login"), "nickname или e-mail", nil, function(login)
        Storage:write("login", ATUtils.trim(login))
        showInputDialog(_("Пароль Author.Today"), "", "пароль", "password", function(password)
            Storage:write("password", password or "")
            networkJob(function()
                Trapper:info(_("Author.Today: вход…"))
                local result = Client:loginPassword(Storage:read("login"), Storage:read("password"))
                Trapper:reset()
                if result.ok then
                    self:refreshMenu()
                    showInfo(_("Вход выполнен.")
                        .. (result.user and result.user.name and (" " .. result.user.name) or ""), 4)
                elseif result.need_code then
                    showInfo(_("Требуется код двухфакторной проверки. Введите его: Меню → Настройки → Аккаунт → Ввести код 2FA."), 8)
                else
                    showInfo(_("Ошибка входа: ") .. (result.error or "?"), 6)
                end
            end)
        end)
    end)
end

function AuthorToday:edit2FACode()
    showInputDialog(_("Код двухфакторной проверки"), "", "код из письма", nil, function(code)
        local login = Storage:read("login")
        local password = Storage:read("password")
        if login == "" or password == "" then
            showInfo(_("Сначала сохраните логин и пароль в настройках аккаунта."), 5)
            return
        end
        networkJob(function()
            Trapper:info(_("Author.Today: вход с кодом…"))
            local result = Client:loginPassword(login, password, ATUtils.trim(code))
            Trapper:reset()
            if result.ok then
                self:refreshMenu()
                showInfo(_("Вход выполнен."), 4)
            else
                showInfo(_("Ошибка входа: ") .. (result.error or "?"), 6)
            end
        end)
    end)
end

function AuthorToday:editApiToken()
    showInputDialog(_("Bearer-токен API"),
        Storage:read("api_token"),
        "access_token целиком или целиком значение куки — плагин разберёт сам",
        nil, function(token)
        token = ATUtils.trim(token or "")
        if token == "" then return end
        networkJob(function()
            Trapper:info(_("Author.Today: проверка токена…"))
            local result = Client:loginWithToken(token)
            Trapper:reset()
            if result.ok then
                self:refreshMenu()
                showInfo(T(_("Токен принят. Пользователь: %1"),
                    result.user and result.user.name or "?"), 5)
            else
                showInfo(_("Токен не принят: ") .. (result.error or "?"), 6)
            end
        end)
    end)
end

-- Вход по cookie-файлу: пользователь выгружает куки author.today из браузера
-- (расширения «Get cookies.txt»/«EditThisCookie» — в формате Netscape или JSON),
-- копирует файл на устройство и выбирает его в этом диалоге.
function AuthorToday:loginByCookieFile()
    local function importFromFile(path)
        local file = io.open(path, "rb")
        if not file then
            showInfo(_("Не удалось открыть файл: ") .. tostring(path), 5)
            return
        end
        local text = file:read("*a")
        file:close()
        networkJob(function()
            Trapper:info(_("Author.Today: импорт кук…"))
            local imported = Client:importCookieJar(text)
            if not imported.ok then
                Trapper:reset()
                showInfo(_("Куки не приняты: ") .. (imported.error or "?"), 6)
                return
            end
            -- куки ушли в шифрованное хранилище (cookievault) — открытый
            -- файл на накопителе больше не нужен
            os.remove(path)
            Trapper:info(_("Author.Today: проверка веб-сессии…"))
            local result = Client:checkWebSession()
            Trapper:reset()
            if result.ok then
                self:refreshMenu()
                showInfo(T(_("Вход по кукам выполнен: %1 (id %2).\nДоступны синхронизация полок и скачивание книг."),
                    result.user and result.user.name or "?",
                    tostring(result.user and result.user.id or "?")), 6)
            else
                showInfo(_("Куки не приняты: ") .. (result.error or "?"), 7)
            end
        end)
    end

    -- общий пикер выгрузок (cookieimport — тот же, что в едином окне
    -- импорта): список *.txt/*.json каталога данных, свежие сверху;
    -- ручной ввод пути — пунктом списка, вводить имя с памяти не нужно.
    -- pathchooser KOReader убран: модуль используется только в автономном
    -- приложении, где этого виджета нет (koplugin его не подключает)
    local CookieImport = require("cookieimport")
    CookieImport.choose_file{
        title = _("Файл кук author.today"),
        manual_hint = _("Путь к выгрузке cookies.txt / JSON на читалке."),
        on_pick = function(path)
            importFromFile(path)
        end,
    }
end

function AuthorToday:editDownloadFolder()
    showInputDialog(_("Папка загрузки книг"), Storage:getDownloadFolder(), nil, nil, function(folder)
        folder = ATUtils.trim(folder)
        if folder ~= "" then
            Storage:write("download_folder", folder)
            Storage:ensureDir(folder)
        end
        self:refreshMenu()
    end)
end

function AuthorToday:editRequestDelay()
    showInputDialog(_("Пауза между запросами (сек)"), tostring(Storage:read("request_delay")), "например 1", nil, function(value)
        local delay = tonumber(ATUtils.trim(value))
        if delay and delay >= 0.2 and delay <= 10 then
            Storage:write("request_delay", delay)
        end
        self:refreshMenu()
    end)
end

-- ------------------------------------------------------------------
-- Автосинхронизация при старте
-- ------------------------------------------------------------------

-- Тихая синхронизация выбранных полок при старте KOReader: без подтверждения
-- (настройка «Автосинк» включается пользователем осознанно), инкрементальная —
-- обычно заканчивается ещё до загрузки обложек.
function AuthorToday:tryAutoSync()
    if not Storage:read("autosync") then return end
    networkJob(function()
        local prep = self:prepareShelfSync(false)
        if not prep.ok then return end
        if not self:prepareSync(true) then return end
        local stats, failed = self:syncWorksList(prep.selected)
        Storage:write("library_last_sync", os.time())
        Trapper:reset()
        if stats.fresh + stats.updated > 0 then
            -- тихая автосинхронизация: короткий итог — всплывающее с таймаутом;
            -- длинный список ошибок — скроллируемое окно (без автоподбора
            -- шрифта), тоже с таймаутом, чтобы не мешать чтению
            local summary = self:buildSyncSummary(stats, failed)
            if (failed and #failed >= 3) or #summary > 400 then
                showLongInfo(summary, 10)
            else
                showInfo(summary, 6)
            end
        end
    end)
end

-- ------------------------------------------------------------------
-- Синхронизация одной книги
-- ------------------------------------------------------------------

--[[
Двусторонняя синхронизация статуса чтения скачанной книги при синхронизации,
правило «самый свежий» (latest-wins):

ПОДСЕКЦИЯ 1. Сервер новее → принять позицию с сервера (сервер → книга).
  На сайте/в приложении читали позже, чем на устройстве (lastReadTime из
  user-library-diff позже sidecar-штампа, или книга здесь ещё не открывалась):
  серверная позиция (lastChapterId + lastChapterProgress) записывается в
  sidecar книги — Storage:writeLocalProgress — и при следующем открытии книга
  продолжится с места сервера. Файл книги не меняется, lossless. Книга,
  открытая прямо сейчас (ReaderUI.instance), не трогается: KOReader перезапишет
  sidecar своим состоянием при закрытии — усыновление бессмысленно и опасно.

ПОДСЕКЦИЯ 2. Локаль новее → отправить статус на сервер (книга → сервер):
  позицию (POST /v1/reader/update-progress) и полку (update-library-state):
  «Читаю», если книга начата, «Прочитано», если дочитана (≥ 98%) И книга
  завершена автором. Полка двигается только вперёд: «Прочитано» никогда
  не откатывается, полка, выбранная на сайте, не перезаписывается без
  реального прогресса чтения.

ПРАВИЛО ОНГОИНГА (по требованию пользователя): «Прочитано» ставится только
когда точно известно, что книга завершена (isFinished == true из /work/{id}/
details; запасной источник — isFinished из списка библиотеки). Онгоинг,
дочитанный до конца доступных глав (100% от скачанного файла), НЕ помечается
прочитанным: новая глава, вышедшая после синхронизации, не должна «тонуть» в
полке «Прочитанные». Такой книга остаётся в «Читаю» (или переезжает туда с
«Отложено») и ждёт статуса завершения от автора — когда автор завершит книгу,
следующая синхронизация сама отметит её прочитанной. Если статус книги
неизвестен вовсе (запасной путь через страницу ридера без данных API) — тоже
ждём: неизвестное не считается завершённым.

Позиция берётся из sidecar-настроек KOReader для FB2-файла (DocSettings,
percent_finished) — сам файл книги не открывается и не меняется. Глава — по
суммарной длине глав textLength (та же формула, что у сервера для WorkProgress),
поэтому запрос не требует открытого ReaderUI. Штампы сравниваются как истинные
epoch (parseIsoDate учитывает суффикс «Z»), с допуском ±60 сек на расхождение
часов устройства и сервера.

Изменённость позиции: доля сравнивается с прошлой записью в манифесте
(pushed_percent) — без реального чтения ни отправки, ни перезаписи sidecar.

Ошибки не фатальны: книга уже скачана. Возвращает запись для манифеста
{ percent = доля, at = epoch момента, который записан } или nil (тогда в
манифесте остаются прежние pushed_percent/pushed_at).
]]
function AuthorToday:syncReadingStatus(work_id, details, path, current_state, prev_entry, lib_work)
    if not Storage:read("push_reading_status") then return nil end
    local chapters = details.chapters or {}
    local pushed_before = prev_entry and tonumber(prev_entry.pushed_percent) or nil
    local pushed_at = prev_entry and tonumber(prev_entry.pushed_at) or nil

    local server_read_time = lib_work and lib_work.lastReadTime
        and ATUtils.parseIsoDate(lib_work.lastReadTime) or nil
    local server_fraction = lib_work and lib_work.lastChapterId ~= nil
        and ATUtils.progressForChapter(chapters, lib_work.lastChapterId,
            lib_work.lastChapterProgress) or nil

    local progress = Storage:readLocalProgress(path)
    local local_fraction = progress and tonumber(progress.percent)
    local local_time = Storage:localProgressTimestamp(path)

    -- -------------------------------------------------------------
    -- 1. Сервер новее: усыновляем его позицию
    -- -------------------------------------------------------------
    if server_fraction and server_read_time then
        local local_newer
        if local_time then
            local_newer = local_time + 60 >= server_read_time
        elseif pushed_at then
            local_newer = pushed_at + 60 >= server_read_time
        else
            local_newer = local_fraction ~= nil
        end
        local same_position = local_fraction ~= nil
            and math.abs(server_fraction - math.min(local_fraction, 1)) <= ATUtils.SAME_PLACE_EPS
        if not local_newer and not same_position and not self:_bookIsOpen()
            and Storage:writeLocalProgress(path, server_fraction) then
            return { percent = server_fraction, at = server_read_time }
        end
    end

    -- -------------------------------------------------------------
    -- 2. Локаль новее: отправляем позицию и полку
    -- -------------------------------------------------------------
    if not local_fraction or local_fraction <= 0 then return nil end
    local percent = math.min(local_fraction, 1)

    local local_newer
    if local_time and server_read_time then
        local_newer = local_time + 60 >= server_read_time
    elseif server_read_time then
        -- штампа sidecar нет (нет KOReader-модуля) — сверяемся с прошлой отправкой
        local_newer = not pushed_at or pushed_at + 60 >= server_read_time
    else
        local_newer = true
    end
    if not local_newer then return nil end

    if pushed_before and math.abs(percent - pushed_before) < ATUtils.SAME_PLACE_EPS then
        return nil -- локально с прошлой отправки ничего не читали
    end

    local index, chapter_percent = ATUtils.chapterForProgress(chapters, percent)
    local chapter = index and chapters[index]
    if chapter then
        Client:updateProgress(work_id, chapter.id, percent, chapter_percent or 0)
    end
    -- Правило онгоинга: «Прочитано» — только завершённым книгам (см. шапку
    -- функции). Онгоинг на 100% остаётся в «Читаю» и ждёт статуса завершения
    -- от автора; «Прочитано» по-прежнему никогда не откатывается — онгоинг,
    -- попавший туда раньше (старые версии плагина), не трогаем автоматически,
    -- в меню книги есть ручной пункт «Вернуть в „Читаю“».
    local is_finished = details.isFinished
    if is_finished == nil and lib_work then is_finished = lib_work.isFinished end
    if percent >= 0.98 and is_finished == true then
        if current_state ~= "Finished" then
            Client:setLibraryState({ work_id }, "Finished")
        end
    elseif current_state ~= "Reading" and current_state ~= "Finished" then
        Client:setLibraryState({ work_id }, "Reading")
    end
    return { percent = percent, at = os.time() }
end

-- Книга открыта прямо сейчас? Усыновлять серверную позицию нельзя: KOReader
-- держит состояние в памяти и перезапишет sidecar при закрытии.
function AuthorToday:_bookIsOpen()
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    return ok and type(ReaderUI) == "table" and ReaderUI.instance ~= nil
end

-- Обновляет progress_base под ТЕКУЩУЮ позицию: база всегда должна отражать
-- «прочитано столько-то знаков из текущего объёма», иначе следующее
-- масштабирование после довоза глав ошибётся (пересчитает от устаревшей
-- доли). Вызывается при каждой зафиксированной отправке/усыновлении позиции.
local function updateProgressBase(entry, percent, at)
    if not entry or type(entry.progress_base) ~= "table" then return end
    local total = tonumber(entry.progress_base.total)
    if not total or total <= 0 then return end
    percent = tonumber(percent) or 0
    if percent < 0 then percent = 0 end
    if percent > 1 then percent = 1 end
    entry.progress_base = {
        total = total,
        percent = percent,
        read = percent * total,
        at = at or os.time(),
    }
end

--[[
Пересчёт позиции читателя под выросший файл (требование пользователя).

Проблема: онгоинг дочитан до 100%, автор выложил новые главы — при
синхронизации позиция остаётся 100% навсегда (и на устройстве, и на
сервере уходит 100%), хотя честная позиция — «старые 100% из нового
объёма», т.е. меньше.

Решение: в манифесте хранится СВОЯ запись расчёта progress_base
  { total = мера длины файла, percent = доля 0..1 относительно total,
    read = прочитанный объём, at = момент расчёта }.
Мера длины — сумма байт HTML глав (у серверной сборки — байты самого
файла FB2): одна и та же мера у старого и нового расчёта, поэтому
отношение переносится честно: 100% старого файла + 20% нового объёма →
1000/1200 ≈ 83%, а не 100%.

Сверка делается В МОМЕНТ ПОЛУЧЕНИЯ глав: syncOneWork вызывает этот метод
сразу после сборки нового файла и до syncReadingStatus — пересчитанная
доля пишется в sidecar (если книга не открыта), и дальше обычный
арбитраж отправляет её на сервер. Для книг, собранных старой версией
(без progress_base), первая синхронизация просто фиксирует базу.
]]
function AuthorToday:rescaleProgressAfterBuild(work_id, path, prev_entry, chapters_for_fb2)
    -- Мера длины должна быть ОДНОЙ И ТОЙ ЖЕ у старой и новой записи
    -- (SYNC_SPEC.md §8): сумма байт HTML глав и размер готового FB2 —
    -- разные меры (в FB2 входят XML-обёртки и обложка), их отношение — не
    -- рост книги. Способ сборки записывается в базу (measure); если он
    -- сменился — пересчёт невозможен (у баз без measure меру считаем той же).
    local measure_new = (chapters_for_fb2 and #chapters_for_fb2 > 0) and "html" or "file"
    local total_new = 0
    for _, entry in ipairs(chapters_for_fb2 or {}) do
        total_new = total_new + #(entry.html or "")
    end
    if total_new <= 0 and path then
        -- серверная сборка (глав локально нет): мерой будет сам файл FB2
        measure_new = "file"
        local file = io.open(path, "rb")
        if file then
            total_new = file:seek("end") or 0
            file:close()
        end
    end
    if total_new <= 0 then return nil end

    local base_old = prev_entry and prev_entry.progress_base
    local total_old = base_old and tonumber(base_old.total) or nil
    -- у баз, записанных до появления measure, меру считаем той же (иначе
    -- книги существующих установок на один цикл теряли бы пересчёт)
    local same_measure = base_old == nil or base_old.measure == nil
        or base_old.measure == measure_new

    -- позиция устройства в СТАРОМ файле: sidecar живёт своей жизнью
    -- (KOReader читал книгу), база — запасной источник
    local fraction_old = nil
    local progress = path and Storage:readLocalProgress(path) or nil
    if progress then fraction_old = tonumber(progress.percent) end
    if fraction_old == nil and base_old then
        fraction_old = tonumber(base_old.percent)
    end

    -- файл вырос, и старый объём выражен той же мерой — доля пересчитывается
    local grew = same_measure and total_old ~= nil and total_old > 0 and total_old < total_new
    local read_old = nil
    if grew and fraction_old ~= nil then
        read_old = math.min(fraction_old, 1) * total_old
    elseif fraction_old ~= nil then
        -- первая база для книги (или сменилась мера длины): фиксируем точку
        -- в объёме нового файла
        read_old = math.min(fraction_old, 1) * total_new
    end

    local fraction_new = fraction_old
    if grew and read_old ~= nil then
        fraction_new = read_old / total_new
        if fraction_new < 0 then fraction_new = 0 end
        if fraction_new > 1 then fraction_new = 1 end
        -- файл вырос, но доля почти не сдвинулась (дописали пару абзацев) —
        -- не трогаем sidecar ради шума
        if fraction_old - fraction_new <= 0.0005 then fraction_new = fraction_old end
    end

    if fraction_old ~= nil and fraction_new < fraction_old - 0.0005
        and not self:_bookIsOpen() then
        -- позиция устройства рассчитана для старого файла — пишем
        -- пересчитанную, KOReader и отправка на сервер получат её
        Storage:writeLocalProgress(path, fraction_new)
    end

    -- Доля УСТРОЙСТВА (books_settings) относится к старому файлу и
    -- пересчитывается в pb_progress.staleDeviceFraction — честная позиция =
    -- db_fraction * prev_total / total. prev_*/built_at пишутся только тогда,
    -- когда пересчёт возможен (файл вырос той же мерой); built_at — момент
    -- сборки, по нему мост отличает запись старого файла (раньше сборки) от
    -- записи нового.
    return {
        total = total_new,
        measure = measure_new,
        percent = fraction_new or 0,
        read = read_old or 0,
        at = os.time(),
        prev_total = grew and total_old or nil,
        prev_percent = grew and fraction_old or nil,
        built_at = grew and os.time() or nil,
    }
end

-- Существует ли файл (без чтения содержимого — io.open/close).
function AuthorToday:fileExists(path)
    if type(path) ~= "string" or path == "" then return false end
    local file = io.open(path, "rb")
    if file then file:close() return true end
    return false
end

-- Артефакты старых версий: «\u0027…» в имени автора/названии (эскейпы
-- JS-строк не декодировались — «странные наборы символов» в имени файла).
-- Такая запись манифеста считается устаревшей: книга перекачивается,
-- чтобы получить чистое имя файла и метаданные.
local function hasRawJSEscapes(text)
    return type(text) == "string" and text:find("\\u%x%x%x%x") ~= nil
end

--[[
Платная некупленная книга (по требованию пользователя): качаются ТОЛЬКО
доступные главы. Проверено на живом сайте (2026-12, страница работы):
бесплатные главы — ПЕРВЫЕ freeChapterCount штук, закрытые идут хвостом и
помечены «Платный доступ» (icon-lock). Дополнительно работает реактивная
защита: глава, которую сервер отказался отдать («Глава недоступна: …»),
запоминается в манифесте (locked_chapters + время в locked_at) и не
запрашивается, пока не пройдёт LOCKED_RETRY_INTERVAL — если автор сделал
бесплатными не первые главы, следующая синхронизация уже не дёргает закрытые,
но раз в сутки закрытая глава перепроверяется: иначе после покупки книги
(в cookie-режиме цена/покупка на странице ридера НЕ видны) или открытия
главы автором приложение навсегда осталось бы на «8 главах из 9».
Метод объявлен для проверки в smoke-тесте.
]]
local LOCKED_RETRY_INTERVAL = 86400 -- сутки между повторными проверками закрытых глав

local function paidNotOwned(details)
    local price = details and tonumber(details.price)
    return price ~= nil and price > 0 and details.isPurchased ~= true
end

--[[ Поля манифеста — снимок details книги с сервера (завершённость,
доступ и цена, обложка, форма/цикл/жанры для фильтров). Единый список для
пути сборки/перекачки и пути «книга не менялась»: манифест любой книги
после синхронизации содержит один и тот же набор фактов о ней. ]]
local function applyDetailsSnapshot(entry, details)
    entry.is_paid = paidNotOwned(details)
    entry.price = tonumber(details.price)
    entry.is_purchased = details.isPurchased == true
    entry.free_chapter_count = tonumber(details.freeChapterCount)
    entry.cover_url = details.coverUrl
    entry.work_form = details.workForm
    entry.series_id = details.seriesId
    entry.series_title = details.seriesTitle
    entry.series_order = details.seriesOrder
    entry.tags = details.tags or {}
    entry.genre_ids = workGenreIds(details)
    entry.is_finished = details.isFinished
    entry.last_update_time = details.lastUpdateTime or details.lastModificationTime
end

-- Закрытая глава платной книги (сервер отказал в тексте) — НЕ сбой сети:
-- отказ приходит с HTTP 200 и сообщением, сетевые сбои — «(HTTP …)».
local function isLockedChapterError(error_text)
    return type(error_text) == "string"
        and error_text:find("недоступна: ", 1, true) ~= nil
end

function AuthorToday:chaptersForSync(details, chapters_remote, prev_entry)
    -- закрытые главы из прошлой синхронизации и лимит бесплатных — фильтруем
    -- одним проходом (без дырок в массиве: ipairs после них обрывается);
    -- «остывшую» закрытую главу (прошёл интервал повтора) не фильтруем —
    -- она уйдёт в to_fetch, попытка скачки обновит её блокировку или скачает
    local locked = prev_entry and prev_entry.locked_chapters
    local locked_at = prev_entry and prev_entry.locked_at
    local limit = nil
    if paidNotOwned(details) then
        local free = tonumber(details.freeChapterCount)
        if free and free > 0 then limit = free end
    end
    -- доступ к книге известен достоверно, только если у деталей есть цена
    -- (мобильный API; в cookie-режиме детали тоже приходят из API —
    -- см. syncOneWork); купленная или бесплатная книга закрытых глав иметь
    -- не может — блокировки снимаются сразу, без ожидания интервала повтора.
    -- Цены нет только при фолбэке на страницы (API недоступен) — тогда
    -- работает только суточный повтор закрытых глав.
    local ownership_known = details ~= nil and details.price ~= nil
    local lock_filter_active = not ownership_known or paidNotOwned(details)
    local now = os.time()
    local result = {}
    for index, ch in ipairs(chapters_remote or {}) do
        local id = tostring(ch.id)
        -- старые манифесты без locked_at: считается, что блокировка старая —
        -- глава перепроверяется один раз и получает свежий штамп времени
        local cooling = lock_filter_active and locked and locked[id]
            and ((locked_at and locked_at[id]) or 0) + LOCKED_RETRY_INTERVAL > now
        if (limit == nil or index <= limit) and not cooling then
            result[#result + 1] = ch
        end
    end
    return result
end

-- Общий хвост «книга не менялась»: сообщение (с числом закрытых глав),
-- синхронизация статуса чтения, свежие даты/штампы в манифесте. Три вызова:
-- серверный skip (workUnchangedSince), skip_rebuild (сборка из глав) и
-- суточная перепроверка закрытых глав (см. rebuildAfterProbe).
function AuthorToday:finishWorkUnchanged(work_id, details, lib_work, prev_entry, stats, add_cover)
    -- честный отчёт: «новых глав нет» может означать и «новая глава
    -- закрыта платным доступом» — показываем, сколько глав прикрыто
    local locked_count = 0
    if prev_entry.locked_chapters then
        for _ in pairs(prev_entry.locked_chapters) do locked_count = locked_count + 1 end
    end
    if locked_count > 0 then
        Trapper:info(T(_("Author.Today: %1 — без изменений, пропускаем (закрытых платных глав: %2)"),
            details.title or lib_work.title or work_id, locked_count))
    else
        Trapper:info(T(_("Author.Today: %1 — без изменений, пропускаем"),
            details.title or lib_work.title or work_id))
    end
    local current_state = lib_work.inLibraryState
        or (prev_entry and prev_entry.in_library_state)
    local pushed = self:syncReadingStatus(work_id, details, prev_entry.path,
        current_state, prev_entry, lib_work)
    prev_entry.last_sync = os.time()
    prev_entry.in_library_state = current_state
    if details.lastModificationTime then
        prev_entry.last_modification_time = details.lastModificationTime
    end
    -- снимок полей книги — как у только что скачанной (жалоба 2026-12-31:
    -- у неизменённых книг манифесты старых версий навсегда оставались без
    -- завершённости/цены/статуса покупки, и строка статуса в «Скачанных
    -- книгах» получалась у всех разная). Длины глав не трогаем: они
    -- относятся к файлу, а он не пересобирался.
    applyDetailsSnapshot(prev_entry, details)
    -- серверные записи старых версий не знают built_add_cover: ставим
    -- текущую настройку как факт о файле — с этого момента её смена
    -- вызывает перескачивание (см. workUnchangedSince)
    if prev_entry.server_built and prev_entry.built_add_cover == nil then
        prev_entry.built_add_cover = add_cover
    end
    if pushed then
        prev_entry.pushed_percent = pushed.percent
        prev_entry.pushed_at = pushed.at
        -- база длины: позиция теперь относительно текущего файла
        updateProgressBase(prev_entry, pushed.percent, pushed.at)
    end
    Storage:saveWork(prev_entry, true)
    if stats then stats.unchanged = stats.unchanged + 1 end
    return true, nil
end

--[[
Пересобирать ли FB2, если за синхронизацию НЕ скачалась ни одна глава
(fetched_ok == 0)? Пересборка нужна (true), если:
  - что-то скачалось — файл изменился;
  - режим «полная перекачка» (явное требование пользователя);
  - файла книги нет (пропускать пересборку не с чего);
  - дата книги новее сохранённой: правка аннотации/названия без изменения
    глав не качает главы, но файл должен подхватить свежие метаданные
    (неизвестные даты, как и в основном skip_rebuild, — «не изменились»);
  - настройки сборки (обложка/картинки) не совпадают с сохранёнными;
  - в манифесте \uXXXX-артефакты старых версий.
Иначе (false) файл не трогаем. Типичный случай — платная некупленная
книга: раз в сутки «остывшая» закрытая глава уходит в to_fetch, сервер
снова отказывает, и без этой проверки файл ежедневно пересобирался, а
книга попадала в «обновлено», хотя текст не менялся (2026-12-25,
«Хтонь мохнатый»: 15 закрытых глав, дата книги не менялась с 14 декабря).
Метод объявлен для проверки в smoke-тесте.
]]
function AuthorToday:rebuildAfterProbe(prev_entry, opts)
    if (opts.fetched_ok or 0) > 0 then return true end
    if opts.mode == "full" then return true end
    if not prev_entry then return true end
    if not opts.file_ok then return true end
    local remote_stamp = ATUtils.parseIsoDate(opts.remote_date)
    local local_stamp = ATUtils.parseIsoDate(opts.local_date)
    if remote_stamp and local_stamp and remote_stamp > local_stamp then
        return true
    end
    if prev_entry.built_add_cover ~= opts.add_cover
        or prev_entry.built_add_images ~= opts.add_images then
        return true
    end
    if hasRawJSEscapes(prev_entry.author) or hasRawJSEscapes(prev_entry.title) then
        return true
    end
    return false
end

-- Запись книги в итоговый список синхронизации (stats.book_updates):
-- какие книги обновлены/скачаны, ±знаков, ±глав (запрос 2026-12-25).
local function recordBookUpdate(stats, entry)
    if not stats then return end
    stats.book_updates = stats.book_updates or {}
    stats.book_updates[#stats.book_updates + 1] = entry
end

--[[
Строка одной книги в итоговом списке синхронизации. u:
  title, fresh; для новой книги — chars_total/chapters_total;
  для обновлённой — chars_delta (±), chars_known (false = старый кеш без
  длины главы), chapters_added/chapters_removed (пересчитанные напрямую);
  chapters_known (false = старый серверный манифест без chapter_count).
Знаки считаем по textLength сайта — как в интерфейсе Author.Today.
Объявлено для проверки в smoke-тесте.
]]
function AuthorToday:formatBookUpdateLine(u)
    local chars_part, chapters_part
    if u.fresh then
        local n = u.chars_total or 0
        chars_part = ATUtils.groupDigits(n) .. " "
            .. ATUtils.pluralRu(n, "знак", "знака", "знаков")
        local c = u.chapters_total or 0
        chapters_part = tostring(c) .. " " .. ATUtils.pluralRu(c, "глава", "главы", "глав")
    else
        if u.chars_known == false then
            chars_part = _("знаки: неизвестно")
        elseif (u.chars_delta or 0) > 0 then
            chars_part = "+" .. ATUtils.groupDigits(u.chars_delta) .. " "
                .. ATUtils.pluralRu(u.chars_delta, "знак", "знака", "знаков")
        elseif (u.chars_delta or 0) < 0 then
            chars_part = "-" .. ATUtils.groupDigits(-u.chars_delta) .. " "
                .. ATUtils.pluralRu(-u.chars_delta, "знак", "знака", "знаков")
        end
        local added, removed = u.chapters_added or 0, u.chapters_removed or 0
        if added > 0 and removed > 0 then
            chapters_part = "+" .. added .. "/-" .. removed .. " "
                .. ATUtils.pluralRu(added + removed, "глава", "главы", "глав")
        elseif added > 0 then
            chapters_part = "+" .. added .. " " .. ATUtils.pluralRu(added, "глава", "главы", "глав")
        elseif removed > 0 then
            chapters_part = "-" .. removed .. " " .. ATUtils.pluralRu(removed, "глава", "главы", "глав")
        elseif u.chapters_known == false then
            chapters_part = _("главы: неизвестно")
        end
    end
    local bits = {}
    if chars_part then bits[#bits + 1] = chars_part end
    if chapters_part then bits[#bits + 1] = chapters_part end
    if #bits == 0 then bits[1] = _("файл пересобран") end
    return "• " .. tostring(u.title or "?") .. ": " .. table.concat(bits, ", ")
end

--[[
Меняется ли книга с прошлой синхронизации? Сверяем lastModificationTime
(изменение текста/глав книги) с сохранённым при прошлой синхронизации.
Именно lastModificationTime, а НЕ lastUpdateTime: последний меняется от любой
активности вокруг книги (комментарии, оценки, просмотры), из-за чего
законченные, давно не редактировавшиеся книги перекачивались при каждом
запуске («обновлено 8 из 9»).

Пропуск возможен только если:
  - обе даты известны и серверная не новее сохранённой;
  - файл книги на месте (FB2 могли удалить, оставив кеш);
  - режим обновления не «полная перекачка»;
  - в манифесте нет \uXXXX-артефактов старых версий (нужно перекачать,
    чтобы имя файла стало авторским);
  - состав файла совпадает с текущими настройками: для серверной FB2 —
    параметр withoutImages и обложка («Картинки в главах» меняют запрос
    сервера, «Обложка» — состав файла: обложка вставляется в строку),
    для собранной из глав — настройки обложки/картинок, с которыми файл
    собирался последний раз. У серверных записей старых версий поля
    built_add_cover нет: факт неизвестен, в проверку он не включается —
    штамп текущей настройки ставится при первом же пропуске
    (finishWorkUnchanged), дальше смена обложки перекачивает файл.
]]
function AuthorToday:workUnchangedSince(prev_entry, details, use_server_fb2, mode, add_cover, add_images)
    if not prev_entry then return false end
    if mode == "full" then return false end
    -- книга была скачана как платный фрагмент, а ТЕПЕРЬ куплена: состав
    -- глав для нас изменился — пересобираем, чтобы довоз закрытые главы
    if prev_entry.is_paid and (details.isPurchased == true or not paidNotOwned(details)) then
        return false
    end
    if hasRawJSEscapes(prev_entry.author) or hasRawJSEscapes(prev_entry.title) then
        return false
    end
    local remote_stamp = ATUtils.parseIsoDate(details.lastModificationTime)
    local local_stamp = ATUtils.parseIsoDate(prev_entry.last_modification_time)
    if not remote_stamp or not local_stamp or remote_stamp > local_stamp then
        return false
    end
    if not self:fileExists(prev_entry.path) then return false end
    if use_server_fb2 then
        -- built_add_cover у записей старых версий нет (неизвестно, с
        -- обложкой ли собран файл): проверяем только когда факт известен,
        -- иначе обновление плагина заставило бы перекачать всю библиотеку
        if prev_entry.built_add_cover ~= nil
            and prev_entry.built_add_cover ~= add_cover then
            return false
        end
        return prev_entry.server_without_images == (not add_images)
    end
    return prev_entry.built_add_cover == add_cover
        and prev_entry.built_add_images == add_images
end

--[[
Синхронизирует одну книгу из библиотеки. Возвращает ok, err.
Запись о книге в манифесте создаётся/обновляется.

Кеш скачанного (HTML глав, обложка, meta.json) лежит во временной папке
кеша плагина (AuthorTodayStorage:getCacheDir), готовый FB2 — в папке загрузки.
meta.json хранит по каждой главе crc32 расшифрованного HTML и время её
последнего изменения на сайте — по ним инкрементальный режим находит
изменённые главы онгоинга без полной перекачки.
]]
function AuthorToday:syncOneWork(lib_work, stats)
    local work_id = tostring(lib_work.id)

    -- одноразовые миграции: старый кеш из папки загрузок и старые имена
    -- файлов глав ({id}.html[.cache] → {id}.rlcache: сканеры PocketBook считали
    -- служебные html-файлы «новыми книгами»)
    pcall(function() Storage:migrateWorkCache(work_id) end)
    pcall(function() Storage:migrateChapterExtensions(work_id) end)

    -- метаданные книги: мобильный API — в том числе в cookie-режиме.
    -- Bearer-токен по кукам выдаётся и им же качаются главы, а у API есть
    -- coverUrl/цена/даты, которых на страницах нет. Раньше cookie-режим
    -- шёл сразу на страницу ридера — и скачанные книги оставались БЕЗ
    -- ОБЛОЖЕК (жалоба 2026-12-25, «Хтонь мохнатый»: cover.img даже не
    -- создавался). При неудаче API — оглавление мобильным API (/content,
    -- массив ChapterInfo — дешевле страницы ридера и не зависит от
    -- вёрстки), метаданные подставляем из записи библиотеки; если и его
    -- нет — страница ридера (там og:image с обложкой).
    local details, chapters_remote, err
    local details_result = Client:getWorkDetails(work_id)
    if details_result.ok then
        details = details_result.details
        chapters_remote = details.chapters or {}
    else
        err = details_result.error
        -- фолбэк двумя ступенями: сначала оглавление мобильным API
        -- (/content, массив ChapterInfo — дешевле страницы ридера и не
        -- зависит от вёрстки), метаданные подставляем из записи библиотеки;
        -- если и его нет — страница ридера, как раньше
        local content = Client:getWorkContent(work_id)
        if content and content.ok and #content.chapters > 0 then
            details = {
                id = tonumber(work_id) or work_id,
                title = lib_work.title,
                authorFIO = lib_work.authorFIO,
                coverUrl = lib_work.coverUrl,
                annotation = lib_work.annotation,
                tags = {},
            }
            chapters_remote = content.chapters
            details.chapters = chapters_remote
        else
            local page = Client:fetchReaderPage(work_id)
            if not page.ok then
                return false, err or page.error
            end
            local parsed = ATUtils.parseReaderIndex(page.html)
            if not parsed or not parsed.chapters then
                return false, err or "Не удалось получить список глав"
            end
            details = {
                id = parsed.workId or work_id,
                title = parsed.workTitle or lib_work.title,
                authorFIO = parsed.authorName or lib_work.authorFIO,
                workForm = parsed.workForm,
                coverUrl = parsed.coverUrl or lib_work.coverUrl,
                annotation = lib_work.annotation,
                tags = {},
            }
            chapters_remote = parsed.chapters
            details.chapters = chapters_remote
        end
    end

    -- per-book настройки с глобальным фолбэком (нужны и для проверки пропуска)
    local add_cover = select(1, Storage:workSetting(work_id, "add_cover"))
    local add_images = select(1, Storage:workSetting(work_id, "add_images"))
    local mode = select(1, Storage:workSetting(work_id, "update_mode"))

    local prev_entry = Storage:getWork(work_id)
    -- книга была в манифесте до этой синхронизации (fresh/updated в stats;
    -- ниже prev_entry может быть заменён заглушкой progress_base)
    local had_before = prev_entry ~= nil
    local prev_chapters = (prev_entry and prev_entry.chapters) or {}
    local use_server_fb2 = not Storage:read("web_mode")
        and ((prev_entry and prev_entry.server_built) or #prev_chapters == 0)

    -- ---------------------------------------------------------------
    -- Книга не менялась с прошлой синхронизации: не качаем и не
    -- пересобираем её заново (законченные и давно не редактировавшиеся
    -- книги больше не попадают в «обновлено» при каждом запуске).
    -- Статус чтения при этом синхронизируется как обычно (обе стороны).
    -- ---------------------------------------------------------------
    if self:workUnchangedSince(prev_entry, details, use_server_fb2, mode, add_cover, add_images) then
        return self:finishWorkUnchanged(work_id, details, lib_work, prev_entry, stats, add_cover)
    end

    -- ---------------------------------------------------------------
    -- Готовая FB2 с сервера (мобильный API): один запрос вместо скачивания
    -- всех глав. Берётся для новых книг и книг, которые уже были серверными;
    -- для книг с локальным кешем глав — обычное инкрементное обновление.
    -- Если сервер отказал (платная книга, защита и т.п.) — сборка из глав
    -- сама, код ниже (пожелание: «если сервер не дал скачать — делаем
    -- сборку файла сами»).
    -- ---------------------------------------------------------------
    if use_server_fb2 then
        local without_images = not add_images
        Trapper:info(T(_("Author.Today: %1 — скачивание FB2 с сервера"),
            details.title or lib_work.title or work_id))
        local server_fb2 = Client:downloadWorkFB2(work_id, without_images)
        if server_fb2.ok then
            -- Обложка для серверного FB2: сервер отдаёт файл БЕЗ coverpage
            -- и binary (причина «ни одной обложки не видно»). Качаем по
            -- details.coverUrl — надёжный источник, не зависящий от полей
            -- кеша библиотеки — и вставляем в строку ДО записи файла.
            -- Кеш сборщика cover.img (встраивается в файл книги — это не
            -- кеш карточек); пул карточек живёт только в оперативке.
            local fb2_data = server_fb2.data
            if add_cover and details.coverUrl and details.coverUrl ~= "" then
                local cache_cover = Storage:getWorkCacheDir(work_id)
                    .. "/cover.img"
                local cover_data = Storage:readFile(cache_cover)
                if not cover_data then
                    cover_data = ATCovers.fetch(details.coverUrl)
                    if cover_data then
                        Storage:writeFile(cache_cover, cover_data)
                    end
                end
                if cover_data then
                    local cover_mime = ATImageConv.sniffMime(cover_data)
                    if cover_mime and cover_mime ~= "image/webp" then
                        local injected = ATCovers.injectFb2Cover(
                            fb2_data, cover_data, cover_mime)
                        if injected then fb2_data = injected end
                    end
                end
            end
            -- знаки и главы файла: серверная FB2 содержит все доступные
            -- главы — считаем по textLength из details (итог синхронизации)
            local file_chars, file_chapters = 0, 0
            for _, ch in ipairs(details.chapters or {}) do
                if ch.isAvailable ~= false and ch.isDraft ~= true then
                    file_chapters = file_chapters + 1
                    file_chars = file_chars + (tonumber(ch.textLength) or 0)
                end
            end
            local meta = {
                id = work_id,
                title = details.title or lib_work.title or ("Книга " .. work_id),
                author = details.authorFIO or lib_work.authorFIO or "",
                series_title = details.seriesTitle,
                series_order = details.seriesOrder,
            }
            local file_name = FB2:fileName(meta)
            local path = Storage:getDownloadFolder() .. "/" .. file_name
            if prev_entry and prev_entry.path and prev_entry.path ~= path then
                pcall(os.remove, prev_entry.path)
            end
            if Storage:writeFile(path, fb2_data) then
                -- книга стала серверной: локальный кеш глав (если был) больше
                -- не используется — удаляем, иначе он лежит мёртвым грузом в
                -- {data}/cache/author_today/{id} до явного удаления книги
                if prev_entry and not prev_entry.server_built then
                    Storage:removeWorkCache(work_id)
                end
                -- файл пересобран: пересчитываем позицию читателя под новый
                -- объём ДО синхронизации статуса (арбитраж увидит её)
                local progress_base = self:rescaleProgressAfterBuild(
                    work_id, path, prev_entry, nil)
                -- база должна быть видна арбитражу (pb_progress.syncBook читает
                -- манифест ДО saveWork новой записи ниже): сохраняем сразу,
                -- финальная запись перезапишет тем же значением
                if progress_base then
                    prev_entry = prev_entry or { id = work_id }
                    prev_entry.progress_base = progress_base
                    Storage:saveWork(prev_entry, true)
                end
                local current_state = lib_work.inLibraryState
                    or (prev_entry and prev_entry.in_library_state)
                local pushed = self:syncReadingStatus(work_id, details, path,
                    current_state, prev_entry, lib_work)
                local entry = {
                    id = work_id,
                    title = meta.title,
                    author = meta.author,
                    path = path,
                    in_library_state = current_state,
                    last_sync = os.time(),
                    chapters = {},          -- главы собраны сервером, локального кеша нет
                    server_built = true,
                    locked_chapters = (prev_entry and prev_entry.locked_chapters) or nil,
                    locked_at = (prev_entry and prev_entry.locked_at) or nil,
                    -- база расчёта позиции: прочитано read знаков из total
                    progress_base = progress_base,
                    -- для пропуска неизменённых книг: параметр запроса и дата
                    -- изменения книги (lastUpdateTime меняется от активности
                    -- вокруг книги, для решения «качать ли» не годится)
                    server_without_images = without_images,
                    -- настройка обложки, с которой файл собран (смена —
                    -- повод перекачать, см. workUnchangedSince)
                    built_add_cover = add_cover,
                    last_modification_time = details.lastModificationTime,
                    -- объём для дельт итогов синхронизации (±знаки, ±главы)
                    text_chars = file_chars,
                    chapter_count = file_chapters,
                    pushed_percent = pushed and pushed.percent
                        or (prev_entry and prev_entry.pushed_percent),
                    pushed_at = pushed and pushed.at or (prev_entry and prev_entry.pushed_at),
                }
                -- доступ к книге (значок ₽, довоз после покупки), обложка,
                -- форма/цикл/жанры, завершённость — общий снимок details
                applyDetailsSnapshot(entry, details)
                if pushed then updateProgressBase(entry, pushed.percent, pushed.at) end
                Storage:saveWork(entry, true)
                if stats then
                    if not had_before then
                        stats.fresh = stats.fresh + 1
                    else
                        stats.updated = stats.updated + 1
                    end
                    -- дельта против прежней записи (у старых манифестов без
                    -- text_chars/chapter_count точных данных нет — честно
                    -- показываем «неизвестно»)
                    local prev_chars = had_before and tonumber(prev_entry.text_chars) or nil
                    local prev_ch = had_before and tonumber(prev_entry.chapter_count) or nil
                    recordBookUpdate(stats, {
                        title = meta.title,
                        fresh = not had_before,
                        chars_delta = file_chars - (prev_chars or file_chars),
                        chars_known = (not had_before) or prev_chars ~= nil,
                        chars_total = file_chars,
                        chapters_added = math.max(0, file_chapters - (prev_ch or 0)),
                        chapters_removed = math.max(0, (prev_ch or 0) - file_chapters),
                        chapters_known = (not had_before) or prev_ch ~= nil,
                        chapters_total = file_chapters,
                    })
                end
                return true, nil
            end
        end
        -- сервер не отдал файл — тихо переходим к сборке из глав
    end

    -- папка кеша книги (temp): HTML глав и обложка
    local cache_dir = Storage:getWorkCacheDir(work_id)

    -- обложка
    local cover = nil
    if add_cover then
        local cover_url = details.coverUrl
        if cover_url and cover_url:find("format=webp") then
            cover_url = cover_url:gsub("%?.*$", "")
        end
        if cover_url then
            local cover_path = cache_dir .. "/cover.img"
            local data = Storage:readFile(cover_path)
            local mime = "image/jpeg"
            if mode == "full" or not data then
                local download = Client:downloadImage(cover_url)
                if download.ok then
                    data = download.data
                    mime = download.mime or mime
                    Storage:writeFile(cover_path, data)
                end
            end
            if data then cover = { data = data, mime = mime } end
        end
    end

    -- какие главы качать: нет в кеше / изменилась дата изменения на сайте /
    -- изменилась длина текста (см. ATUtils.diffChapters)
    local cache_root = Storage:getCacheDir()
    local cached_ids = Storage:getCachedChapterIds(work_id)
    local cached_meta = Storage:loadWorkMeta(work_id)
    local to_fetch = ATUtils.diffChapters(
        self:chaptersForSync(details, chapters_remote, prev_entry),
        cached_ids, mode, cached_meta)

    -- Все главы уже в кеше и не изменились, файл собран с теми же настройками
    -- и на месте — пересборка FB2 не нужна: не переписываем файл и не считаем
    -- книгу «обновлённой» (в cookie-режиме даты книги недоступны, а без
    -- этого проверки каждая синхронизация помечала все книги обновлёнными).
    -- ВАЖНО: если дата книги ПОМЕНЯЛАСЬ (аннотацию/название правили без
    -- изменения глав) — пересобираем, чтобы файл подхватил свежие метаданные,
    -- поэтому пропуск работает только при неизменной или неизвестной дате.
    local remote_stamp = ATUtils.parseIsoDate(details.lastModificationTime)
    local local_stamp = prev_entry and ATUtils.parseIsoDate(prev_entry.last_modification_time) or nil
    local dates_unknown = remote_stamp == nil or local_stamp == nil
    local skip_rebuild = #to_fetch == 0 and prev_entry and prev_entry.path
        and self:fileExists(prev_entry.path)
        and prev_entry.built_add_cover == add_cover
        and prev_entry.built_add_images == add_images
        and not hasRawJSEscapes(prev_entry.author) and not hasRawJSEscapes(prev_entry.title)
        and (self:workUnchangedSince(prev_entry, details, false, mode, add_cover, add_images)
            or dates_unknown)
    if skip_rebuild then
        return self:finishWorkUnchanged(work_id, details, lib_work, prev_entry, stats, add_cover)
    end

    local failed_chapters = {}
    -- закрытые главы платной книги: прошлые (из манифеста) + новые (сейчас
    -- сервер отказал) — сохраняются в манифест; повторная проверка раз в
    -- сутки (LOCKED_RETRY_INTERVAL): глава могла стать бесплатной или книга
    -- куплена (в cookie-режиме это со страницы ридера не видно)
    local locked_chapters = {}
    local locked_at = {}
    for id, title in pairs((prev_entry and prev_entry.locked_chapters) or {}) do
        locked_chapters[id] = title
    end
    for id, at in pairs((prev_entry and prev_entry.locked_at) or {}) do
        locked_at[id] = at
    end
    local locked_found = 0
    -- сколько глав реально скачалось (для решения «пересобирать ли файл,
    -- когда ничего не изменилось» — см. rebuildAfterProbe)
    local fetched_ok = 0
    -- дельта объёма книги для итогового списка синхронизации (±знаки,
    -- ±главы): знаки считаем по textLength сайта — как в интерфейсе AT
    local delta_chars, delta_known = 0, true
    local chapters_added_n, chapters_removed_n = 0, 0
    -- одноразовая за синхронизацию диагностика сессии при отказе на главу
    local session_checked, session_error = false, nil
    -- батч-предзагрузка текстов мобильным API (many-texts, до
    -- MANY_TEXTS_BATCH глав за запрос): ошибка одной главы в ответе не
    -- валит остальные; недостающие и упавшие докачиваются по одной —
    -- fetchChapter сам уходит на веб-фолбэк при сбое API
    local prefetched = {}
    if not Storage:read("web_mode") and #to_fetch > 1 then
        for start = 1, #to_fetch, MANY_TEXTS_BATCH do
            local batch = {}
            for j = start, math.min(start + MANY_TEXTS_BATCH - 1, #to_fetch) do
                batch[#batch + 1] = to_fetch[j].id
            end
            Trapper:info(T(_("Author.Today: %1 — главы %2–%3 (API)"),
                details.title or work_id, batch[1], batch[#batch]))
            local batch_result = Client:getManyChapterTexts(work_id, batch)
            if batch_result.ok then
                for chapter_id, item in pairs(batch_result.texts) do
                    prefetched[chapter_id] = item
                end
            end
        end
    end
    for i, chapter in ipairs(to_fetch) do
        local chapter_result = prefetched[tostring(chapter.id)]
        if not chapter_result then
            Trapper:info(T(_("Author.Today: %1 — глава %2/%3"), details.title or work_id, i, #to_fetch))
            chapter_result = Client:fetchChapter(work_id, chapter.id)
        end
        if chapter_result.ok then
            local was_cached = cached_ids[chapter.id] == true
            local old_len = was_cached and cached_meta[chapter.id]
                and tonumber(cached_meta[chapter.id].text_length) or nil
            Storage:writeFile(ATUtils.chapterCachePath(cache_root, work_id, chapter.id), chapter_result.html)
            cached_ids[chapter.id] = true
            fetched_ok = fetched_ok + 1
            cached_meta[chapter.id] = {
                crc32 = ATUtils.crc32(chapter_result.html),
                update_time = chapter.lastModificationTime,
                text_length = tonumber(chapter.textLength),
                title = chapter.title,
            }
            -- глава скачалась: больше не закрытая (купили / автор открыл) —
            -- снимаем с учёта, иначе фильтр chaptersForSync прятал бы её вечно
            locked_chapters[chapter.id] = nil
            locked_at[chapter.id] = nil
            -- итог: новая глава — целиком; изменённая — разница с длиной
            -- прошлой версии (старый кеш без meta.json — точных знаков нет)
            local new_len = tonumber(chapter.textLength)
            if not was_cached then
                chapters_added_n = chapters_added_n + 1
                delta_chars = delta_chars + (new_len or 0)
                if not new_len then delta_known = false end
            elseif old_len and new_len then
                delta_chars = delta_chars + (new_len - old_len)
            else
                delta_known = false
            end
        elseif isLockedChapterError(chapter_result.error) then
            -- закрытая глава платной книги (не сбой сети): запоминаем с
            -- временем — повторная проверка не раньше чем через сутки
            locked_chapters[chapter.id] = chapter.title or ""
            locked_at[chapter.id] = os.time()
            locked_found = locked_found + 1
            -- «Unauthorized» неоднозначен: «не куплено» ИЛИ «сессия не
            -- активна». У мёртвой сессии страница ридера отдаёт
            -- userId: null и сервер отказывает даже купленным главам
            -- (диагностировано 2026-12-16). Один запрос за синхронизацию.
            if not session_checked then
                session_checked = true
                local alive = Client:readerSessionAlive(work_id)
                if not alive.ok then
                    session_error = "Глава закрыта, потому что веб-сессия не активна ("
                        .. tostring(alive.error) .. "). Купленные главы скачиваются "
                        .. "только после обновления входа: войдите по логину/паролю "
                        .. "(режим токена) или выгрузите свежие куки из браузера, "
                        .. "затем запустите синхронизацию."
                end
            end
        else
            failed_chapters[#failed_chapters + 1] = chapter_result.error
        end
    end
    Storage:saveWorkMeta(work_id, cached_meta)
    if stats and locked_found > 0 then
        stats.locked = (stats.locked or 0) + locked_found
    end
    -- диагностика сессии важнее отдельной ошибки главы: прерываем
    -- синхронизацию книги с понятной ошибкой. Раньше текст терялся —
    -- попадал в failed_chapters, которые не показываются, и книга могла
    -- считаться «обновлённой» при мёртвой сессии.
    if session_error then
        return false, session_error
    end

    -- убрать кеш глав, которых больше нет в книге (удалены автором/модерацией):
    -- иначе файлы .rlcache живут в {cache}/{workId} бесконечно
    local remote_ids = {}
    for _, chapter in ipairs(chapters_remote) do remote_ids[tostring(chapter.id)] = true end
    for _, entry in ipairs(Storage:listDir(cache_dir) or {}) do
        local chapter_id = entry:match("^(%d+)%.html%.cache$")
        if chapter_id and not remote_ids[chapter_id] then
            -- глава удалена автором/модерацией: её знаки уходят из книги
            -- (итог синхронизации: −главы, −знаки)
            chapters_removed_n = chapters_removed_n + 1
            local old_len = cached_meta[chapter_id]
                and tonumber(cached_meta[chapter_id].text_length) or nil
            if old_len then
                delta_chars = delta_chars - old_len
            else
                delta_known = false
            end
            pcall(os.remove, cache_dir .. "/" .. entry)
        end
    end

    -- ---------------------------------------------------------------
    -- Ничего не скачалось, а файл и настройки не менялись: пересборка
    -- FB2 дала бы ТОТ ЖЕ файл. Так бывает у платных некупленных книг:
    -- раз в сутки «остывшая» закрытая глава уходит в to_fetch, сервер
    -- снова отказывает — и без этой проверки книга ежедневно
    -- пересобиралась и считалась «обновлённой», хотя текст не менялся
    -- (2026-12-25, «Хтонь мохнатый»: 15 закрытых глав, дата книги не
    -- менялась с 14 декабря). Суточная перепроверка закрытых глав при
    -- этом СОХРАНЯЕТСЯ — она дешёвая (один батч-запрос) и ловит
    -- покупку/открытие глав; её результат (свежие штампы locked_at)
    -- записывается в манифест.
    -- ---------------------------------------------------------------
    if not self:rebuildAfterProbe(prev_entry, {
            fetched_ok = fetched_ok,
            mode = mode,
            file_ok = prev_entry ~= nil and prev_entry.path ~= nil
                and self:fileExists(prev_entry.path),
            remote_date = details.lastModificationTime,
            local_date = prev_entry and prev_entry.last_modification_time or nil,
            add_cover = add_cover,
            add_images = add_images,
        }) then
        -- запоминаем результат перепроверки закрытых глав: свежие штампы —
        -- следующая проверка не раньше чем через сутки (LOCKED_RETRY_INTERVAL)
        prev_entry.locked_chapters = next(locked_chapters) and locked_chapters or nil
        prev_entry.locked_at = next(locked_at) and locked_at or nil
        if #failed_chapters > 0 then
            Trapper:info(T(_("Author.Today: %1 — перепроверка %2 глав не удалась (повторим при следующей синхронизации)"),
                details.title or work_id, #failed_chapters))
        end
        return self:finishWorkUnchanged(work_id, details, lib_work, prev_entry, stats, add_cover)
    end

    -- сборка FB2 из всего кеша (в порядке сервера)
    local chapters_for_fb2 = {}
    local cached_any = 0
    for _, chapter in ipairs(chapters_remote) do
        if not (chapter.isAvailable == false or chapter.isDraft == true) then
            local path = ATUtils.chapterCachePath(cache_root, work_id, chapter.id)
            local html = Storage:readFile(path)
            if html then
                cached_any = cached_any + 1
                chapters_for_fb2[#chapters_for_fb2 + 1] = {
                    id = tostring(chapter.id),
                    title = chapter.title,
                    html = html,
                }
            end
        end
    end

    if cached_any == 0 then
        -- подробная диагностика: почему не скачалось ни одной главы
        local drafts, hidden = 0, 0
        for _, chapter in ipairs(chapters_remote) do
            if chapter.isDraft == true then
                drafts = drafts + 1
            elseif chapter.isAvailable == false then
                hidden = hidden + 1
            end
        end
        local diag = T(_("Глав в книге: %1, доступно: %2, черновики: %3, недоступны: %4."),
            #chapters_remote, #chapters_remote - drafts - hidden, drafts, hidden)
        if #failed_chapters > 0 then
            diag = diag .. "\n" .. _("Первая ошибка: ") .. failed_chapters[1]
        end
        return false, diag
    end

    -- объём файла (для дельт следующих синхронизаций): сумма знаков глав,
    -- вошедших в сборку, — textLength из details/кеша
    local file_chars = 0
    for _, chapter in ipairs(chapters_for_fb2) do
        local m = cached_meta[chapter.id]
        if m and tonumber(m.text_length) then
            file_chars = file_chars + tonumber(m.text_length)
        end
    end

    local annotation_html = details.annotation or ""
    if details.authorNotes and details.authorNotes ~= "" then
        annotation_html = annotation_html .. "<p></p>" .. details.authorNotes
    end

    local work = {
        id = work_id,
        title = details.title or lib_work.title or ("Книга " .. work_id),
        author = details.authorFIO or lib_work.authorFIO or "",
        co_author = details.coAuthorFIO,
        series_title = details.seriesTitle,
        series_order = details.seriesOrder,
        work_form = details.workForm,
        tags = details.tags or {},
        annotation_html = annotation_html,
        cover = cover,
    }

    local xml_ok, xml = pcall(FB2.build, FB2, work, chapters_for_fb2, {
        add_cover = add_cover and cover ~= nil,
        add_images = add_images,
        fetch_image = function(url) return Client:downloadImage(url) end,
    })
    if not xml_ok or not xml then
        return false, "Ошибка сборки FB2: " .. tostring(xml)
    end

    local file_name = FB2:fileName(work)
    local path = Storage:getDownloadFolder() .. "/" .. file_name
    -- удалить старый файл, если имя изменилось
    if prev_entry and prev_entry.path and prev_entry.path ~= path then
        pcall(os.remove, prev_entry.path)
    end
    local write_ok = Storage:writeFile(path, xml)
    if not write_ok then
        return false, "Не удалось записать файл " .. file_name
    end

    -- файл пересобран (возможно, с новыми главами): пересчитываем позицию
    -- читателя под новый объём ДО синхронизации статуса — арбитраж и
    -- отправка на сервер увидят уже пересчитанную долю (см. метод)
    local progress_base = self:rescaleProgressAfterBuild(
        work_id, path, prev_entry, chapters_for_fb2)
    -- база должна быть видна арбитражу (pb_progress.syncBook читает манифест
    -- ДО saveWork новой записи ниже): сохраняем сразу, финальная запись
    -- перезапишет тем же значением
    if progress_base then
        prev_entry = prev_entry or { id = work_id }
        prev_entry.progress_base = progress_base
        Storage:saveWork(prev_entry, true)
    end

    local current_state = lib_work.inLibraryState
        or (prev_entry and prev_entry.in_library_state)
    local pushed = self:syncReadingStatus(work_id, details, path,
        current_state, prev_entry, lib_work)
    local manifest_entry = {
        id = work_id,
        title = work.title,
        author = work.author,
        path = path,
        in_library_state = current_state,
        last_sync = os.time(),
        chapters = {},
        -- доступ к книге: платная некупленная = ознакомительный фрагмент
        -- (значок ₽ в списках), закрытые главы — чтобы не пытаться снова
        locked_chapters = next(locked_chapters) and locked_chapters or nil,
        -- время блокировки закрытых глав (для суточного повтора проверки)
        locked_at = next(locked_at) and locked_at or nil,
        pushed_percent = pushed and pushed.percent or (prev_entry and prev_entry.pushed_percent),
        pushed_at = pushed and pushed.at or (prev_entry and prev_entry.pushed_at),
        -- база расчёта позиции: прочитано read знаков из total
        progress_base = progress_base,
        -- для пропуска неизменённых книг: дата изменения книги и настройки,
        -- с которыми файл собран (смена настроек требует пересборки)
        built_add_cover = add_cover,
        built_add_images = add_images,
        last_modification_time = details.lastModificationTime,
        -- объём для дельт итогов синхронизации (±знаки, ±главы)
        text_chars = file_chars,
        chapter_count = #chapters_for_fb2,
    }
    -- доступ к книге (значок ₽), обложка, форма/цикл/жанры, завершённость —
    -- общий снимок details
    applyDetailsSnapshot(manifest_entry, details)
    if pushed then updateProgressBase(manifest_entry, pushed.percent, pushed.at) end
    for _, chapter in ipairs(chapters_for_fb2) do
        manifest_entry.chapters[#manifest_entry.chapters + 1] = {
            id = chapter.id,
            title = chapter.title,
        }
    end
    Storage:saveWork(manifest_entry, true)

    if stats then
        local fresh_chapters = #to_fetch - #failed_chapters
        if not had_before then
            stats.fresh = stats.fresh + 1
        elseif fresh_chapters > 0 or #failed_chapters == 0 then
            stats.updated = stats.updated + 1
        else
            stats.unchanged = stats.unchanged + 1
        end
        recordBookUpdate(stats, {
            title = work.title,
            fresh = not had_before,
            chars_delta = delta_chars,
            chars_known = delta_known,
            chars_total = file_chars,
            chapters_added = chapters_added_n,
            chapters_removed = chapters_removed_n,
            chapters_total = #chapters_for_fb2,
        })
    end

    -- ошибки отдельных глав не считаем фатальными: книга скачана (возможно, частично)
    return true, nil
end

return AuthorToday
