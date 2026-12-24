--!nonstrict
-- The kernel side of the generation contract (server). Each cloned Entry script calls `forEntry(script)` and passes
-- the result to the payload's `Server.boot.boot(kernel)`. The TypeScript view of this object is
-- `ServerKernel` in @typetorch/framework (src/kernel.ts); keep them in sync and bump KERNEL_API on breaking changes.
-- Methods use `:` because roblox-ts calls interface methods with `:`.

local Api = {}

local persistStore: { [string]: any } = {}
local entries: { [Script]: any } = {}
-- 0.3.8: detached jobs (api:runDetached): counters and the running ones ({ generation name, started }), server-wide.
local detached = { running = 0, started = 0, finished = 0, failed = 0, slow = 0, nextId = 0, jobs = {}, lastError = nil }
local services = nil -- set by the kernel: { Access, Transport, Logs, status, branchList, artifacts, reload, rollback,
-- switchBranch, pinArtifact, newServer, reserveServer (0.5.9), requestReload, unpin, experiment, KERNEL_BUILD, keys, reportError, fleetStatus,
-- addReportListener, deployReports, accessCode }. 0.3.2: reload, rollback, switchBranch, pinArtifact and unpin run
-- on a kernel thread (the caller waits).

function Api.init(kernelServices)
	services = kernelServices
end

function Api.register(entry: Script, generation)
	entries[entry] = generation
end

function Api.unregister(entry: Script)
	entries[entry] = nil
end

-- 0.5.0 (remote debug): the raw persist value under `key`, for the kernel itself (RemoteDebug collects the remote-claude
-- store's tokens to scrub them from answers). Not on the generation API.
function Api.persistPeek(key: string)
	return persistStore[key]
end

-- 0.5.11 (swap rehearsal): sets the raw persist value under `key`, for the kernel's rehearsal hook only (it puts a known
-- value in the store before a rehearsed swap and reads it back after). Not on the generation API.
function Api.persistPoke(key: string, value: any)
	persistStore[key] = value
end

-- 0.5.13 (twin): the persist store's keys (sorted), for the kernel's twin capture and restore only.
function Api.persistKeys(): { string }
	local keys = {}
	for key in persistStore do
		table.insert(keys, key)
	end
	table.sort(keys)
	return keys
end

-- 0.3.8: runs fn() on a KERNEL thread (services.onKernel), so stopping or hard-stopping `generation` never kills it:
-- the fix for a library call (a ProfileStore load, save or release) that a swap's hard stop would cut off halfway.
-- The job keeps the old generation's closures alive until it ends. done(ok, result) runs on the kernel thread, only
-- while `generation` is still registered (a result for a stopped generation is dropped: the job writes what must
-- survive into persist itself). Errors go to the log ring (never to the generation's health). Returns the job's id.
function Api.runDetached(generation, fn, done)
	if typeof(fn) ~= "function" then
		error("runDetached: pass a function", 3)
	end
	if detached.running >= services.Constants.DETACHED_MAX then
		error(`runDetached: {detached.running} detached jobs already run on this server (the cap is {services.Constants.DETACHED_MAX}); wait for some to finish`, 3)
	end
	detached.running += 1
	detached.started += 1
	detached.nextId += 1
	local id = detached.nextId
	local job = { generation = generation.name, started = os.clock() }
	detached.jobs[id] = job
	services.onKernel(function()
		task.delay(services.Constants.DETACHED_SLOW, function()
			if detached.jobs[id] == job then
				detached.slow += 1
				warn(`[TypeTorch] detached job #{id} of {job.generation} still runs after {services.Constants.DETACHED_SLOW} s`)
			end
		end)
		local result = table.pack(pcall(fn))
		detached.jobs[id] = nil
		detached.running -= 1
		detached.finished += 1
		if not result[1] then
			detached.failed += 1
			local text = string.sub(tostring(result[2]), 1, 500)
			detached.lastError = { generation = job.generation, error = text, at = os.time() }
			services.logError(`[TypeTorch] detached job #{id} of {job.generation} failed: {text}`)
		end
		if typeof(done) == "function" and generation.entry and entries[generation.entry] == generation then
			local ok, err = pcall(done, result[1], result[2])
			if not ok then
				warn(`[TypeTorch] detached job #{id}: its callback threw: {err}`)
			end
		end
	end)
	return id
end

-- 0.3.8: { running, started, finished, failed, slow, max, oldest? (seconds the longest running job has run),
-- lastError? { generation, error, at } } (status().detached).
function Api.detachedStatus()
	local oldest = nil
	for _, job in detached.jobs do
		local age = os.clock() - job.started
		if oldest == nil or age > oldest then
			oldest = age
		end
	end
	return {
		running = detached.running,
		started = detached.started,
		finished = detached.finished,
		failed = detached.failed,
		slow = detached.slow,
		max = services.Constants.DETACHED_MAX,
		oldest = if oldest then math.floor(oldest) else nil,
		lastError = if detached.lastError then table.clone(detached.lastError) else nil,
	}
end

function Api.forEntry(entry: Script)
	local generation = entries[entry]
	assert(generation, "Entry was not registered by the kernel")
	local api = {
		kernelApi = services.KERNEL_API,
		kernelVersion = services.KERNEL_VERSION,
		-- 0.3 (P-V1): the kernel build (short commit, "*" = dirty) stamped by `typetorch kernel deploy`, or nil.
		kernelBuild = services.KERNEL_BUILD,
		artifact = table.clone(generation.artifact),
		generation = generation.number,
		branch = generation.branch,
		-- 0.3.9: `channel` keeps the RULES this server applies (older frameworks gate their devtools on it); `rules` says so
		-- by name, and `branchChannel` is what the branch is (prod: the default branch or one configured prod; else dev).
		channel = generation.rules or generation.channel,
		rules = generation.rules or generation.channel,
		branchChannel = generation.branchChannel,
		serverType = services.serverType(),
		-- 0.2.2: { kind, reason, requestedBy?, previous?, branchChanged, startedAt, loadSeconds, stopSeconds?,
		-- swapSeconds? }. The kernel's own table: it adds swapSeconds once the swap finished.
		start = generation.start,
	}

	-- State that survives swaps. Plain data or kernel-owned handles only.
	function api:persist(key: string, init: () -> any)
		local value = persistStore[key]
		if value == nil then
			value = init()
			persistStore[key] = value
		end
		return value
	end

	-- Access (plans/10).
	function api:isDev(player: Player): boolean
		return services.Access.isDev(player)
	end
	function api:devInfo(player: Player)
		local dev, reason, role = services.Access.check(player)
		return { dev = dev, reason = reason, role = role }
	end

	-- Transport: only the running generation's handler receives messages.
	function api:onMessage(fn)
		-- 0.3.2 (P-N1): with the payload's ProtocolHash, clients still tagging an older artifact of the same protocol
		-- reach this handler too.
		services.Transport.attach(generation.artifact.id, fn, generation.artifact.protocolHash)
	end
	function api:send(player: Player, channel: string, ...)
		services.Transport.send(player, channel, ...)
	end
	function api:broadcast(channel: string, ...)
		services.Transport.broadcast(channel, ...)
	end
	function api:sendUnreliable(player: Player, channel: string, ...)
		services.Transport.sendUnreliable(player, channel, ...)
	end
	function api:broadcastUnreliable(channel: string, ...)
		services.Transport.broadcastUnreliable(channel, ...)
	end

	-- Status and control (dev menu). Control calls take the acting player and re-check permissions in the kernel.
	function api:status()
		return services.status()
	end
	function api:logs(since: number?, limit: number?)
		return services.Logs.since(since, limit)
	end
	function api:branches()
		return services.branchList()
	end
	function api:reload(player: Player)
		return services.reload(player)
	end
	function api:rollback(player: Player)
		return services.rollback(player)
	end
	function api:switchBranch(player: Player, branch: string)
		return services.switchBranch(player, branch)
	end
	-- Kernel 0.2.0+ (additive; the framework feature-detects them, KERNEL_API stays 1).
	function api:artifacts()
		return services.artifacts()
	end
	-- 0.2.3: `options` = { experiment = true } pins as an A/B experiment (owner only; any channel, public servers
	-- too). Only `experiment` is read: who asked is always `player` here.
	function api:pinArtifact(player: Player, assetId: number, options: any?)
		local experiment = typeof(options) == "table" and options.experiment == true
		if not experiment then
			return services.pinArtifact(player, assetId)
		end
		if typeof(player) ~= "Instance" or not player:IsA("Player") then
			return { ok = false, error = "bad player" }
		end
		return services.pinArtifact(player, assetId, { experiment = true })
	end
	-- `assetId` (0.2.0+): the reserved server boots pinned to that known artifact.
	function api:newServer(player: Player, branch: string, assetId: number?)
		return services.newServer(player, branch, assetId)
	end

	-- Kernel 0.2.2+ (additive). One handler each per generation; the framework installs them and fans out.
	-- Whether this generation is pinned now (a pin on the running artifact sets it without a swap).
	function api:pinned(): boolean
		return generation.pinned == true
	end
	-- fn({reason, branch, artifactId?, commit?, eta, cancelled?}): a swap is coming in about `eta` s, or was called off.
	function api:onPending(fn)
		generation.pendingHandler = fn
	end
	-- fn(player, {dev, reason, role}) when a player's dev decision changes after the first one (revoked, new member).
	function api:onDevChanged(fn)
		generation.devHandler = fn
	end
	-- Reload this server to its branch head: the owner only (checked by the kernel). Returns at once
	-- ({ok, queued}); the swap runs on a kernel thread, so it survives this generation's hard stop.
	function api:requestReload(player: Player)
		return services.requestReload(player)
	end

	-- Kernel 0.2.3+ (additive): A/B experiments.
	-- The running experiment pin ({ artifactId, assetId, by, since }) or nil. Its presence marks a 0.2.3 kernel.
	function api:experiment()
		return services.experiment()
	end
	-- Ends this server's experiment (back to the branch head). The owner on public servers, devs elsewhere.
	function api:unpin(player: Player)
		if typeof(player) ~= "Instance" or not player:IsA("Player") then
			return { ok = false, error = "bad player" }
		end
		return services.unpin(player)
	end

	-- Kernel 0.3+ (additive): signed prod deploys.
	-- The trust state, for devs only (the framework checks the asking player): { keyAssetId, loaded, mode = "key asset" |
	-- "fallback only" | "none", version, loadedAt, lastReadOk, lastError, lastErrorAt, reads, configError,
	-- publicKeys = { { key, fingerprint, revoked? } }, revokedKeys = { { key, fingerprint } }, trusted, invalid?,
	-- fallback = { key, fingerprint, revoked }?, lastHintAt, lastChange = { at, reason, hinted, version,
	-- previousVersion, added, removed, revokedAdded, revokedRemoved, before, after }?, changes, signedOnly,
	-- rejected = { total, byKind, last }, refusals }. Its presence marks a 0.3 kernel. Public keys aren't secret.
	function api:keys()
		return services.keys()
	end

	-- Kernel 0.3.2+ (additive): bad deploys are safe.
	-- The framework reports a failed lifecycle hook: { kind = "onStart" | "onPlayerAdded" | ..., module, message }. A
	-- failed onStart within the health window rolls this generation back; other kinds count as one error each. The
	-- kernel prints it (as an error line from its own thread). Returns whether it was taken (false once this
	-- generation is stopping). Its presence marks a 0.3.2 kernel.
	function api:reportError(info)
		return services.reportError(generation, info)
	end
	-- fn() runs from the kernel's BindToClose (server shutdown) while this generation is the running one, for at most
	-- CLOSE_DEADLINE seconds. One handler per generation; the framework installs it.
	function api:onClose(fn)
		generation.closeHandler = if typeof(fn) == "function" then fn else nil
	end
	-- Kernel 0.5.14 (additive; plans/01 "Soft shutdown"): the game's session state across an owner-approved soft shutdown
	-- (old servers move their players into new public servers after a kernel deploy). `handlers` = { save = fn(player)
	-- -> value (anything SerializationService:SerializeValue takes; nil = nothing to carry; at most SS_SAVE_TIMEOUT s),
	-- restore = fn(player, value) (on the server the player lands on, once this generation runs), notice =
	-- fn(seconds) (optional: the server starts moving everyone in `seconds`) }. One set per generation; nil removes it.
	-- Without handlers players still move, without state. Its presence marks a 0.5.14 kernel.
	function api:onSoftShutdown(handlers)
		if handlers ~= nil and typeof(handlers) ~= "table" then
			error("onSoftShutdown: pass { save = fn, restore = fn, notice = fn? } or nil", 2)
		end
		local clean = nil
		if handlers then
			clean = {}
			for _, name in { "save", "restore", "notice" } do
				if typeof(handlers[name]) == "function" then
					clean[name] = handlers[name]
				end
			end
		end
		services.setSoftHandlers(generation, clean)
	end
	-- This server's fleet status: { t, b, c?, a?, n, m, s, u, p, pv, k?, x?, v, q, g, h, e?, sv = 2 } (plans/01 "Fleet
	-- status and deploy reports"). Cheap, no yield. The kernel writes it nowhere: the framework's analytics engine sends
	-- it as a heartbeat and Manage > Servers' roll call answers with it. `k` (a reserved server's access code) is
	-- server-only data: never send it to a client.
	function api:fleetStatus()
		return services.fleetStatus()
	end
	-- fn(report) once per deploy outcome on this server: { s, b, a, j, r, e?, d?, t, g, k, p }, r = "swapped" |
	-- "failed" | "rolled_back" | "skipped" | "booted". The last 20 are replayed to fn at once (oldest first), since a
	-- generation attaches after its own boot report. Each call runs on its own kernel thread; the listener is dropped
	-- when this generation stops. Returns a disconnect function.
	function api:onDeployReport(fn)
		return services.addReportListener(fn, generation)
	end
	-- The last 20 deploy reports, oldest first (copies).
	function api:deployReports()
		return services.deployReports()
	end
	-- A reserved server's own access code (stored in its private/<id> record by newServer or Migrate), or nil.
	-- Server-only data: never send it to a client.
	function api:accessCode()
		return services.accessCode()
	end
	-- Kernel 0.5.9 (additive): the game's own reserved servers. Reserves a server (TeleportService:ReserveServer) and
	-- records it in the private branch registry on THIS server's branch, so it boots this branch's head like a newServer
	-- server instead of the universe's default branch. It does NOT teleport: the game teleports with its own
	-- TeleportOptions (ReservedServerAccessCode = accessCode, SetTeleportData). Never another branch (prod game code
	-- must not start dev builds). `options` (0.5.10): { keepPin = true } carries this server's own pin when it runs
	-- pinned, { by = UserId } is stored as the record's setBy (the framework's Migrate). The record carries the kernel's
	-- mac (audit S2.1): records written any other way are ignored by reserved servers once the place has a
	-- PrivateRecordKey. No dev check; at most RESERVE_PER_MINUTE (20) calls a minute per server. Yields. Returns
	-- { ok, accessCode?, privateServerId?, branch?, pinned?, error? }; error = "studio" | "rate limited" | "no branch" |
	-- "no artifact on branch <b>" | "ReserveServer: ..." | "could not save the branch: ...". The access code is
	-- server-only data: never send it to a client. Its presence marks a 0.5.9 kernel.
	function api:reserveServer(options: any?)
		return services.reserveServer(options)
	end

	-- Kernel 0.5.10 (additive): one player's client log ring, asked from the KERNEL's client over __tt/rdlogs (the same
	-- path as the explorer's player.logs), so it works for every player, also those whose client never loads the dev
	-- tools. The newest entries after `since` (a log index; 0 or nil: all), oldest first, at most RD_CLIENT_LOGS_MAX
	-- entries and RD_CLIENT_LOGS_BYTES bytes, texts cut at 600 bytes, checked field by field (the client is untrusted).
	-- Yields until the client answers or RD_CLIENT_LOGS_TIMEOUT (5) s pass. Never throws: returns { ok = true, entries =
	-- { { i, t, kind, text } } } or { ok = false, error }, error = "bad_args" | "not_in_server" | "no_reply: ..." |
	-- "bad_reply: ...". No dev check and no rate limit here: the caller (the framework's dev tools) checks who asks.
	-- Left out when the place doesn't map RemoteDebug.luau; `clientLogs` doubles as the feature test.
	if services.clientLogs then
		function api:clientLogs(player: Player, since: number?)
			return services.clientLogs(player, since)
		end
	end

	-- Kernel 0.3.8 (additive): the signed settings record (plans/20; Settings.luau). SERVER ONLY: it holds tokens (fleet,
	-- analytics); never send any of it to a client. `settings` doubles as the feature test.
	-- A copy of the verified settings: { seq, at, defaultBranch?, channels?, access?, fleet?, analytics?, game? }, or nil
	-- (no good copy yet: missing, unsigned, invalid or not read).
	function api:settings()
		return services.settings()
	end
	-- { state, seq?, at?, age?, verifiedBy?, fields, reads, error?, errorAt?, refused? } (no values).
	function api:settingsStatus()
		return services.settingsStatus()
	end
	-- fn(settings) with a fresh copy (or nil) after every new good copy while this generation runs. One handler per
	-- generation; the framework installs it and fans out.
	function api:onSettingsChanged(fn)
		generation.settingsHandler = if typeof(fn) == "function" then fn else nil
	end

	-- Kernel 0.3.8 (additive): game messaging on one kernel-held topic, and the held roll call topic (plans/19 item 4,
	-- Messaging.luau). Left out when the place doesn't map Messaging.luau; `messagingPublish` doubles as the feature test.
	local Messaging = services.Messaging
	if Messaging then
		-- fn(data, meta) for every message on game topic `topic` while this generation runs; meta = { channel, branch,
		-- jobId, serverType, placeVersion?, sentAt, self, replayed? } (the sender's tags). Returns a disconnect function.
		function api:messagingSubscribe(topic: string, fn)
			return Messaging.subscribe(generation, topic, fn)
		end
		-- One message to every server's listeners of `topic` (this server's too). `options.to` = "all" | "prod" | "branch".
		-- Doesn't yield. Returns { ok, queued?, loopback?, size?, error?, detail?, limit?, overhead? }.
		function api:messagingPublish(topic: string, data: any, options: any?)
			return Messaging.publish(generation, topic, data, options)
		end
		-- Counters, the queue, the universe's rate on the game topic and this server's budget (cheap, no yield).
		function api:messagingStatus()
			return Messaging.status()
		end
		-- fn(data) for every roll call ask on TypeTorch/rollcall while this generation runs (one handler per generation).
		function api:onRollCall(fn)
			Messaging.onRollCall(generation, fn)
		end
	end

	-- Kernel 0.3.8 (additive): fn() on a kernel thread that this generation's stop can't kill (see Api.runDetached).
	-- done(ok, result) runs while this generation still runs. Errors at once past DETACHED_MAX running jobs.
	function api:runDetached(fn, done)
		return Api.runDetached(generation, fn, done)
	end

	-- Kernel 0.4.0 (additive; plans/21 C). Error reports (Errors.luau): the framework's analytics engine tells the kernel
	-- each player's pid (the pseudonymous analytics id), so error reports count affected players without names or
	-- UserIds. Returns whether it was taken. `setAnalyticsId` doubles as the feature test for error reports.
	local Errors = services.Errors
	if Errors and not Errors.missing then
		function api:setAnalyticsId(player: Player, pid: string): boolean
			return Errors.setPid(player, pid)
		end
	end
	-- The budget view (Budget.luau): the framework (and game code) counts its own DataStore / MemoryStore / HTTP /
	-- MessagingService requests: caller "devtools" | "analytics" | "game" | "framework" (anything else: "game"), kind
	-- "datastore" | "memorystore" | "http" | "messaging", op a category or label, n (default 1). Never errors.
	-- api:budget() is the full view for the dev menu (Server > Budget). `budget` doubles as the feature test.
	local Budget = services.Budget
	if Budget and not Budget.missing then
		function api:budgetCount(caller: string, kind: string, op: string, n: number?)
			Budget.countFromApi(caller, kind, op, n)
		end
		function api:budget()
			return Budget.snapshot()
		end
	end

	-- Kernel 0.5.0 (additive; plans/25): REMOTE DEBUG. fn(op, args, caller) answers the explorer's read-only ops that need
	-- the framework (modules, state, assets, network, dex.children, dex.props) while this generation runs; the kernel
	-- has already checked the op (its allow-list), the rate and that `caller` ({ kind = "roblox" | "token", userId?,
	-- owner = true, via }) is an owner. It runs on a kernel thread with a deadline; its result is JSON-encoded, scrubbed
	-- of secrets and posted to the backend. One handler per generation; `onRemoteDebug` doubles as the feature test.
	function api:onRemoteDebug(fn)
		generation.remoteDebugHandler = if typeof(fn) == "function" then fn else nil
	end

	-- Kernel 0.5.13 (additive; plans/41): TWIN. One handler per generation (the framework's TypeTorch.twin registry):
	-- handler("snapshot") -> { [name] = plain value } on a server being captured; handler("restore", { [name] = value })
	-- -> { [name] = { ok, error? } } on a twin after its swap. Called on a kernel thread, only for a signed twin ticket.
	function api:onTwin(fn)
		generation.twinHandler = if typeof(fn) == "function" then fn else nil
	end

	-- Kernel 0.5.7 (additive; plans/34): LIVE DEBUG (LiveDebug.luau). Left out when the place doesn't map LiveDebug.luau;
	-- `debugDeclare` doubles as the feature test. The generation declares its custom fleet columns, read-only commands
	-- (the explorer's op `game.<name>`) and streams; the kernel reads them through the handlers below. Read-only commands
	-- and no player names / ids in columns are the game's promise (the kernel can't check either).
	local LiveDebug = services.LiveDebug
	if LiveDebug and not LiveDebug.missing then
		-- Replaces this generation's declarations: { columns = { { name, label?, type? } }, commands = { { name, label?,
		-- description? } }, streams = { { name, hz, kind?, label? } } }; names ^[a-z][a-z0-9_]{0,31}$, at most 16 columns,
		-- 32 commands and 8 streams, type "string" | "number" | "bool", kind "points" | "json", hz 0.2..4 (clamped). Bad
		-- entries are dropped. Returns { ok, hash?, columns, commands, streams, dropped }.
		function api:debugDeclare(declarations: any)
			local previous = generation.debug and generation.debug.xh
			local record, dropped = LiveDebug.normalize(declarations)
			generation.debug = record
			LiveDebug.declared(generation, previous)
			return {
				ok = true,
				hash = if record then record.xh else nil,
				columns = if record then #record.columns else 0,
				commands = if record then #record.x.cmd else 0,
				streams = if record then #record.streams else 0,
				dropped = dropped,
			}
		end
		-- fn(name, args, caller) answers a declared command (op `game.<name>`) after the kernel checked the declaration,
		-- the rate and that `caller` is an owner; on a kernel thread, with RemoteDebug's deadline, size cap and scrubbing.
		function api:onDebugCommand(fn)
			generation.debugCommandHandler = if typeof(fn) == "function" then fn else nil
		end
		-- fn(name) -> string | number | boolean | nil: a declared column's value, read when a heartbeat is built (pcall,
		-- a short deadline; anything else is null).
		function api:onDebugColumn(fn)
			generation.debugColumnHandler = if typeof(fn) == "function" then fn else nil
		end
		-- fn(name) -> any: a declared stream's sample, at its rate while the explorer watches this server (pcall, a short
		-- deadline; at most 16 KB of JSON).
		function api:onDebugStream(fn)
			generation.debugStreamHandler = if typeof(fn) == "function" then fn else nil
		end
		-- The column values changed: a heartbeat soon (coalesced, at most one per FLEET_COLUMNS_GAP s). Returns whether
		-- one was asked for (false: not the running generation, or no columns declared).
		function api:debugColumnsChanged(): boolean
			return LiveDebug.columnsChanged(generation)
		end
	end

	-- Entry-only (not on the TS interface).
	function api.ready(stop: () -> ())
		generation.stop = stop
		generation.readyEvent:Fire(true)
	end
	function api.failed(err: string)
		generation.readyEvent:Fire(false, err)
	end
	return api
end

return Api
