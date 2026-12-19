--[[ koshim/oop.lua — минимальная класс-система в стиле KOReader.

В KOReader: local C = Base:extend{...} — возвращает ТАБЛИЦУ-класс;
экземпляры через C:new{...}; методы ищутся вверх по цепочке баз.
Ровно этого достаточно для WidgetContainer, CenterContainer и класса
плагина из main.lua (AuthorToday = WidgetContainer:extend{...}).

Нюанс: main.lua объявляет методы глобальным синтаксисом
  function AuthorToday:init() ... end
то есть дописывает их В КЛАСС после extend — поэтому extend обязан
вернуть обычную таблицу (класс), а не замыкание/функцию. ]]
local M = {}

function M.extend(base, fields)
    local cls = {}
    for k, v in pairs(fields or {}) do cls[k] = v end
    cls.new = M.new
    cls.__index = cls
    -- Поиск методов КЛАССА (cls:extend, cls:new) идёт через __index
    -- метатаблицы: у корня (base == nil) — на M, у наследников — вверх
    -- по цепочке баз (у базы свой такой же __index, так что M доступен).
    return setmetatable(cls, {
        __index = base or M,
        __call = function(c, o) return c.new(c, o) end,
    })
end

function M.new(cls, o)
    o = o or {}
    setmetatable(o, cls)
    return o
end

return M
