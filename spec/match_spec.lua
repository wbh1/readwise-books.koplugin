local M = require("readwisebooks_match")

describe("Match.extractIsbns", function()
    it("reads hyphenated ISBN-13 from KOReader identifiers", function()
        local list = M.extractIsbns("urn:isbn:978-0-06-315947-1\ncalibre:1234\nuuid:abc")
        eq(#list, 1); eq(list[1], "9780063159471")
    end)
    it("converts ISBN-10 and drops invalid numbers", function()
        local list = M.extractIsbns("isbn:0-306-40615-2\nisbn:9780063159472")
        eq(#list, 1); eq(list[1], "9780306406157")
    end)
    it("handles nil and tables", function()
        eq(#M.extractIsbns(nil), 0)
        eq(M.extractIsbns({ "9780063159471" })[1], "9780063159471")
    end)
end)

describe("Match.normalizeTitle", function()
    it("drops subtitles, articles, punctuation and series tags", function()
        local full, short = M.normalizeTitle("The Multiplier Mindset: How to Move (Book 1)")
        eq(short, "multipliermindset")
        truthy(full:find("howtomove"), "full keeps subtitle")
    end)
end)

describe("Match.find", function()
    local library = {
        { id = 1, title = "Platform Engineering: A Guide for Technical, Product, and People Leaders",
          author = "Fournier, Camille", status = "currently_reading" },
        { id = 2, title = "Good Inside", author = "Becky Kennedy", status = "currently_reading", isbn = "9780063159471" },
        { id = 3, title = "Dune", author = "Frank Herbert", status = "deleted" },
        { id = 4, title = "Dune", author = "Frank Herbert", status = "finished" },
        { id = 5, title = "Dune", author = "Frank Herbert", status = "currently_reading" },
        { id = 6, title = "Emma", author = "Jane Austen", status = "want_to_read" },
    }
    it("matches by ISBN first", function()
        local b, why = M.find(library, { title = "Something Else", isbns = { "9780063159471" } })
        eq(b.id, 2); eq(why, "isbn")
    end)
    it("matches short title with reversed author name", function()
        local b, why = M.find(library, { title = "Platform Engineering", authors = "Camille Fournier" })
        eq(b.id, 1); eq(why, "title_author")
    end)
    it("prefers the currently-reading copy and ignores deleted ones", function()
        local b = M.find(library, { title = "Dune", authors = "Frank Herbert" })
        eq(b.id, 5)
    end)
    it("rejects a same-title book by a different author", function()
        eq(M.find(library, { title = "Emma", authors = "Someone Different" }), nil)
    end)
    it("accepts title alone when authors are unknown", function()
        local b, why = M.find(library, { title = "Emma" })
        eq(b.id, 6); eq(why, "title")
    end)
end)
