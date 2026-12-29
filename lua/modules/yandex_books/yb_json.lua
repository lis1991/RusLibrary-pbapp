--[[
yb_json.lua — обёртка совместимости. Сам JSON-кодек переехал во
framework/jsonparse.lua (рядом с xmlparse): им пользуются OPDS 2,
desktopreg, cookievault, ЛитРес и WB-Books, а кодек не может жить в
одном из модулей-потребителей. Файл оставлен, чтобы все прежние
require("yb_json") внутри модуля Яндекс.Книг продолжали работать:
интерфейс (decode/encode/array) тот же — это одна и та же таблица.
]]
return require("jsonparse")
