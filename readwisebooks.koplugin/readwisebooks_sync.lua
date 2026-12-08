--[[--
Sync engine: KOReader statistics -> Readwise Books sessions and shelves.

No KOReader dependencies; everything device-specific comes in through `ctx`:

    ctx.api        readwisebooks_api instance
    ctx.state      persistent table { floor_ts, books = { [key] = {...} } }
    ctx.save()     persists ctx.state (called after every successful write)
    ctx.stats      { listBooks(after_ts) -> { {id, md5, title, authors} },
                     rows(id_book, after_ts) -> page_stat_data rows }
    ctx.meta(key)  -> { title, authors, isbns, status, status_modified, percent } or nil
    ctx.statusCandidates() -> { {key, title, authors, isbns, status, status_modified, percent} }
    ctx.settings   { gap_seconds, min_session_seconds, create_missing,
                     sync_status, sync_progress, publish_to_feed, device, timezone }
    ctx.now        epoch seconds
    ctx.dry_run    true: read only, report what would be sent
    ctx.hold_open  true: keep sessions that may still be growing for next time
    ctx.only_key   only this book

Per-book state (ctx.state.books[key]):
    watermark      start_time of the last page_stat_data row already handled
    book_id        Readwise Books book id
    linked_by      "isbn" | "title_author" | "title" | "created" | "manual"
    last_status    last KOReader status pushed or acknowledged
    first_read_ts, last_read_ts
    last_percent   percent_at_end of the last session sent (0..1)
    reader_doc_id  Reader document whose reading_progress is the book's progress
    reader_checked_at  when a Reader lookup last found no document
    progress_pushed    last reading position written to Reader (0..1)

Reading position: for an EPUB uploaded to Readwise Books, the book's progress
is the matching Reader document's reading_progress, which the Reader API can
set (the Books API can't). Catalog books have no such document; their progress
can't be set from outside the Readwise apps.
--]]

local Match = require("readwisebooks_match")
local Sessions = require("readwisebooks_sessions")

local Sync = {}

Sync.STATUS_MAP = {
    reading = "currently_reading",
    complete = "finished",
    abandoned = "paused", -- KOReader shows "abandoned" as "On hold"
}

function Sync.bookKey(b)
    if b.md5 and b.md5 ~= "" then return b.md5 end
    return "t:" .. tostring(b.title or "") .. "|" .. tostring(b.authors or "")
end

local Abort = {}
local function abort(err) error(setmetatable({ err = err }, Abort), 0) end
local function isFatal(err)
    return err.kind ~= "client"
end

Sync.PROGRESS_STEP = 0.005          -- ignore moves under half a percent
Sync.READER_RECHECK = 24 * 3600     -- look for a missing Reader document daily

local function errText(api, e)
    if api:isNull(e) then return "unknown error" end
    if type(e) ~= "table" then return tostring(e) end
    local code = (not api:isNull(e.code)) and e.code or nil
    local msg = (not api:isNull(e.message)) and e.message or nil
    if code and msg then return tostring(code) .. ": " .. msg end
    return tostring(code or msg or "unknown error")
end

local function deepcopy(t)
    if type(t) ~= "table" then return t end
    local c = {}
    for k, v in pairs(t) do c[k] = deepcopy(v) end
    return c
end

local function newReport(dry)
    return {
        dry_run = dry and true or false,
        sessions_sent = 0,
        sessions_skipped = 0,
        sessions_held = 0,
        books_linked = 0,
        books_created = 0,
        statuses_pushed = 0,
        progress_pushed = 0,
        reading_seconds = 0,
        unmatched = {},
        errors = {},
        books = {}, -- per book: { title, sessions }
    }
end

function Sync.run(ctx)
    local api, settings = ctx.api, ctx.settings or {}
    local dry = ctx.dry_run
    -- A dry run works on a copy so nothing it touches can leak into saved state.
    local state = dry and deepcopy(ctx.state) or ctx.state
    state.books = state.books or {}
    local now = ctx.now or os.time()
    local report = newReport(dry)
    local library, library_by_id
    local touched = {}

    local function bookState(key)
        local st = state.books[key]
        if not st then
            st = {}
            state.books[key] = st
        end
        return st
    end

    local function save()
        if not dry and ctx.save then ctx.save() end
    end

    local function ensureLibrary()
        if library then return end
        local ok, books = api:listAllBooks()
        if not ok then abort(books) end
        library, library_by_id = books, {}
        for _, b in ipairs(library) do library_by_id[b.id] = b end
    end

    -- Returns book_id (or "new" in a dry run), and whether it was just created.
    local function resolve(key, meta, initial_status, first_ts)
        local st = bookState(key)
        if st.book_id then return st.book_id, false end
        ensureLibrary()
        local found, reason = Match.find(library, meta)
        if found then
            report.books_linked = report.books_linked + 1
            if dry then return found.id, false end
            st.book_id, st.linked_by = found.id, reason
            save()
            return found.id, false
        end
        if not settings.create_missing or not meta.title then
            table.insert(report.unmatched, meta.title or key)
            return nil
        end
        report.books_created = report.books_created + 1
        if dry then return "new", true end

        local item = {
            product = {
                title = meta.title,
                author = meta.authors and meta.authors:gsub("\n", ", ") or nil,
                isbn = meta.isbns and meta.isbns[1] or nil,
            },
            status = Sync.STATUS_MAP[initial_status or "reading"] or "currently_reading",
        }
        if first_ts and item.status ~= "want_to_read" then
            item.started_reading_at = Sessions.iso8601(first_ts)
        end
        local ok, data = api:createBooks({ item })
        if not ok then
            if isFatal(data) then abort(data) end
            table.insert(report.errors, (meta.title or key) .. ": " .. errText(api, data))
            report.books_created = report.books_created - 1
            return nil
        end
        local res = data.results and data.results[1]
        if not res or (res.status ~= "created" and res.status ~= "existing") then
            table.insert(report.errors, (meta.title or key) .. ": " .. errText(api, res and res.error))
            report.books_created = report.books_created - 1
            return nil
        end
        if res.status == "existing" then
            report.books_created = report.books_created - 1
            report.books_linked = report.books_linked + 1
        end
        st.book_id = res.book_id
        st.linked_by = (res.status == "created") and "created" or "existing"
        st.last_status = initial_status or "reading"
        local slim = { id = res.book_id, title = meta.title, author = item.product.author,
                       status = item.status, started_reading_at = item.started_reading_at }
        table.insert(library, slim)
        library_by_id[res.book_id] = slim
        save()
        return res.book_id, true
    end

    local function sendBatch(key, st, title, batch, book_id, field)
        local items = {}
        for i, s in ipairs(batch) do
            items[i] = Sessions.payload(s, book_id, settings)
        end
        local ok, data = api:createSessions(items)
        if not ok then
            if isFatal(data) then abort(data) end
            if #batch > 1 then
                -- Request-level validation error: retry one by one to isolate it.
                for _, s in ipairs(batch) do
                    if not sendBatch(key, st, title, { s }, book_id, field) then return false end
                end
                return true
            end
            table.insert(report.errors, title .. ": " .. errText(api, data))
            report.sessions_skipped = report.sessions_skipped + 1
            st[field] = batch[1].last_row_ts
            save()
            return true
        end
        for i, res in ipairs(data.results or {}) do
            local s = batch[i]
            if res.status == "created" or res.status == "existing" then
                report.sessions_sent = report.sessions_sent + 1
                report.reading_seconds = report.reading_seconds + s.read_seconds
            else
                local code = (type(res.error) == "table") and res.error.code or nil
                if code == "not_found" then
                    -- The book is gone from the library; relink next time.
                    st.book_id, st.linked_by = nil, nil
                    table.insert(report.errors, title .. ": book not found in Readwise, will relink")
                    save()
                    return false
                end
                report.sessions_skipped = report.sessions_skipped + 1
                table.insert(report.errors, title .. ": " .. errText(api, res.error))
            end
            if s then
                if field == "watermark" and s.last_total and s.last_total > 0
                    and s.end_ts >= (st.last_read_ts or 0) then
                    st.last_percent = Sessions.percent(s.last_page, s.last_total, true)
                end
                st[field] = s.last_row_ts
                st.last_read_ts = math.max(st.last_read_ts or 0, s.end_ts)
                st.first_read_ts = math.min(st.first_read_ts or s.start_ts, s.start_ts)
            end
        end
        save()
        return true
    end

    -- range: { field = state field holding the watermark, floor = lower bound,
    --          before = optional upper bound }
    local function syncBook(b, range)
        local key = Sync.bookKey(b)
        if ctx.only_key and key ~= ctx.only_key then return end
        local field = range.field
        local st = state.books[key] or {}
        local wm = math.max(range.floor or 0, st[field] or 0)
        local rows = ctx.stats.rows(b.id, wm, range.before)
        local sessions = Sessions.group(rows, settings)
        local plan, held = Sessions.plan(sessions, {
            gap_seconds = settings.gap_seconds,
            min_session_seconds = settings.min_session_seconds,
            hold_open = ctx.hold_open,
            now = now,
        })
        report.sessions_held = report.sessions_held + held
        if #plan == 0 then return end
        st = bookState(key)
        touched[key] = true

        local meta = (ctx.meta and ctx.meta(key)) or {}
        meta.title = meta.title or b.title
        meta.authors = meta.authors or b.authors
        meta.isbns = meta.isbns or {}
        local title = meta.title or key

        local to_send = 0
        for _, e in ipairs(plan) do
            if e.action == "send" then to_send = to_send + 1 end
        end
        local book_id
        if to_send > 0 then
            book_id = resolve(key, meta, meta.status, plan[1].session.start_ts)
            if not book_id then return end
        end
        table.insert(report.books, { title = title, sessions = to_send })

        if dry then
            for _, e in ipairs(plan) do
                if e.action == "send" then
                    report.sessions_sent = report.sessions_sent + 1
                    report.reading_seconds = report.reading_seconds + e.session.read_seconds
                else
                    report.sessions_skipped = report.sessions_skipped + 1
                end
            end
            return
        end

        local i = 1
        while i <= #plan do
            local e = plan[i]
            if e.action == "skip" then
                report.sessions_skipped = report.sessions_skipped + 1
                st[field] = e.session.last_row_ts
                i = i + 1
            else
                local batch = {}
                while i <= #plan and plan[i].action == "send" and #batch < 10 do
                    table.insert(batch, plan[i].session)
                    i = i + 1
                end
                if not sendBatch(key, st, title, batch, book_id, field) then return end
            end
        end
        save()
    end

    local function finishedAt(c, st)
        local mod = c.status_modified
        if st.last_read_ts and mod and os.date("%Y-%m-%d", st.last_read_ts) == mod then
            return Sessions.iso8601(st.last_read_ts)
        end
        if mod and mod:match("^%d%d%d%d%-%d%d%-%d%d$") and mod ~= os.date("%Y-%m-%d", now) then
            return mod .. "T12:00:00Z"
        end
        return Sessions.iso8601(now)
    end

    local function syncStatuses()
        local floor_date = os.date("%Y-%m-%d", state.floor_ts or now)
        local updates, update_keys = {}, {}
        for _, c in ipairs(ctx.statusCandidates and ctx.statusCandidates() or {}) do
            local target = Sync.STATUS_MAP[c.status or ""]
            local key = c.key
            local st = state.books[key]
            local changed = target and c.status ~= (st and st.last_status)
            local eligible = (st and st.book_id) or touched[key]
                or (c.status_modified and c.status_modified >= floor_date)
            if changed and eligible and (not ctx.only_key or ctx.only_key == key) then
                local book_id, created = resolve(key, c, c.status, st and st.first_read_ts)
                st = state.books[key]
                if book_id and created then
                    report.statuses_pushed = report.statuses_pushed + 1
                elseif book_id then
                    ensureLibrary()
                    local lib = library_by_id[book_id]
                    local cur = lib and lib.status
                    if cur == target then
                        if not dry then st.last_status = c.status end
                    elseif target == "currently_reading" and st.last_status == nil
                        and (cur == "finished" or cur == "did_not_finish") then
                        -- Don't undo a shelf set in Readwise just because KOReader
                        -- still says "reading"; only follow later changes.
                        if not dry then st.last_status = c.status end
                    else
                        local item = { id = book_id, status = target }
                        if target == "finished" then
                            item.finished_reading_at = finishedAt(c, st)
                        elseif target == "currently_reading" and lib
                            and not lib.started_reading_at and st.first_read_ts then
                            item.started_reading_at = Sessions.iso8601(st.first_read_ts)
                        end
                        table.insert(updates, item)
                        table.insert(update_keys, { key = key, status = c.status, lib = lib })
                    end
                end
            end
        end
        if #updates == 0 then return end
        if dry then
            report.statuses_pushed = report.statuses_pushed + #updates
            return
        end
        local ok, data = api:updateBooks(updates)
        if not ok then
            if isFatal(data) then abort(data) end
            table.insert(report.errors, "status: " .. errText(api, data))
            return
        end
        for i, res in ipairs(data.results or {}) do
            local u = update_keys[i]
            if u and res.status == "updated" then
                report.statuses_pushed = report.statuses_pushed + 1
                state.books[u.key].last_status = u.status
                if u.lib then u.lib.status = updates[i].status end
            elseif u then
                table.insert(report.errors, "status: " .. errText(api, res.error))
            end
        end
        save()
    end

    -- Reading position -> Reader document's reading_progress, forward only.
    local reader_docs -- listed once per run, on first need
    local function findReaderDoc(key, st, meta)
        if st.reader_doc_id then
            local ok, doc = api:getReaderDoc(st.reader_doc_id)
            if not ok then return nil, doc end
            if doc then return doc end
            if not dry then st.reader_doc_id = nil end -- deleted; look again
        elseif st.reader_checked_at and now - st.reader_checked_at < Sync.READER_RECHECK then
            return nil
        end
        if not reader_docs then
            local ok, docs = api:listReaderEpubs()
            if not ok then return nil, docs end
            reader_docs = docs
        end
        local found = #reader_docs > 0 and Match.find(reader_docs, meta)
        if not found and #reader_docs > 0 then
            -- Try the title and author the book has in Readwise.
            ensureLibrary()
            local lib = library_by_id[st.book_id]
            if lib then
                found = Match.find(reader_docs, { title = lib.title, authors = lib.author })
            end
        end
        if not dry then
            st.reader_doc_id = found and found.id or nil
            st.reader_checked_at = (not found) and now or nil
            save()
        end
        return found or nil
    end

    local function syncProgress()
        local candidates, seen = {}, {}
        for _, c in ipairs(ctx.statusCandidates and ctx.statusCandidates() or {}) do
            if c.key and not seen[c.key] then
                seen[c.key] = true
                table.insert(candidates, c)
            end
        end
        for key in pairs(touched) do
            if not seen[key] then
                seen[key] = true
                table.insert(candidates, (ctx.meta and ctx.meta(key)) or { key = key })
            end
        end
        for _, c in ipairs(candidates) do
            local key = c.key
            local st = state.books[key]
            local pct = tonumber(c.percent)
            if not pct and st then pct = st.last_percent end
            if st and st.book_id and pct and (not ctx.only_key or ctx.only_key == key) then
                pct = math.max(0, math.min(1, pct))
                if not st.progress_pushed
                    or math.abs(pct - st.progress_pushed) >= Sync.PROGRESS_STEP then
                    local doc, err = findReaderDoc(key, st, c)
                    if err then
                        if isFatal(err) then abort(err) end
                        table.insert(report.errors, "position: " .. errText(api, err))
                        return
                    end
                    if doc then
                        local current = doc.reading_progress or 0
                        if pct > current + Sync.PROGRESS_STEP then
                            if dry then
                                report.progress_pushed = report.progress_pushed + 1
                            else
                                local ok, data = api:setReaderProgress(doc.id, pct)
                                if ok then
                                    report.progress_pushed = report.progress_pushed + 1
                                    st.progress_pushed = pct
                                    save()
                                elseif isFatal(data) then
                                    abort(data)
                                else
                                    table.insert(report.errors, (c.title or key)
                                        .. ": position: " .. errText(api, data))
                                end
                            end
                        elseif not dry then
                            -- Readwise is already at or past this point (read on
                            -- another device); don't pull it back.
                            st.progress_pushed = pct
                            save()
                        end
                    end
                end
            end
        end
    end

    local ok, err = pcall(function()
        -- Backfill (an "import past sessions" window below floor_ts) goes first,
        -- with its own watermarks, oldest data first.
        local bf = state.backfill
        if bf and not ctx.only_key then
            local range = { field = "bf_watermark", floor = bf.from, before = bf.to }
            local unmatched_before = #report.unmatched
            for _, b in ipairs(ctx.stats.listBooks(bf.from, bf.to)) do
                syncBook(b, range)
            end
            -- Keep the window open while some books still can't be matched, so
            -- their history is sent once they are linked.
            if not dry and #report.unmatched == unmatched_before then
                state.backfill = nil
                for _, st in pairs(state.books) do st.bf_watermark = nil end
                save()
            end
        end
        local range = { field = "watermark", floor = state.floor_ts or 0 }
        for _, b in ipairs(ctx.stats.listBooks(state.floor_ts or 0)) do
            syncBook(b, range)
        end
        if settings.sync_status then syncStatuses() end
        if settings.sync_progress then syncProgress() end
    end)
    if not ok then
        if getmetatable(err) == Abort then
            report.aborted = err.err
        else
            report.aborted = { kind = "internal", message = tostring(err) }
        end
    end
    if not dry then
        state.last_sync = {
            at = now,
            sent = report.sessions_sent,
            errors = #report.errors,
            aborted = report.aborted and report.aborted.kind or nil,
        }
        save()
    end
    return report
end

return Sync
