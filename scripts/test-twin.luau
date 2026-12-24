-- Twin.luau specs: `lune run scripts/test-twin.luau` (from kernel/).
-- The codec uses Lune's real zstd and SHA-256; SerializeValue itself is engine-only, so `serialize` here stores a deep
-- copy and hands out its id as the "bytes" (Roblox datatypes survive by reference). Twin.clean already applies
-- SerializeValue's lossy rules, which is what these tests pin down; the engine round trip is checked live (plans/41).

local serde = require("@lune/serde")
local roblox = require("@lune/roblox")
local process = require("@lune/process")

local Twin = require("../src/server/Twin")

local passed, failed = 0, 0
local function check(name: string, ok: any)
	if ok then
		passed += 1
	else
		failed += 1
		print(`FAIL  {name}`)
	end
end

local function hasNote(notes, pattern: string): boolean
	for _, text in notes do
		if string.find(text, pattern, 1, true) then
			return true
		end
	end
	return false
end

-- Base64 (RFC 4648) for the fake codec.
local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64(data: string): string
	local out = {}
	for i = 1, #data, 3 do
		local a, b, c = string.byte(data, i, i + 2)
		local n = a * 65536 + (b or 0) * 256 + (c or 0)
		local chars = {}
		for k = 3, 0, -1 do
			local index = bit32.band(bit32.rshift(n, k * 6), 63)
			table.insert(chars, string.sub(ALPHABET, index + 1, index + 1))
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
local function unb64(text: string): string
	assert(#text % 4 == 0 and not string.find(text, "[^%w%+/=]"), "not base64")
	local out = {}
	for i = 1, #text, 4 do
		local n, pad = 0, 0
		for k = 0, 3 do
			local char = string.sub(text, i + k, i + k)
			local value = if char == "=" then 0 else (string.find(ALPHABET, char, 1, true) :: number) - 1
			if char == "=" then
				pad += 1
			end
			n = n * 64 + value
		end
		local bytes = string.char(bit32.rshift(n, 16), bit32.band(bit32.rshift(n, 8), 255), bit32.band(n, 255))
		table.insert(out, string.sub(bytes, 1, 3 - pad))
	end
	return table.concat(out)
end
check("base64 helper round trip", unb64(b64("hi\0there!")) == "hi\0there!")

local store = {}
local function deepCopy(value)
	if typeof(value) ~= "table" then
		return value
	end
	local out = {}
	for key, inner in value do
		out[key] = deepCopy(inner)
	end
	return out
end
local codec = {
	serialize = function(value)
		if typeof(value) == "table" and value.__huge then
			return buffer.create(Twin.PART_LIMIT + 1)
		end
		if typeof(value) == "table" and value.__boom then
			error("value contains a type that cannot be serialized")
		end
		table.insert(store, deepCopy(value))
		return buffer.fromstring(string.format("%08d", #store) .. string.rep("x", 200))
	end,
	deserialize = function(data)
		return deepCopy(store[tonumber(buffer.readstring(data, 0, 8))])
	end,
	compress = function(data)
		return buffer.fromstring(serde.compress("zstd", buffer.tostring(data)))
	end,
	decompress = function(data)
		return buffer.fromstring(serde.decompress("zstd", buffer.tostring(data)))
	end,
	encode = function(value)
		return serde.encode("json", value)
	end,
	decode = function(text)
		return serde.decode("json", text)
	end,
	base64 = function(data)
		return b64(buffer.tostring(data))
	end,
	unbase64 = function(text)
		return buffer.fromstring(unb64(text))
	end,
	sha256 = function(data)
		return serde.hash("sha256", buffer.tostring(data))
	end,
}

-- clean: lossy rules ---------------------------------------------------------------------------------------------------
do
	local v3 = roblox.Vector3.new(1, 2, 3)
	local cf = roblox.CFrame.new(4, 5, 6)
	local value, notes = Twin.clean({ pos = v3, cf = cf, n = 5, s = "hi", flag = true, buf = buffer.fromstring("ab") })
	check("datatypes kept", value.pos == v3 and value.cf == cf and value.n == 5 and value.s == "hi" and value.flag == true)
	check("buffers kept", typeof(value.buf) == "buffer")
	check("no notes for plain data", #notes == 0)

	value, notes = Twin.clean({ 1, 2, 3, x = 5 })
	check("mixed table: array part kept", #value == 3 and value.x == nil)
	check("mixed table: noted", hasNote(notes, "only [1..3] kept"))

	value, notes = Twin.clean({ 1, 2, nil, 4 })
	check("array with a hole: cut at the hole", #value == 2)
	check("array with a hole: noted", hasNote(notes, "other keys"))

	value, notes = Twin.clean({ [5] = "five", [2.5] = "x", name = "n" })
	check("number keys become strings", value["5"] == "five" and value["2.5"] == "x" and value.name == "n")
	check("number keys noted", hasNote(notes, "number keys became strings"))

	value, notes = Twin.clean({ [true] = 1, ok = 2 })
	check("boolean keys dropped", value.ok == 2 and value["true"] == nil)
	check("boolean keys noted", hasNote(notes, "a boolean key dropped"))

	value, notes = Twin.clean({ part = roblox.Instance.new("Part"), fn = function() end, keep = 1 })
	check("Instances and functions dropped", value.part == nil and value.fn == nil and value.keep == 1)
	check("Instance noted with its class", hasNote(notes, "an Instance (Part)"))
	check("function noted", hasNote(notes, "a function, dropped"))

	value, notes = Twin.clean({ roblox.Instance.new("Folder"), "b" })
	check("an array keeps dense when an item is dropped", #value == 1 and value[1] == "b")

	local cyclic = { name = "a" }
	cyclic.self = cyclic
	value, notes = Twin.clean(cyclic)
	check("cycles cut", value.name == "a" and value.self == nil)
	check("cycles noted", hasNote(notes, "cycle"))

	local shared = { 1 }
	value = Twin.clean({ a = shared, b = shared })
	check("a table shared twice is kept twice (no cycle)", value.a ~= nil and value.b ~= nil)

	value, notes = Twin.clean(setmetatable({ hp = 10 }, { __index = function() end }))
	check("metatable dropped, data kept", value.hp == 10 and getmetatable(value) == nil)
	check("metatable noted", hasNote(notes, "metatable dropped"))

	local deep = {}
	local at = deep
	for _ = 1, 120 do
		at.next = {}
		at = at.next
	end
	value, notes = Twin.clean(deep)
	check("depth capped", hasNote(notes, `deeper than {Twin.MAX_DEPTH}`))

	local big = table.create(Twin.MAX_ENTRIES + 1, 1)
	local ok, err = pcall(Twin.clean, big)
	check("entry cap errors", not ok and string.find(tostring(err), "entries", 1, true) ~= nil)

	local many = {}
	for i = 1, Twin.MAX_NOTES + 50 do
		many[i] = function() end
	end
	_, notes = Twin.clean({ list = many })
	check("notes capped", #notes == Twin.MAX_NOTES + 1 and notes[#notes] == "(more notes cut)")
end

-- clean: secrets -------------------------------------------------------------------------------------------------------
do
	local secret = "sk-backend-0123456789"
	local value, notes = Twin.clean({
		token = secret,
		inside = `Bearer {secret}`,
		[secret] = "keyed",
		short = "abc",
		list = { secret, "fine" },
	}, { secret, "tiny" })
	check("a secret value redacted", value.token == Twin.REDACTED)
	check("a string containing a secret redacted", value.inside == Twin.REDACTED)
	check("a key holding a secret redacted", value[Twin.REDACTED] == "keyed" and value[secret] == nil)
	check("a secret in an array redacted", value.list[1] == Twin.REDACTED and value.list[2] == "fine")
	check("secrets under 8 characters ignored", value.short == "abc")
	check("secrets noted without the secret", hasNote(notes, "a secret, redacted") and not hasNote(notes, secret))
end

-- persist keys -------------------------------------------------------------------------------------------------------
check("remoteClaude never captured", Twin.skipPersistKey("remoteClaude"))
check("kernel keys never captured", Twin.skipPersistKey("__typetorchRehearsal"))
check("redactText replaces every secret occurrence and clips", Twin.redactText("a SECRET-12345 b SECRET-12345", { "SECRET-12345" }) == "a <redacted> b <redacted>" and Twin.redactText(string.rep("x", 20), {}, 5) == "xxxxx...")
check("redactText: a secret that holds another is replaced whole (longest first)", Twin.redactText("t=LONG-SECRET-12345-TAIL", { "SECRET-12345", "LONG-SECRET-12345-TAIL" }) == "t=<redacted>")
check("redactText: a secret across the clip is still caught", Twin.redactText("abcSECRET-12345", { "SECRET-12345" }, 5) == "abc<r...")
check("redactText: a __tostring that throws doesn't break it", Twin.redactText(setmetatable({}, { __tostring = function() error("no") end })) == "(text that can't be shown)")
check("redactText ignores short secrets (under 8 characters)", Twin.redactText("abc", { "abc" }) == "abc")
do
	local cleaned, cleanNotes = Twin.clean({ b = buffer.fromstring("key=SECRET-12345;") }, { "SECRET-12345" })
	check("a buffer holding a secret is redacted (noted)", buffer.tostring(cleaned.b) == Twin.REDACTED and #cleanNotes == 1)
end
check("framework dev-tool keys never captured (typetorch/admin holds the admin code)", Twin.skipPersistKey("typetorch/admin") and Twin.skipPersistKey("typetorch/devtools"))
do
	local source = buffer.fromstring("abc")
	local cleaned = Twin.clean({ b = source })
	buffer.writestring(source, 0, "xyz")
	check("a buffer is copied, so a later write by the game doesn't change the snapshot", buffer.tostring(cleaned.b) == "abc")
end
check("game keys captured", not Twin.skipPersistKey("rounds") and not Twin.skipPersistKey("cooldowns.v2"))

-- encode / decode --------------------------------------------------------------------------------------------------
do
	local v3 = roblox.Vector3.new(7, 8, 9)
	local parts = {
		{ name = "persist:rounds", value = { round = 3, pos = v3 } },
		{ name = "hook:Mobs", value = { { hp = 5 }, { hp = 7 } } },
		{ name = "persist:huge", value = { __huge = true } },
		{ name = "persist:boom", value = { __boom = true } },
	}
	local meta = { jobId = "job-1", placeVersion = 49, assetId = "134192491895548" }
	local container, header = Twin.encode(parts, meta, { "a note" }, codec)
	check("header lists the parts that fit", #header.parts == 2 and header.parts[1].name == "persist:rounds")
	check("an over-limit part skipped with a note", hasNote(header.notes, "persist:huge") and hasNote(header.notes, "over the"))
	check("a part that can't serialize skipped with a note", hasNote(header.notes, "persist:boom: not serializable"))
	check("notes carried", header.notes[1] == "a note")
	check("container starts with TTW1", buffer.readstring(container, 0, 4) == "TTW1")

	local values, back = Twin.decode(container, codec)
	check("decode: header meta", back and back.meta.jobId == "job-1" and back.meta.assetId == "134192491895548")
	check("decode: values", values and values["persist:rounds"].round == 3 and values["persist:rounds"].pos == v3)
	check("decode: arrays", values and values["hook:Mobs"][2].hp == 7)

	local bad = buffer.create(buffer.len(container))
	buffer.copy(bad, 0, container)
	buffer.writestring(bad, 0, "XXXX")
	check("decode refuses another mark", Twin.decode(bad, codec) == nil)
	local cut = buffer.create(buffer.len(container) - 5)
	buffer.copy(cut, 0, container, 0, buffer.len(cut))
	local none, why = Twin.decode(cut, codec)
	check("decode refuses a cut container", none == nil and string.find(why, "cut short", 1, true) ~= nil)
	local longer = buffer.create(buffer.len(container) + 1)
	buffer.copy(longer, 0, container)
	check("decode refuses trailing bytes", Twin.decode(longer, codec) == nil)

	local total = Twin.TOTAL_LIMIT
	Twin.TOTAL_LIMIT = 10
	local ok, err = pcall(Twin.encode, parts, meta, {}, codec)
	Twin.TOTAL_LIMIT = total
	check("the total limit errors", not ok and string.find(tostring(err), "compressed", 1, true) ~= nil)
end

-- capture chunks ---------------------------------------------------------------------------------------------------
do
	Twin._reset()
	local container = Twin.encode({ { name = "persist:a", value = { text = string.rep("z", 5000) } } }, { jobId = "j" }, {}, codec)
	local chunk = Twin.CHUNK
	Twin.CHUNK = 100
	local info = Twin.hold("cap-1", container, codec, 0)
	check("hold: size and hash", info.size == buffer.len(container) and info.hash == codec.sha256(container))
	check("read: wrong id refused", not Twin.read("cap-2", 0, 1).ok)
	check("read: bad offset refused", not Twin.read("cap-1", 7.5, 1).ok and not Twin.read("cap-1", -1, 1).ok)
	local pieces, offset, rounds = {}, 0, 0
	while true do
		local answer = Twin.read("cap-1", offset, 1)
		assert(answer.ok, answer.error)
		table.insert(pieces, answer.data)
		offset = answer.next
		rounds += 1
		if answer.done then
			break
		end
	end
	check("read: chunks of CHUNK", rounds == math.ceil(info.length / 100))
	check("read: the chunks rebuild the container", buffer.tostring(codec.unbase64(table.concat(pieces))) == buffer.tostring(container))
	check("read: dropped after the last chunk", not Twin.read("cap-1", 0, 2).ok)
	Twin.hold("cap-3", container, codec, 0)
	check("read: expired after HOLD_SECONDS", not Twin.read("cap-3", 0, Twin.HOLD_SECONDS + 1).ok)
	Twin.hold("cap-4", container, codec, 0)
	Twin.expire("cap-other")
	check("expire: another id leaves the capture", Twin.read("cap-4", 0, 1).ok)
	Twin.expire("cap-4")
	check("expire: the capture is gone, unread", not Twin.read("cap-4", 0, 1).ok)
	local _, redactedHeader = Twin.encode({}, { jobId = "j" }, { "hook:X: its snapshot failed (token SECRET-12345)" }, codec, { "SECRET-12345" })
	local many = table.create(Twin.MAX_HEADER_NOTES + 5, "a note")
	local _, cappedHeader = Twin.encode({}, { jobId = "j" }, many, codec)
	check("encode: the notes are capped in all", #cappedHeader.notes == Twin.MAX_HEADER_NOTES + 1 and cappedHeader.notes[#cappedHeader.notes] == "(5 more notes cut)")
	check("encode: notes are redacted", redactedHeader.notes[1] == "hook:X: its snapshot failed (token <redacted>)")
	Twin.CHUNK = chunk
end

-- uploads ------------------------------------------------------------------------------------------------------------
do
	local container = Twin.encode({ { name = "persist:a", value = { 1, 2 } } }, { jobId = "j" }, {}, codec)
	local text = codec.base64(container)
	local upload = Twin.newUpload(#text, codec.sha256(container))
	check("put: out of order refused", not Twin.put(upload, 5, string.sub(text, 6, 10)).ok)
	check("put: empty refused", not Twin.put(upload, 0, "").ok)
	check("put: past the length refused", not Twin.put(upload, 0, text .. "AAAA").ok)
	local half = math.floor(#text / 2)
	check("put: first half", Twin.put(upload, 0, string.sub(text, 1, half)).ok)
	local none, why = Twin.finish(upload, codec)
	check("finish: incomplete refused", none == nil and string.find(why, "incomplete", 1, true) ~= nil)
	local last = Twin.put(upload, half, string.sub(text, half + 1))
	check("put: last half says done", last.ok and last.done)
	local back = Twin.finish(upload, codec)
	check("finish: the container", back ~= nil and buffer.tostring(back) == buffer.tostring(container))

	local wrong = Twin.newUpload(#text, string.rep("0", 64))
	Twin.put(wrong, 0, text)
	none, why = Twin.finish(wrong, codec)
	check("finish: another hash refused", none == nil and string.find(why, "hash", 1, true) ~= nil)
end

print(`{passed} passed, {failed} failed`)
process.exit(if failed == 0 then 0 else 1)
