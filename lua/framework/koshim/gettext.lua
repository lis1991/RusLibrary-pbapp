--[[ koshim/gettext.lua — gettext-тождество.

Строки плагина уже русские (автор плагина не завёл .po-каталог), поэтому
перевод возвращает текст как есть. T() — KOReader ffi/util.template:
%1..%9 подставляются по порядку аргументов, %% — литеральный процент. ]]
local M = {}

function M._(text) return text end

function M.T(text, ...)
    local args = { ... }
    -- Скобки вокруг gsub: он возвращает (строка, число замен),
    -- а вызывающий код ожидает одну строку.
    return (tostring(text or ""):gsub("%%([%d%%])", function(spec)
        if spec == "%" then return "%" end
        local v = args[tonumber(spec)]
        if v == nil then return "" end
        return tostring(v)
    end))
end

-- В KOReader модуль gettext САМ вызываемый: local _ = require("gettext");
-- _("текст") работает через __call метатаблицы (main.lua:142 и далее).
return setmetatable(M, { __call = function(self, text) return M._(text) end })
