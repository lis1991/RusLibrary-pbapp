--[[
ui.lua — минимальный immediate-mode UI поверх C-хоста "host".
Никаких виджетов: приложение рисует экран по требованию (app.draw()) и
разбирает тапы по координатам. Э-экран: полная перерисовка (FullUpdate).

Хит-зоны: строки списка (ui.list, высота 2 шрифта) и кнопка в футере
(ui.footer_bar, треть ширины экрана) — размер «под палец».

Константы ALIGN_*/VALIGN_* совпадают с inkview.h:
  ALIGN_LEFT=1, ALIGN_CENTER=2, ALIGN_RIGHT=4, ALIGN_FIT=8,
  VALIGN_TOP=16, VALIGN_MIDDLE=32, VALIGN_BOTTOM=64.
]]

local host = require("host")

local ui = {
    ALIGN_LEFT = 1, ALIGN_CENTER = 2, ALIGN_RIGHT = 4, ALIGN_FIT = 8,
    VALIGN_TOP = 16, VALIGN_MIDDLE = 32, VALIGN_BOTTOM = 64,

    BLACK = 0x000000, DARK = 0x333333, GRAY = 0x888888,
    LIGHT = 0xdddddd, PAPER = 0xffffff,
}

local font_name = "Liberation"
local font_size = nil

-- Шрифты, поставляемые в пакете приложения (lua/ рядом с бинарем):
-- 1) FreeSansFull.ttf — ОСНОВНОЙ: слитный шрифт (сборка —
--    tools/build_freesans_full.py): векторные глифы FreeSans (латиница,
--    кириллица, греческий, …) + все недостающие codepoints из
--    UnifontExMono (CJK, арабица, символы). Пер-глифовый фолбэк зашит
--    прямо в cmap на этапе сборки — как CreDocument.fallback_fonts у
--    KOReader, только без участия читалки: inkview глифы между шрифтами
--    не подставляет, а рисует единым шрифтом всё, что есть в cmap.
-- 2) FreeSans.ttf — прежний основной; запасной, если слитный не открылся
--    на прошивке (12+ MB и 65k глифов — не всякий менеджер шрифтов ест).
-- 3) UnifontExMono.ttf — последний запасной с почти полным покрытием
--    Unicode; в пакете остаётся и как источник для пересборки слитного.
-- По короткому имени прошивочный OpenFont ищет ТОЛЬКО в своих каталогах
-- (/ebrmain/fonts, /usr/share/fonts) — и на НЕЗНАКОМОЕ имя не возвращает
-- ошибку, а МОЛЧА подставляет дефолтный шрифт прошивки: «ok» в журнале
-- ложно, а на экране старые квадраты (так произошло с первым пакетом
-- со слитным шрифтом: CI пакует шрифты в КОРЕНЬ каталога приложения,
-- а цепочка искала только в lua/). Поэтому полный путь — всегда первым,
-- причём в двух макетах: <exec_dir>/<имя> (макет CI) и
-- <exec_dir>/lua/<имя> (макет локальной сборки make). Короткое имя —
-- в самом конце и только как последний шанс (если пользователь сам
-- скопировал шрифты в /ebrmain/fonts). Итог каждого шага — ruslibrary.log.
local FONT_FILES = { "FreeSansFull.ttf", "FreeSans.ttf", "UnifontExMono.ttf" }

-- Выбор шрифта по приоритету (см. FONT_FILES выше). true — шрифт открыт.
-- explicit_name — шрифт, явно заданный пользователем в настройках (может
-- быть nil — тогда пакетные шрифты идут первыми, без «победы» дефолта).
local function open_font(size, explicit_name)
    local try_file = host.set_font_file
    -- Явная настройка font_name в <data_dir>/settings/author_today.lua —
    -- приоритет пользователя над пакетными шрифтами.
    if explicit_name and explicit_name ~= "" then
        if try_file and try_file(explicit_name, size) then return true end
        -- в настройке может быть и короткое имя прошивочного шрифта
        if pcall(host.set_font, explicit_name, size) then return true end
    end
    if try_file then
        local base = ""
        if host.exec_dir then base = tostring(host.exec_dir() or "") end
        -- 1) полный путь, оба макета пакета: корень каталога приложения
        --    (CI: cp -a lua/. stage/applications/<APP>/) и подкаталог lua/
        --    (локальная сборка make package)
        for _, fname in ipairs(FONT_FILES) do
            for _, dir in ipairs({ base, base .. "/lua" }) do
                if try_file(dir .. "/" .. fname, size) then return true end
            end
        end
        -- 2) короткое имя — только последним шансом: у прошивки его может
        --    «не быть», и тогда OpenFont отдаст дефолт (см. блок-комментарий
        --    выше); в журнале это видно по пометке «нет файла» в FONT FILE:
        if host.log then
            host.log("ui: пакетные шрифты не найдены полными путями — " ..
                "короткие имена могут дать дефолт прошивки")
        end
        for _, fname in ipairs(FONT_FILES) do
            if try_file(fname, size) then return true end
        end
    end
    -- Прежнее поведение: имя по умолчанию + прошивочные запасные (main.c).
    return pcall(host.set_font, font_name, size)
end

-- Базовый размер шрифта — от высоты экрана: PB Era (~300 dpi) получает
-- 45-52 px, меньшие экраны — пропорционально. Фиксируется настройкой
-- font_size в <data_dir>/settings/author_today.lua.
local function default_font_size()
    return math.max(34, math.min(60, math.floor(host.screen_height() / 32)))
end

function ui.init(opts)
    opts = opts or {}
    font_name = opts.font_name or font_name
    font_size = tonumber(opts.font_size) or default_font_size()
    -- opts.font_name == nil — настройка не задана: пакетные шрифты имеют
    -- приоритет над внутренним дефолтом "Liberation"
    if not open_font(font_size, opts.font_name) then
        -- раньше ошибку кидал сам host.set_font — сообщение так же дойдёт
        -- до crash.log/экрана через штатный путь ошибок Lua
        error("ui.init: ни один шрифт не открылся (FONT:/FONT FILE: в ruslibrary.log)")
    end
    -- Строка списка = хитзона: высота 2 шрифта (~9-11 мм на e-ink 300 dpi),
    -- чтобы в неё попадал палец; рамки экрана масштабируются от шрифта.
    ui.row_h = host.font_height() * 2
    ui.HEADER_H = host.font_height() + 24
    -- Нижняя полоса (пагинация меню, футер, кнопки диалогов) — в ДВА раза
    -- толще исходной (пожелание с устройства: узко, в неё трудно попасть).
    ui.FOOTER_H = (host.font_height() + 16) * 2
    ui.MARGIN = 16
end

function ui.W() return host.screen_width() end
function ui.H() return host.screen_height() end

function ui.clear()
    host.clear_screen()
end

function ui.header(title, subtitle)
    local w = ui.W()
    host.fill_area(0, 0, w, ui.HEADER_H, ui.LIGHT)
    host.fill_area(0, ui.HEADER_H, w, 2, ui.DARK)
    if subtitle and subtitle ~= "" then
        -- заголовок слева, подзаголовок справа, оба ВНУТРИ шапки:
        -- раньше подзаголовок рисовался ниже шапки и ложился поверх
        -- первой строки body («двоение» текста)
        local tw = math.floor(w * 0.55)
        -- подзаголовок тёмным: серый GRAY на светлой шапке e-ink читался
        -- только под прямым светом (не видно «стр. 1/2» на скриншотах)
        host.draw_text(ui.MARGIN, 0, tw - ui.MARGIN, ui.HEADER_H,
            title, ui.ALIGN_LEFT + ui.VALIGN_MIDDLE, ui.BLACK)
        host.draw_text(tw, 0, w - tw - ui.MARGIN, ui.HEADER_H,
            subtitle, ui.ALIGN_RIGHT + ui.VALIGN_MIDDLE, ui.DARK)
    else
        host.draw_text(ui.MARGIN, 0, w - 2 * ui.MARGIN, ui.HEADER_H,
            title, ui.ALIGN_LEFT + ui.VALIGN_MIDDLE, ui.BLACK)
    end
end

--[[ Футер с кнопкой слева (button_text: «Назад»/«Отмена») и пояснением
справа. Кнопка — треть ширины экрана, чтобы попадал палец.
Возвращает хит-зоны: { { x0=0, x1=bw, y0, y1, id=1 } } или {}. ]]
function ui.footer_bar(button_text, info_text)
    local w, h = ui.W(), ui.H()
    local y0 = h - ui.FOOTER_H
    host.fill_area(0, y0, w, ui.FOOTER_H, ui.LIGHT)
    if button_text and button_text ~= "" then
        local bw = math.floor(w / 3)
        host.fill_area(ui.MARGIN, y0 + 4, bw - ui.MARGIN, ui.FOOTER_H - 8, ui.PAPER)
        host.draw_text(ui.MARGIN, y0 + 4, bw - ui.MARGIN, ui.FOOTER_H - 8,
            button_text, ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.BLACK)
        if info_text and info_text ~= "" then
            host.draw_text(bw + ui.MARGIN, y0, w - bw - 2 * ui.MARGIN, ui.FOOTER_H,
                info_text, ui.ALIGN_LEFT + ui.VALIGN_MIDDLE, ui.DARK)
        end
        return { { x0 = 0, x1 = bw, y0 = y0, y1 = h, id = 1 } }
    end
    host.draw_text(ui.MARGIN, y0, w - 2 * ui.MARGIN, ui.FOOTER_H,
        info_text or "", ui.ALIGN_LEFT + ui.VALIGN_MIDDLE, ui.DARK)
    return {}
end

--[[ Простой футер без кнопок. ]]
function ui.footer(text)
    return ui.footer_bar(nil, text)
end

--[[ Футер листания: две кнопки по краям («стр. назад» / «вперёд») и центр —
либо пояснение (center_text строкой), либо третья кнопка (center_button).
Кнопка: строка — активна (белая плашка); false — серая плашка без текста
(недоступна, тапов не даёт); nil — не рисуется вовсе.
Возвращает хит-зоны { {x0,x1,y0,y1,id=1..3} } для ui.hit_footer. ]]
function ui.footer_buttons(left_text, right_text, center)
    local w, h = ui.W(), ui.H()
    local y0 = h - ui.FOOTER_H
    host.fill_area(0, y0, w, ui.FOOTER_H, ui.LIGHT)
    local bw = math.floor(w * 0.30)
    local zones = {}
    local function draw_btn(x0, text, id)
        if text == nil then return end
        local active = text ~= false
        local label = active and tostring(text) or ""
        host.fill_area(x0 + 4, y0 + 4, bw - 8, ui.FOOTER_H - 8,
            active and ui.PAPER or ui.LIGHT)
        if label ~= "" then
            host.draw_text(x0 + 4, y0 + 4, bw - 8, ui.FOOTER_H - 8, label,
                ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.BLACK)
        end
        zones[#zones + 1] = { x0 = x0, x1 = x0 + bw, y0 = y0, y1 = h, id = id }
    end
    draw_btn(ui.MARGIN, left_text, 1)
    draw_btn(w - bw - ui.MARGIN, right_text, 2)
    local cx0, cx1 = ui.MARGIN + bw, w - bw - ui.MARGIN
    if type(center) == "string" and center ~= "" then
        -- третья КНОПКА в центре («открыть список» у окон-представлений)
        host.fill_area(cx0 + 4, y0 + 4, cx1 - cx0 - 8, ui.FOOTER_H - 8, ui.PAPER)
        host.draw_text(cx0 + 4, y0 + 4, cx1 - cx0 - 8, ui.FOOTER_H - 8, center,
            ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.BLACK)
        zones[#zones + 1] = { x0 = cx0, x1 = cx1, y0 = y0, y1 = h, id = 3 }
    elseif center then
        host.draw_text(cx0, y0, cx1 - cx0, ui.FOOTER_H, tostring(center),
            ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.DARK)
    end
    return zones
end

--[[ id кнопки футера (1/2/3) по координатам тапа или nil. ]]
function ui.hit_footer(zones, x, y)
    for _, z in ipairs(zones or {}) do
        if x >= z.x0 and x <= z.x1 and y >= z.y0 and y <= z.y1 then
            return z.id
        end
    end
    return nil
end

--[[ Список строк в области body.
Возвращает таблицу хит-зон: { { y0, y1, index }, ... } для разборки тапов. ]]
function ui.list(items, body_top, body_bottom)
    local w = ui.W()
    local rows, y = {}, body_top
    for i, item in ipairs(items) do
        if y + ui.row_h > body_bottom then break end
        host.fill_area(0, y, w, ui.row_h, item.highlight and ui.LIGHT or ui.PAPER)
        host.draw_text(ui.MARGIN, y, w - 2 * ui.MARGIN, ui.row_h,
            item.text, ui.ALIGN_LEFT + ui.VALIGN_MIDDLE, item.color or ui.BLACK)
        host.fill_area(0, y + ui.row_h - 1, w, 1, ui.LIGHT)
        rows[#rows + 1] = { y0 = y, y1 = y + ui.row_h, index = i }
        y = y + ui.row_h
    end
    return rows
end

--[[ Текст на всю body-область (перенос делает DrawTextRect). ]]
function ui.text(text, body_top)
    host.draw_text(ui.MARGIN, body_top or (ui.HEADER_H + ui.MARGIN),
        ui.W() - 2 * ui.MARGIN,
        ui.H() - ui.FOOTER_H - (ui.HEADER_H + ui.MARGIN) - ui.MARGIN,
        text, ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.BLACK)
end

--[[ Индекс строки по Y тапа или nil. ]]
function ui.hit_row(rows, y)
    for _, r in ipairs(rows) do
        if y >= r.y0 and y <= r.y1 then return r.index end
    end
    return nil
end

return ui