--[[--
Read-only access to KOReader's statistics database (statistics.sqlite3).
--]]

local DataStorage = require("datastorage")
local SQ3 = require("lua-ljsqlite3/init")
local lfs = require("libs/libkoreader-lfs")

local StatsDB = {
    path = DataStorage:getSettingsDir() .. "/statistics.sqlite3",
}

function StatsDB.exists()
    return lfs.attributes(StatsDB.path, "mode") == "file"
end

local function query(sql)
    local conn = SQ3.open(StatsDB.path)
    local ok, res = pcall(conn.exec, conn, sql)
    conn:close()
    if not ok then error(res) end
    return res
end

local function str(v)
    if v == nil then return nil end
    return tostring(v)
end

local function upper(before_ts)
    if before_ts then
        return string.format(" AND start_time <= %d", math.floor(tonumber(before_ts)))
    end
    return ""
end

--- Books that have page-turn rows in (after_ts, before_ts].
function StatsDB.listBooks(after_ts, before_ts)
    local res = query(string.format([[
        SELECT b.id, b.md5, b.title, b.authors
        FROM book b
        WHERE b.id IN (SELECT DISTINCT id_book FROM page_stat_data WHERE start_time > %d%s)
        ORDER BY b.id;
    ]], math.floor(tonumber(after_ts) or 0), upper(before_ts)))
    local out = {}
    if not res then return out end
    for i = 1, #res[1] do
        table.insert(out, {
            id = tonumber(res[1][i]),
            md5 = str(res[2][i]),
            title = str(res[3][i]),
            authors = str(res[4][i]),
        })
    end
    return out
end

--- page_stat_data rows of one book in (after_ts, before_ts], oldest first.
function StatsDB.rows(id_book, after_ts, before_ts)
    local res = query(string.format([[
        SELECT page, start_time, duration, total_pages
        FROM page_stat_data
        WHERE id_book = %d AND start_time > %d%s
        ORDER BY start_time, page;
    ]], math.floor(tonumber(id_book)), math.floor(tonumber(after_ts) or 0), upper(before_ts)))
    local out = {}
    if not res then return out end
    for i = 1, #res[1] do
        table.insert(out, {
            page = tonumber(res[1][i]),
            start_time = tonumber(res[2][i]),
            duration = tonumber(res[3][i]),
            total_pages = tonumber(res[4][i]),
        })
    end
    return out
end

--- Earliest page-turn time on record (for "import everything").
function StatsDB.firstRowTime()
    local res = query("SELECT MIN(start_time) FROM page_stat_data;")
    return res and tonumber(res[1][1]) or nil
end

return StatsDB
