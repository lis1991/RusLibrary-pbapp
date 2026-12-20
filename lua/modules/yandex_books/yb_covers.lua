--[[
yb_covers.lua — обложки книг Яндекс Книг для вида-карточек списка:
БАЙТЫ, только оперативка. Дискового кеша НЕТ (решение пользователя:
скачали — отрисовали — страницу пролистали — из памяти выкинули; на
ридере файлы обложек не нужны). Пул текущей страницы держит меню
(koshim Menu: card_page_fetch/card_page_pool), декодированные битмапы —
host.draw_image_data по поколению экрана.

Скачивание — штатным клиентом (_fetchBody: cookies, редиректы, таймауты),
адрес — cover_url из brief (GraphQL cover.url / SSR book.cover.url).
Формат — по магическим байтам (заголовкам сервера доверять нельзя);
webp пропускается только при наличии host.webp_to_png (вендоренная
libwebp, host/webp_conv.c): draw_image_data декодирует его в карточку.
Без этой функции хоста (Lua обновлён без пересборки) — прежнее поведение:
webp не отдаём, карточка рисует заглушку с инициалом.

Функции:
  sniff(data)                  — формат по магическим байтам | nil;
  fetch(client, uuid, url)     — скачать байты; неизвестный формат
                                 или сетевая неудача — nil.
]]
local M = {}

-- Возможность хоста: webp декодируется вендоренной libwebp (webp_conv.c).
-- global host — таблица, зарегистрированная хостом; в тестах может быть
-- подменён моком без webp_to_png — тогда честно false.
local function webp_ok()
    return type(host) == "table" and type(host.webp_to_png) == "function"
end

-- Формат по магическим байтам.
function M.sniff(data)
    if type(data) ~= "string" or #data < 12 then return nil end
    if data:byte(1) == 0xFF and data:byte(2) == 0xD8 then return "image/jpeg" end
    if data:sub(1, 8) == "\137PNG\r\n\26\n" then return "image/png" end
    if data:sub(1, 4) == "GIF8" then return "image/gif" end
    if data:sub(1, 2) == "BM" then return "image/bmp" end
    if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
        return "image/webp"
    end
    return nil
end

--[[ Скачать байты обложки (uuid — только для журнала неудач). Возврат:
байты jpeg/png/gif/bmp (и webp — если хост умеет декодировать) или nil
(карточка нарисует заглушку с инициалом; повтор — при следующей отрисовке
страницы, пул меню кеширует неудачу до смены страницы). ]]
function M.fetch(client, uuid, url)
    if not client or not url or url == "" then return nil end
    local result, body = client:_fetchBody({
        url = url,
        binary = true,
        headers = { ["Accept"] = "image/jpeg,image/png,*/*;q=0.8" },
    })
    if not result.ok or not body or #body == 0 then
        host.log("yb_covers: скачать не удалось:", tostring(uuid))
        return nil
    end
    local mime = M.sniff(body)
    if not mime then
        host.log("yb_covers: формат не распознан:", tostring(uuid))
        return nil
    end
    if mime == "image/webp" and not webp_ok() then
        host.log("yb_covers: webp, а хост без webp-декодера:", tostring(uuid))
        return nil
    end
    return body
end

return M
