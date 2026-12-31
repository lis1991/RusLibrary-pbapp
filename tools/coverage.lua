--[[coverage.lua — покрытие строк Lua-кода Rus.Library наборами тестов.

Запуск (из корня репозитория):
    luajit tools/coverage.lua            # smoke + property
    luajit tools/coverage.lua --all      # + opds_e2e (нужны python3 и curl)

Считает строки, которые хотя бы раз выполнялись (хук «line» отладчика),
отдельно по файлам lua/. «Исполнимые» строки — приблизительно: непустые
строки вне блоков-комментариев, не начинающиеся с «--». Точности ради
в отчёт попадают и списки непокрытых строк (tools/coverage-report.txt) —
по ним видно, какие ветки тесты не выполняют.
]]
local root = (arg[0]:match("^(.*)[/\\][^/\\]+$") or ".") .. "/.."
local tests = { "tests/smoke_test.lua", "tests/property_test.lua" }
for _, a in ipairs(arg) do
    if a == "--all" then tests[#tests + 1] = "tests/opds_e2e_test.lua" end
end

local hits = {}      -- [short_src]["line"] = count
local active = false
debug.sethook(function(event, line)
    if not active then return end
    local info = debug.getinfo(2, "Sl")
    if not info or not info.short_src then return end
    local src = info.short_src
    if not src:find("/lua/", 1, true) then return end
    local file = hits[src] or {}
    hits[src] = file
    file[line] = (file[line] or 0) + 1
end, "l")

local failures = 0
for _, t in ipairs(tests) do
    -- тесты завершаются через os.exit: подменяем его, чтобы дойти до отчёта
    local real_exit = os.exit
    os.exit = function(code) failures = failures + (tonumber(code) or 0) error("__exit__", 0) end
    active = true
    local ok, err = pcall(dofile, root .. "/" .. t)
    active = false
    os.exit = real_exit
    if not ok and tostring(err) ~= "__exit__" then
        io.stderr:write("тест упал: ", t, ": ", tostring(err), "\n")
        failures = failures + 1
    end
end

-- исполнимые строки: без пустых и строк-комментариев (блочные комментарии
-- пропускаются по состоянию «--[=[ … ]=]»)
local function executable_lines(path)
    local set, in_block = {}, false
    local f = io.open(path, "r")
    if not f then return set end
    local n = 0
    for line in f:lines() do
        n = n + 1
        local code = line:gsub("%-%-.*$", "")
        local trimmed = line:match("^%s*(.-)%s*$")
        if in_block then
            if line:find("]=*%]", 1, true) then in_block = false end
        elseif trimmed:match("^%-%-=%[") then
            in_block = true
            if trimmed:find("]=*%]", 1, true) then in_block = false end
        elseif code:match("%S") and not trimmed:match("^%-%-") then
            set[n] = true
        end
    end
    f:close()
    return set
end

local report = { "Покрытие строк (smoke + property" .. (#tests > 2 and " + opds e2e" or "") .. ")", "" }
local total_exec, total_hit = 0, 0
local rows = {}
for src, lines in pairs(hits) do
    local path = src:gsub("^%.%./", root .. "/")
    if src:sub(1, #root) ~= root and src:sub(1, 1) ~= "/" then path = root .. "/" .. src end
    local exec = executable_lines(path)
    local e, h, missed = 0, 0, {}
    for n in pairs(exec) do
        e = e + 1
        if lines[n] then h = h + 1 else missed[#missed + 1] = n end
    end
    rows[#rows + 1] = { src = src, exec = e, hit = h, missed = missed }
end
table.sort(rows, function(a, b) return a.src < b.src end)
for _, r in ipairs(rows) do
    total_exec = total_exec + r.exec
    total_hit = total_hit + r.hit
    report[#report + 1] = string.format("%5.1f%%  %4d/%4d  %s",
        r.exec > 0 and 100 * r.hit / r.exec or 0, r.hit, r.exec, r.src)
end
report[#report + 1] = ""
report[#report + 1] = string.format("ИТОГО: %.1f%%  %d/%d строк", total_exec > 0 and 100 * total_hit / total_exec or 0, total_hit, total_exec)
report[#report + 1] = ""
report[#report + 1] = "Непокрытые строки по файлам (интервалы):"
for _, r in ipairs(rows) do
    if #r.missed > 0 then
        local spans, start, prev = {}, nil, nil
        table.sort(r.missed)
        for _, n in ipairs(r.missed) do
            if start == nil then start, prev = n, n
            elseif n == prev + 1 then prev = n
            else spans[#spans + 1] = start == prev and tostring(start) or (start .. "-" .. prev); start, prev = n, n end
        end
        if start then spans[#spans + 1] = start == prev and tostring(start) or (start .. "-" .. prev) end
        report[#report + 1] = r.src .. ": " .. table.concat(spans, ", ")
    end
end
local out = table.concat(report, "\n") .. "\n"
io.write(out)
local f = io.open(root .. "/tools/coverage-report.txt", "w")
if f then f:write(out); f:close() end
os.exit(failures == 0 and 0 or 1)
