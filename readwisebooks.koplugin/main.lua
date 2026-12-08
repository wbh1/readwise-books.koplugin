--[[--
Readwise Books sync for KOReader.

Sends the reading sessions KOReader's statistics plugin records to
Readwise Books (https://readwise.io/books_api), and keeps the book's shelf
(reading / finished / on hold) in step.

@module koplugin.ReadwiseBooks
--]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local DocSettings = require("docsettings")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local ReadHistory = require("readhistory")
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local socket = require("socket")
local socketutil = require("socketutil")
local _ = require("gettext")
local T = require("ffi/util").template

local Api = require("readwisebooks_api")
local Match = require("readwisebooks_match")
local StatsDB = require("readwisebooks_statsdb")
local Sync = require("readwisebooks_sync")

local SETTINGS_KEY = "readwisebooks"
local STATE_FILE = DataStorage:getSettingsDir() .. "/readwisebooks_state.lua"
local HISTORY_SCAN = 40 -- recent history entries checked for shelf changes

local DEFAULTS = {
    auto_sync = true,
    gap_minutes = 10,
    min_session_seconds = 60,
    create_missing = true,
    sync_status = true,
    sync_progress = true,
    publish_to_feed = false,
}

-- Shared by every instance (file manager and reader each create one).
local shared = {
    state_settings = nil,
    syncing = false,
    pending = false,
}

local function stateSettings()
    if not shared.state_settings then
        shared.state_settings = LuaSettings:open(STATE_FILE)
    end
    return shared.state_settings
end

local function loadState()
    local s = stateSettings()
    local state = s:readSetting("state")
    if type(state) ~= "table" then
        state = { books = {} }
        s:saveSetting("state", state)
    end
    state.books = state.books or {}
    return state
end

local function saveState()
    stateSettings():flush()
end

-- HTTP transport for readwisebooks_api, on KOReader's LuaSocket + rapidjson.
local function makeTransport(block_timeout, total_timeout)
    return function(req)
        local sink = {}
        local headers = {}
        for k, v in pairs(req.headers or {}) do headers[k] = v end
        local body_json
        if req.body ~= nil then
            local err
            body_json, err = rapidjson.encode(req.body)
            if not body_json then return nil, nil, nil, "cannot encode body: " .. tostring(err) end
            headers["Content-Type"] = "application/json"
            headers["Content-Length"] = tostring(#body_json)
        end
        socketutil:set_timeout(block_timeout, total_timeout)
        local code, resp_headers, status = socket.skip(1, http.request{
            url = req.url,
            method = req.method,
            headers = headers,
            source = body_json and ltn12.source.string(body_json) or nil,
            sink = ltn12.sink.table(sink),
        })
        socketutil:reset_timeout()
        if type(code) ~= "number" then
            return nil, nil, nil, status or code
        end
        local data
        local raw = table.concat(sink)
        if raw ~= "" then
            local ok, decoded = pcall(rapidjson.decode, raw)
            if ok then data = decoded end
        end
        return code, data, resp_headers
    end
end

local function isDevice(name)
    local f = Device[name]
    return type(f) == "function" and f(Device) or false
end

local function deviceInfo()
    local vendor = (isDevice("isKobo") and "Kobo")
        or (isDevice("isKindle") and "Amazon")
        or (isDevice("isPocketBook") and "PocketBook")
        or (isDevice("isRemarkable") and "reMarkable")
        or (isDevice("isCervantes") and "Cervantes")
        or (isDevice("isAndroid") and "Android")
        or nil
    local model = Device.model and tostring(Device.model):gsub("^Kobo_", "") or nil
    if model then model = "KOReader " .. model:sub(1, 80) else model = "KOReader" end
    return {
        model = model,
        vendor = vendor,
        type = isDevice("hasEinkScreen") and "E-Reader" or "Tablet",
    }
end

local function formatDuration(sec)
    sec = math.floor(sec or 0)
    local h, m = math.floor(sec / 3600), math.floor((sec % 3600) / 60)
    if h > 0 then return T(_("%1 h %2 min"), h, m) end
    return T(_("%1 min"), m)
end

local function joinTitles(list, max)
    local out = {}
    for i = 1, math.min(#list, max) do table.insert(out, "• " .. tostring(list[i])) end
    if #list > max then table.insert(out, T(_("… and %1 more"), #list - max)) end
    return table.concat(out, "\n")
end

local function abortText(err)
    if err.kind == "unauthorized" then
        return _("Readwise rejected the access token. Set a new one under Readwise Books › Access token.")
    elseif err.kind == "forbidden" then
        return _("This Readwise account can't use Readwise Books (no Books access).")
    elseif err.kind == "rate_limited" then
        return _("Readwise asked to slow down. Progress so far is saved; sync again in a minute.")
    elseif err.kind == "network" then
        return T(_("Couldn't reach Readwise: %1"), err.message or "")
    end
    return T(_("Sync stopped: %1"), err.message or err.kind or "?")
end

local function reportText(r)
    local lines = {}
    if r.aborted then table.insert(lines, abortText(r.aborted)) end
    if r.dry_run then
        table.insert(lines, T(_("Next sync would send %1 session(s), %2 of reading."),
            r.sessions_sent, formatDuration(r.reading_seconds)))
    elseif r.sessions_sent > 0 or not r.aborted then
        table.insert(lines, T(_("Sent %1 session(s), %2 of reading."),
            r.sessions_sent, formatDuration(r.reading_seconds)))
    end
    local per_book = {}
    for _, b in ipairs(r.books) do
        if b.sessions > 0 then table.insert(per_book, T("%1 (%2)", b.title, b.sessions)) end
    end
    if #per_book > 0 then table.insert(lines, joinTitles(per_book, 5)) end
    if r.books_created > 0 then
        table.insert(lines, T(r.dry_run and _("%1 book(s) would be added to your library.")
            or _("%1 book(s) added to your library."), r.books_created))
    end
    if r.statuses_pushed > 0 then
        table.insert(lines, T(r.dry_run and _("%1 shelf change(s) would be sent.")
            or _("%1 shelf change(s) sent."), r.statuses_pushed))
    end
    if r.progress_pushed > 0 then
        table.insert(lines, T(r.dry_run and _("Reading position would be updated for %1 book(s).")
            or _("Reading position updated for %1 book(s)."), r.progress_pushed))
    end
    if r.sessions_held > 0 then
        table.insert(lines, T(_("%1 short session(s) still in progress; they'll go next time."), r.sessions_held))
    end
    if #r.unmatched > 0 then
        table.insert(lines, _("Not found in your Readwise library (link them from the book's menu, or turn on adding missing books):"))
        table.insert(lines, joinTitles(r.unmatched, 5))
    end
    if #r.errors > 0 then
        table.insert(lines, _("Errors:"))
        table.insert(lines, joinTitles(r.errors, 3))
    end
    return table.concat(lines, "\n\n")
end

local ReadwiseBooks = WidgetContainer:extend{
    name = "readwisebooks",
    is_doc_only = false,
}

function ReadwiseBooks:init()
    self.settings = G_reader_settings:readSetting(SETTINGS_KEY, {})
    for k, v in pairs(DEFAULTS) do
        if self.settings[k] == nil then self.settings[k] = v end
    end
    self:readTokenFile()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

-- Typing a long token on an e-reader keyboard is painful, so a token can be
-- dropped in the plugin folder as token.txt over USB. It is moved into
-- KOReader's settings and the file is deleted.
function ReadwiseBooks:readTokenFile()
    if not self.path then return end
    local file = self.path .. "/token.txt"
    local f = io.open(file, "r")
    if not f then return end
    local token = (f:read("*a") or ""):gsub("^%s+", ""):gsub("%s+$", "")
    f:close()
    if token ~= "" then
        self.settings.token = token
        G_reader_settings:flush()
        logger.info("ReadwiseBooks: token imported from token.txt")
    end
    os.remove(file)
end

function ReadwiseBooks:onDispatcherRegisterActions()
    Dispatcher:registerAction("readwisebooks_sync", {
        category = "none", event = "ReadwiseBooksSync",
        title = _("Readwise Books: sync now"), general = true,
    })
end

function ReadwiseBooks:hasToken()
    return type(self.settings.token) == "string" and self.settings.token ~= ""
end

-------------------------------------------------------------------------------
-- Book metadata from the open book and from recent history sidecars
-------------------------------------------------------------------------------

local function metaFrom(props, summary, percent)
    props = props or {}
    summary = summary or {}
    return {
        percent = tonumber(percent),
        title = props.title ~= "" and props.title or nil,
        authors = props.authors ~= "" and props.authors or nil,
        isbns = Match.extractIsbns(props.identifiers),
        status = summary.status,
        status_modified = summary.modified,
    }
end

function ReadwiseBooks:currentDocMeta()
    if not (self.ui and self.ui.document and self.ui.doc_settings) then return nil end
    local md5 = self.ui.doc_settings:readSetting("partial_md5_checksum")
    if not md5 then return nil end
    local m = metaFrom(self.ui.doc_props, self.ui.doc_settings:readSetting("summary"),
        self:livePercent() or self.ui.doc_settings:readSetting("percent_finished"))
    m.key = md5
    return m
end

--- Position in the open book (0..1), as the status bar shows it.
function ReadwiseBooks:livePercent()
    local ok, pct = pcall(function()
        local footer = self.ui.view and self.ui.view.footer
        if footer and footer.percent_finished then return footer.percent_finished end
        local page = self.ui:getCurrentPage()
        local total = self.ui.document:getPageCount()
        if page and total and total > 0 then return page / total end
    end)
    return ok and tonumber(pct) or nil
end

--- Builds { [md5] = meta } from recent history, plus the open book.
function ReadwiseBooks:collectMeta(current)
    local index, list = {}, {}
    local function add(m)
        if m and m.key and not index[m.key] then
            index[m.key] = m
            table.insert(list, m)
        end
    end
    add(current)
    pcall(function() ReadHistory:reload() end)
    for i, item in ipairs(ReadHistory.hist or {}) do
        if i > HISTORY_SCAN then break end
        local file = item.file
        if file and not item.dim and lfs.attributes(file, "mode") == "file"
            and DocSettings:hasSidecarFile(file) then
            local ok, ds = pcall(DocSettings.open, DocSettings, file)
            if ok and ds then
                local md5 = ds:readSetting("partial_md5_checksum")
                if md5 then
                    local m = metaFrom(ds:readSetting("doc_props"), ds:readSetting("summary"),
                        ds:readSetting("percent_finished"))
                    m.key = md5
                    add(m)
                end
            end
        end
    end
    return index, list
end

-------------------------------------------------------------------------------
-- Sync
-------------------------------------------------------------------------------

function ReadwiseBooks:makeApi(interactive)
    local block, total
    if interactive then
        block, total = socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT
    else
        block, total = 5, 15
    end
    return Api.new{
        token = self.settings.token,
        transport = makeTransport(block, total),
        null = rapidjson.null,
    }
end

--- Runs a sync. Assumes the network is up.
-- @param opts.interactive show results / errors
-- @param opts.dry_run read only
-- @param opts.only_current only the open book (used on suspend)
-- @param opts.hold_open hold back sessions that may still be growing
-- @param opts.current_meta metadata snapshot of a book that was just closed
-- @return report or nil
function ReadwiseBooks:doSync(opts)
    opts = opts or {}
    if shared.syncing then return end
    if not self:hasToken() then
        if opts.interactive then
            UIManager:show(InfoMessage:new{ text = _("Set your Readwise access token first (Readwise Books › Access token).") })
        end
        return
    end
    if not StatsDB.exists() then
        if opts.interactive then
            UIManager:show(InfoMessage:new{ text = _("No reading statistics found. Enable the Reading statistics plugin; sessions come from it.") })
        end
        return
    end
    -- Flush page turns the statistics plugin still holds in memory (not needed
    -- after a book was closed: the statistics plugin flushed it then).
    if not opts.current_meta and self.ui and self.ui.document
        and self.ui.statistics and self.ui.statistics.insertDB then
        pcall(self.ui.statistics.insertDB, self.ui.statistics)
    end

    shared.syncing = true
    local state = loadState()
    if not state.floor_ts then
        -- First sync: start from now; older history only via "Import past sessions".
        state.floor_ts = os.time()
        saveState()
    end
    local current = opts.current_meta or self:currentDocMeta()
    local index, list
    if opts.only_current then
        index, list = {}, {}
        if current then index[current.key] = current; list[1] = current end
    else
        index, list = self:collectMeta(current)
    end

    local ok, report = pcall(Sync.run, {
        api = self:makeApi(opts.interactive),
        state = state,
        save = saveState,
        stats = StatsDB,
        meta = function(key) return index[key] end,
        statusCandidates = function() return list end,
        settings = {
            gap_seconds = (self.settings.gap_minutes or 10) * 60,
            min_session_seconds = self.settings.min_session_seconds or 60,
            create_missing = self.settings.create_missing,
            sync_status = self.settings.sync_status,
            sync_progress = self.settings.sync_progress,
            publish_to_feed = self.settings.publish_to_feed,
            device = deviceInfo(),
        },
        now = os.time(),
        dry_run = opts.dry_run,
        hold_open = opts.hold_open,
        only_key = opts.only_current and current and current.key or nil,
    })
    shared.syncing = false

    if not ok then
        logger.warn("ReadwiseBooks: sync failed", report)
        if opts.interactive then
            UIManager:show(InfoMessage:new{ text = T(_("Readwise Books sync failed: %1"), tostring(report)) })
        end
        return
    end
    logger.dbg("ReadwiseBooks: sync report", report)
    shared.pending = report.aborted ~= nil
    if opts.interactive then
        UIManager:show(InfoMessage:new{ text = reportText(report) })
    elseif report.aborted and (report.aborted.kind == "unauthorized" or report.aborted.kind == "forbidden") then
        UIManager:show(Notification:new{ text = abortText(report.aborted) })
    elseif report.sessions_sent > 0 then
        UIManager:show(Notification:new{
            text = T(_("Readwise Books: %1 session(s) synced"), report.sessions_sent),
        })
    end
    return report
end

function ReadwiseBooks:syncNow(dry_run)
    if not self:hasToken() then
        return self:doSync{ interactive = true }
    end
    if NetworkMgr:willRerunWhenOnline(function() self:syncNow(dry_run) end) then
        return
    end
    UIManager:show(InfoMessage:new{ text = _("Syncing with Readwise Books…"), timeout = 1 })
    UIManager:scheduleIn(0.5, function()
        self:doSync{ interactive = true, dry_run = dry_run }
    end)
end

function ReadwiseBooks:onReadwiseBooksSync()
    self:syncNow(false)
    return true
end

-- Automatic sync: only when the network is already up; otherwise remember
-- that something is pending and send it when Wi-Fi next connects.
function ReadwiseBooks:autoSync(opts)
    if not (self.settings.auto_sync and self:hasToken()) then return end
    if NetworkMgr:isOnline() then
        self:doSync(opts)
    else
        shared.pending = true
    end
end

function ReadwiseBooks:onCloseDocument()
    if not (self.settings.auto_sync and self:hasToken()) then return end
    local snapshot = self:currentDocMeta()
    -- Let the statistics plugin write its last page first.
    UIManager:scheduleIn(1, function()
        self:autoSync{ current_meta = snapshot }
    end)
end

function ReadwiseBooks:onSuspend()
    if not (self.settings.auto_sync and self:hasToken()) then return end
    if self.ui and self.ui.document then
        -- The session may continue after wake-up, so it is sent on a later sync.
        self:autoSync{ only_current = true, hold_open = true }
    end
end

function ReadwiseBooks:onNetworkConnected()
    if not (self.settings.auto_sync and self:hasToken()) then return end
    UIManager:scheduleIn(3, function()
        if NetworkMgr:isOnline() then self:doSync{} end
    end)
end

-------------------------------------------------------------------------------
-- Linking the open book by hand
-------------------------------------------------------------------------------

function ReadwiseBooks:linkCurrentBook()
    local current = self:currentDocMeta()
    if not current then return end
    if NetworkMgr:willRerunWhenOnline(function() self:linkCurrentBook() end) then return end
    local dialog
    dialog = InputDialog:new{
        title = _("Find book in your Readwise library"),
        input = current.title or "",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Search"), is_enter_default = true, callback = function()
                local q = dialog:getInputText()
                UIManager:close(dialog)
                self:showLinkResults(current, q)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ReadwiseBooks:showLinkResults(current, q)
    local api = self:makeApi(true)
    local ok, books = api:listAllBooks()
    if not ok then
        UIManager:show(InfoMessage:new{ text = abortText(books) })
        return
    end
    local needle = select(1, Match.normalizeTitle(q)) or ""
    local hits = {}
    for _, b in ipairs(books) do
        local full = Match.normalizeTitle(b.title or "") or ""
        if b.status ~= "deleted" and (needle == "" or full:find(needle, 1, true)) then
            table.insert(hits, b)
        end
    end
    if #hits == 0 then
        UIManager:show(InfoMessage:new{ text = _("No matching book in your Readwise library.") })
        return
    end
    local buttons = {}
    for i = 1, math.min(#hits, 8) do
        local b = hits[i]
        table.insert(buttons, {{
            text = T("%1 — %2 (%3)", b.title or "?", b.author or "?", b.status or ""),
            callback = function()
                UIManager:close(self._link_dialog)
                local state = loadState()
                state.books[current.key] = state.books[current.key] or {}
                state.books[current.key].book_id = b.id
                state.books[current.key].linked_by = "manual"
                saveState()
                UIManager:show(InfoMessage:new{ text = T(_("Linked to “%1”."), b.title or "?") })
            end,
        }})
    end
    table.insert(buttons, {{ text = _("Cancel"), callback = function() UIManager:close(self._link_dialog) end }})
    self._link_dialog = ButtonDialog:new{
        title = #hits > 8 and T(_("%1 matches; showing 8"), #hits) or _("Pick the book"),
        buttons = buttons,
    }
    UIManager:show(self._link_dialog)
end

function ReadwiseBooks:currentLinkText()
    local current = self:currentDocMeta()
    if not current then return _("This book: not open") end
    local st = loadState().books[current.key]
    if st and st.book_id then
        return T(_("This book: linked (%1)"), st.linked_by or "?")
    end
    return _("This book: not linked yet")
end

-------------------------------------------------------------------------------
-- Import past sessions
-------------------------------------------------------------------------------

function ReadwiseBooks:importPast()
    if not self:hasToken() then return self:doSync{ interactive = true } end
    local state = loadState()
    local now = os.time()
    local floor = state.floor_ts or now
    local function choose(days)
        UIManager:close(self._import_dialog)
        local from
        if days then
            from = now - days * 86400
        else
            from = (StatsDB.exists() and StatsDB.firstRowTime() or floor) - 1
        end
        if from >= floor then
            UIManager:show(InfoMessage:new{ text = _("That period is already covered by sync.") })
            return
        end
        self:confirmImport(from, floor)
    end
    self._import_dialog = ButtonDialog:new{
        title = _("Send reading sessions recorded before sync was set up.\nSessions already sent are never sent twice."),
        buttons = {
            {{ text = _("Last 7 days"), callback = function() choose(7) end }},
            {{ text = _("Last 30 days"), callback = function() choose(30) end }},
            {{ text = _("Last 365 days"), callback = function() choose(365) end }},
            {{ text = _("Everything"), callback = function() choose(nil) end }},
            {{ text = _("Cancel"), callback = function() UIManager:close(self._import_dialog) end }},
        },
    }
    UIManager:show(self._import_dialog)
end

function ReadwiseBooks:confirmImport(from, to)
    if NetworkMgr:willRerunWhenOnline(function() self:confirmImport(from, to) end) then return end
    local state = loadState()
    local prev = state.backfill
    -- Preview with a dry run over the window.
    state.backfill = { from = from, to = to }
    local report = self:doSync{ dry_run = true }
    state.backfill = prev
    if not report then return end
    if report.aborted then
        UIManager:show(InfoMessage:new{ text = abortText(report.aborted) })
        return
    end
    local text = T(_("Import past reading from %1?\n\n%2"), os.date("%Y-%m-%d", from), reportText(report))
    UIManager:show(ConfirmBox:new{
        text = text .. "\n\n" .. _("Imported sessions earn XP in Readwise Books like any other session."),
        ok_text = _("Import"),
        ok_callback = function()
            local s = loadState()
            s.backfill = { from = from, to = to }
            saveState()
            self:syncNow(false)
        end,
    })
end

-------------------------------------------------------------------------------
-- Menu
-------------------------------------------------------------------------------

function ReadwiseBooks:setToken(touchmenu_instance)
    local dialog
    dialog = InputDialog:new{
        title = _("Readwise access token"),
        description = _("Get it at readwise.io/access_token"),
        input = self.settings.token or "",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local token = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                self.settings.token = token ~= "" and token or nil
                UIManager:close(dialog)
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ReadwiseBooks:testToken()
    if NetworkMgr:willRerunWhenOnline(function() self:testToken() end) then return end
    local ok, err = self:makeApi(true):ping()
    UIManager:show(InfoMessage:new{
        text = ok and _("Connected to Readwise Books.") or abortText(err),
    })
end

local function toggle(self, key, text, help)
    return {
        text = text,
        help_text = help,
        checked_func = function() return self.settings[key] end,
        callback = function() self.settings[key] = not self.settings[key] end,
    }
end

function ReadwiseBooks:addToMainMenu(menu_items)
    menu_items.readwisebooks = {
        text = _("Readwise Books"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Sync now"),
                enabled_func = function() return self:hasToken() end,
                callback = function() self:syncNow(false) end,
            },
            {
                text = _("Preview next sync"),
                enabled_func = function() return self:hasToken() end,
                callback = function() self:syncNow(true) end,
                separator = true,
            },
            {
                text_func = function() return self:currentLinkText() end,
                enabled_func = function() return self.ui.document ~= nil and self:hasToken() end,
                sub_item_table = {
                    {
                        text = _("Link to a book in my library…"),
                        callback = function() self:linkCurrentBook() end,
                    },
                    {
                        text = _("Unlink"),
                        callback = function()
                            local current = self:currentDocMeta()
                            local st = current and loadState().books[current.key]
                            if st then
                                st.book_id, st.linked_by = nil, nil
                                saveState()
                            end
                        end,
                    },
                },
                separator = true,
            },
            {
                text_func = function()
                    return self:hasToken() and _("Access token: set") or _("Access token: not set")
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance) self:setToken(touchmenu_instance) end,
            },
            {
                text = _("Test connection"),
                enabled_func = function() return self:hasToken() end,
                callback = function() self:testToken() end,
                separator = true,
            },
            toggle(self, "auto_sync", _("Sync automatically"),
                _("Sync when you close a book or the device sleeps, if Wi-Fi is on; anything left over goes the next time Wi-Fi connects. Never turns Wi-Fi on by itself.")),
            toggle(self, "sync_status", _("Sync book status"),
                _("Mirror KOReader's book status to your Readwise shelf: reading → Currently reading, finished → Finished, on hold → Paused.")),
            toggle(self, "sync_progress", _("Sync reading position"),
                _("Move the book's progress in Readwise up to where you are in KOReader. Works for EPUBs you uploaded to Readwise Books, not for catalog books. Only moves forward, so it won't undo reading you did in the Readwise app. The Readwise apps will then open the book at this point.")),
            toggle(self, "create_missing", _("Add missing books to my library"),
                _("If a book can't be matched by ISBN or title and author, add it to Readwise Books. Off: such books are listed after sync and you can link them by hand.")),
            toggle(self, "publish_to_feed", _("Post sessions to my feed"),
                _("Synced sessions appear on your public Readwise Books feed.")),
            {
                text_func = function()
                    return T(_("New session after %1 min idle"), self.settings.gap_minutes)
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    UIManager:show(SpinWidget:new{
                        title_text = _("Idle gap that ends a session"),
                        value = self.settings.gap_minutes,
                        value_min = 2, value_max = 120, value_step = 1, value_hold_step = 10,
                        default_value = DEFAULTS.gap_minutes,
                        unit = "min",
                        callback = function(spin)
                            self.settings.gap_minutes = spin.value
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        end,
                    })
                end,
            },
            {
                text_func = function()
                    return T(_("Ignore sessions under %1 s"), self.settings.min_session_seconds)
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    UIManager:show(SpinWidget:new{
                        title_text = _("Shortest session to send"),
                        value = self.settings.min_session_seconds,
                        value_min = 0, value_max = 900, value_step = 10, value_hold_step = 60,
                        default_value = DEFAULTS.min_session_seconds,
                        unit = "s",
                        callback = function(spin)
                            self.settings.min_session_seconds = spin.value
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        end,
                    })
                end,
                separator = true,
            },
            {
                text = _("Import past sessions…"),
                enabled_func = function() return self:hasToken() end,
                callback = function() self:importPast() end,
            },
            {
                text_func = function()
                    local ls = loadState().last_sync
                    if not ls then return _("Last sync: never") end
                    return T(_("Last sync: %1, %2 sent"), os.date("%Y-%m-%d %H:%M", ls.at), ls.sent or 0)
                end,
                enabled_func = function() return false end,
            },
            {
                text = _("Forget sync history…"),
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = _("Forget which sessions were sent and which books are linked?\n\nSessions already in Readwise stay there. Sync restarts from now; importing past sessions afterwards would send duplicates."),
                        ok_text = _("Forget"),
                        ok_callback = function()
                            stateSettings():saveSetting("state", { books = {} })
                            saveState()
                        end,
                    })
                end,
            },
        },
    }
end

return ReadwiseBooks
