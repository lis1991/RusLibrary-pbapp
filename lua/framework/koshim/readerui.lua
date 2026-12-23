--[[ koshim/readerui.lua — заглушка apps/reader/readerui для main.lua.
main.lua зовёт её под pcall: ReaderUI:showReader(path). В KOReader за этим
стоит встроенная читалка; в отдельном приложении её нет — книгу открывает
СИСТЕМНАЯ читалка PocketBook через inkview OpenBook (хост: host.open_book,
dlsym с откатом, как у iv_sleep из 0006 — вердикт в ruslibrary.log строкой
«OpenBook: …»). Если символа на прошивке нет — error(), и main.lua
показывает своё штатное «Не удалось открыть файл». ]]
local host = require("host")

local ReaderUI = {}

function ReaderUI:showReader(path)
    local ok = host.open_book and host.open_book(tostring(path or ""))
    if not ok then
        error("open_book недоступен на этой прошивке", 0)
    end
    -- читалка занимает экран; если прошивка вернёт нас из книги,
    -- перерисовку сделает EVT_SHOW (стек виджетов не трогаем)
end

return ReaderUI
