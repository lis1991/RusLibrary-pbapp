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

function Menu.new(cls, o)
    o = o or {}
    setmetatable(o, cls)
    o._page = 1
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

--[[ Разметка страниц: возвращает blocks текущей страницы
{ { item=, idx=, y0=, y1=, lines={} } } и число страниц. Книга — блок
высотой (1 + #lines) строк шрифта + отбивка; текстовый блок — по метрике
inkview (TextRectHeight); обычный пункт — ui.row_h.
Нижняя граница body: блок, не влезающий целиком, уходит на следующую
страницу (разрыв книги посередине выглядит как глюк). ]]
function Menu:layout()
    local body_top, body_bottom = ui.HEADER_H + 8, ui.H() - ui.FOOTER_H
    local line_h = host.font_height()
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
    -- разметка и срез текущей страницы
    local blocks, npages = self:layout()
    if (self._page or 1) > npages then self._page = npages end
    if (self._page or 1) < 1 then self._page = 1 end
    local body_bottom = h - ui.FOOTER_H
    local shown, y = {}, 0
    for _, b in ipairs(blocks) do
        if b.page == self._page then
            b.y0 = ui.HEADER_H + 8 + y
            b.y1 = b.y0 + b.h
            shown[#shown + 1] = b
            y = y + b.h
        end
    end
    self._blocks = shown
    -- отрисовка блоков: текстовый блок — абзац с переносом по словам;
    -- книга — название/автор/объём на отдельных строках, между книгами
    -- тонкая линия; обычный пункт — строка ui.row_h
    local line_h = host.font_height()
    for i, b in ipairs(shown) do
        local item = b.item
        if is_block(item) then
            host.draw_text(ui.MARGIN, b.y0, w - 2 * ui.MARGIN, b.h - 8,
                item.text_block, ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.BLACK)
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
