local Position = {}

local function fragment(xpointer)
    if type(xpointer) == "string" then
        return tonumber(xpointer:match("/DocFragment%[(%d+)%]"))
    end
end

local function plain(text)
    return (text:gsub("\194\160", " "):gsub("%s+", " "):match("^%s*(.-)%s*$"))
end

local function slice(text, first, count)
    local chars, index = {}, 0
    for char in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        if index >= first then
            chars[#chars + 1] = char
            if #chars == count then break end
        end
        index = index + 1
    end
    return table.concat(chars)
end

function Position.snapshot(ui)
    if ui.document.info.has_pages then
        local page = ui:getCurrentPage()
        if type(page) == "number" and page >= 1 and page <= ui.document:getPageCount() then
            return { page = page, last = page == ui.document:getPageCount() }
        end
    elseif ui.rolling then
        local xp = ui.document:getXPointer()
        if fragment(xp) then
            return { xpointer = xp }
        end
    end
end

function Position.same(a, b)
    return a and b and a.page == b.page and a.xpointer == b.xpointer
end

-- Prefer a quote from the current text node. Starting from the page's
-- XPointer avoids a whole-book scan on each checkpoint.
function Position.quote(document, xp)
    for _ = 1, 5 do
        local node, offset = xp:match("^(.-)%.(%d+)$")
        local text = document:getTextFromXPointer(node or xp)
        if type(text) == "string" then
            local quote = plain(slice(text, tonumber(offset) or 0, 36))
            if #quote >= 8 then return quote end
        end
        local next_word = document:getNextVisibleWordStart(xp)
        if not next_word or next_word == xp or fragment(next_word) ~= fragment(xp) then break end
        xp = next_word
    end
end

function Position.epubPayload(api, book_id, anchor)
    local previous
    for _, width in ipairs({ 36, 20, 12 }) do
        local quote = plain(slice(anchor.quote, 0, width))
        if #quote >= 8 and quote ~= previous then
            previous = quote
            local result, err = api:findText(book_id, quote)
            if not result then return nil, err end
            local hits = result.hits
            if type(hits) == "table" and #hits == 1 and not result.hasMore then
                local match = hits[1]
                local offset, index = tonumber(match.matchStart), tonumber(match.spineIndex)
                if type(match.chapterId) == "string" and match.chapterId ~= "" and offset and offset >= 0
                        and index and index >= 0 then
                    return { locationType = "EPUB", chapterId = match.chapterId, spineIndex = index,
                        chapterTextOffset = tostring(offset), chapterTextExact = quote }
                end
            elseif type(hits) == "table" and #hits > 1 then
                return nil, "EPUB 当前文本在书中重复，请再翻一页。"
            end
        end
    end
    return nil, "NAS 尚未定位到 EPUB 当前文本。"
end

function Position.target(document, remote)
    if remote.locationType == "PDF" and document.info.has_pages then
        local page = tonumber(remote.pageNumber)
        if page and page % 1 == 0 and page >= 1 and page <= document:getPageCount() then
            return "GotoPage", page
        end
    elseif remote.locationType == "EPUB" and not document.info.has_pages then
        local quote = type(remote.chapterTextExact) == "string" and plain(remote.chapterTextExact)
        if not quote or #quote < 8 or #quote > 512 or quote:find("[ugimgbeg]", 1, true) then
            return nil, "NAS 进度缺少可匹配的 EPUB 文本。"
        end
        local function unique(text)
            if #text < 8 then return end
            local hits = document:findAllText(text, false, 0, 2, false, 0)
            if type(hits) == "table" and #hits == 1 and type(hits[1].start) == "string" then
                return hits[1].start
            end
        end
        local target = unique(quote)
        if target then return "GotoXPointer", target end
        -- UGOS joins adjacent text blocks. Try smaller excerpts in case
        -- the saved quote crosses a paragraph boundary in crengine.
        local previous
        for _, start in ipairs({ 0, 6, 14, 24, 34 }) do
            local excerpt = plain(slice(quote, start, 14))
            if excerpt ~= previous then
                previous = excerpt
                target = unique(excerpt)
                if target then return "GotoXPointer", target end
            end
        end
        return nil, "KOReader 无法唯一匹配 NAS 的 EPUB 进度。"
    end
    return nil, "NAS 的进度类型或页码与当前文件不匹配。"
end

return Position
