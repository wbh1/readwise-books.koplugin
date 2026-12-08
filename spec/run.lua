-- Minimal test runner: luajit spec/run.lua <plugin_dir>
local plugin_dir = arg[1] or "readwisebooks.koplugin"
package.path = plugin_dir .. "/?.lua;" .. "spec/?.lua;" .. package.path

local T = { passed = 0, failed = 0, current = nil }
_G.describe = function(name, fn) T.current = name; fn() end
_G.it = function(name, fn)
    local ok, err = xpcall(fn, debug.traceback)
    if ok then
        T.passed = T.passed + 1
        io.write("  ok   ", T.current, " :: ", name, "\n")
    else
        T.failed = T.failed + 1
        io.write("  FAIL ", T.current, " :: ", name, "\n", err, "\n")
    end
end

local function dump(v)
    if type(v) ~= "table" then return tostring(v) end
    local parts = {}
    for k, x in pairs(v) do parts[#parts + 1] = tostring(k) .. "=" .. dump(x) end
    table.sort(parts)
    return "{" .. table.concat(parts, ", ") .. "}"
end
_G.eq = function(actual, expected, msg)
    if actual ~= expected then
        error(string.format("%s: expected %s, got %s", msg or "eq", dump(expected), dump(actual)), 2)
    end
end
_G.truthy = function(v, msg) if not v then error((msg or "expected truthy"), 2) end end
_G.dump = dump

for _, f in ipairs({ "sessions_spec", "match_spec", "api_spec", "sync_spec" }) do
    io.write(f, "\n")
    dofile("spec/" .. f .. ".lua")
end
io.write(string.format("\n%d passed, %d failed\n", T.passed, T.failed))
os.exit(T.failed == 0 and 0 or 1)
