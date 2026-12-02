--- hotty.nvim is hotty for a Neovim plugin: SDK.md §4.2, a push environment.
---
--- Neovim owns the terminal. Its TUI parses the input and raises
--- TermResponse with each OSC sequence, without its terminator, and with each
--- DA1 answer; a plugin writes to the terminal with nvim_ui_send, whose bytes
--- go out between the TUI's frames, in the order they were sent. So there is
--- no Scanner here: TermResponse feeds the Decoder and the Detector, and
--- waiting is timers and callbacks.
---
--- Two parts:
---   - the terminal (hotty.nvim.term()): one per Neovim. It detects whether
---     the terminal is a host, again whenever the terminal can have changed
---     (a UI attached, a return from suspension), sends commands, numbers
---     requests and fences, and hands events to whoever owns their surface;
---   - a session (hotty.nvim.session()): a plugin's surfaces, each anchored
---     to a buffer position or a screen cell. After the editor draws, the
---     session places each surface where its anchor is now, clipped to its
---     window, and sends only what changed (SDK.md §4.3).
---
--- The wire layer (require("hotty")) never requires vim; this module does.
local hotty = require("hotty")

local api, uv = vim.api, vim.uv or vim.loop

local M = {}

M.REQUEST_TIMEOUT = 3000 -- ms: a numbered command's reply (SDK.md §4.1)
M.FENCE_TIMEOUT = 1000 -- ms: the DA1 behind a fence
M.MAX_SURFACES = 48 -- a session's surfaces on the host, when it sets no lower limit (SDK.md §4.3)

local function now()
	return uv.hrtime() / 1e6
end

-- A one-shot timer whose callback runs on the main loop.
local function after(ms, fn)
	local t = uv.new_timer()
	t:start(math.max(0, math.ceil(ms)), 0, function()
		t:stop()
		t:close()
		vim.schedule(fn)
	end)
	return t
end

local function cancel(t)
	if t and not t:is_closing() then
		t:stop()
		t:close()
	end
end

local function is_da1(seq)
	return seq:find("^\27%[%?[%d;]*c$") ~= nil
end

-- The terminal ----------------------------------------------------------------

local Term = {}
Term.__index = Term

local term_singleton

-- The kinds of pointer this SDK knows; another is the mouse (SPEC §9).
local KNOWN_POINTER = { [hotty.POINTER_MOUSE] = true, [hotty.POINTER_PEN] = true, [hotty.POINTER_TOUCH] = true }

--- Whether a UI that writes to a terminal is attached: nvim_ui_send reaches
--- only those (stdout_tty).
function M.has_tty()
	for _, ui in ipairs(api.nvim_list_uis()) do
		if ui.stdout_tty then
			return true
		end
	end
	return false
end

--- The terminal, made on first use. Its mode is nil before detection, then
--- "detecting", then "native" (a host) or "text" (not one). Its pointer is
--- the kind of pointer the user pointed with last, from the pointer events
--- (SDK.md §4.8): hotty.POINTER_MOUSE until the first, and for a kind this
--- SDK does not know. Its acks (hotty.acks) count the events it hands on,
--- and stamp what it sends (SDK.md §4.9).
function M.term()
	if not term_singleton then
		term_singleton = setmetatable({
			mode = nil,
			caps = nil,
			pointer = hotty.POINTER_MOUSE,
			decoder = hotty.decoder(),
			acks = hotty.acks(),
			next_n = 2, -- 1 is the query's
			requests = {}, -- n to {cb, timer}
			fences = {}, -- in order: {cb, timer, replies}
			listeners = {}, -- functions(message), each told every message no wait claimed
			sessions = {},
			waiting = {}, -- callbacks for the decision
			late = false, -- whether the query asks for a late answer (SPEC §4)
		}, Term)
		term_singleton:attach()
	end
	return term_singleton
end

function Term:attach()
	local group = api.nvim_create_augroup("hotty", { clear = true })
	api.nvim_create_autocmd("TermResponse", {
		group = group,
		callback = function(ev)
			local seq = ev.data and ev.data.sequence or vim.v.termresponse
			if type(seq) == "string" then
				self:input(seq)
			end
		end,
	})
	-- The terminal can change: a UI attached (perhaps another terminal), or
	-- the editor came back from suspension, having left the alternate
	-- screen, which takes surfaces with it (SPEC §5.4).
	api.nvim_create_autocmd({ "UIEnter", "VimResume" }, {
		group = group,
		callback = function()
			self:changed()
		end,
	})
	api.nvim_create_autocmd("UILeave", {
		group = group,
		callback = function()
			vim.schedule(function()
				if not M.has_tty() then
					self:lost()
				end
			end)
		end,
	})
	api.nvim_create_autocmd("VimLeavePre", {
		group = group,
		callback = function()
			-- A copy: each session takes itself out of the list as it closes.
			for _, s in ipairs(vim.list_slice(self.sessions)) do
				s:close()
			end
			self:withdraw()
		end,
	})
	-- While the editor is suspended, a shell reads the terminal: a late
	-- answer must not reach it. On resume, detection runs again.
	api.nvim_create_autocmd("VimSuspend", {
		group = group,
		callback = function()
			self:withdraw()
		end,
	})
end

-- Withdraws a query that asked for a late answer and has had none (SDK.md
-- §4.1), decided or not, so that no answer reaches whatever reads the
-- terminal next.
function Term:withdraw()
	if self.late and self.detector and self.mode ~= hotty.NATIVE then
		self:send(hotty.withdraw_late())
	end
end

--- Writes commands to the terminal, in one write, stamped with the counts
--- they answer (SDK.md §4.9). Returns whether a terminal took them.
function Term:send(data)
	if data == nil or data == "" or not M.has_tty() then
		return false
	end
	api.nvim_ui_send(self.acks:stamp(data))
	return true
end

--- Answers each paced surface, and the terminal's stream where it is paced,
--- whose events were read since the last command that went there (SPEC
--- §9.10): a=ready, which changes nothing. The terminal calls it once the
--- events of a sequence are handled, and what the handlers sent to a
--- surface answers it already; a plugin that sends commands of its own
--- with Term:send needs no other call.
function Term:ready()
	local data = self.acks:ready()
	if data ~= "" and M.has_tty() then
		api.nvim_ui_send(data)
	end
end

-- Calls Term:ready after what is scheduled now, a layout pass among it, so
-- that a pass that sends to a surface answers it first.
function Term:answer()
	if self.answering then
		return
	end
	self.answering = true
	vim.schedule(function()
		self.answering = false
		self:ready()
	end)
end

--- Calls fn(message) with every message the terminal sends that detection,
--- a request or a fence did not take. Returns a function that removes it.
function Term:listen(fn)
	table.insert(self.listeners, fn)
	return function()
		for i, f in ipairs(self.listeners) do
			if f == fn then
				table.remove(self.listeners, i)
				return
			end
		end
	end
end

--- Detects whether the terminal is a host, once (SDK.md §3.8), and calls
--- cb(mode, caps) when it is decided: at once if it is. Detection starts
--- when a terminal is attached.
function Term:detect(cb)
	if self.mode == hotty.NATIVE or self.mode == hotty.TEXT then
		if cb then
			cb(self.mode, self.caps)
		end
		return
	end
	if cb then
		table.insert(self.waiting, cb)
	end
	if self.mode == nil and M.has_tty() then
		self:start()
	end
end

function Term:start()
	self.mode = hotty.DETECTING
	self.caps = nil
	self.pointer = hotty.POINTER_MOUSE
	self.detector = hotty.detector({ n = 1, late = self.late })
	self:send(self.detector:start(now()))
	self:arm()
end

-- A timer for the Detector's next deadline.
function Term:arm()
	cancel(self.timer)
	self.timer = nil
	local det = self.detector
	if det and det.deadline then
		self.timer = after(det.deadline - now(), function()
			if self.detector == det then
				det:tick(now())
				self:after_detector()
			end
		end)
	end
end

function Term:after_detector()
	local det = self.detector
	if det.decided and self.mode == hotty.DETECTING then
		self.mode, self.caps = det.state, det.caps
		self:answered()
		local waiting = self.waiting
		self.waiting = {}
		for _, cb in ipairs(waiting) do
			cb(self.mode, self.caps)
		end
		for _, s in ipairs(self.sessions) do
			s:decided(self.mode, self.caps)
		end
	elseif self.mode == hotty.TEXT and det.state == hotty.NATIVE then
		-- A late answer (SPEC §4): a host attached after all, as to a
		-- multiplexer's pane. Every session hears it, and lays out again.
		self.mode, self.caps = det.state, det.caps
		self:answered()
		for _, s in ipairs(self.sessions) do
			s:decided(self.mode, self.caps)
		end
	end
	if det.done then
		cancel(self.timer)
		self.timer = nil
	else
		self:arm()
	end
end

-- An answer to the query: the session speaks its version, and the
-- terminal's stream counts from here (SPEC §9.10).
function Term:answered()
	if self.caps then
		self.acks.version = self.caps.v
	end
	self.acks:reset_stream()
end

-- The terminal may be another: detect again, and have every session send its
-- documents again.
function Term:changed()
	self:lost()
	vim.schedule(function()
		if M.has_tty() and self.mode == nil then
			self:start()
		end
	end)
end

-- No terminal, or one that has forgotten everything.
function Term:lost()
	cancel(self.timer)
	self.timer, self.detector, self.mode, self.caps = nil, nil, nil, nil
	self.acks = hotty.acks()
	for _, s in ipairs(self.sessions) do
		s:forget()
	end
end

--- Takes one sequence the terminal sent, as TermResponse has it.
function Term:input(seq)
	local t = now()
	if is_da1(seq) then
		local det = self.detector
		if det and not det.done then
			det:da1(t) -- advisory: other listeners see the same answer
			self:after_detector()
		end
		local f = table.remove(self.fences, 1)
		if f then
			cancel(f.timer)
			f.cb(f.replies)
		end
		return
	end
	local result, msg = self.decoder:feed(seq)
	if result ~= hotty.COMPLETE then
		return
	end
	local r = msg:reply()
	if r then
		local det = self.detector
		if det and det:reply(r, t) then
			self:after_detector()
			return
		end
		local req = r.n and self.requests[r.n]
		if req then
			self.requests[r.n] = nil
			cancel(req.timer)
			req.cb(r)
			return
		end
	end
	local claimed = false
	local read = msg:event()
	if read then
		-- Read as it is handed on, before any handler runs (SDK.md §4.9).
		self.acks:read(read)
	end
	local pev = msg.control.a == "ev" and msg.control.e == hotty.EVENT_POINTER and msg:event()
	if pev and self.mode == hotty.NATIVE then
		-- The user points with another kind (SPEC §9).
		self.pointer = KNOWN_POINTER[pev:pointer()] and pev:pointer() or hotty.POINTER_MOUSE
		for _, s in ipairs(self.sessions) do
			s:pointer_changed(self.pointer)
		end
	end
	local ev = msg.control.a == "ev" and msg.control.e == hotty.EVENT_CAPS and msg:event()
	if ev and self.mode == hotty.NATIVE and self.caps then
		-- A capability changed: the terminal's are current (SPEC §4, §9).
		local changed = ev:changed()
		if changed then
			self.caps = self.caps:merge(changed)
			for _, s in ipairs(self.sessions) do
				s:caps_changed(self.caps, changed)
			end
		end
	end
	for _, s in ipairs(self.sessions) do
		claimed = s:message(msg) or claimed
	end
	for _, fn in ipairs(self.listeners) do
		fn(msg)
	end
	if r and not claimed then
		for _, f in ipairs(self.fences) do
			table.insert(f.replies, r)
		end
	end
	if read then
		self:answer()
	end
end

--- Sends one command numbered with n and calls cb(reply) when its reply
--- arrives, or cb(nil, err) after REQUEST_TIMEOUT. build(opts) returns the
--- command, given { n = … }: function(o) return hotty.place(name, pl, o) end.
--- An error reply is a reply. The number is never 1, the query's.
function Term:request(build, cb)
	local n = self.next_n
	self.next_n = n < 2147483647 and n + 1 or 2
	local req = { cb = cb }
	self.requests[n] = req
	req.timer = after(M.REQUEST_TIMEOUT, function()
		if self.requests[n] == req then
			self.requests[n] = nil
			cb(nil, "hotty: no reply in time")
		end
	end)
	if not self:send(build({ n = n })) then
		self.requests[n] = nil
		cancel(req.timer)
		cb(nil, "hotty: no terminal")
	end
	return n
end

--- Waits until the terminal has taken everything written before (it answers
--- DA1 in order), FENCE_TIMEOUT at most, and calls cb(replies): the replies
--- no request or session took meanwhile, such as the errors of commands sent
--- with q=1.
function Term:fence(cb)
	local f = { cb = cb, replies = {} }
	f.timer = after(M.FENCE_TIMEOUT, function()
		for i, x in ipairs(self.fences) do
			if x == f then
				table.remove(self.fences, i)
				cb(f.replies)
				return
			end
		end
	end)
	table.insert(self.fences, f)
	if not self:send("\27[c") then
		table.remove(self.fences)
		cancel(f.timer)
		cb({})
	end
end

-- Sessions --------------------------------------------------------------------

local Session = {}
Session.__index = Session

local Surface = {}
Surface.__index = Surface

local ns = api.nvim_create_namespace("hotty")

--- A plugin's surfaces. opts:
---   prefix      the start of every surface name: the plugin's (required)
---   on_ready    function(mode, caps): the mode is known ("native" or "text"),
---               or, with late, changed from text to native
---   late        ask for a late answer (SPEC §4): a terminal found not to be
---               a host may become one later, as a multiplexer's pane does
---               when a host attaches; the session then draws its surfaces.
---               It is the terminal's: one session asking is enough
---   on_event    function(event, surface): what the user did, in any surface
---   on_error    function(err, surface): a command the host refused
---   on_caps     function(caps, changed): the host's capabilities changed (a
---               caps event, SPEC §4); term.caps is current
---   on_pointer  function(kind): the user points with another kind of
---               pointer (hotty.POINTER_MOUSE, _PEN or _TOUCH; SPEC §9),
---               as for a hint drawn in cells; term.pointer is current
---   max_surfaces  48 by default; the host's limits.surfaces when lower
---   occlude     hide a surface while a floating window or the popup menu
---               covers it (true): surfaces are above the cells, so
---               otherwise they would hide them
function M.session(opts)
	assert(opts and opts.prefix, "hotty.nvim.session: a prefix is required")
	local term = M.term()
	local s = setmetatable({
		term = term,
		prefix = hotty.surface_name(opts.prefix),
		on_ready = opts.on_ready,
		on_event = opts.on_event,
		on_error = opts.on_error,
		on_caps = opts.on_caps,
		on_pointer = opts.on_pointer,
		max_surfaces = opts.max_surfaces or M.MAX_SURFACES,
		occlude = opts.occlude ~= false,
		surfaces = {}, -- by full name
		order = {}, -- full names, in the order they were made
		mode = nil,
		closed = false,
	}, Session)
	table.insert(term.sessions, s)
	s:watch()
	if opts.late and not term.late then
		term.late = true
		-- Detection that did not ask, done or under way, asks again.
		if term.mode == hotty.TEXT or term.mode == hotty.DETECTING then
			term.mode = nil
		end
	end
	term:detect()
	if term.mode == hotty.NATIVE or term.mode == hotty.TEXT then
		vim.schedule(function()
			s:decided(term.mode, term.caps)
		end)
	end
	return s
end

-- The editor's events that move what is on the screen. Each schedules one
-- layout pass, which runs after the editor has drawn: nvim_ui_send's bytes
-- go out at once, while the TUI writes a frame when it flushes, so a
-- placement sent from the event itself would land before the cells it goes
-- with.
local sessions_made = 0

function Session:watch()
	sessions_made = sessions_made + 1
	self.group = api.nvim_create_augroup("hotty-session-" .. sessions_made, { clear = true })
	api.nvim_create_autocmd({
		"WinScrolled",
		"WinResized",
		"WinClosed",
		"WinNew",
		"WinEnter", -- a buffer's anchor shows in the current window
		"BufWinEnter",
		"BufWinLeave",
		"TabEnter",
		"TextChanged",
		"TextChangedI",
		"CompleteChanged",
		"CompleteDone",
	}, {
		group = self.group,
		callback = function()
			self:schedule()
		end,
	})
	-- A resize redraws the whole screen, and the TUI erases it first (ED 2),
	-- which takes the placements with it (SDK.md §4.3): every surface is
	-- placed again, moved or not.
	api.nvim_create_autocmd("VimResized", {
		group = self.group,
		callback = function()
			self:schedule(true)
		end,
	})
	-- Anything else that moves text without an event of its own (a fold, a
	-- line that wraps anew) redraws: each redraw schedules a pass, which
	-- sends nothing when nothing moved.
	api.nvim_set_decoration_provider(ns, {
		on_end = function()
			for _, sess in ipairs(self.term.sessions) do
				if next(sess.surfaces) then
					sess:schedule()
				end
			end
		end,
	})
end

--- The full name of the session's surface name: prefix, a dash, the name,
--- made valid.
function Session:id(name)
	return hotty.surface_name(self.prefix .. "-" .. name)
end

--- A surface. spec:
---   html        the document: a string, or a function that returns one,
---               called each time the document is sent (again, when the
---               host lost it)
---   anchor      where it goes (one of):
---                 { buf, row, col }          over buffer position (row, col),
---                                            0-based, as extmarks count
---                 { buf, row, below = true } on the rows below line row,
---                                            col cells from the text's left
---                 { screen = { x, y } }      at a screen cell, from 0
---               buf 0 is the current buffer; win picks the window when the
---               buffer is in several (the current one, else the first)
---   cols        its width in cells (required)
---   rows        its height; nil is auto: the host's choice, measured with
---               the first placement
---   reserve     with below: make room with virtual lines, so it covers no
---               text (true)
---   z, press, fit, hover   as in a placement (SPEC §5.2)
---   pace        pace its frequent events by the plugin's answers (SPEC
---               §9.10): the session answers each round once its events
---               are handled, so a plugin that drags or scrolls a surface
---               says it and does nothing more; a 0.10 host ignores it
---   keep        hide it rather than delete it when it is out of view
---   detached    send the document detached: the surface reports nothing
---   scroll      the axes along which the document scrolls in its cells, a
---               bitmask of hotty.SCROLL_VERTICAL and SCROLL_HORIZONTAL
---               (SPEC §5.1); a host that cannot ignores it and clips
---   on_event    function(event, surface)
function Session:surface(name, spec)
	local id = self:id(name)
	local old = self.surfaces[id]
	if old then
		old:remove()
	end
	local sf = setmetatable({ session = self, name = name, id = id, spec = {} }, Surface)
	self.surfaces[id] = sf
	table.insert(self.order, id)
	sf:set(spec)
	return sf
end

function Session:decided(mode, caps)
	if self.closed or self.mode == mode then
		return
	end
	self.mode = mode
	if mode == hotty.NATIVE and caps and caps.limits.surfaces then
		self.limit = math.min(self.max_surfaces, caps.limits.surfaces)
	else
		self.limit = self.max_surfaces
	end
	if self.on_ready then
		self.on_ready(mode, caps)
	end
	self:schedule()
end

-- A pointer event: the kind the user points with now.
function Session:pointer_changed(kind)
	if self.on_pointer and not self.closed then
		self.on_pointer(kind)
	end
end

-- A caps event: the surface limit follows the capabilities.
function Session:caps_changed(caps, changed)
	if self.closed or self.mode ~= hotty.NATIVE then
		return
	end
	self.limit = math.min(self.max_surfaces, caps.limits.surfaces or self.max_surfaces)
	if self.on_caps then
		self.on_caps(caps, changed)
	end
end

-- The host has forgotten every surface, or the terminal is gone.
function Session:forget()
	self.mode = nil
	for _, sf in pairs(self.surfaces) do
		sf.sent, sf.placed = false, nil
		sf.flags = nil
	end
end

--- Asks for a layout pass after the editor's next frame. force places every
--- surface again, changed or not: for a program that knows the host dropped
--- its placements.
function Session:schedule(force)
	self.force = self.force or force
	if self.pending or self.closed then
		return
	end
	self.pending = true
	vim.schedule(function()
		self.pending = false
		self:layout()
	end)
end
Session.relayout = Session.schedule

-- What the host sent: an event or an error for one of this session's
-- surfaces. Returns whether it was this session's.
function Session:message(msg)
	local s = msg.control.s
	local sf = s and self.surfaces[s]
	if not sf then
		return false
	end
	local ev = msg:event()
	if ev then
		if ev.kind == hotty.EVENT_FIT then
			local rows = ev:fit_rows()
			if rows and rows ~= sf.rows then
				sf.rows = rows
				self:schedule()
			end
		end
		if sf.spec.on_event then
			sf.spec.on_event(ev, sf)
		end
		if self.on_event then
			self.on_event(ev, sf)
		end
		return true
	end
	local r = msg:reply()
	if r and not r.ok then
		if r.code == hotty.ENOENT then
			-- The host lost the document (a reset, the alternate screen): the
			-- one sent again creates the surface anew, its count from 0.
			sf.sent, sf.placed = false, nil
			sf.flags = nil
			self.term.acks:reset(sf.id)
			self:schedule()
		elseif r.code == hotty.EQUOTA and r.re == "doc" then
			sf.sent, sf.placed = false, nil
			sf.flags = nil
			self.term.acks:reset(sf.id)
			self.limit = math.max(0, self:count_sent())
		end
		if self.on_error then
			self.on_error(r:err(), sf)
		end
		return true
	end
	return false
end

function Session:count_sent()
	local n = 0
	for _, sf in pairs(self.surfaces) do
		if sf.sent then
			n = n + 1
		end
	end
	return n
end

local function intersect(a, b)
	local x0, y0 = math.max(a.x, b.x), math.max(a.y, b.y)
	local x1, y1 = math.min(a.x + a.w, b.x + b.w), math.min(a.y + a.h, b.y + b.h)
	if x1 <= x0 or y1 <= y0 then
		return nil
	end
	return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

-- The rectangles of what Neovim draws over windows: floating windows (with
-- their borders) and the popup menu.
local function overlays()
	local out = {}
	for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
		local cfg = api.nvim_win_get_config(win)
		if cfg.relative and cfg.relative ~= "" and not cfg.hide then
			local pos = api.nvim_win_get_position(win)
			local b = (cfg.border and cfg.border ~= "none" and cfg.border ~= "") and 1 or 0
			out[#out + 1] = {
				win = win,
				x = pos[2] - b,
				y = pos[1] - b,
				w = api.nvim_win_get_width(win) + 2 * b,
				h = api.nvim_win_get_height(win) + 2 * b,
			}
		end
	end
	local pum = vim.fn.pum_getpos()
	if pum and pum.height then
		out[#out + 1] = { x = pum.col, y = pum.row, w = pum.width + (pum.scrollbar and 1 or 0), h = pum.height }
	end
	return out
end

-- The window a buffer anchor shows in: the anchor's own, the current one if
-- it shows the buffer, else the first in the tab page that does.
local function window_for(buf, win)
	if win and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
		if api.nvim_win_get_tabpage(win) == api.nvim_get_current_tabpage() then
			return win
		end
		return nil
	end
	local cur = api.nvim_get_current_win()
	if api.nvim_win_get_buf(cur) == buf then
		return cur
	end
	for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
		if api.nvim_win_get_buf(w) == buf and api.nvim_win_get_config(w).relative == "" then
			return w
		end
	end
	return nil
end

-- The cells a window shows its buffer's text in, 0-based.
local function text_area(win)
	local info = vim.fn.getwininfo(win)[1]
	return {
		x = info.wincol - 1 + info.textoff,
		y = info.winrow - 1 + (info.winbar or 0),
		w = info.width - info.textoff,
		h = info.height,
	},
		info
end

-- Where a surface's top left cell is now, the cells it may show in, and its
-- window; nil when it has nowhere to be.
function Surface:locate()
	local a = self.spec.anchor or {}
	if a.screen then
		return { x = a.screen.x or a.screen[1], y = a.screen.y or a.screen[2] }, {
			x = 0,
			y = 0,
			w = vim.o.columns,
			h = vim.o.lines,
		}
	end
	local buf = self.buf
	if not buf or not api.nvim_buf_is_valid(buf) or not self.mark then
		return nil
	end
	local pos = api.nvim_buf_get_extmark_by_id(buf, ns, self.mark, {})
	if not pos or not pos[1] then
		return nil
	end
	local win = window_for(buf, a.win)
	if not win then
		return nil
	end
	local row = pos[1]
	local lnum = row + 1
	local area, info = text_area(win)
	if lnum < info.topline or lnum > info.botline then
		return nil
	end
	local closed = api.nvim_win_call(win, function()
		return vim.fn.foldclosed(lnum)
	end)
	if closed ~= -1 then
		return nil
	end
	if a.below then
		local sp = vim.fn.screenpos(win, lnum, 1)
		if sp.row == 0 then
			return nil
		end
		local h = api.nvim_win_text_height(win, { start_row = row, end_row = row })
		local text_rows = h.all - (h.fill or 0)
		return { x = area.x + (a.col or 0), y = sp.row - 1 + text_rows }, area, win
	end
	local sp = vim.fn.screenpos(win, lnum, (a.col or 0) + 1)
	if sp.row == 0 then
		return nil
	end
	return { x = sp.col - 1, y = sp.row - 1 }, area, win
end

-- One surface's placement now: where (x, y), the placement, and a key that
-- changes when either does. nil when it is out of view.
function Surface:want(covers)
	local spec = self.spec
	local at, area, win = self:locate()
	if not at then
		return nil
	end
	local cols = spec.cols
	local rows = spec.rows or self.rows
	local pl = {
		cols = cols,
		rows = rows,
		z = spec.z,
		press = spec.press and true or false,
		fit = spec.fit and true or false,
		hover = spec.hover and true or false,
		pace = spec.pace and true or false,
	}
	local flags = table.concat({
		spec.z or 0,
		spec.press and 1 or 0,
		spec.fit and 1 or 0,
		spec.hover and 1 or 0,
		spec.pace and 1 or 0,
	}, ":")
	if not rows then
		-- Auto: placed whole, unclipped, until the host says how tall; placed
		-- again where it is moved, should the host never say.
		if not intersect({ x = at.x, y = at.y, w = 1, h = 1 }, area) then
			return nil
		end
		local key = table.concat({ "auto", at.x, at.y, cols, flags }, ":")
		return { x = at.x, y = at.y, placement = pl, measure = true, key = key }
	end
	local rect = { x = at.x, y = at.y, w = cols, h = rows }
	local vis = intersect(rect, area)
	if not vis then
		return nil
	end
	for _, o in ipairs(covers) do
		if o.win ~= win and intersect(vis, o) then
			return nil
		end
	end
	if vis.w ~= cols or vis.h ~= rows then
		pl.window = { x = vis.x - rect.x, y = vis.y - rect.y, w = vis.w, h = vis.h }
	end
	local w = pl.window or { x = 0, y = 0, w = cols, h = rows }
	local key = table.concat({ vis.x, vis.y, cols, rows, w.x, w.y, w.w, w.h, flags }, ":")
	return { x = vis.x, y = vis.y, placement = pl, key = key }
end

-- The rows a below anchor reserves: virtual lines in its buffer.
function Surface:reserve()
	local a, spec = self.spec.anchor or {}, self.spec
	if not (a.below and spec.reserve ~= false and self.buf and self.mark) then
		return
	end
	local rows = spec.rows or self.rows or 0
	if self.session.mode ~= hotty.NATIVE then
		rows = 0
	end
	if rows == self.reserved then
		return
	end
	local pos = api.nvim_buf_get_extmark_by_id(self.buf, ns, self.mark, {})
	if not pos or not pos[1] then
		return
	end
	local lines = {}
	for i = 1, rows do
		lines[i] = { { "", "Normal" } }
	end
	api.nvim_buf_set_extmark(self.buf, ns, pos[1], pos[2], {
		id = self.mark,
		virt_lines = rows > 0 and lines or nil,
		right_gravity = false,
	})
	self.reserved = rows
end

function Session:layout()
	local force = self.force
	self.force = false
	if self.closed or self.mode ~= hotty.NATIVE or not M.has_tty() then
		for _, sf in pairs(self.surfaces) do
			sf:reserve()
		end
		return
	end
	local covers = self.occlude and overlays() or {}
	local cmds, measures = {}, {}
	local function add(c)
		cmds[#cmds + 1] = c
	end
	local t = now()
	for _, id in ipairs(self.order) do
		local sf = self.surfaces[id]
		if sf then
			sf:reserve()
			local want = sf:want(covers)
			if want then
				sf.seen = t
				if not sf.sent and self:room(sf, add) then
					local html = sf.spec.html
					if type(html) == "function" then
						html = html(sf)
					end
					add(hotty.doc(id, html or "", { detached = sf.spec.detached, scroll = sf.spec.scroll }))
					sf.sent, sf.placed = true, nil
				end
				if sf.sent and (force or sf.placed ~= want.key) then
					if want.measure then
						if not sf.measuring then
							sf.measuring = true
							measures[#measures + 1] = { sf, want }
						end
					else
						add(hotty.place_at(id, want.x, want.y, sf:flagged(want.placement)))
					end
					sf.placed = want.key
				end
			elseif sf.placed then
				if sf.spec.keep then
					add(hotty.hide(id))
				else
					add(hotty.del(id))
					sf.sent = false
					sf.flags = nil
				end
				sf.placed = nil
			end
		end
	end
	if #cmds == 1 then
		self.term:send(cmds[1])
	elseif #cmds > 1 then
		self.term:send(hotty.sync(cmds))
	end
	-- After the documents they place.
	for _, m in ipairs(measures) do
		self:measure(m[1], m[2])
	end
end

-- Whether the host has room for one more document, making room by deleting
-- the surfaces kept out of view, the longest unseen first: add takes the
-- delete, in order with the pass's other commands.
function Session:room(sf, add)
	if self:count_sent() < self.limit then
		return true
	end
	local victim
	for _, other in pairs(self.surfaces) do
		if other ~= sf and other.sent and not other.placed then
			if not victim or (other.seen or 0) < (victim.seen or 0) then
				victim = other
			end
		end
	end
	if not victim then
		return false
	end
	add(hotty.del(victim.id))
	victim.sent = false
	victim.flags = nil
	return true
end

-- Places a surface whose rows are auto, numbered, and keeps the rows the
-- host chose.
function Session:measure(sf, want)
	self.term:request(function(o)
		return hotty.place_at(sf.id, want.x, want.y, sf:flagged(want.placement), o)
	end, function(r)
		sf.measuring = false
		if r and r.ok and r.rows then
			sf.rows = r.rows
			sf.placed = nil
			self:schedule()
		elseif r then
			self:message(r.message)
		end
	end)
end

--- Deletes the session's surfaces, and stops.
function Session:close()
	self:finish(hotty.del)
end

--- Detaches the session's surfaces, which stay where they are and report
--- nothing more (SPEC §5.5), and stops.
function Session:detach_all()
	self:finish(hotty.detach)
end

function Session:finish(build)
	if self.closed then
		return
	end
	local cmds = {}
	for _, id in ipairs(self.order) do
		local sf = self.surfaces[id]
		if sf then
			if sf.sent and self.mode == hotty.NATIVE then
				cmds[#cmds + 1] = build(id)
			end
			sf:unmark()
		end
	end
	if #cmds > 0 then
		self.term:send(table.concat(cmds))
	end
	self.closed = true
	self.surfaces, self.order = {}, {}
	pcall(api.nvim_del_augroup_by_id, self.group)
	for i, s in ipairs(self.term.sessions) do
		if s == self then
			table.remove(self.term.sessions, i)
			break
		end
	end
end

-- Surfaces --------------------------------------------------------------------

--- Changes a surface's spec: the keys given replace the ones it had. A new
--- html or scroll sends the document again; a new anchor or size places it
--- again.
function Surface:set(spec)
	local old = self.spec
	local new = {}
	for k, v in pairs(old) do
		new[k] = v
	end
	for k, v in pairs(spec or {}) do
		new[k] = v
	end
	assert(new.cols, "hotty.nvim: a surface needs cols")
	self.spec = new
	if spec and spec.anchor then
		self:mark_anchor(spec.anchor)
	end
	if spec and (spec.rows ~= nil or spec.html ~= nil) then
		self.rows = nil -- measured again, if auto
	end
	if spec and self.sent and ((spec.html ~= nil and old.html ~= nil) or (new.scroll or 0) ~= (old.scroll or 0)) then
		self.sent = false
		self.flags = nil
	end
	-- Placed again when its placement's key changes; kept until then, so one
	-- moved out of view is taken off the screen.
	self.session:schedule()
	return self
end

function Surface:mark_anchor(a)
	self:unmark()
	if a.screen then
		return
	end
	local buf = (a.buf == nil or a.buf == 0) and api.nvim_get_current_buf() or a.buf
	self.buf = buf
	self.mark = api.nvim_buf_set_extmark(buf, ns, a.row or 0, a.below and 0 or (a.col or 0), {
		right_gravity = false,
	})
	self.reserved = 0
end

function Surface:unmark()
	if self.buf and self.mark and api.nvim_buf_is_valid(self.buf) then
		pcall(api.nvim_buf_del_extmark, self.buf, ns, self.mark)
	end
	self.buf, self.mark, self.reserved = nil, nil, nil
end

-- The flags (SPEC §5.2): press, fit, hover and pace belong to the surface on the
-- host, which holds them until they are sent again, so a placement carries
-- each only when it differs from what the host last had: true when it turns
-- on, false when it turns off, nil when it is as it was. A surface the host
-- lost, or deleted, starts again from none. Returns the placement to send,
-- and notes what the host will have.
local FLAGS = { "press", "fit", "hover", "pace" }

function Surface:flagged(pl)
	local have, out, now = self.flags or {}, {}, {}
	for k, v in pairs(pl) do
		out[k] = v
	end
	for _, f in ipairs(FLAGS) do
		local on = pl[f] and true or false
		now[f] = on
		if on == (have[f] or false) then
			out[f] = nil
		else
			out[f] = on
		end
	end
	self.flags = now
	return out
end

--- Sends commands for this surface, once its document is on the host. They
--- change the host's copy only: the document sent again, when the host lost
--- it, is spec.html's.
function Surface:send(cmd)
	local s = self.session
	if s.mode ~= hotty.NATIVE or not self.sent then
		return false
	end
	return s.term:send(cmd)
end

--- Sends one delta of ops (hotty.text, hotty.attr and the rest build them):
--- a frame's changes to the surface, applied and shown as one (SPEC §6.1).
function Surface:delta(ops, opts)
	return self:send(hotty.delta(self.id, ops, opts))
end

function Surface:set_text(target, text, opts)
	return self:send(hotty.set_text(self.id, target, text, opts))
end

function Surface:set_var(target, name, value, opts)
	return self:send(hotty.set_var(self.id, target, name, value, opts))
end

function Surface:set_attr(target, name, value, opts)
	return self:send(hotty.set_attr(self.id, target, name, value, opts))
end

function Surface:remove_attr(target, name, opts)
	return self:send(hotty.remove_attr(self.id, target, name, opts))
end

function Surface:morph_to(target, html, opts)
	return self:send(hotty.morph_to(self.id, target, html, opts))
end

function Surface:reveal(target, where, opts)
	return self:send(hotty.reveal(self.id, target, where, opts))
end

--- Scrolls by one host step of action, from target outward (empty: root).
function Surface:scroll(target, action, opts)
	return self:send(hotty.scroll(self.id, target, action, opts))
end

--- Changes a control unless the user has since change.rev (SPEC §6.4);
--- change is hotty.set_field's FieldChange. Replies on error: ESTALE is heard.
function Surface:set_field(target, change, opts)
	return self:send(hotty.set_field(self.id, target, change, opts))
end

function Surface:focus(target, opts)
	return self:send(hotty.focus(self.id, target, opts))
end

function Surface:blur(opts)
	return self:send(hotty.blur(self.id, opts))
end

--- Removes the surface: deleted on the host, its anchor and room gone.
function Surface:remove()
	local s = self.session
	if s.surfaces[self.id] ~= self then
		return
	end
	if self.sent and s.mode == hotty.NATIVE then
		s.term:send(hotty.del(self.id))
	end
	self:unmark()
	s.surfaces[self.id] = nil
	for i, id in ipairs(s.order) do
		if id == self.id then
			table.remove(s.order, i)
			break
		end
	end
end

M.Term, M.Session, M.Surface = Term, Session, Surface
M.namespace = ns

return M
