-- Reading time for Screvi's year in review, the same rules as the web and
-- mobile readers: one session per book open, counting only time with input
-- (a page turn) in the last IDLE seconds, never while the device sleeps.
-- Event-driven rather than ticking: a gap between page turns counts up to
-- IDLE seconds, which is what a 5-second tick with an idle cutoff adds up to,
-- without waking the device. Pure: no KOReader modules, the clock is passed in.

local Reading = {
    IDLE = 120,       -- seconds without input before the reader counts as idle
    HEARTBEAT = 60,   -- seconds between heartbeats
    MIN_SECONDS = 20, -- shorter is a glance, not reading
    MAX_PENDING = 200,
    PENDING_DAYS = 30, -- a book Screvi doesn't have yet may get synced later
}

local seeded = false

--- RFC 4122 v4 shape; the server only needs it unique per user.
function Reading.newId()
    if not seeded then
        math.randomseed(os.time() + math.floor((os.clock() * 1e6) % 1e6))
        seeded = true
    end
    return (("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx"):gsub("[xy]", function(c)
        local r = math.random(0, 15)
        if c == "y" then r = 8 + (r % 4) end
        return string.format("%x", r)
    end))
end

function Reading.isoDate(t)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", t)
end

--- 0..100 integer, or nil when unknown.
function Reading.percent(page, total)
    page, total = tonumber(page), tonumber(total)
    if not page or not total or total <= 0 then return nil end
    return math.max(0, math.min(100, math.floor(page / total * 100 + 0.5)))
end

--- @param book table { name, author, isbn } as Screvi.bookFromProps builds it
function Reading.new(book, now, progress, id)
    return {
        id = id or Reading.newId(),
        book = book,
        started_at = now,
        active = 0,
        last_input = now,
        paused = false,
        sent = 0,
        progress_start = progress,
        progress = progress,
    }
end

local function uncounted(s, now)
    if s.paused then return 0 end
    return math.min(math.max(0, now - s.last_input), Reading.IDLE)
end

--- A page turn or scroll: the reader is still reading.
function Reading.input(s, now, progress)
    s.active = s.active + uncounted(s, now)
    s.last_input = now
    s.paused = false
    if progress ~= nil then
        s.progress = progress
        if s.progress_start == nil then s.progress_start = progress end
    end
end

--- The device sleeps: stop counting.
function Reading.pause(s, now)
    s.active = s.active + uncounted(s, now)
    s.paused = true
end

--- Back from sleep: counts as input, the sleep itself never does.
function Reading.resume(s, now)
    s.last_input = now
    s.paused = false
end

function Reading.activeSeconds(s, now)
    return math.floor(s.active + uncounted(s, now))
end

--- The heartbeat body to send now, or nil when there is nothing new.
--- @param source_id string|nil the book's Screvi id, when known
function Reading.heartbeat(s, now, source_id)
    local active = Reading.activeSeconds(s, now)
    if active < Reading.MIN_SECONDS or active == s.sent then return nil end
    s.sent = active
    local body = {
        clientSessionId = s.id,
        startedAt = Reading.isoDate(s.started_at),
        endedAt = Reading.isoDate(now),
        activeSeconds = active,
        progressStart = s.progress_start,
        progressEnd = s.progress,
        device = "koreader",
    }
    if source_id then
        body.sourceId = source_id
    else
        -- KOReader keys can't list sources, so the server finds the book.
        body.book = { title = s.book.name, author = s.book.author, isbn = s.book.isbn }
    end
    return body
end

--- What to do with a queued heartbeat after a send: "done", "keep" or "drop".
function Reading.outcome(code, queued_at, now)
    if code == 200 then return "done" end
    if code == 404 then
        -- The book isn't on Screvi (yet): its first highlight sync creates it.
        return (now - (queued_at or now)) < Reading.PENDING_DAYS * 86400 and "keep" or "drop"
    end
    if code == 400 or code == 403 or code == 409 then return "drop" end
    return "keep" -- offline, 401 (key fixed later), 429, 5xx
end

--- Keep at most MAX_PENDING queued sessions, dropping the oldest.
function Reading.trim(pending)
    local ids = {}
    for id in pairs(pending) do ids[#ids + 1] = id end
    if #ids <= Reading.MAX_PENDING then return end
    table.sort(ids, function(a, b) return (pending[a].queued_at or 0) < (pending[b].queued_at or 0) end)
    for i = 1, #ids - Reading.MAX_PENDING do pending[ids[i]] = nil end
end

return Reading
