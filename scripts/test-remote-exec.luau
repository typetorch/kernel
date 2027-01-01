--!nonstrict
-- RemoteExec.luau under Lune (`lune run scripts/test-remote-exec.luau` from kernel/), 0.6.0 (plans/37 "Contract v1").
-- Requests are built like the CLI builds them: Lune's luau.compile(src, { optimizationLevel = 1, debugLevel = 1 }),
-- SHA-256 of the bytecode, the signed text "tt1exec\n<id>\n<j>\n<h>\n<exp>\n<engine>\n<timeout>" signed with node:crypto
-- (Ed25519, the throwaway test keys of scripts/test-signing.luau; needs `node` on PATH). Every exec goes through
-- RemoteDebug.run (op `exec`), so the answer is the real one: owners only, scrubbed, size-capped.
-- Checks: every refusal code in the contract's order (disabled, rules, bad_request, wrong_job, expired, too_far, replay,
-- hash, signature, busy, rate_limited), the key-asset re-read retry, a signed run (prints, returns, nil returns, notes),
-- the interrupt budget stopping `while true do end`, the wall-clock check inside a tight loop, the deadline with a
-- yielding snippet, output and returns caps (truncated), Instance / cycle / function / datatype serialization, errors
-- with a traceback, the framework env (TypeTorch / modules through op "exec.env"), players, inspect, the scrub of a
-- secret the snippet prints, the log lines, status info and runAll waiting for an exec past RD_OP_TIMEOUT.
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local serde = require("@lune/serde")
local task = require("@lune/task")

local passed, failed = 0, 0
local function check(name: string, ok: boolean, detail: any?)
	if ok then
		passed += 1
	else
		failed += 1
		print(`FAIL  {name}{if detail ~= nil then `  ({tostring(detail)})` else ""}`)
	end
end

-- Test keys (public seeds: never use them for real). MAIN is the key asset's key; FALLBACK the baked one.
local MAIN_SEED = "+YR5DRjMHSBmbLgmt3LewYocFNfHgl5nKv+CepjNM8Y="
local MAIN = "ErlwbCHDCN4WvDHY6l3plaeihIONuatx2jjqoqXZiq4="
local FALLBACK = "mb6ZhKXQSzn2N+Xzle+xv1IuOLNWfQrtvifYYBknu0E="
local ROTATED = "3Kvcf4gIFRT+mcefCGeN+CNctoEb/DJK+YO9EfF4TEI="
local SECRET = "backend-key-0123456789abcdef0123456789abcdef"

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function base64(text: string): string
	local out = {}
	for index = 1, #text, 3 do
		local a, b, c = string.byte(text, index, index + 2)
		local n = a * 65536 + (b or 0) * 256 + (c or 0)
		local chars = {}
		for shift = 3, 0, -1 do
			local v = bit32.band(bit32.rshift(n, shift * 6), 63)
			table.insert(chars, string.sub(B64, v + 1, v + 1))
		end
		if not b then
			chars[3], chars[4] = "=", "="
		elseif not c then
			chars[4] = "="
		end
		table.insert(out, table.concat(chars))
	end
	return table.concat(out)
end

-- Ed25519 signature (base64) of `message` with the 32-byte seed `seedB64`, by node:crypto.
local SIGN_JS = [[
const crypto = require("crypto");
const [seed, message] = process.argv.slice(1);
const der = Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), Buffer.from(seed, "base64")]);
const key = crypto.createPrivateKey({ key: der, format: "der", type: "pkcs8" });
process.stdout.write(crypto.sign(null, Buffer.from(message, "base64"), key).toString("base64"));
]]
local function sign(seedB64: string, message: string): string
	local result = process.exec("node", { "-e", SIGN_JS, seedB64, base64(message) })
	assert(result.ok, `node signing failed: {result.stderr}`)
	return result.stdout
end

-- The kernel modules, loaded like test-remote-debug.luau does (a stub `game` for Constants).
local Constants = luau.load(fs.readFile("src/shared/Constants.luau"), { debugName = "Constants.luau" })()
Constants.RD_COMMANDS_BURST = 1000 -- RemoteDebug's own rate limit has its own test
Constants.EXEC_INTERRUPTS = 300000 -- about 0.3 s of a tight loop (the real budget is 5,000,000)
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
local function fakeTypeof(value)
	if type(value) == "table" and rawget(value, "__instance") then
		return "Instance"
	end
	if type(value) == "table" and rawget(value, "__datatype") then
		return rawget(value, "__datatype")
	end
	return typeof(value)
end
local env = setmetatable({
	game = game,
	require = function(target)
		if target == "Constants" then
			return Constants
		end
		error(`unexpected require {tostring(target)}`)
	end,
	typeof = fakeTypeof,
	task = task,
}, { __index = getfenv(0) })
local RemoteDebug = luau.load(fs.readFile("src/server/RemoteDebug.luau"), { debugName = "RemoteDebug.luau", environment = env })()
local RemoteExec = luau.load(fs.readFile("src/server/RemoteExec.luau"), { debugName = "RemoteExec.luau", environment = env })()
local Signing = require("../src/server/Signing")
local SHA256 = require("../src/server/vendor/ed25519/SHA256")
local Fiu = require("../src/server/vendor/fiu/Fiu")

-- Clocks: `offset` jumps the monotonic clock (rate limits), UNIX is the server's unix time.
local offset = 0
local function clock()
	return os.clock() + offset
end
local UNIX = 1800000000
local signingClock = 10000

-- Trust roots: the key asset (99) lists `assetKeys`; FALLBACK is baked in.
local assetKeys = MAIN
local keyReads = 0
Signing.configure({
	now = function()
		return signingClock
	end,
	unixNow = function()
		return UNIX
	end,
	warn = function() end,
	print = function() end,
	loadKeys = function()
		keyReads += 1
		return { publicKeys = assetKeys, revokedKeys = "", version = keyReads }
	end,
})
local folderAttributes = { KeyAssetId = 99, FallbackPublicKey = FALLBACK }
Signing.init({
	GetAttribute = function(_, name)
		return folderAttributes[name]
	end,
})
Signing.refresh("boot")
check("setup: the key asset loaded with MAIN", Signing.loaded() and Signing.keys().trusted == 1)

-- A fake Instance tree for serialization.
local function instance(name, class, parent)
	local self = { __instance = true, Name = name, ClassName = class, Parent = parent }
	function self.GetFullName(this)
		local parts = {}
		local node = this
		while node do
			table.insert(parts, 1, node.Name)
			node = node.Parent
		end
		return table.concat(parts, ".")
	end
	return self
end
local workspaceInstance = instance("Workspace", "Workspace")
local part = instance("Baseplate", "Part", workspaceInstance)
local playerA = instance("Rider", "Player")
playerA.UserId = 77
local playerB = instance("Other", "Player")
playerB.UserId = 88

local JOB = "job-0123456789abcdef"
local execConfig: any = { enabled = true, rules = { "dev" } }
local serverRules = "dev"
local frameworkEnv: any = nil
local frameworkCalls = {}
local lines = {}
local function capture(text)
	table.insert(lines, tostring(text))
end
local function encode(value)
	return serde.encode("json", value)
end

RemoteExec.configure({
	signing = Signing,
	sha256 = SHA256,
	fiu = function()
		return Fiu
	end,
	jobId = JOB,
	config = function()
		return execConfig
	end,
	rules = function()
		return serverRules
	end,
	spawn = function(fn, ...)
		task.spawn(fn, ...)
	end,
	framework = function()
		if frameworkEnv == nil then
			return nil
		end
		return function(op, args, caller)
			table.insert(frameworkCalls, { op = op, args = args, caller = caller })
			if frameworkEnv == "error" then
				error("framework broke")
			end
			if op == "exec.env" then
				return frameworkEnv
			end
			return nil
		end
	end,
	globals = function()
		return { game = game, workspace = workspaceInstance, Vector3 = { new = function(x, y, z)
			return setmetatable({ __datatype = "Vector3", X = x, Y = y, Z = z }, { __tostring = function(v)
				return `{v.X}, {v.Y}, {v.Z}`
			end })
		end } }
	end,
	players = function()
		return { playerA, playerB }
	end,
	encode = encode,
	clock = clock,
	time = function()
		return UNIX
	end,
	wait = function(seconds)
		return task.wait(seconds)
	end,
	print = capture,
	warn = capture,
})
RemoteDebug.configure({
	jobId = JOB,
	active = true,
	encode = encode,
	decode = function(text)
		return serde.decode("json", text)
	end,
	secrets = function()
		local list = {}
		RemoteDebug.collectSecrets({ backend = { key = SECRET } }, list)
		return list
	end,
	ops = { exec = RemoteExec.execute },
	execInfo = RemoteExec.info,
	isOwner = function(userId)
		return userId == 1001
	end,
	spawn = function(fn, ...)
		task.spawn(fn, ...)
	end,
	clock = clock,
	time = function()
		return UNIX
	end,
	wait = function(seconds)
		return task.wait(seconds)
	end,
	print = capture,
	warn = capture,
})

-- Builds a signed request (args of the `exec` command); `opts` overrides fields after signing (tampering) or before.
local function hex32(): string
	local parts = {}
	for _ = 1, 32 do
		table.insert(parts, string.format("%x", math.random(0, 15)))
	end
	return table.concat(parts)
end
local function request(source: string, opts: any?)
	opts = opts or {}
	local bytecode = opts.bytecode or luau.compile(source, { optimizationLevel = 1, debugLevel = 1 })
	local h = (SHA256(buffer.fromstring(bytecode)))
	local fields = {
		id = opts.id or hex32(),
		j = opts.signJob or JOB,
		h = opts.signHash or h,
		exp = opts.exp or (UNIX + 120),
		engine = "vm",
		timeout = opts.timeout or 10,
	}
	local canonical = `tt1exec\n{fields.id}\n{fields.j}\n{fields.h}\n{fields.exp}\n{fields.engine}\n{fields.timeout}`
	local args = {
		v = 1,
		id = fields.id,
		h = fields.h,
		exp = fields.exp,
		engine = "vm",
		timeout = fields.timeout,
		bytecode = base64(bytecode),
		sig = sign(opts.seed or MAIN_SEED, canonical),
		label = opts.label,
		j = opts.j,
	}
	for key, value in opts.set or {} do
		args[key] = value
	end
	return args, canonical, fields
end
-- Only the args (request() also returns the signed text and fields).
local function req(source: string, opts: any?)
	return (request(source, opts))
end

local nextCommand = 0
local function exec(args, by: any?)
	nextCommand += 1
	return RemoteDebug.run({ id = `c{nextCommand}`, op = "exec", args = args, by = by or { kind = "token" } })
end
local function decoded(answer)
	return if answer and answer.ok and answer.json then serde.decode("json", answer.json) else nil
end

-- 1. The signed text --------------------------------------------------------------------------------------------------
do
	local _, canonical, fields = request("return 1")
	check("execCanonical = the CLI's text", Signing.execCanonical(fields) == canonical, Signing.execCanonical(fields))
	check("execCanonical: timeout 31 is bad", Signing.execCanonical({ id = fields.id, j = JOB, h = fields.h, exp = fields.exp, engine = "vm", timeout = 31 }) == nil)
	check("execCanonical: engine loadstring is bad", Signing.execCanonical({ id = fields.id, j = JOB, h = fields.h, exp = fields.exp, engine = "loadstring", timeout = 10 }) == nil)
	check("execCanonical: uppercase hex id is bad", Signing.execCanonical({ id = string.upper(fields.id), j = JOB, h = fields.h, exp = fields.exp, engine = "vm", timeout = 10 }) == nil)
	check("execCanonical: a JobId with a newline is bad", Signing.execCanonical({ id = fields.id, j = "a\nb", h = fields.h, exp = fields.exp, engine = "vm", timeout = 10 }) == nil)
	-- A fixed vector (plans/37 "Deviations (runtime)"; node:crypto, the MAIN test seed): the CLI can assert the same bytes.
	local vector = { id = "0123456789abcdef0123456789abcdef", j = "job-0123456789abcdef", h = "486d9affb60dbb0063b03d8e23a6ccf6364ce203dc3a9f56f20e750eb41ecade", exp = 1800000120, engine = "vm", timeout = 10 }
	local vectorText = "tt1exec\n0123456789abcdef0123456789abcdef\njob-0123456789abcdef\n486d9affb60dbb0063b03d8e23a6ccf6364ce203dc3a9f56f20e750eb41ecade\n1800000120\nvm\n10"
	local vectorSig = "64rOX8G/g0yVAOR+Btlv4OKqwnrceCO4ZkddevO0GXK9WVvnKhkqIAs7ZbtG/tG6KLD1ptMqvrKBEXHDtnMnAQ=="
	check("fixed vector: h = sha256(\"return 1\")", SHA256(buffer.fromstring("return 1")) == vector.h)
	check("fixed vector: the signed text", Signing.execCanonical(vector) == vectorText)
	check("fixed vector: the MAIN signature verifies", (Signing.verifyExec(vector, vectorSig, nil)))
	vector.timeout = 11
	check("fixed vector: another timeout fails", not (Signing.verifyExec(vector, vectorSig, nil)))
	local args = request("return 1")
	check("verifyExec: a MAIN signature verifies", (Signing.verifyExec({ id = args.id, j = JOB, h = args.h, exp = args.exp, engine = "vm", timeout = 10 }, args.sig, nil)))
end

-- 2. Refusals, in the contract's order ------------------------------------------------------------------------------
local function refusedWith(answer, code)
	return answer ~= nil and answer.ok == false and answer.error == code
end
do
	local good = request("return 1")
	execConfig = nil
	local answer = exec(good)
	check("disabled: no backend.exec", refusedWith(answer, "disabled"), answer and answer.error)
	execConfig = { enabled = false, rules = { "dev", "prod" } }
	check("disabled: enabled = false", refusedWith(exec(good), "disabled"))
	execConfig = { enabled = "yes" }
	check("disabled: enabled must be true itself", refusedWith(exec(good), "disabled"))

	execConfig = { enabled = true }
	serverRules = "prod"
	check("rules: default rules are dev only (a prod server is refused)", refusedWith(exec(good), "rules"))
	execConfig = { enabled = true, rules = { "dev" } }
	check("rules: prod not listed", refusedWith(exec(good), "rules"))
	serverRules = nil
	check("rules: unknown rules count as prod", refusedWith(exec(good), "rules"))
	execConfig = { enabled = true, rules = {} }
	serverRules = "dev"
	check("rules: an empty list allows nothing", refusedWith(exec(good), "rules"))
	execConfig = { enabled = true, rules = { "dev", "prod" } }
	serverRules = "prod"
	-- (a good request on a prod server with prod allowed runs: below)
	serverRules = "dev"
	execConfig = { enabled = true, rules = { "dev" } }

	local function bad(name, set)
		local args = request("return 1")
		for key, value in set do
			args[key] = if value == "<nil>" then nil else value
		end
		local result = exec(args)
		check(`bad_request: {name}`, refusedWith(result, "bad_request"), result and result.error)
	end
	bad("no v", { v = "<nil>" })
	bad("v = 2", { v = 2 })
	bad("short id", { id = "abc" })
	bad("uppercase id", { id = string.upper(hex32()) .. "" })
	bad("bad h", { h = "zz" })
	bad("engine loadstring", { engine = "loadstring" })
	bad("timeout 0", { timeout = 0 })
	bad("timeout 31", { timeout = 31 })
	bad("timeout 1.5", { timeout = 1.5 })
	bad("exp not a number", { exp = "soon" })
	bad("no signatures", { sig = "<nil>" })
	bad("sig not a string", { sig = 5 })
	bad("bytecode not base64", { bytecode = "%%%%" })
	bad("bytecode missing", { bytecode = "<nil>" })
	bad("label over 80 characters", { label = string.rep("x", 81) })
	bad("j not a string", { j = 5 })
	bad("a compile error, not bytecode (version 0)", { bytecode = base64("\0syntax error") })
	bad("bytecode over 64 KB", { bytecode = base64(string.char(6) .. string.rep("x", 65536)) })

	local result = exec(req("return 1", { j = "another-job" }))
	check("wrong_job: args.j names another server", refusedWith(result, "wrong_job"), result and result.error)

	result = exec(req("return 1", { exp = UNIX - 31 }))
	check("expired: exp more than 30 s ago", refusedWith(result, "expired"), result and result.error)
	result = exec(req("return 1", { exp = UNIX - 29, id = nil }))
	check("expired: 29 s late is still fine (clock skew)", result ~= nil and result.ok == true, result and result.error)
	result = exec(req("return 1", { exp = UNIX + 601 }))
	check("too_far: exp over 600 s ahead", refusedWith(result, "too_far"), result and result.error)

	local once = request("return 1")
	local first = exec(once)
	check("replay: the first run is fine", first ~= nil and first.ok == true, first and first.error)
	check("replay: the same id again is refused", refusedWith(exec(once), "replay"))

	local other = request("return 2")
	local swapped = request("return 1")
	swapped.bytecode = other.bytecode -- signed h is for "return 1"
	check("hash: bytecode that doesn't match h", refusedWith(exec(swapped), "hash"))

	result = exec(req("return 1", { signJob = "another-job" }))
	check("signature: signed for another JobId", refusedWith(result, "signature"), result and result.error)
	local tampered = request("return 1")
	tampered.timeout = 30 -- signed with 10
	check("signature: a field changed after signing", refusedWith(exec(tampered), "signature"))
	local fallbackSeedHex = SHA256(buffer.fromstring("TypeTorch test vector: fallback key (public, never use)"))
	local fallbackSeed = base64((string.gsub(fallbackSeedHex, "%x%x", function(pair)
		return string.char(tonumber(pair, 16))
	end)))
	local onlyF = request("return 1", { seed = fallbackSeed })
	onlyF.sigF, onlyF.sig = onlyF.sig, nil
	check("signature: sigF alone once the key asset loaded (strict rule)", refusedWith(exec(onlyF), "signature"))
	local wrongKey = request("return 1", { seed = base64(string.rep("k", 32)) })
	check("signature: an untrusted key", refusedWith(exec(wrongKey), "signature"))
	local garbage = request("return 1")
	garbage.sig = "not a signature"
	check("signature: a malformed sig", refusedWith(exec(garbage), "signature"))
	check("signature: refused ids are not remembered (no replay poisoning)", (function()
		local args = request("return 1")
		local realSig = args.sig
		args.sig = garbage.sig
		exec(args)
		args.sig = realSig
		local again = exec(args)
		return again ~= nil and again.ok == true
	end)())

	-- The key asset re-read: a request signed with a key the asset lists only after a rotation.
	assetKeys = ROTATED
	signingClock += 1000
	Signing.refresh("periodic")
	check("rotation setup: MAIN no longer trusted", refusedWith(exec(req("return 1")), "signature"))
	assetKeys = MAIN
	signingClock += 1000
	local readsBefore = keyReads
	result = exec(req("return 1"))
	check("signature: one key asset re-read after a failure, then accepted", result ~= nil and result.ok == true and keyReads == readsBefore + 1, result and result.error)

	-- busy: one exec at a time.
	local slowArgs = request("task.wait(0.4) return 'slow'")
	local slowAnswer = nil
	task.spawn(function()
		slowAnswer = exec(slowArgs)
	end)
	task.wait(0.05)
	check("busy: a second exec while one runs", refusedWith(exec(req("return 1")), "busy"))
	check("status: running while an exec runs", RemoteExec.info().running == true)
	task.wait(0.6)
	local slow = decoded(slowAnswer)
	check("busy: the first one finished fine", slow ~= nil and slow.ok == true and slow.returns[1] == "slow", slowAnswer and (slowAnswer.error or slowAnswer.json))

	-- rate_limited: 6 a minute.
	offset += 120
	local okCount = 0
	for _ = 1, 6 do
		local answer = exec(req("return 1"))
		if answer and answer.ok then
			okCount += 1
		end
	end
	check("rate: 6 runs a minute pass", okCount == 6, okCount)
	check("rate_limited: the 7th in the same minute", refusedWith(exec(req("return 1")), "rate_limited"))
	offset += 61
	check("rate: a minute later it runs again", (exec(req("return 1")) or {}).ok == true)

	-- Owners only (RemoteDebug's check, before any exec check).
	result = exec(req("return 1"), { kind = "roblox", userId = 2002 })
	check("owners_only: a Roblox non-owner", refusedWith(result, "owners_only"), result and result.error)

	local info = RemoteExec.info()
	check("status: refusals counted by code", info.refused.disabled == 3 and info.refused.rules == 4 and info.refused.bad_request == 18 and info.refused.wrong_job == 1 and info.refused.expired == 1 and info.refused.too_far == 1 and info.refused.replay == 1 and info.refused.hash == 1 and info.refused.busy == 1 and info.refused.rate_limited == 1, serde.encode("json", info.refused))
	check("status: signature refusals counted", info.refused.signature == 7, info.refused.signature)
	local refusedLine = false
	for _, line in lines do
		if string.find(line, "exec ", 1, true) and string.find(line, "refused (replay)", 1, true) then
			refusedLine = true
		end
	end
	check("log: a refusal writes one line with its code", refusedLine)
	offset += 61
end

-- FindFirstChild on the fake workspace (namecall through __index).
workspaceInstance.FindFirstChild = function(_, name)
	return if name == "Baseplate" then part else nil
end

-- 3. Runs -------------------------------------------------------------------------------------------------------------
local function run(source: string, opts: any?)
	offset += 11 -- keep clear of the rate limit (6 a minute)
	local answer = exec(req(source, opts))
	local result = decoded(answer)
	if result == nil then
		print(`      (no result: {answer and answer.error})`)
	end
	return result, answer
end

do
	table.clear(lines)
	local result = run([[
		print("hello", 1, nil, true)
		warn("careful")
		local t = {}
		for i = 1, 10 do t[i] = i * i end
		return #t, t, nil, "x"
	]], { label = "probe.luau" })
	check("run: ok", result ~= nil and result.ok == true)
	check("run: output in order with kinds", result and #result.output == 2 and result.output[1].text == "hello 1 nil true" and result.output[1].kind == "output" and result.output[2].kind == "warning" and result.output[2].text == "careful" and result.output[1].t == UNIX, result and serde.encode("json", result.output))
	check("run: returns (a nil return is \"<nil>\")", result and result.returns[1] == 10 and result.returns[2][10] == 100 and result.returns[3] == "<nil>" and result.returns[4] == "x" and #result.returns == 4, result and serde.encode("json", result.returns))
	check("run: engine, ms, interrupts", result and result.engine == "vm" and typeof(result.ms) == "number" and result.interrupts > 0 and result.truncated == nil)
	check("run: no framework hook -> a note", result and result.notes and string.find(result.notes[1], "no running generation", 1, true) ~= nil)
	local logged, summary = 0, nil
	for _, line in lines do
		if string.sub(line, 1, 6) == "[exec " then
			logged += 1
		end
		if string.find(line, "[TypeTorch] exec ", 1, true) then
			summary = line
		end
	end
	check("log: print / warn go to the server log as [exec <id8>]", logged == 2)
	check("log: one summary line per exec, with the label", summary ~= nil and string.find(summary, "(probe.luau) by the admin token: ok in", 1, true) ~= nil, summary)
	local rdLine = false
	for _, line in lines do
		if string.find(line, "remote debug: exec", 1, true) then
			rdLine = true
		end
	end
	check("log: no second generic remote-debug line for exec", not rdLine)

	result = run("return 1 + 1", { timeout = 3 })
	check("run: a prod-rules server runs when prod is listed", (function()
		execConfig = { enabled = true, rules = { "dev", "prod" } }
		serverRules = "prod"
		local r = run("return 'prod ok'")
		serverRules = "dev"
		execConfig = { enabled = true, rules = { "dev" } }
		return r ~= nil and r.returns[1] == "prod ok"
	end)())

	-- Errors and tracebacks.
	result = run([[
		local function inner(x)
			error("boom " .. x)
		end
		local function outer()
			inner(7)
		end
		outer()
	]])
	check("error: ok = false with the message", result and result.ok == false and result.error == "boom 7", result and result.error)
	check("error: traceback innermost first with lines", result and result.traceback ~= nil and string.find(result.traceback, "^inner:2\nouter:5\n%(main%):7") ~= nil, result and result.traceback)
	result = run("local t = nil; return t.x")
	check("error: a VM error without the VM's file name", result and result.ok == false and result.error == "attempt to index nil with 'x'", result and result.error)
	result = run("local ok, e = pcall(error, 'caught') return ok, e")
	check("pcall inside the snippet", result and result.ok and result.returns[1] == false and result.returns[2] == "caught", result and serde.encode("json", result))

	-- Budget and deadline.
	local started = os.clock()
	result = run("while true do end")
	check("budget: while true do end stops", result and result.ok == false and string.find(result.error, "interrupt budget exhausted", 1, true) ~= nil and result.interrupts > Constants.EXEC_INTERRUPTS, result and result.error)
	check("budget: well before the deadline", os.clock() - started < 5, os.clock() - started)
	result = run("local n = 0 while true do pcall(function() while true do n += 1 end end) end")
	check("budget: a pcall inside the loop can't swallow it", result and result.ok == false and string.find(result.error, "interrupt budget", 1, true) ~= nil, result and result.error)
	Constants.EXEC_INTERRUPTS = 1e12
	started = os.clock()
	result = run("while true do end", { timeout = 1 })
	check("deadline: the wall clock stops a tight loop", result and result.ok == false and string.find(result.error, "timeout", 1, true) ~= nil and os.clock() - started < 2.5, result and result.error)
	Constants.EXEC_INTERRUPTS = 300000
	started = os.clock()
	result = run("print('before') task.wait(5) print('after') return 1", { timeout = 1 })
	local elapsed = os.clock() - started
	check("deadline: a yielding snippet ends at its timeout", result and result.ok == false and string.find(result.error, "timeout", 1, true) ~= nil and elapsed >= 0.9 and elapsed < 2, `{result and result.error} {elapsed}`)
	check("deadline: output before the deadline is kept", result and #result.output == 1 and result.output[1].text == "before")
	check("deadline: ms ~ timeout", result and result.ms >= 900 and result.ms < 2000, result and result.ms)
	result = run("task.wait(0.2) return 'yielded'")
	check("yield: task.wait inside the snippet is fine", result and result.ok and result.returns[1] == "yielded")
	result = run("local co = coroutine.wrap(function(a) local b = coroutine.yield(a + 1) return b * 2 end) local x = co(1) return x, co(21)")
	check("coroutines inside the snippet", result and result.ok and result.returns[1] == 2 and result.returns[2] == 42, result and serde.encode("json", result))

	-- Caps.
	result = run("for i = 1, 2100 do print('line', i) end return 'done'")
	check("output: at most 2,000 lines, truncated", result and result.ok and #result.output == 2000 and result.truncated == true and result.returns[1] == "done", result and #result.output)
	result = run("for i = 1, 3 do print(string.rep('y', 60000)) end")
	local bytes = 0
	for _, entry in (result and result.output) or {} do
		bytes += #entry.text
	end
	check("output: at most 128 KB, the last line cut", result and result.truncated == true and bytes <= 131072 and bytes > 120000, bytes)
	result = run("return string.rep('z', 200000), 5")
	check("returns: at most 96 KB, truncated", result and result.truncated == true and #result.returns[1] < 98304 and result.returns[2] == nil, result and #tostring(result.returns[1]))
	result = run("local t = {} for i = 1, 2500 do t[i] = i end return t")
	check("returns: 2,000 keys a table", result and #result.returns[1] == 2000 and result.truncated == true)
	result = run("return {a = {b = {c = {d = {e = {f = {g = 1}}}}}}}")
	check("returns: depth 6 (the returned table and 5 below it)", result and result.returns[1].a.b.c.d.e.f == "<table>" and result.truncated == true, result and serde.encode("json", result.returns))

	-- Serialization.
	result = run([[
		local t = { name = "loop" }
		t.self = t
		return workspace, workspace:FindFirstChild("x") == nil, t, print, coroutine.create(print), 0/0, math.huge, Vector3.new(1, 2, 3), { [workspace] = 1, [true] = "b", [2.5] = "c" }
	]])
	check("serialize: an Instance as { instance, class }", result and result.returns[1].instance == "Workspace" and result.returns[1].class == "Workspace", result and serde.encode("json", result.returns))
	check("serialize: a cycle as <cycle>", result and result.returns[3].self == "<cycle>" and result.returns[3].name == "loop")
	check("serialize: functions and threads as labels", result and result.returns[4] == "<function>" and result.returns[5] == "<thread>")
	check("serialize: NaN and infinity as text", result and (result.returns[6] == "nan" or result.returns[6] == "-nan") and result.returns[7] == "inf", result and tostring(result.returns[6]))
	check("serialize: a datatype as Kind(text)", result and result.returns[8] == "Vector3(1, 2, 3)", result and result.returns[8])
	check("serialize: odd keys as text", result and result.returns[9].Workspace == 1 and result.returns[9]["true"] == "b" and result.returns[9]["2.5"] == "c", result and serde.encode("json", result.returns[9]))
end

do
	local result = run("return workspace:FindFirstChild('Baseplate')")
	check("namecall on an Instance", result and result.ok and result.returns[1].instance == "Workspace.Baseplate" and result.returns[1].class == "Part", result and (result.error or serde.encode("json", result.returns)))

	-- The environment: players, inspect, no loadstring / getfenv, script = nil, a fresh env per run.
	result = run("return players.Rider.UserId, players.Other.UserId, script, loadstring, getfenv, inspect({ b = 2, a = { 1, 'x' } })")
	check("env: players by name", result and result.returns[1] == 77 and result.returns[2] == 88)
	check("env: no script, loadstring or getfenv", result and result.returns[3] == "<nil>" and result.returns[4] == "<nil>" and result.returns[5] == "<nil>")
	check("env: inspect renders sorted keys", result and result.returns[6] == '{\n  a = {\n    [1] = 1,\n    [2] = "x"\n  },\n  b = 2\n}', result and result.returns[6])
	run("leaked = 42")
	result = run("return leaked, math.max(1, 3), string.upper('a'), table.concat({1, 2}, ','), bit32.band(6, 3), utf8.char(72), type(os.time())")
	check("env: a fresh environment per run (no leaked globals)", result and result.returns[1] == "<nil>")
	check("env: the standard libraries", result and result.returns[2] == 3 and result.returns[3] == "A" and result.returns[4] == "1,2" and result.returns[5] == 2 and result.returns[6] == "H" and result.returns[7] == "number", result and serde.encode("json", result.returns))

	-- The framework env (api:onRemoteDebug, op exec.env).
	frameworkEnv = { TypeTorch = { branch = "main" }, modules = { RoundService = { state = "lobby" } } }
	table.clear(frameworkCalls)
	result = run("return modules.RoundService.state, TypeTorch.branch")
	check("framework env: modules and TypeTorch", result and result.ok and result.returns[1] == "lobby" and result.returns[2] == "main" and result.notes == nil, result and serde.encode("json", result))
	check("framework env: asked with op exec.env and the caller", #frameworkCalls == 1 and frameworkCalls[1].op == "exec.env" and frameworkCalls[1].caller.owner == true)
	frameworkEnv = "error"
	result = run("return modules, TypeTorch")
	check("framework env: a failing hook -> nil + a note", result and result.ok and result.returns[1] == "<nil>" and result.notes and string.find(result.notes[1], "exec.env failed", 1, true) ~= nil, result and serde.encode("json", result))
	frameworkEnv = false
	result = run("return modules")
	check("framework env: an older framework (no answer) -> a note", result and result.notes and string.find(result.notes[1], "doesn't support exec.env", 1, true) ~= nil, result and serde.encode("json", result.notes))
	frameworkEnv = nil

	-- Secrets never leave: a snippet that prints or returns a secret.
	local _, answer = run(`print("the key is {SECRET}") return "{SECRET}", "{string.sub(SECRET, 1, 20)}"`)
	check("scrub: a printed / returned secret is redacted", answer and answer.ok and not string.find(answer.json, SECRET, 1, true) and not string.find(answer.json, string.sub(SECRET, 1, 14), 1, true) and string.find(answer.json, "<redacted>", 1, true) ~= nil and (answer.redacted or 0) >= 3, answer and answer.json)

	-- A bad-but-signed bytecode (valid version byte, garbage after): an answer, not a crash.
	offset += 61
	local bogus = string.char(6, 3) .. string.rep("\255", 40)
	local bogusAnswer = exec(req("", { bytecode = bogus }))
	local bogusResult = decoded(bogusAnswer)
	check("bad bytecode: ok = false with a reason", bogusResult and bogusResult.ok == false and string.find(bogusResult.error, "bad bytecode", 1, true) ~= nil, bogusAnswer and (bogusAnswer.error or bogusAnswer.json))
end

-- 4. runAll waits for an exec past RD_OP_TIMEOUT ------------------------------------------------------------------------
do
	offset += 61
	Constants.RD_OP_TIMEOUT = 1
	local args = request("task.wait(1.5) return 'late'", { timeout = 3 })
	local answers = RemoteDebug.runAll({ { id = "slowexec", op = "exec", args = args, by = { kind = "token" } } })
	local result = decoded(answers[1])
	check("runAll: an exec gets its own timeout (+5 s), not RD_OP_TIMEOUT", result and result.ok and result.returns[1] == "late", answers[1] and (answers[1].error or answers[1].json))
	Constants.RD_OP_TIMEOUT = 10
end

-- 5. Status -----------------------------------------------------------------------------------------------------------
do
	local info = RemoteDebug.info().exec
	check("status().remoteDebug.exec: enabled and rules", info and info.enabled == true and info.rules[1] == "dev" and #info.rules == 1)
	check("status().remoteDebug.exec: runs and last", info and info.runs > 30 and info.last and #info.last.id8 == 8 and info.last.ok == true and info.last.at == UNIX and typeof(info.last.ms) == "number")
	check("status().remoteDebug.exec: not running", info and info.running == false)
	check("parseConfig: rules default, junk dropped", RemoteExec.parseConfig({ enabled = true }).rules[1] == "dev" and #RemoteExec.parseConfig({ enabled = true, rules = { "prod", "nope", "prod" } }).rules == 1)
end

print(`{passed} passed, {failed} failed`)
process.exit(if failed == 0 then 0 else 1)
