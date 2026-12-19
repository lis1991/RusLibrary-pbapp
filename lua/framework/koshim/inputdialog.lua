--[[ koshim/inputdialog.lua — InputDialog: ЭТАП 3 (системная клавиатура).

main.lua строит диалог полями title/description/input/input_hint/buttons
и вызывает dialog:getInputText() + dialog:onShowKeyboard():
  - диалог рисует заголовок, описание и ТЕКУЩЕЕ значение;
  - кнопки из buttons[1] рисуются в нижней полосе и РАБОТАЮТ
    («Отмена» закрывает; «Сохранить» вернёт ввод);
  - onShowKeyboard() открывает СИСТЕМНУЮ клавиатуру PocketBook:
    host.open_keyboard = inkview OpenKeyboard (сигнатура сверена по
    PBSDK/include/inkview.h; dlsym с откатом, как iv_sleep/OpenBook).
    Результат приходит колбэком -> self.input обновляется, диалог
    перерисовывается. text_type == "password" -> KBD_PASSWORD (0x100).
    Тап по полю значения открывает клавиатуру повторно.
  - клавиатуры на прошивке нет (dlsym мимо) -> честное сообщение,
    «Сохранить» вернёт прежнее значение. ]]
local host = require("host")
local ui = require("ui")
local oop = require("koshim.oop")
local refresh = require("koshim.refresh")

local InputDialog = oop.extend(nil, {})

-- Константы flags из inkview.h (те же имена с KBD_); передаются хосту как есть.
local KBD_PASSWORD = 0x100
local KB_MAXLEN = 512 -- URL/токены/пути влезают с запасом; хост режет до 4096

function InputDialog:getInputText()
    return self.input
end

function InputDialog:onShowKeyboard()
    local flags = (self.text_type == "password") and KBD_PASSWORD or 0
    local opened = false
    if host.open_keyboard then
        opened = host.open_keyboard(tostring(self.title or "Ввод"),
            tostring(self.input or ""), KB_MAXLEN, flags, function(text)
                self.input = text
                self:paint() -- диалог под клавиатурой: показать новое значение
            end)
    end
    if not opened then
        local InfoMessage = require("koshim.infomessage")
        self._uim:show(InfoMessage:new{
            text = "Клавиатура недоступна на этой прошивке.\n\n"
                .. "Диалог можно закрыть «Отмена».",
            timeout = 6,
        })
    end
end

function InputDialog:paint()
    ui.clear()
    ui.header(tostring(self.title or "Ввод"), "")
    local body = {}
    if self.description then body[#body + 1] = tostring(self.description) end
    body[#body + 1] = ""
    body[#body + 1] = "Значение: " .. tostring(self.input or "")
    body[#body + 1] = ""
    body[#body + 1] = "(тап — ввести с клавиатуры)"
    local y0 = ui.H() - ui.FOOTER_H
    host.draw_text(ui.MARGIN, ui.HEADER_H + ui.MARGIN, ui.W() - 2 * ui.MARGIN,
        y0 - ui.HEADER_H - 2 * ui.MARGIN, table.concat(body, "\n"),
        ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.BLACK)
    -- нижняя полоса: первый ряд кнопок из main.lua
    self._foot_y0 = y0
    local w = ui.W()
    host.fill_area(0, y0, w, ui.FOOTER_H, ui.LIGHT)
    local row = (self.buttons or {})[1] or {}
    local n = math.max(1, #row)
    self._btn_zones = {}
    for i, btn in ipairs(row) do
        local x0 = math.floor((i - 1) * w / n)
        local x1 = math.floor(i * w / n)
        host.fill_area(x0 + 4, y0 + 4, x1 - x0 - 8, ui.FOOTER_H - 8, ui.PAPER)
        host.draw_text(x0 + 4, y0 + 4, x1 - x0 - 8, ui.FOOTER_H - 8,
            tostring(btn.text or "?"), ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.BLACK)
        self._btn_zones[i] = { x0 = x0, x1 = x1 }
    end
    refresh.after_paint()
end

function InputDialog:handle_tap(x, y)
    if y >= (self._foot_y0 or math.huge) then
        for i, z in ipairs(self._btn_zones or {}) do
            if x >= z.x0 and x <= z.x1 then
                local btn = ((self.buttons or {})[1] or {})[i]
                if btn and type(btn.callback) == "function" then
                    btn.callback()
                end
                return true
            end
        end
        return true
    end
    -- тап по полю значения (body): открыть клавиатуру повторно
    self:onShowKeyboard()
    return true
end

function InputDialog:handle_key(key)
    if key == 0x1b then -- BACK = отмена (как кнопка «Отмена» из main.lua)
        local btn = ((self.buttons or {})[1] or {})[1]
        if btn and type(btn.callback) == "function" then btn.callback() end
        return true
    end
    return false
end

return InputDialog
