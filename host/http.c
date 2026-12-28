/*
 * http.c — host.http_request() для хоста Rus.Library.
 *
 * Контракт повторяет то, что AuthorTodayClient.lua ждёт от ssl.https
 * (LuaSec), а Lua-шим ssl.https (lua/shim/preload.lua) передаёт дальше:
 *
 *   status, headers, body = host.http_request(url, method, headers, body, timeout)
 *     url     : строка
 *     method  : "GET"/"POST"/...
 *     headers : { "Name: value", ... } — массив готовых строк заголовков
 *     body    : строка или nil
 *     timeout : суммарный таймаут, сек (nil -> 120)
 *   Возвращает: status (число), headers (таблица, ключи в нижнем регистре,
 *   повторы склеены ", " — так же, как LuaSec), body (строка, сырые байты).
 *   При транспортной ошибке: nil, сообщение об ошибке.
 *
 * Редиректы НЕ идут автоматически: AuthorTodayClient сам обрабатывает
 * 301/302 (ему нужен заголовок location и его cookie-логика).
 *
 * TLS: CA-бандл вендорится в корне репо (ca-cert.pem — выкладка Mozilla
 * с curl.se/ca/cacert.pem; на живых handshake к author.today и литрес
 * проверен) и пакуется рядом с приложением
 * (applications/ruslibrary/ca-cert.pem). Если файл есть —
 * CURLOPT_CAINFO на него; если нет — VERIFYPEER/VERIFYHOST отключаются
 * (MVP-режим без проверки цепочки).
 *
 * curl линкуется статически; собранный под PocketBook curl берётся из
 * вендоринга форка pocketbook-coolreader (curl 8.23.0,
 * tools/docker/inputs.json в репозитории форка).
 */
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <time.h>
#include <sys/stat.h>
#include <curl/curl.h>
#include <netdb.h>       /* getaddrinfo — DNS-фолбэк (см. DNS_FALLBACKS) */
#include <netinet/in.h>
#include <arpa/inet.h>
#include <lua.h>
#include <lauxlib.h>

#ifndef AT_APP_DIR
#define AT_APP_DIR "/mnt/ext1/applications/ruslibrary"
#endif
#define AT_CAINFO AT_APP_DIR "/ca-cert.pem"
#define DEFAULT_TIMEOUT 120

/* Общий журнал приложения (crashlog.c): <папка данных>/ruslibrary.log.
 * Транспортные ошибки curl дублируем в него СРАЗУ — раньше сообщение
 * curl возвращалось в Lua, но performRequest плагина его терял, и на
 * устройстве причина была невидима (лог 2026-12-06 19:19: третий запрос
 * подряд падал мгновенно с общим «Сеть недоступна или сервер не отвечает»). */
extern const char *crashlog_path(void);

static void http_journal(const char *url, CURLcode rc, const char *detail)
{
    FILE *f = fopen(crashlog_path(), "a");
    char stamp[32];
    time_t now = time(NULL);
    if (!f) return;
    strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", localtime(&now));
    fprintf(f, "%s HTTP curl error: %s rc=%d (%s)\n", stamp,
            url ? url : "?", (int)rc, detail ? detail : "");
    fclose(f);
}

/* Keep-alive Wi-Fi (DRY: одна точка вызова). Прошивка PocketBook рвёт
 * соединение по таймауту неактивности задачи; KOReader (device.lua,
 * keepWifiAlive) пингует NetMgrPing() каждые 30 с — той же частоты и
 * придерживаемся. РАНЬШЕ пинговали перед КАЖДЫМ запросом: при быстрой
 * серии запросов (у нас пауза между ними ~1 с) третий NetMgrPing подряд
 * совпадал с третьим запросом, который на устройстве детерминированно
 * падал мгновенно (лог 2026-12-06 19:19) — быстрый долбёж пингами
 * подозрителен, поэтому троттлим до одного пинга в 25 с.
 * QueryNetwork() возвращает битовую маску: подключённость —
 * NET_CONNECTED = 0x0F00 (как NetworkMgr:isWifiOn в KOReader);
 * при выключенном Wi-Fi пинговать нечего — молча пропускаем.
 * Обе функции есть в inkview с FW 5.8 (наша U632.6.11 — ок). */
extern int QueryNetwork(void);
extern int NetMgrPing(void);
static void wifi_keepalive(void)
{
    static time_t last_ping = 0;
    time_t now = time(NULL);
    if ((QueryNetwork() & 0x0F00) == 0) return;
    if (last_ping != 0 && now - last_ping < 25) return;
    NetMgrPing();
    last_ping = now;
}

typedef struct {
    char *data;
    size_t size;
} membuf_t;

typedef struct {
    lua_State *L;
    int hdr_idx; /* стековый индекс таблицы заголовков */
    int status_seen;
} hdr_ctx_t;

static void *membuf_append(membuf_t *b, const void *src, size_t n)
{
    char *p = (char *)realloc(b->data, b->size + n + 1);
    if (!p) return NULL;
    b->data = p;
    memcpy(b->data + b->size, src, n);
    b->size += n;
    b->data[b->size] = 0;
    return b->data;
}

static size_t write_body_cb(void *src, size_t sz, size_t nm, void *ud)
{
    membuf_t *b = (membuf_t *)ud;
    size_t n = sz * nm;
    if (!membuf_append(b, src, n)) return 0; /* 0 = сигнал curl об ошибке памяти */
    return n;
}

static void rstrip(char *s)
{
    size_t len = strlen(s);
    while (len > 0 && (s[len - 1] == '\r' || s[len - 1] == '\n' ||
                       s[len - 1] == ' '  || s[len - 1] == '\t')) {
        s[--len] = 0;
    }
}

/* Заголовки ответа: имя -> значение (нижний регистр), повторы через ", "
 * — именно так их склеивает LuaSec (см. комментарий к parseSetCookie в
 * AuthorTodayClient.lua: «LuaSec склеивает несколько заголовков через ", "»). */
static size_t header_cb(void *src, size_t sz, size_t nm, void *ud)
{
    hdr_ctx_t *ctx = (hdr_ctx_t *)ud;
    size_t n = sz * nm;
    const char *line = (const char *)src;
    const char *colon;
    const char *vp;
    char name[128];
    char value[16384];
    size_t name_len, i, cp;

    /* конец секции заголовков / пустая строка */
    if (n < 2 || (line[0] == '\r' && line[1] == '\n') || line[0] == '\n') return n;
    if (!ctx->status_seen && strncmp(line, "HTTP/", 5) == 0) {
        ctx->status_seen = 1;
        return n;
    }
    colon = (const char *)memchr(line, ':', n);
    if (!colon || colon == line) return n;

    name_len = (size_t)(colon - line);
    if (name_len >= sizeof(name)) return n; /* слишком длинное имя — пропускаем */
    for (i = 0; i < name_len; i++) name[i] = (char)tolower((unsigned char)line[i]);
    name[name_len] = 0;

    /* Значение: пропускаем пробелы/табы после двоеточия — контракт LuaSec
     * (паттерн "([^:]+):%s*(.*)"). Раньше location из 301 приходил как
     * " /u/..." с ведущим пробелом: плагин не распознавал относительный
     * путь (проверка sub(1,1)=="/"), домен не приставлялся, и curl звали
     * с URL без хоста — rc=3 «URL rejected» (лог 2026-12-06 19:35:
     * библиотека не грузилась после успешного входа по кукам). */
    vp = colon + 1;
    while (vp < line + n && (*vp == ' ' || *vp == '\t')) vp++;

    cp = (size_t)(line + n - vp);
    if (cp >= sizeof(value)) cp = sizeof(value) - 1;
    memcpy(value, vp, cp);
    value[cp] = 0;
    rstrip(value);

    lua_getfield(ctx->L, ctx->hdr_idx, name);
    if (lua_isnil(ctx->L, -1)) {
        lua_pop(ctx->L, 1);
        lua_pushstring(ctx->L, value);
    } else {
        const char *prev = lua_tostring(ctx->L, -1);
        size_t prev_len = prev ? strlen(prev) : 0;
        char *joined = (char *)malloc(prev_len + strlen(value) + 3);
        if (joined) {
            memcpy(joined, prev, prev_len);
            joined[prev_len] = 0;
            strcat(joined, ", ");
            strcat(joined, value);
            lua_pop(ctx->L, 1);
            lua_pushstring(ctx->L, joined);
            free(joined);
        } else {
            lua_pop(ctx->L, 1);
            lua_pushstring(ctx->L, value);
        }
    }
    lua_setfield(ctx->L, ctx->hdr_idx, name);
    return n;
}

/* Отдаёт Lua таблицу заголовков и тело, чистит ресурсы. */
static int finish_ok(lua_State *L, CURL *curl, struct curl_slist *req_hdrs,
                     membuf_t *body, hdr_ctx_t *hctx, long status)
{
    lua_pushinteger(L, (lua_Integer)status);
    lua_pushvalue(L, hctx->hdr_idx);
    lua_remove(L, hctx->hdr_idx);
    lua_pushlstring(L, body->data ? body->data : "", body->size);

    curl_easy_cleanup(curl);
    if (req_hdrs) curl_slist_free_all(req_hdrs);
    free(body->data);
    return 3;
}

static int finish_err(lua_State *L, CURL *curl, struct curl_slist *req_hdrs,
                      membuf_t *body, const char *msg)
{
    if (curl) curl_easy_cleanup(curl);
    if (req_hdrs) curl_slist_free_all(req_hdrs);
    free(body->data);
    lua_pushnil(L);
    lua_pushstring(L, msg ? msg : "curl error");
    return 2;
}

static int curl_global_ready = 0;
static void ensure_curl_global(void)
{
    if (!curl_global_ready) {
        curl_global_init(CURL_GLOBAL_DEFAULT);
        curl_global_ready = 1;
    }
}

/* ------------------------------------------------------------------
 * DNS-фолбэк: DNS-сервер устройства может «терять» отдельный хост CDN
 * при живых соседях того же сервера. Журнал 2026-12-19/20 (сессии
 * 22:28, 23:21, 00:04): 177 запросов подряд «Could not resolve host:
 * cm.author.today» (rc=6), при этом author.today, api.author.today и
 * api.bookmate.ru на том же Wi-Fi разрешаются; cm.author.today и
 * author.today — ОДИН сервер (95.129.233.200). После фактического
 * rc=6 для хоста из карты ниже пробуем разрешить соседа и подставляем
 * его IP через CURLOPT_RESOLVE: имя хоста в URL, SNI и проверка
 * сертификата остаются настоящими — меняется только транспорт.
 * Обычные запросы фолбэк не касается: он включается только после
 * реального отказа DNS.
 * ------------------------------------------------------------------ */
typedef struct { const char *host; const char *via; } dns_fallback_t;
static const dns_fallback_t DNS_FALLBACKS[] = {
    { "cm.author.today", "author.today" },
};

/* url начинается со схемы и host (граница — ':', '/', '?' или конец)?
 * Да — вернуть указатель на символ ПОСЛЕ хоста, иначе NULL. */
static const char *url_host_tail(const char *url, const char *host)
{
    const char *p = strstr(url, "://");
    size_t n = strlen(host);
    if (!p) return NULL;
    p += 3;
    if (strncmp(p, host, n) != 0) return NULL;
    p += n;
    if (*p != '\0' && *p != ':' && *p != '/' && *p != '?') return NULL;
    return p;
}

/* Первый IPv4 соседа из карты. 1 — успех, ip заполнен. */
static int resolve_via_ip(const char *via, char *ip, size_t ip_len)
{
    struct addrinfo hints, *res = NULL;
    struct sockaddr_in *sin;
    int ok = 0;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET; /* прошивка ходит по IPv4 */
    if (getaddrinfo(via, NULL, &hints, &res) == 0 && res) {
        sin = (struct sockaddr_in *)(void *)res->ai_addr;
        ok = inet_ntop(AF_INET, &sin->sin_addr, ip, (socklen_t)ip_len) != NULL;
        freeaddrinfo(res);
    }
    return ok;
}

/* CURLOPT_RESOLVE-запись «host:port:ip» для url из карты; note — строка
 * для журнала. NULL, если url не из карты или сосед не разрешается. */
static struct curl_slist *dns_fallback_slist(const char *url,
                                             char *note, size_t note_len)
{
    size_t i;
    for (i = 0; i < sizeof(DNS_FALLBACKS) / sizeof(DNS_FALLBACKS[0]); i++) {
        const char *tail = url_host_tail(url, DNS_FALLBACKS[i].host);
        char ip[64], portbuf[16], entry[160];
        const char *port;
        if (!tail) continue;
        if (*tail == ':') { /* порт в URL, до '/' */
            size_t k = 0;
            const char *q = tail + 1;
            while (isdigit((unsigned char)*q) && k + 1 < sizeof(portbuf))
                portbuf[k++] = *q++;
            portbuf[k] = '\0';
            port = portbuf;
        } else {
            port = strncmp(url, "https", 5) == 0 ? "443" : "80";
        }
        if (!resolve_via_ip(DNS_FALLBACKS[i].via, ip, sizeof(ip))) continue;
        snprintf(entry, sizeof(entry), "%s:%s:%s",
                 DNS_FALLBACKS[i].host, port, ip);
        snprintf(note, note_len, "DNS fallback: %s via %s (%s)",
                 DNS_FALLBACKS[i].host, DNS_FALLBACKS[i].via, entry);
        return curl_slist_append(NULL, entry);
    }
    return NULL;
}

int l_http_request(lua_State *L)
{
    const char *url = luaL_checkstring(L, 1);
    const char *method = luaL_optstring(L, 2, "GET");
    size_t body_len = 0;
    const char *body = lua_isnoneornil(L, 4) ? NULL : luaL_checklstring(L, 4, &body_len);
    long timeout = (long)luaL_optnumber(L, 5, DEFAULT_TIMEOUT);
    /* quiet: адрес сервера в журнал не пишется (WebDAV-сервер пользователя
     * приватен — требование владельца 2026-12-28); ставит shim по
     * hide_url запроса. Подробности ошибки при quiet опускаются:
     * текст curl содержит имя хоста. */
    int quiet = lua_toboolean(L, 6);

    CURL *curl = NULL;
    struct curl_slist *req_hdrs = NULL;
    membuf_t body_buf = { NULL, 0 };
    hdr_ctx_t hctx;
    char errbuf[CURL_ERROR_SIZE] = {0};
    long status = 0;
    struct stat ca_st;
    CURLcode rc;
    int i, n_hdrs;

    luaL_checktype(L, 3, LUA_TTABLE);

    ensure_curl_global();
    wifi_keepalive(); /* не дать прошивке порвать Wi-Fi до/во время запроса */

    curl = curl_easy_init();
    if (!curl) return finish_err(L, NULL, NULL, &body_buf, "curl_easy_init failed");

    curl_easy_setopt(curl, CURLOPT_URL, url);
    curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method);
    curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 1L);
    curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 0L); /* редиректы руками в Lua */
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 20L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT, timeout > 0 ? timeout : DEFAULT_TIMEOUT);
    curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, errbuf);
    /* Не подхватывать env-прокси прошивки (http_proxy/https_proxy/all_proxy):
     * libcurl читает их по умолчанию, а на PocketBook локальный прокси
     * прошивки может умирать между запросами — тогда запросы падают
     * мгновенно и детерминированно. LuaSec (плагин KOReader) env-прокси
     * тоже не использует — отключаем для одинакового поведения. */
    curl_easy_setopt(curl, CURLOPT_PROXY, "");
    /* gzip/deflate: curl сам распакует, Lua видит уже распакованное тело */
    curl_easy_setopt(curl, CURLOPT_ACCEPT_ENCODING, "gzip, deflate");

    /* TLS: CA-бандл рядом с приложением, если он есть */
    if (stat(AT_CAINFO, &ca_st) == 0 && S_ISREG(ca_st.st_mode)) {
        curl_easy_setopt(curl, CURLOPT_CAINFO, AT_CAINFO);
    } else {
        /* MVP: без бандла проверка цепочки отключена; см. README */
        curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, 0L);
        curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, 0L);
    }

    /* Заголовки запроса: массив строк "Name: value" */
    /* curl сам ставит Content-Length по POSTFIELDS — дубликат из Lua
     * (его ставит AuthorTodayClient) отфильтровываем */
    n_hdrs = (int)lua_objlen(L, 3);
    for (i = 1; i <= n_hdrs; i++) {
        const char *h;
        lua_rawgeti(L, 3, i);
        h = lua_tostring(L, -1);
        if (h && h[0] && strncasecmp(h, "Content-Length:", 15) != 0)
            req_hdrs = curl_slist_append(req_hdrs, h);
        lua_pop(L, 1);
    }
    if (req_hdrs) curl_easy_setopt(curl, CURLOPT_HTTPHEADER, req_hdrs);

    if (body && body_len > 0) {
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, (long)body_len);
    }

    /* сбор ответа */
    lua_newtable(L);
    hctx.L = L;
    hctx.hdr_idx = lua_gettop(L);
    hctx.status_seen = 0;

    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, write_body_cb);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &body_buf);
    curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, header_cb);
    curl_easy_setopt(curl, CURLOPT_HEADERDATA, &hctx);

    rc = curl_easy_perform(curl);
    if (rc == CURLE_COULDNT_RESOLVE_HOST) {
        /* DNS-фолбэк (см. DNS_FALLBACKS): разрешаем соседа и повторяем
         * с CURLOPT_RESOLVE; обе попытки видны в журнале. */
        char fb_note[192] = {0};
        struct curl_slist *resolve = dns_fallback_slist(url, fb_note, sizeof(fb_note));
        if (resolve) {
            http_journal(quiet ? "(адрес скрыт)" : url, rc,
                         quiet ? "" : fb_note);
            curl_easy_setopt(curl, CURLOPT_RESOLVE, resolve);
            rc = curl_easy_perform(curl);
            curl_slist_free_all(resolve);
        }
    }
    if (rc != CURLE_OK) {
        char msg[512];
        snprintf(msg, sizeof(msg), "curl: %s%s", errbuf[0] ? errbuf : curl_easy_strerror(rc),
                 rc == CURLE_OPERATION_TIMEDOUT ? " (timeout)" : "");
        http_journal(quiet ? "(адрес скрыт)" : url, rc,
                     quiet ? "" : (errbuf[0] ? errbuf : curl_easy_strerror(rc)));
        return finish_err(L, curl, req_hdrs, &body_buf, msg);
    }
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);

    return finish_ok(L, curl, req_hdrs, &body_buf, &hctx, status);
}
