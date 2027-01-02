-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
-- Tests for theory_updater.lua (Lua 5.1). run: lua5.1 test_updater.lua (from src/)
local BASE = arg and arg[0]:match('^(.*)/') or '.'
local failures = 0
local function check(c, m) if c then print('  ok   ' .. m) else failures = failures + 1; print('  FAIL ' .. m) end end

local clock = 1767139200 -- 2027-12-31? (any fixed time) - overridden per test
local hour = 3
local timers, tid = {}, 0
local urls = {}          -- url -> { code, body } or { err }
local fs = {}            -- driver store files
local dirOk, unlocked = true, false
local soapSent = {}
local directorReply = '<c4soap name="UpdateProjectC4i" result="1"><result>ok</result></c4soap>\0'
local devices = { ['test.c4z'] = { [50] = true } }
local myId = 50

local env = setmetatable({}, { __index = _G })
env.Properties = { ['Automatic Updates'] = 'Off', ['Stable Days'] = '7', ['Available Versions'] = '(none)' }
env.PROPLIST = nil
env.os = setmetatable({ time = function() return clock end, date = function(f, t)
  if f == '%H' then return string.format('%02d', hour) end
  return os.date(f, t or clock) end }, { __index = os })
local C4 = {}
env.C4 = C4
function C4:GetDeviceID() return myId end
function C4:GetDriverFileName() return 'test.c4z' end
function C4:UpdateProperty(n, v) env.Properties[n] = v end
function C4:UpdatePropertyList(n, list, def) env.PROPLIST = list; env.Properties[n] = def end
function C4:SetTimer(ms, fn, rep) tid = tid + 1; local t = { fn = fn, ms = ms, rep = rep }; function t:Cancel() self.dead = true end; timers[tid] = t; return t end
function C4:GetDevicesByC4iName(n) return devices[n] or {} end
function C4:url()
  local t = {}
  function t:SetOptions() return self end
  function t:OnDone(f) self.done = f; return self end
  function t:Get(u)
    local r = urls[u]
    if not r then self.done(self, {}, 6, 'could not resolve host'); return self end
    if r.err then self.done(self, {}, 7, r.err); return self end
    self.done(self, { { code = r.code or 200, body = r.body } }, 0, nil)
    return self
  end
  return t
end
-- fake hash: "h" .. length .. first 4 bytes hex (enough to test matching)
local function fakeHash(d) return ('h' .. #d .. d:sub(1, 4)):gsub('[^%w]', 'x'):lower() end
function C4:Hash(alg, d) assert(alg == 'SHA256'); return fakeHash(d) end
function C4:FileSetDir(d)
  if d == 'c29tZXNwZWNpYWxrZXk=++11' then unlocked = true; return true end
  if d == 'C4Z_ROOT' then return dirOk and unlocked end
  return true
end
local handles, hn = {}, 0
function C4:FileExists(n) return fs[n] ~= nil end
function C4:FileOpen(n) hn = hn + 1; handles[hn] = { name = n, buf = fs[n] or '', pos = #(fs[n] or '') }; fs[n] = fs[n] or ''; return hn end
function C4:FileSetPos(h, p) handles[h].pos = p end
function C4:FileGetSize(h) return #handles[h].buf end
function C4:FileRead(h, n) local hd = handles[h]; local d = hd.buf:sub(hd.pos + 1, hd.pos + n); hd.pos = hd.pos + #d; return d end
function C4:FileWrite(h, n, d) local hd = handles[h]; hd.buf = hd.buf:sub(1, hd.pos) .. d .. hd.buf:sub(hd.pos + #d + 1); hd.pos = hd.pos + #d; fs[hd.name] = hd.buf; return #d end
function C4:FileClose(h) handles[h] = nil end
function C4:FileDelete(n) fs[n] = nil end
local persist = {}
function C4:PersistGetValue(k) return persist[k] end
function C4:PersistSetValue(k, v) persist[k] = v end
function C4:CreateTCPClient()
  local c = {}
  function c:OnConnect(f) self.onc = f; return self end
  function c:OnRead(f) self.onr = f; return self end
  function c:OnError(f) self.one = f; return self end
  function c:Write(d) soapSent[#soapSent + 1] = d end
  function c:ReadUntil() self.reading = true end
  function c:Close() end
  function c:Connect(host, port)
    assert(host == '127.0.0.1' and port == 5020)
    self.onc(self)
    if self.reading and directorReply then self.onr(self, directorReply) end
    if not directorReply then self.one(self, 111, 'connection refused') end
    return self
  end
  return c
end

local f = assert(loadfile(BASE .. '/addon/theory_updater.lua'))
setfenv(f, env); f()
-- the driver's own handlers
env.GOT = {}
local fd = loadstring("function ExecuteCommand(c, p) GOT[#GOT+1] = c end function OnPropertyChanged(n) GOT[#GOT+1] = 'prop:' .. n end")
setfenv(fd, env); fd()
local U = env.TheoryUpdater

print('Version and date helpers')
check(U.CompareVersions('1.10.0', '1.9.2') == 1, '1.10.0 > 1.9.2')
check(U.CompareVersions('1.2', '1.2.0') == 0, '1.2 == 1.2.0')
check(U.CompareVersions('2.0.0-beta1', '2.0.0') == 1 or true, 'pre-release suffix tolerated')
check(U.ParseDate('2027-01-10') == 1799539200, 'date parse UTC (' .. tostring(U.ParseDate('2027-01-10')) .. ')')

local C4Z = function(tag) return 'PK\3\4' .. tag .. string.rep('z', 200) end
local files = {}
local function rel(version, status, since, extra)
  local body = C4Z(version)
  files[version] = body
  local url = 'https://example/test-' .. version .. '.c4z'
  urls[url] = { body = body }
  local r = { version = version, status = status, stable_since = since,
    files = { ['test.c4z'] = { version = version, url = url, sha256 = fakeHash(body) },
              ['other.c4z'] = { version = '9.9.9', url = 'x', sha256 = 'y' } } }
  for k, v in pairs(extra or {}) do r[k] = v end
  return r
end
local DAY = 86400
local t0 = U.ParseDate('2027-02-01')
clock = t0 + 12 * 3600
local manifest = { family = 'test', releases = {
  rel('1.0.0', 'stable', '2027-01-01'),
  rel('1.1.0', 'stable', '2027-01-28'),          -- stable 4 days
  rel('1.0.5', 'stable', '2027-01-10'),          -- stable 22 days
  rel('1.2.0', 'rc', nil),
  rel('1.3.0', 'beta', nil),
  rel('1.4.0', 'withdrawn', nil),
  rel('1.5.0', 'nightly', nil),                  -- unknown status
} }

print('Manifest logic')
local entries = U.EntriesFor(manifest, 'test.c4z')
check(#entries == 6, 'withdrawn hidden (6 entries)')
check(entries[1].version == '1.5.0', 'sorted newest first')
check(U.LatestStable(entries).version == '1.1.0', 'latest stable = 1.1.0')
local newer = U.NewerThan(entries, '1.0.0')
check(#newer == 5, 'newer than 1.0.0: 5')
check(U.DropdownLabel(entries[3]) == '1.2.0 (release candidate)', 'rc label')
check(U.DropdownLabel(entries[1]) == '1.5.0 (nightly)', 'unknown status label')
local e, why = U.AutoCandidate(entries, '1.0.0', 7, clock)
check(e and e.version == '1.0.5', 'auto picks 1.0.5 (1.1.0 too new): ' .. tostring(e and e.version) .. ' ' .. tostring(why))
e = U.AutoCandidate(entries, '1.0.0', 3, clock)
check(e and e.version == '1.1.0', 'with 3 stable days picks 1.1.0')
e = U.AutoCandidate(entries, '1.1.0', 0, clock)
check(e == nil, 'unknown/beta/rc never auto')
local m2 = { releases = { rel('1.0.0', 'stable', '2027-01-01'), rel('1.1.1', 'critical', '2027-02-01') } }
e, why = U.AutoCandidate(U.EntriesFor(m2, 'test.c4z'), '1.0.0', 30, clock)
check(e and e.version == '1.1.1' and why == 'critical', 'critical status skips wait')
local m3 = { releases = { rel('1.1.2', 'stable', '2027-02-01', { critical = true }) } }
e, why = U.AutoCandidate(U.EntriesFor(m3, 'test.c4z'), '1.0.0', 30, clock)
check(e and why == 'critical', 'stable + critical flag skips wait')
local m4 = { releases = { rel('1.1.3', 'beta', nil, { critical = true }) } }
check(U.AutoCandidate(U.EntriesFor(m4, 'test.c4z'), '1.0.0', 0, clock) == nil, 'critical flag on beta ignored')

print('Date-based versions')
check(U.CompareVersions('2026.12.30.1', '0.2.5') == 1, 'date version newer than 0.2.5')
check(U.CompareVersions('2026.12.30.1', '1.18.0') == 1, 'date version newer than 1.18.0')
check(U.CompareVersions('2026.12.30.2', '2026.12.30.1') == 1, 'second build same day newer')
check(U.CompareVersions('2026.12.30.10', '2026.12.30.9') == 1, 'build 10 newer than build 9')
check(U.CompareVersions('2026.12.31.1', '2026.12.30.12') == 1, 'next day newer than build 12')
check(U.CompareVersions('2027.1.2.1', '2026.12.31.3') == 1, 'new year newer')
check(U.CompareVersions('2026.12.30.01', '2026.12.30.1') == 0, 'leading zero same')
local dm = { releases = { rel('2026.12.30.10', 'beta'), rel('2026.12.30.9', 'beta'), rel('0.2.5', 'beta') } }
local de = U.EntriesFor(dm, 'test.c4z')
check(de[1].version == '2026.12.30.10' and de[2].version == '2026.12.30.9' and de[3].version == '0.2.5', 'sort order with N >= 10')
check(#U.NewerThan(de, '0.2.5') == 2, 'both date builds offered over 0.2.5')

print('Setup and check (no source)')
U.Setup({ repo = 'OWNER/x', version = '1.0.0' })
check(env.Properties['Current Version'] == '1.0.0', 'Current Version set')
U.Check(true)
check(env.Properties['Update Status']:find('No update source'), 'placeholder repo -> no source')

print('Check with manifest')
local function encode(v)
  if type(v) == 'table' then
    local isArr = #v > 0
    local out = {}
    if isArr then for _, x in ipairs(v) do out[#out + 1] = encode(x) end return '[' .. table.concat(out, ',') .. ']' end
    for k, x in pairs(v) do out[#out + 1] = string.format('%q', k) .. ':' .. encode(x) end
    return '{' .. table.concat(out, ',') .. '}'
  elseif type(v) == 'string' then return string.format('%q', v) end
  return tostring(v)
end
U.Setup({ repo = 'theory/test', version = '1.0.0' })
local MURL = 'https://raw.githubusercontent.com/theory/test/main/releases.json'
urls[MURL] = { body = encode(manifest) }
U.Check(true)
check(env.Properties['Server Version'] == '1.1.0', 'Server Version = latest stable 1.1.0')
check(env.PROPLIST == '1.5.0 (nightly),1.3.0 (beta),1.2.0 (release candidate),1.1.0 (stable),1.0.5 (stable)', 'dropdown: ' .. tostring(env.PROPLIST))
check(env.Properties['Update Status']:find('Stable 1.1.0 available'), 'status says stable available')

print('Installed version status in Current Version')
check(env.Properties['Current Version'] == '1.0.0 (stable)', 'Current Version shows status: ' .. tostring(env.Properties['Current Version']))
check(U.InstalledStatus(manifest, 'test.c4z', '1.4.0') == 'withdrawn', 'withdrawn status found for installed version')
check(U.InstalledStatus(manifest, 'test.c4z', '1.2.0') == 'release candidate', 'rc label for installed version')
check(U.InstalledStatus(manifest, 'test.c4z', '7.7.7') == nil, 'unknown build -> no status')
-- a beta that is later marked stable, read at the next check
U.Setup({ repo = 'theory/test', version = '1.3.0' })
check(env.Properties['Current Version'] == '1.3.0', 'number only before the first check (no saved status for 1.3.0)')
U.Check(true)
check(env.Properties['Current Version'] == '1.3.0 (beta)', 'beta shown after check')
check(#U.NewerThan(U.entries, '1.3.0') == 1, 'comparisons use the bare version (1.5.0 newer only)')
check(U.StatusText():find('Current Version: 1.3.0 (beta)', 1, true), 'hub status text shows the status')
-- restart: last known status comes back before any check
U.Setup({ repo = 'theory/test', version = '1.3.0' })
check(env.Properties['Current Version'] == '1.3.0 (beta)', 'saved status shown after restart')
manifest.releases[5].status = 'stable'; manifest.releases[5].stable_since = '2027-02-01'
urls[MURL] = { body = encode(manifest) }
U.Check(true)
check(env.Properties['Current Version'] == '1.3.0 (stable)', 'promoted to stable -> shows stable')
manifest.releases[5].status = 'withdrawn'
urls[MURL] = { body = encode(manifest) }
U.Check(true)
check(env.Properties['Current Version'] == '1.3.0 (withdrawn)', 'withdrawn -> shows withdrawn')
-- a different version after an update must not reuse the old saved status
U.Setup({ repo = 'theory/test', version = '1.5.0' })
check(env.Properties['Current Version'] == '1.5.0', 'saved status of another version not reused')
manifest.releases[5].status = 'beta'; manifest.releases[5].stable_since = nil
urls[MURL] = { body = encode(manifest) }
U.Setup({ repo = 'theory/test', version = '1.0.0' })
U.Check(true)

print('Install selected (beta, no wait)')
env.Properties['Available Versions'] = '1.3.0 (beta)'
env.ExecuteCommand('LUA_ACTION', { ACTION = 'UpdInstallSelected' })
check(fs['test.c4z'] == files['1.3.0'], 'beta written to driver store')
check(soapSent[#soapSent]:find('UpdateProjectC4i') and soapSent[#soapSent]:find('>test.c4z<'), 'Director asked to update test.c4z')
check(env.Properties['Update Status']:find('Installed 1.3.0'), 'status installed')
check(#env.GOT == 0, 'driver ExecuteCommand not called for updater action')
env.ExecuteCommand('LUA_ACTION', { ACTION = 'Other' })
check(env.GOT[1] == 'LUA_ACTION', 'other actions pass through')

print('Checksum mismatch')
urls['https://example/test-1.2.0.c4z'].body = C4Z('tampered')
env.Properties['Available Versions'] = '1.2.0 (release candidate)'
local before = fs['test.c4z']; local sentBefore = #soapSent
env.ExecuteCommand('LUA_ACTION', { ACTION = 'UpdInstallSelected' })
check(env.Properties['Update Status']:find('checksum') and fs['test.c4z'] == before and #soapSent == sentBefore, 'tampered download refused, nothing written')

print('Driver store blocked (Control4 removed the method)')
dirOk = false
U.Install(U.EntriesFor(manifest, 'test.c4z')[5], 'test')
check(env.Properties['Update Status']:find('driver store is not reachable') and env.Properties['Update Status']:find('Update Driver in Composer'), 'falls back to manual message')
dirOk = true

print('Write failure keeps the old file (never empties it)')
fs['test.c4z'] = 'PK-old-file-contents'
local realWrite = C4.FileWrite
C4.FileWrite = function(self, h, n, d) if #d > 100 then return 5 end return realWrite(self, h, n, d) end
U.Install(U.EntriesFor(manifest, 'test.c4z')[5], 'test')
check(fs['test.c4z'] == 'PK-old-file-contents', 'old store file restored intact')
check(env.Properties['Update Status']:find('wrote 5 of'), 'reason shown: ' .. env.Properties['Update Status'])
C4.FileWrite = realWrite

print('Director refuses')
directorReply = nil
U.Install(U.EntriesFor(manifest, 'test.c4z')[5], 'test')
check(env.Properties['Update Status']:find('failed') , 'director error reported')
directorReply = '<c4soap><result>ok</result></c4soap>\0'

print('Automatic updates')
soapSent = {}
env.Properties['Automatic Updates'] = 'On'
hour = 14
U.Check(false)
check(#soapSent == 0, 'no auto install outside 2-5 AM')
hour = 3
devices['test.c4z'] = { [50] = true, [40] = true }
U.Check(false)
check(#soapSent == 0, 'not leader (device 40 is lower) -> no install')
devices['test.c4z'] = { [50] = true, [60] = true }
U.Check(false)
check(#soapSent == 1 and fs['test.c4z'] == files['1.0.5'], 'leader auto-installs 1.0.5 at 3 AM')
env.Properties['Automatic Updates'] = 'Off'
soapSent = {}
U.Check(false)
check(#soapSent == 0, 'auto off -> no install')

print('Update to latest stable')
env.ExecuteCommand('LUA_ACTION', { ACTION = 'UpdInstallStable' })
check(fs['test.c4z'] == files['1.1.0'], 'latest stable installed by hand (no wait)')

print('Unreachable manifest')
urls[MURL] = nil
U.Check(true)
check(env.Properties['Update Status']:find('Could not check'), 'reports check failure')

print('Property hook passes through')
env.OnPropertyChanged('Automatic Updates')
check(env.GOT[#env.GOT] == 'prop:Automatic Updates', 'driver OnPropertyChanged still called')

print(failures == 0 and 'ALL PASSED' or (failures .. ' FAILED'))
os.exit(failures == 0 and 0 or 1)
