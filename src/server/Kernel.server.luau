--!nonstrict
-- TypeTorch kernel (server). The only TypeTorch code baked into the place; changing it needs a server restart.
-- Design: ../../../plans/01-kernel.md. Prototype and measurements: ../../../spikes/RESULTS.md.
--
-- Boot: pick this server's branch (public -> registry default, private/reserved -> its own choice), LoadAsset the
-- branch's payload, mount it side by side (server tree in ServerStorage, client tree in ReplicatedStorage), start it
-- through a cloned Entry script. Swap: soft stop (the generation's stop function), hard stop (disable its Entry),
-- start the next one; a generation that fails to start is rolled back automatically.
--
-- 0.3: prod servers (public servers, and private/reserved servers on a prod branch) load only what the owner signed:
-- deploy messages and stored heads need a valid signature (Signing.luau), the "prod" Channel attribute and a seq newer
-- than the applied one; remote pins need a signature too. Dev servers stay unsigned. See plans/01 "Signed deploys".
--
-- 0.3.1: in Studio only, ServerStorage.TypeTorchDev.Payload (a Model shaped like an uploaded payload) is mounted instead
-- of LoadAsset, a fresh clone per mount; see "Studio local payload" below and plans/01.
--
-- 0.3.2 (bad deploys are safe): a health window after ready (a failed onStart, or HEALTH_ERRORS errors from the new
-- generation's own scripts, rolls the server back; P-F1), a last-known-good chain that skips artifacts that failed
-- here (P-K3), the fleet status and per-deploy reports on the API (P-O1: api:fleetStatus, api:onDeployReport) and, when
-- the settings hold `fleet` (before 0.3.8: the ConfigService key TypeTorchFleet), sent by the kernel itself to the dev's
-- fleet API (Fleet.luau: heartbeats, reports, alerts, closing), client generation reports (P-K7), onClose per generation, and every swap game code starts
-- runs on a kernel thread (busy-flag hazard).
--
-- 0.3.4 (owner switch): the dev menu's Switch and Load here are ordinary branch switches and pins on every server. On
-- public servers, and for builds on servers that take only signed artifacts, only the owner may, and only from their own
-- client through the kernel transport (or /tt): a public switch lasts for this server's lifetime and is never stored, so
-- new servers still boot the signed prod head. No admin role: owners and devs. See "Owner switch" below.

--
-- 0.3.6 (never an empty server; user: "IN NO POSSIBLE WAY players should load into an empty baseplate"): players are
-- held (no character, the kernel client's holding screen) from this script's first line until a generation is ready;
-- when the head and the last known good run nothing, a build other servers run fine (peers), then the backup baked into
-- the place, then background retries, then moving players to another server. See Fallback.luau and plans/01 "Never an
-- empty server".
--
-- 0.3.7 (health thresholds per build; plans/17 blocker 5): the health window lives in Health.luau and takes its limit,
-- window and rollback switch from the payload (typetorch.json "health", stamped by `typetorch build`); missing or
-- out-of-bounds values fall back to Constants. status().health reports them.
--
-- 0.3.9: CHANNEL vs RULES. There are two channels: prod (the signed settings' default branch, or a branch the settings
-- configure prod) and dev (every other branch). That is what a server REPORTS as its channel (status().channel, /tt
-- status, the fleet heartbeat `c`, game message tags, the dev menu). What it ENFORCES is separate and unchanged, the
-- "rules" (rulesFor: "prod" on every public server, and on a server whose branch or artifact is prod-channel by
-- trusted sources): signatures on public servers, read-only devtools for non-owners, owner-only rollbacks. The
-- payload API keeps `channel` = the rules (older frameworks gate their devtools on it) and adds `rules` and
-- `branchChannel`.
--
-- 0.4.0 (plans/21 C): ONE BACKEND (the settings' `backend` = { url, key } replaces `fleet`; both are read), ERROR
-- REPORTS (Errors.luau: server and client errors templated, fingerprinted, counted per minute and posted to
-- <url>/v1/errors) and THE BUDGET VIEW (Budget.luau: every DataStore, MemoryStore, HTTP and MessagingService request
-- TypeTorch makes, per minute and per caller, next to Roblox's limits; a summary rides on heartbeats as `bu`).
--
-- 0.4.2 (heartbeat metrics): heartbeats carry `pf` = { a, m, p } (server TPS average and slowest second since the last
-- heartbeat, physics FPS; Budget.luau) next to `bu`'s memory; status().perf has the last minute. SEQ ADOPTION: a deploy
-- or branch rollback whose artifact this server already runs (typically the build a local health rollback just
-- restored) is adopted without a swap: the seq is applied and reported "swapped" (d = 0) and a heartbeat with the new
-- `q` goes out before the report. A deploy that arrives while a local rollback runs waits for it, then adopts.
-- 0.5.0 (plans/25): REMOTE DEBUG (RemoteDebug.luau). The explorer's /servers/<JobId> page watches this server; the next
-- heartbeat reply says so (`rd = 1`) and the kernel long-polls the signed settings' backend for read-only commands
-- (status, builds, budget, logs, players, a player's client logs, errors; and through api:onRemoteDebug the running
-- generation's modules, state, assets, network and a read-only Dex), owners only, answers scrubbed of secrets.
-- 0.5.1 (plans/25 "Instant wake"): the backend may also publish { k = "rd", j = JobId } on TypeTorch/deploy when the
-- watch starts; the named server starts its poll at once instead of at its next heartbeat (RemoteDebug.onWake).
-- 0.5.3 (debug bundles; Bundle.luau): a failing server posts what happened to the backend by itself: every critical
-- alert (its d.bundle names the bundle), a generation that fails to start, Fallback moving players and /tt bundle
-- trigger one (~3 s later, limited); BindToClose sends one only after a failure in the last 10 minutes.
-- 0.5.7 (plans/34, live debug; LiveDebug.luau): the game declares fleet columns (their values ride the heartbeat as
-- `cv`, the declarations as `xh` / `xd`), read-only commands (op `game.<name>` through remote debug's checks) and streams
-- (sampled with the built-in `positions` and posted to /v1/fleet/streams while the server is watched); a live map wake
-- { k = "lm" } on TypeTorch/deploy or a heartbeat reply's lm = 1 posts positions every 3 s (the explorer's /live).
-- 0.6.0 (plans/37 "Contract v2", remote exec; RemoteExec.luau + vendor/fiu): the remote-debug op `exec` runs a Luau
-- snippet signed (tt1exec2, with the rules tier) by a MAIN key of the loaded key asset (Signing.verifyExec; never the
-- fallback key: keys_pending until the asset loaded) where the signed settings' backend.exec allows it ({ enabled,
-- rules = { "dev" } | { "dev", "prod" } }; default off), in the vendored Fiu VM on a kernel thread with an interrupt
-- budget and a deadline, the VM closed after every run; status().remoteDebug.exec counts runs and refusals, and
-- heartbeats carry `rules` (the effective rules) and `xr` (exec runs on this server).

-- 0.3.2 (boot budget): every boot wait and cap counts from here.
local kernelStartedAt = os.clock()

-- 0.3.9: the log ring (the dev menu's Logs, Logs > Upload) starts first, so the hold's own line ("[TypeTorch] hold
-- start: ...") is in it. Logs.luau only connects LogService.MessageOut: nothing yields.
local Logs = require(script.Parent.Logs)
Logs.start()

-- 0.3.6: the hold comes FIRST, before anything that yields, so no player who joins can spawn on a bare place. A place
-- project that lists the kernel's files one by one and doesn't map Fallback yet (an older template studio.project.json)
-- still boots, without the hold and the fallbacks, and says so.
local Fallback
do
	local module = script.Parent:FindFirstChild("Fallback")
	if module then
		Fallback = require(module)
	else
		warn("[TypeTorch] TypeTorchKernel.Fallback is missing (map src/server/Fallback.luau in the place project): no hold, peers, backup or moves on this server")
		Fallback = setmetatable({ missing = true }, {
			__index = function()
				return function() end
			end,
		})
	end
	Fallback.hold(kernelStartedAt)
end

local HttpService = game:GetService("HttpService")
local InsertService = game:GetService("InsertService")
local MessagingService = game:GetService("MessagingService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local ServerStorage = game:GetService("ServerStorage")
local Stats = game:GetService("Stats")
local TeleportService = game:GetService("TeleportService")
local TextChatService = game:GetService("TextChatService")

local Constants = require(ReplicatedStorage:WaitForChild("TypeTorchKernelShared"):WaitForChild("Constants"))
local Signing = require(script.Parent.Signing)

-- 0.3: the trust roots and the build identity, read ONCE from this folder's attributes (stamped by `typetorch kernel
-- deploy`) before anything else runs, so no payload can change them for this server's lifetime.
local kernelFolder = script.Parent
Signing.init(kernelFolder, function(text)
	return HttpService:JSONDecode(text)
end)
-- Audit S2.1: the private record key (PrivateRecordKey on ServerStorage.TypeTorchKernelSecrets, baked by `typetorch
-- kernel deploy`), read once here, before any payload runs, into this script's locals only: game code can require the
-- kernel's ModuleScripts but not read a script's locals, so it can't MAC records of its own (a dev branch takes
-- unsigned code). The folder is removed from this server's DataModel; place scripts never run in Luau Execution tasks
-- or in Studio's edit DataModel, so the saved place keeps it. The key is never printed, logged or returned.
-- privateRecords.mac(id, branch, pin, code) -> hex? (Registry.setPrivateBranch); .check(record, id) -> state
-- (Registry.privateOverride); .state: "baked" | "missing" | "malformed".
local privateRecords = { noKeyWarned = false }
do
	local secrets = ServerStorage:FindFirstChild("TypeTorchKernelSecrets")
	-- Captured now: game code can require Signing and replace its fields later, so the closures below never look a
	-- function up on the module table (the same for Registry's two functions, captured right after its require).
	local privateMac, checkPrivateRecord = Signing.privateMac, Signing.checkPrivateRecord
	local key, state = Signing.parsePrivateKey(if secrets then secrets:GetAttribute("PrivateRecordKey") else nil)
	if secrets then
		pcall(function()
			secrets:Destroy()
		end)
	end
	privateRecords.state = state
	privateRecords.mac = function(id, branch, pin, code)
		return privateMac(key, id, branch, pin, code)
	end
	privateRecords.check = function(record, id)
		return checkPrivateRecord(key, state, record, id)
	end
	if state == "malformed" then
		warn("[TypeTorch] ServerStorage.TypeTorchKernelSecrets.PrivateRecordKey is not 64 hex digits: reserved servers boot the default branch until `typetorch kernel deploy` bakes a good one")
	end
end
local KERNEL_BUILD = kernelFolder:GetAttribute("KernelCommit") -- P-V1: short commit ("abc1234", "*" = dirty)
local KERNEL_HASH = kernelFolder:GetAttribute("KernelHash")
KERNEL_BUILD = if typeof(KERNEL_BUILD) == "string" and KERNEL_BUILD ~= "" then KERNEL_BUILD else nil
KERNEL_HASH = if typeof(KERNEL_HASH) == "string" and KERNEL_HASH ~= "" then KERNEL_HASH else nil

local Access = require(script.Parent.Access)
local Api = require(script.Parent.Api)
local Registry = require(script.Parent.Registry)
-- Audit S2.1: the private record writer and reader, captured before any payload runs (game code can replace module
-- fields; a replaced setPrivateBranch would be handed privateRecords.mac).
privateRecords.write, privateRecords.read = Registry.setPrivateBranch, Registry.privateOverride
-- 0.5.15: a server that accepted a branch ticket (preview) stores no private record (its branch, a pin, a reserved
-- server's branch) for the rest of its life: the ticket's branch never outlives the server.
do
	local writePrivate = privateRecords.write
	privateRecords.frozen = false
	privateRecords.write = function(...)
		if privateRecords.frozen then
			return false, "this server runs a preview branch ticket; it stores no private record"
		end
		return writePrivate(...)
	end
end
local Transport = require(script.Parent.Transport)

-- 0.3.2: Fleet.luau is a new file. A place project that lists the kernel's files one by one and doesn't map it yet (an
-- older template studio.project.json) still boots, without the fleet API, and says so.
local Fleet
do
	local module = script.Parent:FindFirstChild("Fleet")
	if module then
		Fleet = require(module)
	else
		warn("[TypeTorch] TypeTorchKernel.Fleet is missing (map src/server/Fleet.luau in the place project): no fleet API on this server")
		local function noop() end
		Fleet = {
			configure = noop,
			start = noop,
			heartbeat = noop,
			report = noop,
			alert = noop,
			closing = noop,
			refreshSettings = noop,
			enabled = function()
				return false
			end,
			info = function()
				return { enabled = false, missing = true }
			end,
		}
	end
end

-- 0.3.7: the health window lives in Health.luau (thresholds per build). A place project that lists the kernel's files
-- one by one and doesn't map it yet (an older template studio.project.json) still boots, with no health window
-- (errors aren't counted, nothing rolls back), and says so.
local Health
do
	local module = script.Parent:FindFirstChild("Health")
	if module then
		Health = require(module)
	else
		warn("[TypeTorch] TypeTorchKernel.Health is missing (map src/server/Health.luau in the place project): no health window on this server")
		local running = function()
			return nil
		end
		Health = setmetatable({
			configure = function(options)
				running = options.current
			end,
			forPayload = function()
				return { errors = 0 }
			end,
			state = function()
				return if running() then "ok" else "failed"
			end,
			info = function()
				return { state = if running() then "ok" else "failed", errors = 0, missing = true }
			end,
			reportError = function()
				return false
			end,
		}, {
			__index = function()
				return function() end
			end,
		})
	end
end

-- 0.3.8: game messaging and the held roll call topic live in Messaging.luau (plans/19 item 4). A place project that
-- lists the kernel's files one by one and doesn't map it yet still boots: the API leaves out the messaging methods (the
-- framework says what is missing) and says so.
local Messaging
do
	local module = script.Parent:FindFirstChild("Messaging")
	if module then
		Messaging = require(module)
	else
		warn("[TypeTorch] TypeTorchKernel.Messaging is missing (map src/server/Messaging.luau in the place project): no TypeTorch.messaging on this server")
		Messaging = setmetatable({ missing = true }, {
			__index = function()
				return function() end
			end,
		})
	end
end

-- 0.4.0 (plans/21 C): the budget view (Budget.luau: every DataStore, MemoryStore, HTTP and MessagingService request
-- TypeTorch makes, per minute and per caller) and the error reports (Errors.luau: templated, fingerprinted, counted,
-- posted to the backend's /v1/errors). A place project that lists the kernel's files one by one and doesn't map them yet
-- still boots, without them, and says so.
local Budget, Errors, RemoteDebug, Bundle, LiveDebug
do
	local function optional(name: string, what: string)
		local module = script.Parent:FindFirstChild(name)
		if module then
			return require(module)
		end
		warn(`[TypeTorch] TypeTorchKernel.{name} is missing (map src/server/{name}.luau in the place project): no {what} on this server`)
		return nil
	end
	local function noop() end
	Budget = optional("Budget", "budget view")
		or {
			missing = true,
			configure = noop,
			count = noop,
			countFromApi = noop,
			wrap = function(object)
				return object
			end,
			summary = noop,
			snapshot = function()
				return { missing = true }
			end,
			-- 0.4.2: TPS (no module, no `pf` and no status().perf).
			startPerf = noop,
			perf = noop,
			perfWindow = noop,
		}
	Errors = optional("Errors", "error reports")
		or setmetatable({
			missing = true,
			info = function()
				return { enabled = false, missing = true }
			end,
			setPid = function()
				return false
			end,
		}, {
			__index = function()
				return noop
			end,
		})
	-- 0.5.0 (plans/25): remote debug. Without the module the server never polls (heartbeat replies are ignored).
	RemoteDebug = optional("RemoteDebug", "remote debug")
		or setmetatable({
			missing = true,
			info = function()
				return { state = "off", missing = true }
			end,
		}, {
			__index = function()
				return noop
			end,
		})
	-- 0.5.7 (plans/34): live debug. Without the module the API has no debugDeclare (the framework's calls do nothing),
	-- heartbeats carry no declarations and nothing streams.
	LiveDebug = optional("LiveDebug", "live debug (game columns, commands, streams, live map)")
		or setmetatable({
			missing = true,
			info = function()
				return { state = "off", missing = true }
			end,
			onWake = function()
				return false
			end,
		}, {
			__index = function()
				return noop
			end,
		})
	-- 0.5.3: debug bundles. Without the module nothing is sent and alerts carry no d.bundle.
	Bundle = optional("Bundle", "debug bundles")
		or setmetatable({
			missing = true,
			enabled = function()
				return false
			end,
			info = function()
				return { enabled = false, missing = true }
			end,
		}, {
			__index = function()
				return noop
			end,
		})
	-- The kernel's DataStore and MemoryStore requests (Registry, Settings) count for "kernel".
	Registry.useBudget(function(object, kind)
		return Budget.wrap(object, "kernel", kind)
	end, function(kind, op)
		Budget.count("kernel", kind, op)
	end)
end

-- 0.3.2 (busy-flag hazard, plans/12): work that game code starts (reload, rollback, switchBranch, pins) runs on a
-- thread the KERNEL owns. Run on the caller's thread, a swap dies in the caller's own generation's hard stop (its Entry
-- is disabled halfway through the swap), leaving `busy` set for good. A BindableEvent's handlers run on threads of the
-- script that connected them, so this one's jobs are kernel threads. Jobs stay in a table (functions don't cross
-- BindableEvents).
local kernelJobs = Instance.new("BindableEvent")
local jobQueue: { [number]: () -> () } = {}
local nextJobId = 0
kernelJobs.Event:Connect(function(id)
	local job = jobQueue[id]
	jobQueue[id] = nil
	if job then
		job()
	end
end)

-- Runs fn(...) on a kernel thread; returns at once.
local function spawnOnKernel(fn, ...)
	local args = table.pack(...)
	nextJobId += 1
	jobQueue[nextJobId] = function()
		fn(table.unpack(args, 1, args.n))
	end
	kernelJobs:Fire(nextJobId)
end

-- Runs fn(...) on a kernel thread and waits for its result (a report table). If the caller's generation is stopped
-- meanwhile (the call swapped it out), the caller dies but the kernel thread finishes the work.
local function callOnKernel(fn, ...)
	local done, result = false, nil
	spawnOnKernel(function(...)
		local ok, value = pcall(fn, ...)
		result = if ok then value else { ok = false, error = tostring(value) }
		done = true
	end, ...)
	while not done do
		task.wait()
	end
	return result
end

-- 0.3.2 (boot budget): runs fn(...) on its own thread and waits at most `seconds`. Returns (true, results...) when it
-- finished without an error in time, else false (a slow call keeps running; its result is dropped).
local function within(seconds: number, fn, ...)
	local args = table.pack(...)
	local result = nil
	task.spawn(function()
		result = table.pack(pcall(fn, table.unpack(args, 1, args.n)))
	end)
	local deadline = os.clock() + seconds
	while result == nil and os.clock() < deadline do
		task.wait()
	end
	if result == nil or not result[1] then
		return false
	end
	return true, table.unpack(result, 2, result.n)
end

-- An error line in the output that never counts toward a generation's health: it is raised on a kernel thread.
local function logError(text: string)
	spawnOnKernel(function()
		error(text, 0)
	end)
end

-- `text` cut to at most `max` bytes, control characters flattened, never splitting a UTF-8 character. nil stays nil.
local function clip(text: any, max: number): string?
	if text == nil then
		return nil
	end
	local flat = string.gsub(tostring(text), "%c", " ")
	if #flat > max then
		flat = string.sub(flat, 1, max)
	end
	for _ = 1, 3 do
		if utf8.len(flat) then
			return flat
		end
		flat = string.sub(flat, 1, -2) -- a character cut in half at the end
	end
	return if utf8.len(flat) then flat else (string.gsub(flat, "[\128-\255]", "?"))
end

local function folder(parent: Instance, name: string): Folder
	local existing = parent:FindFirstChild(name)
	if existing then
		return existing
	end
	local created = Instance.new("Folder")
	created.Name = name
	created.Parent = parent
	return created
end

local serverGenerations = folder(folder(ServerStorage, "TypeTorch"), "Generations")
-- 0.3.9: ReplicatedStorage.TypeTorch's `Hold` / `HoldReason` are the live hold clients follow (ReplicatedFirst, where the
-- kernel client script lives, is replicated only once, at join). Marked before the folder is parented, so no client
-- ever sees it without the hold.
local replicatedRoot = ReplicatedStorage:FindFirstChild("TypeTorch")
if not replicatedRoot then
	replicatedRoot = Instance.new("Folder")
	replicatedRoot.Name = "TypeTorch"
end
Fallback.configure({ replicatedRoot = replicatedRoot })
replicatedRoot.Parent = ReplicatedStorage
local clientGenerations = folder(replicatedRoot, "Generations")
local entries = folder(game:GetService("ServerScriptService"), "TypeTorchEntries") -- (no local: the chunk is at Luau's 200-local limit)
Transport.start(replicatedRoot)

local startedAt = os.time()
local current = nil -- the running generation
local generationCount = 0
local busy = false
local pendingHead = nil -- latest head requested while a swap was running
local appliedSeq = -1 -- registry seq this server last moved to; server-local rollbacks don't change it
-- 0.5.13: a twin (typetorch twin, plans/41) runs the snapshot's build only: no head retry, no last-known-good swap.
local twinServer = false
local history = {} -- successful generations, oldest first
local lastMessage = nil
local registryError = nil
local myBranch = nil
local bootPin = nil -- a private/reserved server's stored pin (Registry private/<id>.pin), read at boot
local storedPin = false -- whether this server's private/<id> record holds a pin (cleared by reload)
local lastPin = nil -- 0.2.3: the last pin message this server acted on (status().lastPin)
-- 0.3.2 (P-K3): artifacts that failed to run on THIS server (start, mount or the health window), by asset id:
-- { assetId, artifactId, seq, why, at }. The last-known-good chain and automatic deploys skip them; explicit dev actions
-- (reload, pin, branch) may still run them, and a success clears the mark.
local failedHere: { [number]: any } = {}
local startingGeneration = nil -- 0.3.2: the generation being started (its scripts' errors count toward its health)
local restoring = false -- 0.3.2: restoreLastKnownGood is running (a failed candidate doesn't start another one)
local lastErrorText, lastErrorAt = nil, nil -- 0.3.2: the newest error worth a look (fleet status `e`)
local closing = false -- 0.3.2: BindToClose ran: no more swaps
-- 0.3.6: the generation a running swap has stopped while its replacement isn't ready yet (BindToClose runs its onClose
-- handler when no generation runs then).
local stoppedInSwap = nil
-- 0.3.4 (owner switch): the last branch switch or build load on THIS server, for status().switched ("switched by
-- <name> 3m ago"): { by, name, at, branch, artifact? }. `ownerBranch`: the dev branch the owner switched THIS public
-- server to; it follows dev rules here (in memory only: never stored, so new servers still boot the signed prod head).
local lastSwitch = nil
local ownerBranch = nil
local ownerSwitch -- (player, request) -> report, defined with the other controls below
local failing = nil -- P-K2: { seq, assetId, attempts, nextAt } of the deploy that failed here (see noteFailure)
local ownAccessCode = nil -- 0.3.2: a reserved server's own access code (private/<id>.code), for its fleet status `k`

local function noteLastError(text: string?)
	if text then
		lastErrorText = clip(text, 200)
		lastErrorAt = os.time()
	end
end

local function serverType(): string
	if RunService:IsStudio() then
		return "studio"
	end
	if game.PrivateServerId ~= "" then
		return if game.PrivateServerOwnerId ~= 0 then "private" else "reserved"
	end
	return "public"
end

-- 0.3.1: Studio local payload ---------------------------------------------------------------------------------------
-- In Studio only, ServerStorage.TypeTorchDev.Payload (a Model shaped like an uploaded payload: Server, Shared, Client,
-- include) is mounted instead of LoadAsset, so a dev can run their local build with the real kernel (the template's
-- studio.project.json: rbxtsc -w + rojo serve + Play). Every mount takes a fresh CLONE, so the source stays for Reload,
-- and goes through the same mount checks (only Folders and ModuleScripts; dev channel). Such a session never follows
-- the branch head on its own (deploy messages, the poll); only dev actions move it, and Reload remounts the local copy.
-- Outside Studio the folder is ignored: every path below checks RunService:IsStudio() itself.
local localHeads: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any -- head tables made by localHead()
local localMode = false -- set at boot: Studio with a local payload
local localMounts = 0
local lastLocalBase = nil

-- The local payload's source Model, or nil (always nil outside Studio).
local function localPayloadSource(): Instance?
	if not RunService:IsStudio() then
		return nil
	end
	local dev = ServerStorage:FindFirstChild("TypeTorchDev")
	local source = dev and dev:FindFirstChild("Payload")
	if source and source:IsA("Model") then
		return source
	end
	return nil
end

-- A new head for the local payload (one per mount): artifact id "local-<HHMMSS UTC>" (plus the mount number when two
-- mounts share a second), dev channel, this server's branch. nil outside Studio or without a source.
local function localHead()
	if not RunService:IsStudio() or not localPayloadSource() then
		return nil
	end
	localMounts += 1
	local now = os.date("!*t")
	local base = string.format("local-%02d%02d%02d", now.hour, now.min, now.sec)
	local id = if base == lastLocalBase then `{base}-{localMounts}` else base
	lastLocalBase = base
	local head = { artifactId = id, channel = "dev", branch = myBranch }
	localHeads[head] = true
	return head
end

-- 0.5.6: the halves of a payload root that have no `boot` ModuleScript ("Server.boot", "Client.boot"), empty when both
-- do. Entry / ClientEntry require them, so a payload without one would only fail after a 6 s ready wait and an
-- "infinite yield" warning; it is refused at load instead, before the running generation is stopped.
local function missingBoots(root: Instance): { string }
	local missing = {}
	for _, half in { "Server", "Client" } do
		local folder = root:FindFirstChild(half)
		local boot = folder and folder:FindFirstChild("boot")
		if not (boot and boot:IsA("ModuleScript")) then
			table.insert(missing, `{half}.boot`)
		end
	end
	return missing
end

-- A fresh clone of the local payload, stamped with the head's id and the dev channel (the source keeps its own).
local function loadLocalPayload(head): Instance
	local source = localPayloadSource()
	if not source then
		error("no local payload (ServerStorage.TypeTorchDev.Payload, Studio only)")
	end
	if not (source:FindFirstChild("Server") and source:FindFirstChild("Client")) then
		error("ServerStorage.TypeTorchDev.Payload has no Server/Client (build first: rbxtsc)")
	end
	-- 0.5.6: an empty Server or Client is never a build: usually Rojo lost out/ (deleted and recreated under it).
	local missing = missingBoots(source)
	if #missing > 0 then
		error(
			`ServerStorage.TypeTorchDev.Payload has no {table.concat(missing, " or ")}: the synced tree is empty or partial (Rojo lost out/? run: typetorch serve restart rojo)`
		)
	end
	local payload = source:Clone()
	if not payload then
		error("ServerStorage.TypeTorchDev.Payload could not be cloned (Archivable is off)")
	end
	payload:SetAttribute("ArtifactId", head.artifactId)
	payload:SetAttribute("Channel", "dev")
	return payload
end

-- 0.3: signatures --------------------------------------------------------------------------------------------------

-- A head (or deployment entry) of `branch` that the owner signed for the prod channel.
local function signedProd(branch: string, head): boolean
	if typeof(head) ~= "table" or head.channel ~= "prod" then
		return false
	end
	local ok = Signing.verifyHead(branch, head)
	return ok
end

-- A head a prod server may follow: signed for prod, or exactly the BootstrapHeads entry kernel deploy stamped for
-- `branch` (the unsigned prod head of the 0.2 days; anything newer must be signed).
local function trustedProd(branch: string, head): boolean
	return signedProd(branch, head) or Signing.matchesBootstrap(branch, head)
end

-- A branch's channel from sources game code can't forge: the signed settings' `channels` (0.3.8; ConfigService before),
-- the default branch (prod), a
-- BootstrapHeads entry, or a signed prod head of that branch. Unsigned stored heads don't count (game code can write
-- them).
local function trustedChannelOf(branch: string?): string
	if typeof(branch) ~= "string" then
		return "dev"
	end
	local state = Registry.state()
	local configured = state.channels[branch]
	if configured == "prod" or configured == "dev" then
		return configured
	end
	if branch == state.defaultBranch or Signing.bootstrapHead(branch) ~= nil then
		return "prod"
	end
	local fromConfig, fromStore = Registry.headCandidates(branch)
	if signedProd(branch, fromConfig) or signedProd(branch, fromStore) then
		return "prod"
	end
	return "dev"
end

-- Whether this server, on `branch`, takes only signed prod artifacts: every public server, and private/reserved
-- servers whose branch is prod-channel. Studio never (a dev's own session; Open Cloud messages don't reach it).
local function requiresSignatures(branch: string?): boolean
	local kind = serverType()
	if kind == "studio" then
		return false
	end
	-- 0.3.4: a public server the owner switched to a dev branch follows it by dev rules (this server only). A switch to a
	-- prod-channel branch keeps the signed rules.
	if kind == "public" and ownerBranch ~= nil and branch == ownerBranch and trustedChannelOf(branch) == "dev" then
		return false
	end
	if kind == "public" then
		return true
	end
	return trustedChannelOf(branch) == "prod"
end

-- The RULES this server applies ("prod" = read-only devtools for non-owners, owner-only rollbacks; plans/10): the
-- strictest of the branch channel, the artifact channel and "prod" for public servers. 0.3: the branch channel comes
-- from trusted sources only (an unsigned stored head can't make a prod branch look dev). Before 0.3.9 this was reported
-- as the server's channel ("effective channel"), so a dev branch on a public server said "prod".
local function rulesFor(branch: string, artifactChannel: string?): string
	if serverType() == "public" then
		return "prod"
	end
	if trustedChannelOf(branch) == "prod" or artifactChannel == "prod" then
		return "prod"
	end
	return "dev"
end

-- 0.3.9: what a branch IS (user spec: two channels): "prod" for the signed settings' default branch or a branch the
-- settings' `channels` configure prod, "dev" for every other branch. Reported everywhere; it never decides a security
-- check (rulesFor and requiresSignatures do).
local function branchChannelOf(branch: string?): string
	if typeof(branch) ~= "string" then
		return "dev"
	end
	local state = Registry.state()
	local configured = state.channels[branch]
	if configured == "prod" or configured == "dev" then
		return configured
	end
	return if branch == state.defaultBranch then "prod" else "dev"
end

-- Heads a prod server may swap to, by table identity (fields can't fake it): "signed" (a verified deploy message or
-- head), "bootstrap" (the stamped BootstrapHeads entry, or a stored head matching it), "pin" (a signed remote pin).
local admitted: { [any]: string } = setmetatable({}, { __mode = "k" }) :: any
-- 0.5.11: until when a "rehearsal" admission counts (the accepted ticket's expiry; 0 = none).
local rehearsalUntil = 0

local function admit(head, how: string)
	admitted[head] = how
	return head
end

-- A copy of a head that keeps its admission (and, 0.3.1, whether it is the Studio local payload).
local function cloneHead(head)
	local copy = table.clone(head)
	admitted[copy] = admitted[head]
	localHeads[copy] = localHeads[head]
	Fallback.markCopy(copy, head) -- 0.3.6: a copy of the backup head is the backup too
	return copy
end

-- The bootstrap head of `branch` as a head table (one per branch, so its admission sticks), or nil.
local bootstrapTables: { [string]: any } = {}
local function bootstrapFor(branch: string)
	local cached = bootstrapTables[branch]
	if cached then
		return cached
	end
	local entry = Signing.bootstrapHead(branch)
	if not entry then
		return nil
	end
	local head = { assetId = entry.assetId, artifactId = entry.artifactId, seq = entry.seq, channel = "prod", branch = branch, bootstrap = true }
	bootstrapTables[branch] = admit(head, "bootstrap")
	return head
end

-- What a prod server follows on `branch` (user decision 2026-10-04): the newest trusted head (signed, or matching
-- BootstrapHeads exactly) from the stores; else the bootstrap head itself; else nil. Admitted.
local function signedHead(branch: string)
	local head = Registry.branchHead(branch, function(candidate)
		return trustedProd(branch, candidate)
	end)
	if head then
		return admit(head, if signedProd(branch, head) then "signed" else "bootstrap")
	end
	return bootstrapFor(branch)
end

-- 0.3 boot fail-safe: a verified head (signed or the bootstrap match) for the asset an unverified generation already
-- runs vouches for it: the flag clears and the generation keeps running (no swap).
local function vouchFor(head)
	local how = head and admitted[head]
	if current and current.unverified and (how == "signed" or how == "bootstrap") and head.assetId == current.artifact.assetId then
		current.unverified = nil
		current.head = cloneHead(head)
		for _, entry in history do
			if entry.name == current.name then
				entry.head = current.head -- a later /tt rollback to it is a rollback to a verified head
			end
		end
		replicatedRoot:SetAttribute("Unverified", nil)
		print(`[TypeTorch] {current.artifact.id} is verified now (seq {tostring(head.seq)}); the boot fail-safe state ended`)
	end
end

-- The head this server should follow on `branch`: signed only when this server requires signatures.
local function headFor(branch: string)
	if requiresSignatures(branch) then
		return signedHead(branch)
	end
	return Registry.branchHead(branch)
end

-- Refused messages and heads: a warning (at most one per kind per 3 s) and an event (one per kind per 60 s), so a
-- flood of forged messages can't flood the logs or the DataStore. status().refusals keeps the last 10.
local refusals = {}
local rejectedTotal = 0
local rejectedByKind: { [string]: number } = {}

-- Counters since boot: { total, byKind = { deploy, head, pin, swap, ... }, last = { kind, why, at, ... } }.
local function rejectedInfo()
	return { total = rejectedTotal, byKind = table.clone(rejectedByKind), last = if #refusals > 0 then table.clone(refusals[#refusals]) else nil }
end

-- 0.3.2: an alert to the fleet API (when configured). `head` (optional) names the deploy: seq, artifact id.
-- 0.5.3: every alert is kept for the debug bundles; a critical one triggers a bundle (Bundle.luau) and carries its id
-- as d.bundle (the bundle follows ~BUNDLE_DELAY s later with the same id).
local function fleetAlert(level: string, code: string, message: string, head, force: boolean?, details: { [string]: any }?)
	local bundleOk, bundleId = pcall(Bundle.alert, level, code, message, details)
	if bundleOk and typeof(bundleId) == "string" then
		details = if details then table.clone(details) else {}
		details.bundle = bundleId
	end
	Fleet.alert(level, code, message, {
		s = if typeof(head) == "table" and typeof(head.seq) == "number" then head.seq else appliedSeq,
		a = if typeof(head) == "table" and typeof(head.artifactId) == "string" then head.artifactId elseif current then current.artifact.id else nil,
		b = myBranch,
		g = if current then current.number else 0,
		d = details, -- 0.5.2: the alert's `details` (the backend stored null for every kernel alert before)
	}, force)
end

local refuse -- (kind, why, detail)
do -- (scoped: the main chunk is near Luau's 200-local limit)
	local refusalWarnAt: { [string]: number } = {}
	local refusalEventAt: { [string]: number } = {}
	local refusalsSuppressed: { [string]: number } = {} -- warnings held back per kind since its last warning
	refuse = function(kind: string, why: string, detail)
		rejectedTotal += 1
		rejectedByKind[kind] = (rejectedByKind[kind] or 0) + 1
		local entry = { kind = kind, why = why, at = os.time() }
		for key, value in detail or {} do
			entry[key] = value
		end
		table.insert(refusals, entry)
		while #refusals > 10 do
			table.remove(refusals, 1)
		end
		local now = os.clock()
		if not refusalWarnAt[kind] or now - refusalWarnAt[kind] >= 3 then
			refusalWarnAt[kind] = now
			local held = refusalsSuppressed[kind] or 0
			local suppressed = if held > 0 then ` ({held} more not shown)` else ""
			refusalsSuppressed[kind] = 0
			warn(`[TypeTorch] refused {kind}: {why}{suppressed} {HttpService:JSONEncode(detail or {})}`)
		else
			refusalsSuppressed[kind] = (refusalsSuppressed[kind] or 0) + 1
		end
		if kind == "deploy" or kind == "head" or kind == "pin" or kind == "swap" then
			fleetAlert("warning", `refused_{kind}`, `refused {kind}: {why}`, detail)
		end
		if not refusalEventAt[kind] or now - refusalEventAt[kind] >= 60 then
			refusalEventAt[kind] = now
			local event = table.clone(entry)
			event.at = nil
			event.action = "refused"
			event.job = game.JobId
			Registry.logEvent(event)
		end
	end
end

-- Verifies a deploy message's signatures; on failure, re-reads the key asset once (rate-limited) in case the keys were
-- just rotated, and tries again. Yields when it re-reads.
local function verifyDeploy(fields, sig, sigF): (boolean, string?)
	local ok, why = Signing.verifyDeploy(fields, sig, sigF)
	if not ok and (sig ~= nil or sigF ~= nil) then
		local _, changed = Signing.refresh("failure")
		if changed then
			ok, why = Signing.verifyDeploy(fields, sig, sigF)
		end
	end
	return ok, why
end

local function verifyPin(data): (boolean, string?)
	local ok, why = Signing.verifyPin(data)
	if not ok and (data.sig ~= nil or data.sigF ~= nil) then
		local _, changed = Signing.refresh("failure")
		if changed then
			ok, why = Signing.verifyPin(data)
		end
	end
	return ok, why
end

-- The key asset loader (Signing calls it, rate-limited). S13: a live server sees a PATCH through
-- GetLatestAssetVersionAsync + LoadAssetVersion within about 1 s, while plain LoadAsset lags 13-17 s; so look the
-- version up first, skip the load when it is unchanged, and fall back to LoadAsset when the lookup fails.
local function loadKeyAsset(assetId: number, knownVersion: number?)
	local versionOk, version = pcall(InsertService.GetLatestAssetVersionAsync, InsertService, assetId)
	if versionOk and typeof(version) == "number" then
		if knownVersion ~= nil and version == knownVersion then
			return { unchanged = true, version = version }
		end
	else
		version = nil
	end
	local ok, container = false, nil
	if version then
		ok, container = pcall(InsertService.LoadAssetVersion, InsertService, version)
	end
	if not ok then
		version = nil
		ok, container = pcall(InsertService.LoadAsset, InsertService, assetId)
	end
	if not ok then
		error(tostring(container), 0)
	end
	local publicKeys, revokedKeys = nil, ""
	local candidates = container:GetDescendants()
	table.insert(candidates, 1, container)
	for _, instance in candidates do
		local value = instance:GetAttribute("PublicKeys")
		if typeof(value) == "string" then
			publicKeys = value
			local revoked = instance:GetAttribute("RevokedKeys")
			revokedKeys = if typeof(revoked) == "string" then revoked else ""
			break
		end
	end
	container:Destroy()
	return { publicKeys = publicKeys, revokedKeys = revokedKeys, version = version }
end

Signing.configure({
	now = os.clock,
	unixNow = os.time,
	warn = warn,
	print = print,
	logEvent = function(entry)
		entry.job = game.JobId
		Registry.logEvent(entry)
	end,
	loadKeys = loadKeyAsset,
})

-- Registry merges: a signed prod head is never pushed out of the stores' copies by an unsigned one.
Registry.setTrust(function(branch: string, head, listing: boolean?)
	if trustedProd(branch, head) then
		return "trusted"
	end
	-- 0.5.10 (audit S5): a deployment entry to list: signed (any channel) is enough; a signed one that doesn't verify
	-- may come right after a key rotation, so the keys are re-read once (rate-limited, yields) as verifyDeploy does.
	if listing == true and (head.sig ~= nil or head.sigF ~= nil) then
		if Signing.verifyHead(branch, head) then
			return "trusted"
		end
		local _, changed = Signing.refresh("failure")
		if changed and Signing.verifyHead(branch, head) then
			return "trusted"
		end
	end
	local state = Registry.state()
	local configured = state.channels[branch]
	if configured == "prod" or (configured == nil and (branch == state.defaultBranch or Signing.bootstrapHead(branch) ~= nil)) then
		return "untrusted"
	end
	return nil
end)

-- 0.2.3: a stable bucket 0..99 per server (djb2 over the JobId, mod 2^32, mod 100). Rollouts (`ro` on deploy
-- messages) and random A/B pins (`pct` on pin messages) both pick "bucket < percent", so the same servers come first
-- in both. The framework's devtools/ab.ts has the same function.
local function jobBucket(jobId: string): number
	local hash = 5381
	for index = 1, #jobId do
		hash = (hash * 33 + string.byte(jobId, index)) % 4294967296
	end
	return hash % 100
end

-- Whether this server takes a deploy rolled out to `percent` of servers (nil = everyone). Studio always does.
local function inRollout(percent: number?): boolean
	if typeof(percent) ~= "number" or percent >= 100 or serverType() == "studio" then
		return true
	end
	return jobBucket(game.JobId) < percent
end

local function notice(player: Player, text: string)
	Transport.kernelSend(player, Constants.CHANNEL_NOTICE, text)
end

-- Last dev decision sent per player ("<dev>/<role>"), so the running generation hears about changes (0.2.2).
local lastDev: { [Player]: string } = {}

local function sendDevStatus(player: Player)
	local dev, reason, role = Access.check(player)
	if player.Parent == nil then
		return -- left while Access.check yielded
	end
	-- 0.3.9: pcall'd: it runs in swapTo's tail and in the settings listener, which must never stop halfway.
	local sent, sendError = pcall(Transport.kernelSend, player, Constants.CHANNEL_DEV, {
		dev = dev,
		reason = reason,
		role = role,
		-- 0.3.9: `channel` keeps the RULES this server applies (the name older frameworks read for their read-only
		-- checks); `branchChannel` is what the branch is (channel and rules are separate since 0.3.9).
		channel = if current then current.rules else nil,
		branchChannel = if current then current.branchChannel else nil,
	})
	if not sent then
		warn(`[TypeTorch] dev status for {player.Name} failed: {sendError}`)
	end
	-- A change after the first decision (revoked, new member, badge granted) goes to api:onDevChanged.
	local key = `{dev}/{role or ""}`
	local before = lastDev[player]
	lastDev[player] = key
	if before ~= nil and before ~= key and current and current.devHandler then
		task.spawn(current.devHandler, player, { dev = dev, reason = reason, role = role })
	end
end

-- Payload loading and mounting -------------------------------------------------------------------------------------

local function findPayloadRoot(container: Instance): Instance?
	if container:FindFirstChild("Server") and container:FindFirstChild("Client") then
		return container
	end
	for _, descendant in container:GetDescendants() do
		if descendant:IsA("Model") and descendant:FindFirstChild("Server") and descendant:FindFirstChild("Client") then
			return descendant
		end
	end
	return nil
end

-- Loader adapter: InsertService today; AssetService:LoadAssetAsync later (plans/01). Fresh instances every call, so a
-- generation never shares ModuleScripts (or require caches) with another. 0.3.2 (boot budget): with `cap`, a LoadAsset
-- that takes longer is abandoned (its result is destroyed when it lands) and the error says it may work later
-- ({ transient = true }).
local function loadPayload(assetId: number, cap: number?): Instance
	local ok, container
	if cap then
		local state = "waiting"
		task.spawn(function()
			local loaded, value = pcall(InsertService.LoadAsset, InsertService, assetId)
			if state == "abandoned" then
				if loaded and typeof(value) == "Instance" then
					value:Destroy()
				end
				return
			end
			ok, container, state = loaded, value, "done"
		end)
		local deadline = os.clock() + cap
		while state ~= "done" and os.clock() < deadline do
			task.wait()
		end
		if state ~= "done" then
			state = "abandoned"
			error({ transient = true, message = `LoadAsset({assetId}) took more than {math.floor(cap * 10 + 0.5) / 10} s at boot` }, 0)
		end
	else
		ok, container = pcall(InsertService.LoadAsset, InsertService, assetId)
	end
	if not ok then
		error(`LoadAsset({assetId}) failed: {container}`)
	end
	local payload = findPayloadRoot(container)
	if not payload then
		error(`asset {assetId} has no payload root (Server/Shared/Client/include)`)
	end
	return payload
end

-- `policy` (0.3) = { requireChannel = "prod"?, modulesOnly = boolean }, decided by swapTo from this server's type and
-- branch (never from head fields, which may come from game-written stores). 0.3.1: Studio local payloads are always
-- modulesOnly.
local function mount(payload: Instance, head, policy)
	local artifactId = payload:GetAttribute("ArtifactId")
	-- 0.5.6: a build always has both boots (local payloads are checked at load with a friendlier line); refused here, in
	-- the mount stage, so a broken asset is final rather than retried like a failed LoadAsset.
	local missingBoot = missingBoots(payload)
	if #missingBoot > 0 then
		error(`{artifactId or "the payload"} has no {table.concat(missingBoot, " or ")}`)
	end
	if head.artifactId and artifactId ~= head.artifactId then
		error(`asset {head.assetId} is artifact {artifactId}, expected {head.artifactId}`)
	end
	artifactId = artifactId or `asset-{head.assetId}`
	-- Prod servers (0.3) and pins on public servers need the payload's own Channel attribute to be exactly "prod"
	-- (missing = refused).
	local payloadChannel = payload:GetAttribute("Channel")
	local requireChannel = policy.requireChannel or head.requireChannel
	if requireChannel and payloadChannel ~= requireChannel then
		error(`artifact {artifactId} is {tostring(payloadChannel)}-channel; this server only takes {requireChannel}`)
	end
	-- 0.3 (audit S-L4): on prod servers a payload holds only Folders and ModuleScripts (the CLI checks this at build
	-- time too). Nothing in it may run by itself.
	if policy.modulesOnly then
		local others = {}
		for _, descendant in payload:GetDescendants() do
			if not descendant:IsA("ModuleScript") and descendant.ClassName ~= "Folder" then
				table.insert(others, `{descendant:GetFullName()} ({descendant.ClassName})`)
				if #others >= 5 then
					break
				end
			end
		end
		if #others > 0 then
			error(`artifact {artifactId} holds more than Folders and ModuleScripts: {table.concat(others, ", ")}`)
		end
	end
	local needsApi = payload:GetAttribute("KernelApi") or 1
	if needsApi > Constants.KERNEL_API then
		error(`artifact {artifactId} needs kernel API {needsApi}; this kernel is {Constants.KERNEL_API}`)
	end
	for _, part in { "Server", "Shared", "Client", "include" } do
		assert(payload:FindFirstChild(part), `payload has no {part}`)
	end

	generationCount += 1
	local name = `{artifactId}#{generationCount}`
	local serverTree = Instance.new("Folder")
	serverTree.Name = name
	local clientTree = Instance.new("Folder")
	clientTree.Name = name
	for _, tree in { serverTree, clientTree } do
		tree:SetAttribute("ArtifactId", artifactId)
	end
	-- Both trees keep the payload's root layout, so the compiled relative requires resolve in each of them.
	payload.Shared:Clone().Parent = clientTree
	local clientInclude = payload.include:Clone()
	clientInclude.Parent = clientTree
	-- 0.5.6: a framework with devtools/on-demand hands its devtools to each dev itself (runtime/devtools-loader), so
	-- other players don't download them. An older framework imports them statically: its folder stays.
	local found, onDemand = pcall(function()
		local framework = clientInclude:FindFirstChild("node_modules")
		for _, part in { "@typetorch", "framework", "out", "devtools" } do
			framework = framework and framework:FindFirstChild(part)
		end
		return if framework and framework:FindFirstChild("on-demand") then framework else nil
	end)
	if found and onDemand then
		onDemand:Destroy()
		for _, tree in { serverTree, clientTree } do
			tree:SetAttribute("DevtoolsOnDemand", true)
		end
	end
	payload.Client.Parent = clientTree
	payload.Server.Parent = serverTree
	payload.Shared.Parent = serverTree
	payload.include.Parent = serverTree
	serverTree.Parent = serverGenerations

	-- A pinned head may come from another branch (head.branch); the payload's own Channel attribute wins.
	local artifactChannel = payload:GetAttribute("Channel") or head.channel
	-- 0.3.2 (P-N1): the payload's network protocol hash (stamped at build time), or nil.
	local protocolHash = payload:GetAttribute("ProtocolHash")
	protocolHash = if typeof(protocolHash) == "string" and protocolHash ~= "" and #protocolHash <= 128 then protocolHash else nil
	local branch = myBranch
	local rules = rulesFor(branch, artifactChannel)
	local generation = {
		name = name,
		number = generationCount,
		branch = branch,
		-- 0.3.9: `rules` = what this server enforces; `branchChannel` = what the branch is (reported). `channel` keeps the
		-- rules: the payload API's name for them (older frameworks gate their devtools on it).
		channel = rules,
		rules = rules,
		branchChannel = branchChannelOf(branch),
		head = head,
		pinned = head.pinned == true,
		startedAt = os.time(),
		serverTree = serverTree,
		clientTree = clientTree,
		-- 0.3.2 (P-F1): errors from this generation's own scripts, a failed onStart (reported by the framework), and
		-- when it was ready (os.clock); 0.3.7: the window's thresholds come from its payload (Health.luau).
		health = Health.forPayload(payload, artifactId),
		artifact = {
			id = artifactId,
			assetId = head.assetId,
			channel = artifactChannel or Registry.channelOf(head.branch or branch),
			branch = head.branch or branch,
			commit = payload:GetAttribute("Commit") or head.commit,
			commitHash = head.commitHash,
			builtAt = payload:GetAttribute("BuiltAt"),
			seq = head.seq,
			protocolHash = protocolHash,
		},
	}
	-- 0.2.2: the artifact's identity on both trees, so the client API can report it too.
	local artifact = generation.artifact
	for _, tree in { serverTree, clientTree } do
		for name, value in { AssetId = artifact.assetId, Commit = artifact.commit, CommitHash = artifact.commitHash, Branch = artifact.branch, Channel = artifact.channel, BuiltAt = artifact.builtAt, Seq = artifact.seq, ProtocolHash = artifact.protocolHash } do
			local kind = typeof(value)
			if kind == "string" or kind == "number" or kind == "boolean" then
				tree:SetAttribute(name, value)
			end
		end
	end
	return generation
end

-- Returns (started, error, timedOut). `readyCap` (0.3.2): the boot's shorter ready timeout instead of READY_TIMEOUT.
local function startGeneration(generation, readyCap: number?): (boolean, string?, boolean?)
	generation.readyEvent = Instance.new("BindableEvent")
	local entry = script.Parent.Entry:Clone()
	entry.Name = generation.name
	local rootValue = Instance.new("ObjectValue")
	rootValue.Name = "Root"
	rootValue.Value = generation.serverTree
	rootValue.Parent = entry
	local kernelValue = Instance.new("ObjectValue")
	kernelValue.Name = "Kernel"
	kernelValue.Value = script.Parent.Api
	kernelValue.Parent = entry
	generation.entry = entry
	Api.register(entry, generation)

	-- The client tree goes live only once the server half is up, so clients never start a generation the server
	-- rejected.
	local result = nil
	local connection = generation.readyEvent.Event:Connect(function(ok, err)
		result = { ok, err }
	end)
	entry.Parent = entries
	entry.Enabled = true
	local timeout = readyCap or Constants.READY_TIMEOUT
	local deadline = os.clock() + timeout
	while result == nil and os.clock() < deadline do
		task.wait()
	end
	connection:Disconnect()
	if result == nil then
		return false, `timed out waiting for ready ({math.floor(timeout * 10 + 0.5) / 10} s{if readyCap then ", boot" else ""})`, true
	end
	if result[1] then
		generation.health.readyAt = os.clock() -- 0.3.2: the health window starts now
	end
	return result[1], result[2]
end

-- Soft stop, then hard stop. Returns seconds taken. `info` (0.2.2: {reason, branch, next}) goes to the generation's
-- stop function, so it can tell game code what replaces it; older frameworks ignore it.
local function stopGeneration(generation, info): number
	local started = os.clock()
	generation.stopping = true -- 0.3.2: its errors from here on don't count (a stop is not a health failure)
	Transport.detach()
	Messaging.dropGeneration(generation) -- 0.3.8: its game message listeners and roll call handler go with it
	if generation.stop then
		-- 0.3 (audit P-K4): the stop function gets STOP_DEADLINE seconds; a stop that yields longer is cancelled and
		-- the hard stop below runs anyway, so one stuck onStop can't hold every swap (and this server) hostage.
		local done, ok, err = false, true, nil
		local thread = task.spawn(function()
			ok, err = pcall(generation.stop, info)
			done = true
		end)
		local deadline = os.clock() + Constants.STOP_DEADLINE
		while not done and os.clock() < deadline do
			task.wait()
		end
		if not done then
			pcall(task.cancel, thread)
			warn(`[TypeTorch] {generation.name} stop took more than {Constants.STOP_DEADLINE} s; hard stop`)
		elseif not ok then
			warn(`[TypeTorch] {generation.name} stop threw: {err}`)
		end
	end
	generation.stop = nil
	if generation.entry then
		generation.entry.Enabled = false
		Api.unregister(generation.entry)
		generation.entry:Destroy()
	end
	generation.serverTree:Destroy()
	local clientTree = generation.clientTree
	task.delay(Constants.CLIENT_TREE_GRACE, function()
		clientTree:Destroy()
	end)
	Fallback.stopped(generation) -- 0.3.6: its client trees re-sent to players' PlayerGui go after the same grace
	return os.clock() - started
end

local function publishActive(generation)
	-- 0.2.2: why it started, whether it is pinned, and the server type, for the client API.
	replicatedRoot:SetAttribute("Reason", generation.reason)
	replicatedRoot:SetAttribute("Pinned", generation.pinned == true)
	-- 0.2.3: this server runs an A/B experiment pin (its artifact id), or nil.
	replicatedRoot:SetAttribute("Experiment", if generation.head.experiment then generation.artifact.id else nil)
	replicatedRoot:SetAttribute("ServerType", serverType())
	replicatedRoot:SetAttribute("ArtifactId", generation.artifact.id)
	replicatedRoot:SetAttribute("Branch", generation.branch)
	-- 0.3.9: `Channel` keeps the rules (the client API's `channel`, which older frameworks gate on); `BranchChannel` is
	-- what the branch is.
	replicatedRoot:SetAttribute("Channel", generation.rules)
	replicatedRoot:SetAttribute("BranchChannel", generation.branchChannel)
	-- 0.3: this generation came from the boot fail-safe (an unverified prod head), or nil.
	replicatedRoot:SetAttribute("Unverified", if generation.unverified then true else nil)
	replicatedRoot:SetAttribute("ActiveGeneration", generation.name)
end

-- 0.2.3: holds the running generation where it is (a pin, optionally an A/B experiment) or releases it, without a
-- swap. `experiment` = { artifactId, assetId, by, since } or nil.
local function setHold(pinned: boolean, experiment)
	if not current then
		return
	end
	current.pinned = pinned
	-- A copy: the running head may be the registry's own table (Registry.branchHead), which must never carry pins.
	current.head = cloneHead(current.head)
	current.head.pinned = if pinned then true else nil
	current.head.experiment = experiment
	replicatedRoot:SetAttribute("Pinned", pinned)
	replicatedRoot:SetAttribute("Experiment", if experiment then current.artifact.id else nil)
end

-- Swap reasons as game code sees them (api.start.reason, the stop info, pending notices). Registry and poll moves are
-- deploys the server caught up with.
local PUBLIC_REASONS = {
	boot = "boot",
	deploy = "deploy",
	registry = "deploy",
	poll = "deploy",
	rollback = "rollback",
	branch = "branch",
	pin = "pin",
	reload = "reload",
	["server-rollback"] = "server_rollback",
	["auto-rollback"] = "auto_rollback",
}

local function publicReason(reason: string): string
	return PUBLIC_REASONS[reason] or "unknown"
end

-- Mean load + swap seconds of the last few swaps (2 s before the first one).
local function estimateSwapSeconds(): number
	local total, count = 0, 0
	for index = #history, math.max(1, #history - 4), -1 do
		local entry = history[index]
		total += (entry.loadSeconds or 0) + (entry.swapSeconds or 0)
		count += 1
	end
	return if count > 0 then total / count else 2
end

-- 0.2.2: tells the running generation (api:onPending) and every client that a swap to `head` is coming in about
-- `delay` + the usual swap time, or that it was called off (`cancelled`).
local function notifyPending(head, reason: string, delay: number, cancelled: boolean?)
	local info = {
		reason = publicReason(reason),
		branch = myBranch,
		artifactId = head.artifactId,
		commit = head.commit,
		eta = if cancelled then 0 else delay + estimateSwapSeconds(),
		cancelled = cancelled or nil,
	}
	if current and current.pendingHandler then
		task.spawn(current.pendingHandler, table.clone(info))
	end
	Transport.kernelBroadcast(Constants.CHANNEL_PENDING, info)
end

local lastGeneration = nil -- the last generation that started (it may be stopped now), for api.start.previous

-- 0.3.2: reasons that are deploys of this server's branch (they get deploy reports); dev actions don't.
local DEPLOY_REASONS = { deploy = true, registry = true, poll = true, rollback = true }
-- 0.3.2: reasons that are a dev's explicit choice: they may run an artifact that failed here before.
local EXPLICIT_REASONS = { reload = true, pin = true, branch = true, ["server-rollback"] = true }

-- 0.3.2 (P-O1) deploy reports ---------------------------------------------------------------------------------------
-- One report per deploy outcome on this server, given to listeners (api:onDeployReport; the framework's analytics
-- engine forwards them to the dev's analytics backend). The kernel writes nothing anywhere. Contract (shared with the
-- analytics engine and the CLI; plans/01 "Fleet status and deploy reports"):
--   { s = seq, b = branch, a = artifact id, j = JobId, r = "swapped" | "failed" | "rolled_back" | "skipped" | "booted",
--     e = error (<= 300 bytes)?, d = seconds?, t = unix s, g = generation number, k = kernel version, p = players }
-- The last REPORTS_KEPT are kept (api:deployReports()) and replayed, oldest first, to each new listener: the framework
-- attaches after the boot report. A listener belongs to the generation that added it and is dropped when it stops; each
-- call runs on its own thread (pcall), so a slow or broken listener can't hold a swap.
local RESULTS = { swapped = true, failed = true, rolled_back = true, skipped = true, booted = true }
local recentReports = {} -- oldest first, at most REPORTS_KEPT
local reportListeners = {} -- { fn, owner (a generation), on }
local reportsTotal = 0

local function callListener(listener, report)
	task.spawn(function()
		local ok, err = pcall(listener.fn, table.clone(report))
		if not ok then
			warn(`[TypeTorch] a deploy report listener threw: {err}`)
		end
	end)
end

-- Adds a listener owned by `owner` (a generation, or nil for the kernel); replays the kept reports. Returns a
-- disconnect function.
local function addReportListener(fn, owner)
	if typeof(fn) ~= "function" then
		return function() end
	end
	local listener = { fn = fn, owner = owner, on = true }
	table.insert(reportListeners, listener)
	for _, report in recentReports do
		callListener(listener, report)
	end
	return function()
		listener.on = false
		local index = table.find(reportListeners, listener)
		if index then
			table.remove(reportListeners, index)
		end
	end
end

-- A stopped generation's listeners go with it (they would hold its code alive and run it after the hard stop).
local function dropReportListeners(owner)
	for index = #reportListeners, 1, -1 do
		if reportListeners[index].owner == owner then
			reportListeners[index].on = false
			table.remove(reportListeners, index)
		end
	end
end

-- 0.3.2 (P-O1): one deploy outcome of `head`. `extra` = { e = error?, d = seconds? }. Heads without a seq aren't
-- deploys: no report.
local function reportOutcome(head, result: string, extra)
	if typeof(head) ~= "table" or typeof(head.seq) ~= "number" or head.seq < 0 or not RESULTS[result] then
		return
	end
	local seconds = extra and extra.d
	local report = {
		s = head.seq,
		b = clip(head.branch or myBranch, 100),
		a = clip(head.artifactId or (if typeof(head.assetId) == "number" then `asset-{head.assetId}` else nil), 100),
		j = game.JobId,
		r = result,
		e = clip(extra and extra.e, 300),
		d = if typeof(seconds) == "number" and seconds == seconds then math.floor(seconds * 1000 + 0.5) / 1000 else nil,
		t = os.time(),
		g = if current then current.number else 0,
		k = Constants.KERNEL_VERSION,
		p = #Players:GetPlayers(),
	}
	reportsTotal += 1
	table.insert(recentReports, report)
	while #recentReports > Constants.REPORTS_KEPT do
		table.remove(recentReports, 1)
	end
	Fleet.report(report)
	for _, listener in table.clone(reportListeners) do
		if listener.on then
			callListener(listener, report)
		end
	end
end

-- Outcomes the 60 s poll would repeat ("skipped") are written once per seq and result.
local reportedOnce: { [string]: boolean } = {}
local function reportOnce(head, result: string, extra)
	if typeof(head) ~= "table" or typeof(head.seq) ~= "number" then
		return
	end
	local key = `{head.seq}:{result}`
	if reportedOnce[key] then
		return
	end
	reportedOnce[key] = true
	reportOutcome(head, result, extra)
end

-- 0.3.2 (P-K3): marks an artifact as failed on this server (start, mount or health); see failedHere.
local function markFailed(assetId: any, artifactId: string?, seq: any, why: string)
	if typeof(assetId) ~= "number" then
		return
	end
	failedHere[assetId] = { assetId = assetId, artifactId = artifactId, seq = if typeof(seq) == "number" then seq else nil, why = clip(why, 300), at = os.time() }
	noteLastError(why)
end

-- Why an automatic move to `head` is skipped here (it failed on this server before), or nil.
local function failedBefore(head): string?
	local entry = typeof(head) == "table" and typeof(head.assetId) == "number" and failedHere[head.assetId]
	return if entry then `{entry.artifactId or `asset-{entry.assetId}`} failed on this server: {entry.why}` else nil
end

-- 0.3.2 (P-F1) health window ----------------------------------------------------------------------------------------
-- Health.luau (0.3.7): a generation is unhealthy when, from its mount until its window (HealthWindow, default
-- HEALTH_WINDOW s) after ready, the framework reports a failed onStart, or its own scripts raise its limit
-- (HealthErrors, default HEALTH_ERRORS) of errors. It is then rolled back to the last known good artifact and marked
-- failed here, unless its build turned the rollback off (HealthRollback = false). Errors from anything outside the
-- generation (the kernel, place scripts, other generations, a generation being stopped) never count.

local healthRollback -- (generation, why), defined with the last-known-good chain below
Health.configure({
	current = function()
		return current
	end,
	starting = function()
		return startingGeneration
	end,
	closing = function()
		return closing
	end,
	localMode = function()
		return localMode
	end,
	failing = function()
		return failing ~= nil
	end,
	rollback = function(generation, why)
		spawnOnKernel(healthRollback, generation, why)
	end,
	alert = fleetAlert,
	noteLastError = noteLastError,
	logError = logError,
	clip = clip,
})
Health.start()

-- 0.3.2 (P-O1): this server's fleet status (api:fleetStatus()), the heartbeat the analytics engine sends and the
-- framework's Manage > Servers roll call answers with. Contract (plans/01 "Fleet status and deploy reports"):
--   { t = server type, b = branch, c = channel? (0.3.9: the branch's channel; before, the rules), a = artifact id?,
--     n = players, m = max players,
--     s = server start (unix s), u = now (unix s), p = place id, pv = place version (0.5.6),
--     k = reserved access code (server-only data)?,
--     x = 1 during an A/B experiment?, v = kernel version, q = applied seq, g = generation number (0 = none),
--     h = "ok" | "failed" | "unverified" | "degraded", e = last error (<= 200 bytes)?, sv = 2 }
-- t..v are the fields the framework's own server heartbeat had before 0.3.2. `e` only while it is recent (15 min) or the
-- server isn't healthy. Cheap: no yield, no web call.
local function fleetStatus()
	local kind = serverType()
	local health = Health.state()
	local recentError = lastErrorText ~= nil and (health ~= "ok" or (lastErrorAt ~= nil and os.time() - lastErrorAt <= 900))
	-- 0.3.6: clients whose generation failed after their retry: re-sent the client code, moved to another server.
	local resent, moved = Fallback.clientCounts()
	return {
		-- 0.3.6: the backup baked into the place runs (h = "backup" too); `clients` only once something happened.
		backup = if current and current.backup then true else nil,
		clients = if (resent or 0) + (moved or 0) > 0 then { resent = resent, moved = moved } else nil,
		t = kind,
		b = myBranch,
		c = if current then branchChannelOf(myBranch) else nil, -- 0.3.9: what the branch is, not the rules
		a = if current then current.artifact.id else nil,
		n = #Players:GetPlayers(),
		m = Players.MaxPlayers,
		s = startedAt,
		u = os.time(),
		p = game.PlaceId,
		-- 0.5.6: the place version this server runs; Roblox files the server's logs under it (the backend's Roblox logs).
		pv = game.PlaceVersion,
		k = if kind == "reserved" then ownAccessCode else nil,
		x = if current and current.head.experiment then 1 else nil,
		v = Constants.KERNEL_VERSION,
		q = appliedSeq,
		g = if current then current.number else 0,
		h = health,
		e = if recentError then lastErrorText else nil,
		sv = 2,
	}
end


-- Secrets store: HttpService:GetSecret(name) in a pcall, cached per name (a found Secret for SECRET_CACHE_SECONDS, a
-- miss for SECRET_MISS_SECONDS, so a secret added in Creator Hub is picked up without a restart). Returns (Secret?, why?).
-- Studio play tests only see Local Secrets (File > Experience Settings > Security); Fleet doesn't run there anyway.
-- The Secret's value never enters Luau memory: printing it gives "Secret(name)", and it can only go into a request's
-- URL or headers.
do -- scoped: the main chunk is near Luau's 200-local limit
	local SECRET_CACHE_SECONDS, SECRET_MISS_SECONDS = 600, 60
	local secretCache: { [string]: { secret: any, why: string?, at: number } } = {}
	local function getSecret(name: string): (any, string?)
		local cached = secretCache[name]
		local now = os.clock()
		if cached and now - cached.at < (if cached.secret ~= nil then SECRET_CACHE_SECONDS else SECRET_MISS_SECONDS) then
			return cached.secret, cached.why
		end
		local ok, value = pcall(HttpService.GetSecret, HttpService, name)
		local entry = { secret = nil, why = nil, at = now }
		if ok and value ~= nil then
			entry.secret = value
		else
			-- Roblox's message ("Can't find secret with given key") names the key, never a value.
			entry.why = string.sub(string.gsub(tostring(value), "%c", " "), 1, 120)
		end
		secretCache[name] = entry
		return entry.secret, entry.why
	end

	-- 0.6.0 (plans/37 v2): RemoteExec.heartbeat, captured now (before any payload runs) for the heartbeat's `xr`.
	local execHeartbeat = nil
	do
		local execModule = script.Parent:FindFirstChild("RemoteExec")
		local okModule, module = pcall(function()
			return if execModule then require(execModule) else nil
		end)
		execHeartbeat = if okModule and typeof(module) == "table" and typeof(module.heartbeat) == "function" then module.heartbeat else nil
	end
	Fleet.configure({
		http = Budget.wrap(HttpService, "kernel", "http", "fleet"), -- 0.4.0: counted for the budget view
		jobId = game.JobId,
		active = game.JobId ~= "" and serverType() ~= "studio",
		-- 0.4.0 (plans/21 C): the settings' `backend` = { url, key } first; `fleet` = { url, token } (0.3.8; before, the
		-- ConfigService key TypeTorchFleet) only while `backend` is missing.
		-- Secrets store: the settings' `secrets` map (names only, never values) may name a Secrets Store entry for the key:
		-- secrets["backend.key"] for `backend`, secrets["fleet.token"] for `fleet` (each value is opaque: only where it is
		-- stored changes).
		readSettings = function()
			local ok, backend = Registry.settingsField("backend")
			if not ok then
				return false, nil, nil, nil
			end
			local _, secrets = Registry.settingsField("secrets")
			local names = if typeof(secrets) == "table" then secrets else {}
			if backend ~= nil then
				return true, backend, "backend", names["backend.key"]
			end
			local fleetOk, fleet = Registry.settingsField("fleet")
			return fleetOk, fleet, "fleet", names["fleet.token"]
		end,
		getSecret = getSecret,
		status = fleetStatus,
		-- 0.4.0: heartbeats carry the budget summary (`bu`; the backend stores it per server). 0.4.2: and `pf` (TPS since the
		-- last heartbeat, physics FPS); memory stays in `bu.mem`.
		heartbeatExtra = function()
			-- 0.5.14: `ss` = this server's soft shutdown drain { n, pv, st, sv, mv, fl, sy } while one ran here.
			local module = script.Parent:FindFirstChild("SoftShutdown")
			-- 0.6.0 (plans/37 v2): `rules` = this server's effective rules ("dev" | "prod"; a dev branch running a
			-- prod-channel artifact is "prod"), so the CLI signs the right tier; `xr` = remote exec runs on this server
			-- (omitted while 0; `x` stays the A/B experiment flag).
			local execBeat = nil
			if execHeartbeat then
				local okBeat, beat = pcall(execHeartbeat)
				execBeat = if okBeat and typeof(beat) == "table" then beat else nil
			end
			return {
				bu = Budget.summary(),
				pf = Budget.perfWindow(),
				ss = if module then require(module).heartbeat() else nil,
				rules = if current then current.rules elseif myBranch then rulesFor(myBranch, nil) else nil,
				xr = if execBeat and typeof(execBeat.xr) == "number" and execBeat.xr > 0 then execBeat.xr else nil,
			}
		end,
		-- 0.5.8: the data center's IATA code ("IAD"; "" in Studio). Fleet.luau reads it in a pcall (older engines lack it)
		-- and sends it as the heartbeat's `region`.
		serverRegion = function()
			return (game :: any).ServerRegion
		end,
		encode = function(value)
			return HttpService:JSONEncode(value)
		end,
		decode = function(text)
			return HttpService:JSONDecode(text)
		end,
		warn = warn,
		print = print,
	})
end

-- 0.4.0 (plans/21 C): the budget view and the error reports (see the requires at the top). Errors go to the same
-- backend as the heartbeats (Fleet.target(): settings.backend, else settings.fleet); clients forward theirs on
-- CHANNEL_ERRORS. Both start now, so the boot's own errors are counted too.
do -- (scoped: the main chunk is near Luau's 200-local limit)
	local DataStoreService = game:GetService("DataStoreService")
	Budget.configure({
		players = function()
			return #Players:GetPlayers()
		end,
		dataStores = DataStoreService,
		stats = Stats,
		-- The mounted server generations (old ones stay a moment after a swap) and their module counts.
		generations = function()
			local list = {}
			for _, mount in serverGenerations:GetChildren() do
				local modules = 0
				for _, descendant in mount:GetDescendants() do
					if descendant:IsA("ModuleScript") then
						modules += 1
					end
				end
				table.insert(list, { name = mount.Name, modules = modules, running = current ~= nil and current.name == mount.Name })
			end
			return list
		end,
		-- 0.4.2: TPS from RunService.Heartbeat, and the physics FPS.
		heartbeat = RunService.Heartbeat,
		physicsFps = function()
			return workspace:GetRealPhysicsFPS()
		end,
	})
	Budget.startPerf()
	local gzipOk, gzip = pcall(function()
		return Enum.HttpCompression.Gzip
	end)
	Errors.configure({
		active = game.JobId ~= "" and serverType() ~= "studio",
		jobId = game.JobId,
		http = Budget.wrap(HttpService, "kernel", "http", "errors"),
		encode = function(value)
			return HttpService:JSONEncode(value)
		end,
		decode = function(text)
			return HttpService:JSONDecode(text)
		end,
		gzip = if gzipOk then gzip else nil,
		target = Fleet.target or function()
			return nil
		end,
		-- The generation a script belongs to (Health.generationOf), else the running one.
		context = function(scriptInstance)
			local generation = (scriptInstance and Health.generationOf and Health.generationOf(scriptInstance)) or current
			if generation then
				return { branch = generation.branch or myBranch, build = generation.artifact and generation.artifact.id }
			end
			return { branch = myBranch }
		end,
		warn = warn,
		print = print,
	})
	Errors.start({ scriptContext = game:GetService("ScriptContext"), logService = game:GetService("LogService"), players = Players })
	Transport.onKernel(Constants.CHANNEL_ERRORS, function(player: Player, payload)
		-- 0.5.10 (audit S7): the bundle keeps only batches Errors took (its per-player rate limit applies to both).
		if Errors.fromClient(player, payload) > 0 then
			Bundle.fromClient(player, payload) -- 0.5.3: kept for a debug bundle after the player left
		end
	end)
end

-- Swap to a registry head { assetId, artifactId?, seq?, ... }. Returns a report table. `by` is the user id that asked
-- (dev menu, /tt, game code); `announced` means notifyPending already ran for this swap.
local restoreLastKnownGood -- (excludeAssetId, why) -> report?, defined below

-- 0.3.2 (boot budget): (load cap, ready cap) for a swap while nothing has run on this server yet and the boot budget
-- isn't over; nil, nil afterwards (swaps keep READY_TIMEOUT and an uncapped LoadAsset).
local function bootCaps(): (number?, number?)
	if lastGeneration ~= nil or os.clock() - kernelStartedAt > Constants.BOOT_BUDGET then
		return nil, nil
	end
	local left = kernelStartedAt + Constants.BOOT_DEADLINE - os.clock()
	return math.clamp(left, Constants.BOOT_LATE_LOAD, Constants.BOOT_LOAD_TIMEOUT), math.clamp(left, Constants.BOOT_LATE_READY, Constants.BOOT_READY_TIMEOUT)
end

local swapTo
swapTo = function(head, reason: string, by: number?, announced: boolean?)
	if closing then
		return { ok = false, reason = reason, error = "the server is closing", stage = "gate" }
	end
	if busy then
		pendingHead = { head = head, reason = reason, by = by }
		return { ok = false, queued = true }
	end
	-- 0.3: the last gate on prod servers. Every way in (deploy messages, heads, pins, reloads, rollbacks) admits the
	-- head table it checked; anything else is refused here.
	local signedOnly = requiresSignatures(myBranch)
	-- "blind" (the boot fail-safe) counts only for this server's first generation, or to restore the generation that
	-- was just running when its replacement failed to start (auto-rollback); never for updates.
	local how = admitted[head]
	local blindOk = how == "blind" and ((reason == "boot" and lastGeneration == nil) or reason == "auto-rollback")
	-- 0.5.11: a "rehearsal" head (signed ticket) counts only while its ticket hasn't expired.
	if how == "rehearsal" and os.time() > rehearsalUntil then
		how = nil
	end
	if signedOnly and (not how or (how == "blind" and not blindOk)) then
		refuse("swap", if how == "blind" then "an unverified head after boot" else "not a signed head", { reason = reason, assetId = head.assetId, artifactId = head.artifactId })
		return { ok = false, reason = reason, assetId = head.assetId, artifactId = head.artifactId, error = "refused: not signed", stage = "gate" }
	end
	-- 0.3.1: the Studio local payload (a head made by localHead); never outside Studio.
	local isLocal = localHeads[head] == true
	if isLocal and not RunService:IsStudio() then
		return { ok = false, reason = reason, artifactId = head.artifactId, error = "local payloads run only in Studio", stage = "gate" }
	end
	-- 0.3.6: the backup baked into the place (ServerStorage.TypeTorchBackup): a fresh clone, admitted "backup".
	local isBackup = Fallback.isBackup(head) == true
	busy = true
	Fleet.heartbeat("swap")
	local report = { reason = reason, assetId = head.assetId, artifactId = head.artifactId, ok = false }
	local old = current
	local oldStopped = false
	if old and not announced then
		notifyPending(head, reason, 0)
	end
	local ok, err = pcall(function()
		local loadStarted = os.clock()
		report.stage = "load"
		local loadCap, readyCap = bootCaps()
		report.bootCaps = if loadCap then { load = loadCap, ready = readyCap } else nil
		local payload = if isLocal then loadLocalPayload(head) elseif isBackup then Fallback.loadBackup(head) else loadPayload(head.assetId, loadCap)
		report.loadSeconds = os.clock() - loadStarted
		report.stage = "mount"
		-- Signed deploys and heads (and bootstrap heads) on prod servers: Channel exactly "prod"; pins keep their own rule
		-- (head.requireChannel); experiments (signed remote pins) may be any channel. Local payloads: modules only.
		-- 0.3.6: the backup is a prod build on every server: Channel exactly "prod", modules only.
		local generation = mount(payload, head, {
			requireChannel = if isBackup or (signedOnly and (how == "signed" or how == "bootstrap" or how == "blind")) then "prod" else nil,
			modulesOnly = signedOnly or isLocal or isBackup or serverType() == "public",
		})
		generation.localPayload = isLocal or nil
		if isBackup then
			generation.backup = true
			generation.backupInfo = { seq = head.backupSeq, at = head.backupAt, branch = head.branch }
		end
		-- 0.3 boot fail-safe: a generation from an unverified head is flagged until a verified head replaces or vouches
		-- for it (status().unverified, an Attention error, no verified badge).
		generation.unverified = signedOnly and how == "blind" or nil
		-- 0.2.2: how this generation starts, for api.start (the kernel adds stopSeconds and swapSeconds below).
		local previous = lastGeneration
		generation.reason = publicReason(reason)
		generation.start = {
			kind = if previous then "swap" else "boot",
			reason = generation.reason,
			requestedBy = by,
			previous = if previous
				then {
					artifact = table.clone(previous.artifact),
					branch = previous.branch,
					channel = previous.channel,
					generation = previous.number,
				}
				else nil,
			branchChanged = previous ~= nil and previous.branch ~= generation.branch,
			startedAt = generation.startedAt,
			loadSeconds = report.loadSeconds,
		}

		local swapStarted = os.clock()
		report.stage = "start"
		report.kind = generation.start.kind
		if old then
			local artifact = generation.artifact
			report.stopSeconds = stopGeneration(old, {
				reason = generation.reason,
				branch = generation.branch,
				next = {
					id = artifact.id,
					assetId = artifact.assetId,
					branch = artifact.branch,
					commit = artifact.commit,
					channel = artifact.channel,
				},
			})
			oldStopped = true
			stoppedInSwap = old -- 0.3.6: BindToClose runs its onClose if the server closes before the next one is ready
			dropReportListeners(old)
			current = nil
			generation.start.stopSeconds = report.stopSeconds
		end
		generation.clientTree.Parent = clientGenerations
		startingGeneration = generation -- 0.3.2: errors from its scripts count toward its health from now on
		local started, startError, timedOut = startGeneration(generation, readyCap)
		startingGeneration = nil
		report.swapSeconds = os.clock() - swapStarted
		if not started then
			report.error = startError
			warn(`[TypeTorch] {generation.name} failed to start: {startError}`)
			stopGeneration(generation)
			dropReportListeners(generation)
			-- 0.5.3: a debug bundle (it waits BUNDLE_DELAY s, so the rollback and the alerts that follow are in it).
			pcall(Bundle.trigger, "start_failed", "critical", `{generation.name} failed to start: {startError}`, { stage = "start", error = startError, report = report })
			if timedOut and readyCap then
				-- 0.3.2 (boot budget): out of boot time, not proven broken: retried in the background with the normal
				-- timeout (noteFailure) while the next candidate boots.
				report.transient = true
			else
				-- 0.3.2 (P-K3): never again automatically on this server; then the last known good (the previous head).
				markFailed(head.assetId, generation.artifact.id, head.seq, `start: {startError}`)
			end
			if old then
				-- 0.3.6 (plans/17 "Should fix" 1): the old generation is stopped and nothing replaced it. Clients stop the dead
				-- generation's client code (and joiners don't start it), and the hold arms again until something runs.
				replicatedRoot:SetAttribute("ActiveGeneration", nil)
				Fallback.lost(`{generation.artifact.id} failed to start after {old.name} stopped`)
			end
			if old and not restoring then
				report.rollbackTo = if failedHere[old.artifact.assetId] then nil else old.artifact.id
				report.rollbackScheduled = true
				local failedAsset = head.assetId
				task.defer(function()
					restoreLastKnownGood(failedAsset, `{generation.artifact.id} failed to start`)
				end)
			end
			return
		end
		report.stage = nil
		-- Same table the generation got as api.start, so it can read the whole swap time once it is running.
		generation.start.swapSeconds = report.swapSeconds
		generation.deploy = DEPLOY_REASONS[reason] or reason == "boot" or nil
		current = generation
		lastGeneration = generation
		-- 0.5.14: soft shutdown restores claimed while this generation started (it registered its handlers during boot).
		if generation.softHandlers then
			local softModule = script.Parent:FindFirstChild("SoftShutdown")
			if softModule then
				task.spawn(require(softModule).handlersChanged)
			end
		end
		table.insert(history, {
			name = generation.name,
			artifactId = generation.artifact.id,
			branch = generation.artifact.branch,
			head = head,
			at = DateTime.now():ToIsoDate(),
			reason = reason,
			loadSeconds = report.loadSeconds,
			swapSeconds = report.swapSeconds,
		})
		while #history > 30 do
			table.remove(history, 1)
		end
		publishActive(generation)
		report.generation = generation.name
		report.ok = true
	end)
	busy = false
	startingGeneration = nil
	stoppedInSwap = nil
	-- 0.3.9: the hold ends the moment a generation runs (waiting players spawn), before anything below: the dev status
	-- loop yields on web calls (rank and badge checks) for every player, and nothing there may keep players held.
	if ok and report.ok and current then
		Fallback.ready(current)
	end
	if not ok then
		if typeof(err) == "table" then
			report.transient = err.transient == true or nil -- 0.3.2: a boot-capped LoadAsset
			err = err.message
		end
		report.error = tostring(err)
		warn(`[TypeTorch] swap failed: {err}`)
		-- 0.3.2: a payload refused at mount (channel, scripts, kernel API, wrong id) fails the same way every time.
		if report.stage == "mount" then
			markFailed(head.assetId, head.artifactId, head.seq, `mount: {err}`)
			local apiMismatch = string.find(tostring(err), "needs kernel API", 1, true) ~= nil
			fleetAlert("critical", if apiMismatch then "kernel_api_mismatch" else "artifact_refused", `{head.artifactId or head.assetId}: {err}`, head)
		end
	end
	if not report.ok then
		noteLastError(report.error)
		-- 0.3.6: boot load failures are remembered, the first one starts the peer roll call, a failed backup is final.
		Fallback.attemptFailed(head, report)
	end
	if not report.ok and old and not oldStopped then
		notifyPending(head, reason, 0, true) -- load or mount failed: the old generation keeps running
	end
	print("[TypeTorch] swap " .. HttpService:JSONEncode(report))
	pcall(Bundle.noteSwap, { report = report, seq = head.seq, by = by, at = os.time() }) -- 0.5.3: deploy.reports
	Fleet.heartbeat("swap")
	-- 0.5.10 (audit C5): one thread per player: a dev check that waits on a web call never holds up the swap's tail
	-- (health check, reports, the queued head).
	for _, player in Players:GetPlayers() do
		task.spawn(sendDevStatus, player)
	end
	if report.ok then
		local generation = current
		-- 0.3.2: a dev ran it on purpose and it started: no longer "failed here".
		if EXPLICIT_REASONS[reason] and typeof(head.assetId) == "number" then
			failedHere[head.assetId] = nil
			Health.exempt(head.assetId, nil)
		end
		-- 0.3.2 (P-O1): the server's first generation is a boot report.
		if report.kind == "boot" then
			reportOutcome(head, "booted", { d = (report.loadSeconds or 0) + (report.swapSeconds or 0) })
		end
		-- 0.3.2 (P-F1): a failure reported before ready (a thrown onStart, early errors) is judged now. (0.3.6's
		-- Fallback.ready, which ends the hold and reports a backup, runs right after the swap since 0.3.9.)
		if generation then
			Health.check(generation)
		end
	end
	if pendingHead then
		local next = pendingHead
		pendingHead = nil
		task.defer(swapTo, next.head, next.reason, next.by)
	end
	return report
end

-- Branch selection and updates --------------------------------------------------------------------------------------

-- 0.3.2 (P-K8): the record couldn't be read (or the owner check was slow) at boot; the sync loop keeps trying.
local privateReadPending = false

-- The branch a private/reserved server's stored record asks for (and its pin and access code), by the boot rules.
-- `ownerCap` (0.3.2, boot): the owner dev check (web calls) gets at most this long; slower counts as "not a dev for
-- now" and the sync loop checks again.
local function branchFromOverride(override, ownerCap: number?): string
	local state = Registry.state()
	if typeof(override.code) == "string" and override.code ~= "" then
		ownAccessCode = override.code -- 0.3.2: Migrate and newServer store it; fleet status `k`
	end
	-- 0.3: private/<id> is written by game servers, so in-universe code could rewrite it. A player-owned private
	-- server follows a stored branch other than the default only when its owner is a dev; otherwise game code
	-- could move a server full of players to a dev branch (which takes unsigned deploys).
	if serverType() == "private" and override.branch ~= state.defaultBranch then
		local isDev = false
		if ownerCap then
			local finished, result = within(ownerCap, Access.isDevUserId, game.PrivateServerOwnerId)
			if not finished then
				privateReadPending = true
				warn(`[TypeTorch] the owner dev check is slow; this server boots {state.defaultBranch} and checks again`)
				return state.defaultBranch
			end
			isDev = result == true
		else
			isDev = Access.isDevUserId(game.PrivateServerOwnerId)
		end
		if not isDev then
			refuse("private-branch", `the owner ({game.PrivateServerOwnerId}) is not a dev; this server stays on {state.defaultBranch}`, { branch = override.branch })
			return state.defaultBranch
		end
	end
	-- Audit S2.1: a RESERVED server (match servers, newServer, api:reserveServer, migrate targets) has no owner to check,
	-- so it follows a non-default branch or a pin only when the record's mac verifies with the baked PrivateRecordKey
	-- (only this kernel can write one). A place without the key (an older CLI's kernel deploy) keeps the old trust.
	if serverType() == "reserved" and (override.branch ~= state.defaultBranch or override.pin ~= nil) then
		local macState = override.macState
		if macState == "nokey" then
			if not privateRecords.noKeyWarned then
				privateRecords.noKeyWarned = true
				warn(`[TypeTorch] this place has no PrivateRecordKey (baked by typetorch kernel deploy from a current CLI), so this reserved server trusts its private/<id> record unchecked (branch {override.branch}); anyone who can write the universe's DataStores can choose its branch. Run typetorch kernel deploy`)
			end
		elseif macState ~= "ok" then
			local why = if macState == "missing"
				then "the record has no mac"
				elseif macState == "malformed" then "the baked PrivateRecordKey is unusable"
				else "the record's mac doesn't verify"
			refuse("private-record", `{why}; this reserved server boots {state.defaultBranch} instead of {override.branch}{if override.pin then " (and ignores its pin)" else ""}`, { branch = override.branch, mac = macState, assetId = if override.pin then override.pin.assetId else nil })
			fleetAlert("warning", "private_record_refused", `a reserved server's private/<id> record failed its check ({why}): booted {state.defaultBranch} instead of {string.sub(override.branch, 1, 64)}`, nil, nil, { mac = macState })
			bootPin = nil
			storedPin = false
			return state.defaultBranch
		end
	end
	bootPin = override.pin
	storedPin = override.pin ~= nil
	return override.branch
end

-- 0.3.2 (boot budget): a private/reserved server's record is read from the kernel start, in the background, with its
-- retries (PRIVATE_READ_RETRY_DELAYS). Boot uses it when it came within BOOT_READS_WAIT; a later answer is applied
-- with a swap (applyLatePrivate), and a failure leaves it to the sync loop.
local privateBoot = { done = false, override = nil, err = nil, late = false }
local applyLatePrivate -- (override), defined with the sync loop below

local function startPrivateRead()
	local kind = serverType()
	if kind ~= "private" and kind ~= "reserved" then
		privateBoot.done = true
		return
	end
	task.spawn(function()
		local override, readError = privateRecords.read(game.PrivateServerId, privateRecords.check)
		for _, delay in Constants.PRIVATE_READ_RETRY_DELAYS do
			if not readError then
				break
			end
			task.wait(delay)
			override, readError = privateRecords.read(game.PrivateServerId, privateRecords.check)
		end
		privateBoot.override, privateBoot.err, privateBoot.done = override, readError, true
		if privateBoot.late then
			if readError then
				privateReadPending = true
			elseif override then
				applyLatePrivate(override)
			end
		end
	end)
end

local function chooseBranch(): string
	local state = Registry.state()
	local kind = serverType()
	if kind == "private" or kind == "reserved" then
		if not privateBoot.done then
			privateBoot.late = true
			warn(`[TypeTorch] this server's stored branch isn't read yet; booting {state.defaultBranch}, the stored one applies when it arrives`)
		elseif privateBoot.err then
			privateReadPending = true
			warn(`[TypeTorch] this server's stored branch is unreadable ({privateBoot.err}); booting {state.defaultBranch} and retrying`)
		elseif privateBoot.override then
			return branchFromOverride(privateBoot.override, Constants.BOOT_OWNER_CHECK)
		end
	elseif kind == "studio" then
		local dev = ServerStorage:FindFirstChild("TypeTorchDev")
		local branch = dev and dev:GetAttribute("Branch")
		if typeof(branch) == "string" then
			return branch
		end
		if localMode then
			return "dev" -- 0.3.1: a local payload runs on TypeTorchDev.Branch, else "dev"
		end
	end
	return state.defaultBranch
end

-- 0.3: every deploy (message or head) goes through one worker, newest seq first. appliedSeq moves only when the swap
-- succeeded (audit P-K2). A payload that fails to LOAD is retried after LOAD_RETRY_DELAYS; one that fails to mount or
-- start is not retried, and the poll leaves it alone until a newer deploy (`failing`).
local wanted = nil -- { head, reason, jitter }: the newest deploy this server should move to
local workerRunning = false
-- `failing` = { seq, assetId, attempts, nextAt } (declared with the server state above).

local function blockedByFailure(head): boolean
	return failing ~= nil and failing.seq == head.seq and failing.assetId == head.assetId and os.clock() < failing.nextAt
end

-- 0.4.2 (seq adoption; the 2026-10-09 rollback drill: after a local health rollback to D, the branch rollback to D (#65)
-- left the server reporting the failed #64): when `head` is a deploy of the build this server runs (same artifact id or
-- asset), there is nothing to swap. A newer seq is applied, a heartbeat with it is due BEFORE the report (Fleet sends a
-- "seq" heartbeat ahead of the queue, so the backend's servers row already has the new `q` when `deploy --wait` sees
-- the report), and with `report` the deploy is reported "swapped" (d = 0). Returns whether `head` is the running build.
local function adoptIfRunning(head, report: boolean): boolean
	if not current or not ((head.artifactId and head.artifactId == current.artifact.id) or head.assetId == current.artifact.assetId) then
		return false
	end
	vouchFor(head)
	local seq = head.seq
	if typeof(seq) == "number" and seq > appliedSeq then
		appliedSeq = seq
		Fleet.heartbeat("seq")
		if report then
			reportOutcome(head, "swapped", { d = 0 })
		end
	end
	return true
end

local runWorker

local function want(head, reason: string, jitter: boolean)
	if wanted and typeof(wanted.head.seq) == "number" and typeof(head.seq) == "number" and head.seq < wanted.head.seq then
		return -- a newer deploy is already waiting
	end
	wanted = { head = head, reason = reason, jitter = jitter }
	if not workerRunning then
		workerRunning = true
		task.spawn(runWorker)
	end
end

local function noteFailure(head, reason: string, report)
	if typeof(head.seq) ~= "number" then
		return
	end
	if failing and failing.seq == head.seq and failing.assetId == head.assetId then
		failing.attempts += 1
	else
		failing = { seq = head.seq, assetId = head.assetId, attempts = 1, nextAt = 0 }
	end
	-- A failed LOAD, or (0.3.2) a boot attempt that ran out of boot time, is retried; anything else is final.
	local delay = if report.stage == "load" or report.transient then Constants.LOAD_RETRY_DELAYS[failing.attempts] else nil
	if not delay then
		failing.nextAt = math.huge
		local what = if report.stage == "load" then `failed to load {failing.attempts} times` else `failed ({report.stage or "swap"})`
		-- 0.5.2: never a bare "?" (a report without an error is a kernel bookkeeping bug worth seeing as such).
		local why = if report.error ~= nil and report.error ~= "" then tostring(report.error) else "no error recorded (please report this line)"
		local keeps = if current then current.artifact.id elseif report.rollbackScheduled then "its last known good" else "nothing"
		warn(`[TypeTorch] deploy #{head.seq} ({head.artifactId or head.assetId}) {what}; this server keeps {keeps} until a newer deploy`)
		Registry.logEvent({ action = "deploy_failed", seq = head.seq, assetId = head.assetId, artifactId = head.artifactId, stage = report.stage, attempts = failing.attempts, error = clip(report.error, 300), job = game.JobId })
		-- 0.3.2 (P-O1): the deploy's outcome on this server.
		reportOutcome(head, "failed", { e = `{report.stage or "swap"}: {why}` })
		fleetAlert("critical", "deploy_failed", `deploy #{head.seq} ({head.artifactId or head.assetId}) {what}: {why}`, head, nil, {
			stage = report.stage or "swap",
			error = clip(why, 1000),
			attempts = failing.attempts,
			reason = reason,
			kind = report.kind,
			loadSeconds = report.loadSeconds,
			swapSeconds = report.swapSeconds,
			transient = report.transient,
			rollbackTo = report.rollbackTo,
		})
		return
	end
	failing.nextAt = os.clock() + delay
	print(`[TypeTorch] deploy #{head.seq} {if report.transient then "ran out of boot time" else "failed to load"} (attempt {failing.attempts}); retrying in {delay} s`)
	local record = failing
	-- 0.3.2 (boot budget): a head that failed at boot is retried as a deploy: if something else booted meanwhile, the
	-- retry is a normal swap (normal timeouts) and players get it without waiting.
	local retryReason = if reason == "boot" then "deploy" else reason
	task.delay(delay, function()
		if failing == record and head.seq > appliedSeq then
			want(head, retryReason, false)
		end
	end)
end

runWorker = function()
	while wanted and not closing do
		local job = wanted
		local head = job.head
		local announced = false
		-- 0.3.2 (P-K3): an artifact that failed on this server isn't run again automatically.
		local failedWhy = failedBefore(head)
		if failedWhy then
			wanted = nil
			reportOnce(head, "skipped", { e = failedWhy })
			continue
		end
		if job.jitter and serverType() == "public" and current then
			local delay = math.random() * Constants.PUBLIC_JITTER_SECONDS
			notifyPending(head, job.reason, delay)
			announced = true
			task.wait(delay)
		end
		if wanted ~= job then
			continue -- a newer deploy arrived during the wait: that one goes next
		end
		wanted = nil
		-- S-M1, re-checked after the wait: another swap (a newer deploy, a pin) may have moved this server meanwhile.
		local seq = head.seq
		if current and typeof(seq) == "number" and seq <= appliedSeq then
			if announced then
				notifyPending(head, job.reason, 0, true)
			end
			continue
		end
		if adoptIfRunning(head, DEPLOY_REASONS[job.reason] ~= nil) then
			continue -- 0.3.2: already running it (0.4.2: adopted, see adoptIfRunning)
		end
		-- A dev's swap is running (the deploy goes right after it), or (0.4.2) a local rollback is: the health window's
		-- last known good may be the very build this deploy names (a branch rollback sent because this server failed), so
		-- wait for it, then look again instead of swapping in the same build a second time (or racing the rollback for
		-- `busy`, which made it give up and restart the failed build).
		while busy or restoring do
			task.wait(0.1)
		end
		local newer = wanted and typeof(wanted.head.seq) == "number" and typeof(seq) == "number" and wanted.head.seq > seq
		if newer or (current and typeof(seq) == "number" and seq <= appliedSeq) then
			if announced then
				notifyPending(head, job.reason, 0, true)
			end
			continue -- a newer deploy arrived during the wait (that one goes next), or the swap that ran applied this seq
		end
		if adoptIfRunning(head, DEPLOY_REASONS[job.reason] ~= nil) then
			continue
		end
		local report = swapTo(head, job.reason, nil, announced)
		if report.ok then
			if typeof(seq) == "number" and seq > appliedSeq then
				appliedSeq = seq
				Fleet.heartbeat("seq") -- 0.4.2: the new `q` goes out before the report below
			end
			failing = nil
			if DEPLOY_REASONS[job.reason] and report.kind ~= "boot" then
				reportOutcome(head, "swapped", { d = (report.loadSeconds or 0) + (report.swapSeconds or 0) })
			end
		elseif not report.queued then
			noteFailure(head, job.reason, report)
			-- 0.3.2 (P-K3): nothing runs (a boot, or an empty server) and swapTo had no previous generation to restore:
			-- the last known good of this server or its branch, if any. A deploy that failed to LOAD is still retried.
			if not current and not report.rollbackScheduled and not closing then
				restoreLastKnownGood(head.assetId, `{head.artifactId or head.assetId} failed ({report.stage or "swap"})`)
			end
		end
	end
	workerRunning = false
end

-- Heads this server already reported as refused (branch#seq@asset), so the 60 s poll doesn't repeat them.
local refusedHeads: { [string]: boolean } = {}

-- Moves to the branch head when the registry has a newer seq than this server last applied. 0.3: prod servers only
-- consider signed prod heads; a newer head that isn't one is reported (once) and triggers one rate-limited key re-read.
local function followHead(reason: string, jitter: boolean?)
	-- 0.3.1: a Studio session on the local payload moves only when a dev acts (Reload remounts the local copy).
	if not myBranch or localMode then
		return
	end
	local head = headFor(myBranch)
	if requiresSignatures(myBranch) then
		local best = if head and typeof(head.seq) == "number" then head.seq else -1
		local fromConfig, fromStore = Registry.headCandidates(myBranch)
		for _, candidate in { fromConfig, fromStore } do
			local candidateSeq = if typeof(candidate) == "table" and typeof(candidate.seq) == "number" then candidate.seq else nil
			if candidate ~= head and candidateSeq and candidateSeq > best and candidateSeq > appliedSeq then
				local key = `{myBranch}#{candidateSeq}@{tostring(candidate.assetId)}`
				if not refusedHeads[key] then
					local ok, why = Signing.verifyHead(myBranch, candidate)
					if ok and candidate.channel ~= "prod" then
						ok, why = false, `channel {tostring(candidate.channel)}, not prod`
					end
					if not ok and (candidate.sig ~= nil or candidate.sigF ~= nil) then
						local _, changed = Signing.refresh("failure") -- the keys may have just rotated
						if changed then
							head = headFor(myBranch)
							ok = head == candidate
						end
					end
					if not ok then
						refusedHeads[key] = true
						refuse("head", why or "not signed", { branch = myBranch, seq = candidateSeq, assetId = candidate.assetId, artifactId = candidate.artifactId })
					end
				end
			end
		end
	end
	if not head or typeof(head.assetId) ~= "number" then
		return
	end
	local seq = if typeof(head.seq) == "number" then head.seq else 0
	if seq <= appliedSeq and current then
		return
	end
	if blockedByFailure(head) then
		return
	end
	-- `ro` is unsigned: prod servers ignore it (plans/03 "Fields outside the signature").
	local rollout = if requiresSignatures(myBranch) then nil else head.rollout
	if current and ((head.artifactId and head.artifactId == current.artifact.id) or head.assetId == current.artifact.assetId) then
		if current.pinned and inRollout(rollout) then
			setHold(false, nil) -- the pinned artifact is the head now (seq > appliedSeq here)
		end
		-- 0.4.2: adopted like a deploy message (reported, heartbeat first), e.g. a branch rollback whose message this
		-- server missed.
		adoptIfRunning(head, DEPLOY_REASONS[reason] ~= nil)
		appliedSeq = math.max(appliedSeq, seq)
		return
	end
	-- 0.2.3: a deploy rolled out to some servers only (`ro`). The others keep what they run (appliedSeq stays, so a
	-- wider rollout of the same deploy, or the next deploy, still reaches them); new servers boot it (no `current`).
	if current and not inRollout(rollout) then
		reportOnce(head, "skipped", { e = `outside the {rollout}% rollout` })
		return
	end
	-- 0.3.2 (P-K3): an artifact that failed on this server isn't run again automatically (a newer deploy still is).
	local failedWhy = failedBefore(head)
	if failedWhy then
		reportOnce(head, "skipped", { e = failedWhy })
		return
	end
	want(head, reason, jitter == true)
end

-- 0.3.8: every new good copy of the signed settings (Settings.luau) brings the dev lists, channels and the default
-- branch; a `typetorch access push` applies within seconds (the CLI pings servers).
Registry.onChange(function(state)
	Access.setConfig(state, Registry.known())
	-- 0.3.9: the settings decide what a branch is (defaultBranch, channels): the running generation's reported channel.
	if current then
		current.branchChannel = branchChannelOf(myBranch)
		replicatedRoot:SetAttribute("BranchChannel", current.branchChannel)
	end
	Fleet.refreshSettings() -- 0.3.8: the fleet API settings ride the same record
	-- 0.3.8: the running generation hears it (api:onSettingsChanged; the framework's analytics and liveConfig).
	local handler = current and current.settingsHandler
	if handler then
		task.spawn(handler, Registry.settings.copy())
	end
	-- Public servers run the default branch. The settings may arrive after boot (P-K5) or change it. 0.3.4: a public
	-- server the owner switched keeps the owner's branch.
	if myBranch and serverType() == "public" and not lastSwitch and typeof(state.defaultBranch) == "string" and state.defaultBranch ~= myBranch then
		print(`[TypeTorch] default branch is now {state.defaultBranch} (was {myBranch})`)
		myBranch = state.defaultBranch
		appliedSeq = -1 -- a new branch (from the signed settings, which game code can't forge); its newest head wins
	end
	for _, player in Players:GetPlayers() do
		sendDevStatus(player)
	end
	task.spawn(followHead, "registry", true)
end)

-- 0.3.2 (P-O1): a deploy message for this server's branch that a prod server refused (signature, channel) is a
-- "failed" report, so `deploy --wait` hears about a bad key or channel instead of timing out. At most one per 60 s per
-- server, since anything in the universe can publish forged messages; a later real outcome of that seq overwrites it.
local refusalReportAt = -math.huge
local function reportRefusal(detail, why: string)
	-- An old seq never: a forged copy must not overwrite the report of a deploy this server already applied.
	if typeof(detail.seq) ~= "number" or detail.seq <= appliedSeq or os.clock() - refusalReportAt < 60 then
		return
	end
	refusalReportAt = os.clock()
	reportOutcome(detail, "failed", { e = `refused: {why}` })
end

-- Deploy messages: {b = branch, a = assetId, i = artifactId, s = seq, c = commit, ch = channel, t = sent ms,
-- r = rollback?, ro = rollout % (0.2.3, 1-99)?, sig?, sigF? (0.3)}. Every server records the head (any branch) so
-- servers started later boot it (0.3.5: the CLI writes the durable copy too). With `ro`, only servers whose jobBucket is below
-- it swap; the others keep their current artifact (plans/12 P-R1). 0.3: on prod servers a message counts only with a
-- valid signature, `ch` = "prod" and a seq newer than the applied one (plans/03 "Signed prod messages").
local function onDeployMessage(message)
	local ok, data = pcall(HttpService.JSONDecode, HttpService, message.Data)
	if not ok or typeof(data) ~= "table" then
		return
	end
	-- 0.3.6: a kernel roll call ask ({ rc = 1, q, j, b, t }) rides this topic (no extra subscription); not a deploy.
	if data.rc == 1 then
		Fallback.onAsk(data)
		return
	end
	-- 0.3.8 (plans/20): the CLI wrote the signed settings ({ k = "settings", s = seq }): re-read them soon (debounced;
	-- the content is only a hint, the record is verified). Older kernels ignore it (no branch).
	if data.k == "settings" then
		Registry.settings.ping(data.s)
		return
	end
	-- 0.5.1 (plans/25 "Instant wake"): the backend's remote debug wake ({ k = "rd", j = JobId }; unsigned, Open Cloud).
	-- Only the named server acts, like a heartbeat reply's rd = 1 (rate-limited; the poll asks the backend). Not a
	-- deploy, so it never becomes lastMessage. Older kernels ignore it (no branch).
	if data.k == "rd" then
		RemoteDebug.onWake(data)
		return
	end
	-- 0.5.14 (plans/01 "Soft shutdown"): an owner-signed soft shutdown order ({ k = "ss", pv, by, t, n, sig, sigF }; no
	-- numeric `a`, so older kernels never take it for a deploy). SoftShutdown.luau checks it. Not a deploy.
	if data.k == "ss" then
		local module = script.Parent:FindFirstChild("SoftShutdown")
		if module then
			require(module).onOrder(data)
		else
			warn("[TypeTorch] soft shutdown order ignored: TypeTorchKernel.SoftShutdown is missing (map src/server/SoftShutdown.luau in the place project)")
		end
		return
	end
	-- 0.5.7 (plans/34): the backend's live map wake ({ k = "lm" }; unsigned, every server, rate-limited here): post
	-- positions every LM_INTERVAL s while the replies say lm. Older kernels ignore it (no branch).
	if data.k == "lm" then
		LiveDebug.onWake(data)
		return
	end
	lastMessage = {
		data = data,
		receivedMs = DateTime.now().UnixTimestampMillis,
		sentMs = if typeof(message.Sent) == "number" then math.floor(message.Sent * 1000) else nil,
	}
	if typeof(data.b) ~= "string" or typeof(data.a) ~= "number" then
		return
	end
	-- 0.2.3: `ro` must be a whole percent; 100 means everyone. Anything else is a malformed message: ignore all of it.
	local rollout = nil
	if data.ro ~= nil then
		if typeof(data.ro) ~= "number" or data.ro % 1 ~= 0 or data.ro < 1 or data.ro > 100 then
			warn(`[TypeTorch] deploy message for {data.b} ignored: bad rollout {tostring(data.ro)}`)
			return
		end
		rollout = if data.ro < 100 then data.ro else nil
	end
	local seq = tonumber(data.s)
	local channel = if data.ch == "prod" or data.ch == "dev" then data.ch else nil
	local timeOk, sentAt = pcall(DateTime.fromUnixTimestampMillis, if typeof(data.t) == "number" then data.t else nil)
	if not timeOk then
		sentAt = DateTime.now()
	end
	-- 0.3: the signatures travel with the head and the history, so other prod servers (and the dev menu) can check them.
	local t = if typeof(data.t) == "number" then data.t else nil
	local sig = if typeof(data.sig) == "string" and #data.sig <= 100 then data.sig else nil
	local sigF = if typeof(data.sigF) == "string" and #data.sigF <= 100 then data.sigF else nil
	-- `r`: 1 = rollback; "resign" (0.3) = the CLI re-signed the running head after `keys rotate` (same asset, new seq).
	local r = if data.r == 1 or data.r == "resign" then data.r else nil
	-- 0.3.6 (plans/18): a prod server records another branch's deploy only when it knows the branch (the settings'
	-- channels, the stored heads) or the message is signed, so forged messages can't grow the stored heads and the deployment list.
	if data.b ~= myBranch and requiresSignatures(myBranch) and not Registry.knowsBranch(data.b) and not ((sig ~= nil or sigF ~= nil) and Signing.verifyDeploy(data, sig, sigF)) then
		Registry.noteIgnoredBranch(data.b)
		return
	end
	-- Deployment history: this deploy plus the head it replaces (so heads from before 0.2.0 stay listed).
	local previous = Registry.branchHead(data.b)
	local entries = {
		{
			seq = seq,
			branch = data.b,
			channel = channel,
			artifactId = data.i,
			assetId = data.a,
			commit = data.c,
			at = sentAt:ToIsoDate(),
			rollback = if data.r == 1 then true else nil,
			r = r,
			rollout = rollout,
			t = t,
			sig = sig,
			sigF = sigF,
		},
	}
	if previous and typeof(previous.assetId) == "number" then
		table.insert(entries, {
			seq = previous.seq,
			branch = data.b,
			channel = previous.channel,
			artifactId = previous.artifactId,
			assetId = previous.assetId,
			commit = previous.commit,
			at = previous.deployedAt,
			rollback = previous.rollback,
			r = previous.r,
			t = previous.t,
			sig = previous.sig,
			sigF = previous.sigF,
		})
	end
	-- 0.3.2: the deployment entries go with the head: only the server whose MemoryStore update wins writes them durably.
	Registry.saveHead(data.b, {
		assetId = data.a,
		artifactId = data.i,
		seq = seq or 0,
		commit = data.c,
		channel = channel,
		deployedAt = DateTime.now():ToIsoDate(),
		rollback = if data.r == 1 then true else nil,
		r = r,
		rollout = rollout,
		t = t,
		sig = sig,
		sigF = sigF,
	}, entries)
	if data.b ~= myBranch then
		return
	end
	if localMode then
		print(`[TypeTorch] deploy {tostring(data.i)} for {data.b} not applied: this Studio session runs the local payload`)
		return
	end
	local signedOnly = requiresSignatures(myBranch)
	if signedOnly then
		-- `ro` isn't in the signed string (tt1), so a prod server ignores it (plans/03 "Fields outside the signature").
		rollout = nil
		if current and typeof(seq) == "number" and seq <= appliedSeq and data.i == current.artifact.id then
			return -- the deploy this server runs, delivered again
		end
		local detail = { branch = data.b, seq = seq, assetId = data.a, artifactId = data.i }
		local verified, why = verifyDeploy(data, sig, sigF)
		if not verified then
			refuse("deploy", why or "bad signature", detail)
			reportRefusal(detail, why or "bad signature")
			return
		end
		if data.ch ~= "prod" then
			refuse("deploy", `channel {tostring(data.ch)}, not prod`, detail)
			reportRefusal(detail, `channel {tostring(data.ch)}, not prod`)
			return
		end
		if typeof(seq) ~= "number" or seq <= appliedSeq then
			refuse("deploy", `seq {tostring(seq)} is not newer than the applied {appliedSeq} (replay?)`, detail)
			return
		end
	end
	local reportHead = { seq = seq, branch = data.b, artifactId = data.i, assetId = data.a }
	if current and (data.i == current.artifact.id or data.a == current.artifact.assetId) then
		-- Already running it (also a re-signed head, r = "resign": the stored head and appliedSeq move, no swap). A newer
		-- deploy of the pinned (or experiment) artifact ends the hold: it is the head now.
		if current.pinned and seq and seq > appliedSeq and inRollout(rollout) then
			setHold(false, nil)
		end
		if seq and seq > appliedSeq and r == "resign" then
			print(`[TypeTorch] re-signed head for {data.b}: {data.i} #{seq} (no swap)`)
		end
		if signedOnly then
			-- Verified above: it vouches for an unverified (boot fail-safe) generation running this asset.
			vouchFor(admit({ assetId = data.a, artifactId = data.i, seq = seq, commit = data.c, channel = channel, branch = data.b, t = t, r = r, rollback = if r == 1 then true else nil, sig = sig, sigF = sigF }, "signed"))
		end
		-- 0.3.2: already running it: reported "swapped" (d = 0). 0.4.2: the heartbeat with the new seq goes first (a
		-- branch rollback to the build a local rollback restored is the usual case).
		adoptIfRunning(reportHead, true)
		return
	end
	-- A pin holds until a newer deploy seq for this branch arrives (late or repeated messages don't undo it).
	if current and current.pinned and seq and seq <= appliedSeq then
		return
	end
	-- Outside a partial rollout: keep the current artifact (pinned or not). appliedSeq stays, see followHead.
	if current and not inRollout(rollout) then
		print(`[TypeTorch] deploy {data.i} for {data.b} rolled out to {rollout}%; this server (bucket {jobBucket(game.JobId)}) keeps {current.artifact.id}`)
		reportOnce(reportHead, "skipped", { e = `outside the {rollout}% rollout` })
		return
	end
	-- 0.3.2 (P-K3): an artifact that failed on this server isn't run again automatically.
	local failedWhy = failedBefore(reportHead)
	if failedWhy then
		print(`[TypeTorch] deploy {data.i} for {data.b} skipped: {failedWhy}`)
		reportOnce(reportHead, "skipped", { e = failedWhy })
		return
	end
	print(`[TypeTorch] {if r == 1 then "rollback" elseif r == "resign" then "re-signed head" else "deploy"} message for {data.b}: {data.i}{if rollout then ` ({rollout}% rollout)` else ""}{if signedOnly then " (signed)" else ""}`)
	local head = {
		assetId = data.a,
		artifactId = data.i,
		seq = seq,
		commit = data.c,
		channel = channel,
		branch = data.b,
		deployedAt = sentAt:ToIsoDate(),
		rollout = rollout,
		rollback = if data.r == 1 then true else nil,
		r = r,
		t = t,
		sig = sig,
		sigF = sigF,
	}
	if signedOnly then
		admit(head, "signed")
	end
	failing = nil -- a new deploy message: its own retries
	want(head, if r == 1 then "rollback" else "deploy", true)
end

-- Control (dev menu, /tt) ------------------------------------------------------------------------------------------

local function requireDev(player: Player?): (boolean, string?)
	if player and not Access.isDev(player) then
		return false, "not a dev"
	end
	return true, nil
end

-- Known branch names (registry + stored heads, cached for 30 s). Yields when the cache is stale.
local function knownBranches(): { string }
	local names = {}
	for name in Registry.state().branches do
		names[name] = true
	end
	for _, name in Registry.storedBranches() do
		names[name] = true
	end
	if myBranch then
		names[myBranch] = true
	end
	local list = {}
	for name in names do
		table.insert(list, name)
	end
	table.sort(list)
	return list
end

-- Same artifact: same asset, and the same deploy seq when both sides know it.
local function sameDeploy(a, entry): boolean
	if not a or a.assetId ~= entry.assetId then
		return false
	end
	return typeof(a.seq) ~= "number" or typeof(entry.seq) ~= "number" or a.seq == entry.seq
end

-- Every known deployment, newest first (Registry.deployments + known heads + this server's history). Yields.
local function deploymentEntries()
	local names = knownBranches()
	Registry.refreshDeployments()
	local heads = {}
	for _, name in names do
		local head = Registry.branchHead(name)
		if head and typeof(head.assetId) == "number" then
			table.insert(heads, {
				seq = head.seq,
				branch = name,
				channel = head.channel or Registry.channelOf(name),
				artifactId = head.artifactId,
				assetId = head.assetId,
				commit = head.commit,
				at = head.deployedAt,
				rollback = head.rollback,
				r = head.r,
				rollout = head.rollout,
				t = head.t,
				sig = head.sig,
				sigF = head.sigF,
			})
		end
	end
	-- Heads from before kernel 0.2.0 (or from missed messages) become permanent entries.
	Registry.recordDeployments(heads)
	local extra = {}
	local keep = table.clone(heads)
	for index, entry in history do
		local head = entry.head
		if head and typeof(head.assetId) == "number" then
			local seed = {
				seq = head.seq,
				branch = head.branch or entry.branch or myBranch,
				channel = head.channel,
				artifactId = head.artifactId,
				assetId = head.assetId,
				commit = head.commit,
				at = head.deployedAt,
				rollback = head.rollback,
				r = head.r,
				t = head.t,
				sig = head.sig,
				sigF = head.sigF,
			}
			table.insert(extra, seed)
			if index == #history then
				table.insert(keep, seed) -- the running generation is always listed
			end
		end
	end
	return Registry.deployments(extra, keep)
end

-- The artifact picker list: deployments newest first, each with `live` (its branch's current head) and `running`
-- (this server's current generation). 0.3: `verified` = { main, fallback } for signed entries (Signing.signatures:
-- each signature checked on its own, cached), nil for unsigned (dev) ones; the signatures themselves stay here.
local function artifacts()
	local list = deploymentEntries()
	for _, entry in list do
		entry.channel = entry.channel or Registry.channelOf(entry.branch)
		entry.live = sameDeploy(Registry.branchHead(entry.branch), entry)
		entry.running = current ~= nil and sameDeploy(current.artifact, entry)
		entry.verified = Signing.headSignatures(entry.branch, entry)
		entry.sig, entry.sigF = nil, nil
	end
	return list
end

-- A known deployment of `assetId` (arbitrary ids are refused), preferring `branch`.
local function findArtifact(assetId: number, branch: string?)
	local found = nil
	for _, entry in deploymentEntries() do
		if entry.assetId == assetId then
			if entry.branch == branch then
				return entry
			end
			found = found or entry
		end
	end
	return found
end

local function pinHead(entry)
	return {
		assetId = entry.assetId,
		artifactId = entry.artifactId,
		seq = entry.seq,
		commit = entry.commit,
		channel = entry.channel or Registry.channelOf(entry.branch),
		branch = entry.branch,
		deployedAt = entry.at,
		pinned = true,
		-- 0.3: the deploy's signatures, so a stored pin can be checked when a prod private server boots it.
		rollback = entry.rollback,
		r = entry.r,
		t = entry.t,
		sig = entry.sig,
		sigF = entry.sigF,
	}
end

-- The seq a pin on `branch` must stay at: the branch head's seq (or the pinned deploy's, if it's newer on that branch).
local function pinSeq(branch: string, entry): number
	local signedOnly = requiresSignatures(branch)
	local head = if signedOnly then signedHead(branch) else Registry.branchHead(branch)
	local seq = if head and typeof(head.seq) == "number" then head.seq else 0
	-- 0.5.10 (audit S5): on a signed-only server an entry's seq counts only when the entry verifies (the deployment list
	-- is game-writable: a forged seq of 2^53 would make this server ignore every later deploy).
	if entry.branch == branch and typeof(entry.seq) == "number" and (not signedOnly or trustedProd(branch, entry)) then
		seq = math.max(seq, entry.seq)
	end
	return seq
end

-- 0.3.2 (P-K3) last-known-good chain ---------------------------------------------------------------------------------
-- After a failure (a generation that failed to start or failed its health window; a deploy that failed while nothing
-- ran), the server tries, in order: its own generation history (newest first, so the generation that just ran comes
-- first), then its branch's deployment history (newest first), then on prod servers the BootstrapHeads entry. It skips
-- the failing artifact, everything in failedHere, Studio local payloads and repeats, and tries at most LKG_MAX_TRIES.
-- The prod rules stay exactly as they are: on a signed-only server a history head counts because it was admitted when
-- it ran ("one this server already ran", the boot fail-safe's head included, as before), a deployment entry only when
-- it verifies (signed prod, or the exact BootstrapHeads match), and swapTo's gate still checks every head.

local function lkgCandidates(exclude: number?): { any }
	local list, seen = {}, {}
	local signedOnly = requiresSignatures(myBranch)
	local function consider(head)
		if typeof(head) ~= "table" or localHeads[head] or typeof(head.assetId) ~= "number" then
			return
		end
		if head.assetId == exclude or failedHere[head.assetId] or seen[head.assetId] then
			return
		end
		if current and head.assetId == current.artifact.assetId then
			return
		end
		if signedOnly and (not admitted[head] or (admitted[head] == "rehearsal" and os.time() > rehearsalUntil)) then
			return
		end
		seen[head.assetId] = true
		table.insert(list, head)
	end
	for index = #history, 1, -1 do
		consider(history[index].head)
	end
	local ok, entries = pcall(deploymentEntries)
	if ok then
		for _, entry in entries do
			if entry.branch == myBranch and typeof(entry.assetId) == "number" and not seen[entry.assetId] then
				local head = pinHead(entry)
				head.pinned = nil
				if signedOnly and trustedProd(myBranch, head) then
					admit(head, if signedProd(myBranch, head) then "signed" else "bootstrap")
				end
				consider(head)
			end
		end
	else
		warn(`[TypeTorch] last-known-good: the deployment history is unreadable: {entries}`)
	end
	if signedOnly then
		consider(bootstrapFor(myBranch))
	end
	-- 0.3.6: never the backup (it has no asset id): when this chain runs nothing, Fallback's chain keeps the user's
	-- order, a build other servers run fine first, then the backup.
	return list
end

-- Runs the first last-known-good candidate that starts. Returns its swap report, or nil. Kernel threads only.
-- `options` (0.3.6): { quiet = no event or alert when nothing runs (the background recovery) }. While nothing runs, a
-- boot past FALLBACK_AT with a fallback ready stops here (Fallback.cutOff).
restoreLastKnownGood = function(exclude: number?, why: string, options)
	local quiet = typeof(options) == "table" and options.quiet == true
	if restoring or closing then
		return nil
	end
	if twinServer then
		warn(`[TypeTorch] the twin's build failed ({why}); a twin runs the snapshot's build only, no rollback`)
		return nil
	end
	if localMode then
		warn(`[TypeTorch] the local payload failed ({why}); fix it, then Stop + Play or Reload`)
		return nil -- Studio local payload: never swapped for an uploaded artifact
	end
	restoring = true
	while busy do
		task.wait(0.1)
	end
	local result, tries = nil, 0
	local ok, err = pcall(function()
		for _, head in lkgCandidates(exclude) do
			if tries >= Constants.LKG_MAX_TRIES or closing then
				break
			end
			if not current and not quiet and Fallback.cutOff() then
				print("[TypeTorch] last known good: out of boot time with a fallback ready; the rest are retried in the background")
				break
			end
			tries += 1
			print(`[TypeTorch] last known good after "{why}": trying {head.artifactId or `asset-{head.assetId}`}`)
			local report = swapTo(head, "auto-rollback")
			if report.ok then
				result = report
				break
			elseif report.queued then
				break -- another swap took over
			end
		end
	end)
	restoring = false
	if not ok then
		warn(`[TypeTorch] last-known-good failed: {err}`)
	end
	if result then
		Registry.logEvent({ action = "auto_rollback", to = result.artifactId, generation = result.generation, why = clip(why, 300), job = game.JobId })
	elseif quiet then
		return nil
	else
		warn(`[TypeTorch] no last-known-good artifact could run (after: {why}); {if current then `{current.artifact.id} keeps running` else "nothing runs"}`)
		Registry.logEvent({ action = "auto_rollback_failed", tries = tries, why = clip(why, 300), job = game.JobId })
		fleetAlert("critical", "lkg_exhausted", `no last-known-good artifact could run after: {why}`, nil)
	end
	return result
end

-- 0.3.2 (P-F1): the running generation failed its health window: mark it failed here, never retry its deploy
-- automatically (a newer deploy still applies), and run the last known good. Kernel threads only.
healthRollback = function(generation, why: string)
	while busy do
		task.wait(0.1)
	end
	if generation ~= current or generation.rolledBack or closing then
		return
	end
	if twinServer then
		-- A twin replays a bug: the build keeps running, and nothing (failure marks, outcomes) reaches the place's records.
		generation.rolledBack = true
		warn(`[TypeTorch] {generation.name} failed its health check on a twin ({why}); it keeps running (no rollback)`)
		return
	end
	generation.rolledBack = true
	local artifact, head = generation.artifact, generation.head
	warn(`[TypeTorch] {generation.name} failed its health check ({why}); rolling back`)
	markFailed(artifact.assetId, artifact.id, head.seq, `health: {why}`)
	if typeof(head.seq) == "number" then
		failing = { seq = head.seq, assetId = head.assetId, attempts = 1, nextAt = math.huge }
	end
	Registry.logEvent({ action = "health_rollback", from = artifact.id, assetId = artifact.assetId, seq = head.seq, why = clip(why, 300), job = game.JobId })
	fleetAlert("critical", "health_rollback", `{artifact.id} failed its health check: {why}`, { seq = head.seq, artifactId = artifact.id })
	local restored = restoreLastKnownGood(artifact.assetId, `{artifact.id}: {why}`)
	if not restored and not current and not closing then
		-- Every candidate failed after the unhealthy generation was stopped: a degraded game beats an empty server. It
		-- runs without a health window (Health.exempt), so this can't loop.
		warn(`[TypeTorch] nothing else runs: restarting {artifact.id} (degraded)`)
		Health.exempt(artifact.assetId, true)
		swapTo(head, "auto-rollback")
	end
	local to = restored and (restored.artifactId or restored.generation)
	Health.rolledBack({ from = artifact.id, to = to, why = clip(why, 300), at = os.time() })
	if generation.deploy then
		-- The deploy's outcome here: rolled back, or failed when nothing else could run (it keeps running, degraded).
		if restored then
			reportOutcome(head, "rolled_back", { e = `{why}; now {to}` })
		else
			reportOutcome(head, "failed", { e = `{why}; no last-known-good, it keeps running` })
		end
	end
end

local function reload(player: Player?)
	local allowed, why = requireDev(player)
	if not allowed then
		return { ok = false, error = why }
	end
	-- 0.3.1: a Studio session on the local payload reloads a fresh clone of it.
	local head = if localMode then localHead() else headFor(myBranch)
	if not head then
		if localMode then
			return { ok = false, error = "no ServerStorage.TypeTorchDev.Payload to reload" }
		end
		return { ok = false, error = `branch {myBranch} has no {if requiresSignatures(myBranch) then "signed " else ""}artifact` }
	end
	local kind = serverType()
	if storedPin and (kind == "private" or kind == "reserved") then
		-- Back to the branch head for good: drop the stored pin (keeps the branch).
		if privateRecords.write(game.PrivateServerId, myBranch, if player then player.UserId else 0, nil, nil, privateRecords.mac) then
			storedPin = false
		end
	end
	local report = swapTo(head, "reload", if player then player.UserId else nil)
	if report.ok and typeof(head.seq) == "number" then
		appliedSeq = head.seq -- P-K2: only once it runs
	end
	return report
end

-- 0.3.9: the branch's previous head for a server-local rollback when this server has no earlier generation (it booted
-- straight into the build being rolled back): the branch's heads (the durable head and its `prev` list, kept by the CLI
-- and by the kernel's durable writes), then its deployment history (records written before 0.3.9 have no `prev`),
-- newest first, older than what runs. On a server that requires signatures a head counts only when it verifies like a
-- current head does (signed for prod, or the exact BootstrapHeads match; the payload's Channel must still be "prod" at
-- mount). Yields (one DataStore read). Returns (head?, why?).
local function previousBranchHead()
	if not myBranch then
		return nil, "no branch"
	end
	local list, readError = Registry.previousHeads(myBranch)
	local entriesOk, entries = pcall(deploymentEntries)
	if entriesOk then
		for _, entry in entries do
			if entry.branch == myBranch and typeof(entry.assetId) == "number" then
				local head = pinHead(entry)
				head.pinned = nil
				table.insert(list, head)
			end
		end
	end
	local runningSeq = if current and typeof(current.artifact.seq) == "number" then current.artifact.seq else nil
	local signedOnly = requiresSignatures(myBranch)
	local refused, seen = 0, {}
	for _, candidate in list do
		local key = `{tostring(candidate.assetId)}#{tostring(candidate.seq)}`
		local older = runningSeq == nil or typeof(candidate.seq) ~= "number" or candidate.seq < runningSeq
		if not seen[key] and typeof(candidate.assetId) == "number" and older and not (current and candidate.assetId == current.artifact.assetId) then
			seen[key] = true
			local head = table.clone(candidate)
			head.prev = nil
			head.branch = myBranch
			if not signedOnly then
				return head, nil
			end
			if trustedProd(myBranch, head) then
				return admit(head, if signedProd(myBranch, head) then "signed" else "bootstrap"), nil
			end
			refused += 1
		end
	end
	if refused > 0 then
		return nil, `{refused} earlier head(s) of {myBranch} don't verify (this server takes only signed builds)`
	end
	return nil, if readError then `the stored heads are unreadable: {readError}` else nil
end

local function rollback(player: Player?)
	local allowed, why = requireDev(player)
	if not allowed then
		return { ok = false, error = why }
	end
	-- 0.3.9: by the RULES (as before 0.3.9's channel split): every public server, and servers on a prod-channel branch or
	-- artifact, roll back only for the owner.
	if player and current and current.rules == "prod" and not Access.isOwner(player) then
		return { ok = false, error = "only the owner can roll back a prod-channel server" }
	end
	for index = #history - 1, 1, -1 do
		local entry = history[index]
		if not current or entry.artifactId ~= current.artifact.id then
			Registry.logEvent({ action = "server_rollback", from = current and current.artifact.id, to = entry.artifactId, by = player and player.UserId, job = game.JobId })
			return swapTo(entry.head, "server-rollback", if player then player.UserId else nil)
		end
	end
	-- 0.3.9: nothing earlier ran on this server (a fresh server that booted straight into the build): the branch's
	-- previous head, still a server-local swap (appliedSeq stays, so it holds until the branch's next deploy).
	local head, missing = previousBranchHead()
	if head then
		print(`[TypeTorch] rollback: nothing earlier ran on this server; the branch's previous head {head.artifactId or `asset-{head.assetId}`}{if typeof(head.seq) == "number" then ` #{head.seq}` else ""}`)
		Registry.logEvent({ action = "server_rollback", from = current and current.artifact.id, to = head.artifactId, seq = head.seq, source = "branch", by = player and player.UserId, job = game.JobId })
		return swapTo(head, "server-rollback", if player then player.UserId else nil)
	end
	return {
		ok = false,
		error = `no earlier build on this server or in {myBranch or "this branch"}'s previous heads{if missing then ` ({missing})` else ""}. To roll the whole branch back: typetorch rollback {myBranch or "<branch>"}`,
	}
end

-- Swaps THIS server to a known artifact and holds it there until a newer deploy seq for this server's branch arrives.
-- Devs on private/reserved/studio servers; on public servers only the owner, and only prod-channel artifacts.
-- 0.2.3: `options.experiment = true` is an A/B experiment pin (owner only): ANY known artifact, any channel,
-- also on public servers. The effective channel stays "prod" there (public), so devtools stay read-only. It holds until
-- the next deploy of this server's branch (that reaches this server), an unpin, or the server closing; it is never
-- stored. `options.by` / `options.remote` come only from pin messages (Api.luau passes `experiment` alone).
-- 0.3: on prod servers (public; private on a prod branch) only signed remote pins (`options.signed`, set by
-- onPinMessage after it verified them) work; dev menu and /tt pins there are refused ("use the CLI: typetorch pin").
-- 0.3.4: and the owner's own pins (`options.owner`, set only by ownerSwitch: the owner's own client or /tt): any known
-- build, any channel, on this server only (modules only; never stored on a prod server, a restart couldn't verify it).
local PROD_PIN_ERROR = "prod servers take only signed pins: use the CLI (typetorch pin)"

local function pinArtifact(player: Player?, assetId: number, options)
	local allowed, why = requireDev(player)
	if not allowed then
		return { ok = false, error = why }
	end
	local ownerPin = typeof(options) == "table" and options.owner == true and player ~= nil
	if ownerPin and not Access.isOwner(player) then
		return { ok = false, error = "only the owner can load a build on this server" }
	end
	-- 0.3: say so before any lookup (the check below admits only signed pins on prod servers).
	if player and requiresSignatures(myBranch) and not ownerPin then
		return { ok = false, error = PROD_PIN_ERROR }
	end
	if typeof(assetId) ~= "number" then
		return { ok = false, error = "bad asset id" }
	end
	local experiment = typeof(options) == "table" and options.experiment == true
	local by = if player then player.UserId elseif typeof(options) == "table" and typeof(options.by) == "number" then options.by else nil
	local kind = serverType()
	if experiment and player and not Access.isOwner(player) then
		return { ok = false, error = "only the owner can start an experiment" }
	end
	if kind == "public" and player and not Access.isOwner(player) then
		return { ok = false, error = "only the owner can pin a public server" }
	end
	Registry.refreshStoredHead(myBranch, 3)
	local entry = findArtifact(assetId, myBranch)
	if not entry then
		return { ok = false, error = `asset {assetId} is not a known deployment` }
	end
	local channel = entry.channel or Registry.channelOf(entry.branch)
	if kind == "public" and channel ~= "prod" and not experiment and not ownerPin then
		return { ok = false, error = "dev-channel artifacts run on public servers only as an experiment" }
	end
	local head = pinHead(entry)
	if kind == "public" and not experiment and not ownerPin then
		head.requireChannel = "prod"
	end
	-- 0.3 (user decision): on prod servers only a signed remote pin (onPinMessage checked it) is a way in; 0.3.4: and
	-- the owner's own pin.
	local signedOnly = requiresSignatures(myBranch)
	if signedOnly then
		if typeof(options) == "table" and options.signed == true then
			admit(head, "pin")
		elseif ownerPin then
			admit(head, "owner")
		else
			if not player then
				refuse("pin", "an unsigned pin on a prod server", { assetId = assetId, by = by })
			end
			return { ok = false, error = PROD_PIN_ERROR }
		end
	end
	local seq = pinSeq(myBranch, entry)
	if experiment then
		head.experiment = { artifactId = entry.artifactId or `asset-{assetId}`, assetId = assetId, by = by, since = os.time() }
	elseif (kind == "private" or kind == "reserved") and not (ownerPin and signedOnly) then
		-- The pin survives a restart of this private server (until the branch gets a newer deploy).
		local pin = table.clone(head)
		pin.pinned = nil
		pin.deployedAt = nil
		pin.headSeq = seq
		local saved, err = privateRecords.write(game.PrivateServerId, myBranch, if player then player.UserId else 0, pin, nil, privateRecords.mac)
		if not saved then
			return { ok = false, error = `could not save the pin: {err}` }
		end
		storedPin = true
	end
	-- Deploy messages and the poll only move this server past `seq` (a newer deploy of its branch).
	appliedSeq = math.max(appliedSeq, seq)
	Registry.logEvent({
		action = "pin",
		experiment = experiment or nil,
		owner = ownerPin or nil,
		remote = (typeof(options) == "table" and options.remote == true) or nil,
		from = current and current.artifact.id,
		to = entry.artifactId or `asset-{assetId}`,
		assetId = assetId,
		branch = myBranch,
		channel = channel,
		serverType = kind,
		by = by,
		job = game.JobId,
	})
	if experiment then
		print(`[TypeTorch] experiment pin: {entry.artifactId or assetId} ({channel}) on this {kind} server, by {by or "?"}`)
	end
	if current and sameDeploy(current.artifact, entry) then
		-- Already running it: just hold it here.
		setHold(true, head.experiment)
		return { ok = true, generation = current.name, assetId = assetId, artifactId = current.artifact.id, pinned = true, experiment = experiment or nil }
	end
	local report = swapTo(head, "pin", by)
	report.pinned = report.ok or nil
	report.experiment = (report.ok and experiment) or nil
	return report
end

-- 0.2.3: ends this server's A/B experiment: back to its branch head (the server may then run a newer artifact than
-- before the experiment, e.g. one it skipped as outside a partial rollout). Remote unpins pass `assetId` to end only
-- that experiment. The owner on public servers, any dev elsewhere; `player` nil = a pin message (checked there).
local function unpin(player: Player?, by: number?, assetId: number?)
	local allowed, why = requireDev(player)
	if not allowed then
		return { ok = false, error = why }
	end
	if player and serverType() == "public" and not Access.isOwner(player) then
		return { ok = false, error = "only the owner can unpin a public server" }
	end
	local experiment = current and current.head.experiment
	if not experiment then
		return { ok = false, error = "no experiment on this server" }
	end
	if assetId ~= nil and experiment.assetId ~= assetId then
		return { ok = false, error = "another experiment runs here" }
	end
	by = if player then player.UserId else by
	Registry.logEvent({ action = "unpin", experiment = true, from = current.artifact.id, branch = myBranch, serverType = serverType(), by = by, job = game.JobId })
	print(`[TypeTorch] experiment {current.artifact.id} ended by {by or "?"}`)
	Registry.refreshStoredHead(myBranch, 3)
	local head = if localMode then localHead() else headFor(myBranch) -- 0.3.1: back to the local payload in Studio
	if not head or (not localHeads[head] and (typeof(head.assetId) ~= "number" or sameDeploy(current.artifact, head))) then
		setHold(false, nil) -- nothing else to run: just stop holding
		return { ok = true, generation = current.name, artifactId = current.artifact.id }
	end
	local report = swapTo(head, "reload", by)
	if report.ok then
		appliedSeq = math.max(appliedSeq, head.seq or 0)
	end
	return report
end

-- 0.3.4: a branch switch or build load is printed, logged and posted to the fleet API (info); status().switched shows it.
local function noteSwitch(player: Player?, code: string, text: string, branch: string, artifact: string?)
	local name = if player then player.Name else "?"
	local by = if player then player.UserId else nil
	lastSwitch = { by = by, name = name, at = os.time(), branch = branch, artifact = artifact }
	print(`[TypeTorch] {name} ({by or "?"}) {text}`)
	Registry.logEvent({ action = code, by = by, what = clip(text, 200), job = game.JobId })
	fleetAlert("info", code, `{name} ({by or "?"}) {text}`, nil, true)
end

-- Private, reserved and Studio servers: the stored switch (devs; it survives a restart). Public servers: ownerSwitch.
local function switchBranch(player: Player?, branch: string)
	local allowed, why = requireDev(player)
	if not allowed then
		return { ok = false, error = why }
	end
	local kind = serverType()
	if kind == "public" then
		return { ok = false, error = "only the owner switches a public server (dev menu or /tt branch)" }
	end
	Registry.refreshStoredHead(branch, 3)
	-- 0.3: a prod branch gives only a signed head (this server then requires signatures).
	local head = headFor(branch)
	if not head then
		return { ok = false, error = `no {if requiresSignatures(branch) then "signed " else ""}artifact on branch {branch}` }
	end
	-- 0.5.10 (audit C2): wait for a swap in flight (bounded) so this one runs now, not queued with its outcome lost.
	local lockDeadline = os.clock() + 30
	while (busy or restoring) and os.clock() < lockDeadline do
		task.wait(0.1)
	end
	if kind ~= "studio" then
		local saved, err = privateRecords.write(game.PrivateServerId, branch, if player then player.UserId else 0, nil, nil, privateRecords.mac)
		if not saved then
			return { ok = false, error = `could not save the branch: {err}` }
		end
		storedPin = false
	end
	myBranch = branch
	appliedSeq = head.seq or 0
	local report = swapTo(head, "branch", if player then player.UserId else nil)
	if report.ok then
		noteSwitch(player, "branch_switch", `switched this server to {branch} ({head.artifactId or head.assetId})`, branch)
	end
	return report
end

-- 0.3.4 OWNER SWITCH ---------------------------------------------------------------------------------------------------
-- What the dev menu's Switch and Load here send from the player's own client (CHANNEL_SWITCH), and /tt branch / pin.
-- Ordinary switches and pins, routed by server type:
--   { branch }: private/reserved/Studio servers take the stored switch (devs). Public servers: the owner only; the
--     server follows that branch for its lifetime (dev rules for a dev branch: ownerBranch; the signed head for a prod
--     one), never stored, so new servers still boot the signed prod head. Back to prod = a switch to the prod branch.
--   { assetId }: a normal pin of that known build on this server. On public servers and servers that take only signed
--     artifacts the owner's own pin (any channel, modules only, held until the next deploy of this server's branch);
--     elsewhere the dev pin.
-- No server API starts the owner's way in, so payload code can't act on another player's behalf.
ownerSwitch = function(player: Player, request)
	if typeof(player) ~= "Instance" or not player:IsA("Player") or player.Parent == nil then
		return { ok = false, error = "bad player" }
	end
	if typeof(request) ~= "table" then
		return { ok = false, error = "bad request" }
	end
	if closing then
		return { ok = false, error = "the server is closing" }
	end
	local kind = serverType()
	if typeof(request.branch) == "string" then
		local branch = request.branch
		if #branch == 0 or #branch > 64 or string.find(branch, "%c") then
			return { ok = false, error = "bad branch" }
		end
		if kind ~= "public" then
			return switchBranch(player, branch)
		end
		if not Access.isOwner(player) then
			return { ok = false, error = "only the owner can switch a public server" }
		end
		if branch == myBranch then
			return { ok = false, error = `this server already runs {branch}` }
		end
		Registry.refreshStoredHead(branch, 3)
		local devRules = trustedChannelOf(branch) == "dev"
		local head = if devRules then Registry.branchHead(branch) else signedHead(branch)
		if not head or typeof(head.assetId) ~= "number" then
			return { ok = false, error = `no {if devRules then "" else "signed "}build on {branch}` }
		end
		-- 0.5.10 (audit C2): wait for a swap in flight (bounded): a queued swap's outcome is lost, and this server would
		-- keep the new branch's rules over the old build if it later failed.
		local lockDeadline = os.clock() + 30
		while (busy or restoring) and os.clock() < lockDeadline do
			task.wait(0.1)
		end
		local old = { myBranch, appliedSeq, ownerBranch, lastSwitch }
		ownerBranch = if devRules then branch else nil
		myBranch = branch
		appliedSeq = if typeof(head.seq) == "number" then head.seq else 0
		lastSwitch = { by = player.UserId, name = player.Name, at = os.time(), branch = branch } -- keeps it off the default
		local report = swapTo(head, "branch", player.UserId)
		if not report.ok and not report.queued and report.stage ~= "start" then
			myBranch, appliedSeq, ownerBranch, lastSwitch = old[1], old[2], old[3], old[4] -- the old generation still runs
			return report
		end
		noteSwitch(player, "branch_switch", `switched this server to {branch} ({head.artifactId or head.assetId}{if typeof(head.seq) == "number" then ` #{head.seq}` else ""})`, branch)
		return report
	end
	if typeof(request.assetId) == "number" then
		if kind ~= "public" and not requiresSignatures(myBranch) then
			return pinArtifact(player, request.assetId) -- a dev server: the dev pin
		end
		if not Access.isOwner(player) then
			return { ok = false, error = "only the owner can load a build on this server" }
		end
		local report = pinArtifact(player, request.assetId, { owner = true })
		if report.ok then
			local artifact = report.artifactId or `asset-{request.assetId}`
			noteSwitch(player, "build_load", `loaded {artifact} on this server`, myBranch, artifact)
		end
		return report
	end
	return { ok = false, error = "bad request" }
end

-- The requesting player's own client asks (CHANNEL_SWITCH, tagged "*"): the kernel acts for that Player only.
do -- (scoped: the main chunk is near Luau's 200-local limit)
	local lastRequest: { [Player]: number } = {}
	Players.PlayerRemoving:Connect(function(player)
		lastRequest[player] = nil
	end)
	Transport.onKernel(Constants.CHANNEL_SWITCH, function(player: Player, request)
		if typeof(request) ~= "table" then
			return
		end
		local id = if typeof(request.id) == "number" then request.id else nil
		local function reply(result)
			Transport.kernelSend(player, Constants.CHANNEL_SWITCH, {
				id = id,
				ok = result.ok == true,
				error = if result.error ~= nil then clip(tostring(result.error), 200) else nil,
				generation = if typeof(result.generation) == "string" then result.generation else nil,
				queued = result.queued == true or nil,
			})
		end
		local now = os.clock()
		if lastRequest[player] and now - lastRequest[player] < Constants.SWITCH_GAP then
			reply({ ok = false, error = `one switch per {Constants.SWITCH_GAP} s` })
			return
		end
		lastRequest[player] = now
		spawnOnKernel(function()
			local ok, result = pcall(ownerSwitch, player, {
				branch = if typeof(request.branch) == "string" then request.branch else nil,
				assetId = if typeof(request.assetId) == "number" then request.assetId else nil,
			})
			reply(if ok and typeof(result) == "table" then result else { ok = false, error = tostring(result) })
		end)
	end)
end

-- 0.2.2: a reload that game code can offer (an owner panel). Only the owner, decided here. The swap runs on
-- a kernel thread (spawnOnKernel): the caller is a thread of the generation the reload stops, and the hard stop would
-- kill it, and the swap with it, halfway through. Returns at once.
local function requestReload(player: Player)
	if typeof(player) ~= "Instance" or not player:IsA("Player") then
		return { ok = false, error = "bad player" }
	end
	if not Access.isOwner(player) then
		return { ok = false, error = "only the owner can reload" }
	end
	if not localMode and not Registry.branchHead(myBranch) then
		return { ok = false, error = `branch {myBranch} has no artifact` }
	end
	spawnOnKernel(reload, player)
	return { ok = true, queued = true, reason = "reload" }
end

-- 0.3.2 (P-K7): client generation reports ------------------------------------------------------------------------------
-- Each client tells the kernel (channel __tt/client, tagged "*") how its generation start went, after its one retry:
-- { g = generation name, ok, e = error?, ms, retried? }. Untrusted input: checked field by field, kept per player, shown
-- in status().clients and the dev menu. It never triggers a rollback (a player could fake it).
local clientStatus: { [Player]: any } = {}
local clientSummary -- () -> summary (below)
do -- (scoped: the main chunk is near Luau's 200-local limit)
	local clientFailures = 0
	local clientWarnAt = -math.huge
	local lastClientFailure = nil

	-- 0.5.10 (audit S7): untrusted clients report at most CLIENT_REPORTS_PER_MINUTE times a minute (a real client
	-- reports once per generation start, plus its retry and a re-sent start); the rest are dropped.
	local reportTimes: { [Player]: { number } } = {}
	Players.PlayerRemoving:Connect(function(player)
		reportTimes[player] = nil
	end)
	local function onClientStatus(player: Player, info)
		if typeof(info) ~= "table" or typeof(info.g) ~= "string" or #info.g == 0 or #info.g > 120 then
			return
		end
		local times = reportTimes[player] or {}
		reportTimes[player] = times
		local now = os.clock()
		while times[1] and now - times[1] >= 60 do
			table.remove(times, 1)
		end
		if #times >= (Constants.CLIENT_REPORTS_PER_MINUTE or 20) then
			return
		end
		table.insert(times, now)
		local ok = info.ok == true
		local entry = {
			generation = info.g,
			ok = ok,
			error = if not ok and info.e ~= nil then clip(tostring(info.e), 200) else nil,
			ms = if typeof(info.ms) == "number" and info.ms == info.ms then math.clamp(math.floor(info.ms), 0, 10 ^ 7) else nil,
			retried = info.retried == true or nil,
			resent = info.resent == true or nil, -- 0.3.6: the start of the client code the server re-sent
			at = os.time(),
		}
		clientStatus[player] = entry
		-- 0.3.6: failed after its own retry: the server re-sends the client code once; failed again: the player moves.
		Fallback.onClientReport(player, { g = entry.generation, ok = ok, retried = entry.retried, resent = entry.resent })
		if not ok then
			clientFailures += 1
			lastClientFailure = { userId = player.UserId, generation = entry.generation, error = entry.error, at = entry.at }
			if os.clock() - clientWarnAt >= 10 then
				clientWarnAt = os.clock()
				warn(`[TypeTorch] {player.Name}'s client failed to start {entry.generation}{if entry.retried then " (after a retry)" else ""}: {entry.error or "?"}`)
			end
		end
	end
	Transport.onKernel(Constants.CHANNEL_CLIENT, onClientStatus)

	-- { players, reported, ok, failed, behind (reported another generation than the running one), failures (since boot),
	-- lastFailure? }.
	clientSummary = function()
		local resent, moved = Fallback.clientCounts() -- 0.3.6
		local summary = { players = #Players:GetPlayers(), reported = 0, ok = 0, failed = 0, behind = 0, failures = clientFailures, lastFailure = lastClientFailure, resent = resent or 0, moved = moved or 0 }
		for _, entry in clientStatus do
			summary.reported += 1
			if entry.ok then
				summary.ok += 1
			else
				summary.failed += 1
			end
			if current and entry.generation ~= current.name then
				summary.behind += 1
			end
		end
		return summary
	end
end

-- Reserves a server on `branch` and teleports the player there. With `assetId` (a known deployment), the new server
-- boots pinned to that artifact.
local function newServer(player: Player, branch: string, assetId: number?)
	local allowed, why = requireDev(player)
	if not allowed then
		return { ok = false, error = why }
	end
	if typeof(branch) ~= "string" or branch == "" then
		return { ok = false, error = "bad branch" }
	end
	if assetId ~= nil and typeof(assetId) ~= "number" then
		return { ok = false, error = "bad asset id" }
	end
	Registry.refreshStoredHead(branch, 3)
	local pin = nil
	if assetId ~= nil then
		local entry = findArtifact(assetId, branch)
		if not entry then
			return { ok = false, error = `asset {assetId} is not a known deployment` }
		end
		pin = pinHead(entry)
		pin.pinned = nil
		pin.deployedAt = nil
		pin.headSeq = pinSeq(branch, entry)
	elseif not Registry.branchHead(branch) then
		return { ok = false, error = `no artifact on branch {branch}` }
	end
	if RunService:IsStudio() then
		return { ok = false, error = "teleports don't work in Studio" }
	end
	local ok, code, privateServerId = pcall(TeleportService.ReserveServer, TeleportService, game.PlaceId)
	if not ok then
		return { ok = false, error = tostring(code) }
	end
	-- 0.3.2: the access code goes in the record too (server-only), so the new server can give it in its fleet status
	-- (`k`) and Manage > Servers can join it.
	local saved, err = privateRecords.write(privateServerId, branch, player.UserId, pin, code, privateRecords.mac)
	if not saved then
		return { ok = false, error = `could not save the branch: {err}` }
	end
	if pin then
		Registry.logEvent({ action = "pin_server", to = pin.artifactId or `asset-{assetId}`, assetId = assetId, branch = branch, by = player.UserId, job = game.JobId })
	end
	local options = Instance.new("TeleportOptions")
	options.ReservedServerAccessCode = code
	local teleported, teleportError = pcall(TeleportService.TeleportAsync, TeleportService, game.PlaceId, { player }, options)
	return { ok = teleported, error = if teleported then nil else tostring(teleportError), branch = branch, assetId = assetId }
end

local function branchList()
	local list = {}
	for _, name in knownBranches() do
		local head = Registry.branchHead(name)
		if not head then
			continue
		end
		table.insert(list, {
			name = name,
			-- The head artifact's channel when the settings don't configure the branch (a promoted prod build: "prod").
			channel = Registry.channelOf(name),
			-- 0.5.2: what the branch is, as status() reports for this server's branch (the dev menu's Builds heading).
			branchChannel = branchChannelOf(name),
			artifactId = head.artifactId,
			assetId = head.assetId,
			commit = head.commit,
			seq = head.seq,
			deployedAt = head.deployedAt,
			by = head.by,
		})
	end
	return list
end

-- 0.3.2: failedHere as a list, newest first.
local function failedList()
	local list = {}
	for _, entry in failedHere do
		table.insert(list, table.clone(entry))
	end
	table.sort(list, function(a, b)
		return a.at > b.at
	end)
	return list
end

-- The running artifact for status(): a copy with `verified` (0.3, { main, fallback } or nil for unsigned).
local function runningArtifact()
	if not current then
		return nil
	end
	local artifact = table.clone(current.artifact)
	artifact.verified = if current.unverified then nil else Signing.headSignatures(artifact.branch or myBranch, current.head)
	return artifact
end

local function status()
	local copy = {}
	for index, entry in history do
		copy[index] = { name = entry.name, artifactId = entry.artifactId, at = entry.at, reason = entry.reason, loadSeconds = entry.loadSeconds, swapSeconds = entry.swapSeconds }
	end
	return {
		jobId = game.JobId,
		placeId = game.PlaceId,
		placeVersion = game.PlaceVersion,
		serverType = serverType(),
		branch = myBranch,
		-- 0.3.9: `channel` = what the branch is ("prod" only for the default branch or one the settings configure prod);
		-- `rules` = what this server enforces ("prod" on every public server: read-only devtools for non-owners, signed
		-- deploys, owner-only rollbacks). Before 0.3.9 `channel` held the rules.
		channel = if myBranch then branchChannelOf(myBranch) else nil,
		rules = if current then current.rules elseif myBranch then rulesFor(myBranch, nil) else nil,
		pinned = current ~= nil and current.pinned == true,
		startedAt = startedAt,
		uptime = os.time() - startedAt,
		generation = current and {
			name = current.name,
			number = current.number,
			startedAt = current.startedAt,
			uptime = os.time() - current.startedAt,
			artifact = runningArtifact(),
		},
		history = copy,
		lastMessage = lastMessage,
		players = #Players:GetPlayers(),
		maxPlayers = Players.MaxPlayers,
		kernelVersion = Constants.KERNEL_VERSION,
		kernelApi = Constants.KERNEL_API,
		-- 0.3.8: the last failed settings read (nil once a read works again).
		registryError = if Registry.configSettled() and not Registry.connected() then Registry.readError() else nil,
		-- 0.3.8 (plans/20): the signed settings record: { state, seq?, at?, age?, verifiedBy?, fields, reads, error?,
		-- errorAt?, refused? } (never a value: it holds tokens).
		settings = Registry.settings.status(),
		-- 0.3.8: detached jobs (api:runDetached): { running, started, finished, failed, slow, max, oldest?, lastError? }.
		detached = Api.detachedStatus(),
		memoryMb = Stats:GetTotalMemoryUsageMb(),
		luaHeapKb = collectgarbage("count"),
		appliedSeq = appliedSeq,
		-- 0.2.3: { artifactId, assetId, by, since } while this server runs an A/B experiment pin.
		experiment = if current and current.head.experiment then table.clone(current.head.experiment) else nil,
		-- 0.2.3: this server's bucket (0-99) for rollouts and random A/B pins: it takes `ro`/`pct` above it.
		rolloutBucket = if game.JobId ~= "" then jobBucket(game.JobId) else nil,
		lastPin = lastPin,
		-- 0.3 (P-V1): the kernel build stamped by `typetorch kernel deploy` (KernelCommit / KernelHash attributes).
		kernelBuild = KERNEL_BUILD,
		kernelHash = KERNEL_HASH,
		-- 0.3: signatures. `signedOnly`: this server takes only signed prod artifacts. Full trust state: api:keys().
		signedOnly = requiresSignatures(myBranch),
		-- 0.3: a signed-only server with no trusted head for its branch (no verified head, no bootstrap head): it runs
		-- nothing new until a signed deploy arrives (it keeps polling and re-reading the keys on the normal schedule).
		noTrustedHead = if requiresSignatures(myBranch) and myBranch and not headFor(myBranch) then true else nil,
		-- 0.3 boot fail-safe: the running generation came from an UNVERIFIED stored head (no verified head loaded at boot).
		unverified = if current and current.unverified then true else nil,
		signing = Signing.summary(),
		rejected = rejectedInfo(),
		-- 0.3.1: the running generation is the Studio local payload (ServerStorage.TypeTorchDev.Payload).
		localPayload = if current and current.localPayload then true else nil,
		-- 0.3.2: the kernel's own fleet API sender ({ enabled, settings, host, queued, sent, failed, dropped, alerts,
		-- lastOkAt?, lastError?, lastStatus? }; never the token).
		fleet = Fleet.info(),
		-- 0.3.2 (P-F1): { state = "ok" | "failed" | "unverified" | "degraded" | "backup", errors, lastError?,
		-- lastErrorAt?, startFailed?, windowLeft? (seconds of the health window left), lastRollback? = { from, to?, why,
		-- at } }; 0.3.7: the running build's thresholds limit, window, rollback, source ("payload" | "default"), invalid?
		-- and kept? (Health.info).
		health = Health.info(),
		-- 0.3.2 (P-K3): artifacts that failed on this server (never run again automatically), newest first.
		failed = failedList(),
		-- 0.3.2 (P-O1): deploy reports given out ({ total, kept, listeners }; api:deployReports() has them).
		reports = { total = reportsTotal, kept = #recentReports, listeners = #reportListeners },
		-- 0.3.2 (P-K7): client generation reports.
		clients = clientSummary(),
		-- 0.3.4: the last branch switch or build load here: { by, name, at, branch, artifact? }.
		switched = if lastSwitch then table.clone(lastSwitch) else nil,
		-- 0.3.6 (never an empty server): the backup baked into the place runs (flagged like the boot fail-safe), and the
		-- hold, peers, backup, recovery and moves ({ hold, backup, peers, chain, recovery, moving, clients }).
		backup = if current and current.backup then true else nil,
		fallback = Fallback.status(),
		-- 0.5.14: { drain?, lobby?, arrivals?, skipped? } once a soft shutdown touched this server (SoftShutdown.status).
		softShutdown = (function()
			local module = script.Parent:FindFirstChild("SoftShutdown")
			return if module then require(module).status() else nil
		end)(),
		-- 0.3.8: game messaging on the held topic and the roll call (Messaging.status); nil without the module.
		messaging = if Messaging.missing then nil else Messaging.status(),
		-- 0.4.0 (problem 19): error reports ({ enabled, host?, kinds, waiting, seen, sent, requests, failed, rejected,
		-- dropped, failures, retryIn?, lastOkAt?, lastError?, top }; templates only, never a raw message or the key).
		errors = Errors.info(),
		-- 0.4.0 (problem 25): the budget summary the heartbeat carries (`bu`); the full view is api:budget().
		budget = Budget.summary(),
		-- 0.4.2: server TPS over the last minute { a = average, m = the slowest second, p = physics FPS, s = seconds
		-- counted }; nil before the first second (the heartbeat's `pf` is the same over the heartbeat interval).
		perf = Budget.perf(),
		-- 0.5.0 (plans/25): remote debug ({ state = "off" | "polling" | "held", sessions, polls, commands, answered,
		-- refused, failed, timeouts, redacted, lastPollAt?, lastCommandAt?, lastOp?, lastError?; 0.5.1: wakes,
		-- wakesIgnored, lastWakeAt? }; never a command's contents, the URL or the key).
		remoteDebug = RemoteDebug.info(),
		-- 0.5.7 (plans/34): live debug ({ state = "off" | "watch" | "lm" | "held", declared? { hash, columns, commands,
		-- streams }, column and stream counters, posts, failed, dropped, oversize, lmWakes, lmIgnored, lastPostAt?,
		-- lastMode?, stopReason?, lastError? }; never a value, the URL or the key).
		liveDebug = LiveDebug.info(),
		-- 0.5.3: debug bundles ({ enabled, stopped?, triggered, max, pending?, sent, failed, skipped, trimmed, lastId?,
		-- lastCode?, lastAt?, lastBytes?, lastError?, lastStatus?, closingId?, lastFailureAt? }; never the URL or the key).
		bundles = Bundle.info(),
	}
end

-- 0.3: the trust state for devs (api:keys(); the dev menu's Artifact > Signing): Signing.keys() plus this server's
-- rejections and whether it requires signatures.
local function keysInfo()
	local info = Signing.keys()
	info.signedOnly = requiresSignatures(myBranch)
	info.noTrustedHead = if info.signedOnly and myBranch and not headFor(myBranch) then true else nil
	info.unverified = if current and current.unverified then true else nil
	info.rejected = rejectedInfo()
	info.refusals = table.clone(refusals)
	info.privateRecordKey = privateRecords.state -- audit S2.1: "baked" | "missing" | "malformed" (never the key)
	return info
end

-- 0.2.3: the running A/B experiment ({ artifactId, assetId, by, since }) or nil. Also the framework's feature test.
local function experimentInfo()
	return if current and current.head.experiment then table.clone(current.head.experiment) else nil
end

-- Remote pins (A/B), 0.2.3 --------------------------------------------------------------------------------------------
-- Topic TypeTorch/pin: { j = { jobId... }?, pct = 1-100?, a = assetId (absent only for unpin), b = branch, by = userId,
-- t = sent ms, unpin = true? }. A server acts when it is on branch `b` (any server type but Studio) and its JobId is in
-- `j`, or `pct` is set and its jobBucket is below it. Pins are experiment pins (pinArtifact with experiment = true;
-- the artifact must be a known deployment); `unpin` ends an experiment (only one on asset `a`, if given).
-- TRUST (0.3): prod servers act only on pins signed like deploy messages (`sig` / `sigF` over the pin canonical
-- string, plans/03; the CLI signs them). Dev servers still take unsigned pins. Also: strict fields, a 120 s freshness
-- window (the signed `t`), and `by` must be an owner (0.3.4: no admins). The framework's Manage > Servers publishes
-- unsigned pins (admin.ab, owners only, rate-limited), so those reach dev servers only.

local checkPinMessage -- (data) -> (ok, why?)
do -- (scoped: the main chunk is near Luau's 200-local limit)
	local JOB_ID_PATTERN = "^[%w%-]+$"

	local function wholeNumber(value, low: number, high: number): boolean
		return typeof(value) == "number" and value == value and value % 1 == 0 and value >= low and value <= high
	end

	-- Returns (ok, why).
	checkPinMessage = function(data): (boolean, string?)
		if typeof(data.b) ~= "string" or #data.b == 0 or #data.b > 64 or string.find(data.b, "%c") then
			return false, "bad branch"
		end
		if not wholeNumber(data.by, 1, 2 ^ 53) then
			return false, "bad by"
		end
		if typeof(data.t) ~= "number" or math.abs(DateTime.now().UnixTimestampMillis - data.t) > Constants.PIN_MAX_AGE * 1000 then
			return false, "stale or bad t"
		end
		if data.unpin ~= nil and typeof(data.unpin) ~= "boolean" then
			return false, "bad unpin"
		end
		if data.a ~= nil or data.unpin ~= true then
			if not wholeNumber(data.a, 1, 2 ^ 53) then
				return false, "bad asset id"
			end
		end
		if data.pct ~= nil and not wholeNumber(data.pct, 1, 100) then
			return false, "bad pct"
		end
		if data.j ~= nil then
			if typeof(data.j) ~= "table" then
				return false, "bad j"
			end
			local count = 0
			for key, jobId in data.j do
				count += 1
				if typeof(key) ~= "number" or typeof(jobId) ~= "string" or #jobId == 0 or #jobId > 64 or not string.match(jobId, JOB_ID_PATTERN) then
					return false, "bad job id"
				end
			end
			if count == 0 or count ~= #data.j or count > 100 then
				return false, "bad j"
			end
		end
		if data.j == nil and data.pct == nil then
			return false, "no target"
		end
		return true, nil
	end
end

local seenPins: { [string]: number } = {} -- 0.5.10: signed pins this server acted on (the signed text -> os.clock())
local function onPinMessage(message)
	local ok, data = pcall(HttpService.JSONDecode, HttpService, message.Data)
	if not ok or typeof(data) ~= "table" then
		return
	end
	local valid, why = checkPinMessage(data)
	if not valid then
		warn(`[TypeTorch] pin message ignored: {why}`)
		return
	end
	local kind = serverType()
	if data.b ~= myBranch or kind == "studio" or game.JobId == "" then
		return
	end
	local listed = false
	for _, jobId in data.j or {} do
		if jobId == game.JobId then
			listed = true
			break
		end
	end
	if not listed and not (data.pct ~= nil and jobBucket(game.JobId) < data.pct) then
		return
	end
	-- 0.3: prod servers act only on signed pins (and unpins), over the pin canonical string (plans/03).
	local signedOnly = requiresSignatures(myBranch)
	if signedOnly then
		local verified, whyNot = verifyPin(data)
		if not verified then
			refuse("pin", whyNot or "bad signature", { assetId = data.a, by = data.by, unpin = data.unpin or nil })
			return
		end
	end
	-- 0.5.10 (audit S6): a signed pin is good once per server: one seen before, or sent before the last pin this server
	-- acted on, is a replay (within PIN_MAX_AGE, an old pin re-sent after an unpin would re-pin the server).
	if signedOnly then
		local now = os.clock()
		for sig, at in seenPins do
			if now - at > Constants.PIN_MAX_AGE * 2 then
				seenPins[sig] = nil
			end
		end
		-- The signed text, not the signatures: only one of sig / sigF is checked, so the other could be changed at will.
		local sigKey = Signing.pinCanonical(data) or ""
		if seenPins[sigKey] or (lastPin and typeof(lastPin.sentMs) == "number" and data.t < lastPin.sentMs) then
			warn(`[TypeTorch] pin message ignored: a replay (seen before, or sent before the last pin this server acted on)`)
			return
		end
		seenPins[sigKey] = now
	end
	if not Access.isOwnerUserId(data.by) then
		warn(`[TypeTorch] pin message ignored: {data.by} is not an owner`)
		return
	end
	lastPin = {
		assetId = data.a,
		unpin = data.unpin or nil,
		by = data.by,
		pct = data.pct,
		listed = listed,
		receivedMs = DateTime.now().UnixTimestampMillis,
		sentMs = data.t,
	}
	local report
	if data.unpin then
		report = unpin(nil, data.by, data.a)
	else
		-- Random picks across many public servers: spread the loads like deploys do.
		if not listed and kind == "public" then
			task.wait(math.random() * Constants.PUBLIC_JITTER_SECONDS)
		end
		report = pinArtifact(nil, data.a, { experiment = true, by = data.by, remote = true, signed = signedOnly })
	end
	lastPin.ok = report.ok
	lastPin.error = report.error
	print("[TypeTorch] pin message " .. HttpService:JSONEncode(report))
end

-- 0.3.2: game code (the framework's dev menu, owner panels) calls these from its own threads; each runs on a kernel
-- thread (busy-flag hazard) and the caller waits for the report, unless its generation is swapped out meanwhile.
local function onKernel(fn)
	return function(...)
		return callOnKernel(fn, ...)
	end
end

-- 0.3.8: game messaging (Messaging.luau). Subscriptions and the sender run on kernel threads (a generation's hard stop
-- must not end them); messages that arrive while a swap runs are kept for the next generation.
Messaging.configure({
	jobId = game.JobId,
	placeVersion = game.PlaceVersion,
	self = function()
		return {
			b = myBranch,
			c = branchChannelOf(myBranch), -- 0.3.9: what the branch is (before: the rules, "prod" on every public server)
			s = serverType(),
		}
	end,
	swapping = function()
		return busy or current == nil
	end,
	closing = function()
		return closing
	end,
	onKernel = spawnOnKernel,
	warn = warn,
	print = print,
	count = Budget.count, -- 0.4.0: the budget view (subscriptions: kernel; game publishes: game)
})

Api.init({
	-- 0.5.14 (api:onSoftShutdown): the generation's soft shutdown handlers { save?, restore?, notice? }.
	setSoftHandlers = function(generation, handlers)
		generation.softHandlers = handlers
		local module = script.Parent:FindFirstChild("SoftShutdown")
		if module and generation == current then
			require(module).handlersChanged()
		end
	end,
	-- 0.4.0: error reports (api:setAnalyticsId) and the budget view (api:budgetCount, api:budget).
	Errors = Errors,
	Budget = Budget,
	KERNEL_API = Constants.KERNEL_API,
	KERNEL_VERSION = Constants.KERNEL_VERSION,
	-- 0.3.8: nil when the place doesn't map Messaging.luau (the API then has no messaging methods).
	Messaging = if Messaging.missing then nil else Messaging,
	-- 0.5.7: nil when the place doesn't map LiveDebug.luau (the API then has no debugDeclare & co.).
	LiveDebug = if LiveDebug.missing then nil else LiveDebug,
	-- 0.5.10: api:clientLogs (RemoteDebug.clientLogs, pcalled); nil when the place doesn't map RemoteDebug.luau.
	clientLogs = if RemoteDebug.missing
		then nil
		else function(player: any, since: any)
			local isPlayer, userId = pcall(function()
				return player:IsA("Player") and player.UserId
			end)
			if not isPlayer or typeof(userId) ~= "number" then
				return { ok = false, error = "bad_args" }
			end
			if Players:GetPlayerByUserId(userId) ~= player then
				return { ok = false, error = "not_in_server" }
			end
			local from = if typeof(since) == "number" and since == since and since >= 0 then since else 0
			local ok, result = pcall(RemoteDebug.clientLogs, player, from)
			if not ok then
				return { ok = false, error = string.sub(tostring(result), 1, 200) }
			end
			return { ok = true, entries = result }
		end,
	-- 0.3.8 (plans/20): the signed settings, server only.
	settings = function()
		return Registry.settings.copy()
	end,
	settingsStatus = function()
		return Registry.settings.status()
	end,
	-- 0.3.8: detached jobs run on kernel threads; their errors never count toward a generation's health.
	onKernel = spawnOnKernel,
	logError = logError,
	Constants = Constants,
	Access = Access,
	Transport = Transport,
	Logs = Logs,
	serverType = serverType,
	status = status,
	branchList = branchList,
	artifacts = artifacts,
	reload = onKernel(reload),
	rollback = onKernel(rollback),
	switchBranch = onKernel(switchBranch),
	pinArtifact = onKernel(pinArtifact),
	newServer = newServer,
	requestReload = requestReload,
	unpin = onKernel(unpin),
	experiment = experimentInfo,
	-- 0.3
	KERNEL_BUILD = KERNEL_BUILD,
	keys = keysInfo,
	-- 0.3.2
	reportError = Health.reportError,
	fleetStatus = fleetStatus,
	addReportListener = addReportListener,
	deployReports = function()
		local list = {}
		for index, report in recentReports do
			list[index] = table.clone(report)
		end
		return list
	end,
	accessCode = function()
		return if serverType() == "reserved" then ownAccessCode else nil
	end,
	-- 0.5.9: api:reserveServer(options?): reserves a server for the GAME's own teleport and records it in the private
	-- branch registry on THIS server's branch (as newServer does, with no pin), so it boots this branch's head instead
	-- of the universe's default branch. Never another branch: prod game code must not be able to start dev builds.
	-- No teleport, no dev check (the caller is the game's server code), at most RESERVE_PER_MINUTE a minute per server.
	-- Returns { ok, accessCode?, privateServerId?, branch?, pinned?, error? }; the access code is server-only data.
	-- 0.5.10 (audit S2.1): the record carries the kernel's mac, so the new server follows it. `options.keepPin = true`
	-- carries THIS server's own pin (only when it runs pinned) and `options.by` (a UserId) is stored as setBy: the
	-- framework's Migrate, which wrote private/<id> itself (no mac), moves to this.
	reserveServer = (function()
		local calls: { number } = {}
		return function(options: any?)
			if RunService:IsStudio() then
				return { ok = false, error = "studio" }
			end
			local branch = myBranch
			if typeof(branch) ~= "string" or branch == "" then
				return { ok = false, error = "no branch" }
			end
			local now = os.clock()
			while calls[1] and now - calls[1] >= 60 do
				table.remove(calls, 1)
			end
			if #calls >= Constants.RESERVE_PER_MINUTE then
				return { ok = false, error = "rate limited", branch = branch }
			end
			table.insert(calls, now)
			if not Registry.branchHead(branch) and not Registry.refreshStoredHead(branch, 3) then
				return { ok = false, error = `no artifact on branch {branch}`, branch = branch }
			end
			local ok, code, privateServerId = pcall(TeleportService.ReserveServer, TeleportService, game.PlaceId)
			if not ok or typeof(code) ~= "string" or typeof(privateServerId) ~= "string" then
				return { ok = false, error = `ReserveServer: {if ok then "no access code" else tostring(code)}`, branch = branch }
			end
			local pin, by = nil, 0
			if typeof(options) == "table" then
				if options.keepPin == true and current and current.pinned and typeof(current.head.assetId) == "number" then
					pin = table.clone(current.head)
					pin.pinned, pin.deployedAt, pin.experiment = nil, nil, nil
					pin.headSeq = math.max(appliedSeq, 0) -- the pin holds until the branch gets a deploy newer than this
				end
				if typeof(options.by) == "number" and options.by == options.by and options.by % 1 == 0 then
					by = options.by
				end
			end
			local saved, err = privateRecords.write(privateServerId, branch, by, pin, code, privateRecords.mac)
			if not saved then
				-- Without the record the server would boot the default branch: don't hand out the code.
				return { ok = false, error = `could not save the branch: {err}`, branch = branch }
			end
			return { ok = true, accessCode = code, privateServerId = privateServerId, branch = branch, pinned = if pin then true else nil }
		end
	end)(),
})

-- 0.5.0 REMOTE DEBUG (plans/25; RemoteDebug.luau) ---------------------------------------------------------------------
-- The kernel's own read-only ops (the rest go to the running generation through api:onRemoteDebug). Each gets
-- (args, caller) after RemoteDebug checked the allow-list, the rate and that the caller is an owner.
do -- (scoped: the main chunk is near Luau's 200-local limit)
	local function fleetCopy()
		local copy = fleetStatus()
		copy.k = nil -- a reserved server's access code never leaves the server
		return copy
	end
	local ops = {
		-- What Server > Status shows: the kernel's status() and the heartbeat's fleet status.
		status = function()
			return { status = status(), fleet = fleetCopy() }
		end,
		-- Server > Branch: branches, known builds (one DataStore read, like the dev menu) and the last deploy reports.
		builds = function()
			local ok, list = pcall(artifacts)
			local reports = {}
			for index, report in recentReports do
				reports[index] = table.clone(report)
			end
			return { branches = branchList(), artifacts = if ok then list else nil, artifactsError = if ok then nil else clip(tostring(list), 200), reports = reports }
		end,
		budget = function()
			return Budget.snapshot()
		end,
		-- The server log ring after `since`, at most `limit` (<= 500) entries.
		logs = function(args)
			local since = if typeof(args.since) == "number" and args.since >= 0 then args.since else nil
			local limit = math.clamp(math.floor(tonumber(args.limit) or 200), 1, 500)
			local entries = Logs.since(since, limit)
			return { entries = entries, last = if #entries > 0 then entries[#entries].i else (since or 0) }
		end,
		-- The players here: who they are, dev or not, ping, account age, how their client start went.
		players = function()
			local list = {}
			for _, player in Players:GetPlayers() do
				local accessOk, dev, reason, role = pcall(Access.check, player)
				local pingOk, ping = pcall(function()
					return player:GetNetworkPing()
				end)
				local client = clientStatus[player]
				table.insert(list, {
					userId = player.UserId,
					name = player.Name,
					displayName = player.DisplayName,
					dev = accessOk and dev == true,
					reason = if accessOk then reason else nil,
					role = if accessOk then role else nil,
					accountAge = player.AccountAge,
					pingMs = if pingOk and typeof(ping) == "number" then math.floor(ping * 1000 + 0.5) else nil,
					client = if client then table.clone(client) else nil,
				})
			end
			return { players = list, max = Players.MaxPlayers }
		end,
		-- One player's client log history: the kernel asks that client (kernel channel __tt/rdlogs), so it works while
		-- the generation is broken.
		["player.logs"] = function(args)
			if typeof(args.userId) ~= "number" then
				error("bad_args: userId", 0)
			end
			local player = Players:GetPlayerByUserId(args.userId)
			if not player then
				error("not_in_server: that player isn't in this server", 0)
			end
			local since = if typeof(args.since) == "number" and args.since >= 0 then args.since else 0
			return { userId = player.UserId, name = player.Name, entries = RemoteDebug.clientLogs(player, since) }
		end,
		-- Error reports (counters and the top templates: never a raw message).
		errors = function()
			return Errors.info()
		end,
	}
	-- 0.6.0 (plans/37 "Contract v2"): REMOTE EXEC (RemoteExec.luau): op `exec` runs a snippet signed by a main key of the
	-- loaded key asset (never the fallback key), where the signed settings' backend.exec allows it, in the vendored Fiu
	-- VM on a kernel thread. Without the module (a place project that lists the kernel's files one by one) the op answers
	-- not_supported. Everything it calls is captured HERE, before any payload runs (game code can require the kernel's
	-- modules and replace their fields): the Signing functions, the Fiu entry points, the scrubber, RemoteExec.execute
	-- and .info; then RemoteExec.lock() refuses any later configure (and _reset).
	-- (A function of its own: the main chunk is at Luau's 200-register limit.)
	local execExecute, execInfo = (function()
		local execModule = script.Parent:FindFirstChild("RemoteExec")
		local RemoteExec = if execModule then require(execModule) else nil
		local execExecute, execInfo = nil, nil
		if RemoteExec then
			local vendorFolder = script.Parent:FindFirstChild("vendor")
			local fiuFolder = vendorFolder and vendorFolder:FindFirstChild("fiu")
			local fiuModule = fiuFolder and fiuFolder:FindFirstChild("Fiu")
			local fiuOk, fiu = pcall(function()
				return if fiuModule then require(fiuModule) else nil
			end)
			local fiuEntry = if fiuOk and typeof(fiu) == "table" then { luau_load = fiu.luau_load, luau_newsettings = fiu.luau_newsettings } else nil
			if not fiuEntry then
				warn(`[TypeTorch] the Fiu VM is missing or broken (map src/server/vendor/fiu): remote exec answers not_supported{if fiuOk then "" else `: {fiu}`}`)
			end
			local kernelContainers = {
				script.Parent,
				ReplicatedStorage:FindFirstChild("TypeTorchKernelShared"),
				game:GetService("ReplicatedFirst"):FindFirstChild("TypeTorchKernelClient"),
			}
			local scrubber = RemoteDebug.scrubber
			-- backend.exec only from a settings copy a MAIN key verified (Settings.mainVerified): not one the fallback key
			-- alone took before the key asset loaded, nor one flagged unverified after a key change (audit S1 on this path).
			local settingsField, settingsMainVerified = Registry.settings.field, Registry.settings.mainVerified
			RemoteExec.configure({
				verifyExec = Signing.verifyExec,
				refreshKeys = Signing.refresh,
				keysLoaded = Signing.loaded,
				base64Decode = Signing.base64Decode,
				sha256 = require(script.Parent.vendor.ed25519.SHA256),
				fiu = function()
					return fiuEntry
				end,
				scrubber = scrubber,
				kernelContainers = function()
					return kernelContainers
				end,
				require = require,
				jobId = game.JobId,
				config = function()
					if not settingsMainVerified() then
						return nil
					end
					local ok, backend = settingsField("backend")
					return if ok and typeof(backend) == "table" then backend.exec else nil
				end,
				rules = function()
					if current then
						return current.rules
					end
					return if myBranch then rulesFor(myBranch, nil) else "prod"
				end,
				spawn = spawnOnKernel,
				framework = function()
					return current and current.remoteDebugHandler
				end,
				globals = function()
					return {
						game = game, workspace = workspace, Workspace = workspace, Enum = Enum, Instance = Instance,
						Axes = Axes, BrickColor = BrickColor, CatalogSearchParams = CatalogSearchParams, CFrame = CFrame,
						Color3 = Color3, ColorSequence = ColorSequence, ColorSequenceKeypoint = ColorSequenceKeypoint,
						DateTime = DateTime, DockWidgetPluginGuiInfo = DockWidgetPluginGuiInfo, Faces = Faces,
						FloatCurveKey = FloatCurveKey, Font = Font, NumberRange = NumberRange, NumberSequence = NumberSequence,
						NumberSequenceKeypoint = NumberSequenceKeypoint, OverlapParams = OverlapParams, Path2DControlPoint = Path2DControlPoint,
						PathWaypoint = PathWaypoint, PhysicalProperties = PhysicalProperties, Random = Random, Ray = Ray,
						RaycastParams = RaycastParams, Rect = Rect, Region3 = Region3, Region3int16 = Region3int16,
						RotationCurveKey = RotationCurveKey, SharedTable = SharedTable, TweenInfo = TweenInfo, UDim = UDim,
						UDim2 = UDim2, Vector2 = Vector2, Vector2int16 = Vector2int16, Vector3 = Vector3, Vector3int16 = Vector3int16,
						settings = settings, UserSettings = UserSettings, version = version, wait = wait, delay = delay,
						spawn = spawn,
					}
				end,
				players = function()
					return Players:GetPlayers()
				end,
				vectorCtor = function(x, y, z)
					return Vector3.new(x, y, z)
				end,
				encode = function(value)
					return HttpService:JSONEncode(value)
				end,
				wait = function(seconds)
					return task.wait(seconds)
				end,
				print = print,
				warn = warn,
			})
			execExecute, execInfo = RemoteExec.execute, RemoteExec.info
			RemoteExec.lock()
			ops.exec = function(args, caller)
				return execExecute(args, caller)
			end
		else
			warn("[TypeTorch] TypeTorchKernel.RemoteExec is missing (map src/server/RemoteExec.luau in the place project): no remote exec on this server")
		end
		return execExecute, execInfo
	end)()
	RemoteDebug.configure({
		-- 0.6.0: status().remoteDebug.exec ({ enabled, rules, engines, runs, running, refused = { [code] = count }, last? }).
		execInfo = execInfo,
		http = Budget.wrap(HttpService, "kernel", "http", "debug"), -- counted for the budget view
		jobId = game.JobId,
		active = game.JobId ~= "" and serverType() ~= "studio",
		target = function()
			return if Fleet.target then Fleet.target() else nil
		end,
		encode = function(value)
			return HttpService:JSONEncode(value)
		end,
		decode = function(text)
			return HttpService:JSONDecode(text)
		end,
		-- Every secret the kernel knows: the settings' key / token / secret / password fields (backend.key, fleet.token,
		-- analytics.token, the game's own), and the remote-claude store's tokens. Fleet.target()'s key is added by the module.
		secrets = function()
			local list = {}
			RemoteDebug.collectSecrets(Registry.settings.copy(), list)
			RemoteDebug.collectSecrets(Api.persistPeek("remoteClaude"), list, 5, true)
			return list
		end,
		ops = ops,
		framework = function()
			return current and current.remoteDebugHandler
		end,
		-- 0.5.7: the running generation's declared `game.*` commands and its handler (api:onDebugCommand).
		gameCommands = function()
			if current and current.debug then
				return current.debug.commands, current.debugCommandHandler
			end
			return nil, nil
		end,
		onSession = LiveDebug.onPoll,
		isOwner = Access.isOwnerUserId,
		spawn = spawnOnKernel,
		kernelSend = Transport.kernelSend,
		warn = warn,
		print = print,
	})
	Transport.onKernel(Constants.CHANNEL_RDLOGS, RemoteDebug.onClientLogs)
	-- 0.5.7 (plans/34): live debug's streams go to the same backend, counted as "debug" too.
	LiveDebug.configure({
		http = Budget.wrap(HttpService, "kernel", "http", "debug"),
		jobId = game.JobId,
		active = game.JobId ~= "" and serverType() ~= "studio",
		target = function()
			return if Fleet.target then Fleet.target() else nil
		end,
		encode = function(value)
			return HttpService:JSONEncode(value)
		end,
		decode = function(text)
			return HttpService:JSONDecode(text)
		end,
		generation = function()
			return current
		end,
		players = function()
			return Players:GetPlayers()
		end,
		-- Custom stream values are scrubbed like remote debug answers (the settings' and remote-claude secrets, the key).
		scrub = function(text)
			local list = {}
			RemoteDebug.collectSecrets(Registry.settings.copy(), list)
			RemoteDebug.collectSecrets(Api.persistPeek("remoteClaude"), list, 5, true)
			local target = Fleet.target and Fleet.target()
			if target and typeof(target.token) == "string" then
				table.insert(list, target.token)
			end
			table.sort(list, function(a, b)
				return #a > #b
			end)
			return RemoteDebug.scrub(text, list)
		end,
		toPlain = RemoteDebug.toPlain,
		heartbeat = Fleet.heartbeat,
		pollRunning = RemoteDebug.running,
		pollSession = RemoteDebug.session,
		-- A stream reply says "watched" while the poll doesn't run: as if a heartbeat reply said rd = 1.
		watchHint = function()
			RemoteDebug.wake({ rd = 1 })
		end,
		spawn = spawnOnKernel,
		warn = warn,
		print = print,
	})
	-- A watched server's heartbeat reply carries `rd = 1`: start polling. 0.5.7: `lm = 1`: live map mode; the
	-- heartbeats carry the declarations and the column values.
	Fleet.configure({
		onHeartbeatReply = function(reply)
			RemoteDebug.wake(reply)
			LiveDebug.onReply(reply)
		end,
		declarations = LiveDebug.declarations,
		columnValues = LiveDebug.columnValues,
	})
end

-- 0.5.3 DEBUG BUNDLES (Bundle.luau) ----------------------------------------------------------------------------------
-- A failing server posts, by itself, what an owner needs to see what happened: the snapshots below, the server log, the
-- players and their client logs (over the remote-debug channel). Same backend and key as the fleet API.
do -- (scoped: the main chunk is near Luau's 200-local limit)
	local function headSummary(head)
		if typeof(head) ~= "table" then
			return nil
		end
		return {
			assetId = head.assetId,
			artifactId = head.artifactId,
			seq = head.seq,
			commit = head.commit,
			channel = head.channel,
			branch = head.branch,
			t = head.t,
			rollback = head.rollback,
			signed = head.sig ~= nil or head.sigF ~= nil,
			how = admitted[head], -- "signed" | "bootstrap" | "blind" | ... (how this server admitted it)
		}
	end
	Bundle.configure({
		active = game.JobId ~= "" and serverType() ~= "studio",
		jobId = game.JobId,
		http = Budget.wrap(HttpService, "kernel", "http", "bundle"), -- counted for the budget view
		encode = function(value)
			return HttpService:JSONEncode(value)
		end,
		gzip = (function()
			local ok, gzip = pcall(function()
				return Enum.HttpCompression.Gzip
			end)
			return if ok then gzip else nil
		end)(),
		target = function()
			return if Fleet.target then Fleet.target() else nil
		end,
		-- The settings' keys and tokens (as RemoteDebug scrubs them); Fleet.target()'s key is added by the module.
		secrets = function()
			local list = {}
			if RemoteDebug.collectSecrets then
				RemoteDebug.collectSecrets(Registry.settings.copy(), list)
				-- 0.5.10 (audit S8): the remote-claude store's tokens too, as RemoteDebug scrubs them.
				RemoteDebug.collectSecrets(Api.persistPeek("remoteClaude"), list, 5, true)
			end
			return list
		end,
		summary = function()
			return { b = myBranch, a = current and current.artifact.id, s = if appliedSeq >= 0 then appliedSeq else nil, g = current and current.number }
		end,
		server = function()
			local fleet = fleetStatus()
			fleet.k = nil -- a reserved server's access code never leaves the server
			return {
				jobId = game.JobId,
				placeId = game.PlaceId,
				placeVersion = game.PlaceVersion,
				serverType = serverType(),
				branch = myBranch,
				channel = if myBranch then branchChannelOf(myBranch) else nil,
				rules = if current then current.rules elseif myBranch then rulesFor(myBranch, nil) else nil,
				kernelVersion = Constants.KERNEL_VERSION,
				kernelBuild = KERNEL_BUILD,
				startedAt = startedAt,
				uptime = os.time() - startedAt,
				generation = current and { name = current.name, number = current.number, startedAt = current.startedAt, artifact = runningArtifact() },
				fleet = fleet,
				budget = Budget.summary(),
				health = Health.info(),
				clients = clientSummary(),
				errors = Errors.info(),
				signedOnly = requiresSignatures(myBranch),
				unverified = if current and current.unverified then true else nil,
				backup = if current and current.backup then true else nil,
				settings = Registry.settings.status(),
				memoryMb = Stats:GetTotalMemoryUsageMb(),
			}
		end,
		deploy = function()
			local list = {}
			for index, entry in history do
				list[index] = { name = entry.name, artifactId = entry.artifactId, branch = entry.branch, seq = entry.head and entry.head.seq, assetId = entry.head and entry.head.assetId, at = entry.at, reason = entry.reason, loadSeconds = entry.loadSeconds, swapSeconds = entry.swapSeconds }
			end
			local stored = nil
			if myBranch then
				local _, fromStore = Registry.headCandidates(myBranch)
				stored = fromStore
			end
			return {
				appliedSeq = appliedSeq,
				history = list,
				failing = failing and {
					seq = failing.seq,
					assetId = failing.assetId,
					attempts = failing.attempts,
					final = failing.nextAt == math.huge or nil,
					retryIn = if failing.nextAt ~= math.huge and failing.nextAt > os.clock() then math.ceil(failing.nextAt - os.clock()) else nil,
				},
				failedHere = failedList(),
				pending = pendingHead and { reason = pendingHead.reason, by = pendingHead.by, head = headSummary(pendingHead.head) },
				wanted = wanted and { reason = wanted.reason, jitter = wanted.jitter, head = headSummary(wanted.head) },
				busy = busy,
				restoring = restoring,
				closing = closing,
				heads = {
					branch = myBranch,
					stored = headSummary(stored),
					trusted = if myBranch then headSummary(headFor(myBranch)) else nil,
					running = if current then headSummary(current.head) else nil,
				},
				refusals = table.clone(refusals),
				rejected = rejectedInfo(),
			}
		end,
		fallback = Fallback.status,
		serverLog = function(limit)
			return Logs.since(nil, limit)
		end,
		players = function()
			return Players:GetPlayers()
		end,
		playerInfo = function(player)
			local pingOk, ping = pcall(function()
				return player:GetNetworkPing()
			end)
			local client = clientStatus[player]
			return {
				ping = if pingOk and typeof(ping) == "number" then math.floor(ping * 1000 + 0.5) else nil,
				client = if client then table.clone(client) else nil,
			}
		end,
		clientLogs = RemoteDebug.clientLogs,
		newId = function()
			return HttpService:GenerateGUID(false)
		end,
		spawn = spawnOnKernel,
		warn = warn,
		print = print,
	})
	for _, player in Players:GetPlayers() do
		Bundle.playerAdded(player)
	end
end

-- /tt chat commands (TextChatCommand), the fallback when a generation is broken --------------------------------------

do -- (scoped: the main chunk is near Luau's 200-local limit)
	local HELP = "/tt status | branch <name> | new <branch> [assetId] | pin <assetId> | unpin | reload | rollback | bundle | dev"

	local function describe(report): string
		if report.ok then
			return `now running {report.generation}`
		end
		return `failed: {report.error or "queued"}`
	end

	local function runCommand(player: Player, text: string)
		local words = string.split(string.gsub(text, "^%s*/tt%s*", ""), " ")
		local command = string.lower(words[1] or "")
		local argument = words[2]
		if not Access.isDev(player) then
			return
		end
		if command == "" or command == "help" then
			notice(player, HELP)
		elseif command == "status" then
			local s = status()
			local pinned = if s.experiment then ", A/B experiment" elseif s.pinned then ", pinned" else ""
			if s.unverified then
				pinned ..= ", UNVERIFIED boot (fail-safe)"
			end
			if s.localPayload then
				pinned ..= ", local payload"
			end
			if s.backup then
				pinned ..= ", BACKUP build (retrying the real one)"
			end
			if s.fallback and s.fallback.moving and s.fallback.moving.active then
				pinned ..= ", moving players out"
			end
			local signing = if s.signedOnly then `, signed only ({s.signing.mode}{if s.rejected.total > 0 then `, {s.rejected.total} rejected` else ""})` else ""
			if s.switched then
				pinned ..= `, switched by {s.switched.name}`
			end
			-- 0.3.9: the branch's channel, and the rules when they are stricter (a dev branch on a public server).
			local rules = if s.rules and s.rules ~= s.channel then `, {s.rules} rules` else ""
			-- 0.5.14: the place version, the server, how this player arrived (a move's bounce count) and soft shutdown counters.
			local joinOk, joinData = pcall(function()
				return player:GetJoinData().TeleportData
			end)
			local moved = joinOk and typeof(joinData) == "table" and typeof(joinData.TypeTorch) == "table" and joinData.TypeTorch or nil
			-- (TeleportData is client-settable: the text is cut and the bounce shown only as a number.)
			local arrived = if moved then `, arrived by {string.sub(tostring(moved.why or "move"), 1, 24)} (bounce {if typeof(moved.bounce) == "number" then moved.bounce else "?"})` else ""
			local soft = s.softShutdown
			local softText = if soft and soft.drain then `, soft shutdown {soft.drain.st}` elseif soft and soft.arrivals then `, soft shutdown arrivals {soft.arrivals.claimed or 0} claimed / {soft.arrivals.restored or 0} restored` else ""
			notice(player, `{s.serverType} server, branch {s.branch} ({s.channel or "?"}{rules}), {if s.generation then s.generation.name else "no generation"}{pinned}, up {s.uptime}s, kernel {s.kernelVersion}{if s.kernelBuild then `@{s.kernelBuild}` else ""}{signing}, place v{game.PlaceVersion}, job {string.sub(game.JobId, 1, 8)}{arrived}{softText}`)
		elseif command == "branch" and argument then
			-- 0.3.4: the owner switches a public server for its lifetime; elsewhere the stored switch (ownerSwitch routes).
			notice(player, describe(ownerSwitch(player, { branch = argument })))
		elseif command == "new" and argument then
			local assetId = tonumber(words[3])
			local report = newServer(player, argument, assetId)
			if not report.ok then
				notice(player, `failed: {report.error}`)
			end
		elseif command == "pin" and tonumber(argument) then
			-- 0.3.4: the owner's pin on public and prod servers; the dev pin elsewhere (ownerSwitch routes).
			notice(player, describe(ownerSwitch(player, { assetId = tonumber(argument) :: number })))
		elseif command == "unpin" then
			notice(player, describe(unpin(player)))
		elseif command == "reload" then
			notice(player, describe(reload(player)))
		elseif command == "rollback" then
			notice(player, describe(rollback(player)))
		elseif command == "bundle" then
			-- 0.5.3: a debug bundle now (the same limits as the automatic ones: one "manual" per BUNDLE_CODE_GAP s).
			local id, why = Bundle.trigger("manual", "info", `/tt bundle by {player.Name} ({player.UserId})`, { stage = "manual" })
			notice(player, if id then `debug bundle {id} goes to the backend in about {Constants.BUNDLE_DELAY} s` else `no bundle: {why or "debug bundles are off on this server"}`)
		elseif command == "dev" then
			Transport.kernelSend(player, Constants.CHANNEL_EVENT, "dev-open")
		else
			notice(player, HELP)
		end
	end

	local command = Instance.new("TextChatCommand")
	command.Name = "TypeTorchCommand"
	command.PrimaryAlias = "/tt"
	command.Triggered:Connect(function(source: TextSource, text: string)
		local player = Players:GetPlayerByUserId(source.UserId)
		if player then
			task.spawn(runCommand, player, text)
		end
	end)
	command.Parent = TextChatService
end

-- 0.5.11 SWAP REHEARSAL (cli rehearsal.ts, protocol 2): the CLI's rehearsal runs Game Server API tasks on a Team Test
-- server it started. Those task threads are SANDBOXED (live 2026-12-24): they can't require the kernel's modules or
-- invoke a BindableFunction, but they can set attributes. So the transport is a Configuration,
-- ServerStorage.TypeTorchRehearsal: the task writes the JSON attribute `Request` ({id, action, args}), the kernel
-- answers in `Reply` ({id, ok, ...}).
-- SAFETY: a Team Test server looks like a live reserved server (IsStudio false, PrivateServerId set, owner 0), and game
-- code can write attributes too, so the gate is a TICKET signed with this place's prod keys (Signing.verifyRehearsal:
-- main key, or the fallback key before the key asset loads), bound to this server's JobId, the two builds (the live
-- build `f` and the candidate `t`), an expiry at most 15 minutes ahead and a one-time nonce. Without an accepted
-- ticket only "status" answers. After "begin" accepts one: "swap" (the real swapTo, a head admitted "rehearsal") takes
-- only those two asset ids, plus "persistSet" / "persistGet" and "stop"; the server is a rehearsal server from then on:
-- fleet heartbeats, reports, alerts, error reports and debug bundles are off (Fleet/Errors/Bundle inactive), and
-- workspace:GetAttribute("TypeTorchTest") is true. The Configuration exists only on non-public servers (Team Test
-- servers read as "reserved"; Studio too) and never replicates (ServerStorage).
-- 0.5.15 BRANCH TICKETS (`typetorch preview <branch>`): a ticket may also sign `b` (Signing: tag tt1rehearsal2, so a
-- `b` can't be added to or dropped from a signed ticket). Its "swap" to `t` then takes the candidate UNDER BRANCH b: this
-- server's branch becomes b for the swap (name, channel, rules; b's own requireChannel: a prod-channel branch still
-- takes only prod-channel payloads, a dev branch takes dev builds as a reserved dev server does), never stored (no
-- private record, no stored head). A swap to `f` goes back under the server's own branch. Everything else about the
-- ticket is unchanged (prod keys, JobId, the two builds, expiry, nonce, non-public servers only).
do
	local REHEARSAL_NAME = "TypeTorchRehearsal"
	local REHEARSAL_PROTOCOL = 2
	local REHEARSAL_PERSIST_KEY = "__typetorchRehearsal"
	local MAX_TICKET_SECONDS = 15 * 60
	local ticket = nil -- the accepted ticket: { f, t, x, b?, home, homeSeq } (this server's branch and seq when it began)
	local usedNonces = {}
	-- Asset ids travel as decimal strings in replies (HttpService:JSONEncode may round 15-digit numbers); requests may
	-- send either.
	local function idText(id: any): string?
		return if typeof(id) == "number" then string.format("%d", id) else nil
	end
	local function idOf(value: any): number?
		local id = if typeof(value) == "string" and string.match(value, "^%d+$") then tonumber(value) else value
		return if typeof(id) == "number" and id > 0 and id % 1 == 0 then id else nil
	end

	local function rehearsalStatus()
		return {
			ok = true,
			v = REHEARSAL_PROTOCOL,
			kernel = Constants.KERNEL_VERSION,
			branch = myBranch,
			generation = current and current.name or nil,
			artifactId = current and current.artifact.id or nil,
			assetId = current and idText(current.artifact.assetId) or nil,
			stopDeadline = Constants.STOP_DEADLINE,
			readyTimeout = Constants.READY_TIMEOUT,
			busy = busy or pendingHead ~= nil,
			active = ticket ~= nil,
			-- 0.5.15: takes branch tickets (`b`); the protocol number stays 2 (plain tickets are unchanged).
			branchTickets = true,
			ticketBranch = ticket and ticket.b or nil,
		}
	end

	local function accept(data)
		if ticket then
			return { ok = false, error = "a rehearsal already began on this server" }
		end
		if typeof(data) ~= "table" then
			return { ok = false, error = "no ticket" }
		end
		if data.j ~= game.JobId then
			return { ok = false, error = "the ticket is for another server" }
		end
		local now = os.time()
		if typeof(data.x) ~= "number" or data.x <= now or data.x > now + MAX_TICKET_SECONDS then
			return { ok = false, error = "the ticket is expired or too far ahead" }
		end
		if typeof(data.n) ~= "string" or usedNonces[data.n] then
			return { ok = false, error = "the ticket was used already" }
		end
		local valid, why = Signing.verifyRehearsal(data)
		if not valid then
			local _, changed = Signing.refresh("failure")
			if changed then
				valid, why = Signing.verifyRehearsal(data)
			end
		end
		if not valid then
			warn(`[TypeTorch] refused a rehearsal ticket ({data.f} -> {data.t}): {why}`)
			return { ok = false, error = `the ticket is not signed with this place's keys: {why}` }
		end
		usedNonces[data.n] = true
		-- Signing.verifyRehearsal checked `b` (when present) as part of the signed string.
		ticket = { f = data.f, t = data.t, x = data.x, b = if typeof(data.b) == "string" then data.b else nil, home = myBranch, homeSeq = appliedSeq }
		if ticket.b ~= nil then
			privateRecords.frozen = true
		end
		rehearsalUntil = data.x
		-- A rehearsal server from here on: nothing it does reaches the fleet, error logs, bundles or the deployment event
		-- log as a prod server. The fleet hears it close (not lost) first.
		Registry.muteEvents()
		pcall(Fleet.closing, 2)
		Fleet.configure({ active = false })
		if Errors then
			Errors.configure({ active = false })
		end
		if Bundle then
			Bundle.configure({ active = false })
		end
		workspace:SetAttribute("TypeTorchTest", true)
		print(`[TypeTorch] rehearsal began: {data.f} -> {data.t}{if ticket.b then ` on branch {ticket.b}` else ""} until {data.x}`)
		return { ok = true }
	end

	-- 0.5.13 TWIN (plans/41, Twin.luau): the same box, more actions. On the SOURCE server (any server type, public
	-- included: it only reads) "twinCapture" takes a signed capture ticket and snapshots the persist store and the game's
	-- twin hooks; "twinRead" hands the snapshot out in base64 chunks (held at most Twin.HOLD_SECONDS, dropped after the
	-- last chunk). On the TWIN (a Team Test server, never public) "twinBegin" takes a signed restore ticket (this JobId,
	-- the build to load, the snapshot's SHA-256 and length): the server becomes a test server like a rehearsal one
	-- (fleet, error reports and bundles off, TypeTorchTest and TypeTorchTwin set) and stops following deploys;
	-- "twinPut" takes the chunks in order; "twinRestore" checks the hash, stops the running generation, replaces the
	-- persist store with the snapshot's, swaps to the ticket's build (the real swapTo, admitted "twin") and gives the
	-- game's restore hooks their parts.
	-- (In a function of its own: the main chunk is at Luau's 200-register limit.)
	local twinBox = (function()
		-- Optional: a place whose project doesn't map Twin.luau boots as before; the twin actions say why they can't run.
		local twinModule = script.Parent:FindFirstChild("Twin")
		local Twin = if twinModule then require(twinModule) else nil
		local TWIN_SEQ = 2 ^ 52
		local twinTicket = nil -- the accepted restore ticket: { a, x, upload }
		local lastCaptureAt = -math.huge
		local captureSerial = 0

		local function twinCodec()
			local SerializationService = game:GetService("SerializationService")
			local EncodingService = game:GetService("EncodingService")
			return {
				serialize = function(value)
					return SerializationService:SerializeValue(value, Enum.SerializationFormat.Binary)
				end,
				deserialize = function(data)
					return SerializationService:DeserializeValue(data)
				end,
				compress = function(data)
					return EncodingService:CompressBuffer(data, Enum.CompressionAlgorithm.Zstd)
				end,
				decompress = function(data)
					return EncodingService:DecompressBuffer(data, Enum.CompressionAlgorithm.Zstd)
				end,
				yield = function()
					task.wait()
				end,
				encode = function(value)
					return HttpService:JSONEncode(value)
				end,
				decode = function(text)
					return HttpService:JSONDecode(text)
				end,
				base64 = function(data)
					return buffer.tostring(EncodingService:Base64Encode(data))
				end,
				unbase64 = function(text)
					return EncodingService:Base64Decode(buffer.fromstring(text))
				end,
				sha256 = function(data)
					return Signing.toHex(EncodingService:ComputeBufferHash(data, Enum.HashAlgorithm.Sha256))
				end,
			}
		end

		-- Every secret the kernel knows (as RemoteDebug's list): the settings' secret fields, remote-claude's tokens, the
		-- fleet key. Snapshots never carry them.
		local function twinSecrets(): { string }
			local list = {}
			pcall(function()
				RemoteDebug.collectSecrets(Registry.settings.copy(), list)
			end)
			pcall(function()
				RemoteDebug.collectSecrets(Api.persistPeek("remoteClaude"), list, 5, true)
			end)
			local ok, target = pcall(function()
				return if Fleet.target then Fleet.target() else nil
			end)
			if ok and typeof(target) == "table" and typeof(target.token) == "string" then
				table.insert(list, target.token)
			end
			return list
		end

		-- A ticket's common checks (this server, expiry, nonce, signature); nil when accepted, else the refusal.
		local function checkTwinTicket(data, order: string)
			if typeof(data) ~= "table" or data.o ~= order then
				return { ok = false, error = `no {order} ticket` }
			end
			if data.j ~= game.JobId then
				return { ok = false, error = "the ticket is for another server" }
			end
			local now = os.time()
			if typeof(data.x) ~= "number" or data.x <= now or data.x > now + MAX_TICKET_SECONDS then
				return { ok = false, error = "the ticket is expired or too far ahead" }
			end
			if typeof(data.n) ~= "string" or usedNonces[data.n] then
				return { ok = false, error = "the ticket was used already" }
			end
			local valid, why = Signing.verifyTwin(data)
			if not valid then
				local _, changed = Signing.refresh("failure")
				if changed then
					valid, why = Signing.verifyTwin(data)
				end
			end
			if not valid then
				warn(`[TypeTorch] refused a twin {order} ticket: {why}`)
				return { ok = false, error = `the ticket is not signed with this place's keys: {why}` }
			end
			usedNonces[data.n] = true
			return nil
		end

		local function twinCapture(args)
			local refused = checkTwinTicket(args.ticket, "capture")
			if refused then
				return refused
			end
			if os.clock() - lastCaptureAt < 30 then
				return { ok = false, error = "a capture ran less than 30 s ago" }
			end
			lastCaptureAt = os.clock()
			captureSerial += 1
			local mySerial = captureSerial
			local started = os.clock()
			local secrets = twinSecrets()
			local parts, notes = {}, {}
			for _, key in Api.persistKeys() do
				if not Twin.skipPersistKey(key) and Twin.redactText(key, secrets) ~= key then
					table.insert(notes, "a persist key whose name holds a secret, skipped")
				elseif not Twin.skipPersistKey(key) then
					local ok, value, partNotes = pcall(Twin.clean, Api.persistPeek(key), secrets, `persist:{key}`)
					if ok then
						table.insert(parts, { name = `persist:{key}`, value = value })
						table.move(partNotes, 1, #partNotes, #notes + 1, notes)
					else
						table.insert(notes, `persist:{key}: {tostring(value)}, skipped`)
					end
				end
			end
			local handler = current and current.twinHandler
			local hooks = 0
			if handler then
				-- The framework answers { values = { [name] = value }, errors = { [name] = message } }.
				local ok, answer = pcall(handler, "snapshot", nil)
				local values = if ok and typeof(answer) == "table" then answer.values else nil
				if typeof(values) == "table" then
					if typeof(answer.errors) == "table" then
						for name, message in answer.errors do
							table.insert(notes, `hook:{tostring(name)}: its snapshot failed ({tostring(message)}), skipped`)
						end
					end
					for name, value in values do
						if typeof(name) == "string" and Twin.redactText(name, secrets) ~= name then
							table.insert(notes, "a hook whose name holds a secret, skipped")
						elseif typeof(name) == "string" then
							hooks += 1
							local cleaned, cleanedValue, partNotes = pcall(Twin.clean, value, secrets, `hook:{name}`)
							if cleaned then
								table.insert(parts, { name = `hook:{name}`, value = cleanedValue })
								table.move(partNotes, 1, #partNotes, #notes + 1, notes)
							else
								table.insert(notes, `hook:{name}: {tostring(cleanedValue)}, skipped`)
							end
						end
					end
				else
					table.insert(notes, `the game's twin hooks failed: {if ok then "no values table" else tostring(answer)}`)
				end
			else
				table.insert(notes, "no twin hooks: the running build has no TypeTorch.twin registrations (framework 0.7.9+)")
			end
			local meta = {
				jobId = game.JobId,
				placeId = game.PlaceId,
				placeVersion = game.PlaceVersion,
				serverType = serverType(),
				kernel = Constants.KERNEL_VERSION,
				branch = myBranch,
				generation = current and current.name or nil,
				artifactId = current and current.artifact.id or nil,
				assetId = current and idText(current.artifact.assetId) or nil,
				at = os.time(),
				players = #Players:GetPlayers(),
				hooks = hooks,
			}
			local codec = twinCodec()
			local container, header = Twin.encode(parts, meta, notes, codec, secrets)
			if captureSerial ~= mySerial then
				return { ok = false, error = "a newer capture started while this one was encoding" }
			end
			local id = HttpService:GenerateGUID(false)
			local held = Twin.hold(id, container, codec, os.clock())
			task.delay(Twin.HOLD_SECONDS + 1, Twin.expire, id)
			print(`[TypeTorch] twin capture {string.sub(id, 1, 8)}: {#header.parts} parts, {held.size} bytes in {math.floor((os.clock() - started) * 1000)} ms`)
			return {
				ok = true,
				capture = id, -- not `id`: the reply's own id is the request's
				size = held.size,
				length = held.length,
				hash = held.hash,
				chunk = held.chunk,
				parts = #header.parts,
				notes = #header.notes,
				ms = math.floor((os.clock() - started) * 1000),
			}
		end

		local function twinBegin(args)
			if serverType() == "public" then
				return { ok = false, error = "a twin is never a public server" }
			end
			if twinTicket then
				return { ok = false, error = "a twin restore already began on this server" }
			end
			if ticket then
				return { ok = false, error = "a rehearsal began on this server" }
			end
			local data = args.ticket
			local refused = checkTwinTicket(data, "restore")
			if refused then
				return refused
			end
			twinTicket = { a = data.a, x = data.x, upload = Twin.newUpload(data.l, data.h) }
			-- A twin keeps the snapshot's build: no deploy is ever "newer" than this seq (finite, so status JSON stays valid).
			appliedSeq = TWIN_SEQ
			twinServer = true
			-- Like a rehearsal: the twin's events and fleet reports never reach the backend as the place's.
			Registry.muteEvents()
			pcall(Fleet.closing, 2)
			Fleet.configure({ active = false })
			if Errors then
				Errors.configure({ active = false })
			end
			if Bundle then
				Bundle.configure({ active = false })
			end
			workspace:SetAttribute("TypeTorchTest", true)
			workspace:SetAttribute("TypeTorchTwin", true)
			print(`[TypeTorch] twin began: build {string.format("%d", data.a)}, {data.l} base64 characters until {data.x}`)
			return { ok = true }
		end

		local function twinRestore(args)
			local codec = twinCodec()
			local container, why = Twin.finish(twinTicket.upload, codec)
			if not container then
				return { ok = false, error = why }
			end
			local values, header = Twin.decode(container, codec)
			if not values then
				return { ok = false, error = header }
			end
			twinTicket.upload = Twin.newUpload(0, "") -- free the pieces
			local waitUntil = os.clock() + 30
			while (busy or pendingHead ~= nil) and os.clock() < waitUntil do
				task.wait(0.2)
			end
			if busy or pendingHead ~= nil then
				return { ok = false, error = "another swap is still running after 30 s" }
			end
			-- 1. Stop the running generation (it must not write its own state over the snapshot's).
			local generation = current
			if generation then
				busy = true
				local stopped, err = pcall(stopGeneration, generation, { reason = "twin" })
				dropReportListeners(generation)
				current = nil
				replicatedRoot:SetAttribute("ActiveGeneration", nil)
				busy = false
				if not stopped then
					return { ok = false, error = `stopping the running build failed: {tostring(err)}` }
				end
			end
			-- 2. The persist store becomes the snapshot's (the kernel's own keys stay).
			local persisted = 0
			for _, key in Api.persistKeys() do
				if not Twin.skipPersistKey(key) then
					Api.persistPoke(key, nil)
				end
			end
			local hookValues = {}
			for name, value in values do
				if string.sub(name, 1, 8) == "persist:" then
					local key = string.sub(name, 9)
					if not Twin.skipPersistKey(key) then
						Api.persistPoke(key, value)
						persisted += 1
					end
				elseif string.sub(name, 1, 5) == "hook:" then
					hookValues[string.sub(name, 6)] = value
				end
			end
			workspace:SetAttribute("TypeTorchTwinSource", if typeof(header.meta) == "table" then header.meta.jobId else nil)
			-- 3. The snapshot's build, through the real swap path.
			local head = admit({
				assetId = twinTicket.a,
				artifactId = if typeof(args.artifactId) == "string" then args.artifactId else nil,
				seq = appliedSeq,
				branch = myBranch,
				channel = branchChannelOf(myBranch),
				requireChannel = if requiresSignatures(myBranch) then "prod" else nil,
			}, "twin")
			local started = os.clock()
			local report = swapTo(head, "twin")
			local result = {
				ok = report.ok == true,
				error = report.error or (report.queued and "another swap is running") or nil,
				seconds = os.clock() - started,
				generation = report.generation,
				persist = persisted,
				parts = #header.parts,
				notes = #header.notes, -- a count: the CLI has the notes from the snapshot's header
				hooks = {},
			}
			if not result.ok then
				return result
			end
			-- 4. The game's restore hooks, on the new generation.
			local handler = current and current.twinHandler
			if next(hookValues) ~= nil then
				if handler then
					local ok, answer = pcall(handler, "restore", hookValues)
					local secrets = twinSecrets()
					if ok and typeof(answer) == "table" then
						-- Game-made text: names and errors are clipped and redacted (the reply is capped at 50,000 characters).
						-- Failed hooks first, so the cap never hides a failure; `hooksCut` says how many were left out.
						local hooks, count, failed, total = {}, 0, 0, 0
						for pass = 1, 2 do
							for name, entry in answer do
								local good = typeof(entry) == "table" and entry.ok == true
								if good == (pass == 2) then
									total += 1
									if not good then
										failed += 1
									end
									if count < 50 then
										count += 1
										hooks[Twin.redactText(name, secrets, 80)] = {
											ok = good,
											error = if typeof(entry) == "table" and entry.error ~= nil then Twin.redactText(entry.error, secrets, 200) else nil,
										}
									end
								end
							end
						end
						result.hooks = hooks
						result.hooksFailed = failed
						result.hooksCut = total - count
					else
						result.ok = false
						result.error = `the game's restore hooks failed: {if ok then "no answer" else Twin.redactText(answer, secrets, 300)}`
					end
				else
					result.ok = false
					result.error = "the snapshot has hook parts but the build registered no twin hooks"
				end
			end
			print(`[TypeTorch] twin restored: {persisted} persist keys, {#header.parts} parts, ok = {tostring(result.ok)}`)
			return result
		end

		local function twinHandle(action: string, args)
			if not Twin then
				return { ok = false, error = "this kernel's place has no Twin module (map src/server/Twin.luau)" }
			end
			if action == "twinCapture" then
				return twinCapture(args)
			elseif action == "twinRead" then
				return Twin.read(args.capture, args.offset, os.clock())
			elseif action == "twinBegin" then
				return twinBegin(args)
			end
			if not twinTicket then
				return { ok = false, error = "no twin restore began on this server (twinBegin with a signed ticket first)" }
			end
			if os.time() > twinTicket.x then
				return { ok = false, error = "the twin ticket expired" }
			end
			if action == "twinPut" then
				return Twin.put(twinTicket.upload, args.offset, args.data)
			elseif action == "twinRestore" then
				return twinRestore(args)
			end
			return { ok = false, error = `unknown action {action}` }
		end

		return {
			-- Every twin reply's error is redacted: it can quote game-made text (an onInit error, a hook's message).
			handle = function(action: string, args)
				local ok, result = pcall(twinHandle, action, args)
				local reply = if ok and typeof(result) == "table" then result else { ok = false, error = result }
				if reply.error ~= nil and Twin then
					reply.error = Twin.redactText(reply.error, twinSecrets(), 500)
				end
				return reply
			end,
			active = function()
				return twinTicket ~= nil
			end,
		}
	end)()

	local function handle(action: any, args: any)
		args = if typeof(args) == "table" then args else {}
		if action == "status" then
			local status = rehearsalStatus()
			status.twin = 1
			status.twinActive = twinBox.active()
			return status
		elseif typeof(action) == "string" and string.sub(action, 1, 4) == "twin" then
			return twinBox.handle(action, args)
		elseif action == "begin" then
			-- A rehearsal turns fleet reports off: never on a public server, and not on a twin.
			if serverType() == "public" then
				return { ok = false, error = "no rehearsal on a public server" }
			end
			if twinBox.active() then
				return { ok = false, error = "a twin restore began on this server" }
			end
			return accept(args.ticket)
		end
		if not ticket then
			return { ok = false, error = "no rehearsal began on this server (begin with a signed ticket first)" }
		end
		if os.time() > ticket.x then
			return { ok = false, error = "the rehearsal ticket expired" }
		end
		if action == "swap" then
			local assetId = idOf(args.assetId)
			if assetId == nil or (assetId ~= ticket.f and assetId ~= ticket.t) then
				return { ok = false, error = "the ticket names other builds" }
			end
			-- 0.5.15: the candidate of a branch ticket runs under the signed branch b; the live build under the server's own.
			local branch = if ticket.b ~= nil and assetId == ticket.t then ticket.b else (ticket.home or myBranch)
			-- seq orders later deploys of that branch on this server. Back home: the seq the server had when the ticket
			-- began. Under b: on a branch that takes only signed builds, its signed head's seq (an unsigned seq could reopen
			-- old signed deploys or shut out new ones); on a dev branch the head's seq the CLI sends (dev rules anyway).
			local seq
			if branch == myBranch then
				seq = appliedSeq
			elseif branch == ticket.home then
				seq = ticket.homeSeq
			elseif requiresSignatures(branch) then
				local signed = signedHead(branch)
				seq = if signed and typeof(signed.seq) == "number" then signed.seq else 0
			else
				local seqArg = args.seq
				seq = if typeof(seqArg) == "number" and seqArg >= 0 and seqArg % 1 == 0 and seqArg <= 2 ^ 53 then seqArg else 0
			end
			local head = admit({
				assetId = assetId,
				artifactId = if typeof(args.artifactId) == "string" then args.artifactId else nil,
				seq = seq,
				branch = branch,
				channel = branchChannelOf(branch),
				-- A prod branch takes only prod-channel payloads, as its live servers do.
				requireChannel = if requiresSignatures(branch) then "prod" else nil,
			}, "rehearsal")
			-- Wait out a running or queued swap (the boot swap) instead of queuing behind it.
			local waitUntil = os.clock() + 30
			while (busy or pendingHead ~= nil) and os.clock() < waitUntil do
				task.wait(0.2)
			end
			if busy or pendingHead ~= nil then
				return { ok = false, error = "another swap is still running after 30 s" }
			end
			local started = os.clock()
			local old = { myBranch, appliedSeq }
			myBranch, appliedSeq = branch, seq
			local report = swapTo(head, "rehearsal")
			if not report.ok then
				-- Failed (even at "start", where the old generation is gone and a last-known-good restore follows): back to
				-- the server's branch, so the restore picks from its builds, never from b's.
				myBranch, appliedSeq = old[1], old[2]
			end
			return {
				ok = report.ok == true,
				error = report.error or (report.queued and "another swap is running") or nil,
				seconds = os.clock() - started,
				loadSeconds = report.loadSeconds,
				swapSeconds = report.swapSeconds,
				stopSeconds = report.stopSeconds,
				generation = report.generation,
			}
		elseif action == "persistSet" then
			if typeof(args.key) ~= "string" then
				return { ok = false, error = "bad key" }
			end
			local store = Api.persistPeek(REHEARSAL_PERSIST_KEY)
			if typeof(store) ~= "table" then
				store = {}
				Api.persistPoke(REHEARSAL_PERSIST_KEY, store)
			end
			store[args.key] = args.value
			return { ok = true }
		elseif action == "persistGet" then
			local store = Api.persistPeek(REHEARSAL_PERSIST_KEY)
			return { ok = true, value = if typeof(store) == "table" and typeof(args.key) == "string" then store[args.key] else nil }
		elseif action == "stop" then
			if busy then
				return { ok = false, error = "a swap is running" }
			end
			local generation = current
			if not generation then
				return { ok = false, error = "nothing is running" }
			end
			busy = true
			local ok, seconds = pcall(stopGeneration, generation, { reason = "rehearsal" })
			dropReportListeners(generation)
			current = nil
			replicatedRoot:SetAttribute("ActiveGeneration", nil)
			busy = false
			return { ok = ok, seconds = if ok then seconds else nil, error = if ok then nil else tostring(seconds) }
		end
		return { ok = false, error = `unknown action {tostring(action)}` }
	end

	-- 0.5.13: the box exists on every server (a twin capture runs on public servers too); "begin" and "twinBegin"
	-- refuse on public servers, so only a signed capture (read-only) and "status" work there.
	do
		local box = Instance.new("Configuration")
		box.Name = REHEARSAL_NAME
		box:SetAttribute("Protocol", REHEARSAL_PROTOCOL)
		box:SetAttribute("Twin", 1)
		box:SetAttribute("Kernel", Constants.KERNEL_VERSION)
		box:SetAttribute("BranchTickets", true) -- preview branch tickets (0.5.15)
		-- 0.5.13: a twinPut request and a twinRead reply carry Twin.CHUNK base64 characters; JSON may escape "/" as
		-- "\/", so allow twice that (still under the 3 MB attributes checked live).
		-- One table (the kernel chunk is near Luau's 200-local limit).
		local boxState: any = { limit = 2 * 1024 * 1024 + 8192, handlingLimit = 180, handlingSince = nil, requests = 0 }
		-- handlingLimit: seconds a request (a hook that never returns) can hold the box
		-- Clears Request `seconds` from now unless another request came meanwhile, and (withReply) Reply unless another
		-- reply was set meanwhile. Counters, so the closure holds no copy of a 2 MiB chunk, and a refused request's
		-- clear never removes a reply a slow request sets later.
		boxState.replies = 0
		function boxState.setReply(text: string)
			boxState.replies += 1
			pcall(box.SetAttribute, box, "Reply", text)
		end
		function boxState.clearAfter(seconds: number, withReply: boolean)
			local request, reply = boxState.requests, boxState.replies
			task.delay(seconds, function()
				if boxState.requests == request then
					box:SetAttribute("Request", nil)
				end
				if withReply and boxState.replies == reply then
					box:SetAttribute("Reply", nil)
				end
			end)
		end
		box:GetAttributeChangedSignal("Request"):Connect(function()
			local raw = box:GetAttribute("Request")
			if typeof(raw) ~= "string" then
				return
			end
			boxState.requests += 1
			if #raw > boxState.limit then
				boxState.clearAfter(30, false)
				return
			end
			local decoded, request = pcall(HttpService.JSONDecode, HttpService, raw)
			if not decoded or typeof(request) ~= "table" or (typeof(request.id) ~= "string" and typeof(request.id) ~= "number") then
				boxState.clearAfter(30, false)
				return
			end
			if boxState.handlingSince and os.clock() - boxState.handlingSince < boxState.handlingLimit then
				boxState.setReply(HttpService:JSONEncode({ id = request.id, ok = false, error = "busy with another request" }))
				boxState.clearAfter(30, false) -- a refused twinPut's chunk doesn't stay in Request either
				return
			end
			local mine = os.clock()
			boxState.handlingSince = mine
			task.spawn(function()
				local ok, result = pcall(handle, request.action, request.args)
				if boxState.handlingSince == mine then
					boxState.handlingSince = nil
				end
				local reply = if ok and typeof(result) == "table" then result else { ok = false, error = tostring(result) }
				reply.id = request.id
				local encoded, text = pcall(HttpService.JSONEncode, HttpService, reply)
				if not encoded or #text > (if request.action == "twinRead" then boxState.limit else 50000) then
					text = HttpService:JSONEncode({ id = request.id, ok = false, error = "reply not encodable or too large" })
				end
				boxState.setReply(text)
				if typeof(request.action) == "string" and string.sub(request.action, 1, 4) == "twin" then
					-- A twin chunk (player data) doesn't stay in the attributes: the task reads it at once.
					boxState.clearAfter(30, true)
				end
			end)
		end)
		box.Parent = ServerStorage
	end
end

-- Boot ---------------------------------------------------------------------------------------------------------------

Players.PlayerAdded:Connect(function(player)
	Fleet.heartbeat("players")
	Bundle.playerAdded(player) -- 0.5.3: join times for the debug bundles
	task.defer(sendDevStatus, player)
end)
Players.PlayerRemoving:Connect(function(player)
	lastDev[player] = nil
	if Access.forget then
		Access.forget(player.UserId) -- 0.5.10 (audit C6)
	end
	Fleet.heartbeat("players")
	Bundle.playerRemoving(player, clientStatus[player]) -- 0.5.3: kept BUNDLE_LEFT_SECONDS with their client status
	clientStatus[player] = nil
end)

-- 0.3.2 BOOT BUDGET (user requirement; plans/01 "Boot budget"): a new server runs a playable generation within
-- BOOT_BUDGET (15) seconds of the kernel start in every path, about 1-3 s normally. Every boot read starts now, in
-- parallel: the key asset, the signed settings (0.3.8; ConfigService before), both copies of the heads, the private
-- record and the deployment list. Boot
-- waits for them at most BOOT_READS_WAIT seconds from the kernel start (a read that already failed isn't waited for);
-- slow ones land later: a late private record moves the server with a swap, late heads boot a server that runs nothing
-- (or move it to a newer head). Before 0.3.2 these waits were serial (config 3 s, the private record with 1+2+4 s of
-- retries, the heads, then the key asset up to 10 s).
local keysRead = false
task.spawn(function()
	Signing.refresh("boot")
	keysRead = true
	-- 0.5.10 (audit C7): a failed boot read is retried after 5, 15, 30 and 60 s (it used to wait for the 10-minute
	-- periodic read, with only the fallback key meanwhile).
	for _, delay in { 5, 15, 30, 60 } do
		if Signing.loaded() or closing then
			break
		end
		task.wait(delay)
		local read, changed = Signing.refresh("boot")
		if not read then
			break -- no key asset configured
		end
		if changed then
			followHead("poll", true)
		end
	end
end)
-- 0.5.10 (audit S1): the settings read waits for the key asset too (up to just before KEYS_BOOT_WAIT, inside the same
-- boot gate), and the copy held is re-checked whenever the keys change, so a record signed only by a fallback key the
-- key asset revokes never sticks.
if Registry.settings.configure then
	Registry.settings.configure({
		keysPending = function()
			return not keysRead and serverType() ~= "studio" and os.clock() < kernelStartedAt + Constants.KEYS_BOOT_WAIT - 0.25
		end,
	})
end
if Registry.settings.recheck then
	Signing.configure({ onKeysChanged = Registry.settings.recheck })
end
Registry.start() -- 0.3.8: the signed settings (one DataStore read; the sync loop retries a failure)
Registry.startBootReads() -- the MemoryStore and DataStore copies of the heads, in parallel
task.spawn(Registry.refreshDeployments, 0) -- the deployment list (last-known-good candidates)
startPrivateRead()

do -- (scoped: the main chunk is near Luau's 200-local limit)
	local readsDeadline = kernelStartedAt + Constants.BOOT_READS_WAIT
	while os.clock() < readsDeadline and not (Registry.configSettled() and Registry.headsSettled() and privateBoot.done) do
		task.wait()
	end
	local state = Registry.state()
	Access.setConfig(state, Registry.known())
end
local err = if not Registry.configSettled() then "the settings read is slow (still waiting)" elseif Registry.connected() then nil else Registry.readError()
registryError = err
localMode = localPayloadSource() ~= nil -- 0.3.1: Studio only (localPayloadSource checks IsStudio)
myBranch = chooseBranch()

-- 0.3.2 (P-K8): a subscription that fails is retried (SUBSCRIBE_RETRY_DELAYS, then the last delay) until it works;
-- until then the 60 s poll is the only way deploys arrive.
local function subscribe(topic: string, handler, label: string)
	task.spawn(function()
		local attempt = 0
		while not closing do
			Budget.count("kernel", "messaging", "subscribe") -- 0.4.0
			local ok, subscribeError = pcall(function()
				MessagingService:SubscribeAsync(topic, handler)
			end)
			if ok then
				if attempt > 0 then
					print(`[TypeTorch] {label}: subscribed after {attempt} failed attempts`)
				end
				return
			end
			attempt += 1
			local delays = Constants.SUBSCRIBE_RETRY_DELAYS
			local delay = delays[math.min(attempt, #delays)]
			warn(`[TypeTorch] {label} unavailable (attempt {attempt}): {subscribeError}; retrying in {delay} s`)
			task.wait(delay)
		end
	end)
end
-- 0.5.14 SOFT SHUTDOWN (SoftShutdown.luau; plans/01 "Soft shutdown"): the Roblox parts it needs. Scoped: the main
-- chunk is near Luau's 200-local limit. A place project without SoftShutdown.luau boots without it.
-- (A function, not a do block: its locals get their own frame; the main chunk is at Luau's 200-register limit.)
;(function()
	local module = script.Parent:FindFirstChild("SoftShutdown")
	if module then
		local SoftShutdown = require(module)
		local function service(name: string)
			local ok, found = pcall(game.GetService, game, name)
			return if ok then found else nil
		end
		local serialization, encoding = service("SerializationService"), service("EncodingService")
		local zstdOk, zstd = pcall(function()
			return (Enum :: any).CompressionAlgorithm.Zstd
		end)
		local dataStore = nil
		SoftShutdown.configure({
			Constants = Constants,
			jobId = game.JobId,
			placeId = game.PlaceId,
			placeVersion = game.PlaceVersion,
			serverType = serverType,
			isStudio = function()
				return RunService:IsStudio()
			end,
			nowMs = function()
				return DateTime.now().UnixTimestampMillis
			end,
			-- The strict rule (like pins): a failed check re-reads the key asset once (rate-limited) in case it just rotated.
			verify = function(data)
				local ok, why = Signing.verifySoft(data)
				if not ok and (data.sig ~= nil or data.sigF ~= nil) then
					local _, changed = Signing.refresh("failure")
					if changed then
						ok, why = Signing.verifySoft(data)
					end
				end
				return ok, why
			end,
			isOwner = function(userId)
				return Access.isOwnerUserId(userId)
			end,
			handlers = function()
				return current and current.softHandlers
			end,
			players = function()
				return Players:GetPlayers()
			end,
			joinData = function(player)
				local data = player:GetJoinData()
				return if typeof(data) == "table" then data.TeleportData else nil
			end,
			serialize = if serialization
				then function(value)
					return serialization:SerializeValue(value)
				end
				else nil,
			deserialize = if serialization
				then function(raw)
					return serialization:DeserializeValue(raw)
				end
				else nil,
			compress = if encoding and zstdOk and zstd
				then function(raw)
					return encoding:CompressBuffer(raw, zstd, 3)
				end
				else nil,
			decompress = if encoding and zstdOk and zstd
				then function(raw)
					return encoding:DecompressBuffer(raw, zstd)
				end
				else nil,
			base64Encode = if encoding
				then function(raw)
					return encoding:Base64Encode(raw)
				end
				else nil,
			base64Decode = if encoding
				then function(raw)
					return encoding:Base64Decode(raw)
				end
				else nil,
			store = {
				set = function(key, value)
					dataStore = dataStore or game:GetService("DataStoreService"):GetDataStore(Constants.SS_STORE)
					dataStore:SetAsync(key, value)
				end,
				remove = function(key)
					dataStore = dataStore or game:GetService("DataStoreService"):GetDataStore(Constants.SS_STORE)
					return dataStore:RemoveAsync(key)
				end,
			},
			-- The lobby: a new reserved server of this place, recorded on this server's branch (like Fallback's moves).
			reserveServer = function()
				local ok, code, privateServerId = pcall(TeleportService.ReserveServer, TeleportService, game.PlaceId)
				if not ok or typeof(code) ~= "string" then
					return nil, tostring(code)
				end
				privateRecords.write(privateServerId, myBranch, 0, nil, code, privateRecords.mac)
				return code
			end,
			teleport = function(list, options)
				local made, teleportOptions = pcall(Instance.new, "TeleportOptions")
				if not made then
					return false, `TeleportOptions: {teleportOptions}`
				end
				if options.accessCode then
					teleportOptions.ReservedServerAccessCode = options.accessCode
				else
					-- The public pool, also from the lobby (a reserved server).
					pcall(function()
						(teleportOptions :: any).ForcePublicServer = true
					end)
				end
				pcall(function()
					teleportOptions:SetTeleportData(options.data)
				end)
				local ok, err = pcall(TeleportService.TeleportAsync, TeleportService, game.PlaceId, list, teleportOptions)
				return ok, if ok then nil else tostring(err)
			end,
			send = Transport.kernelSend,
			count = function(kind, op)
				Budget.count("kernel", kind, op)
			end,
			logEvent = function(entry)
				entry.job = game.JobId
				Registry.logEvent(entry)
			end,
			alert = function(level, code, message)
				fleetAlert(level, code, message, nil)
			end,
			heartbeat = function()
				Fleet.heartbeat("ss")
			end,
			warn = warn,
			print = print,
		})
		Players.PlayerAdded:Connect(SoftShutdown.onPlayerAdded)
		Players.PlayerRemoving:Connect(SoftShutdown.onPlayerRemoving)
		for _, player in Players:GetPlayers() do
			task.spawn(SoftShutdown.onPlayerAdded, player)
		end
	end
end)()

subscribe(Constants.DEPLOY_TOPIC, onDeployMessage, "deploy messages")
subscribe(Constants.PIN_TOPIC, onPinMessage, "pin messages")

-- 0.3: rekey hints (unsigned, content ignored): re-read the key asset now, rate-limited; a hint inside the window is
-- read when it opens. A key change makes the server look at its branch head again (it may be verifiable now).
do -- (scoped: the main chunk is near Luau's 200-local limit)
	local hintRetryScheduled = false
	local function onRekey()
		Signing.noteHint()
		local read, changed = Signing.refresh("hint")
		if not read then
			local due = Signing.hintDue()
			if due and not hintRetryScheduled then
				hintRetryScheduled = true
				task.delay(due + 0.1, function()
					hintRetryScheduled = false
					local _, laterChanged = Signing.refresh("hint")
					if laterChanged then
						followHead("poll", true)
					end
				end)
			end
		elseif changed then
			followHead("poll", true)
		end
	end
	subscribe(Constants.REKEY_TOPIC, function()
		task.spawn(onRekey)
	end, "rekey hints")
end

-- 0.3.2: the kernel's own fleet API sender (off without TypeTorchFleet) and its watch: a health change sends a heartbeat,
-- and failed / unverified / degraded (or no trusted head on a signed-only server) an alert.
Fleet.start()
task.spawn(function()
	-- 0.5.7: Fleet.healthWatch: no tick counts while a swap / restore holds the lock (no generation runs mid-swap or
	-- during a slow boot's mount), and a worse state alerts only after HEALTH_ALERT_TICKS ticks in a row. Starts at
	-- "ok": a server that boots with nothing running still alerts.
	local watch = Fleet.healthWatch(Constants.HEALTH_ALERT_TICKS)
	local lastNoTrusted = false
	while not closing do
		task.wait(Constants.FLEET_WATCH_SECONDS)
		if Fleet.enabled() then
			local health = Health.state()
			local changed, from = watch.tick(health, busy or restoring)
			if changed then
				Fleet.heartbeat("health")
				if from then
					local detail = if current and current.health.lastError then `: {current.health.lastError}` else ""
					fleetAlert(if health == "degraded" then "warning" else "critical", `health_{health}`, `health {from} -> {health}{detail}`, nil)
				end
			end
			local noTrusted = requiresSignatures(myBranch) and myBranch ~= nil and headFor(myBranch) == nil
			if noTrusted and not lastNoTrusted then
				fleetAlert("critical", "no_trusted_head", `branch {myBranch}: no trusted prod head`, nil)
			end
			lastNoTrusted = noTrusted
		end
	end
end)

-- 0.3.2: one BindToClose for the server's lifetime: no more swaps, and the running generation's onClose handler
-- (api:onClose; the framework runs its modules' onStop and its analytics engine's last flush) gets CLOSE_DEADLINE s.
do -- (scoped: the main chunk is near Luau's 200-local limit)
	local function onClose()
		closing = true
		local closeStarted = os.clock()
		-- 0.5.3: a closing debug bundle, only when something failed in the last BUNDLE_CLOSE_WINDOW s (or the one still
		-- waiting), in parallel with everything below and inside the same deadline.
		local bundleDone = false
		task.spawn(function()
			pcall(Bundle.closing, Constants.CLOSE_DEADLINE * 0.9)
			bundleDone = true
		end)
		-- The fleet API hears a clean close (not a lost server), in parallel with the generation's handler.
		-- 0.5.10 (audit C4): both are waited for below (within the close deadline), or Roblox ends their requests.
		local fleetDone, errorsDone = false, false
		task.spawn(function()
			pcall(Fleet.closing, 3)
			fleetDone = true
		end)
		-- 0.4.0: the last error reports go out too.
		task.spawn(function()
			pcall(Errors.closing)
			errorsDone = true
		end)
		-- 0.5.0: no new remote debug polls (0.5.7: and no stream posts).
		RemoteDebug.close()
		LiveDebug.close()
		-- 0.3.6 (plans/17): closing in the middle of a swap (the old generation stopped, the next not ready yet): the
		-- starting generation's handler if it installed one, else the stopped generation's (its last flush).
		local generation = current
		if not generation then
			if startingGeneration and startingGeneration.closeHandler then
				generation = startingGeneration
			elseif stoppedInSwap and stoppedInSwap.closeHandler then
				generation = stoppedInSwap
			end
		end
		local handler = generation and generation.closeHandler
		if handler then
			local done = false
			local thread = task.spawn(function()
				local ok, closeError = pcall(handler)
				if not ok then
					warn(`[TypeTorch] {generation.name} onClose threw: {closeError}`)
				end
				done = true
			end)
			local deadline = os.clock() + Constants.CLOSE_DEADLINE
			while not done and os.clock() < deadline do
				task.wait()
			end
			if not done then
				pcall(task.cancel, thread)
				warn(`[TypeTorch] {generation.name} onClose took more than {Constants.CLOSE_DEADLINE} s`)
			end
		end
		while not bundleDone and os.clock() < closeStarted + Constants.CLOSE_DEADLINE do
			task.wait()
		end
		local telemetryDeadline = closeStarted + math.min(4, Constants.CLOSE_DEADLINE)
		while not (fleetDone and errorsDone) and os.clock() < telemetryDeadline do
			task.wait()
		end
	end
	local bound, bindError = pcall(function()
		game:BindToClose(onClose)
	end)
	if not bound then
		warn(`[TypeTorch] BindToClose failed: {bindError}`)
	end
end

-- 0.3.2 (boot budget): a prod server waits for the key asset at most KEYS_BOOT_WAIT seconds from the kernel start (it
-- was read in parallel with everything else); after that the fallback key decides, by the strict rule, until the key
-- asset loads.
if serverType() ~= "studio" and requiresSignatures(myBranch) then
	local keysDeadline = kernelStartedAt + Constants.KEYS_BOOT_WAIT
	while not keysRead and os.clock() < keysDeadline do
		task.wait()
	end
end
local signedBoot = requiresSignatures(myBranch)
local keys = Signing.summary()
print(`[TypeTorch] kernel {Constants.KERNEL_VERSION}{if KERNEL_BUILD then `@{KERNEL_BUILD}` else ""} (API {Constants.KERNEL_API}) on a {serverType()} server, branch {myBranch}, {if localMode then "local payload (ServerStorage.TypeTorchDev.Payload)" elseif signedBoot then `signed deploys only (keys: {keys.mode})` else "unsigned deploys allowed"}`)
if signedBoot and not Signing.configured() then
	warn(`[TypeTorch] this kernel has no KeyAssetId or FallbackPublicKey, so as a prod server it refuses every deploy. Run typetorch keys init (and keys init --fallback), then typetorch kernel deploy.`)
end

-- A stored pin (newServer with an artifact, or a pin on this private server) wins until the branch moves past it.
-- 0.3: private/<id> is game-written, so on a prod server the pin must be a signed prod deploy.
if bootPin and signedBoot and not signedProd(if typeof(bootPin.branch) == "string" then bootPin.branch else myBranch, bootPin) then
	refuse("pin", "the stored pin is not a signed prod deploy; booting the branch head", { assetId = bootPin.assetId, artifactId = bootPin.artifactId })
	bootPin = nil
end
-- 0.3 boot on a prod server (user decisions): the verified heads, newest first (signed, or the exact bootstrap match),
-- then the bootstrap head itself. Each must still be Channel "prod" and only Folders and ModuleScripts at mount; a head
-- that fails is skipped for the next one. 0.5.10 (audit S3): the BOOT FAIL-SAFE (the other stored heads, blind, newest
-- first: "never boot an empty game") is no longer here. It is Fallback's LAST step (tryBlind below), after the signed
-- peers and the baked backup, so unverified code runs only when every signed option failed. Blind trust is for this
-- server's first generation only: everything after stays strictly verified, and a blind boot doesn't move appliedSeq (a
-- forged seq can't block the next signed deploy).
local bootSigned
local function bootSignedOnce()
	local tried = {}
	local cut = false -- 0.3.6: out of boot time with a fallback ready (Fallback.cutOff): the rest are retried later
	local tookOver = false -- 0.5.2: another swap left a generation running while boot waited for the lock
	local function try(head, how: string): boolean
		local key = `{tostring(head.assetId)}#{tostring(head.seq)}`
		if tried[key] or cut then
			return false
		end
		if not current and Fallback.cutOff() then
			cut = true
			print("[TypeTorch] boot: out of boot time with a fallback ready; the other candidates are retried in the background")
			return false
		end
		tried[key] = true
		-- 0.5.2 (the 2026-10-11 prod alerts: deploy #117 "failed (swap): ?", then no_trusted_head): another swap (a
		-- deploy message that arrived during boot, a pin, the last-known-good chain) may hold the swap lock. swapTo
		-- would only queue this head ({ ok = false, queued = true }), and boot used to count that as a final failure of
		-- every candidate. Wait for it like the deploy worker does; if it left something running, boot is done.
		while busy or restoring do
			task.wait(0.1)
		end
		if current then
			tookOver = true
			return true
		end
		if closing then
			return false
		end
		local report = swapTo(head, "boot")
		if report.queued then
			return false -- not a failure: the queued head runs when the lock frees (swapTo's pendingHead)
		end
		if report.ok then
			if how ~= "blind" and typeof(head.seq) == "number" then
				appliedSeq = math.max(appliedSeq, head.seq)
			end
			return true
		end
		if how ~= "blind" then
			noteFailure(head, "boot", report) -- a verified head that failed to LOAD is retried and replaces the fallback
		end
		return false
	end
	local verified = headFor(myBranch)
	if verified and try(verified, admitted[verified] or "signed") then
		return
	end
	-- The other verified heads, newest first: stored heads, and (0.3.2, P-K3) this branch's deployment history, each
	-- trusted only when it verifies (signed prod, or the exact bootstrap match). Artifacts that failed here are skipped.
	local candidates = Registry.bootCandidates(myBranch)
	local trusted = {}
	for _, candidate in candidates do
		if trustedProd(myBranch, candidate) then
			table.insert(trusted, cloneHead(candidate))
		end
	end
	local entriesOk, entries = pcall(deploymentEntries)
	if entriesOk then
		for _, entry in entries do
			if entry.branch == myBranch and typeof(entry.assetId) == "number" then
				local head = pinHead(entry)
				head.pinned = nil
				if trustedProd(myBranch, head) then
					table.insert(trusted, head)
				end
			end
		end
	end
	table.sort(trusted, function(a, b)
		local seqA, seqB = if typeof(a.seq) == "number" then a.seq else -1, if typeof(b.seq) == "number" then b.seq else -1
		return seqA > seqB
	end)
	for _, head in trusted do
		if not failedHere[head.assetId] and try(admit(head, if signedProd(myBranch, head) then "signed" else "bootstrap"), admitted[head]) then
			return
		end
	end
	local bootstrap = bootstrapFor(myBranch)
	if bootstrap and not failedHere[bootstrap.assetId] and try(bootstrap, "bootstrap") then
		return
	end
	if cut then
		return
	end
	-- Audit S3: the fail-safe is Fallback's last step; without Fallback.luau (no peers, no backup) it runs here.
	if Fallback.missing and Fallback.blindNow and Fallback.blindNow() then
		return
	end
	warn(`[TypeTorch] branch {myBranch}: nothing loaded (no verified or bootstrap head){if err then ` (registry: {err})` else ""}; signed peers and the backup next, an unverified stored head only after both, and waiting for a signed deploy`)
	fleetAlert("critical", "no_trusted_head", `branch {myBranch}: nothing loaded (no verified or bootstrap head)`, nil)
end
-- 0.3.6: Fallback's chain waits while a boot is between its candidates.
bootSigned = function()
	Fallback.bootBegin()
	local ok, bootError = pcall(bootSignedOnce)
	Fallback.bootEnd()
	if not ok then
		warn(`[TypeTorch] boot failed: {bootError}`)
	end
end

-- 0.3.6 NEVER AN EMPTY SERVER: the kernel side of Fallback.luau (what the fallbacks may do, under the kernel's rules).
do -- (scoped: the main chunk is near Luau's 200-local limit)
	-- A peer's reply as a head, its fields checked one by one (untrusted: any server of the universe can answer).
	local function peerHead(row)
		local function text(value, max)
			return if typeof(value) == "string" and #value > 0 and #value <= max then value else nil
		end
		if typeof(row) ~= "table" or typeof(row.a) ~= "number" or row.a % 1 ~= 0 or row.a <= 0 then
			return nil
		end
		return {
			assetId = row.a,
			artifactId = text(row.i, 100),
			seq = if typeof(row.s) == "number" and row.s == row.s then row.s else nil,
			commit = text(row.c, 64),
			channel = if row.ch == "prod" or row.ch == "dev" then row.ch else nil,
			branch = myBranch,
			t = if typeof(row.t) == "number" then row.t else nil,
			r = if row.r == 1 or row.r == "resign" then row.r else nil,
			rollback = if row.r == 1 then true else nil,
			sig = text(row.sig, 100),
			sigF = text(row.sigF, 100),
		}
	end

	-- Audit S3: the boot fail-safe, Fallback's last step (after peers and the backup): a prod server that never ran a
	-- generation boots an UNVERIFIED stored head of its branch (newest first) rather than stay empty. Critical alert
	-- booted_unverified. Returns whether one runs.
	local function tryBlind(): boolean
		if localMode or closing or current or lastGeneration ~= nil or not myBranch or not requiresSignatures(myBranch) then
			return current ~= nil
		end
		for _, candidate in Registry.bootCandidates(myBranch) do
			if closing or current then
				return current ~= nil
			end
			if typeof(candidate.assetId) == "number" and not trustedProd(myBranch, candidate) and not failedHere[candidate.assetId] then
				while busy or restoring do
					task.wait(0.1)
				end
				if current or lastGeneration ~= nil then
					return current ~= nil
				end
				local head = admit(table.clone(candidate), "blind")
				local report = swapTo(head, "boot")
				if report.ok then
					warn(
						`[TypeTorch] BOOT FAIL-SAFE: no verified head, signed peer or backup for {myBranch} loaded, so this server booted the UNVERIFIED stored head {head.artifactId or `asset-{head.assetId}`} (seq {tostring(head.seq)}). Updates still need signatures; the next signed deploy replaces it.`
					)
					Registry.logEvent({ action = "booted_unverified", branch = myBranch, assetId = head.assetId, artifactId = head.artifactId, seq = head.seq, job = game.JobId })
					fleetAlert("critical", "booted_unverified", `no verified head, signed peer or backup for {myBranch} loaded; booted the unverified stored head {head.artifactId or head.assetId}`, head)
					return true
				end
			end
		end
		return false
	end
	-- A place project without Fallback.luau (the kernel stubs it): the boot runs the fail-safe itself (bootSignedOnce).
	if Fallback.missing then
		Fallback.blindNow = tryBlind
	end
	Fallback.configure({
		-- 0.4.0: the roll call's MessagingService requests count for the budget view.
		count = function(kind: string, op: string)
			Budget.count("kernel", kind, op)
		end,
		startedAt = kernelStartedAt,
		jobId = game.JobId,
		placeId = game.PlaceId,
		replicatedRoot = replicatedRoot,
		serverType = serverType,
		branch = function()
			return myBranch
		end,
		current = function()
			return current
		end,
		everRan = function()
			return lastGeneration ~= nil
		end,
		-- No swap, deploy worker, last-known-good chain or queued swap is in flight.
		idle = function()
			return not busy and not workerRunning and not restoring and pendingHead == nil
		end,
		closing = function()
			return closing
		end,
		localMode = function()
			return localMode
		end,
		swapTo = function(head, reason)
			return swapTo(head, reason)
		end,
		admitBackup = function(head)
			return admit(head, "backup")
		end,
		tryBlind = tryBlind, -- audit S3: see above
		-- 4. On prod servers a peer's build runs only when this kernel trusts it: a valid signature by the strict rule, a
		-- deployment entry of this branch for the same asset that verifies, or the BootstrapHeads match. Peers can never
		-- make a prod server trust an unsigned build. Dev servers take it like a deploy message (same trust).
		trustPeer = function(row)
			local head = peerHead(row)
			if not head then
				return nil, "a malformed reply"
			end
			if failedHere[head.assetId] then
				return nil, `{head.artifactId or head.assetId} failed on this server before`
			end
			if not requiresSignatures(myBranch) then
				return head
			end
			if head.channel == "prod" and trustedProd(myBranch, head) then
				return admit(head, if signedProd(myBranch, head) then "signed" else "bootstrap")
			end
			local entriesOk, entries = pcall(deploymentEntries)
			if entriesOk then
				for _, entry in entries do
					if entry.branch == myBranch and entry.assetId == head.assetId then
						local candidate = pinHead(entry)
						candidate.pinned = nil
						if trustedProd(myBranch, candidate) then
							return admit(candidate, if signedProd(myBranch, candidate) then "signed" else "bootstrap")
						end
					end
				end
			end
			return nil, "not signed, and no verified deployment entry or BootstrapHeads entry for it"
		end,
		noteApplied = function(head)
			if typeof(head.seq) == "number" and (not requiresSignatures(myBranch) or admitted[head] == "signed" or admitted[head] == "bootstrap") then
				appliedSeq = math.max(appliedSeq, head.seq)
			end
		end,
		-- 5. The branch head, as a normal swap (players stay). nil when there is nothing to try.
		retryHead = function()
			if not myBranch or localMode or closing then
				return nil
			end
			if twinServer then
				return nil -- a twin runs the snapshot's build only (plans/41); never the branch head over its restored store
			end
			Registry.refreshStoredHead(myBranch, 0)
			local head = headFor(myBranch)
			if not head or typeof(head.assetId) ~= "number" or failedHere[head.assetId] then
				return nil
			end
			if current and not current.backup and head.assetId == current.artifact.assetId then
				return nil
			end
			local reason = if current then "deploy" elseif lastGeneration then "auto-rollback" else "boot"
			local report = swapTo(head, reason)
			if report.ok then
				if typeof(head.seq) == "number" then
					appliedSeq = math.max(appliedSeq, head.seq)
				end
				failing = nil
				if reason == "deploy" then
					reportOutcome(head, "swapped", { d = (report.loadSeconds or 0) + (report.swapSeconds or 0) })
				end
			end
			return report
		end,
		retryLastKnownGood = function()
			return restoreLastKnownGood(nil, "recovery", { quiet = true })
		end,
		-- The branch head runs here (a pin or a Studio local payload count as "where it should be": a person chose them).
		headRunning = function()
			if localMode then
				return true
			end
			if not current or current.backup then
				return false
			end
			if current.pinned then
				return true
			end
			local head = myBranch and headFor(myBranch)
			return head ~= nil and (head.assetId == current.artifact.assetId or (head.artifactId ~= nil and head.artifactId == current.artifact.id))
		end,
		hasHead = function()
			return myBranch ~= nil and headFor(myBranch) ~= nil
		end,
		-- What this server tells an asking kernel: its build, if it runs healthy, unpinned, for PEER_MIN_UPTIME seconds.
		peerRow = function()
			local kind = serverType()
			if kind == "studio" or not current or current.backup or current.unverified or current.pinned or current.localPayload or current.head.experiment then
				return nil
			end
			local artifact, head = current.artifact, current.head
			if typeof(artifact.assetId) ~= "number" or Health.state() ~= "ok" or os.time() - current.startedAt < Constants.PEER_MIN_UPTIME then
				return nil
			end
			return {
				b = myBranch,
				a = artifact.assetId,
				i = artifact.id,
				s = head.seq,
				c = artifact.commit,
				ch = head.channel or artifact.channel,
				t = head.t,
				r = head.r,
				sig = head.sig,
				sigF = head.sigF,
				st = kind,
				n = #Players:GetPlayers(),
				m = Players.MaxPlayers,
				h = "ok",
				u = os.time() - current.startedAt,
				-- A reserved server's access code (universe-internal, like the framework's roll call), so players of a
				-- reserved server on this branch can be moved here.
				k = if kind == "reserved" then ownAccessCode else nil,
			}
		end,
		-- 2. A new reserved server on this branch (private and reserved servers' moves).
		reserveServer = function()
			local ok, code, privateServerId = pcall(TeleportService.ReserveServer, TeleportService, game.PlaceId)
			if not ok then
				return nil, tostring(code)
			end
			privateRecords.write(privateServerId, myBranch, 0, nil, code, privateRecords.mac)
			return code
		end,
		ownAccessCode = function()
			return ownAccessCode
		end,
		kernelSend = Transport.kernelSend,
		alert = function(level, code, message, head)
			fleetAlert(level, code, message, head)
		end,
		-- 0.5.3: players are being moved off this server: a debug bundle (the alert right after joins it).
		moved = function(level, text)
			pcall(Bundle.trigger, "players_moved", level, text, { stage = "fallback", error = text })
		end,
		logEvent = function(entry)
			entry.job = game.JobId
			Registry.logEvent(entry)
		end,
		refuse = refuse,
		warn = warn,
		print = print,
	})
end

-- 0.5.4: live reload in a Studio playtest. The TypeTorch Studio plugin (typetorch/cli studio-plugin) syncs Rojo into
-- the playtest's server and sets the attribute LiveReload = true on ServerStorage.TypeTorchDev while that sync is up.
-- Then a change to the local payload (a script's Source, a name, an instance added or removed) reloads a fresh clone
-- of it once the changes settle (LIVE_RELOAD_SETTLE after the last one), like Reload does: no Stop + Play. Changes
-- made while the attribute is off (Rojo's first sync, a dev editing by hand) are dropped, not saved for later.
local LIVE_RELOAD_SETTLE = 0.4

local function watchLocalPayload()
	local dev = ServerStorage:FindFirstChild("TypeTorchDev")
	if not dev then
		return
	end
	local changedAt: number? = nil
	local connections: { RBXScriptConnection } = {}
	local function changed()
		changedAt = os.clock()
	end
	-- 0.5.5: a game Script may not touch `Source` (GetPropertyChangedSignal("Source") and reading it both need the
	-- PluginOrOpenCloud capability, so 0.5.4 warned "live reload is off" on every playtest), but `Changed` still
	-- reports the property name: a script's Source and Name are watched through it, other instances through Name.
	local function watch(instance: Instance)
		if instance:IsA("LuaSourceContainer") then
			table.insert(
				connections,
				instance.Changed:Connect(function(property)
					if property == "Source" or property == "Name" then
						changed()
					end
				end)
			)
		else
			table.insert(connections, instance:GetPropertyChangedSignal("Name"):Connect(changed))
		end
	end
	local function rewire()
		for _, connection in connections do
			connection:Disconnect()
		end
		table.clear(connections)
		local source = localPayloadSource()
		if not source then
			return
		end
		for _, instance in source:GetDescendants() do
			watch(instance)
		end
		table.insert(
			connections,
			source.DescendantAdded:Connect(function(instance)
				watch(instance)
				changed()
			end)
		)
		table.insert(connections, source.DescendantRemoving:Connect(changed))
	end
	rewire()
	-- Rojo may replace the Payload model itself.
	dev.ChildAdded:Connect(function(child)
		if child.Name == "Payload" then
			rewire()
			changed()
		end
	end)
	dev.ChildRemoved:Connect(function(child)
		if child.Name == "Payload" then
			rewire()
		end
	end)
	task.spawn(function()
		while not closing do
			task.wait(0.1)
			if changedAt and os.clock() - changedAt >= LIVE_RELOAD_SETTLE then
				changedAt = nil
				if dev:GetAttribute("LiveReload") == true and localPayloadSource() then
					print("[TypeTorch] live reload: the local payload changed")
					spawnOnKernel(function()
						local report = reload(nil)
						if not report.ok then
							warn(`[TypeTorch] live reload failed: {report.error or "see above"}`)
						end
					end)
				end
			end
		end
	end)
end

local bootHead = headFor(myBranch)
if localMode then
	local watching, watchError = pcall(watchLocalPayload)
	if not watching then
		warn(`[TypeTorch] live reload is off: {watchError}`)
	end
	-- 0.3.1: Studio with ServerStorage.TypeTorchDev.Payload: mount a clone of it; deploys and the poll don't move this
	-- session, Reload remounts the local copy.
	local head = localHead()
	if head then
		swapTo(head, "boot")
	end
	if not current then
		warn(`[TypeTorch] the local payload didn't start (see above); fix it, then Stop + Play`)
	end
elseif bootPin and (not bootHead or (bootHead.seq or 0) <= (bootPin.headSeq or 0)) then
	appliedSeq = math.max(bootPin.headSeq or 0, if bootPin.branch == myBranch then bootPin.seq or 0 else 0)
	local head = table.clone(bootPin)
	head.headSeq = nil
	head.pinned = true
	if signedBoot then
		admit(head, "signed")
	end
	print(`[TypeTorch] booting pinned artifact {bootPin.artifactId or bootPin.assetId}`)
	swapTo(head, "pin")
	if not current then
		appliedSeq = -1
		-- The pinned artifact failed to start: fall back to the branch head.
		if signedBoot then
			bootSigned()
		elseif bootHead then
			followHead("boot", false)
		end
	end
elseif signedBoot then
	bootSigned()
elseif bootHead then
	followHead("boot", false)
else
	warn(`[TypeTorch] branch {myBranch} has no artifact yet{if err then ` (registry: {err})` else ""}; waiting for a deploy`)
end
-- 0.3.6: the boot section returned. If nothing runs once it settles: peers, the backup, background retries, and at the
-- boot budget the moves (Fallback.luau).
Fallback.start()

-- 0.3.2 (boot budget): heads that were still on their way at the gate. When both copies are in: a server that runs
-- nothing boots again (a usable head may have come), one that runs something follows the head now instead of at the
-- next poll. The 0.2.0 per-branch head key is looked at then too (it never holds the boot).
task.spawn(function()
	local deadline = os.clock() + 120
	while not Registry.headsDone() and os.clock() < deadline do
		task.wait(0.1)
	end
	Registry.migrateLegacyHead(myBranch)
	if closing or localMode then
		return
	end
	if not current and not busy and not workerRunning and not Fallback.busy() then
		print("[TypeTorch] the stored heads are in: booting again")
		if requiresSignatures(myBranch) then
			bootSigned()
			if not current and Fallback.lateBlind then
				Fallback.lateBlind() -- audit S3: peers and the backup already failed this episode
			end
		else
			followHead("boot", false)
		end
	elseif current then
		followHead("poll", true)
	end
end)

-- 0.3.2 (P-K8, boot budget): a stored branch that arrived after the boot gate, or was unreadable then, is applied late
-- with a swap (its pin isn't: the server already runs). The sync loop retries unreadable ones.
applyLatePrivate = function(override)
	local branch = branchFromOverride(override)
	bootPin = nil
	if branch ~= myBranch and not localMode then
		print(`[TypeTorch] this server's stored branch is readable now: moving to {branch}`)
		myBranch = branch
		appliedSeq = -1
		followHead("branch", false)
	end
end

local function retryPrivateRead()
	local override, readError = privateRecords.read(game.PrivateServerId, privateRecords.check)
	if readError then
		return
	end
	privateReadPending = false
	if override then
		applyLatePrivate(override)
	end
end

-- The one sync loop (0.3.2, Registry.startSync): every POLL_SECONDS the registry re-reads the signed settings (at most
-- every SETTINGS_REFRESH_SECONDS), then this re-reads the stored head (the backup for missed messages) and follows it.
Registry.startSync(Constants.POLL_SECONDS, function()
	if privateReadPending then
		retryPrivateRead()
	end
	Registry.refreshStoredHead(myBranch, 0)
	followHead("poll", true)
end)


-- 0.3: the key asset, re-read about every 10 minutes (a rotation without a hint still lands, and shows as a change).
task.spawn(function()
	while true do
		task.wait(Constants.KEYS_REFRESH_SECONDS)
		local _, changed = Signing.refresh("periodic")
		if changed then
			followHead("poll", true)
		end
	end
end)
for _, player in Players:GetPlayers() do
	sendDevStatus(player)
end
