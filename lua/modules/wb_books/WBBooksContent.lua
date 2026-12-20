--[[
WBBooksContent.lua — ридер-контур WB Книг: публикация книги → EPUB.

Источник фактов — HAR сессии чтения books.wildberries.ru (2026-12-20,
«Горе от ума», QZIlhwx4xp: открытие ридера + перелистывание страниц):

  - POST https://books.wildberries.ru/api/v2/content/book, тело {"path": …}
    (клиент — WBBooksClient:postContent, куки те же, что у wb-api);
  - путь публикации приходит В КАРТОЧКЕ книги: files.parsed — полная
    ("vol5/book/{id}/content.json"), meta.sample.path — фрагмент
    ("vol5/book/{id}/sample/content.json"). Поле files встречено в SSR-
    данных страницы /ebook/{id}; в short-карточках site-API files НЕТ,
    только sample — тогда путь полной книги выводится из sample-пути
    (соотношение «/sample/ ↔ без /sample» подтверждено на одной книге,
    при ошибке манифеста пользователь увидит сообщение);
  - манифест → JSON {toc, content, size, base_path}: toc/content —
    base64 NCX и OPF; base_path — префикс ресурсов; size — карта размеров
    html, СМЫСЛ НЕ ЯСЕН (числа не равны фактическим байтам, картинки не
    перечислены) — не используется;
  - ресурсы — тем же POST: path = base_path .. "/" .. href из манифеста
    OPF ("cXXX.html", "img/x.png"), ответ сырой text/html / image/png;
  - container.xml сервер не отдаёт (ридер рендерит файлы напрямую) —
    для EPUB генерируем сами.

Сборка EPUB — конвейер Яндекс Книг: yb_opf.parse (spine/manifest) →
ресурсы постами → yb_zip.build (STORE, mimetype первым без сжатия).
NCX прогоняется через ybopf.sanitize_ncx (для WB-книг он чистый —
безвредно: удаляются только точки-заглушки без подписей).

Транспорт инъецируется через client (WBBooksClient) — смок-тест офлайн.
]]
local b64 = require("yb_base64")
local ybopf = require("yb_opf")
local zip = require("yb_zip")

local M = {}

-- EPUB-контейнер: сервер его не даёт, ссылаемся на наш путь OPF
M.CONTAINER_XML = table.concat({
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<container version="1.0" '
        .. 'xmlns="urn:oasis:names:tc:opendocument:xmlns:container">',
    '  <rootfiles>',
    '    <rootfile full-path="OEBPS/content.opf" '
        .. 'media-type="application/oebps-package+xml"/>',
    '  </rootfiles>',
    '</container>',
}, "\n")

-- Имя файла EPUB из названия книги (копия правила YandexBooksClient).
function M.safe_filename(str)
    str = tostring(str or ""):gsub('[/\\:*?"<>|]', "_")
    str = str:gsub("[%c]", " "):gsub("%s+", " "):gsub("^%s*(.-)%s*$", "%1")
    if str == "" then str = "book" end
    if #str > 80 then str = str:sub(1, 80) end
    return str
end

-- id книги из пути публикации ("vol5/book/QZIlhwx4xp/content.json" →
-- "QZIlhwx4xp"); sample-пути тоже подходят.
function M.book_id_from_path(path)
    return tostring(path or ""):match("book/([%w%-_]+)/")
end

-- id книги из адреса страницы (/ebook/{id}/…, /book/{id}) или «голый» id
-- (короткий код букв+цифр, напр. QZIlhwx4xp).
function M.parse_book_id(value)
    value = tostring(value or "")
    local id = value:match("/ebook/([%w%-_]+)")
        or value:match("/book/([%w%-_]+)")
    if id then return id end
    if value:match("^[%w%-_]+$") and #value >= 4 then return value end
    return nil
end

-- Путь публикации полной книги из объекта карточки. Порядок:
--   1) files.parsed (SSR-форма карточки, возможно и wb-api);
--   2) вывод из sample-пути: "…/sample/content.json" → "…/content.json"
--      (short-карточки files не отдают — проверено HAR-ом site-API).
function M.content_path_from_card(card)
    card = card or {}
    -- {files, meta.files}: nil в середине остановил бы ipairs — собрать
    -- список без пустот
    local files_list = { card.files }
    if type(card.meta) == "table" then
        files_list[#files_list + 1] = card.meta.files
    end
    for _, files in ipairs(files_list) do
        if type(files) == "table" and type(files.parsed) == "string"
            and files.parsed ~= "" then
            return files.parsed
        end
    end
    local sample = M.sample_path_from_card(card)
    if sample then
        local full = sample:gsub("/sample/content%.json$", "/content.json")
        if full ~= sample then return full end
    end
    return nil
end

-- Путь публикации фрагмента (пробы): sample.path на верхнем уровне
-- (SSR-форма) или в meta (short-карточки).
function M.sample_path_from_card(card)
    card = card or {}
    local spots = { card.sample }
    if type(card.meta) == "table" then
        spots[#spots + 1] = card.meta.sample
    end
    for _, s in ipairs(spots) do
        if type(s) == "table" and type(s.path) == "string" and s.path ~= "" then
            return s.path
        end
    end
    return nil
end

-- Разбор манифеста content.json → {base_path, opf_xml, ncx_xml}.
-- Поля toc/content — base64; проверяем маркеры XML, чтобы не собрать
-- «EPUB» из ошибочной HTML-страницы антибота.
function M.parse_manifest(json_text, json)
    local decoded, derr = json.decode(json_text)
    if type(decoded) ~= "table" then
        return nil, "манифест не JSON: " .. tostring(derr or type(decoded))
    end
    if type(decoded.base_path) ~= "string" or decoded.base_path == "" then
        return nil, "в манифесте нет base_path"
    end
    local opf_xml, oerr = b64.decode(decoded.content)
    if not opf_xml or opf_xml:find("<package", 1, true) == nil then
        return nil, "content (OPF): " .. tostring(oerr or "нет <package>")
    end
    local ncx_xml, nerr = b64.decode(decoded.toc)
    if not ncx_xml or ncx_xml:find("<navMap", 1, true) == nil then
        return nil, "toc (NCX): " .. tostring(nerr or "нет <navMap>")
    end
    return {
        base_path = decoded.base_path,
        opf_xml = opf_xml,
        ncx_xml = ncx_xml,
    }
end

--[[
download_book(client, content_path, opts) -> true, info | nil, err
opts: { out_path, on_status(text, fraction), with_images }
info: { path, title, book_id, chapters, images, skipped, size, base_path }
Пропуск картинки не фатален; ошибка манифеста/главы прерывает скачивание.
]]
function M.download_book(client, content_path, opts)
    opts = opts or {}
    local on_status = opts.on_status or function() end
    local json = client.json
    if not json then return nil, "у клиента нет json-кодека" end

    on_status("Запрашиваем манифест…", 0.02)
    local resp = client:postContent(content_path)
    if not resp.ok then
        return nil, "манифест: " .. tostring(resp.error)
    end
    local manifest, merr = M.parse_manifest(resp.body, json)
    if not manifest then return nil, merr end

    local opf = ybopf.parse(manifest.opf_xml)
    if #opf.spine == 0 then return nil, "Spine пустой" end
    local title = opf.title ~= ""
        and opf.title
        or M.book_id_from_path(content_path) or "wb_book"
    -- чистка оглавления: точки-заглушки (WB-NCX чистый — безвредно)
    local ncx_xml = ybopf.sanitize_ncx(manifest.ncx_xml, title)

    local entries = {
        { name = "mimetype", data = "application/epub+zip" },
        { name = "META-INF/container.xml", data = M.CONTAINER_XML },
        { name = "OEBPS/toc.ncx", data = ncx_xml },
    }

    local skipped = {}

    -- главы: href из spine (дубли и #фрагменты схлопываем)
    local spine_hrefs, seen = {}, {}
    for _, href in ipairs(opf.spine) do
        local bare = href:match("^(.-)#") or href
        if not seen[bare] then
            seen[bare] = true
            spine_hrefs[#spine_hrefs + 1] = bare
        end
    end

    -- картинки: все image/* из манифеста
    local image_files = {}
    if opts.with_images ~= false then
        for _, item in ipairs(opf.manifest_list) do
            if item.media_type:sub(1, 6) == "image/" then
                image_files[#image_files + 1] = item.href
            end
        end
    end

    local total_steps = #spine_hrefs + #image_files
    local done = 0
    local fetched = {}
    for i, bare in ipairs(spine_hrefs) do
        on_status(string.format("Глава %d / %d…", i, #spine_hrefs),
            0.05 + (done / math.max(total_steps, 1)) * 0.70)
        local r = client:postContent(manifest.base_path .. "/" .. bare)
        if not r.ok then
            return nil, "Не удалось скачать главу " .. i
                .. " (" .. bare .. "): " .. tostring(r.error)
        end
        fetched[bare] = r.body
        done = done + 1
    end
    for _, bare in ipairs(spine_hrefs) do
        entries[#entries + 1] = { name = "OEBPS/" .. bare,
            data = fetched[bare] }
    end
    entries[#entries + 1] = { name = "OEBPS/content.opf",
        data = manifest.opf_xml }

    local image_misses = 0
    if #image_files > 0 then
        on_status("Загружаем иллюстрации…", 0.78)
        for j, href in ipairs(image_files) do
            local r = client:postContent(manifest.base_path .. "/" .. href)
            if r.ok then
                entries[#entries + 1] = { name = "OEBPS/" .. href,
                    data = r.body }
            else
                skipped[#skipped + 1] = href
                image_misses = image_misses + 1
            end
            done = done + 1
            on_status(string.format("Иллюстрация %d / %d…", j,
                #image_files),
                0.78 + (done / math.max(total_steps, 1)) * 0.12)
        end
    end

    on_status("Собираем EPUB…", 0.92)
    local zip_data = zip.build(entries)

    on_status("Записываем файл…", 0.96)
    local out_path = opts.out_path or (M.safe_filename(title) .. ".epub")
    local file = io.open(out_path, "wb")
    if not file then
        return nil, "не удалось открыть файл на запись: " .. out_path
    end
    file:write(zip_data)
    file:close()

    on_status("Готово", 1.0)
    return true, {
        path = out_path,
        title = title,
        book_id = M.book_id_from_path(content_path),
        chapters = #opf.spine,
        images = #image_files - image_misses,
        skipped = skipped,
        size = #zip_data,
        base_path = manifest.base_path,
    }
end

return M
