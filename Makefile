# Makefile — сборка Rus.Library для PocketBook и проверка на ПК.
#
# Плагинные Lua-модули НЕ собираются (чистый Lua) — только C-хост и пакет.
#
#   make desktop-check                          # gcc -fsyntax-only на ПК (без SDK)
#   make luajit PBSDK=<путь к SDK-B288>         # LuaJIT 2.1 для ARM из исходников
#   PBSDK=<путь к SDK-B288> make pb             # кросс-компиляция хоста
#   make package PBSDK=<путь к SDK-B288>        # упаковка ruslibrary.zip
#
# Компилятор: arm-obreey-linux-gnueabi-gcc из PocketBook SDK (B288).
# Docker-образ с готовым SDK есть у форка pocketbook-coolreader — SDK можно
# не ставить на машину вообще (см. README, «Сборка»).
#
# LuaJIT: на устройстве компилятора нет — LuaJIT собирается из исходников
# (таргет `luajit`) с CC из SDK. Рабочий референс под PocketBook — сборка
# LuaJIT в koreader-base (job pocketbook), сверьте флаги ABI там.
#
# curl: линкуется статически. Готовый под PocketBook curl (8.23.0) вендорится
# форком pocketbook-coolreader (tools/docker/inputs.json) — берите оттуда
# и положите в CURL_DIR (include/ + lib/libcurl.a).

PBSDK     ?=
CROSS     := $(PBSDK)/usr/bin/arm-obreey-linux-gnueabi-
CC        := $(CROSS)gcc
SDK_INCS  := -I$(PBSDK)/usr/arm-obreey-linux-gnueabi/sysroot/usr/local/include
SDK_LIBS  := -L$(PBSDK)/usr/arm-obreey-linux-gnueabi/sysroot/usr/local/lib

APP_NAME  := ruslibrary
APP_DIR   := applications/$(APP_NAME)
DATA_DIR  := /mnt/ext1/author_today_sync

# LuaJIT рядом с проектом: make luajit клонирует и собирает (см. таргет)
LUAJIT_DIR := ../luajit-2.1
LUAJIT_INC := $(LUAJIT_DIR)/src
# LuaJIT 'make' складывает итоговый архив в src/libluajit.a
LUAJIT_A   := $(LUAJIT_DIR)/src/libluajit.a

# SQLite-амальгамация (для host/pbdb.c — системная база PocketBook):
# make sqlite скачивает и распаковывает PUBLIC DOMAIN sqlite3.c/sqlite3.h
SQLITE_URL ?= https://sqlite.org/2025/sqlite-amalgamation-3500400.zip
SQLITE_DIR ?= ../sqlite-amalgamation-3500400
SQLITE_C   := $(SQLITE_DIR)/sqlite3.c

CURL_DIR  ?= /usr/local/pocketbook-curl

CFLAGS    := -O2 -Wall -std=gnu99 \
             -DAT_DEFAULT_DATA_DIR=\"$(DATA_DIR)\" \
             -DAT_APP_DIR=\"/mnt/ext1/$(APP_DIR)\" \
             -I$(LUAJIT_INC) -I$(SQLITE_DIR) $(SDK_INCS)
LDFLAGS   := -o $(APP_NAME) \
             $(LUAJIT_A) -lm -ldl -lpthread \
             $(SDK_LIBS) -linkview -ljpeg -lpthread -lm -ldl \
             -L$(CURL_DIR)/lib -lcurl

# ------------------------------------------------------------------

.PHONY: pb package desktop-check luajit sqlite clean

pb: | $(APP_NAME)
	@test -n "$(PBSDK)" || { echo "ОШИБКА: укажите PBSDK=<путь к SDK-B288> (или используйте docker-образ из форка pocketbook-coolreader)"; exit 1; }
	@echo "OK"

$(APP_NAME): host/main.c host/http.c host/pbdb.c host/crashlog.c host/inkview_stub.h $(SQLITE_C)
	@test -n "$(PBSDK)" || { echo "ОШИБКА: укажите PBSDK=<путь к SDK-B288>"; exit 1; }
	$(CC) $(CFLAGS) host/main.c host/http.c host/pbdb.c host/crashlog.c $(SQLITE_C) $(LDFLAGS)
	@echo "OK: $(APP_NAME) собран"

# LuaJIT 2.1 для ARM: стандартная кросс-сборка LuaJIT (HOST_CC — хостовый gcc).
# ВАЖНО: ABI прошивки PocketBook — softfp; флаги под конкретный SDK сверяйте
# со сборкой LuaJIT в koreader-base (там тот же шаг для таргета pocketbook).
luajit:
	git clone --depth 1 -b v2.1 https://github.com/LuaJIT/LuaJIT.git $(LUAJIT_DIR)
	$(MAKE) -C $(LUAJIT_DIR) clean
	$(MAKE) -C $(LUAJIT_DIR) -j4 \
	        HOST_CC="gcc" \
	        CC="$(CC)" \
	        CROSS=$(CROSS) \
	        TARGET_SYS=Linux

# Пакет: applications/<имя>/ + system/bin/<имя>.app — формат, совпадающий
# с пакетами KOReader и форка кулредера (распаковка в корень /mnt/ext1).
package: $(APP_NAME)
	@rm -rf stage
	@mkdir -p stage/$(APP_DIR)/lua stage/system/bin
	cp $(APP_NAME) stage/$(APP_DIR)/
	# Весь каталог lua/ целиком — как в CI (cp -a lua/.): не только *.lua
	# и shim/, но и поставляемые шрифты FreeSans.ttf / UnifontExMono.ttf
	# (ui.lua открывает их полным путём <exec_dir>/lua/...).
	cp -a lua/. stage/$(APP_DIR)/lua/
	@if [ -f ca-cert.pem ]; then cp ca-cert.pem stage/$(APP_DIR)/; \
	else echo "ВНИМАНИЕ: нет ca-cert.pem — HTTPS будет работать без проверки цепочки (см. README)"; fi
	printf '#!/bin/sh\ncd /mnt/ext1/%s\n./%s\n' "$(APP_DIR)" "$(APP_NAME)" \
	        > stage/system/bin/$(APP_NAME).app
	chmod +x stage/system/bin/$(APP_NAME).app stage/$(APP_DIR)/$(APP_NAME)
	cd stage && zip -r ../$(APP_NAME).zip applications system
	@echo "OK: $(APP_NAME).zip — распаковать в корень /mnt/ext1"

# SQLite-амальгамация: один файл sqlite3.c (+ sqlite3.h), PUBLIC DOMAIN.
# Ничего не собираем — компилируется прямо в бинарь хоста (как LuaJIT/curl).
sqlite:
	curl -fsSL --retry 3 -o /tmp/sqlite-amalgamation.zip "$(SQLITE_URL)"
	unzip -q -o /tmp/sqlite-amalgamation.zip -d $(SQLITE_DIR)/..

# Проверка синтаксиса на ПК без PocketBook SDK: подставной inkview_stub.h,
# настоящие заголовки LuaJIT, libcurl и SQLite.
#   make desktop-check LUAJIT_INC=<src LuaJIT> CURL_INC=<include curl> [SQLITE_DIR=<амальгамация>]
desktop-check:
	gcc -fsyntax-only -std=gnu99 -Wall -DAT_HOST_DESKTOP \
	        -DAT_DEFAULT_DATA_DIR="\"$(DATA_DIR)\"" -DAT_APP_DIR="\"/mnt/ext1/$(APP_DIR)\"" \
	        -I$(LUAJIT_INC) -I$(CURL_INC) -I$(SQLITE_DIR) \
	        host/main.c host/http.c host/pbdb.c host/crashlog.c
	@echo "OK: синтаксис C-хоста корректен"

clean:
	rm -f $(APP_NAME) $(APP_NAME).zip
	rm -rf stage
