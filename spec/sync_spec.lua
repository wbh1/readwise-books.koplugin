local Api = require("readwisebooks_api")
local Fake = require("fake_readwise")
local Sync = require("readwisebooks_sync")

local DAY = 86400
local NOW = 1765000000 -- fixed clock

local function stats(books, rows)
    local s = {}
    function s.listBooks(after, before)
        local out = {}
        for _, b in ipairs(books) do
            for _, r in ipairs(rows[b.id] or {}) do
                if r.start_time > after and (not before or r.start_time <= before) then
                    table.insert(out, b); break
                end
            end
        end
        return out
    end
    function s.rows(id, after, before)
        local out = {}
        for _, r in ipairs(rows[id] or {}) do
            if r.start_time > after and (not before or r.start_time <= before) then table.insert(out, r) end
        end
        return out
    end
    return s
end

-- n page turns of 60 s starting at t, from page p of 200
local function read(list, t, n, p)
    for i = 0, n - 1 do
        table.insert(list, { page = p + i, start_time = t + i * 60, duration = 60, total_pages = 200 })
    end
end

local function setup(opts)
    opts = opts or {}
    local fake = Fake.new{ books = opts.library or {} }
    local rows = opts.rows or { [1] = {} }
    local env = {
        fake = fake,
        rows = rows,
        state = opts.state or { floor_ts = NOW - 10 * DAY, books = {} },
        saves = 0,
        meta = opts.meta or {},
        candidates = opts.candidates or {},
    }
    env.books = opts.books or { { id = 1, md5 = "m1", title = "Good Inside", authors = "Becky Kennedy" } }
    function env.run(extra)
        local ctx = {
            api = Api.new{ token = "good", transport = fake:transport(), null = Fake.null },
            state = env.state,
            save = function() env.saves = env.saves + 1 end,
            stats = stats(env.books, rows),
            meta = function(k) return env.meta[k] end,
            statusCandidates = function() return env.candidates end,
            settings = {
                gap_seconds = 600, min_session_seconds = 60, create_missing = true,
                sync_status = true, device = { type = "E-Reader", vendor = "Kobo" },
            },
            now = NOW,
        }
        for k, v in pairs(extra or {}) do
            if k == "settings" then for sk, sv in pairs(v) do ctx.settings[sk] = sv end else ctx[k] = v end
        end
        return Sync.run(ctx)
    end
    return env
end

local LIB = function()
    return { { id = 77, title = "Good Inside", author = "Becky Kennedy", status = "currently_reading", isbn = "9780063159471" } }
end

describe("Sync sessions", function()
    it("sends each session once, however often it runs", function()
        local env = setup{ library = LIB() }
        read(env.rows[1], NOW - 3 * DAY, 20, 10)
        read(env.rows[1], NOW - 2 * DAY, 30, 30)
        local r = env.run()
        eq(r.aborted, nil, "aborted"); eq(r.sessions_sent, 2); eq(#env.fake.sessions, 2)
        eq(env.fake.sessions[1].book_id, 77)
        eq(env.fake.sessions[1].percent_at_start, 0.045); eq(env.fake.sessions[1].percent_at_end, 0.145)
        eq(env.state.books.m1.book_id, 77); eq(env.state.books.m1.linked_by, "title_author")
        local r2 = env.run()
        eq(r2.sessions_sent, 0); eq(#env.fake.sessions, 2)
        -- new reading later: only that is sent
        read(env.rows[1], NOW - DAY, 15, 60)
        local r3 = env.run()
        eq(r3.sessions_sent, 1); eq(#env.fake.sessions, 3)
        eq(env.fake:count("GET", "/books"), 1, "library fetched once, mapping cached")
    end)

    it("ignores reading before the floor", function()
        local env = setup{ library = LIB() }
        read(env.rows[1], NOW - 30 * DAY, 20, 1)
        read(env.rows[1], NOW - DAY, 20, 30)
        eq(env.run().sessions_sent, 1)
    end)

    it("batches sessions ten at a time", function()
        local env = setup{ library = LIB() }
        for d = 1, 23 do read(env.rows[1], NOW - 9 * DAY + d * 3600 * 6, 5, d) end
        local r = env.run()
        eq(r.sessions_sent, 23); eq(env.fake:count("POST", "/sessions"), 3)
    end)

    it("resumes after a network failure without duplicates", function()
        local env = setup{ library = LIB() }
        for d = 1, 25 do read(env.rows[1], NOW - 9 * DAY + d * 3600 * 6, 5, d) end
        -- GET /books ok, first POST ok, second POST fails
        env.fake.fail = {}
        local tr = env.fake:transport()
        local calls = 0
        local orig = env.fake.transport
        env.fake.transport = function(self)
            return function(req)
                if req.method == "POST" then
                    calls = calls + 1
                    if calls == 2 then return nil, nil, nil, "timeout" end
                end
                return tr(req)
            end
        end
        local r = env.run()
        eq(r.aborted.kind, "network"); eq(r.sessions_sent, 10)
        env.fake.transport = orig
        local r2 = env.run()
        eq(r2.aborted, nil); eq(r2.sessions_sent, 15); eq(#env.fake.sessions, 25)
    end)

    it("leaves unmatched books for later, then adds them", function()
        local env = setup{ library = {} , meta = { m1 = { title = "Good Inside", authors = "Becky Kennedy", isbns = { "9780063159471" }, status = "reading" } } }
        read(env.rows[1], NOW - DAY, 10, 1)
        local r = env.run{ settings = { create_missing = false } }
        eq(r.sessions_sent, 0); eq(#r.unmatched, 1); eq(env.state.books.m1.watermark, nil)
        local r2 = env.run()
        eq(r2.books_created, 1); eq(r2.sessions_sent, 1)
        local created = env.fake.books[1]
        eq(created.isbn, "9780063159471"); eq(created.status, "currently_reading")
        truthy(created.started_reading_at, "started date set")
        eq(env.state.books.m1.linked_by, "created")
        eq(env.fake:count("PATCH", "/books"), 0, "no redundant status patch")
    end)

    it("skips a rejected session but keeps going", function()
        local env = setup{ library = LIB() }
        read(env.rows[1], NOW - 3 * DAY, 10, 1)
        read(env.rows[1], NOW - 2 * DAY, 10, 20)
        local n = 0
        env.fake.reject_session = function() n = n + 1; return n == 1 end
        local r = env.run()
        eq(r.sessions_sent, 1); eq(r.sessions_skipped, 1); eq(#r.errors, 1)
        eq(env.run().sessions_sent, 0, "rejected one not retried forever")
    end)

    it("retries one by one after a request-level 400", function()
        local env = setup{ library = LIB() }
        read(env.rows[1], NOW - 3 * DAY, 10, 1)
        read(env.rows[1], NOW - 2 * DAY, 10, 20)
        table.insert(env.fake.fail, { code = 200, body = { results = {} } }) -- placeholder for GET? no
        env.fake.fail = {}
        local tr = env.fake:transport()
        local first = true
        env.fake.transport = function()
            return function(req)
                if req.method == "POST" and first then first = false; return 400, { message = "bad" }, {} end
                return tr(req)
            end
        end
        local r = env.run()
        eq(r.sessions_sent, 2); eq(#env.fake.sessions, 2)
    end)

    it("relinks when the Readwise book is gone", function()
        local env = setup{ library = LIB() }
        env.state.books.m1 = { book_id = 999, linked_by = "manual" }
        read(env.rows[1], NOW - DAY, 10, 1)
        local r = env.run()
        eq(env.state.books.m1.book_id, nil); eq(r.sessions_sent, 0)
        local r2 = env.run()
        eq(r2.sessions_sent, 1); eq(env.state.books.m1.book_id, 77)
    end)

    it("holds a short session that may still be going", function()
        local env = setup{ library = LIB() }
        read(env.rows[1], NOW - 50, 1, 5) -- 60 s... make it 30
        env.rows[1][1].duration = 30
        local r = env.run()
        eq(r.sessions_held, 1); eq(r.sessions_sent, 0)
    end)

    it("dry run sends nothing and changes no state", function()
        local env = setup{ library = LIB() }
        read(env.rows[1], NOW - DAY, 10, 1)
        local before = dump(env.state)
        local r = env.run{ dry_run = true }
        eq(r.sessions_sent, 1); eq(#env.fake.sessions, 0)
        eq(dump(env.state), before); eq(env.saves, 0)
    end)

    it("imports a past window once, then clears it", function()
        local env = setup{ library = LIB() }
        read(env.rows[1], NOW - 40 * DAY, 10, 1)   -- inside backfill
        read(env.rows[1], NOW - 100 * DAY, 10, 1)  -- before backfill
        read(env.rows[1], NOW - DAY, 10, 50)       -- normal
        env.state.backfill = { from = NOW - 60 * DAY, to = env.state.floor_ts }
        local r = env.run()
        eq(r.sessions_sent, 2); eq(env.state.backfill, nil)
        eq(env.run().sessions_sent, 0)
    end)
end)

describe("Sync status", function()
    it("marks a finished book finished, once", function()
        local env = setup{ library = LIB() }
        read(env.rows[1], NOW - DAY, 10, 190)
        env.candidates = { { key = "m1", title = "Good Inside", authors = "Becky Kennedy", isbns = {},
                             status = "complete", status_modified = os.date("%Y-%m-%d", NOW - DAY) } }
        local r = env.run()
        eq(r.statuses_pushed, 1); eq(env.fake.books[1].status, "finished")
        truthy(env.fake.books[1].finished_reading_at, "finished date")
        eq(env.run().statuses_pushed, 0)
        eq(env.fake:count("PATCH", "/books"), 1)
    end)

    it("does not pull a finished Readwise book back to reading", function()
        local lib = LIB(); lib[1].status = "finished"
        local env = setup{ library = lib }
        env.state.books.m1 = { book_id = 77 }
        env.candidates = { { key = "m1", title = "Good Inside", status = "reading" } }
        local r = env.run()
        eq(r.statuses_pushed, 0); eq(env.fake.books[1].status, "finished")
        eq(env.state.books.m1.last_status, "reading")
        -- a later change in KOReader is followed
        env.candidates[1].status = "abandoned"
        eq(env.run().statuses_pushed, 1); eq(env.fake.books[1].status, "paused")
    end)

    it("leaves old, untouched books alone", function()
        local env = setup{ library = LIB() }
        env.candidates = { { key = "zz", title = "Old Book", authors = "A Person", status = "complete",
                             status_modified = os.date("%Y-%m-%d", NOW - 400 * DAY) } }
        local r = env.run()
        eq(r.statuses_pushed, 0); eq(env.fake:count("POST", "/books"), 0); eq(#env.fake.calls, 0)
    end)
end)

describe("Sync on sleep", function()
    it("only touches the open book and keeps its live session for later", function()
        local env = setup{ library = LIB(), books = {
            { id = 1, md5 = "m1", title = "Good Inside", authors = "Becky Kennedy" },
            { id = 2, md5 = "m2", title = "Other", authors = "X Y" },
        }, rows = { [1] = {}, [2] = {} } }
        read(env.rows[1], NOW - 2 * DAY, 10, 1)   -- finished session
        read(env.rows[1], NOW - 1200, 19, 20)     -- still going (ended ~1 min ago)
        read(env.rows[2], NOW - DAY, 10, 1)       -- other book: untouched
        local r = env.run{ only_key = "m1", hold_open = true }
        eq(r.sessions_sent, 1); eq(r.sessions_held, 1); eq(env.state.books.m2, nil)
        local r2 = env.run{ now = NOW + 3600 }
        eq(r2.sessions_sent, 2, "live session and other book go later")
    end)
end)

describe("Sync reading position", function()
    local function docs()
        return {
            { id = "ph1", title = "Good Inside", author = "Becky Kennedy",
              source_url = "bookwise://contentless-book/77", reading_progress = 0 },
            { id = "other", title = "Some Article", author = "Someone", reading_progress = 0.9 },
            { id = "up1", title = "Good Inside: A Guide to Becoming the Parent You Want to Be",
              author = "Becky Kennedy", source_url = "private://read/up1", reading_progress = 0.011 },
        }
    end
    local function posEnv(pct)
        local env = setup{ library = LIB() }
        env.fake.reader_docs = docs()
        env.fake.reader_page_size = 2 -- exercise pagination
        env.state.books.m1 = { book_id = 77 }
        env.candidates = { { key = "m1", title = "Good Inside", authors = "Becky Kennedy", percent = pct } }
        return env
    end
    local ON = { settings = { sync_progress = true } }

    it("moves the uploaded EPUB's position up to KOReader's, skipping the placeholder", function()
        local env = posEnv(0.24)
        local r = env.run(ON)
        eq(r.aborted, nil, "aborted"); eq(r.progress_pushed, 1)
        eq(env.fake.reader_docs[3].reading_progress, 0.24)
        eq(env.fake.reader_docs[1].reading_progress, 0, "placeholder untouched")
        eq(env.state.books.m1.reader_doc_id, "up1"); eq(env.state.books.m1.progress_pushed, 0.24)
        -- unchanged position: no Reader calls at all
        local calls = #env.fake.calls
        eq(env.run(ON).progress_pushed, 0); eq(#env.fake.calls, calls)
        -- small moves are ignored, real ones use the cached document
        env.candidates[1].percent = 0.243
        eq(env.run(ON).progress_pushed, 0)
        env.candidates[1].percent = 0.31
        eq(env.run(ON).progress_pushed, 1); eq(env.fake.reader_docs[3].reading_progress, 0.31)
        eq(env.fake:readerCount("GET", "/list/?category=epub"), 2, "listed once (two pages)")
    end)

    it("never pulls Readwise back when another device is further on", function()
        local env = posEnv(0.24)
        env.fake.reader_docs[3].reading_progress = 0.5
        eq(env.run(ON).progress_pushed, 0)
        eq(env.fake.reader_docs[3].reading_progress, 0.5); eq(env.fake:readerCount("PATCH", "/update/"), 0)
        env.candidates[1].percent = 0.6
        eq(env.run(ON).progress_pushed, 1); eq(env.fake.reader_docs[3].reading_progress, 0.6)
    end)

    it("uses the last synced session's end when no position is known", function()
        local env = posEnv(nil)
        env.candidates = {}
        read(env.rows[1], NOW - DAY, 20, 80) -- ends on page 99 of 200
        local r = env.run(ON)
        eq(r.sessions_sent, 1); eq(r.progress_pushed, 1)
        eq(env.fake.reader_docs[3].reading_progress, 0.495)
    end)

    it("checks a catalog book (no uploaded file) at most once a day", function()
        local env = posEnv(0.24)
        table.remove(env.fake.reader_docs, 3)
        eq(env.run(ON).progress_pushed, 0)
        truthy(env.state.books.m1.reader_checked_at, "remembered")
        env.candidates[1].percent = 0.3
        env.run(ON)
        eq(env.fake:readerCount("GET", "/list/?category=epub"), 1, "not listed again the same day")
        env.run{ settings = { sync_progress = true }, now = NOW + 2 * DAY }
        eq(env.fake:readerCount("GET", "/list/?category=epub"), 2, "looked again a day later")
        eq(env.fake:readerCount("PATCH", "/update/"), 0)
    end)

    it("finds the document again if the cached one is gone", function()
        local env = posEnv(0.24)
        env.state.books.m1.reader_doc_id = "deleted"
        eq(env.run(ON).progress_pushed, 1); eq(env.state.books.m1.reader_doc_id, "up1")
    end)

    it("changes nothing in a preview or when turned off", function()
        local env = posEnv(0.24)
        local r = env.run{ settings = { sync_progress = true }, dry_run = true }
        eq(r.progress_pushed, 1); eq(env.fake.reader_docs[3].reading_progress, 0.011)
        eq(env.state.books.m1.reader_doc_id, nil); eq(env.state.books.m1.progress_pushed, nil)
        env.run()
        eq(env.fake:readerCount("GET", "/list/"), 2, "only the preview read Reader")
        eq(env.fake:readerCount("PATCH", "/update/"), 0)
    end)

    it("leaves unlinked books alone", function()
        local env = posEnv(0.24)
        env.state.books.m1 = nil
        env.candidates[1].status = nil
        eq(env.run(ON).progress_pushed, 0); eq(env.fake:readerCount("GET", "/list/"), 0)
    end)
end)
