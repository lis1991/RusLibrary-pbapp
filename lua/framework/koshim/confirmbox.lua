--[[ koshim/confirmbox.lua — ConfirmBox в объёме main.lua:
new{ text, ok_text, cancel_text, ok_callback, cancel_callback }.
Кнопки в нижней полосе: «Отмена» слева, ok_text справа (как в KOReader).
ok_callback вызывается ДО закрытия — колбэки main.lua могут сразу открыть
следующее окно (диалог/меню), тогда close перерисует уже его. ]]
local host = require("host")
local ui = require("ui")
local oop = require("koshim.oop")
local refresh = require("koshim.refresh")

local ConfirmBox = oop.extend(nil, {})

function ConfirmBox:paint()
    ui.clear()
    ui.header("Подтверждение", "")
    local body_top = ui.HEADER_H + ui.MARGIN
    local y0 = ui.H() - ui.FOOTER_H
    host.draw_text(ui.MARGIN, body_top, ui.W() - 2 * ui.MARGIN,
        y0 - body_top - ui.MARGIN, tostring(self.text or ""),
        ui.ALIGN_LEFT + ui.VALIGN_TOP, ui.BLACK)
    -- кнопки: Отмена (слева) / ok_text (справа)
    self._foot_y0 = y0
    local w = ui.W()
    local bw = math.floor(w / 3)
    host.fill_area(0, y0, w, ui.FOOTER_H, ui.LIGHT)
    host.fill_area(ui.MARGIN, y0 + 4, bw - ui.MARGIN, ui.FOOTER_H - 8, ui.PAPER)
    host.draw_text(ui.MARGIN, y0 + 4, bw - ui.MARGIN, ui.FOOTER_H - 8,
        tostring(self.cancel_text or "Отмена"),
        ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.BLACK)
    host.fill_area(w - bw + ui.MARGIN - ui.MARGIN, y0 + 4,
        bw - ui.MARGIN, ui.FOOTER_H - 8, ui.PAPER)
    host.draw_text(w - bw, y0 + 4, bw - ui.MARGIN, ui.FOOTER_H - 8,
        tostring(self.ok_text or "OK"),
        ui.ALIGN_CENTER + ui.VALIGN_MIDDLE, ui.BLACK)
    refresh.after_paint()
end

function ConfirmBox:handle_tap(x, y)
    if y >= (self._foot_y0 or math.huge) then
        local w = ui.W()
        if x <= w / 3 then
            if self.cancel_callback then self.cancel_callback() end
            self._uim:close(self)
        elseif x >= 2 * w / 3 then
            if self.ok_callback then self.ok_callback() end
            self._uim:close(self)
        end
        return true
    end
    return true
end

function ConfirmBox:handle_key(key)
    if key == 0x1b then -- BACK = отмена
        if self.cancel_callback then self.cancel_callback() end
        self._uim:close(self)
        return true
    end
    return false
end

return ConfirmBox
