-- Tests of hotty.nvim against a fake host: nvim -l tests/nvim/run.lua
--
-- Each test starts a Neovim (tests/nvim/init.lua) in a pseudo-terminal, as a
-- user would run it, and plays its terminal: what the Neovim writes goes to
-- the fake host (tests/nvim/fakehost.lua), and what the host answers goes to
-- its input, where the TUI parses it and raises TermResponse. The test drives
-- the Neovim over RPC and reads what the host was sent.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
package.path = root
	.. "/lua/?.lua;"
	.. root
	.. "/lua/?/init.lua;"
	.. root
	.. "/tests/nvim/?.lua;"
	.. root
	.. "/tests/?.lua;"
	.. package.path

local fakehost = require("fakehost")

local W, H = 80, 24

local failures, passed = {}, 0

-- print under nvim -l drops the newline after a long line.
local function say(line)
	io.stdout:write(line, "\n")
end

local function fail(msg)
	error(msg, 0)
end

local function eq(got, want, what)
	if not vim.deep_equal(got, want) then
		fail((what and (what .. ": ") or "") .. "got " .. vim.inspect(got) .. ", want " .. vim.inspect(want))
	end
end

local function wait(cond, what, ms)
	if not vim.wait(ms or 3000, cond, 10) then
		fail("timed out waiting for " .. what)
	end
end

-- A Neovim in a pseudo-terminal, with a fake host for its terminal.
local function spawn(opts)
	opts = opts or {}
	local t = { host = fakehost.new(opts) }
	local sock = vim.fn.tempname()
	t.chan = vim.fn.jobstart({ vim.v.progpath, "--clean", "--listen", sock, "-u", root .. "/tests/nvim/init.lua" }, {
		pty = true,
		width = opts.width or W,
		height = opts.height or H,
		env = { TERM = "xterm-256color", HOTTY_LUA_ROOT = root, NVIM_TEST = "1" },
		on_stdout = function(_, data)
			local answer = t.host:feed(table.concat(data, "\n"))
			if answer ~= "" then
				vim.fn.chansend(t.chan, answer)
			end
		end,
	})
	wait(function()
		return vim.uv.fs_stat(sock) ~= nil
	end, "the Neovim's socket")
	t.rpc = vim.fn.sockconnect("pipe", sock, { rpc = true })
	function t.lua(code, ...)
		local v = vim.rpcrequest(t.rpc, "nvim_exec_lua", code, { ... })
		if v == vim.NIL then
			return nil -- RPC's nil
		end
		return v
	end
	-- What the host sends: an event, say.
	function t.send(bytes)
		vim.fn.chansend(t.chan, bytes)
	end
	function t.stop()
		pcall(vim.rpcnotify, t.rpc, "nvim_command", "qa!")
		vim.wait(200, function()
			return vim.fn.jobwait({ t.chan }, 0)[1] ~= -1
		end, 10)
		vim.fn.jobstop(t.chan)
	end
	-- The Neovim has drawn, and every pass it scheduled has run.
	function t.settle()
		vim.wait(60)
		t.lua("vim.cmd('redraw')")
		vim.wait(60)
	end
	-- The socket and the TUI are there before init.lua has run.
	wait(function()
		return t.lua("return _G.T ~= nil and T.ready == true and #vim.api.nvim_list_uis() > 0")
	end, "the Neovim's start")
	return t
end

-- HOTTY_TEST picks the tests whose names contain it.
local only = os.getenv("HOTTY_TEST")

local function test(name, fn)
	if only and only ~= "" and not name:find(only, 1, true) then
		return
	end
	local t
	local ok, err = pcall(function()
		t = fn(spawn)
	end)
	if type(t) == "table" and t.stop then
		t.stop()
	end
	if ok then
		passed = passed + 1
		say("ok   " .. name)
	else
		failures[#failures + 1] = name .. ": " .. tostring(err)
		say("FAIL " .. name .. ": " .. tostring(err))
	end
end

-- A buffer of 100 lines, and a session whose events and errors land in T.
local SETUP = [[
	local lines = {}
	for i = 1, 100 do lines[i] = "line " .. i end
	vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
	local hn = require("hotty.nvim")
	T.term = hn.term()
	T.session = hn.session({
		prefix = "t",
		on_ready = function(mode, caps)
			T.mode = mode
			T.host = caps and caps.host
		end,
		on_event = function(ev, sf)
			table.insert(T.events, { kind = ev.kind, target = ev.target, name = sf.name })
			if ev.kind == "press" then
				T.press = { button = ev:button(), c = ev:c(), r = ev:r() }
			end
		end,
		on_error = function(err, sf)
			table.insert(T.errors, { code = err.code, name = sf.name })
		end,
	})
]]

local CARD = [[
	T.card = T.session:surface("card", {
		html = "<button id=go>Go</button> <span id=label></span>",
		anchor = { buf = 0, row = 4, below = true },
		cols = 20,
		rows = 3,
		keep = true,
		on_event = function(ev, sf)
			if ev.kind == "click" and ev.target == "go" then
				sf:set_text("label", "clicked")
			end
		end,
	})
]]

-- A caps event, as a host sends it: it belongs to no surface.
local function hotty_caps_event(body)
	return require("hotty").encode({ { "a", "ev" }, { "e", "caps" } }, body)
end

-- A delta command's ops, as a host reads them.
local function ops(entry)
	local hotty = require("hotty")
	local _, m = hotty.decoder():feed(hotty.encode({ { "a", entry.a }, { "s", entry.s } }, entry.payload))
	return assert(hotty.delta_of(m))
end

local function card(t)
	t.lua(SETUP)
	wait(function()
		return t.lua("return T.mode") == "native"
	end, "native")
	t.lua(CARD)
	wait(function()
		return t.host.placements["t-card"] ~= nil
	end, "the card's placement")
	return t.host.placements["t-card"]
end

-- Detection -------------------------------------------------------------------

test("a host: detected native, with its capabilities", function(spawn)
	local t = spawn()
	t.lua(SETUP)
	wait(function()
		return t.lua("return T.mode") == "native"
	end, "native")
	eq(t.lua("return T.host"), "fake")
	eq(t.lua("return T.term.caps.v"), "0.13")
	eq(t.host.queries, 1)
	eq(t.host.problems, {})
	return t
end)

test("not a host: text after the DA1 and its grace, and nothing but the query sent", function(spawn)
	local t = spawn({ native = false })
	t.lua(SETUP)
	wait(function()
		return t.lua("return T.mode") == "text"
	end, "text")
	t.lua(CARD)
	t.settle()
	eq(t.host.queries, 1)
	eq(t.host.problems, {})
	eq(t.lua("return T.card.reserved"), 0, "no room made")
	eq(t.lua("return vim.fn.screenpos(0, 6, 1).row"), 6)
	return t
end)

test(
	"late: not a host until one attaches; its late answer makes the session native, and the card is drawn",
	function(spawn)
		local t = spawn({ native = false })
		t.lua(SETUP:gsub('prefix = "t",', 'prefix = "t", late = true,'))
		wait(function()
			return t.lua("return T.mode") == "text"
		end, "text")
		t.lua(CARD)
		t.settle()
		eq(t.host.held, "1", "the query held")
		eq(t.host.placements["t-card"], nil)
		t.send(t.host:become_host())
		wait(function()
			return t.lua("return T.mode") == "native"
		end, "native, late")
		wait(function()
			return t.host.placements["t-card"] ~= nil
		end, "the card's placement")
		eq(t.lua("return T.term.caps.v"), "0.13")
		eq(t.host.queries, 1)
		eq(t.host.problems, {})
		return t
	end
)

test(
	"late: a session that asks after detection settled on text asks again; leaving withdraws the query",
	function(spawn)
		local t = spawn({ native = false })
		t.lua(SETUP)
		wait(function()
			return t.lua("return T.mode") == "text"
		end, "text")
		eq(t.host.held, nil, "nothing held without late")
		t.lua([[T.late = require("hotty.nvim").session({ prefix = "l", late = true })]])
		wait(function()
			return t.host.held == "1"
		end, "a query held for a late answer")
		eq(t.host.queries, 2)
		pcall(vim.rpcrequest, t.rpc, "nvim_command", "qa!")
		wait(function()
			return t.host.withdrawn == 1
		end, "the query withdrawn")
		eq(t.host.held, nil)
		eq(t.host.problems, {})
		return t
	end
)

-- What every message no wait took reaches, from the start: T.heard.
local HEARD = [[
	T.heard = {}
	require("hotty.nvim").term():listen(function(m)
		table.insert(T.heard, m.control.a .. " " .. tostring(m.control.re))
	end)
]]

test("a host of another version: its EVERSION is detection's, and the terminal text", function(spawn)
	local t = spawn({ version = "0.2" })
	t.lua(HEARD .. SETUP)
	wait(function()
		return t.lua("return T.mode") == "text"
	end, "text")
	t.lua(CARD)
	t.settle()
	eq(t.lua("return T.term.caps"), nil)
	eq(t.lua("return T.term.detector.done"), true)
	eq(t.lua("return T.heard"), {}, "the error swallowed")
	eq(t.lua("return T.errors"), {})
	eq(#t.host:commands("doc"), 0, "nothing sent to a host it cannot use")
	eq(t.host.queries, 1)
	eq(t.host.problems, {})
	return t
end)

test("late: a late EVERSION changes nothing, and is detection's", function(spawn)
	local t = spawn({ native = false, version = "0.2" })
	t.lua(HEARD .. SETUP:gsub('prefix = "t",', 'prefix = "t", late = true,'))
	wait(function()
		return t.lua("return T.mode") == "text"
	end, "text")
	t.lua(CARD)
	t.settle()
	eq(t.host.held, "1", "the query held")
	t.send(t.host:become_host())
	t.settle()
	eq(t.lua("return T.mode"), "text")
	eq(t.lua("return T.heard"), {}, "the error swallowed")
	eq(t.lua("return T.errors"), {})
	eq(#t.host:commands("doc"), 0)
	eq(t.host.problems, {})
	return t
end)

-- Whether v, marked kind in hotty.msgpack.decode's kinds, is of the type
-- want, as a host vector's types gives it (conformance/README.md): a field
-- the type does not name is not checked, and an extension of another type,
-- absent with its mark, is of none.
local function typed(v, kind, want, kinds)
	if want == "int" then
		return type(v) == "number" and kind == nil
	elseif want == "float" then
		return kind == "float"
	elseif want == "str" then
		return type(v) == "string" and kind == nil
	elseif want == "bool" then
		return type(v) == "boolean"
	end
	local array = vim.islist(want)
	if type(v) ~= "table" or kind ~= (array and "array" or nil) then
		return false
	end
	local marks, keys = kinds[v] or {}, {}
	for k in pairs(v) do
		keys[k] = true
	end
	for k in pairs(marks) do
		keys[k] = true
	end
	for k in pairs(keys) do
		local w = array and want[1] or want[k] or want["*"]
		if w and not typed(v[k], marks[k], w, kinds) then
			return false
		end
	end
	return true
end

-- Each event host_messages returns, to the message it came in.
local event_messages = setmetatable({}, { __mode = "k" })

local function host_messages(out)
	local hotty = require("hotty")
	local scanner, decoder = hotty.scanner(), hotty.decoder()
	local replies, events = {}, {}
	for _, seg in ipairs(scanner:feed(out)) do
		eq(seg.kind, "osc")
		local status, message = decoder:feed(seg.data)
		if status == hotty.COMPLETE then
			if message.control.a == "ev" then
				local c = message.control
				events[#events + 1] = { e = c.e, s = c.s, t = c.t, detail = message:body() }
				event_messages[events[#events]] = message
			else
				replies[#replies + 1] = message
			end
		else
			eq(status, hotty.MORE)
		end
	end
	return replies, events
end

local json = require("json")
local mp = require("msgpack_writer")

local function vector_body(value)
	if type(value) ~= "table" or getmetatable(value) == nil then
		return value
	end
	local out = {}
	for k, child in pairs(value) do
		out[k] = vector_body(child)
	end
	return json.is_array(value) and mp.array(out) or out
end

-- The fake host's cell, in CSS pixels: a wheel's pixels are written in
-- cells in the vectors (conformance/README.md, Pointer).
local CELL_W, CELL_H = 9, 18

-- Whether a float of a detail matches the vector's: within 1%, or 0.01
-- where it is under 1 (conformance/README.md).
local function near(got, want)
	return type(got) == "number" and math.abs(got - want) <= math.max(0.01, math.abs(want) * 0.01)
end

local FLOATS = { dx = CELL_W, dy = CELL_H, scale = 1, rotation = 1 }

-- The pairs of a detail (conformance/README.md, Where and how fast), each
-- with the units the vectors write it in: translation, origin and offset in
-- cells, velocity as it is.
local PAIRS = {
	translation = { CELL_W, CELL_H },
	velocity = { 1, 1 },
	origin = { CELL_W, CELL_H },
	offset = { CELL_W, CELL_H },
}

-- Checks a detail's pairs against the vector's, and drops them from both:
-- null is none, one the vector leaves out need only be two floats, and one
-- it writes matches within a CSS pixel.
local function check_pairs(got, want, ev, what)
	for k, unit in pairs(PAIRS) do
		local g, w = got[k], want[k]
		if w == vim.NIL then
			eq(g, nil, what .. ": event detail " .. k)
		elseif w == nil then
			if g ~= nil then
				eq(ev[k](ev) ~= nil, true, what .. ": event detail " .. k .. " is two floats")
			end
		else
			local p = ev[k](ev)
			eq(p ~= nil, true, what .. ": event detail " .. k .. " is two floats")
			for i, axis in ipairs({ "x", "y" }) do
				local tol = k == "velocity" and 0.01 or 1
				eq(
					math.abs(p[axis] - w[i] * unit[i]) <= tol,
					true,
					what .. ": event detail " .. k .. " " .. vim.inspect(g) .. ", want " .. vim.inspect(w)
				)
			end
		end
		got[k], want[k] = nil, nil
	end
end

local function check_events(events, expected, what)
	eq(#events, #expected, what .. ": number of events")
	for j, event in ipairs(events) do
		local want = expected[j]
		eq(event.e, want.e, what .. ": event kind")
		eq(event.s, want.s ~= vim.NIL and want.s or nil, what .. ": event surface")
		eq(event.t, want.t ~= vim.NIL and want.t or nil, what .. ": event target")
		if want.detail ~= nil then
			local detail = want.detail ~= vim.NIL and want.detail or nil
			local got = event.detail
			if detail and got then
				detail = vim.tbl_extend("force", {}, detail)
				got = vim.tbl_extend("force", {}, got)
				check_pairs(got, detail, event_messages[event]:event(), what)
				for k, unit in pairs(FLOATS) do
					if detail[k] ~= nil then
						local w = detail[k] * ((k == "dx" or k == "dy") and unit or 1)
						eq(
							near(got[k], w),
							true,
							what .. ": event detail " .. k .. " " .. tostring(got[k]) .. ", want " .. w
						)
						detail[k] = got[k]
					end
				end
			end
			eq(got, detail, what .. ": event detail")
		end
	end
end

local function check_reply(replies, expected, what)
	if expected == nil then
		return
	elseif expected == vim.NIL then
		eq(#replies, 0, what .. ": replies")
		return
	end
	eq(#replies, 1, what .. ": replies")
	local message = replies[1]
	local reply = message:reply()
	for key, value in pairs(expected) do
		if key == "code" or key == "detail" then
			eq(reply[key], value, what .. ": " .. key)
		elseif key == "body" then
			local body = assert(message:body())
			for name, field in pairs(value) do
				eq(body[name], field ~= vim.NIL and field or nil, what .. ": body." .. name)
			end
		elseif key == "types" then
			local body, kinds = message:body()
			eq(typed(body, nil, value, kinds), true, what .. ": types")
		else
			eq(message.control[key], value ~= vim.NIL and value or nil, what .. ": " .. key)
		end
	end
end

local function key_name(step)
	local name = step.key == " " and "space" or step.key
	return table.concat(vim.list_extend(vim.deepcopy(step.keys or {}), { name }), "+")
end

local function check_inspect(host, step, what)
	local document = require("document")
	local state = host.docs[step.inspect[1]]
	local node = state and document.find(state.tree, step.inspect[2])
	if step.expect == vim.NIL then
		eq(node, nil, what)
		return
	end
	assert(node, what .. ": no element " .. step.inspect[2])
	local children = {}
	for _, child in ipairs(node.children) do
		if child.tag then
			children[#children + 1] = { child.tag, child.attrs.id or vim.NIL, document.text(child) }
		end
	end
	local actual = { tag = node.tag, attrs = node.attrs, text = document.text(node), children = children }
	for k, v in pairs(step.expect) do
		eq(actual[k], v, what .. ": " .. k)
	end
end

local pointerfixtures = require("pointerfixtures")
local HOST_REQUIRES = { ["speaks-0.11"] = true, ["menu-key"] = true }

test("the fake host runs protocol vectors with explicit pointer fixtures", function()
	local hotty = require("hotty")
	local source = table.concat(vim.fn.readfile(root .. "/tests/vectors.json"), "\n")
	local vectors = vim.json.decode(source).vectors
	local typed_vectors = assert(json.decode(source, function(spelling)
		local number = assert(tonumber(spelling))
		return spelling:find("[.eE]") and mp.float(number) or number
	end)).vectors
	local ran, requires, failures = 0, 0, {}
	for i, vector in ipairs(vectors) do
		local missing = false
		local features = type(vector.requires) == "string" and { vector.requires } or vector.requires or {}
		for _, feature in ipairs(features) do
			missing = missing or not HOST_REQUIRES[feature]
		end
		if missing then
			requires = requires + 1
		else
			ran = ran + 1
			local ok, err = pcall(function()
				local host = fakehost.new({ lenient = true })
				local boxes = pointerfixtures.for_vector(vector.name)
				local pointer = pointerfixtures.new(host, boxes)
				for j, step in ipairs(vector.steps) do
					local what = "step " .. j
					local out = ""
					if step.send then
						local body = typed_vectors[i].steps[j].body
						local payload = body and mp.pack(vector_body(body))
							or (step.payload_b64 and vim.base64.decode(step.payload_b64))
							or step.payload
						local control = {}
						for k, v in pairs(step.send) do
							control[#control + 1] = { k, v }
						end
						out = host:feed(hotty.encode(control, payload))
					elseif step.key then
						local used
						used, out = host:key(key_name(step))
						if step.terminal ~= nil then
							eq(not used, step.terminal, what .. ": reached the terminal")
						end
					elseif step.pointer then
						assert(boxes, "missing pointer fixture")
						local used
						out, used = pointer(step)
						if step.pointer == "wheel" and step.terminal ~= nil then
							eq(not used, step.terminal, what .. ": reached the terminal")
						end
					elseif step.inspect then
						check_inspect(host, step, what)
					else
						out = host:feed(assert(step.write, what))
					end
					local replies, events = host_messages(out)
					local expected = step.reply
					if
						type(expected) == "table"
						and step.send.a == "place"
						and (not step.send.r or step.send.r == "auto")
					then
						expected = vim.tbl_extend("force", {}, expected)
						expected.r = nil -- the fake host supplies an estimate
					end
					check_reply(replies, expected, what)
					if step.events then
						local want = vim.tbl_filter(function(ev)
							return ev.e ~= "fit"
						end, step.events)
						check_events(events, want, what)
					end
				end
			end)
			if not ok then
				failures[#failures + 1] = vector.name .. " — " .. err
			end
		end
	end
	say(("host vectors %d passed, %d skipped (requires)"):format(ran - #failures, requires))
	if #failures > 0 then
		fail(table.concat(failures, "\n"))
	end
end)

test("the fake host plays context menus, auxiliary clicks and drags by element", function()
	local hotty = require("hotty")
	local area = { c = 0, r = 0, w = 8, h = 1 }
	local ctx = { c = 2, r = 0, area = area }
	local html = [[
		<div id=outer data-on="rightbutton drag">
			<button id=menu data-on="contextmenu secondary">Menu</button>
		</div>
		<button id=aux data-on="aux drag" value="close">Close</button>
		<a id=link href="next" data-on="aux">Next</a>
	]]
	local secondary, middle = hotty.BUTTON_SECONDARY, hotty.BUTTON_MIDDLE
	for _, version in ipairs({ "0.11", "0.12", "0.13" }) do
		local host = fakehost.new({ version = version })
		host:feed(hotty.query())
		host:feed(hotty.doc("card", html))
		host:feed(hotty.place("card", { cols = 12, rows = 3, press = true }))
		host:feed(hotty.focus("card", "menu"))
		local function pointer(phase, target, button, at)
			local _, events = host_messages(host:pointer("card", phase, target, button, at or ctx))
			return events
		end
		local kind = "mouse"
		eq(
			pointer("down", "menu", secondary, { c = 2, r = 0, area = area, mods = hotty.MOD_SHIFT }),
			{ { e = "pointer", detail = { pointer = "mouse" } } },
			"the pointer event comes first"
		)
		eq(pointer("up", "menu", secondary), {})
		eq(host.focused.attrs.id, "menu")
		eq(pointer("down", "menu", secondary), {
			{ e = "contextmenu", s = "card", t = "menu", detail = { c = 2, r = 0, area = area, pointer = kind } },
		})
		eq(pointer("up", "menu", secondary), {})
		eq(pointer("down", "aux", middle), {})
		eq(pointer("up", "aux", middle), {
			{
				e = "auxclick",
				s = "card",
				t = "aux",
				detail = { button = middle, c = 2, r = 0, area = area, value = "close" },
			},
		})
		eq(pointer("down", "link", middle), {})
		eq(pointer("up", "menu", middle), {})
		eq(pointer("down", "outer", secondary), {})
		eq(pointer("up", "menu", secondary), {}, "the inner contextmenu wins at release")
		eq(pointer("down", "outer", secondary), {})
		eq(pointer("up", "outer", secondary)[1].detail.button, secondary)
		eq(pointer("down", "aux", middle), {})
		eq(pointer("move", "menu", middle, { c = 3, r = 0, past_slop = false }), {})
		local drag = pointer("move", "menu", middle, { c = 5, r = 1 })
		eq(drag, {
			{ e = "dragstart", s = "card", t = "aux", detail = { button = middle, c = 2, r = 0, pointer = kind } },
			{ e = "drag", s = "card", t = "outer", detail = { c = 5, r = 1 } },
		})
		local ended = { c = 2, r = 0 }
		if version ~= "0.11" then
			ended.translation, ended.velocity = { 0, 0 }, { 0, 0 }
		end
		eq(pointer("up", "aux", middle), {
			{ e = "dragend", s = "card", t = "aux", detail = ended },
		})
		local used, out = host:key("shift+f10")
		eq(used, true)
		local _, events = host_messages(out)
		eq(events, { { e = "contextmenu", s = "card", t = "menu" } })
	end
end)

test("the fake host plays fingers, a gesture, a wheel and the kind of pointer (SDK.md §4.4)", function()
	local hotty = require("hotty")
	for _, version in ipairs({ "0.13", "0.12", "0.11" }) do
		local new = version ~= "0.11"
		-- A 0.12 session's dragend says how far and how fast, its gestureend
		-- how far the centre moved; a 0.11 session's gesture names its
		-- rotation angle.
		local function ended(detail, tr)
			if new then
				detail.translation, detail.velocity = tr, { 0, 0 }
			end
			return detail
		end
		local turn = new and "rotation" or "angle"
		local host = fakehost.new({ version = version })
		host:feed(hotty.query())
		host:feed(hotty.doc(
			"board",
			[[
			<div id=map data-on="gesture wheel">
				<i id=fa data-on=drag>a</i><i id=fb data-on=drag>b</i><b id=ok data-on=click>ok</b>
			</div>
		]]
		))
		host:feed(hotty.place("board", { cols = 20, rows = 4 }))
		local function events(out)
			local _, evs = host_messages(out)
			return evs
		end
		local function touch(phase, target, finger, c, r)
			return events(host:finger("board", phase, target, finger, { c = c, r = r }))
		end
		local f = 0
		eq(
			touch("down", "fa", "left", 1, 0),
			{ { e = "pointer", detail = { pointer = "touch" } } },
			version .. ": a touch's kind first"
		)
		eq(touch("move", "fb", "left", 5, 0), {
			{
				e = "dragstart",
				s = "board",
				t = "fa",
				detail = { c = 1, r = 0, finger = f, pointer = "touch" },
			},
			{ e = "drag", s = "board", t = "fb", detail = { c = 5, r = 0, finger = f } },
		})
		eq(touch("down", "fb", "right", 8, 0), {}, "a second finger")
		eq(touch("move", "fa", "right", 2, 1), {
			{
				e = "dragstart",
				s = "board",
				t = "fb",
				detail = { c = 8, r = 0, finger = 1, pointer = "touch" },
			},
			{ e = "drag", s = "board", t = "fa", detail = { c = 2, r = 1, finger = 1 } },
		})
		eq(touch("up", "fa", "right", 2, 1), {
			{ e = "dragend", s = "board", t = "fa", detail = ended({ c = 2, r = 1, finger = 1 }, { -54, 18 }) },
		})
		eq(touch("down", "ok", "tap", 12, 0), {}, "the free number")
		eq(touch("up", "ok", "tap", 12, 0), {
			{ e = "click", s = "board", t = "ok", detail = { pointer = "touch" } },
		})
		local gesture = events(host:gesture("board", "start", "fa", { c = 3, r = 0, fingers = 2 }))
		eq(gesture, {
			{ e = "dragend", s = "board", detail = ended({ c = 5, r = 0, finger = 0, cut = true }, { 36, 0 }) },
			{
				e = "gesturestart",
				s = "board",
				t = "map",
				detail = { c = 3, r = 0, fingers = 2, pointer = "touch" },
			},
		}, "it takes over the drag")
		eq(events(host:gesture("board", "change", nil, { c = 4, r = 0, fingers = 2, scale = 1.5, rotation = -10 })), {
			{
				e = "gesture",
				s = "board",
				t = "map",
				detail = { c = 4, r = 0, fingers = 2, scale = 1.5, [turn] = -10 },
			},
		})
		local gestureend = { c = 4, r = 0, fingers = 2, scale = 2, [turn] = 0 }
		if new then
			gestureend.translation = { 9, 0 }
		end
		eq(events(host:gesture("board", "end", nil, { c = 4, r = 0, fingers = 2, scale = 2 })), {
			{ e = "gestureend", s = "board", t = "map", detail = gestureend },
		})
		local out, used =
			host:pointer("board", "wheel", "fb", nil, { c = 6, r = 1, by = { 0, -1 }, mods = hotty.MOD_CTRL })
		eq(used, true, "the wheel is the element's")
		eq(events(out), {
			{ e = "pointer", detail = { pointer = "mouse" } },
			{
				e = "wheel",
				s = "board",
				t = "map",
				detail = { dx = 0, dy = -18, c = 6, r = 1, mods = 4, pointer = "mouse", precise = true },
			},
		})
		out = host:pointer("board", "down", "ok", nil, { c = 12, r = 0, pointer = "pen" })
		eq(events(out)[1], { e = "pointer", detail = { pointer = "pen" } }, "a pen now")
	end
end)

test("a new query starts the pointer kind again; a detached surface hears no pointer event (SPEC §9)", function()
	local hotty = require("hotty")
	local host = fakehost.new()
	host:feed(hotty.query())
	host:feed(hotty.doc("card", "<button id=ok data-on=click>ok</button>"))
	host:feed(hotty.place("card", { cols = 12, rows = 3, press = true }))
	local at = { c = 1, r = 0 }
	local function pointer_events(out)
		local _, events = host_messages(out)
		local n = 0
		for _, e in ipairs(events) do
			n = n + (e.e == "pointer" and 1 or 0)
		end
		return n
	end
	eq(pointer_events(host:pointer("card", "down", "ok", nil, at)), 1, "the first input")
	host:pointer("card", "up", "ok", nil, at)
	eq(pointer_events(host:pointer("card", "down", "ok", nil, at)), 0, "the same kind again")
	host:pointer("card", "up", "ok", nil, at)
	host:feed(hotty.query())
	eq(pointer_events(host:pointer("card", "down", "ok", nil, at)), 1, "a new query: the kind once more")
	host:pointer("card", "up", "ok", nil, at)
	host:feed(hotty.doc("card", "<button id=ok data-on=click>ok</button>", { detached = true }))
	host:feed(hotty.query())
	eq(pointer_events(host:pointer("card", "down", "ok", nil, at)), 0, "a detached surface: none")
	host:pointer("card", "up", "ok", nil, at)
	host:feed(hotty.doc("card", "<button id=ok data-on=click>ok</button>"))
	host:feed(hotty.place("card", { cols = 12, rows = 3, press = true }))
	eq(pointer_events(host:pointer("card", "down", "ok", nil, at)), 1, "heard nothing of it, so it comes now")
end)

test("primary drag starts before focus changes and clicks its named source on release", function()
	local hotty = require("hotty")
	local host = fakehost.new()
	host:feed(hotty.query())
	host:feed(hotty.doc(
		"card",
		[[
		<input id=field>
		<button id=drag data-on="drag click"><span id=child><i data-on=drag>Child</i></span></button>
	]]
	))
	host:feed(hotty.place("card", { cols = 12, rows = 3, press = true }))
	host:feed(hotty.focus("card", "field"))
	eq(host:key("x"), true)
	local function pointer(phase, target)
		local _, events = host_messages(host:pointer("card", phase, target, 0, { c = 1, r = 1 }))
		return events
	end
	eq(pointer("down", "drag"), {
		{ e = "pointer", detail = { pointer = "mouse" } },
		{ e = "press", s = "card", t = "drag", detail = { pointer = "mouse" } },
		{ e = "dragstart", s = "card", t = "drag", detail = { c = 1, r = 1, pointer = "mouse" } },
		{ e = "change", s = "card", t = "field", detail = { value = "x", rev = 1 } },
		{ e = "focus", s = "card", t = "drag" },
	})
	local child = require("document").find(host.docs.card.tree, "child").children[1]
	eq(pointer("up", child), {
		{
			e = "dragend",
			s = "card",
			t = "drag",
			detail = { c = 1, r = 1, translation = { 0, 0 }, velocity = { 0, 0 } },
		},
		{ e = "click", s = "card", t = "drag", detail = { pointer = "mouse" } },
	})
	eq(pointer("down", child), {
		{ e = "press", s = "card", t = "child", detail = { pointer = "mouse" } },
		{ e = "focus", s = "card", t = "drag" },
	})
end)

test("primary label clicks focus and activate associated controls", function()
	local hotty = require("hotty")
	local host = fakehost.new()
	host:feed(hotty.query())
	host:feed(hotty.doc(
		"card",
		[[
		<input id=field>
		<label id=explicit for=field>Field</label>
		<label id=implicit><span id=text>Check</span><input id=box type=checkbox></label>
	]]
	))
	host:feed(hotty.place("card", { cols = 12, rows = 3, press = true }))
	local function pointer(phase, target)
		local _, events = host_messages(host:pointer("card", phase, target, 0, { c = 1, r = 1 }))
		return events
	end
	eq(pointer("down", "explicit"), {
		{ e = "pointer", detail = { pointer = "mouse" } },
		{ e = "press", s = "card", t = "explicit", detail = { pointer = "mouse" } },
		{ e = "focus", s = "card", t = "field" },
	})
	eq(pointer("up", "explicit"), {})
	eq(pointer("down", "text"), {
		{ e = "press", s = "card", t = "text", detail = { pointer = "mouse" } },
		{ e = "focus", s = "card", t = "box" },
	})
	eq(pointer("up", "text"), {
		{ e = "change", s = "card", t = "box", detail = { checked = true, value = "on", rev = 1 } },
	})
end)

test("focus fixup checks href, contenteditable and tabindex without CSS layout", function()
	local hotty = require("hotty")
	local host = fakehost.new()
	host:feed(hotty.query())
	host:feed(hotty.doc(
		"card",
		[[
		<a id=link href=next>Next</a>
		<div id=edit contenteditable></div>
		<div id=last tabindex=0>Last</div>
	]]
	))
	host:feed(hotty.focus("card", "link"))
	local _, events = host_messages(host:feed(hotty.remove_attr("card", "link", "href")))
	eq(events, {})
	eq(host.focused, nil)
	host:feed(hotty.focus("card", "edit"))
	eq(host:key("x"), true)
	_, events = host_messages(host:feed(hotty.remove_attr("card", "edit", "contenteditable")))
	eq(events, { { e = "change", s = "card", t = "edit", detail = { value = "x", rev = 1 } } })
	eq(host.focused, nil)
	local used, out = host:key("shift+tab")
	eq(used, true)
	_, events = host_messages(out)
	eq(events, { { e = "focus", s = "card", t = "last" } })
end)

test("the document body merges missing bindings and ignores body tags in deltas", function()
	local hotty = require("hotty")
	local document = require("document")
	local host = fakehost.new()
	host:feed(hotty.query())
	host:feed(hotty.doc(
		"card",
		[[
		<html data-keys-inner="q=program"><body id=body data-keys-inner="s=program">
			<div id=target></div>
		</body><body id=duplicate data-keys="mod+u=prefix" data-keys-inner="r=prefix"></body></html>
	]]
	))
	local tree = host.docs.card.tree
	local body = document.find(tree, "body")
	eq(body.attrs["data-keys"], "mod+u=prefix")
	eq(body.attrs["data-keys-inner"], "s=program")
	eq(document.find(tree, "duplicate"), nil)
	host:feed(hotty.set_text("card", "target", "keep"))
	host:feed(
		hotty.delta(
			"card",
			{ hotty.append("target", '<body id=fragment data-keys="x=prefix"><b id=child>child</b></body>') }
		)
	)
	eq(document.find(tree, "fragment"), nil)
	eq(document.find(tree, "child").parent.attrs.id, "target")
	host:feed(hotty.focus("card"))
	eq(host:key("q"), false)
	eq(host.prefix, false)
	eq(host:key("s"), false)
	eq(host.prefix, false)
	eq(host:key("ctrl+u"), false)
	eq(host.prefix, true)
end)

test("focus eligibility, detached replacement and readonly controls", function()
	local hotty = require("hotty")
	local host = fakehost.new()
	host:feed(hotty.query())
	host:feed(hotty.doc(
		"card",
		[[
		<base href="https://example.com/docs/">
		<a id=link href=next target=_blank tabindex=0>Next</a>
		<details open><summary id=first>First</summary><summary id=second>Second</summary></details>
		<summary id=outside>Outside</summary>
		<input id=field readonly value=apple data-on=input>
	]]
	))
	for _, id in ipairs({ "link", "second", "outside" }) do
		host:feed(hotty.focus("card", id))
		eq(host.focused, nil)
	end
	host:key("tab")
	eq(host.focused.attrs.id, "first")
	host:key("tab")
	eq(host.focused.attrs.id, "field")
	for _, key in ipairs({ "x", "backspace", "delete" }) do
		local used, out = host:key(key)
		eq({ used, out }, { true, "" })
	end
	eq({ host.focused.field.value, host.focused.rev }, { "apple", 0 })
	host:feed(hotty.set_field("card", "field", { rev = 0, value = "pear" }))
	eq({ host.focused.field.value, host.focused.rev }, { "pear", 0 })
	eq(host:feed(hotty.doc("card", "<input id=next>", { detached = true })), "")
	eq(host.keyboard, nil)
	eq(host.focused, nil)
	eq(host.prefix, nil)
end)

test("aux resolves relative URLs and keeps declined chords with the terminal", function()
	local hotty = require("hotty")
	local host = fakehost.new()
	host:feed(hotty.query())
	host:feed(hotty.doc(
		"card",
		[[
		<base href="https://example.com/docs/">
		<a id=link href="../next?view=1#anchor" data-on=aux>Next</a>
		<a id=external href=next target=_blank data-on=aux>External</a>
		<div id=parent data-on=aux><a id=child href=next target=_blank data-on=aux>Child</a></div>
		<b id=menu data-on=contextmenu>Menu</b>
	]]
	))
	host:feed(hotty.place("card", { cols = 12, rows = 3 }))
	local function pointer(phase, target, button, mods)
		local _, events = host_messages(host:pointer("card", phase, target, button, { c = 1, r = 0, mods = mods }))
		return events
	end
	pointer("down", "link", 1)
	eq(pointer("up", "link", 1)[1].detail.url, "https://example.com/next?view=1#anchor")
	pointer("down", "child", 1)
	local event = pointer("up", "child", 1)[1]
	eq(event.t, "parent")
	eq(event.detail.href, nil)
	for _, target in ipairs({ "external", "link" }) do
		local mods = target == "link" and hotty.MOD_ALT or 0
		eq(pointer("down", target, 1, mods), {})
		eq(pointer("down", "menu", 2), {})
		eq(pointer("up", target, 1), {})
		eq(pointer("down", "link", 3), {})
		eq(pointer("up", "menu", 2), {})
		eq(pointer("up", "link", 3), {})
		eq(pointer("down", "menu", 2)[1].e, "contextmenu")
		eq(pointer("up", "menu", 2), {})
	end
end)

test("the host answers in the highest version a query shares, EVERSION when none", function()
	local hotty = require("hotty")
	local function answer(host, v)
		local ctl = { { "a", "q" }, { "n", "1" } }
		if v then
			ctl[#ctl + 1] = { "v", v }
		end
		local seg = hotty.scanner():feed(host:feed(hotty.encode(ctl)))[1]
		local _, m = hotty.decoder():feed(seg.data)
		local r = m:reply()
		if r.ok then
			return (m:body()).v
		end
		return r.code .. " " .. r.detail
	end
	local host = fakehost.new()
	eq(answer(host, "0.11,0.12"), "0.12")
	eq(host.session, "0.12")
	eq(answer(host, "0.12,0.11"), "0.12", "in any order")
	eq(answer(host, "0.11"), "0.11")
	eq(host.session, "0.11", "the negotiated 0.11 session")
	eq(answer(host, "0.12"), "0.12")
	eq(answer(host, "0.10"), "EVERSION 0.13,0.12,0.11")
	eq(answer(fakehost.new({ version = "0.12" }), "0.11"), "EVERSION 0.12")
	eq(hotty.query(), "\27]7279;a=q:n=1:v=0.11,0.12,0.13\27\\\27[c")
end)

test("a full reset ends the fake host session, including a split ESC c", function()
	local hotty = require("hotty")
	for _, split in ipairs({ false, true }) do
		local host = fakehost.new()
		host:feed(hotty.query())
		host:feed(hotty.doc("old", "<p>old</p>", { q = 2 }))
		host:feed(hotty.place("old", { cols = 10, rows = 1 }, { q = 2 }))
		eq(host.session, "0.13")
		if split then
			host:feed("\27")
			host:feed("c")
		else
			host:feed("\27c")
		end
		eq(host.session, nil)
		eq(host.docs, {})
		eq(host.placements, {})
		eq(host.flags, {})
		host:feed(hotty.query())
		eq(host.session, "0.13")
	end
end)

-- Placement -------------------------------------------------------------------

test("a surface below a line: its document once, placed on the row after, room made", function(spawn)
	local t = spawn()
	local p = card(t)
	eq({ p.x, p.y, p.c, p.r, p.window, p.C }, { 0, 5, 20, 3, nil, true })
	local doc = t.host:commands("doc", "t-card")
	eq(#doc, 1)
	eq(doc[1].payload, "<button id=go>Go</button> <span id=label></span>")
	eq(doc[1].control.q, nil, "a document answers errors: q=1 is implied")
	eq(doc[1].control.d, nil, "attached")
	eq(t.host:commands("place", "t-card")[1].control.q, nil)
	-- Line 6 is three rows lower: on screen row 8 (0-based), where it was on 5.
	eq(t.lua("return vim.fn.screenpos(0, 6, 1).row"), 9)
	eq(t.host.problems, {})
	return t
end)

test("a surface over a buffer position", function(spawn)
	local t = spawn()
	t.lua(SETUP)
	wait(function()
		return t.lua("return T.mode") == "native"
	end, "native")
	t.lua(
		[[T.session:surface("tag", { html = "<b>!</b>", anchor = { buf = 0, row = 2, col = 3 }, cols = 4, rows = 1 })]]
	)
	wait(function()
		return t.host.placements["t-tag"] ~= nil
	end, "the placement")
	local p = t.host.placements["t-tag"]
	eq({ p.x, p.y, p.c, p.r }, { 3, 2, 4, 1 })
	return t
end)

test("scroll goes with the document; a new scroll sends it again, another key does not", function(spawn)
	local t = spawn()
	t.lua(SETUP)
	wait(function()
		return t.lua("return T.mode") == "native"
	end, "native")
	t.lua([[T.list = T.session:surface("list", {
		html = "<ul></ul>", anchor = { buf = 0, row = 2, col = 0 }, cols = 10, rows = 3, scroll = 1,
	})]])
	wait(function()
		return t.host.placements["t-list"] ~= nil
	end, "the placement")
	eq(t.host:commands("doc", "t-list")[1].control.scroll, "1")
	t.lua("T.list:set({ z = 1 })")
	wait(function()
		local p = t.host.placements["t-list"]
		return p and p.z == 1
	end, "placed again")
	eq(#t.host:commands("doc", "t-list"), 1, "a placement key does not send the document")
	t.lua("T.list:set({ scroll = 0 })")
	wait(function()
		return #t.host:commands("doc", "t-list") == 2
	end, "the document again")
	eq(t.host:commands("doc", "t-list")[2].control.scroll, nil)
	eq(t.host.problems, {})
	return t
end)

test("a click reaches the surface's handler, whose delta reaches the host", function(spawn)
	local t = spawn()
	card(t)
	t.send(t.host:event("t-card", "click", "go"))
	wait(function()
		local d = t.host:commands("delta", "t-card")
		return #d == 1
	end, "the delta")
	local d = t.host:commands("delta", "t-card")[1]
	eq({ ops(d)[1].op, ops(d)[1].target, ops(d)[1].value, d.control.q }, { "text", "label", "clicked", "2" })
	eq(t.lua("return T.events"), { { kind = "click", target = "go", name = "card" } })
	return t
end)

test(
	"pace: the placement says it, commands carry the card's count, and a round no handler answered gets a=ready (SDK.md §4.9)",
	function(spawn)
		local t = spawn()
		card(t)
		t.lua("T.card:set({ pace = true })")
		wait(function()
			local p = t.host.placements["t-card"]
			return p and p.pace
		end, "a paced placement")
		local place = t.host:commands("place", "t-card")
		eq(place[#place].control.pace, "1")
		eq(place[#place].control.ack, "0", "nothing read yet")
		local function acks()
			local out = {}
			for _, e in ipairs(t.host:commands("ready", "t-card")) do
				out[#out + 1] = e.control.ack
			end
			return out
		end
		t.send(t.host:event("t-card", "dragstart", "go", { c = 1, r = 0 }))
		wait(function()
			return #acks() == 1
		end, "the dragstart's answer")
		-- Two drags at once: the first goes, and the second is held until the
		-- first is answered, and then answered too.
		t.send(
			t.host:event("t-card", "drag", nil, { c = 2, r = 0 })
				.. t.host:event("t-card", "drag", nil, { c = 3, r = 0 })
		)
		wait(function()
			return #acks() == 3
		end, "every round answered")
		eq(acks(), { "1", "2", "3" })
		eq(#t.host.holding, 0, "nothing held")
		t.send(t.host:event("t-card", "click", "go"))
		wait(function()
			return #t.host:commands("delta", "t-card") == 1
		end, "the click's delta")
		t.settle()
		eq(t.host:commands("delta", "t-card")[1].control.ack, "4", "the handler's delta answers")
		eq(#acks(), 3, "and no a=ready after it")
		eq(t.host.problems, {})
		return t
	end
)

test("a press with a button and a cell, as an 0.8 host sent them, reaches the handler", function(spawn)
	local t = spawn()
	card(t)
	t.send(t.host:event("t-card", "press", "go", { button = 2, c = 3, r = -1 }))
	wait(function()
		return t.lua("return T.press") ~= nil
	end, "the press")
	eq(t.lua("return T.press"), { button = 2, c = 3, r = -1 })
	return t
end)

test("events of other surfaces, and other OSCs, are not the session's", function(spawn)
	local t = spawn()
	card(t)
	t.send(t.host:event("someone-else", "click", "go"))
	t.send("\27]11;rgb:ffff/ffff/ffff\27\\")
	t.send(t.host:event("t-card", "zoom", "map", { z = 2 }))
	wait(function()
		return #t.lua("return T.events") == 1
	end, "the zoom")
	eq(t.lua("return T.events"), { { kind = "zoom", target = "map", name = "card" } })
	return t
end)

-- Layout ----------------------------------------------------------------------

test("scrolling moves the surface; out of view, kept, it is hidden; back, placed without its document", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[vim.cmd("normal! 3\5")]])
	wait(function()
		return t.host.placements["t-card"] and t.host.placements["t-card"].y == 2
	end, "the placement on row 2")
	t.lua([[vim.cmd("normal! 2\5")]])
	wait(function()
		return t.host.placements["t-card"] == nil
	end, "the hide")
	eq(#t.host:commands("hide", "t-card"), 1)
	eq(#t.host:commands("del", "t-card"), 0)
	t.lua([[vim.cmd("normal! 5\25")]])
	wait(function()
		return t.host.placements["t-card"] and t.host.placements["t-card"].y == 5
	end, "the placement back on row 5")
	eq(#t.host:commands("doc", "t-card"), 1)
	return t
end)

test("a surface not kept is deleted out of view, and sent again in view", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[T.card:set({ keep = false })]])
	t.lua([[vim.cmd("normal! 6\5")]])
	wait(function()
		return #t.host:commands("del", "t-card") == 1
	end, "the del")
	t.lua([[vim.cmd("normal! 6\25")]])
	wait(function()
		return #t.host:commands("doc", "t-card") == 2 and t.host.placements["t-card"]
	end, "the document again")
	return t
end)

test("a surface set out of view is taken off the screen", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[T.card:set({ anchor = { screen = { 0, 500 } } })]])
	wait(function()
		return #t.host:commands("hide", "t-card") == 1
	end, "the hide")
	eq(t.host.placements["t-card"], nil)
	t.lua([[T.card:set({ anchor = { screen = { 2, 1 } } })]])
	wait(function()
		local p = t.host.placements["t-card"]
		return p and p.x == 2 and p.y == 1
	end, "placed again")
	eq(t.host.problems, {})
	return t
end)

test("a surface past the window's bottom shows the part in view, through a window", function(spawn)
	local t = spawn()
	card(t)
	-- The window shows rows 0 to 21; line 20 is on row 19, so the card
	-- takes rows 20 to 22, and row 22 is the status line.
	t.lua([[T.card:set({ anchor = { buf = 0, row = 19, below = true } })]])
	wait(function()
		local p = t.host.placements["t-card"]
		return p and p.y == 20
	end, "the placement on row 20")
	local p = t.host.placements["t-card"]
	eq(p.window, { x = 0, y = 0, w = 20, h = 2 })
	eq({ p.c, p.r }, { 20, 3 })
	return t
end)

test("edits above the anchor move the surface with its line", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[vim.api.nvim_buf_set_lines(0, 0, 0, false, { "new 1", "new 2" })]])
	wait(function()
		local p = t.host.placements["t-card"]
		return p and p.y == 7
	end, "the placement on row 7")
	return t
end)

test("a fold above the anchor moves the surface up: a redraw with no event of its own", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[vim.cmd("1,3fold")]])
	wait(function()
		local p = t.host.placements["t-card"]
		return p and p.y == 3
	end, "the placement on row 3")
	return t
end)

test("a split: the surface goes with the current window showing its buffer, clipped to it", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[vim.cmd("split")]])
	t.settle()
	-- Two windows of 10 and 11 rows: the top one is current.
	local top = t.host.placements["t-card"]
	eq({ top.x, top.y, top.window }, { 0, 5, nil })
	t.lua([[vim.cmd("wincmd j")]])
	wait(function()
		local p = t.host.placements["t-card"]
		return p and p.y > 10
	end, "the placement in the lower window")
	local info = t.lua("local i = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1] return { i.winrow, i.topline }")
	local p = t.host.placements["t-card"]
	eq(p.y, info[1] - 1 + (5 - (info[2] - 1)), "below line 5 in the lower window")
	return t
end)

test("a floating window over the surface hides it, and closing it places it again", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[
		local b = vim.api.nvim_create_buf(false, true)
		T.float = vim.api.nvim_open_win(b, false, { relative = "editor", row = 6, col = 4, width = 10, height = 2 })
	]])
	wait(function()
		return t.host.placements["t-card"] == nil
	end, "the hide")
	t.lua([[vim.api.nvim_win_close(T.float, true)]])
	wait(function()
		return t.host.placements["t-card"] ~= nil
	end, "the placement again")
	return t
end)

test("rows auto: measured by the first placement, then room made and clipped as any", function(spawn)
	local t = spawn({ auto_rows = 2 })
	t.lua(SETUP)
	wait(function()
		return t.lua("return T.mode") == "native"
	end, "native")
	t.lua(
		[[T.session:surface("auto", { html = "<p>a</p><p>b</p>", anchor = { buf = 0, row = 0, below = true }, cols = 30 })]]
	)
	wait(function()
		return #t.host:commands("place", "t-auto") >= 2
	end, "two placements")
	local places = t.host:commands("place", "t-auto")
	eq(places[1].control.r, "auto")
	eq(places[1].control.n ~= nil, true, "numbered, for the rows")
	eq(places[1].control.q, nil, "n alone asks for the reply")
	eq(places[#places].control.r, "2")
	wait(function()
		return t.lua("return vim.fn.screenpos(0, 2, 1).row") == 4
	end, "two rows of room under line 1")
	return t
end)

-- What the host loses ----------------------------------------------------------

test("ENOENT to a placement: the document again, and the placement", function(spawn)
	local t = spawn()
	card(t)
	t.host:forget()
	t.lua([[vim.cmd("normal! \5")]])
	wait(function()
		return #t.host:commands("doc", "t-card") == 2 and t.host.placements["t-card"]
	end, "the document again")
	eq(t.lua("return T.errors"), { { code = "ENOENT", name = "card" } })
	return t
end)

test("the terminal can change: detected again, and the documents sent again", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[vim.api.nvim_exec_autocmds("VimResume", {})]])
	wait(function()
		return t.host.queries == 2 and #t.host:commands("doc", "t-card") == 2
	end, "a second query and document")
	eq(t.lua("return T.mode"), "native")
	return t
end)

test("a resize, which the TUI starts with an erase: every surface placed again", function(spawn)
	local t = spawn()
	card(t)
	local erased = t.host.erased or 0
	vim.fn.jobresize(t.chan, 100, 30)
	wait(function()
		return (t.host.erased or 0) > erased and t.host.placements["t-card"] ~= nil
	end, "the erase, then the placement again")
	local p = t.host.placements["t-card"]
	eq({ p.x, p.y }, { 0, 5 })
	return t
end)

test("relayout(true) places every surface again, changed or not", function(spawn)
	local t = spawn()
	card(t)
	t.lua("T.session:relayout(true)")
	wait(function()
		return #t.host:commands("place", "t-card") == 2
	end, "a second placement")
	return t
end)

test("p, f and v belong to the surface: sent when they change, not with every placement", function(spawn)
	local t = spawn()
	card(t)
	local function places()
		return t.host:commands("place", "t-card")
	end
	eq({ places()[1].control.p, places()[1].control.f, places()[1].control.v }, {}, "none wanted: none sent")
	t.lua("T.card:set({ press = true, hover = true })")
	wait(function()
		return #places() == 2
	end, "a placement with the flags")
	eq({ places()[2].control.p, places()[2].control.f, places()[2].control.v }, { "1", nil, "1" })
	t.lua("T.session:relayout(true)")
	wait(function()
		return #places() == 3
	end, "a placement again")
	eq({ places()[3].control.p, places()[3].control.v }, {}, "as they were")
	t.lua("T.card:set({ press = false, fit = true })")
	wait(function()
		return #places() == 4
	end, "a placement with the flags changed")
	eq({ places()[4].control.p, places()[4].control.f, places()[4].control.v }, { "0", "1", nil })
	eq(t.host.flags["t-card"], { press = false, fit = true, hover = true })
	eq(t.host.problems, {})
	return t
end)

test("a caps event folds into the terminal's capabilities", function(spawn)
	local t = spawn()
	card(t)
	local mp = require("msgpack_writer")
	-- cellcss is a map of floats: this detail does not decode.
	t.send(hotty_caps_event(mp.pack({ cellcss = mp.float(12) })))
	t.settle()
	eq(t.lua("return T.term.caps.cell_css.w"), 9, "a detail that does not decode changes nothing")
	t.send(hotty_caps_event(mp.pack({ cellcss = { w = mp.float(12), h = mp.float(24) }, limits = { surfaces = 5 } })))
	wait(function()
		return t.lua("return T.term.caps.cell_css.w") == 12
	end, "the new cell")
	eq(t.lua("return T.term.caps.host"), "fake", "what it leaves out stays")
	eq(t.lua("return T.session.limit"), 5)
	return t
end)

test("a pointer event: the terminal keeps the kind, the mouse until the first and for a kind unknown", function(spawn)
	local t = spawn()
	card(t)
	local mp = require("msgpack_writer")
	local function pointer(kind)
		return require("hotty").encode({ { "a", "ev" }, { "e", "pointer" } }, mp.pack({ pointer = kind }))
	end
	eq(t.lua("return T.term.pointer"), "mouse")
	t.send(pointer("touch"))
	wait(function()
		return t.lua("return T.term.pointer") == "touch"
	end, "the touch")
	t.send(pointer("eraser"))
	wait(function()
		return t.lua("return T.term.pointer") == "mouse"
	end, "a kind it does not know")
	return t
end)

-- The terminal's waits ---------------------------------------------------------

test("a request gets its reply; a fence returns when the DA1 behind it arrives", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[
		local hotty = require("hotty")
		T.term:request(function(o) return hotty.hide("t-card", o) end, function(r, err)
			T.reply = r and { ok = r.ok, re = r.re, n = r.n } or err
		end)
		T.term:fence(function(replies) T.fenced = #replies end)
	]])
	wait(function()
		return t.lua("return T.fenced") ~= nil
	end, "the fence")
	local r = t.lua("return T.reply")
	eq({ r.ok, r.re }, { true, "hide" })
	eq(r.n >= 2, true, "never 1")
	return t
end)

test("closing deletes the session's surfaces", function(spawn)
	local t = spawn()
	card(t)
	t.lua("T.session:close()")
	wait(function()
		return t.host.docs["t-card"] == nil
	end, "the del")
	eq(t.lua("return #vim.api.nvim_buf_get_extmarks(0, require('hotty.nvim').namespace, 0, -1, {})"), 0)
	return t
end)

test("examples/nvim/click.lua: a button that counts its clicks", function(spawn)
	local t = spawn()
	t.lua(
		[[
		vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two", "three" })
		vim.api.nvim_win_set_cursor(0, { 2, 0 })
		T.example = dofile(...)
	]],
		root .. "/examples/nvim/click.lua"
	)
	wait(function()
		return t.host.placements["click-example-card"] ~= nil
	end, "the card")
	local p = t.host.placements["click-example-card"]
	eq({ p.x, p.y, p.c, p.r }, { 0, 2, 40, 2 })
	t.send(t.host:event("click-example-card", "click", "go"))
	t.send(t.host:event("click-example-card", "click", "go"))
	wait(function()
		local d = t.host:commands("delta", "click-example-card")
		return #d == 2
	end, "two deltas")
	eq(ops(t.host:commands("delta", "click-example-card")[2])[1].value, "2 clicks")
	eq(ops(t.host:commands("delta", "click-example-card")[1])[1].value, "1 click")
	-- The second blur may come in a later read than the second delta.
	wait(function()
		return #t.host:commands("blur", "click-example-card") == 2
	end, "the keyboard back to the editor, twice")
	return t
end)

test("examples/nvim/click.lua, not a host: the button in cells", function(spawn)
	local t = spawn({ native = false })
	t.lua(
		[[
		vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two" })
		dofile(...)
	]],
		root .. "/examples/nvim/click.lua"
	)
	wait(function()
		return #t.lua(
			[[return vim.api.nvim_buf_get_extmarks(0, require("hotty.nvim").namespace, 0, -1, { details = true })]]
		) == 2
	end, "the fallback's virtual line")
	eq(t.host.problems, {})
	return t
end)

test("leaving Neovim deletes every session's surfaces", function(spawn)
	local t = spawn()
	card(t)
	t.lua([[
		T.other = require("hotty.nvim").session({ prefix = "u" })
		T.other:surface("x", { html = "<p>x</p>", anchor = { screen = { 40, 1 } }, cols = 5, rows = 1 })
	]])
	wait(function()
		return t.host.placements["u-x"] ~= nil
	end, "the second session's surface")
	pcall(vim.rpcrequest, t.rpc, "nvim_command", "qa!")
	wait(function()
		return #t.host:commands("del", "t-card") == 1 and #t.host:commands("del", "u-x") == 1
	end, "both deleted")
	return t
end)

say(string.format("nvim    %d passed%s", passed, #failures > 0 and (", " .. #failures .. " failed") or ""))
if #failures > 0 then
	os.exit(1)
end
