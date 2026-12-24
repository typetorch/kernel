--!nonstrict
-- 0.5.13 TWIN (plans/41, cli twin.ts): a snapshot of a live server's state, restored into a Team Test server running the
-- same build, so a prod bug can be replayed on demand.
--
-- What a snapshot holds ("parts", each one value):
--   persist:<key>  each persist store entry (api:persist), except the kernel's own (`remoteClaude`, `__typetorch*`)
--   hook:<name>    what each game module's twin snapshot function returned (framework TypeTorch.twin, api:onTwin)
-- plus `meta` (the source's JobId, place version, kernel, branch, build, time, player count) and `notes` (what was
-- dropped or changed, and why). Instances, functions and threads can't be serialized: they are dropped with a note.
--
-- Encoding: each part is cleaned (below), serialized with SerializationService:SerializeValue (Binary) and compressed
-- with zstd on its own, so one big value can't sink the rest and a part over the 4 MiB value limit is skipped with a
-- note. The container: "TTW1", u32 LE header length, the header (JSON: { v, meta, parts = [{ name, size, raw }],
-- notes }), then the compressed parts back to back. The CLI reads the header only; parts are opaque to it.
--
-- Cleaning (`Twin.clean`) applies SerializeValue's lossy rules up front, so what the twin gets is what the report says:
--   * a table with t[1] ~= nil is an array: only t[1..n] (up to the first nil) are kept; other keys are dropped (noted)
--   * number keys become strings (noted once per table), boolean and other non-string keys are dropped (noted)
--   * metatables are dropped (noted), cycles and repeats of a table are cut (noted), depth is capped at 90
--   * every string (values and keys) holding one of the kernel's secrets becomes "<redacted>" (noted)
--   * at most 250,000 entries in all (an error past that)
--
-- This module is pure: the kernel passes `codec` (SerializationService, EncodingService, HttpService); Lune tests pass
-- fakes (scripts/test-twin.luau).

local Twin = {}

Twin.FORMAT = "TTW1"
Twin.VERSION = 1
Twin.PART_LIMIT = 4 * 1024 * 1024 -- SerializeValue's per-value limit (strings, buffers, keys)
Twin.TOTAL_LIMIT = 24 * 1024 * 1024 -- the whole container (compressed): about 8 Game Server tasks each way
Twin.MAX_ENTRIES = 250000
Twin.MAX_DEPTH = 90
Twin.MAX_NOTES = 200 -- per cleaned value
Twin.MAX_HEADER_NOTES = 1000 -- in all (at most ~500 KB of header)
Twin.CHUNK = 1024 * 1024 -- base64 characters per box reply / request (attributes carry 3 MB, checked live)
Twin.HOLD_SECONDS = 10 * 60 -- a capture stays readable this long, then it is dropped
Twin.REDACTED = "<redacted>"

-- The persist keys never captured: the kernel's own (remote-claude's tokens, the rehearsal's scratch key) and the
-- framework's dev tools (`typetorch/admin` holds the admin panel's own code, `typetorch/devtools`, ...).
function Twin.skipPersistKey(key: any): boolean
	return typeof(key) ~= "string"
		or key == "remoteClaude"
		or string.sub(key, 1, 11) == "__typetorch"
		or string.sub(key, 1, 10) == "typetorch/"
end

local KEEP_TYPES = {
	["nil"] = true,
	boolean = true,
	number = true,
	buffer = true,
	vector = true,
	Vector3 = true,
	Vector2 = true,
	Vector3int16 = true,
	Vector2int16 = true,
	CFrame = true,
	Color3 = true,
	BrickColor = true,
	UDim = true,
	UDim2 = true,
	Rect = true,
	NumberRange = true,
	NumberSequence = true,
	ColorSequence = true,
	EnumItem = true,
	Font = true,
	DateTime = true,
}

local function containsSecret(text: string, secrets: { string }): boolean
	for _, secret in secrets do
		if #secret >= 8 and string.find(text, secret, 1, true) then
			return true
		end
	end
	return false
end

-- `text` with every secret (8+ characters) replaced by REDACTED, and at most `limit` characters (game-made text: notes,
-- hook errors, part names). Plain find, no patterns.
function Twin.redactText(text: any, secrets: { string }?, limit: number?): string
	local okText, out = pcall(tostring, text) -- a game __tostring may throw
	if not okText then
		return "(text that can't be shown)"
	end
	-- Longest first: a secret that holds another one is replaced whole. Clip first (to the limit plus the longest
	-- secret, so a secret across the cut is still found): a huge note costs little.
	local sorted = table.clone(secrets or {})
	table.sort(sorted, function(a, b)
		return #a > #b
	end)
	if limit and sorted[1] and #out > limit + #sorted[1] then
		out = string.sub(out, 1, limit + #sorted[1])
	end
	for _, secret in sorted do
		if #secret >= 8 then
			local parts = {}
			local from = 1
			while true do
				local first, last = string.find(out, secret, from, true)
				if not first then
					break
				end
				table.insert(parts, string.sub(out, from, first - 1))
				table.insert(parts, Twin.REDACTED)
				from = last + 1
			end
			if #parts > 0 then
				table.insert(parts, string.sub(out, from))
				out = table.concat(parts)
			end
		end
	end
	if limit and #out > limit then
		out = string.sub(out, 1, limit) .. "..."
	end
	return out
end

-- (clean value, notes). `secrets`: strings at least 8 characters long that must never leave the server. Errors past
-- MAX_ENTRIES. `path` names the value in notes.
function Twin.clean(value: any, secrets: { string }?, path: string?): (any, { string })
	local notes: { string } = {}
	local seen: { [any]: boolean } = {}
	local entries = 0
	secrets = secrets or {}
	local function note(text: string)
		if #notes < Twin.MAX_NOTES then
			table.insert(notes, text)
		elseif #notes == Twin.MAX_NOTES then
			table.insert(notes, "(more notes cut)")
		end
	end
	local function walk(v: any, at: string, depth: number): (boolean, any)
		entries += 1
		if entries > Twin.MAX_ENTRIES then
			error(`twin: more than {Twin.MAX_ENTRIES} entries (at {at})`, 0)
		end
		local kind = typeof(v)
		if kind == "string" then
			if containsSecret(v, secrets :: { string }) then
				note(`{at}: a secret, redacted`)
				return true, Twin.REDACTED
			end
			return true, v
		elseif kind == "buffer" then
			if containsSecret(buffer.tostring(v), secrets :: { string }) then
				note(`{at}: a buffer holding a secret, redacted`)
				return true, buffer.fromstring(Twin.REDACTED)
			end
			-- a copy: the encoder yields between parts, and the game may write to its buffer meanwhile
			local copy = buffer.create(buffer.len(v))
			buffer.copy(copy, 0, v)
			return true, copy
		elseif KEEP_TYPES[kind] then
			return true, v
		elseif kind == "Instance" then
			note(`{at}: an Instance ({v.ClassName}), dropped`)
			return false, nil
		elseif kind ~= "table" then
			note(`{at}: a {kind}, dropped`)
			return false, nil
		end
		if seen[v] then
			note(`{at}: a cycle, cut`)
			return false, nil
		end
		if depth >= Twin.MAX_DEPTH then
			note(`{at}: deeper than {Twin.MAX_DEPTH}, cut`)
			return false, nil
		end
		seen[v] = true
		if getmetatable(v) ~= nil then
			note(`{at}: metatable dropped`)
		end
		local out = {}
		if rawget(v, 1) ~= nil then
			local n = 0
			while rawget(v, n + 1) ~= nil do
				n += 1
			end
			local extra = 0
			for key in next, v do
				if not (typeof(key) == "number" and key >= 1 and key <= n and key % 1 == 0) then
					extra += 1
				end
			end
			if extra > 0 then
				note(`{at}: array with {extra} other keys (holes or a mixed table), only [1..{n}] kept`)
			end
			-- Dropped items would leave holes (and SerializeValue would cut there): keep the array dense.
			for index = 1, n do
				local keep, inner = walk(rawget(v, index), `{at}[{index}]`, depth + 1)
				if keep then
					table.insert(out, inner)
				end
			end
		else
			local numbered = false
			for key, inner in next, v do
				local keyKind = typeof(key)
				local name: string? = nil
				if keyKind == "string" then
					name = key
				elseif keyKind == "number" then
					name = tostring(key)
					numbered = true
				else
					note(`{at}: a {keyKind} key dropped`)
				end
				if name then
					local label = name
					if containsSecret(name, secrets :: { string }) then
						note(`{at}: a key holding a secret, redacted`)
						name = Twin.REDACTED
						label = Twin.REDACTED
					end
					local keep, cleaned = walk(inner, `{at}.{label}`, depth + 1)
					if keep then
						out[name] = cleaned
					end
				end
			end
			if numbered then
				note(`{at}: number keys became strings`)
			end
		end
		seen[v] = nil
		return true, out
	end
	local keep, cleaned = walk(value, path or "value", 0)
	return if keep then cleaned else nil, notes
end

-- Codec (the kernel's real one, or a test fake):
--   serialize(value) -> buffer, deserialize(buffer) -> value, compress(buffer) -> buffer, decompress(buffer) -> buffer,
--   encode(table) -> JSON text, decode(text) -> table, base64(buffer) -> string, unbase64(string) -> buffer,
--   sha256(buffer) -> lowercase hex.

-- parts: { { name, value } } in order. meta: a JSON-able table. Returns (container buffer, header).
function Twin.encode(parts: { any }, meta: any, notes: { string }, codec, secrets: { string }?): (buffer, any)
	local header = { v = Twin.VERSION, meta = meta, parts = {}, notes = table.clone(notes) }
	local blobs: { buffer } = {}
	local total = 0
	for index, part in parts do
		if index > 1 and codec.yield then
			codec.yield() -- the parts are cleaned copies, so the server can run between them
		end
		local ok, raw = pcall(codec.serialize, part.value)
		if not ok then
			table.insert(header.notes, `{part.name}: not serializable ({tostring(raw)}), skipped`)
		elseif buffer.len(raw) > Twin.PART_LIMIT then
			table.insert(header.notes, `{part.name}: {buffer.len(raw)} bytes serialized, over the {Twin.PART_LIMIT} byte limit, skipped`)
		else
			local packed = codec.compress(raw)
			total += buffer.len(packed)
			if total > Twin.TOTAL_LIMIT then
				error(`twin: the snapshot is over {Twin.TOTAL_LIMIT} bytes compressed (at {part.name})`, 0)
			end
			table.insert(header.parts, { name = part.name, size = buffer.len(packed), raw = buffer.len(raw) })
			table.insert(blobs, packed)
		end
	end
	-- Notes quote game-made text (errors, key names): no secret leaves in them either.
	if #header.notes > Twin.MAX_HEADER_NOTES then
		local cut = #header.notes - Twin.MAX_HEADER_NOTES
		header.notes = table.move(header.notes, 1, Twin.MAX_HEADER_NOTES, 1, {})
		table.insert(header.notes, `({cut} more notes cut)`)
	end
	for index, text in header.notes do
		header.notes[index] = Twin.redactText(text, secrets, 500)
	end
	local headerText = codec.encode(header)
	local out = buffer.create(4 + 4 + #headerText + total)
	buffer.writestring(out, 0, Twin.FORMAT)
	buffer.writeu32(out, 4, #headerText)
	buffer.writestring(out, 8, headerText)
	local offset = 8 + #headerText
	for _, blob in blobs do
		buffer.copy(out, offset, blob)
		offset += buffer.len(blob)
	end
	return out, header
end

-- The header of a container, or nil and why.
function Twin.header(container: buffer, codec): (any, string?, number?)
	if buffer.len(container) < 8 or buffer.readstring(container, 0, 4) ~= Twin.FORMAT then
		return nil, "not a twin snapshot (no TTW1 mark)"
	end
	local length = buffer.readu32(container, 4)
	if 8 + length > buffer.len(container) then
		return nil, "the snapshot is cut short (header)"
	end
	local ok, header = pcall(codec.decode, buffer.readstring(container, 8, length))
	if not ok or typeof(header) ~= "table" or header.v ~= Twin.VERSION or typeof(header.parts) ~= "table" then
		return nil, "the snapshot header is unreadable or another version"
	end
	return header, nil, 8 + length
end

-- { [name] = value } and the header, or nil and why. Every part must decode.
function Twin.decode(container: buffer, codec): (any, any)
	local header, why, offset = Twin.header(container, codec)
	if not header then
		return nil, why
	end
	local values = {}
	local at = offset :: number
	for _, part in header.parts do
		if typeof(part) ~= "table" or typeof(part.name) ~= "string" or typeof(part.size) ~= "number" or part.size < 0 then
			return nil, "a part entry is malformed"
		end
		if at + part.size > buffer.len(container) then
			return nil, `the snapshot is cut short (part {part.name})`
		end
		local blob = buffer.create(part.size)
		buffer.copy(blob, 0, container, at, part.size)
		at += part.size
		local ok, value = pcall(function()
			return codec.deserialize(codec.decompress(blob))
		end)
		if not ok then
			return nil, `part {part.name} doesn't decode: {tostring(value)}`
		end
		values[part.name] = value
	end
	if at ~= buffer.len(container) then
		return nil, "the snapshot has trailing bytes"
	end
	return values, header
end

-- Captures on the source server, readable in chunks until read in full or HOLD_SECONDS pass. One at a time.
local held = nil -- { id, text (base64), at }

function Twin.hold(id: string, container: buffer, codec, now: number)
	held = { id = id, text = codec.base64(container), at = now, size = buffer.len(container), hash = codec.sha256(container) }
	return { id = id, size = held.size, length = #held.text, hash = held.hash, chunk = Twin.CHUNK }
end

-- Drops capture `id` if it is still held (the kernel calls this HOLD_SECONDS after the capture: an unread capture
-- doesn't stay on the server until it shuts down).
function Twin.expire(id: string)
	if held and held.id == id then
		held = nil
	end
end

-- The next chunk of capture `id` from `offset` (0-based, in base64 characters). Drops the capture after its last chunk.
function Twin.read(id: any, offset: any, now: number)
	if held and now - held.at > Twin.HOLD_SECONDS then
		held = nil
	end
	if not held or held.id ~= id then
		return { ok = false, error = "no such capture on this server (expired, read already or never made)" }
	end
	if typeof(offset) ~= "number" or offset < 0 or offset % 1 ~= 0 or offset > #held.text then
		return { ok = false, error = "bad offset" }
	end
	local data = string.sub(held.text, offset + 1, offset + Twin.CHUNK)
	local nextOffset = offset + #data
	local done = nextOffset >= #held.text
	if done then
		held = nil
	end
	return { ok = true, data = data, next = nextOffset, done = done }
end

function Twin.dropHeld()
	held = nil
end

-- Uploads on the twin: chunks in order, bound to the restore ticket's size and hash.
function Twin.newUpload(length: number, hash: string)
	return { length = length, hash = hash, pieces = {}, have = 0 }
end

function Twin.put(upload, offset: any, data: any)
	if typeof(offset) ~= "number" or offset ~= upload.have then
		return { ok = false, error = `expected offset {upload.have}` }
	end
	if typeof(data) ~= "string" or #data == 0 or #data > Twin.CHUNK or upload.have + #data > upload.length then
		return { ok = false, error = "bad chunk" }
	end
	table.insert(upload.pieces, data)
	upload.have += #data
	return { ok = true, have = upload.have, done = upload.have == upload.length }
end

-- The uploaded container, or nil and why (incomplete, or not the hash the ticket names).
function Twin.finish(upload, codec): (buffer?, string?)
	if upload.have ~= upload.length then
		return nil, `incomplete upload ({upload.have} of {upload.length})`
	end
	local ok, container = pcall(codec.unbase64, table.concat(upload.pieces))
	if not ok or typeof(container) ~= "buffer" then
		return nil, "the upload is not base64"
	end
	if codec.sha256(container) ~= upload.hash then
		return nil, "the upload's hash is not the one the ticket names"
	end
	return container, nil
end

function Twin._reset()
	held = nil
end

return Twin
