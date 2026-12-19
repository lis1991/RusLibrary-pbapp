--[[
yb_ssr.lua — извлечение данных из SSR-страниц books.yandex.ru (Next.js).

Сайт отдаёт страницы, где данные GraphQL-запросов уже встроены в HTML двумя
способами (оба проверены на живых страницах и HAR-выгрузке):
  1. скриптовые вставки (window[Symbol.for("ApolloSSRDataTransport")] ??= [])
     .push({...}) — готовые ответы Apollo (курсор + список авторов и т.п.);
  2. поток Next.js flight: self.__next_f.push([N,"…"]) — склеенный payload,
     внутри которого лежат блоки "<id>:T<len>,{json}" с ответами
     ("type":"next","value":{"data":…}) — витрины/разделы/книги автора.

Зачем: каталог и «Мои авторы» сайт рендерит на сервере, а клиентских
GraphQL-запросов для них в белом списке нет; SSR-путь — рабочий и простой.

Публичные функции (возвращают таблицу или nil, ошибка):
  extract_pushed_json(html)        -> массив разобранных push-объектов
  extract_flight_data(html)        -> массив value.data из flight-блоков
  parse_my_authors(html)           -> { persons={…}, cursor }
  parse_author(html)               -> { name, uuid, books={…}, cursor }
  parse_showcase(html)             -> { name, uuid, parents, sections={…} }
  parse_section(html)              -> { title, items={…}, cursor }
  parse_search_categories(html)    -> { categories={…} }
  parse_book(html)                 -> карточка книги /books/{slug}-{uuid}
]]

local M = {}

-- ------------------------------------------------------------------
-- Низкий уровень: сканер JSON-литералов в «грязном» тексте
-- ------------------------------------------------------------------

local function find_braced(s, start_pos)
    -- возвращает { текст = "...", end_pos = N } для JSON-объекта,
    -- начинающегося с позиции start_pos (там должна стоять '{')
    local depth, instr, esc = 0, false, false
    local n = #s
    local i = start_pos
    while i <= n do
        local c = s:sub(i, i)
        if instr then
            if esc then esc = false
            elseif c == "\\" then esc = true
            elseif c == '"' then instr = false end
        else
            if c == '"' then instr = true
            elseif c == "{" then depth = depth + 1
            elseif c == "}" then
                depth = depth - 1
                if depth == 0 then
                    return s:sub(start_pos, i), i
                end
            end
        end
        i = i + 1
    end
    return nil, nil
end

-- ------------------------------------------------------------------
-- 1) ApolloSSRDataTransport: .push({...}) рядом с маркером
-- ------------------------------------------------------------------

function M.extract_pushed_json(html)
    local results = {}
    local pos = 1
    while true do
        local push_at = html:find('%.push%(%{', pos)
        if not push_at then break end
        local brace_at = html:find("%{", push_at)
        local marker_at = html:find("ApolloSSRDataTransport",
            math.max(1, push_at - 200), true)
        if brace_at and marker_at and marker_at < push_at then
            local raw, end_pos = find_braced(html, brace_at)
            if raw and #raw < 2 * 1024 * 1024 then
                results[#results + 1] = { raw = raw, end_pos = end_pos }
            end
            if end_pos then pos = end_pos + 1 else pos = push_at + 1 end
        else
            pos = push_at + 1
        end
    end
    return results
end

-- ------------------------------------------------------------------
-- 2) Next.js flight: склейка self.__next_f.push([N,"…"]) + блоки T<len>
-- ------------------------------------------------------------------

-- кодер UTF-8 (локальная копия, чтобы yb_ssr не зависел от yb_json)
local function utf8_encode_cp(cp)
    local function fd(a, b) return math.floor(a / b) end
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + fd(cp, 0x40), 0x80 + (cp % 0x40))
    end
    if cp < 0x10000 then
        return string.char(0xE0 + fd(cp, 0x1000),
            0x80 + (fd(cp, 0x40) % 0x40), 0x80 + (cp % 0x40))
    end
    return string.char(0xF0 + fd(cp, 0x40000),
        0x80 + (fd(cp, 0x1000) % 0x40),
        0x80 + (fd(cp, 0x40) % 0x40), 0x80 + (cp % 0x40))
end

-- распаковка JSON-строки (escaped) без полного парсера
local function unescape_js_string(quoted)
    -- quoted включает внешние кавычки
    local body = quoted:sub(2, -2)
    local out = {}
    local i = 1
    while i <= #body do
        local c = body:sub(i, i)
        if c == "\\" then
            local nxt = body:sub(i + 1, i + 1)
            if nxt == "n" then out[#out + 1] = "\n"; i = i + 2
            elseif nxt == "t" then out[#out + 1] = "\t"; i = i + 2
            elseif nxt == "r" then out[#out + 1] = "\r"; i = i + 2
            elseif nxt == "b" then out[#out + 1] = "\b"; i = i + 2
            elseif nxt == "f" then out[#out + 1] = "\f"; i = i + 2
            elseif nxt == "u" then
                local hex = body:sub(i + 2, i + 5)
                local cp = tonumber(hex, 16)
                if cp then
                    -- суррогатные пары
                    if cp >= 0xD800 and cp <= 0xDBFF
                        and body:sub(i + 6, i + 7) == "\\u" then
                        local low = tonumber(body:sub(i + 8, i + 11), 16)
                        if low and low >= 0xDC00 and low <= 0xDFFF then
                            cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
                            i = i + 12
                        else
                            i = i + 6
                        end
                    else
                        i = i + 6
                    end
                    out[#out + 1] = utf8_encode_cp(cp)
                else
                    i = i + 6
                end
            else
                -- \" \\ \/ и прочие: копируем следующий символ как есть
                out[#out + 1] = nxt
                i = i + 2
            end
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

function M.flight_payload(html)
    -- длина префикса "self.__next_f.push([" = 20
    local PREFIX_LEN = 20
    local chunks = {}
    local pos = 1
    while true do
        local at = html:find('self%.__next_f%.push%(%[', pos)
        if not at then break end
        local num_from, num_to = html:find("^%d+", at + PREFIX_LEN)
        if num_from then
            local comma = html:find(",", num_to + 1, true)
            if comma and html:sub(comma + 1, comma + 1) == '"' then
                -- конец строки ищем с учётом экранирования: ближайшая
                -- НЕэкранированная кавычка (после неё должно стоять ')')
                local i = comma + 2
                local found = nil
                while i <= #html do
                    local c = html:sub(i, i)
                    if c == "\\" then
                        i = i + 2
                    elseif c == '"' then
                        found = i
                        break
                    else
                        i = i + 1
                    end
                end
                if found then
                    local quoted = html:sub(comma + 1, found)
                    chunks[#chunks + 1] = unescape_js_string(quoted)
                    pos = found + 2
                else
                    pos = at + 1
                end
            else
                pos = at + 1
            end
        else
            pos = at + 1
        end
    end
    return table.concat(chunks)
end

function M.extract_flight_data(html)
    local payload = M.flight_payload(html)
    local out = {}
    -- блоки вида "<hex>:T<hex>,{json}"
    local pos = 1
    while true do
        local at = payload:find(":[Tt]", pos)
        if not at then break end
        -- длина блока после T — hex-число до запятой
        local len_from, len_to = payload:find("^%x+", at + 3)
        if len_from then
            local comma = payload:find(",", len_to + 1, true)
            if comma and payload:sub(comma + 1, comma + 1) == "{" then
                local raw, end_pos = find_braced(payload, comma + 1)
                if raw then
                    out[#out + 1] = raw
                    pos = end_pos + 1
                else
                    pos = at + 1
                end
            else
                pos = at + 1
            end
        else
            pos = at + 1
        end
    end
    return out
end

-- ------------------------------------------------------------------
-- Разбор данных домена (JSON уже распарсен yb_json)
-- ------------------------------------------------------------------

local function person_brief(p)
    if type(p) ~= "table" then return nil end
    return {
        uuid = p.uuid,
        name = p.name,
        roles = type(p.roles) == "table" and table.concat(p.roles, ", ") or nil,
        avatar_url = type(p.avatar) == "table" and p.avatar.url or nil,
        hidden = p.hidden == true,
    }
end

-- поле «книга» внутри элемента витрины/поиска/автора: TextBook{book=…},
-- AudioBook{book=…, narrators}, Book{…}, Series{…}, Bookshelf{…}
function M.book_brief(item)
    if type(item) ~= "table" then return nil end
    local t = item.__typename or "?"
    if t == "TextBook" or t == "AudioBook" or t == "ComicBook" or t == "TextSerial" then
        local b = item.book or {}
        local authors = {}
        if type(b.authors) == "table" then
            for _, a in ipairs(b.authors) do
                authors[#authors + 1] = a.name or "?"
            end
        end
        local narrators = {}
        if type(item.narrators) == "table" then
            for _, a in ipairs(item.narrators) do
                narrators[#narrators + 1] = a.name or "?"
            end
        end
        local price
        if type(b.purchaseOffer) == "table" and b.purchaseOffer.price then
            price = tostring(b.purchaseOffer.price) .. " "
                .. tostring(b.purchaseOffer.currency or "")
        end
        local listeners
        if type(b.auditory) == "table" then listeners = b.auditory.total end
        return {
            kind = t,
            uuid = b.uuid or b.initUuid,
            init_uuid = b.initUuid or b.uuid,
            name = b.name or "?",
            authors = table.concat(authors, ", "),
            narrators = #narrators > 0 and table.concat(narrators, ", ") or nil,
            -- адрес обложки (cover.url из GraphQL/SSR) — для вида-карточек
            cover_url = (type(b.cover) == "table" and b.cover.url) or nil,
            price = price,
            listeners = listeners,
            in_library = type(item.progress) == "table"
                and item.progress.inLibrary == true or false,
        }
    elseif t == "Series" or t == "Bookshelf" or t == "Topic" or t == "Person"
        or t == "User" or t == "Publisher" then
        local authors = {}
        if type(item.authors) == "table" then
            for _, a in ipairs(item.authors) do
                authors[#authors + 1] = a.name or "?"
            end
        end
        return {
            kind = t,
            uuid = item.uuid,
            name = item.name or "?",
            authors = table.concat(authors, ", "),
            listeners = type(item.items) == "table"
                and (item.items.total or item.items.followersCount) or nil,
            works_count = item.worksCount,
        }
    end
    return nil
end

-- ------------------------------------------------------------------
-- Публичные парсеры страниц
-- ------------------------------------------------------------------

local json_ok, ybjson = pcall(require, "yb_json")
if not json_ok then ybjson = nil end

local function decode_all(raw_list)
    local decoded = {}
    for _, raw in ipairs(raw_list) do
        if ybjson then
            local obj, err = ybjson.decode(raw.raw or raw)
            if obj then decoded[#decoded + 1] = obj end
        end
    end
    return decoded
end

-- «Мои авторы»: данные идут через ApolloSSRDataTransport
function M.parse_my_authors(html)
    if not ybjson then return nil, "yb_json недоступен" end
    for _, pushed in ipairs(M.extract_pushed_json(html)) do
        local obj = ybjson.decode(pushed.raw)
        for _, ev in ipairs((obj or {}).events or {}) do
            local data = type(ev) == "table" and ev.value and ev.value.data or nil
            local subs = data and data.profile and data.profile.subscriptions or nil
            if subs and type(subs.page) == "table" then
                local persons = {}
                for _, p in ipairs(subs.page) do
                    persons[#persons + 1] = person_brief(p)
                end
                return { persons = persons, cursor = subs.cursor }
            end
        end
    end
    return nil, "в SSR-странице не найдены подписки на авторов"
end

-- Страница автора: flight-блок с data.person.relations.author.books
-- (в блоке могут приходить ДВА person: краткий и с relations — берём тот,
-- где есть books, иначе любой)
function M.parse_author(html)
    if not ybjson then return nil, "yb_json недоступен" end
    local fallback
    for _, raw in ipairs(M.extract_flight_data(html)) do
        local obj = ybjson.decode(raw)
        local data = type(obj) == "table" and obj.value and obj.value.data or nil
        local person = data and data.person or nil
        if person then
            local rel = type(person.relations) == "table"
                and person.relations.author or nil
            local books_block = rel and rel.books or nil
            if type(books_block) == "table"
                and type(books_block.page) == "table" and #books_block.page > 0 then
                -- лучший вариант: автор сразу со списком книг
                local books = {}
                for _, item in ipairs(books_block.page) do
                    books[#books + 1] = M.book_brief(item)
                end
                return {
                    name = person.name
                        or (fallback and fallback.name) or nil,
                    uuid = person.uuid or (fallback and fallback.uuid) or nil,
                    bio = person.shortDescription
                        or (fallback and fallback.bio) or nil,
                    books = books,
                    cursor = books_block.cursor or nil,
                }
            end
            if not fallback then
                fallback = { name = person.name, uuid = person.uuid,
                             bio = person.shortDescription or nil,
                             books = {}, cursor = nil }
            end
        end
    end
    if fallback then return fallback end
    return nil, "в SSR-странице не найден автор"
end

-- Витрина категории: flight-блок с data.showcase.items.page (разделы с книгами)
function M.parse_showcase(html)
    if not ybjson then return nil, "yb_json недоступен" end
    local best
    for _, raw in ipairs(M.extract_flight_data(html)) do
        local obj = ybjson.decode(raw)
        local data = type(obj) == "table" and obj.value and obj.value.data or nil
        local showcase = data and data.showcase or nil
        if showcase and type(showcase.items) == "table"
            and type(showcase.items.page) == "table" then
            best = showcase
        elseif showcase and type(showcase.children) == "table" and not best then
            best = showcase -- хотя бы навигация
        end
    end
    if not best then return nil, "в SSR-странице не найдена витрина" end

    local result = {
        name = best.name,
        uuid = best.uuid,
        parents = {},
        sections = {},
        cursor = type(best.items) == "table" and best.items.cursor or nil,
    }
    if type(best.parents) == "table" then
        for _, p in ipairs(best.parents) do
            result.parents[#result.parents + 1] = p.name
        end
    end
    local page = (type(best.items) == "table" and best.items.page) or {}
    for _, section in ipairs(page) do
        local sec = {
            name = section.name,
            uuid = section.uuid,
            slug = type(section.seo) == "table" and section.seo.slug or nil,
            books = {},
            cursor = type(section.items) == "table" and section.items.cursor or nil,
        }
        if type(section.items) == "table" and type(section.items.page) == "table" then
            for _, item in ipairs(section.items.page) do
                sec.books[#sec.books + 1] = M.book_brief(item)
            end
        end
        result.sections[#result.sections + 1] = sec
    end
    return result
end

-- Полный список раздела /section/all/{slug}-{uuid}: flight-блок data.showcase.items
function M.parse_section(html)
    if not ybjson then return nil, "yb_json недоступен" end
    local best
    for _, raw in ipairs(M.extract_flight_data(html)) do
        local obj = ybjson.decode(raw)
        local data = type(obj) == "table" and obj.value and obj.value.data or nil
        local showcase = data and data.showcase or nil
        if showcase and type(showcase.items) == "table"
            and type(showcase.items.page) == "table" and #showcase.items.page > 0 then
            best = showcase
        end
    end
    if not best then return nil, "в SSR-странице не найден список книг" end

    local result = { name = best.name, uuid = best.uuid, books = {}, cursor = nil }
    local page = best.items.page or {}
    if best.items.cursor then result.cursor = best.items.cursor end
    for _, item in ipairs(page) do
        -- /section/all отдаёт и SimpleSectionItem-книги, и вложенные секции
        local book = M.book_brief(item)
        if book then
            result.books[#result.books + 1] = book
        elseif item.name and item.items and type(item.items.page) == "table" then
            for _, sub in ipairs(item.items.page) do
                local sub_book = M.book_brief(sub)
                if sub_book then result.books[#result.books + 1] = sub_book end
            end
            result.cursor = item.items.cursor or result.cursor
        end
    end
    return result
end

-- Категории каталога: SSR страницы /search?q=… содержит showcase.children с seo.slug
function M.parse_search_categories(html)
    if not ybjson then return nil, "yb_json недоступен" end
    local best
    for _, pushed in ipairs(M.extract_pushed_json(html)) do
        local obj = ybjson.decode(pushed.raw)
        for _, ev in ipairs((obj or {}).events or {}) do
            local data = type(ev) == "table" and ev.value and ev.value.data or nil
            local showcase = data and data.showcase or nil
            if showcase and type(showcase.children) == "table" then
                local first = showcase.children[1]
                if first and type(first.seo) == "table" and first.seo.slug then
                    best = showcase.children
                end
            end
        end
    end
    if not best then
        -- fallback: flight-блоки (страница поиска отдаёт и так)
        for _, raw in ipairs(M.extract_flight_data(html)) do
            local obj = ybjson.decode(raw)
            local data = type(obj) == "table" and obj.value and obj.value.data or nil
            local showcase = data and data.showcase or nil
            if showcase and type(showcase.children) == "table" then
                local first = showcase.children[1]
                if first and type(first.seo) == "table" and first.seo.slug then
                    best = showcase.children
                end
            end
        end
    end
    if not best then return nil, "в SSR-странице не найдены категории" end
    local categories = {}
    for _, c in ipairs(best) do
        categories[#categories + 1] = {
            name = c.name,
            uuid = c.uuid,
            slug = type(c.seo) == "table" and c.seo.slug or nil,
            filters = c.availableFilters,
        }
    end
    return { categories = categories }
end

-- ------------------------------------------------------------------
-- Карточка книги: страница /books/{slug}-{uuid} (v2.3, «Подробнее»)
-- ------------------------------------------------------------------

--[[ Страница книги SSR отдаёт тот же flight-payload, что и витрины, но
с ответами ТРЁХ операций (проверено живой страницей 2026-12-19, книга
mEhA3o5t):
  - OldBook@bff  -> data.oldBook.book  (BookPayload: annotation, authors,
    authors_objects[{uuid,name,works_count}], publishers[{name}],
    series_list[{title,uuid}], topics[{title}], language, paper_pages,
    readers_count, impressions_count, quotes_count, bookshelves_count,
    linked_audiobook_uuids, can_be_read);
  - BookScreen   -> data.textBook       (несколько блоков: главный — с
    availability и book.name; остальные — book.relations{recommendations,
    inSeries, variants}, quotes, impressions);
  - EmotionRating -> data.emotionRating (emotion_ratings[{count,…}]).
Аудио/комикс-uuid страница /books/{uuid} не отдаёт (SPA-заглушка «Страница
не найдена», HTTP 200) — парсер вернёт nil, карточка строится из данных
списка (см. YandexBooksMenu.book_card).
Запасной путь: JSON-LD <script type="application/ld+json"> с "@type":"Book"
(name/description/genre/author/publisher/inLanguage/contentRating/
numberOfPages) — сработает, если формат flight изменится. ]]

-- JSON-LD schema.org: запасной путь parse_book
function M.parse_book_jsonld(html)
    if not ybjson then return nil, "yb_json недоступен" end
    local LD_TAG = '<script type="application/ld+json">'
    local pos = 1
    while true do
        local at = html:find(LD_TAG, pos, true)
        if not at then break end
        local close = html:find("</script>", at, true)
        local obj = ybjson.decode(html:sub(at + #LD_TAG, (close or #html + 1) - 1))
        if type(obj) == "table" and obj["@type"] == "Book" then
            local authors = {}
            if type(obj.author) == "table" then
                for _, a in ipairs(obj.author) do
                    authors[#authors + 1] = type(a) == "table" and a.name or tostring(a)
                end
            end
            local publishers = {}
            if type(obj.publisher) == "table" then
                for _, p in ipairs(obj.publisher) do
                    publishers[#publishers + 1] = type(p) == "table" and p.name or tostring(p)
                end
            end
            return {
                name = obj.name,
                annotation = obj.description ~= "" and obj.description or nil,
                authors = #authors > 0 and table.concat(authors, ", ") or nil,
                publisher = #publishers > 0 and table.concat(publishers, ", ") or nil,
                topics = type(obj.genre) == "table" and obj.genre or
                    (obj.genre and { obj.genre } or {}),
                language = obj.inLanguage,
                age = obj.contentRating ~= "" and obj.contentRating or nil,
                pages = tonumber(obj.numberOfPages) or nil,
                url = obj.url,
                source = "json-ld",
            }
        end
        pos = (close or at) + 1
    end
    return nil, "на странице книги не найдено ни flight-блоков, ни JSON-LD"
end

-- Главная карточка книги. Все поля необязательны: что есть на странице,
-- то и попадает в результат (неопознанные страницы -> nil + причина).
function M.parse_book(html)
    if not ybjson then return nil, "yb_json недоступен" end
    local r = {
        topics = {},     -- названия жанров/тем
        in_series = {},  -- книги серии из той же страницы (запроса не нужно)
    }
    local found = false

    for _, raw in ipairs(M.extract_flight_data(html)) do
        local obj = ybjson.decode(raw)
        local data = type(obj) == "table" and obj.value and obj.value.data or nil
        if type(data) == "table" then
            -- 1) oldBook (BookPayload): полная «старая» карточка
            local ob = type(data.oldBook) == "table" and data.oldBook.book or nil
            if type(ob) == "table" then
                found = true
                r.name = r.name or ob.title
                r.uuid = r.uuid or ob.uuid
                r.init_uuid = r.init_uuid or ob.init_uuid
                r.kind = r.kind or ob.type
                r.annotation = r.annotation
                    or (ob.annotation ~= "" and ob.annotation or nil)
                r.editor_annotation = r.editor_annotation
                    or (ob.editor_annotation ~= "" and ob.editor_annotation or nil)
                r.authors = r.authors
                    or (ob.authors ~= "" and ob.authors or nil)
                r.language = r.language
                    or (ob.language ~= "" and ob.language or nil)
                r.pages = r.pages or tonumber(ob.paper_pages)
                r.readers = r.readers or tonumber(ob.readers_count)
                r.impressions = r.impressions or tonumber(ob.impressions_count)
                r.quotes = r.quotes or tonumber(ob.quotes_count)
                r.bookshelves = r.bookshelves or tonumber(ob.bookshelves_count)
                r.can_be_read = r.can_be_read or ob.can_be_read == true
                if #r.topics == 0 and type(ob.topics) == "table" then
                    for _, t in ipairs(ob.topics) do
                        if type(t) == "table" and t.title and t.title ~= ""
                            and not t.is_subtopic then
                            r.topics[#r.topics + 1] = t.title
                        end
                    end
                end
                -- издательство: первое не-пустое
                if not r.publisher and type(ob.publishers) == "table" then
                    for _, p in ipairs(ob.publishers) do
                        if type(p) == "table" and p.name and p.name ~= "" then
                            r.publisher = p.name
                            break
                        end
                    end
                end
                -- серия: первая из series_list
                if not r.series and type(ob.series_list) == "table" then
                    for _, s in ipairs(ob.series_list) do
                        if type(s) == "table" and s.title and s.title ~= "" then
                            r.series = s.title
                            r.series_uuid = s.uuid
                            break
                        end
                    end
                end
                -- uuid автора первой authors_objects — для «Книги автора»
                if not r.author_uuid and type(ob.authors_objects) == "table" then
                    for _, a in ipairs(ob.authors_objects) do
                        if type(a) == "table" and a.uuid and a.uuid ~= "" then
                            r.author_uuid = a.uuid
                            r.author_works = tonumber(a.works_count)
                            break
                        end
                    end
                end
                -- аудиоверсия
                if type(ob.linked_audiobook_uuids) == "table"
                    and #ob.linked_audiobook_uuids > 0 then
                    r.linked_audio = #ob.linked_audiobook_uuids
                end
            end

            -- 2) textBook: главный блок — доступность и жанры GraphQL-схемы
            local tb = type(data.textBook) == "table" and data.textBook or nil
            if type(tb) == "table" and type(tb.availability) == "table"
                and type(tb.book) == "table" and tb.book.name then
                found = true
                r.name = r.name or tb.book.name
                r.init_uuid = r.init_uuid or tb.book.initUuid
                local state = type(tb.availability.state) == "table"
                    and tb.availability.state or {}
                if state.__typename then
                    r.available = state.__typename == "Available"
                    r.available_full = state.full == true
                end
                local ar = type(tb.availability.ageRestriction) == "table"
                    and tb.availability.ageRestriction or nil
                r.age = r.age or (ar and ar.name or nil)
                r.cover_url = r.cover_url
                    or (type(tb.book.cover) == "table" and tb.book.cover.url or nil)
                if #r.topics == 0 and type(tb.book.topics) == "table" then
                    for _, t in ipairs(tb.book.topics) do
                        if type(t) == "table" and t.name and t.name ~= "" then
                            r.topics[#r.topics + 1] = t.name
                        end
                    end
                end
                -- прогресс пользователя (на устройстве cookies есть; без
                -- сессии поле просто отсутствует)
                local pr = type(tb.progress) == "table" and tb.progress or nil
                if pr then
                    r.in_library = r.in_library or pr.inLibrary == true
                    r.finished = r.finished or pr.finished == true
                    local p = tonumber(pr.progress)
                    if p and p > 0 and p < 1 then
                        r.percent = math.floor(p * 100 + 0.5)
                    end
                end
            end

            -- 3) связи textBook-блоков: книги серии (inSeries)
            if type(tb) == "table" and type(tb.book) == "table"
                and type(tb.book.relations) == "table"
                and type(tb.book.relations.inSeries) == "table"
                and #r.in_series == 0 then
                local ser = tb.book.relations.inSeries
                for _, entry in ipairs(type(ser.page) == "table" and ser.page or {}) do
                    -- элементы: { position, item = {availability, book, …} }
                    local item = type(entry) == "table" and entry.item or entry
                    local brief = M.book_brief(item)
                    if not brief and type(item) == "table"
                        and type(item.book) == "table" and item.book.name then
                        -- без __typename book_brief не распознаёт: собираем вручную
                        local authors = {}
                        if type(item.book.authors) == "table" then
                            for _, a in ipairs(item.book.authors) do
                                authors[#authors + 1] = a.name or "?"
                            end
                        end
                        brief = {
                            kind = "TextBook",
                            uuid = item.book.initUuid or item.book.uuid,
                            init_uuid = item.book.initUuid or item.book.uuid,
                            name = item.book.name,
                            authors = table.concat(authors, ", "),
                            cover_url = (type(item.book.cover) == "table"
                                and item.book.cover.url) or nil,
                        }
                    end
                    if brief then r.in_series[#r.in_series + 1] = brief end
                end
            end

            -- 4) реакции читателей (👍 и пр.): только сумма — подписи
            -- приходят по-английски, а эмодзи в шрифте читалки ненадёжен
            local er = type(data.emotionRating) == "table" and data.emotionRating or nil
            if er and type(er.emotion_ratings) == "table" then
                local total = 0
                for _, e in ipairs(er.emotion_ratings) do
                    total = total + (tonumber(e.count) or 0)
                end
                r.emotions = math.max(r.emotions or 0, total)
            end
        end
    end

    if not found then
        -- flight-формат не опознан: запасной путь JSON-LD (или честный отказ)
        return M.parse_book_jsonld(html)
    end

    -- служебные блоки (ResponseHeaders и т.п.) в карточку не попадает;
    -- объём серии из in_series (если список отдался) — для строки
    -- «Серия: … (N книг)»
    r.series_count = #r.in_series > 0 and #r.in_series or nil
    return r
end

return M
