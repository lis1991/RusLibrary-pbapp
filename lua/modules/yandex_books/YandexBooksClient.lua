--[[
YandexBooksClient.lua — клиент Яндекс Книг (books.yandex.ru) для
автономных PocketBook-приложений (LuaJIT + шим ssl.https/curl) и ПК.

Логика построена по образцу собственного userscript-плагина пользователя
YandexBooksExtractor v3.0.7 (MIT, greasyfork.org/scripts/585730), код
написан с нуля на Lua. Транспорт — тот же контракт, что у плагина
Author.Today: ssl.https.request (в C-хосте author-today-pbapp это curl,
в тестах — мок), ltn12.sink.table с вилкой (sink, таблица).

Поток скачивания EPUB (каждый шаг проверен офлайн-тестами на фикстурах):
  1. GET {API}/metadata_secret?lang=ru      -> { secret } (base64, 32 байта)
  2. GET {API}/books/{uuid}/metadata/v4     -> { document_uuid, opf, ncx, container }
  3. AES-256-CBC decrypt (IV = первые 16 байт, PKCS7) -> OPF/NCX/container XML
  4. GET {DOC}/{doc_uuid}/contents/OEBPS/{href} -> главы (текст), картинки,
     обложка (бинарные), bookmate.css (необязательный)
  5. сборка EPUB: ZIP STORE, mimetype первым без сжатия

UUID книги — из адреса читалки https://books.yandex.ru/reader/{uuid}
или просто строка [A-Za-z0-9_-].

Отличие от базовой v2.2.5 (правка «90 страниц оглавления в начале»):
вшитую издателем страницу «Содержание» (sgc-toc-*) пропускаем и
вырезаем её item/itemref из content.opf — навигация остаётся в
toc.ncx. Подробнее — комментарий у is_builtin_toc() ниже.
]]
local ATUtils_ok, ATUtils = pcall(require, "ATUtils")
local logger = ATUtils_ok and ATUtils.logger or nil
local socketutil_ok, socketutil = pcall(require, "socketutil")
if not socketutil_ok then
    socketutil = nil
end

local https = require("ssl.https")
local ltn12 = require("ltn12")

local b64 = require("yb_base64")
local aes = require("yb_aes")
local zip = require("yb_zip")
local ybopf = require("yb_opf")
local ybcookies = require("yb_cookies")
local ybjson_ok, ybjson = pcall(require, "yb_json")

local function dbg(...)
    if logger and logger.dbg then return logger.dbg("YandexBooks:", ...) end
end

local function err_log(...)
    if logger and logger.err then return logger.err("YandexBooks:", ...) end
end

-- ------------------------------------------------------------------
-- Вшитая страница «Содержание» (Sigil/Bookmate: классы sgc-toc-*)
-- ------------------------------------------------------------------
-- Ряд издательств кладёт в spine HTML-оглавление, где входы-цифры
-- («1», «2», …) — ссылки class="footnote" на блоки
-- <div class="footnote-content"><h1>N</h1></div> в конце ТОГО ЖЕ файла.
-- Читалки с RMSDK-подобной версткой (в т.ч. PocketBook) считают их
-- сносками и верстают каждую отдельной страницей: у книги «Укрытие…»
-- выходило ~90 страниц «по одной цифре» перед первым абзацем. Ссылки
-- этого файла ведут на сноски, а не на главы, т.е. в любом ридере он
-- бесполезен: навигацию даёт toc.ncx, который мы кладём всегда.
local function is_builtin_toc(html)
    -- ищем именно ИСПОЛЬЗОВАНИЕ класса в разметке (class="sgc-toc-…"),
    -- а не упоминание в <style>: один и тот же CSS с правилами
    -- sgc-toc-* вшит в КАЖДЫЙ файл книги
    return html:find('class%s*=%s*"[^"]*sgc%-toc%-', 1, false) ~= nil
        or html:find("class%s*=%s*'[^']*sgc%-toc%-", 1, false) ~= nil
end

-- Выкидывает из content.opf манифест-<item> и spine-<itemref> файлов,
-- перечисленных в ids (множество id-строк). Возвращает новый XML и
-- число удалённых тегов; тег считается удалённым только парой
-- (item + itemref), поэтому частичный разбор не оставляет битых ссылок.
local function strip_spine_items(opf_xml, ids)
    local item_removed, ref_removed = {}, {}
    for id in pairs(ids) do
        local esc = id:gsub("(%W)", "%%%1")
        -- <item … id="ID" …> — id не обязан быть первым атрибутом
        local before = #opf_xml
        opf_xml = opf_xml:gsub("<item%s[^>]*id%s*=%s*\"" .. esc .. "\"[^>]*>", "", 1)
        if #opf_xml < before then item_removed[#item_removed + 1] = id end
        local before2 = #opf_xml
        opf_xml = opf_xml:gsub("<itemref%s[^>]*idref%s*=%s*\"" .. esc .. "\"[^>]*/?>%s*", "", 1)
        if #opf_xml < before2 then ref_removed[#ref_removed + 1] = id end
    end
    local ok = (#item_removed == #ref_removed) and next(ids) ~= nil
    for id in pairs(ids) do
        local had_item, had_ref = false, false
        for _, x in ipairs(item_removed) do if x == id then had_item = true end end
        for _, x in ipairs(ref_removed) do if x == id then had_ref = true end end
        if not (had_item and had_ref) then ok = false end
    end
    return opf_xml, ok
end

local YBC = {
    BASE = "https://books.yandex.ru",
    API = "https://books.yandex.ru/node-api/p/api/v5",
    DOC = "https://books.yandex.ru/node-api/p/a/4/d",
    USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36",
    -- лимит прыжков по редиректам (301/302/303/307/308) — защита от
    -- зацикливания; сетевых ретраев нет: один запрос = одна попытка
    MAX_REDIRECTS = 5,
}
YBC.__index = YBC

function YBC:new(o)
    o = o or {}
    setmetatable(o, YBC)
    o.request_delay = tonumber(o.request_delay) or 0
    -- JSON-кодек: ATUtils.json в хосте, иначе встроенный yb_json
    o.json = o.json or (ATUtils_ok and ATUtils.json or nil)
        or (ybjson_ok and ybjson or nil)
    o._https = o.https or https -- инъекция транспорта: тесты и адаптеры
    if not o.json then
        error("YandexBooksClient: не найден JSON-кодек (положите ATUtils.lua рядом или передайте opts.json)", 0)
    end
    if o.cookies_text then
        o._jar = ybcookies.parse_text(o.cookies_text)
    elseif o.cookies_path then
        local jar, err = ybcookies.load(o.cookies_path)
        if not jar then error("YandexBooksClient: " .. tostring(err), 0) end
        o._jar = jar
    end
    return o
end

-- ------------------------------------------------------------------
-- HTTP-ядро (контракт тот же, что у AuthorTodayClient)
-- ------------------------------------------------------------------

local function domain_of(url)
    return url:match("^(https?://[^/]+)")
end

local function url_path(url)
    return url:match("^https?://[^/]+(/.*)$") or "/"
end

local URI_SAFE = "[^A-Za-z0-9%-._~]"

local function percent_encode_path(path)
    return (path:gsub(URI_SAFE, function(ch)
        if ch == "/" then return "/" end
        return string.format("%%%02X", ch:byte())
    end))
end

local function safe_sleep(seconds)
    -- ffi/util может отсутствовать вне хоста; пауза не критична
    local ok, ffiutil = pcall(require, "ffi/util")
    if ok and ffiutil and ffiutil.sleep then ffiutil.sleep(seconds) end
end

function YBC:_sleep_before_request()
    local delay = math.ceil(self.request_delay)
    if delay > 0 and self._last_request then
        local elapsed = os.time() - self._last_request
        if elapsed < delay then safe_sleep(delay - elapsed) end
    end
    self._last_request = os.time()
end

function YBC:_cookie_header(url)
    if not self._jar or #self._jar == 0 then return nil end
    local host = domain_of(url):gsub("^https?://", "")
    return ybcookies.header_for(self._jar, host, url_path(url), os.time())
end

--[[
performRequest(opts, attempt) -> { ok, status, headers, error? }
opts: { url, method, headers, body, binary }
Обработка: UA, Cookie из jars, редиректы 301/302/303/307/308
(до MAX_REDIRECTS прыжков). Без авторизационных токенов — Яндекс
Книги работают на session-cookies. Ретраев нет: один запрос = одна
попытка, сетевая ошибка возвращается вызывающему сразу.

ВАЖНО: заголовки Content-Length и Accept-Encoding вручную НЕ ставятся
— их считает/ставит транспорт (C-хост в host/http.c фильтрует
дубликат Content-Length из Lua и включает сжатие сам). Кастомные
заголовки (Origin/Referer/Accept/x-csrf-token и т.п.) не нужны:
проверено живым сервером 2026-12-16 — все три graphql-эндпоинта
отвечают 200 на «Content-Type + Cookie».
]]
function YBC:performRequest(opts, attempt)
    attempt = attempt or 1
    self:_sleep_before_request()

    local headers = {}
    for k, v in pairs(opts.headers or {}) do headers[k] = v end
    headers["User-Agent"] = headers["User-Agent"] or self.USER_AGENT
    -- Accept-Encoding НЕ ставим: C-хост включает сжатие сам
    -- (CURLOPT_ACCEPT_ENCODING "gzip, deflate" в host/http.c) и
    -- распаковывает ответ до Lua; свой заголовок давал бы дубликат.

    local cookie = self:_cookie_header(opts.url)
    if cookie then headers["Cookie"] = cookie end

    local sink, sink_table = ltn12.sink.table({})
    local request = {
        url = opts.url,
        method = opts.method or "GET",
        headers = headers,
        sink = opts.sink or sink,
        source = opts.body and ltn12.source.string(opts.body) or nil,
        protocol = "any",
        options = "all",
    }

    if socketutil_ok and socketutil.set_timeout then
        if opts.binary then
            socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
        else
            socketutil:set_timeout(socketutil.DEFAULT_BLOCK_TIMEOUT, socketutil.DEFAULT_TOTAL_TIMEOUT)
        end
    end

    dbg("request", opts.method or "GET", opts.url)
    local response, status, response_headers = self._https.request(request)

    if socketutil_ok and socketutil.reset_timeout then socketutil:reset_timeout() end

    -- редиректы (как в AT: location -> абсолютный URL, повтор)
    if (status == 301 or status == 302 or status == 303 or status == 307 or status == 308)
        and type(response_headers) == "table" and response_headers.location then
        local location = response_headers.location
        if location:sub(1, 1) == "/" then
            location = domain_of(opts.url) .. location
        end
        if attempt < self.MAX_REDIRECTS then
            opts.url = location
            return self:performRequest(opts, attempt + 1)
        end
    end

    if response == 1 then
        return { ok = status >= 200 and status < 300, status = status,
                 headers = response_headers }, table.concat(sink_table or {})
    end

    err_log("request failed", opts.url, tostring(status))
    return { ok = false, status = status,
             error = "Сеть недоступна или сервер не ответил ("
                 .. tostring(status) .. ")" },
        nil
end

function YBC:_fetchBody(opts)
    local sink, sink_table = ltn12.sink.table({})
    opts.sink = opts.sink or sink
    local result = self:performRequest(opts)
    return result, table.concat(sink_table or {})
end

-- JSON GET: { ok, data } | { ok = false, status?, error }
function YBC:getJSON(url)
    local result, body = self:_fetchBody({ url = url })
    if not result.ok then
        return { ok = false, status = result.status,
                 error = result.error or ("HTTP " .. tostring(result.status)) }
    end
    local decoded, err = self.json.decode(body)
    if decoded == nil then
        return { ok = false, error = "Некорректный ответ сервера: " .. tostring(err) }
    end
    return { ok = true, data = decoded }
end

-- ------------------------------------------------------------------
-- API Яндекс Книг
-- ------------------------------------------------------------------

-- Ключ расшифровки метаданных. Публичный ротируемый ключ (не секрет
-- пользователя), но значение наружу не логируем.
function YBC:metadata_secret()
    local resp = self:getJSON(self.API .. "/metadata_secret?lang=ru")
    if not resp.ok then return nil, resp.error end
    local secret = resp.data and resp.data.secret
    if not secret or secret == "" then
        return nil, "API не вернул ключ шифрования (secret)"
    end
    return secret
end

-- Метаданные книги: { document_uuid, opf, ncx, container } — массивы байтов.
function YBC:book_metadata(book_uuid)
    local resp = self:getJSON(self.API .. "/books/" .. book_uuid .. "/metadata/v4?lang=ru")
    if not resp.ok then return nil, resp.error end
    local meta = resp.data
    if not meta or not meta.document_uuid then
        return nil, "Не найден document_uuid (книга недоступна аккаунту?)"
    end
    if not meta.opf or not meta.ncx or not meta.container then
        return nil, "API вернул не все данные (opf/ncx/container)"
    end
    return meta
end

-- ------------------------------------------------------------------
-- Расшифровка и документ-сервер
-- ------------------------------------------------------------------

-- поле metadata — JSON-массив чисел (или строка); -> бинарная Lua-строка
local function bytes_to_string(v)
    if type(v) == "string" then return v end
    if type(v) == "table" then
        local parts = {}
        for i = 1, #v do
            local b = tonumber(v[i])
            if not b or b < 0 or b > 255 then
                return nil, "поле метаданных содержит некорректный байт: " .. tostring(v[i])
            end
            parts[i] = string.char(b)
        end
        return table.concat(parts)
    end
    return nil, "неожиданный тип поля метаданных: " .. type(v)
end

function YBC:decrypt_field(field, secret_b64)
    local data, err = bytes_to_string(field)
    if not data then return nil, err end
    local key, kerr = b64.decode(secret_b64)
    if not key then return nil, "ключ: " .. tostring(kerr) end
    return aes.cbc_decrypt(data, key)
end

function YBC:doc_url(doc_uuid, rel_path)
    return self.DOC .. "/" .. doc_uuid .. "/contents/OEBPS/"
        .. percent_encode_path(rel_path)
end

-- Файл из документа: текст или бинарные данные.
function YBC:fetch_doc(doc_uuid, rel_path, binary)
    local result, body = self:_fetchBody({
        url = self:doc_url(doc_uuid, rel_path),
        binary = binary,
    })
    if not result.ok then
        return nil, "HTTP " .. tostring(result.status) .. " при запросе " .. rel_path
    end
    return body
end

-- ------------------------------------------------------------------
-- Скачивание EPUB
-- ------------------------------------------------------------------

function YBC.safe_filename(str)
    str = tostring(str or ""):gsub('[/\\:*?"<>|]', "_")
    str = str:gsub("[%c]", " "):gsub("%s+", " "):gsub("^%s*(.-)%s*$", "%1")
    if str == "" then str = "book" end
    if #str > 80 then str = str:sub(1, 80) end
    return str
end

-- UUID книги из адреса читалки (…/reader/{uuid}), страницы книги
-- (…/books/{uuid} или …/books/{slug}-{uuid}, v2.3) или «голого» uuid.
-- У slug-URL uuid — сегмент после ПОСЛЕДНЕГО «-» (жадный .-* съедает весь
-- slug; у Bookmate-uuid дефисов не встречалось: mEhA3o5t, lzM6t34O).
function YBC.parse_book_uuid(value)
    value = tostring(value or "")
    local uuid = value:match("/reader/([A-Za-z0-9%-_]+)")
        or value:match("/books/([A-Za-z0-9%-_]+)")
    if uuid then
        return uuid:match(".*%-([A-Za-z0-9%-_]+)$") or uuid
    end
    return value:match("^([A-Za-z0-9%-_]+)$") and value or nil
end

function YBC.is_image(media_type)
    return media_type:sub(1, 6) == "image/"
end

--[[
download_epub(book_uuid, opts) -> true, info | nil, err
opts: { out_path, on_status(text, fraction), with_images, with_cover }
info: { path, title, doc_uuid, chapters, images, skipped, size }
Пропуски картинок/обложки не фатальны (как в extractor); ошибка главы
прерывает скачивание.
]]
function YBC:download_epub(book_uuid, opts)
    opts = opts or {}
    local on_status = opts.on_status or function() end
    local with_images = opts.with_images ~= false
    local with_cover = opts.with_cover ~= false

    on_status("Запрашиваем ключ…", 0.02)
    local secret, err = self:metadata_secret()
    if not secret then return nil, err end

    on_status("Получаем metadata/v4…", 0.06)
    local meta
    meta, err = self:book_metadata(book_uuid)
    if not meta then return nil, err end
    local doc_uuid = meta.document_uuid

    on_status("Расшифровываем OPF/NCX…", 0.10)
    local opf_xml, ncx_xml, con_xml
    opf_xml, err = self:decrypt_field(meta.opf, secret)
    if not opf_xml then return nil, "opf: " .. err end
    ncx_xml, err = self:decrypt_field(meta.ncx, secret)
    if not ncx_xml then return nil, "ncx: " .. err end
    con_xml, err = self:decrypt_field(meta.container, secret)
    if not con_xml then return nil, "container: " .. err end

    local opf = ybopf.parse(opf_xml)
    if #opf.spine == 0 then return nil, "Spine пустой" end
    local title = opf.title ~= "" and opf.title or book_uuid

    -- чистка оглавления: точки-заглушки fixtoc (картинки-титулы, копирайт)
    -- в оглавление не попадают; docTitle — название книги
    ncx_xml = ybopf.sanitize_ncx(ncx_xml, title)

    local entries = {
        { name = "mimetype", data = "application/epub+zip" },
        { name = "META-INF/container.xml", data = con_xml },
        -- content.opf добавим после глав: если встретится вшитая страница
        -- «Содержание» (sgc-toc-*), из OPF надо выкинуть её item/itemref
        { name = "OEBPS/toc.ncx", data = ncx_xml },
    }

    on_status("Загружаем стили…", 0.12)
    local css = self:fetch_doc(doc_uuid, "bookmate.css", false)
    if css then entries[#entries + 1] = { name = "OEBPS/bookmate.css", data = css } end

    local skipped = {}
    local image_misses = 0

    -- обложка (манифест: meta[name=cover] -> content=id -> item.href)
    if with_cover and opf.cover_href then
        on_status("Загружаем обложку…", 0.14)
        local cover = self:fetch_doc(doc_uuid, opf.cover_href, true)
        if cover then
            entries[#entries + 1] = { name = "OEBPS/" .. opf.cover_href, data = cover }
        else
            skipped[#skipped + 1] = "обложка: " .. opf.cover_href
        end
    end

    -- картинки: все image/* из манифеста, кроме обложки
    local image_files = {}
    if with_images then
        for _, item in ipairs(opf.manifest_list) do
            if self.is_image(item.media_type)
                and item.href ~= opf.cover_href
                and item.href ~= "bookmate.css" then
                image_files[#image_files + 1] = item.href
            end
        end
    end

    local total_steps = #opf.spine + #image_files
    local done = 0

    on_status("Загружаем главы…", 0.15)
    local toc_files = {} -- вшитые «Оглавления» (sgc-toc-*): { id=, href=, data= }
    local href_to_id = {}
    for _, item in ipairs(opf.manifest_list) do
        href_to_id[item.href] = item.id
    end
    for i, href in ipairs(opf.spine) do
        -- spine-ссылки бывают с #фрагментом — файл без него
        local bare = href:match("^(.-)#") or href
        local chapter, cerr = self:fetch_doc(doc_uuid, bare, false)
        if not chapter then
            return nil, "Не удалось скачать главу " .. i .. " (" .. bare .. "): " .. cerr
        end
        local mid = href_to_id[bare]
        -- пропускаем вшитое «Оглавление», но так чтобы в spine остался
        -- хотя бы один файл (иначе не режем — пусть будет как было)
        if is_builtin_toc(chapter) and mid and #opf.spine - #toc_files >= 2 then
            toc_files[#toc_files + 1] = { id = mid, href = bare, data = chapter }
            skipped[#skipped + 1] = "вшитое «Оглавление»: " .. bare
            dbg("пропущена вшитая страница оглавления:", bare)
        else
            entries[#entries + 1] = { name = "OEBPS/" .. bare, data = chapter }
        end
        done = done + 1
        on_status(string.format("Глава %d / %d…", i, #opf.spine),
            0.15 + (done / total_steps) * 0.55)
    end

    if #toc_files > 0 then
        local ids = {}
        for _, t in ipairs(toc_files) do ids[t.id] = true end
        local stripped, ok = strip_spine_items(opf_xml, ids)
        if ok then
            opf_xml = stripped
        else
            -- правка OPF не сошлась — возвращаем файлы, чтобы OPF
            -- не ссылался на отсутствующие (валидность EPUB дороже)
            for _, t in ipairs(toc_files) do
                entries[#entries + 1] = { name = "OEBPS/" .. t.href, data = t.data }
            end
        end
    end
    entries[#entries + 1] = { name = "OEBPS/content.opf", data = opf_xml }

    if #image_files > 0 then
        on_status("Загружаем картинки…", 0.75)
        local skipped_images = 0
        for _, href in ipairs(image_files) do
            local image, ierr = self:fetch_doc(doc_uuid, href, true)
            if image then
                entries[#entries + 1] = { name = "OEBPS/" .. href, data = image }
            else
                skipped[#skipped + 1] = href
                skipped_images = skipped_images + 1
            end
            done = done + 1
            on_status(string.format("Картинка %d / %d…", done - #opf.spine, #image_files),
                0.75 + (done / total_steps) * 0.10)
        end
        image_misses = skipped_images
    end

    on_status("Собираем EPUB…", 0.90)
    local zip_data = zip.build(entries)

    on_status("Записываем файл…", 0.95)
    local out_path = opts.out_path
        or (self.safe_filename(title) .. ".epub")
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
        doc_uuid = doc_uuid,
        chapters = #opf.spine - #toc_files,
        builtin_toc_removed = #toc_files,
        images = #image_files - image_misses + (opf.cover_href and 1 or 0),
        skipped = skipped,
        size = #zip_data,
    }
end

-- Быстрая проверка доступа: cookies собраны, metadata_secret доступен.
function YBC:check_auth()
    -- вызов через двоеточие: точечный вызов подменял бы self строкой-URL
    local cookie = self:_cookie_header(self.BASE .. "/")
    if not cookie then
        return false, "в cookie-jar нет подходящих кук для books.yandex.ru"
    end
    local ok, err = self:metadata_secret()
    if not ok then
        return false, "metadata_secret: " .. tostring(err)
    end
    return true, "cookies действуют, доступ к API есть"
end

return YBC
