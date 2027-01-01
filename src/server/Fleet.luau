--!nonstrict
-- 0.3.2 (user decision): the kernel sends this server's fleet data itself to the dev's fleet API, so it is live and
-- survives a broken (or missing) generation. Off unless the signed settings (0.3.8, Settings.luau; before: the
-- ConfigService key "TypeTorchFleet") hold `fleet` = { url = "https://...", token = "..." } (`typetorch fleet setup`;
-- taken on every new settings copy and every FLEET_SETTINGS_SECONDS; the token authorizes fleet
-- writes only and is never logged, printed or sent anywhere but the Authorization header). Studio sends nothing.
--
-- Requests (HttpService:RequestAsync, POST, JSON, `Authorization: Bearer <token>`); contract in plans/01 "Fleet API":
--   /v1/fleet/heartbeat  the fleet status { t, b, c?, a?, n, m, s, u, p, pv, x?, xh?, xd?, cv?, v, q, g, h, e?, sv = 2 } plus j = JobId
--                        and region? (0.5.8, game.ServerRegion); 0.6.0 (plans/37 v2, from the kernel's heartbeatExtra):
--                        rules (the effective rules, "dev" | "prod") and xr? (remote exec runs here, omitted while 0)
--                        (never `k`, the reserved access code), every FLEET_HEARTBEAT_SECONDS and right after a change
--   /v1/fleet/report     each deploy report { s, b, a, j, r, e?, d?, t, g, k, p }, at once
--   /v1/fleet/alert      { level = "critical" | "warning", code, message (<= 300 bytes), j, b, a, s, t, g, k }, at once
--   /v1/fleet/closing    the heartbeat body, from BindToClose (a clean close, not a lost server)
-- Nothing here ever blocks a swap: one sender thread, a bounded queue (reports, alerts), one coalesced heartbeat slot
-- (its body is built when it is sent, so it is always current), retries after FLEET_RETRY_DELAYS for no answer, 429 and
-- 5xx, and a FLEET_RATE_PER_MINUTE token bucket.
--
-- 0.3.9 (problem 23, "NetFail errors"): an unreachable API (a restarting or dead quick tunnel) no longer gets ~4 POSTs
-- per 30 s from every server in lockstep. Every wait is jittered (FLEET_JITTER); after a request's retries all failed
-- the sender backs off exponentially (FLEET_HEARTBEAT_SECONDS doubling up to FLEET_BACKOFF_MAX); a 401/403/404 holds it
-- off FLEET_AUTH_HOLD s; one success resets it. One warning line a minute at most, with the reason (NetFail: the
-- connection broke mid-request; DnsResolve / 530: a stale trycloudflare URL; 401/403: the wrong token), and one line
-- when it works again. Fleet.info() has `failures` (failed requests in a row) and `retryIn` (seconds, while waiting).
--
-- 0.4.0 (plans/21 C, one backend): the settings' `backend` = { url, key, analytics? } is read first (`fleet` = { url,
-- token } only while `backend` is missing; Fleet.info().source says which). The same URL and key serve the error
-- reports (Errors.luau, through Fleet.target()). Heartbeats carry the budget summary under `bu` (deps.heartbeatExtra).
--
-- 0.4.2: heartbeats also carry `pf` = { a, m, p } (TPS average and slowest second since the last heartbeat, physics FPS;
-- Budget.perfWindow through deps.heartbeatExtra). Fleet.heartbeat("seq") (the applied seq moved) is sent AHEAD of the
-- queued reports, so the backend's servers row has the new `q` before the deploy report that ends `deploy --wait`.
-- 0.5.0 (plans/25, remote debug): a heartbeat's reply is read: `{ ok, rd = 1 }` means the explorer watches this server,
-- and deps.onHeartbeatReply hands it to RemoteDebug.luau (which then polls for commands). Only heartbeat replies are
-- read, and only as JSON; anything else is ignored.
-- 0.5.7 (plans/34, live debug): when the running generation declared fleet columns, commands or streams
-- (api:debugDeclare, LiveDebug.luau), every heartbeat carries `xh` (their short hash) and `cv` (the column values, read
-- as the body is built: { <name> = string | number | bool | null }); `xd` (the declarations; not `x`, the A/B experiment flag) rides the first heartbeat,
-- the first after a change, and the next one after a reply asked (`xq = 1`). Fleet.heartbeat("columns") (the game's
-- values changed, the declarations changed, or `xq`) is coalesced: at most one per FLEET_COLUMNS_GAP s. The closing
-- request carries none of them.
-- 0.5.8: every heartbeat (and the closing request) carries `region` at the top level: the Roblox data center this
-- server runs in, game.ServerRegion (an uppercase 3-letter IATA airport code such as "IAD", "SYD", "LHR"; open-ended,
-- so not checked against a list). Read through deps.serverRegion in a pcall (an engine without the property must not
-- break a heartbeat), trimmed, sent only when it matches ^[A-Z]{3}$ (else the field is left out: "" in Studio, before
-- the engine filled it in, or on an older engine). Re-read on every heartbeat until a valid code was seen, then kept.
-- The backend prefers it over its IP geolocation of the heartbeat.

local Constants = require(game:GetService("ReplicatedStorage"):WaitForChild("TypeTorchKernelShared"):WaitForChild("Constants"))

local Fleet = {}

local deps = {
	http = nil, -- HttpService
	jobId = "",
	active = false, -- a live server (JobId, not Studio)
	-- () -> (ok, value, source, secretName?): ok = false until the settings were read; value = { url, key } or
	-- { url, token } (or JSON); source = "backend" | "fleet"; secretName (secrets store): the settings' `secrets` map
	-- names a Secrets Store entry for this key ("backend.key" / "fleet.token").
	readSettings = function()
		return false, nil, nil, nil
	end,
	-- Secrets store: (name) -> (Secret?, why?): HttpService:GetSecret in a pcall (the kernel caches it). nil: not usable.
	getSecret = function(_name)
		return nil, "no secrets store"
	end,
	status = function()
		return {}
	end,
	-- 0.4.0: () -> table?: extra heartbeat fields (the kernel adds the budget summary `bu`).
	heartbeatExtra = function()
		return nil
	end,
	-- 0.5.0: (reply: table) -> (): a heartbeat's decoded JSON reply (remote debug's `rd`; 0.5.7: live map's `lm`).
	onHeartbeatReply = function(_reply) end,
	-- 0.5.7: () -> (xh, xd)?: the running generation's declarations (LiveDebug.declarations).
	declarations = function()
		return nil, nil
	end,
	-- 0.5.7: () -> { [string]: any }?: the column values, Constants.FLEET_NULL for null (LiveDebug.columnValues; may
	-- yield briefly on this sender thread).
	columnValues = function()
		return nil
	end,
	-- 0.5.8: () -> any: game.ServerRegion (may error: an older engine without the property).
	serverRegion = function()
		return nil
	end,
	encode = nil, -- (table) -> string
	decode = nil, -- (string) -> any
	warn = warn,
	print = print,
}

-- "unknown" (the settings not read yet: keep the last good), "absent", "ok", "invalid".
local settingsState = "unknown"
local settings = nil -- { url, token, host }
local settingsError = nil
local settingsSource = nil -- 0.4.0: "backend" | "fleet" (the settings field the URL and key came from)
local settingsReadAt = -math.huge
-- Secrets store: [secret name] = os.clock() when the backend refused it (401/403) while an inline key was there: the
-- inline key is used instead for SECRET_REFUSED_HOLD seconds (a value mistyped in Creator Hub must not stop heartbeats).
local secretRefusedAt: { [string]: number } = {}
local SECRET_REFUSED_HOLD = 600

local queue = {} -- { path, body, attempts, nextAt }, oldest first
-- `urgent` (0.4.2): a "seq" heartbeat is due; it goes before the queue.
local heartbeat = { due = false, urgent = false, attempts = 0, nextAt = 0, lastAt = -math.huge, lastPlayersAt = -math.huge, columnsAt = nil :: number?, lastColumnsAt = -math.huge }
-- 0.5.7: the declarations' hash the backend got `xd` for (a heartbeat that carried it succeeded), and whether it asked
-- again (`xq`).
local declarationsSent: string? = nil
local declarationsAsked = false
local started = false
local regionCode: string? = nil -- 0.5.8: the first valid game.ServerRegion read (it never changes for a server)
local closed = false
local tokens, tokensAt = 10, os.clock()
local stats = { sent = 0, failed = 0, dropped = 0, lastOkAt = nil, lastError = nil, lastErrorAt = nil, lastStatus = nil, alerts = 0 }
local alertAt: { [string]: number } = {}
local warnedAt: { [string]: number } = {}
-- 0.3.9: the current outage: failed requests and failed cycles in a row, when the sender may try again, since when.
local outage = { failures = 0, cycles = 0, untilAt = 0, since = nil, reason = nil, loggedAt = -math.huge }

function Fleet.configure(overrides)
	for key, value in overrides do
		deps[key] = value
	end
end

-- No settings, or not a live server: nothing is queued or sent.
function Fleet.enabled(): boolean
	return deps.active and settingsState == "ok"
end

-- Things worth keeping while the settings aren't known yet (a boot report before the settings read lands).
local function accepting(): boolean
	return deps.active and not closed and (settingsState == "ok" or settingsState == "unknown")
end

local function warnOnce(kind: string, text: string)
	local now = os.clock()
	if warnedAt[kind] and now - warnedAt[kind] < 60 then
		return
	end
	warnedAt[kind] = now
	deps.warn(text)
end

-- `text` without the token, cut to `max` bytes.
local function scrub(text: any, max: number): string
	local value = tostring(text)
	local token = settings and settings.token
	if token and token ~= "" then
		local from = 1
		while true do
			local first, last = string.find(value, token, from, true)
			if not first then
				break
			end
			value = string.sub(value, 1, first - 1) .. "<token>" .. string.sub(value, last + 1)
			from = first + 7
		end
	end
	value = string.gsub(value, "%c", " ")
	return string.sub(value, 1, max)
end

-- Secrets store names: what Roblox accepts as a secret id (alphanumeric or underscore, 1-64, not starting with a digit).
local function secretName(name: any): string?
	if typeof(name) == "string" and #name <= 64 and string.match(name, "^[%a_][%w_]*$") then
		return name
	end
	return nil
end

-- { url, key } (0.4.0: settings.backend) or { url, token } (settings.fleet), as a table or a JSON string. The url must
-- be https (no trailing slash kept). The key is kept as `token` here.
-- Secrets store: with `nameOf` (the settings' `secrets` map names a Secrets Store entry for this key) the Secret is
-- preferred (`auth` = Secret "Bearer <value>", `via` = "secret"; the value is never in Luau memory, so it can't leak
-- into a log); else, or when the store has no usable entry, the inline key (`via` = "inline"). Returns
-- (settings?, why?, secretProblem?): secretProblem = the named secret wasn't usable (the inline key was used instead).
local function parseSettings(value, nameOf: any?): (any?, string?, string?)
	if typeof(value) == "string" and deps.decode then
		local ok, decoded = pcall(deps.decode, value)
		value = if ok then decoded else nil
	end
	if typeof(value) ~= "table" then
		return nil, "not a { url, key } table"
	end
	local url = value.url
	local token = if value.key ~= nil then value.key else value.token
	if typeof(url) ~= "string" or #url > 300 or not string.match(url, "^https://[%w%.%-]+[%w:%-%./_]*$") then
		return nil, "url must be https://host[/path]"
	end
	local inlineOk = typeof(token) == "string" and #token >= 8 and #token <= 1000 and not string.find(token, "[%c%s]")
	local name = secretName(nameOf)
	local auth, via, problem = nil, nil, nil
	if nameOf ~= nil and not name then
		problem = "the secret name isn't valid (letters, digits, _; 1-64; not starting with a digit)"
	elseif name and inlineOk and secretRefusedAt[name] and os.clock() - secretRefusedAt[name] < SECRET_REFUSED_HOLD then
		problem = "the backend refused it (401/403): a wrong value in the Secrets Store?"
	elseif name then
		local ok, secret, why = pcall(deps.getSecret, name)
		if ok and secret ~= nil then
			local prefixedOk, prefixed = pcall(function()
				return secret:AddPrefix("Bearer ")
			end)
			if prefixedOk and prefixed ~= nil then
				auth, via = prefixed, "secret"
			else
				problem = "AddPrefix failed"
			end
		else
			problem = if ok then tostring(why or "not found") else "the lookup failed"
		end
	end
	if not auth then
		if not inlineOk then
			if name then
				return nil, `the secret "{name}" isn't usable ({string.sub(problem or "?", 1, 120)}) and there is no inline key`, problem
			end
			return nil, "the key must be 8-1000 visible characters"
		end
		auth, via = "Bearer " .. token, "inline"
	end
	url = string.gsub(url, "/+$", "")
	return {
		url = url,
		-- The inline key, when there is one (kept for scrubbing even when the Secret is used); nil with a secret only.
		token = if inlineOk then token else nil,
		auth = auth, -- the Authorization header value: a string, or a Secret
		via = via, -- "secret" | "inline"
		secret = name,
		host = string.match(url, "^https://([^/]+)"),
	}, nil, problem
end

-- Takes the settings' `backend` (0.4.0; else `fleet`) from the kernel's copy in memory (no web call). Not read yet:
-- keep the last good ones.
function Fleet.refreshSettings()
	if not deps.active then
		return
	end
	settingsReadAt = os.clock()
	local ok, value, source, nameOf = deps.readSettings()
	source = if source == "fleet" then "fleet" else "backend"
	if not ok then
		return
	end
	if value == nil then
		if settingsState ~= "absent" then
			settingsState, settings, settingsError, settingsSource = "absent", nil, nil, nil
			table.clear(queue)
			heartbeat.due = false
		end
		return
	end
	local parsed, why, secretProblem = parseSettings(value, nameOf)
	if secretProblem and parsed then
		warnOnce(`secret {tostring(nameOf)}`, `[TypeTorch] backend key: the secret "{tostring(secretName(nameOf) or "?")}" isn't usable ({string.sub(secretProblem, 1, 120)}); using the inline key from settings.{source}`)
	end
	if not parsed then
		if settingsState ~= "invalid" then
			warnOnce("settings", `[TypeTorch] backend settings (settings.{source}) ignored: {why}`)
		end
		settingsState, settings, settingsError, settingsSource = "invalid", nil, why, source
		table.clear(queue)
		heartbeat.due = false
		return
	end
	local first = settingsState ~= "ok" or settingsSource ~= source or (settings and settings.host) ~= parsed.host
	local keyMoved = settings ~= nil and (settings.via ~= parsed.via or settings.secret ~= parsed.secret)
	settingsState, settings, settingsError, settingsSource = "ok", parsed, nil, source
	if first or keyMoved then
		local from = if parsed.via == "secret" then `secret {parsed.secret}` else "inline key"
		deps.print(`[TypeTorch] backend: {parsed.host} (settings.{source}, {from})`)
	end
	if first then
		heartbeat.due = true
		declarationsSent = nil -- 0.5.7: a new backend gets the declarations again
	end
end

-- Takes one request from the rate bucket, or says when one is free.
local function takeToken(): (boolean, number)
	local now = os.clock()
	local rate = Constants.FLEET_RATE_PER_MINUTE / 60
	tokens = math.min(10, tokens + (now - tokensAt) * rate)
	tokensAt = now
	if tokens >= 1 then
		tokens -= 1
		return true, 0
	end
	return false, (1 - tokens) / rate
end

-- 0.3.9: `seconds` +-FLEET_JITTER, so servers that failed together don't retry together.
local function jittered(seconds: number): number
	local spread = Constants.FLEET_JITTER or 0.25
	return seconds * (1 - spread + 2 * spread * math.random())
end

-- 0.3.9: what a failure means, in words a person can act on.
local function hintFor(code: number?, errorText: string?): string
	local text = errorText or ""
	if code == 401 or code == 403 then
		if settings and settings.via == "secret" then
			return `the key in secret {settings.secret} is wrong (its value in the Secrets Store, Creator Hub; or its domain doesn't cover {settings.host})`
		end
		return if settingsSource == "fleet" then "the fleet token is wrong (settings.fleet.token: run typetorch backend setup)" else "the backend key is wrong (settings.backend.key: run typetorch backend setup)"
	elseif code == 404 then
		return `no fleet API at this URL (check settings.{settingsSource or "backend"}.url: typetorch backend setup)`
	elseif code == 530 or string.find(text, "DnsResolve", 1, true) then
		return "the host doesn't resolve: a stale trycloudflare URL? (restart the backend, then typetorch backend setup)"
	elseif string.find(text, "NetFail", 1, true) then
		return "the connection broke mid-request (a restarting quick tunnel?)"
	elseif code == 429 then
		return "the fleet API rate-limits this server"
	elseif typeof(code) == "number" and code >= 500 then
		return "the fleet API failed"
	elseif typeof(code) == "number" then
		return "the fleet API refused the request"
	end
	return "no answer"
end

-- 0.3.9: one warning line per FLEET_LOG_GAP s at most.
local function outageLine(text: string)
	local now = os.clock()
	if now - outage.loggedAt < (Constants.FLEET_LOG_GAP or 60) then
		return
	end
	outage.loggedAt = now
	deps.warn(text)
end

-- 0.3.9: a request answered: an outage (if any) is over.
local function noteSuccess()
	if outage.failures > 0 then
		local seconds = if outage.since then math.floor(os.clock() - outage.since + 0.5) else 0
		deps.print(`[TypeTorch] fleet API: heartbeats work again (after {outage.failures} failed request(s) in {seconds} s)`)
	end
	outage.failures, outage.cycles, outage.untilAt, outage.since, outage.reason = 0, 0, 0, nil, nil
end

-- 0.3.9: a request failed (each try counts).
local function noteFailure(reason: string)
	outage.failures += 1
	outage.since = outage.since or os.clock()
	outage.reason = reason
end

-- 0.3.9: a request and all its retries failed (or a 401/403/404, `hold`): nothing is sent until the backoff ends.
local function noteFailedCycle(code: number?, errorText: string?)
	local hold = code == 401 or code == 403 or code == 404
	-- Secrets store: the backend refused the Secret while the record still has the inline key: use that at once.
	if (code == 401 or code == 403) and settings and settings.via == "secret" and settings.secret and typeof(settings.token) == "string" then
		secretRefusedAt[settings.secret] = os.clock()
		deps.warn(`[TypeTorch] fleet API {settings.host} refused the key from secret {settings.secret} ({code}): its value in the Secrets Store is wrong? Using the inline key for {SECRET_REFUSED_HOLD // 60} min`)
		settings.auth, settings.via = "Bearer " .. settings.token, "inline"
		return
	end
	local host = if settings then settings.host else "?"
	if typeof(code) == "number" and code >= 400 and code < 500 and not hold and code ~= 429 then
		-- Another 4xx (a body the API refused): the API is up, so no backoff; the request was dropped.
		outageLine(`[TypeTorch] fleet API {host} answered {code}: {hintFor(code, errorText)}; that request was dropped`)
		return
	end
	outage.cycles += 1
	local wait = if hold
		then jittered(Constants.FLEET_AUTH_HOLD or 300)
		else jittered(math.min(Constants.FLEET_BACKOFF_MAX or 300, Constants.FLEET_HEARTBEAT_SECONDS * 2 ^ (outage.cycles - 1)))
	outage.untilAt = os.clock() + wait
	outageLine(`[TypeTorch] fleet API {host} {if hold then "refused" else "unreachable"} ({outage.reason or "?"}): {hintFor(code, errorText)}; {outage.failures} failed request(s) in a row, next try in {math.ceil(wait)} s`)
end

-- One POST (yields). Returns (ok, retry, code?, errorText?, responseBody?): retry = worth trying again (no answer, 429,
-- 5xx); responseBody (0.5.0) only on success.
local function post(path: string, body): (boolean, boolean, number?, string?, string?)
	local current = settings
	if not current then
		return false, false
	end
	local encodedOk, encoded = pcall(deps.encode, body)
	if not encodedOk then
		stats.dropped += 1
		warnOnce("encode", `[TypeTorch] fleet {path}: the body can't be encoded: {scrub(encoded, 200)}`)
		return false, false
	end
	if typeof(body) == "table" and typeof(body.cv) == "table" then
		-- 0.5.7: a failed column getter is JSON null (a Luau table can't hold nil).
		encoded = string.gsub(encoded, '"' .. Constants.FLEET_NULL .. '"', "null")
	end
	local ok, response = pcall(deps.http.RequestAsync, deps.http, {
		Url = current.url .. path,
		Method = "POST",
		Headers = { ["Content-Type"] = "application/json", ["Authorization"] = current.auth },
		Body = encoded,
	})
	if ok and typeof(response) == "table" and response.Success == true then
		stats.sent += 1
		stats.lastOkAt = os.time()
		stats.lastStatus = response.StatusCode
		noteSuccess()
		return true, false, nil, nil, if typeof(response.Body) == "string" then response.Body else nil
	end
	stats.failed += 1
	stats.lastErrorAt = os.time()
	if not ok then
		stats.lastError = scrub(response, 200)
		stats.lastStatus = nil
		noteFailure(stats.lastError)
		return false, true, nil, stats.lastError
	end
	local code = if typeof(response) == "table" then response.StatusCode else nil
	stats.lastStatus = code
	stats.lastError = `HTTP {tostring(code)}`
	noteFailure(`{path}: HTTP {tostring(code)}`)
	local retry = code == 429 or (typeof(code) == "number" and code >= 500)
	return false, retry, if typeof(code) == "number" then code else nil, stats.lastError
end

-- 0.5.8: a game.ServerRegion value as the heartbeat's `region`: trimmed, and only an uppercase 3-letter code; else nil.
function Fleet.regionCode(raw: any): string?
	if typeof(raw) ~= "string" or #raw > 64 then
		return nil
	end
	local trimmed = string.match(raw, "^%s*(.-)%s*$")
	if trimmed and string.match(trimmed, "^[A-Z][A-Z][A-Z]$") then
		return trimmed
	end
	return nil
end

-- 0.5.8: this server's region code, or nil (read again next time until one is valid).
local function serverRegion(): string?
	if regionCode == nil then
		local ok, raw = pcall(deps.serverRegion)
		if ok then
			regionCode = Fleet.regionCode(raw)
		end
	end
	return regionCode
end

-- The heartbeat body: the fleet status without `k` (a reserved server's access code stays in the universe), plus j.
-- 0.5.7: plus the live debug fields (xh, xd?, cv?) unless `closing`.
local function heartbeatBody(closing: boolean?)
	local ok, status = pcall(deps.status)
	local body = if ok and typeof(status) == "table" then table.clone(status) else { sv = 2 }
	body.k = nil
	body.j = deps.jobId
	body.region = serverRegion() -- 0.5.8: nil (left out) until game.ServerRegion holds a valid code
	-- 0.4.0: the budget summary (`bu`) and anything else the kernel adds; only on what goes to the backend (the roll
	-- call and the analytics engine use api:fleetStatus() without it).
	local extraOk, extra = pcall(deps.heartbeatExtra)
	if extraOk and typeof(extra) == "table" then
		for key, value in extra do
			if body[key] == nil then
				body[key] = value
			end
		end
	end
	if not closing then
		local declaredOk, hash, x = pcall(deps.declarations)
		if declaredOk and typeof(hash) == "string" and typeof(x) == "table" then
			body.xh = hash
			if hash ~= declarationsSent or declarationsAsked then
				body.xd = x
			end
			local valuesOk, values = pcall(deps.columnValues)
			if valuesOk and typeof(values) == "table" and next(values) ~= nil then
				body.cv = values
			end
		end
	end
	return body
end

local function enqueue(path: string, body)
	if not accepting() then
		return
	end
	table.insert(queue, { path = path, body = body, attempts = 0, nextAt = 0 })
	while #queue > Constants.FLEET_QUEUE_MAX do
		table.remove(queue, 1)
		stats.dropped += 1
	end
end

-- One step of the sender: the first due queued request (reports and alerts first), else a due heartbeat; 0.4.2: an
-- urgent ("seq") heartbeat goes before the queue. Returns whether it sent (or tried) something.
local function step(): boolean
	if not Fleet.enabled() then
		return false
	end
	local now = os.clock()
	if now < outage.untilAt then
		return false -- 0.3.9: backing off (an outage) or held off (a 401/403/404)
	end
	local index = nil
	for position, item in queue do
		if item.nextAt <= now then
			index = position
			break
		end
	end
	local periodic = now - heartbeat.lastAt >= Constants.FLEET_HEARTBEAT_SECONDS
	local columnsDue = heartbeat.columnsAt ~= nil and now >= heartbeat.columnsAt -- 0.5.7
	local heartbeatReady = (heartbeat.due or periodic or columnsDue) and heartbeat.nextAt <= now
	if not index and not heartbeatReady then
		return false
	end
	local free = takeToken()
	if not free then
		return false
	end
	if index and not (heartbeat.urgent and heartbeatReady) then
		local item = queue[index]
		local ok, retry, code, errorText = post(item.path, item.body)
		local still = table.find(queue, item)
		if ok or not retry or item.attempts >= #Constants.FLEET_RETRY_DELAYS then
			if still then
				table.remove(queue, still)
			end
			if not ok then
				stats.dropped += 1
				noteFailedCycle(code, errorText) -- 0.3.9
			end
		else
			item.attempts += 1
			item.nextAt = os.clock() + jittered(Constants.FLEET_RETRY_DELAYS[item.attempts])
		end
		return true
	end
	heartbeat.due, heartbeat.urgent = false, false
	heartbeat.lastAt = now
	if heartbeat.columnsAt ~= nil then
		-- 0.5.7: this heartbeat carries the current values (and declarations): a pending "columns" one is done.
		if columnsDue then
			heartbeat.lastColumnsAt = now
		end
		heartbeat.columnsAt = nil
	end
	local body = heartbeatBody()
	local ok, retry, code, errorText, reply = post("/v1/fleet/heartbeat", body)
	if ok and body.xd ~= nil then
		declarationsSent, declarationsAsked = body.xh, false
	end
	if ok and reply and #reply > 0 and #reply < 4096 and deps.decode then
		-- 0.5.0: the reply may ask for a remote debug session (`rd`); a bad reply is ignored.
		local decodedOk, decoded = pcall(deps.decode, reply)
		if decodedOk and typeof(decoded) == "table" then
			-- 0.5.7: the backend doesn't hold this job's declarations (`xq`): the next heartbeat carries `xd`, soon.
			if (decoded.xq == 1 or decoded.xq == true) and body.xh ~= nil then
				declarationsAsked = true
				Fleet.heartbeat("columns")
			end
			pcall(deps.onHeartbeatReply, decoded)
		end
	end
	if ok or not retry or heartbeat.attempts >= #Constants.FLEET_RETRY_DELAYS then
		heartbeat.attempts, heartbeat.nextAt = 0, 0
		if not ok then
			noteFailedCycle(code, errorText) -- 0.3.9: back off (or hold off) before the next one
		end
	else
		heartbeat.attempts += 1
		heartbeat.nextAt = os.clock() + jittered(Constants.FLEET_RETRY_DELAYS[heartbeat.attempts])
		heartbeat.due = true
	end
	return true
end

-- The sender thread: settings, heartbeats and the queue. Started once at boot.
function Fleet.start()
	if started or not deps.active then
		return
	end
	started = true
	Fleet.refreshSettings()
	task.spawn(function()
		while not closed do
			if os.clock() - settingsReadAt >= Constants.FLEET_SETTINGS_SECONDS or settingsState == "unknown" and os.clock() - settingsReadAt >= 5 then
				Fleet.refreshSettings()
			end
			if not step() then
				task.wait(0.25)
			end
		end
	end)
end

-- A heartbeat now (coalesced). `reason` "players": at most once per FLEET_PLAYERS_GAP seconds; "seq" (0.4.2: the
-- applied seq moved): ahead of the queued reports; "columns" (0.5.7: the game's column values or declarations changed,
-- or a reply's `xq`): at most once per FLEET_COLUMNS_GAP seconds, deferred (not dropped) inside the gap.
function Fleet.heartbeat(reason: string?)
	if not accepting() then
		return
	end
	if reason == "columns" then
		local at = math.max(os.clock(), heartbeat.lastColumnsAt + (Constants.FLEET_COLUMNS_GAP or 10))
		if heartbeat.columnsAt == nil or at < heartbeat.columnsAt then
			heartbeat.columnsAt = at
		end
		return
	end
	if reason == "players" then
		local now = os.clock()
		if now - heartbeat.lastPlayersAt < Constants.FLEET_PLAYERS_GAP then
			return
		end
		heartbeat.lastPlayersAt = now
	end
	heartbeat.due = true
	if reason == "seq" then
		heartbeat.urgent = true
	end
end

function Fleet.report(report)
	if typeof(report) == "table" then
		enqueue("/v1/fleet/report", table.clone(report))
	end
end

-- `level`: "critical", "warning" or (0.3.4) "info". `fields` = { s?, a?, b?, g? } (the kernel fills them). One alert per code per FLEET_ALERT_GAP seconds
-- (error_spike: FLEET_SPIKE_GAP), so a flood (forged messages, a crash loop) can't flood the API. `force` (0.3.3): no gap,
-- for alerts a person caused on purpose (branch_switch, build_load; the kernel limits those requests itself).
-- 0.5.2: an alert's `d` (details): one flat level of string / number / boolean values, strings scrubbed and clipped,
-- at most 16 keys; anything else is left out.
local function scrubDetails(details): { [string]: any }?
	if typeof(details) ~= "table" then
		return nil
	end
	local out, count = {}, 0
	for key, value in details do
		if typeof(key) == "string" and count < 16 then
			local kind = typeof(value)
			if kind == "string" then
				out[string.sub(key, 1, 32)] = scrub(value, 1000)
				count += 1
			elseif (kind == "number" and value == value and math.abs(value) ~= math.huge) or kind == "boolean" then
				out[string.sub(key, 1, 32)] = value
				count += 1
			end
		end
	end
	return if count > 0 then out else nil
end

function Fleet.alert(level: string, code: string, message: string, fields, force: boolean?)
	if not accepting() or (level ~= "critical" and level ~= "warning" and level ~= "info") then
		return
	end
	local now = os.clock()
	local gap = if code == "error_spike" then Constants.FLEET_SPIKE_GAP else Constants.FLEET_ALERT_GAP
	if not force and alertAt[code] and now - alertAt[code] < gap then
		return
	end
	alertAt[code] = now
	stats.alerts += 1
	fields = fields or {}
	enqueue("/v1/fleet/alert", {
		level = level,
		code = code,
		message = scrub(message, 300),
		j = deps.jobId,
		b = fields.b,
		a = fields.a,
		s = fields.s,
		t = os.time(),
		g = fields.g,
		k = Constants.KERNEL_VERSION,
		d = scrubDetails(fields.d),
	})
	heartbeat.due = true
end

-- 0.5.7: the kernel's health watch (Kernel.server.luau's fleet loop), pure so test-fleet.luau checks it. `tick(health,
-- settling)` once per FLEET_WATCH_SECONDS: `settling` = a swap or a last-known-good restore holds the swap lock (no
-- generation runs for a moment then, so the tick doesn't count). A better state (ok, backup) is taken at once; a worse
-- one only after it held `need` ticks in a row (a one-tick blip never alerts). Returns `changed` (send a heartbeat) and
-- the state it changed from when that change should alert (degraded / failed / unverified), else nil. Starts at "ok":
-- a server that never mounts anything still alerts (health ok -> failed), `need` ticks after the boot settled.
function Fleet.healthWatch(need: number?)
	local required = math.max(1, need or Constants.HEALTH_ALERT_TICKS)
	local watch = { last = "ok", pending = nil :: string?, ticks = 0 }
	function watch.tick(health: string, settling: boolean?): (boolean, string?)
		if settling or health == watch.last then
			watch.pending, watch.ticks = nil, 0
			return false, nil
		end
		local from = watch.last
		if health == "ok" or health == "backup" then -- (0.3.6: the backup has its own alert, backup_build)
			watch.last, watch.pending, watch.ticks = health, nil, 0
			return true, nil
		end
		if watch.pending == health then
			watch.ticks += 1
		else
			watch.pending, watch.ticks = health, 1
		end
		if watch.ticks < required then
			return false, nil
		end
		watch.last, watch.pending, watch.ticks = health, nil, 0
		return true, from
	end
	return watch
end

-- BindToClose: no more queueing; the closing request goes out now (yields up to `deadline` seconds, one retry).
function Fleet.closing(deadline: number?)
	if not Fleet.enabled() or closed then
		closed = true
		return
	end
	closed = true
	local stop = os.clock() + (deadline or 3)
	local body = heartbeatBody(true)
	body.closing = true
	local ok, retry = post("/v1/fleet/closing", body)
	if not ok and retry and os.clock() + 1 < stop then
		task.wait(1)
		post("/v1/fleet/closing", body)
	end
end

-- For status().fleet: never the token (the host only).
function Fleet.info()
	return {
		enabled = Fleet.enabled(),
		settings = settingsState,
		settingsError = settingsError,
		host = settings and settings.host,
		queued = #queue,
		sent = stats.sent,
		failed = stats.failed,
		dropped = stats.dropped,
		alerts = stats.alerts,
		lastOkAt = stats.lastOkAt,
		lastError = stats.lastError,
		lastErrorAt = stats.lastErrorAt,
		lastStatus = stats.lastStatus,
		-- 0.3.9: failed requests in a row (0 once one works), and the seconds until the next try while backing off.
		failures = outage.failures,
		retryIn = if outage.untilAt > os.clock() then math.ceil(outage.untilAt - os.clock()) else nil,
		-- 0.4.0: "backend" | "fleet": the settings field the URL and key came from (nil without settings).
		source = settingsSource,
		-- 0.5.7: the declarations' hash the backend acknowledged (nil: none declared, or not sent yet).
		declarationsSent = declarationsSent,
		-- 0.5.8: the `region` heartbeats carry (game.ServerRegion), nil while unknown.
		region = regionCode,
		-- Secrets store: where the key came from ("secret" | "inline", nil without settings) and the secret's name. Never
		-- the value.
		keyFrom = settings and settings.via,
		keySecret = settings and settings.secret,
	}
end

-- 0.4.0: the backend's { url, token (the inline key, nil with a Secret only), auth (the Authorization value: a string or
-- a Secret; secrets store), host } for the other senders (Errors.luau), or nil (no usable settings,
-- or not a live server). Never logged.
function Fleet.target()
	if not Fleet.enabled() or not settings then
		return nil
	end
	return settings
end

return Fleet
