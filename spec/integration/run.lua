-- Integration test: loads main.lua with stubbed KOReader UI modules, real
-- KOReader ljsqlite3 against a statistics.sqlite3 built with KOReader's schema,
-- and the fake Readwise API.
-- usage: luajit spec/integration/run.lua <plugin_dir> <koreader-base dir>
local plugin_dir, kbase = arg[1], arg[2]
local tmp = os.tmpname(); os.remove(tmp); os.execute("mkdir -p " .. tmp)
package.path = table.concat({ plugin_dir .. "/?.lua", "spec/?.lua", kbase .. "/?.lua", kbase .. "/thirdparty/?.lua", package.path }, ";")

local ffi = require("ffi")
ffi.loadlib = function() return ffi.load("libsqlite3.so.0") end
ffi.libc = ffi.libc or "GNU"

-- ---- stubs -----------------------------------------------------------------
local shown = {}
local scheduled = {}
local function class()
    local c = {}
    c.__index = c
    function c:new(o) o = o or {}; setmetatable(o, self); return o end
    function c:extend(o) o = o or {}; o.__index = o; setmetatable(o, self); return o end
    return c
end
local settings_store = {}
_G.G_reader_settings = {
    readSetting = function(_, k, default)
        if settings_store[k] == nil then settings_store[k] = default end
        return settings_store[k]
    end,
    flush = function() end,
}
local function luasettings_open(_, path)
    local data = {}
    local f = io.open(path)
    if f then f:close(); data = dofile(path) or {} end
    local s = { data = data }
    function s:readSetting(k, d) if self.data[k] == nil then self.data[k] = d end return self.data[k] end
    function s:saveSetting(k, v) self.data[k] = v end
    function s:flush()
        -- crude serializer, enough to prove state survives a reload
        local function ser(v)
            if type(v) == "table" then
                local p = {}
                for k, x in pairs(v) do
                    local key = type(k) == "number" and ("[" .. k .. "]") or ("[" .. string.format("%q", k) .. "]")
                    p[#p + 1] = key .. "=" .. ser(x)
                end
                return "{" .. table.concat(p, ",") .. "}"
            elseif type(v) == "string" then return string.format("%q", v)
            else return tostring(v) end
        end
        local out = io.open(path, "w"); out:write("return " .. ser(self.data)); out:close()
    end
    return s
end
local online = true
local stubs = {
    ["ui/widget/buttondialog"] = class(),
    ["ui/widget/confirmbox"] = class(),
    ["datastorage"] = { getSettingsDir = function() return tmp end, getDataDir = function() return tmp end },
    ["device"] = { model = "Kobo_spaColour", isKobo = function() return true end,
                   hasEinkScreen = function() return true end },
    ["dispatcher"] = { registerAction = function() end },
    ["docsettings"] = { hasSidecarFile = function() return false end },
    ["ui/widget/infomessage"] = class(),
    ["ui/widget/inputdialog"] = class(),
    ["luasettings"] = { open = luasettings_open },
    ["ui/network/manager"] = {
        isOnline = function() return online end,
        willRerunWhenOnline = function() return not online end,
    },
    ["ui/widget/notification"] = class(),
    ["readhistory"] = { hist = {}, reload = function() end },
    ["ui/widget/spinwidget"] = class(),
    ["ui/uimanager"] = {
        show = function(_, w) table.insert(shown, w) end,
        close = function() end,
        scheduleIn = function(_, _, fn) table.insert(scheduled, fn) end,
    },
    ["ui/widget/container/widgetcontainer"] = class(),
    ["socket.http"] = {}, ["ltn12"] = {}, ["socket"] = {}, ["socketutil"] = {},
    ["rapidjson"] = { null = setmetatable({}, {}) },
    ["libs/libkoreader-lfs"] = { attributes = function(p, what)
        local f = io.open(p); if f then f:close(); return "file" end
    end },
    ["logger"] = { dbg = function() end, info = function() end, warn = function(...) print("WARN", ...) end },
    ["gettext"] = setmetatable({}, { __call = function(_, s) return s end }),
    ["ffi/util"] = { template = function(s, ...)
        local a = { ... }
        return (s:gsub("%%(%d)", function(i) return tostring(a[tonumber(i)]) end))
    end },
}
for k, v in pairs(stubs) do package.loaded[k] = v end

-- ---- statistics DB with KOReader's schema ------------------------------------
local SQ3 = require("lua-ljsqlite3/init")
local conn = SQ3.open(tmp .. "/statistics.sqlite3")
conn:exec([[
    CREATE TABLE IF NOT EXISTS book (id integer PRIMARY KEY autoincrement, title text, authors text,
        notes integer, last_open integer, highlights integer, pages integer, series text, language text,
        md5 text, total_read_time integer, total_read_pages integer);
    CREATE TABLE IF NOT EXISTS page_stat_data (id_book integer, page integer NOT NULL DEFAULT 0,
        start_time integer NOT NULL DEFAULT 0, duration integer NOT NULL DEFAULT 0,
        total_pages integer NOT NULL DEFAULT 0, UNIQUE (id_book, page, start_time),
        FOREIGN KEY(id_book) REFERENCES book(id));
    CREATE INDEX IF NOT EXISTS page_stat_data_start_time ON page_stat_data(start_time);
    INSERT INTO book (title, authors, md5, pages) VALUES ('Good Inside', 'Becky Kennedy', 'aaa111', 300);
    INSERT INTO book (title, authors, md5, pages) VALUES ('Unknown Novel', 'Nobody', 'bbb222', 200);
]])
local now = os.time()
local function turns(id, t, n, p)
    for i = 0, n - 1 do
        conn:exec(string.format("INSERT INTO page_stat_data VALUES (%d, %d, %d, 60, 300);", id, p + i, t + i * 60))
    end
end
turns(1, now - 7200, 20, 10)       -- after floor
turns(1, now - 40 * 86400, 10, 1)  -- old, for import
turns(2, now - 3600, 5, 1)
conn:close()

local failed = 0
local function check(cond, msg)
    io.write(cond and "  ok   " or "  FAIL ", msg, "\n")
    if not cond then failed = failed + 1 end
end

-- ---- statsdb against the real DB ----------------------------------------------
local StatsDB = require("readwisebooks_statsdb")
check(StatsDB.exists(), "statsdb finds the database")
local books = StatsDB.listBooks(now - 86400)
check(#books == 2 and books[1].md5 == "aaa111" and books[1].title == "Good Inside", "listBooks returns typed rows")
local rows = StatsDB.rows(1, now - 86400)
check(#rows == 20 and type(rows[1].start_time) == "number" and rows[1].page == 10, "rows returns numbers, oldest first")
check(#StatsDB.rows(1, now - 50 * 86400, now - 86400) == 10, "rows honours the upper bound")
check(StatsDB.firstRowTime() == now - 40 * 86400, "firstRowTime")
check(#StatsDB.listBooks(now) == 0, "nothing after now")

-- ---- plugin glue -----------------------------------------------------------------
local Api = require("readwisebooks_api")
local Fake = require("fake_readwise")
function dump(v) if type(v) ~= "table" then return tostring(v) end local t = {} for k, x in pairs(v) do t[#t+1] = tostring(k).."="..dump(x) end return "{"..table.concat(t, ", ").."}" end
local fake = Fake.new{ books = { { id = 77, title = "Good Inside", author = "Becky Kennedy", status = "want_to_read" } },
    reader_docs = { { id = "up1", title = "Good Inside", author = "Becky Kennedy",
                      source_url = "private://read/up1", reading_progress = 0.01 } } }
-- pretend the floor was set yesterday so today's reading counts
local LuaSettings = package.loaded["luasettings"]
local st = LuaSettings:open(tmp .. "/readwisebooks_state.lua")
st:saveSetting("state", { floor_ts = now - 86400, books = {} }); st:flush()
local Plugin = require("main")
local menu_items = {}
local ui = { menu = { registerToMainMenu = function(_, p) p:addToMainMenu(menu_items) end } }
local p = Plugin:new{ ui = ui }
p:init()
p.makeApi = function() return Api.new{ token = "good", transport = fake:transport(), null = Fake.null } end

check(menu_items.readwisebooks and #menu_items.readwisebooks.sub_item_table > 5, "menu registered")
for _, item in ipairs(menu_items.readwisebooks.sub_item_table) do
    if item.text_func then item.text_func() end
end
check(true, "menu text functions run")

-- no token: sync refuses politely
local r = p:doSync{ interactive = true }
check(r == nil and shown[#shown].text:find("token"), "asks for a token first")

settings_store.readwisebooks.token = "good"

r = p:doSync{ interactive = true }
if not (r and r.sessions_sent == 2) then print(dump(r)) end
check(r and r.sessions_sent == 2 and #fake.sessions == 2, "first sync sends both books' sessions")
check(fake.sessions[1].device.vendor == "Kobo" and fake.sessions[1].device.model == "KOReader spaColour", "device info")
check(#fake.books == 2 and fake.books[2].title == "Unknown Novel", "missing book was added")
check(shown[#shown].text:find("Sent 2 session"), "report shown: " .. tostring(shown[#shown].text))
check(#r.errors == 0, "no errors: " .. dump(r.errors))
-- no open book: position comes from the last session (page 29 of 300)
check(r.progress_pushed == 1 and math.abs(fake.reader_docs[1].reading_progress - 29 / 300) < 0.001,
    "reading position pushed from the last session")
check(shown[#shown].text:find("Reading position updated for 1 book"), "position in report")

-- state survived to disk; second sync is a no-op
local saved = dofile(tmp .. "/readwisebooks_state.lua")
check(saved.state.books.aaa111.book_id == 77 and saved.state.books.aaa111.watermark == now - 7200 + 19 * 60, "state persisted")
r = p:doSync{}
check(r and r.sessions_sent == 0 and #fake.sessions == 2, "re-sync sends nothing")

-- import the older window through the same path the menu uses
local state = dofile(tmp .. "/readwisebooks_state.lua").state
local st2 = LuaSettings:open(tmp .. "/readwisebooks_state.lua")
st2.data.state.backfill = { from = now - 60 * 86400, to = st2.data.state.floor_ts }
st2:flush()
-- the plugin caches its state object; drop it the way a restart would
package.loaded["main"] = nil
package.loaded["readwisebooks_sync"] = nil
Plugin = require("main")
-- token handed over as token.txt in the plugin folder
settings_store.readwisebooks.token = nil
os.execute("mkdir -p " .. tmp .. "/plug")
local tf = io.open(tmp .. "/plug/token.txt", "w"); tf:write("  good\n"); tf:close()
p = Plugin:new{ ui = ui, path = tmp .. "/plug" }; p:init()
check(settings_store.readwisebooks.token == "good" and io.open(tmp .. "/plug/token.txt") == nil, "token.txt imported and removed")
p.makeApi = function() return Api.new{ token = "good", transport = fake:transport(), null = Fake.null } end
r = p:doSync{}
check(r and r.sessions_sent == 1 and #fake.sessions == 3, "backfill sends the older session once")
r = p:doSync{}
check(r and r.sessions_sent == 0, "and only once")

-- the open book's live position (status bar) is used on sleep
p.ui = setmetatable({
    document = { getPageCount = function() return 300 end },
    doc_props = { title = "Good Inside", authors = "Becky Kennedy" },
    doc_settings = { readSetting = function(_, k)
        if k == "partial_md5_checksum" then return "aaa111" end
        if k == "percent_finished" then return 0.2 end
    end },
    view = { footer = { percent_finished = 0.24 } },
    getCurrentPage = function() return 72 end,
}, { __index = ui })
r = p:doSync{ only_current = true, hold_open = true }
check(r and r.progress_pushed == 1 and fake.reader_docs[1].reading_progress == 0.24, "live position pushed on sleep")
p.ui.view = nil
check(p:livePercent() == 72 / 300, "falls back to page / page count")
p.ui = ui

-- offline: auto sync is deferred, not attempted
online = false
local before = #fake.calls
p:autoSync{}
check(#fake.calls == before, "offline auto sync makes no requests")

os.execute("rm -rf " .. tmp)
io.write(failed == 0 and "\nintegration: all ok\n" or ("\nintegration: " .. failed .. " failed\n"))
os.exit(failed == 0 and 0 or 1)
