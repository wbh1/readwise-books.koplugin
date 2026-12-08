--[[--
Small client for the Readwise Books API v1 (https://readwise.io/books_api).

The HTTP layer is injected so this module can be tested without a network:
    transport(req) -> code, body_table, headers, err
where req = { method, url, headers, body (Lua table or nil) }.
--]]

local Api = {}
Api.__index = Api

Api.BASE_URL = "https://readwise.io/books/api/v1"
-- Reader API v3 (https://readwise.io/reader_api): an EPUB uploaded to Readwise
-- Books is also a Reader document, and the book's progress mirrors that
-- document's reading_progress. Same token.
Api.READER_URL = "https://readwise.io/api/v3"
Api.BATCH_CREATE = 10 -- POST /books and POST /sessions take 1..10 items
Api.BATCH_UPDATE = 100

--- @param o.token personal access token from readwise.io/access_token
--- @param o.transport function (see above)
--- @param o.null the JSON decoder's null sentinel, if any
function Api.new(o)
    local self = setmetatable({}, Api)
    self.token = o.token
    self.transport = o.transport
    self.base_url = o.base_url or Api.BASE_URL
    self.reader_url = o.reader_url or Api.READER_URL
    self.null = o.null
    return self
end

--- True for nil and for the JSON null sentinel.
function Api:isNull(v)
    return v == nil or (self.null ~= nil and v == self.null)
end

local function urlencode(s)
    return (tostring(s):gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function buildQuery(query)
    if not query then return "" end
    local keys = {}
    for k in pairs(query) do table.insert(keys, k) end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
        table.insert(parts, urlencode(k) .. "=" .. urlencode(query[k]))
    end
    if #parts == 0 then return "" end
    return "?" .. table.concat(parts, "&")
end

--- Performs one request.
-- @return ok, data_or_error, code, headers
-- On failure the error is a table { kind, message, retry_after }, where kind is
-- "network", "unauthorized", "forbidden", "rate_limited", "client" or "server".
function Api:request(method, path_or_url, query, body)
    local url = path_or_url:match("^https?://") and (path_or_url .. buildQuery(query))
        or (self.base_url .. path_or_url .. buildQuery(query))
    local headers = {
        ["Authorization"] = "Token " .. (self.token or ""),
        ["Accept"] = "application/json",
    }
    local code, data, resp_headers, err = self.transport({
        method = method, url = url, headers = headers, body = body,
    })
    code = tonumber(code)
    if not code then
        return false, { kind = "network", message = tostring(err or "network unreachable") }
    end
    if code >= 200 and code < 300 then
        return true, data, code, resp_headers
    end
    local message
    if type(data) == "table" and type(data.message) == "string" then
        message = data.message
    end
    local e = { code = code, message = message or ("HTTP " .. code) }
    if code == 401 then
        e.kind = "unauthorized"
    elseif code == 403 then
        e.kind = "forbidden"
    elseif code == 429 then
        e.kind = "rate_limited"
        local h = resp_headers or {}
        e.retry_after = tonumber(h["retry-after"] or h["Retry-After"])
    elseif code >= 500 then
        e.kind = "server"
    else
        e.kind = "client"
    end
    return false, e, code, resp_headers
end

--- Checks the token. Returns ok, err.
function Api:ping()
    local ok, err = self:request("GET", "/books", { limit = 1 })
    if ok then return true end
    return false, err
end

local function slimBook(api, b)
    local p = (not api:isNull(b.product)) and b.product or nil
    local function val(v) if api:isNull(v) then return nil end return v end
    return {
        id = b.id,
        title = val(b.title),
        author = val(b.author),
        status = val(b.status),
        started_reading_at = val(b.started_reading_at),
        finished_reading_at = val(b.finished_reading_at),
        isbn = p and val(p.isbn) or nil,
        product_title = p and val(p.title) or nil,
    }
end

--- Lists the whole library (slim records), following pagination.
-- @return ok, books_or_err
function Api:listAllBooks(max_pages)
    max_pages = max_pages or 20
    local books = {}
    local ok, data = self:request("GET", "/books", { limit = 1000, order = "created" })
    local pages = 0
    while true do
        if not ok then return false, data end
        pages = pages + 1
        for _, b in ipairs(data.results or {}) do
            table.insert(books, slimBook(self, b))
        end
        local nxt = data.next
        if self:isNull(nxt) then nxt = data.next_cursor end
        if self:isNull(nxt) or nxt == "" or pages >= max_pages then break end
        if tostring(nxt):match("^https?://") then
            ok, data = self:request("GET", nxt)
        else
            ok, data = self:request("GET", "/books", { limit = 1000, order = "created", cursor = nxt })
        end
    end
    return true, books
end

function Api:createBooks(items)
    return self:request("POST", "/books", nil, { items = items })
end

function Api:updateBooks(items)
    return self:request("PATCH", "/books", nil, { items = items })
end

function Api:createSessions(items)
    return self:request("POST", "/sessions", nil, { items = items })
end

local function slimReaderDoc(api, d)
    local function val(v) if api:isNull(v) then return nil end return v end
    return {
        id = d.id,
        title = val(d.title),
        author = val(d.author),
        source_url = val(d.source_url),
        reading_progress = tonumber(val(d.reading_progress)),
    }
end

--- Lists Reader EPUB documents that carry a real book file (uploads), not the
-- content-less placeholders Readwise Books makes for catalog books.
-- @return ok, docs_or_err
function Api:listReaderEpubs(max_pages)
    max_pages = max_pages or 10
    local docs, cursor, pages = {}, nil, 0
    repeat
        local q = { category = "epub" }
        if cursor then q.pageCursor = cursor end
        local ok, data = self:request("GET", self.reader_url .. "/list/", q)
        if not ok then return false, data end
        pages = pages + 1
        for _, d in ipairs(data.results or {}) do
            local doc = slimReaderDoc(self, d)
            if not (doc.source_url and doc.source_url:match("^bookwise://contentless")) then
                table.insert(docs, doc)
            end
        end
        cursor = data.nextPageCursor
        if self:isNull(cursor) or cursor == "" then cursor = nil end
    until not cursor or pages >= max_pages
    return true, docs
end

--- One Reader document by id, or nil if it is gone.
function Api:getReaderDoc(id)
    local ok, data = self:request("GET", self.reader_url .. "/list/", { id = id })
    if not ok then return false, data end
    local d = data.results and data.results[1]
    return true, d and slimReaderDoc(self, d) or nil
end

function Api:setReaderProgress(id, fraction)
    return self:request("PATCH", self.reader_url .. "/update/" .. id .. "/", nil,
        { reading_progress = fraction })
end

return Api
