/* pbdb_host_test.c — драйвер проверки SQL синхронизации прогресса против
 * РЕАЛЬНОЙ базы устройства (tests/pbdb_real_test.lua): настоящий host/pbdb.c
 * (биндинг параметров, чтение колонок, текст ошибки SQLite) и настоящая
 * SQLite — на копии explorer-3.db. На устройстве эти же функции регистрирует
 * main.c в таблице host.
 *
 * Сборка и запуск — см. «pbdb-host-test» в Makefile.
 */
#include <stdio.h>
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"

int l_db_open(lua_State *L);
int l_db_query(lua_State *L);
int l_db_exec(lua_State *L);
int l_db_close(lua_State *L);
int l_db_current_profile(lua_State *L);
void pbdb_init(lua_State *L);

int main(int argc, char **argv)
{
    lua_State *L;
    int i, rc;

    if (argc < 2) {
        fprintf(stderr, "использование: %s tests/pbdb_real_test.lua\n", argv[0]);
        return 2;
    }
    L = luaL_newstate();
    if (!L)
        return 2;
    luaL_openlibs(L);
    pbdb_init(L);

    lua_newtable(L);
    lua_pushcfunction(L, l_db_open);            lua_setfield(L, -2, "db_open");
    lua_pushcfunction(L, l_db_query);           lua_setfield(L, -2, "db_query");
    lua_pushcfunction(L, l_db_exec);            lua_setfield(L, -2, "db_exec");
    lua_pushcfunction(L, l_db_close);           lua_setfield(L, -2, "db_close");
    lua_pushcfunction(L, l_db_current_profile); lua_setfield(L, -2, "current_profile");
    lua_setglobal(L, "pbdb_host");

    /* arg — как у скрипта luajit: arg[0] = скрипт, arg[1..] = остальные */
    lua_newtable(L);
    for (i = 1; i < argc; i++) {
        lua_pushstring(L, argv[i]);
        lua_rawseti(L, -2, i - 1);
    }
    lua_setglobal(L, "arg");

    rc = luaL_dofile(L, argv[1]);
    if (rc) {
        fprintf(stderr, "%s\n", lua_tostring(L, -1) ? lua_tostring(L, -1) : "ошибка без текста");
        lua_pop(L, 1);
    }
    lua_close(L);
    return rc ? 1 : 0;
}
