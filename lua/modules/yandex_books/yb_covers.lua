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
webp НЕ отдаём: прошивка webp не декодирует (сайт обычно и так отдаёт
jpeg сразу).

Функции:
  sniff(data)                  — формат по магическим байтам | nil;
  fetch(client, uuid, url)     — скачать байты; webp/неизвестный формат
                                 или сетевая неудача — nil.
]]
local M = {}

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
байты jpeg/png/gif/bmp или nil (webp прошивка не покажет — карточка
нарисует заглушку с инициалом; повтор — при следующей отрисовке страницы,
пул меню кеширует неудачу до смены страницы). ]]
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
    if not mime or mime == "image/webp" then
        host.log("yb_covers: формат не для карточек ("
            .. tostring(mime) .. "):", tostring(uuid))
        return nil
    end
    return body
end

return M
