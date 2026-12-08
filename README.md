# Readwise Books sync for KOReader

A KOReader plugin that sends the reading sessions KOReader already records
(Reading statistics) to [Readwise Books](https://readwise.io/books_api), and
keeps each book's shelf in step.

- **Sessions**: page turns are grouped into sessions (a new session starts after
  10 idle minutes). Each session goes up with its start and end time, reading
  time (idle time is counted as paused) and where you were in the book, as a
  percentage. Device is reported as an e-reader.
- **Books**: each KOReader book is matched to your Readwise library by ISBN,
  then by title and author ("Camille Fournier" matches "Fournier, Camille", and a
  missing subtitle is fine). If there's no match it is added to your library
  (you can turn that off and link books by hand).
- **Shelf**: KOReader's status follows to Readwise: reading → Currently
  reading, finished → Finished (with a finish date), on hold → Paused.
- **Reading position**: for an EPUB you uploaded to Readwise Books, the book's
  progress in Readwise is moved up to where you are in KOReader. It only moves
  forward, so reading you did further on in the Readwise app isn't undone.
- **No duplicates**: the plugin remembers, per book, the last page turn it has
  handled, so syncing again (or after a failure halfway) never resends a
  session. Readwise's API doesn't dedupe sessions itself, so this matters.

## Install (Kobo)

1. Connect the Kobo over USB.
2. Unzip `readwisebooks.koplugin.zip` and copy the `readwisebooks.koplugin`
   folder into `.adds/koreader/plugins/` on the Kobo.
3. Get your token from <https://readwise.io/access_token>. To avoid typing it
   on the e-ink keyboard, save it as a plain text file named `token.txt` inside
   `.adds/koreader/plugins/readwisebooks.koplugin/`. The plugin moves it into
   KOReader's settings on start and deletes the file.
4. Eject, then restart KOReader (menu › Exit › Restart KOReader).
5. Make sure **Reading statistics** is enabled (Tools › More tools › Plugin
   management). Sessions come from it.
6. Tools (wrench) › **Readwise Books** › **Test connection**.

You can also type the token under Readwise Books › Access token.

## Use

- **Sync now**: sends everything pending. If Wi-Fi is off, KOReader asks to
  turn it on as usual.
- **Preview next sync**: shows what would be sent, sends nothing.
- **Sync automatically** (on by default): syncs when you close a book or the
  device sleeps, if Wi-Fi is already on, and whenever Wi-Fi connects. It never
  turns Wi-Fi on by itself. On sleep, the session you are in is kept back
  until a later sync, so a short nap doesn't split one sitting in two.
- **Import past sessions…**: the first sync only covers reading from that
  moment on. This sends older history (last 7, 30, 365 days or everything)
  after showing you how many sessions and new books it would add. Imported
  sessions earn XP in Readwise Books like any other session.
- **This book › Link to a book in my library…**: fixes a wrong or missing
  match by searching your library. **Unlink** undoes it.
- There's also a gesture action, "Readwise Books: sync now".

Settings: idle gap that ends a session (default 10 min), shortest session to
send (default 60 s), sync book status, sync reading position, add missing
books, post sessions to my feed (off by default; on makes synced sessions
public on your feed).

## Known limits

- **Reading position only works for uploaded EPUBs.** Readwise Books takes an
  uploaded book's progress from its Reader document, which Readwise's Reader
  API can set. The Books API has no way to set progress, and catalog books
  (bought or added from Readwise's catalog, with no file) have no such
  document, so their progress only changes when you read in a Readwise app.
  The plugin looks for a missing document again once a day, in case you upload
  the file later.
- **Setting the position moves where Readwise opens the book.** The Readwise
  apps will open an uploaded book at the KOReader position, which is usually
  what you want if KOReader is where you read it.
- Position is matched by percentage, so it lands close to, not exactly on,
  your KOReader page if the two editions differ. Moves under 0.5% aren't sent.
- **Not tested on a device for the reading position yet.** Sessions and
  shelves have run on a Kobo; reading position is covered by tests against a
  stand-in for the Reader API. Try **Preview next sync** first.
- The Readwise Books API is labelled experimental by Readwise and can change
  without notice.
- Positions are sent as percentages ("ebook" sessions), not page numbers,
  because KOReader page counts change with font size.
- Shelf changes are picked up for the open book and the 40 most recently
  opened books, and only for books you read or changed since setting up sync.
  A shelf you set in Readwise isn't undone: a book you marked Finished there
  isn't pulled back to Currently reading just because KOReader still says
  reading; only a later change in KOReader is sent.
- Times are sent in UTC; Readwise files them under your profile's time zone.
  The Kobo's clock must be right.
- Sessions shorter than 60 s are dropped, as are the first-run sessions
  before setup unless you import them.
- The token is stored in KOReader's `settings.reader.lua`, like the built-in
  Readwise highlights exporter. Sync state is in `readwisebooks_state.lua` in
  the same folder. **Forget sync history** clears it (importing again after
  that would duplicate sessions).
- Uninstall: delete the plugin folder (and `readwisebooks_state.lua` if you
  like). Sessions already in Readwise stay there.

## How it works

| File | Role |
| --- | --- |
| `main.lua` | KOReader glue: menu, events (close, sleep, Wi-Fi), HTTP via LuaSocket + rapidjson |
| `readwisebooks_statsdb.lua` | Read-only queries on `statistics.sqlite3` (`page_stat_data`, `book`) |
| `readwisebooks_sessions.lua` | Page turns → sessions → API payloads (pure Lua) |
| `readwisebooks_match.lua` | ISBN extraction, title/author normalisation, library matching (pure Lua) |
| `readwisebooks_sync.lua` | Sync engine: watermarks, batching (10 per request), retries, shelves |
| `readwisebooks_api.lua` | Readwise Books API v1 and Reader API v3 client with injectable transport |

Endpoints used: Books `GET /books`, `POST /books`, `PATCH /books`,
`POST /sessions`; Reader `GET /api/v3/list/` (EPUB documents, at most once per
sync) and `PATCH /api/v3/update/<id>/` (`reading_progress` only). Nothing is
deleted.

## Tests

Needs LuaJIT (`apt install luajit`). From this folder:

```
./run-tests.sh
```

Unit tests (sessions, matching, API client, sync engine against an in-memory
fake of the API) run anywhere. The integration test also needs a checkout of
[koreader-base](https://github.com/koreader/koreader-base) and `libsqlite3`;
pass its path as `KOREADER_BASE=/path/to/koreader-base ./run-tests.sh`.
