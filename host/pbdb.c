/*
 * pbdb.c — биндинг SQLite3 для LuaJIT: доступ к системной базе PocketBook
 * /mnt/ext1/system/explorer-3/explorer-3.db (таблица books_settings —
 * прогресс чтения, который пишут системная читалка и KOReader-плагин
 * pocketbooktools). Контракт обмена — SYNC_SPEC.md:
 *   позиция книги переносится между рендерами как ДОЛЯ cpage/npage,
 *   штамп свежести — opentime (unix-секунды).
 *
 * SQLite линкуется статически: амальгамация sqlite3.c (см. Makefile,
 * таргет sqlite; в CI — шаг "Download SQLite amalgamation").
 * SQLITE_OPEN_READWRITE без CREATE: базу создаёт прошивка, её отсутствие —
 * ошибка (нет доступа к /mnt/ext1/system) — Lua-сторона гасит это pcall'ом.
 *
 * API (регистрируется в main.c внутри таблицы "host"):
 *   host.db_open(path[, busy_timeout_ms]) -> handle | nil, errmsg
 *       SQLITE_OPEN_READWRITE; busy_timeout по умолчанию 2000 мс — в базу
 *       параллельно пишут explorer и читалки (см. SYNC_SPEC.md п.1).
 *   host.db_query(handle, sql, ...параметры) -> { {col1, col2, ...}, ... } | nil, errmsg
 *       INTEGER возвращаются числом (int64 -> double: точность до 2^53,
 *       bookid/opentime/cpage укладываются); NULL -> nil.
 *   host.db_exec(handle, sql, ...параметры) -> изменено_строк | nil, errmsg
 *       sqlite3_changes() — по нему Lua решает UPDATE-или-INSERT (SYNC_SPEC п.4).
 *   host.db_close(handle)
 *   host.current_profile() -> имя_профиля | nil
 *       inkview GetCurrentProfile() через dlsym (как iv_sleep/OpenBook в
 *       main.c): на прошивке без символа вернёт nil — Lua возьмёт profileid=1.
 *
 * Все параметры SQL биндятся (никаких конкатенаций путей/имён файлов).
 * Значения с дробной частью биндятся double, целые — int64.
 */

/* RTLD_DEFAULT в dlfcn.h объявлен безусловно только в свежих glibc (2.34+);
 * в тулчейне PocketBook (glibc 2.9) он спрятан под __USE_GNU, поэтому
 * _GNU_SOURCE должен быть определён ДО первого системного #include. */
#define _GNU_SOURCE

#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>

#include <sqlite3.h>
#include <lua.h>
#include <lauxlib.h>

#ifdef AT_HOST_DESKTOP
#include "inkview_stub.h" /* только для gcc -fsyntax-only / тестов на ПК */
#else
#include <inkview.h>
#endif

#define PBDB_HANDLE "PBDB.handle"

static sqlite3 **pbdb_to_db(lua_State *L, int index)
{
    sqlite3 **db = luaL_checkudata(L, index, PBDB_HANDLE);
    if (!*db)
        luaL_error(L, "host.db: соединение уже закрыто");
    return db;
}

/* биндим параметры: стек 1 = handle, 2 = SQL, 3.. = параметры */
static int pbdb_bind(lua_State *L, sqlite3_stmt *stmt)
{
    int n = lua_gettop(L), i;
    for (i = 3; i <= n; i++) {
        int pos = i - 2; /* параметры с 1 */
        switch (lua_type(L, i)) {
        case LUA_TNIL:
            sqlite3_bind_null(stmt, pos);
            break;
        case LUA_TNUMBER: {
            double v = lua_tonumber(L, i);
            /* целое — int64 (bookid может быть большим), дробное — double */
            if (v == (double)(long long)v && v >= -9.0e15 && v <= 9.0e15)
                sqlite3_bind_int64(stmt, pos, (sqlite3_int64)v);
            else
                sqlite3_bind_double(stmt, pos, v);
            break;
        }
        case LUA_TSTRING: {
            size_t len = 0;
            const char *s = lua_tolstring(L, i, &len);
            sqlite3_bind_text(stmt, pos, s, (int)len, SQLITE_TRANSIENT);
            break;
        }
        default:
            return luaL_error(L, "host.db: параметр %d — неподдерживаемый тип %s",
                              pos, lua_typename(L, lua_type(L, i)));
        }
    }
    return 0;
}

/* значение колонки -> Lua (позиционная колонка таблицы-строки) */
static void pbdb_push_column(lua_State *L, sqlite3_stmt *stmt, int col)
{
    switch (sqlite3_column_type(stmt, col)) {
    case SQLITE_INTEGER:
        /* int64 -> double: точность до 2^53 (bookid/opentime/cpage — ок) */
        lua_pushnumber(L, (double)sqlite3_column_int64(stmt, col));
        break;
    case SQLITE_FLOAT:
        lua_pushnumber(L, sqlite3_column_double(stmt, col));
        break;
    case SQLITE_TEXT: {
        const unsigned char *s = sqlite3_column_text(stmt, col);
        lua_pushstring(L, s ? (const char *)s : "");
        break;
    }
    case SQLITE_BLOB: {
        const void *b = sqlite3_column_blob(stmt, col);
        int size = sqlite3_column_bytes(stmt, col);
        lua_pushlstring(L, b ? (const char *)b : "", size > 0 ? (size_t)size : 0);
        break;
    }
    default: /* SQLITE_NULL и прочее */
        lua_pushnil(L);
        break;
    }
}

/* host.db_open(path[, busy_timeout_ms]) -> handle | nil, errmsg */
int l_db_open(lua_State *L)
{
    const char *path = luaL_checkstring(L, 1);
    int busy = (int)luaL_optinteger(L, 2, 2000);
    sqlite3 *db = NULL;

    if (sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, NULL)
        != SQLITE_OK) {
        const char *msg = db ? sqlite3_errmsg(db) : "sqlite3_open_v2 failed";
        lua_pushnil(L);
        lua_pushstring(L, msg);
        if (db)
            sqlite3_close(db);
        return 2;
    }
    sqlite3_busy_timeout(db, busy);

    sqlite3 **ud = lua_newuserdata(L, sizeof(*ud));
    *ud = db;
    luaL_getmetatable(L, PBDB_HANDLE);
    lua_setmetatable(L, -2);
    return 1;
}

/* host.db_query(handle, sql, ...параметры) -> { {col1, ...}, ... } | nil, errmsg */
int l_db_query(lua_State *L)
{
    sqlite3 **dbp = pbdb_to_db(L, 1);
    const char *sql = luaL_checkstring(L, 2);
    sqlite3_stmt *stmt = NULL;
    int rows_index;

    if (sqlite3_prepare_v2(*dbp, sql, -1, &stmt, NULL) != SQLITE_OK) {
        lua_pushnil(L);
        lua_pushstring(L, sqlite3_errmsg(*dbp));
        return 2;
    }
    pbdb_bind(L, stmt);

    lua_newtable(L);
    rows_index = lua_gettop(L);
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        int cols = sqlite3_column_count(stmt), c;
        lua_newtable(L);
        for (c = 0; c < cols; c++) {
            pbdb_push_column(L, stmt, c);
            lua_rawseti(L, -2, c + 1);
        }
        lua_rawseti(L, rows_index, (int)lua_objlen(L, rows_index) + 1);
    }
    {
        int rc = sqlite3_finalize(stmt);
        if (rc != SQLITE_OK) {
            lua_pushnil(L);
            lua_pushstring(L, sqlite3_errmsg(*dbp));
            return 2;
        }
    }
    return 1;
}

/* host.db_exec(handle, sql, ...параметры) -> изменено_строк | nil, errmsg */
int l_db_exec(lua_State *L)
{
    sqlite3 **dbp = pbdb_to_db(L, 1);
    const char *sql = luaL_checkstring(L, 2);
    sqlite3_stmt *stmt = NULL;
    int rc;

    if (sqlite3_prepare_v2(*dbp, sql, -1, &stmt, NULL) != SQLITE_OK) {
        lua_pushnil(L);
        lua_pushstring(L, sqlite3_errmsg(*dbp));
        return 2;
    }
    pbdb_bind(L, stmt);
    rc = sqlite3_step(stmt);
    sqlite3_finalize(stmt);
    if (rc != SQLITE_DONE && rc != SQLITE_ROW) {
        lua_pushnil(L);
        lua_pushstring(L, sqlite3_errmsg(*dbp));
        return 2;
    }
    lua_pushinteger(L, sqlite3_changes(*dbp));
    return 1;
}

/* host.db_close(handle) */
int l_db_close(lua_State *L)
{
    sqlite3 **dbp = luaL_checkudata(L, 1, PBDB_HANDLE);
    if (*dbp) {
        sqlite3_close_v2(*dbp);
        *dbp = NULL;
    }
    return 0;
}

static int pbdb_gc(lua_State *L)
{
    sqlite3 **dbp = luaL_checkudata(L, 1, PBDB_HANDLE);
    if (*dbp) {
        sqlite3_close_v2(*dbp);
        *dbp = NULL;
    }
    return 0;
}

/* host.current_profile() -> имя_профиля | nil (dlsym, как iv_sleep/OpenBook) */
int l_db_current_profile(lua_State *L)
{
    typedef char *(*get_profile_t)(void);
    static get_profile_t fn = NULL;
    static int resolved = 0;
    char *name;

    if (!resolved) {
        resolved = 1;
        fn = (get_profile_t)dlsym(RTLD_DEFAULT, "GetCurrentProfile");
    }
    if (!fn) {
        lua_pushnil(L);
        return 1;
    }
    name = fn();
    if (name && name[0])
        lua_pushstring(L, name);
    else
        lua_pushnil(L);
    return 1;
}

/* метатаблица handle'а (__gc закрывает соединение). Вызывается один раз
 * из main.c (до luaL_register("host", ...)) и из тестового драйвера. */
void pbdb_init(lua_State *L)
{
    luaL_newmetatable(L, PBDB_HANDLE);
    lua_pushcfunction(L, pbdb_gc);
    lua_setfield(L, -2, "__gc");
    lua_pop(L, 1);
}
