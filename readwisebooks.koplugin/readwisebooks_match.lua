--[[--
Matches a KOReader book to a book in the Readwise Books library.

Pure Lua, no KOReader dependencies.
--]]

local Match = {}

local ARTICLES = { "the", "a", "an" }

local function stripArticle(s)
    for _, a in ipairs(ARTICLES) do
        local pat = "^" .. a .. "%s+"
        if s:find(pat) then return (s:gsub(pat, "", 1)) end
    end
    return s
end

local function squash(s)
    -- Drop ASCII punctuation and whitespace; keep UTF-8 letters as bytes.
    return (s:gsub("[%p%s]", ""))
end

--- Normalized full title and short title (subtitle and series tags removed).
function Match.normalizeTitle(title)
    if type(title) ~= "string" or title == "" then return nil, nil end
    local t = title:lower()
    t = t:gsub("&", " and ")
    t = t:gsub("%b()", " "):gsub("%b[]", " ")
    local short = t:match("^(.-)%s*[:;]") or t:match("^(.-)%s+%-%s+") or t
    local full = squash(stripArticle(t:gsub("^%s+", "")))
    short = squash(stripArticle(short:gsub("^%s+", "")))
    if full == "" then full = nil end
    if short == "" then short = full end
    return full, short
end

--- Set of lowercase name words (length >= 2) from an author string.
-- Handles "First Last", "Last, First", several authors split by newline,
-- ";", "&" or " and ".
function Match.authorTokens(authors)
    local set = {}
    if type(authors) ~= "string" then return set end
    local s = authors:lower():gsub("[\n;&]", " "):gsub("%f[%w]and%f[%W]", " ")
    for word in s:gmatch("[^%s%p]+") do
        if #word >= 2 then set[word] = true end
    end
    return set
end

local function authorsOverlap(a, b)
    local ta, tb = Match.authorTokens(a), Match.authorTokens(b)
    local a_empty, b_empty = next(ta) == nil, next(tb) == nil
    if a_empty or b_empty then return nil end -- unknown
    for w in pairs(ta) do
        if #w >= 3 and tb[w] then return true end
    end
    return false
end

local function isbn10to13(isbn10)
    local core = "978" .. isbn10:sub(1, 9)
    local sum = 0
    for i = 1, 12 do
        local d = tonumber(core:sub(i, i))
        sum = sum + d * ((i % 2 == 1) and 1 or 3)
    end
    return core .. tostring((10 - sum % 10) % 10)
end

local function valid13(s)
    if not s:match("^97[89]%d%d%d%d%d%d%d%d%d%d$") then return false end
    local sum = 0
    for i = 1, 13 do
        sum = sum + tonumber(s:sub(i, i)) * ((i % 2 == 1) and 1 or 3)
    end
    return sum % 10 == 0
end

local function valid10(s)
    if not s:match("^%d%d%d%d%d%d%d%d%d[%dX]$") then return false end
    local sum = 0
    for i = 1, 10 do
        local c = s:sub(i, i)
        local d = (c == "X") and 10 or tonumber(c)
        sum = sum + d * (11 - i)
    end
    return sum % 11 == 0
end

--- Extracts ISBN-13s (ISBN-10s are converted) from KOReader's identifiers
-- property, which is a newline-separated string such as
-- "urn:isbn:978-0-06-315947-1\ncalibre:1234".
function Match.extractIsbns(identifiers)
    local out, seen = {}, {}
    if type(identifiers) == "table" then
        identifiers = table.concat(identifiers, "\n")
    end
    if type(identifiers) ~= "string" then return out end
    for token in identifiers:upper():gmatch("[%dX%-]+") do
        local s = token:gsub("%-", "")
        local isbn
        if #s == 13 and valid13(s) then
            isbn = s
        elseif #s == 10 and valid10(s) then
            isbn = isbn10to13(s)
        end
        if isbn and not seen[isbn] then
            seen[isbn] = true
            table.insert(out, isbn)
        end
    end
    return out
end

local STATUS_RANK = {
    currently_reading = 1, paused = 2, want_to_read = 3, interested = 4,
    unsorted = 5, finished = 6, did_not_finish = 7,
}

--- Finds the best library book for a KOReader book.
-- @param library array of slim books { id, title, author, status, isbn, product_title }
-- @param meta { title, authors, isbns }
-- @return book, reason ("isbn" | "title_author" | "title") or nil
function Match.find(library, meta)
    local isbn_set = {}
    for _, i in ipairs(meta.isbns or {}) do isbn_set[i] = true end
    local mfull, mshort = Match.normalizeTitle(meta.title)

    local best, best_reason, best_score
    for _, b in ipairs(library or {}) do
        if b.status ~= "deleted" then
            local reason, score
            if b.isbn and isbn_set[b.isbn] then
                reason, score = "isbn", 0
            elseif mfull then
                local title_hit = false
                for _, t in ipairs({ b.title, b.product_title }) do
                    local bfull, bshort = Match.normalizeTitle(t)
                    if bfull and (bfull == mfull or (bshort and bshort == mshort)) then
                        title_hit = true
                        break
                    end
                end
                if title_hit then
                    local overlap = authorsOverlap(meta.authors, b.author)
                    if overlap == true then
                        reason, score = "title_author", 10
                    elseif overlap == nil then
                        reason, score = "title", 20
                    end
                end
            end
            if reason then
                score = score + (STATUS_RANK[b.status] or 9)
                if not best_score or score < best_score then
                    best, best_reason, best_score = b, reason, score
                end
            end
        end
    end
    return best, best_reason
end

return Match
