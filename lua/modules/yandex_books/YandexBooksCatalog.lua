--[[
YandexBooksCatalog.lua — каталог, «Мои авторы» и книги автора Яндекс Книг
через SSR-страницы (фаза 2).

Почему не GraphQL: RootShowcaseNavigation / MainShowcaseChildren /
UserAuthorSubscriptions сайт выполняет ТОЛЬКО на сервере (SSR/Next.js RSC),
клиентские POST-ы этих операций в белом списке нет (проверено: сервер
отвечает "Whitelist: query not found" на точный текст из реестра SSR).
Зато сами SSR-страницы содержат готовые ответы — их и разбираем (yb_ssr).

Стратегия и источники (все проверены живыми запросами 2026-12-15):
  Категории каталога   GET /search?q=<буква>  — SSR содержит
                       showcase.children c seo.slug для всех разделов;
  Секция категории     GET /showcase/all/{slug}-{uuid}
                       — showcase.items.page: подразделы + книги + cursor;
  Полный список раздела GET /section/all/{slug}-{uuid}[?cursor=N]
                       — items{cursor, page} с книгами (аннотации);
  «Мои авторы»         GET /@{login}/authors — ApolloSSRDataTransport
                       содержит profile.subscriptions{cursor,page[Person]};
  Книги автора         GET /authors/{uuid} (редирект на slug-URL)
                       — person.relations.author.books{cursor,page}.

Ограничения (честно, см. README_YB.md):
  - «Мои авторы»: только первая страница SSR (обычно весь список);
  - книги автора: первая страница (10 позиций), cursor вернулся,
    но «ещё» SSR-страницей не отдаётся (нужен клиентский GraphQL,
    текст операции пока не захвачен).
]]
local ybssr = require("yb_ssr")

local M = {
    BASE = "https://books.yandex.ru",
    -- запрос для SSR-страницы, из которой вытягиваются категории каталога
    CATEGORY_SEED_QUERY = "а",
}
M.__index = M

function M:new(o)
    o = o or {}
    setmetatable(o, M)
    o.http = o.http_client
        or error("YandexBooksCatalog: нужен opts.http_client (YandexBooksClient)", 0)
    return o
end

local function get_html(self, path)
    local result, body = self.http:performRequest({
        url = M.BASE .. path,
        method = "GET",
        headers = { ["Accept"] = "text/html", ["App-Language"] = "ru" },
    })
    if not result.ok then
        return nil, "HTTP " .. tostring(result.status) .. " при запросе " .. path
    end
    return body
end

function M:percent_encode(text)
    return (tostring(text):gsub("[^A-Za-z0-9%-._~]", function(ch)
        if ch == " " then return "+" end
        return string.format("%%%02X", ch:byte())
    end))
end

-- ------------------------------------------------------------------
-- Категории каталога
-- ------------------------------------------------------------------

function M:categories()
    local q = self:percent_encode(M.CATEGORY_SEED_QUERY)
    local html, err = get_html(self, "/search?q=" .. q)
    if not html then return nil, err end
    return ybssr.parse_search_categories(html)
end

function M:category_url(cat)
    -- URL раздела: /showcase/all/{slug}-{uuid} (без slug сервер не отдаёт книги)
    if cat.slug then
        return string.format("/showcase/all/%s-%s", cat.slug, cat.uuid)
    end
    return "/showcase/all/" .. cat.uuid
end

-- Витрина категории: подразделы с книгами (первая «страница» каждой)
function M:showcase(slug, uuid)
    local path = slug
        and string.format("/showcase/all/%s-%s", slug, uuid)
        or "/showcase/all/" .. uuid
    local html, err = get_html(self, path)
    if not html then return nil, err end
    return ybssr.parse_showcase(html)
end

-- Полный список книг раздела; cursor — «20», «40», … с предыдущей страницы
function M:section(slug, uuid, cursor)
    local path = string.format("/section/all/%s-%s", slug, uuid)
    if cursor and cursor ~= "" then
        path = path .. "?cursor=" .. self:percent_encode(cursor)
    end
    local html, err = get_html(self, path)
    if not html then return nil, err end
    return ybssr.parse_section(html)
end

-- ------------------------------------------------------------------
-- «Мои авторы» и книги автора
-- ------------------------------------------------------------------

function M:my_authors(login)
    if not login or login == "" then
        return nil, "неизвестен login профиля (см. YandexBooksGraphQL:auth_state)"
    end
    local html, err = get_html(self, "/@" .. self:percent_encode(login) .. "/authors")
    if not html then return nil, err end
    return ybssr.parse_my_authors(html)
end

function M:author_books(uuid)
    local html, err = get_html(self, "/authors/" .. self:percent_encode(uuid))
    if not html then return nil, err end
    return ybssr.parse_author(html)
end

-- ------------------------------------------------------------------
-- Карточка книги (v2.3: экран «Подробнее о книге»)
-- ------------------------------------------------------------------

-- Страница книги по uuid: GET /books/{uuid} (сервер 302 -> /books/{slug}-{uuid},
-- транспорт следует редиректам сам). Публичная страница — работает и без
-- cookies. Для аудио/комикс-uuid сайт отдаёт SPA-заглушку «Страница не
-- найдена» (HTTP 200) — parse_book вернёт nil, вызывающий строит карточку
-- из данных списка.
function M:book(uuid)
    local html, err = get_html(self, "/books/" .. self:percent_encode(uuid))
    if not html then return nil, err end
    return ybssr.parse_book(html)
end

return M
