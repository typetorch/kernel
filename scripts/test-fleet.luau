--!nonstrict
-- Fleet.luau's sender under Lune (`lune run scripts/test-fleet.luau` from kernel/), 0.3.9 (problem 23, "NetFail
-- errors"): a fake clock drives the sender thread, a fake HttpService answers. Checks: retries are jittered; after a
-- request's retries all failed the sender backs off exponentially (30 s doubling, at most 300 s, +-25%); a 401 holds it
-- off ~300 s; one success resets everything and says so once; at most one warning line a minute, with the reason;
-- Fleet.info() has `failures` (failed requests in a row) and `retryIn`; the token is never in a line. 0.4.2: a "seq"
-- heartbeat goes ahead of the queued reports.
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local serde = require("@lune/serde")

local passed, failed = 0, 0
local function check(name: string, ok: boolean, detail: any?)
	if ok then
		passed += 1
	else
		failed += 1
		print(`FAIL  {name}{if detail ~= nil then `  ({tostring(detail)})` else ""}`)
	end
end

local clock = 1000
local output = {}
local requests = {} -- { at, path }
local answer = "netfail" -- "netfail" | "dns" | "ok" | number (an HTTP status)
local TOKEN = "fleet-token-0123456789"

local Constants = luau.load(fs.readFile("src/shared/Constants.luau"), { debugName = "Constants.luau" })()
local http = {
	RequestAsync = function(_, request)
		table.insert(requests, { at = clock, path = string.sub(request.Url, #"https://fleet.example.test" + 1), url = request.Url, auth = request.Headers.Authorization, body = request.Body })
		local answer = if type(answer) == "function" then answer(request) else answer
		if answer == "netfail" then
			error("HttpError: NetFail", 0)
		elseif answer == "dns" then
			error("HttpError: DnsResolve", 0)
		elseif answer == "ok" then
			return { Success = true, StatusCode = 200 }
		end
		return { Success = false, StatusCode = answer }
	end,
}

-- The sender thread: task.spawn keeps it, task.wait yields to the test, which advances the clock.
local sender = nil
local fakeTask = {
	spawn = function(fn, ...)
		sender = coroutine.create(fn)
		coroutine.resume(sender, ...)
		return sender
	end,
	wait = function(seconds)
		coroutine.yield(seconds or 0.03)
		return seconds
	end,
}
local game = {
	GetService = function(_, name)
		if name == "ReplicatedStorage" then
			return { WaitForChild = function()
				return { WaitForChild = function()
					return "Constants"
				end }
			end }
		end
		error(`unexpected service {name}`)
	end,
}
local env = setmetatable({
	game = game,
	require = function(target)
		if target == "Constants" then
			return Constants
		end
		error(`unexpected require {tostring(target)}`)
	end,
	typeof = function(value)
		return type(value)
	end,
	task = fakeTask,
	os = { clock = function()
		return clock
	end, time = function()
		return math.floor(clock)
	end },
}, { __index = getfenv(0) })
local Fleet = luau.load(fs.readFile("src/server/Fleet.luau"), { debugName = "Fleet.luau", environment = env })()

Fleet.configure({
	http = http,
	jobId = "job-1",
	active = true,
	readSettings = function()
		return true, { url = "https://fleet.example.test", token = TOKEN }
	end,
	status = function()
		return { sv = 2, t = "public" }
	end,
	encode = function(value)
		return serde.encode("json", value)
	end,
	print = function(...)
		table.insert(output, table.concat({ ... }, " "))
	end,
	warn = function(...)
		table.insert(output, "warn: " .. table.concat({ ... }, " "))
	end,
})

-- Runs the sender for `seconds` of fake time (each yield is one task.wait).
local function advance(seconds: number)
	local stop = clock + seconds
	while clock < stop do
		local ok, waited = coroutine.resume(sender)
		assert(ok, waited)
		clock += waited or 0.25
	end
end
local function heartbeatsBetween(from: number, to: number): { number }
	local list = {}
	for _, request in requests do
		if request.path == "/v1/fleet/heartbeat" and request.at >= from and request.at < to then
			table.insert(list, request.at)
		end
	end
	return list
end
local function warnings(fragment: string?): number
	local count = 0
	for _, line in output do
		if string.sub(line, 1, 6) == "warn: " and (fragment == nil or string.find(line, fragment, 1, true)) then
			count += 1
		end
	end
	return count
end
local function said(fragment: string): number
	local count = 0
	for _, line in output do
		if string.find(line, fragment, 1, true) then
			count += 1
		end
	end
	return count
end
-- Groups heartbeat times into cycles (a request and its retries: gaps of at most ~12 s).
local function cycles(times: { number }): { number }
	local starts = {}
	local last = nil
	for _, at in times do
		if last == nil or at - last > 13 then
			table.insert(starts, at)
		end
		last = at
	end
	return starts
end

Fleet.start()
check("the first heartbeat goes out at once", #requests == 1 and requests[1].path == "/v1/fleet/heartbeat", #requests)

-- 1. A dead quick tunnel: every request fails with NetFail, for 10 minutes.
local outageStart = clock - 0.25
advance(600)
local times = heartbeatsBetween(outageStart, clock)
local starts = cycles(times)
check("NetFail for 10 min: far fewer requests than 4 per 30 s (backoff)", #times <= 24 and #times >= 12, #times)
local gaps = {}
for index = 2, #starts do
	gaps[index - 1] = starts[index] - starts[index - 1]
end
local expected = { 30, 60, 120, 240, 300 }
local growing = #gaps >= 4
for index, gap in gaps do
	-- the next cycle starts after the last retry (about 13 s into a cycle) plus the jittered backoff
	local low, high = 13 + expected[index] * 0.75 - 1, 13 + expected[index] * 1.25 + 1
	if gap < low or gap > high then
		growing = false
	end
end
check("cycles back off: 30 s, 60 s, 120 s, 240 s (+-25%, after the retries)", growing, table.concat(gaps, ", "))
local first, second = times[1], times[2]
check("the first retry is jittered around 1 s (0.75-1.25 s)", second - first >= 0.5 and second - first <= 1.5, second - first)
local info = Fleet.info()
check("info: failures = failed requests in a row; retryIn while backing off", info.failures == #times and typeof(info.retryIn) == "number" and info.retryIn > 0 and info.retryIn <= 376, `{info.failures} {info.retryIn}`)
check("at most one warning line a minute, with the reason (NetFail: the connection broke mid-request)", warnings() <= 11 and warnings() >= 1 and warnings("the connection broke mid-request") == warnings(), warnings())
check("the token never appears in a line", said(TOKEN) == 0)

-- 2. The tunnel comes back: the next try works, one "work again" line, the counters reset, heartbeats every ~30 s.
answer = "ok"
local before = #requests
advance(400)
check("after the outage the next try works, one 'heartbeats work again' line", said("heartbeats work again") == 1 and #requests > before)
info = Fleet.info()
check("info: failures 0 and no retryIn after a success", info.failures == 0 and info.retryIn == nil, `{info.failures} {info.retryIn}`)
local okTimes = heartbeatsBetween(clock - 200, clock)
check("then a heartbeat about every 30 s again", #okTimes >= 6 and #okTimes <= 8, #okTimes)

-- 3. A stale trycloudflare URL (DnsResolve): the hint says so.
answer = "dns"
advance(70)
check("DnsResolve: the line says a stale trycloudflare URL", said("a stale trycloudflare URL") >= 1)
answer = "ok"
advance(400)

-- 4. A 401 (the wrong token): no retries, held off about 5 minutes.
answer = 401
local holdStart = clock
advance(31)
local held = heartbeatsBetween(holdStart, clock)
check("401: one request, no retries", #held == 1, #held)
info = Fleet.info()
check("401: held off about 5 minutes (225-375 s)", typeof(info.retryIn) == "number" and info.retryIn >= 225 - 31 and info.retryIn <= 375, info.retryIn)
check("401: the line says the key is wrong (settings.backend.key)", said("the backend key is wrong (settings.backend.key") >= 1)
advance(180)
check("401: nothing more within 3 minutes", #heartbeatsBetween(holdStart, clock) == 1)
answer = "ok"
advance(240)
check("401 fixed: heartbeats resume after the hold", #heartbeatsBetween(holdStart + 200, clock) >= 1 and Fleet.info().failures == 0)

-- 5. Two servers that fail together don't retry together (jitter): two senders' backoffs differ.
local function backoffSample(): number
	answer = "netfail"
	local from = clock
	advance(120)
	local list = cycles(heartbeatsBetween(from, clock))
	answer = "ok"
	advance(400)
	return if #list >= 2 then list[2] - list[1] else -1
end
local a, b, c = backoffSample(), backoffSample(), backoffSample()
check("the backoff is jittered (three outages, not all the same wait)", a > 0 and b > 0 and c > 0 and not (a == b and b == c), `{a} {b} {c}`)

-- 6. 0.4.0 (plans/21 C): settings.backend = { url, key } first; settings.fleet = { url, token } while backend is missing;
-- Fleet.target() hands the same URL and key to the error reports; heartbeats carry `bu`.
answer = "ok"
local BACKEND_KEY = "backend-key-0123456789abcdef"
Fleet.configure({
	readSettings = function()
		return true, { url = "https://backend.example.test/", key = BACKEND_KEY, analytics = { flushSeconds = 20 } }, "backend"
	end,
	heartbeatExtra = function()
		return { bu = { p = 3, h = { r = 2, l = 500 } }, j = "not-overwritten" }
	end,
})
Fleet.refreshSettings()
info = Fleet.info()
local target = Fleet.target()
check("backend { url, key }: taken, source backend, the trailing slash dropped", info.enabled and info.source == "backend" and target and target.url == "https://backend.example.test" and target.token == BACKEND_KEY and target.host == "backend.example.test")
check("a new host is said once (no key)", said("backend: backend.example.test (settings.backend, inline key)") == 1 and said(BACKEND_KEY) == 0)
local mark = #requests
Fleet.heartbeat()
advance(1)
local beat = requests[mark + 1]
local decoded = beat and serde.decode("json", beat.body)
check("heartbeats go to <url>/v1/fleet/heartbeat with the key", beat ~= nil and beat.url == "https://backend.example.test/v1/fleet/heartbeat" and beat.auth == "Bearer " .. BACKEND_KEY)
check("heartbeats carry the budget summary `bu`; extras never overwrite the status (j stays the JobId)", decoded and decoded.bu and decoded.bu.p == 3 and decoded.j == "job-1")
Fleet.configure({
	readSettings = function()
		return true, { url = "https://fleet.example.test", token = TOKEN }, "fleet"
	end,
})
Fleet.refreshSettings()
check("fleet { url, token } (old settings): taken, source fleet", Fleet.info().source == "fleet" and Fleet.target().token == TOKEN)

-- 7. 0.4.2: a "seq" heartbeat (the applied seq moved) goes before the queued report, so the backend's row has the new
-- `q` when `deploy --wait` sees the report; any other heartbeat still waits behind the queue.
advance(40)
local function order(): { string }
	local list = {}
	for index = mark + 1, #requests do
		table.insert(list, requests[index].path)
	end
	return list
end
mark = #requests
Fleet.report({ s = 65, r = "swapped" })
Fleet.heartbeat("seq")
advance(2)
local sent = order()
check("seq heartbeat: sent ahead of the queued report", sent[1] == "/v1/fleet/heartbeat" and sent[2] == "/v1/fleet/report", table.concat(sent, ", "))
advance(40)
mark = #requests
Fleet.report({ s = 66, r = "swapped" })
Fleet.heartbeat("swap")
advance(2)
sent = order()
check("other heartbeats: the queue (reports, alerts) first, as before", sent[1] == "/v1/fleet/report" and sent[2] == "/v1/fleet/heartbeat", table.concat(sent, ", "))
-- 0.5.2: an alert's details (`d`): flat values only, strings scrubbed and clipped, at most 16 keys.
advance(40)
mark = #requests
local nested = { 1 }
Fleet.alert("critical", "deploy_failed", "deploy #117 failed (swap): no error recorded", {
	s = 117,
	d = { stage = "swap", error = `boom {TOKEN}\n{string.rep("x", 2000)}`, attempts = 1, transient = false, nested = nested, nan = 0 / 0 },
}, true)
advance(2)
local alertBody = nil
for index = mark + 1, #requests do
	if string.find(requests[index].url, "/v1/fleet/alert", 1, true) then
		alertBody = serde.decode("json", requests[index].body)
	end
end
local d = alertBody and alertBody.d
check("alert details: sent as d", d ~= nil and d.stage == "swap" and d.attempts == 1 and d.transient == false)
check("alert details: no key, no control characters, clipped to 1000 bytes", d ~= nil and not string.find(d.error, TOKEN, 1, true) and not string.find(d.error, "\n", 1, true) and #d.error == 1000)
check("alert details: tables and NaN left out", d ~= nil and d.nested == nil and d.nan == nil)
mark = #requests
Fleet.alert("warning", "plain", "no details", {}, true)
advance(2)
local plain = nil
for index = mark + 1, #requests do
	if string.find(requests[index].url, "/v1/fleet/alert", 1, true) then
		plain = serde.decode("json", requests[index].body)
	end
end
check("alert without details: no d", plain ~= nil and plain.d == nil)
Fleet.configure({
	readSettings = function()
		return true, { url = "http://insecure.example.test", key = BACKEND_KEY }, "backend"
	end,
})
Fleet.refreshSettings()
check("a non-https backend is refused (no target)", Fleet.info().settings == "invalid" and Fleet.target() == nil and said("settings.backend) ignored") == 1)

-- Secrets store: the settings' `secrets` map names a Secrets Store entry for the key. A Secret is a userdata whose value
-- Luau never sees; here a table stands in for it (AddPrefix returns a marker), and requests must carry it as-is.
do
	local SECRET_VALUE = "secret-store-value-0123456789"
	local lookups = {}
	local present: { [string]: boolean } = { typetorch_backend_key = true }
	local fakeSecret
	fakeSecret = function(name: string, prefix: string?)
		return { name = name, prefix = prefix or "", AddPrefix = function(self, more)
			return fakeSecret(self.name, more .. self.prefix)
		end }
	end
	Fleet.configure({ getSecret = function(name)
		table.insert(lookups, name)
		if present[name] then
			return fakeSecret(name)
		end
		error("Can't find secret with given key", 0)
	end })
	local function use(value, name)
		Fleet.configure({ readSettings = function()
			return true, value, "backend", name
		end })
		Fleet.refreshSettings()
	end
	answer = "ok"
	advance(40)
	local before = #output
	-- 1. Named and present, an inline key too: the Secret wins; the inline key is kept for scrubbing only.
	use({ url = "https://backend.example.test", key = BACKEND_KEY }, "typetorch_backend_key")
	local t = Fleet.target()
	check("secret: a named, present secret is preferred over the inline key", t ~= nil and t.via == "secret" and typeof(t.auth) == "table" and t.auth.name == "typetorch_backend_key" and t.auth.prefix == "Bearer " and t.token == BACKEND_KEY)
	check("secret: info says where the key came from (never the value)", Fleet.info().keyFrom == "secret" and Fleet.info().keySecret == "typetorch_backend_key")
	check("secret: switching to it is said once, by name", said("secret typetorch_backend_key") == 1)
	local mark = #requests
	Fleet.heartbeat()
	advance(1)
	local beat = requests[mark + 1]
	check("secret: the heartbeat's Authorization is the Secret object itself (not a string)", beat ~= nil and typeof(beat.auth) == "table" and beat.auth.prefix == "Bearer ")
	-- 1b. The backend refuses the Secret (a value mistyped in Creator Hub) while the inline key is there: the inline key
	-- at once, one warning naming the secret, and it stays inline on the next settings read.
	-- The backend takes the inline key only (the Secret's value is wrong).
	answer = function(request)
		return if request.Headers.Authorization == "Bearer " .. BACKEND_KEY then "ok" else 401
	end
	mark = #requests
	advance(100)
	t = Fleet.target()
	check("secret: a 401 on the Secret switches to the inline key", t ~= nil and t.via == "inline" and t.auth == "Bearer " .. BACKEND_KEY, t and t.via)
	check("secret: the switch is warned about, naming the secret", said("refused the key from secret typetorch_backend_key") == 1)
	Fleet.refreshSettings()
	check("secret: a refused secret isn't taken again on the next read", Fleet.target().via == "inline")
	local first, inlineAfter = requests[mark + 1], 0
	for index = mark + 2, #requests do
		if requests[index].auth == "Bearer " .. BACKEND_KEY then
			inlineAfter += 1
		end
	end
	check("secret: the Secret went first; later requests (within 100 s: no 300 s hold) use the inline key", first ~= nil and typeof(first.auth) == "table" and inlineAfter >= 1 and inlineAfter == #requests - mark - 1 and Fleet.info().retryIn == nil, inlineAfter)
	advance(40)
	local before401 = #requests
	Fleet.heartbeat()
	advance(2)
	local retried = requests[#requests]
	check("secret: the next heartbeat goes with the inline key and is accepted", #requests == before401 + 1 and retried.auth == "Bearer " .. BACKEND_KEY and Fleet.info().failures == 0, #requests - before401)
	answer = "ok"
	-- 2. Named, present, no inline key at all (the CLI stopped writing it): still enabled.
	use({ url = "https://backend.example.test" }, "typetorch_backend_key")
	t = Fleet.target()
	check("secret: no inline key needed when the secret is there", Fleet.info().settings == "ok" and t ~= nil and t.token == nil and t.via == "secret")
	-- 3. Named but missing from the store, inline key present: the inline key, one warning naming the secret.
	use({ url = "https://backend.example.test", key = BACKEND_KEY }, "missing_key")
	t = Fleet.target()
	check("secret: a missing secret falls back to the inline key", t ~= nil and t.via == "inline" and t.auth == "Bearer " .. BACKEND_KEY)
	check("secret: the fallback is warned about once, by name", said('the secret "missing_key" isn\'t usable') == 1)
	-- 4. An invalid name: never looked up, the inline key is used.
	local looked = #lookups
	use({ url = "https://backend.example.test", key = BACKEND_KEY }, "9 bad name")
	check("secret: an invalid name is never looked up; inline used", #lookups == looked and Fleet.target() ~= nil and Fleet.target().via == "inline")
	-- 5. Named, missing, no inline key: invalid (nothing sent), with a reason naming the secret.
	use({ url = "https://backend.example.test" }, "missing_key")
	check("secret: no usable secret and no inline key: invalid, no target", Fleet.info().settings == "invalid" and Fleet.target() == nil and string.find(Fleet.info().settingsError or "", "missing_key", 1, true) ~= nil)
	-- 6. No name (an old record): inline exactly as before.
	use({ url = "https://backend.example.test", key = BACKEND_KEY }, nil)
	t = Fleet.target()
	check("secret: no secrets map: the inline key as before", t ~= nil and t.via == "inline" and t.auth == "Bearer " .. BACKEND_KEY and Fleet.info().keyFrom == "inline")
	local leaked = false
	for index = before + 1, #output do
		if string.find(output[index], BACKEND_KEY, 1, true) or string.find(output[index], SECRET_VALUE, 1, true) then
			leaked = true
		end
	end
	check("secret: no key value in any line", not leaked)
	Fleet.configure({ getSecret = function()
		return nil, "no secrets store"
	end })
end

-- 0.5.8: `region` (game.ServerRegion): only a trimmed uppercase 3-letter code, read in a pcall, re-read until valid.
do
	check("region: IAD kept", Fleet.regionCode("IAD") == "IAD")
	check("region: trimmed", Fleet.regionCode("  SYD\n") == "SYD")
	check("region: empty / lowercase / wrong length / digits / non-strings refused", Fleet.regionCode("") == nil
		and Fleet.regionCode("iad") == nil and Fleet.regionCode("IA") == nil and Fleet.regionCode("IADX") == nil
		and Fleet.regionCode("I4D") == nil and Fleet.regionCode(nil) == nil and Fleet.regionCode(7) == nil
		and Fleet.regionCode("I AD") == nil)
	Fleet.configure({
		readSettings = function()
			return true, { url = "https://fleet.example.test", token = TOKEN }, "fleet"
		end,
	})
	Fleet.refreshSettings()
	answer = "ok"
	advance(40)
	local raw: any = nil
	local reads = 0
	local function lastHeartbeat()
		local beat = nil
		for index = #requests, 1, -1 do
			if requests[index].path == "/v1/fleet/heartbeat" then
				beat = serde.decode("json", requests[index].body)
				break
			end
		end
		return beat
	end
	local function beatNow()
		advance(40)
		Fleet.heartbeat()
		advance(1)
		return lastHeartbeat()
	end
	Fleet.configure({ serverRegion = function()
		reads += 1
		if raw == "error" then
			error("ServerRegion is not a valid member of DataModel")
		end
		return raw
	end })
	raw = "error"
	local beat = beatNow()
	check("region: a missing property (error) leaves the field out, the heartbeat still goes", beat ~= nil and beat.region == nil and beat.j == "job-1")
	raw = ""
	beat = beatNow()
	check("region: \"\" (Studio, not filled in yet) leaves the field out", beat ~= nil and beat.region == nil)
	raw = " LHR "
	beat = beatNow()
	check("region: filled in later: the next heartbeat carries it at the top level", beat ~= nil and beat.region == "LHR" and Fleet.info().region == "LHR")
	local readsBefore = reads
	raw = "error"
	beat = beatNow()
	check("region: kept once valid (not read again)", beat ~= nil and beat.region == "LHR" and reads == readsBefore)
end

-- 0.5.7: the health watch (Fleet.healthWatch): no false critical health_failed during a swap or a slow boot.
do
	local function run(ticks: { { string | boolean } }, need: number?)
		local watch = Fleet.healthWatch(need)
		local alerts, beats = {}, 0
		for _, tick in ticks do
			local changed, from = watch.tick(tick[1] :: string, tick[2] == true)
			if changed then
				beats += 1
			end
			if from then
				table.insert(alerts, `{from}->{tick[1]}`)
			end
		end
		return alerts, beats, watch
	end
	check("health watch: needs HEALTH_ALERT_TICKS (2) by default", Constants.HEALTH_ALERT_TICKS == 2)
	-- A swap: no generation for a moment (Health.state() = failed) while the swap lock is held.
	local alerts, beats = run({ { "ok" }, { "failed", true }, { "failed", true }, { "failed", true }, { "ok" }, { "ok" } })
	check("health watch: a swap (failed while the lock is held) raises no alert and no heartbeat", #alerts == 0 and beats == 0)
	-- A slow boot: nothing mounted yet, the boot's swap holds the lock for several ticks, then it runs.
	alerts = run({ { "failed", true }, { "failed", true }, { "failed", true }, { "failed", true }, { "ok" } })
	check("health watch: a slow boot (failed while the boot's swap runs) raises no alert", #alerts == 0)
	-- One tick in the gap without the lock (the lock just released, the generation not current yet): a one-tick blip.
	alerts, beats = run({ { "ok" }, { "failed" }, { "ok" }, { "ok" } })
	check("health watch: a one-tick blip raises no alert", #alerts == 0 and beats == 0)
	-- Nothing could run (lkg_exhausted): failed holds once the swaps are over: critical health ok -> failed, once.
	alerts, beats = run({ { "ok" }, { "failed", true }, { "failed" }, { "failed" }, { "failed" }, { "failed" } })
	check("health watch: nothing runs after the swaps: alert ok->failed after 2 ticks, once", #alerts == 1 and alerts[1] == "ok->failed" and beats == 1)
	alerts = run({ { "failed" }, { "failed" } })
	check("health watch: a server that boots with nothing running still alerts (starts at ok)", #alerts == 1 and alerts[1] == "ok->failed")
	-- A real degradation alerts (2 ticks); recovery to ok is taken at once (a heartbeat, no alert).
	alerts, beats = run({ { "ok" }, { "degraded" }, { "degraded" }, { "ok" } })
	check("health watch: degraded held 2 ticks alerts; recovery heartbeats at once", #alerts == 1 and alerts[1] == "ok->degraded" and beats == 2)
	-- A switch between worse states needs its own 2 ticks; a different worse state resets the count.
	alerts = run({ { "degraded" }, { "failed" }, { "degraded" }, { "failed" }, { "failed" } })
	check("health watch: failed and degraded alternating: only a state that held 2 ticks alerts", #alerts == 1 and alerts[1] == "ok->failed")
	-- backup: taken at once, no health alert (it has its own backup_build alert).
	alerts, beats = run({ { "backup" }, { "ok" } })
	check("health watch: backup and back to ok: heartbeats, no health alert", #alerts == 0 and beats == 2)
	-- need = 1 is the old behaviour (minus the lock): an alert on the first tick.
	alerts = run({ { "failed" } }, 1)
	check("health watch: need 1 alerts on the first tick", #alerts == 1)
end

print(`fleet: {passed} passed, {failed} failed`)
process.exit(if failed == 0 then 0 else 1)
