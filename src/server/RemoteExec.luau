--!nonstrict
-- TypeTorch kernel 0.6.0: REMOTE EXEC (plans/37, "Contract v2" 2027-01-01, which replaced v1). The remote-debug op `exec`
-- runs a SIGNED Luau snippet on this server and answers with what it printed, what it returned and how long it took.
--
-- The request comes over the remote-debug poll (RemoteDebug.luau: the signed settings' backend, owners only, the
-- command rate limit, the secret scrub of every answer). On top of that, this module checks, in this order (each
-- refusal is the command answer { ok = false, error = "<code>", signer? }, counted in info().refused[code]):
--   disabled       the signed settings' backend.exec.enabled is not true (the kill switch); keys_pending instead while
--                  the key asset hasn't loaded here (exec reads backend.exec only from a main-key-verified copy);
--   rules          this server's rules ("dev" | "prod") are not in backend.exec.rules (default EXEC_DEFAULT_RULES);
--   bad_request    the args' shape: { v = 2, id (32 lowercase hex), h (64 lowercase hex), exp, engine = "vm",
--                  timeout (1-30, default 10), rules ("dev" | "prod"), bytecode (base64, at most EXEC_BYTECODE_MAX
--                  bytes, a bytecode version Fiu runs), sig (a string), label? (at most 80 characters), j? } (`sigF` is
--                  ignored: exec takes the main key only);
--   wrong_job      args.j is there and isn't this server's JobId (the signature binds the JobId anyway: the kernel puts
--                  its own JobId in the signed text, so a request signed for another server fails `signature`);
--   rules_mismatch args.rules (signed) isn't this server's effective rules: the signer meant another tier;
--   expired        now > exp + EXEC_EXP_SKEW;  too_far: exp > now + EXEC_EXP_AHEAD (180 s);
--   replay         the id is among the last EXEC_REPLAY_IDS accepted;
--   hash           sha256(bytecode) ~= h;
--   keys_pending   the key asset hasn't loaded on this server yet (exec never falls back to the baked fallback key);
--   signature      sig doesn't verify over "tt1exec2\n<id>\n<JobId>\n<h>\n<exp>\n<engine>\n<timeout>\n<rules>" with the
--                  LOADED key asset's main keys, revocations applied (Signing.verifyExec; after a failure, one
--                  Signing.refresh("failure") and a retry, like deploys);
--   busy           an exec runs already (one at a time);
--   rate_limited   EXEC_PER_MINUTE runs a minute already.
-- Refusals after the signature verified (busy, rate_limited) carry `signer`, the key's fingerprint (8 hex).
--
-- The run: the bytecode (compiled on the owner's PC by the CLI with Lune's luau.compile) runs in the vendored Fiu VM
-- (vendor/fiu, MIT, pinned commit, TypeTorch's hardening listed in its header; no loadstring anywhere) on a kernel thread
-- (a swap can't end it), in a fresh environment (game, workspace, Enum, Instance, the datatypes, task, typeof, the
-- standard libraries, captured print / warn, inspect, players, `require` of ModuleScript Instances outside the kernel's
-- own containers, and the running generation's TypeTorch / modules through its api:onRemoteDebug handler, op
-- "exec.env"). Every snippet has an interrupt budget (EXEC_INTERRUPTS: loops, backward jumps and calls; `while true do
-- end` ends with "interrupt budget exhausted") and a wall-clock deadline of `timeout` s (yields allowed). The VM is
-- CLOSED after every run (ok, error, budget or deadline) before its returns are read, so nothing the snippet left
-- behind (a connection, a spawned thread, a metamethod) runs VM code afterwards. Output is scrubbed of the settings'
-- secrets and then also written to the server log as "[exec <id8>] ...". One summary log line per request, with the
-- signer's fingerprint.
--
-- Honest limit (plans/37 v2): a signed snippet is full trust on this server. The require limits, the configure lock and
-- the captured functions stop accidents and casual tampering (a payload replacing module fields), not a determined
-- signer.

local Constants = require(game:GetService("ReplicatedStorage"):WaitForChild("TypeTorchKernelShared"):WaitForChild("Constants"))

local RemoteExec = {}

local function now()
	return os.clock()
end

local deps = {
	-- Signing.luau, passed as function VALUES (captured by the kernel before any payload runs, never looked up on the
	-- Signing table later): verifyExec(fields, sig) -> (ok, why, signer), refreshKeys(reason) -> (read, changed),
	-- keysLoaded() -> boolean, base64Decode(text) -> buffer?.
	verifyExec = nil,
	refreshKeys = function(_reason)
		return false, false
	end,
	keysLoaded = function()
		return false
	end,
	base64Decode = nil,
	-- SHA256(buffer) -> hex (vendor/ed25519/SHA256.luau).
	sha256 = nil,
	-- () -> { luau_load, luau_newsettings } (vendor/fiu/Fiu.luau; the kernel captures both at boot); nil or an error = no
	-- VM on this server.
	fiu = function()
		return nil
	end,
	-- () -> ((text) -> text): a scrubber with the current secrets (RemoteDebug.scrubber), for the server log lines.
	scrubber = function()
		return function(text)
			return text
		end
	end,
	-- () -> { Instance }: the kernel's own containers (TypeTorchKernel, TypeTorchKernelShared, TypeTorchKernelClient);
	-- the snippet's `require` refuses ModuleScripts inside them (also anything under an ancestor named TypeTorchKernel*).
	kernelContainers = function()
		return {}
	end,
	-- The real require (the snippet's is a checked wrapper).
	require = require,
	jobId = "",
	-- () -> the signed settings' backend.exec value (any), or nil.
	config = function()
		return nil
	end,
	-- () -> this server's rules ("dev" | "prod"); anything else counts as "prod".
	rules = function()
		return "prod"
	end,
	-- Runs fn on a kernel thread (spawnOnKernel).
	spawn = function(fn, ...)
		task.spawn(fn, ...)
	end,
	-- () -> ((op, args, caller) -> any)?: the running generation's api:onRemoteDebug handler.
	framework = function()
		return nil
	end,
	-- () -> { [string]: any }: the Roblox globals of the snippet's environment (game, workspace, the datatypes...).
	globals = function()
		return {}
	end,
	-- () -> { Player }: the players in this server.
	players = function()
		return {}
	end,
	-- The Vector3 constructor for vector constants in bytecode.
	vectorCtor = function(x, y, z)
		return { x = x, y = y, z = z }
	end,
	encode = nil, -- (table) -> string (JSON), to measure the answer
	clock = now,
	time = os.time,
	wait = function(seconds)
		return task.wait(seconds)
	end,
	print = print,
	warn = warn,
}

local state = {
	busy = false,
	seen = {}, -- id -> true, the last EXEC_REPLAY_IDS accepted ids
	seenOrder = {}, -- ids, oldest first
	starts = {}, -- deps.clock() of the runs in the last minute
}
local stats = { runs = 0, refused = {}, last = nil }
-- Set by RemoteExec.lock() (the kernel, right after its live configure): from then on configure and _reset refuse, so
-- a payload can't swap the checks, the signing functions or the VM.
local locked = false

function RemoteExec.configure(overrides)
	if locked then
		error("RemoteExec is locked: the kernel configured it at boot", 2)
	end
	for key, value in overrides do
		deps[key] = value
	end
end

function RemoteExec.lock()
	locked = true
	-- The module table too: a payload can't replace execute, parseConfig, heartbeat or any other field after boot.
	table.freeze(RemoteExec)
end

-- Settings ---------------------------------------------------------------------------------------------------------

-- The signed settings' backend.exec, parsed: { enabled: boolean, rules: { "dev" | "prod" } }. A missing or non-list
-- `rules` means EXEC_DEFAULT_RULES; entries other than "dev" / "prod" are dropped (an empty list allows nothing).
function RemoteExec.parseConfig(value: any)
	local enabled = typeof(value) == "table" and value.enabled == true
	local rules = {}
	local raw = if typeof(value) == "table" then value.rules else nil
	if typeof(raw) == "table" then
		for _, rule in raw do
			if (rule == "dev" or rule == "prod") and not table.find(rules, rule) then
				table.insert(rules, rule)
			end
		end
	else
		rules = table.clone(Constants.EXEC_DEFAULT_RULES or { "dev" })
	end
	return { enabled = enabled, rules = rules }
end

local function currentConfig()
	local ok, value = pcall(deps.config)
	return RemoteExec.parseConfig(if ok then value else nil)
end

-- Plain values -----------------------------------------------------------------------------------------------------

-- Text JSON can carry: valid UTF-8 (bad bytes become "?"), control characters other than \n and \t become " ".
local function safeText(text: string): string
	if not utf8.len(text) then
		local parts = {}
		local index = 1
		while index <= #text do
			local valid, bad = utf8.len(text, index)
			if valid then
				table.insert(parts, string.sub(text, index))
				break
			end
			table.insert(parts, string.sub(text, index, bad - 1))
			table.insert(parts, "?")
			index = bad + 1
		end
		text = table.concat(parts)
	end
	return (string.gsub(text, "[%z\1-\8\11-\31\127]", " "))
end

local SCALAR_LABELS = { ["function"] = "<function>", thread = "<thread>", userdata = "<userdata>", buffer = "<buffer>" }

-- `value` as plain JSON data (plans/37): depth EXEC_PLAIN_DEPTH, EXEC_PLAIN_KEYS keys a table, an Instance as
-- { instance = full name, class }, functions / threads / userdata / buffers as "<function>" etc., cycles "<cycle>",
-- NaN / infinities as text, other datatypes as "Vector3(1, 2, 3)" (EnumItems as "Enum.Material.Plastic"). Returns
-- (plain, cut) where cut says a table lost keys or depth.
function RemoteExec.plain(value: any, maxDepth: number?): (any, boolean)
	local limitDepth = maxDepth or Constants.EXEC_PLAIN_DEPTH or 6
	local limitKeys = Constants.EXEC_PLAIN_KEYS or 2000
	local seen = {}
	local cut = false
	local budget = 200000
	local function plain(v, depth)
		budget -= 1
		if budget < 0 then
			cut = true
			return "..."
		end
		local kind = typeof(v)
		if kind == "nil" then
			return "<nil>"
		elseif kind == "boolean" then
			return v
		elseif kind == "string" then
			return safeText(v)
		elseif kind == "number" then
			if v ~= v or v == math.huge or v == -math.huge then
				return tostring(v)
			end
			return v
		elseif kind == "table" then
			if seen[v] then
				return "<cycle>"
			end
			if depth >= limitDepth then
				cut = true
				return "<table>"
			end
			seen[v] = true
			local count, maxIndex = 0, 0
			for key in v do
				count += 1
				if typeof(key) == "number" and key >= 1 and key % 1 == 0 then
					maxIndex = math.max(maxIndex, key)
				end
			end
			local out = {}
			if count > 0 and maxIndex == count then
				for index = 1, math.min(count, limitKeys) do
					out[index] = plain(v[index], depth + 1)
				end
				if count > limitKeys then
					cut = true
				end
			else
				local taken = 0
				for key, inner in v do
					if taken >= limitKeys then
						cut = true
						break
					end
					local name
					if typeof(key) == "string" then
						name = safeText(key)
					elseif typeof(key) == "number" or typeof(key) == "boolean" then
						name = tostring(key)
					else
						local label = plain(key, limitDepth)
						name = if typeof(label) == "table" and label.instance then label.instance elseif typeof(label) == "string" then label else typeof(key)
					end
					if out[name] == nil then
						taken += 1
						out[name] = plain(inner, depth + 1)
					end
				end
			end
			seen[v] = nil
			return out
		elseif kind == "Instance" then
			local nameOk, fullName = pcall(function()
				return v:GetFullName()
			end)
			local classOk, class = pcall(function()
				return v.ClassName
			end)
			return { instance = if nameOk then safeText(fullName) else "?", class = if classOk then class else "Instance" }
		elseif SCALAR_LABELS[kind] then
			return SCALAR_LABELS[kind]
		end
		local ok, text = pcall(tostring, v)
		text = if ok and typeof(text) == "string" then safeText(text) else kind
		if kind == "EnumItem" or kind == "Enum" or kind == "Enums" then
			return text
		end
		return `{kind}({text})`
	end
	return plain(value, 0), cut
end

-- inspect(value, depth?): a readable multi-line rendering of a value (the snippet's pretty printer).
function RemoteExec.inspect(value: any, depth: number?): string
	local maxDepth = math.clamp(math.floor(tonumber(depth) or 3), 0, 10)
	local seen = {}
	local lines = 0
	local function render(v, level, indent)
		lines += 1
		if lines > 5000 then
			return "..."
		end
		local kind = typeof(v)
		if kind == "string" then
			return string.format("%q", v)
		elseif kind == "table" then
			if seen[v] then
				return "<cycle>"
			end
			if level >= maxDepth then
				return "{...}"
			end
			if next(v) == nil then
				return "{}"
			end
			seen[v] = true
			local keys = {}
			for key in v do
				table.insert(keys, key)
			end
			table.sort(keys, function(a, b)
				local ta, tb = typeof(a), typeof(b)
				if ta ~= tb then
					return ta < tb
				end
				if ta == "number" or ta == "string" then
					return a < b
				end
				return tostring(a) < tostring(b)
			end)
			local parts = {}
			local inner = indent .. "  "
			for index, key in keys do
				if index > 200 then
					table.insert(parts, `{inner}... ({#keys - 200} more)`)
					break
				end
				local label = if typeof(key) == "string" and string.match(key, "^[%a_][%w_]*$") then key else `[{render(key, maxDepth, inner)}]`
				table.insert(parts, `{inner}{label} = {render(v[key], level + 1, inner)}`)
			end
			seen[v] = nil
			return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
		elseif kind == "Instance" then
			local ok, name = pcall(function()
				return `{v.ClassName} {v:GetFullName()}`
			end)
			return if ok then name else "Instance"
		end
		local ok, text = pcall(tostring, v)
		return if ok then text else kind
	end
	return render(value, 0, "")
end

-- Fiu's errors, "Fiu VM Error { Name: f Line: 3 PC: 6 Opcode: CALL }: <inner>" (nested once per frame), as
-- (message, traceback: innermost frame first, "f:3" per line).
function RemoteExec.parseError(raw: any): (string, string?)
	local message = if typeof(raw) == "string" then raw else typeof(raw)
	local frames = {}
	while true do
		local name, line, rest = string.match(message, "^Fiu VM Error { Name: (.-) Line: (%S+) PC: %S+ Opcode: %S+ }: (.*)$")
		if not name then
			name, rest = string.match(message, "^Fiu VM Error { Name: (.-) PC: %S+ Opcode: %S+ }: (.*)$")
		end
		if not name then
			break
		end
		table.insert(frames, 1, if line then `{name}:{line}` else name)
		message = rest
	end
	-- An error raised inside the VM's own code names the VM's file: "<...>Fiu:868: attempt to index nil with 'x'".
	message = string.gsub(message, "^[^\n]-[Ff]iu:%d+: ", "")
	return message, if #frames > 0 then table.concat(frames, "\n") else nil
end

-- Checks ---------------------------------------------------------------------------------------------------------------

-- Counts the refusal, writes its log line and ends the op with the code (RemoteDebug answers { ok = false, error }).
-- 0.6.0 v2: the error is { code, signer? } (RemoteDebug.run answers { ok = false, error = code, signer? }).
local function refuse(code: string, args: any, signer: string?)
	stats.refused[code] = (stats.refused[code] or 0) + 1
	local id = if typeof(args) == "table" and typeof(args.id) == "string" then args.id else ""
	local id8 = if #id <= 64 and string.match(id, "^[0-9a-f]+$") then string.sub(id, 1, 8) else "?"
	deps.print(`[TypeTorch] exec {id8}: refused ({code}){if signer then `, signed by {signer}` else ""}`)
	error({ code = code, signer = signer }, 0)
end

local function isHex(text: any, length: number): boolean
	return typeof(text) == "string" and #text == length and string.match(text, "^[0-9a-f]+$") ~= nil
end

local function remember(id: string)
	state.seen[id] = true
	table.insert(state.seenOrder, id)
	while #state.seenOrder > (Constants.EXEC_REPLAY_IDS or 256) do
		local old = table.remove(state.seenOrder, 1)
		state.seen[old] = nil
	end
end

-- The request's shape: (fields for the signed text, bytecode bytes) or nil.
local function shape(args)
	if typeof(args) ~= "table" or args.v ~= 2 then -- v2 args only (v1 requests are refused, like their signed text)
		return nil
	end
	local timeout = if args.timeout == nil then (Constants.EXEC_TIMEOUT_DEFAULT or 10) else args.timeout
	if not isHex(args.id, 32) or not isHex(args.h, 64) or args.engine ~= "vm" then
		return nil
	end
	if typeof(args.exp) ~= "number" or args.exp ~= args.exp or args.exp < 0 or args.exp % 1 ~= 0 or args.exp > 2 ^ 53 then
		return nil
	end
	if typeof(timeout) ~= "number" or timeout % 1 ~= 0 or timeout < 1 or timeout > (Constants.EXEC_TIMEOUT_MAX or 30) then
		return nil
	end
	-- v2: the main key's `sig` only; a `sigF` is ignored (never checked, never a reason to refuse).
	if typeof(args.sig) ~= "string" or #args.sig > 200 then
		return nil
	end
	if args.rules ~= "dev" and args.rules ~= "prod" then
		return nil
	end
	if args.label ~= nil and (typeof(args.label) ~= "string" or utf8.len(args.label) == nil or utf8.len(args.label) > 80) then
		return nil
	end
	if args.j ~= nil and typeof(args.j) ~= "string" then
		return nil
	end
	if typeof(args.bytecode) ~= "string" or #args.bytecode == 0 or #args.bytecode > math.ceil((Constants.EXEC_BYTECODE_MAX or 65536) / 3) * 4 + 4 then
		return nil
	end
	local decoded = deps.base64Decode(args.bytecode)
	if not decoded or buffer.len(decoded) == 0 or buffer.len(decoded) > (Constants.EXEC_BYTECODE_MAX or 65536) then
		return nil
	end
	-- Fiu runs bytecode versions 3-14 (the first byte); 0 is a compile error's message, not bytecode.
	local version = buffer.readu8(decoded, 0)
	if version < 3 or version > 14 then
		return nil
	end
	return { id = args.id, j = deps.jobId, h = args.h, exp = args.exp, engine = "vm", timeout = timeout, rules = args.rules }, decoded
end

local function takeRate(): boolean
	local clock = deps.clock()
	local kept = {}
	for _, at in state.starts do
		if clock - at < 60 then
			table.insert(kept, at)
		end
	end
	state.starts = kept
	if #kept >= (Constants.EXEC_PER_MINUTE or 6) then
		return false
	end
	table.insert(state.starts, clock)
	return true
end

-- The environment ------------------------------------------------------------------------------------------------------

local STANDARD = {
	"assert", "error", "getmetatable", "ipairs", "next", "pairs", "pcall", "print", "rawequal", "rawget", "rawlen",
	"rawset", "select", "setmetatable", "tonumber", "tostring", "type", "typeof", "unpack", "xpcall", "require",
	"tick", "time", "elapsedTime", "gcinfo", "newproxy", "_VERSION",
	"math", "string", "table", "coroutine", "bit32", "utf8", "os", "debug", "buffer", "vector", "task",
}
-- Taken from the real environment (the kernel's script), here so they are captured at load.
local REAL = {
	assert = assert, error = error, getmetatable = getmetatable, ipairs = ipairs, next = next, pairs = pairs,
	pcall = pcall, print = print, rawequal = rawequal, rawget = rawget, rawlen = rawlen, rawset = rawset,
	select = select, setmetatable = setmetatable, tonumber = tonumber, tostring = tostring, type = type,
	typeof = typeof, unpack = table.unpack, xpcall = xpcall, require = require, tick = tick, time = time,
	elapsedTime = elapsedTime, gcinfo = gcinfo, newproxy = newproxy, _VERSION = _VERSION,
	math = math, string = string, table = table, coroutine = coroutine, bit32 = bit32, utf8 = utf8, os = os,
	debug = debug, buffer = buffer, vector = vector, task = task,
}

-- The snippet's `require` (v2): a ModuleScript Instance only (no asset ids: nothing is fetched from the catalog), and
-- never one inside the kernel's own containers (an ancestor named TypeTorchKernel*, or one of deps.kernelContainers):
-- a snippet doesn't get a handle on the kernel's modules by accident. Full trust otherwise (plans/37: a signed snippet
-- can do anything the server can); this is a guard rail, not a sandbox.
local KERNEL_PREFIX = "TypeTorchKernel"

local function checkedRequire(target)
	if typeof(target) ~= "Instance" then
		error("require: exec requires ModuleScript Instances only (no asset ids)", 0)
	end
	local node, depth = target, 0
	while node ~= nil and depth < 200 do
		local okName, name = pcall(function()
			return node.Name
		end)
		if okName and typeof(name) == "string" and string.sub(name, 1, #KERNEL_PREFIX) == KERNEL_PREFIX then
			error("require: the kernel's own modules are off limits to exec", 0)
		end
		local okParent, parent = pcall(function()
			return node.Parent
		end)
		node = if okParent then parent else nil
		depth += 1
	end
	local okList, containers = pcall(deps.kernelContainers)
	if okList and typeof(containers) == "table" then
		for _, container in containers do
			local inside = target == container
			if not inside then
				local okCheck, result = pcall(function()
					return target:IsDescendantOf(container)
				end)
				inside = okCheck and result == true
			end
			if inside then
				error("require: the kernel's own modules are off limits to exec", 0)
			end
		end
	end
	return deps.require(target)
end

local function buildEnv(run)
	local env = {}
	for _, name in STANDARD do
		if REAL[name] ~= nil then
			env[name] = REAL[name]
		end
	end
	local okGlobals, globals = pcall(deps.globals)
	if okGlobals and typeof(globals) == "table" then
		for name, value in globals do
			env[name] = value
		end
	end
	env.script = nil
	env.getfenv, env.setfenv, env.loadstring = nil, nil, nil
	env.require = checkedRequire
	-- error(message) from the snippet: no position (it would name the VM's file); the traceback has the line.
	env.error = function(message, level)
		if typeof(message) == "string" then
			error(message, 0)
		end
		error(message, level)
	end
	env.print = function(...)
		run.capture("output", ...)
	end
	env.warn = function(...)
		run.capture("warning", ...)
	end
	env.inspect = function(value, depth)
		return RemoteExec.inspect(value, depth)
	end
	local playersOk, list = pcall(deps.players)
	local byName = {}
	if playersOk and typeof(list) == "table" then
		for _, player in list do
			local nameOk, name = pcall(function()
				return player.Name
			end)
			if nameOk and typeof(name) == "string" then
				byName[name] = player
			end
		end
	end
	env.players = byName
	-- The running generation's runtime API and modules (framework: api:onRemoteDebug, op "exec.env"; in process).
	local handler = deps.framework()
	if typeof(handler) ~= "function" then
		table.insert(run.notes, "TypeTorch and modules are nil: no running generation with a remote debug hook (framework 0.5.0+ with devtools on)")
	else
		local ok, value = pcall(handler, "exec.env", {}, run.caller)
		if ok and typeof(value) == "table" then
			env.TypeTorch = value.TypeTorch
			env.modules = value.modules
			if value.TypeTorch == nil and value.modules == nil then
				table.insert(run.notes, "TypeTorch and modules are nil: the running framework answered exec.env without them")
			end
		elseif ok then
			table.insert(run.notes, "TypeTorch and modules are nil: the running framework doesn't support exec.env (framework older than the remote exec release)")
		else
			table.insert(run.notes, `TypeTorch and modules are nil: the framework's exec.env failed ({safeText(string.sub(tostring(value), 1, 200))})`)
		end
	end
	env._G = env
	env.shared = if typeof(shared) == "table" then shared else nil
	return env
end

-- The run ----------------------------------------------------------------------------------------------------------

local function runSnippet(bytecode: buffer, timeout: number, id8: string, caller)
	local started = deps.clock()
	local deadline = started + timeout
	local output = {}
	local outLines, outBytes = 0, 0
	local truncated = false
	local finished = false
	local run = { notes = {}, caller = caller }
	local maxLines, maxBytes = Constants.EXEC_OUTPUT_LINES or 2000, Constants.EXEC_OUTPUT_BYTES or 131072
	local scrub = function(text)
		return text
	end
	local okScrubber, scrubber = pcall(deps.scrubber)
	if okScrubber and typeof(scrubber) == "function" then
		scrub = function(text)
			local ok, scrubbed = pcall(scrubber, text)
			-- A scrub that fails logs nothing of the line rather than the raw text.
			return if ok and typeof(scrubbed) == "string" then scrubbed else "<output not logged: the scrub failed>"
		end
	end

	function run.capture(kind: string, ...)
		if finished then
			return
		end
		local count = select("#", ...)
		local parts = table.create(count)
		for index = 1, count do
			local value = select(index, ...)
			local ok, text = pcall(tostring, value)
			parts[index] = if ok and typeof(text) == "string" then text else typeof(value)
		end
		local text = safeText(table.concat(parts, " "))
		-- v2: the server log (and the bundles and log views built from it) gets the scrubbed text only.
		local logged = `[exec {id8}] {scrub(string.sub(text, 1, 2000))}`
		if kind == "warning" then
			deps.warn(logged)
		else
			deps.print(logged)
		end
		if truncated then
			return
		end
		local lines = 1
		for _ in string.gmatch(text, "\n") do
			lines += 1
		end
		if outLines + lines > maxLines or outBytes + #text > maxBytes then
			truncated = true
			local room = maxBytes - outBytes
			if outLines < maxLines and room > 0 then
				-- What fits of this one (cut at a character boundary), then nothing more.
				local cutText = string.sub(text, 1, room)
				while #cutText > 0 and utf8.len(cutText) == nil do
					cutText = string.sub(cutText, 1, -2)
				end
				local keptLines = {}
				for line in string.gmatch(cutText .. "\n", "([^\n]*)\n") do
					if outLines + #keptLines >= maxLines then
						break
					end
					table.insert(keptLines, line)
				end
				table.insert(output, { t = deps.time(), kind = kind, text = table.concat(keptLines, "\n") })
			end
			return
		end
		outLines += lines
		outBytes += #text
		table.insert(output, { t = deps.time(), kind = kind, text = text })
	end

	local result = { ok = false, returns = {}, output = output, engine = "vm", interrupts = 0 }
	local fiuOk, Fiu = pcall(deps.fiu)
	if not fiuOk or typeof(Fiu) ~= "table" then
		result.error = "not_supported: the Fiu VM is missing from this kernel (map src/server/vendor/fiu)"
		return result, run.notes, truncated
	end

	local env = buildEnv(run)
	local interrupts = 0
	local stop = nil -- "budget" | "timeout"
	local close = nil
	local budget = Constants.EXEC_INTERRUPTS or 5000000
	local every = Constants.EXEC_CLOCK_EVERY or 1000
	local settings = Fiu.luau_newsettings()
	settings.vectorCtor = deps.vectorCtor
	settings.vectorSize = 3
	settings.useNativeNamecall = false -- Roblox values have __index: NAMECALL looks the method up like a field
	settings.callHooks.interruptHook = function()
		interrupts += 1
		if stop == nil then
			if interrupts > budget then
				stop = "budget"
			elseif interrupts % every == 0 and deps.clock() > deadline then
				stop = "timeout"
			end
		end
		if stop ~= nil then
			if close then
				close()
			end
			error(if stop == "budget" then "interrupt budget exhausted" else "timeout", 0)
		end
	end

	local loadOk, fn, closer = pcall(Fiu.luau_load, bytecode, env, settings)
	if not loadOk then
		result.error = `bad bytecode: {safeText(string.sub(tostring(fn), 1, 300))}`
		return result, run.notes, truncated
	end
	close = closer

	local done = false
	local packed = nil
	deps.spawn(function()
		packed = table.pack(pcall(fn))
		done = true
	end)
	while not done and deps.clock() < deadline do
		deps.wait(0.05)
	end
	if not done then
		-- The snippet yielded past the deadline (it stops at its next instruction when resumed).
		stop = stop or "timeout"
	end
	-- v2: ALWAYS close the VM, before the returns are read: a connection, a spawned thread or a metamethod the snippet
	-- left behind never runs VM code again (a closed VM's functions return nothing).
	close()
	finished = true
	result.ms = math.floor((deps.clock() - started) * 1000 + 0.5)
	result.interrupts = interrupts

	if stop == "budget" then
		result.error = `interrupt budget exhausted ({budget} interrupts: a loop that never ends?)`
	elseif stop == "timeout" then
		result.error = `timeout: the snippet ran past its {timeout} s deadline`
	elseif packed and packed[1] == true then
		result.ok = true
		local returns = {}
		local size = 0
		local cap = Constants.EXEC_RETURNS_BYTES or 98304
		for index = 2, packed.n do
			if size > cap then
				truncated = true
				break
			end
			local value, cut = RemoteExec.plain(packed[index])
			truncated = truncated or cut
			local encodeOk, encoded = pcall(deps.encode, { value })
			local bytes = if encodeOk and typeof(encoded) == "string" then #encoded else math.huge
			if size + bytes > cap then
				truncated = true
				local room = cap - size
				if typeof(value) == "string" and room > 64 then
					value = string.sub(value, 1, room - 32)
					while #value > 0 and utf8.len(value) == nil do
						value = string.sub(value, 1, -2)
					end
					returns[index - 1] = value
				else
					returns[index - 1] = "<truncated>"
				end
				size = cap + 1
			else
				returns[index - 1] = value
				size += bytes
			end
		end
		result.returns = returns
	elseif packed then
		local message, traceback = RemoteExec.parseError(packed[2])
		result.error = safeText(string.sub(message, 1, 2000))
		result.traceback = if traceback then safeText(string.sub(traceback, 1, 4000)) else nil
	else
		result.error = "the snippet ended without a result"
	end
	return result, run.notes, truncated
end

-- The unsigned label, for the audit and the log line: no control characters at all (v2), valid UTF-8.
local function cleanLabel(label: any): string?
	if typeof(label) ~= "string" then
		return nil
	end
	-- Control characters out first (safeText would turn them into spaces), then valid UTF-8.
	local text = safeText((string.gsub(label, "%c", "")))
	return if text ~= "" then text else nil
end

-- The op `exec` (RemoteDebug.luau's kernel op): (args, caller) -> the result table; refusals are errors { code, signer? }.
function RemoteExec.execute(args: any, caller: any)
	local config = currentConfig()
	if not config.enabled then
		-- Until the key asset loads, the kernel reads backend.exec from no settings copy (only a main-key-verified one
		-- counts), so "off" may just mean "not known yet": say keys_pending then, so the caller knows to retry.
		local okLoaded, loaded = pcall(deps.keysLoaded)
		refuse(if okLoaded and loaded == true then "disabled" else "keys_pending", args)
	end
	local okRules, rules = pcall(deps.rules)
	local serverRules = if okRules and rules == "dev" then "dev" else "prod"
	if not table.find(config.rules, serverRules) then
		refuse("rules", args)
	end
	local fields, bytecode = shape(args)
	if not fields then
		refuse("bad_request", args)
	end
	if deps.jobId == "" or (args.j ~= nil and args.j ~= deps.jobId) then
		refuse("wrong_job", args)
	end
	-- v2: the signer names the tier it meant (signed); a prod request never runs on a dev server or the other way round.
	if fields.rules ~= serverRules then
		refuse("rules_mismatch", args)
	end
	local unix = deps.time()
	if unix > fields.exp + (Constants.EXEC_EXP_SKEW or 30) then
		refuse("expired", args)
	end
	if fields.exp > unix + (Constants.EXEC_EXP_AHEAD or 180) then
		refuse("too_far", args)
	end
	if state.seen[fields.id] then
		refuse("replay", args)
	end
	if deps.sha256(bytecode) ~= fields.h then
		refuse("hash", args)
	end
	-- v2: main keys only, from the LOADED key asset: no fallback key, so nothing runs before the asset loaded here.
	local okLoaded, loaded = pcall(deps.keysLoaded)
	if not (okLoaded and loaded == true) then
		refuse("keys_pending", args)
	end
	local verifyOk, verified, _, signer = pcall(deps.verifyExec, fields, args.sig)
	verified = verifyOk and verified == true
	if not verified then
		-- The keys may have just rotated: one key asset re-read (rate-limited by Signing), then once more.
		local refreshOk, _, changed = pcall(deps.refreshKeys, "failure")
		if refreshOk and changed then
			verifyOk, verified, _, signer = pcall(deps.verifyExec, fields, args.sig)
			verified = verifyOk and verified == true
		end
	end
	if not verified then
		refuse("signature", args)
	end
	signer = if typeof(signer) == "string" and string.match(signer, "^[0-9a-f]+$") then signer else "?"
	remember(fields.id)
	if state.busy then
		refuse("busy", args, signer)
	end
	if not takeRate() then
		refuse("rate_limited", args, signer)
	end
	state.busy = true
	local id8 = string.sub(fields.id, 1, 8)
	local okRun, result, notes, truncated = pcall(runSnippet, bytecode, fields.timeout, id8, caller)
	state.busy = false
	if not okRun then
		result, notes, truncated = { ok = false, error = `internal error: {safeText(string.sub(tostring(result), 1, 300))}`, returns = {}, output = {}, engine = "vm", interrupts = 0 }, {}, false
	end
	if #notes > 0 then
		result.notes = notes
	end
	result.signer = signer
	result.rules = serverRules
	-- The whole answer fits EXEC_RESULT_MAX (with room for the scrub): the newest output goes first, then the returns.
	local limit = (Constants.EXEC_RESULT_MAX or 262144) - 8192
	local encodeOk, encoded = pcall(deps.encode, result)
	while (not encodeOk or #encoded > limit) and #result.output > 0 do
		truncated = true
		local keep = math.floor(#result.output / 2)
		for index = #result.output, keep + 1, -1 do
			result.output[index] = nil
		end
		encodeOk, encoded = pcall(deps.encode, result)
	end
	if not encodeOk or #encoded > limit then
		truncated = true
		result.returns = { "<truncated>" }
	end
	result.truncated = if truncated then true else nil
	result.ms = result.ms or 0
	stats.runs += 1
	stats.last = { id8 = id8, ok = result.ok == true, ms = result.ms, at = unix, signer = signer, rules = serverRules }
	local who = if typeof(caller) == "table" and caller.kind == "roblox" then `owner {caller.userId}` else "the admin token"
	local labelText = cleanLabel(args.label)
	local label = ""
	if labelText then
		local okScrub, scrubber = pcall(deps.scrubber)
		local okText, scrubbed = false, nil
		if okScrub and typeof(scrubber) == "function" then
			okText, scrubbed = pcall(scrubber, labelText)
		end
		label = ` ({if okText and typeof(scrubbed) == "string" then scrubbed else "label not logged"})`
	end
	deps.print(`[TypeTorch] exec {id8}{label} by {who}, signed by {signer} ({serverRules} rules): {if result.ok then "ok" else "error"} in {result.ms} ms, {result.interrupts or 0} interrupts`)
	return result
end

-- For status().remoteDebug.exec.
function RemoteExec.info()
	local config = currentConfig()
	return {
		enabled = config.enabled,
		rules = config.rules,
		engines = { "vm" },
		runs = stats.runs,
		running = state.busy,
		keysPending = (function()
			local ok, loaded = pcall(deps.keysLoaded)
			return if ok and loaded == true then nil else true
		end)(),
		refused = table.clone(stats.refused),
		last = if stats.last then table.clone(stats.last) else nil,
	}
end

-- 0.6.0 v2: the heartbeat's fields: `xr` = snippets run on this server (omitted while 0; a server with xr > 0 is
-- "exec'd": the explorer badges it, treat it as untrusted until it closes). `x` stays the A/B experiment flag.
function RemoteExec.heartbeat()
	return if stats.runs > 0 then { xr = stats.runs } else nil
end

-- Tests only: start over. Refused once the kernel locked the module (a payload can't wipe the replay ids or counts).
function RemoteExec._reset()
	if locked then
		error("RemoteExec._reset is for tests only (the module is locked)", 2)
	end
	state.busy = false
	table.clear(state.seen)
	table.clear(state.seenOrder)
	table.clear(state.starts)
	stats.runs = 0
	table.clear(stats.refused)
	stats.last = nil
end

return RemoteExec
