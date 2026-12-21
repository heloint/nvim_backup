-- PrettyCsv: aligned, editable view of a CSV/TSV buffer. Pure Neovim + Lua.
--
--   :PrettyCsv [separator] [nocolor]
--
-- separator: a single character, or one of: comma, semicolon, tab, pipe, space.
-- With no separator the separator is auto-detected from the first lines.
-- nocolor:   disable the per-column colors (also: nocolour, no-color, plain).
-- Columns are colored by default; override the PrettyCsvCol1..PrettyCsvCol6
-- highlight groups to change the palette.
--
-- The view is a separate `acwrite` buffer where cells are aligned and delimited
-- by "│". Edit freely (add/remove rows, type in cells, add "│" for new columns);
-- columns are re-aligned when you leave insert mode or change text in normal
-- mode. `:w` converts the table back to CSV (with proper quoting) and stores
-- it in the source buffer (and writes the source file if it has a name).
-- Newlines inside cells are shown as "⏎".

local M = {}

local DELIM = "│"
local NL = "⏎"
local ns = vim.api.nvim_create_namespace("pretty_csv")
local states = {} -- per view buffer: { userw = {col -> dragged width}, widths = {col -> width}, drag = {...} }

local NAMES = { comma = ",", semicolon = ";", tab = "\t", pipe = "|", space = " ", ["\\t"] = "\t" }

vim.api.nvim_set_hl(0, "PrettyCsvHeader", { bold = true, underline = true, default = true })
vim.api.nvim_set_hl(0, "PrettyCsvDelim", { link = "Comment", default = true })
local PALETTE = { "Identifier", "String", "Function", "Constant", "Type", "Special" }
for i, group in ipairs(PALETTE) do
	vim.api.nvim_set_hl(0, "PrettyCsvCol" .. i, { link = group, default = true })
end

---------------------------------------------------------------------------
-- CSV parsing / serialising
---------------------------------------------------------------------------

local function detect_separator(text)
	local sample = text:sub(1, 4096)
	local best, best_count = ",", -1
	for _, c in ipairs({ ",", ";", "\t", "|" }) do
		local _, n = sample:gsub(vim.pesc(c), "")
		if n > best_count then
			best, best_count = c, n
		end
	end
	return best
end

--- Parse CSV text (RFC 4180 style quoting) into a list of rows.
local function parse_csv(text, sep)
	local rows, row, field = {}, {}, {}
	local i, n = 1, #text
	local in_quotes, was_quoted = false, false

	local function end_field()
		row[#row + 1] = table.concat(field)
		field, was_quoted = {}, false
	end
	local function end_row()
		end_field()
		rows[#rows + 1] = row
		row = {}
	end

	while i <= n do
		local c = text:sub(i, i)
		if in_quotes then
			if c == '"' then
				if text:sub(i + 1, i + 1) == '"' then
					field[#field + 1] = '"'
					i = i + 1
				else
					in_quotes = false
				end
			else
				field[#field + 1] = c
			end
		elseif c == '"' and #field == 0 and not was_quoted then
			in_quotes, was_quoted = true, true
		elseif c == sep then
			end_field()
		elseif c == "\r" and text:sub(i + 1, i + 1) == "\n" then
			-- handled by the "\n" branch
		elseif c == "\n" then
			end_row()
		else
			field[#field + 1] = c
		end
		i = i + 1
	end
	if #field > 0 or was_quoted or #row > 0 then
		end_row()
	end
	return rows
end

local function serialize_cell(cell, sep)
	if cell:find('[%"\n\r]') or cell:find(sep, 1, true) then
		return '"' .. cell:gsub('"', '""') .. '"'
	end
	return cell
end

---------------------------------------------------------------------------
-- Table <-> view lines
---------------------------------------------------------------------------

local function to_cell_display(s)
	return (s:gsub("\r?\n", NL):gsub("\t", "    "))
end

--- Byte length of the longest prefix of `cell` that fits in `maxw` display cells.
local function fit_prefix(cell, maxw)
	local w, bytes = 0, 0
	for ch in cell:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
		local cw = vim.fn.strdisplaywidth(ch)
		if w + cw > maxw then
			break
		end
		w, bytes = w + cw, bytes + #ch
	end
	return bytes
end

--- Render rows as aligned lines.
--- userw: optional per-column widths set by dragging (nil = fit content).
--- Cells wider than their column are NOT cut: the text stays in the buffer and
--- is only concealed (shown as "…"). Returns lines, widths, clips where
--- clips[row] = { {start_byte, end_byte}, ... } are the ranges to conceal.
local function render(rows, userw)
	local ncols = 0
	for _, r in ipairs(rows) do
		ncols = math.max(ncols, #r)
	end
	local widths = {}
	for c = 1, ncols do
		widths[c] = userw and userw[c] or 0
	end
	for c = 1, ncols do
		if not widths[c] or widths[c] == 0 then
			local w = 1
			for _, r in ipairs(rows) do
				w = math.max(w, vim.fn.strdisplaywidth(r[c] or ""))
			end
			widths[c] = w
		end
	end
	local lines, clips = {}, {}
	local dlen = #DELIM
	for ri, r in ipairs(rows) do
		local parts, rc, pos = {}, {}, 0
		for c = 1, ncols do
			local cell = r[c] or ""
			local part
			if c == ncols then
				-- last column: no padding, no clipping, no trailing whitespace
				part = cell == "" and "" or (" " .. cell)
			else
				local cw = vim.fn.strdisplaywidth(cell)
				if cw > widths[c] then
					local keep = fit_prefix(cell, widths[c] - 1)
					rc[#rc + 1] = { pos + 1 + keep, pos + 1 + #cell }
					part = " " .. cell .. " "
				else
					part = " " .. cell .. string.rep(" ", widths[c] - cw) .. " "
				end
			end
			parts[c] = part
			pos = pos + #part + dlen
		end
		lines[ri] = table.concat(parts, DELIM)
		clips[ri] = rc
	end
	return lines, widths, clips
end

--- Parse view lines back into rows of cells.
local function parse_view(lines)
	local rows = {}
	for _, line in ipairs(lines) do
		local row = {}
		local pos = 1
		while true do
			local s, e = line:find(DELIM, pos, true)
			local cell = line:sub(pos, (s or 0) - 1)
			if not s then
				cell = line:sub(pos)
			end
			row[#row + 1] = vim.trim(cell)
			if not s then
				break
			end
			pos = e + 1
		end
		rows[#rows + 1] = row
	end
	return rows
end

local function highlight(buf)
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	local st = states[buf]
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	for ln, line in ipairs(lines) do
		if ln == 1 then
			vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_col = #line, hl_group = "PrettyCsvHeader", priority = 90 })
		end
		local pos, col = 1, 1
		while true do
			local s, e = line:find(DELIM, pos, true)
			if st and st.color then
				local cell_end = s and s - 1 or #line
				if cell_end >= pos then
					vim.api.nvim_buf_set_extmark(buf, ns, ln - 1, pos - 1, {
						end_col = cell_end,
						hl_group = "PrettyCsvCol" .. ((col - 1) % #PALETTE + 1),
						priority = 80,
					})
				end
			end
			if not s then
				break
			end
			vim.api.nvim_buf_set_extmark(buf, ns, ln - 1, s - 1, {
				end_col = e,
				hl_group = "PrettyCsvDelim",
				priority = 100,
			})
			pos, col = e + 1, col + 1
		end
		for _, rg in ipairs(st and st.clips and st.clips[ln] or {}) do
			vim.api.nvim_buf_set_extmark(buf, ns, ln - 1, rg[1], {
				end_col = rg[2],
				conceal = "…",
				priority = 110,
			})
		end
	end
end

--- Re-align the view buffer in place, keeping the cursor on the same cell.
local function realign(buf)
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	-- drop trailing empty lines; keep at least one
	while #lines > 1 and lines[#lines]:match("^%s*$") do
		lines[#lines] = nil
	end
	local rows = parse_view(lines)
	local st = states[buf]
	local new_lines, widths, clips = render(rows, st and st.userw)
	if st then
		st.widths, st.clips = widths, clips
	end

	local win = vim.fn.bufwinid(buf)
	local cur, col_idx, off
	if win ~= -1 then
		cur = vim.api.nvim_win_get_cursor(win)
		local line = lines[cur[1]] or ""
		local before = line:sub(1, cur[2])
		local _, d = before:gsub(DELIM, "")
		col_idx = d + 1
		-- offset inside the cell (bytes after the leading padding, clamped later)
		local last = 0
		for s, e in line:gmatch("()" .. DELIM .. "()") do
			if s <= cur[2] then
				last = e - 1
			end
		end
		off = cur[2] - last
	end

	local changed = #new_lines ~= vim.api.nvim_buf_line_count(buf)
	if not changed then
		local old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
		for i = 1, #new_lines do
			if old[i] ~= new_lines[i] then
				changed = true
				break
			end
		end
	end
	if changed then
		local modified = vim.bo[buf].modified
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, new_lines)
		vim.bo[buf].modified = modified
		if win ~= -1 and cur then
			local row = math.min(cur[1], #new_lines)
			local line = new_lines[row]
			local start = 0
			for _ = 2, col_idx do
				local _, e = line:find(DELIM, start + 1, true)
				if not e then
					break
				end
				start = e
			end
			local col = math.min(start + math.max(off, 0), #line)
			pcall(vim.api.nvim_win_set_cursor, win, { row, col })
		end
	end
	highlight(buf)
end

---------------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------------

local function write_back(view, src, sep)
	local rows = parse_view(vim.api.nvim_buf_get_lines(view, 0, -1, false))
	local out = {}
	for ri, r in ipairs(rows) do
		-- trim trailing empty cells that only exist because of alignment padding
		local cells = {}
		for ci, cell in ipairs(r) do
			cells[ci] = serialize_cell((cell:gsub(NL, "\n")), sep)
		end
		out[ri] = table.concat(cells, sep)
	end
	local text = table.concat(out, "\n")
	-- Embedded newlines must become separate buffer lines
	vim.api.nvim_buf_set_lines(src, 0, -1, false, vim.split(text, "\n", { plain = true }))
	if vim.api.nvim_buf_get_name(src) ~= "" and vim.bo[src].buftype == "" then
		vim.api.nvim_buf_call(src, function()
			vim.cmd("silent write")
		end)
	end
	vim.bo[view].modified = false
	vim.notify("PrettyCsv: saved", vim.log.levels.INFO)
end

-- Sticky header: once the first line scrolls out of view, a winbar shows it
-- (clipped like the buffer, and following horizontal scrolling).
local function winbar_expr(win)
	return ("%%{%%v:lua.require'pretty_csv'.winbar(%d)%%}"):format(win)
end

function M.winbar(win)
	if not win or not vim.api.nvim_win_is_valid(win) then
		return ""
	end
	local buf = vim.api.nvim_win_get_buf(win)
	local st = states[buf]
	if not st then
		return ""
	end
	local line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
	-- apply the same conceal ranges as the buffer
	local out, last = {}, 0
	for _, rg in ipairs(st.clips and st.clips[1] or {}) do
		out[#out + 1] = line:sub(last + 1, rg[1])
		out[#out + 1] = "…"
		last = rg[2]
	end
	out[#out + 1] = line:sub(last + 1)
	line = table.concat(out)

	local ok, view = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
	local leftcol = ok and view.leftcol or 0
	local skipped, kept = 0, {}
	for ch in line:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
		if skipped >= leftcol then
			kept[#kept + 1] = ch
		else
			local w = vim.fn.strdisplaywidth(ch)
			skipped = skipped + w
			if skipped > leftcol then
				kept[#kept + 1] = string.rep(" ", skipped - leftcol)
			end
		end
	end
	local textoff = vim.fn.getwininfo(win)[1].textoff
	local text = string.rep(" ", textoff) .. table.concat(kept)
	return "%#PrettyCsvHeader#" .. text:gsub("%%", "%%%%")
end

local function update_winbar(win)
	if not vim.api.nvim_win_is_valid(win) or not states[vim.api.nvim_win_get_buf(win)] then
		return
	end
	local want = vim.fn.getwininfo(win)[1].topline > 1 and winbar_expr(win) or ""
	if vim.wo[win].winbar ~= want then
		vim.wo[win].winbar = want
	end
end

function M.enable(args, src)
	-- args: "[separator] [nocolor]" (string) — either part optional, any order
	local sep_arg, color = nil, true
	for tok in (args or ""):gmatch("%S+") do
		local t = tok:lower()
		if t == "nocolor" or t == "nocolour" or t == "no-color" or t == "plain" then
			color = false
		else
			sep_arg = tok
		end
	end
	src = src or vim.api.nvim_get_current_buf()
	local text = table.concat(vim.api.nvim_buf_get_lines(src, 0, -1, false), "\n")

	local sep
	if sep_arg and sep_arg ~= "" then
		sep = NAMES[sep_arg:lower()] or NAMES[sep_arg]
		if not sep then
			if vim.fn.strchars(sep_arg) ~= 1 then
				vim.notify("PrettyCsv: separator must be a single character or a name (comma, semicolon, tab, pipe, space)", vim.log.levels.ERROR)
				return
			end
			sep = sep_arg
		end
	else
		sep = detect_separator(text)
	end
	if sep == '"' or sep == "\n" or sep == DELIM then
		vim.notify("PrettyCsv: unsupported separator", vim.log.levels.ERROR)
		return
	end

	local rows = parse_csv(text, sep)
	if #rows == 0 then
		rows = { { "" } }
	end
	for _, r in ipairs(rows) do
		for i, cell in ipairs(r) do
			r[i] = to_cell_display(cell)
		end
	end

	local name = vim.api.nvim_buf_get_name(src)
	vim.cmd("tabnew")
	local view = vim.api.nvim_get_current_buf()
	local init_lines, init_widths, init_clips = render(rows)
	states[view] = { userw = {}, widths = init_widths, clips = init_clips, color = color }
	vim.api.nvim_buf_set_lines(view, 0, -1, false, init_lines)
	pcall(vim.api.nvim_buf_set_name, view, "pretty-csv://" .. (name ~= "" and vim.fn.fnamemodify(name, ":t") or ("buffer" .. src)))

	vim.bo[view].buftype = "acwrite"
	vim.bo[view].bufhidden = "wipe"
	vim.bo[view].swapfile = false
	vim.bo[view].filetype = "prettycsv"
	vim.bo[view].modified = false

	local win = vim.api.nvim_get_current_win()
	vim.wo[win].wrap = false
	vim.wo[win].conceallevel = 2
	vim.wo[win].concealcursor = "" -- the cursor row shows full, unclipped text
	vim.wo[win].cursorline = true
	vim.wo[win].scrolloff = 3
	vim.wo[win].sidescrolloff = 8

	highlight(view)

	local group = vim.api.nvim_create_augroup("PrettyCsv" .. view, { clear = true })
	vim.api.nvim_create_autocmd({ "InsertLeave", "TextChanged" }, {
		group = group,
		buffer = view,
		callback = function()
			realign(view)
		end,
	})
	vim.api.nvim_create_autocmd({ "WinScrolled", "CursorMoved", "TextChanged", "InsertLeave" }, {
		group = group,
		callback = function()
			update_winbar(vim.api.nvim_get_current_win())
			for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
				update_winbar(w)
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWriteCmd", {
		group = group,
		buffer = view,
		callback = function()
			if not vim.api.nvim_buf_is_valid(src) then
				vim.notify("PrettyCsv: source buffer is gone", vim.log.levels.ERROR)
				return
			end
			realign(view)
			write_back(view, src, sep)
		end,
	})

	-- Handy motions: <Tab>/<S-Tab> jump to next/previous cell
	local function jump(dir)
		return function()
			local row, col = unpack(vim.api.nvim_win_get_cursor(0))
			local line = vim.api.nvim_get_current_line()
			local positions = { 0 }
			for _, e in line:gmatch("()" .. DELIM .. "()") do
				positions[#positions + 1] = e - 1
			end
			-- positions are the byte offsets right after each delimiter (cell starts)
			local target
			if dir > 0 then
				for _, p in ipairs(positions) do
					if p > col then
						target = p
						break
					end
				end
				if not target and row < vim.api.nvim_buf_line_count(0) then
					row, target = row + 1, 0
				end
			else
				for i = #positions, 1, -1 do
					if positions[i] < col then
						target = positions[i]
						break
					end
				end
				if not target and row > 1 then
					row = row - 1
					local prev = vim.api.nvim_buf_get_lines(0, row - 1, row, false)[1]
					local last = 0
					for _, e in prev:gmatch("()" .. DELIM .. "()") do
						last = e - 1
					end
					target = last
				end
			end
			if target then
				local l = vim.api.nvim_buf_get_lines(0, row - 1, row, false)[1]
				vim.api.nvim_win_set_cursor(0, { row, math.min(target + 1, #l) })
			end
		end
	end
	vim.keymap.set("n", "<Tab>", jump(1), { buffer = view, desc = "Next cell" })
	-- Mouse: drag a "│" left/right to resize its column. Cells wider than the
	-- column are only concealed ("…"); the buffer text is never cut.
	local function mouse_on_delim()
		local mp = vim.fn.getmousepos()
		local win = vim.fn.bufwinid(view)
		if mp.winid ~= win or mp.line < 1 or mp.column < 1 then
			return nil
		end
		local st = states[view]
		if mp.line ~= vim.api.nvim_win_get_cursor(win)[1] and st and st.widths then
			-- Concealed rows: mouse byte columns are unreliable there, so hit-test
			-- against the laid-out screen columns instead. Cell c spans W+2 cells
			-- (padding included), followed by one "│" cell.
			local ok, v = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
			local x = mp.wincol - 1 - vim.fn.getwininfo(win)[1].textoff + (ok and v.leftcol or 0)
			local edge = 0
			for c = 1, #st.widths - 1 do
				edge = edge + st.widths[c] + 2 -- 0-based cell of the "│"
				if x >= edge - 1 and x <= edge + 1 then
					return c, mp
				end
				edge = edge + 1
			end
			return nil
		end
		local line = vim.api.nvim_buf_get_lines(view, mp.line - 1, mp.line, false)[1] or ""
		if mp.column > #line then
			return nil
		end
		local idx, pos = 0, 1
		while true do
			local s, e = line:find(DELIM, pos, true)
			if not s then
				return nil
			end
			idx = idx + 1
			-- grab zone: the "│" plus the padding space on each side
			if mp.column >= s - 1 and mp.column <= e + 1 then
				return idx, mp
			end
			pos = e + 1
		end
	end
	vim.keymap.set("n", "<LeftMouse>", function()
		local idx, mp = mouse_on_delim()
		local st = states[view]
		if idx and st and st.widths[idx] then
			st.drag = { col = idx, x = mp.screencol, width = st.widths[idx] }
			return ""
		end
		if st then
			st.drag = nil
		end
		return "<LeftMouse>"
	end, { buffer = view, expr = true, desc = "Click / start column drag" })
	vim.keymap.set("n", "<LeftDrag>", function()
		local st = states[view]
		if not (st and st.drag) then
			return "<LeftDrag>"
		end
		local d = st.drag
		local x = vim.fn.getmousepos().screencol
		st.userw[d.col] = math.max(2, d.width + (x - d.x))
		vim.schedule(function()
			realign(view)
		end)
		return ""
	end, { buffer = view, expr = true, desc = "Drag column separator" })
	vim.keymap.set("n", "<LeftRelease>", function()
		local st = states[view]
		if st and st.drag then
			st.drag = nil
			return ""
		end
		return "<LeftRelease>"
	end, { buffer = view, expr = true, desc = "End column drag" })
	vim.api.nvim_create_autocmd("BufWipeout", {
		group = group,
		buffer = view,
		callback = function()
			states[view] = nil
		end,
	})

	vim.keymap.set("n", "<S-Tab>", jump(-1), { buffer = view, desc = "Previous cell" })

	vim.notify(("PrettyCsv: separator %q — :w saves back to CSV"):format(sep == "\t" and "\\t" or sep), vim.log.levels.INFO)
end

vim.api.nvim_create_user_command("PrettyCsv", function(opts)
	M.enable(opts.args)
end, {
	nargs = "*",
	complete = function()
		return { "comma", "semicolon", "tab", "pipe", "space", "nocolor" }
	end,
	desc = "Open an aligned, editable view of the current CSV (optional separator)",
})

return M
