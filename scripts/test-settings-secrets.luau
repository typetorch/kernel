--!nonstrict
-- Settings.luau's `secrets` map under Lune (`lune run scripts/test-settings-secrets.luau` from kernel/): the map holds
-- Secrets Store names only; a bad map or entry is dropped, never the whole record (old kernels ignore the field, so a
-- refusal here would blank settings older servers accept). Signing is faked (verify = true): this checks the body rules.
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

local Constants = luau.load(fs.readFile("src/shared/Constants.luau"), { debugName = "Constants.luau" })()
local stored = nil
local HttpService = {
	JSONDecode = function(_, text)
		return serde.decode("json", text)
	end,
	JSONEncode = function(_, value)
		return serde.encode("json", value)
	end,
}
local game = {
	GetService = function(_, name)
		if name == "DataStoreService" then
			return { GetDataStore = function()
				return { GetAsync = function()
					return stored
				end }
			end }
		elseif name == "HttpService" then
			return HttpService
		elseif name == "ReplicatedStorage" then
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
	DateTime = { fromIsoDate = function()
		return { UnixTimestamp = 0 }
	end },
	task = { spawn = function(fn, ...)
		fn(...)
	end, delay = function() end },
}, { __index = getfenv(0) })
local Settings = luau.load(fs.readFile("src/server/Settings.luau"), { debugName = "Settings.luau", environment = env })()
local lines = {}
Settings.configure({
	signing = {
		settingsCanonical = function(seq, at, body)
			return `tt1settings\n{seq}\n{at}\n{body}`
		end,
		verify = function()
			return true, nil, "sig"
		end,
	},
	warn = function(...)
		table.insert(lines, table.concat({ ... }, " "))
	end,
	print = function(...)
		table.insert(lines, table.concat({ ... }, " "))
	end,
})

local seq = 0
local function store(body)
	seq += 1
	stored = { v = 1, seq = seq, at = "2026-12-05T00:00:00Z", body = serde.encode("json", body), sig = "x" }
	Settings.refresh(0)
	return Settings.current()
end

local backend = { url = "https://backend.example.test", key = "inline-key-0123456789" }
local body = store({ backend = backend, secrets = { ["backend.key"] = "typetorch_backend_key", ["analytics.token"] = "basin_token" } })
check("a good secrets map is kept", body ~= nil and body.secrets["backend.key"] == "typetorch_backend_key" and body.secrets["analytics.token"] == "basin_token")
check("status lists the secrets field (names only)", table.find(Settings.status().fields, "secrets") ~= nil)
local ok, names = Settings.field("secrets")
check("field('secrets') hands the map to readers", ok and names["backend.key"] == "typetorch_backend_key")

body = store({ backend = backend, secrets = { ["backend.key"] = "9starts_with_digit", ["fleet.token"] = "has space", ["analytics.token"] = "fine_name" } })
check("bad names are dropped, the record and the good names kept", body ~= nil and body.backend.key == backend.key and body.secrets["backend.key"] == nil and body.secrets["fleet.token"] == nil and body.secrets["analytics.token"] == "fine_name")

body = store({ backend = backend, secrets = "not a map" })
check("a secrets value that isn't a map is dropped, not the record", body ~= nil and body.secrets == nil and body.backend.url == backend.url and Settings.status().state == "ok")

body = store({ backend = { url = "https://backend.example.test" }, secrets = { ["backend.key"] = "typetorch_backend_key" } })
check("a record with no inline key (secrets only) is taken", body ~= nil and body.backend.key == nil and body.secrets["backend.key"] == "typetorch_backend_key")

local leaked = false
for _, line in lines do
	if string.find(line, backend.key, 1, true) then
		leaked = true
	end
end
check("no inline key value in any line", not leaked)

print(`settings secrets: {passed} passed, {failed} failed`)
process.exit(if failed == 0 then 0 else 1)
