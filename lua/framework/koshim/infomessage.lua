--[[ koshim/infomessage.lua — InfoMessage в объёме main.lua: new{ text,
timeout, title, action_text, on_action }.

ПОСТРАНИЧНЫЙ ПОКАЗ (длинный текст): описание/аннотация переносится в Lua
и листается КНОПКАМИ футера «стр. назад» / «вперёд» (на последней странице
правая кнопка — «закрыть»). Тап мимо кнопок закрывает окно. Заголовок окна —
title (по умолчанию «Rus.Library» — имя приложения из settings.lua;
«Author.Today» дефолтом быть не должно: окна без заголовка рисуют ВСЕ
модули, и чужой бренд в шапке всплывашки ЛитРес/Яндекса — та самая
жалоба «мелькает везде»), справа в шапке — «стр. N/M».

ОКНО-ПРЕДСТАВЛЕНИЕ (по требованию пользователя: перед списками циклов,
подборок и библиотеки): задан action_text («открыть список») — кнопка в
центре футера, по тапу закрывает окно и вызывает on_action; страница с
длинным описанием листается теми же боковыми кнопками.

ПЕРЕНОС (исправляет «текст до половины экрана»): старая оценка считала
строку в БАЙТАХ (0.55 высоты шрифта за байт), а кириллица в UTF-8 — 2 байта
на букву, т.е. для русского текста оценка была завышена ВДВОЕ. Теперь
подсчёт по UTF-8-символам с таблицей ширин КЛАССОВ, измеренной по
FreeSansFull (scripts/measure_font_widths.py): средняя буква 0.44 высоты
строки, «мжшщыю» — до 0.76, «Ю»/«Ж»/«W» — до 1.0, «—» — ровно 1.0. Каждый
класс оценён по своему максимуму + запас 2%: оценка НИКОГДА не меньше
реальной ширины (иначе DrawTextRect перенёс бы нашу строку ещё раз, и
страница «поехала» бы вниз). Строки заполняют ~75-90% ширины экрана.
Сверхдлинные слова (URL) режутся по ширине, не по байтам. \n — жёсткий
разрыв, пустая строка — отбивка абзаца. Страницы считаются один раз на показ.

Сообщение — транзитный виджет: следующее InfoMessage заменяет предыдущее.

ТАЙМЕР (фикс «закроется само, но не закрывается»): у одиночных сообщений
(одна страница, без кнопки действия) без явного timeout ставится timeout
4 с; закрытие выполняет таймер прошивки (SetHardTimer -> app.on_timer,
см. uimanager). Тексты-подсказки «закроется само, либо тап по экрану» и
«тап по экрану — закрыть» убраны (требование пользователя): футер пуст,
тап мимо кнопок по-прежнему закрывает окно. Многостраничные окна и окна
с кнопкой действия не закрываются сами — их читают/листают. ]]
local host = require("host")
local ui = require("ui")
local oop = require("koshim.oop")
local refresh = require("koshim.refresh")

local InfoMessage = oop.extend(nil, {})

function InfoMessage.new(cls, o)
    o = o or {}
    setmetatable(o, cls)
    o._transient = true
    return o
end

-- Итератор UTF-8 символов (LuaJIT 5.1 — отдельной utf8-библиотеки нет).
-- Управляющие/битые последовательности считаем одиночными байтами.
local function chars(s)
    local pos = 1
    return function()
        if pos > #s then return nil end
        local b = s:byte(pos)
        local len = 1
        if b >= 0xF0 then len = 4 elseif b >= 0xE0 then len = 3
        elseif b >= 0xC0 then len = 2 end
        local c = s:sub(pos, pos + len - 1)
        pos = pos + len
        return c
    end
end

--[[ Ширина символа в долях высоты строки (см. блок-комментарий модуля).
Классы — по измеренным максимумам: оценка на каждый символ не меньше его
реальной ширины в FreeSansFull; неизвестные (CJK и прочее из Unifont) —
с большим запасом. ]]
local SUPER = { ["Ю"] = 1, ["Ж"] = 1, ["Ш"] = 1, ["Щ"] = 1, ["Ы"] = 1,
    ["Ф"] = 1, ["M"] = 1, ["W"] = 1, ["m"] = 1, ["w"] = 1, ["@"] = 1 }
local WIDE = { ["м"] = 1, ["ж"] = 1, ["ш"] = 1, ["щ"] = 1, ["ы"] = 1,
    ["ю"] = 1, ["ъ"] = 1, ["Д"] = 1, ["О"] = 1, ["С"] = 1 }
local NARROW = { ["i"] = 1, ["l"] = 1, ["j"] = 1, ["I"] = 1, ["t"] = 1,
    ["f"] = 1, ["."] = 1, [","] = 1, [":"] = 1, [";"] = 1, ["("] = 1,
    [")"] = 1, ["["] = 1, ["]"] = 1, ["|"] = 1, ["'"] = 1, ['"'] = 1,
    ["`"] = 1, ["!"] = 1 }
local PUNCT_W = { ["—"] = 1.02, ["…"] = 0.70, ["«"] = 0.52, ["»"] = 0.52,
    ["•"] = 0.42, ["₽"] = 0.70, ["%"] = 0.70, ["№"] = 0.76 }
local SAFETY = 1.02 -- запас на округление/хинтинг: оценка >= реальной ширины

local function char_w(c)
    if c == " " then return 0.21 * SAFETY end
    local p = PUNCT_W[c]
    if p then return p * SAFETY end
    if SUPER[c] then return 0.98 * SAFETY end
    if WIDE[c] then return 0.78 * SAFETY end
    if NARROW[c] then return 0.28 * SAFETY end
    if #c == 1 and c:match("%d") then return 0.45 * SAFETY end
    if #c == 1 and c:match("%a") then
        return (c:match("%u") and 0.66 or 0.43) * SAFETY
    end
    return 0.50 * SAFETY -- многобайтное неизвестное (CJK и т.п.)
end

-- Ширина строки без пробелов в долях высоты строки шрифта.
local function str_w(s)
    local w = 0
    for c in chars(s) do w = w + char_w(c) end
    return w
end

-- Одна жёсткая строка (без \n) -> список строк шириной <= max_w_px.
local function wrap_hard_line(text, max_w_px, line_h)
    local words = {}
    for word in text:gmatch("%S+") do
        if str_w(word) * line_h <= max_w_px then
            words[#words + 1] = word
        else
            -- сверхдлинное слово (URL): режем по ШИРИНЕ, не по байтам
            local cur, cur_w = "", 0
            for c in chars(word) do
                local cw = char_w(c) * line_h
                if cur_w + cw > max_w_px and cur ~= "" then
                    words[#words + 1] = cur
                    cur, cur_w = c, cw
                else
                    cur = cur .. c
                    cur_w = cur_w + cw
                end
            end
            if cur ~= "" then words[#words + 1] = cur end
        end
    end
    local lines, cur, cur_w = {}, nil, 0
    for _, word in ipairs(words) do
        local ww = str_w(word) * line_h
        if not cur then
            cur, cur_w = word, ww
        elseif cur_w + char_w(" ") * line_h + ww <= max_w_px then
            cur = cur .. " " .. word
            cur_w = cur_w + char_w(" ") * line_h + ww
        else
            lines[#lines + 1] = cur
            cur, cur_w = word, ww
        end
    end
    if cur then lines[#lines + 1] = cur end
    return lines
end

-- Весь текст -> список строк: \n — жёсткий разрыв, пустая строка — отбивка.
local function wrap_text(text, max_w_px, line_h)
    local lines = {}
    for para in (text .. "\n"):gmatch("(.-)\n") do
        if para:match("%S") then
            for _, l in ipairs(wrap_hard_line(para, max_w_px, line_h)) do
                lines[#lines + 1] = l
            end
        else
            lines[#lines + 1] = ""
        end
    end
    return lines
end

-- Страницы: считаются лениво при первой отрисовке.
function InfoMessage:ensure_pages()
    if self._pages then return end
    local line_h = host.font_height()
    local max_w_px = ui.W() - 2 * ui.MARGIN
    local body_top = ui.HEADER_H + ui.MARGIN
    local body_bottom = ui.H() - ui.FOOTER_H
    local per_page = math.max(1, math.floor((body_bottom - body_top) / line_h))
    local lines = wrap_text(tostring(self.text or ""), max_w_px, line_h)
    local pages = {}
    for i = 1, #lines, per_page do
        pages[#pages + 1] =
            table.concat(lines, "\n", i, math.min(i + per_page - 1, #lines))
    end
    if #pages == 0 then pages[1] = "" end
    self._pages = pages
    -- Одиночное сообщение без явного timeout закрывается само (4 с).
    -- UIM:show после paint() видит widget.timeout и ставит таймер прошивки.
    if #pages == 1 and not self.action_text and self.timeout == nil then
        self.timeout = 4
    end
end

function InfoMessage:paint()
    self:ensure_pages()
    self._page = math.min(self._page or 1, #self._pages)
    local multi = #self._pages > 1
    ui.clear()
    ui.header(self.title or "Rus.Library",
        multi and string.format("стр. %d/%d", self._page, #self._pages) or "")
    local body_top = ui.HEADER_H + ui.MARGIN
    local body_bottom = ui.H() - ui.FOOTER_H
    host.draw_text(ui.MARGIN, body_top, ui.W() - 2 * ui.MARGIN,
        body_bottom - body_top, self._pages[self._page],
        ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.BLACK)
    -- футер: окно-представление (кнопка действия) / листание / подсказка
    if self.action_text then
        self._foot = ui.footer_buttons(nil, nil, self.action_text)
    elseif multi then
        -- кнопки листания вместо тап-зон «низ/верх/центр» (пожелание
        -- пользователя); на последней странице правая кнопка закрывает
        self._foot = ui.footer_buttons(
            self._page > 1 and "стр. назад" or false,
            self._page < #self._pages and "вперёд" or "закрыть")
    else
        -- подсказки «закроется само…» убраны: закрытие по таймеру прошивки
        -- (timeout) или по тапу мимо кнопок
        self._foot = ui.footer_bar(nil, nil)
    end
    refresh.after_paint()
end

function InfoMessage:handle_tap(x, y)
    local zone = ui.hit_footer(self._foot, x, y)
    if zone == 3 and self.on_action then
        -- окно-представление: закрыть и открыть список (список рисуется
        -- после show, отложенный кадр close() гасится serial-счётчиком)
        local cb = self.on_action
        self._uim:close(self)
        cb()
        return true
    end
    if zone == 1 and self._page > 1 then
        self._page = self._page - 1
        self:paint()
        return true
    end
    if zone == 2 then
        if self._page < #self._pages then
            self._page = self._page + 1
            self:paint()
        else
            self._uim:close(self)
        end
        return true
    end
    self._uim:close(self)
    return true
end

function InfoMessage:handle_key(key)
    if key == 0x1b or key == 0x1a then -- BACK/HOME
        self._uim:close(self)
        return true
    end
    -- стрелки листают страницы, если их больше одной
    if #self._pages > 1 and (key == 0x19 or key == 0x18) then -- up/down
        if key == 0x19 and self._page > 1 then
            self._page = self._page - 1
            self:paint()
        elseif key == 0x18 and self._page < #self._pages then
            self._page = self._page + 1
            self:paint()
        end
        return true
    end
    return false
end

return InfoMessage
