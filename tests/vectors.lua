-- Runs the conformance vectors' SDK sections against hotty: wire, build,
-- encode, decode, scan, detect, keys, keymap, edit and pace (conformance/README.md
-- in neuroplastio/hotty). Characters are code points here, so the vectors
-- that require graphemes are skipped.
--
--   <lua> tests/vectors.lua [vectors.json]
--
-- under luajit, lua5.1, nvim -l and glua (gopher-lua). It reads the vectors
-- with tests/json.lua; under nvim -l it first checks that reading against
-- vim.json's. A host's bodies are msgpack in the sequences, and the JSON
-- that shows them (bodies, a detect step's body) is not read.

local root = ((arg and arg[0]) or ""):match("^(.-)/?tests/[^/]*$") or "."
if root == "" then
	root = "."
end
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. root .. "/tests/?.lua;" .. package.path

local hotty = require("hotty")
local json = require("json")
local null = json.null

-- What this SDK implements, for vectors marked "requires".
local FEATURES = {
	["options.unordered"] = true,
	["decode.abort-count"] = true,
	["decode.max"] = true,
	["decode.unterminated"] = true,
	["scanner.da1"] = true,
}

local function runtime()
	if vim then
		return "nvim " .. tostring(vim.version())
	elseif jit then
		return jit.version
	end
	return _VERSION .. (rawget(_G, "channel") and " (gopher-lua)" or "")
end

local function read(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local s = f:read("*a")
	f:close()
	return s
end

local function show(v, depth)
	depth = depth or 0
	if v == nil or v == null then
		return "null"
	elseif type(v) == "string" then
		return string.format("%q", #v > 80 and (v:sub(1, 80) .. "…") or v)
	elseif type(v) ~= "table" or depth > 3 then
		return tostring(v)
	end
	local keys = {}
	for k in pairs(v) do
		keys[#keys + 1] = k
	end
	table.sort(keys, function(a, b)
		return tostring(a) < tostring(b)
	end)
	local out = {}
	for _, k in ipairs(keys) do
		out[#out + 1] = tostring(k) .. "=" .. show(v[k], depth + 1)
	end
	return "{" .. table.concat(out, ", ") .. "}"
end

local function absent(v)
	return v == nil or v == null
end

-- Exact equality of plain data: tables by keys, null as nil, numbers as numbers.
local function equal(a, b)
	if absent(a) and absent(b) then
		return true
	end
	if type(a) ~= "table" or type(b) ~= "table" then
		return a == b
	end
	for k, v in pairs(a) do
		if not equal(v, b[k]) then
			return false
		end
	end
	for k, v in pairs(b) do
		if absent(a[k]) and not absent(v) then
			return false
		end
	end
	return true
end

-- Every key of want matches got: objects recursively, anything else exactly,
-- and a view's areas whole (conformance/README.md, Decode).
local function match(got, want, path)
	for k, w in pairs(want) do
		local g = got[k]
		local where = path .. "." .. tostring(k)
		if k == "areas" and path:sub(-5) == ".view" then
			if not equal(g, w) then
				return false, where .. " = " .. show(g) .. ", want " .. show(w)
			end
		elseif json.is_object(w) then
			if type(g) ~= "table" then
				return false, where .. " = " .. show(g) .. ", want " .. show(w)
			end
			local ok, why = match(g, w, where)
			if not ok then
				return ok, why
			end
		elseif not equal(g, w) then
			return false, where .. " = " .. show(g) .. ", want " .. show(w)
		end
	end
	return true
end

-- A builder's or encoder's output as {raw = text} and {osc = seq} segments.
local function segments(out)
	local sc = hotty.scanner()
	local segs = sc:feed(out)
	for _, s in ipairs(sc:flush()) do
		segs[#segs + 1] = s
	end
	return segs
end

-- wire ------------------------------------------------------------------------

local function run_wire(v)
	local sc, dec = hotty.scanner(), hotty.decoder()
	local segs = sc:feed(v.stream)
	for _, s in ipairs(sc:flush()) do
		segs[#segs + 1] = s
	end
	local got = {}
	for _, s in ipairs(segs) do
		if s.kind == "osc" then
			local result, m = dec:feed(s.data)
			if result == hotty.COMPLETE then
				got[#got + 1] = m
			end
		end
	end
	local invalid = sc.invalid + dec.invalid
	if invalid ~= v.invalid then
		return false, "invalid " .. invalid .. ", want " .. v.invalid
	end
	if #got ~= #v.commands then
		return false, #got .. " commands, want " .. #v.commands
	end
	for i, m in ipairs(got) do
		local want = v.commands[i]
		if m.control.m or m.control.o then
			return false, "m or o left in " .. show(m.control)
		end
		for k, val in pairs(want.control) do
			if m.control[k] ~= val then
				return false, k .. "=" .. show(m.control[k]) .. ", want " .. show(val)
			end
		end
		if m.payload ~= want.payload then
			return false, "payload " .. show(m.payload)
		end
	end
	return true
end

-- build -----------------------------------------------------------------------

local function placement(p)
	local w = not absent(p.window) and { x = p.window.x, y = p.window.y, w = p.window.w, h = p.window.h } or nil
	local function flag(v)
		if absent(v) then
			return nil
		end
		return v
	end
	return {
		cols = p.cols,
		rows = p.rows,
		window = w,
		z = p.z,
		press = flag(p.press),
		fit = flag(p.fit),
		hover = flag(p.hover),
		keep_cursor = p.keep_cursor,
		backdrop = p.backdrop,
		pace = flag(p.pace),
		keep_keyboard = p.keep_keyboard,
	}
end

local function build(b)
	local a = b.args or {}
	local o = b.options or {}
	local opts = { n = o.n, q = o.q, ack = o.ack, detached = o.detached, scroll = o.scroll, pace = o.pace }
	local name = b.build
	if name == "query" then
		return hotty.query(a.n, { late = o.late })
	elseif name == "withdraw_late" then
		return hotty.withdraw_late()
	elseif name == "source" then
		return hotty.source(a.surface, a.stage, a.cols, a.rows, a.html, opts)
	elseif name == "cells" then
		return hotty.cells(a.surface, opts)
	elseif name == "motion" then
		return hotty.motion(a.surface, a.cols, a.rows, a.plan, opts)
	elseif name == "doc" then
		return hotty.doc(a.surface, a.html, opts)
	elseif name == "place" then
		return hotty.place(a.surface, placement(a.placement), opts)
	elseif name == "place_at" then
		return hotty.place_at(a.surface, a.x, a.y, placement(a.placement), opts)
	elseif name == "hide" then
		return hotty.hide(a.surface, opts)
	elseif name == "delta" then
		return hotty.delta(a.surface, a.ops, opts)
	elseif name == "set_text" then
		return hotty.set_text(a.surface, a.target, a.text, opts)
	elseif name == "set_var" then
		return hotty.set_var(a.surface, a.target, a.name, a.value, opts)
	elseif name == "set_attr" then
		return hotty.set_attr(a.surface, a.target, a.name, a.value, opts)
	elseif name == "remove_attr" then
		return hotty.remove_attr(a.surface, a.target, a.name, opts)
	elseif name == "morph_to" then
		return hotty.morph_to(a.surface, a.target, a.html, opts)
	elseif name == "reveal" then
		return hotty.reveal(a.surface, a.target, a.where, opts)
	elseif name == "scroll" then
		return hotty.scroll(a.surface, a.target or "", a.action, opts)
	elseif name == "res" then
		return hotty.res(a.id, a.mime, a.data, opts)
	elseif name == "del_res" then
		return hotty.del_res(a.id, opts)
	elseif name == "del" then
		return hotty.del(a.surface, opts)
	elseif name == "del_all" then
		return hotty.del_all(opts)
	elseif name == "detach" then
		return hotty.detach(a.surface, opts)
	elseif name == "focus" then
		return hotty.focus(a.surface, a.target, opts)
	elseif name == "blur" then
		return hotty.blur(a.surface, opts)
	elseif name == "hit" then
		return hotty.hit(a.surface, a.c, a.r, opts)
	elseif name == "edit" then
		return hotty.edit(a.names, opts)
	elseif name == "ready" then
		return hotty.ready(a.surface, opts)
	elseif name == "menu" then
		return hotty.menu(not absent(a.menu) and a.menu or nil, opts)
	elseif name == "menu_show" then
		return hotty.menu_show(a.keys, opts)
	elseif name == "menu_hide" then
		return hotty.menu_hide(opts)
	elseif name == "set_field" then
		return hotty.set_field(a.surface, a.target, a.change, opts)
	elseif name == "zones" then
		return hotty.zones(a.areas, opts)
	elseif name == "touch" then
		return hotty.touch(a.areas, opts)
	elseif name == "sync" then
		local cmds = {}
		for i, c in ipairs(a.commands) do
			cmds[i] = build(c)
		end
		return hotty.sync(cmds)
	end
	error("no builder " .. tostring(name))
end

-- Output split into raw bytes and commands, decoded, as a Build vector's
-- out has them, adjacent raw bytes merged; the keys of each command, in
-- order, as the second value. nil and why when a command does not decode.
local function commands_of(out)
	local got, keys = {}, {}
	local dec = hotty.decoder()
	for _, s in ipairs(segments(out)) do
		local last = got[#got]
		if s.kind == "pass" then
			if last and last.raw then
				last.raw = last.raw .. s.data
			else
				got[#got + 1] = { raw = s.data }
			end
		else
			local result, m = dec:feed(s.data)
			if result == hotty.COMPLETE then
				got[#got + 1] = { cmd = { control = m.control, payload = m.payload } }
				keys[#got] = m.keys
			elseif result ~= hotty.PARTIAL then
				return nil, "a command did not decode: " .. result
			end
		end
	end
	return got, keys
end

-- A vector's out, as commands_of has output.
local function want_of(out)
	local want = {}
	for i, seg in ipairs(out) do
		if seg.cmd then
			local payload = absent(seg.cmd.payload) and "" or seg.cmd.payload
			if not absent(seg.cmd.payload_b64) then
				payload = hotty.base64.decode(seg.cmd.payload_b64)
			end
			want[i] = { cmd = { control = seg.cmd.control, payload = payload } }
		else
			want[i] = { raw = seg.raw }
		end
	end
	return want
end

local function run_build(v)
	local got, why = commands_of(build(v))
	if not got then
		return false, why
	end
	if not equal(got, want_of(v.out)) then
		return false, "got " .. show(got)
	end
	return true
end

-- encode ----------------------------------------------------------------------

local function run_encode(v)
	local payload = v.payload_b64 and hotty.base64.decode(v.payload_b64) or v.payload
	local pairs_, keys = {}, {}
	for i, p in ipairs(v.control) do
		pairs_[i] = { p[1], p[2] }
		if p[1] ~= "m" and p[1] ~= "o" then -- Encode's to set
			keys[#keys + 1] = p[1]
		end
	end
	local out = hotty.encode(pairs_, payload)
	if v.bytes and out ~= v.bytes then
		return false, "bytes " .. show(out)
	end
	local seqs = {}
	for _, s in ipairs(segments(out)) do
		if s.kind == "osc" then
			seqs[#seqs + 1] = s.data
		end
	end
	if v.chunks then
		local got = {}
		for i, s in ipairs(seqs) do
			local inner = s:sub(#"\27]7279;" + 1, -3)
			local ctl, b64 = inner:match("^([^;]*);?(.*)$")
			got[i] = { control = ctl, len = #b64 }
		end
		if not equal(got, v.chunks) then
			return false, "chunks " .. show(got)
		end
	end
	local dec = hotty.decoder()
	local result, m
	for _, s in ipairs(seqs) do
		result, m = dec:feed(s)
	end
	if result ~= hotty.COMPLETE then
		return false, "does not decode"
	end
	if m.payload ~= payload then
		return false, "payload differs after the round trip"
	end
	if not equal(m.keys, keys) then
		return false, "control keys " .. show(m.keys)
	end
	return true
end

-- decode ----------------------------------------------------------------------

local function reply_view(r)
	return {
		ok = r.ok,
		re = r.re,
		n = r.n,
		surface = r.surface,
		cols = r.cols,
		rows = r.rows,
		code = r.code,
		detail = r.detail,
		op = r.op,
		hit = r.hit,
	}
end

local function drag_view(d)
	if not d then
		return nil
	end
	local points
	if d.points then
		points = {}
		for i, p in ipairs(d.points) do
			points[i] = { p.x, p.y, p.ms }
		end
	end
	return { c = d.c, r = d.r, x = d.x, y = d.y, tx = d.tx, ty = d.ty, points = points, pressure = d.pressure }
end

-- A pair as the vectors write it, a list of x and y; nil for none.
local function pair_view(p)
	return p and { p.x, p.y } or nil
end

local function event_view(e)
	local cmd = e:command()
	local href, url = e:link()
	return {
		surface = e.surface,
		kind = e.kind,
		target = e.target,
		value = e:value(),
		checked = e:checked(),
		rev = e:rev(),
		sel = e:sel(),
		fields = e:fields(),
		link = href and { href = href, url = url } or nil,
		mods = e:mods(),
		button = e:button(),
		c = e:c(),
		r = e:r(),
		fit_rows = e:fit_rows(),
		drag = drag_view(e:drag()),
		move = e:move(),
		step = e:step(),
		hover = e:hover(),
		area = e:area(),
		count = e:count(),
		view = e:view(),
		pointer = e:pointer(),
		finger = e:finger(),
		cut = e:cut(),
		gesture = e:gesture(),
		wheel = e:wheel(),
		travel = pair_view(e:travel()),
		camera = e:camera(),
		phase = e:phase(),
		drop = e:drop(),
		translation = pair_view(e:translation()),
		velocity = pair_view(e:velocity()),
		origin = pair_view(e:origin()),
		offset = pair_view(e:offset()),
		to = e:to(),
		command = cmd and {
			name = cmd.name,
			key = cmd.key,
			text = cmd.text or "",
			has_text = cmd.text ~= nil,
			times = cmd.times,
		},
	}
end

local function caps_view(c, want)
	local view = {
		v = c.v,
		cell_css = c.cell_css,
		scale = c.scale,
		scheme = c.scheme,
		mod = c.mod,
		features = c.features,
		limits = c.limits,
		net = c.net,
		edit = c.edit,
		host = c.host,
		version = c.version,
		light = c:light(),
		has = {},
	}
	for feature in pairs(want.has or {}) do
		view.has[feature] = c:has(feature)
	end
	return view
end

local function run_decode(v)
	local dec = hotty.decoder({ max = v.max })
	local results, msgs = {}, {}
	for i, s in ipairs(v.seqs) do
		local result, m = dec:feed(s)
		results[i] = result
		if result == hotty.COMPLETE then
			msgs[#msgs + 1] = m
		end
	end
	if not equal(results, v.results) then
		return false, "results " .. show(results)
	end
	if dec.invalid ~= v.invalid then
		return false, "invalid " .. dec.invalid .. ", want " .. v.invalid
	end
	if #msgs ~= #v.messages then
		return false, #msgs .. " messages"
	end
	for i, m in ipairs(msgs) do
		local want = v.messages[i]
		if not equal(m.control, want.control) then
			return false, "control " .. show(m.control)
		end
		if want.reply then
			local r = m:reply()
			if not r then
				return false, "not a reply"
			end
			local ok, why = match(reply_view(r), want.reply, "reply")
			if not ok then
				return ok, why
			end
		end
		if want.event then
			local e = m:event()
			if not e then
				return false, "not an event"
			end
			local ok, why = match(event_view(e), want.event, "event")
			if not ok then
				return ok, why
			end
			if want.changed then
				local ch = e:changed()
				if not ch then
					return false, "no changed caps"
				end
				local n, w = 0, {}
				for k in pairs(ch.raw) do
					n = n + 1
				end
				for _, f in ipairs(want.changed.fields) do
					if ch.raw[f] == nil then
						return false, "changed lacks " .. f
					end
				end
				if n ~= #want.changed.fields then
					return false, "changed has " .. n .. " fields"
				end
				for k, x in pairs(want.changed) do
					if k ~= "fields" then
						w[k] = x
					end
				end
				ok, why = match(caps_view(ch, w), w, "changed")
				if not ok then
					return ok, why
				end
			end
		end
		if want.caps == null then
			local r = m:reply()
			if r and r:caps() then
				return false, "caps, where the reply carries none"
			end
		elseif want.caps then
			local r = m:reply()
			local c = r and r:caps()
			if not c then
				return false, "no caps"
			end
			local ok, why = match(caps_view(c, want.caps), want.caps, "caps")
			if not ok then
				return ok, why
			end
		end
	end
	return true
end

-- scan ------------------------------------------------------------------------

local function merge(segs)
	local out = {}
	for _, s in ipairs(segs) do
		local last = out[#out]
		if s.kind == "pass" and last and last.kind == "pass" then
			last.data = last.data .. s.data
		else
			out[#out + 1] = { kind = s.kind, data = s.data }
		end
	end
	return out
end

local function scan_once(v, data, cuts)
	local da1 = false
	for _, r in ipairs(v.requires or {}) do
		da1 = da1 or r == "scanner.da1"
	end
	local sc = hotty.scanner({ da1 = da1 })
	local segs, prev = {}, 0
	cuts[#cuts + 1] = #data
	for _, c in ipairs(cuts) do
		for _, s in ipairs(sc:feed(data:sub(prev + 1, c))) do
			segs[#segs + 1] = s
		end
		prev = c
	end
	cuts[#cuts] = nil
	local held = sc:holding()
	local flushed = sc:flush()
	return merge(segs), held, flushed, sc.invalid
end

local function want_segments(list)
	local out = {}
	for _, s in ipairs(list or {}) do
		local kind, data = next(s)
		out[#out + 1] = { kind = kind, data = data }
	end
	return out
end

local function run_scan(v)
	local data = v.stream
	local want = want_segments(v.segments)
	local want_flush = want_segments(v.flush)
	local want_held = v.held or ""
	local n = #data
	-- Every offset, and byte by byte; a long stream is cut at every offset
	-- near its ends and at a stride between.
	local offsets = {}
	if n > 512 then
		for i = 1, 63 do
			offsets[#offsets + 1] = i
		end
		for i = 64, n - 65, 4999 do
			offsets[#offsets + 1] = i
		end
		for i = n - 64, n - 1 do
			offsets[#offsets + 1] = i
		end
	else
		for i = 1, n - 1 do
			offsets[#offsets + 1] = i
		end
	end
	local splits = { {} }
	for _, i in ipairs(offsets) do
		splits[#splits + 1] = { i }
	end
	local every = {}
	for i = 1, n - 1 do
		every[i] = i
	end
	splits[#splits + 1] = every
	for _, cuts in ipairs(splits) do
		local segs, held, flushed, invalid = scan_once(v, data, cuts)
		local where = "cut at " .. table.concat(cuts, ",", 1, math.min(#cuts, 3)) .. (#cuts > 3 and "…" or "")
		if not equal(segs, want) then
			return false, where .. ": segments " .. show(segs)
		end
		if held ~= want_held then
			return false, where .. ": held " .. show(held)
		end
		if not equal(flushed, want_flush) then
			return false, where .. ": flush " .. show(flushed)
		end
		if invalid ~= (v.invalid or 0) then
			return false, where .. ": invalid " .. invalid
		end
	end
	return true
end

-- detect ----------------------------------------------------------------------

local function run_detect(v)
	local det = hotty.detector({ n = v.n or 1, late = v.late })
	local dec = hotty.decoder()
	for i, st in ipairs(v.steps) do
		local at = st.at
		local took
		if st.start then
			det:start(at)
		elseif st.da1 then
			took = det:da1(at)
		elseif st.osc then
			local result, m = dec:feed(st.osc)
			local r = result == hotty.COMPLETE and m:reply() or nil
			took = r ~= nil and det:reply(r, at) or false
		elseif st.tick then
			det:tick(at)
		elseif st["end"] then
			det:finish(at)
		end
		local got = { took = took, state = det.state, decided = det.decided, done = det.done, deadline = det.deadline }
		for _, k in ipairs({ "took", "state", "decided", "done", "deadline" }) do
			if st[k] ~= nil and not equal(got[k], st[k]) then
				return false, string.format("step %d (at %d): %s = %s, want %s", i, at, k, show(got[k]), show(st[k]))
			end
		end
	end
	-- null: none, as when the terminal is no host the program can use.
	if v.caps == null then
		if det.caps then
			return false, "caps " .. show({ v = det.caps.v }) .. ", want none"
		end
	elseif v.caps then
		if not det.caps then
			return false, "no caps"
		end
		return match(caps_view(det.caps, v.caps), v.caps, "caps")
	end
	return true
end

-- pace ------------------------------------------------------------------------

local function run_pace(v)
	local acks = hotty.acks()
	local dec = hotty.decoder()
	for i, op in ipairs(v.ops) do
		if op.read then
			for _, seq in ipairs(op.read) do
				local result, m = dec:feed(seq)
				local e = result == hotty.COMPLETE and m:event()
				if not e then
					return false, "op " .. i .. ": " .. show(seq) .. " is no event"
				end
				acks:read(e)
			end
		elseif op.stamp then
			local got, keys = commands_of(acks:stamp(op.stamp))
			if not got then
				return false, "op " .. i .. ": " .. keys
			end
			if not equal(got, want_of(op.out)) then
				return false, "op " .. i .. ": stamped " .. show(got)
			end
			-- ack goes after every other key (SDK.md §4.9).
			for j, ks in pairs(keys) do
				for at, k in ipairs(ks) do
					if k == "ack" and at ~= #ks then
						return false, "op " .. i .. ": command " .. j .. " has ack before " .. ks[at + 1]
					end
				end
			end
		elseif op.reset then
			acks:reset(op.reset)
		elseif op.reset_stream then
			acks:reset_stream()
		else
			return false, "op " .. i .. ": unknown " .. show(op)
		end
	end
	return true
end

-- main ------------------------------------------------------------------------

-- Values compared as JSON: null and vim.NIL alike, numbers as numbers.
local function same_json(a, b, path)
	local an = a == null or (vim and a == vim.NIL)
	local bn = b == null or (vim and b == vim.NIL)
	if an or bn then
		return an == bn, path
	end
	if type(a) ~= type(b) then
		return false, path
	end
	if type(a) ~= "table" then
		return a == b, path
	end
	for k, v in pairs(a) do
		local ok, where = same_json(v, b[k], path .. "." .. tostring(k))
		if not ok then
			return false, where
		end
	end
	for k in pairs(b) do
		if a[k] == nil then
			return false, path .. "." .. tostring(k)
		end
	end
	return true
end

-- keys, keymap, edit -----------------------------------------------------------

local function run_keys(v)
	if v.input ~= nil then
		local got = hotty.decode_keys(v.input)
		local same = #got == #v.keys
		for i, want in ipairs(v.keys) do
			local g = got[i] or nil
			same = same and ((absent(want) and g == nil) or g == want)
		end
		return same, show(got) .. ", want " .. show(v.keys)
	end
	if v.text ~= nil then
		local got = hotty.key_text(v.key)
		return equal(got, v.text), show(got) .. ", want " .. show(v.text)
	end
	if v.mod ~= nil then
		local got = hotty.read_key({ mod = v.mod }, v.key)
		return equal(got, v.canon), show(got) .. ", want " .. show(v.canon)
	end
	local got = hotty.parse_key(v.key)
	return equal(got, v.canon), show(got) .. ", want " .. show(v.canon)
end

local function run_keymap(v)
	if v.reader == nil then
		local got = hotty.parse_keymap(v.platform, v.parse ~= nil and v.parse or hotty.TERMINAL_KEYS):format()
		return got == v.format, show(got) .. ", want " .. show(v.format)
	end
	local inner = {}
	if v.terminal_keys then
		inner[1] = hotty.TERMINAL_KEYS
	end
	for _, value in ipairs(v.inner or {}) do
		inner[#inner + 1] = value
	end
	local m = hotty.resolve(v.platform, v.reader, v.own, unpack(inner))
	for key, want in pairs(v.lookup or {}) do
		local got = m:lookup(key)
		if not equal(got, want) then
			return false, show(key) .. ": " .. show(got) .. ", want " .. show(want)
		end
	end
	for key, want in pairs(v.selects or {}) do
		local got = m:selects(key)
		if got ~= want then
			return false, show(key) .. ": selects " .. show(got) .. ", want " .. show(want)
		end
	end
	for key, want in pairs(v.program or {}) do
		local got = m:program(key)
		if got ~= want then
			return false, show(key) .. ": program " .. show(got) .. ", want " .. show(want)
		end
	end
	for key, want in pairs(v.prefix or {}) do
		local got = m:prefix(key)
		if got ~= want then
			return false, show(key) .. ": prefix " .. show(got) .. ", want " .. show(want)
		end
	end
	for key, want in pairs(v.scroll or {}) do
		local got = m:scroll(key)
		if not equal(got, want) then
			return false, show(key) .. ": scroll " .. show(got) .. ", want " .. show(want)
		end
	end
	for key, want in pairs(v.binds or {}) do
		local got = m:binds(key)
		if got ~= want then
			return false, show(key) .. ": binds " .. show(got) .. ", want " .. show(want)
		end
	end
	return true
end

local function run_edit(v)
	local f = v.field
	local fld = hotty.field({
		value = f.value,
		caret = f.caret,
		anchor = not absent(f.anchor) and f.anchor or nil,
		multiline = f.multiline == true,
		password = f.password == true,
		rows = not absent(f.rows) and f.rows or 1,
	})
	for i, st in ipairs(v.steps) do
		local changed = false
		if st["do"] ~= nil then
			changed = fld["do"](fld, st["do"])
		elseif st.extend ~= nil then
			changed = fld:extend(st.extend)
		elseif st.select ~= nil then
			fld:select(st.select[1], st.select[2])
		else
			changed = fld:type(st.type)
		end
		-- Nothing selected is an anchor at the caret (SDK.md §4.6).
		local anchor = fld.anchor == nil and fld.caret or fld.anchor
		local got = { value = fld.value, caret = fld.caret, anchor = anchor, changed = changed }
		for _, k in ipairs({ "value", "caret", "anchor", "changed" }) do
			if st[k] ~= nil and not equal(got[k], st[k]) then
				return false,
					"step "
						.. i
						.. " ("
						.. show(st["do"] or st.extend or st.select or st.type)
						.. "): "
						.. k
						.. " "
						.. show(got[k])
						.. ", want "
						.. show(st[k])
			end
		end
	end
	return true
end

local function main()
	local path = arg and arg[1] or (root .. "/tests/vectors.json")
	local text = assert(read(path), "cannot read " .. path)
	local data, err = json.decode(text)
	assert(data, err)
	local failures, counts, skipped = {}, {}, 0
	local function check(section, name, ok, why)
		counts[section] = counts[section] or { 0, 0 }
		counts[section][ok and 1 or 2] = counts[section][ok and 1 or 2] + 1
		if not ok then
			failures[#failures + 1] = section .. ": " .. name .. ": " .. tostring(why)
		end
	end
	print("runtime " .. runtime())
	if vim and vim.json then
		local ok, where = same_json(data, vim.json.decode(text), "vectors")
		check("json", "tests/json.lua reads vectors.json as vim.json does", ok, "differs at " .. tostring(where))
	end
	-- The copy, against the spec's, when a checkout is at hand (HOTTY_DIR).
	local dir = os.getenv("HOTTY_DIR")
	if dir and dir ~= "" and path == root .. "/tests/vectors.json" then
		local spec = read(dir .. "/conformance/vectors.json")
		if spec then
			check("copy", "tests/vectors.json is the spec's", spec == text, "make vectors")
		end
	end
	if data.version ~= hotty.VERSION then
		print("the vectors are for " .. tostring(data.version) .. ", this SDK for " .. hotty.VERSION)
		os.exit(1)
	end
	local sections = {
		{ "wire", run_wire },
		{ "build", run_build },
		{ "encode", run_encode },
		{ "decode", run_decode },
		{ "scan", run_scan },
		{ "detect", run_detect },
		{ "keys", run_keys },
		{ "keymap", run_keymap },
		{ "edit", run_edit },
		{ "pace", run_pace },
	}
	for _, s in ipairs(sections) do
		local section, run = s[1], s[2]
		for _, v in ipairs(data[section] or {}) do
			local runs = true
			for _, r in ipairs(v.requires or {}) do
				runs = runs and FEATURES[r] or false
			end
			if not runs then
				skipped = skipped + 1
			else
				local ok, res, why = pcall(run, v)
				if not ok then
					why, res = res, false
				end
				check(section, v.name, res, why)
			end
		end
	end
	for _, s in ipairs({
		"json",
		"copy",
		"wire",
		"build",
		"encode",
		"decode",
		"scan",
		"detect",
		"keys",
		"keymap",
		"edit",
		"pace",
	}) do
		local c = counts[s]
		if c then
			print(string.format("%-7s %d passed%s", s, c[1], c[2] > 0 and (", " .. c[2] .. " failed") or ""))
		end
	end
	if skipped > 0 then
		print("skipped " .. skipped .. " (requires)")
	end
	for _, f in ipairs(failures) do
		print("FAIL " .. f)
	end
	if #failures > 0 then
		os.exit(1)
	end
end

main()
