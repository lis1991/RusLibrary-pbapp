--[[ koshim/menu.lua — полноэкранное меню в объёме main.lua:

  local menu = Menu:new{ title, item_table, is_enable_shortcut,
                         is_borderless, is_popout, show_parent }
  menu.close_callback = function() ... end

Пункты item_table — { text, callback }, текстовые блоки { text_block } и
книги-карточки { text, card = {...}, callback } (см. v1.2+ ниже; прежний
трёхстрочный формат { text, subtitle, info } поддерживается как
совместимый — тонкий разделитель между книгами). Обычные пункты — одна
строка высотой ui.row_h («под палец»), книга — блок из 2-3 строк по высоте
шрифта с отступом.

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

v1.4 (скетч пользователя 2026-12-20 — «наскальные надписи» как ТЗ):
полоса под шапкой стала ТУЛБАРОМ и есть в каждом меню/списке:
  «← Выход» — левая треть, прижата к левому краю (в корневом меню
  закрывает модуль, на уровне стека — возвращается выше);
  «Сортировка» — центральная треть, одно слово без пояснений (только
  там, где сортировка есть — menu.sort = { callback = … });
  «Вид: список»/«Вид: обложки» — правая треть, прижата к правому краю,
  подпись БЕЗ поясняющей надписи (только там, где списку есть что
  показывать картинками — menu.toggle). Зоны нажатия вертикально
  накрывают шапку и полосу верхнего статуса («запрос N: …»): тап в
  верхнюю полосу над кнопкой нажимает её. Крестик шапки остаётся
  запасным путём закрытия (BACK-клавиша и close_callback как раньше).
Карточка v1.5: название в одну строку, если влезает (автор поджимается
вверх), словесные статусы ОДНОЙ строкой через «|» (завершение | полка |
финансовый индикатор), нижняя строка — слоты ФИКСИРОВАННОЙ ширины:
[↓ скачана | плейсхолдер] [✓ актуальна | ! на сервере новее |
плейсхолдер], затем дата обновления на сервере, затем разница объёма
(«+80,00к зн.» — card.size_label, готовит модуль). Полоса прогресса —
5 px, поднята над нижней кромкой.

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
    -- Тулбар есть в каждом меню: «← Выход» по умолчанию (тот же смысл, что
    -- крестик шапки/BACK — close_callback); модуль может подменить кнопку
    -- (AT: выход = уровень вверх либо закрытие модуля). Сортировка и вид —
    -- только там, где есть смысл (menu.sort / menu.toggle).
    o.back = o.back or { text = "← Выход" }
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

-- Полоса-тулбар под шапкой (выход/сортировка/вид): высота и верхний
-- отступ body для layout/paint — один источник метрик. Тулбар есть в
-- КАЖДОМ меню (по умолчанию рисуется «← Выход»), поэтому отступ всегда.
local function toolbar_h()
    return host.font_height() + 14
end

local function body_top_offset(self)
    return toolbar_h() + 4
end

--[[ Отрисовка тулбара (v1.4). Трети: «← Выход» прижата к левому краю,
«Сортировка» в центре (если задана menu.sort), «Вид: …» прижата к правому
краю (если задан menu.toggle). Возвращает хит-зоны для handle_tap; зоны
начинаются от y=0 — шапка и полоса верхнего статуса продолжают кнопки
(тап в верхнюю полосу над кнопкой нажимает её, п.6 ТЗ). id: 4 — выход,
6 — сортировка, 5 — вид. ]]
local function paint_toolbar(self)
    local w = ui.W()
    local y0 = ui.HEADER_H + 2
    local h = toolbar_h()
    host.fill_area(0, y0, w, h, ui.LIGHT)
    local bw = math.floor(w / 3)
    local zones = {}
    local function draw_btn(x0, x1, label, color)
        host.fill_area(x0 + 4, y0 + 3, x1 - x0 - 8, h - 6, ui.PAPER)
        host.draw_text(x0 + 4, y0 + 3, x1 - x0 - 8, h - 6, tostring(label),
            ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, color)
    end
    -- «← Выход»: callback модуля (уровень вверх / закрытие модуля);
    -- по умолчанию — тот же путь, что крестик шапки (close_callback)
    local back_text = self.back and self.back.text or "← Выход"
    draw_btn(0, bw, back_text, ui.BLACK)
    zones[#zones + 1] = { x0 = 0, x1 = bw, y0 = 0, y1 = y0 + h, id = 4 }
    -- «Сортировка» — одно слово, только где список сортируется; текст
    -- может быть функцией (lazy-подпись «Запрос: …» у поиска) — вычисляется
    -- при отрисовке, как у «Вида»
    if self.sort then
        local sort_text = self.sort.text or "Сортировка"
        if type(sort_text) == "function" then sort_text = sort_text() end
        draw_btn(bw, 2 * bw, sort_text, ui.BLACK)
        zones[#zones + 1] = { x0 = bw, x1 = 2 * bw, y0 = 0, y1 = y0 + h, id = 6 }
    end
    -- «Вид: список/обложки» — без поясняющей надписи (п.4 ТЗ)
    if self.toggle then
        local toggle_text = self.toggle.text or ""
        if type(toggle_text) == "function" then toggle_text = toggle_text() end
        draw_btn(2 * bw, w, toggle_text, ui.DARK)
        zones[#zones + 1] = { x0 = 2 * bw, x1 = w, y0 = 0, y1 = y0 + h, id = 5 }
    end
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

-- Число символов UTF-8: байты минус байты продолжения (кириллица — 2 байта
-- на символ, без поправки оценка длины названия удваивается).
local function utf8_chars(s)
    local _, cont = tostring(s or ""):gsub("[\128-\191]", "")
    return #s - cont
end

-- Оценка числа строк названия (п.7 ТЗ: короткое название — автор поджат
-- вверх). Ошибаемся СТРОГО в сторону большего числа строк. На устройстве
-- ширина измеряется НАСТОЯЩИМ шрифтом (host.text_width -> inkview
-- StringWidth) с имитацией переноса по словам — как рисует DrawTextRect.
-- Без биндинга (тесты/старые хосты) — оценка по средней ширине глифа:
-- 0.62 высоты шрифта. Прежние 0.58 недосчитывали строку у названий
-- КАПСОМ (буква капса в среднем до 0.73 высоты: замер FreeSansFull),
-- вторая строка названия ложилась прямо на автора — «наезжание текста»
-- в окне скачанных книг.
local function est_title_lines(title, width, line_h)
    local measure = host.text_width
    if type(measure) == "function" then
        local lines, cur = 1, 0
        local space = tonumber(measure(" ")) or 0
        for word in tostring(title or ""):gmatch("%S+") do
            local w = tonumber(measure(word)) or 0
            if cur > 0 and cur + space + w > width then
                lines = lines + 1
                cur = w
            else
                cur = (cur > 0) and (cur + space + w) or w
            end
            -- слово шире строки: DrawTextRect порежет его на несколько
            while cur > width and cur > 0 do
                lines = lines + 1
                cur = cur - width
            end
        end
        return lines
    end
    local per_line = math.max(1, math.floor(width / (line_h * 0.62)))
    if utf8_chars(title) <= per_line then return 1 end
    return 2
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

-- Карточка книги — по скетчам пользователя (v1.6): слева компактная
-- обложка, справа сверху вниз — название (в одну строку, если влезает —
-- автор поджат вверх), автор, словесные статусы ОДНОЙ строкой через «|»;
-- нижняя строка — слоты ФИКСИРОВАННОЙ ширины: [↓ скачана / плейсхолдер]
-- [✓ актуальна / ! на сервере новее / плейсхолдер], дата обновления на
-- сервере, разница объёма («+80,00к зн.» — card.size_label, готовит
-- модуль); под ней — полоса прогресса (5 px, поднята над нижней кромкой).
-- ПРОСТОЙ ВИД СПИСКА — та же карточка БЕЗ обложки (претензия 2026-12-20):
-- если у карточки нет ни одного источника обложки (cover_id/cover_url/
-- cover_path), обложка не рисуется вовсе и МЕСТА НЕ РЕЗЕРВИРУЕТ — все
-- элементы текста идут от левого поля. Прежние lines = {...} рисуются
-- как раньше (совместимость).
local function paint_card(item, b, line_h, gen)
    local w = ui.W()
    local card_h = b.y1 - b.y0
    local card = item.card or {}
    host.fill_area(0, b.y0, w, card_h, ui.PAPER)
    local cover_h = card_h - 8
    -- card.big — обложка в треть ширины (шапка «О книге»); обычные карточки
    -- — компактный слот как раньше (0.6 высоты, не шире четверти экрана)
    local cover_w = card.big
        and math.max(60, math.floor(w / 3) - ui.MARGIN)
        or math.min(math.floor(cover_h * 0.6),
                    math.floor(w / 4) - 2 * ui.MARGIN)
    -- источник обложки есть — рисуем слот (обложку или инициал, пока байты
    -- не доехали); источника нет — простой вид, текст от левого поля
    local has_cover = card.cover_id ~= nil or card.cover_url ~= nil
        or card.cover_path ~= nil
    local tx = ui.MARGIN
    if has_cover then
        paint_cover(card, item.text, ui.MARGIN, b.y0 + 4, cover_w, cover_h, gen)
        tx = ui.MARGIN + cover_w + 10
    end
    local tw = w - tx - ui.MARGIN
    local bottom_y = b.y1 - line_h - 14 -- нижняя строка (слоты/дата/разница)
    local ly = b.y0 + 4
    -- п.7: название в одну строку, если влезает, — автор поджат вверх
    local title_lines = est_title_lines(item.text, tw, line_h)
    host.draw_text(tx, ly, tw, line_h * title_lines, tostring(item.text or ""),
        ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.BLACK)
    ly = ly + line_h * title_lines + 1
    if card.author and card.author ~= "" and ly + line_h <= bottom_y then
        host.draw_text(tx, ly, tw, line_h, tostring(card.author),
            ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.DARK)
        ly = ly + line_h + 1
    end
    -- словесные статусы одной строкой через «|» (п.9): завершение | полка |
    -- финансовый индикатор (строку собирает модуль в card.badges).
    -- ФИКС «наезжания текста» (окно скачанных книг): после статусов курсор
    -- ОБЯЗАН сдвинуться вниз — раньше card.lines («глав: N», «синх. …»)
    -- рисовались НА ТОЙ ЖЕ строке, что и статусы: и то и другое есть только
    -- у скачанных книг, поэтому наезд был виден именно там. Если строка не
    -- влезает до нижней полосы — не рисуем вовсе (не лезем на слоты).
    if card.badges and card.badges ~= "" and ly + line_h <= bottom_y then
        host.draw_text(tx, ly, tw, line_h, tostring(card.badges),
            ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.GRAY)
        ly = ly + line_h + 1
    end
    for _, text in ipairs(card.lines or {}) do
        if ly + line_h > bottom_y then break end
        host.draw_text(tx, ly, tw, line_h, tostring(text),
            ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.DARK)
        ly = ly + line_h + 1
    end
    -- нижняя строка (п.11): слоты фиксированной ширины — колонки ровные
    -- на всех карточках страницы; пустой слот — светлая плашка-плейсхолдер.
    -- card.no_slots (шапка «О книге») — строка библиотечных слотов/даты не
    -- рисуется вовсе: это не элемент списка, нижние индикаторы не к чему.
    local slot = line_h
    local function placeholder(x)
        host.fill_area(x, bottom_y + line_h - 10, 9, 9, ui.LIGHT)
    end
    if not card.no_slots then
    local mx = tx
    if card.downloaded then
        host.draw_text(mx, bottom_y, slot, line_h, "↓",
            ui.ALIGN_LEFT + ui.VALIGN_BOTTOM, ui.DARK)
    else
        placeholder(mx)
    end
    mx = mx + slot + 2
    if card.new_chapters then
        host.draw_text(mx, bottom_y, slot, line_h, "!",
            ui.ALIGN_LEFT + ui.VALIGN_BOTTOM, ui.BLACK)
    elseif card.synced then
        host.draw_text(mx, bottom_y, slot, line_h, "✓",
            ui.ALIGN_LEFT + ui.VALIGN_BOTTOM, ui.DARK)
    else
        placeholder(mx)
    end
    mx = mx + slot + 8
    -- дата — в ЛЕВОЙ половине текстовой зоны, разница объёма — в ПРАВОЙ:
    -- раньше оба бокса накрывали всю ширину, и длинная дата глифами
    -- заходила под «+80,00к зн.» (наезд в нижней строке скачанных книг).
    -- Коробки соприкасаются, но не перекрываются: DrawTextRect режет
    -- по своей ширине — тексты физически не могут лечь друг на друга.
    local mid_x = tx + math.floor(tw * 0.5)
    if card.date and card.date ~= "" then
        host.draw_text(mx, bottom_y, math.max(1, mid_x - mx - 4), line_h,
            tostring(card.date), ui.ALIGN_LEFT + ui.VALIGN_BOTTOM, ui.GRAY)
    end
    if card.size_label and card.size_label ~= "" then
        host.draw_text(mid_x, bottom_y, math.max(1, tx + tw - mid_x), line_h,
            tostring(card.size_label),
            ui.ALIGN_LEFT + ui.VALIGN_BOTTOM, ui.DARK)
    end
    end -- card.no_slots
    -- полоса прогресса чтения — 5 px, поднята на 4-5 px над кромкой (п.10)
    if card.progress then
        local pct = tonumber(card.progress) or 0
        if pct < 0 then pct = 0 elseif pct > 100 then pct = 100 end
        host.fill_area(tx, b.y1 - 9, tw, 5, ui.LIGHT)
        if pct > 0 then
            host.fill_area(tx, b.y1 - 9,
                math.max(3, math.floor(tw * pct / 100 + 0.5)), 5, ui.DARK)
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
            -- «большая» карточка (card.big — шапка окна «О книге»): высота
            -- по пропорции книжной обложки (0.6), чтобы обложка шириной в
            -- треть экрана не сплющилась в четверть body; обычные карточки
            -- списков — как раньше, четверть body (скетч: 4 книги на экран)
            if item.card.big then
                local big_w = math.max(60, math.floor(ui.W() / 3) - ui.MARGIN)
                h = math.ceil(big_w / 0.6) + 8
            else
                h = card_h
            end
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
    -- полоса-тулбар: «← Выход» (левая треть) / «Сортировка» (центр) /
    -- «Вид: …» (правая треть) — зоны накрывают шапку и верхний статус
    self._toggle_zones = paint_toolbar(self)
    local top_extra = body_top_offset(self)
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
    -- тулбар: «← Выход» (id=4), «Сортировка» (id=6), «Вид» (id=5); зоны
    -- начинаются от y=0 — тап в шапке/верхнем статусе над кнопкой её жмёт
    for _, z in ipairs(self._toggle_zones or {}) do
        if x >= z.x0 and x <= z.x1 and y >= z.y0 and y <= z.y1 then
            if z.id == 4 then
                local cb = self.back and self.back.callback
                if not cb and self.close_callback then cb = self.close_callback end
                if cb then cb() end
            elseif z.id == 6 and self.sort and self.sort.callback then
                self.sort.callback()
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
