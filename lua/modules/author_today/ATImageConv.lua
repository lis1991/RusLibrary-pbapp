--[[
ATImageConv.lua — подготовка изображений Author.Today к встраиванию в FB2.

Порт метода AuthorTodayExtractor v1.12.1 by Ox90 (greasyfork 441304, MIT),
функции FB2Image._load и FB2Image.convert (HTML2FB2Lib.js):

  1) ещё на этапе запроса просим у CDN не-webp (порт FB2Image._load):
       - путь, заканчивающийся на .webp, → добавляется параметр format=jpeg
         (сервер перекодирует картинку на своей стороне);
       - параметр format=webp из URL вырезается;
       - заголовок Accept: image/jpeg,image/png,*/*;q=0.8.
  2) если сервер всё-таки отдал webp (порт FB2Image.convert, canvas-декод):
       в KOReader оригинал рисуется на canvas и перекодируется в JPEG;
       у нас два пути вместо canvas:
       а) C-хост Rus.Library: host.webp_to_png(data, max_dim) —
          декод вендоренной libwebp (host/webp_conv.c) и PNG-энкодер в C;
       б) в KOReader (ui/renderimage → BlitBuffer) и перекодирование в PNG
          (bb:writePNG) — JPEG-энкодера в KOReader нет, зато PNG
          отображается всеми читалками.
       При неудаче обоих путей картинка оставляется как есть (свежие сборки
       KOReader читают webp в FB2 и без конвертации).

Формат скачанного файла определяется по магическим байтам (sniffMime):
заголовкам сервера доверять нельзя, а мы «не знаем, в каком формате
изображения в книге на сайте».

adaptImageUrl/sniffMime/isWebp чистые и тестируются офлайн; convertToPng
работает в C-хосте Rus.Library и внутри KOReader (проверяется через pcall).
]]

local ATImageConv = { VERSION = "1.0.1" }

ATImageConv.IMAGE_ACCEPT = "image/jpeg,image/png,*/*;q=0.8"

-- Ограничение длинной стороны PNG при встраивании в FB2: страницы ридера
-- ~758 px, картинки AT не больше ~1200 px — 800 хватает с запасом и не
-- раздувает книгу (PNG без zlib-дефлята хранится stored-блоками).
ATImageConv.PNG_MAX_DIM = 800

-- ------------------------------------------------------------------
-- Чистые функции (тестируются офлайн)
-- ------------------------------------------------------------------

-- Определяет формат по магическим байтам; nil, если формат не опознан.
function ATImageConv.sniffMime(data)
    if type(data) ~= "string" or #data < 12 then return nil end
    if data:byte(1) == 0xFF and data:byte(2) == 0xD8 and data:byte(3) == 0xFF then
        return "image/jpeg"
    end
    if data:sub(1, 8) == "\137PNG\r\n\26\n" then
        return "image/png"
    end
    if data:sub(1, 4) == "GIF8" then
        return "image/gif"
    end
    if data:sub(1, 2) == "BM" then
        return "image/bmp"
    end
    if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
        return "image/webp"
    end
    return nil
end

function ATImageConv.isWebp(data)
    return ATImageConv.sniffMime(data) == "image/webp"
end

-- Порт FB2Image._load (преобразование URL перед скачиванием).
function ATImageConv.adaptImageUrl(url)
    if type(url) ~= "string" or url == "" then return url end
    local base, query = url:match("^([^?]*)%??(.*)$")
    if not base then base, query = url, nil end

    local params = {}
    if query and query ~= "" then
        for param in query:gmatch("[^&]+") do
            local name, value = param:match("^([^=]*)=?(.*)$")
            -- формат webp вырезается — сайт умеет отдавать исходный формат
            if name:lower() ~= "format" or value:lower() ~= "webp" then
                params[#params + 1] = param
            end
        end
    end
    -- путь .webp — просим сервер отдать jpeg (порт «u.searchParams.set("format","jpeg")»)
    if base:lower():find("%.webp$") then
        params[#params + 1] = "format=jpeg"
    end

    if #params == 0 then return base end
    return base .. "?" .. table.concat(params, "&")
end

-- Конвертация webp → PNG (C-хост Rus.Library и KOReader)
-- ------------------------------------------------------------------

-- Путь а: наш C-хост (host/webp_conv.c) — вендоренная libwebp + PNG-энкодер.
-- В KOReader модуля host нет (pcall), в тестах host-мок может не иметь
-- webp_to_png (проверка типа) — в обоих случаях честно возвращаем nil.
local function hostWebpToPng(data, max_dim)
    local ok_host, host_mod = pcall(require, "host")
    if not ok_host or type(host_mod) ~= "table"
        or type(host_mod.webp_to_png) ~= "function" then
        return nil
    end
    local ok_png, png = pcall(host_mod.webp_to_png, data, max_dim or 0)
    if ok_png and type(png) == "string" and #png > 0 then return png end
    return nil
end

-- Путь б: KOReader (libwebp/mupdf через ui/renderimage) + bb:writePNG.
-- Декодирует webp и кодирует в PNG-файл. Возвращает байты PNG или nil.
local function koreaderToPng(data, tmp_dir)
    local ok, RenderImage = pcall(require, "ui/renderimage")
    if not ok or not RenderImage then return nil end

    local bb
    local ok_render, rendered = pcall(function()
        return RenderImage:renderImageData(data, #data)
    end)
    if not ok_render or not rendered then return nil end
    bb = rendered

    local frames = bb
    -- renderImageData без want_frames возвращает BlitBuffer; на всякий случай
    -- поддержим и таблицу кадров (все кадры потом освобождаем)
    if type(bb) == "table" and bb[1] then frames = bb end

    local tmp_path = tostring(tmp_dir or "/tmp") .. "/author_today_conv.png"
    local ok_png = pcall(function()
        bb:writePNG(tmp_path)
    end)
    -- BlitBuffer — ffi-память, GC её не собирает: освобождаем на любом исходе,
    -- иначе при падении writePNG декодированная картинка остаётся в RAM навсегда
    if type(frames) == "table" and frames[1] then
        for _, frame in ipairs(frames) do
            if type(frame) == "table" and frame.free then pcall(frame.free, frame) end
        end
    elseif type(frames) == "table" and frames.free then
        pcall(frames.free, frames)
    end
    if not ok_png then
        pcall(os.remove, tmp_path)
        return nil
    end

    local file = io.open(tmp_path, "rb")
    if not file then return nil end
    local png = file:read("*a")
    file:close()
    pcall(os.remove, tmp_path)
    if not png or #png == 0 then return nil end
    return png
end

--[[ Готовит скачанные байты к встраиванию в FB2.
Возвращает { data = …, mime = …, converted = bool }.
  - формат уточняется по магическим байтам;
  - webp конвертируется в PNG (сначала C-хост, затем KOReader-путь);
    при неудаче обоих возвращается исходная картинка.
]]
function ATImageConv.ensureEmbeddable(data, mime, tmp_dir)
    local sniffed = ATImageConv.sniffMime(data) or mime or "image/jpeg"
    if sniffed ~= "image/webp" then
        return { data = data, mime = sniffed, converted = false }
    end
    local png = hostWebpToPng(data, ATImageConv.PNG_MAX_DIM)
        or koreaderToPng(data, tmp_dir)
    if png then
        return { data = png, mime = "image/png", converted = true }
    end
    -- конвертация недоступна (вне C-хоста и KOReader) или не удалась:
    -- оставляем как есть
    return { data = data, mime = sniffed, converted = false }
end

return ATImageConv
