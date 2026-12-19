--[[
main.lua — стартовый файл модуля «Яндекс Книги» (Rus.Library).

Контракт модуля Rus.Library (см. settings.lua): возвращает дескриптор
{ name, title, init?, show }. Загрузчик ищет этот файл автоматически по
пути модуля из settings.lua; путь модуля добавлен в package.path, поэтому
внутри работают обычные require("YandexBooksMenu"), require("yb_json").

Весь код модуля — в YandexBooksMenu.lua (v2.3.1: карточка «О книге» не
закрывается по тапу на аннотации/фактах) и его файлах yb_*/YandexBooks*.
Настройки: data_dir/settings/yandex_books.lua, кукис:
data_dir/yandex_books_cookies.txt (см. YandexBooksMenu.lua).

init не нужен: сеть и настройки читаются при открытии модуля.
]]
local M = {
    name = "yandex_books",
    title = "Яндекс Книги",

    show = function()
        return require("YandexBooksMenu").show{}
    end,
}

return M
