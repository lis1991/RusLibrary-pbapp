#!/bin/sh
# Лаунчер универсального пакета Rus.Library (v14): ОДИН .app на любые
# PocketBook. Прошивки двух несовместимых float-ABI (softfp — большинство
# устройств, hardfloat — новейшие), поэтому C-хост собирается ДВАЖДЫ, оба
# payload лежат ВНУТРИ applications/ruslibrary/ рядом с lua/:
#   applications/ruslibrary/ruslibrary-softfp
#   applications/ruslibrary/ruslibrary-hardfloat
# Выбор — пробным запуском с --abi-probe: бинарь чужого ABI не доходит до
# main() вовсе (ld.so отказывается грузить библиотеки чужой float-ABI и
# завершается с ошибкой), свой мгновенно отвечает «abi-ok» — его и exec.
# Приём «один app — два payload» как у YBX и pbchess; у KOReader иначе —
# по ZIP на каждое ABI (jobs pocketbook / pocketbookhf, .ci/build_jobs.yml).
#
# Путь фиксирован, как у KOReader (UNPACK_DIR=/mnt/ext1): пакет ставится в
# корень накопителя, каталог Lua C-хост находит через exec_dir (exec_dir_of
# в host/main.c: сначала старое правило, если каталога нет — dirname(exe)).

APP_DIR="/mnt/ext1/applications/ruslibrary"

if [ -x "$APP_DIR/ruslibrary-softfp" ] || [ -x "$APP_DIR/ruslibrary-hardfloat" ]; then
    for abi in softfp hardfloat; do
        P="$APP_DIR/ruslibrary-$abi"
        if [ -x "$P" ] && "$P" --abi-probe >/dev/null 2>&1; then
            exec "$P" "$@"
        fi
    done
    # Ни один payload не прошёл пробу (битый файл/неполная установка):
    # запускаем softfp как «большинство устройств» — честная диагностика
    # уйдёт в ruslibrary.log (вехи crashlog, «файла нет = ошибка загрузки»).
    exec "$APP_DIR/ruslibrary-softfp" "$@"
fi

# Старая раскладка сборки из Makefile: одиночный бинарь рядом с lua/
# (applications/ruslibrary/ruslibrary).
exec "$APP_DIR/ruslibrary" "$@"
