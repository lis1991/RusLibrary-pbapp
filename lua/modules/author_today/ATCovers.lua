--[[
ATCovers.lua — обложки книг Author.Today: хранилище для вида-карточек,
докачка отсутствующих и вставка обложки в серверный FB2.

Зачем: обложки раньше жили только внутри FB2 (кеш {cache}/{workId}/cover.img
для сборки из глав), а у серверных файлов их не было вовсе (сервер
/v1/work/{id}/download отдаёт FB2 без coverpage — см. inject_server_cover
в main.lua). Вид-карточки библиотеки показывает обложки на экране, поэтому
понадобилось единое хранилище с быстрым доступом по id книги и общая
вставка обложки в FB2 (одна реализация для сборки и для моста main.lua).

Хранилище: {cache}/author_today/covers/{workId}.img — те же байты, что
внедряются в FB2 (jpeg/png/gif/bmp). webp НЕ сохраняется: прошивка не
декодирует webp в host.draw_image, а CDN отдаёт jpeg по format=jpeg
(ATImageConv.adaptImageUrl делает это автоматически).

Функции:
  path(work_id)         — путь файла обложки (без проверки наличия);
  read(work_id)         — байты файла или nil;
  save(work_id, data)   — сохранить по магическим байтам; webp — false;
  download(work_id, url)— докачать через Client (кеш не трогаем, если
                          скачался webp — вернём false, retry при синке);
  ensure(works, opts)   — докачать отсутствующие списком
                          works = { { id = ..., cover_url = ... } } с
                          Trapper:info по ходу (долгая очередь честно
                          видна); возвращает { done, failed, no_url };
  injectFb2Cover(xml, data, mime) — ЧИСТАЯ функция: вставить
                          <coverpage> в title-info и <binary> перед
                          </FictionBook>; вернёт новый xml или nil
                          (обложка уже есть / это не FB2).
]]
local ATImageConv = require("ATImageConv")
local HTML2FB2Lib = require("HTML2FB2Lib")
local Storage = require("AuthorTodayStorage")

local ATCovers = {}

function ATCovers.path(work_id)
    return Storage:getCacheDir() .. "/covers/" .. tostring(work_id) .. ".img"
end

function ATCovers.read(work_id)
    return Storage:readFile(ATCovers.path(work_id))
end

-- Сохраняем только то, что прошивка сможет показать и FB2 — встроить.
function ATCovers.save(work_id, data)
    local mime = ATImageConv.sniffMime(data)
    if not mime or mime == "image/webp" then return false end
    return Storage:writeFile(ATCovers.path(work_id), data)
end

function ATCovers.download(work_id, url)
    local ok_client, Client = pcall(require, "AuthorTodayClient")
    if not ok_client or not url or url == "" then return false end
    local download = Client:downloadImage(url)
    if not download.ok or not download.data then return false end
    return ATCovers.save(work_id, download.data)
end

--[[ Докачать отсутствующие обложки. works — текущий вид списка
(обогащённые книги библиотеки); URL берётся из манифеста (cover_url
записывается при каждой сборке) или из кеша библиотеки (coverUrl).
Прогресс — Trapper:info (каждая книга), пауза между запросами — штатный
request_delay клиента. Итог: { done, failed, no_url } — для честного
сообщения «чего не скачалось и почему». ]]
function ATCovers.ensure(works)
    local pending = {}
    for _, work in ipairs(works or {}) do
        local work_id = tostring(work.id)
        if not ATCovers.read(work_id) then
            pending[#pending + 1] = {
                id = work_id,
                url = work.cover_url or work.coverUrl,
            }
        end
    end
    local result = { done = 0, failed = 0, no_url = 0 }
    local ok_trapper, Trapper = pcall(require, "ui/trapper")
    for i, item in ipairs(pending) do
        if not item.url then
            result.no_url = result.no_url + 1
        else
            if ok_trapper and Trapper and Trapper.info then
                Trapper:info(string.format("Обложки: %d из %d", i, #pending))
            end
            if ATCovers.download(item.id, item.url) then
                result.done = result.done + 1
            else
                result.failed = result.failed + 1
            end
        end
    end
    return result
end

--[[ Вставить обложку в FB2-строку. Правила схемы: <coverpage> идёт внутри
<title-info> до <sequence>/<lang>; <binary> — перед закрывающим
</FictionBook>. Возвращает НОВУЮ строку или nil, если вставлять нечего:
xml не похож на FB2, <coverpage> уже есть, нет title-info. mime — по
магическим байтам (image_mime из main.lua: webp не встраиваем). ]]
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
