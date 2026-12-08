--[[--
Turns KOReader statistics page-turn rows into reading sessions.

Pure Lua, no KOReader dependencies, so it can be unit tested on a desktop.

A row is one entry of statistics.sqlite3's page_stat_data table:
    { page = 12, start_time = 1733500000, duration = 41, total_pages = 320 }

KOReader already caps each row's duration (120 s by default), so idle time
while the device sits open is not counted as reading.
--]]

local Sessions = {}

-- Readwise Books rejects sessions longer than 24 hours.
Sessions.MAX_SESSION_SECONDS = 24 * 3600 - 60

function Sessions.iso8601(ts)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", ts)
end

local function round(x, places)
    local m = 10 ^ (places or 4)
    return math.floor(x * m + 0.5) / m
end

local function clamp01(x)
    if x < 0 then return 0 end
    if x > 1 then return 1 end
    return x
end

--- Position in the book as a fraction 0..1.
-- At the start of a session the reader is at the top of `page`, so (page - 1) / total;
-- at the end they have read `page`, so page / total.
function Sessions.percent(page, total, at_end)
    page = tonumber(page)
    total = tonumber(total)
    if not page or not total or total <= 0 then return nil end
    local p = at_end and (page / total) or ((page - 1) / total)
    return round(clamp01(p), 4)
end

local function sortedRows(rows)
    local copy = {}
    for i, r in ipairs(rows) do copy[i] = r end
    table.sort(copy, function(a, b)
        if a.start_time ~= b.start_time then return a.start_time < b.start_time end
        return (a.page or 0) < (b.page or 0)
    end)
    return copy
end

--- Groups rows of ONE book into sessions.
-- @param rows array of page_stat_data rows for one book
-- @param opts.gap_seconds idle gap that starts a new session (default 600)
-- @param opts.max_session_seconds hard cap per session (default 24 h)
-- @return array of sessions, oldest first:
--   { start_ts, end_ts, read_seconds, first_page, first_total, last_page,
--     last_total, last_row_ts, rows, pages }
function Sessions.group(rows, opts)
    opts = opts or {}
    local gap = opts.gap_seconds or 600
    local max_len = opts.max_session_seconds or Sessions.MAX_SESSION_SECONDS
    local sessions = {}
    local cur, seen

    for _, r in ipairs(sortedRows(rows)) do
        local start = tonumber(r.start_time)
        local dur = tonumber(r.duration) or 0
        if start and dur > 0 then
            local row_end = start + dur
            if not cur
                or (start - cur.end_ts) > gap
                or (row_end - cur.start_ts) > max_len then
                cur = {
                    start_ts = start,
                    end_ts = row_end,
                    read_seconds = 0,
                    first_page = r.page,
                    first_total = r.total_pages,
                    rows = 0,
                    pages = 0,
                }
                seen = {}
                table.insert(sessions, cur)
            end
            if row_end > cur.end_ts then cur.end_ts = row_end end
            cur.read_seconds = cur.read_seconds + dur
            cur.last_page = r.page
            cur.last_total = r.total_pages
            cur.last_row_ts = start
            cur.rows = cur.rows + 1
            if not seen[r.page] then
                seen[r.page] = true
                cur.pages = cur.pages + 1
            end
        end
    end
    return sessions
end

--- Decides what to do with each session.
-- Returns an array of { session = s, action = "send" | "skip" } in order, and
-- the number of trailing sessions held back.
-- A session shorter than min_session_seconds is skipped (not sent, but its rows
-- are marked done) unless it ended less than gap_seconds ago, in which case it
-- may still be growing, so it and anything after it is held back for next time.
-- With opts.hold_open, any session that may still be growing is held back
-- (used when the device goes to sleep, so a short nap doesn't split a session).
function Sessions.plan(sessions, opts)
    opts = opts or {}
    local gap = opts.gap_seconds or 600
    local min_len = opts.min_session_seconds or 60
    local now = opts.now or os.time()
    local out, held = {}, 0
    for i, s in ipairs(sessions) do
        local still_open = (now - s.end_ts) < gap
        if still_open and opts.hold_open then
            held = #sessions - i + 1
            break
        end
        if s.read_seconds < min_len then
            if still_open then
                held = #sessions - i + 1
                break
            end
            table.insert(out, { session = s, action = "skip" })
        else
            table.insert(out, { session = s, action = "send" })
        end
    end
    return out, held
end

--- Builds the POST /sessions item for a session.
-- @param opts.device optional { model, type, vendor }
-- @param opts.publish_to_feed boolean
-- @param opts.timezone optional IANA zone
function Sessions.payload(s, book_id, opts)
    opts = opts or {}
    local start_ts, end_ts = s.start_ts, s.end_ts
    if end_ts <= start_ts then end_ts = start_ts + 1 end
    local span = end_ts - start_ts
    local read = math.min(s.read_seconds, span)
    local item = {
        book_id = book_id,
        started_at = Sessions.iso8601(start_ts),
        ended_at = Sessions.iso8601(end_ts),
        paused_seconds = math.max(0, span - read),
        format = "ebook",
        percent_at_start = Sessions.percent(s.first_page, s.first_total, false) or 0,
        percent_at_end = Sessions.percent(s.last_page, s.last_total, true) or 0,
    }
    if opts.device then item.device = opts.device end
    if opts.timezone then item.timezone = opts.timezone end
    if opts.publish_to_feed then item.publish_to_feed = true end
    return item
end

return Sessions
