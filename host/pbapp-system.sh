#!/bin/sh
# system/bin-вход universal-пакета Rus.Library (как system_koreader.app у
# KOReader: system/bin/koreader.app -> applications/koreader.app). Прошивка
# показывает в меню приложений и system/bin/*.app, и applications/*.app —
# оба входа ведут в один лаунчер.
exec /mnt/ext1/applications/ruslibrary.app "$@"
