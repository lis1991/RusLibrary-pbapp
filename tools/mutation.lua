--[[mutation.lua — мутационное тестирование: какая доля типовых дефектов
ловится набором тестов.

Метод: в каждой точке кода ВНЕ строк и комментариев по очереди применяется
одна мутация (перепутанное сравнение, логическая связка, арифметическая
операция, константа). Набор тестов запускается на копии репозитория; мутант
считается «убитым», если хоть один тест завершился с ошибкой. Выжившие
мутанты — либо эквивалентные (поведение не меняется), либо слепые зоны
тестов; их разбирают по отчёту вручную.

Запуск (из корня репозитория, luajit в PATH):
    luajit tools/mutation.lua --count                 # сколько мутантов в выборке
    luajit tools/mutation.lua --shard 0/2 &           # две копии репозитория в /tmp,
    luajit tools/mutation.lua --shard 1/2 & wait      # каждая обрабатывает свою половину
    luajit tools/mutation.lua --summarize             # сводка по всем шардам

Опции: --files a,b,c   — файлы от lua/; «путь:N» — не более N мутантов файла
                         (равномерный шаг; по умолчанию — выборка ниже);
       --tests a,b,c   — файлы тестов от корня репозитория;
       --out FILE      — куда писать результаты шарда (tsv).
]]
local root = (arg[0]:match("^(.*)[/\\][^/\\]+$") or ".") .. "/.."

local DEFAULT_FILES = {
    "framework/pb_progress.lua",
    "framework/bookshelf.lua",
    "framework/jsonparse.lua",
    "framework/xmlparse.lua",
    "modules/author_today/ATUtils.lua:150",
    "modules/author_today/AuthorTodayStorage.lua",
    "modules/author_today/author_today.lua:150",
}
-- OPDS E2E в выборку не входит: он проверяет только модуль OPDS, а время
-- каждого мутанта удваивает.
local DEFAULT_TESTS = { "tests/smoke_test.lua", "tests/property_test.lua" }
local WORKER_ROOT = "/tmp/ruslibrary-mutation"

-- ---------------------------------------------------------------- аргументы
local opts = { files = DEFAULT_FILES, tests = DEFAULT_TESTS, max = math.huge }
local mode, shard, shards, out_file = nil, 0, 1, nil
local function split_list(s)
    local t = {}
    for item in (s .. ","):gmatch("(.-),") do t[#t + 1] = item end
    return t
end
local i = 1
while i <= #arg do
    local a = arg[i]
    if a == "--count" or a == "--summarize" then mode = a
    elseif a == "--shard" then
        -- match нельзя заворачивать в assert(…, msg): вызов не в последней
        -- позиции усекается до одного значения и второй захват теряется
        local k, n_shards = arg[i + 1]:match("^(%d+)/(%d+)$")
        assert(k and n_shards, "формат --shard k/n")
        shard, shards = tonumber(k), tonumber(n_shards)
        i = i + 1
    elseif a == "--files" then opts.files = split_list(arg[i + 1]); i = i + 1
    elseif a == "--tests" then opts.tests = split_list(arg[i + 1]); i = i + 1
    elseif a == "--out" then out_file = arg[i + 1]; i = i + 1
    else error("неизвестный аргумент: " .. a) end
    i = i + 1
end

-- ------------------------------------------------- код вне строк и комментариев
-- Возвращает маску code[pos] = true для байтов, принадлежащих коду.
local function code_mask(text)
    local code, n = {}, #text
    local p = 1
    while p <= n do
        local c = text:sub(p, p)
        local long_open = (c == "[" or (c == "-" and text:sub(p + 1, p + 1) == "-"))
            and text:match("^%[(=*)%[", c == "[" and p or p + 2)
        if c == "-" and text:sub(p + 1, p + 1) == "-" and not long_open then   -- однострочный комментарий
            local e = text:find("\n", p, true)
            p = e and e or n + 1                                               -- сам \n — пробельный код
        elseif c == "-" and long_open then                                     -- длинный комментарий
            local close = "]" .. long_open .. "]"
            local e = text:find(close, p, true)
            p = e and e + #close or n + 1
        elseif c == '"' or c == "'" then                                       -- короткая строка
            local q = p + 1
            while q <= n do
                local d = text:byte(q)
                if d == 92 then q = q + 2                                      -- экранированный символ
                elseif d == text:byte(p) then break
                else q = q + 1 end
            end
            p = q + 1
        elseif c == "[" and long_open then                                     -- длинная строка
            local close = "]" .. long_open .. "]"
            local e = text:find(close, p + 2 + #long_open, true)
            p = e and e + #close or n + 1
        else
            code[p] = true
            p = p + 1
        end
    end
    return code
end

-- Операторы мутации. Словесные требуют границ слова, «0» — границ числа.
local WORD_OPS = { ["and"] = "or", ["or"] = "and", ["true"] = "false", ["false"] = "true", ["not"] = "" }
local TWO_OPS = { ["=="] = "~=", ["~="] = "==", ["<="] = "<", [">="] = ">" }
local ONE_OPS = { ["<"] = "<=", [">"] = ">=", ["+"] = "-", ["-"] = "+", ["*"] = "/", ["/"] = "*" }

-- Список мутантов файла: { pos, old, new, line }
local function find_mutants(text)
    local code = code_mask(text)
    local out, p, n = {}, 1, #text
    local function add(pos, old, new)
        out[#out + 1] = { pos = pos, old = old, new = new, line = select(2, text:sub(1, pos):gsub("\n", "")) + 1 }
    end
    local function word_boundary(a, b)
        local before, after = text:sub(a - 1, a - 1), text:sub(b + 1, b + 1)
        return not before:find("^[%w_]") and not after:find("^[%w_]")
    end
    while p <= n do
        if not code[p] then p = p + 1
        else
            local word = text:match("^%a+", p)
            local two, one = text:sub(p, p + 1), text:sub(p, p)
            if word then
                local rep = WORD_OPS[word]
                if rep and word_boundary(p, p + #word - 1) then add(p, word, rep) end
                p = p + #word
            elseif two == "==" or two == "~=" or two == "<=" or two == ">=" then
                add(p, two, TWO_OPS[two])
                p = p + 2
            elseif one == "<" or one == ">" then
                if text:sub(p + 1, p + 1) ~= "=" then add(p, one, ONE_OPS[one]) end
                p = p + 1
            elseif one == "+" or one == "-" or one == "*" or one == "/" then
                add(p, one, ONE_OPS[one])
                p = p + 1
            elseif one == "0" then
                local before, after = text:sub(p - 1, p - 1), text:sub(p + 1, p + 1)
                if not before:find("^[%w_%.]") and not after:find("^[%w_%.]") then add(p, "0", "1") end
                p = p + 1
            else
                p = p + 1
            end
        end
    end
    return out
end

local function read_file(path)
    local f = assert(io.open(path, "rb"))
    local t = f:read("*a")
    f:close()
    return t
end

-- Элемент --files: «путь» или «путь:N» — не более N мутантов файла (равномерный шаг)
local function file_and_cap(item)
    local rel, cap = item:match("^(.-):(%d+)$")
    if rel then return rel, tonumber(cap) end
    return item, math.huge
end

-- Выборка: файл → мутанты, с потолком на файл — детерминированно
local function build_sample()
    local sample = {}
    for _, item in ipairs(opts.files) do
        local rel, cap = file_and_cap(item)
        local text = read_file(root .. "/lua/" .. rel)
        local muts = find_mutants(text)
        local stride = math.max(1, math.ceil(#muts / cap))
        for k = 1, #muts, stride do
            local m = muts[k]
            sample[#sample + 1] = { file = rel, text = text, pos = m.pos, old = m.old, new = m.new, line = m.line }
        end
    end
    return sample
end

if mode == "--count" then
    local total, capped = 0, 0
    for _, item in ipairs(opts.files) do
        local rel, cap = file_and_cap(item)
        local n = #find_mutants(read_file(root .. "/lua/" .. rel))
        local taken = math.min(n, cap)
        total, capped = total + n, capped + taken
        print(string.format("%5d (в выборке %4d)  %s", n, taken, rel))
    end
    print(string.format("%5d всего, в выборке %d", total, capped))
    os.exit(0)
end

-- ------------------------------------------------------------------- шард-раннер
local function sh_quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

-- Код возврата команды (оба потока отбрасываются)
local function run(cmd)
    local f = io.popen(cmd .. " >/dev/null 2>&1; echo $?")
    local code = tonumber((f:read("*l") or ""):match("^%s*(%d+)")) or 1
    f:close()
    return code
end

if mode == "--summarize" then
    local per_file, survivors = {}, {}
    local totals = { killed = 0, syntax = 0, survived = 0 }
    local names = {}
    local p = io.popen("ls " .. sh_quote(WORKER_ROOT) .. "/results-*.tsv 2>/dev/null")
    for name in p:lines() do names[#names + 1] = name end
    p:close()
    assert(#names > 0, "нет файлов результатов в " .. WORKER_ROOT)
    for _, name in ipairs(names) do
        for line in io.lines(name) do
            local status, file, lno, mut = line:match("^(%S+)\t(%S+)\t(%d+)\t(.*)$")
            if status then
                totals[status] = totals[status] + 1
                local r = per_file[file] or { killed = 0, syntax = 0, survived = 0 }
                per_file[file] = r
                r[status] = r[status] + 1
                if status == "survived" then survivors[#survivors + 1] = string.format("%s:%s  %s", file, lno, mut) end
            end
        end
    end
    local report, files = { "Мутационное тестирование (выборка типовых дефектов)", "" }, {}
    for file in pairs(per_file) do files[#files + 1] = file end
    table.sort(files)
    for _, file in ipairs(files) do
        local r = per_file[file]
        local n = r.killed + r.syntax + r.survived
        report[#report + 1] = string.format("%5.1f%% убито  %3d/%3d (не компилируется %d, выжило %d)  %s",
            n > 0 and 100 * (r.killed + r.syntax) / n or 0, r.killed + r.syntax, n, r.syntax, r.survived, file)
    end
    local all = totals.killed + totals.syntax + totals.survived
    report[#report + 1] = string.format("ИТОГО: %.1f%% убито (%d из %d; не компилируется %d, выжило %d)",
        all > 0 and 100 * (totals.killed + totals.syntax) / all or 0, totals.killed + totals.syntax, all,
        totals.syntax, totals.survived)
    report[#report + 1] = ""
    report[#report + 1] = "Выжившие мутанты (разобрать: эквивалентный или слепая зона тестов):"
    table.sort(survivors)
    for _, s in ipairs(survivors) do report[#report + 1] = s end
    local text = table.concat(report, "\n") .. "\n"
    io.write(text)
    local f = io.open(root .. "/tools/mutation-report.txt", "w")
    if f then f:write(text); f:close() end
    os.exit(0)
end

-- --shard k/n: копия репозитория, baseline, затем свои мутанты
local sample = build_sample()
local mine = {}
for k, m in ipairs(sample) do
    if (k - 1) % shards == shard then mine[#mine + 1] = m end
end
local dir = WORKER_ROOT .. "/w" .. shard
assert(run(("rm -rf %s && mkdir -p %s && tar -C %s --exclude=.git --exclude=%s -cf - . | tar -C %s -xf -")
    :format(sh_quote(dir), sh_quote(dir), sh_quote(root), sh_quote(WORKER_ROOT), sh_quote(dir))) == 0, "копия не создана")

-- Тесты на копии: код возврата 0 у всех = успех. Каждому запуску — свой
-- TMPDIR: тесты оставляют в нём файлы, и остатки предыдущего мутанта
-- не должны влиять на следующего
local function tests_pass(tmp_dir)
    for _, t in ipairs(opts.tests) do
        if run(("mkdir -p %s && cd %s && TMPDIR=%s timeout 180 luajit %s >/dev/null")
            :format(sh_quote(tmp_dir), sh_quote(dir), sh_quote(tmp_dir), t)) ~= 0 then
            return false, t
        end
    end
    return true
end

local function fresh_tmp(name)
    local tmp = dir .. "/tmp_" .. name
    os.execute("rm -rf " .. sh_quote(tmp) .. " && mkdir -p " .. sh_quote(tmp))
    return tmp
end

local ok, which = tests_pass(fresh_tmp("baseline"))
assert(ok, "baseline не проходит: " .. tostring(which))

local results = {}
local killed, survived = 0, 0
for n, m in ipairs(mine) do
    local mutated = m.text:sub(1, m.pos - 1) .. m.new .. m.text:sub(m.pos + #m.old)
    local path = dir .. "/lua/" .. m.file
    local f = assert(io.open(path, "wb"))
    f:write(mutated)
    f:close()
    local mut = m.old .. " → " .. (m.new == "" and "(удалён)" or m.new)
    -- компилируется ли мутант (loadfile только компилирует, не выполняет)
    local compiles = loadfile(path) ~= nil
    local status
    if not compiles then status = "syntax"
    else
        local pass = tests_pass(fresh_tmp("m" .. n))
        status = pass and "survived" or "killed"
    end
    os.execute("rm -rf " .. sh_quote(dir .. "/tmp_m" .. n))
    results[#results + 1] = string.format("%s\t%s\t%d\t%s", status, m.file, m.line, mut)
    if status == "survived" then survived = survived + 1 else killed = killed + 1 end
    if n % 25 == 0 then io.stderr:write(string.format("  [%d/%d] убито %d, выжило %d\n", n, #mine, killed, survived)) end
end
-- вернуть копии исходные файлы
for _, item in ipairs(opts.files) do
    local rel = file_and_cap(item)
    local src, dst = io.open(root .. "/lua/" .. rel, "rb"), io.open(dir .. "/lua/" .. rel, "wb")
    dst:write(src:read("*a")); src:close(); dst:close()
end
local out = out_file or (WORKER_ROOT .. "/results-" .. shard .. ".tsv")
local f = assert(io.open(out, "w"))
f:write(table.concat(results, "\n"), "\n")
f:close()
io.stderr:write(string.format("шард %d/%d: %d мутантов, убито %d, выжило %d → %s\n", shard, shards, #mine, killed, survived, out))
