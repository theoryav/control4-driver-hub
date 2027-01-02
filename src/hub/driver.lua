-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  Driver Hub (agent) - test version with a built-in MCP server
  Manufacturer THEORY, creator Steven Stogrin

  What it does
  - Collects logs, reports, state and actions from drivers that include the
    small hub_reporter.lua add-on (they talk to this agent with C4:SendToDevice).
  - Optionally runs a minimal MCP (Model Context Protocol) server on the
    controller's LAN address so Claude can read those logs and reports and run
    actions the drivers marked as allowed.

  Safety
  - The MCP server is OFF by default, and turns itself off after "Auto Off After".
  - Every request needs the Password property (HTTP header
    "Authorization: Bearer <password>"). No password = the server won't start.
  - Only private LAN addresses (10/8, 172.16/12, 192.168/16, 127/8) may connect;
    5 bad passwords in 5 minutes block that address for 15 minutes.
  - Requests carrying a browser Origin header from a public site are refused.
  - Everything returned is passed through redaction (passwords, tokens, keys,
    cookies, bearer values, JWTs, and this driver's own password are masked).
  - Actions: "None", "Read-only actions" (default) or "All actions"; each driver
    declares which of its actions are read-only.

  The GitHub updater half will be added to this same agent later.
]]

DRIVER_NAME    = 'Driver Hub'
DRIVER_VERSION = '2027.01.01.4'
HUB_C4Z        = 'driver_hub.c4z'
UPDATE_REPO    = 'theoryav/control4-driver-hub'

require('theory_updater')

local MAX_LOG_LINES     = 3000
local MAX_REPORTS_EACH  = 5
local MAX_REQUEST_BYTES = 65536
local MAX_REPORT_CHARS  = 200000
local SERVER_NAME       = 'control4-driver-hub'

-- protocol versions we answer to (newest first)
local PROTOCOL_VERSIONS = { '2026-07-28', '2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05' }
local LEGACY_VERSIONS   = { '2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05' }

S = S or {
  drivers   = {},   -- [deviceId] = { id, name, file, version, actions = {}, lastSeen, state, stateTs, addon }
  logs      = {},   -- ring of { seq, ts, dev, level, text }
  logSeq    = 0,
  reports   = {},   -- [deviceId] = list of { seq, ts, title, text, source }
  reportSeq = 0,
  parts     = {},   -- chunk reassembly: [dev..':'..rid] = { parts = {}, n, title, ... }
  conns     = {},   -- [handle] = { buf, ip, since }
  pending   = {},   -- [reqId] = { handle, rpcId, timer, dev, action, version }
  reqSeq    = 0,
  fails     = {},   -- [ip] = { count, first, blockedUntil }
  server    = { on = false, port = nil, startedAt = nil, offAt = nil, timer = nil, requests = 0, lastClient = '' },
  debug     = false,
  debugTimer = nil,
}

---------------------------------------------------------------------------
-- small helpers
---------------------------------------------------------------------------
local function now() return os.time() end

local function tsText(t)
  return os.date('%Y-%m-%d %H:%M:%S', t or now())
end

local function prop(name)
  local v = nil
  pcall(function() v = Properties[name] end)
  return v
end

local ShowHide
local function setProp(name, value)
  pcall(function() C4:UpdateProperty(name, tostring(value)) end)
  if name == 'MCP Server' and ShowHide then ShowHide() end
end

-- Server settings always stay visible, including while the server is off,
-- because they can be needed for setup (the MCP server is the
-- exception to hiding unused settings). Shown again at start-up in case an
-- earlier build hid them.
ShowHide = function()
  for _, n in ipairs({ 'Auto Off After', 'Port', 'Allowed Client IPs', 'Actions Allowed',
      'Server Address', 'Turns Off At', 'Last Client' }) do
    pcall(function() C4:SetPropertyAttribs(n, 0) end)
  end
end

local function myId()
  local id = 0
  pcall(function() id = C4:GetDeviceID() end)
  return tonumber(id) or 0
end

local function trim(s) return (tostring(s or ''):gsub('^%s+', ''):gsub('%s+$', '')) end

local function dbg(msg)
  if S.debug then print('[Driver Hub] ' .. tostring(msg)) end
end

---------------------------------------------------------------------------
-- JSON (self-contained; empty tables encode as {} unless marked as arrays)
---------------------------------------------------------------------------
JSON = {}
local ARRAY_MT = { __jsonarray = true }
function JSON.array(t) return setmetatable(t or {}, ARRAY_MT) end
JSON.null = setmetatable({}, { __jsonnull = true })

local escMap = { ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
local function escStr(s)
  s = s:gsub('[%c"\\]', function(c)
    return escMap[c] or string.format('\\u%04x', c:byte())
  end)
  return '"' .. s .. '"'
end

local function isArray(t)
  local mt = getmetatable(t)
  if mt and mt.__jsonarray then return true end
  local n = 0
  for k in pairs(t) do
    if type(k) ~= 'number' or k < 1 or math.floor(k) ~= k then return false end
    n = n + 1
  end
  return n > 0 and n == #t
end

local function encode(v, depth)
  depth = depth or 0
  if depth > 40 then return 'null' end
  local tv = type(v)
  if v == nil or v == JSON.null then return 'null'
  elseif tv == 'boolean' then return v and 'true' or 'false'
  elseif tv == 'number' then
    if v ~= v or v == math.huge or v == -math.huge then return 'null' end
    if math.floor(v) == v and math.abs(v) < 1e15 then return string.format('%d', v) end
    return string.format('%.14g', v)
  elseif tv == 'string' then return escStr(v)
  elseif tv == 'table' then
    local out = {}
    if isArray(v) then
      for i = 1, #v do out[#out + 1] = encode(v[i], depth + 1) end
      return '[' .. table.concat(out, ',') .. ']'
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    for _, k in ipairs(keys) do
      local val = v[k]
      if val == nil then val = v[tonumber(k)] end
      if type(val) ~= 'function' then out[#out + 1] = escStr(k) .. ':' .. encode(val, depth + 1) end
    end
    return '{' .. table.concat(out, ',') .. '}'
  end
  return 'null'
end
JSON.encode = function(v) return encode(v, 0) end

local function utf8char(cp)
  if cp < 0x80 then return string.char(cp)
  elseif cp < 0x800 then return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
  elseif cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
  end
  return string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
    0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

function JSON.decode(str)
  local pos = 1
  local function err(m) error('JSON: ' .. m .. ' at ' .. pos, 0) end
  local function ws() pos = str:find('[^ \t\r\n]', pos) or (#str + 1) end
  local value
  local function parseString()
    pos = pos + 1
    local parts = {}
    while true do
      local s, e = str:find('["\\]', pos)
      if not s then err('unterminated string') end
      parts[#parts + 1] = str:sub(pos, s - 1)
      if str:sub(s, s) == '"' then pos = s + 1; break end
      local c = str:sub(s + 1, s + 1)
      if c == 'u' then
        local cp = tonumber(str:sub(s + 2, s + 5), 16) or 63
        pos = s + 6
        if cp >= 0xD800 and cp <= 0xDBFF and str:sub(pos, pos + 1) == '\\u' then
          local lo = tonumber(str:sub(pos + 2, pos + 5), 16) or 0
          if lo >= 0xDC00 and lo <= 0xDFFF then
            cp = 0x10000 + (cp - 0xD800) * 1024 + (lo - 0xDC00)
            pos = pos + 6
          end
        end
        parts[#parts + 1] = utf8char(cp)
      else
        local map = { b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }
        parts[#parts + 1] = map[c] or c
        pos = s + 2
      end
    end
    return table.concat(parts)
  end
  function value()
    ws()
    local c = str:sub(pos, pos)
    if c == '{' then
      local t = {}
      pos = pos + 1; ws()
      if str:sub(pos, pos) == '}' then pos = pos + 1; return t end
      while true do
        ws()
        if str:sub(pos, pos) ~= '"' then err('expected key') end
        local k = parseString()
        ws()
        if str:sub(pos, pos) ~= ':' then err('expected :') end
        pos = pos + 1
        t[k] = value()
        ws()
        local d = str:sub(pos, pos)
        pos = pos + 1
        if d == '}' then return t end
        if d ~= ',' then err('expected , or }') end
      end
    elseif c == '[' then
      local t = JSON.array({})
      pos = pos + 1; ws()
      if str:sub(pos, pos) == ']' then pos = pos + 1; return t end
      while true do
        t[#t + 1] = value()
        ws()
        local d = str:sub(pos, pos)
        pos = pos + 1
        if d == ']' then return t end
        if d ~= ',' then err('expected , or ]') end
      end
    elseif c == '"' then return parseString()
    elseif str:sub(pos, pos + 3) == 'true' then pos = pos + 4; return true
    elseif str:sub(pos, pos + 4) == 'false' then pos = pos + 5; return false
    elseif str:sub(pos, pos + 3) == 'null' then pos = pos + 4; return nil
    else
      local s, e = str:find('^-?%d+%.?%d*[eE]?[-+]?%d*', pos)
      if not s then err('unexpected character') end
      local n = tonumber(str:sub(s, e))
      if not n then err('bad number') end
      pos = e + 1
      return n
    end
  end
  local ok, res = pcall(value)
  if not ok then return nil, res end
  ws()
  if pos <= #str then return nil, 'JSON: trailing data at ' .. pos end
  return res
end

---------------------------------------------------------------------------
-- Redaction: nothing secret leaves through the MCP server
---------------------------------------------------------------------------
local SECRET_WORDS = { 'password', 'passwd', 'pwd', 'passcode', 'token', 'secret', 'apikey', 'api_key',
  'authorization', 'cookie', 'session', 'bearer', 'credential', 'privatekey', 'private_key', 'signature',
  'appkey', 'app_key', 'loginkey', 'udpid', 'key' }

local function ciPattern(word)
  return (word:gsub('%a', function(c) return '[' .. c:lower() .. c:upper() .. ']' end))
end
local SECRET_PATTERNS = {}
for _, w in ipairs(SECRET_WORDS) do SECRET_PATTERNS[#SECRET_PATTERNS + 1] = ciPattern(w) end

local function isSecretKey(k)
  k = tostring(k or ''):lower()
  for _, w in ipairs(SECRET_WORDS) do
    if k:find(w, 1, true) then
      -- "key" alone is too broad for things like "monkey"/"keypad": require word-ish match
      if w ~= 'key' then return true end
      if k == 'key' or k:find('[_%-%s]key$') or k:find('^key[_%-%s]') or k:find('key$') and #k <= 12 then return true end
    end
  end
  return false
end

function Redact(s)
  if type(s) ~= 'string' or s == '' then return s end
  -- JWTs
  s = s:gsub('eyJ[%w%-_]+%.[%w%-_]+%.[%w%-_]*', '[hidden-jwt]')
  -- Bearer / Basic values
  s = s:gsub('([Bb][Ee][Aa][Rr][Ee][Rr]%s+)[%w%-%._~%+/=]+', '%1***')
  s = s:gsub('([Bb][Aa][Ss][Ii][Cc]%s+)[%w%+/=]+', '%1***')
  -- key = value / "key": "value" / key: value
  for _, p in ipairs(SECRET_PATTERNS) do
    s = s:gsub('([%w_%-]*' .. p .. '[%w_%-]*["\']?%s*[:=]%s*)("?)([^"\',;&%s}%]]+)', function(lead, q, val)
      if val == '***' or val == '' then return lead .. q .. val end
      return lead .. q .. '***'
    end)
  end
  -- this driver's own password, wherever it appears
  local pw = trim(prop('Password'))
  if #pw >= 4 then
    local i = 1
    while true do
      local a, b = s:find(pw, i, true)
      if not a then break end
      s = s:sub(1, a - 1) .. '***' .. s:sub(b + 1)
      i = a + 3
    end
  end
  return s
end

function RedactValue(v, depth)
  depth = depth or 0
  if depth > 20 then return nil end
  if type(v) == 'string' then return Redact(v) end
  if type(v) ~= 'table' then return v end
  local out = isArray(v) and JSON.array({}) or {}
  for k, val in pairs(v) do
    if type(k) == 'string' and isSecretKey(k) and type(val) ~= 'table' then
      out[k] = '***'
    else
      out[k] = RedactValue(val, depth + 1)
    end
  end
  return out
end

---------------------------------------------------------------------------
-- Logs, reports, registry
---------------------------------------------------------------------------
local function addLog(dev, level, text, ts)
  S.logSeq = S.logSeq + 1
  S.logs[#S.logs + 1] = { seq = S.logSeq, ts = ts or now(), dev = tonumber(dev) or 0,
    level = tostring(level or 'info'), text = tostring(text or '') }
  if #S.logs > MAX_LOG_LINES then
    local drop = #S.logs - MAX_LOG_LINES
    local n = {}
    for i = drop + 1, #S.logs do n[#n + 1] = S.logs[i] end
    S.logs = n
  end
end

function HubLog(level, text)
  addLog(myId(), level, text)
  dbg(text)
end

local function addReport(dev, title, text, source)
  dev = tonumber(dev) or 0
  text = tostring(text or '')
  if #text > MAX_REPORT_CHARS then text = text:sub(1, MAX_REPORT_CHARS) .. '\n[report cut at ' .. MAX_REPORT_CHARS .. ' chars]' end
  S.reportSeq = S.reportSeq + 1
  local list = S.reports[dev] or {}
  table.insert(list, 1, { seq = S.reportSeq, ts = now(), title = tostring(title or 'Report'), text = text, source = source or 'driver' })
  while #list > MAX_REPORTS_EACH do table.remove(list) end
  S.reports[dev] = list
end

local function deviceName(dev)
  local name = nil
  pcall(function() name = C4:GetDeviceDisplayName(tonumber(dev)) end)
  return name
end

local function persistRegistry()
  local ids = {}
  for id, d in pairs(S.drivers) do
    ids[#ids + 1] = { id = id, name = d.name, file = d.file, version = d.version }
  end
  pcall(function() PersistData = PersistData or {}; PersistData.HubDrivers = JSON.encode(JSON.array(ids)) end)
end

local function loadRegistry()
  local raw = nil
  pcall(function() raw = PersistData and PersistData.HubDrivers end)
  if type(raw) ~= 'string' then return end
  local list = JSON.decode(raw)
  if type(list) ~= 'table' then return end
  for _, d in ipairs(list) do
    local id = tonumber(d.id)
    if id and not S.drivers[id] then
      S.drivers[id] = { id = id, name = d.name, file = d.file, version = d.version, actions = {}, lastSeen = nil, fromMemory = true }
    end
  end
end

local function updateDriversProp()
  local lines = {}
  local ids = {}
  for id in pairs(S.drivers) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local d = S.drivers[id]
    lines[#lines + 1] = string.format('%s v%s (%d)%s', tostring(d.name or '?'), tostring(d.version or '?'), id,
      d.lastSeen and '' or ' - not heard from yet')
  end
  setProp('Connected Drivers', #lines > 0 and table.concat(lines, '; ') or 'None yet')
end

-- the hub registers itself so its own logs and actions show up too
HUB_ACTIONS = {
  { id = 'hub_status', label = 'Hub status', description = 'Server state, timers and registered drivers', readonly = true },
}

local function registerSelf()
  local id = myId()
  S.drivers[id] = S.drivers[id] or {}
  local d = S.drivers[id]
  d.id = id; d.name = DRIVER_NAME; d.file = HUB_C4Z; d.version = DRIVER_VERSION
  d.actions = HUB_ACTIONS; d.lastSeen = now(); d.addon = 'built-in'; d.isHub = true
end

---------------------------------------------------------------------------
-- Messages from drivers (hub_reporter.lua add-on)
---------------------------------------------------------------------------
local function capturing() return S.server.on and 1 or 0 end

function SendHello(dev)
  local targets = {}
  if dev then targets[tonumber(dev)] = true
  else for id, d in pairs(S.drivers) do if not d.isHub then targets[id] = true end end end
  for id in pairs(targets) do
    pcall(function() C4:SendToDevice(id, 'HUB_HELLO', { HUB = tostring(myId()), CAPTURE = tostring(capturing()), VERSION = DRIVER_VERSION }) end)
  end
end

local function broadcastCapture()
  for id, d in pairs(S.drivers) do
    if not d.isHub then
      pcall(function() C4:SendToDevice(id, 'HUB_CAPTURE', { HUB = tostring(myId()), ON = tostring(capturing()) }) end)
    end
  end
end

-- chunk reassembly: returns full text when all parts arrived, else nil
local function assemble(dev, params)
  local parts = tonumber(params.PARTS) or 1
  local part = tonumber(params.PART) or 1
  if parts <= 1 then return params.DATA or '' end
  local key = tostring(dev) .. ':' .. tostring(params.RID or params.REQ or '0')
  local p = S.parts[key]
  if not p then p = { n = parts, got = 0, chunks = {}, started = now() }; S.parts[key] = p end
  if not p.chunks[part] then p.chunks[part] = params.DATA or ''; p.got = p.got + 1 end
  if p.got >= p.n then
    S.parts[key] = nil
    local out = {}
    for i = 1, p.n do out[#out + 1] = p.chunks[i] or '' end
    return table.concat(out)
  end
  -- clean up stale partials
  for k, v in pairs(S.parts) do if now() - (v.started or 0) > 120 then S.parts[k] = nil end end
  return nil
end

local finishPending -- forward

local function handleDriverMessage(cmd, params)
  local dev = tonumber(params.DEVICE)
  if not dev then return end
  local d = S.drivers[dev]
  if cmd == 'HUB_REGISTER' then
    local info = JSON.decode(params.DATA or '{}') or {}
    local isNew = (d == nil) or d.fromMemory
    d = d or {}
    d.id = dev
    d.name = info.name or deviceName(dev) or ('Device ' .. dev)
    d.file = info.file
    d.version = info.version
    d.addon = info.addon
    d.actions = {}
    for _, a in ipairs(info.actions or {}) do
      if type(a) == 'table' and a.id then
        d.actions[#d.actions + 1] = { id = tostring(a.id), label = tostring(a.label or a.id),
          description = tostring(a.description or ''), readonly = (a.readonly == true),
          kind = a.kind and tostring(a.kind) or nil }
      end
    end
    d.lastSeen = now()
    d.fromMemory = nil
    S.drivers[dev] = d
    if isNew then HubLog('info', 'Driver registered: ' .. d.name .. ' v' .. tostring(d.version) .. ' (' .. dev .. ')') end
    persistRegistry()
    updateDriversProp()
    pcall(function() C4:SendToDevice(dev, 'HUB_CAPTURE', { HUB = tostring(myId()), ON = tostring(capturing()) }) end)
    return
  end
  if not d then
    -- unknown driver: ask it to register
    SendHello(dev)
    S.drivers[dev] = { id = dev, name = deviceName(dev) or ('Device ' .. dev), actions = {}, lastSeen = now() }
    d = S.drivers[dev]
  end
  d.lastSeen = now()
  if cmd == 'HUB_LOG' then
    local lines = JSON.decode(params.DATA or '[]') or {}
    for _, l in ipairs(lines) do
      if type(l) == 'table' then addLog(dev, l[2] or 'info', l[3] or '', tonumber(l[1])) end
    end
  elseif cmd == 'HUB_REPORT' then
    local text = assemble(dev, params)
    if text then addReport(dev, params.TITLE, text, 'driver') end
  elseif cmd == 'HUB_STATE' then
    local st = JSON.decode(params.DATA or '{}')
    if type(st) == 'table' then d.state = st; d.stateTs = now() end
  elseif cmd == 'HUB_ACTION_RESULT' then
    local text = assemble(dev, params)
    if text then
      local ok = params.OK ~= '0'
      local entry = S.pending[tostring(params.REQ)]
      local title = 'Action: ' .. tostring(params.ACTION or (entry and entry.action) or '?')
      addReport(dev, title, text, 'action')
      if entry then finishPending(tostring(params.REQ), ok, text) end
    end
  end
end

---------------------------------------------------------------------------
-- HTTP server
---------------------------------------------------------------------------
local STATUS_TEXT = { [200] = 'OK', [202] = 'Accepted', [204] = 'No Content', [400] = 'Bad Request',
  [401] = 'Unauthorized', [403] = 'Forbidden', [404] = 'Not Found', [405] = 'Method Not Allowed',
  [413] = 'Payload Too Large', [429] = 'Too Many Requests', [500] = 'Internal Server Error' }

local function httpSend(handle, code, body, ctype, extra)
  body = body or ''
  local head = { 'HTTP/1.1 ' .. code .. ' ' .. (STATUS_TEXT[code] or 'OK') }
  head[#head + 1] = 'Server: ' .. SERVER_NAME .. '/' .. DRIVER_VERSION
  head[#head + 1] = 'Content-Length: ' .. #body
  if #body > 0 then head[#head + 1] = 'Content-Type: ' .. (ctype or 'application/json') end
  head[#head + 1] = 'Cache-Control: no-store'
  head[#head + 1] = 'Connection: keep-alive'
  for k, v in pairs(extra or {}) do head[#head + 1] = k .. ': ' .. v end
  local data = table.concat(head, '\r\n') .. '\r\n\r\n' .. body
  pcall(function() C4:ServerSend(handle, data) end)
end

local function closeClient(handle)
  pcall(function() C4:ServerCloseClient(handle) end)
  S.conns[handle] = nil
end

local function isPrivateIp(ip)
  ip = tostring(ip or ''):gsub('^::ffff:', '')
  local a, b = ip:match('^(%d+)%.(%d+)%.%d+%.%d+$')
  a, b = tonumber(a), tonumber(b)
  if not a then return ip == '::1' end
  if a == 10 or a == 127 then return true end
  if a == 192 and b == 168 then return true end
  if a == 172 and b >= 16 and b <= 31 then return true end
  if a == 169 and b == 254 then return true end
  return false
end

local function clientAllowed(ip)
  ip = tostring(ip or ''):gsub('^::ffff:', '')
  if not isPrivateIp(ip) then return false, 'not a home-network address' end
  local allow = trim(prop('Allowed Client IPs'))
  if allow ~= '' then
    for entry in allow:gmatch('[^,%s]+') do
      if entry == ip then return true end
      local prefix = entry:match('^(.-)%*$')
      if prefix and ip:sub(1, #prefix) == prefix then return true end
    end
    return false, 'not in Allowed Client IPs'
  end
  return true
end

local function originAllowed(origin)
  if not origin or origin == '' or origin == 'null' then return true end
  local host = origin:match('^https?://([^/:]+)')
  if not host then return false end
  if host == 'localhost' then return true end
  return isPrivateIp(host)
end

local function blocked(ip)
  local f = S.fails[ip]
  return f and f.blockedUntil and f.blockedUntil > now()
end

local function noteFail(ip)
  local f = S.fails[ip]
  if not f or now() - (f.first or 0) > 300 then f = { count = 0, first = now() } end
  f.count = f.count + 1
  if f.count >= 5 then
    f.blockedUntil = now() + 900
    HubLog('warn', 'Blocked ' .. ip .. ' for 15 minutes after 5 wrong passwords')
    pcall(function() C4:FireEvent('MCP Client Blocked') end)
  end
  S.fails[ip] = f
end

local function authorized(headers)
  local pw = trim(prop('Password'))
  if #pw < 8 then return false end
  local auth = headers['authorization'] or ''
  local given = auth:match('^[Bb]earer%s+(.+)$')
  if not given then given = headers['x-hub-password'] end
  return given ~= nil and trim(given) == pw
end

local handleRpc -- forward

local function handleHttp(handle, ip, method, path, headers, body)
  S.server.requests = S.server.requests + 1
  path = (path or '/'):gsub('%?.*$', '')
  if method == 'GET' and (path == '/health' or path == '/') then
    httpSend(handle, 200, 'ok\n', 'text/plain')
    return
  end
  if not originAllowed(headers['origin']) then
    HubLog('warn', 'Refused request with Origin ' .. tostring(headers['origin']) .. ' from ' .. ip)
    httpSend(handle, 403, '{"error":"origin not allowed"}')
    return
  end
  if blocked(ip) then
    httpSend(handle, 429, '{"error":"too many wrong passwords; try again later"}')
    return
  end
  if path ~= '/mcp' then
    httpSend(handle, 404, '{"error":"not found; use /mcp"}')
    return
  end
  if not authorized(headers) then
    noteFail(ip)
    HubLog('warn', 'Wrong or missing password from ' .. ip)
    httpSend(handle, 401, '{"error":"unauthorized"}', nil, { ['WWW-Authenticate'] = 'Bearer realm="driver-hub"' })
    return
  end
  S.fails[ip] = nil
  if method == 'OPTIONS' then httpSend(handle, 204, '', nil, { Allow = 'POST' }); return end
  if method == 'DELETE' then httpSend(handle, 204, ''); return end
  if method ~= 'POST' then
    httpSend(handle, 405, '{"error":"use POST"}', nil, { Allow = 'POST' })
    return
  end
  S.server.lastClient = ip .. ' at ' .. tsText()
  setProp('Last Client', S.server.lastClient)
  local msg, err = JSON.decode(body or '')
  if type(msg) ~= 'table' then
    httpSend(handle, 400, JSON.encode({ jsonrpc = '2.0', id = JSON.null, error = { code = -32700, message = 'Parse error: ' .. tostring(err) } }))
    return
  end
  if isArray(msg) then
    -- batches (2025-03-26): answer each synchronously; deferred actions are not supported inside batches
    local out = JSON.array({})
    for _, m in ipairs(msg) do
      local r = handleRpc(m, nil, headers)
      if r then out[#out + 1] = r end
    end
    if #out == 0 then httpSend(handle, 202, '') else httpSend(handle, 200, JSON.encode(out)) end
    return
  end
  local reply, deferred = handleRpc(msg, handle, headers)
  if deferred then return end
  if reply == nil then httpSend(handle, 202, ''); return end
  httpSend(handle, 200, JSON.encode(reply))
end

local function processBuffer(handle)
  local c = S.conns[handle]
  if not c then return end
  while true do
    local hEnd = c.buf:find('\r\n\r\n', 1, true)
    if not hEnd then
      if #c.buf > 16384 then httpSend(handle, 413, ''); closeClient(handle) end
      return
    end
    local head = c.buf:sub(1, hEnd - 1)
    local method, path = head:match('^(%u+)%s+(%S+)%s+HTTP/1%.%d')
    if not method then httpSend(handle, 400, ''); closeClient(handle); return end
    local headers = {}
    for line in head:gmatch('[^\r\n]+') do
      local k, v = line:match('^([^:]+):%s*(.*)$')
      if k then headers[k:lower()] = v end
    end
    local len = tonumber(headers['content-length'] or '0') or 0
    if len > MAX_REQUEST_BYTES then httpSend(handle, 413, ''); closeClient(handle); return end
    if (headers['transfer-encoding'] or ''):lower():find('chunked') then
      httpSend(handle, 400, '{"error":"chunked bodies not supported; send Content-Length"}'); closeClient(handle); return
    end
    if #c.buf < hEnd + 3 + len then return end
    local body = c.buf:sub(hEnd + 4, hEnd + 3 + len)
    c.buf = c.buf:sub(hEnd + 4 + len)
    local ok, e = pcall(handleHttp, handle, c.ip, method, path, headers, body)
    if not ok then
      HubLog('error', 'Request failed: ' .. tostring(e))
      httpSend(handle, 500, JSON.encode({ error = 'internal error' }))
    end
    if not S.conns[handle] then return end
  end
end

function OnServerConnectionStatusChanged(handle, port, status, address)
  if status == 'ONLINE' then
    local ok, why = clientAllowed(address)
    if not ok or not S.server.on then
      HubLog('warn', 'Refused connection from ' .. tostring(address) .. ' (' .. tostring(why or 'server off') .. ')')
      pcall(function() C4:ServerCloseClient(handle) end)
      return
    end
    S.conns[handle] = { buf = '', ip = tostring(address or '?'):gsub('^::ffff:', ''), since = now() }
    dbg('Client connected ' .. tostring(address))
  else
    S.conns[handle] = nil
    for id, p in pairs(S.pending) do if p.handle == handle then p.handle = nil end end
  end
end

function OnServerDataIn(handle, data, address, port)
  local c = S.conns[handle]
  if not c then
    -- some OS versions may deliver data before the status callback
    local ok = clientAllowed(address)
    if not ok or not S.server.on then pcall(function() C4:ServerCloseClient(handle) end); return end
    c = { buf = '', ip = tostring(address or '?'):gsub('^::ffff:', ''), since = now() }
    S.conns[handle] = c
  end
  c.buf = c.buf .. (data or '')
  if #c.buf > MAX_REQUEST_BYTES + 16384 then httpSend(handle, 413, ''); closeClient(handle); return end
  processBuffer(handle)
end

function OnServerStatusChanged(port, status)
  HubLog('info', 'Server on port ' .. tostring(port) .. ' is ' .. tostring(status))
  if status == 'OFFLINE' and S.server.on and tonumber(port) == S.server.port then
    setProp('Server Status', 'Offline (port ' .. tostring(port) .. ' closed)')
  end
end

---------------------------------------------------------------------------
-- Server on / off with auto-off timer
---------------------------------------------------------------------------
local function autoOffSeconds()
  local v = prop('Auto Off After') or '1 hour'
  local n, unit = v:match('(%d+)%s*(%a+)')
  n = tonumber(n) or 1
  if unit and unit:find('^min') then return n * 60 end
  return n * 3600
end

local function controllerIp()
  local ip = nil
  pcall(function() ip = C4:GetControllerNetworkAddress() end)
  return ip
end

local function killTimer(t)
  if t then pcall(function() t:Cancel() end) end
end

function StopServer(reason)
  killTimer(S.server.timer); S.server.timer = nil
  if S.server.port then pcall(function() C4:DestroyServer(S.server.port) end) end
  for h in pairs(S.conns) do pcall(function() C4:ServerCloseClient(h) end) end
  S.conns = {}
  local was = S.server.on
  S.server.on = false
  S.server.port = nil
  S.server.offAt = nil
  setProp('Server Status', 'Off' .. (reason and (' (' .. reason .. ')') or ''))
  setProp('Server Address', '')
  setProp('Turns Off At', '')
  if prop('MCP Server') ~= 'Off' then setProp('MCP Server', 'Off') end
  if was then
    HubLog('info', 'MCP server stopped' .. (reason and (': ' .. reason) or ''))
    pcall(function() C4:FireEvent('MCP Server Stopped') end)
    broadcastCapture()
  end
end

local function armAutoOff(secs)
  killTimer(S.server.timer)
  secs = secs or autoOffSeconds()
  S.server.offAt = now() + secs
  setProp('Turns Off At', tsText(S.server.offAt))
  S.server.timer = C4:SetTimer(secs * 1000, function() StopServer('auto off') end)
end

function StartServer(secs)
  local pw = trim(prop('Password'))
  if #pw < 8 then
    StopServer('set a Password of at least 8 characters first')
    return false
  end
  if S.server.on then armAutoOff(); return true end
  local port = tonumber(prop('Port')) or 8765
  local ok, err = true, nil
  local okCall, r1, r2 = pcall(function() return C4:CreateServer(port, '', false, 'mcp') end)
  if not okCall then ok, err = false, r1
  elseif r1 == false then ok, err = false, r2 end
  if not ok then
    StopServer('could not open port ' .. port .. ': ' .. tostring(err))
    HubLog('error', 'CreateServer failed: ' .. tostring(err))
    return false
  end
  S.server.on = true
  S.server.port = port
  S.server.startedAt = now()
  armAutoOff(secs)
  local ip = controllerIp() or '<controller-ip>'
  setProp('Server Status', 'On')
  setProp('Server Address', 'http://' .. ip .. ':' .. port .. '/mcp')
  HubLog('info', 'MCP server started on port ' .. port)
  pcall(function() C4:FireEvent('MCP Server Started') end)
  broadcastCapture()
  return true
end

---------------------------------------------------------------------------
-- MCP: tools
---------------------------------------------------------------------------
local function schema(props, required)
  return { type = 'object', properties = props or {}, required = required and JSON.array(required) or nil,
    additionalProperties = false }
end

local TOOLS = {
  { name = 'hub_status', title = 'Hub status',
    description = 'Driver Hub status: server timers, controller time, and every driver reporting to the hub with its version, last contact and available actions.',
    inputSchema = schema({}), annotations = { readOnlyHint = true } },
  { name = 'list_drivers', title = 'List reporting drivers',
    description = 'Drivers that report to the hub (via the hub_reporter add-on), with device id, version, last contact and declared actions.',
    inputSchema = schema({}), annotations = { readOnlyHint = true } },
  { name = 'get_logs', title = 'Get driver logs',
    description = 'Recent log lines collected from drivers (newest last). Lines are only collected while the MCP server is on, plus hub events. Use since (a seq number from a previous call) to get only new lines.',
    inputSchema = schema({
      driver = { type = 'string', description = 'Device id or part of the driver name; omit for all drivers' },
      contains = { type = 'string', description = 'Only lines containing this text (case-insensitive)' },
      level = { type = 'string', description = 'Only this level: debug, info, warn, error' },
      since = { type = 'integer', description = 'Only lines with seq greater than this' },
      limit = { type = 'integer', description = 'Max lines (default 100, max 500)' },
    }), annotations = { readOnlyHint = true } },
  { name = 'get_reports', title = 'Get driver reports',
    description = 'Latest reports a driver produced (e.g. a zone report), including results of actions run through the hub. Up to 5 kept per driver.',
    inputSchema = schema({
      driver = { type = 'string', description = 'Device id or part of the driver name; omit for all drivers' },
      limit = { type = 'integer', description = 'Reports per driver (default 1, max 5)' },
    }), annotations = { readOnlyHint = true } },
  { name = 'get_state', title = 'Get driver state',
    description = 'Latest state snapshot a driver published (key values such as temperatures, modes, connection status).',
    inputSchema = schema({ driver = { type = 'string', description = 'Device id or part of the driver name' } }, { 'driver' }),
    annotations = { readOnlyHint = true } },
  { name = 'run_action', title = 'Run a driver action',
    description = 'Run an action a driver declared (see list_drivers). Allowed only as the hub\'s "Actions Allowed" setting permits: read-only actions by default; update installs need "Read-only plus updates" or "All actions". Waits for the result up to wait_seconds; a late result appears in get_reports.',
    inputSchema = schema({
      driver = { type = 'string', description = 'Device id or part of the driver name' },
      action = { type = 'string', description = 'Action id from list_drivers' },
      args = { type = 'object', description = 'Optional arguments for the action' },
      wait_seconds = { type = 'integer', description = 'How long to wait for the result (default 20, max 60)' },
    }, { 'driver', 'action' }), annotations = { readOnlyHint = false, destructiveHint = false } },
  { name = 'list_project_devices', title = 'List project devices',
    description = 'Devices in the Control4 project (id, name, type and driver file) so you can find a device id. Read-only.',
    inputSchema = schema({ contains = { type = 'string', description = 'Only items whose name or driver file contains this text' } }),
    annotations = { readOnlyHint = true } },
  { name = 'get_driver_versions', title = 'Get driver versions',
    description = 'Version and dates from driver.xml of installed drivers (read-only). Filter by name, driver file or room; or give device_id.',
    inputSchema = schema({
      contains = { type = 'string', description = 'Only drivers whose name, driver file or room contains this text' },
      device_id = { type = 'integer', description = 'One device id' },
    }), annotations = { readOnlyHint = true } },
  { name = 'get_device_variables', title = 'Get device variables',
    description = 'Read the Control4 variables of any device or proxy by id (read-only; secret-looking values are masked).',
    inputSchema = schema({ device_id = { type = 'integer', description = 'Device or proxy id' } }, { 'device_id' }),
    annotations = { readOnlyHint = true } },
}

local function findDrivers(sel)
  local out = {}
  local ids = {}
  for id in pairs(S.drivers) do ids[#ids + 1] = id end
  table.sort(ids)
  if sel == nil or sel == '' then
    for _, id in ipairs(ids) do out[#out + 1] = S.drivers[id] end
    return out
  end
  sel = tostring(sel)
  local n = tonumber(sel)
  if n and S.drivers[n] then return { S.drivers[n] } end
  local low = sel:lower()
  for _, id in ipairs(ids) do
    local d = S.drivers[id]
    local hay = (tostring(d.name or '') .. ' ' .. tostring(d.file or '') .. ' ' .. tostring(deviceName(id) or '')):lower()
    if hay:find(low, 1, true) then out[#out + 1] = d end
  end
  return out
end

function ActionAllowed(a)
  local mode = prop('Actions Allowed') or 'Read-only actions'
  if mode == 'All actions' then return true end
  if mode == 'None' then return false end
  if a.readonly == true then return true end
  return mode == 'Read-only plus updates' and a.kind == 'update'
end

local function driverSummary(d)
  local acts = JSON.array({})
  for _, a in ipairs(d.actions or {}) do
    acts[#acts + 1] = { id = a.id, label = a.label, description = a.description, readonly = a.readonly,
      kind = a.kind, allowed = ActionAllowed(a) }
  end
  return {
    device_id = d.id, name = d.name, room_name = deviceName(d.id), file = d.file, version = d.version,
    addon = d.addon, last_seen = d.lastSeen and tsText(d.lastSeen) or 'not since hub restart',
    has_state = d.state ~= nil, reports = #(S.reports[d.id] or {}), actions = acts,
  }
end

local function toolText(obj, isError)
  local text = type(obj) == 'string' and obj or JSON.encode(RedactValue(obj))
  if type(obj) == 'string' then text = Redact(text) end
  return { content = JSON.array({ { type = 'text', text = text } }), isError = isError and true or nil }
end

local function hubStatus()
  local drivers = JSON.array({})
  for _, d in ipairs(findDrivers(nil)) do drivers[#drivers + 1] = driverSummary(d) end
  return {
    hub = DRIVER_NAME, version = DRIVER_VERSION, controller_time = tsText(),
    server = { on = S.server.on, port = S.server.port, started = S.server.startedAt and tsText(S.server.startedAt),
      turns_off_at = S.server.offAt and tsText(S.server.offAt), requests = S.server.requests },
    actions_allowed = prop('Actions Allowed') or 'Read-only actions',
    log_lines = #S.logs, last_log_seq = S.logSeq,
    drivers = drivers,
  }
end

local function getLogs(args)
  local limit = math.min(tonumber(args.limit) or 100, 500)
  local since = tonumber(args.since) or 0
  local contains = args.contains and tostring(args.contains):lower() or nil
  local level = args.level and tostring(args.level):lower() or nil
  local devs = nil
  if args.driver and args.driver ~= '' then
    devs = {}
    for _, d in ipairs(findDrivers(args.driver)) do devs[d.id] = true end
  end
  local picked = {}
  for i = #S.logs, 1, -1 do
    local l = S.logs[i]
    if l.seq <= since then break end
    if (not devs or devs[l.dev]) and (not level or l.level:lower() == level)
       and (not contains or l.text:lower():find(contains, 1, true)) then
      picked[#picked + 1] = l
      if #picked >= limit then break end
    end
  end
  local lines = {}
  for i = #picked, 1, -1 do
    local l = picked[i]
    local d = S.drivers[l.dev]
    lines[#lines + 1] = string.format('#%d %s [%s] %s: %s', l.seq, tsText(l.ts), l.level,
      d and d.name or ('device ' .. l.dev), l.text)
  end
  local headerLine = string.format('%d line(s); last seq %d; capture %s', #lines, S.logSeq, S.server.on and 'on' or 'off')
  return headerLine .. '\n' .. table.concat(lines, '\n')
end

local function getReports(args)
  local limit = math.max(1, math.min(tonumber(args.limit) or 1, MAX_REPORTS_EACH))
  local out = {}
  for _, d in ipairs(findDrivers(args.driver)) do
    for i, r in ipairs(S.reports[d.id] or {}) do
      if i > limit then break end
      out[#out + 1] = string.format('=== %s - %s (%s, #%d) ===\n%s', tostring(d.name), r.title, tsText(r.ts), r.seq, r.text)
    end
  end
  if #out == 0 then return 'No reports yet' .. (args.driver and (' for "' .. tostring(args.driver) .. '"') or '') .. '. Run a report action with run_action, or press the report action in Composer.' end
  return table.concat(out, '\n\n')
end

local TYPE_NAMES = { ['1'] = 'root', ['2'] = 'site', ['3'] = 'building', ['4'] = 'floor', ['6'] = 'device',
  ['7'] = 'proxy', ['8'] = 'room' }

-- Walks the project XML in order, keeping a stack of open <item>s so nested proxies
-- and rooms are kept (a plain gmatch skips items nested inside another item).
function ParseProjectItems(xml)
  local items, stack = {}, {}
  local pos = 1
  while true do
    local s, e, tag = xml:find('<(/?item)>', pos)
    if not s then break end
    if tag == 'item' then
      local id, name, typ = xml:match('^%s*<id>(%d+)</id>%s*<name>(.-)</name>%s*<type>(%d+)</type>', e + 1)
      local it = { id = id, name = name, type = typ, parent = stack[#stack] }
      if id then
        local nextItem = xml:find('<item>', e + 1, true) or #xml
        local seg = xml:sub(e + 1, nextItem)
        it.c4i = seg:match('<c4i>(.-)</c4i>') or seg:match('<config_data_file>(.-)</config_data_file>') or ''
        items[#items + 1] = it
      end
      stack[#stack + 1] = it
    else
      stack[#stack] = nil
    end
    pos = e + 1
  end
  return items
end

local function projectDevices(args)
  local xml = ''
  pcall(function() xml = C4:GetProjectItems() or '' end)
  if xml == '' then pcall(function() xml = C4:GetProjectItems('DEVICES', 'PROXIES', 'NO_ROOT_TAGS', 'LIMIT_DEVICE_DATA') or '' end) end
  if xml == '' then return 'Project items are not available on this controller.' end
  local want = args.contains and tostring(args.contains):lower() or nil
  local rows = {}
  for _, it in ipairs(ParseProjectItems(xml)) do
    if it.type == '6' or it.type == '7' then
      local room, parentDev = '', nil
      local p = it.parent
      while p do
        if p.type == '8' and room == '' then room = p.name or '' end
        if (p.type == '6' or p.type == '7') and not parentDev then parentDev = p end
        p = p.parent
      end
      local parentText = parentDev and (tostring(parentDev.name) .. ' (' .. tostring(parentDev.id) .. ')') or ''
      local hay = (tostring(it.name) .. ' ' .. it.c4i .. ' ' .. room .. ' ' .. parentText):lower()
      if not want or hay:find(want, 1, true) then
        rows[#rows + 1] = table.concat({ it.id, it.name or '', TYPE_NAMES[it.type] or it.type, it.c4i, room, parentText }, '\t')
      end
    end
    if #rows >= 500 then break end
  end
  if #rows == 0 then return 'No matching devices' .. (want and (' for "' .. want .. '"') or '') .. '.' end
  return 'id\tname\tkind\tdriver\troom\tparent\n' .. table.concat(rows, '\n')
end

local function driverVersions(args)
  local function info(id, tag)
    local v = nil
    pcall(function() v = C4:GetDriverConfigInfoById(tonumber(id), tag) end)
    if type(v) ~= 'string' and type(v) ~= 'number' then return '' end
    return tostring(v)
  end
  if not C4.GetDriverConfigInfoById then return nil, 'This controller OS is older than 4.2 and cannot read other drivers\' versions.' end
  local rows = {}
  local function add(id, name, file, room)
    rows[#rows + 1] = table.concat({ tostring(id), name or '', file or '', room or '', info(id, 'version'),
      info(id, 'modified'), info(id, 'created'), info(id, 'manufacturer'), info(id, 'creator') }, '\t')
  end
  if args.device_id then
    add(args.device_id, deviceName(args.device_id), '', '')
  else
    local xml = ''
    pcall(function() xml = C4:GetProjectItems() or '' end)
    local want = args.contains and tostring(args.contains):lower() or nil
    for _, it in ipairs(ParseProjectItems(xml)) do
      if it.type == '6' then
        local room, p = '', it.parent
        while p do if p.type == '8' then room = p.name or ''; break end; p = p.parent end
        local hay = (tostring(it.name) .. ' ' .. it.c4i .. ' ' .. room):lower()
        if not want or hay:find(want, 1, true) then add(it.id, it.name, it.c4i, room) end
      end
      if #rows >= 200 then break end
    end
  end
  if #rows == 0 then return 'No matching drivers.' end
  return 'id\tname\tdriver\troom\tversion\tmodified\tcreated\tmanufacturer\tcreator\n' .. table.concat(rows, '\n')
end

local function deviceVariables(args)
  local id = tonumber(args.device_id)
  if not id then return nil, 'device_id is required' end
  local vars = nil
  pcall(function() vars = C4:GetDeviceVariables(id) end)
  if type(vars) ~= 'table' then return nil, 'No variables for device ' .. id end
  local rows = {}
  local keys = {}
  for k in pairs(vars) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return (tonumber(a) or 0) < (tonumber(b) or 0) end)
  for _, k in ipairs(keys) do
    local v = vars[k]
    local name = type(v) == 'table' and (v.name or v.NAME) or tostring(k)
    local value = type(v) == 'table' and (v.value or v.VALUE) or v
    if isSecretKey(name) then value = '***' end
    rows[#rows + 1] = tostring(k) .. '\t' .. tostring(name) .. '\t' .. tostring(value)
  end
  return 'Device ' .. id .. ' (' .. tostring(deviceName(id) or '?') .. ')\nid\tname\tvalue\n' .. table.concat(rows, '\n')
end

-- run_action is answered later, when the driver replies (or on timeout)
function finishPending(reqId, ok, text)
  local p = S.pending[reqId]
  if not p then return end
  S.pending[reqId] = nil
  killTimer(p.timer)
  if not p.handle or not S.conns[p.handle] then return end
  local result = toolText(text or '', not ok)
  result.resultType = 'complete'
  httpSend(p.handle, 200, JSON.encode({ jsonrpc = '2.0', id = p.rpcId, result = result }))
end

local function runAction(args, handle, rpcId)
  local list = findDrivers(args.driver)
  if #list == 0 then return toolText('No reporting driver matches "' .. tostring(args.driver) .. '". Use list_drivers.', true) end
  if #list > 1 then
    local names = {}
    for _, d in ipairs(list) do names[#names + 1] = tostring(d.name) .. ' (' .. d.id .. ')' end
    return toolText('More than one driver matches: ' .. table.concat(names, ', ') .. '. Use the device id.', true)
  end
  local d = list[1]
  local action = nil
  for _, a in ipairs(d.actions or {}) do if a.id == tostring(args.action) then action = a end end
  if not action then return toolText('Driver ' .. tostring(d.name) .. ' has no action "' .. tostring(args.action) .. '".', true) end
  local mode = prop('Actions Allowed') or 'Read-only actions'
  if not ActionAllowed(action) then
    HubLog('warn', 'Refused action ' .. action.id .. ' on ' .. tostring(d.name) .. ' (Actions Allowed = ' .. mode .. ')')
    return toolText('Not allowed: the hub\'s "Actions Allowed" setting is "' .. mode .. '" and this action ' ..
      (action.readonly and 'is read-only.' or (action.kind == 'update' and 'installs an update (allowed under "Read-only plus updates").' or 'changes something.')) ..
      ' Ask the system owner to change it in Composer if needed.', true)
  end
  HubLog('info', 'Running action ' .. action.id .. ' on ' .. tostring(d.name))
  if d.isHub then
    if action.id == 'hub_status' then return toolText(hubStatus()) end
  end
  if not handle then return toolText('Actions cannot run inside a batch request.', true) end
  if d.isHub and action.run then
    -- the hub's own actions (updates) run here and answer through the same pending request
    S.reqSeq = S.reqSeq + 1
    local reqId = tostring(S.reqSeq)
    local wait = math.max(1, math.min(tonumber(args.wait_seconds) or 50, 60))
    S.pending[reqId] = { handle = handle, rpcId = rpcId, dev = d.id, action = action.id }
    S.pending[reqId].timer = C4:SetTimer(wait * 1000, function()
      finishPending(reqId, true, 'Action "' .. action.id .. '" is still running after ' .. wait .. ' s; check get_logs shortly.')
    end)
    local ok, err = pcall(action.run, type(args.args) == 'table' and args.args or {}, {
      reply = function(text, good)
        addReport(d.id, 'Action: ' .. action.id, tostring(text), 'action')
        finishPending(reqId, good ~= false, text)
      end })
    if not ok then finishPending(reqId, false, 'Action failed: ' .. tostring(err)) end
    return nil, true
  end
  S.reqSeq = S.reqSeq + 1
  local reqId = tostring(S.reqSeq)
  local wait = math.max(1, math.min(tonumber(args.wait_seconds) or 20, 60))
  S.pending[reqId] = { handle = handle, rpcId = rpcId, dev = d.id, action = action.id }
  S.pending[reqId].timer = C4:SetTimer(wait * 1000, function()
    finishPending(reqId, true, 'Action "' .. action.id .. '" was sent to ' .. tostring(d.name) ..
      ' but no result arrived within ' .. wait .. ' s. It may still be running; check get_reports or get_logs shortly.')
  end)
  local argJson = JSON.encode(type(args.args) == 'table' and args.args or {})
  local okSend = pcall(function()
    C4:SendToDevice(d.id, 'HUB_RUN_ACTION', { HUB = tostring(myId()), REQ = reqId, ACTION = action.id, ARGS = argJson })
  end)
  if not okSend then
    finishPending(reqId, false, 'Could not send the action to device ' .. d.id)
  end
  return nil, true -- deferred
end

local function callTool(name, args, handle, rpcId)
  args = type(args) == 'table' and args or {}
  if name == 'hub_status' then return toolText(hubStatus()) end
  if name == 'list_drivers' then
    local out = JSON.array({})
    for _, d in ipairs(findDrivers(nil)) do out[#out + 1] = driverSummary(d) end
    return toolText(out)
  end
  if name == 'get_logs' then return toolText(getLogs(args)) end
  if name == 'get_reports' then return toolText(getReports(args)) end
  if name == 'get_state' then
    local list = findDrivers(args.driver)
    if #list == 0 then return toolText('No reporting driver matches "' .. tostring(args.driver) .. '".', true) end
    local out = {}
    for _, d in ipairs(list) do
      out[tostring(d.name) .. ' (' .. d.id .. ')'] = { updated = d.stateTs and tsText(d.stateTs) or 'never', state = d.state or {} }
    end
    return toolText(out)
  end
  if name == 'run_action' then return runAction(args, handle, rpcId) end
  if name == 'list_project_devices' then return toolText(projectDevices(args)) end
  if name == 'get_driver_versions' then
    local text, err = driverVersions(args)
    return toolText(text or err, text == nil)
  end
  if name == 'get_device_variables' then
    local text, err = deviceVariables(args)
    return toolText(text or err, text == nil)
  end
  return nil
end

---------------------------------------------------------------------------
-- MCP: JSON-RPC dispatch (legacy initialize handshake and 2026-07-28 stateless)
---------------------------------------------------------------------------
local function contains(list, v) for _, x in ipairs(list) do if x == v then return true end end return false end

local INSTRUCTIONS = 'Control4 Driver Hub on this home\'s controller. Read driver logs, reports and state; ' ..
  'run only actions that list_drivers marks allowed. Secrets are masked. The server turns itself off on a timer.'

local function serverInfo() return { name = SERVER_NAME, title = 'Control4 Driver Hub', version = DRIVER_VERSION } end

local function withMeta(result, version)
  result.resultType = 'complete'
  if version == '2026-07-28' then
    result._meta = result._meta or {}
    result._meta['io.modelcontextprotocol/serverInfo'] = serverInfo()
  end
  return result
end

function handleRpc(msg, handle, headers)
  if type(msg) ~= 'table' or msg.jsonrpc ~= '2.0' or type(msg.method) ~= 'string' then
    if msg and msg.id ~= nil and msg.method == nil then return nil end -- a response from client; ignore
    return { jsonrpc = '2.0', id = msg and msg.id or JSON.null, error = { code = -32600, message = 'Invalid Request' } }
  end
  local id = msg.id
  local method = msg.method
  local params = type(msg.params) == 'table' and msg.params or {}
  local meta = type(params._meta) == 'table' and params._meta or {}
  local version = meta['io.modelcontextprotocol/protocolVersion'] or headers and headers['mcp-protocol-version']
  if id == nil then
    dbg('notification ' .. method)
    return nil -- notifications (initialized, cancelled, ...) need no reply
  end
  local function ok(result) return { jsonrpc = '2.0', id = id, result = withMeta(result, version) } end
  local function fail(code, m, data) return { jsonrpc = '2.0', id = id, error = { code = code, message = m, data = data } } end

  if meta['io.modelcontextprotocol/protocolVersion'] and not contains(PROTOCOL_VERSIONS, version) then
    return fail(-32022, 'Unsupported protocol version', { supported = JSON.array(PROTOCOL_VERSIONS), requested = version })
  end

  if method == 'initialize' then
    local want = params.protocolVersion
    local use = contains(LEGACY_VERSIONS, want) and want or LEGACY_VERSIONS[1]
    local r = { protocolVersion = use, capabilities = { tools = { listChanged = false } }, serverInfo = serverInfo(), instructions = INSTRUCTIONS }
    HubLog('info', 'MCP client connected: ' .. tostring(params.clientInfo and params.clientInfo.name or '?') .. ' (protocol ' .. use .. ')')
    return { jsonrpc = '2.0', id = id, result = r }
  elseif method == 'server/discover' then
    return ok({ supportedVersions = JSON.array(PROTOCOL_VERSIONS), capabilities = { tools = {} },
      instructions = INSTRUCTIONS, ttlMs = 60000, cacheScope = 'private' })
  elseif method == 'ping' then
    return ok({})
  elseif method == 'tools/list' then
    local tools = JSON.array({})
    for _, t in ipairs(TOOLS) do tools[#tools + 1] = t end
    return ok({ tools = tools, ttlMs = 300000, cacheScope = 'private' })
  elseif method == 'tools/call' then
    local name = params.name
    local res, deferred = callTool(name, params.arguments, handle, id)
    if deferred then return nil, true end
    if not res then return fail(-32602, 'Unknown tool: ' .. tostring(name)) end
    return ok(res)
  elseif method == 'resources/list' then
    return ok({ resources = JSON.array({}), ttlMs = 300000, cacheScope = 'private' })
  elseif method == 'prompts/list' then
    return ok({ prompts = JSON.array({}), ttlMs = 300000, cacheScope = 'private' })
  elseif method == 'logging/setLevel' then
    return ok({})
  end
  return fail(-32601, 'Method not found: ' .. method)
end

---------------------------------------------------------------------------
-- Composer: properties, actions, commands
---------------------------------------------------------------------------
local function setDebug(on)
  killTimer(S.debugTimer); S.debugTimer = nil
  S.debug = on
  if on then
    S.debugTimer = C4:SetTimer(10 * 60 * 1000, function()
      S.debug = false
      setProp('Debug Mode', 'Off')
      print('[Driver Hub] Debug Mode turned off after 10 minutes')
    end)
  end
end

function OnPropertyChanged(name)
  local v = prop(name)
  if name == 'MCP Server' then
    ShowHide()
    if v == 'On' then StartServer() else StopServer() end
  elseif name == 'Port' then
    if S.server.on then StopServer('port changed'); setProp('MCP Server', 'On'); StartServer() end
  elseif name == 'Auto Off After' then
    if S.server.on then armAutoOff() end
  elseif name == 'Password' then
    if S.server.on and #trim(v) < 8 then StopServer('password too short') end
  elseif name == 'Debug Mode' then
    setDebug(v == 'On')
  end
end

function PrintStatus()
  local st = hubStatus()
  print('Driver Hub ' .. DRIVER_VERSION .. ' - server ' .. (S.server.on and ('ON port ' .. S.server.port .. ', off at ' .. tsText(S.server.offAt)) or 'OFF'))
  print('Actions Allowed: ' .. st.actions_allowed .. '; log lines ' .. st.log_lines .. '; requests ' .. S.server.requests)
  for _, d in ipairs(st.drivers) do
    print(string.format('  %s v%s (%s) last seen %s, %d action(s), %d report(s)', tostring(d.name), tostring(d.version),
      tostring(d.device_id), tostring(d.last_seen), #d.actions, d.reports))
  end
end

local function lookForDrivers()
  -- ask every driver we know about, plus any that registered before a restart
  SendHello()
  HubLog('info', 'Asked known drivers to check in')
end

function ExecuteCommand(cmd, params)
  params = params or {}
  if cmd == 'LUA_ACTION' then
    local a = params.ACTION
    if a == 'StartServer' then setProp('MCP Server', 'On'); StartServer()
    elseif a == 'StopServer' then StopServer('stopped from Composer')
    elseif a == 'ExtendTimer' then if S.server.on then armAutoOff() end
    elseif a == 'Hello' then lookForDrivers()
    elseif a == 'PrintStatus' then PrintStatus()
    elseif a == 'ClearLogs' then S.logs = {}; S.reports = {}; HubLog('info', 'Logs and reports cleared')
    elseif a == 'ForgetDrivers' then S.drivers = {}; registerSelf(); persistRegistry(); updateDriversProp()
    end
    return
  end
  if cmd:sub(1, 4) == 'HUB_' then
    local ok, e = pcall(handleDriverMessage, cmd, params)
    if not ok then HubLog('error', 'Driver message ' .. cmd .. ' failed: ' .. tostring(e)) end
    return
  end
  -- programming commands
  if cmd == 'Start MCP Server' then setProp('MCP Server', 'On'); StartServer()
  elseif cmd == 'Stop MCP Server' then StopServer('stopped by programming') end
end

function OnDriverInit()
  S.debug = false
end

local function persistSet(k, v)
  if C4.PersistSetValue then pcall(function() C4:PersistSetValue(k, v) end)
  else pcall(function() PersistData = PersistData or {}; PersistData[k] = v end) end
end
local function persistGet(k)
  local v = nil
  if C4.PersistGetValue then pcall(function() v = C4:PersistGetValue(k) end) end
  if v == nil then pcall(function() v = PersistData and PersistData[k] end) end
  return v
end

-- Remember the server's off time when the hub updates itself, so the new version can
-- switch the server back on for the time that was left (only after its own update).
local function noteResume()
  if S.server.on and S.server.offAt then
    persistSet('HubResume', tostring(S.server.offAt) .. '|' .. DRIVER_VERSION)
    HubLog('info', 'Server will come back on after this update until ' .. tsText(S.server.offAt))
  end
end

local function resumeAfterOwnUpdate()
  local r = persistGet('HubResume')
  persistSet('HubResume', '')
  if type(r) ~= 'string' or r == '' then return end
  local offAt, from = r:match('^(%d+)|(.*)$')
  offAt = tonumber(offAt)
  if not offAt or from == DRIVER_VERSION then return end
  local left = offAt - now()
  if left < 60 then return end
  HubLog('info', 'Updated from ' .. from .. '; turning the MCP server back on for the ' .. math.floor(left / 60) .. ' minutes left')
  setProp('MCP Server', 'On')
  StartServer(left)
end

function OnDriverLateInit()
  HUB_ACTIONS = TheoryUpdater.AddHubActions(HUB_ACTIONS)
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, file = HUB_C4Z, noHubActions = true,
    log = function(m) HubLog('info', m) end,
    beforeInstall = function(entry) if entry and TheoryUpdater.cfg.file == HUB_C4Z then noteResume() end end,
    onInstallFailed = function() persistSet('HubResume', '') end })
  loadRegistry()
  registerSelf()
  updateDriversProp()
  -- the server never comes back on by itself after a restart or driver update
  setProp('MCP Server', 'Off')
  setProp('Server Status', 'Off')
  setProp('Server Address', '')
  setProp('Turns Off At', '')
  if prop('Debug Mode') == 'On' then setDebug(true) end
  HubLog('info', 'Driver Hub ' .. DRIVER_VERSION .. ' started')
  C4:SetTimer(5000, function() lookForDrivers() end)
  C4:SetTimer(3000, function() resumeAfterOwnUpdate() end)
end

function OnDriverDestroyed()
  StopServer('driver removed')
end

-- exposed for the test harness / tooling
function MCP_HandleRpc(msg, handle, headers) return handleRpc(msg, handle, headers) end
