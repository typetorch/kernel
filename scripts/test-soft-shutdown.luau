--!nonstrict
-- SoftShutdown.luau under Lune (`lune run scripts/test-soft-shutdown.luau` from kernel/), 0.5.14. The Roblox parts are
-- fakes (deps); Lune's own task library runs the threads with shrunk timings. Checks: the order's shape and the
-- server/version/age/signature/owner gates; the signed string matches the CLI's (the shared test vector, verified with
-- the plans/03 test keys); the state round-trip (SerializeValue -> zstd -> Base64 and back), the size cap and corrupt
-- input; the drain's failure paths (a slow save, ReserveServer down, teleports failing until the tries run out: the
-- player stays, the stored state is deleted, nobody is kicked); the lobby (hold, then the public pool; out of tries:
-- stays, restored, hold cleared); arrivals (the nonce, stale entries, a restore handler that registers late, a player
-- who leaves first).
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

local Constants = luau.load(fs.readFile("src/shared/Constants.luau"), { debugName = "Constants.luau" })()
Constants.SS_JITTER, Constants.SS_NOTICE, Constants.SS_RETRY, Constants.SS_WINDOW = 0, 0.05, 0.1, 0.3
Constants.SS_SAVE_TIMEOUT, Constants.SS_LOBBY_WAIT, Constants.SS_RESTORE_WAIT = 0.1, 0.05, 1

local function load()
	return luau.load(fs.readFile("src/server/SoftShutdown.luau"), { debugName = "SoftShutdown.luau", environment = { task = task } })()
end

-- The vendored verifier and the plans/03 test keys (public; never real keys).
local Signing = require("../src/server/Signing")
local Ed25519 = require("../src/server/vendor/ed25519/Ed25519")
local MAIN_PUBLIC = "ErlwbCHDCN4WvDHY6l3plaeihIONuatx2jjqoqXZiq4="
local FALLBACK_PUBLIC = "mb6ZhKXQSzn2N+Xzle+xv1IuOLNWfQrtvifYYBknu0E="
local SIGS = serde.decode("json", fs.readFile("scripts/smoke-signatures.json"))

-- SIGNED STRING (shared with the CLI's canonicalSoftString) -----------------------------------------------------------
do
	local fields = { pl = 42, pv = 8, by = 1, t = 1759580200000, n = "softsmoke0001" }
	local canonical = Signing.softCanonical(fields)
	check("canonical: tt1ss \\n pl \\n pv \\n by \\n t \\n n", canonical == "tt1ss\n42\n8\n1\n1759580200000\nsoftsmoke0001", canonical)
	local message = buffer.fromstring(canonical)
	check("canonical: the CLI's sig (main test key) verifies", Ed25519.verify(message, Signing.base64Decode(MAIN_PUBLIC), Signing.base64Decode(SIGS.SS1.sig)))
	check("canonical: the CLI's sigF (fallback test key) verifies", Ed25519.verify(message, Signing.base64Decode(FALLBACK_PUBLIC), Signing.base64Decode(SIGS.SS1.sigF)))
	local changed = buffer.fromstring(Signing.softCanonical({ pl = 42, pv = 9, by = 1, t = 1759580200000, n = "softsmoke0001" }))
	check("canonical: a changed field fails", not Ed25519.verify(changed, Signing.base64Decode(MAIN_PUBLIC), Signing.base64Decode(SIGS.SS1.sig)))
	check("canonical: bad fields give nil", Signing.softCanonical({ pl = 42, pv = 8, by = 1, t = 1, n = "has space" }) == nil and Signing.softCanonical({ pl = 42, pv = -1, by = 1, t = 1, n = "abcdefgh" }) == nil and Signing.softCanonical({ pl = 42, pv = 8, by = 1, t = 1.5, n = "abcdefgh" }) == nil and Signing.softCanonical({ pv = 8, by = 1, t = 1, n = "abcdefgh" }) == nil)
end

-- FAKES ----------------------------------------------------------------------------------------------------------------
local function fakeWorld(overrides)
	local world = {
		kind = "public",
		players = {},
		store = {},
		teleports = {},
		sent = {},
		events = {},
		alerts = {},
		warnings = {},
		reserveFails = 0,
		teleportFails = 0,
		verifyOk = true,
		owners = { [1] = true },
		handlers = nil,
		nowMs = 1759580200000,
	}
	for key, value in overrides or {} do
		world[key] = value
	end
	local SoftShutdown = load()
	SoftShutdown.configure({
		Constants = Constants,
		jobId = "old-job",
		placeId = 42,
		placeVersion = 7,
		serverType = function()
			return world.kind
		end,
		isStudio = function()
			return false
		end,
		nowMs = function()
			return world.nowMs
		end,
		verify = function()
			return world.verifyOk, if world.verifyOk then nil else "sig matches no trusted key"
		end,
		isOwner = function(userId)
			return world.owners[userId] == true
		end,
		handlers = function()
			return world.handlers
		end,
		players = function()
			local list = {}
			for _, player in world.players do
				if player.Parent ~= nil then
					table.insert(list, player)
				end
			end
			return list
		end,
		joinData = function(player)
			return player.TeleportData
		end,
		serialize = function(value)
			return buffer.fromstring(serde.encode("json", value))
		end,
		deserialize = function(raw)
			return serde.decode("json", buffer.tostring(raw))
		end,
		compress = function(raw)
			return buffer.fromstring(serde.compress("zstd", buffer.tostring(raw)))
		end,
		decompress = function(raw)
			return buffer.fromstring(serde.decompress("zstd", buffer.tostring(raw)))
		end,
		base64Encode = function(raw)
			return buffer.fromstring((string.gsub(buffer.tostring(raw), ".", function(c)
				return string.format("%02x", string.byte(c))
			end)))
		end,
		base64Decode = function(raw)
			local text = buffer.tostring(raw)
			assert(#text % 2 == 0 and not string.find(text, "[^%x]"), "not hex")
			return buffer.fromstring((string.gsub(text, "%x%x", function(h)
				return string.char(tonumber(h, 16))
			end)))
		end,
		store = {
			set = function(key, value)
				world.store[key] = value
			end,
			remove = function(key)
				local old = world.store[key]
				world.store[key] = nil
				return old
			end,
		},
		reserveServer = function()
			if world.reserveFails > 0 then
				world.reserveFails -= 1
				return nil, "HTTP 500 (test)"
			end
			return "lobby-code"
		end,
		teleport = function(list, options)
			local names = {}
			for _, player in list do
				table.insert(names, player.Name)
			end
			table.insert(world.teleports, { players = names, accessCode = options.accessCode, data = options.data })
			if world.teleportFails > 0 then
				world.teleportFails -= 1
				return false, "Teleport failed (test)"
			end
			return true
		end,
		send = function(player, channel, value)
			table.insert(world.sent, { player = player.Name, channel = channel, value = value })
		end,
		logEvent = function(entry)
			table.insert(world.events, entry)
		end,
		alert = function(level, code, message)
			table.insert(world.alerts, { level = level, code = code, message = message })
		end,
		warn = function(text)
			table.insert(world.warnings, text)
		end,
		print = function() end,
	})
	world.SoftShutdown = SoftShutdown
	function world.join(userId, name, teleportData)
		local player = { UserId = userId, Name = name, Parent = true, TeleportData = teleportData }
		table.insert(world.players, player)
		return player, SoftShutdown.onPlayerAdded(player)
	end
	function world.leave(player)
		player.Parent = nil
		SoftShutdown.onPlayerRemoving(player)
	end
	function world.teleportsOf(name)
		local list = {}
		for _, entry in world.teleports do
			if table.find(entry.players, name) then
				table.insert(list, entry)
			end
		end
		return list
	end
	function world.sentTo(name, channel, value)
		for _, entry in world.sent do
			if entry.player == name and entry.channel == channel and (value == nil or entry.value == value) then
				return true
			end
		end
		return false
	end
	return world
end

local function waitUntil(fn, seconds)
	local deadline = os.clock() + (seconds or 2)
	while os.clock() < deadline do
		if fn() then
			return true
		end
		task.wait(0.01)
	end
	return fn()
end

local function order(extra)
	local data = { k = "ss", pl = 42, pv = 8, by = 1, t = 1759580200000, n = "nonce0001" }
	for key, value in extra or {} do
		data[key] = value
	end
	return data
end

-- ORDER GATES ---------------------------------------------------------------------------------------------------------
do
	local world = fakeWorld()
	local S = world.SoftShutdown
	check("order: shape checks", not S.checkOrder({ k = "ss", pv = 8, by = 1, t = 1 }) and not S.checkOrder(order({ n = "short" })) and not S.checkOrder(order({ by = 0 })) and not S.checkOrder(order({ pv = 8.5 })) and S.checkOrder(order()))
	world.kind = "reserved"
	check("order: a reserved server is skipped", S.onOrder(order()) == "skipped")
	world.kind = "private"
	check("order: a private (VIP) server is skipped", S.onOrder(order()) == "skipped")
	world.kind = "public"
	check("order: another place of the universe ignores it", S.onOrder(order({ pl = 43 })) == "other place")
	check("order: a server already on the version is up to date", S.onOrder(order({ pv = 7 })) == "up to date")
	check("order: an order over SS_ORDER_MAX_AGE from now is dropped", S.onOrder(order({ t = world.nowMs - 121000 })) == "old")
	world.verifyOk = false
	check("order: a bad signature is refused, with an event", S.onOrder(order()) == "unsigned" and world.events[#world.events].action == "refused_soft_shutdown")
	world.verifyOk = true
	check("order: a non-owner is ignored", S.onOrder(order({ by = 2 })) == "not owner")
	check("order: the forged copies didn't use up the nonce; the real order drains", S.onOrder(order()) == "draining")
	check("order: the same nonce again is seen", S.onOrder(order()) == "seen")
	check("order: another order while draining doesn't start a second drain", S.onOrder(order({ n = "nonce0002" })) == "draining")
end

-- ENCODING ------------------------------------------------------------------------------------------------------------
do
	local world = fakeWorld()
	local S = world.SoftShutdown
	local value = { coins = 12, inventory = { "sword", "shield" }, note = string.rep("abc", 100) }
	local text, why, z = S.encode(value)
	local ok, back = S.decode(text, z)
	check("encode: round trip (zstd when it shrinks)", text ~= nil and z == "zstd" and ok and back.coins == 12 and back.inventory[2] == "shield" and back.note == value.note, why)
	local smallText, _, smallZ = S.encode({ a = 1 })
	check("encode: tiny state stays uncompressed", smallText ~= nil and smallZ == nil and select(2, S.decode(smallText, smallZ)).a == 1)
	local limit = Constants.SS_MAX_BYTES
	Constants.SS_MAX_BYTES = 64
	local noise = {}
	for index = 1, 1000 do
		noise[index] = string.char(math.random(33, 126))
	end
	local bigText, bigWhy = S.encode({ blob = table.concat(noise) })
	Constants.SS_MAX_BYTES = limit
	check("encode: over SS_MAX_BYTES refused with a reason", bigText == nil and string.find(bigWhy, "byte limit", 1, true) ~= nil, bigWhy)
	check("decode: corrupt input fails (no throw)", not S.decode("zz", nil) and not S.decode(text, "lz4") and not S.decode(nil, nil))
end

-- DRAIN FAILURE PATHS -------------------------------------------------------------------------------------------------
do
	-- A save that never returns: the player stays; ReserveServer down twice: everyone else stays too. Nobody kicked.
	local world = fakeWorld({ reserveFails = 2 })
	world.handlers = {
		save = function(player)
			if player.Name == "Slow" then
				task.wait(10)
			end
			return { id = player.UserId }
		end,
	}
	local slow = world.join(1, "Slow")
	local a = world.join(2, "A")
	world.SoftShutdown.onOrder(order())
	check("drain: notice to every player", waitUntil(function()
		return world.sentTo("Slow", Constants.CHANNEL_NOTICE) and world.sentTo("A", Constants.CHANNEL_NOTICE)
	end))
	check("drain: a save past SS_SAVE_TIMEOUT keeps the player here", waitUntil(function()
		for _, text in world.warnings do
			if string.find(text, "1 stays here", 1, true) and string.find(text, "took more than", 1, true) then
				return true
			end
		end
		return false
	end))
	check("drain: ReserveServer down (first pass): no teleport; A's hold cleared; nobody kicked", waitUntil(function()
		return #world.teleports == 0 and world.sentTo("A", Constants.CHANNEL_HOLD, "clear")
	end) and slow.Parent and a.Parent)
	-- A's stored state from the failed pass must not stay behind once A is out of tries.
	check("drain: ends partial; A out of tries: stored state deleted (no later rollback)", waitUntil(function()
		local status = world.SoftShutdown.status()
		return status and status.drain.st == "partial" and world.store.u2 == nil
	end, 8), serde.encode("json", world.SoftShutdown.status()))
end
do
	-- Teleports fail TELEPORT_TRIES times: retried with fresh state, then the player stays, state deleted, alert.
	local world = fakeWorld({ teleportFails = 99 })
	world.handlers = {
		save = function(player)
			return { id = player.UserId, at = os.clock() }
		end,
	}
	local b = world.join(3, "B")
	world.SoftShutdown.onOrder(order())
	check("drain: a failing teleport is retried TELEPORT_TRIES times to the same lobby", waitUntil(function()
		return #world.teleportsOf("B") == Constants.TELEPORT_TRIES
	end, 8) and world.teleportsOf("B")[1].accessCode == "lobby-code" and world.teleportsOf("B")[3].accessCode == "lobby-code")
	check("drain: then B stays (hold cleared), the state is deleted, a warning alert", waitUntil(function()
		return world.SoftShutdown.status().drain.sy == 1 and world.store.u3 == nil and world.alerts[1] ~= nil and world.alerts[1].code == "soft_shutdown_partial"
	end, 8) and world.sentTo("B", Constants.CHANNEL_HOLD, "clear") and b.Parent)
end
do
	-- No handlers: players move without state (nothing stored).
	local world = fakeWorld()
	local c = world.join(4, "C")
	world.SoftShutdown.onOrder(order())
	check("drain: without handlers players still move, nothing stored", waitUntil(function()
		return #world.teleportsOf("C") == 1
	end) and next(world.store) == nil)
	world.leave(c)
	check("drain: done once everyone left", waitUntil(function()
		return world.SoftShutdown.status().drain.st == "done"
	end, 3))
	-- A joiner after the drain is moved too.
	world.join(5, "Late")
	check("drain: a joiner after the drain is moved too", waitUntil(function()
		return #world.teleportsOf("Late") == 1 and world.teleportsOf("Late")[1].accessCode == "lobby-code"
	end))
end

do
	-- Back from this order's lobby, and the forward to the public pool keeps failing: stays, restored here, screen cleared.
	local world = fakeWorld({ teleportFails = 99 })
	local restored = {}
	world.handlers = {
		restore = function(player, value)
			restored[player.Name] = value
		end,
	}
	world.store.u20 = { v = 1, n = "nonce0001", t = math.floor(world.nowMs / 1000), pv = 8, from = "old", d = (world.SoftShutdown.encode({ coins = 200 })) }
	local back = world.join(20, "Back", { TypeTorch = { bounce = 1, ss = { n = "nonce0001" } } })
	world.SoftShutdown.onOrder(order())
	check("drain: a returned player whose forwards all fail stays with their state restored, screen cleared", waitUntil(function()
		return restored.Back ~= nil and restored.Back.coins == 200 and #world.teleportsOf("Back") == Constants.TELEPORT_TRIES and world.sentTo("Back", Constants.CHANNEL_HOLD, "clear")
	end, 12) and world.teleportsOf("Back")[1].accessCode == nil and back.Parent and next(world.store) == nil)
end

do
	-- The 3rd TeleportAsync returns ok but the teleport takes longer than one pass: the player must keep their state (no
	-- early "out of tries" while it is still in flight).
	local retry = Constants.SS_RETRY
	Constants.SS_RETRY = 4
	local world = fakeWorld()
	world.handlers = {
		save = function(player)
			return { coins = player.UserId }
		end,
	}
	local slow = world.join(21, "Slow")
	world.SoftShutdown.onOrder(order())
	local third = waitUntil(function()
		return #world.teleportsOf("Slow") == Constants.TELEPORT_TRIES
	end, 16)
	task.wait(1.5) -- past the next pass (1 s), well inside SS_RETRY (4 s)
	local kept = world.store.u21 ~= nil and not world.sentTo("Slow", Constants.CHANNEL_HOLD, "clear")
	world.leave(slow) -- the teleport lands
	task.wait(0.1)
	check("drain: a slow last teleport keeps the state it carries (no early out-of-tries, no clear)", third and kept and world.store.u21 ~= nil and world.store.u21.n == "nonce0001")
	Constants.SS_RETRY = retry
end
do
	-- Moved by ANOTHER order onto a server now draining: claimed and restored first, then saved WITH it (not overwritten).
	local world = fakeWorld()
	local coins = {}
	world.handlers = {
		save = function(player)
			return { coins = coins[player] or 0 }
		end,
		restore = function(player, value)
			coins[player] = value.coins
		end,
	}
	world.store.u22 = { v = 1, n = "othernonce1", t = math.floor(world.nowMs / 1000), pv = 8, from = "older", d = (world.SoftShutdown.encode({ coins = 220 })) }
	world.SoftShutdown.onOrder(order())
	local p, what = world.join(22, "Other", { TypeTorch = { bounce = 1, ss = { n = "othernonce1" } } })
	check("drain: an arrival from another order is claimed, restored, then saved with its state", what == "draining" and waitUntil(function()
		local stored = world.store.u22
		if not stored or stored.n ~= "nonce0001" or #world.teleportsOf("Other") == 0 then
			return false
		end
		local ok, value = world.SoftShutdown.decode(stored.d, stored.z)
		return ok and value.coins == 220
	end, 6) and coins[p] == 220)
end

-- LOBBY ---------------------------------------------------------------------------------------------------------------
do
	local world = fakeWorld({ kind = "reserved" })
	local hop = { TypeTorch = { bounce = 1, from = "old-job", why = "soft", ss = { n = "nonce0001", hop = 1 } } }
	local _, what = world.join(6, "D", hop)
	check("lobby: a hop arrival is held at once", what == "lobby" and world.sentTo("D", Constants.CHANNEL_HOLD, "move"))
	check("lobby: then teleported to the public pool (no reserved code), the lobby hop not counted (bounce stays 1), ss without hop", waitUntil(function()
		local list = world.teleportsOf("D")
		local data = list[1] and list[1].data.TypeTorch
		return data ~= nil and list[1].accessCode == nil and data.bounce == 1 and data.ss.n == "nonce0001" and data.ss.hop == nil and data.why == "soft"
	end))
end
do
	local world = fakeWorld({ kind = "reserved", teleportFails = 99 })
	local restored = {}
	world.handlers = {
		restore = function(player, value)
			restored[player.Name] = value
		end,
	}
	local encoded = world.SoftShutdown.encode({ coins = 70 })
	world.store.u7 = { v = 1, n = "nonce0001", t = math.floor(world.nowMs / 1000), pv = 8, from = "old-job", d = encoded }
	local e = world.join(7, "E", { TypeTorch = { bounce = 1, ss = { n = "nonce0001", hop = 1 } } })
	check("lobby: out of tries: E stays in the lobby, restored there, hold cleared, never kicked", waitUntil(function()
		return restored.E ~= nil and restored.E.coins == 70
	end, 8) and #world.teleportsOf("E") == Constants.TELEPORT_TRIES and world.sentTo("E", Constants.CHANNEL_HOLD, "clear") and e.Parent and world.store.u7 == nil)
end
do
	-- A forged hop on a PUBLIC server is not a lobby (no hold, no teleport): just an arrival.
	local world = fakeWorld()
	local _, what = world.join(8, "F", { TypeTorch = { bounce = 1, ss = { n = "nonce0001", hop = 1 } } })
	task.wait(0.15)
	check("lobby: only a reserved server acts as a lobby", what == "claim" and #world.teleports == 0)
end

-- ARRIVALS ------------------------------------------------------------------------------------------------------------
do
	local world = fakeWorld()
	local restored = {}
	local function entry(n, ageSeconds, value)
		return { v = 1, n = n, t = math.floor(world.nowMs / 1000) - ageSeconds, pv = 8, from = "old-job", d = (world.SoftShutdown.encode(value)) }
	end
	world.store.u10 = entry("nonce0001", 5, { coins = 10 })
	world.store.u11 = entry("othernonce", 5, { coins = 11 })
	world.store.u12 = entry("nonce0001", Constants.SS_STATE_TTL + 5, { coins = 12 })
	world.store.u13 = entry("nonce0001", 5, { coins = 13 })
	world.store.u14 = entry("nonce0001", 5, { coins = 14 })
	local arrive = { TypeTorch = { bounce = 2, ss = { n = "nonce0001" } } }
	world.join(10, "G", arrive)
	world.join(11, "H", arrive)
	world.join(12, "I", arrive)
	local leaver = world.join(14, "K", arrive)
	world.join(15, "NoTeleportData", nil)
	task.wait(0.1)
	check("arrival: claims are read and deleted (one RemoveAsync)", world.store.u10 == nil and world.store.u11 == nil and world.store.u12 == nil and world.store.u15 == nil)
	world.leave(leaver)
	world.handlers = {
		restore = function(player, value)
			restored[player.Name] = value
		end,
	}
	world.SoftShutdown.handlersChanged()
	check("arrival: a handler registered later gets the held value", restored.G ~= nil and restored.G.coins == 10)
	check("arrival: another order's entry is never restored", restored.H == nil)
	check("arrival: an entry older than SS_STATE_TTL is never restored", restored.I == nil)
	check("arrival: a player who left first is dropped", restored.K == nil)
	world.join(13, "J", arrive)
	check("arrival: with a handler already registered, restore is immediate", waitUntil(function()
		return restored.J ~= nil and restored.J.coins == 13
	end))
	local status = world.SoftShutdown.status()
	check("arrival: counted (claimed, restored, stale, dropped)", status.arrivals.claimed == 3 and status.arrivals.restored == 2 and status.arrivals.stale == 2 and status.arrivals.dropped == 1, serde.encode("json", status.arrivals))
	-- Client-visible teleport data is checked: junk never reaches the store.
	local _, what = world.join(16, "Junk", { TypeTorch = { bounce = "x", ss = { n = "../../evil key" } } })
	check("arrival: malformed teleport data is ignored", what == "none")
end

print(`{passed} passed, {failed} failed`)
process.exit(if failed == 0 then 0 else 1)
