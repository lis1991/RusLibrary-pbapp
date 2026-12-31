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
DATA_DIR  := /mnt/ext1/ruslibrary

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

# libwebp (декод WebP для обложек/картинок — прошивка webp не берёт):
# make webp скачивает исходники, копирует заглушку config.h и компилирует
# ТОЛЬКО декод-сабсет (src/dec + src/dsp/src/utils без кодировщиков)
# прямо в бинарь хоста, как sqlite. host/webp_conv.c зовёт его API.
WEBP_URL  ?= https://github.com/webmproject/libwebp/archive/refs/tags/v1.5.0.tar.gz
WEBP_DIR  ?= ../libwebp-1.5.0
# Энкодерные файлы (enc*, lossless_enc*, cost*, ssim* и в utils
# bit_writer/huffman_encode/quant_levels) декодеру не нужны — они дали бы
# сотни КБ впустую. NEON/SSE/MIPS-варианты компилируются сами: без
# соответствующих флагов компилятора эти файлы пустые. Фильтр по BASENAME
# (filter-out с одним %; несколько % в шаблонах make не поддерживает),
# затем возврат полного пути через addprefix.
WEBP_DSP_BASE := $(notdir $(wildcard $(WEBP_DIR)/src/dsp/*.c))
WEBP_DSP      := $(addprefix $(WEBP_DIR)/src/dsp/,$(filter-out enc.c enc_%.c lossless_enc%.c ssim%.c cost%.c,$(WEBP_DSP_BASE)))
WEBP_UTL_BASE := $(notdir $(wildcard $(WEBP_DIR)/src/utils/*.c))
WEBP_UTL      := $(addprefix $(WEBP_DIR)/src/utils/,$(filter-out bit_writer%.c huffman_encode%.c quant_levels_utils%.c,$(WEBP_UTL_BASE)))
WEBP_C        := $(wildcard $(WEBP_DIR)/src/dec/*.c) $(WEBP_DSP) $(WEBP_UTL)

CURL_DIR  ?= /usr/local/pocketbook-curl

# SQLite: база прошивки содержит FTS5-таблицу search (CREATE VIRTUAL TABLE
# … USING fts5), а триггеры trigger_on_insert/delete_books_impl пишут в неё
# при каждой вставке/удалении книги. Без FTS5 в нашей сборке INSERT в books_impl
# падает «no such module: fts5» — прописка книги (pb_progress.ensureBook) и
# чистка (forgetBook) на устройстве не работали никогда (журнал 29.12,
# «INSERT books_impl failed», книга 685263). Проверяется tests/pbdb_real_test.lua.
SQLITE_DEFS := -DSQLITE_ENABLE_FTS5

CFLAGS    := -O2 -Wall -std=gnu99 $(SQLITE_DEFS) \
             -DAT_DEFAULT_DATA_DIR=\"$(DATA_DIR)\" \
             -DAT_APP_DIR=\"/mnt/ext1/$(APP_DIR)\" \
             -I$(LUAJIT_INC) -I$(SQLITE_DIR) \
             -I$(WEBP_DIR) -I$(WEBP_DIR)/src $(SDK_INCS)
LDFLAGS   := -o $(APP_NAME) \
             $(LUAJIT_A) -lm -ldl -lpthread \
             $(SDK_LIBS) -linkview -ljpeg -lpthread -lm -ldl \
             -L$(CURL_DIR)/lib -lcurl

# ------------------------------------------------------------------

.PHONY: pb package desktop-check pbdb-host-test luajit sqlite webp clean

pb: | $(APP_NAME)
	@test -n "$(PBSDK)" || { echo "ОШИБКА: укажите PBSDK=<путь к SDK-B288> (или используйте docker-образ из форка pocketbook-coolreader)"; exit 1; }
	@test -f "$(WEBP_DIR)/src/webp/config.h" || { echo "ОШИБКА: нет libwebp — сначала 'make webp' (декод WebP для обложек)"; exit 1; }
	@echo "OK"

$(APP_NAME): host/main.c host/http.c host/pbdb.c host/crashlog.c host/webp_conv.c \
             host/inkview_stub.h $(SQLITE_C) $(WEBP_C)
	@test -n "$(PBSDK)" || { echo "ОШИБКА: укажите PBSDK=<путь к SDK-B288>"; exit 1; }
	@test -f "$(WEBP_DIR)/src/dec/webp_dec.c" || { echo "ОШИБКА: нет libwebp — сначала 'make webp' (декод WebP для обложек)"; exit 1; }
	$(CC) $(CFLAGS) host/main.c host/http.c host/pbdb.c host/crashlog.c \
	host/webp_conv.c $(WEBP_C) $(SQLITE_C) $(LDFLAGS)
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

# Пакет: applications/<имя>/ — раскладка приложений PocketBook
# (распаковка в корень /mnt/ext1).
# v14: вход applications/<имя>.app — ЛАУНЧЕР (host/pbapp.sh), который
# выбирает payload по float-ABI (ruslibrary-softfp / ruslibrary-hardfloat,
# пробный запуск --abi-probe). Локальная сборка даёт один бинарь
# (SDK-B288 — softfp) — launcher работает и с ним, и с универсальным
# набором из CI.
# system/bin/<имя>.app убран (v15): второй вход на прошивке 6.x — лишний
# дубль в меню приложений; плитке десктопа (view.json) и запуску он не
# нужен (плитка пускает applications/ruslibrary.app напрямую). На прошивках
# БЕЗ view.json (нет плиточного десктопа) вход создаёт сам desktopreg при
# первом запуске приложения (lua/framework/desktopreg.lua).
package: $(APP_NAME)
	@rm -rf stage
	@mkdir -p stage/$(APP_DIR)/lua
	cp $(APP_NAME) stage/$(APP_DIR)/
	cp host/pbapp.sh stage/applications/$(APP_NAME).app
	# Весь каталог lua/ целиком — как в CI (cp -a lua/.): не только *.lua
	# и shim/, но и поставляемые шрифты FreeSans.ttf / UnifontExMono.ttf
	# (ui.lua открывает их полным путём <exec_dir>/lua/...).
	cp -a lua/. stage/$(APP_DIR)/lua/
	@if [ -f ca-cert.pem ]; then cp ca-cert.pem stage/$(APP_DIR)/; \
	else echo "ВНИМАНИЕ: нет ca-cert.pem — HTTPS будет работать без проверки цепочки (см. README)"; fi
	# Иконка задачи рядом с бинарем (как в CI-упаковке): main.c грузит её
	# на EVT_INIT через LoadBitmap(); без файла работает встроенный fallback.
	@if [ -f assets/icon.bmp ]; then cp assets/icon.bmp stage/$(APP_DIR)/icon.bmp; \
	else echo "ВНИМАНИЕ: нет assets/icon.bmp — задача останется без иконки (есть встроенный fallback)"; fi
	# Иконки рабочего стола: icon_focused.bmp — инвертированный вариант
	# (view.json: focused_icon; без него прошивка при тапе моргнёт дефолтом).
	@if [ -f assets/icon_focused.bmp ]; then cp assets/icon_focused.bmp stage/$(APP_DIR)/icon_focused.bmp; \
	else echo "ВНИМАНИЕ: нет assets/icon_focused.bmp — плитка десктопа при тапе покажет дефолт"; fi
	# CRLF-гвард: sh-скрипты пакета прошивка исполняет только с LF
	# (shebang «#!/bin/sh^M» не находится — приложение не стартует).
	# Ловим заражение ещё на сборке (Windows-копия без пере-чекейта
	# после .gitattributes), а не на устройстве. grep -I пропускает
	# бинари (payload, .bmp).
	@cr=$$(grep -rIl -e "$$(printf '\r')" stage 2>/dev/null | head -1); \
	if [ -n "$$cr" ]; then \
	  echo "ОШИБКА: CRLF в $${cr} — упаковка прервана (прошивка исполняет sh только с LF; см. .gitattributes)"; \
	  exit 1; \
	fi
	chmod +x stage/applications/$(APP_NAME).app stage/$(APP_DIR)/$(APP_NAME)
	cd stage && zip -r ../$(APP_NAME).zip applications
	@echo "OK: $(APP_NAME).zip — распаковать в корень /mnt/ext1"

# SQLite-амальгамация: один файл sqlite3.c (+ sqlite3.h), PUBLIC DOMAIN.
# Ничего не собираем — компилируется прямо в бинарь хоста (как LuaJIT/curl).
sqlite:
	curl -fsSL --retry 3 -o /tmp/sqlite-amalgamation.zip "$(SQLITE_URL)"
	unzip -q -o /tmp/sqlite-amalgamation.zip -d $(SQLITE_DIR)/..

# libwebp: релизный тарбол 1.5.0; собираем только декод (см. WEBP_C выше).
# Репозиторий libwebp не содержит config.h (его генерирует configure) —
# копируем заглушку host/webp_config.h: все фичи-макросы опциональны,
# дефолт — портируемый C без SIMD (NEON/SSE включаются компилятором сами).
webp:
	curl -fsSL --retry 3 -o /tmp/libwebp.tgz "$(WEBP_URL)"
	rm -rf $(WEBP_DIR) && mkdir -p $(WEBP_DIR)
	tar -xzf /tmp/libwebp.tgz -C $(WEBP_DIR) --strip-components=1
	cp host/webp_config.h $(WEBP_DIR)/src/webp/config.h
	test -f $(WEBP_DIR)/src/dec/webp_dec.c
	test -f $(WEBP_DIR)/src/webp/config.h

# Проверка синтаксиса на ПК без PocketBook SDK: подставной inkview_stub.h,
# настоящие заголовки LuaJIT, libcurl и SQLite.
#   make desktop-check LUAJIT_INC=<src LuaJIT> CURL_INC=<include curl> [SQLITE_DIR=<амальгамация>]
desktop-check:
	gcc -fsyntax-only -std=gnu99 -Wall -DAT_HOST_DESKTOP \
	-DAT_DEFAULT_DATA_DIR="\"$(DATA_DIR)\"" -DAT_APP_DIR="\"/mnt/ext1/$(APP_DIR)\"" \
	-I$(LUAJIT_INC) -I$(CURL_INC) -I$(SQLITE_DIR) \
	-I$(WEBP_DIR) -I$(WEBP_DIR)/src \
	host/main.c host/http.c host/pbdb.c host/crashlog.c host/webp_conv.c
	@echo "OK: синтаксис C-хоста корректен"

# Драйвер проверки SQL против РЕАЛЬНОЙ базы устройства: настоящий host/pbdb.c
# и SQLite, собранная с ТЕМИ ЖЕ define'ами, что и для устройства
# ($(SQLITE_DEFS)), тест-сценарий tests/pbdb_real_test.lua. Репозиторий базу
# не содержит (личные данные) — нужен файл в PB_DB; тест работает с копией.
#   make pbdb-host-test LUAJIT_INC=<src LuaJIT> SQLITE_DIR=<амальгамация>
#   PB_DB=/tmp/explorer-3.db build/pbdb-host-test tests/pbdb_real_test.lua
pbdb-host-test:
	mkdir -p build
	gcc -O2 -w $(SQLITE_DEFS) -c -o build/sqlite3.o $(SQLITE_DIR)/sqlite3.c
	gcc -O2 -std=gnu99 -Wall -Wextra -DAT_HOST_DESKTOP -I$(LUAJIT_INC) -I$(SQLITE_DIR) -Ihost \
	tests/pbdb_host_test.c host/pbdb.c build/sqlite3.o $(LUAJIT_INC)/libluajit.a \
	-lm -ldl -lpthread -o build/pbdb-host-test

clean:
	rm -f $(APP_NAME) $(APP_NAME).zip
	rm -rf stage build
