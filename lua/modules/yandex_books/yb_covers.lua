--[[
yb_covers.lua — обложки книг Яндекс Книг для вида-карточек списка.

Хранилище: {data}/cache/yandex_books/covers/{uuid}.img — jpeg/png.
Скачивание — штатным клиентом (_fetchBody: cookies, редиректы, таймауты),
адрес — cover_url из brief (GraphQL cover.url / SSR book.cover.url).
webp НЕ сохраняется: прошивка не декодирует webp в host.draw_image, а сайт
у обложек обычно отдаёт jpeg сразу.

Функции:
  path(uuid)                  — путь файла (без проверки наличия);
  read(uuid)                  — байты или nil;
  save(uuid, data)            — по магическим байтам; webp/неизвестное — false;
  download(client, uuid, url) — скачать и сохранить; false при неудаче;
  ensure(client, briefs)      — докачать отсутствующие у списка
                                { uuid/name, cover_url }; возвращает
                                { pending, done, failed, no_url }.
]]
local DataStorage_ok, DataStorage = pcall(require, "datastorage")
local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")

local M = {}

local function root_dir()
    if DataStorage_ok and DataStorage.getDataDir then
        return DataStorage.getDataDir() .. "/cache/yandex_books/covers"
    end
    return (os.getenv("TMPDIR") or "/tmp") .. "/yb_covers"
end

-- Формат по магическим байтам (заголовкам сервера доверять нельзя).
local function sniff(data)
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

function M.path(uuid)
    return root_dir() .. "/" .. tostring(uuid) .. ".img"
end

function M.read(uuid)
    local file = io.open(M.path(uuid), "rb")
    if not file then return nil end
    local data = file:read("*a")
    file:close()
    return data ~= "" and data or nil
end

function M.save(uuid, data)
    local mime = sniff(data)
    if not mime or mime == "image/webp" then return false end
    local path = M.path(uuid)
    -- mkdir по сегментам (mkdir(2) создаёт один уровень)
    local dir = path:match("^(.*)/[^/]+$")
    if lfs_ok and lfs and lfs.mkdir then
        local acc = ""
        for seg in (dir or ""):gmatch("[^/]+") do
            acc = acc .. "/" .. seg
            pcall(lfs.mkdir, acc)
        end
    end
    local file = io.open(path, "wb")
    if not file then return false end
    file:write(data)
    file:close()
    return true
end

function M.download(client, uuid, url)
    if not client or not url or url == "" then return false end
    local result, body = client:_fetchBody({
        url = url,
        binary = true,
        headers = { ["Accept"] = "image/jpeg,image/png,*/*;q=0.8" },
    })
    if not result.ok or not body or #body == 0 then return false end
    return M.save(uuid, body)
end

--[[ Докачать отсутствующие обложки списка. briefs — элементы списка с
uuid/init_uuid и cover_url; client — YandexBooksClient (сеть уже поднята
flow-обёрткой). Пропуски считаются до запросов: когда всё на месте,
ensure отрабатывает мгновенно (перерисовки карточек не дёргают сеть).
host.log пишет итог — «молчаливых» неудач нет. ]]
function M.ensure(client, briefs)
    local result = { pending = 0, done = 0, failed = 0, no_url = 0 }
    local missing = {}
    for _, brief in ipairs(briefs or {}) do
        local uuid = brief.uuid or brief.init_uuid
        if uuid and not M.read(uuid) then
            missing[#missing + 1] = { uuid = tostring(uuid),
                url = brief.cover_url }
        end
    end
    result.pending = #missing
    for _, item in ipairs(missing) do
        if not item.url then
            result.no_url = result.no_url + 1
        elseif M.download(client, item.uuid, item.url) then
            result.done = result.done + 1
        else
            result.failed = result.failed + 1
        end
    end
    if #missing > 0 then
        host.log(string.format(
            "yb_covers: обложки страницы — %d/%d, нет адреса: %d, ошибки: %d",
            result.done, #missing, result.no_url, result.failed))
    end
    return result
end

return M
