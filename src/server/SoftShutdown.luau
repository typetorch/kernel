--!nonstrict
-- TypeTorch kernel 0.5.14: SOFT SHUTDOWN for kernel restarts (plans/01 "Soft shutdown"). A kernel change needs new
-- servers: `typetorch kernel deploy` publishes the place, and old servers keep the old kernel until they close. With
-- the OWNER'S explicit permission (never by default: `kernel deploy` asks y/N or takes --soft-shutdown; `typetorch
-- kernel soft-shutdown` sends it later), the CLI sends a signed order and every old server moves its players into new
-- PUBLIC servers (friends can join them, unlike reserved ones), with each player's session state.
--
-- ORDER. { k = "ss", pl, pv, by, t, n, sig, sigF } on Constants.DEPLOY_TOPIC (every kernel already subscribes; kernels
-- before 0.5.14 drop it: it has no numeric `a`, so it never looks like a deploy). pl = the place id (the topic is
-- universe-wide: other places of the universe ignore it); pv = the place version that carries the new kernel; by = the owner's UserId; t = unix ms; n = a nonce (8-32 letters/digits). Signed like a pin
-- (Signing.softCanonical: tt1ss \n pl \n pv \n by \n t \n n), checked by the kernel's strict rule (verifyPin's path), `by`
-- must be an owner, |now - t| <= SS_ORDER_MAX_AGE s, and one order per server (the nonce). Only PUBLIC servers whose
-- game.PlaceVersion < pv act: private (VIP) and reserved servers are skipped (their players chose that server; moving
-- them to the public pool would break that), and so are servers already on the new version (the main loop guard).
--
-- OLD SERVER (drain). After 0..SS_JITTER s (so the fleet doesn't hit ReserveServer and the DataStore at once), every
-- player gets a notice (__tt/notice: a system chat line; the game's handler gets `notice(seconds)` too) for SS_NOTICE s. Then, per player:
-- the running generation's save handler (api:onSoftShutdown { save = fn(player) -> value }) gives the session state;
-- SerializationService:SerializeValue -> EncodingService:CompressBuffer (zstd, when the engine has it) -> Base64 ->
-- the DataStore Constants.SS_STORE, key "u<UserId>" = { v = 1, n, t, pv, from, z, d } (CARRIER below). A player whose
-- state can't be saved stays here (and plays on). The others are teleported (TeleportAsync, at most 50 a call, grouped
-- by bounce count) into ONE new reserved server of the same place (the lobby; ReserveServer gives a server on the
-- newest place version), teleport data { TypeTorch = { bounce = b + 1, from = JobId, why = "soft", ss = { n, hop = 1 } } }.
-- A player still here SS_RETRY s later is tried again (fresh state), at most TELEPORT_TRIES times; then they stay and
-- their stored state is deleted (a later restore would roll them back). Joiners during the drain (matchmaking may still
-- route someone here) are moved the same way. When everyone is gone, Roblox closes the empty server. Nobody is kicked.
--
-- LOBBY (the reserved server, new kernel). Players arriving with ss.hop see the holding screen ("Reconnecting...") at
-- once; SS_LOBBY_WAIT s after the first arrival (the old servers empty meanwhile) they are teleported on with NO server
-- (Roblox's public matchmaking: new public servers on the new version), teleport data { TypeTorch = { bounce, from,
-- why = "soft", ss = { n } } }, retried like above. A player the lobby can't move out stays in the lobby: their state is
-- restored there and the holding screen drops (they play on; never kicked).
--
-- ARRIVAL (any new server). A player with ss.n claims "u<UserId>" (DataStore RemoveAsync: read and delete in one call),
-- used only when its nonce matches and it is younger than SS_STATE_TTL s; the value goes to the running generation's
-- restore handler (fn(player, value)) as soon as one is registered (held SS_RESTORE_WAIT s at most, dropped when the
-- player leaves). TeleportData is client-visible (Roblox's teleport guide: "Don't pass secure data"), so it carries only
-- the nonce: the state itself is keyed by the server-side UserId and never comes from the client.
--
-- LOOPS. The bounce count is shared with Fallback's moves, but soft shutdown never kicks: a player who arrives at a
-- draining server with this order's nonce (matchmaking sent them back to an old server) is forwarded straight to the
-- public pool while bounce < BOUNCE_MAX, and at the cap stays where they are and gets their state restored there.
--
-- CARRIER. The DataStore, not MemoryStore or TeleportData: MemoryStore's game-wide quota is 64 KB + 1.2 KB per user and
-- 32 KB per item (a whole fleet moving at once would not fit), TeleportData is client-visible and unlimited only in name.
-- A DataStore key holds 4 MB (state is capped at SS_MAX_BYTES after Base64), per-server limits are 60 + 10 x players
-- writes and reads a minute (one write and one RemoveAsync per player), and the key is one per user (overwritten, so a
-- lost entry can't pile up). Base64 keeps the value a plain string (buffer support in DataStores is not documented).
-- Every request counts in the budget view (deps.count).
--
-- The Roblox parts are injected (SoftShutdown.configure), so this runs under Lune: scripts/test-soft-shutdown.luau.

local SoftShutdown = {}

local Constants = nil -- set by configure (the kernel passes its Constants)

local deps = {
	jobId = "",
	placeId = 0,
	placeVersion = 0,
	serverType = function()
		return "public"
	end,
	isStudio = function()
		return false
	end,
	nowMs = function()
		return os.time() * 1000
	end,
	clock = os.clock,
	-- (data) -> (ok, why?): the order's signatures by the kernel's strict rule.
	verify = function(_data)
		return false, "no verifier"
	end,
	isOwner = function(_userId)
		return false
	end,
	-- The running generation's handlers { save?, restore?, notice? } or nil.
	handlers = function()
		return nil
	end,
	players = function()
		return {}
	end,
	joinData = function(_player)
		return nil
	end,
	serialize = nil, -- (value) -> buffer
	deserialize = nil, -- (buffer) -> value
	compress = nil, -- (buffer) -> buffer (zstd), or nil
	decompress = nil, -- (buffer) -> buffer
	base64Encode = nil, -- (buffer) -> buffer
	base64Decode = nil, -- (buffer) -> buffer
	-- DataStore: set(key, value) / remove(key) -> value; both may error (the caller pcalls).
	store = nil,
	-- () -> (accessCode?, error?): a new reserved server of this place.
	reserveServer = function()
		return nil, "no reserveServer"
	end,
	-- (players, { accessCode?, data }) -> (ok, error?)
	teleport = function(_players, _options)
		return false, "no teleport"
	end,
	send = function(_player, _channel, ...) end,
	count = function(_kind, _op) end,
	logEvent = function(_entry) end,
	alert = function(_level, _code, _message) end,
	heartbeat = function() end,
	warn = warn,
	print = print,
	spawn = function(fn, ...)
		return task.spawn(fn, ...)
	end,
	wait = function(seconds)
		return task.wait(seconds)
	end,
}

function SoftShutdown.configure(overrides)
	for key, value in overrides do
		if key == "Constants" then
			Constants = value
		else
			deps[key] = value
		end
	end
end

-- STATE ---------------------------------------------------------------------------------------------------------------

local drain = nil -- this server's drain: { n, pv, by, state, startedAt, saved, moved, failed, stayed, lastError, entries }
local seen = {} -- order nonces this server looked at (one action per order)
local lobby = { pending = {}, running = false, firstAt = nil, moved = 0, failed = 0, stayed = 0 }
local arrivals = { claimed = 0, restored = 0, missing = 0, stale = 0, dropped = 0, errors = 0, pending = {} }
local skipped = nil -- why the last order didn't apply here ("reserved", "up to date", ...)

local NONCE_PATTERN = "^[%w]+$"

local function decimal(value: any): boolean
	return typeof(value) == "number" and value == value and value >= 0 and value % 1 == 0 and value <= 2 ^ 53
end

-- The order's shape (not its signature). Returns (ok, why?).
function SoftShutdown.checkOrder(data): (boolean, string?)
	if typeof(data) ~= "table" or data.k ~= "ss" then
		return false, "not a soft shutdown order"
	end
	if not decimal(data.pl) or data.pl < 1 then
		return false, "bad pl"
	end
	if not decimal(data.pv) or data.pv < 1 then
		return false, "bad pv"
	end
	if not decimal(data.by) or data.by < 1 then
		return false, "bad by"
	end
	if not decimal(data.t) then
		return false, "bad t"
	end
	if typeof(data.n) ~= "string" or #data.n < 8 or #data.n > 32 or not string.match(data.n, NONCE_PATTERN) then
		return false, "bad n"
	end
	return true, nil
end

-- The TypeTorch teleport data a player came with: (bounce, ss?) where ss = { n, hop? } (checked: client-visible data).
local function arrivalOf(player)
	local ok, data = pcall(deps.joinData, player)
	local mine = if ok and typeof(data) == "table" and typeof(data.TypeTorch) == "table" then data.TypeTorch else nil
	local bounce = if mine and typeof(mine.bounce) == "number" and mine.bounce == mine.bounce and mine.bounce >= 0 then math.min(math.floor(mine.bounce), 100) else 0
	local ss = if mine then mine.ss else nil
	if typeof(ss) ~= "table" or typeof(ss.n) ~= "string" or #ss.n < 8 or #ss.n > 32 or not string.match(ss.n, NONCE_PATTERN) then
		return bounce, nil
	end
	return bounce, { n = ss.n, hop = ss.hop == 1 or ss.hop == true }
end

local function handler(name: string)
	local ok, handlers = pcall(deps.handlers)
	if ok and typeof(handlers) == "table" and typeof(handlers[name]) == "function" then
		return handlers[name]
	end
	return nil
end

local function stateKey(player): string
	return `u{player.UserId}`
end

-- ENCODING ------------------------------------------------------------------------------------------------------------

-- value -> (text?, error?, z?): SerializeValue, zstd when available, Base64; nil text and an error when it doesn't fit.
function SoftShutdown.encode(value: any): (string?, string?, string?)
	if not deps.serialize or not deps.base64Encode then
		return nil, "SerializationService is unavailable", nil
	end
	local ok, raw = pcall(deps.serialize, value)
	if not ok or typeof(raw) ~= "buffer" then
		return nil, `SerializeValue: {if ok then "no buffer" else tostring(raw)}`, nil
	end
	local body, z = raw, nil
	if deps.compress then
		local compressedOk, compressed = pcall(deps.compress, raw)
		if compressedOk and typeof(compressed) == "buffer" and buffer.len(compressed) < buffer.len(raw) then
			body, z = compressed, "zstd"
		end
	end
	-- Base64 grows 4/3: refuse before encoding when it can't fit.
	if math.ceil(buffer.len(body) / 3) * 4 > Constants.SS_MAX_BYTES then
		return nil, `the state is {buffer.len(body)} bytes{if z then " compressed" else ""}, over the {Constants.SS_MAX_BYTES} byte limit`, nil
	end
	local encodedOk, encoded = pcall(deps.base64Encode, body)
	if not encodedOk or typeof(encoded) ~= "buffer" then
		return nil, `Base64Encode: {tostring(encoded)}`, nil
	end
	return buffer.tostring(encoded), nil, z
end

-- (text, z?) -> (ok, value | error)
function SoftShutdown.decode(text: any, z: any): (boolean, any)
	if typeof(text) ~= "string" or not deps.base64Decode or not deps.deserialize then
		return false, "nothing to decode"
	end
	local ok, body = pcall(deps.base64Decode, buffer.fromstring(text))
	if not ok or typeof(body) ~= "buffer" then
		return false, `Base64Decode: {tostring(body)}`
	end
	if z == "zstd" then
		if not deps.decompress then
			return false, "zstd is unavailable"
		end
		local decompressedOk, raw = pcall(deps.decompress, body)
		if not decompressedOk or typeof(raw) ~= "buffer" then
			return false, `DecompressBuffer: {tostring(raw)}`
		end
		body = raw
	elseif z ~= nil then
		return false, `unknown compression {tostring(z)}`
	end
	local valueOk, value = pcall(deps.deserialize, body)
	if not valueOk then
		return false, `DeserializeValue: {tostring(value)}`
	end
	return true, value
end

-- STORE ---------------------------------------------------------------------------------------------------------------

-- Saves `player`'s session state for order `n`. Returns (ok, error?). No save handler, or nil state: ok, nothing stored.
local function saveState(player, n: string, pv: number): (boolean, string?)
	local save = handler("save")
	if not save then
		return true, nil
	end
	local done, ok, value = false, false, nil
	local thread = deps.spawn(function()
		ok, value = pcall(save, player)
		done = true
	end)
	local deadline = deps.clock() + Constants.SS_SAVE_TIMEOUT
	while not done and deps.clock() < deadline do
		deps.wait(0.05)
	end
	if not done then
		pcall(task.cancel, thread)
		return false, `the save handler took more than {Constants.SS_SAVE_TIMEOUT} s`
	end
	if not ok then
		return false, `the save handler threw: {string.sub(tostring(value), 1, 200)}`
	end
	if value == nil then
		return true, nil
	end
	local text, why, z = SoftShutdown.encode(value)
	if not text then
		return false, why
	end
	if not deps.store then
		return false, "no DataStore"
	end
	deps.count("datastore", "write")
	local entry = { v = 1, n = n, t = math.floor(deps.nowMs() / 1000), pv = pv, from = deps.jobId, z = z, d = text }
	local setOk, setError = pcall(deps.store.set, stateKey(player), entry)
	if not setOk then
		return false, `DataStore: {string.sub(tostring(setError), 1, 200)}`
	end
	return true, nil
end

-- Deletes a stored state that must not be restored later (the player stayed). Best effort.
local function forgetState(player)
	if deps.store then
		deps.count("datastore", "remove")
		pcall(deps.store.remove, stateKey(player))
	end
end

-- Hands a claimed value to the restore handler (now, or when one is registered).
local function deliver(player, value)
	local restore = handler("restore")
	if restore then
		arrivals.pending[player] = nil
		local ok, err = pcall(restore, player, value)
		if ok then
			arrivals.restored += 1
		else
			arrivals.errors += 1
			deps.warn(`[TypeTorch] soft shutdown: the restore handler threw for {player.UserId}: {err}`)
		end
		return
	end
	arrivals.pending[player] = { value = value, at = deps.clock() }
end

-- Claims and restores `player`'s state for nonce `n` (read + delete in one RemoveAsync).
local function claimState(player, n: string)
	if not deps.store then
		return
	end
	deps.count("datastore", "remove")
	local ok, entry = pcall(deps.store.remove, stateKey(player))
	if not ok then
		arrivals.errors += 1
		deps.warn(`[TypeTorch] soft shutdown: reading {player.UserId}'s state failed: {entry}`)
		return
	end
	if typeof(entry) ~= "table" or entry.v ~= 1 then
		arrivals.missing += 1
		return
	end
	local age = math.floor(deps.nowMs() / 1000) - (if typeof(entry.t) == "number" then entry.t else 0)
	if entry.n ~= n or age > Constants.SS_STATE_TTL or age < -Constants.SS_ORDER_MAX_AGE then
		arrivals.stale += 1 -- another order's, or too old: deleted, never restored
		return
	end
	local decoded, value = SoftShutdown.decode(entry.d, entry.z)
	if not decoded then
		arrivals.errors += 1
		deps.warn(`[TypeTorch] soft shutdown: {player.UserId}'s state didn't decode: {value}`)
		return
	end
	arrivals.claimed += 1
	deliver(player, value)
end

-- Players whose claim (RemoveAsync, then restore) is running: a drain doesn't save them until it's done.
local claiming = setmetatable({}, { __mode = "k" })

local function claimTracked(player, n: string)
	claiming[player] = true
	local ok, err = pcall(claimState, player, n)
	claiming[player] = nil
	if not ok then
		deps.warn(`[TypeTorch] soft shutdown: claiming {player.UserId}'s state failed: {err}`)
	end
end

-- TELEPORTS -----------------------------------------------------------------------------------------------------------

-- Teleports `list` grouped by bounce count (teleport data is per call), at most 50 a call. `ss` = the ss table to send;
-- `accessCode` = the lobby, or nil for the public pool. Returns the players whose call failed and the last error.
local function teleportAll(list, bounces, ss, accessCode)
	local groups = {}
	for _, player in list do
		local bounce = bounces[player] or 0
		groups[bounce] = groups[bounce] or {}
		table.insert(groups[bounce], player)
	end
	local failedPlayers, lastError = {}, nil
	for bounce, group in groups do
		for first = 1, #group, 50 do
			local batch = table.move(group, first, math.min(first + 49, #group), 1, {})
			local data = { TypeTorch = { bounce = bounce + 1, from = deps.jobId, why = "soft", ss = ss } }
			local ok, sent, err = pcall(deps.teleport, batch, { accessCode = accessCode, data = data })
			if not ok or not sent then
				lastError = tostring(if ok then err else sent)
				for _, player in batch do
					table.insert(failedPlayers, player)
				end
			end
		end
	end
	return failedPlayers, lastError
end

local function present(player): boolean
	return player.Parent ~= nil
end

-- DRAIN (old server) --------------------------------------------------------------------------------------------------

local function summary()
	if not drain then
		return nil
	end
	return {
		n = drain.n,
		pv = drain.pv,
		st = drain.state,
		sv = drain.saved,
		mv = drain.moved,
		fl = drain.failed,
		sy = drain.stayed,
	}
end

-- One pass over the players still here: save, then teleport to the lobby (or the public pool for players who already
-- came through this order's lobby). Returns how many are still in play.
local function drainPass(): number
	local now = deps.clock()
	local toLobby, toPublic, bounces = {}, {}, {}
	local active = 0
	for _, player in deps.players() do
		if present(player) then
			local entry = drain.entries[player]
			if not entry then
				local bounce, ss = arrivalOf(player)
				entry = { attempts = 0, at = -math.huge, bounce = bounce, returned = ss ~= nil and ss.n == drain.n }
				drain.entries[player] = entry
			end
			if entry.done then
				continue
			end
			if entry.returned and entry.bounce >= Constants.BOUNCE_MAX then
				-- Came back through this order's lobby and out of bounces: stays, with their state.
				entry.done = true
				drain.stayed += 1
				deps.spawn(claimState, player, drain.n)
				continue
			end
			local waiting = now - entry.at < Constants.SS_RETRY
			if entry.attempts >= Constants.TELEPORT_TRIES and not waiting then
				-- Out of tries, and the last one had its full SS_RETRY to land (a slow teleport still in flight must keep the
				-- state it carries): stays, the screen drops. Back from
				-- this order's lobby: their stored state is restored here; else it is deleted (no later rollback).
				entry.done = true
				drain.stayed += 1
				pcall(deps.send, player, Constants.CHANNEL_HOLD, "clear")
				if entry.returned then
					deps.spawn(claimState, player, drain.n)
				else
					forgetState(player)
				end
				continue
			end
			active += 1
			if waiting then
				continue
			end
			local held = arrivals.pending[player]
			if not entry.returned and (claiming[player] or (held and now - held.at <= Constants.SS_RESTORE_WAIT)) then
				continue -- their earlier move's state is still on its way into the game: saving now would overwrite it
			end
			entry.attempts += 1
			entry.at = now
			bounces[player] = entry.bounce
			if entry.returned then
				table.insert(toPublic, player) -- their state is stored already (this order's): forward it, no re-save
			else
				local saved, why = saveState(player, drain.n, drain.pv)
				if saved then
					drain.saved += 1
					table.insert(toLobby, player)
				else
					entry.done = true
					drain.stayed += 1
					drain.lastError = why
					active -= 1
					if entry.attempts > 1 then
						pcall(deps.send, player, Constants.CHANNEL_HOLD, "clear") -- an earlier try showed the screen
					end
					deps.warn(`[TypeTorch] soft shutdown: {player.UserId} stays here ({why})`)
				end
			end
		end
	end
	if #toLobby > 0 then
		if not drain.accessCode then
			local code, why = deps.reserveServer()
			if not code then
				code, why = deps.reserveServer() -- once more
			end
			drain.accessCode = code
			if not code then
				drain.lastError = `ReserveServer: {why}`
			end
		end
		if drain.accessCode then
			for _, player in toLobby do
				pcall(deps.send, player, Constants.CHANNEL_HOLD, "move")
			end
			local failedPlayers, why = teleportAll(toLobby, bounces, { n = drain.n, hop = 1 }, drain.accessCode)
			drain.moved += #toLobby - #failedPlayers
			drain.failed += #failedPlayers
			if #failedPlayers > 0 then
				drain.lastError = why
				for _, player in failedPlayers do
					pcall(deps.send, player, Constants.CHANNEL_HOLD, "clear")
				end
			end
		else
			drain.failed += #toLobby
			for _, player in toLobby do
				pcall(deps.send, player, Constants.CHANNEL_HOLD, "clear")
			end
		end
	end
	if #toPublic > 0 then
		local failedPlayers, why = teleportAll(toPublic, bounces, { n = drain.n }, nil)
		drain.moved += #toPublic - #failedPlayers
		drain.failed += #failedPlayers
		if #failedPlayers > 0 then
			drain.lastError = why
		end
	end
	deps.heartbeat()
	return active
end

local function runDrain()
	local jitter = math.random() * Constants.SS_JITTER
	deps.wait(jitter)
	drain.state = "notice"
	local notice = handler("notice")
	if notice then
		deps.spawn(pcall, notice, Constants.SS_NOTICE)
	end
	for _, player in deps.players() do
		pcall(deps.send, player, Constants.CHANNEL_NOTICE, Constants.SS_NOTICE_TEXT)
	end
	deps.heartbeat()
	deps.wait(Constants.SS_NOTICE)
	drain.state = "moving"
	local endsAt = deps.clock() + Constants.SS_WINDOW
	while true do
		local active = drainPass()
		if active == 0 and deps.clock() >= endsAt then
			break
		end
		if active == 0 and #deps.players() == 0 then
			break
		end
		deps.wait(1)
	end
	drain.state = if drain.stayed == 0 then "done" else "partial"
	deps.logEvent({ action = "soft_shutdown", n = drain.n, pv = drain.pv, by = drain.by, saved = drain.saved, moved = drain.moved, failed = drain.failed, stayed = drain.stayed, error = drain.lastError })
	if drain.stayed > 0 then
		deps.alert("warning", "soft_shutdown_partial", `soft shutdown: {drain.moved} moved, {drain.stayed} stayed on the old kernel ({drain.lastError or "teleports failed"})`)
	end
	deps.print(`[TypeTorch] soft shutdown: {drain.moved} player(s) moved, {drain.stayed} stayed`)
	deps.heartbeat()
end

-- An order from DEPLOY_TOPIC (already JSON-decoded). Returns what happened, for logs and tests.
function SoftShutdown.onOrder(data): string
	local ok, why = SoftShutdown.checkOrder(data)
	if not ok then
		deps.warn(`[TypeTorch] soft shutdown order ignored: {why}`)
		return "malformed"
	end
	if seen[data.n] then
		return "seen"
	end
	if deps.isStudio() then
		skipped = "studio"
		return "studio"
	end
	if data.pl ~= deps.placeId then
		return "other place" -- another place of the universe
	end
	local kind = deps.serverType()
	if kind ~= "public" then
		skipped = kind -- private (VIP) and reserved servers keep their players
		return "skipped"
	end
	if deps.placeVersion >= data.pv then
		skipped = "up to date"
		return "up to date"
	end
	if math.abs(deps.nowMs() - data.t) > Constants.SS_ORDER_MAX_AGE * 1000 then
		deps.warn(`[TypeTorch] soft shutdown order ignored: sent {math.floor(math.abs(deps.nowMs() - data.t) / 1000)} s from now`)
		return "old"
	end
	local verified, whyNot = deps.verify(data)
	if not verified then
		deps.warn(`[TypeTorch] soft shutdown order refused: {whyNot or "bad signature"}`)
		deps.logEvent({ action = "refused_soft_shutdown", n = data.n, by = data.by, why = whyNot })
		return "unsigned"
	end
	if not deps.isOwner(data.by) then
		deps.warn(`[TypeTorch] soft shutdown order ignored: {data.by} is not an owner`)
		return "not owner"
	end
	-- Marked only once verified, so a forged copy can't use up a real order's nonce.
	seen[data.n] = true
	if drain then
		return "draining"
	end
	drain = { n = data.n, pv = data.pv, by = data.by, state = "waiting", startedAt = deps.nowMs(), saved = 0, moved = 0, failed = 0, stayed = 0, entries = {} }
	deps.logEvent({ action = "soft_shutdown_start", n = data.n, pv = data.pv, by = data.by, from = deps.placeVersion })
	deps.print(`[TypeTorch] soft shutdown: this server (place version {deps.placeVersion}) moves its players to version {data.pv}`)
	deps.spawn(runDrain)
	return "draining"
end

-- LOBBY (reserved server) ---------------------------------------------------------------------------------------------

local function runLobby()
	while true do
		local wait = (lobby.firstAt or deps.clock()) + Constants.SS_LOBBY_WAIT - deps.clock()
		if wait > 0 then
			deps.wait(wait)
		end
		local now = deps.clock()
		local byNonce = {}
		local remaining = 0
		for player, entry in lobby.pending do
			if not present(player) then
				lobby.pending[player] = nil
			elseif entry.attempts >= Constants.TELEPORT_TRIES and now - entry.at >= Constants.SS_RETRY then
				-- Can't get out (the last try had its full SS_RETRY to land): plays on here, with their state.
				lobby.pending[player] = nil
				lobby.stayed += 1
				pcall(deps.send, player, Constants.CHANNEL_HOLD, "clear")
				deps.spawn(claimState, player, entry.n)
			else
				remaining += 1
				if now - entry.at >= Constants.SS_RETRY then
					entry.attempts += 1
					entry.at = now
					byNonce[entry.n] = byNonce[entry.n] or { list = {}, bounces = {} }
					table.insert(byNonce[entry.n].list, player)
					byNonce[entry.n].bounces[player] = entry.bounce
				end
			end
		end
		for n, group in byNonce do
			local failedPlayers, why = teleportAll(group.list, group.bounces, { n = n }, nil)
			lobby.moved += #group.list - #failedPlayers
			lobby.failed += #failedPlayers
			if #failedPlayers > 0 then
				deps.warn(`[TypeTorch] soft shutdown lobby: {#failedPlayers} teleport(s) failed: {why}`)
			end
		end
		if remaining == 0 then
			break
		end
		deps.wait(1)
	end
	lobby.running = false
end

-- PLAYERS -------------------------------------------------------------------------------------------------------------

function SoftShutdown.onPlayerAdded(player)
	local bounce, ss = arrivalOf(player)
	if ss and ss.hop and deps.serverType() == "reserved" and not deps.isStudio() then
		-- The lobby: hold, then on to the public pool.
		pcall(deps.send, player, Constants.CHANNEL_HOLD, "move")
		-- The lobby hop doesn't count as a bounce (the whole move costs one): Fallback's guard keeps its margin.
		lobby.pending[player] = { n = ss.n, bounce = math.max(bounce - 1, 0), attempts = 0, at = -math.huge }
		lobby.firstAt = lobby.firstAt or deps.clock()
		if not lobby.running then
			lobby.running = true
			deps.spawn(runLobby)
		end
		return "lobby"
	end
	if drain then
		-- Joined a draining server: the drain pass picks them up (forwarded if they came through this order's lobby; their
		-- stored state stays for the server they end up on). Moved by ANOTHER order: their state is claimed here first (the
		-- drain saves them only once it reached the game), else this drain's save would overwrite it.
		if ss and ss.n ~= drain.n then
			claiming[player] = true -- before the spawn: a drain pass can't slip in between
			deps.spawn(claimTracked, player, ss.n)
		end
		if drain.state == "waiting" or drain.state == "notice" then
			pcall(deps.send, player, Constants.CHANNEL_NOTICE, Constants.SS_NOTICE_TEXT)
		elseif drain.state == "done" or drain.state == "partial" then
			-- After the drain: one more pass for this joiner.
			drain.state = "moving"
			deps.spawn(function()
				-- + SS_RESTORE_WAIT: a joiner moved by another order may wait that long for their restore before the save.
				local endsAt = deps.clock() + Constants.SS_WINDOW + Constants.SS_RESTORE_WAIT
				while drainPass() > 0 and deps.clock() < endsAt do
					deps.wait(1)
				end
				drain.state = if drain.stayed == 0 then "done" else "partial"
			end)
		end
		return "draining"
	end
	if ss then
		claiming[player] = true
		deps.spawn(claimTracked, player, ss.n)
		return "claim"
	end
	return "none"
end

function SoftShutdown.onPlayerRemoving(player)
	if arrivals.pending[player] then
		arrivals.pending[player] = nil
		arrivals.dropped += 1
	end
	lobby.pending[player] = nil
	if drain then
		drain.entries[player] = nil
	end
end

-- The running generation registered (or replaced) its handlers: deliver held restores; drop expired ones.
function SoftShutdown.handlersChanged()
	local now = deps.clock()
	for player, held in arrivals.pending do
		if not present(player) or now - held.at > Constants.SS_RESTORE_WAIT then
			arrivals.pending[player] = nil
			arrivals.dropped += 1
		else
			deliver(player, held.value)
		end
	end
end

-- status().softShutdown and the heartbeat's `ss` (nil when nothing happened here).
function SoftShutdown.status()
	local lobbyUsed = lobby.firstAt ~= nil
	local arrived = arrivals.claimed + arrivals.missing + arrivals.stale + arrivals.errors > 0
	if not drain and not lobbyUsed and not arrived and not skipped then
		return nil
	end
	return {
		drain = summary(),
		lobby = if lobbyUsed then { moved = lobby.moved, failed = lobby.failed, stayed = lobby.stayed } else nil,
		arrivals = if arrived then { claimed = arrivals.claimed, restored = arrivals.restored, missing = arrivals.missing, stale = arrivals.stale, errors = arrivals.errors, dropped = arrivals.dropped } else nil,
		skipped = skipped,
	}
end

-- The fleet heartbeat's `ss` (short; only while a drain ran here).
function SoftShutdown.heartbeat()
	return summary()
end

-- Tests only.
function SoftShutdown._reset()
	drain = nil
	seen = {}
	lobby = { pending = {}, running = false, firstAt = nil, moved = 0, failed = 0, stayed = 0 }
	arrivals = { claimed = 0, restored = 0, missing = 0, stale = 0, dropped = 0, errors = 0, pending = {} }
	skipped = nil
	table.clear(claiming)
end

return SoftShutdown
