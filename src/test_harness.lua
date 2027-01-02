-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
-- Test harness for Driver Hub + hub_reporter add-on (Lua 5.1)
-- run: lua5.1 test_harness.lua  (from src/)
local BASE = arg and arg[0]:match('^(.*)/') or '.'
local clock = 1767100000
local timers = {}
local tid = 0
local function advance(sec)
  local target = clock + sec
  while true do
    local nextT = nil
    for _, t in pairs(timers) do if not t.dead and (not nextT or t.due < nextT.due) then nextT = t end end
    if not nextT or nextT.due > target then break end
    clock = nextT.due
    if nextT.rep then nextT.due = clock + nextT.ms / 1000 else nextT.dead = true end
    nextT.fn(nextT)
  end
  clock = target
end

local envs = {}         -- [deviceId] = env
local sent = {}         -- [handle] = { data... }
local closed = {}
local serverCreated = nil
local failures = 0

local function makeC4(id, file, env)
  local C4 = {}
  function C4:GetDeviceID() return id end
  function C4:GetDriverFileName() return file end
  function C4:GetDeviceDisplayName(d) return envs[d] and envs[d].__name or ('Dev' .. tostring(d)) end
  function C4:UpdateProperty(n, v) env.Properties[n] = v end
  env.__hidden = {}
  function C4:SetPropertyAttribs(n, a) env.__hidden[n] = (a == 1) or nil end
  function C4:FireEvent(e) env.__events[#env.__events + 1] = e end
  function C4:SetTimer(ms, fn, rep)
    tid = tid + 1
    local t = { ms = ms, due = clock + ms / 1000, fn = fn, rep = rep, id = tid }
    function t:Cancel() self.dead = true end
    timers[tid] = t
    return t
  end
  function C4:SendToDevice(dev, cmd, params)
    local target = envs[dev]
    if target and target.ExecuteCommand then
      local copy = {}
      for k, v in pairs(params or {}) do
        assert(type(v) == 'string', 'param ' .. k .. ' must be string, got ' .. type(v))
        copy[k] = v
      end
      target.ExecuteCommand(cmd, copy)
    end
  end
  function C4:GetDevicesByC4iName(name)
    local out = {}
    for d, e in pairs(envs) do if e.__file == name then out[d] = true end end
    return out
  end
  function C4:GetProxyDevicesByName() return {} end
  function C4:CreateServer(port, delim, udp, ident)
    if port == 9999 then return false, 'port in use' end
    serverCreated = port; return true
  end
  function C4:DestroyServer(port) serverCreated = nil end
  function C4:ServerSend(h, data) sent[h] = sent[h] or {}; table.insert(sent[h], data) end
  function C4:ServerCloseClient(h) closed[h] = true end
  function C4:GetControllerNetworkAddress() return '192.168.1.50' end
  function C4:GetProjectItems()
    return '<systemitems><item><id>1</id><name>Home</name><type>2</type><subitems><item><id>9</id><name>Den</name><type>8</type><subitems><item><id>201</id><name>Example Thermostat</name><type>6</type><created_datetime>x</created_datetime><itemdata><config_data_file>example_thermostat.c4z</config_data_file></itemdata><c4i>example_thermostat.c4z</c4i><subitems><item><id>202</id><name>Den Thermostat</name><type>7</type><itemdata><config_data_file>thermostatV2.c4i</config_data_file></itemdata><c4i>thermostatV2.c4i</c4i></item></subitems></item><item><id>300</id><name>Lamp</name><type>7</type><c4i>light_v2.c4i</c4i></item></subitems></item></subitems></item></systemitems>'
  end
  function C4:GetDriverConfigInfoById(d, tag)
    if tostring(d) == '201' then return ({ version = '2024051501', modified = '05/15/2024', manufacturer = 'Example Co' })[tag] end
    return nil
  end
  function C4:GetDeviceVariables(d)
    return { ['1000'] = { name = 'TEMPERATURE', value = '21.5' }, ['1001'] = { name = 'ACCESS_TOKEN', value = 'abc123secret' } }
  end
  return C4
end

local function load(id, file, name, path)
  local env = setmetatable({}, { __index = _G })
  env.__file = file; env.__name = name; env.__events = {}
  env.Properties = {}
  env.PersistData = {}
  env.C4 = makeC4(id, file, env)
  env.os = setmetatable({ time = function() return clock end }, { __index = os })
  env.print = function(...) end
  env.require = function(m)
    local f = assert(loadfile(BASE .. '/addon/' .. m .. '.lua'))
    setfenv(f, env); f()
  end
  env.__G = env
  local f = assert(loadfile(path))
  setfenv(f, env)
  f()
  envs[id] = env
  return env
end

local function check(cond, msg)
  if cond then print('  ok   ' .. msg) else failures = failures + 1; print('  FAIL ' .. msg) end
end

-- hub with default props
local hub = load(100, 'driver_hub.c4z', 'Driver Hub', BASE .. '/hub/driver.lua')
local P = hub.Properties
P['MCP Server'] = 'Off'; P['Auto Off After'] = '30 minutes'; P['Password'] = ''; P['Port'] = '8765'
P['Allowed Client IPs'] = ''; P['Actions Allowed'] = 'Read-only actions'; P['Debug Mode'] = 'Off'
hub.OnDriverInit(); hub.OnDriverLateInit()

-- a reporting driver using the add-on
local drvSrc = [[
require('hub_reporter')
DRIVER_VERSION = '1.2.3'
GOT = {}
function ExecuteCommand(cmd, p) GOT[#GOT+1] = cmd end
function OnDriverLateInit()
  HubReporter.Setup({ name = 'Test Bridge', version = DRIVER_VERSION, capturePrint = true,
    actions = {
      { id = 'zone_report', label = 'Zone Report', readonly = true, run = function(args) return 'Zone 1: 21C token=SECRET123 ' .. string.rep('x', 13000) end },
      { id = 'reboot', label = 'Reboot', readonly = false, run = function() REBOOTED = true; return 'rebooted' end },
      { id = 'slow', label = 'Slow', readonly = true, run = function(args, ctx) SLOWCTX = ctx; return nil end },
    },
    state = function() return { online = true, zones = 2, password = 'hunter2' } end })
end
]]
local tmp = os.tmpname()
local fh = io.open(tmp, 'w'); fh:write(drvSrc); fh:close()
local drv = load(200, 'test_bridge.c4z', 'Test Bridge', tmp)
drv.OnDriverLateInit()

print('Registration')
check(hub.S.drivers[200] and hub.S.drivers[200].name == 'Test Bridge', 'driver registered with hub')
check(#hub.S.drivers[200].actions == 3, 'actions registered')
check(P['Connected Drivers']:find('Test Bridge v1.2.3'), 'Connected Drivers property')

print('Server refuses to start without password')
P['MCP Server'] = 'On'; hub.OnPropertyChanged('MCP Server')
check(not hub.S.server.on and P['Server Status']:find('Password'), 'not started: ' .. tostring(P['Server Status']))
check(P['MCP Server'] == 'Off', 'property reset to Off')
check(not hub.__hidden['Port'] and not hub.__hidden['Actions Allowed'] and not hub.__hidden['Server Address'] and not hub.__hidden['Password'],
  'server settings stay visible while off')
check(hub.__hidden['Stable Days'], 'Stable Days hidden while Automatic Updates is Off')

print('Start with password')
P['Password'] = 'correct-horse'
P['MCP Server'] = 'On'; hub.OnPropertyChanged('MCP Server')
check(hub.S.server.on and serverCreated == 8765, 'server on port 8765')
check(not hub.__hidden['Port'] and not hub.__hidden['Auto Off After'] and not hub.__hidden['Turns Off At'], 'server settings shown while on')
check(P['Server Address'] == 'http://192.168.1.50:8765/mcp', 'address ' .. tostring(P['Server Address']))
check(drv.HubReporter.capture == true, 'driver told to capture logs')

local H = 0
local function request(ip, method, path, headers, body, split)
  H = H + 1
  local h = H
  hub.OnServerConnectionStatusChanged(h, 8765, 'ONLINE', ip)
  body = body or ''
  local lines = { method .. ' ' .. path .. ' HTTP/1.1', 'Host: 192.168.1.50:8765' }
  for k, v in pairs(headers or {}) do lines[#lines + 1] = k .. ': ' .. v end
  lines[#lines + 1] = 'Content-Length: ' .. #body
  local raw = table.concat(lines, '\r\n') .. '\r\n\r\n' .. body
  if split then
    hub.OnServerDataIn(h, raw:sub(1, 20), ip, 5555)
    hub.OnServerDataIn(h, raw:sub(21), ip, 5555)
  else
    hub.OnServerDataIn(h, raw, ip, 5555)
  end
  return h
end
local function response(h)
  local d = sent[h] and sent[h][#sent[h]]
  if not d then return nil end
  local code = tonumber(d:match('^HTTP/1%.1 (%d+)'))
  local body = d:match('\r\n\r\n(.*)$')
  return code, body, d
end
local AUTH = { Authorization = 'Bearer correct-horse', ['Content-Type'] = 'application/json' }
local function rpc(method, params, id, split)
  local body = hub.JSON.encode({ jsonrpc = '2.0', id = id or 1, method = method, params = params or {} })
  local h = request('192.168.1.20', 'POST', '/mcp', AUTH, body, split)
  local code, b = response(h)
  return code, b and hub.JSON.decode(b), h, b
end

print('HTTP guards')
local h = request('8.8.8.8', 'POST', '/mcp', AUTH, '{}')
check(closed[h] and not sent[h], 'public IP refused')
h = request('192.168.1.20', 'POST', '/mcp', { Authorization = 'Bearer nope' }, '{}')
check(response(h) == 401, 'wrong password 401')
h = request('192.168.1.20', 'POST', '/mcp', { Authorization = 'Bearer correct-horse', Origin = 'https://evil.com' }, '{}')
check(response(h) == 403, 'public Origin 403')
h = request('192.168.1.20', 'GET', '/mcp', AUTH, '')
check(response(h) == 405, 'GET /mcp 405')
for i = 1, 5 do request('192.168.1.66', 'POST', '/mcp', { Authorization = 'Bearer bad' }, '{}') end
h = request('192.168.1.66', 'POST', '/mcp', AUTH, '{}')
check(response(h) == 429, 'blocked after 5 failures')
check(hub.__events[#hub.__events] == 'MCP Client Blocked', 'blocked event fired')

print('MCP handshake (legacy)')
local code, r = rpc('initialize', { protocolVersion = '2025-06-18', capabilities = {}, clientInfo = { name = 'test' } }, 1, true)
check(code == 200 and r.result.protocolVersion == '2025-06-18', 'initialize negotiates 2025-06-18 (split packets)')
check(r.result.capabilities.tools ~= nil and r.result.serverInfo.name == 'control4-driver-hub', 'capabilities + serverInfo')
local nb = hub.JSON.encode({ jsonrpc = '2.0', method = 'notifications/initialized' })
h = request('192.168.1.20', 'POST', '/mcp', AUTH, nb)
check(response(h) == 202, 'notification 202')
code, r = rpc('initialize', { protocolVersion = '1999-01-01' })
check(r.result.protocolVersion == '2025-11-25', 'unknown version -> latest legacy')

print('MCP 2026-07-28 stateless')
local META = { _meta = { ['io.modelcontextprotocol/protocolVersion'] = '2026-07-28' } }
code, r = rpc('server/discover', META)
check(code == 200 and r.result.supportedVersions[1] == '2026-07-28' and r.result.resultType == 'complete', 'server/discover')
check(r.result._meta['io.modelcontextprotocol/serverInfo'].name == 'control4-driver-hub', 'serverInfo in _meta')
code, r = rpc('tools/list', { _meta = { ['io.modelcontextprotocol/protocolVersion'] = '1900-01-01' } })
check(r.error and r.error.code == -32022, 'unsupported version error')

print('tools/list')
code, r, _, raw = rpc('tools/list', {})
check(#r.result.tools == 9, '9 tools (list)')
check(raw:find('"properties":{}', 1, true) ~= nil, 'empty properties encode as {}')

-- logs from driver (capture on)
drv.print('hello from driver password=letmein')
drv.HubReporter.Log('warn', 'zone 2 offline')
advance(2)
print('get_logs')
code, r = rpc('tools/call', { name = 'get_logs', arguments = { driver = 'bridge' } })
local text = r.result.content[1].text
check(text:find('zone 2 offline') and text:find('hello from driver'), 'driver log lines present')
check(not text:find('letmein') and text:find('password=%*%*%*'), 'password masked in logs')
code, r = rpc('tools/call', { name = 'get_logs', arguments = { contains = 'zone', limit = 5 } })
check(r.result.content[1].text:find('1 line'), 'contains filter')

print('run_action read-only (chunked result)')
code, r, h = rpc('tools/call', { name = 'run_action', arguments = { driver = '200', action = 'zone_report' } })
check(code == 200 and r.result.content[1].text:find('Zone 1: 21C'), 'result returned')
check(not r.result.content[1].text:find('SECRET123'), 'token masked')
check(#r.result.content[1].text > 13000, 'chunks reassembled (' .. #r.result.content[1].text .. ' chars)')

print('run_action not allowed')
code, r = rpc('tools/call', { name = 'run_action', arguments = { driver = 'Test', action = 'reboot' } })
check(r.result.isError and not drv.REBOOTED, 'changing action refused under Read-only')
P['Actions Allowed'] = 'All actions'
code, r = rpc('tools/call', { name = 'run_action', arguments = { driver = 'Test', action = 'reboot' } })
check(drv.REBOOTED and r.result.content[1].text == 'rebooted', 'allowed under All actions')
P['Actions Allowed'] = 'Read-only actions'

print('run_action deferred + timeout')
local body = hub.JSON.encode({ jsonrpc = '2.0', id = 77, method = 'tools/call', params = { name = 'run_action', arguments = { driver = 'Test', action = 'slow', wait_seconds = 5 } } })
h = request('192.168.1.20', 'POST', '/mcp', AUTH, body)
check(sent[h] == nil, 'no reply yet')
drv.HubReporter.ActionResult(drv.SLOWCTX, 'slow done', true)
code, b = response(h)
check(code == 200 and b:find('slow done') and b:find('"id":77'), 'late result answered')
h = request('192.168.1.20', 'POST', '/mcp', AUTH, body)
advance(6)
code, b = response(h)
check(code == 200 and b:find('no result arrived'), 'timeout answered')

print('get_reports / get_state / devices / variables')
code, r = rpc('tools/call', { name = 'get_reports', arguments = { driver = 'Test', limit = 5 } })
check(r.result.content[1].text:find('Action: zone_report'), 'action result stored as report')
drv.HubReporter.PushState()
code, r = rpc('tools/call', { name = 'get_state', arguments = { driver = 'Test' } })
local st = r.result.content[1].text
check(st:find('"zones":2') and not st:find('hunter2'), 'state with password masked')
code, r = rpc('tools/call', { name = 'list_project_devices', arguments = {} })
local pd = r.result.content[1].text
check(pd:find('example_thermostat.c4z') and pd:find('Den Thermostat') and pd:find('Lamp'), 'project devices incl. nested proxy and sibling')
check(pd:find('202\tDen Thermostat\tproxy\tthermostatV2.c4i\tDen\tExample Thermostat %(201%)'), 'proxy row has room and parent')
code, r = rpc('tools/call', { name = 'list_project_devices', arguments = { contains = 'example' } })
check(r.result.content[1].text:find('Den Thermostat'), 'filter matches proxy by parent driver name')
code, r = rpc('tools/call', { name = 'get_device_variables', arguments = { device_id = 201 } })
check(r.result.content[1].text:find('21.5') and not r.result.content[1].text:find('abc123secret'), 'variables with token masked')
code, r = rpc('tools/call', { name = 'hub_status', arguments = {} })
check(r.result.content[1].text:find('Test Bridge') and not r.result.content[1].text:find('correct%-horse'), 'hub_status, no hub password')
code, r = rpc('tools/call', { name = 'nope', arguments = {} })
check(r.error and r.error.code == -32602, 'unknown tool error')
code, r = rpc('bogus/method', {})
check(r.error and r.error.code == -32601, 'unknown method')

code, r = rpc('tools/call', { name = 'get_driver_versions', arguments = { contains = 'example' } })
check(r.result.content[1].text:find('201\tExample Thermostat\texample_thermostat.c4z\tDen\t2024051501'), 'driver versions read')
code, r = rpc('tools/list', {})
check(#r.result.tools == 9, '9 tools')

print('pipelined requests on one connection')
H = H + 1; h = H
hub.OnServerConnectionStatusChanged(h, 8765, 'ONLINE', '192.168.1.20')
local function rawReq(b) return 'POST /mcp HTTP/1.1\r\nAuthorization: Bearer correct-horse\r\nContent-Length: ' .. #b .. '\r\n\r\n' .. b end
local b1 = hub.JSON.encode({ jsonrpc = '2.0', id = 1, method = 'ping' })
hub.OnServerDataIn(h, rawReq(b1) .. rawReq(b1), '192.168.1.20', 1)
check(sent[h] and #sent[h] == 2, 'two responses')

print('Auto off')
advance(30 * 60 + 1)
check(not hub.S.server.on and serverCreated == nil, 'server off after 30 minutes')
check(P['MCP Server'] == 'Off' and P['Server Status']:find('auto off'), 'status shows auto off')
check(drv.HubReporter.capture == false, 'driver told to stop capturing')
drv.HubReporter.Log('info', 'should not be sent')
advance(2)
local n = #hub.S.logs
check(not hub.S.logs[n].text:find('should not be sent'), 'no logs while off')

print('Port in use')
P['Port'] = '9999'; P['MCP Server'] = 'On'; hub.OnPropertyChanged('MCP Server')
check(not hub.S.server.on and P['Server Status']:find('port in use'), 'reports port error')

print('Restart: server stays off, registry remembered')
P['Port'] = '8765'
local saved = hub.PersistData
local hub2 = load(100, 'driver_hub.c4z', 'Driver Hub', BASE .. '/hub/driver.lua')
hub2.PersistData = saved
for k, v in pairs(P) do hub2.Properties[k] = v end
hub2.Properties['MCP Server'] = 'On'
hub2.OnDriverInit(); hub2.OnDriverLateInit()
check(hub2.Properties['MCP Server'] == 'Off' and not hub2.S.server.on, 'off after restart')
check(hub2.S.drivers[200] ~= nil, 'remembered driver 200')
drv.HubReporter.hub = nil
advance(6)
check(hub2.S.drivers[200].lastSeen ~= nil and not hub2.S.drivers[200].fromMemory, 'driver re-registered after hello')

print('Hub update actions through MCP')
-- give the hub's updater a manifest via a fake C4:url and a fake hash
local MURL = 'https://raw.githubusercontent.com/theoryav/control4-driver-hub/main/releases.json'
local hubBody = 'PK\3\4' .. string.rep('h', 300)
hub.C4.url = function()
  local t = {}
  function t:SetOptions() return self end
  function t:OnDone(f) self.done = f; return self end
  function t:Get(u)
    if u == MURL then
      self.done(self, { { code = 200, body = '{"releases":[{"version":"9999.0.0","status":"beta","notes":"test","files":{"driver_hub.c4z":{"version":"9999.0.0","url":"https://x/hub.c4z","sha256":"fakehash"}}}]}' } }, 0)
    elseif u == 'https://x/hub.c4z' then self.done(self, { { code = 200, body = hubBody } }, 0)
    else self.done(self, {}, 6, 'nope') end
    return self
  end
  return t
end
hub.C4.Hash = function() return 'fakehash' end
local store = {}
local fh = {}
hub.C4.FileSetDir = function() return true end
hub.C4.FileExists = function(self, n) return store[n] ~= nil end
hub.C4.FileOpen = function(self, n) fh[#fh + 1] = { n = n, pos = 0 }; store[n] = store[n] or ''; return #fh end
hub.C4.FileSetPos = function(self, h, p) fh[h].pos = p end
hub.C4.FileGetSize = function(self, h) return #store[fh[h].n] end
hub.C4.FileRead = function(self, h, n) return store[fh[h].n]:sub(1, n) end
hub.C4.FileWrite = function(self, h, n, d) store[fh[h].n] = d; return #d end
hub.C4.FileClose = function() end
hub.C4.FileDelete = function(self, n) store[n] = nil end
local soap = {}
hub.C4.CreateTCPClient = function()
  local c = {}
  function c:OnConnect(f) self.a = f; return self end
  function c:OnRead(f) self.b = f; return self end
  function c:OnError(f) return self end
  function c:Write(d) soap[#soap + 1] = d end
  function c:ReadUntil() end
  function c:Close() end
  function c:Connect() self.a(self); self.b(self, '<result>ok</result>') return self end
  return c
end
hub2.C4 = hub.C4
P2 = hub2.Properties
P2['Password'] = 'correct-horse'; P2['Actions Allowed'] = 'Read-only actions'; P2['Port'] = '8765'
P2['MCP Server'] = 'On'; hub2.OnPropertyChanged('MCP Server')
check(hub2.S.server.on, 'hub2 server on')
hub = hub2 -- rpc() helper uses `hub`
local acts = {}
code, r = rpc('tools/call', { name = 'list_drivers', arguments = {} })
check(r.result.content[1].text:find('update_install') and r.result.content[1].text:find('update_check'), 'hub lists update actions')
code, r = rpc('tools/call', { name = 'run_action', arguments = { driver = '100', action = 'update_check' } })
check(code == 200 and r.result.content[1].text:find('9999.0.0 %(beta%)'), 'update_check returns newer versions')
code, r = rpc('tools/call', { name = 'run_action', arguments = { driver = '100', action = 'update_install', args = { version = '9999.0.0' } } })
check(r.result.isError and r.result.content[1].text:find('Read%-only plus updates'), 'install blocked under Read-only actions')
check(#soap == 0, 'nothing installed')
P2['Actions Allowed'] = 'Read-only plus updates'
code, r = rpc('tools/call', { name = 'run_action', arguments = { driver = '100', action = 'update_install', args = { version = '9999.0.0' } } })
check(store['driver_hub.c4z'] == hubBody and #soap == 1, 'install allowed under Read-only plus updates')
local resume = hub2.PersistData.HubResume or ''
check(resume:find('|' .. hub2.DRIVER_VERSION:gsub('%.', '%%.') .. '$'), 'resume note saved before own update: ' .. resume)
code, r = rpc('tools/call', { name = 'run_action', arguments = { driver = 'Test', action = 'reboot' } })
check(r.result.isError, 'non-update changing action still blocked')

print('Server resumes after own update only')
local offAt = hub2.S.server.offAt
local hub3 = load(100, 'driver_hub.c4z', 'Driver Hub', BASE .. '/hub/driver.lua')
hub3.PersistData = hub2.PersistData
hub3.DRIVER_VERSION_OVERRIDE = true
for k, v in pairs(P2) do hub3.Properties[k] = v end
-- pretend the new build is a different version
local src = io.open(BASE .. '/hub/driver.lua'):read('*a'):gsub("DRIVER_VERSION = '[%d%.]+'", "DRIVER_VERSION = '9999.0.0'", 1)
local f3 = assert(loadstring(src)); setfenv(f3, hub3); f3()
hub3.C4.CreateServer = hub.C4.CreateServer
hub3.OnDriverInit(); hub3.OnDriverLateInit()
advance(4)
check(hub3.S.server.on and hub3.Properties['MCP Server'] == 'On', 'server back on after own update')
check(math.abs(hub3.S.server.offAt - offAt) <= 5, 'same off time kept')
local hub4 = load(100, 'driver_hub.c4z', 'Driver Hub', BASE .. '/hub/driver.lua')
hub4.PersistData = hub3.PersistData
for k, v in pairs(P2) do hub4.Properties[k] = v end
hub4.OnDriverInit(); hub4.OnDriverLateInit(); advance(4)
check(not hub4.S.server.on, 'plain restart keeps server off')

print('Redaction unit checks')
local R = hub2.Redact
check(R('{"accessToken":"abc.def"}') == '{"accessToken":"***"}', 'json token')
check(not R('Authorization: Bearer abcdef123'):find('abcdef123'), 'bearer')
check(R('jwt eyJhbGciOi.eyJzdWIiOi.sig') == 'jwt [hidden-jwt]', 'jwt')
check(R('keypad button 3 pressed') == 'keypad button 3 pressed', 'keypad untouched')
check(R('raw C0 hex: aa 23 ac 00') == 'raw C0 hex: aa 23 ac 00', 'hex frames untouched')

os.remove(tmp)
print(failures == 0 and 'ALL PASSED' or (failures .. ' FAILED'))
os.exit(failures == 0 and 0 or 1)
