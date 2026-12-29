--[[
smoke_jsonparse.lua — дымовой тест общего JSON-кодека фреймворка.

Кодек переехал из lua/modules/yandex_books/yb_json.lua в
lua/framework/jsonparse.lua (рядом с xmlparse: XML — xmlparse, JSON —
jsonparse). Проверяет на ПК (LuaJIT) контракт, на который опираются
потребители: OPDS 2 (OPDSClient), desktopreg (view.json), cookievault
(импорт cookies), ЛитРес и WB-Books, Яндекс.Книги (обёртка yb_json).

Запуск: luajit tests/smoke_jsonparse.lua
]]

local script_dir = arg[0]:match("^(.*)[/\\][^/\\]+$") or "."
local root = script_dir .. "/.."
package.path = root .. "/lua/?.lua;" .. root .. "/lua/framework/?.lua;"
    .. root .. "/lua/framework/shim/?.lua;"
    .. root .. "/lua/modules/yandex_books/?.lua;" .. package.path

local passed, failed = 0, 0
local function check(name, cond, extra)
    if cond then
        passed = passed + 1
        print("  ok  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name
            .. (extra and (" — " .. tostring(extra)) or ""))
    end
end

local jsonparse = require("jsonparse")

-- Кодек — одна таблица для всех require'ов: обёртка yb_json возвращает
-- ровно её (интерфейс decode/encode/array общий).
local yb_json = require("yb_json")
check("jsonparse: yb_json — та же таблица (обёртка совместимости)",
    yb_json == jsonparse)

-- decode: вложенность, escapes, суррогатная пара \uXXXX -> UTF-8
local doc = jsonparse.decode('{"a":[1,2.5,"х\\n\\"ы"],'
    .. '"u":"\\ud83d\\ude00","t":true,"n":null}')
check("jsonparse: decode — объект, массив, кириллица, escape",
    doc ~= nil and doc.a[1] == 1 and doc.a[2] == 2.5
        and doc.a[3] == "х\n\"ы" and doc.t == true and doc.n == nil)
check("jsonparse: decode — суррогатная пара -> UTF-8",
    doc ~= nil and doc.u == "\xF0\x9F\x98\x80")

-- encode: числа как в телах шлюзов, {} — объект, array({}) — []
check("jsonparse: encode({}) -> {}", jsonparse.encode({}) == "{}")
check("jsonparse: encode(array({})) -> []",
    jsonparse.encode(jsonparse.array({})) == "[]")
check("jsonparse: encode — целое и дробное",
    jsonparse.encode({ 7, 0.25 }) == "[7,0.25]")
check("jsonparse: encode — русский текст в кавычках с экранированием",
    jsonparse.encode('к"а') == '"к\\"а"')

-- круг decode(encode(x)) сохраняет значение
local round = jsonparse.decode(jsonparse.encode({ s = "та\xE2\x84\x96бл", n = 42 }))
check("jsonparse: encode/decode — круг сохраняет значение",
    round ~= nil and round.s == "та\xE2\x84\x96бл" and round.n == 42)

-- битый JSON: fail fast с внятной причиной, а не тихий nil
local bad, berr = jsonparse.decode('{"a":}')
check("jsonparse: битый JSON — nil и причина",
    bad == nil and type(berr) == "string" and berr ~= "")

-- desktopreg и cookievault больше не тянут модульный yb_json: фреймворк
-- обязан зависеть только от фреймворка (jsonparse в списке декодеров
-- cookies — единственный реально доступный на устройстве)
local src = io.open(root .. "/lua/framework/desktopreg.lua", "rb")
local dtext = src and src:read("*a") or ""
if src then src:close() end
check("fw: desktopreg — require jsonparse, yb_json не упоминается",
    dtext:find('require("jsonparse")', 1, true) ~= nil
        and dtext:find('require("yb_json")', 1, true) == nil)

local ok_cf, cf = pcall(require, "cookievault")
local jar = ok_cf and cf._parse_json and cf._parse_json(
    '{"cookies":[{"name":"s","value":"1","domain":".h.org","path":"/"}]}')
    or nil
check("fw: cookievault — JSON-выгрузка парсится (jsonparse в декодерах)",
    type(jar) == "table" and #jar == 1 and jar[1].name == "s"
        and jar[1].domain == ".h.org")

print(string.format("Итого: %d ok, %d fail", passed, failed))
os.exit(failed > 0 and 1 or 0)
