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

Формат — jpeg/png/gif/bmp по магическим байтам; webp пропускается только
если хост умеет его декодировать (host.webp_to_png, вендоренная libwebp:
карточки рисуют через draw_image_data, FB2 — через ensureEmbeddable).
На старом бинаре (Lua обновлён без пересборки) — прежнее поведение:
webp НЕ отдаём, CDN перекодирует по format=jpeg
(ATImageConv.adaptImageUrl делает это автоматически).

Функции:
  fetch(url) — скачать байты через Client:downloadImage (та же
               адаптация URL и конвертация, что у картинок глав);
               webp/неизвестный формат — nil;
  fetch_card(card) — докачка для пула вида-карточек: сначала ЛОКАЛЬНЫЙ
               cover.img скачанной книги ({cache}/{workId}/cover.img —
               обложка уже лежит на диске для встраивания в FB2; чтение
               мгновенное и без сети), затем сеть по card.cover_url;
               удачные сетевые байты скачанной книги пишутся в её
               cover.img (следующая сессия рисует без сети); каждый
               отказ — одна строка в журнал (пул меню запомнит
               неудачу до смены страницы);
  injectFb2Cover(xml, data, mime) — ЧИСТАЯ функция: вставить
               <coverpage> в title-info и <binary> перед
               </FictionBook>; вернёт новый xml или nil
               (обложка уже есть / это не FB2 / нет title-info).
]]
local ATImageConv = require("ATImageConv")
local HTML2FB2Lib = require("HTML2FB2Lib")
local Storage = require("AuthorTodayStorage")
local host = require("host") -- журнал этапов докачки (at_covers: …)

local ATCovers = {}

-- Возможность хоста: webp декодируется вендоренной libwebp (webp_conv.c).
-- На старом бинаре функции нет — Lua-обновление без пересборки ничего
-- не ломает: карточки честно рисуют заглушку, как раньше.
local function webp_ok()
    return type(host) == "table" and type(host.webp_to_png) == "function"
end

function ATCovers.fetch(url)
    if not url or url == "" then return nil end
    local ok, Client = pcall(require, "AuthorTodayClient")
    if not ok then return nil end
    local download = Client:downloadImage(url)
    if not download.ok or not download.data then return nil end
    local mime = ATImageConv.sniffMime(download.data)
    if not mime then return nil end
    if mime == "image/webp" and not webp_ok() then return nil end
    return download.data
end

--[[ Докачка обложки карточки. Регрессия 2026-12-19 («картинки пропали
у модуля AT»): у большинства книг в кеше библиотеки не было cover_url
(старые записи и книги без ресинка), карточки честно рисовали заглушку —
на устройстве в журнале страница из 4 карточек докачивала только 2–3
обложки. Третий источник — локальный: cover.img уже скачанной книги
(пишется сборкой FB2 при «Обложка: вкл») — покрывает скачанное без сети
и без обновления списка. ]]
function ATCovers.fetch_card(card)
    if type(card) ~= "table" then return nil end
    if card.cover_path then
        local data = Storage:readFile(card.cover_path)
        local mime = data and ATImageConv.sniffMime(data) or nil
        if mime and (mime ~= "image/webp" or webp_ok()) then return data end
        host.log("at_covers: локальной обложки нет (",
            tostring(card.cover_id), ")")
    end
    if not card.cover_url or card.cover_url == "" then
        host.log("at_covers: нет адреса обложки — «Обновить список с сервера»"
            .. " в меню библиотеки (", tostring(card.cover_id), ")")
        return nil
    end
    local data = ATCovers.fetch(card.cover_url)
    if data and card.cover_path then
        -- Сетевые байты ушли в пул (умрут со страницей), но cover.img
        -- скачанной книги — уже санкционированный диском файл (исходник
        -- обложки для FB2; решение о дисковом кеше карточек это не
        -- меняет): заполняем его, чтобы следующая сессия показывала
        -- обложку БЕЗ сети — как в первой итерации обложек.
        Storage:writeFile(card.cover_path, data)
    end
    if not data then
        host.log("at_covers: скачать не удалось (", tostring(card.cover_id), ")")
    end
    return data
end

--[[ Вставить обложку в FB2-строку. Правила схемы: <coverpage> идёт внутри
<title-info> до <sequence>/<lang>; <binary> — перед закрывающим
</FictionBook>. Возвращает НОВУЮ строку или nil, если вставлять нечего:
xml не похож на FB2, <coverpage> уже есть, нет title-info, данные webp,
которые нечем конвертировать (host.webp_to_png нет — прошивка webp
в FB2 не покажет).
]]
function ATCovers.injectFb2Cover(xml, data, mime)
    if type(xml) ~= "string" or type(data) ~= "string" or #data == 0 then
        return nil
    end
    if mime == "image/webp" then
        -- конвертация webp → PNG силами C-хоста (вендоренная libwebp);
        -- возможности нет — прежний отказ, FB2 без обложки
        local conv = ATImageConv.ensureEmbeddable(data, mime)
        if not conv.converted then return nil end
        data, mime = conv.data, conv.mime
    end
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
