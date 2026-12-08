local S = require("readwisebooks_sessions")

local function row(page, t, dur, total) return { page = page, start_time = t, duration = dur, total_pages = total or 100 } end

describe("Sessions.group", function()
    it("splits on idle gaps and sums reading time", function()
        local rows = {
            row(1, 1000, 60), row(2, 1060, 60), row(3, 1120, 30),
            -- 20 minutes later: new session
            row(4, 1150 + 1200, 50), row(5, 1150 + 1250, 40),
        }
        local s = S.group(rows, { gap_seconds = 600 })
        eq(#s, 2, "sessions")
        eq(s[1].start_ts, 1000); eq(s[1].end_ts, 1150); eq(s[1].read_seconds, 150)
        eq(s[1].first_page, 1); eq(s[1].last_page, 3); eq(s[1].pages, 3); eq(s[1].last_row_ts, 1120)
        eq(s[2].start_ts, 2350); eq(s[2].read_seconds, 90)
    end)
    it("sorts unsorted input and ignores zero-duration rows", function()
        local s = S.group({ row(3, 300, 10), row(1, 100, 10), row(2, 200, 0) }, { gap_seconds = 600 })
        eq(#s, 1); eq(s[1].first_page, 1); eq(s[1].last_page, 3); eq(s[1].rows, 2)
    end)
    it("never builds a session longer than the cap", function()
        local rows = {}
        for i = 0, 99 do rows[#rows + 1] = row(i + 1, i * 100, 90) end -- 10,000 s of steady reading
        local s = S.group(rows, { gap_seconds = 600, max_session_seconds = 3000 })
        truthy(#s >= 4, "split into several")
        for _, x in ipairs(s) do truthy(x.end_ts - x.start_ts <= 3000, "within cap") end
    end)
    it("counts a re-read page once in pages", function()
        local s = S.group({ row(5, 0, 30), row(6, 30, 30), row(5, 60, 30) }, {})
        eq(s[1].pages, 2); eq(s[1].rows, 3)
    end)
end)

describe("Sessions.plan", function()
    local now = 100000
    it("skips short finished sessions, sends long ones", function()
        local sessions = {
            { start_ts = 0, end_ts = 30, read_seconds = 30 },
            { start_ts = 5000, end_ts = 5600, read_seconds = 500 },
        }
        local plan, held = S.plan(sessions, { gap_seconds = 600, min_session_seconds = 60, now = now })
        eq(#plan, 2); eq(plan[1].action, "skip"); eq(plan[2].action, "send"); eq(held, 0)
    end)
    it("holds back a short session that may still be growing", function()
        local sessions = {
            { start_ts = 0, end_ts = 600, read_seconds = 500 },
            { start_ts = now - 40, end_ts = now - 10, read_seconds = 30 },
        }
        local plan, held = S.plan(sessions, { gap_seconds = 600, min_session_seconds = 60, now = now })
        eq(#plan, 1); eq(plan[1].action, "send"); eq(held, 1)
    end)
    it("sends a long session even if it just ended", function()
        local plan = S.plan({ { start_ts = now - 900, end_ts = now - 5, read_seconds = 800 } },
            { gap_seconds = 600, min_session_seconds = 60, now = now })
        eq(plan[1].action, "send")
    end)
end)

describe("Sessions.payload", function()
    it("builds an ebook session with pause time and positions", function()
        local s = { start_ts = 1733490000, end_ts = 1733491800, read_seconds = 1500,
                    first_page = 41, first_total = 200, last_page = 60, last_total = 200 }
        local p = S.payload(s, 7, { device = { model = "x", type = "E-Reader", vendor = "Kobo" } })
        eq(p.book_id, 7); eq(p.format, "ebook")
        eq(p.started_at, "2024-12-06T13:00:00Z"); eq(p.ended_at, "2024-12-06T13:30:00Z")
        eq(p.paused_seconds, 300)
        eq(p.percent_at_start, 0.2); eq(p.percent_at_end, 0.3)
        eq(p.device.vendor, "Kobo"); eq(p.publish_to_feed, nil)
    end)
    it("clamps positions and avoids zero-length sessions", function()
        local p = S.payload({ start_ts = 10, end_ts = 10, read_seconds = 0, first_page = 0,
            first_total = 50, last_page = 80, last_total = 50 }, 1, { publish_to_feed = true })
        eq(p.ended_at, S.iso8601(11)); eq(p.percent_at_start, 0); eq(p.percent_at_end, 1)
        eq(p.publish_to_feed, true)
    end)
end)

describe("Sessions.plan hold_open", function()
    it("holds any session that may still be growing", function()
        local now = 50000
        local plan, held = S.plan({
            { start_ts = 0, end_ts = 900, read_seconds = 800 },
            { start_ts = now - 1200, end_ts = now - 30, read_seconds = 1100 },
        }, { gap_seconds = 600, min_session_seconds = 60, now = now, hold_open = true })
        eq(#plan, 1); eq(plan[1].action, "send"); eq(held, 1)
    end)
end)
