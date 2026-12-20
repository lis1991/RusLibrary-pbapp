/* webp_conv.c — декодирование WebP для Rus.Library (C-хост inkview).
 *
 * Зачем: прошивка webp не декодирует (LoadImageToFormat берёт только
 * jpeg/png/gif/bmp/tiff), а сервисы отдают webp регулярно — WB Книги
 * ТОЛЬКО webp (реальные обложки до 1539x2199), у Yandex avatars webp-
 * ответы обычное дело, AT-CDN иногда игнорирует format=jpeg. Чистый Lua
 * формат VP8 не потянет, внешних процессов у приложения нет — декодер
 * вендорится в бинарь хоста (статическая libwebp, только декод:
 * make webp / шаг CI, как sqlite).
 *
 * Два выхода:
 *   1) ibitmap 8-бит серого, СРАЗУ в размер ячейки карточки
 *      (WebPDecoderConfig.options.use_scaling — масштабирование на
 *      этапе декода, полный RGBA-буфер не выделяется вовсе: обложка
 *      1539x2199 обходится в ~30 КБ битмапа вместо ~13 МБ). Вид тот же,
 *      что у прошивочного LoadImageToFormat(path, kFmtGrayscale8).
 *      Прозрачность композитится на белый (фон карточек).
 *   2) PNG (RGBA, без потерь) — host.webp_to_png(data, [max_dim]):
 *      webp-картинки глав и обложки при встраивании в FB2
 *      (ATImageConv.ensureEmbeddable), PNG понимают все читалки;
 *      max_dim ограничивает длинную сторону (без аргумента — исходный
 *      размер), увеличение запрещено.
 *
 * zlib для PNG-дефлята НЕ вендорим (лишняя зависимость): compress2
 * пробуем через dlsym(RTLD_DEFAULT) — если в процессе доступен системный
 * zlib, PNG жмётся; нет — stored-блоки deflate (несжатый, но валидный
 * PNG, читается всеми декодерами). CRC32 и Adler32 считаем сами,
 * от символов zlib не зависим вовсе.
 *
 * libwebp API: Simple Decoding API + WebPDecoderConfig (стабильны с
 * 0.4.x/0.5.x; вендорим 1.5.0). Компиляция без config.h — заглушка
 * копируется шагом сборки в src/webp/config.h (все фичи-макросы
 * опциональны, дефолт — портируемый C).
 *
 * Настольная проверка без libwebp: gcc -fsyntax-only проходит через
 * __has_include — без заголовков API объявлен вручную и декод всегда
 * возвращает NULL с разовым логом (сборка требует шага make webp).
 */

/* RTLD_DEFAULT в dlfcn.h объявлен безусловно только в свежих glibc (2.34+);
 * в тулчейне PocketBook (glibc 2.9) он спрятан под __USE_GNU, поэтому
 * _GNU_SOURCE должен быть определён ДО первого системного #include —
 * как в pbdb.c/main.c. Упустили в 0015: настольная glibc декларирует
 * RTLD_DEFAULT всегда, ARM CI упал на dlsym(NewBitmapWithFormat). */
#define _GNU_SOURCE

#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>

#ifdef AT_HOST_DESKTOP
#include "inkview_stub.h" /* настольная проверка синтаксиса (gcc -fsyntax-only) */
#else
#include <inkview.h>
#endif

extern void logmarkf(const char *fmt, ...); /* crashlog.c — общий журнал */

#if defined(__has_include)
#if __has_include(<webp/decode.h>)
#include <webp/decode.h>
#define RU_HAVE_WEBP 1
#endif
#endif

#ifndef RU_HAVE_WEBP
/* Заголовков нет (make webp не запускался): объявляем API сами, чтобы
 * desktop-check проходил на чистом клоне; при сборке бинаря без шага
 * webp линковка честно упадёт на undefined reference. */
int WebPGetInfo(const uint8_t *data, size_t data_size,
                int *width, int *height);
uint8_t *WebPDecodeRGBA(const uint8_t *data, size_t data_size,
                        int *width, int *height);
void WebPFree(void *ptr);
#endif

/* ------------------------------------------------------------------ */
/* Журнал: разовые сообщения, чтобы не заспамить ruslibrary.log        */

static void log_once(const char *msg)
{
    static int done = 0;
    if (!done) { done = 1; logmarkf("%s", msg); }
}

/* ------------------------------------------------------------------ */
/* Сниффер: RIFF....WEBP — единственное место проверки формата webp    */

int webp_sniff(const char *data, size_t len)
{
    return data && len >= 12
        && memcmp(data, "RIFF", 4) == 0
        && memcmp(data + 8, "WEBP", 4) == 0;
}

/* ------------------------------------------------------------------ */
/* Декод webp -> RGBA                                                  */

/* Простой API: полный размер (для PNG-пути). */
static uint8_t *webp_decode_rgba_full(const char *data, size_t len,
                                      int *out_w, int *out_h)
{
    int w = 0, h = 0;
    uint8_t *rgba;
    if (len < 12 || len > 64u * 1024 * 1024) return NULL; /* sane guard */
    rgba = WebPDecodeRGBA((const uint8_t *)data, len, &w, &h);
    if (!rgba || w <= 0 || h <= 0 || w > 20000 || h > 20000) {
        if (rgba) WebPFree(rgba);
        return NULL;
    }
    *out_w = w;
    *out_h = h;
    return rgba;
}

/* Пропорциональное вписывание (w,h) в рамку (max_w,max_h) без увеличения.
 * Возврат через out_w/out_h; масштаб в 16.16 для лога/отладки. */
static void fit_size(int w, int h, int max_w, int max_h,
                     int *out_w, int *out_h)
{
    long s1 = ((long)max_w << 16) / w;
    long s2 = ((long)max_h << 16) / h;
    long s = s1 < s2 ? s1 : s2;
    if (s > 65536L) s = 65536L; /* не увеличиваем */
    /* округление к ближайшему: truncation теряет пиксель ячейки
     * (200x100 в 120x160 давала 119x59 вместо 120x60) */
    *out_w = (int)(((long)w * s + 32768L) >> 16);
    *out_h = (int)(((long)h * s + 32768L) >> 16);
    if (*out_w < 1) *out_w = 1;
    if (*out_h < 1) *out_h = 1;
}

/* Advanced API: декод сразу в вписанный размер (max_w*max_h > 0) или
 * в полный (рамка 0). Возвращает RGBA-буфер WebPFree() или NULL;
 * stride строки — через out_stride (у скалированного вывода он свой). */
static uint8_t *webp_decode_rgba_fit(const char *data, size_t len,
                                     int max_w, int max_h,
                                     int *out_w, int *out_h, int *out_stride)
{
    int w = 0, h = 0, tw, th;
    uint8_t *rgba;
    if (len < 12 || len > 64u * 1024 * 1024) return NULL;
    /* натуральный размер — по заголовку (дёшево, без декода) */
    if (!WebPGetInfo((const uint8_t *)data, len, &w, &h)
        || w <= 0 || h <= 0 || w > 20000 || h > 20000)
        return NULL;
    if (max_w <= 0 || max_h <= 0
        || (w <= max_w && h <= max_h)) {
        tw = w;
        th = h; /* меньше рамки — декод 1:1 */
    } else {
        fit_size(w, h, max_w, max_h, &tw, &th);
    }
#ifdef RU_HAVE_WEBP
    {
        WebPDecoderConfig cfg;
        VP8StatusCode st;
        if (!WebPInitDecoderConfig(&cfg)) return NULL; /* несовпадение версии */
        if (tw != w || th != h) {
            cfg.options.use_scaling = 1;
            cfg.options.scaled_width = tw;
            cfg.options.scaled_height = th;
        }
        cfg.output.colorspace = MODE_RGBA;
        /* 1.5.0: статус — ВОЗВРАТ, пиксели — config.output.u.RGBA */
        st = WebPDecode((const uint8_t *)data, len, &cfg);
        rgba = cfg.output.u.RGBA.rgba;
        if (st != VP8_STATUS_OK || !rgba
            || cfg.output.u.RGBA.stride < tw * 4) {
            if (rgba) WebPFree(rgba);
            return NULL;
        }
        *out_w = tw;
        *out_h = th;
        *out_stride = cfg.output.u.RGBA.stride;
        return rgba;
    }
#else
    (void)tw;
    (void)th;
    (void)out_stride;
    return NULL;
#endif
}

/* ------------------------------------------------------------------ */
/* Путь 1: RGBA -> ibitmap 8-бит серого (карточки)                     */

/* Композит на белый + яркость BT.601: (r*77 + g*151 + b*28) >> 8.
 * Прошивка всё равно приводит картинку к градациям серого панели —
 * считаем сразу, чтобы битмап был готов без повторного прохода. */
static unsigned char gray_of_rgba(const unsigned char *p)
{
    unsigned a = p[3];
    unsigned r = p[0], g = p[1], b = p[2];
    if (a < 255) {
        r = (r * a + 255u * (255u - a) + 127u) / 255u;
        g = (g * a + 255u * (255u - a) + 127u) / 255u;
        b = (b * a + 255u * (255u - a) + 127u) / 255u;
    }
    return (unsigned char)((r * 77u + g * 151u + b * 28u) >> 8);
}

/* Память под битмап: у прошивки есть NewBitmapWithFormat (SDK 6.12) —
 * она выставит и выравнивание scanline, как у родных битмапов. Нет её
 * (старая прошивка) — собираем заголовок руками: ibitmap + data,
 * scanline кратен 4 (тот же приём, что embedded_icon() в main.c). */
static ibitmap *alloc_gray_bitmap(int w, int h)
{
    static ibitmap *(*p_new_with_format)(int, int, int) = NULL;
    static int resolved = 0;
    ibitmap *bm;
    if (!resolved) {
        resolved = 1;
        p_new_with_format = (ibitmap *(*)(int, int, int))
            dlsym(RTLD_DEFAULT, "NewBitmapWithFormat");
        if (!p_new_with_format)
            log_once("webp_conv: NewBitmapWithFormat не нашёлся — битмап вручную");
    }
    if (p_new_with_format) {
        bm = p_new_with_format(w, h, 0 /* kFmtGrayscale8 */);
        /* scanline обязан вмещать строку и глубина обязана быть 8-битной:
         * иначе unexpected формат прошивки — ручной путь */
        if (bm && bm->scanline >= (unsigned short)w && bm->depth == 8)
            return bm;
        if (bm) { free(bm); bm = NULL; }
    }
    {
        size_t scanline = ((size_t)w + 3) & ~(size_t)3;
        bm = (ibitmap *)malloc(sizeof(ibitmap) + scanline * (size_t)h);
        if (!bm) return NULL;
        bm->width = (unsigned short)w;
        bm->height = (unsigned short)h;
        bm->depth = 8;
        bm->scanline = (unsigned short)scanline;
    }
    return bm;
}

/* Декод webp -> серый битмап, вписанный в рамку max_w x max_h (ячейка
 * карточки; рамка 0 — натуральный размер). NULL при любой неудаче —
 * вызывающая сторона честно рисует заглушку. */
ibitmap *webp_decode_bitmap(const char *data, size_t len,
                            int max_w, int max_h)
{
    int w = 0, h = 0, stride = 0, x, y;
    uint8_t *rgba = webp_decode_rgba_fit(data, len, max_w, max_h,
                                         &w, &h, &stride);
    ibitmap *bm;
    if (!rgba) return NULL;
    bm = alloc_gray_bitmap(w, h);
    if (!bm) { WebPFree(rgba); return NULL; }
    memset(bm->data, 255, (size_t)bm->scanline * (size_t)h); /* фон белый */
    for (y = 0; y < h; y++) {
        const uint8_t *src = rgba + (size_t)y * (size_t)stride;
        unsigned char *dst = bm->data + (size_t)y * bm->scanline;
        for (x = 0; x < w; x++) dst[x] = gray_of_rgba(src + (size_t)x * 4);
    }
    WebPFree(rgba);
    return bm;
}

/* ------------------------------------------------------------------ */
/* Путь 2: RGBA -> PNG (RGBA 8 бит, без потерь)                        */

/* CRC32 (полином zlib), инкрементальный: начать с 0xFFFFFFFF,
 * закончить ^0xFFFFFFFF. Таблица строится при первом вызове. */
static unsigned crc32_update(unsigned crc, const unsigned char *buf, size_t n)
{
    static unsigned table[256];
    static int ready = 0;
    size_t i;
    if (!ready) {
        unsigned idx, c;
        int k;
        ready = 1;
        for (idx = 0; idx < 256; idx++) {
            c = idx;
            for (k = 0; k < 8; k++)
                c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
            table[idx] = c;
        }
    }
    for (i = 0; i < n; i++)
        crc = table[(crc ^ buf[i]) & 0xFFu] ^ (crc >> 8);
    return crc;
}

/* Adler32 по RFC 1950 (для хвоста zlib-потока stored-пути). */
static unsigned adler32_png(const unsigned char *buf, size_t n)
{
    unsigned a = 1, b = 0;
    size_t i = 0;
    while (i < n) {
        size_t chunk = n - i;
        if (chunk > 5552) chunk = 5552; /* порог переполнения b */
        for (; chunk; chunk--, i++) { a += buf[i]; b += a; }
        a %= 65521u;
        b %= 65521u;
    }
    return (b << 16) | a;
}

static void put32(unsigned char *p, unsigned v)
{
    p[0] = (unsigned char)(v >> 24);
    p[1] = (unsigned char)(v >> 16);
    p[2] = (unsigned char)(v >> 8);
    p[3] = (unsigned char)v;
}

/* PNG-чанк: len + type + data + CRC32(type+data). */
static void png_chunk(unsigned char *png, size_t *pos, const char *type,
                      const unsigned char *data, size_t n)
{
    unsigned crc;
    put32(png + *pos, (unsigned)n); *pos += 4;
    memcpy(png + *pos, type, 4); *pos += 4;
    if (n) {
        memcpy(png + *pos, data, n);
        *pos += n;
    }
    crc = crc32_update(0xFFFFFFFFu, (const unsigned char *)type, 4);
    if (n) crc = crc32_update(crc, data, n);
    put32(png + *pos, crc ^ 0xFFFFFFFFu); *pos += 4;
}

/* zlib-поток из сырых данных PNG: compress2, если zlib доступен,
 * иначе stored-блоки deflate (BFINAL/BTYPE=00 + LEN/NLEN <=65535)
 * + adler32 исходных данных. */
static unsigned char *zlib_stream(const unsigned char *raw, size_t raw_len,
                                  size_t *out_zlen)
{
    static int (*p_compress2)(unsigned char *, unsigned long *,
                              const unsigned char *, unsigned long, int) = NULL;
    static unsigned long (*p_compress_bound)(unsigned long) = NULL;
    static int resolved = 0;
    size_t stored_len = 2 + raw_len + (raw_len / 65535 + 1) * 5 + 4;
    size_t cap = stored_len;
    unsigned char *zs;
    if (!resolved) {
        resolved = 1;
        p_compress2 = (int (*)(unsigned char *, unsigned long *,
                               const unsigned char *, unsigned long, int))
            dlsym(RTLD_DEFAULT, "compress2");
        p_compress_bound = (unsigned long (*)(unsigned long))
            dlsym(RTLD_DEFAULT, "compressBound");
        if (!p_compress2)
            log_once("webp_conv: zlib не найден — PNG stored-блоками");
    }
    if (p_compress2 && p_compress_bound) {
        unsigned long bound = p_compress_bound((unsigned long)raw_len);
        if ((size_t)bound > cap) cap = (size_t)bound;
    }
    zs = (unsigned char *)malloc(cap);
    if (!zs) return NULL;
    if (p_compress2) {
        unsigned long dlen = (unsigned long)cap;
        if (p_compress2(zs, &dlen, raw, (unsigned long)raw_len, 6) == 0
            && dlen > 0 && (size_t)dlen <= cap) {
            *out_zlen = (size_t)dlen;
            return zs;
        }
        log_once("webp_conv: compress2 не справился — stored-блоки");
    }
    {
        size_t pos = 0, src = 0;
        zs[pos++] = 0x78; zs[pos++] = 0x01; /* CMF/FLG: 32K окно, fastest */
        do {
            size_t chunk = raw_len - src;
            int last;
            if (chunk > 65535) chunk = 65535;
            last = (src + chunk == raw_len);
            zs[pos++] = (unsigned char)(last ? 1 : 0);
            zs[pos++] = (unsigned char)(chunk & 0xFF);
            zs[pos++] = (unsigned char)(chunk >> 8);
            zs[pos++] = (unsigned char)(~chunk & 0xFF);
            zs[pos++] = (unsigned char)((~chunk >> 8) & 0xFF);
            memcpy(zs + pos, raw + src, chunk);
            pos += chunk;
            src += chunk;
        } while (src < raw_len);
        put32(zs + pos, adler32_png(raw, raw_len));
        pos += 4;
        *out_zlen = pos;
        return zs;
    }
}

/* Декод webp -> PNG (RGBA). max_dim > 0 ограничивает длинную сторону
 * (без увеличения); 0 — исходный размер. NULL при любой неудаче. */
unsigned char *webp_decode_png(const char *data, size_t len,
                               int max_dim, size_t *out_len)
{
    int w = 0, h = 0, y, stride;
    size_t row, raw_len, zs_len = 0, pos = 0;
    uint8_t *rgba;
    unsigned char *raw, *zs, *png;
    if (max_dim > 0)
        rgba = webp_decode_rgba_fit(data, len, max_dim, max_dim, &w, &h,
                                    &stride);
    else {
        rgba = webp_decode_rgba_full(data, len, &w, &h);
        stride = w * 4; /* Simple API: плотная упаковка RGBA */
    }
    if (!rgba) return NULL;
    row = (size_t)w * 4;
    raw_len = (row + 1) * (size_t)h;
    raw = (unsigned char *)malloc(raw_len);
    if (!raw) { WebPFree(rgba); return NULL; }
    /* сырые данные PNG: каждая строка начинается с байта фильтра 0 */
    for (y = 0; y < h; y++) {
        raw[y * (row + 1)] = 0;
        memcpy(raw + y * (row + 1) + 1, rgba + (size_t)y * (size_t)stride, row);
    }
    WebPFree(rgba);
    zs = zlib_stream(raw, raw_len, &zs_len);
    free(raw);
    if (!zs) return NULL;
    png = (unsigned char *)malloc(8 + (12 + 13) + (12 + zs_len) + 12);
    if (!png) { free(zs); return NULL; }
    memcpy(png, "\211PNG\r\n\032\n", 8);
    pos = 8;
    {
        unsigned char ihdr[13];
        put32(ihdr, (unsigned)w);
        put32(ihdr + 4, (unsigned)h);
        ihdr[8] = 8;  /* глубина */
        ihdr[9] = 6;  /* цветотип RGBA */
        ihdr[10] = 0; /* deflate */
        ihdr[11] = 0; /* фильтр: 0 (None) на каждой строке */
        ihdr[12] = 0; /* без interlace */
        png_chunk(png, &pos, "IHDR", ihdr, 13);
    }
    png_chunk(png, &pos, "IDAT", zs, zs_len);
    png_chunk(png, &pos, "IEND", (const unsigned char *)"", 0);
    free(zs);
    *out_len = pos;
    return png;
}
