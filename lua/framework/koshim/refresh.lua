--[[
refresh.lua — режим обновления e-ink после отрисовки экрана.

Каждый переход экрана обновлял e-ink целиком (FullUpdate — «мигание»
на каждый тап). Компромисс, стандартный для e-ink: 19 экранов подряд
обновляются частично (PartialUpdate — быстро, без мигания, но копит
фантомные следы), а каждый N-й — полностью, снимая накопленный «шлейф».

Вызовы:
  refresh.after_paint() — в конце paint() каждого экрана (виджеты
      koshim и домашний экран app.lua);
  refresh.request_full() — ПЕРЕД отрисовкой при EVT_SHOW (старт
      приложения, возврат из сна/системной читалки/системной
      клавиатуры): после чужой отрисовки экран может быть искажён,
      это канонический момент полного обновления; полный обнов
      заодно обнуляет счётчик — цикл начинается заново.

Полоса HTTP-прогресса (app.at_http_progress) счётчик не двигает: она
перерисовывает одну полосу много раз за синк, а не показывает новый
экран — остаётся на host.update("partial") напрямую.
]]

local host = require("host")

local FULL_EVERY = 20 -- каждый 20-й экран обновляется полностью
local count = 0       -- экранов с момента последней полной перерисовки
local pending_full = false

local refresh = {}

-- В конце paint(): полный обнов каждый FULL_EVERY-й экран, остальные —
-- частичные. request_full() до отрисовки переключает ближайший экран
-- на полный и сбрасывает цикл.
function refresh.after_paint()
    count = count + 1
    local full = pending_full or count % FULL_EVERY == 0
    pending_full = false
    if full then count = 0 end
    host.update(full and "full" or "partial")
end

-- EVT_SHOW (и другие канонические моменты полного обнова): следующий
-- after_paint() будет полным независимо от счётчика.
function refresh.request_full()
    pending_full = true
end

-- Счётчик реальных отрисовок экрана (меняется только в after_paint).
-- uimanager по нему отличает «после close() кадр уже заменила другая
-- отрисовка» от «кадра не было» — см. UIM:flush().
function refresh.serial()
    return count
end

return refresh
