--!nonstrict
-- Settings.luau under Lune (`lune run scripts/test-settings.luau` from kernel/), 0.5.10 (audit 2026-12-05, S1 and
-- S10): the boot read waits for the key asset (keysPending), a copy taken by the fallback key alone is re-checked when
-- the keys change and dropped when neither it nor the stored record verifies by the key asset's keys, a copy a main key
-- signed is kept (flagged unverified) until a re-signed record replaces it, and field() keeps readers waiting on an
-- unsigned record at boot. A fake DataStore and a fake Signing (the real one is tested in test-signing).
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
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

local Constants = luau.load(fs.readFile("src/shared/Constants.luau"), { debugName = "Constants.luau" })()

local stored = nil -- the DataStore's "settings" value
local reads = 0
local store = {
	GetAsync = function(_, key)
		assert(key == Constants.SETTINGS_KEY)
		reads += 1
		task.wait(0.01)
		return stored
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
		elseif name == "DataStoreService" then
			return { GetDataStore = function()
				return store
			end }
		elseif name == "HttpService" then
			return {
				JSONDecode = function(_, text)
					return require("@lune/serde").decode("json", text)
				end,
				JSONEncode = function(_, value)
					return require("@lune/serde").encode("json", value)
				end,
			}
		end
		error(`unexpected service {name}`)
	end,
}

-- The fake keys: before the key asset loads only sigF = "F" verifies; after, only sig in `mainKeys`.
local keys = { loaded = false, mainKeys = { M1 = true } }
local signing = {
	settingsCanonical = function(seq, at, body)
		return `tt1settings\n{seq}\n{at}\n{body}`
	end,
	verify = function(_canonical, sig, sigF)
		if keys.loaded then
			if sig ~= nil and keys.mainKeys[sig] then
				return true, nil, "sig"
			end
			return false, "sig matches no trusted key", nil
		end
		if sigF == "F" then
			return true, nil, "sigF"
		end
		return false, "sigF does not match the fallback key", nil
	end,
}

local output = {}
local function load()
	local env = setmetatable({
		game = game,
		task = task,
		DateTime = { fromIsoDate = function()
			return { UnixTimestamp = 0 }
		end },
		require = function(target)
			if target == "Constants" then
				return Constants
			end
			error(`unexpected require {tostring(target)}`)
		end,
	}, { __index = getfenv(0) })
	local Settings = luau.load(fs.readFile("src/server/Settings.luau"), { debugName = "Settings.luau", environment = env })()
	Settings.configure({
		signing = signing,
		warn = function(text)
			table.insert(output, text)
		end,
		print = function(text)
			table.insert(output, text)
		end,
	})
	return Settings
end
local function record(seq: number, body: string, sig: string?, sigF: string?)
	return { v = 1, seq = seq, at = "2026-12-05T00:00:00.000Z", body = body, sig = sig, sigF = sigF }
end
local function waitFor(fn: () -> boolean, seconds: number?): boolean
	local deadline = os.clock() + (seconds or 2)
	while os.clock() < deadline do
		if fn() then
			return true
		end
		task.wait(0.01)
	end
	return fn()
end

-- 1. Boot: the read waits for the key asset; a fallback-only record is refused once the keys are in -----------------
do
	local Settings = load()
	keys.loaded, keys.mainKeys = false, { M1 = true }
	stored = record(7, '{"defaultBranch":"evil"}', nil, "F") -- signed by the (revoked) fallback key only
	local pending = true
	Settings.configure({ keysPending = function()
		return pending
	end })
	Settings.start()
	task.wait(0.1)
	check("boot: the read waits while the key asset is pending (not settled)", not Settings.settled() and reads == 1)
	keys.loaded = true
	pending = false
	check("boot: judged with the loaded keys: the fallback-only record is refused", waitFor(function()
		return Settings.settled()
	end) and Settings.current() == nil and Settings.status().state == "invalid")
	local ok = Settings.field("defaultBranch")
	check("field: an invalid record on a server that never held a good copy keeps readers waiting (ok = false)", ok == false)
end

-- 2. Taken by the fallback key before the keys loaded, re-checked and dropped after ---------------------------------
do
	reads = 0
	local Settings = load()
	keys.loaded, keys.mainKeys = false, { M1 = true }
	stored = record(7, '{"defaultBranch":"evil"}', nil, "F")
	local heard = {}
	Settings.onChange(function(body, before)
		table.insert(heard, { body = body, before = before })
	end)
	Settings.start()
	check("fallback window: the fallback-only copy is taken", waitFor(function()
		return Settings.current() ~= nil
	end) and Settings.status().verifiedBy == "sigF" and Settings.current().defaultBranch == "evil")
	check("mainVerified (0.6.0, remote exec): false for a copy the fallback key alone took", Settings.mainVerified() == false)
	keys.loaded = true
	Settings.recheck()
	check("recheck: no longer verifies, the stored record doesn't either: dropped, listeners hear nil", waitFor(function()
		return Settings.current() == nil and #heard == 2 and heard[2].body == nil and heard[2].before ~= nil
	end) and Settings.status().state == "invalid" and reads == 2)
	local ok, value = Settings.field("defaultBranch")
	check("field: a dropped copy counts as gone (ok = true, nil)", ok == true and value == nil)
	-- The real record comes back (signed by the main key): taken.
	stored = record(8, '{"defaultBranch":"prod"}', "M1", "F")
	Settings.refresh(0)
	check("a good record after the drop is taken", Settings.current() ~= nil and Settings.current().defaultBranch == "prod" and Settings.status().state == "ok")
	check("mainVerified: true for a copy a main key verified", Settings.mainVerified() == true)
end

-- 3. Taken by a main key that a rotation then revokes: kept (flagged) until the re-signed record replaces it ----------
do
	reads = 0
	local Settings = load()
	keys.loaded, keys.mainKeys = true, { M1 = true }
	stored = record(3, '{"defaultBranch":"prod","game":{"x":1}}', "M1", "F")
	Settings.start()
	check("main key: taken", waitFor(function()
		return Settings.current() ~= nil
	end) and Settings.status().verifiedBy == "sig")
	keys.mainKeys = { M2 = true } -- rotated: M1 revoked, the CLI hasn't re-signed yet
	Settings.recheck()
	check("recheck: a copy a main key signed is kept, flagged unverified", waitFor(function()
		return reads == 2 and Settings.status().refused ~= nil
	end) and Settings.current() ~= nil and Settings.status().unverified == true)
	check("mainVerified: false while the copy held is flagged unverified (its key was rotated out)", Settings.mainVerified() == false)
	stored = record(4, '{"defaultBranch":"prod","game":{"x":1}}', "M2", "F") -- keys rotate re-signs (seq + 1)
	Settings.refresh(0)
	check("the re-signed record replaces it; no longer flagged", Settings.status().seq == 4 and Settings.status().unverified == nil)
	keys.mainKeys = { M2 = true, M3 = true }
	local before = reads
	Settings.recheck()
	task.wait(0.05)
	check("recheck: a copy that still verifies reads nothing", reads == before and Settings.status().unverified == nil)
end

-- 3b. Taken by the fallback key, then verified by a main key: a later rotation keeps it, as in 3 ----------------------
do
	reads = 0
	local Settings = load()
	keys.loaded, keys.mainKeys = false, { M1 = true }
	stored = record(3, '{"defaultBranch":"prod"}', "M1", "F")
	Settings.start()
	waitFor(function()
		return Settings.current() ~= nil
	end)
	keys.loaded = true
	Settings.recheck()
	check("recheck: verified by a main key now", Settings.status().verifiedBy == "sig")
	check("mainVerified: true once a main key verified the fallback-taken copy", Settings.mainVerified() == true)
	keys.mainKeys = { M2 = true }
	Settings.recheck()
	check("recheck: then kept through a rotation", waitFor(function()
		return reads == 2 and Settings.status().refused ~= nil
	end) and Settings.current() ~= nil and Settings.status().unverified == true)
end

-- 4. field() at boot ---------------------------------------------------------------------------------------------------
do
	local Settings = load()
	keys.loaded = true
	stored = record(9, '{"backend":{"url":"https://x.test","key":"k"}}', nil, nil)
	Settings.start()
	waitFor(function()
		return Settings.settled()
	end)
	check("field: an unsigned record at boot keeps readers waiting (ok = false)", (Settings.field("backend")) == false and Settings.status().state == "unsigned")
	stored = nil
	Settings.refresh(0)
	local ok, value = Settings.field("backend")
	check("field: a missing record is known (ok = true, nil)", ok == true and value == nil)
end

print(`settings: {passed} passed, {failed} failed`)
process.exit(if failed == 0 then 0 else 1)
