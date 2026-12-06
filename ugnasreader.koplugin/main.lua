local API = require("ugnas_api")
local DataStorage = require("datastorage")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Login = require("ugnas_login")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Position = require("ugnas_position")
local Sync = require("ugnas_sync")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/container/widgetcontainer")
local ffiutil = require("ffi/util")
local json = require("rapidjson")
local lfs = require("libs/libkoreader-lfs")
local random = require("random")
local sha256 = require("ffi/sha2").sha256
local trim = require("util").trim

local CONFIG = DataStorage:getSettingsDir() .. "/ugnas-reader.json"
local CACHE = DataStorage:getFullDataDir() .. "/ugnas-books"
local CHECKPOINT = 60
local FORMATS = { BOOK_FORMAT_EPUB = "epub", BOOK_FORMAT_PDF = "pdf" }

local settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/ugnas-reader-state.lua")
local active_worker
local renewing, renewal_error
local runtime_status

local UgnasReader = Widget:extend{ name = "ugnasreader", is_doc_only = false }

local function notice(message)
    UIManager:show(InfoMessage:new{ text = message, timeout = 4 })
end

local function loadConfig()
    local config = json.load(CONFIG)
    return type(config) == "table" and config or nil
end

local function profileNamespace(config)
    local profile = config and (config.profile or config.origin)
    if type(profile) == "string" then return sha256(profile):sub(1, 24) end
end

local function sessionToken(config)
    return config.headers and config.headers["x-ugreen-token"]
        or config.query and config.query.token
end

local function sameAccount(a, b)
    return a and b and a.identity and a.identity == b.identity and a.profile == b.profile and a.username == b.username
end

local function runInBackground(work, callback)
    local pid, fd = ffiutil.runInSubProcess(function(_, write_fd)
        local result, err = work()
        local output = json.encode({ result = result, err = err })
        if output and #output < 4000 then ffiutil.writeToFD(write_fd, output, true) end
    end, true)
    if not pid then return end
    local function collect()
        if not ffiutil.isSubProcessDone(pid) then UIManager:scheduleIn(0.35, collect); return end
        local data = json.decode(ffiutil.readAllFromFD(fd)) or {}
        callback(data.result, data.err)
    end
    UIManager:scheduleIn(0.35, collect)
    return pid
end

local function renewSession(config, callback)
    local current = loadConfig()
    if not sameAccount(current, config) then callback(nil, API.EXPIRED); return end
    local token = sessionToken(config)
    if token ~= sessionToken(current) then callback(current); return end
    if not Login.canRenew(current) then callback(nil, API.EXPIRED); return end
    if renewal_error and renewal_error.token == token and renewal_error.retry_at > os.time() then
        callback(nil, renewal_error.message)
        return
    end
    if renewing then
        if renewing.token == token then
            renewing.callbacks[#renewing.callbacks + 1] = callback
        else
            callback(nil, "NAS 正在更新会话，请稍后重试。")
        end
        return
    end

    local job = { token = token, callbacks = { callback } }
    local function complete(result, err)
        if renewing ~= job then return end
        renewing = nil
        local latest = loadConfig()
        local updated
        if not sameAccount(latest, current) then
            err = API.EXPIRED
        elseif sessionToken(latest) ~= token then
            updated = latest
        elseif latest.password ~= current.password then
            err = API.EXPIRED
        elseif result and result.config then
            result.config.password = current.password
            if Login.save(CONFIG, result.config) then
                updated = result.config
            else
                err = "无法保存 NAS 登录会话。"
            end
        elseif result and result.otp then
            err = "NAS 需要两步验证。请在「登录 NAS」中使用已保存的密码。"
        end
        err = err or "无法重新登录 NAS。"
        if not updated then
            renewal_error = { token = token, message = err, retry_at = os.time() + 300 }
        end
        for _, resume in ipairs(job.callbacks) do resume(updated, err) end
    end
    renewing = job
    job.pid = runInBackground(function() return Login.renew(current) end, complete)
    if not job.pid then complete(nil, "无法启动 NAS 重新登录进程。") end
end

local function normalize(item)
    if type(item) ~= "table" then return end
    local book = item.book or item
    if type(book) ~= "table" then return end
    local format = FORMATS[book.originalFormat]
    if not format or type(book.id) ~= "string" or book.id == "" then return end
    return { id = book.id, format = format, title = book.title or book.id,
        version = book.fileHash or book.updatedAt or "" }
end

function UgnasReader:init()
    self.ui.menu:registerToMainMenu(self)
    self:loadProfile(loadConfig())
end

function UgnasReader:loadProfile(config)
    self.namespace = profileNamespace(config)
    if not self.namespace then return end
    self.directory = CACHE .. "/" .. self.namespace
    local profiles = settings:readSetting("profiles", {})
    profiles[self.namespace] = profiles[self.namespace] or { books = {} }
    settings:saveSetting("profiles", profiles)
    self.books = profiles[self.namespace].books
end

function UgnasReader:runInteractive(label, work, callback, failure)
    UIManager:nextTick(function()
        if not NetworkMgr:isConnected() then notice("请先连接 Kindle Wi-Fi。"); return end
        Trapper:wrap(function()
            local completed, result, request_error = Trapper:dismissableRunInSubprocess(work, label)
            if not completed then return end
            if not result then
                if failure and failure(request_error) then return end
                notice(request_error or "NAS 操作失败。")
                return
            end
            callback(result)
        end)
    end)
end

function UgnasReader:interactive(label, work, callback)
    local config = loadConfig()
    if not config then self:showLogin(); return end
    local function run(session, retry)
        local api, err = API.fromConfig(session)
        if not api then notice(err); return end
        self:runInteractive(label, function() return work(api) end, callback, function(request_error)
            if not retry or request_error ~= API.EXPIRED then return end
            renewSession(session, function(updated, renewal_message)
                if updated then run(updated, false) else notice(renewal_message) end
            end)
            return true
        end)
    end
    run(config, true)
end

function UgnasReader:applyLogin(result, previous, password)
    if result.otp then self:showLoginCode(result.otp, previous, password); return end
    local config = result.config
    local known_profiles = settings:readSetting("login_profiles", {})
    config.profile = known_profiles[config.identity] or config.profile
    config.password = password
    if not Login.save(CONFIG, config) then notice("无法保存 NAS 登录会话。"); return end
    renewal_error = nil
    if profileNamespace(config) ~= self.namespace then
        self:cancelCheckpoint()
        self:checkpoint()
        self.book, self.anchor = nil, nil
        if active_worker then
            if active_worker.pid then ffiutil.terminateSubProcess(active_worker.pid) end
            active_worker = nil
        end
    end
    known_profiles[config.identity] = config.profile
    settings:saveSetting("login_profiles", known_profiles)
    self:loadProfile(config)
    settings:flush()
    runtime_status = nil
    notice("已登录 NAS。")
    self:drain()
end

function UgnasReader:showLogin(lan)
    local previous = loadConfig()
    local client_id = previous and previous.client_id or settings:readSetting("login_client_id")
    if not client_id then
        client_id = (random.uuid(true):sub(1, 24) .. "WEB"):lower():gsub("web$", "WEB")
        settings:saveSetting("login_client_id", client_id)
        settings:flush()
    end
    local saved_lan = Login.savedLAN(previous)
    local alias = Login.savedAlias(previous)
    local fields = {
        { hint = lan and "局域网 HTTPS 地址" or "UGREENlink 地址或 ID",
            text = lan and saved_lan and saved_lan.origin or not lan and alias and alias .. ".ug.link" or "" },
        { hint = "NAS 用户名", text = previous and previous.username or "" },
        { hint = "密码", text_type = "password" },
    }
    if lan then
        fields[#fields + 1] = { hint = "证书 SHA-256 指纹（自签名证书）",
            text = saved_lan and saved_lan.sha256 or "" }
    end
    local dialog
    local buttons = {{ { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
            { text = "登录并保存密码", callback = function()
                local address, username, password, pin = unpack(dialog:getFields())
                address, username = trim(address), trim(username)
                if address == "" or username == "" or password == "" then
                    notice("请输入 NAS 地址、用户名和密码。")
                    return
                end
                local local_endpoint
                if lan then
                    pin = trim(pin):lower():gsub(":", "")
                    local_endpoint = { sha256 = pin ~= "" and pin or nil }
                end
                UIManager:close(dialog)
                self:runInteractive("正在登录 NAS…", function()
                    return Login.start(address, username, password, client_id, previous, local_endpoint)
                end, function(result) self:applyLogin(result, previous, password) end)
            end } }}
    if not lan and Login.canRenew(previous) then
        buttons[#buttons + 1] = {{ text = "使用已保存的密码", callback = function()
            UIManager:close(dialog)
            self:runInteractive("正在登录 NAS…", function() return Login.renew(previous) end,
                function(result) self:applyLogin(result, previous, previous.password) end)
        end }}
    end
    dialog = MultiInputDialog:new{
        title = lan and "通过局域网登录 NAS" or "通过公网登录 NAS",
        fields = fields,
        buttons = buttons,
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function UgnasReader:showLoginCode(context, previous, password, by_email)
    local dialog
    local buttons = { { text = "取消", id = "close", callback = function() UIManager:close(dialog) end },
        { text = "验证", is_enter_default = true, callback = function()
            local code = trim(dialog:getInputText())
            if not code:match("^%d%d%d%d%d%d$") then notice("请输入六位验证码。"); return end
            UIManager:close(dialog)
            self:runInteractive("正在验证…", function() return Login.verify(context, code, by_email, previous) end,
                function(result) self:applyLogin(result, previous, password) end,
                function() self:showLoginCode(context, previous, password, by_email) end)
        end } }
    local rows = { buttons }
    if context.email then
        rows[#rows + 1] = {{ text = "发送邮件验证码", callback = function()
            UIManager:close(dialog)
            self:runInteractive("正在发送验证码…", function() return Login.sendCode(context) end,
                function() self:showLoginCode(context, previous, password, true) end,
                function() self:showLoginCode(context, previous, password, by_email) end)
        end }}
    end
    dialog = InputDialog:new{
        title = by_email and "输入邮件验证码" or "输入动态验证码",
        input_type = "number",
        buttons = rows,
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function UgnasReader:showBooks(mode, term, page)
    page = page or 1
    local function display(data)
        local items = {}
        for _, row in ipairs(data.items or {}) do
            local book = mode == "local" and row or normalize(row)
            if book then
                items[#items + 1] = {
                    text = book.title, mandatory = book.format:upper(),
                    callback = function() self:openBook(book) end,
                }
            end
        end
        if data.hasMore and (mode == "search" or data.nextCursor and data.nextCursor ~= "") then
            items[#items + 1] = { text = "下一批", callback = function()
                self:showBooks(mode, term, mode == "search" and page + 1 or data.nextCursor)
            end }
        end
        if #items == 0 then notice("没有可显示的 PDF 或 EPUB。"); return end
        local menu = Menu:new{ title = "绿联 NAS 阅读", item_table = items, is_popout = false }
        menu.close_callback = function() UIManager:close(menu) end
        menu.onMenuChoice = function(_, item) item.callback() end
        UIManager:show(menu)
    end
    if mode == "local" then
        local items = {}
        for path, book in pairs(self.books or {}) do
            if lfs.attributes(path, "mode") == "file" then items[#items + 1] = book end
        end
        table.sort(items, function(a, b) return a.title < b.title end)
        display{ items = items }
        return
    end
    self:interactive("正在读取 NAS 书库…", function(api)
        if mode == "search" then return api:search(term, page) end
        if mode == "recent" then return api:recent(page ~= 1 and page or nil) end
        return api:books(page ~= 1 and page or nil)
    end, display)
end

function UgnasReader:search()
    local dialog
    dialog = InputDialog:new{
        title = "搜索 NAS 书籍",
        buttons = {{ { text = "取消", callback = function() UIManager:close(dialog) end },
            { text = "搜索", is_enter_default = true, callback = function()
                local term = dialog:getInputText():match("^%s*(.-)%s*$")
                if term == "" then return end
                UIManager:close(dialog)
                self:showBooks("search", term)
            end } }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function UgnasReader:openBook(book)
    if not self.books then self:showLogin(); return end
    local id = sha256(book.id .. "\n" .. book.version):sub(1, 24)
    local directory = ffiutil.realpath(self.directory) or self.directory
    local path = directory .. "/" .. id .. "." .. book.format
    local function open()
        path = ffiutil.realpath(path) or path
        local entry = self.books[path]
        if not entry then
            self.books[path] = book
            settings:flush()
        end
        require("apps/reader/readerui"):showReader(path)
    end
    if lfs.attributes(path, "mode") == "file" then open(); return end
    if lfs.attributes(CACHE, "mode") ~= "directory" then lfs.mkdir(CACHE) end
    if lfs.attributes(self.directory, "mode") ~= "directory" then lfs.mkdir(self.directory) end
    self:interactive("正在下载书籍…", function(api) return api:download(book, path) end, open)
end

function UgnasReader:addToMainMenu(menu)
    if self.ui.document then
        menu.ugnasreader_sync_now = {
            text = "绿联阅读：现在同步",
            sorting_hint = "tools",
            enabled_func = function() return self.book ~= nil end,
            callback = function() self:syncNow(true, true) end,
        }
    end
    menu.ugnasreader = {
        text = "绿联 NAS 阅读",
        sorting_hint = "tools",
        sub_item_table = {
            { text = "NAS 书库", callback = function() self:showBooks("all") end },
            { text = "最近阅读", callback = function() self:showBooks("recent") end },
            { text = "搜索书籍", callback = function() self:search() end },
            { text = "离线缓存", callback = function() self:showBooks("local") end },
            { text = "登录 NAS", callback = function() self:showLogin() end },
            { text = "局域网登录", callback = function() self:showLogin(true) end },
            { text = "同步状态", callback = function()
                local count = 0
                for _, book in pairs(self.books or {}) do
                    if book.pending then count = count + 1 end
                end
                notice((runtime_status or "尚未同步。") .. "\n待同步书籍：" .. count)
            end },
        },
    }
end

function UgnasReader:checkpoint()
    if not self.book or not self.dirty_time or not self.ui.document then return end
    local current = Position.snapshot(self.ui)
    local previous = self.book.pending or self.anchor
    if current and not Position.same(current, previous) then
        local pending = Sync.record(self.ui.document, current, self.dirty_time)
        if not pending.xpointer or pending.quote then
            self.book.pending = pending
            self.anchor = pending
            settings:flush()
        else
            runtime_status = "此 EPUB 页面缺少可同步文字。"
        end
    end
    self.dirty_time = nil
end

local function finishWorker(worker, result, err, stop_queue)
    active_worker = nil
    if not result then
        runtime_status = err or "同步暂未完成。"
    else
        local book, pending, reader = worker.book, worker.pending, worker.reader
        local same_pending = book.pending == pending
        local unchanged = reader and reader.book == book and not reader.dirty_time and same_pending
        local clear_pending = pending and same_pending and (result.uploaded
            or result.conflict and (not reader or unchanged and result.event or result.remote_cleared))
        if clear_pending then
            book.pending = nil
        end
        local observed = result.uploaded or not result.remote_position or unchanged and result.event
        if observed and book.observed ~= result.observed then
            book.observed = result.observed
            settings:flush()
        elseif clear_pending then
            settings:flush()
        end
        if unchanged and result.event and reader.ui.document then
            reader.applying = true
            reader.ui:handleEvent(Event:new(result.event, result.target))
            reader.anchor = Position.snapshot(reader.ui)
            reader.applying = false
        end
        runtime_status = result.position_error
            or (result.conflict and "检测到 NAS 更新，已采用 NAS 进度。")
            or (result.uploaded and "已上传 Kindle 进度。")
            or "已检查 NAS 进度。"
    end
    if worker.manual then notice(runtime_status) end
    if not stop_queue then
        if worker.followup then worker.followup() elseif worker.continue then worker.continue() end
    end
end

function UgnasReader:runSync(book, reader, manual, continuation)
    if active_worker or self.suspended or not NetworkMgr:isConnected() then
        if manual then notice(active_worker and "正在同步。" or "离线，阅读进度已保存在 Kindle。") end
        return
    end
    local config = loadConfig()
    if config and profileNamespace(config) ~= self.namespace then return end
    local document = reader and reader.ui.document
    local pending, observed = book.pending, book.observed
    local worker = { book = book, pending = pending, reader = reader, manual = manual, continue = continuation }
    active_worker = worker
    local function run(session, retry)
        local api, err
        if session then api, err = API.fromConfig(session) else err = "请在插件菜单中登录 NAS。" end
        if not api then finishWorker(worker, nil, err, true); return end
        worker.pid = runInBackground(function()
            local result, sync_error = Sync.run(api, book.id, pending, observed)
            if result and result.remote then
                local remote = result.remote
                result.remote_position = remote.locationType == "PDF" or remote.locationType == "EPUB"
                result.remote_cleared = not result.remote_position and (tonumber(remote.historyClearedAt) or 0) > 0
                if document and (manual or result.changed) and result.remote_position then
                    local event, target = Position.target(document, remote)
                    result.event, result.target = event, event and target or nil
                    result.position_error = not event and target or nil
                end
                result.remote = nil
            end
            return result, sync_error
        end, function(result, sync_error)
            if active_worker ~= worker then return end
            worker.pid = nil
            if retry and sync_error == API.EXPIRED then
                renewSession(session, function(updated, renewal_message)
                    if active_worker ~= worker then return end
                    if updated then run(updated, false) else finishWorker(worker, nil, renewal_message, true) end
                end)
            else
                finishWorker(worker, result, sync_error, sync_error == API.EXPIRED)
            end
        end)
        if not worker.pid then
            finishWorker(worker, nil, "无法启动同步进程。", true)
        end
    end
    run(config, true)
end

function UgnasReader:syncNow(manual, pull)
    if not self.book then return end
    self:checkpoint()
    if self.book.pending or pull then self:runSync(self.book, self, manual) end
end

function UgnasReader:drain()
    if self.suspended or not NetworkMgr:isConnected() then return end
    if active_worker then
        active_worker.followup = function() self:drain() end
        return
    end
    local queued = {}
    for _, book in pairs(self.books or {}) do
        if book.pending and book ~= self.book then queued[#queued + 1] = book end
    end
    local index = 0
    local function nextBook()
        index = index + 1
        if index <= math.min(3, #queued) then self:runSync(queued[index], nil, false, nextBook) end
    end
    if self.book then
        self:checkpoint()
        self:runSync(self.book, self, false, nextBook)
    else
        nextBook()
    end
end

function UgnasReader:onReaderReady()
    local file = self.ui.document and ffiutil.realpath(self.ui.document.file)
    self.book = self.books and file and self.books[file]
    if not self.book then return end
    self.anchor = Position.snapshot(self.ui)
    UIManager:nextTick(function()
        if self.book then self:drain() end
    end)
end

function UgnasReader:onPageUpdate()
    if not self.book or self.applying then return end
    self.dirty_time = os.time()
    if not self.checkpoint_scheduled then
        self.checkpoint_scheduled = true
        local function checkpoint_task()
            self.checkpoint_scheduled = nil
            self:syncNow(false, false)
        end
        self.checkpoint_task = checkpoint_task
        UIManager:scheduleIn(CHECKPOINT, checkpoint_task)
    end
end

UgnasReader.onPosUpdate = UgnasReader.onPageUpdate

function UgnasReader:cancelCheckpoint()
    if self.checkpoint_task then UIManager:unschedule(self.checkpoint_task) end
    self.checkpoint_scheduled = nil
end

function UgnasReader:onSuspend()
    self.suspended = true
    self:cancelCheckpoint()
    self:checkpoint()
    if active_worker then
        if active_worker.pid then ffiutil.terminateSubProcess(active_worker.pid) end
        active_worker = nil
    end
    if renewing then
        ffiutil.terminateSubProcess(renewing.pid)
        renewing = nil
    end
end

function UgnasReader:onResume()
    self.suspended = nil
    UIManager:scheduleIn(2, function()
        if self.book and not self.suspended then self:drain() end
    end)
end

function UgnasReader:onNetworkConnected()
    self:drain()
end

function UgnasReader:onCloseDocument()
    if not self.book then return end
    self:cancelCheckpoint()
    self:checkpoint()
    local book = self.book
    self.book = nil
    if not book.pending then return end
    if active_worker then
        active_worker.followup = function()
            if book.pending then self:runSync(book, nil, false) end
        end
    else
        self:runSync(book, nil, false)
    end
end

return UgnasReader
