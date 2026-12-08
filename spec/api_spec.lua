local Api = require("readwisebooks_api")
local Fake = require("fake_readwise")

describe("Api", function()
    it("follows next-page URLs and maps nulls", function()
        local fake = Fake.new{ page_size = 2 }
        for i = 1, 5 do table.insert(fake.books, { id = i, title = "B" .. i, status = "want_to_read" }) end
        fake.books[1].isbn = "9780063159471"
        local api = Api.new{ token = "good", transport = fake:transport(), null = Fake.null }
        local ok, books = api:listAllBooks()
        truthy(ok, dump(books))
        eq(#books, 5); eq(books[1].isbn, "9780063159471"); eq(books[2].isbn, nil); eq(books[2].author, nil)
        eq(fake:count("GET", "/books"), 3)
    end)
    it("classifies errors", function()
        local fake = Fake.new{}
        local api = Api.new{ token = "bad", transport = fake:transport(), null = Fake.null }
        local ok, err = api:ping()
        eq(ok, false); eq(err.kind, "unauthorized")
        api.token = "good"
        table.insert(fake.fail, { code = 429, body = { message = "slow" }, headers = { ["retry-after"] = "12" } })
        ok, err = api:ping(); eq(err.kind, "rate_limited"); eq(err.retry_after, 12)
        table.insert(fake.fail, { network = true })
        ok, err = api:ping(); eq(err.kind, "network")
        table.insert(fake.fail, { code = 503 })
        ok, err = api:ping(); eq(err.kind, "server")
        eq(api:ping(), true)
    end)
    it("sends the token and encodes query strings", function()
        local fake = Fake.new{}
        local api = Api.new{ token = "good", transport = fake:transport() }
        api:request("GET", "/books", { limit = 1, cursor = "a b&c" })
        eq(fake.calls[1].headers.Authorization, "Token good")
        truthy(fake.calls[1].url:find("cursor=a%20b%26c", 1, true), fake.calls[1].url)
    end)
end)
