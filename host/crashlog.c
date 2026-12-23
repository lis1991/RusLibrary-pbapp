/*
 * crashlog.c — ОБЩИЙ журнал приложения: <папка данных>/ruslibrary.log
 * (по умолчанию /mnt/ext1/ruslibrary/ruslibrary.log).
 *
 * Раньше журналов было два и в разных местах: /mnt/ext1/atsync-crash.log
 * (вехи старта, CRASH, подробный режим debug) и <data_dir>/at_sync.log
 * (строки host.log из Lua). Теперь всё пишется в ОДИН файл ruslibrary.log в
 * папке данных: вехи старта (logmark), "CRASH: signal…", подробный
 * debug-лог событий и строки host.log из Lua.
 *
 * Зачем журнал: на устройстве stderr приложения никуда не пишется, а
 * прошивка при падении показывает только «Crash». По файлу видно:
 *   - файла нет вовсе          -> бинарь не дошёл до main(): ошибка загрузки
 *                                 (нет библиотеки/символа или не та ABI —
 *                                 попробовать сборку другой цели: softfp/hardfloat);
 *   - есть вехи до N, нет N+1  -> падение между ними;
 *   - строка "CRASH: signal…"  -> segfault/abort в нашем коде: последняя
 *                                 веха покажет место.
 *   - "require('app') FAILED: <текст>" — ошибка Lua-инициализации; тот же
 *                                 текст выводится и на экран устройства.
 *
 * Папка данных создаётся при необходимости (mkdir), файл ведётся append-ом
 * через open/write/close (без stdio-буферов), чтобы журнал сохранялся даже
 * при падении. При старте журнал больше ~1 МБ обрезается: append-ный файл
 * иначе растёт бесконечно.
 */
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifndef AT_DEFAULT_DATA_DIR
#define AT_DEFAULT_DATA_DIR "/mnt/ext1/ruslibrary"
#endif
#ifndef RUSLIBRARY_LOG_NAME
#define RUSLIBRARY_LOG_NAME "ruslibrary.log"
#endif
#define RUSLIBRARY_LOG_CAP (1024L * 1024L) /* обрезать журнал, если он больше */

/* Кэш полного пути: заполняется в crashlog_install() ДО любых событий,
 * обработчик сигналов и host.log пользуются только готовой строкой. */
static char g_log_path[1200] = {0};

/* Полный путь общего журнала (используется и main.c: host.log). */
const char *crashlog_path(void)
{
    return g_log_path[0] ? g_log_path : RUSLIBRARY_LOG_NAME;
}

static void build_log_path(void)
{
    const char *dir = getenv("AT_DATA_DIR");
    if (!dir || !dir[0]) dir = AT_DEFAULT_DATA_DIR;
    mkdir(dir, 0755); /* EEXIST, если папка уже есть — не важно */
    snprintf(g_log_path, sizeof(g_log_path), "%s/%s", dir, RUSLIBRARY_LOG_NAME);
}

static void cap_log_size(void)
{
    struct stat st;
    if (stat(g_log_path, &st) != 0 || st.st_size <= RUSLIBRARY_LOG_CAP) return;
    int fd = open(g_log_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) close(fd);
}

static void wl(int fd, const char *s)
{
    size_t n = strlen(s);
    if (n) { ssize_t r = write(fd, s, n); (void)r; }
}

static void crash_sig(int sig, siginfo_t *si, void *uc)
{
    (void)uc;
    int fd = open(crashlog_path(), O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        char buf[128];
        /* snprintf на простых форматах без float — практика отладочных
         * логов; backtrace() в обработчике не используем (malloc). */
        int n = snprintf(buf, sizeof(buf), "CRASH: signal %d, addr %p\n",
                         sig, si ? si->si_addr : NULL);
        if (n > 0) { ssize_t r = write(fd, buf, (size_t)n); (void)r; }
        close(fd);
    }
    _exit(128 + sig);
}

void crashlog_install(void)
{
    build_log_path();
    cap_log_size();
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = crash_sig;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGBUS,  &sa, NULL);
    sigaction(SIGILL,  &sa, NULL);
    sigaction(SIGFPE,  &sa, NULL);
    sigaction(SIGABRT, &sa, NULL);
}

void logmark(const char *msg)
{
    int fd = open(crashlog_path(), O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    wl(fd, msg);
    wl(fd, "\n");
    close(fd);
}

/* То же, но с форматированием: logmarkf("require failed: %s", err) */
void logmarkf(const char *fmt, ...)
{
    char buf[1024];
    va_list ap;

    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    logmark(buf);
}
