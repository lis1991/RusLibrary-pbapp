--[[
ATCovers.lua — обложки книг Author.Today: БАЙТЫ для вида-карточек (только
оперативка) и вставка обложки в серверный FB2.

Дискового кеша карточек НЕТ (решение пользователя: скачали — отрисовали —
страницу пролистали — из памяти выкинули; на ридере обложки в отдельном
файле не нужны). Пул текущей страницы держит меню (koshim Menu:
card_page_fetch/card_page_pool) и host.draw_image_data держит только
декодированные битмапы видимого экрана. Дисковый кеш сборщика
{cache}/{workId}/cover.img остаётся — это не кеш карточек, а заготовка
для встраивания обложки в FB2 (файл книги — не оперативка).

Формат — jpeg/png/gif/bmp по магическим байтам; webp НЕ отдаём:
прошивка webp не декодирует, а CDN перекодирует по format=jpeg
(ATImageConv.adaptImageUrl делает это автоматически).

Функции:
  fetch(url) — скачать байты через Client:downloadImage (та же
               адаптация URL и конвертация, что у картинок глав);
               webp/неизвестный формат — nil;
  injectFb2Cover(xml, data, mime) — ЧИСТАЯ функция: вставить
               <coverpage> в title-info и <binary> перед
               </FictionBook>; вернёт новый xml или nil
               (обложка уже есть / это не FB2 / нет title-info).
]]
local ATImageConv = require("ATImageConv")
local HTML2FB2Lib = require("HTML2FB2Lib")

local ATCovers = {}

function ATCovers.fetch(url)
    if not url or url == "" then return nil end
    local ok, Client = pcall(require, "AuthorTodayClient")
    if not ok then return nil end
    local download = Client:downloadImage(url)
    if not download.ok or not download.data then return nil end
    local mime = ATImageConv.sniffMime(download.data)
    if not mime or mime == "image/webp" then return nil end
    return download.data
end

--[[ Вставить обложку в FB2-строку. Правила схемы: <coverpage> идёт внутри
<title-info> до <sequence>/<lang>; <binary> — перед закрывающим
</FictionBook>. Возвращает НОВУЮ строку или nil, если вставлять нечего:
xml не похож на FB2, <coverpage> уже есть, нет title-info, данные webp
(прошивка его не покажет). ]]
function ATCovers.injectFb2Cover(xml, data, mime)
    if type(xml) ~= "string" or type(data) ~= "string" or #data == 0 then
        return nil
    end
    if mime == "image/webp" then return nil end -- прошивка webp не покажет
    if xml:find("<FictionBook", 1, true) == nil
        or xml:find("<coverpage", 1, true) ~= nil then
        return nil
    end
    local suffix = mime == "image/png" and ".png"
        or mime == "image/gif" and ".gif"
        or mime == "image/bmp" and ".bmp" or ".jpg"
    local id = "cover" .. suffix
    local binary = string.format('<binary id="%s" content-type="%s">', id, mime)
        .. HTML2FB2Lib.base64(data) .. "</binary>"
    local coverpage = string.format('<coverpage><image l:href="#%s"/></coverpage>', id)
    local ti = xml:find("<title-info>", 1, true)
    local ti_close = xml:find("</title-info>", 1, true)
    local at = nil
    if ti and ti_close then
        local seq = xml:find("<sequence", ti, true)
        local lang = xml:find("<lang", ti, true)
        if seq and seq < ti_close then at = seq
        elseif lang and lang < ti_close then at = lang
        else at = ti_close end
    end
    if not at then return nil end
    xml = xml:sub(1, at - 1) .. coverpage .. xml:sub(at)
    local fb_end = xml:find("</FictionBook>", 1, true)
    if not fb_end then return nil end
    return xml:sub(1, fb_end - 1) .. binary .. xml:sub(fb_end)
end

return ATCovers
