/*
 * main.c — автономное приложение "Rus.Library" для PocketBook.
 *
 * Архитектура (уровень 2 из сравнения): нативный inkview-хост со встроенной
 * LuaJIT VM. Вся логика синхронизации — Lua-модули плагина author_today.koplugin
 * без изменений (lua/ATUtils.lua, lua/AuthorTodayClient.lua, ...). Хост только:
 *   1) создаёт LuaJIT state и выставляет package.path на каталог lua/ рядом с собой;
 *   2) регистрирует C-модуль "host" (экран/сеть/файлы/HTTP — см. http.c);
 *   3) гоняет события inkview в Lua-колбэк app.on_event(type, par1, par2).
 *
 * Все сигнатуры inkview сверены с SDK-заголовком
 * pocketbook/SDK_6.3.0 (ветка 6.5), SDK-B288/.../include/inkview.h:
 *   typedef int (*iv_handler)(int type, int par1, int par2);
 *   void InkViewMain(iv_handler h);  void CloseApp();
 *   int ScreenWidth(); int ScreenHeight(); void ClearScreen();
 *   void FillArea(int x, int y, int w, int h, int color);
 *   void InvertArea(int x, int y, int w, int h);
 *   ifont *OpenFont(const char *name, int size, int aa); void CloseFont(ifont *f);
 *   void SetFont(const ifont *font, int color);
 *   char *DrawTextRect(int x, int y, int w, int h, const char *s, int flags);
 *   int TextRectHeight(int width, const char *s, int flags);
 *   void FullUpdate(); void PartialUpdate(int x, int y, int w, int h);
 *   void ShowHourglass(); void HideHourglass();
 *   int NetConnect(const char *name); int NetDisconnect(); int QueryNetwork();
 *
 * Сборка: см. Makefile (кросс-компиляция GCC из PocketBook SDK).
 */
#define _GNU_SOURCE /* RTLD_DEFAULT для dlsym(iv_sleep) */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <errno.h>
#include <dlfcn.h>
#include <libgen.h>
#include <resolv.h> /* res_init(): перечитать /etc/resolv.conf после коннекта */

#ifdef AT_HOST_DESKTOP
#include "inkview_stub.h" /* только для gcc -fsyntax-only на ПК, на устройстве не используется */
#else
#include <inkview.h>
#endif

#include <dirent.h>

/* Встроенная иконка задачи (favicon author.today, 4-bit ibitmap).
 * Иконка больше не зависит от наличия icon.bmp рядом с бинарем:
 * на устройстве (PB632, 2026-12-06) LoadBitmap(icon.bmp) вернул NULL. */
#include "icon_bitmap.h"

#include <lua.h>
#include <lualib.h>
#include <lauxlib.h>

/* HTTP-биндинг из http.c (curl) */
int l_http_request(lua_State *L);

/* SQLite-биндинг из pbdb.c (системная база PocketBook — прогресс чтения) */
int l_db_open(lua_State *L);
int l_db_query(lua_State *L);
int l_db_exec(lua_State *L);
int l_db_close(lua_State *L);
int l_db_current_profile(lua_State *L);
void pbdb_init(lua_State *L);

/* WebP (webp_conv.c): прошивка webp не декодирует — вендоренная libwebp
 * (только декод; см. make webp). Два выхода: серый битмап в размер ячейки
 * (draw_image_data) и PNG для встраивания в FB2 (host.webp_to_png). */
int webp_sniff(const char *data, size_t len);
ibitmap *webp_decode_bitmap(const char *data, size_t len,
                            int max_w, int max_h);
unsigned char *webp_decode_png(const char *data, size_t len,
                               int max_dim, size_t *out_len);

/* Общий журнал приложения (crashlog.c): <папка данных>/ruslibrary.log — в нём
 * и вехи старта/CRASH/подробный debug, и строки host.log (c_log ниже). */
void crashlog_install(void);
const char *crashlog_path(void);
void logmark(const char *msg);
void logmarkf(const char *fmt, ...);

/* Каталог данных по умолчанию (первый ext-раздел у PocketBook).
 * Можно переопределить env-переменной AT_DATA_DIR или -DAT_DEFAULT_DATA_DIR=... */
#ifndef AT_DEFAULT_DATA_DIR
#define AT_DEFAULT_DATA_DIR "/mnt/ext1/ruslibrary"
#endif
/* Каталог приложения (файл icon.bmp ищется здесь); задаёт -DAT_APP_DIR=... */
#ifndef AT_APP_DIR
#define AT_APP_DIR "/mnt/ext1/applications/ruslibrary"
#endif

static lua_State *G_L = NULL;
static ifont *G_font = NULL;
static char G_exec_dir[1024] = {0};
/* Текст ошибки загрузки Lua (если require('app') упал) — показываем на
 * экране при EVT_SHOW, чтобы «Crash» не был единственной информацией. */
static char G_bootstrap_errbuf[512] = {0};
static const char *G_bootstrap_error = NULL;
/* Текст ошибки ПОСЛЕДНЕГО on_event под pcall. Ошибка отрисовки невидима
 * ни на экране (draw умирает до host.update — e-ink не обновляется,
 * «ничего не появляется»), ни в журнале (раньше host.log писал в отдельный
 * at_sync.log, теперь файл один). Дублируем в ruslibrary.log и ПОКАЗЫВАЕМ на экране
 * при следующей попытке отрисовки (лог 2026-12-06, сеанс 1647). */
static char G_lua_errbuf[512] = {0};
static const char *G_lua_error = NULL;

/* Ре-entrancy-защита. Долгие Lua-операции (загрузка большой библиотеки —
 * 30+ HTTP-запросов с паузой ≥1 с, до пары минут) выполняются ВНУТРИ
 * одного события inkview: стек Lua занят, цикл событий стоит. Прошивка
 * считает такую задачу зависшей (taskmgr_visualizer рисует «hang») и в
 * итоге убивает процесс БЕЗ EVT_EXIT — лог 2026-12-06 19:49: приложение
 * умерло молча посреди загрузки библиотеки. Поэтому host.sleep во время
 * таких операций перекачивает события через iv_sleep (см. pump_sleep),
 * а перекачанные события НЕЛЬЗЯ доставлять в Lua повторно — глотаем их
 * здесь (EXIT запоминаем и отрабатываем сразу после возврата). */
static int G_lua_busy = 0;     /* Lua сейчас выполняет событие */
static int G_exit_pending = 0; /* EVT_EXIT пришёл, пока Lua был занят */

static int handler(int type, int par1, int par2);

/* ------------------------------------------------------------------ */
/* Утилиты                                                            */
/* ------------------------------------------------------------------ */

static void c_log(const char *fmt, ...)
{
    FILE *f;
    va_list ap;
    time_t now = time(NULL);
    char stamp[32];

    /* ОДИН общий журнал: тот же файл, что вехи старта/CRASH (crashlog.c).
     * Раньше host.log писал в отдельный at_sync.log — искали проблему
     * в двух файлах в разных папках, теперь журнал один: ruslibrary.log. */
    f = fopen(crashlog_path(), "a");
    if (!f) return;
    strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", localtime(&now));
    fprintf(f, "%s ", stamp);
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fprintf(f, "\n");
    fclose(f);
}

static void mkdirs(const char *path)
{
    char buf[1200];
    char *p;
    snprintf(buf, sizeof(buf), "%s", path);
    for (p = buf + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            mkdir(buf, 0755);
            *p = '/';
        }
    }
    mkdir(buf, 0755);
}

/* Одноразовый дамп каталогов шрифтов в общий журнал: если ни одно имя не
 * открылось, из следующего лога будет видно, какие шрифты есть вообще. */
static void scan_and_log_fonts(void)
{
    static int done = 0;
    const char *dirs[] = { "/ebrmain/fonts", "/usr/share/fonts" };
    int di;

    if (done) return;
    done = 1;
    for (di = 0; di < 2; di++) {
        DIR *d = opendir(dirs[di]);
        struct dirent *e;
        int n = 0;
        if (!d) { logmarkf("FONTS: opendir(%s) failed", dirs[di]); continue; }
        logmarkf("FONTS: %s:", dirs[di]);
        while ((e = readdir(d)) != NULL && n < 30) {
            if (e->d_name[0] == '.') continue;
            logmarkf("FONTS:   %s", e->d_name);
            n++;
        }
        closedir(d);
    }
}

/* Каталог приложения: dirname(/proc/self/exe) + имя бинаря без ".app".
 * Раскладка PocketBook/KOReader: applications/ruslibrary.app (бинарь) и
 * applications/ruslibrary/ (рядом каталог с Lua-кодом). Раньше брали только
 * dirname (/mnt/ext1/applications) — package.path смотрел на уровень ВЫШЕ
 * каталога с Lua, и require('app') на устройстве не находил модули
 * ("Crash" при запуске, см. журнал ruslibrary.log). */
static void exec_dir_of(char *out, size_t n)
{
    char exe[1024];
    char dir[1024];
    char name[512];
    char *base, *slash;
    size_t bl;
    ssize_t len;
    struct stat st;

    len = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
    if (len <= 0) { snprintf(out, n, "."); return; }
    exe[len] = 0;

    /* имя бинаря без суффикса ".app": ruslibrary.app -> ruslibrary */
    snprintf(name, sizeof(name), "%s", exe);
    slash = strrchr(name, '/');
    base = slash ? slash + 1 : name;
    bl = strlen(base);
    if (bl > 4 && strcmp(base + bl - 4, ".app") == 0) base[bl - 4] = 0;

    snprintf(dir, sizeof(dir), "%s", exe);
    snprintf(out, n, "%s/%s", dirname(dir), base);

    /* Универсальный пакет (v14): бинарь — payload ruslibrary-softfp /
     * ruslibrary-hardfloat ВНУТРИ applications/ruslibrary/, рядом lua/.
     * Тогда <dirname>/<base> указывает на …/ruslibrary/ruslibrary-softfp —
     * путь, которого нет (это имя самого файла). Берём первый СУЩЕСТВУЮЩИЙ
     * каталог из двух кандидатов: старое правило и просто dirname(exe) —
     * там лежит lua/. Для прежних раскладок (бинарь applications/имя.app
     * или applications/ruslibrary/ruslibrary) старый кандидат существует,
     * поведение не меняется; у Makefile-раскладки выбирается dirname, где
     * package.path находит lua/. */
    if (stat(out, &st) != 0 || !S_ISDIR(st.st_mode)) {
        snprintf(dir, sizeof(dir), "%s", exe);
        snprintf(out, n, "%s", dirname(dir));
    }
}

/* ------------------------------------------------------------------ */
/* C-модуль "host": экран, сеть, файлы, время                          */
/* (HTTP — в http.c)                                                   */
/* ------------------------------------------------------------------ */

/* host.screen_width() -> int */
static int l_screen_width(lua_State *L) { lua_pushinteger(L, ScreenWidth()); return 1; }
/* host.screen_height() -> int */
static int l_screen_height(lua_State *L) { lua_pushinteger(L, ScreenHeight()); return 1; }
/* host.clear_screen() */
static int l_clear_screen(lua_State *L) { (void)L; ClearScreen(); return 0; }
/* host.fill_area(x, y, w, h, color) */
static int l_fill_area(lua_State *L)
{
    FillArea((int)luaL_checkinteger(L, 1), (int)luaL_checkinteger(L, 2),
             (int)luaL_checkinteger(L, 3), (int)luaL_checkinteger(L, 4),
             (int)luaL_checkinteger(L, 5));
    return 0;
}
/* host.invert_area(x, y, w, h) */
static int l_invert_area(lua_State *L)
{
    InvertArea((int)luaL_checkinteger(L, 1), (int)luaL_checkinteger(L, 2),
               (int)luaL_checkinteger(L, 3), (int)luaL_checkinteger(L, 4));
    return 0;
}
/* host.set_font(name, size) — aa=1 (сглаживание), как в стандартных примерах SDK.
 * Если имя не открылось, пробуем типовые прошивочные (на U632.6.11 набор
 * шрифтов может отличаться — подозреваемая причина «белого экрана»), при
 * полном провале дампим список шрифтов устройства в журнал ruslibrary.log. */
static int l_set_font(lua_State *L)
{
    static const char *fallbacks[] = { "Liberation", "LiberationMono",
                                       "NotoSans", "Dutch801", "Century" };
    const char *name = luaL_checkstring(L, 1);
    int size = (int)luaL_checkinteger(L, 2);
    int i;

    if (G_font) CloseFont(G_font);
    G_font = OpenFont((char *)name, size, 1);
    for (i = 0; !G_font && i < (int)(sizeof(fallbacks) / sizeof(fallbacks[0])); i++)
        G_font = OpenFont((char *)fallbacks[i], size, 1);
    logmarkf("FONT: '%s' %d -> %s", name, size, G_font ? "ok" : "FAILED");
    if (!G_font) {
        scan_and_log_fonts();
        luaL_error(L, "host.set_font: не удалось открыть шрифт '%s'", name);
    }
    return 0;
}
/* host.set_font_file(name, size) -> bool — открывает шрифт РОВНО по переданной
 * строке: полный путь к .ttf из пакета приложения или имя для прошивочного
 * менеджера шрифтов. В ОТЛИЧИЕ от set_font — никаких запасных имён и никаких
 * ошибок: Lua сам перебирает приоритет (оба макета пакета: <exec_dir>/<имя>
 * для CI и <exec_dir>/lua/<имя> для make; затем короткие имена), а каждый
 * результат пишется в журнал. ВАЖНО: незнакомое короткое имя прошивка МОЛЧА
 * заменяет дефолтным шрифтом (OpenFont не возвращает NULL), и «ok» становится
 * ложным — поэтому рядом пишется ещё и факт наличия файла по stat():
 * «НЕТ файла … -> ok» означает, что на экране дефолт прошивки.
 * При неудаче текущий шрифт не трогается (ifont остаётся активным). */
static int l_set_font_file(lua_State *L)
{
    const char *name = luaL_checkstring(L, 1);
    int size = (int)luaL_checkinteger(L, 2);
    struct stat st;
    int have_file = stat(name, &st) == 0;
    ifont *f = OpenFont((char *)name, size, 1);

    if (!f) {
        logmarkf("FONT FILE: '%s' %d [файл: %s] -> FAILED", name, size,
                 have_file ? "есть" : "НЕТ");
        lua_pushboolean(L, 0);
        return 1;
    }
    if (G_font) CloseFont(G_font);
    G_font = f;
    logmarkf("FONT FILE: '%s' %d [%s%lld байт] -> ok", name, size,
             have_file ? "файл есть, " : "НЕТ файла — дефолт прошивки? ",
             have_file ? (long long)st.st_size : 0LL);
    lua_pushboolean(L, 1);
    return 1;
}
/* host.font_height() -> int (поле ifont.height) */
static int l_font_height(lua_State *L)
{
    lua_pushinteger(L, G_font ? G_font->height : 20);
    return 1;
}
/* host.draw_text(x, y, w, h, text, flags, color) */
static int l_draw_text(lua_State *L)
{
    int x = (int)luaL_checkinteger(L, 1);
    int y = (int)luaL_checkinteger(L, 2);
    int w = (int)luaL_checkinteger(L, 3);
    int h = (int)luaL_checkinteger(L, 4);
    const char *s = luaL_checkstring(L, 5);
    int flags = (int)luaL_optinteger(L, 6, 1 /*ALIGN_LEFT*/);
    int color = (int)luaL_optinteger(L, 7, 0x000000 /*BLACK*/);
    if (!G_font) return luaL_error(L, "host.draw_text: шрифт не задан (set_font)");
    SetFont(G_font, color);
    DrawTextRect(x, y, w, h, (char *)s, flags);
    return 0;
}
/* host.text_height(w, text, flags) -> int */
static int l_text_height(lua_State *L)
{
    int w = (int)luaL_checkinteger(L, 1);
    const char *s = luaL_checkstring(L, 2);
    int flags = (int)luaL_optinteger(L, 3, 1);
    lua_pushinteger(L, TextRectHeight(w, s, flags));
    return 1;
}
/* host.text_width(text) -> int — ширина строки текущим шрифтом (px).
 * Точная мера для вёрстки карточек: koshim/menu.lua имитирует перенос
 * названия по словам (DrawTextRect переносит по словам), и оценка
 * «влезет ли название в одну строку» по средней ширине глифа ошибалась
 * на ЗАГЛАВНЫХ (буква капса до 0.73 высоты строки против 0.58 в оценке —
 * вторая строка названия ложилась на автора). StringWidth считает по
 * АКТИВНОМУ шрифту прошивки — активируем наш. */
static int l_text_width(lua_State *L)
{
    const char *s = luaL_checkstring(L, 1);
    if (!G_font) return luaL_error(L, "host.text_width: шрифт не задан (set_font)");
    SetFont(G_font, 0x000000);
    lua_pushinteger(L, StringWidth(s));
    return 1;
}

/* host.draw_image_data(data, x, y, w, h, gen) -> boolean — обложки
 * вида-карточек. Память держим ТОЛЬКО за тем, что на экране (требование
 * пользователя: скачали — отрисовали — страницу пролистали — выкинули):
 *   data — байты картинки (Lua держит их в пуле текущей страницы и сам
 *          выкидывает при смене страницы);
 *   gen  — поколение отрисовки (номер экрана×страница): сменилось — кеш
 *          декодированных битмапов очищается целиком, старые страницы
 *          в оперативке не остаются.
 *
 * Декодируют средства ПРОШИВКИ (те же, что у читалки): LoadImageToFormat
 * через dlsym (как iv_sleep/OpenBook) — декод сразу в 8-бит градации серого
 * БЕЗ коррекций яркости/контраста. Умеет читать только файл, поэтому байты
 * на мгновение пишутся во временный файл /tmp (tmpfs, оперативка; файл
 * удаляется сразу после декодирования — ничего не остаётся). Формат прошивка
 * определяет сама по содержимому (jpeg/png/gif/bmp/tiff). WebP идёт ДРУГИМ
 * путём: прошивка его не берёт, поэтому до temp-файла данные отдаются
 * вендоренной libwebp (webp_conv.c) — декод сразу в серый битмап в размер
 * ячейки, без временного файла вовсе.
 *
 * ВАЖНО, почему НЕ LoadJPEG(path, w, h, br, co, proportional) как основного
 * декодера: её br и co — это ЯРКОСТЬ и КОНТРАСТ (inkview.h SDK 6.12,
 * строка 2236). Вызов с (0, 0, 1) передаёт contrast=0 — все пиксели
 * схлопываются в серый, и обложки выглядели «заливкой серого» при
 * полностью успешном декоде (в логе ни одной ошибки — декодер честно вернул
 * серый битмап). LoadJPEG оставлен запасным путём для прошивок без
 * LoadImageToFormat — с br/co = 64/128, как у прошивочного pbframework
 * (djviewer/pbframework11/controls/pbimage.cpp:110; шкала не
 * документирована, но именно с этими значениями родная читалка
 * показывает картинки корректно).
 *
 * Масштабирование в ячейку w×h — ПРОПОРЦИОНАЛЬНО, с центровкой (у
 * StretchBitmap нет документированного флага пропорциональности — считаем
 * вписывание сами, флаги 0). Кадр меньше ячейки — просто по центру.
 * Каждый отказ пишется в журнал (mkstemp/запись/декод/DrawBitmap) — тишина
 * в логе означает «картинка нарисована».
 *
 * Кеш готовых ibitmap — по FNV-1a-хешу данных (+ w/h), 8 слотов, хватит
 * на страницу карточек с запасом; повторная отрисовка того же экрана
 * (тапы, refreshMenu с тем же пулом) не перекодирует jpeg заново.
 * Память под битмапы выделяет прошивка — free() чужого буфера делать
 * нельзя, поэтому выгрузка кеша — сброс слотов при смене gen или выход. */
#define IMAGE_CACHE_SLOTS 8

static unsigned data_hash(const char *s, size_t n)
{
    unsigned h = 2166136261u; /* FNV-1a 32 */
    for (size_t i = 0; i < n; i++) {
        h ^= (unsigned char)s[i];
        h *= 16777619u;
    }
    return h;
}

static ibitmap *decode_image_data(const char *path, const char *data,
                                  size_t len, int w, int h)
{
    /* декодеры прошивки — по одному dlsym на процесс; LoadImageToFormat
     * появился в SDK 6.x (U632 есть), старые декодеры — запасной путь */
    static ibitmap *(*p_load_to_format)(const char *, int) = NULL;
    static ibitmap *(*p_load_jpeg)(const char *, int, int, int, int, int) = NULL;
    static ibitmap *(*p_load_png_stretch)(const char *, int, int, int, int) = NULL;
    static ibitmap *(*p_load_bitmap)(const char *) = NULL;
    static int resolved = 0;
    static int logged_one = 0;
    if (!resolved) {
        resolved = 1;
        p_load_to_format = (ibitmap *(*)(const char *, int))
            dlsym(RTLD_DEFAULT, "LoadImageToFormat");
        p_load_jpeg = (ibitmap *(*)(const char *, int, int, int, int, int))
            dlsym(RTLD_DEFAULT, "LoadJPEG");
        p_load_png_stretch = (ibitmap *(*)(const char *, int, int, int, int))
            dlsym(RTLD_DEFAULT, "LoadPNGStretch");
        p_load_bitmap = (ibitmap *(*)(const char *))
            dlsym(RTLD_DEFAULT, "LoadBitmap");
        logmarkf("draw_image_data: декодеры to_format=%s jpeg=%s png=%s bmp=%s",
                 p_load_to_format ? "yes" : "-",
                 p_load_jpeg ? "jpeg" : "-", p_load_png_stretch ? "png" : "-",
                 p_load_bitmap ? "bmp" : "-");
    }

    /* формат — по магическим байтам; jpeg/png/gif/bmp — прошивочные
     * декодеры, webp — вендоренная libwebp (ветка ниже) */
    int known = 0;
    if (len >= 3 && data[0] == (char)0xFF && data[1] == (char)0xD8) known = 1;
    else if (len >= 8 && memcmp(data, "\211PNG\r\n\032\n", 8) == 0) known = 1;
    else if (len >= 2 && (memcmp(data, "BM", 2) == 0
                          || memcmp(data, "GIF8", 4) == 0)) known = 1;
    if (!known) {
        logmarkf("draw_image_data: формат не для карточек (webp?), %u байт",
                 (unsigned)len);
        return NULL;
    }

    /* основной путь: декод в 8-бит градации серого без коррекций
     * (kFmtGrayscale8 == 0 в PixelFormat SDK 6.12 — литерал, чтобы
     * desktop-check собирался и со старой заглушкой inkview_stub.h) */
    ibitmap *bm = NULL;
    if (p_load_to_format) {
        bm = p_load_to_format(path, 0);
    } else {
        /* запасной путь для прошивок без LoadImageToFormat: br/co = 64/128 —
         * настройки прошивочного pbframework (см. шапку); 0/0 давать НЕЛЬЗЯ —
         * это и был источник серых обложек */
        if (data[0] == (char)0xFF && data[1] == (char)0xD8)
            bm = p_load_jpeg ? p_load_jpeg(path, w, h, 64, 128, 1) : NULL;
        else if (len >= 8 && memcmp(data, "\211PNG\r\n\032\n", 8) == 0)
            /* dither=1 — к уровням серого панели, как LoadPNG(path,1) */
            bm = p_load_png_stretch ? p_load_png_stretch(path, w, h, 1, 1) : NULL;
        else
            bm = p_load_bitmap ? p_load_bitmap(path) : NULL;
    }
    if (!bm) {
        logmarkf("draw_image_data: не декодировано (%u байт)", (unsigned)len);
        return NULL;
    }
    if (!logged_one) {
        logged_one = 1;
        logmarkf("draw_image_data: декод %ux%u depth=%u scanline=%u",
                 bm->width, bm->height, bm->depth, bm->scanline);
    }
    return bm;
}

static int l_draw_image_data(lua_State *L)
{
    static void (*p_draw_bitmap)(int, int, const ibitmap *) = NULL;
    static void (*p_stretch_bitmap)(int, int, int, int, const ibitmap *, int) = NULL;
    static int resolved = 0;
    size_t len = 0;
    const char *data = luaL_checklstring(L, 1, &len);
    int x = (int)luaL_checkinteger(L, 2);
    int y = (int)luaL_checkinteger(L, 3);
    int w = (int)luaL_checkinteger(L, 4);
    int h = (int)luaL_checkinteger(L, 5);
    int gen = (int)luaL_optinteger(L, 6, 0);

    if (!data || len < 12 || w <= 0 || h <= 0) {
        lua_pushboolean(L, 0);
        return 1;
    }

    /* кеш декодированных битмапов; смена поколения — полный сброс */
    static struct {
        unsigned hash;
        int w, h;
        ibitmap *bm;
    } slots[IMAGE_CACHE_SLOTS];
    static int cache_gen = -1;
    static int next_slot = 0;
    if (gen != cache_gen) {
        for (int i = 0; i < IMAGE_CACHE_SLOTS; i++) slots[i].bm = NULL;
        cache_gen = gen;
        next_slot = 0;
    }

    unsigned hash = data_hash(data, len);
    ibitmap *bm = NULL;
    for (int i = 0; i < IMAGE_CACHE_SLOTS; i++) {
        if (slots[i].bm && slots[i].hash == hash
            && slots[i].w == w && slots[i].h == h) {
            bm = slots[i].bm; /* уже декодирован для этой страницы */
            break;
        }
    }

    if (!bm) {
        if (webp_sniff(data, len)) {
            /* webp прошивка не берёт — вендоренная libwebp (webp_conv.c):
             * декод СРАЗУ в серый битмап в размер ячейки (use_scaling,
             * полный RGBA-буфер не выделяется) и без временного файла;
             * размер ячейки нужен и для ключа кеша — совпадает */
            bm = webp_decode_bitmap(data, len, w, h);
            if (!bm)
                logmarkf("draw_image_data: webp не декодирован (%u байт)",
                         (unsigned)len);
        } else {
        /* декодирование: байты на мгновение — во временный файл /tmp
         * (tmpfs, оперативка), сразу после декодера файл удаляется */
        char tmpl[] = "/tmp/ruslibrary_img_XXXXXX";
        int fd = mkstemp(tmpl);
        if (fd < 0) {
            logmarkf("draw_image_data: mkstemp не удался, errno=%d", errno);
            lua_pushboolean(L, 0);
            return 1;
        }
        FILE *f = fdopen(fd, "wb");
        if (!f) {
            logmarkf("draw_image_data: fdopen не удался, errno=%d", errno);
            close(fd);
            unlink(tmpl);
            lua_pushboolean(L, 0);
            return 1;
        }
        size_t written = fwrite(data, 1, len, f);
        fclose(f);
        if (written != len) {
            logmarkf("draw_image_data: записано %u из %u байт",
                     (unsigned)written, (unsigned)len);
        }
        bm = decode_image_data(tmpl, data, len, w, h);
        unlink(tmpl); /* файл больше не нужен — decoded остаётся в RAM */
        if (!bm) { lua_pushboolean(L, 0); return 1; }
        }

        slots[next_slot].hash = hash;
        slots[next_slot].w = w;
        slots[next_slot].h = h;
        slots[next_slot].bm = bm;
        next_slot = (next_slot + 1) % IMAGE_CACHE_SLOTS;
    }

    if (!resolved) {
        resolved = 1;
        p_draw_bitmap = (void (*)(int, int, const ibitmap *))
            dlsym(RTLD_DEFAULT, "DrawBitmap");
        p_stretch_bitmap = (void (*)(int, int, int, int, const ibitmap *, int))
            dlsym(RTLD_DEFAULT, "StretchBitmap");
    }
    if (!p_draw_bitmap) {
        logmarkf("draw_image_data: DrawBitmap не разрешился — заглушки в Lua");
        lua_pushboolean(L, 0);
        return 1;
    }

    if (bm->width <= w && bm->height <= h) {
        /* по центру ячейки (запасной декодер с proportional=1 мог отдать
         * меньше; LoadImageToFormat отдаёт натуральную величину) */
        p_draw_bitmap(x + (w - bm->width) / 2, y + (h - bm->height) / 2, bm);
    } else if (p_stretch_bitmap) {
        /* пропорциональное вписывание в ячейку с центровкой: у StretchBitmap
         * нет документированного флага пропорциональности — считаем сами */
        int tw = w;
        long th = (long)bm->height * w / bm->width;
        if (th > h) {
            th = h;
            tw = (int)((long)bm->width * h / bm->height);
        }
        if (tw < 1) tw = 1;
        if (th < 1) th = 1;
        p_stretch_bitmap(x + (w - tw) / 2, y + (h - (int)th) / 2,
                         tw, (int)th, bm, 0);
    } else {
        /* кадр крупнее ячейки, а StretchBitmap нет: вписываем угол crop'ом */
        p_draw_bitmap(x, y, bm);
    }
    lua_pushboolean(L, 1);
    return 1;
}

/* host.webp_to_png(data [, max_dim]) -> строка PNG (RGBA) | nil, err —
 * декод webp силами вендоренной libwebp. Lua использует для
 * webp-картинок при встраивании в FB2 (ATImageConv.ensureEmbeddable);
 * max_dim ограничивает длинную сторону (без увеличения), 0/nil —
 * исходный размер. PNG хранит альфу; deflate — compress2, если в
 * процессе есть zlib, иначе stored-блоки (см. webp_conv.c). */
static int l_webp_to_png(lua_State *L)
{
    size_t len = 0, plen = 0;
    const char *data = luaL_checklstring(L, 1, &len);
    int max_dim = (int)luaL_optinteger(L, 2, 0);
    unsigned char *png;
    if (!webp_sniff(data, len)) {
        lua_pushnil(L);
        lua_pushliteral(L, "not webp");
        return 2;
    }
    png = webp_decode_png(data, len, max_dim, &plen);
    if (!png) {
        lua_pushnil(L);
        lua_pushliteral(L, "decode failed");
        return 2;
    }
    lua_pushlstring(L, (const char *)png, plen);
    free(png);
    return 1;
}

/* host.update(mode) — mode: "full" | "partial" | "hq" */
static int l_update(lua_State *L)
{
    const char *mode = luaL_optstring(L, 1, "full");
    /* След «отрисовка дошла до обновления e-ink»: если этой строки в
     * журнала нет, draw() умер раньше — ищем LUA ERROR выше по логу. */
    logmarkf("DRAW: host.update(%s)", mode);
    if (strcmp(mode, "partial") == 0)
        PartialUpdate(0, 0, ScreenWidth(), ScreenHeight());
    else if (strcmp(mode, "hq") == 0)
        FullUpdateHQ();
    else
        FullUpdate();
    return 0;
}
/* host.hourglass(on) */
static int l_hourglass(lua_State *L)
{
    if (lua_toboolean(L, 1)) ShowHourglass(); else HideHourglass();
    return 0;
}
/* host.update_done() — дождаться завершения перерисовки */
static int l_update_done(lua_State *L) { (void)L; WaitForUpdateComplete(); return 0; }

/* host.net_connect() -> int; события сети приходят как on_net(256/257).
 *
 * Порядок ВАЖЕН и повторяет KOReader
 * (frontend/device/pocketbook/device.lua, NetworkMgr:turnOnWifi):
 *     inkview.WiFiPower(1)
 *     if inkview.NetConnect(nil) == C.NET_OK then ...
 * На прошивках 6.x NetConnect(NULL) НЕ включает радиомодуль сам: при
 * выключенном Wi-Fi он молча завершается с ошибкой — ни системного окна
 * подключения, ни EVT_NET_* (симптом: «вообще не соединяется»).
 * WiFiPower(1) включает радио, после чего NetConnect(NULL) подключается
 * через дефолтный профиль; если прошивке нужно участие пользователя,
 * именно она показывает системное окно подключения.
 *
 * ДВА ВАЖНЫХ СВОЙСТВА (проверено на PB632 / U632.6.11):
 * 1. NetConnect(NULL) БЛОКИРУЮЩИЙ и модальный: пока идёт подключение,
 *    он сам крутит внутренний цикл событий, и EVT_NET_CONNECTED (256)
 *    «съедается» внутри — до нашего главного цикла оно НЕ доходит.
 *    Поэтому код возврата (NET_OK = 0) — единственный надёжный сигнал
 *    «сеть есть», так же ориентируется KOReader.
 * 2. Поэтому res_init() дергаем сразу после успешного возврата, не
 *    дожидаясь EVT_NET_CONNECTED: иначе /etc/resolv.conf останется
 *    старым и curl упадёт с «Could not resolve host» (glibc bug 984). */
static int l_net_connect(lua_State *L)
{
    (void)L;
    WiFiPower(1);
    int rc = NetConnect(NULL);
    if (rc == 0 /* NET_OK */)
        res_init(); /* сеть уже поднята — перечитать DNS-конфиг сразу */
    lua_pushinteger(L, rc);
    return 1;
}
/* host.net_disconnect() -> int */
static int l_net_disconnect(lua_State *L) { (void)L; lua_pushinteger(L, NetDisconnect()); return 1; }
/* host.net_status() -> int (NET_OK / NET_CONNECTED / ...)
 * NET_CONNECTED (0x0F00) — битовая МАСКА состояний «есть линк»:
 * проверять как band(net_status(), 0x0F00) ~= 0 (так делает KOReader:
 * NetworkMgr:isWifiOn = QueryNetwork() & NET_CONNECTED). */
static int l_net_status(lua_State *L) { (void)L; lua_pushinteger(L, QueryNetwork()); return 1; }
/* host.net_ping() -> int — keep-alive Wi-Fi. NetMgrPing() есть с FW 5.8
 * (нашей U632.6.11 — есть); KOReader пингует раз в 30 с, чтобы прошивка
 * не разорвала соединение по таймауту неактивности задачи. */
static int l_net_ping(lua_State *L) { (void)L; lua_pushinteger(L, NetMgrPing()); return 1; }

/* host.sleep(seconds) — пауза между запросами (плагин ждёт request_delay).
 * Спим порциями по 100 мс через iv_sleep: он ВНУТРИ перекачивает события
 * inkview, так что долгая Lua-операция (загрузка библиотеки, ~1.5–2 мин на
 * 30+ запросов) больше не держит цикл событий глухо — прошивка не считает
 * задачу зависшей (лог 2026-12-06 19:49: процесс умер молча посреди
 * загрузки, без EVT_EXIT), а часики ShowHourglass начинают крутиться.
 * iv_sleep берём через dlsym: если на какой-то прошивке его нет, динамический
 * линк сломал бы сам запуск — тогда остаёмся на прежнем nanosleep (просто
 * без прокачки; факт решения виден в журнале строкой «iv_sleep: …»). */
static void pump_sleep(long us)
{
    static void (*p_iv_sleep)(unsigned int) = NULL;
    static int resolved = 0;

    if (!resolved) {
        resolved = 1;
        p_iv_sleep = (void (*)(unsigned int))dlsym(RTLD_DEFAULT, "iv_sleep");
        logmarkf("iv_sleep: %s", p_iv_sleep ? "dlsym ok — паузы перекачивают события"
                                            : "нет в libinkview — nanosleep без прокачки");
    }
    if (p_iv_sleep) {
        p_iv_sleep((unsigned int)us);
    } else {
        struct timespec ts = { us / 1000000L, (us % 1000000L) * 1000L };
        while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {}
    }
}

static int l_sleep(lua_State *L)
{
    double s = luaL_checknumber(L, 1);
    long us = (long)(s * 1e6);
    while (us > 0) {
        long chunk = us > 100000 ? 100000 : us; /* порция 100 мс */
        pump_sleep(chunk);
        us -= chunk;
    }
    return 0;
}
/* host.time() -> int (os.time доступен, но держим единый источник с логами) */
static int l_time(lua_State *L) { lua_pushinteger(L, (lua_Integer)time(NULL)); return 1; }

/* host.quit() — закрыть приложение */
static int l_quit(lua_State *L) { (void)L; CloseApp(); return 0; }

/* host.open_book(path) -> boolean — открыть книгу СИСТЕМНОЙ читалкой.
 * inkview.h (SDK 612/519/517): int OpenBook(const char *path,
 * const char *parameters, int flags); parameters — упакованный блоб
 * (PackParameters), NULL = без параметров; flags = 0. Канонический вызов
 * подтверждён рабочей обёрткой dennwc/inkview (utils.go:143):
 * C.OpenBook(cPath, nil, 0).
 * ИСТОРИЯ БАГА: раньше звали по сигнатуре старого SDK B288 — void
 * OpenBook(int argc, char *argv[], char *origbook) с argv={"@BR", path} —
 * а у прошивки в этом месте const char *path: первым аргументом ушёл
 * мусорный указатель argc=2, читалка не могла открыть книгу и выкидывала
 * на домашний экран.
 * Через dlsym (как iv_sleep из 0006): на прошивке без символа вернём false —
 * koshim-заглушка ReaderUI кинет ошибку, и плагин покажет своё штатное
 * «Не удалось открыть файл». Читалку НЕ сопровождаем CloseApp: прошивка
 * сама переключает задачи; если она вернёт нас из книги, перерисовку
 * сделает EVT_SHOW. Возврат: ret < 0 — ошибка прошивки (false для Lua).
 *
 * ОТЛОЖЕННЫЙ ЗАПУСК (фикс «зависает на открытой книге»): вызов из Lua-события
 * означал, что весь стек Lua (тап -> ConfirmBox -> openBook) оставался
 * занят на момент переключения задач, все события сваливались в
 * re-entrancy guard, а перерисовка/flush гонки с уже стартующей читалкой
 * шли внутри того же события. Теперь Lua-вызов ТОЛЬКО запоминает путь
 * (возврат true сразу), а OpenBook прошивка вызывает lua_event() ПОСЛЕ
 * завершения события: Lua-стек свободен, G_lua_busy=0, отложенный кадр
 * UIM:flush() уже отрисован, очередь EXIT обработана. Пока Lua занят
 * долгой операцией, отложенный запуск дожидается конца события. */
static char s_deferred_book[2048] = {0};
static int s_deferred_book_pending = 0;

/* Один dlsym на процесс (как у iv_sleep): указатель и факт наличия символа */
static int (*open_book_fn(void))(const char *, const char *, int)
{
    static int (*p)(const char *, const char *, int) = NULL;
    static int resolved = 0;
    if (!resolved) {
        resolved = 1;
        p = (int (*)(const char *, const char *, int))
            dlsym(RTLD_DEFAULT, "OpenBook");
        logmarkf("OpenBook: %s", p
            ? "dlsym ok — книги открываются системной читалкой (отложенный запуск)"
            : "нет в libinkview — открытие книг недоступно");
    }
    return p;
}

static void deferred_open_book(void)
{
    int (*p)(const char *, const char *, int) = open_book_fn();
    int ret;

    s_deferred_book_pending = 0;
    if (!p) {
        logmark("OpenBook: отложенный запуск невозможен (нет символа)");
        return;
    }
    ret = p(s_deferred_book, NULL, 0);
    logmarkf("OpenBook: path='%s' ret=%d", s_deferred_book, ret);
}

static int l_open_book(lua_State *L)
{
    const char *path = luaL_checkstring(L, 1);

    /* Символа нет — честный false ещё из Lua: koshim-заглушка ReaderUI
     * кинет ошибку, и плагин покажет «Не удалось открыть файл». */
    if (!open_book_fn()) { lua_pushboolean(L, 0); return 1; }
    snprintf(s_deferred_book, sizeof(s_deferred_book), "%s", path);
    s_deferred_book_pending = 1;
    lua_pushboolean(L, 1);
    return 1;
}

/* host.open_keyboard(title, text, maxlen, flags, callback) -> boolean.
 * inkview.h (сверено по PBSDK/include/inkview.h, SDK 5.x):
 *   typedef void (*iv_keyboardhandler)(char *text);
 *   void OpenKeyboard(const char *title, char *buffer, int maxlen,
 *                     int flags, iv_keyboardhandler hproc);
 * flags — константы KBD_* из inkview.h (KBD_NORMAL=0, KBD_URL=7,
 * KBD_PASSWORD=0x100). dlsym как у iv_sleep/OpenBook: символа нет -> false,
 * и koshim-InputDialog остаётся на честном сообщении. Системная клавиатура
 * рисует поверх нас и сама перекачивает события; результат приходит в
 * статический C-обработчик, который доставляет его в Lua-колбэк
 * (lua_pcall: ошибка колбэка не должна разматывать цикл прошивки;
 * перерисовать диалог — забота колбэка). Буфер статический и переживает
 * вызов: прошивка пишет ответ В НЕГО и передаёт его же в обработчик.
 * Повторный open_keyboard до срабатывания обработчика заменяет и буфер,
 * и колбэк (сняв старую ссылку). */
static char s_kb_buf[4097];
static lua_State *s_kb_L = NULL;
static int s_kb_ref = LUA_NOREF;

static void kb_handler(char *text)
{
    if (!s_kb_L || s_kb_ref == LUA_NOREF) return;
    lua_rawgeti(s_kb_L, LUA_REGISTRYINDEX, s_kb_ref);
    luaL_unref(s_kb_L, LUA_REGISTRYINDEX, s_kb_ref);
    s_kb_ref = LUA_NOREF;
    lua_pushstring(s_kb_L, text ? text : "");
    if (lua_pcall(s_kb_L, 1, 0, 0) != 0) {
        c_log("open_keyboard: колбэк упал: %s", lua_tostring(s_kb_L, -1));
        lua_pop(s_kb_L, 1);
    }
}

static int l_open_keyboard(lua_State *L)
{
    static void (*p_open_keyboard)(const char *, char *, int, int,
                                   iv_keyboardhandler) = NULL;
    static int resolved = 0;
    const char *title = luaL_checkstring(L, 1);
    const char *text = luaL_checkstring(L, 2);
    int maxlen = (int)luaL_checkinteger(L, 3);
    int flags = (int)luaL_checkinteger(L, 4);

    luaL_checktype(L, 5, LUA_TFUNCTION);
    if (maxlen < 1) maxlen = 1;
    if (maxlen > (int)sizeof(s_kb_buf) - 1) maxlen = (int)sizeof(s_kb_buf) - 1;

    if (!resolved) {
        resolved = 1;
        p_open_keyboard = (void (*)(const char *, char *, int, int,
                                    iv_keyboardhandler))
            dlsym(RTLD_DEFAULT, "OpenKeyboard");
        logmarkf("OpenKeyboard: %s", p_open_keyboard
            ? "dlsym ok — ввод текста системной клавиатурой"
            : "нет в libinkview — экранный ввод недоступен");
    }
    if (!p_open_keyboard) { lua_pushboolean(L, 0); return 1; }

    snprintf(s_kb_buf, sizeof(s_kb_buf), "%s", text);
    /* одноразовый колбэк: заменить незавершённый, если был */
    if (s_kb_ref != LUA_NOREF) luaL_unref(L, LUA_REGISTRYINDEX, s_kb_ref);
    lua_pushvalue(L, 5);
    s_kb_ref = luaL_ref(L, LUA_REGISTRYINDEX);
    s_kb_L = L;

    p_open_keyboard(title, s_kb_buf, maxlen, flags, kb_handler);
    c_log("OpenKeyboard: открыта системная клавиатура (flags=0x%x, len<=%d)",
          flags, maxlen);
    lua_pushboolean(L, 1);
    return 1;
}

/* host.data_dir() -> string, host.exec_dir() -> string */
static int l_data_dir(lua_State *L)
{
    const char *d = getenv("AT_DATA_DIR");
    lua_pushstring(L, d ? d : AT_DEFAULT_DATA_DIR);
    return 1;
}
static int l_exec_dir(lua_State *L) { lua_pushstring(L, G_exec_dir); return 1; }

/* host.log(...) — строка в общий журнал ruslibrary.log */
static int l_log(lua_State *L)
{
    int n = lua_gettop(L), i;
    char buf[2048];
    size_t used = 0;
    for (i = 1; i <= n && used < sizeof(buf) - 1; i++) {
        const char *s;
        if (lua_type(L, i) == LUA_TSTRING || lua_type(L, i) == LUA_TNUMBER) {
            s = lua_tostring(L, i);
        } else {
            /* tostring(x) из Lua (в LuaJIT/5.1 нет luaL_tolstring) */
            lua_getglobal(L, "tostring");
            lua_pushvalue(L, i);
            lua_call(L, 1, 1);
            s = lua_tostring(L, -1);
            lua_pop(L, 1);
        }
        if (s) used += (size_t)snprintf(buf + used, sizeof(buf) - used, "%s%s", i > 1 ? " " : "", s);
    }
    c_log("%s", buf);
    return 0;
}

/* ---------------------------- файлы ------------------------------- */

/* host.fs_list(dir) -> { name, ... } (без "." и "..", отсортировано) */
static int l_fs_list(lua_State *L)
{
    const char *dir = luaL_checkstring(L, 1);
    DIR *d = opendir(dir);
    struct dirent *e;
    lua_Integer n = 0;
    if (!d) { lua_newtable(L); return 1; }
    lua_newtable(L);
    while ((e = readdir(d)) != NULL) {
        if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
        lua_pushstring(L, e->d_name);
        lua_rawseti(L, -2, ++n);
    }
    closedir(d);
    return 1;
}
static int stat_mode(const char *path)
{
    struct stat st;
    if (stat(path, &st) != 0) return -1;
    return S_ISDIR(st.st_mode) ? 2 : 1; /* 2 = каталог, 1 = файл */
}
/* host.fs_mode(path) -> "directory" | "file" | nil (контракт lfs.attributes(path,"mode")) */
static int l_fs_mode(lua_State *L)
{
    int m = stat_mode(luaL_checkstring(L, 1));
    if (m == 2) lua_pushstring(L, "directory");
    else if (m == 1) lua_pushstring(L, "file");
    else lua_pushnil(L);
    return 1;
}
/* host.fs_mtime(path) -> int | nil (контракт lfs.attributes(path, "modification")) */
static int l_fs_mtime(lua_State *L)
{
    struct stat st;
    if (stat(luaL_checkstring(L, 1), &st) != 0) { lua_pushnil(L); return 1; }
    lua_pushinteger(L, (lua_Integer)st.st_mtime);
    return 1;
}
/* host.fs_size(path) -> int | nil */
static int l_fs_size(lua_State *L)
{
    struct stat st;
    if (stat(luaL_checkstring(L, 1), &st) != 0) { lua_pushnil(L); return 1; }
    lua_pushinteger(L, (lua_Integer)st.st_size);
    return 1;
}
/* host.fs_mkdir(path) — один уровень (mkdir(2)) */
static int l_fs_mkdir(lua_State *L) { (void)L; mkdir(luaL_checkstring(L, 1), 0755); return 0; }
/* host.fs_rmdir(path) */
static int l_fs_rmdir(lua_State *L) { (void)L; rmdir(luaL_checkstring(L, 1)); return 0; }
/* host.fs_remove(path) */
static int l_fs_remove(lua_State *L) { (void)L; unlink(luaL_checkstring(L, 1)); return 0; }

/* ------------------------------------------------------------------ */
/* Lua: инициализация, загрузка app.lua, безопасный вызов             */
/* ------------------------------------------------------------------ */

/* Вызвать в Lua: app.on_event(type, par1, par2) под pcall; ошибки — в лог. */
static void lua_event(int type, int par1, int par2)
{
    if (!G_L) return;
    lua_getglobal(G_L, "app");
    if (!lua_istable(G_L, -1)) {
        /* Подстраховка от «невидимки» (0006): модуль без глобали ищем в
         * package.loaded.app и там же фиксируем как глобаль. Если и тут
         * нет — пишем в общий журнал ruslibrary.log, больше не молчим. */
        lua_pop(G_L, 1);
        lua_getglobal(G_L, "package");
        lua_getfield(G_L, -1, "loaded");
        lua_remove(G_L, -2);
        lua_getfield(G_L, -1, "app");
        lua_remove(G_L, -2);
        if (!lua_istable(G_L, -1)) {
            static int warned = 0;
            if (!warned) {
                warned = 1;
                logmarkf("LUA: модуль 'app' не найден (ни глобаль, ни "
                         "package.loaded) — on_event(%d) пропущен", type);
            }
            lua_pop(G_L, 1);
            return;
        }
        lua_setglobal(G_L, "app");
        lua_getglobal(G_L, "app");
    }
    lua_getfield(G_L, -1, "on_event");
    if (!lua_isfunction(G_L, -1)) { lua_pop(G_L, 2); return; }
    lua_pushinteger(G_L, type);
    lua_pushinteger(G_L, par1);
    lua_pushinteger(G_L, par2);
    G_lua_busy = 1; /* перекачанные из pump_sleep события глотает handler() */
    if (lua_pcall(G_L, 3, 0, 0) != 0) {
        const char *err = lua_tostring(G_L, -1);
        snprintf(G_lua_errbuf, sizeof(G_lua_errbuf), "Ошибка Lua on_event(%d):\n%s",
                 type, err ? err : "(нет текста)");
        G_lua_error = G_lua_errbuf;
        logmarkf("LUA ERROR %s", G_lua_errbuf); /* журнал: ошибка видима */
        lua_pop(G_L, 1);
    }
    lua_pop(G_L, 1); /* app */
    G_lua_busy = 0;
    /* EXIT, пришедший во время долгой операции, отрабатываем сразу после
     * возврата текущего события — штатным путём через handler(). */
    if (G_exit_pending && type != EVT_EXIT) {
        G_exit_pending = 0;
        logmark("EVT_EXIT: отложенный (пришёл во время долгой Lua-операции)");
        handler(EVT_EXIT, 0, 0);
    }
    /* Отложенный запуск книги (см. комментарий к host.open_book): строго
     * ПОСЛЕ завершения Lua-события. Если приложение закрылось (EXIT),
     * запуск отменяем — открывать книгу из умирающего процесса нельзя. */
    if (s_deferred_book_pending) {
        if (type == EVT_EXIT || G_exit_pending || !G_L) {
            s_deferred_book_pending = 0;
            logmark("OpenBook: отложенный запуск отменён (EXIT)");
        } else {
            deferred_open_book();
        }
    }
}

/* Тик таймера прошивки (SetHardTimer -> timer_trampoline): вызывает
 * app.on_timer() под pcall — тот выполняет созревшие таймеры UIManager
 * (закрытие InfoMessage по timeout) и отрисовывает подложку. Контекст —
 * цикл inkview ВНЕ handler(): если Lua занят долгой операцией (G_lua_busy,
 * перекачка событий через iv_sleep), тик пропускается — созревшие таймеры
 * выполнит ближайшее событие ввода (прежняя семантика, ничего не ломается). */
static void timer_trampoline(void)
{
    if (!G_L || G_lua_busy) return;
    lua_getglobal(G_L, "app");
    if (!lua_istable(G_L, -1)) { lua_pop(G_L, 1); return; }
    lua_getfield(G_L, -1, "on_timer");
    if (!lua_isfunction(G_L, -1)) { lua_pop(G_L, 2); return; }
    G_lua_busy = 1; /* на время колбэка — как в lua_event() */
    if (lua_pcall(G_L, 0, 0, 0) != 0) {
        const char *err = lua_tostring(G_L, -1);
        snprintf(G_lua_errbuf, sizeof(G_lua_errbuf), "Ошибка Lua on_timer:\n%s",
                 err ? err : "(нет текста)");
        G_lua_error = G_lua_errbuf;
        logmarkf("LUA ERROR %s", G_lua_errbuf);
        lua_pop(G_L, 1);
    }
    lua_pop(G_L, 1); /* app */
    G_lua_busy = 0;
}

/* host.set_timer(ms) -> boolean — одноразовый таймер прошивки на тик
 * app.on_timer. inkview.h (сверено по PBSDK/include/inkview.h, SDK 5/6):
 *   typedef void (*iv_timerproc)();
 *   void SetHardTimer(const char *name, iv_timerproc tproc, int ms);
 *   void ClearTimer(iv_timerproc tproc);
 * «Hard» — срабатывает из цикла inkview независимо от событий ввода;
 * таймеров на один колбэк — один (ClearTimer перед установкой). dlsym как
 * у iv_sleep/OpenBook: символа нет -> false — тогда закрытие InfoMessage
 * по timeout доедает ближайшее событие ввода (прежнее поведение). */
static int l_set_timer(lua_State *L)
{
    typedef void (*iv_timerproc)();
    static void (*p_set_hard_timer)(const char *, iv_timerproc, int) = NULL;
    static void (*p_clear_timer)(iv_timerproc) = NULL;
    static int resolved = 0;
    int ms = (int)luaL_checkinteger(L, 1);

    if (!resolved) {
        resolved = 1;
        p_set_hard_timer = (void (*)(const char *, iv_timerproc, int))
            dlsym(RTLD_DEFAULT, "SetHardTimer");
        p_clear_timer = (void (*)(iv_timerproc))dlsym(RTLD_DEFAULT, "ClearTimer");
        logmarkf("SetHardTimer: %s", p_set_hard_timer
            ? "dlsym ok — закрытие сообщений по таймеру прошивки доступно"
            : "нет в libinkview — закрытие сообщений по таймеру недоступно");
    }
    if (!p_set_hard_timer || ms <= 0) { lua_pushboolean(L, 0); return 1; }
    if (p_clear_timer) p_clear_timer(timer_trampoline);
    p_set_hard_timer("ruslibrary_uim", timer_trampoline, ms);
    lua_pushboolean(L, 1);
    return 1;
}

/* Диагностика "тапы не доходят": состояние задачи и ввода. Все функции —
 * из libinkview (объявлены в inkview.h 612, стабильно есть и в новых
 * прошивках). Строки попадают в общий журнал ruslibrary.log. */
static void log_task_state(const char *when)
{
    int cur = GetCurrentTask();
    int atask = -1, asub = -1;
    taskinfo *ti = GetTaskInfo(cur);

    GetActiveTask(&atask, &asub);
    logmarkf("TASK [%s] cur=%d active=%d/%d isActive=%d multitask=%d touch=%d keylock=%d",
             when, cur, atask, asub, IsTaskActive(), MultitaskingSupported(),
             IsTouchScreenEnabled() ? 1 : 0, get_keylock());
    logmarkf("TASK [%s] model=%s fw=%s appname=%s flags=0x%08x nsubtasks=%d",
             when,
             GetDeviceModel() ? GetDeviceModel() : "?",
             GetSoftwareVersion() ? GetSoftwareVersion() : "?",
             (ti && ti->appname) ? ti->appname : "?",
             ti ? ti->flags : 0,
             ti ? ti->nsubtasks : -1);
}

/* Дамп ВСЕХ задач системы с именами: сопоставив task gid из лога (укравший
 * фокус был 1512) с appname, узнаем, какой процесс забирает ввод. */
static void log_tasks(const char *when)
{
    int list[32];
    int atask = -1, asub = -1;
    int n = GetTaskList(list, 32);

    GetActiveTask(&atask, &asub);
    logmarkf("TASKLIST [%s] n=%d active=%d/%d", when, n, atask, asub);
    for (int i = 0; i < n && i < 32; i++) {
        taskinfo *ti = GetTaskInfo(list[i]);
        logmarkf("TASKLIST [%s] task=%d appname=%s flags=0x%08x nsub=%d",
                 when, list[i],
                 (ti && ti->appname) ? ti->appname : "?",
                 ti ? ti->flags : 0,
                 ti ? ti->nsubtasks : -1);
    }
}

/* Собрать ibitmap из встроенного массива (icon_bitmap.h). Формат как у
 * системных иконок прошивки: 4 бита/пиксель, scanline 64 байта. */
static ibitmap *embedded_icon(void)
{
    static unsigned char buf[sizeof(ibitmap) + sizeof(atsync_icon_data)];
    ibitmap *bm = (ibitmap *)buf;

    bm->width = AT_ICON_W;
    bm->height = AT_ICON_H;
    bm->depth = AT_ICON_DEPTH;
    bm->scanline = AT_ICON_SCANLINE;
    memcpy(buf + sizeof(ibitmap), atsync_icon_data, sizeof(atsync_icon_data));
    return bm;
}

/* Экран ошибки загрузки Lua средствами чистого inkview: приложение в этом
 * состоянии всё равно не работает — покажем текст ошибки вместо пустого
 * экрана/«Crash». Рисуем только на EVT_SHOW (канонический момент отрисовки). */
static void draw_bootstrap_error(const char *err)
{
    /* Тот же приоритет, что и в Lua-UI (ui.lua): слитный FreeSansFull
     * (пер-глифовый фолбэк из Unifont), затем пакетные TTF по одному,
     * затем прошивочный Liberation (на U632 его может не быть). Пакет
     * бывает в двух макетах — CI пакует lua/. в КОРЕНЬ каталога
     * приложения, локальный make — в подкаталог lua/: пробуем оба. */
    static const char *const boot_fonts[] = {
        "FreeSansFull.ttf", "FreeSans.ttf", "UnifontExMono.ttf",
    };
    static const char *const boot_dirs[] = {
        AT_APP_DIR,
        AT_APP_DIR "/lua",
    };
    ifont *f = NULL;
    int i, d;
    char path[1024];

    for (i = 0; !f && i < (int)(sizeof(boot_fonts) / sizeof(boot_fonts[0])); i++)
        for (d = 0; !f && d < (int)(sizeof(boot_dirs) / sizeof(boot_dirs[0])); d++) {
            snprintf(path, sizeof(path), "%s/%s", boot_dirs[d], boot_fonts[i]);
            f = OpenFont(path, 24, 1);
        }
    if (!f)
        f = OpenFont((char *)"Liberation", 24, 1);
    logmarkf("FONT BOOT: %s", f ? "ok" : "FAILED");

    ClearScreen();
    if (f) {
        SetFont(f, 0x000000);
        DrawTextRect(10, 10, ScreenWidth() - 20, ScreenHeight() / 3,
                     (char *)"Ошибка загрузки Lua (журнал: ruslibrary.log):", ALIGN_LEFT);
        DrawTextRect(10, ScreenHeight() / 3, ScreenWidth() - 20,
                     ScreenHeight() - ScreenHeight() / 3 - 20,
                     (char *)err, ALIGN_LEFT);
        CloseFont(f);
    }
    FullUpdate();
}

/* Режим отладки: файл <data_dir>/debug (по умолчанию
 * /mnt/ext1/ruslibrary/debug) существует — в общий журнал ruslibrary.log пишется
 * ПОЛНЫЙ поток (каждое событие, дампы списков задач). Файла нет — только
 * жизненный цикл и диагностика: main/INIT/SHOW/FOREGROUND/BACKGROUND/EXIT,
 * FONT:, DRAW:, LUA ERROR, crash-backtrace. Флаг проверяется один раз. */
static int debug_enabled(void)
{
    static int v = -1;
    if (v < 0) {
        char path[1200];
        snprintf(path, sizeof(path), "%s/debug",
                 getenv("AT_DATA_DIR") ? getenv("AT_DATA_DIR") : AT_DEFAULT_DATA_DIR);
        v = access(path, F_OK) == 0 ? 1 : 0;
        logmarkf("DEBUG mode: %s (флаг: %s)", v ? "ON" : "off", path);
    }
    return v;
}

/* Обработчик событий inkview. par1/par2 для тапа — координаты x/y (контракт
 * классических событий EVT_POINTERDOWN/UP из SDK; multi-touch (GetTouchInfoI)
 * не нужен: приложение работает по одиночным тапам и клавишам). */
static int handler(int type, int par1, int par2)
{
    /* Ре-вход из pump_sleep (iv_sleep перекачал события, пока Lua выполнял
     * долгую операцию): Lua повторно звать НЕЛЬЗЯ — стек занят. Ввод и
     * служебные события глотаем; EXIT запоминаем — отработает lua_event()
     * сразу после возврата текущего события. */
    if (G_lua_busy) {
        if (type == EVT_EXIT) G_exit_pending = 1;
        if (debug_enabled()) {
            char *evname = iv_evttype(type);
            logmarkf("EVT type=%d (%s) par1=%d par2=%d ПРОПУЩЕН: Lua занят (exit_pending=%d)",
                     type, evname ? evname : "?", par1, par2, G_exit_pending);
        }
        return 0;
    }
    /* Поток событий (POINTER и MTSYNC — сотни строк за сессию) — только в
     * режиме отладки; по умолчанию жизненный цикл виден по меткам ниже
     * (EVT_INIT/EVT_SHOW/FOREGROUND/BACKGROUND/EXIT + FONT/DRAW/LUA). */
    if (debug_enabled()) {
        char *evname = iv_evttype(type);
        logmarkf("EVT type=%d (%s) par1=%d par2=%d", type, evname ? evname : "?", par1, par2);
    }
    switch (type) {
    case EVT_INIT:
        logmark("EVT_INIT: enter");
        /* Полноэкранный режим без системной панели: иначе inkview оставляет
         * себе служебные зоны (панель, углы экрана) и может перехватывать
         * тапы, не доставляя их приложению (симптом: EVT_POINTERDOWN/UP
         * вообще не приходят). */
        iv_fullscreen();
        SetPanelType(PANEL_DISABLED);
        log_task_state("init");
        /* Мы стартуем активными (лаунчер ставит TASK_MAKEACTIVE=0x80), но по
         * логу 2026-12-06 после FSCHANGED+скана контента (EVT_SCANSTOPPED)
         * активной становится другая задача — и весь ввод уходит ей. Явно
         * запрашиваем фокус обратно и дампим список задач для сопоставления. */
        if (debug_enabled()) log_tasks("init");
        logmarkf("SetActiveTask(init)=%d", SetActiveTask(GetCurrentTask(), 0));
        /* Иконка задачи (список задач/переключатель): сначала icon.bmp рядом
         * с бинарем (пакуется workflow — заодно диагностика упаковки), при
         * неудаче — встроенный в бинарь массив (гарантированный вариант). */
        {
            ibitmap *ic = LoadBitmap(AT_APP_DIR "/icon.bmp");
            const char *src = "icon.bmp";
            if (!ic) {
                ic = embedded_icon();
                src = "embedded";
            }
            {
                taskinfo *ti2 = GetTaskInfo(GetCurrentTask());
                int tp = SetTaskParameters(GetCurrentTask(),
                                           (ti2 && ti2->appname) ? ti2->appname : NULL,
                                           "Rus.Library", ic,
                                           ti2 ? ti2->flags : 0);
                logmarkf("ICON: %dx%dx%d из %s, SetTaskParameters=%d",
                         ic->width, ic->height, ic->depth, src, tp);
            }
        }
        mkdirs(getenv("AT_DATA_DIR") ? getenv("AT_DATA_DIR") : AT_DEFAULT_DATA_DIR);
        exec_dir_of(G_exec_dir, sizeof(G_exec_dir));
        G_L = luaL_newstate();
        if (G_L) {
            luaL_openlibs(G_L);
            /* host.* биндинги */
            {
                static const luaL_Reg host_lib[] = {
                    { "screen_width",  l_screen_width },
                    { "screen_height", l_screen_height },
                    { "clear_screen",  l_clear_screen },
                    { "fill_area",     l_fill_area },
                    { "invert_area",   l_invert_area },
                    { "set_font",      l_set_font },
                    { "set_font_file", l_set_font_file },
                    { "font_height",   l_font_height },
                    { "draw_text",     l_draw_text },
                    { "text_height",   l_text_height },
                    { "text_width",    l_text_width },
                    { "draw_image_data", l_draw_image_data },
                    { "webp_to_png",     l_webp_to_png },
                    { "update",        l_update },
                    { "update_done",   l_update_done },
                    { "hourglass",     l_hourglass },
                    { "net_connect",   l_net_connect },
                    { "net_disconnect", l_net_disconnect },
                    { "net_status",    l_net_status },
                    { "net_ping",      l_net_ping },
                    { "sleep",         l_sleep },
                    { "time",          l_time },
                    { "set_timer",     l_set_timer },
                    { "quit",          l_quit },
                    { "open_book",     l_open_book },
                    { "open_keyboard", l_open_keyboard },
                    { "data_dir",      l_data_dir },
                    { "exec_dir",      l_exec_dir },
                    { "log",           l_log },
                    { "fs_list",       l_fs_list },
                    { "fs_mode",       l_fs_mode },
                    { "fs_mtime",      l_fs_mtime },
                    { "fs_size",       l_fs_size },
                    { "fs_mkdir",      l_fs_mkdir },
                    { "fs_rmdir",      l_fs_rmdir },
                    { "fs_remove",     l_fs_remove },
                    { "http_request",  l_http_request }, /* http.c */
                    { "db_open",       l_db_open }, /* pbdb.c — системная база */
                    { "db_query",      l_db_query },
                    { "db_exec",       l_db_exec },
                    { "db_close",      l_db_close },
                    { "current_profile", l_db_current_profile },
                    { NULL, NULL },
                };
                luaL_register(G_L, "host", host_lib);
                lua_pop(G_L, 1);
                /* метатаблица handle'ов SQLite (host.db_open) — __gc закрывает базу */
                pbdb_init(G_L);
            }
            /* package.path = <exec_dir>/lua/?.lua;<exec_dir>/?.lua;<старый> */
            lua_getglobal(G_L, "package");
            lua_getfield(G_L, -1, "path");
            {
                const char *old = lua_tostring(G_L, -1);
                char newpath[2400];
                snprintf(newpath, sizeof(newpath),
                         "%s/lua/?.lua;%s/?.lua;%s", G_exec_dir, G_exec_dir, old ? old : "");
                lua_pushstring(G_L, newpath);
                lua_setfield(G_L, -3, "path");
            }
            lua_pop(G_L, 2); /* старый path-строка + package */
            logmark("EVT_INIT: LuaJIT state + libs + host lib ok");
            /* "app = require('app')", НЕ просто require('app'): app.lua
             * объявляет local app = {} ... return app — глобали не создаёт,
             * а lua_event() ищет ГЛОБАЛЬНУЮ 'app'. До 0006 все on_event
             * молча пропускались («приложение-невидимка»: ни set_font,
             * ни draw, ни ошибок — лог сеанса 2001 и все до него). */
            if (luaL_dostring(G_L, "app = require('app')") != 0) {
                /* Текст ошибки копируем в статический буфер ДО lua_pop и
                 * показываем на экране при EVT_SHOW (см. G_bootstrap_error). */
                const char *err = lua_tostring(G_L, -1);
                snprintf(G_bootstrap_errbuf, sizeof(G_bootstrap_errbuf), "%s",
                         err ? err : "(нет текста ошибки)");
                G_bootstrap_error = G_bootstrap_errbuf;
                lua_pop(G_L, 1);
                c_log("Lua bootstrap failed: %s", G_bootstrap_errbuf);
                logmarkf("EVT_INIT: require('app') FAILED: %s", G_bootstrap_errbuf);
            } else {
                logmark("EVT_INIT: require('app') ok, глобаль 'app' выставлена");
            }
            /* Прокинуть EVT_INIT в Lua. Ошибки on_event ловит pcall:
             * LUA ERROR в журнал ruslibrary.log + текст на экране (0005). */
            lua_event(type, par1, par2);
            /* «done» пишем только по-честному: при сломанном bootstrap
             * on_event пропущен, и лог выше это уже сказал (0011). */
            if (G_bootstrap_error)
                logmark("EVT_INIT: on_event(21) пропущен — bootstrap сломан (см. выше)");
            else
                logmark("EVT_INIT: app.on_event(21) done");
        } else {
            logmark("EVT_INIT: luaL_newstate() FAILED");
        }
        break;
    case EVT_EXIT:
        logmark("EVT_EXIT: -> app.on_event, closing Lua");
        lua_event(type, par1, par2);
        if (G_L) { lua_close(G_L); G_L = NULL; }
        if (G_font) { CloseFont(G_font); G_font = NULL; }
        break;
    case EVT_SHOW:
        if (G_bootstrap_error) {
            draw_bootstrap_error(G_bootstrap_error);
            break;
        }
        logmark("EVT_SHOW: -> app.on_event");
        G_lua_error = NULL;
        lua_event(type, par1, par2);
        /* draw() упал до host.update (напр., шрифт) — вместо немого белого
         * экрана показываем текст ошибки прямо на e-ink. */
        if (G_lua_error) draw_bootstrap_error(G_lua_error);
        break;
    case EVT_FOREGROUND:
        /* Реактивация задачи (тап по иконке, «штатно»: EVT 95 + FOREGROUND
         * par1=наш gid; лог 1647 — происходит и без всякого SetActiveTask,
         * так что теория 0004 про «хвост очереди» была неверна, вызов
         * удалён как лишний). Прошивка отдаёт нам экран и ЖДЁТ перерисовки:
         * EVT_SHOW приходит один раз за жизнь процесса, поэтому после
         * реактивации никто не рисовал — белый экран с «мёртвыми» тапами.
         * Лечим: шлём в Lua повторный EVT_SHOW — app.on_event(23) = draw(). */
        if (debug_enabled()) log_task_state("foreground");
        G_lua_error = NULL;
        lua_event(type, par1, par2);
        lua_event(23, 0, 0);
        if (G_lua_error) draw_bootstrap_error(G_lua_error);
        break;
    case EVT_BACKGROUND:
        /* Home-кнопка/переключение задач: уходим в фон БЕЗ борьбы. В патче
         * 0002 мы пытались вернуть фокус здесь — получился ping-pong с
         * bookshelf/taskmgr: они не успевают дорисовать домашний экран
         * (белый экран, ввод заблокирован; лог 2026-12-06, сеанс 2565).
         * Фокус запрашиваем ровно один раз — при старте (EVT_INIT, это
         * починило «тапы не доходят»). Попутно выяснено (лог 3207, строки
         * 1-18): повторный тап по иконке на этой прошивке НЕ активирует
         * существующий процесс, а закрывает его (SUBTASKCLOSE) и запускает
         * заново — состояние между сессиями надо хранить на диске. */
        if (debug_enabled()) {
            log_task_state("background");
            log_tasks("background");
        }
        lua_event(type, par1, par2);
        break;
    case EVT_HIDE:
    case EVT_KEYPRESS:
    case EVT_KEYRELEASE:
    case EVT_POINTERDOWN:
    case EVT_POINTERUP:
    case EVT_NET_CONNECTED:
        /* glibc парсит /etc/resolv.conf один раз за процесс (glibc bug 984;
         * тот же обход в KOReader device.lua, NetworkMgr:isConnected):
         * если приложение стартовало при выключенном Wi-Fi, резолвер
         * остался без nameserver — после коннекта DNS не заработает и
         * curl вернёт «Could not resolve host». res_init() заставляет
         * перечитать конфиг. */
        res_init();
        lua_event(type, par1, par2);
        break;
    case EVT_NET_DISCONNECTED:
        lua_event(type, par1, par2);
        break;
    default:
        break;
    }
    return 0;
}

int main(int argc, char **argv)
{
    int i;
    /* Проба ABI (универсальный пакет, v14 — см. host/pbapp.sh): лаунчер
     * запускает payload с --abi-probe. Бинарь ЧУЖОГО float-ABI не доходит
     * сюда вовсе (ld.so откажется грузить библиотеки чужого ABI), свой
     * отвечает «abi-ok» и мгновенно выходит — экран и сеть не трогаются. */
    for (i = 1; i < argc; ++i)
        if (strcmp(argv[i], "--abi-probe") == 0) {
            fputs("abi-ok\n", stdout);
            return 0;
        }

    /* Диагностика "Crash" на устройстве: вехи старта + сигнальные
     * обработчики -> <папка данных>/ruslibrary.log (см. crashlog.c).
     * Файла нет вовсе = бинарь не дошёл до main() (ошибка загрузки). */
    logmark("main: enter");
    crashlog_install();
    logmark("main: crash handlers installed, calling InkViewMain");
    InkViewMain(handler);
    logmark("main: InkViewMain returned");
    return 0;
}
