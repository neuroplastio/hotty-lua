-- Tests of what the vectors leave out: base64, msgpack and inflate on their
-- own, reading bodies, the Scanner's limit at its edge and under any split,
-- names, Control, errors. Runs under the same interpreters as
-- tests/vectors.lua.

local root = ((arg and arg[0]) or ""):match("^(.-)/?tests/[^/]*$") or "."
if root == "" then
	root = "."
end
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;" .. package.path

local hotty = require("hotty")
local base64, msgpack = hotty.base64, hotty.msgpack
local inflate = require("hotty.inflate")
local mp = require("msgpack_writer") -- what a host writes

-- Counted in a table: in gopher-lua v1.1.2, once pcall catches an error, a
-- closure no longer shares its caller's locals.
local failures, stats = {}, { passed = 0 }

local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		stats.passed = stats.passed + 1
	else
		failures[#failures + 1] = name .. ": " .. tostring(err)
	end
end

local function q(v)
	if type(v) == "string" then
		return string.format("%q", #v > 60 and (v:sub(1, 60) .. "…") or v)
	end
	return tostring(v)
end

local function eq(got, want, what)
	if got ~= want then
		error((what and (what .. ": ") or "") .. "got " .. q(got) .. ", want " .. q(want), 2)
	end
end

local function ok(v, what)
	if not v then
		error(what or "not true", 2)
	end
end

-- A deterministic stream of bytes: a linear congruential generator, in
-- arithmetic.
local function bytes(n, seed)
	local t, x = {}, seed or 1
	for i = 1, n do
		x = (x * 1103515245 + 12345) % 2147483648
		t[i] = string.char(math.floor(x / 65536) % 256)
	end
	return require("hotty.join")(t)
end

-- base64 ----------------------------------------------------------------------

test("base64: RFC 4648 §10", function()
	local cases = {
		"",
		"",
		"f",
		"Zg==",
		"fo",
		"Zm8=",
		"foo",
		"Zm9v",
		"foob",
		"Zm9vYg==",
		"fooba",
		"Zm9vYmE=",
		"foobar",
		"Zm9vYmFy",
	}
	for i = 1, #cases, 2 do
		eq(base64.encode(cases[i]), cases[i + 1])
		eq(base64.decode(cases[i + 1]), cases[i])
	end
end)

test("base64: every byte, and lengths 0 to 70, round trip", function()
	local all = {}
	for b = 0, 255 do
		all[#all + 1] = string.char(b)
	end
	all = table.concat(all)
	eq(base64.decode(base64.encode(all)), all)
	eq(base64.encode(all):sub(1, 12), "AAECAwQFBgcI")
	for n = 0, 70 do
		local s = bytes(n, n + 1)
		eq(base64.decode(base64.encode(s)), s, "length " .. n)
	end
end)

test("base64: without padding, with whitespace; malformed", function()
	eq(base64.decode("Zm9vYg"), "foob")
	eq(base64.decode(" Zm9v\r\nYmE= "), "fooba")
	eq(base64.decode("Zm9vY"), nil, "a length no base64 has")
	eq(base64.decode("Zm=9v"), nil, "padding before the end")
	eq(base64.decode("Zm9v!"), nil, "a byte outside the alphabet")
	eq(base64.decode("Zm9v-_"), nil, "the URL alphabet")
end)

-- What a host's own hotty.base64 must do too (docs/plx.md): every byte %s
-- matches is skipped, up to two "=" at the end are dropped whatever the
-- length, and bits past the last byte are ignored.
test("base64: the edges a native hotty.base64 keeps", function()
	eq(base64.decode("Zm\t9v\vYm\fE="), "fooba", "%s, not only CR and LF")
	eq(base64.decode("Zm9vYg="), "foob", "one = where two belong")
	eq(base64.decode("Zm9vYmE=="), "fooba", "two = where one belongs")
	eq(base64.decode("Zm9v="), "foo", "= after a whole group")
	eq(base64.decode("Zm9v==="), nil, "three =")
	eq(base64.decode("Zm9vYh"), "foob", "bits past the last byte")
	eq(base64.decode(""), "")
	eq(base64.encode(""), "")
end)

test("base64: a large payload, for gopher-lua's table.concat", function()
	local s = bytes(300000, 3)
	local b = base64.encode(s)
	eq(#b, 400000)
	eq(base64.decode(b), s)
end)

-- msgpack ---------------------------------------------------------------------

-- What a host's own hotty.msgpack must do too (docs/plx.md).

local function hex(h)
	return (h:gsub("%s", ""):gsub("%x%x", function(x)
		return string.char(tonumber(x, 16))
	end))
end

local function one(h, what)
	local v, kinds = msgpack.decode(hex(h))
	ok(type(kinds) == "table", (what or h) .. ": " .. tostring(kinds))
	return v, kinds
end

local function fails(h, what)
	local v, err = msgpack.decode(hex(h))
	ok(v == nil and type(err) == "string" and err:sub(1, 9) == "msgpack: ", "accepted " .. (what or h))
end

local function count(t)
	local n = 0
	for _ in pairs(t) do
		n = n + 1
	end
	return n
end

test("msgpack: every form of an int, within 2^53 - 1 of 0", function()
	for _, c in ipairs({
		{ "00", 0 },
		{ "7f", 127 },
		{ "e0", -32 },
		{ "ff", -1 },
		{ "cc ff", 255 },
		{ "cd ffff", 65535 },
		{ "ce ffffffff", 4294967295 },
		{ "cf 001fffffffffffff", 2 ^ 53 - 1 },
		{ "cf 0000000000000007", 7 },
		{ "d0 80", -128 },
		{ "d0 07", 7 },
		{ "d1 8000", -32768 },
		{ "d2 80000000", -2147483648 },
		{ "d3 ffe0000000000001", -(2 ^ 53 - 1) },
		{ "d3 ffffffffffffffff", -1 },
		{ "d3 001fffffffffffff", 2 ^ 53 - 1 },
	}) do
		local v, kinds = one(c[1])
		eq(v, c[2], c[1])
		eq(next(kinds), nil, c[1] .. ": no kinds")
	end
	fails("cf 0020000000000000", "2^53")
	fails("cf ffffffffffffffff", "2^64 - 1")
	fails("d3 ffe0000000000000", "-2^53")
	fails("d3 8000000000000000", "-2^63")
	fails("d3 0020000000000000", "2^53, signed")
end)

test("msgpack: floats of 32 and 64 bits", function()
	eq(one("ca 3fc00000"), 1.5)
	eq(one("cb 3ff8000000000000"), 1.5)
	eq(one("cb 3fb999999999999a"), 0.1)
	eq(one("ca 3dcccccd"), 0.10000000149011612, "float32's 0.1")
	eq(one("cb 0000000000000001"), 2 ^ -1074, "the least subnormal")
	eq(one("ca 00000001"), 2 ^ -149)
	eq(one("cb 7fefffffffffffff"), 1.7976931348623157e308)
	eq(one("cb 4000000000000000"), 2, "whole")
	local z = one("cb 8000000000000000")
	ok(z == 0 and 1 / z < 0, "-0")
	ok(one("cb 7ff0000000000000") > 1.7976931348623157e308, "infinity")
	ok(one("ca ff800000") < -1.7976931348623157e308, "-infinity")
	local nan = one("cb 7ff8000000000000")
	ok(nan ~= nan, "NaN")
end)

test("msgpack: booleans, strings and bins in every form", function()
	eq(one("c2"), false)
	eq(one("c3"), true)
	eq(one("a0"), "")
	eq(one("a3 616263"), "abc")
	eq(one("d9 03 616263"), "abc")
	eq(one("da 0003 616263"), "abc")
	eq(one("db 00000003 616263"), "abc")
	eq(one("d9 20" .. string.rep("78", 32)), string.rep("x", 32))
	eq(one("a2 c3a9"), "é")
	eq(one("c4 03 616263"), "abc")
	eq(one("c5 0002 ff00"), "\255\0", "a bin is any bytes")
	eq(one("c6 00000000"), "")
end)

test("msgpack: arrays and maps in every form", function()
	for _, h in ipairs({ "92 01 a1 61", "dc 0002 01 a1 61", "dd 00000002 01 a1 61" }) do
		local v = one(h)
		eq(count(v), 2, h)
		eq(v[1], 1)
		eq(v[2], "a")
	end
	for _, h in ipairs({ "81 a1 61 01", "de 0001 a1 61 01", "df 00000001 a1 61 01" }) do
		local v = one(h)
		eq(count(v), 1, h)
		eq(v.a, 1)
	end
	eq(next((one("90"))), nil, "[]")
	eq(next((one("80"))), nil, "{}")
	for _, h in ipairs({ "81 a1 61 01", "81 d9 01 61 01", "81 da 0001 61 01", "81 db 00000001 61 01" }) do
		eq(one(h).a, 1, h .. ": a key in each form of a str")
	end
	eq(one("81 a0 01")[""], 1, "the empty str")
	local v = one("82 a1 61 01 a1 62 02")
	ok(getmetatable(v) == nil, "no metatable")
	eq(count(v), 2)
end)

test("msgpack: an array keeps no length of its own", function()
	local v = one("93 01 d4 05 00 03")
	eq(v[1], 1)
	eq(v[2], nil, "a hole")
	eq(v[3], 3)
	eq(next((one("92 d4 05 00 c7 00 05"))), nil, "nothing but absent extensions")
end)

test("msgpack: a timestamp in 4, 8 or 12 bytes; any other extension is absent", function()
	local function ts(h, sec, nsec)
		local v = one(h)
		eq(v.sec, sec, h)
		eq(v.nsec, nsec, h)
		ok(getmetatable(v) == nil and count(v) == 2, "only sec and nsec")
	end
	ts("d6 ff 00000001", 1, 0)
	ts("c7 04 ff 00000001", 1, 0)
	ts("d7 ff 00000004 00000002", 2, 1)
	ts("d7 ff ee6b27ff 00000003", 3 * 2 ^ 32 + 3, 999999999)
	ts("c7 0c ff 00000003 ffffffffffffffff", -1, 3)
	ts("c7 0c ff 3b9ac9ff 001fffffffffffff", 2 ^ 53 - 1, 999999999)
	fails("c7 03 ff 000000", "a timestamp of 3 bytes")
	fails("d8 ff 00000000000000000000000000000000", "a timestamp of 16 bytes")
	fails("d7 ff ee6b2800 00000000", "a second of nanoseconds")
	ts("c7 0c ff 00000000 ffe0000000000001", -(2 ^ 53 - 1), 0)
	fails("c7 0c ff 00000000 0020000000000000", "seconds past 2^53 - 1")
	fails("c7 0c ff 00000000 ffe0000000000000", "seconds of -2^53")
	fails("c7 0c ff 00000000 7fffffffffffffff", "seconds of 2^63 - 1")
	fails("81 a1 61 c7 0c ff 00000000 0020000000000000", "seconds past 2^53 - 1, in a map")
	local _, err = msgpack.decode(hex("c7 0c ff 00000000 0020000000000000"))
	ok(err:find("timestamp", 1, true), "says so: " .. err)
	for _, h in ipairs({
		"d4 01 00",
		"d5 01 0000",
		"d6 01 00000000",
		"d7 01 0000000000000000",
		"d8 01 00000000000000000000000000000000",
		"c7 00 05",
		"c8 0001 05 00",
		"c9 00000001 05 00",
		"d6 fe 00000000",
	}) do
		eq(one(h), nil, h)
		local v = one("82 a1 61 " .. h .. " a1 62 01")
		eq(count(v), 1, h .. " in a map")
		eq(v.b, 1)
		v = one("93 01 " .. h .. " 03")
		eq(count(v), 2, h .. " in an array")
		eq(v[1], 1)
		eq(v[2], nil, "a hole")
		eq(v[3], 3)
	end
	eq(one("c7 01 05 c0"), nil, "an extension's data is not read: no nil there")
	eq(one("91 c7 02 05 81 01")[1], nil, "nor a key")
end)

test("msgpack: kinds marks each entry whose type a Lua value cannot show", function()
	local v, kinds = one(
		"8d"
			.. " a1 61 cb 3ff0000000000000" -- a: 1.0
			.. " a1 62 01" -- b: 1
			.. " a1 63 95 cb 4000000000000000 02 c4 01 78 d4 05 00 d6 ff 00000001" -- c: [2.0, 2, bin, ext, time]
			.. " a1 64 81 a1 65 ca 40600000" -- d: {e: float32 3.5}
			.. " a1 66 81 a1 67 01" -- f: {g: 1}
			.. " a1 68 c4 02 6162" -- h: bin
			.. " a1 69 90" -- i: []
			.. " a1 6a 80" -- j: {}
			.. " a1 6b d6 ff 00000002" -- k: a timestamp
			.. " a1 6c d4 05 00" -- l: an extension of type 5
			.. " a1 6d a1 73" -- m: "s"
			.. " a1 6e c3" -- n: true
			.. " a1 6f c7 00 05" -- o: an extension of type 5 and no data
	)
	eq(v.a, 1)
	eq(v.b, 1, "1.0 and 1 are one number in Lua")
	eq(kinds[v].a, "float")
	eq(kinds[v].b, nil, "an int")
	eq(kinds[v].c, "array")
	eq(kinds[v.c][1], "float")
	eq(kinds[v.c][2], nil)
	eq(kinds[v.c][3], "bin")
	eq(v.c[3], "x")
	eq(kinds[v.c][4], "ext")
	eq(v.c[4], nil, "a hole, marked")
	eq(kinds[v.c][5], "time")
	eq(v.c[5].sec, 1)
	eq(kinds[v].d, nil, "a map")
	eq(kinds[v.d].e, "float", "a float of 32 bits")
	eq(kinds[v.f], nil, "only tables holding a marked entry")
	eq(kinds[v].h, "bin")
	eq(v.h, "ab")
	eq(kinds[v].i, "array", "an empty array")
	eq(next(v.i), nil)
	eq(kinds[v.i], nil)
	eq(kinds[v].j, nil, "an empty map")
	eq(next(v.j), nil)
	eq(kinds[v].k, "time")
	eq(v.k.sec, 2)
	eq(kinds[v.k], nil, "a timestamp's table marks nothing")
	eq(kinds[v].l, "ext")
	eq(v.l, nil, "a key left out, marked")
	eq(kinds[v].o, "ext")
	eq(kinds[v].m, nil, "a str")
	eq(kinds[v].n, nil, "a bool")
	eq(count(kinds), 3)
	eq(count(kinds[v]), 7)
	eq(count(kinds[v.c]), 4)
	v, kinds = one("92 90 80")
	eq(kinds[v][1], "array", "the whole value's own entries")
	eq(kinds[v][2], nil)
	eq(count(kinds), 1)
	for _, h in ipairs({ "cb 3ff0000000000000", "c4 01 61", "90", "80", "91 01", "d6 ff 00000001", "d4 05 00" }) do
		v, kinds = one(h)
		eq(next(kinds), nil, h .. ": the whole value has no table to be marked in")
	end
end)

test("msgpack: a key given twice, in any map, whatever its values", function()
	local _, err = msgpack.decode(hex("82 a1 61 01 a1 61 01"))
	eq(err, "msgpack: a key given twice")
	fails("82 a1 61 01 a1 61 01", "the same value")
	fails("82 a1 61 01 a1 61 a1 62", "another value")
	fails("83 a1 61 01 a1 62 01 a1 61 01", "not next to each other")
	fails("82 a0 01 a0 01", "the empty str")
	fails("82 a1 61 01 d9 01 61 01", "a fixstr and a str 8")
	fails("82 da 0001 61 01 db 00000001 61 01", "a str 16 and a str 32")
	fails("82 a2 c3a9 01 d9 02 c3a9 01", "a name past ASCII, in two forms")
	fails("82 a1 61 d4 05 00 a1 61 01", "the first value absent")
	fails("82 a1 61 01 a1 61 d4 05 00", "the second absent")
	fails("82 a1 61 d4 05 00 a1 61 d4 05 00", "both absent")
	fails("82 a1 61 d6 ff 00000001 a1 61 d6 ff 00000001", "two timestamps")
	fails("de 0002 a1 61 01 a1 61 01", "in a map 16")
	fails("81 a1 61 82 a1 62 01 a1 62 01", "in a nested map")
	fails("91 82 a1 62 01 a1 62 01", "in a map in an array")
	fails(string.rep("81 a1 61 ", 30) .. "82 a1 62 01 a1 62 01", "31 levels deep")
	fails("82 a1 61 c4 01 78 a1 61 c4 01 78", "two bins")
	local v = one("82 a1 61 01 a1 41 01")
	eq(count(v), 2, "a and A are two keys")
	v = one("82 a1 61 81 a1 62 01 a1 63 81 a1 62 02")
	eq(v.a.b, 1, "one name in two maps")
	eq(v.c.b, 2)
	v = one("81 a1 61 81 a1 61 01")
	eq(v.a.a, 1, "a map's key in the map it holds")
	v = one("92 81 a1 61 01 81 a1 61 02")
	eq(v[2].a, 2, "in two maps of an array")
end)

test("msgpack: what is not one value", function()
	for _, h in ipairs({
		"",
		"01 02",
		"81 a1 61 01 c0",
		"cd 00",
		"a3 6162",
		"d9",
		"92 01",
		"81 a1 61",
		"cb 3ff00000",
		"d6 ff 0000",
		"c4 05 61",
		"dd ffffffff",
		"df ffffffff",
		"db ffffffff",
		"c9 ffffffff 01",
	}) do
		fails(h)
	end
	fails("c1", "0xc1, which no type starts with")
	local v, err = msgpack.decode(nil)
	ok(v == nil and err:sub(1, 9) == "msgpack: ", "not a string")
end)

test("msgpack: nil is not one value, anywhere", function()
	fails("c0", "alone")
	fails("91 c0", "in an array")
	fails("93 01 c0 03", "inside an array")
	fails("81 a1 61 c0", "a map's value")
	fails("81 c0 01", "a map's key")
	fails("81 a1 61 81 a1 62 91 c0", "deep")
	fails("82 a1 61 c0 a1 61 01", "in a value a key given again replaces")
	fails("82 a1 61 d4 05 00 a1 62 c0", "after an absent extension")
end)

test("msgpack: a map key that is not a str", function()
	fails("81 01 01", "an int")
	fails("81 ff 01", "a negative int")
	fails("81 cc ff 01", "a uint 8")
	fails("81 cb 3ff8000000000000 01", "a float")
	fails("81 cb 7ff8000000000000 01", "NaN")
	fails("81 c3 01", "true")
	fails("81 c2 01", "false")
	fails("81 c4 01 61 01", "a bin")
	fails("81 c0 01", "nil")
	fails("81 90 01", "an array")
	fails("81 80 01", "a map")
	fails("81 d6ff00000000 01", "a timestamp")
	fails("81 d4 01 00 01", "an extension no one defines")
	fails("82 a1 61 01 01 01", "after a str")
	fails("81 a1 61 81 01 01", "in a nested map")
	fails("91 81 01 01", "in a map in an array")
	fails("82 a1 61 81 01 01 a1 61 01", "in a value a key given again replaces")
	local _, err = msgpack.decode(hex("81 01 01"))
	eq(err, "msgpack: a map key that is not a str")
	_, err = msgpack.decode(hex("81"))
	eq(err, "msgpack: cut short", "no key at all")
end)

test("msgpack: a str is UTF-8, a bin any bytes", function()
	fails("a1 ff")
	fails("a2 c328", "a sequence cut short")
	fails("a2 c080", "an overlong form")
	fails("a3 eda080", "a surrogate")
	fails("a4 f4908080", "past U+10FFFF")
	fails("81 a1 ff 01", "a key")
	eq(one("a4 f09f9880"), "😀")
	eq(one("c4 01 ff"), "\255")
end)

test("msgpack: 32 levels deep, the outermost the first", function()
	local deep = string.rep("91 ", 31) .. "90"
	local v = one(deep, "32 arrays")
	for _ = 1, 31 do
		v = v[1]
	end
	eq(next(v), nil, "the 32nd")
	fails("91 " .. deep, "33 arrays")
	one(string.rep("81 a1 61 ", 31) .. "80", "32 maps")
	fails(string.rep("81 a1 61 ", 32) .. "80", "33 maps")
	fails(string.rep("91 ", 5000) .. "90", "5000 arrays")
	one(string.rep("81 a1 61 ", 31) .. "01", "31 maps and an int")
end)

-- messages ----------------------------------------------------------------------

local function ev(kind, body)
	local _, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" }, { "s", "f" }, { "e", kind } }, body))
	return m:event()
end

local function caps(body)
	local _, m = hotty.decoder():feed(hotty.encode({ { "a", "ok" }, { "n", "1" }, { "re", "q" } }, body))
	return m:reply():caps()
end

test("messages: the body, decoded once, or nil and why", function()
	local _, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" } }, mp.pack({ w = mp.float(2) })))
	local v, kinds = m:body()
	eq(v.w, 2)
	eq(kinds[v].w, "float")
	eq(m:body(), v, "the same table")
	_, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" } }, "\1\2"))
	local none, err = m:body()
	eq(none, nil)
	eq(type(err), "string")
	_, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" } }, "\1"))
	none, err = m:body()
	eq(none, nil, "a body is a map")
	eq(type(err), "string")
	for _, h in ipairs({ "90", "92 a1 76 a3 302e32", "dc 0000", "d4 05 00", "d6 ff 00000001" }) do
		_, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" } }, hex(h)))
		none, err = m:body()
		eq(none, nil, h)
		eq(err, "hotty: a body that is not a map", h)
	end
	for _, h in ipairs({ "80", "de 0000", "df 00000000" }) do
		_, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" } }, hex(h)))
		eq(next((m:body())), nil, h .. ": an empty map")
	end
	_, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" } }, hex("82 a1 61 01 a1 61 01")))
	none, err = m:body()
	eq(err, "msgpack: a key given twice")
	_, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" } }))
	eq(m:body(), nil, "none")
end)

test("hit: reply fields are typed, optional and only on an ok hit", function()
	local function reply(action, re, body)
		local _, m = hotty.decoder():feed(hotty.encode({ { "a", action }, { "re", re } }, body))
		return m:reply()
	end
	local hit = reply("ok", "hit", mp.pack({ t = "row", tx = 0, ty = -1 })).hit
	eq(hit.t, "row")
	eq(hit.tx, 0)
	eq(hit.ty, -1)
	hit = reply("ok", "hit", mp.pack({})).hit
	eq(hit.t, "")
	eq(hit.tx, nil)
	eq(hit.ty, nil)
	for _, body in ipairs({ "", "bad", mp.pack({ t = 1 }), mp.pack({ tx = mp.float(1) }), mp.pack({ ty = "0" }) }) do
		eq(reply("ok", "hit", body).hit, nil)
	end
	eq(reply("err", "hit", mp.pack({ t = "row" })).hit, nil)
	eq(reply("ok", "q", mp.pack({ t = "row" })).hit, nil)
	local _, msg = hotty.decoder():feed(hotty.hit("x", -1, -2, { n = 4, q = 0 }))
	eq(msg.control.q, nil)
	eq(msg.control.n, "4")
end)

test("press: a secondary press's button and cell (SPEC §9)", function()
	local e = ev("press", mp.pack({ button = 2, c = 5, r = -1, mods = 1, area = { c = 0, r = 1, w = 2, h = 3 } }))
	eq(e:button(), 2)
	eq(e:c(), 5)
	eq(e:r(), -1, "a negative row")
	eq(e:mods(), 1)
	local p = ev("press", mp.pack({ area = { c = 0, r = 1, w = 2, h = 3 } }))
	eq(p:button(), nil, "the primary press has no button field")
	eq(p:c(), nil)
	eq(p:r(), nil)
	local k = ev("click", mp.pack({ button = 2, c = 5, r = 6 }))
	eq(k:button(), nil, "another kind")
	eq(k:c(), nil)
	eq(k:r(), nil)
	local bad = ev("press", mp.pack({ button = "2", mods = 1, c = 5, r = 6, area = { c = 0, r = 1, w = 2, h = 3 } }))
	eq(bad:button(), nil, "a str for an int")
	eq(bad:area(), nil, "and so nothing the detail carries")
	eq(bad:mods(), 0)
	eq(bad:c(), nil)
end)

test("area: four ints, in a map; another kind's detail is not read", function()
	eq(ev("click", mp.pack({ area = { c = 0, r = 1, w = 2, h = 3 } })):area().h, 3)
	eq(ev("click", mp.pack({ area = { c = 0, r = 1, w = 2 } })):area(), nil)
	local e = ev("click", mp.pack({ value = "v", area = { c = 0, r = 1, w = "2", h = 3 } }))
	eq(e:area(), nil, "a str for an int")
	eq(e:value(), nil, "and so nothing the detail carries")
	eq(ev("click", mp.pack({ area = { 0, 1, 2, 3 } })):area(), nil, "an array for a map")
	eq(ev("click", ""):area(), nil)
	local form = ev("submit", mp.pack({ fields = { { "value", "v" }, { "a", "1" }, { "a", "2" } } }))
	eq(form:value(), nil, "a form's field named value")
	eq(#form:fields(), 3, "two fields of one name are two pairs")
	eq(form:fields()[1][1], "value")
	eq(form:fields()[1][2], "v")
	eq(form:fields()[3][2], "2")
	eq(#ev("submit", mp.pack({ fields = mp.array({}) })):fields(), 0, "a form with no field")
	eq(#ev("submit", mp.pack({})):fields(), 0, "no fields at all")
	eq(ev("submit", mp.pack({ fields = { { "a" } } })):fields(), nil, "a pair of one")
	eq(ev("submit", mp.pack({ fields = { { "a", "b", "c" } } })):fields(), nil, "a pair of three")
	eq(ev("submit", mp.pack({ fields = { { "a", 1 } } })):fields(), nil, "an int for a str")
	eq(ev("submit", mp.pack({ fields = { a = "b" } })):fields(), nil, "a map for the pairs")
	eq(ev("submit", ""):fields(), nil, "no detail")
	eq(next(ev("resize", mp.pack({ w = 320.0, h = 48.0 })).detail), nil, "resize is gone: a kind the SDK does not know")
	eq(ev("zoom", mp.pack({ value = "v" })):value(), nil, "a kind the SDK does not know")
	eq(next(ev("zoom", mp.pack({ value = "v" })).detail), nil)
end)

test("view: each id in view to its area, and end; an area that lacks a field is left out", function()
	local body = { ["in"] = { a = { c = 0, r = -1, w = 4, h = 2 }, b = { c = 0, r = 1, w = 4 } }, ["end"] = true }
	local v = ev("view", mp.pack(body)):view()
	eq(v.areas.a.r, -1)
	eq(v.areas.a.h, 2)
	eq(v.areas.b, nil, "an area that lacks h")
	eq(v.at_end, true)
	v = ev("view", mp.pack({})):view()
	eq(next(v.areas), nil, "neither: nothing in view")
	eq(v.at_end, false)
	eq(ev("view", ""):view(), nil, "no detail")
	eq(ev("view", mp.pack({ ["in"] = { a = { c = 0, r = 0, w = "4", h = 1 } } })):view(), nil, "a str for an int")
	eq(ev("view", mp.pack({ ["in"] = { a = 1 } })):view(), nil, "an int for an area")
	eq(ev("view", mp.pack({ ["in"] = { a = mp.array({}) } })):view(), nil, "an empty array for an area")
	eq(ev("view", mp.pack({ ["in"] = {}, ["end"] = 1 })):view(), nil, "an int for a bool")
	eq(ev("hover", mp.pack(body)):view(), nil, "another kind's detail is not read")
	eq(ev("view", mp.pack(body)):area(), nil, "nor a view's as a click's")
end)

-- A delta's body, decoded.
local function ops_of(cmd)
	local dec, m = hotty.decoder(), nil
	for _, seg in ipairs(hotty.scanner():feed(cmd)) do
		local _, got = dec:feed(seg.data)
		m = got or m
	end
	local v = msgpack.decode(m.payload)
	return v.ops, m
end

test("reveal: where in the value, none for the nearest; features say what a host has", function()
	eq(hotty.reveal("x", "s3", ""), hotty.reveal("x", "s3"))
	local ops, m = ops_of(hotty.reveal("x", "s3", "end", { n = 4 }))
	eq(m.control.q, nil, "n alone asks for the reply")
	eq(m.control.n, "4")
	eq(ops[1].op, "reveal")
	eq(ops[1].v, "end")
	ops = ops_of(hotty.reveal("x", "s3"))
	eq(ops[1].v, nil)
	eq(ops[1].t, "s3")
	local c = hotty.caps(mp.pack({ v = "0.6" }))
	eq(c:has("hover"), false, "a host that lists no features")
	c = hotty.caps(mp.pack({ v = "0.6", features = { "hover", "menu" } }))
	eq(c:has("hover"), true)
	eq(c:has("menu"), true)
	eq(c:has("count"), false)
	eq(c.supports, nil, "supports is gone")
	eq(c.sends, nil, "sends is gone")
	eq(c.views, nil, "views is gone")
	eq(c.cell, nil, "cell is gone")
end)

test("scroll: the root, steps in one delta, and invalid actions", function()
	local ops, m = ops_of(hotty.scroll("x", "", "scroll-down"))
	eq(ops[1].t, nil)
	eq(ops[1].v, "scroll-down")
	ok(hotty.delta_of(m))
	local list = { hotty.scroll_op("box", "scroll-end"), hotty.scroll_op("box", "scroll-end") }
	local _, repeated = ops_of(hotty.delta("x", list))
	eq(#assert(hotty.delta_of(repeated)), 2)
	for _, action in ipairs({ "", "end", "program" }) do
		local sent, msg = ops_of(hotty.scroll("x", "", action))
		eq(sent[1].v, action, "even an empty value goes out")
		local got, err = hotty.delta_of(msg)
		eq(got, nil)
		eq(err.code, hotty.EINVAL)
		eq(err.op, 0)
	end
end)

test("delta: ops in order, each map's keys in order, the smallest header of each", function()
	local cmd = hotty.delta("x", {
		hotty.text("a", "hi"),
		hotty.var("bar", "w", "40%"),
		hotty.attr("ok", "title", "Save"),
		hotty.unattr("ok", "disabled"),
		hotty.remove("old"),
		hotty.reveal_op("s3"),
		hotty.reveal_op("s4", "end"),
		hotty.morph(nil, ""),
		hotty.inner("list", "<li>a</li>"),
	})
	local ops, m = ops_of(cmd)
	eq(m.control.q, "2")
	eq(#ops, 9)
	eq(ops[2].k, "w")
	eq(ops[4].v, nil, "unattr has no value")
	eq(ops[5].v, nil, "remove has no value")
	eq(ops[6].v, nil, "reveal with no where")
	eq(ops[7].v, "end")
	eq(ops[8].t, nil, "a morph of the whole tree has no t")
	eq(ops[8].v, "", "and a value, even empty")
	eq(m.payload:sub(1, 6), "\129\163ops\153", "{ops: [9]}")
	-- A long value takes str 8, 16 and 32.
	for _, n in ipairs({ 31, 32, 255, 256, 65535, 65536 }) do
		local html = string.rep("x", n)
		local o2, m2 = ops_of(hotty.delta("x", { hotty.morph("a", html) }, { q = 1 }))
		eq(o2[1].v, html, n .. " bytes")
		eq(m2.control.q, nil, "q=1 is implied")
	end
	local head = ops_of(hotty.delta("x", { hotty.text("a", string.rep("x", 255)) }))
	eq(#head[1].v, 255)
	local _, m3 = hotty.decoder():feed(hotty.delta("x", { hotty.text("a", string.rep("x", 255)) }))
	eq(m3.payload:sub(1, 23), "\129\163ops\145\131\162op\164text\161t\161a\161v\217\255")
	-- Sixteen ops take array 16.
	local many = {}
	for i = 1, 16 do
		many[i] = hotty.remove("e" .. i)
	end
	local _, m4 = hotty.decoder():feed(hotty.delta("x", many))
	eq(m4.payload:sub(1, 8), "\129\163ops\220\0\16")
	local o4 = msgpack.decode(m4.payload)
	eq(#o4.ops, 16)
	-- Targets and values travel as they are: not cleaned.
	local o5 = ops_of(hotty.delta("x", { hotty.text("é:;=", "a;b\n") }))
	eq(o5[1].t, "é:;=")
	eq(o5[1].v, "a;b\n")
	-- A delta of no ops is still sent.
	local o6 = ops_of(hotty.delta("x", {}))
	eq(next(o6), nil)
	eq(ops_of(hotty.delta("x"))[1], nil)
end)

test("delta_of: a host reads the ops, and names the first at fault", function()
	local function read(body, extra)
		local _, m = hotty.decoder():feed(hotty.encode({ { "a", "delta" }, { "s", "x" } }, body))
		return hotty.delta_of(m)
	end
	local function ctl(cmd)
		local _, m = hotty.decoder():feed(cmd)
		return hotty.delta_of(m)
	end
	local ops =
		ctl(hotty.delta("x", { hotty.attr("a", "title", "T"), hotty.morph(nil, "<p id=b></p>"), hotty.reveal_op("a") }))
	eq(#ops, 3)
	eq(ops[1].op, "attr")
	eq(ops[1].target, "a")
	eq(ops[1].key, "title")
	eq(ops[1].value, "T")
	eq(ops[2].target, nil)
	eq(ops[3].value, nil)
	local function fails(body, detail, at, what)
		local got, err = read(body)
		eq(got, nil, what)
		eq(err.code, "EINVAL", what)
		eq(err.detail, detail, what)
		eq(err.op, at, what)
		eq(err.re, "delta", what)
		eq(err.surface, "x", what)
	end
	fails(mp.pack({ ops = mp.array({}) }), "no ops", nil, "no ops")
	fails(mp.pack({}), "no ops", nil, "no ops key")
	fails("\1", "body does not decode", nil, "not a map")
	fails("", "body does not decode", nil, "no body")
	fails(mp.pack({ ops = 5 }), "body does not decode", nil, "ops that is no array")
	fails(
		mp.pack({ ops = { { op = "text", t = "a", v = "x" }, 7 } }),
		"op is not a map of strs",
		1,
		"an op that is no map"
	)
	fails(mp.pack({ ops = { mp.array({ "text" }) } }), "op is not a map of strs", 0, "an array for an op")
	fails(mp.pack({ ops = { { op = "text", t = 1, v = "x" } } }), "op is not a map of strs", 0, "an int for t")
	fails(
		mp.pack({ ops = { { op = "remove", t = "a" }, { op = "text", t = "a", v = mp.array({}) } } }),
		"op is not a map of strs",
		1,
		"an array for v"
	)
	fails(mp.pack({ ops = { { op = "zoom", t = "a" } } }), "unknown op zoom", 0, "an unknown op")
	fails(mp.pack({ ops = { { op = "remove", t = "a" }, { op = "text", v = "x" } } }), "missing t", 1, "no t")
	fails(mp.pack({ ops = { { op = "remove", t = "" } } }), "missing t", 0, "an empty t")
	fails(mp.pack({ ops = { { op = "attr", t = "a", v = "x" } } }), "missing k", 0, "no k")
	fails(mp.pack({ ops = { { op = "reveal", t = "a", v = "middle" } } }), "reveal middle", 0, "reveal middle")
	-- A morph with no target is fine; a value an op does not take is ignored,
	-- as is a key the SDK does not know.
	eq(#read(mp.pack({ ops = { { op = "morph", v = "<p id=a>" }, { op = "remove", t = "a", v = "x", z = 1 } } })), 2)
	local not_delta = hotty.decoder()
	local _, m = not_delta:feed(hotty.hide("x"))
	local got, err = hotty.delta_of(m)
	eq(got, nil)
	eq(err.detail, "not a delta command")
end)

-- A nil, a key that is not a str or a key given twice, anywhere, and the
-- body does not decode (SPEC §3.3): msgpack.decode fails it.
test("bodies: a nil, a key that is not a str or a key given twice, in any field", function()
	eq(
		ev("click", hex("82 a5 76616c7565 a1 61 a5 76616c7565 a1 61")):value(),
		nil,
		"a known field given twice, the same"
	)
	eq(
		ev("click", hex("82 a5 76616c7565 a1 61 a6 667574757265 82 a1 61 01 d9 01 61 01")):value(),
		nil,
		"a key given twice in a field the SDK does not know"
	)
	eq(ev("click", mp.pack({ value = mp.NIL, href = "#x" })):link(), nil, "nil in a known field")
	eq(
		ev("click", mp.pack({ href = "#x", future = { 1, mp.NIL } })):link(),
		nil,
		"nil in a field the SDK does not know"
	)
	eq(caps(hex("82 a1 76 a3 302e36 a8 6665617475726573 92 a1 61 c0")), nil, "nil at an array's end")
	eq(caps(hex("82 a1 76 a3 302e36 01 02")), nil, "a key that is not a str where fields are read")
	eq(caps(hex("82 a1 76 a3 302e36 a8 6665617475726573 81 01 a1 61")), nil, "a map keyed 1 to n for an array")
	eq(
		caps(hex("82 a1 76 a3 302e36 a6 667574757265 81 c4 01 78 a1 61")),
		nil,
		"a bin key in a field the SDK does not know"
	)
end)

-- A known field is read by its type, as msgpack tells kinds apart: an
-- int, a str, a bool and a map unmarked, a float and an array marked so;
-- a bin, a timestamp or an extension of another type, which kinds marks,
-- is no field's type (docs/plx.md).
test("typed reading: a known field of another kind fails the body", function()
	local V = "a1 76 a3 302e36 " -- v: "0.6"
	-- A body of v and n - 1 fields more.
	local function cap(n, h)
		return caps(hex(string.format("%02x ", 0x80 + n) .. V .. h))
	end
	-- What a host sends decodes, and an unknown field of any kind is skipped.
	local c = cap(
		5,
		"a8 6665617475726573 90" -- features: []
			.. " a6 6c696d697473 80" -- limits: {}
			.. " a7 63656c6c637373 82 a1 77 cb 4022000000000000 a1 68 cb 4032000000000000" -- cellcss: {w: 9.0, h: 18.0}
			.. " a5 7363616c65 cb 4000000000000000" -- scale: 2.0
	)
	ok(c and #c.features == 0, "an empty array")
	ok(next(c.limits) == nil, "an empty map")
	eq(c.cell_css.h, 18)
	eq(c.scale, 2)
	c = cap(2, "a8 6665617475726573 91 a5 686f766572") -- features: ["hover"]
	ok(c and c:has("hover"))
	c = cap(
		7,
		"a1 61 c4 01 78 a1 62 d6 ff 00000001 a1 63 d4 05 00 a1 64 cb 3ff0000000000000 a1 65 90 a1 66 92 c4 00 d4 05 00"
	)
	eq(c and c.v, "0.6", "unknown fields of every kind")
	eq(c.raw.a, "x")
	eq(cap(3, "a3 6e6574 81 a1 61 90 a3 6e6574 80"), nil, "a key given twice")
	eq(caps(hex("de 0001 " .. V)).v, "0.6", "a map 16")
	eq(caps(hex("df 00000001 " .. V)).v, "0.6", "a map 32")

	for _, x in ipairs({
		{ "a1 76 c4 03 302e36", "a bin for a str" },
		{ "a1 76 d6 ff 00000001", "a timestamp for a str" },
		{ "a1 76 d4 05 00", "an extension for a str" },
		{ "a1 76 91 a3 302e36", "an array for a str" },
	}) do
		eq(caps(hex("81 " .. x[1])), nil, x[2])
	end
	for _, x in ipairs({
		{ "a8 6665617475726573 80", "an empty map for an array" },
		{ "a8 6665617475726573 81 a1 61 a1 61", "a map for an array" },
		{ "a8 6665617475726573 c4 01 61", "a bin for an array" },
		{ "a8 6665617475726573 d6 ff 00000001", "a timestamp for an array" },
		{ "a8 6665617475726573 d4 05 00", "an extension for an array" },
		{ "a8 6665617475726573 92 a1 61 d4 05 00", "an extension at an array's end" },
		{ "a8 6665617475726573 93 a1 61 d4 05 00 a1 62", "an extension before an element" },
		{ "a8 6665617475726573 91 d4 05 00", "an array of an extension" },
		{ "a8 6665617475726573 92 a1 61 c4 01 62", "a bin in an array of strs" },
		{ "a8 6665617475726573 91 d6 ff 00000001", "a timestamp in an array of strs" },
		{ "a8 6665617475726573 91 90", "an array in an array of strs" },
		{ "a7 63656c6c637373 90", "an empty array for a map" },
		{ "a7 63656c6c637373 92 09 12", "an array for a map" },
		{ "a7 63656c6c637373 d6 ff 00000001", "a timestamp for a map" },
		{ "a7 63656c6c637373 c7 0c ff 00000000 0000000000000001", "a timestamp of 12 bytes for a map" },
		{ "a7 63656c6c637373 d4 05 00", "an extension for a map" },
		{ "a7 63656c6c637373 c4 00", "a bin for a map" },
		{ "a7 63656c6c637373 82 a1 77 09 a1 68 cb 4032000000000000", "an int for a float" },
		{ "a7 63656c6c637373 82 a1 77 cb 4022000000000000 a1 68 d4 05 00", "an extension for a float" },
		{ "a7 63656c6c637373 82 a1 77 cb 4022000000000000 a1 68 d6 ff 00000001", "a timestamp for a float" },
		{ "a7 63656c6c637373 82 a1 77 cb 4022000000000000 a1 68 c4 01 12", "a bin for a float" },
		{ "a6 6c696d697473 90", "an empty array for a map of ints" },
		{ "a6 6c696d697473 d6 ff 00000001", "a timestamp for a map of ints" },
		{ "a6 6c696d697473 81 a1 61 d4 05 00", "an extension in a map of ints" },
		{ "a6 6c696d697473 82 a1 61 01 a1 62 d4 05 00", "an extension after an int" },
		{ "a6 6c696d697473 81 a1 61 cb 3ff0000000000000", "a float in a map of ints" },
		{ "a3 6e6574 81 a1 61 80", "an empty map for an array, in a map" },
		{ "a3 6e6574 81 a1 61 91 c4 01 61", "a bin, deeper" },
		{ "a5 7363616c65 02", "an int for a float" },
		{ "a5 7363616c65 d4 05 00", "an extension for a float" },
		{ "a3 6d6f64 d4 05 00", "an extension for a str" },
		{ "a3 6d6f64 01", "an int for a str" },
	}) do
		eq(cap(2, x[1]), nil, x[2])
	end
	ok(cap(2, "a3 6e6574 81 a1 61 90"), "an empty array, in a map")
	eq(caps(hex("92 a1 76 a3 302e36")), nil, "an array for the body")
	eq(caps(hex("91 81 a1 76 a3 302e36")), nil, "a map in an array for the body")
	eq(hotty.caps(hex("92 a1 76 a3 302e36")), nil, "an array for the body, as plx relays it")

	local function detail(kind, h)
		return ev(kind, hex(h)).detail
	end
	eq(next(detail("click", "82 a4 68726566 a2 2378 a5 76616c7565 d4 05 00")), nil, "an extension for a str")
	eq(next(detail("click", "81 a5 76616c7565 c4 01 61")), nil, "a bin for a str")
	eq(next(detail("click", "81 a5 76616c7565 d6 ff 00000001")), nil, "a timestamp for a str")
	eq(next(detail("change", "82 a7 636865636b6564 d4 05 00 a5 76616c7565 a1 61")), nil, "an extension for a bool")
	-- fields: [["a", "x"]], and what breaks it
	eq(next(detail("submit", "81 a6 6669656c6473 91 92 a1 61 d4 05 00")), nil, "an extension in a pair")
	eq(next(detail("submit", "81 a6 6669656c6473 91 92 a1 61 c4 01 78")), nil, "a bin in a pair")
	eq(next(detail("submit", "81 a6 6669656c6473 81 a1 61 a1 78")), nil, "a map for the pairs")
	eq(next(detail("submit", "81 a6 6669656c6473 91 81 a1 61 a1 78")), nil, "a map for a pair")
	eq(detail("submit", "81 a6 6669656c6473 91 92 a1 61 a1 78").fields[1][2], "x", "a pair")
	eq(next(detail("dragend", "81 a4 6d6f6473 d4 05 00")), nil, "an extension for mods")
	eq(next(detail("dragend", "81 a4 6d6f6473 a1 31")), nil, "a str for mods")
	eq(next(detail("click", "81 a4 6d6f6473 cb 4000000000000000")), nil, "a float for mods")
	eq(next(detail("click", "81 a4 61726561 90")), nil, "an empty array for an area")
	eq(
		next(detail("caps", "81 a7 63656c6c637373 82 a1 77 cb 4000000000000000 a1 68 d6 ff 00000001")),
		nil,
		"a timestamp for a float"
	)
	eq(detail("click", "82 a5 76616c7565 a1 61 a6 667574757265 d4 05 00").value, "a", "an unknown field's extension")
	eq(detail("dragend", "82 a1 63 01 a4 6d6f6473 05").mods, 5, "mods")
	eq(next(detail("click", "92 a5 76616c7565 a1 61")), nil, "an array for the body")
end)

test("caps: from a body's bytes, as plx relays them", function()
	local c = hotty.caps(mp.pack({
		v = "0.6",
		scale = mp.float(2),
		cellcss = { w = mp.float(9), h = mp.float(18) },
		features = { "count" },
		future = { 1, "x" },
	}))
	eq(c.v, "0.6")
	eq(c.scale, 2)
	eq(c.cell_css.w, 9)
	eq(c.cell_css.h, 18)
	eq(c:has("count"), true)
	eq(c:has("menu"), false)
	eq(c.raw.future[1], 1, "raw has the fields the SDK does not know")
	eq(hotty.caps(""), nil)
	eq(hotty.caps(nil), nil)
	eq(hotty.caps("\1"), nil, "not a map")
	eq(hotty.caps(mp.pack({ v = "0.6", scale = 2 })), nil, "an int for a float")
	eq(hotty.caps(mp.pack({ v = "0.6", cellcss = { w = 9, h = 18 } })), nil, "ints for a cell's floats")
	eq(hotty.caps(mp.pack({ v = "0.6" })).cell_css, nil, "none when the host said none")
	eq(#hotty.caps(mp.pack({ v = "0.6" })).features, 0)
	eq(hotty.caps(mp.pack({ v = "0.6", features = "menu" })), nil, "a str for an array")
	eq(caps(""), nil, "an ok reply to q with no body")
end)

-- inflate ---------------------------------------------------------------------

test("inflate: what Python's zlib made", function()
	for _, c in ipairs(require("zlib_fixtures")) do
		local data, stream = base64.decode(c[2]), base64.decode(c[3])
		local out, err = inflate.zlib(stream)
		eq(out, data, c[1] .. (err and (" (" .. err .. ")") or ""))
	end
end)

local function adler32(s)
	local a, b = 1, 0
	for i = 1, #s do
		a = (a + s:byte(i)) % 65521
		b = (b + a) % 65521
	end
	return b * 65536 + a
end

local function be32(n)
	return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

-- A zlib stream of stored blocks of at most 65535 bytes, built by hand.
local function stored(data)
	local parts, i = { "\120\1" }, 1
	repeat
		local piece = data:sub(i, i + 65534)
		i = i + #piece
		local last = i > #data and 1 or 0
		local len = #piece
		local nlen = 65535 - len
		parts[#parts + 1] = string.char(last, len % 256, math.floor(len / 256), nlen % 256, math.floor(nlen / 256))
			.. piece
	until i > #data
	parts[#parts + 1] = be32(adler32(data))
	return require("hotty.join")(parts)
end

test("inflate: stored blocks past 65535 bytes", function()
	local data = bytes(140000, 9)
	eq(inflate.zlib(stored(data)), data)
end)

test("inflate: malformed streams", function()
	local good = stored("hello")
	ok(inflate.zlib(good) == "hello")
	ok(inflate.zlib("") == nil, "empty")
	ok(inflate.zlib("\120\2" .. good:sub(3)) == nil, "a header whose check fails")
	ok(inflate.zlib(good:sub(1, -2) .. "x") == nil, "a checksum that does not match")
	ok(inflate.zlib(good:sub(1, 6)) == nil, "cut short")
	ok(inflate.zlib("\120\156\7\0") == nil, "a reserved block type")
end)

-- What a host's own hotty.inflate must do too (docs/plx.md).
test("inflate: the edges a native hotty.inflate keeps", function()
	local good = stored("hello")
	eq(inflate.zlib(good .. "after"), "hello", "bytes after the checksum")
	-- FDICT set, and the header check made good again.
	ok(inflate.zlib("\120\187" .. good:sub(3)) == nil, "a preset dictionary")
	ok(inflate.zlib("\136\28" .. good:sub(3)) == nil, "a window past 32 KiB")
	local max = inflate.MAX
	inflate.MAX = 4
	local out, err = inflate.zlib(good)
	inflate.MAX = max
	eq(out, nil, "more than MAX bytes")
	eq(type(err), "string")
end)

test("inflate: max", function()
	local data = bytes(1000, 3)
	eq(inflate.zlib(stored(data), 1000), data)
	local out, err = inflate.zlib(stored(data), 999)
	eq(out, nil, "past max")
	eq(type(err), "string")
end)

-- What a peer sends is bounded before it is held: a message by the
-- decoder's max, after base64 and zlib, and a chunked one as its chunks
-- come (plexos HOTTY-INFLATE-01).
test("decoder: max", function()
	local function deflated(n)
		return base64.encode(stored(string.rep("\0", n)))
	end
	for _, c in ipairs({ { 1000, hotty.INVALID }, { 2000, hotty.COMPLETE }, { 1999, hotty.INVALID } }) do
		local dec = hotty.decoder({ max = c[1] })
		eq(dec:feed("\27]7279;a=res:id=x:type=text/plain:o=z;" .. deflated(2000) .. "\27\\"), c[2], "max " .. c[1])
	end
	eq(hotty.decoder().max, hotty.DEFAULT_MAX)
	eq(hotty.decoder({ max = 0 }).max, hotty.DEFAULT_MAX)
	local dec = hotty.decoder({ max = 4 })
	eq(dec:feed("\27]7279;a=res:id=x:type=text/plain;" .. base64.encode("abcd") .. "\27\\"), hotty.COMPLETE)
	eq(dec:feed("\27]7279;a=res:id=x:type=text/plain;" .. base64.encode("abcde") .. "\27\\"), hotty.INVALID)
	-- A custom inflate is given the max, and what it makes past it is refused.
	local given
	dec = hotty.decoder({
		max = 4,
		inflate = function(_, max)
			given = max
			return "abcde"
		end,
	})
	eq(dec:feed("\27]7279;a=res:id=x:type=text/plain:o=z;" .. base64.encode("z") .. "\27\\"), hotty.INVALID)
	eq(given, 4)
end)

test("decoder: a chunked message past max is dropped as it comes, and counted once", function()
	local dec = hotty.decoder({ max = 1024 })
	local chunk = string.rep("A", 400) -- 300 bytes each
	eq(dec:feed("\27]7279;a=res:id=x:type=text/plain:m=1;" .. chunk .. "\27\\"), hotty.PARTIAL)
	for i = 1, 10 do
		eq(dec:feed("\27]7279;m=1;" .. chunk .. "\27\\"), hotty.PARTIAL, "chunk " .. i)
	end
	eq(dec.invalid, 1)
	eq(#dec.pending.pieces, 0, "nothing held")
	eq(dec:feed("\27]7279;m=0;" .. chunk .. "\27\\"), hotty.INVALID)
	eq(dec.invalid, 1)
	-- A message after it decodes as usual.
	local r, m = dec:feed("\27]7279;a=hide:s=x\27\\")
	eq(r, hotty.COMPLETE)
	eq(m.control.a, "hide")
	-- A dropped message that another interrupts is counted once.
	dec:feed("\27]7279;a=res:id=x:type=text/plain:m=1;" .. string.rep("A", 2000) .. "\27\\")
	eq(dec:feed("\27]7279;a=hide:s=x\27\\"), hotty.COMPLETE)
	eq(dec.invalid, 2)
	-- A malformed one too.
	dec:feed("\27]7279;a=res:id=x:type=text/plain:m=1;" .. string.rep("A", 2000) .. "\27\\")
	eq(dec:feed("\27]7279;a b\27\\"), hotty.INVALID)
	eq(dec.invalid, 4)
end)

test("decoder: o=z is inflated, and bad zlib is malformed", function()
	local dec = hotty.decoder()
	local z = base64.encode(stored("<p>hi</p>"))
	local r, m = dec:feed("\27]7279;a=doc:s=x:o=z;" .. z .. "\27\\")
	eq(r, hotty.COMPLETE)
	eq(m.payload, "<p>hi</p>")
	eq(m.control.o, nil)
	r = dec:feed("\27]7279;a=doc:s=x:o=z;" .. base64.encode("not zlib") .. "\27\\")
	eq(r, hotty.INVALID)
	eq(dec.invalid, 1)
	local custom = hotty.decoder({
		inflate = function()
			return "mine"
		end,
	})
	r, m = custom:feed("\27]7279;a=doc:s=x:o=z;" .. z)
	eq(m.payload, "mine")
end)

-- seams -----------------------------------------------------------------------

-- A host may preload its own hotty.base64, hotty.inflate and hotty.msgpack
-- (docs/plx.md): init.lua reaches them only through require.
test("seams: init.lua uses the hotty.base64, hotty.inflate and hotty.msgpack it is given", function()
	local calls = { encode = 0, decode = 0, zlib = 0, msgpack = 0 }
	local names = { "hotty", "hotty.base64", "hotty.inflate", "hotty.msgpack" }
	local saved = {}
	for i, name in ipairs(names) do
		saved[i] = package.loaded[name]
	end
	package.loaded["hotty.base64"] = {
		encode = function(s)
			calls.encode = calls.encode + 1
			return base64.encode(s)
		end,
		decode = function(s)
			calls.decode = calls.decode + 1
			return base64.decode(s)
		end,
	}
	package.loaded["hotty.inflate"] = {
		zlib = function(s)
			calls.zlib = calls.zlib + 1
			return inflate.zlib(s)
		end,
	}
	-- Its answer whatever the bytes after the first, which says a map (the
	-- whole value is not marked): a body that is no msgpack reads.
	local given = {
		decode = function()
			calls.msgpack = calls.msgpack + 1
			local cell = { w = 7, h = 7 }
			return { v = "given", cellcss = cell }, { [cell] = { w = "float", h = "float" } }
		end,
	}
	package.loaded["hotty.msgpack"] = given
	package.loaded["hotty"] = nil
	local loaded, fresh = pcall(require, "hotty")
	for i, name in ipairs(names) do
		package.loaded[name] = saved[i]
	end
	ok(loaded, tostring(fresh))
	eq(fresh.doc("x", "<p>hi</p>"), hotty.doc("x", "<p>hi</p>"))
	eq(calls.encode, 1, "encode")
	local r, m = fresh.decoder():feed("\27]7279;a=ev:s=x:e=click;" .. base64.encode("\128") .. "\27\\")
	eq(r, hotty.COMPLETE)
	eq(m.payload, "\128")
	eq(calls.decode, 1, "decode")
	r, m = fresh.decoder():feed("\27]7279;a=doc:s=x:o=z;" .. base64.encode(stored("<p>hi</p>")) .. "\27\\")
	eq(m.payload, "<p>hi</p>")
	eq(calls.zlib, 1, "zlib")
	r, m = fresh.decoder():feed(fresh.encode({ { "a", "ok" }, { "n", "1" }, { "re", "q" } }, "\128not msgpack"))
	eq(m:reply():caps().v, "given")
	eq(calls.msgpack, 1, "msgpack")
	eq(fresh.caps("\128not msgpack").cell_css.w, 7)
	eq(calls.msgpack, 2)
	eq(fresh.msgpack, given)
end)

-- encode ----------------------------------------------------------------------

test("encode: a compressor given is used only where it pays", function()
	local calls = 0
	local function compress(s)
		calls = calls + 1
		return "short"
	end
	local small = hotty.encode({ { "a", "doc" } }, string.rep("a", 255), { compress = compress })
	eq(calls, 0, "under 256 bytes")
	ok(not small:find("o=z"))
	local big = hotty.encode({ { "a", "doc" }, { "q", "2" } }, string.rep("a", 256), { compress = compress })
	eq(big, "\27]7279;a=doc:q=2:o=z;" .. base64.encode("short") .. "\27\\")
	local worse = hotty.encode({ { "a", "doc" } }, string.rep("a", 300), {
		compress = function(s)
			return s .. "!"
		end,
	})
	ok(not worse:find("o=z"), "not when it makes it larger")
end)

test("encode: a 1 MiB document chunks, and decodes back", function()
	local html = bytes(1048576, 5)
	local out = hotty.doc("big", html)
	local sc, dec = hotty.scanner(), hotty.decoder()
	local result, m
	local n = 0
	for _, s in ipairs(sc:feed(out)) do
		eq(s.kind, "osc")
		n = n + 1
		result, m = dec:feed(s.data)
	end
	eq(n, math.ceil(math.ceil(1048576 / 3) * 4 / 4096))
	eq(result, hotty.COMPLETE)
	eq(m.payload, html)
	eq(m.control.q, nil, "q=1 is implied")
	-- A further chunk carries only m (SPEC §3.4).
	local seen = 0
	for i, s in ipairs(sc:feed(out)) do
		local ctl = s.data:match("^\27%]7279;([^;]*)")
		if i == 1 then
			eq(ctl, "a=doc:s=big:m=1")
		else
			eq(ctl, i == n and "m=0" or "m=1", "chunk " .. i)
		end
		seen = seen + 1
	end
	eq(seen, n)
end)

test("encode: values are cleaned; numbers and booleans as tostring", function()
	eq(hotty.clean_value("a:b;c=d"), "a_b_c_d")
	eq(hotty.clean_value("é😀x"), "__x", "one _ for each code point")
	eq(hotty.clean_value("\255\254x"), "__x", "one _ for each byte that is not UTF-8")
	eq(hotty.clean_value("\226\130x"), "__x", "a sequence cut short is bytes that are not UTF-8")
	eq(hotty.clean_value(42), "42")
	eq(hotty.clean_value(true), "true")
end)

-- commands --------------------------------------------------------------------

test("place: the window rules", function()
	local function ctl(pl)
		local _, m = hotty.decoder():feed(hotty.place("s", pl))
		return m.control
	end
	eq(ctl({ cols = 10, rows = 3, window = { x = 0, y = 0, w = 0, h = 0 } }).x, nil, "all 0 is none")
	eq(ctl({ cols = 10, rows = 3, window = { x = 0, y = 0, w = 10, h = 3 } }).x, nil, "the whole surface")
	eq(ctl({ cols = 10, rows = 3, window = { x = 0, y = 1, w = 10, h = 2 } }).h, "2")
	eq(ctl({ cols = 10, window = { x = 0, y = 0, w = 10, h = 3 } }).h, "3", "with r=auto, always")
	eq(ctl({ cols = 10, z = 0, press = false }).z, nil)
	eq(ctl({ cols = 10, z = -1000 }).z, "-1000")
	eq(ctl({ cols = 10, rows = 2.0 }).r, "2", "a whole float is written as an integer")
end)

test("place_at: no leading zeros, and the placement given is left as it was", function()
	local pl = { cols = 5 }
	local out = hotty.place_at("s", 0, 9, pl)
	eq(out:sub(1, 9), "\27" .. "7\27[10;1H")
	eq(pl.keep_cursor, nil)
end)

test("reply options: q wins over n in either order; each key once", function()
	local _, m = hotty.decoder():feed(hotty.hide("s", { q = 1, n = 7 }))
	eq(m.control.q, "1")
	eq(m.control.n, "7")
	local count = 0
	for _, k in ipairs(m.keys) do
		count = count + ((k == "q" or k == "n") and 1 or 0)
	end
	eq(count, 2)
end)

test("doc's scroll: the axes as given; nil and 0 send no key", function()
	local function control(opts)
		local _, m = hotty.decoder():feed(hotty.doc("s", "<p>", opts))
		return m.control
	end
	eq(control({ scroll = hotty.SCROLL_VERTICAL + hotty.SCROLL_HORIZONTAL }).scroll, "3")
	eq(control({ scroll = hotty.scroll_horizontal }).scroll, "2")
	eq(control({ scroll = 4 }).scroll, "4", "for the host to judge")
	eq(control({}).scroll, nil)
	eq(control().scroll, nil)
end)

test("query: the SDK's version, and late after it", function()
	eq(hotty.query(), "\27]7279;a=q:n=1:v=0.11,0.12,0.13\27\\\27[c")
	eq(hotty.query(3, { late = true }), "\27]7279;a=q:n=3:v=0.11,0.12,0.13:late=1\27\\\27[c")
	eq(hotty.withdraw_late(), "\27]7279;a=q:q=2\27\\", "no version")
	local last = hotty.CODES[#hotty.CODES]
	eq(last, hotty.EVERSION)
	eq(last, "EVERSION")
end)

test("reply options: q goes out only where the wire does not imply it (SPEC §3.5)", function()
	local function control(cmd)
		local _, m = hotty.decoder():feed(cmd)
		return m.control
	end
	eq(control(hotty.doc("s", "<p>")).q, nil, "q=1 is the default")
	eq(control(hotty.doc("s", "<p>", { q = 1 })).q, nil)
	eq(control(hotty.doc("s", "<p>", { n = 4 })).q, nil, "n alone asks for the reply")
	eq(control(hotty.doc("s", "<p>", { n = 4 })).n, "4")
	eq(control(hotty.doc("s", "<p>", { n = 4, q = 1 })).q, "1", "q=1 is not implied with n")
	eq(control(hotty.doc("s", "<p>", { q = 0 })).q, "0", "q=0 is not implied without n")
	eq(control(hotty.doc("s", "<p>", { q = 2 })).q, "2")
	eq(control(hotty.hide("s")).q, "2")
	eq(control(hotty.hide("s", { n = 3 })).q, nil, "n implies q=0, whatever the default")
	eq(control(hotty.hide("s", { n = 3, q = 2 })).q, "2")
	eq(control(hotty.hide("s", { n = 3, q = 0 })).q, nil)
	eq(control(hotty.delta("s", {})).q, "2")
	eq(control(hotty.menu(nil)).q, "2")
end)

test("place: p, f and v are on (1), off (0) or absent, and belong to the surface (SPEC §5.2)", function()
	local function control(pl)
		local _, m = hotty.decoder():feed(hotty.place("s", pl))
		return m.control
	end
	local c = control({ cols = 10, press = true, fit = false })
	eq(c.p, "1")
	eq(c.f, "0")
	eq(c.v, nil, "absent sends nothing")
	c = control({ cols = 10, hover = false })
	eq(c.v, "0")
	eq(c.p, nil)
	eq(hotty.place("s", { cols = 10 }), hotty.place("s", { cols = 10, press = nil, fit = nil, hover = nil }))
	local keys = {}
	for _, k in
		ipairs(select(2, hotty.decoder():feed(hotty.place("s", { cols = 10, hover = true, press = true }))).keys)
	do
		keys[#keys + 1] = k
	end
	eq(table.concat(keys, " "), "a s c r p v", "p, f, v in this order, after z")
end)

test("place: backdrop is b=1 after z, and nothing when false or nil (SPEC §5.2)", function()
	local function keys(pl)
		local _, m = hotty.decoder():feed(hotty.place("s", pl))
		local out = {}
		for _, k in ipairs(m.keys) do
			out[#out + 1] = k .. "=" .. m.control[k]
		end
		return table.concat(out, " ")
	end
	eq(
		keys({ cols = 40, rows = 10, z = -3, press = true, keep_cursor = true, backdrop = true }),
		"a=place s=s c=40 r=10 z=-3 b=1 p=1 C=1",
		"after z, before p, f, v and C"
	)
	eq(keys({ cols = 10, backdrop = true }), "a=place s=s c=10 r=auto b=1", "with no z")
	eq(keys({ cols = 10, backdrop = false }), "a=place s=s c=10 r=auto", "false is above the cells: no b=0")
	eq(hotty.place("s", { cols = 10, backdrop = false }), hotty.place("s", { cols = 10 }), "false is nil")
	local pl = { cols = 80, rows = 24, backdrop = true }
	local out = hotty.place_at("s", 0, 0, pl)
	eq(out:sub(1, 8), "\27" .. "7\27[1;1H")
	local _, m = hotty.decoder():feed(out:sub(9, -3))
	eq(m.control.b, "1", "place_at keeps it")
	eq(m.control.C, "1")
	eq(pl.keep_cursor, nil, "and leaves the placement as it was")
end)

test("motion: fractional geometry, empty poses and tuple validation", function()
	local plan = {
		rev = 7,
		views = { { id = "v", r = { -0.125, 0.5, 80, 40 }, alpha = 0.25, world = true } },
		camera = { 0, 0, 1.25 },
		routes = { go = { views = {} } },
	}
	local _, m = hotty.decoder():feed(hotty.motion("scene", 20, 6, plan, { ack = 2 }))
	eq(m.control.ack, "2")
	local v = msgpack.decode(m.payload)
	eq(v.views[1].r[1], -0.125)
	eq(v.views[1].alpha, 0.25)
	eq(v.views[1].world, true)
	eq(v.camera[3], 1.25)
	eq(m.payload:find("\165views\144", 1, true) ~= nil, true)
	eq(ev("camera", mp.pack({ rev = 2, camera = { mp.float(0), mp.float(1) } })):rev(), nil)
	eq(pcall(hotty.motion, "s", 1, 1, { views = { [2] = {} } }), false)
	eq(pcall(hotty.motion, "s", 1, 1, { rev = 0 / 0 }), false)
end)

test("menu: a tree, each value in the smallest form; none leaves the program none", function()
	local function body(cmd)
		local _, m = hotty.decoder():feed(cmd)
		return m, msgpack.decode(m.payload)
	end
	local m, v = body(hotty.menu({
		label = "Files",
		items = {
			{ key = "space", label = "Leader", items = { { key = "q", label = "Quit", name = "quit" } } },
			{ label = "Reload", name = "reload", enabled = false },
		},
	}))
	eq(m.control.a, "menu")
	eq(m.control.q, "2")
	eq(m.control.show, nil)
	eq(v.label, "Files")
	eq(v.items[1].key, "space")
	eq(v.items[1].items[1].name, "quit")
	eq(v.items[1].items[1].enabled, true, "enabled when nil")
	eq(v.items[1].enabled, true)
	eq(v.items[2].enabled, false)
	eq(v.items[2].key, nil, "a key left out when empty")
	eq(v.items[2].items, nil, "items left out when there are none")
	-- The top level's items are always there, and an empty label is not.
	local _, e = body(hotty.menu({}))
	eq(e.label, nil)
	eq(#e.items, 0)
	local m2 = body(hotty.menu({}))
	eq(m2.payload, "\129\165items\144", "{items: []}")
	-- nil is no body.
	local m3 = body(hotty.menu(nil))
	eq(m3.payload, "")
	-- Show and hide.
	local m4, s4 = body(hotty.menu_show({ "space", "f" }))
	eq(m4.control.show, "1")
	eq(m4.control.q, "2")
	eq(s4.seq[2], "f")
	eq(m4.payload, "\129\163seq\146\165space\161f")
	eq(body(hotty.menu_show()).payload, "", "no keys, no body: the top level")
	eq(body(hotty.menu_show({})).payload, "")
	local m5 = body(hotty.menu_hide())
	eq(m5.control.show, "0")
	eq(m5.payload, "")
	-- A label of 32 bytes takes str 8.
	local m6 = body(hotty.menu({ label = string.rep("x", 32) }))
	eq(m6.payload:sub(1, 9), "\130\165label\217\32")
end)

test("touch: each area a map of c, r, w, h and drag, in that order; none leaves none (SPEC §9.6)", function()
	local function body(cmd)
		local _, m = hotty.decoder():feed(cmd)
		return m, m.payload ~= "" and msgpack.decode(m.payload) or nil
	end
	local m, v =
		body(hotty.touch({ { c = 2, r = 3, w = 10, h = 1, drag = "x" }, { c = 0, r = 5, w = 1, h = 4, drag = "y" } }))
	eq(m.control.a, "touch")
	eq(m.control.q, "2")
	eq(#v.areas, 2)
	eq(v.areas[2].drag, "y")
	eq(
		m.payload:sub(1, 26),
		"\129\165areas\146\133\161c\2\161r\3\161w\10\161h\1\164drag",
		"the first area, its keys in order"
	)
	eq(body(hotty.touch()).payload, "", "no areas, no payload")
	eq(body(hotty.touch({})).payload, "")
	eq(body(hotty.touch(nil, { n = 4 })).control.n, "4")
	eq(hotty.TOUCH_MAX, 256)
	-- Each int in the smallest form it fits, and read back as it was: the
	-- bytes it takes, where {"areas": [{"c": takes 11 before it, and "r", "w",
	-- "h" and "drag", each with its value, 16 after it.
	for _, t in ipairs({
		{ 0, 1 },
		{ 127, 1 },
		{ 128, 2 },
		{ 255, 2 },
		{ 256, 3 },
		{ 65535, 3 },
		{ 65536, 5 },
		{ 2 ^ 32 - 1, 5 },
		{ 2 ^ 32, 9 },
		{ 2 ^ 53 - 1, 9 },
		{ -1, 1 },
		{ -32, 1 },
		{ -33, 2 },
		{ -128, 2 },
		{ -129, 3 },
		{ -32768, 3 },
		{ -32769, 5 },
		{ -2 ^ 31, 5 },
		{ -2 ^ 31 - 1, 9 },
		{ -(2 ^ 53 - 1), 9 },
	}) do
		local n, size = t[1], t[2]
		local cmd, b = body(hotty.touch({ { c = n, r = 0, w = 1, h = 1, drag = "x" } }))
		eq(b.areas[1].c, n, "c " .. string.format("%.0f", n))
		eq(#cmd.payload - 11 - 16, size, "c " .. string.format("%.0f", n) .. " takes " .. size)
	end
end)

test("menu_of, menu_show_of, menu_level_of and menu_find: a host reads a menu", function()
	local function msg(body, ctl)
		local _, m = hotty.decoder():feed(hotty.encode(ctl or { { "a", "menu" } }, body))
		return m
	end
	local tree = hotty.menu_of(msg(mp.pack({
		label = "App",
		items = {
			{
				key = "space",
				label = "Leader",
				enabled = true,
				items = {
					{
						key = "f",
						label = "Files",
						enabled = true,
						items = { { key = "n", name = "new", enabled = true } },
					},
					{ key = "Mod+q", label = "Quit", name = "quit", enabled = true },
				},
			},
			{ label = "Reload", name = "reload" },
		},
	})))
	eq(tree.label, "App")
	eq(#tree.items, 2)
	eq(tree.items[1].items[1].items[1].name, "new")
	eq(tree.items[1].items[2].label, "Quit")
	eq(tree.items[2].key, "", "what the body leaves out is empty")
	eq(tree.items[2].enabled, false, "and enabled is false")
	eq(#tree.items[2].items, 0)
	-- None, an empty menu, and what is no menu.
	local none, err = hotty.menu_of(msg(nil))
	eq(none, nil)
	eq(err, nil, "no body leaves the program no menu")
	eq(#hotty.menu_of(msg(mp.pack({}))).items, 0)
	for _, bad in ipairs({
		mp.pack({ items = { 5 } }),
		mp.pack({ items = mp.array({ mp.array({}) }) }),
		mp.pack({ items = { { key = 1 } } }),
		mp.pack({ items = { { enabled = "yes" } } }),
		mp.pack({ label = 1 }),
		mp.pack({ items = { { items = { { name = 1 } } } } }),
		mp.pack({ items = {} }), -- a map for the array
		"\1",
	}) do
		local got, e = hotty.menu_of(msg(bad))
		eq(got, nil, "bad: " .. #bad)
		eq(e.code, "EINVAL")
		eq(e.re, "menu")
	end
	local _, notmenu = hotty.menu_of(msg(nil, { { "a", "hide" } }))
	eq(notmenu.detail, "not a menu command")
	-- Eight levels are the most.
	local function nested(n)
		local it = { name = "x", enabled = true }
		for _ = 2, n do
			it = { items = { it }, enabled = true }
		end
		return { items = { it } }
	end
	eq(hotty.menu_of(msg(mp.pack(nested(8)))).items[1].enabled, true, "eight deep")
	local got, e = hotty.menu_of(msg(mp.pack(nested(9))))
	eq(got, nil)
	eq(e.detail, "items nest deeper than eight")
	eq(e.code, "EINVAL")
	-- A show body.
	local seq = hotty.menu_show_of(msg(mp.pack({ seq = { "space", "f" } }), { { "a", "menu" }, { "show", "1" } }))
	eq(#seq, 2)
	eq(seq[1], "space")
	eq(#hotty.menu_show_of(msg(nil, { { "a", "menu" }, { "show", "1" } })), 0, "no body: the top level")
	eq(#hotty.menu_show_of(msg(mp.pack({}), { { "a", "menu" }, { "show", "1" } })), 0, "none in it")
	local bad_seq, e2 = hotty.menu_show_of(msg(mp.pack({ seq = { 1 } }), { { "a", "menu" }, { "show", "1" } }))
	eq(bad_seq, nil)
	eq(e2.code, "EINVAL")
	eq((hotty.menu_show_of(msg("\1"))), nil)
	-- The level the keys reach, compared as read_key reads them.
	eq(#hotty.menu_level_of(tree, nil, {}), 2, "the top level")
	local level = hotty.menu_level_of(tree, nil, { "space" })
	eq(level[1].key, "f")
	eq(#hotty.menu_level_of(tree, nil, { "space", "f" }), 1)
	eq(hotty.menu_level_of(tree, nil, { "space", "f", "n" }), nil, "n is no group")
	eq(hotty.menu_level_of(tree, nil, { "q" }), nil)
	eq(hotty.menu_level_of(tree, nil, { "" }), nil, "a key that does not parse")
	eq(hotty.menu_level_of(nil, nil, {}), nil)
	local modded = { items = { { key = "mod+k", items = { { key = "a", name = "a" } } } } }
	eq(hotty.menu_level_of(modded, nil, { "ctrl+k" })[1].name, "a", "mod is ctrl")
	eq(hotty.menu_level_of(modded, { mod = "super" }, { "ctrl+k" }), nil, "and super on a Mac")
	eq(hotty.menu_level_of(modded, { mod = "super" }, { "super+k" })[1].name, "a")
	eq(hotty.menu_level_of(modded, nil, { "Ctrl+K" })[1].name, "a", "typed keys are read, in any case")
	-- A pick's item, by name, depth first.
	eq(hotty.menu_find(tree, "new").key, "n")
	eq(hotty.menu_find(tree, "quit").label, "Quit")
	eq(hotty.menu_find(tree, "reload").label, "Reload")
	eq(hotty.menu_find(tree, "none"), nil)
	eq(hotty.menu_find(tree, ""), nil, "an item with no name is never found")
	eq(hotty.menu_find(nil, "x"), nil)
end)

test("replies and errors name a delta's failing op by its index", function()
	local _, m = hotty.decoder():feed(
		hotty.encode(
			{ { "a", "err" }, { "n", "3" }, { "s", "x" }, { "re", "delta" }, { "i", "2" } },
			mp.pack({ code = "ENOTARGET", detail = "t" })
		)
	)
	local r = m:reply()
	eq(r.op, 2)
	eq(r:err().op, 2)
	ok(tostring(r:err()):find("op 2", 1, true), tostring(r:err()))
	for _, i in ipairs({ "-1", "x", "1.5", "" }) do
		local _, m2 = hotty.decoder():feed(hotty.encode({ { "a", "err" }, { "re", "delta" }, { "i", i } }))
		eq(m2:reply().op, nil, "i=" .. i)
	end
	local _, m3 = hotty.decoder():feed(hotty.encode({ { "a", "ok" }, { "re", "delta" } }))
	eq(m3:reply().op, nil)
end)

test("events: mods are bits, 0 when absent; t is absent, not empty, where no element is meant", function()
	eq(ev("click", mp.pack({ mods = 5 })):mods(), 5)
	eq(ev("press", mp.pack({ mods = 8 })):mods(), 8)
	eq(ev("drag", mp.pack({ c = 1, r = 2, mods = 1 })):mods(), hotty.MOD_SHIFT)
	eq(ev("dragstart", mp.pack({ c = 1, r = 2 })):mods(), 0)
	eq(ev("change", mp.pack({ mods = 1 })):mods(), 0, "another kind carries none")
	eq(ev("click", ""):mods(), 0)
	eq(ev("click", mp.pack({ mods = "1" })):mods(), 0, "a str for an int: the detail does not decode")
	eq(hotty.MOD_SHIFT + hotty.MOD_ALT + hotty.MOD_CTRL + hotty.MOD_SUPER, 15)
	eq(hotty.MOD_ALT, 2)
	eq(hotty.MOD_CTRL, 4)
	eq(hotty.MOD_SUPER, 8)
	eq(hotty.MOD_CONTROL, nil, "renamed")
	eq(hotty.MOD_META, nil, "renamed")
	local d = ev("drag", mp.pack({ c = 1, r = 2, mods = 6, tx = 0 })):drag()
	eq(d.c, 1)
	eq(d.tx, 0)
	eq(d.keys, nil, "a drag's keys are the event's mods")
	local _, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" }, { "s", "f" }, { "e", "fit" } }, mp.pack({ r = 3 })))
	eq(m:event().target, "", "absent reads as empty")
	eq(hotty.EVENT_RESIZE, nil, "resize is gone")
end)

test("events: the kind of pointer, a drag's finger and cut, gestures and the wheel (SPEC §9, §9.8, §9.9)", function()
	eq(hotty.POINTER_MOUSE .. hotty.POINTER_PEN .. hotty.POINTER_TOUCH, "mousepentouch")
	eq(ev("press", mp.pack({ pointer = "touch" })):pointer(), hotty.POINTER_TOUCH)
	eq(ev("click", mp.pack({ mods = 1 })):pointer(), "", "the keyboard's")
	eq(ev("drag", mp.pack({ c = 1, r = 2, pointer = "pen" })):pointer(), "", "a drag's belongs to its dragstart")
	eq(ev("dragstart", mp.pack({ c = 1, r = 2, finger = 0, pointer = "touch" })):finger(), 0, "0 is a finger")
	eq(ev("dragstart", mp.pack({ c = 1, r = 2 })):finger(), nil, "a mouse's")
	eq(ev("dragend", mp.pack({ c = 1, r = 2, cut = true })):cut(), true)
	eq(ev("dragend", mp.pack({ c = 1, r = 2 })):cut(), false)
	eq(ev("drag", mp.pack({ c = 1, r = 2, cut = true })):cut(), false, "only a dragend")
	local g = ev("gesturestart", mp.pack({ c = 4, r = 1, fingers = 2, mods = 4, pointer = "touch" }))
	eq(g:gesture().scale, 1)
	eq(g:gesture().rotation, 0)
	eq(g:gesture().fingers, 2)
	eq(g:mods(), 4)
	eq(g:pointer(), "touch")
	g = ev("gesture", mp.pack({ c = 4, r = 1, fingers = 3, scale = mp.float(1.5), rotation = mp.float(-90), x = 2 }))
	eq(g:gesture().scale, 1.5)
	eq(g:gesture().rotation, -90)
	eq(g:gesture().angle, nil, "rotation only")
	eq(ev("gesture", mp.pack({ c = 4, r = 1, angle = mp.float(30) })):gesture().rotation, 30, "a 0.11 host's angle")
	eq(
		ev("gesture", mp.pack({ c = 4, r = 1, angle = mp.float(30), rotation = mp.float(45) })):gesture().rotation,
		45,
		"rotation wins"
	)
	eq(g:gesture().x, 2)
	eq(g:gesture().y, nil)
	eq(g:mods(), 0, "a gesture carries none")
	eq(ev("gesture", mp.pack({ c = 4, r = 1, scale = 2 })):gesture(), nil, "an int for a float")
	eq(ev("gestureend", mp.pack({ scale = mp.float(2) })):gesture(), nil, "no cell")
	local w = ev("wheel", mp.pack({ dy = mp.float(-40.5), c = 3, r = 0, mods = 4, pointer = "mouse", precise = true }))
	eq(w:wheel().dx, 0)
	eq(w:wheel().dy, -40.5)
	eq(w:wheel().precise, true)
	eq(w:mods(), hotty.MOD_CTRL)
	eq(ev("wheel", mp.pack({ dx = 1, c = 3, r = 0 })):wheel(), nil, "an int for a float")
	local _, m = hotty.decoder():feed(hotty.encode({ { "a", "ev" }, { "e", "pointer" } }, mp.pack({ pointer = "pen" })))
	eq(m:event():pointer(), hotty.POINTER_PEN)
	eq(m:event().surface, nil, "the terminal's")
end)

test("events: where and how fast, and where a release settles (SPEC §9.1, §9.8, §9.11)", function()
	eq(hotty.EVENT_WHEEL_END .. " " .. hotty.EVENT_COAST_CANCEL .. " " .. hotty.EVENT_AIM, "wheelend coastcancel aim")
	local f = mp.float
	local function xy(p)
		return p and (p.x .. " " .. p.y)
	end
	local d = ev(
		"dragend",
		mp.pack({ c = 1, r = 2, translation = { f(12.5), f(-3) }, velocity = { f(0), f(0) }, to = "left" })
	)
	eq(xy(d:translation()), "12.5 -3")
	eq(xy(d:velocity()), "0 0")
	eq(d:to(), "left")
	eq(d:origin(), nil, "a gestureend's")
	eq(d:drag().c, 1)
	d = ev("dragend", mp.pack({ c = 1, r = 2 }))
	eq(d:translation(), nil, "a 0.11 host's")
	eq(d:to(), "", "none")
	for _, bad in ipairs({ { f(1), 2 }, { f(1) }, { f(1), f(2), f(3) }, mp.array({}) }) do
		eq(ev("dragend", mp.pack({ c = 1, r = 2, translation = bad })):drag(), nil, "no pair of floats")
	end
	eq(ev("drag", mp.pack({ c = 1, r = 2, translation = { f(1), f(2) } })):translation(), nil, "only a dragend")
	eq(ev("click", mp.pack({ translation = 5, value = "v" })):value(), "v", "a field the kind does not carry")
	local g =
		ev("gestureend", mp.pack({ c = 1, r = 0, translation = { f(4), f(5) }, origin = { f(6), f(7) }, to = "2" }))
	eq(xy(g:translation()), "4 5")
	eq(xy(g:origin()), "6 7")
	eq(g:to(), "2")
	eq(ev("gestureend", mp.pack({ c = 1, r = 0, origin = { 6, f(7) } })):gesture(), nil, "an int in a pair")
	local w = ev("wheel", mp.pack({ dy = f(4), c = 3, r = 0, offset = { f(10), f(20) } }))
	eq(xy(w:offset()), "10 20")
	w = ev("wheelend", mp.pack({ translation = { f(0), f(-80) }, to = "down" }))
	eq(xy(w:translation()), "0 -80")
	eq(w:to(), "down")
	eq(xy(ev("coastcancel", mp.pack({ translation = { f(30), f(0) } })):translation()), "30 0")
	eq(ev("coastcancel", mp.pack({ to = "left" })):to(), "", "a coast settles nowhere")
	eq(ev("aim", mp.pack({ to = "back" })):to(), "back")
	eq(ev("aim", mp.pack({ to = 1 })):to(), "", "no string")
end)

test(
	"events: move, a click's step, a drag's points and pressure, a command's times (SPEC §9, §9.1, §9.4, §10.6)",
	function()
		eq(hotty.EVENT_MOVE, "move")
		local m = ev("move", mp.pack({ c = 3, r = 1, x = 5, mods = 4, pointer = "pen" }))
		eq(m:move().c, 3)
		eq(m:move().x, 5)
		eq(m:move().y, nil)
		eq(m:move().out, false)
		eq(m:mods(), hotty.MOD_CTRL)
		eq(m:pointer(), hotty.POINTER_PEN)
		eq(ev("move", mp.pack({ out = true })):move().out, true)
		eq(ev("move", mp.pack({ mods = 1 })):move(), nil, "no cell, not out")
		eq(ev("hover", mp.pack({ c = 1, r = 1 })):move(), nil, "a hover is no move")
		eq(ev("click", mp.pack({ x = 0 })):step().x, 0, "0 is a step")
		eq(ev("click", mp.pack({ x = 0 })):step().y, nil)
		eq(ev("click", mp.pack({ mods = 1 })):step(), nil, "the keyboard's")
		eq(ev("dragstart", mp.pack({ c = 1, r = 0, x = 2 })):step(), nil, "a drag's steps are its drag's")
		local d = ev(
			"drag",
			mp.pack({
				c = 2,
				r = 0,
				pts = mp.array({ mp.array({ 1, 2, 0 }), mp.array({ 3, 4, 70000 }) }),
				pressure = mp.array({ mp.float(0.5), mp.float(1) }),
			})
		):drag()
		eq(#d.points, 2)
		eq(d.points[2].x .. "," .. d.points[2].y .. "," .. d.points[2].ms, "3,4,70000")
		eq(d.pressure[1], 0.5)
		eq(d.pressure[2], 1, "a whole float is a float")
		eq(ev("drag", mp.pack({ c = 2, r = 0 })):drag().points, nil)
		eq(ev("drag", mp.pack({ c = 2, r = 0, pressure = mp.array({ 1 }) })):drag(), nil, "an int for a float")
		eq(ev("drag", mp.pack({ c = 2, r = 0, pts = mp.array({ mp.array({ 1, 2 }) }) })):drag(), nil, "two ints")
		eq(ev("command", mp.pack({ name = "undo", times = 3 })):command().times, 3)
		eq(ev("command", mp.pack({ name = "undo" })):command().times, 1, "1 when absent")
	end
)

test("ready, pace and ack: ack goes out last; edit's pace only when true (SPEC §9.10, SDK.md §3.4.2)", function()
	eq(hotty.ready(), "\27]7279;a=ready:q=2\27\\")
	eq(hotty.ready(""), hotty.ready(), "an empty surface is the stream")
	eq(hotty.ready("x", { ack = 3 }), "\27]7279;a=ready:s=x:q=2:ack=3\27\\")
	eq(hotty.edit({ "copy" }, { pace = false }), hotty.edit({ "copy" }), "pace=0 is no pace")
	eq(hotty.hit("x", 1, 2, { q = 1, ack = 0 }), "\27]7279;a=hit:s=x:c=1:r=2:q=1:ack=0\27\\")
	eq(
		hotty.place("x", { cols = 4, rows = 1, press = false, pace = true, keep_cursor = true }),
		"\27]7279;a=place:s=x:c=4:r=1:p=0:pace=1:C=1\27\\",
		"pace after v, before C"
	)
	eq(
		hotty.place("x", { cols = 4, rows = 1, pace = true, keep_keyboard = true, keep_cursor = true }),
		"\27]7279;a=place:s=x:c=4:r=1:pace=1:keep=1:C=1\27\\",
		"keep after pace, before C"
	)
	eq(
		hotty.place("x", { cols = 4, rows = 1, keep_keyboard = false }),
		"\27]7279;a=place:s=x:c=4:r=1\27\\",
		"keep_keyboard false sends nothing"
	)
end)

test(
	"ack_of and with_ack: a whole number in decimal, no leading zeros, set after every key but o and m (SDK.md §4.9)",
	function()
		eq(hotty.ack_of({ { "a", "ready" }, { "ack", "12" } }), 12)
		eq(hotty.ack_of(hotty.control({ { "ack", "0" } })), 0)
		for _, bad in ipairs({ "-1", "1.5", "", "x", "9007199254740992", "07", "00", "+1" }) do
			eq(hotty.ack_of({ ack = bad }), nil, bad)
		end
		eq(hotty.ack_of({ ack = "9007199254740991" }), 9007199254740991)
		local _, m = hotty.decoder():feed("\27]7279;a=ready:s=x:ack=4\27\\")
		eq(hotty.ack_of(m), 4)
		local list = hotty.with_ack({ { "a", "doc" }, { "ack", "1" }, { "s", "x" }, { "o", "z" }, { "m", "1" } }, 5)
		local keys = {}
		for i, p in ipairs(list) do
			keys[i] = p[1] .. "=" .. p[2]
		end
		eq(table.concat(keys, ":"), "a=doc:s=x:ack=5:o=z:m=1")
		local c = hotty.with_ack(hotty.control({ { "a", "ready" } }), 2)
		eq(c:get("ack"), "2")
		eq(c.keys[2], "ack")
	end
)

test(
	"acks: stamp keeps what is no command, puts ack before o and m, and ready answers the paced (SDK.md §4.9)",
	function()
		local acks = hotty.acks()
		local function read(s, e)
			local ctl = s and { { "a", "ev" }, { "s", s }, { "e", e } } or { { "a", "ev" }, { "e", e } }
			local _, m = hotty.decoder():feed(hotty.encode(ctl))
			acks:read(m:event())
		end
		read("x", "dragstart")
		read("x", "drag")
		eq(acks:count("x"), 2)
		eq(acks:count(), 0)
		eq(acks:stamp("\27]7279;a=doc:s=x:o=z;eJw=\27\\"), "\27]7279;a=doc:s=x:ack=2:o=z;eJw=\27\\")
		eq(
			acks:stamp("\27]7279;a=doc:s=x:m=1;QQ==\7\27]7279;m=0;QQ==\7"),
			"\27]7279;a=doc:s=x:ack=2:m=1;QQ==\7\27]7279;m=0;QQ==\7"
		)
		eq(acks:stamp("\27]8;;http://x\27\\a\27]8;;\27\\"), "\27]8;;http://x\27\\a\27]8;;\27\\", "another OSC")
		eq(acks:stamp("\27]7279;a=place:s=x:c=1"), "\27]7279;a=place:s=x:c=1", "unterminated: as it is")
		eq(acks:ready(), "", "x is not paced")
		acks:stamp(hotty.place("x", { cols = 4, rows = 1, pace = true }))
		eq(acks:ready(), "", "nothing read since the placement's ack")
		read("x", "drag")
		eq(acks:ready(), "\27]7279;a=ready:s=x:q=2:ack=3\27\\")
		eq(acks:ready(), "", "answered")
		acks:stamp(hotty.edit({ "copy" }, { pace = true }))
		read(nil, "command")
		read("x", "drag")
		eq(acks:ready(), "\27]7279;a=ready:q=2:ack=1\27\\\27]7279;a=ready:s=x:q=2:ack=4\27\\", "the stream first")
		acks:stamp(hotty.place("x", { cols = 4, rows = 1, pace = false }))
		read("x", "drag")
		eq(acks:ready(), "", "pace=0")
	end
)

test("features: named, and asked with has", function()
	eq(
		table.concat(hotty.FEATURES, " "),
		"passthrough hover count menu backdrop feedback motion cells zones padswipe parts keep"
	)
	eq(hotty.FEATURE_PARTS, "parts")
	eq(hotty.FEATURE_KEEP, "keep")
	eq(hotty.FEATURE_FEEDBACK, "feedback")
	eq(hotty.FEATURE_MENU, "menu")
	eq(hotty.FEATURE_BACKDROP, "backdrop")
	local c = hotty.caps(mp.pack({ v = hotty.VERSION, features = { "hover", "backdrop" } }))
	eq(c:has(hotty.FEATURE_BACKDROP), true)
	eq(hotty.caps(mp.pack({ v = hotty.VERSION, features = { "hover" } })):has(hotty.FEATURE_BACKDROP), false)
	eq(hotty.MENU_DEPTH, 8)
	eq(hotty.VERSION, "0.13")
	eq(table.concat(hotty.VERSIONS, " "), "0.11 0.12 0.13", "lowest first")
	eq(hotty.query_versions(), "0.11,0.12,0.13", "the query lists them lowest first")
	eq(hotty.speaks("0.11") and hotty.speaks("0.12"), true)
	eq(
		hotty.speaks("0.10")
			or hotty.speaks("0.9")
			or hotty.speaks("0.8")
			or hotty.speaks("0.1")
			or hotty.speaks("0.10.0")
			or hotty.speaks("0.5")
			or hotty.speaks("99.0")
			or hotty.speaks("0.11,0.12,0.13")
			or hotty.speaks(nil),
		false
	)
	eq(hotty.REVEAL_START, "start")
	eq(hotty.reveal("x", "t", hotty.REVEAL_NEAREST), hotty.reveal("x", "t"))
end)

test("keymap: prefix is the program's, and prefix tells which", function()
	local m = hotty.parse_keymap(nil, "ctrl+k=prefix g=program mod+j=prefix")
	eq(m:program("ctrl+k"), true)
	eq(m:prefix("ctrl+k"), true)
	eq(m:program("g"), true)
	eq(m:prefix("g"), false, "program is not prefix")
	eq(hotty.parse_keymap(nil, "arrow_down=prefix"):prefix("shift+arrow_down"), true, "the key without shift")
	eq(hotty.parse_keymap(nil, "g=prefix"):prefix("shift+g"), false, "but not for a character")
	eq(m:prefix("ctrl+j"), true, "mod is ctrl")
	eq(hotty.parse_keymap({ mod = "super" }, "mod+j=prefix"):prefix("ctrl+j"), false)
	eq(m:prefix(""), false)
	eq(m:prefix("mod+j"), false, "no pressed key has mod")
	local f = hotty.resolve(nil, "input", "arrow_left=prefix")
	eq(f:lookup("arrow_left"), nil, "not the field's")
	eq(hotty.read_key(nil, "Mod+a"), "ctrl+a")
	eq(hotty.read_key({ mod = "super" }, "Mod+a"), "super+a")
	eq(hotty.read_key({ mod = "super" }, "mod+super+a"), nil, "mod with super")
	eq(hotty.read_key({ mod = "ctrl" }, "mod+ctrl+a"), nil, "and with ctrl")
	eq(hotty.read_key(nil, "ctrl+"), nil)
	eq(hotty.parse_key("mod+a"), nil, "parse_key refuses mod")
	eq(hotty.read_key({ mod = "Meta" }, "mod+a"), "ctrl+a", "a mod that is neither is ctrl")
end)

test("sync takes commands as arguments or a list", function()
	local a, b = hotty.set_text("x", "a", "1"), hotty.set_text("x", "b", "2")
	eq(hotty.sync(a, b), hotty.sync({ a, b }))
	eq(hotty.sync(), "\27[?2026h\27[?2026l")
end)

-- names, control, errors ------------------------------------------------------

test("names", function()
	ok(hotty.valid_name("a-B_9"))
	ok(not hotty.valid_name(""))
	ok(not hotty.valid_name(string.rep("a", 65)))
	ok(hotty.valid_name(string.rep("a", 64)))
	ok(not hotty.valid_name("a b"))
	eq(hotty.surface_name("my card"), "my_card")
	eq(hotty.surface_name("café"), "caf_")
	eq(hotty.surface_name(""), "_")
	eq(hotty.surface_name(string.rep("é", 70)), string.rep("_", 64))
	eq(hotty.surface_name("ok"), "ok")
end)

test("control: ordered, set in place", function()
	local c = hotty.control({ { "a", "doc" }, { "s", "x" } })
	c:with("q", 1):with("s", "y")
	local v, present = c:get("s")
	eq(v, "y")
	eq(present, true)
	v, present = c:get("n")
	eq(v, nil)
	eq(present, false)
	eq(hotty.encode(c), "\27]7279;a=doc:s=y:q=1\27\\")
end)

test("errors: a reply's error names its code and detail", function()
	local _, m = hotty.decoder():feed(
		hotty.encode(
			{ { "a", "err" }, { "s", "x" }, { "re", "delta" } },
			mp.pack({ code = "ENOTARGET", detail = "go" })
		)
	)
	local e = m:reply():err()
	eq(e.code, "ENOTARGET")
	eq(e.detail, "go")
	eq(tostring(e), "hotty: ENOTARGET: go (re=delta, s=x)")
	local _, okm = hotty.decoder():feed("\27]7279;a=ok:re=del")
	eq(okm:reply():err(), nil)
end)

test("messages: an err with a body that does not decode has no code", function()
	for _, body in ipairs({
		"oops",
		mp.pack({ code = 22 }),
		mp.pack({ code = "EINVAL", detail = mp.NIL }),
		mp.pack({ code = "EINVAL", [1] = "x" }),
		mp.pack({ code = "EINVAL", detail = "x" }) .. "\0",
	}) do
		local _, m = hotty.decoder():feed(hotty.encode({ { "a", "err" }, { "re", "doc" } }, body))
		local r = m:reply()
		eq(r.ok, false)
		eq(r.code, nil)
		eq(r.detail, nil)
		eq(r:err().code, "")
		eq(m:event(), nil)
	end
end)

-- scanner ---------------------------------------------------------------------

local function scan_all(data, cuts, opts)
	local sc = hotty.scanner(opts)
	local segs, prev = {}, 0
	local function add(list)
		for _, s in ipairs(list) do
			local last = segs[#segs]
			if s.kind == "pass" and last and last.kind == "pass" then
				last.data = last.data .. s.data
			else
				segs[#segs + 1] = { kind = s.kind, data = s.data }
			end
		end
	end
	for _, c in ipairs(cuts) do
		add(sc:feed(data:sub(prev + 1, c)))
		prev = c
	end
	add(sc:feed(data:sub(prev + 1)))
	add(sc:flush())
	local parts = {}
	for _, s in ipairs(segs) do
		parts[#parts + 1] = s.kind .. ":" .. s.data
	end
	return table.concat(parts, "|"), sc.invalid
end

test("scanner: the limit counts no terminator", function()
	local body = string.rep("A", hotty.SCAN_MAX - 7) -- 7 for ESC ] 7 2 7 9 ;
	for _, term in ipairs({ "\27\\", "\7" }) do
		local seq = "\27]7279;" .. body .. term
		eq(#seq - #term, hotty.SCAN_MAX)
		local segs, invalid = scan_all(seq .. "k", {})
		eq(invalid, 0, "65536 bytes and " .. q(term))
		eq(segs, "osc:" .. seq .. "|pass:k")
		segs, invalid = scan_all("\27]7279;A" .. body .. term .. "k", {})
		eq(invalid, 1, "65537 bytes and " .. q(term))
		eq(segs, "pass:k")
	end
end)

test("scanner: the same segments however the stream is split", function()
	local pieces = {
		"key",
		"\27]7279;a=ev:s=f:e=click:t=go\27\\",
		"\27[A",
		"\27]7279;a=ok:n=1:re=q\7",
		"\27]11;rgb:0/0/0\27\\",
		"\27[?62;22c",
		"\27]7279;a=ok\27[B",
		"\27",
		"\27]7279;m=0;AAAA\27\\",
		"é",
		"\27]72790;x\7",
		"\27[?1u",
	}
	local seed = 11
	for round = 1, 200 do
		local parts = {}
		for i = 1, 6 do
			seed = (seed * 1103515245 + 12345) % 2147483648
			parts[i] = pieces[seed % #pieces + 1]
		end
		local data = table.concat(parts)
		for _, da1 in ipairs({ false, true }) do
			local whole, inv = scan_all(data, {}, { da1 = da1 })
			local every = {}
			for i = 1, #data - 1 do
				every[i] = i
			end
			local split, inv2 = scan_all(data, every, { da1 = da1 })
			eq(split, whole, "round " .. round)
			eq(inv2, inv, "round " .. round)
			for i = 1, #data - 1 do
				local s, n = scan_all(data, { i }, { da1 = da1 })
				eq(s, whole, "round " .. round .. " cut at " .. i)
				eq(n, inv)
			end
		end
	end
end)

test("scanner: a key is never kept waiting", function()
	local sc = hotty.scanner({ da1 = true })
	local segs = sc:feed("abc\27[A")
	eq(#segs, 1)
	eq(segs[1].data, "abc\27[A")
	eq(sc:holding(), "")
	sc:feed("\27]72")
	eq(sc:holding(), "\27]72")
	eq(sc:in_sequence(), false, "a prefix")
	sc:feed("79;a=ok")
	eq(sc:in_sequence(), true, "a sequence in progress")
	eq(sc:holding(), "\27]7279;a=ok")
	sc:flush()
	eq(sc:in_sequence(), false, "flushed")
	sc:feed("\27]7279;" .. string.rep("A", hotty.SCAN_MAX))
	eq(sc:in_sequence(), true, "one too long, being dropped")
	eq(sc:holding(), "")
end)

-- detector --------------------------------------------------------------------

test("detector: end is finish", function()
	local d = hotty.detector()
	d:start(0)
	d["end"](d, 10)
	eq(d.state, hotty.TEXT)
	eq(d.done, true)
	eq(d.deadline, nil)
end)

test("detector: start returns the query with its n", function()
	local d = hotty.detector({ n = 9 })
	eq(d:start(0), hotty.query(9))
	eq(d.deadline, 1500)
end)

test("detector: a reply to the query is a host only in the SDK's version", function()
	local function reply(ctl, body)
		local _, m = hotty.decoder():feed(hotty.encode(ctl, body))
		return m:reply()
	end
	for _, r in ipairs({
		reply({ { "a", "ok" }, { "n", "1" }, { "re", "q" } }, mp.pack({ v = "0.2" })),
		reply({ { "a", "ok" }, { "n", "1" }, { "re", "q" } }, mp.pack({ v = "0.5,0.6" })),
		reply({ { "a", "ok" }, { "n", "1" }, { "re", "q" } }, mp.pack({ v = "" })),
		reply({ { "a", "ok" }, { "n", "1" }, { "re", "q" } }),
		reply({ { "a", "err" }, { "n", "1" }, { "re", "q" } }),
		reply({ { "a", "err" }, { "n", "1" }, { "re", "q" } }, "not msgpack"),
	}) do
		local d = hotty.detector()
		d:start(0)
		eq(d:reply(r, 10), true, "detection's")
		eq(d.state, hotty.TEXT)
		eq(d.decided, true)
		eq(d.done, false, "until the DA1 behind it")
		eq(d.caps, nil)
		eq(d.deadline, 310)
	end
	for _, v in ipairs({ "0.11", "0.12", "0.13" }) do
		local d = hotty.detector()
		d:start(0)
		eq(d:reply(reply({ { "a", "ok" }, { "n", "1" }, { "re", "q" } }, mp.pack({ v = v })), 10), true)
		eq(d.state, hotty.NATIVE, "a " .. v .. " host")
		eq(d.caps.v, v, "caps.v is the version met")
	end
	for _, v in ipairs({ "99.0", "0.10", "0.9" }) do
		local other = hotty.detector()
		other:start(0)
		other:reply(reply({ { "a", "ok" }, { "n", "1" }, { "re", "q" } }, mp.pack({ v = v })), 10)
		eq(other.state, hotty.TEXT, v .. " is no host")
		eq(other.caps, nil)
	end
	local d = hotty.detector({ late = true })
	d:start(0)
	d:reply(reply({ { "a", "err" }, { "n", "1" }, { "re", "q" } }), 10)
	eq(d:reply(reply({ { "a", "ok" }, { "n", "1" }, { "re", "q" } }, mp.pack({ v = "0.11" })), 20), true)
	eq(d.state, hotty.NATIVE, "with late, a host after the error")
	eq(d.caps.v, "0.11")
end)

-- keys, field -------------------------------------------------------------------

test("resolve rejects the old boolean flag and unknown readers", function()
	for _, reader in ipairs({ false, true, "unknown" }) do
		local ok, err = pcall(hotty.resolve, nil, reader)
		eq(ok, false)
		eq(err:find("resolve: unknown reader", 1, true) ~= nil, true)
	end
end)

test("decode_keys: input that is no key is false, so the list goes on", function()
	local keys = hotty.decode_keys("\27[200~a\27[97;1:3u")
	eq(#keys, 3)
	eq(keys[1], false)
	eq(keys[2], "a")
	eq(keys[3], false)
end)

test("decode_keys: a byte that is not UTF-8 is no key", function()
	local keys = hotty.decode_keys("\255b")
	eq(#keys, 2)
	eq(keys[1], false)
	eq(keys[2], "b")
end)

test("parse_key: a letter is written small, whatever its script; key_text gives its capital with shift", function()
	eq(hotty.parse_key("Shift+\195\137"), "shift+\195\169") -- É, é
	eq(hotty.parse_key("Control+\208\150"), "ctrl+\208\182") -- Ж, ж
	eq(hotty.parse_key("\206\163"), "\207\131") -- Σ, σ
	eq(hotty.parse_key("\199\133"), "\199\134") -- ǅ, ǆ
	eq(hotty.parse_key("\201\155"), "\201\155", "a letter the table has no case for is itself")
	eq(hotty.key_text("shift+\195\169"), "\195\137") -- é, É
	eq(hotty.key_text("shift+\208\182"), "\208\150") -- ж, Ж
	eq(hotty.key_text("shift+\199\134"), "\199\132") -- ǆ, Ǆ
	eq(hotty.key_text("shift+\207\130"), "\206\163") -- ς, Σ
	eq(hotty.key_text("shift+1"), "1")
	eq(hotty.key_text("ctrl+a"), nil)
	eq(hotty.key_text("mod+a"), nil, "no key has mod")
end)

test("decode_keys: a capital, a Latin-1 or a Cyrillic one, is shift and its letter", function()
	local keys = hotty.decode_keys("A\195\137\208\150\207\130")
	eq(keys[1], "shift+a")
	eq(keys[2], "shift+\195\169")
	eq(keys[3], "shift+\208\182")
	eq(keys[4], "\207\130", "a small letter is itself")
end)

test("keymap: binds, with the fallback without shift for a key that is not a character", function()
	local m = hotty.parse_keymap(nil, "arrow_left=program ctrl+w=line-start")
	eq(m:binds("arrow_left"), true)
	eq(m:binds("shift+arrow_left"), true)
	eq(m:binds("ctrl+key_w"), false, "a physical key and a character are two keys")
	eq(m:binds("ctrl+w"), true)
	eq(m:binds("shift+w"), false)
	eq(m:binds(""), false)
end)

test("keymap: VT does not separate bindings", function()
	eq(
		hotty.parse_keymap(nil, "ctrl+a=line-start\valt+b=word-backward alt+f=word-forward"):format(),
		"alt+f=word-forward"
	)
end)

test("decode_keys: a modifier field below 2 is no modifier", function()
	local keys = hotty.decode_keys("\27[3;0~\27[97;0u")
	eq(keys[1], "delete")
	eq(keys[2], "a")
end)

test("keymap: TERMINAL_KEYS reads back as itself", function()
	eq(hotty.parse_keymap(nil, hotty.TERMINAL_KEYS):format(), hotty.TERMINAL_KEYS)
end)

test("keymap: program in a field's keymap, and with a key that does not parse", function()
	local f = hotty.resolve(nil, "input", "arrow_left=program")
	eq(f:program("arrow_left"), true)
	eq(f:lookup("arrow_left"), nil, "lookup says as much")
	eq(f:program("arrow_right"), false)
	eq(f:program(""), false)
	eq(f:program("hyper+a"), false)
	eq(f:program("meta+a"), false)
end)

test("field: do is do_action", function()
	local f = hotty.field({ value = "foo bar" })
	eq(f.caret, 7, "the caret starts at the end")
	eq(f["do"](f, "delete-word-backward"), true)
	eq(f.value, "foo ")
	eq(f:do_action("line-start"), false)
	eq(f.caret, 0)
end)

test("keymap: selects with a key that does not parse, or a character", function()
	local m = hotty.resolve(nil, "multiline")
	eq(m:selects(""), false)
	eq(m:selects("hyper+arrow_left"), false)
	eq(m:selects("shift+a"), false, "A types")
	eq(m:selects("shift+arrow_left"), true)
end)

test("field: selection, from opts and from select", function()
	local f = hotty.field({ value = "foo bar", caret = 2, anchor = 5 })
	local lo, hi = f:selection()
	eq(lo, 2)
	eq(hi, 5)
	f:select(9, 1)
	lo, hi = f:selection()
	eq(lo, 1, "clamped to the value")
	eq(hi, 7)
	f:select(3, 3)
	eq(f.anchor, nil, "select(p, p) selects nothing")
	lo, hi = f:selection()
	eq(lo, 3)
	eq(hi, 3)
end)

test("field: select ends a run of row moves", function()
	local f = hotty.field({ value = "abcd\nab\nabcd", caret = 3, multiline = true })
	f:do_action("line-next")
	f:select(5, 5)
	f:do_action("line-next")
	eq(f.caret, 8, "from the place select put the caret, not the run's")
end)

test("field: a long value", function()
	local f = hotty.field({ value = string.rep("ab ", 3000) })
	eq(f:do_action("delete-word-backward"), true)
	eq(#f.value, 3 * 3000 - 3)
	eq(f:type("x"), true)
	eq(f.caret, 3 * 3000 - 2)
end)

test("caps: merge folds any field a caps event changed, and drops one it empties (SPEC §9)", function()
	local c = hotty.caps(mp.pack({
		mod = "ctrl",
		edit = { copy = mp.array({ "ctrl+c" }) },
		features = { "hover", "menu" },
		cellcss = { w = mp.float(9), h = mp.float(18) },
		limits = { surfaces = 64 },
		host = "x",
	}))
	local m = c:merge(hotty.caps(mp.pack({ edit = {}, features = mp.array({}), host = "", limits = {} })))
	eq(m.raw.edit, nil, "edit")
	eq(m.raw.features, nil, "features")
	eq(m.raw.host, nil, "an empty str")
	eq(m.raw.limits, nil, "limits")
	eq(m.raw.mod, "ctrl", "mod")
	eq(#m.features, 0, "Caps.features")
	eq(m:has("hover"), false)
	eq(m.host, nil)
	eq(m.cell_css.h, 18, "what the event leaves out stays")
	eq(c:merge(hotty.caps(mp.pack({ mod = "super" }))).raw.edit ~= nil, true, "edit kept")
	local n = c:merge(hotty.caps(mp.pack({ cellcss = { w = mp.float(10), h = mp.float(20) }, features = { "count" } })))
	eq(n.cell_css.w, 10, "cellcss")
	eq(n:has("count"), true, "features")
	eq(n:has("menu"), false, "features are replaced, not added to")
	eq(n.mod, "ctrl")
	eq(c.cell_css.w, 9, "the original is not changed")
end)

for _, f in ipairs(failures) do
	print("FAIL " .. f)
end
print(string.format("unit    %d passed%s", stats.passed, #failures > 0 and (", " .. #failures .. " failed") or ""))
if #failures > 0 then
	os.exit(1)
end
