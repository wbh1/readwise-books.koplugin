-- In-memory fake of the Readwise Books API, used as a transport.
local Fake = {}
Fake.__index = Fake
Fake.null = setmetatable({}, { __tostring = function() return "null" end })

function Fake.new(o)
    local self = setmetatable(o or {}, Fake)
    self.books = self.books or {}
    self.reader_docs = self.reader_docs or {} -- { id, title, author, source_url, reading_progress, category }
    self.reader_page_size = self.reader_page_size or 100
    self.sessions = {}
    self.calls = {}
    self.page_size = self.page_size or 1000
    self.next_book_id = 1000
    self.next_session_id = 5000
    self.fail = {} -- queue of { code=, body=, headers= } / { network = true } for upcoming requests
    return self
end

local function parse(url)
    local path, q = url:match("^https://readwise%.io/books/api/v1([^?]*)%??(.*)$")
    if not path then
        path, q = url:match("^https://readwise%.io/api/v3([^?]*)%??(.*)$")
        if path then path = "reader:" .. path end
    end
    local query = {}
    for k, v in (q or ""):gmatch("([^&=]+)=([^&]*)") do query[k] = v:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end) end
    return path, query
end

local function nullable(v) if v == nil then return Fake.null end return v end

function Fake:bookJson(b)
    return {
        id = b.id, title = b.title, author = nullable(b.author), status = b.status,
        started_reading_at = nullable(b.started_reading_at),
        finished_reading_at = nullable(b.finished_reading_at),
        product = b.isbn and { isbn = b.isbn, title = b.title } or Fake.null,
    }
end

function Fake:transport()
    return function(req)
        table.insert(self.calls, { method = req.method, url = req.url, body = req.body, headers = req.headers })
        if #self.fail > 0 then
            local f = table.remove(self.fail, 1)
            if f.network then return nil, nil, nil, "timeout" end
            return f.code, f.body, f.headers or {}
        end
        if req.headers.Authorization ~= "Token good" then
            return 401, { code = "unauthenticated", message = "bad token" }, {}
        end
        local path, query = parse(req.url)
        if req.method == "GET" and path == "reader:/list/" then
            local match = {}
            for _, d in ipairs(self.reader_docs) do
                if (not query.id or d.id == query.id)
                    and (not query.category or (d.category or "epub") == query.category) then
                    table.insert(match, d)
                end
            end
            local start = tonumber(query.pageCursor or "1") or 1
            local results = {}
            for i = start, math.min(#match, start + self.reader_page_size - 1) do
                local d = match[i]
                table.insert(results, { id = d.id, title = d.title, author = nullable(d.author),
                    source_url = nullable(d.source_url), category = d.category or "epub",
                    reading_progress = d.reading_progress or 0 })
            end
            local nxt = Fake.null
            if start + self.reader_page_size <= #match then nxt = tostring(start + self.reader_page_size) end
            return 200, { count = #match, results = results, nextPageCursor = nxt }, {}
        elseif req.method == "PATCH" and path and path:match("^reader:/update/") then
            local id = path:match("^reader:/update/([^/]+)/$")
            for _, d in ipairs(self.reader_docs) do
                if d.id == id then
                    for k, v in pairs(req.body) do d[k] = v end
                    return 200, { id = d.id, url = "https://read.readwise.io/read/" .. d.id }, {}
                end
            end
            return 404, { detail = "Not found." }, {}
        elseif req.method == "GET" and path == "/books" then
            local start = tonumber(query.cursor or "1") or 1
            local results = {}
            for i = start, math.min(#self.books, start + self.page_size - 1) do
                table.insert(results, self:bookJson(self.books[i]))
            end
            local nxt = Fake.null
            if start + self.page_size <= #self.books then
                nxt = "https://readwise.io/books/api/v1/books?cursor=" .. (start + self.page_size)
            end
            return 200, { results = results, next = nxt }, {}
        elseif req.method == "POST" and path == "/books" then
            local results = {}
            for _, item in ipairs(req.body.items) do
                local found
                for _, b in ipairs(self.books) do
                    if item.product.isbn and b.isbn == item.product.isbn then found = b end
                end
                if found then
                    table.insert(results, { status = "existing", book_id = found.id, error = Fake.null })
                else
                    self.next_book_id = self.next_book_id + 1
                    local b = { id = self.next_book_id, title = item.product.title, author = item.product.author,
                                isbn = item.product.isbn, status = item.status,
                                started_reading_at = item.started_reading_at }
                    table.insert(self.books, b)
                    table.insert(results, { status = "created", book_id = b.id, error = Fake.null })
                end
            end
            return 200, { results = results }, {}
        elseif req.method == "PATCH" and path == "/books" then
            local results = {}
            for _, item in ipairs(req.body.items) do
                local found
                for _, b in ipairs(self.books) do if b.id == item.id then found = b end end
                if found then
                    for k, v in pairs(item) do if k ~= "id" then found[k] = v end end
                    table.insert(results, { id = item.id, status = "updated", error = Fake.null })
                else
                    table.insert(results, { id = item.id, status = "error", error = { code = "not_found" } })
                end
            end
            return 200, { results = results }, {}
        elseif req.method == "POST" and path == "/sessions" then
            assert(#req.body.items >= 1 and #req.body.items <= 10, "batch size")
            local results = {}
            for _, item in ipairs(req.body.items) do
                local ok_book = false
                for _, b in ipairs(self.books) do if b.id == item.book_id then ok_book = true end end
                if not ok_book then
                    table.insert(results, { status = "error", session_id = Fake.null, error = { code = "not_found", message = "book" } })
                elseif self.reject_session and self.reject_session(item) then
                    table.insert(results, { status = "error", session_id = Fake.null, error = { code = "invalid_value", message = "nope" } })
                else
                    self.next_session_id = self.next_session_id + 1
                    item.id = self.next_session_id
                    table.insert(self.sessions, item)
                    table.insert(results, { status = "created", session_id = item.id, error = Fake.null })
                end
            end
            return 200, { results = results }, {}
        end
        return 404, { code = "not_found", message = "path" }, {}
    end
end

function Fake:readerCount(method, path)
    local n = 0
    for _, c in ipairs(self.calls) do
        if c.method == method and c.url:find("/api/v3" .. path, 1, true) then n = n + 1 end
    end
    return n
end

function Fake:count(method, path)
    local n = 0
    for _, c in ipairs(self.calls) do
        if c.method == method and c.url:find("/books/api/v1" .. path, 1, true) then n = n + 1 end
    end
    return n
end

return Fake
