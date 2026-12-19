--[[ koshim/menu.lua — полноэкранное меню в объёме main.lua:

  local menu = Menu:new{ title, item_table, is_enable_shortcut,
                         is_borderless, is_popout, show_parent }
  menu.close_callback = function() ... end

Пункты item_table — { text, callback } и, ДЛЯ КНИГ, трёхстрочные:
{ text = «название», subtitle = «автор», info = «объём/статусы», callback }.
(По требованию пользователя: книга = 3 строки — название, автор, объём;
между книгами тонкая линия-разделитель.) Обычные пункты — одна строка
высотой ui.row_h («под палец»), книга — блок из 2-3 строк по высоте шрифта
с отступом. subtitle/info из KOReader-семантики не приходят — их ставит
только наш main.lua (workRowMenuItem/buildLibraryBookRow).

v1.2 (вид-карточки): пункт с полем card = { cover_id = «ключ обложки»,
cover_url = «откуда докачать», lines = {...}, badge = «строка статусов» }
рисуется КАРТОЧКОЙ — обложка слева, название и строки справа.
Обложки живут ТОЛЬКО в оперативке:
menu.card_page_fetch = function(card) return байты|nil end вызывается
перед отрисовкой страницы для карточек без данных, байты складываются в
пул (menu.card_page_pool — общий для списка, иначе у виджета свой), пул
чистится от карточек прошлой страницы; host.draw_image_data декодирует
байты и хранит битмапы по поколению (экран×страница) — ушли со страницы,
из памяти выкинуто.

v1.3 (скетч пользователя — «наскальная живопись» принята как ТЗ):
карточка — компактная строка, на экране 4 книги. Структура: название
(до 2 строк), автор, строка бейджей («читаю • онгоинг»), нижняя строка —
птичка синхронизации, точка «есть новые главы», дата обновления, под ней
полоса прогресса чтения. Поля card:
  author       = «автор» (строка);
  badges       = «читаю • онгоинг» (строка, рисуется если влезает);
  synced       = true — «✓» (скачана и актуальна), false — «·» (скачана,
                 но на сервере новее), nil — слота нет вовсе (не скачана);
  new_chapters = true — точка перед датой;
  date         = «дд.мм.гг» — дата обновления;
  progress     = 0..100 — полоса чтения (3 px у нижней кромки);
  selected     = true — рамка выделения («синхронизировать отмеченные»).
Прежние lines = {...} поддерживаются как прежде (поле badge снято — его
никто не задавал). Полоса-переключатель вида под шапкой:
menu.toggle = { text = «Вид: …», callback } — одна строка, тап переключил;
menu.back = { text = «← Назад», callback } — кнопка возврата в левой трети
той же строки (списки Яндекс Книг: назад + переключатель на одной полосе).

Контракт Menu:onMenuSelect из KOReader, на который опирается renderMenu():
после выбора пункта БЕЗ sub_item_table вызывается close_callback, и меню
ОСТАЁТСЯ на экране (перерисовку делает сам колбэк через refreshMenu).
Закрытие «крестиком» — тап по левому краю шапки — тоже close_callback
(это путь разбора стека).

Прокрутка постраничная (в браузере библиотеки сотни книг), блоки —
переменной высоты, страница наполняется «первым подходящим». Нижняя полоса
(по требованию пользователя — обычные кнопки листания): слева «стр. назад»,
справа «вперёд», в центре «N/M, пунктов: X» (в старом центре треть экрана
строка не влезала — теперь центр вдвое шире, а текст короче). ]]
local host = require("host")
local ui = require("ui")
local oop = require("koshim.oop")
local refresh = require("koshim.refresh")

local Menu = oop.extend(nil, {})
local CLOSE_ZONE = 64 -- ширина зоны «×» в шапке, px
local BASE_SERIAL = 0 -- счётчик экранов: поколение кеша обложек host

function Menu.new(cls, o)
    o = o or {}
    setmetatable(o, cls)
    o._page = 1
    -- Пул обложек карточек — ТОЛЬКО оперативка: свои байты или общий от
    -- списка (card_page_pool — переживает refreshMenu, виджет пересоздаётся,
    -- а пул живёт на уровне меню/стека); вместе с экраном пул умирает.
    o._cover_pool = o.card_page_pool or {}
    -- Поколение кеша host.draw_image_data: уникально на экран×страницу —
    -- сменилось (новый экран или листание) → host выкидывает декодированные
    -- битмапы прошлых страниц (в памяти только то, что на экране).
    BASE_SERIAL = BASE_SERIAL + 1
    o._image_base = BASE_SERIAL
    return o
end

-- Число видимых строк пункта: книга (subtitle/info) — 2-3, обычный — 0
-- (рисуется в строку ui.row_h с вертикальным центрированием).
local function block_lines(item)
    local lines = {}
    if item.subtitle and item.subtitle ~= "" then lines[#lines + 1] = item.subtitle end
    if item.info and item.info ~= "" then lines[#lines + 1] = item.info end
    return lines
end

local function is_book(item)
    return #block_lines(item) > 0
end

-- Блок текста с переносом по словам (описание/сводка на экране-меню
-- перед списком: пункты { text_block = … } из main.lua openListWithIntro).
-- Пункта-книги не имеет, тапы глотаются (см. handle_tap: callback нет).
local function is_block(item)
    return type(item.text_block) == "string" and item.text_block ~= ""
end

-- Карточка книги (вид с обложками): item.card = { image, lines, badge }.
local function is_card(item)
    return type(item.card) == "table"
end

-- Полоса под шапкой (переключатель вида + кнопка «← Назад»): высота и
-- верхний отступ body для layout/paint — один источник метрик.
local function toggle_h()
    return host.font_height() + 14
end

local function body_top_offset(self)
    return (self.toggle or self.back) and (toggle_h() + 4) or 0
end

--[[ Отрисовка полосы-переключателя. Зоны: id=4 — «← Назад» (левая треть,
если задан menu.back), id=5 — переключатель вида (вся полоса или правые
две трети). Возвращает хит-зоны для handle_tap. ]]
local function paint_toggle(self)
    local w = ui.W()
    local y0 = ui.HEADER_H + 2
    local h = toggle_h()
    host.fill_area(0, y0, w, h, ui.LIGHT)
    local zones = {}
    local x_toggle = ui.MARGIN
    local w_toggle = w - 2 * ui.MARGIN
    if self.back then
        local bw = math.floor(w / 3)
        host.fill_area(ui.MARGIN, y0 + 3, bw - ui.MARGIN - 4, h - 6, ui.PAPER)
        host.draw_text(ui.MARGIN, y0 + 3, bw - ui.MARGIN - 4, h - 6,
            self.back.text or "← Назад",
            ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.BLACK)
        zones[#zones + 1] = { x0 = 0, x1 = bw, y0 = y0, y1 = y0 + h, id = 4 }
        x_toggle = bw + 4
        w_toggle = w - x_toggle - ui.MARGIN
    end
    host.fill_area(x_toggle, y0 + 3, w_toggle, h - 6, ui.PAPER)
    -- текст может быть функцией: подпись перечитывается на каждой
    -- перерисовке (переключатель вида «список ⟷ карточки»)
    local toggle_text = self.toggle and self.toggle.text or ""
    if type(toggle_text) == "function" then toggle_text = toggle_text() end
    host.draw_text(x_toggle, y0 + 3, w_toggle, h - 6,
        tostring(toggle_text),
        ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.DARK)
    zones[#zones + 1] = { x0 = x_toggle, x1 = x_toggle + w_toggle,
        y0 = y0, y1 = y0 + h, id = 5 }
    host.fill_area(0, y0 + h, w, 1, ui.LIGHT)
    return zones
end

-- Первый UTF-8 символ строки (заглушка карточки: инициал названия);
-- %a в Lua-паттернах не берёт кириллицу, поэтому читаем байты вручную.
local function first_char(s)
    s = tostring(s or ""):gsub("^%s+", "")
    if s == "" then return nil end
    local c = s:byte(1)
    local len = 1
    if c >= 0xF0 then len = 4 elseif c >= 0xE0 then len = 3
    elseif c >= 0xC0 then len = 2 end
    return s:sub(1, len)
end

-- Обложка карточки: рамка, картинка (host.draw_image_data по БАЙТАМ из
-- пула RAM — на диск обложки карточек не пишутся) или заглушка с инициалом
-- названия (байтов нет / прошивка не декодирует).
local function paint_cover(card, title, x, y, w, h, gen)
    host.fill_area(x, y, w, h, ui.DARK) -- рамка 1px
    local ok_image = false
    if card and card.image_data and host.draw_image_data then
        ok_image = host.draw_image_data(card.image_data,
            x + 1, y + 1, w - 2, h - 2, gen)
    end
    if not ok_image then
        host.fill_area(x + 1, y + 1, w - 2, h - 2, ui.LIGHT)
        host.draw_text(x + 1, y + 1, w - 2, h - 2, first_char(title) or "··",
            ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.GRAY)
    end
end

-- Карточка книги — по скетчу пользователя: слева компактная обложка,
-- справа сверху вниз — название (до 2 строк), автор, строка бейджей
-- («читаю • онгоинг»); нижняя строка — птичка синхронизации (✓ — скачана
-- и актуальна, «·» — скачана, но сервер новее; nil — слота нет), точка
-- «есть новые главы», дата обновления; под ней — полоса прогресса.
-- Прежние lines = {...} рисуются как раньше (совместимость).
local function paint_card(item, b, line_h, gen)
    local w = ui.W()
    local card_h = b.y1 - b.y0
    local card = item.card or {}
    host.fill_area(0, b.y0, w, card_h, ui.PAPER)
    local cover_h = card_h - 8
    local cover_w = math.min(math.floor(cover_h * 0.6),
                             math.floor(w / 4) - 2 * ui.MARGIN)
    paint_cover(card, item.text, ui.MARGIN, b.y0 + 4, cover_w, cover_h, gen)
    local tx = ui.MARGIN + cover_w + 10
    local tw = w - tx - ui.MARGIN
    local bottom_y = b.y1 - line_h - 8 -- нижняя строка (птичка/точка/дата)
    local ly = b.y0 + 4
    host.draw_text(tx, ly, tw, line_h * 2, tostring(item.text or ""),
        ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.BLACK)
    ly = ly + line_h * 2 + 1
    if card.author and card.author ~= "" then
        host.draw_text(tx, ly, tw, line_h, tostring(card.author),
            ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.DARK)
        ly = ly + line_h + 1
    end
    if card.badges and card.badges ~= "" and ly + line_h <= bottom_y then
        host.draw_text(tx, ly, tw, line_h, tostring(card.badges),
            ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.GRAY)
    end
    for _, text in ipairs(card.lines or {}) do
        if ly + line_h > bottom_y then break end
        host.draw_text(tx, ly, tw, line_h, tostring(text),
            ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.DARK)
        ly = ly + line_h + 1
    end
    -- нижняя строка: птичка синхронизации, точка «новые главы», дата
    local mx = tx
    if card.synced ~= nil then
        host.draw_text(mx, bottom_y, line_h, line_h,
            card.synced and "✓" or "·",
            ui.ALIGN_LEFT + ui.VALIGN_BOTTOM,
            card.synced and ui.DARK or ui.GRAY)
        mx = mx + line_h + 4
    end
    if card.new_chapters then
        host.fill_area(mx, bottom_y + line_h - 7, 7, 7, ui.DARK)
        mx = mx + 15
    end
    if card.date and card.date ~= "" then
        host.draw_text(mx, bottom_y, tx + tw - mx, line_h,
            tostring(card.date), ui.ALIGN_LEFT + ui.VALIGN_BOTTOM, ui.GRAY)
    end
    -- полоса прогресса чтения — 3 px у нижней кромки карточки
    if card.progress then
        local pct = tonumber(card.progress) or 0
        if pct < 0 then pct = 0 elseif pct > 100 then pct = 100 end
        host.fill_area(tx, b.y1 - 5, tw, 3, ui.LIGHT)
        if pct > 0 then
            host.fill_area(tx, b.y1 - 5,
                math.max(3, math.floor(tw * pct / 100 + 0.5)), 3, ui.DARK)
        end
    end
    -- выделение («синхронизировать отмеченные») — рамка карточки
    if card.selected then
        host.fill_area(0, b.y0, w, 2, ui.DARK)
        host.fill_area(0, b.y1 - 2, w, 2, ui.DARK)
        host.fill_area(0, b.y0, 2, card_h, ui.DARK)
        host.fill_area(w - 2, b.y0, 2, card_h, ui.DARK)
    end
end

--[[ Разметка страниц: возвращает blocks текущей страницы
{ { item=, idx=, y0=, y1=, lines={} } } и число страниц. Книга — блок
высотой (1 + #lines) строк шрифта + отбивка; текстовый блок — по метрике
inkview (TextRectHeight); карточка — четверть body (4 книги на экран);
обычный пункт — ui.row_h. Полоса-переключателя сдвигает body вниз.
Нижняя граница body: блок, не влезающий целиком, уходит на следующую
страницу (разрыв книги посередине выглядит как глюк). ]]
function Menu:layout()
    local body_top = ui.HEADER_H + 8 + body_top_offset(self)
    local body_bottom = ui.H() - ui.FOOTER_H
    local line_h = host.font_height()
    -- карточка — четверть body (скетч: 4 книги на экран); минимум — 4
    -- строки шрифта (название×2 + низ), чтобы карточка не схлопнулась
    local card_h = math.max(line_h * 4, math.floor((body_bottom - body_top) / 4))
    local body_width = ui.W() - 2 * ui.MARGIN
    local n = self.item_table and #self.item_table or 0
    local blocks, page = {}, 1
    local y = body_top
    for idx, item in ipairs(self.item_table or {}) do
        local lines = block_lines(item)
        local h
        if is_block(item) then
            -- высота переносимого текста — метрикой inkview; без биндинга
            -- (мок хоста в тестах) — оценка по средней ширине символа
            local ok, th = pcall(host.text_height, body_width,
                item.text_block, ui.ALIGN_LEFT + ui.VALIGN_TOP)
            if not ok or type(th) ~= "number" or th <= 0 then
                local chars = math.max(1, math.floor(body_width / (line_h * 0.52)))
                th = math.ceil(#item.text_block / chars) * line_h
            end
            h = th + 8 -- отбивка до следующего пункта
        elseif is_card(item) then
            h = card_h
        elseif is_book(item) then
            h = (#lines + 1) * line_h + 6 -- книга: строки + отбивка
        else
            h = ui.row_h
        end
        if y + h > body_bottom and y > body_top then
            page = page + 1
            y = body_top
        end
        blocks[#blocks + 1] = { item = item, idx = idx, page = page,
            y0 = y, lines = lines, h = h }
        y = y + h
    end
    return blocks, page
end

function Menu:paint()
    self._page = self._page or 1
    ui.clear()
    local w, h = ui.W(), ui.H()
    -- шапка: зона закрытия + заголовок
    host.fill_area(0, 0, w, ui.HEADER_H, ui.LIGHT)
    host.fill_area(0, ui.HEADER_H, w, 2, ui.DARK)
    host.draw_text(ui.MARGIN, 0, CLOSE_ZONE - ui.MARGIN, ui.HEADER_H, "x",
        ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.BLACK)
    host.draw_text(CLOSE_ZONE, 0, w - CLOSE_ZONE - ui.MARGIN, ui.HEADER_H,
        tostring(self.title or ""), ui.ALIGN_LEFT + ui.VALIGN_MIDDLE, ui.BLACK)
    -- полоса-переключатель вида / «← Назад» (если заданы)
    self._toggle_zones = nil
    local top_extra = body_top_offset(self)
    if top_extra > 0 then
        self._toggle_zones = paint_toggle(self)
    end
    -- разметка и срез текущей страницы
    local blocks, npages = self:layout()
    if (self._page or 1) > npages then self._page = npages end
    if (self._page or 1) < 1 then self._page = 1 end
    local body_top = ui.HEADER_H + 8 + top_extra
    local line_h = host.font_height()
    local shown, y = {}, 0
    for _, b in ipairs(blocks) do
        if b.page == self._page then
            b.y0 = body_top + y
            b.y1 = b.y0 + b.h
            shown[#shown + 1] = b
            y = y + b.h
        end
    end
    self._blocks = shown
    -- Обложки страницы — ТОЛЬКО в оперативке (решение пользователя: скачали
    -- отрисовали, страницу пролистали — из памяти выкинули). Перед
    -- отрисовкой добираем недостающие байты через card_page_fetch (сеть
    -- внутри отрисовки страницы карточек: ~3 запроса, дальше из пула),
    -- выкидываем из пула всё, что не на текущей странице, и рисуем.
    local gen = (self._image_base or 0) * 1000 + (self._page or 1)
    if self.card_page_fetch then
        local wanted = {}
        for _, b in ipairs(shown) do
            local card = b.item.card
            if type(card) == "table" and card.cover_id then
                wanted[card.cover_id] = true
                if self._cover_pool[card.cover_id] == nil then
                    local ok, data = pcall(self.card_page_fetch, card)
                    -- false — неудача запомнена до смены страницы (не долбим
                    -- сеть на каждой перерисовке), nil из fetch — то же
                    self._cover_pool[card.cover_id] = (ok and data) or false
                end
                local data = self._cover_pool[card.cover_id]
                if data then card.image_data = data end
            end
        end
        for id in pairs(self._cover_pool) do
            if not wanted[id] then self._cover_pool[id] = nil end
        end
    end
    -- отрисовка блоков: текстовый блок — абзац с переносом по словам;
    -- карточка — обложка слева, текст справа; книга — название/автор/объём
    -- на отдельных строках, между книгами тонкая линия; обычный пункт —
    -- строка ui.row_h
    for i, b in ipairs(shown) do
        local item = b.item
        if is_block(item) then
            host.draw_text(ui.MARGIN, b.y0, w - 2 * ui.MARGIN, b.h - 8,
                item.text_block, ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.BLACK)
        elseif is_card(item) then
            paint_card(item, b, line_h, gen)
            if i < #shown then
                host.fill_area(0, b.y1 - 1, w, 1, ui.LIGHT)
            end
        elseif is_book(item) then
            host.fill_area(0, b.y0, w, b.h, ui.PAPER)
            local ly = b.y0
            host.draw_text(ui.MARGIN, ly, w - 2 * ui.MARGIN, line_h,
                tostring(item.text or ""), ui.ALIGN_LEFT + ui.VALIGN_TOP,
                ui.BLACK)
            ly = ly + line_h
            for li, text in ipairs(b.lines) do
                host.draw_text(ui.MARGIN, ly, w - 2 * ui.MARGIN, line_h, text,
                    ui.ALIGN_LEFT + ui.VALIGN_TOP,
                    li == 1 and ui.DARK or ui.GRAY)
                ly = ly + line_h
            end
            -- тонкий разделитель после книги (кроме последнего блока)
            if i < #shown then
                host.fill_area(0, b.y1 - 2, w, 1, ui.LIGHT)
            end
        else
            host.fill_area(0, b.y0, w, ui.row_h,
                item.highlight and ui.LIGHT or ui.PAPER)
            host.draw_text(ui.MARGIN, b.y0, w - 2 * ui.MARGIN, ui.row_h,
                tostring(item.text or ""),
                ui.ALIGN_LEFT + ui.VALIGN_MIDDLE, item.color or ui.BLACK)
            host.fill_area(0, b.y0 + ui.row_h - 1, w, 1, ui.LIGHT)
        end
    end
    self._npages = npages
    self._n_items = self.item_table and #self.item_table or 0
    -- нижняя полоса: кнопки листания по краям, центр — компактный индикатор
    -- «N/M, пунктов: X» (в старом виде «стр. 2 из 3, пунктов: 31» центр
    -- треть экрана не влезал в одну строку)
    local label = string.format("%d/%d, пунктов: %d", self._page, npages,
        self._n_items)
    self._foot = ui.footer_buttons(
        (self._page or 1) > 1 and "стр. назад" or false,
        (self._page or 1) < npages and "вперёд" or false,
        npages > 0 and label or nil)
    refresh.after_paint()
end

function Menu:handle_tap(x, y)
    -- полоса-переключатель: «← Назад» (id=4) и сам переключатель (id=5)
    for _, z in ipairs(self._toggle_zones or {}) do
        if x >= z.x0 and x <= z.x1 and y >= z.y0 and y <= z.y1 then
            if z.id == 4 and self.back and self.back.callback then
                self.back.callback()
            elseif z.id == 5 and self.toggle and self.toggle.callback then
                self.toggle.callback()
            end
            return true
        end
    end
    local zone = ui.hit_footer(self._foot, x, y)
    if zone == 1 and (self._page or 1) > 1 then
        self._page = self._page - 1
        self:paint()
        return true
    end
    if zone == 2 and (self._page or 1) < (self._npages or 1) then
        self._page = self._page + 1
        self:paint()
        return true
    end
    if zone then return true end -- центр-индикатор / недоступная кнопка
    for _, b in ipairs(self._blocks or {}) do
        if y >= b.y0 and y <= b.y1 then
            local item = b.item
            if item and type(item.callback) == "function" then
                item.callback()
                -- контракт onMenuSelect: пункт без подменю -> close_callback
                if not item.sub_item_table and self.close_callback then
                    self.close_callback()
                end
            end
            return true
        end
    end
    if y <= ui.HEADER_H and x <= CLOSE_ZONE then
        if self.close_callback then self.close_callback() end
        return true
    end
    return true -- меню полноэкранное: тапы мимо строк глотаем
end

function Menu:handle_key(key)
    if key == 0x1b then -- BACK = закрыть (крестик в шапке)
        if self.close_callback then self.close_callback() end
        return true
    end
    return false
end

return Menu
