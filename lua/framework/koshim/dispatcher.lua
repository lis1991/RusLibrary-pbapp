--[[ koshim/dispatcher.lua — заглушка Dispatcher: registerAction ни на что
не влияет вне KOReader (глобальные жесты/профили). События плагина
(onOpenAuthorTodayMenu и т.п.) вызывает app.lua напрямую. ]]
return {
    registerAction = function() end,
    unregisterAction = function() end,
}
