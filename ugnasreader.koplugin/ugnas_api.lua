local http = require("socket.http")
local json = require("rapidjson")
local ltn12 = require("ltn12")
local socket = require("socket")
local ssl = require("ssl")

local API = {}
API.__index = API

local PREFIX = "/ugreen/v1/ebook"
local MAX_JSON = 4 * 1024 * 1024
local MAX_BOOK = 512 * 1024 * 1024
API.EXPIRED = "NAS 登录会话无效或已过期。请在插件菜单中登录 NAS。"

local function escape(value)
    return (tostring(value):gsub("[^%w%-%._~]", function(char)
        return string.format("%%%02X", char:byte())
    end))
end

local function parseOrigin(origin)
    if type(origin) ~= "string" then return end
    local host, port = origin:match("^https://([%w.%-]+):(%d+)/?$")
    if not host then host, port = origin:match("^https://([%w.%-]+)/?$"), "443" end
    if not host then return end
    port = tonumber(port)
    if port < 1 or port > 65535 then return end
    return host:lower(), port
end

function API.relayAlias(origin)
    local host, port = parseOrigin(origin)
    return port == 443 and host:match("^([a-z0-9-]+)%.[a-z0-9-]+%.ug%.link$") or nil
end

function API.new(config, public)
    local host, port = parseOrigin(config.origin)
    local pin = type(config.sha256) == "string" and config.sha256:lower():gsub(":", "")
    if not host or (config.sha256 and (not pin or #pin ~= 64 or pin:find("[^0-9a-f]"))) then
        return nil, "请核对 NAS HTTPS 地址或证书指纹。"
    end
    local headers = {}
    for name, value in pairs(type(config.headers) == "table" and config.headers or {}) do
        if type(name) ~= "string" or not name:match("^[%w_%-]+$")
                or type(value) ~= "string" or value:find("[%z\r\n]") then
            return nil, "登录请求头格式无效。"
        end
        name = name:lower()
        if name == "host" or name == "connection" or name == "content-length"
                or name == "transfer-encoding" then
            return nil, "登录请求头包含不支持的字段。"
        end
        headers[name] = value
    end
    local query = {}
    for name, value in pairs(type(config.query) == "table" and config.query or {}) do
        if type(name) ~= "string" or type(value) ~= "string" then
            return nil, "登录参数格式无效。"
        end
        query[#query + 1] = escape(name) .. "=" .. escape(value)
    end
    if not public and not next(headers) and #query == 0 then return nil, API.EXPIRED end
    return setmetatable({ host = host, port = port, pin = pin, headers = headers,
        query = table.concat(query, "&"), origin = config.origin, sha256 = config.sha256 }, API)
end

function API.fromConfig(config)
    if not config.endpoints then return API.new(config) end
    local first, last
    local endpoints = {}
    for _, endpoint in ipairs(config.endpoints) do
        if API.relayAlias(endpoint.origin) then endpoints[#endpoints + 1] = endpoint end
    end
    for _, endpoint in ipairs(config.endpoints) do
        if not API.relayAlias(endpoint.origin) then endpoints[#endpoints + 1] = endpoint end
    end
    for _, endpoint in ipairs(endpoints) do
        local api, err = API.new{ origin = endpoint.origin, sha256 = endpoint.sha256,
            headers = config.headers, query = config.query }
        if not api then return nil, err end
        if last then last.fallback = api else first = api end
        last = api
    end
    if not first then return nil, "请配置 NAS HTTPS 地址。" end
    return first
end

local function checkHostname(cert, host)
    if cert.checkhost then return cert:checkhost(host) end
    local san = cert:extensions()["2.5.29.17"]
    for _, name in ipairs(san and san.dNSName or {}) do
        name = name:lower()
        if name == host or (name:sub(1, 2) == "*." and name:sub(3) == host:match("^[^.]+%.(.+)$")) then
            return true
        end
    end
    return false
end

-- Use LuaSocket's HTTP parser with a TLS socket that checks the NAS
-- certificate before sending any HTTP headers or body.
function API:requestOnce(method, path, payload, sink, total_timeout)
    local headers = {
        ["accept"] = "application/json, application/octet-stream, */*",
        ["host"] = self.host .. ":" .. self.port,
        ["connection"] = "close",
        ["user-agent"] = "KOReader/UGNAS Reader",
    }
    for key, value in pairs(self.headers) do headers[key] = value end
    local source
    if payload then
        local body = json.encode(payload)
        headers["content-type"] = "application/json"
        headers["content-length"] = tostring(#body)
        source = ltn12.source.string(body)
    end
    if self.query ~= "" then
        path = path .. (path:find("?", 1, true) and "&" or "?") .. self.query
    end
    local tcp, tls
    local tls_error, verified
    local deadline = socket.gettime() + total_timeout
    local timeout = math.min(total_timeout, API.relayAlias("https://" .. self.host) and 5 or 3)
    local function create()
        tcp = socket.try(socket.tcp())
        local connection = {}
        function connection:settimeout()
            return tcp:settimeout(timeout)
        end
        function connection.connect()
            socket.try(tcp:connect(self.host, self.port))
            tls = socket.try(ssl.wrap(tcp, {
                mode = "client", protocol = "any", verify = self.pin and "none" or "peer",
                cafile = self.pin and nil or "data/ca-bundle.crt",
                options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
            }))
            if tls.sni then tls:sni(self.host) end
            tls:settimeout(timeout)
            socket.try(tls:dohandshake())
            local cert = tls:getpeercertificate()
            local valid = cert and (self.pin and (cert:digest("sha256") or ""):lower() == self.pin
                or not self.pin and checkHostname(cert, self.host))
            if not valid then
                tls_error = "NAS 证书与配置的地址或指纹不匹配。"
                return nil, "certificate mismatch"
            end
            verified = true
            return 1
        end
        for _, method_name in ipairs({ "send", "receive", "dirty", "getfd", "close" }) do
            connection[method_name] = function(_, ...) return tls[method_name](tls, ...) end
        end
        return connection
    end
    local ok, result, code, response_headers = pcall(http.request, {
        host = self.host, port = self.port, scheme = "http", uri = path,
        method = method, headers = headers, redirect = false, proxy = false,
        source = source, create = create,
        sink = function(chunk, err)
            if socket.gettime() > deadline then return nil, "timeout" end
            return sink(chunk, err)
        end,
    })
    if tls then pcall(tls.close, tls) elseif tcp then pcall(tcp.close, tcp) end
    if not ok or not result then
        return nil, tls_error or "连接 NAS 失败或传输超时。", not verified
    end
    if code ~= 200 then return nil, "NAS HTTP " .. tostring(code) end
    return response_headers or {}
end

function API:request(method, path, payload, sink, total_timeout)
    local endpoint = self.connected_endpoint or self
    local headers, err, failed_to_connect = endpoint:requestOnce(method, path, payload, sink, total_timeout)
    if failed_to_connect then
        local alternative = endpoint == self and self.fallback or endpoint ~= self and self
        if alternative then
            endpoint = alternative
            headers, err = endpoint:requestOnce(method, path, payload, sink, total_timeout)
        end
    end
    if headers then self.connected_endpoint = endpoint end
    return headers, err
end

local function decode(envelope)
    if type(envelope) ~= "table" then return nil, "NAS 返回了无效响应。" end
    local code = tonumber(envelope.code)
    if code == 1010 or code == 401 or code == 403 then
        return nil, API.EXPIRED
    end
    if code ~= 200 and code ~= 0 then
        return nil, "NAS 阅读接口返回错误 " .. tostring(code or "未知")
    end
    return type(envelope.data) == "table" and envelope.data or {}
end

function API:exchange(method, path, payload, timeout)
    local chunks, size = {}, 0
    local headers, err = self:request(method, path, payload, function(chunk, receive_error)
        if receive_error then return nil, receive_error end
        if not chunk then return 1 end
        size = size + #chunk
        if size > MAX_JSON then return nil, "response too large" end
        chunks[#chunks + 1] = chunk
        return 1
    end, timeout or 6)
    if not headers then return nil, err end
    local envelope = json.decode(table.concat(chunks))
    if type(envelope) ~= "table" then return nil, "NAS 返回了无效响应。" end
    return envelope, headers
end

function API:json(method, path, payload)
    local envelope, err = self:exchange(method, PREFIX .. path, payload)
    if not envelope then
        if err == "NAS HTTP 401" or err == "NAS HTTP 403" then return nil, API.EXPIRED end
        return nil, err
    end
    return decode(envelope)
end

function API:recent(cursor)
    local path = "/books/progress/recent?limit=30"
    if cursor then path = path .. "&cursor=" .. escape(cursor) end
    return self:json("GET", path)
end

function API:books(cursor)
    return self:json("POST", "/books", { pageSize = 30, cursor = cursor })
end

function API:search(keyword, page)
    return self:json("POST", "/books/search", { keyword = keyword, pageNum = page, pageSize = 30 })
end

function API:progress(id, payload)
    return self:json(payload and "POST" or "GET", "/books/" .. escape(id) .. "/progress", payload)
end

function API:findText(id, quote)
    local path = "/books/" .. escape(id) .. "/search?page=1&page_size=12&q=" .. escape(quote)
    return self:json("GET", path)
end

function API:download(book, target)
    local part = target .. ".part"
    local file = io.open(part, "w+b")
    if not file then return nil, "无法创建 Kindle 缓存文件。" end
    local size = 0
    local headers, err = self:request("GET", PREFIX .. "/books/" .. escape(book.id) .. "/download",
        nil, function(chunk, receive_error)
            if receive_error then return nil, receive_error end
            if not chunk then return 1 end
            size = size + #chunk
            if size > MAX_BOOK then return nil, "book too large" end
            return file:write(chunk) and 1 or nil, "write failed"
        end, 180)
    if headers then
        file:seek("set", 0)
        local signature = file:read(5) or ""
        local valid = book.format == "pdf" and signature == "%PDF-"
            or book.format == "epub" and signature:sub(1, 4) == "PK\3\4"
        local length = tonumber(headers["content-length"])
        if not valid then
            file:seek("set", 0)
            local _, response_error = decode(json.decode(file:read(4096) or ""))
            err = signature:sub(1, 1) == "{" and response_error or "NAS 未返回有效的 " .. book.format:upper() .. " 文件。"
        elseif length and length ~= size then
            err = "书籍下载不完整。"
        end
    end
    if not file:close() then err = "无法写入 Kindle 缓存。" end
    if err == "NAS HTTP 401" or err == "NAS HTTP 403" then err = API.EXPIRED end
    if not err and not os.rename(part, target) then err = "无法完成 Kindle 缓存写入。" end
    if err then os.remove(part); return nil, err end
    return true
end

return API
