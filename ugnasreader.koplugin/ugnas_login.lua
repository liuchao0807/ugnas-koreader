local API = require("ugnas_api")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local json = require("rapidjson")
local md5 = require("ffi/sha2").md5
local mime = require("mime")

local Login = {}
local VERIFY = "/ugreen/v1/verify"
local USER = "/ugreen/v1/user/current/user?no_quota=true"

ffi.cdef[[
    void *d2i_RSA_PUBKEY(void **rsa, const unsigned char **der, long len);
    void *d2i_RSAPublicKey(void **rsa, const unsigned char **der, long len);
    int RSA_size(const void *rsa);
    int RSA_public_encrypt(int len, const unsigned char *input,
        unsigned char *output, void *rsa, int padding);
    void RSA_free(void *rsa);
]]

local function encrypt(encoded_key, value, allow_blocks)
    if type(encoded_key) ~= "string" or #encoded_key > 8192 then return end
    local pem = mime.unb64(encoded_key)
    if not pem or pem == "" then return end
    -- Some UGOS responses put an SPKI key inside a PKCS#1 PEM label.
    local der = pem:byte(1) == 0x30 and pem or mime.unb64(pem:gsub("%-%-%-%-%-[^\r\n]+%-%-%-%-%-", ""))
    if not der or der == "" then return end
    local crypto = ffi.loadlib("crypto", "57")
    local bytes = ffi.cast("const unsigned char *", der)
    local cursor = ffi.new("const unsigned char *[1]", bytes)
    local key = crypto.d2i_RSA_PUBKEY(nil, cursor, #der)
    if key == nil then
        cursor[0] = bytes
        key = crypto.d2i_RSAPublicKey(nil, cursor, #der)
    end
    if key == nil then return end
    ffi.gc(key, crypto.RSA_free)
    if cursor[0] ~= bytes + #der then return end
    local size = crypto.RSA_size(key)
    local limit = size - 11
    if limit <= 0 or (not allow_blocks and #value > limit) then return end
    -- UGOS legacy token encoding uses 117-byte chunks when a token exceeds one RSA block.
    if #value > limit then limit = math.min(limit, 117) end
    local output = ffi.new("unsigned char[?]", size)
    local blocks = {}
    for start = 1, #value, limit do
        local part = value:sub(start, start + limit - 1)
        local length = crypto.RSA_public_encrypt(#part, part, output, key, 1) -- RSA_PKCS1_PADDING
        if length ~= size then return end
        blocks[#blocks + 1] = ffi.string(output, length)
    end
    return mime.b64(table.concat(blocks))
end

local function exchange(api, method, path, payload, label)
    local envelope, headers = api:exchange(method, path, payload)
    if not envelope then return nil, headers end
    local code = tonumber(envelope.code)
    if code ~= 200 and code ~= 0 then
        return nil, label .. "（UGOS " .. tostring(code or "未知") .. "）。"
    end
    return type(envelope.data) == "table" and envelope.data or {}, headers
end

local function endpoints(config)
    return config and (config.endpoints or { config }) or {}
end

function Login.savedAlias(config)
    for _, entry in ipairs(endpoints(config)) do
        local alias = API.relayAlias(entry.origin)
        if alias then return alias end
    end
end

function Login.savedLAN(config)
    for _, entry in ipairs(endpoints(config)) do
        if not API.relayAlias(entry.origin) then return entry end
    end
end

function Login.resolve(address)
    local host = address:lower():gsub("^https://", ""):gsub("/$", "")
    local relay = API.relayAlias("https://" .. host)
    local alias = relay or host:match("^([a-z0-9-]+)%.ug%.link$") or host:match("^([a-z0-9-]+)$")
    if not alias or alias == "www" then return nil, "请输入专属 UGREENlink 地址或 ID。" end
    if relay then return "https://" .. host, alias end
    local api = assert(API.new({ origin = "https://api.ugnas.com", headers = { lang = "zh-CN" } }, true))
    local data, err = exchange(api, "POST", "/api/p2p/v2/ta/nodeInfo/byAlias",
        { alias = alias }, "无法解析 UGREENlink 地址")
    if not data then return nil, err end
    local domain = data.relayDomain
    if data.alias ~= alias or type(domain) ~= "string" or not domain:match("^[a-z0-9-]+%.ug%.link$") then
        return nil, "UGREENlink 未返回有效的中继地址。"
    end
    return "https://" .. alias .. "." .. domain, alias
end

local function userIdentity(api, device)
    api.headers["api-version"] = "2"
    local user, err = exchange(api, "GET", USER, nil, "无法核对 NAS 登录账号")
    api.headers["api-version"] = nil
    if not user then return nil, err end
    if type(user.uid) ~= "number" and (type(user.uid) ~= "string" or user.uid == "") then
        return nil, "NAS 未返回登录账号的 UID。"
    end
    return "ugnas:" .. device .. ":" .. tostring(user.uid)
end

local function publicAPI(context)
    return API.new({ origin = context.endpoint.origin, sha256 = context.endpoint.sha256,
        headers = { ["ug-client-id"] = context.client_id, lang = "zh-CN" } }, true)
end

local function finish(context, data, previous)
    if data.enable_force_otp or data.enable_change_pwd or data.password_expire then
        return nil, "请先在 UGOS 网页完成账号安全设置，再回到 Kindle 登录。"
    end
    local token = data.token or data.api_token
    if type(token) ~= "string" or token == "" then return nil, "UGOS 未返回登录会话。" end
    local headers = { ["ug-client-id"] = context.client_id }
    local query
    if data.auth_type == "header" or data.token_where == "header" then
        local encrypted = encrypt(data.public_key, token, true)
        if not encrypted then return nil, "无法生成 UGOS 会话请求头。" end
        headers["x-ugreen-token"] = encrypted
    else
        query = { token = token }
    end
    headers["x-ugreen-security-key"] = md5(token)

    local api = assert(API.new{ origin = context.endpoint.origin, sha256 = context.endpoint.sha256,
        headers = headers, query = query })
    local libraries, err = api:json("GET", "/libraries")
    if not libraries then return nil, err end
    local device = context.alias or context.endpoint.origin
    local identity, identity_error = userIdentity(api, device)
    if not identity then return nil, identity_error end
    if context.expected_identity and identity ~= context.expected_identity then
        return nil, "NAS 账号身份有变化。请手动登录。"
    end
    local entries = { context.endpoint }
    local matching_origin
    for _, entry in ipairs(endpoints(previous)) do
        if entry.origin == context.endpoint.origin and entry.sha256 == context.endpoint.sha256
                or context.alias and API.relayAlias(entry.origin) == context.alias then
            matching_origin = entry
            break
        end
    end

    local profile
    if matching_origin then
        -- Check the imported session against the same NAS before adopting its cache.
        local previous_api = API.new{ origin = context.endpoint.origin, sha256 = context.endpoint.sha256,
            headers = previous.headers, query = previous.query }
        if previous.identity == identity or not previous.identity and previous_api
                and userIdentity(previous_api, device) == identity then
            profile = previous.profile or previous.origin
        end
        for _, entry in ipairs(endpoints(previous)) do
            if entry ~= matching_origin then entries[#entries + 1] = entry end
        end
    end
    return { config = { profile = profile or identity, identity = identity, username = context.username,
        client_id = context.client_id, endpoints = entries, headers = headers, query = query } }
end

local function authenticate(api, context, password, previous)
    local data, response_headers = exchange(api, "POST", VERIFY .. "/check",
        { username = context.username }, "无法取得 UGOS 登录公钥")
    if not data then return nil, response_headers end
    local encrypted = encrypt(response_headers["x-rsa-token"], password)
    if not encrypted then return nil, "无法加密密码。请检查 NAS 登录公钥和密码长度。" end

    -- Bind the password and subsequent OTP request to the endpoint that issued the key.
    local endpoint = api.connected_endpoint or api
    context.endpoint = { origin = endpoint.origin, sha256 = endpoint.sha256 }
    local err
    data, err = exchange(assert(publicAPI(context)), "POST", VERIFY .. "/login",
        { username = context.username, password = encrypted, keepalive = true,
            otp = true, is_simple = true, support_force_otp = true }, "NAS 登录失败")
    if not data then return nil, err end
    if data.enable_otp and not data.enable_force_otp then
        local token_id = data.token_id or data.token
        if type(token_id) ~= "string" or token_id == "" then return nil, "UGOS 未返回两步验证会话。" end
        context.token_id = token_id
        context.email = type(data.urgent_email) == "string" and data.urgent_email ~= ""
        return { otp = context }
    end
    return finish(context, data, previous)
end

function Login.start(address, username, password, client_id, previous, lan)
    local context = { username = username, client_id = client_id }
    if lan then
        context.endpoint = { origin = address:gsub("/$", ""), sha256 = lan.sha256 }
        local saved_lan = Login.savedLAN(previous)
        if saved_lan and context.endpoint.origin == saved_lan.origin
                and context.endpoint.sha256 == saved_lan.sha256 then
            context.alias = Login.savedAlias(previous)
        end
    else
        local origin, alias = Login.resolve(address)
        if not origin then return nil, alias end
        context.endpoint, context.alias = { origin = origin }, alias
    end
    local api, err = publicAPI(context)
    if not api then return nil, err end
    return authenticate(api, context, password, previous)
end

function Login.canRenew(config)
    return config and type(config.password) == "string" and config.password ~= ""
        and type(config.identity) == "string" and type(config.username) == "string" and type(config.client_id) == "string"
end

function Login.renew(config)
    local api, err = API.fromConfig{
        endpoints = config.endpoints, origin = config.origin, sha256 = config.sha256,
        headers = { ["ug-client-id"] = config.client_id, lang = "zh-CN" },
    }
    if not api then return nil, err end
    local context = { username = config.username, client_id = config.client_id,
        alias = Login.savedAlias(config), expected_identity = config.identity }
    return authenticate(api, context, config.password, config)
end

function Login.sendCode(context)
    return exchange(assert(publicAPI(context)), "POST", "/ugreen/v1/otp/mail/send/code",
        { username = context.username }, "验证码发送失败")
end

function Login.verify(context, code, by_email, previous)
    local data, err = exchange(assert(publicAPI(context)), "POST", VERIFY .. "/code/login", {
        code = code, type = by_email and 2 or 1, token_id = context.token_id, trust = false,
        trust_info = { client_type = "web", system = "linux", dev_name = "KOReader" },
    }, "两步验证失败")
    if not data then return nil, err end
    return finish(context, data, previous)
end

function Login.save(path, config)
    local encoded = json.encode(config)
    local template = path .. ".XXXXXX"
    local name = ffi.new("char[?]", #template + 1, template)
    local fd = ffi.C.mkstemps(name, 0)
    if fd < 0 then return end
    local temporary = ffi.string(name)
    local written = ffiutil.writeToFD(fd, encoded)
    if written then ffiutil.fsyncOpenedFile(fd, true) end
    local closed = ffi.C.close(fd) == 0
    if written and closed and os.rename(temporary, path) then
        ffiutil.fsyncDirectory(path)
        return true
    end
    os.remove(temporary)
end

return Login
