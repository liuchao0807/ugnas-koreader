local Position = require("ugnas_position")
local random = require("random")

local Sync = {}

local function timestamp(progress)
    return math.max(tonumber(progress.clientUpdatedAt) or 0, tonumber(progress.historyClearedAt) or 0)
end

local function identity(progress)
    if not progress.locationType or progress.locationType == "LOCATION_TYPE_UNSPECIFIED" then
        return tostring(progress.historyClearedAt or 0)
    end
    return table.concat({
        progress.locationType, progress.pageNumber or "", progress.chapterId or "",
        progress.chapterTextOffset or "", progress.clientUpdatedAt or "", progress.historyClearedAt or "",
    }, "|")
end

function Sync.run(api, id, pending, previous)
    local remote, err = api:progress(id)
    if not remote then return nil, err end
    if type(remote.progress) == "table" then remote = remote.progress end
    local observed = identity(remote)
    local remote_changed = observed ~= previous
    if pending and remote_changed and timestamp(remote) >= pending.time then
        return { remote = remote, observed = observed, conflict = true, changed = true }
    end
    if not pending then
        return { remote = remote, observed = observed, changed = remote_changed }
    end

    local payload
    if pending.page then
        payload = { locationType = "PDF", pageNumber = pending.page, reachedBookEnd = pending.last }
    elseif pending.quote then
        payload, err = Position.epubPayload(api, id, pending)
        if not payload then return nil, err end
    else
        return nil, "无法从 EPUB 当前页提取可同步文本。"
    end
    payload.bookId = id
    payload.clientUpdatedAt = tostring(pending.time)
    payload.requestId = pending.request_id
    payload.readingDuration = "0"
    local response
    response, err = api:progress(id, payload)
    if not response then return nil, err end
    local progress = type(response.progress) == "table" and response.progress or response
    if progress.locationType then
        return { uploaded = true, observed = identity(progress) }
    end
    -- An empty acknowledgement does not have enough fields to establish a
    -- new baseline. The next GET can confirm the own write.
    return { uploaded = true, observed = identity(payload) }
end

function Sync.record(document, snapshot, time)
    snapshot.time = time
    snapshot.request_id = random.uuid(true):lower()
    if snapshot.xpointer then
        snapshot.quote = Position.quote(document, snapshot.xpointer)
    end
    return snapshot
end

return Sync
