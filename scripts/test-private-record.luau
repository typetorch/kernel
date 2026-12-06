-- Private record MACs (audit S2.1; Signing.luau "Private records"): `lune run scripts/test-private-record.luau`.
-- HMAC-SHA256 against RFC 4231 vectors and Lune's own serde.hmac (an independent implementation), the canonical
-- encoding, the key states and Signing.checkPrivateRecord. The boot behaviour is in smoke-kernel.luau --private-mac.

local serde = require("@lune/serde")
local process = require("@lune/process")
local Signing = require("../src/server/Signing")

local failures, passes = 0, 0
local function check(name: string, condition: any)
	if condition then
		passes += 1
		print(`ok    {name}`)
	else
		failures += 1
		print(`FAIL  {name}`)
	end
end

local function fromHex(text: string): buffer
	local bytes = buffer.create(#text // 2)
	for index = 0, #text // 2 - 1 do
		buffer.writeu8(bytes, index, tonumber(string.sub(text, index * 2 + 1, index * 2 + 2), 16) :: number)
	end
	return bytes
end

-- RFC 4231 test cases 1, 2, 6 (a key longer than the block) and 7.
local RFC = {
	{ key = string.rep("0b", 20), data = "Hi There", mac = "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7" },
	{ key = "4a656665", data = "what do ya want for nothing?", mac = "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843" },
	{
		key = string.rep("aa", 131),
		data = "Test Using Larger Than Block-Size Key - Hash Key First",
		mac = "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
	},
	{
		key = string.rep("aa", 131),
		data = "This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm.",
		mac = "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2",
	},
}
for index, case in RFC do
	check(`RFC 4231 case {index}`, Signing.toHex(Signing.hmacSha256(fromHex(case.key), case.data)) == case.mac)
end

-- Against Lune's serde.hmac, with message lengths around the block edges.
local KEY_HEX = "4f1c0e2d3b5a69788796a5b4c3d2e1f00112233445566778899aabbccddeeff0"
local keyBytes = fromHex(KEY_HEX)
local keyString = buffer.tostring(keyBytes)
local allMatch = true
for length = 0, 200, 7 do
	local message = string.rep("m", length) .. "\n\0x"
	local ours = Signing.toHex(Signing.hmacSha256(keyBytes, message))
	local theirs = serde.hmac("sha256", message, keyString)
	if ours ~= string.lower(theirs) then
		allMatch = false
		print(`  mismatch at length {length}: {ours} vs {theirs}`)
	end
end
check("hmacSha256 matches serde.hmac for 29 message lengths", allMatch)

-- Constant-time compare.
check("equal strings", Signing.constantTimeEqual("abc", "abc"))
check("different strings", not Signing.constantTimeEqual("abc", "abd"))
check("different lengths", not Signing.constantTimeEqual("abc", "abcd"))
check("non-strings", not Signing.constantTimeEqual(nil, "abc") and not Signing.constantTimeEqual(1, 1))

-- Canonical encoding: key order doesn't matter, types and lengths do.
local pinA = { assetId = 5, artifactId = "a-1", headSeq = 9, sig = "xyz" }
local pinB = { sig = "xyz", headSeq = 9, artifactId = "a-1", assetId = 5 }
check("pin encoding ignores key order", Signing.encodeValue(pinA) == Signing.encodeValue(pinB))
check("a number and its string differ", Signing.encodeValue({ a = 5 }) ~= Signing.encodeValue({ a = "5" }))
check("strings are length-prefixed", Signing.encodeValue({ a = "x\nb" }) ~= Signing.encodeValue({ a = "x", b = "" }))
local canonical = Signing.privateCanonical("ps-1", "dev", nil, "code-1")
check("canonical without pin", canonical == "ttpriv1\nps-1\ndev\ncode-1\n")
check("canonical rejects a missing id", Signing.privateCanonical("", "dev", nil, nil) == nil)
check("canonical rejects a newline in any field", Signing.privateCanonical("ps\n1", "dev", nil, "c") == nil and Signing.privateCanonical("ps-1", "dev\nx", nil, "c") == nil and Signing.privateCanonical("ps-1", "dev", nil, "x\nc") == nil)
check("canonical rejects a non-string code", Signing.privateCanonical("ps-1", "dev", nil, 5) == nil)

-- Key states (the kernel script holds the key; Signing keeps none).
local function parse(raw)
	local key, state = Signing.parsePrivateKey(raw)
	return key, state
end
local _, missing = parse(nil)
check("no attribute: missing", missing == "missing")
check("no key: no mac", Signing.privateMac(nil, "ps-1", "dev", nil, nil) == nil)
check("no key: records keep the old trust (nokey)", Signing.checkPrivateRecord(nil, "missing", { branch = "dev" }, "ps-1") == "nokey")
check("empty attribute: missing", select(2, parse("")) == "missing")
check("short key: malformed", select(2, parse("abcd")) == "malformed")
check("malformed key: fail closed", Signing.checkPrivateRecord(nil, "malformed", { branch = "dev" }, "ps-1") == "malformed")
check("non-hex key: malformed", select(2, parse(string.rep("g", 64))) == "malformed")
check("a number: malformed", select(2, parse(5)) == "malformed")
local key, baked = parse(KEY_HEX)
check("64 hex digits: baked, the same 32 bytes", baked == "baked" and key ~= nil and buffer.tostring(key) == keyString)

-- The mac is HMAC-SHA256(key, canonical), as an independent implementation computes it.
local pin = { assetId = 77, artifactId = "abc-77", seq = 12, headSeq = 12, branch = "dev", channel = "dev" }
local mac = Signing.privateMac(key, "ps-1", "dev", pin, "code-1")
local expected = serde.hmac("sha256", Signing.privateCanonical("ps-1", "dev", pin, "code-1") :: string, keyString)
check("mac = serde.hmac over the canonical string", mac == string.lower(expected))

local function verify(record, id, withKey)
	return Signing.checkPrivateRecord(withKey or key, "baked", record, id)
end
local function record(fields)
	local value = { branch = "dev", pin = pin, code = "code-1", mac = mac, macv = 1 }
	for field, item in fields do
		value[field] = item
	end
	return value
end
check("a valid record verifies", verify(record({}), "ps-1") == "ok")
check("another server's id: bad", verify(record({}), "ps-2") == "bad")
check("another branch: bad", verify(record({ branch = "evil" }), "ps-1") == "bad")
check("another code: bad", verify(record({ code = "other" }), "ps-1") == "bad")
check("no code: bad", verify(record({ code = false }), "ps-1") == "bad")
local otherPin = table.clone(pin)
otherPin.assetId = 666
check("another pin asset: bad", verify(record({ pin = otherPin }), "ps-1") == "bad")
local extraPin = table.clone(pin)
extraPin.sig = "added"
check("a field added to the pin: bad", verify(record({ pin = extraPin }), "ps-1") == "bad")
check("pin dropped: bad", verify({ branch = "dev", code = "code-1", mac = mac, macv = 1 }, "ps-1") == "bad")
check("no mac: missing", verify({ branch = "dev", pin = pin, code = "code-1" }, "ps-1") == "missing")
check("a wrong mac: bad", verify(record({ mac = string.rep("0", 64) }), "ps-1") == "bad")
check("an uppercase copy of the mac: bad (exact match only)", verify(record({ mac = string.upper(mac :: string) }), "ps-1") == "bad")
check("a non-string mac: bad", verify(record({ mac = 5 }), "ps-1") == "bad")
check("an unknown macv: bad", verify(record({ macv = 2 }), "ps-1") == "bad")
local otherKey = parse(string.rep("ab", 32))
check("another key: bad", verify(record({}), "ps-1", otherKey) == "bad")
check("Signing keeps no key (keys() has no trace of it)", (function()
	local text = serde.encode("json", Signing.keys())
	return string.find(text, KEY_HEX, 1, true) == nil and string.find(text, "rivate", 1, true) == nil
end)())

print(`{passes} passed, {failures} failed`)
process.exit(if failures == 0 then 0 else 1)
