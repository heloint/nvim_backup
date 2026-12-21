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
-- <CR> (or double-click) edits the cell under the cursor in a rounded popup.

local M = {}

local DELIM = "│"
local NL = "⏎"
local ns = vim.api.nvim_create_namespace("pretty_csv")
local ns_conceal = vim.api.nvim_create_namespace("pretty_csv_conceal")
local M_apply_conceal
local states = {} -- per view buffer: { userw = {col -> dragged width}, widths = {col -> width}, drag = {...} }

local NAMES = { comma = ",", semicolon = ";", tab = "\t", pipe = "|", space = " ", ["\\t"] = "\t" }

vim.api.nvim_set_hl(0, "PrettyCsvHeader", { bold = true, underline = true, default = true })
vim.api.nvim_set_hl(0, "PrettyCsvDelim", { link = "Comment", default = true })
-- Current-column background: a slightly lighter (or darker, on light themes)
-- shade of Normal. Override with :hi PrettyCsvCurCol guibg=...
--- Normal's background shifted by `amount` (0..1): lighter on dark themes, darker on light ones.
local function shade(amount)
	local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
	if not normal.bg then
		return vim.o.background == "light" and 0xe8e8ee or 0x2a2d34
	end
	local r, g, b = math.floor(normal.bg / 65536) % 256, math.floor(normal.bg / 256) % 256, normal.bg % 256
	local dark = (0.299 * r + 0.587 * g + 0.114 * b) < 128
	local function mix(c)
		return dark and math.floor(c + (255 - c) * amount) or math.floor(c * (1 - amount * 0.65))
	end
	return mix(r) * 65536 + mix(g) * 256 + mix(b)
end

local function define_curcol()
	vim.api.nvim_set_hl(0, "PrettyCsvCurCol", { bg = shade(0.09), default = true })
end
define_curcol()
vim.api.nvim_create_autocmd("ColorScheme", { callback = define_curcol })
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
					rc[#rc + 1] = { pos + 1 + keep, pos + 1 + #cell, c }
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

-- Clipped cells are concealed ("…") except in the column the cursor is in:
-- that column is shown at its full width on every row (inline virtual padding
-- keeps the separators aligned). Buffer text is never changed by any of this.
local function cursor_cell(buf)
	local win = vim.fn.bufwinid(buf)
	if win == -1 then
		return nil
	end
	local row, bcol = unpack(vim.api.nvim_win_get_cursor(win))
	local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
	local _, d = line:sub(1, bcol):gsub(DELIM, "")
	return { row = row, col = d + 1 }
end

--- 1-based byte range [s, e] of cell `col` in `line` (e excludes the delimiter).
local function cell_range(line, col)
	local pos = 1
	for _ = 2, col do
		local _, e = line:find(DELIM, pos, true)
		if not e then
			return nil
		end
		pos = e + 1
	end
	local nxt = line:find(DELIM, pos, true)
	return pos, (nxt or #line + 1) - 1
end

local function column_has_clip(st, col)
	for _, list in pairs(st.clips or {}) do
		for _, rg in ipairs(list) do
			if rg[3] == col then
				return true
			end
		end
	end
	return false
end

--- Recompute all conceal marks + padding for the active column.
M_apply_conceal = function(buf)
	local st = states[buf]
	vim.api.nvim_buf_clear_namespace(buf, ns_conceal, 0, -1)
	if not st then
		return
	end
	st.active = cursor_cell(buf)
	st.exp = nil
	local col = st.active and st.active.col
	if col and not column_has_clip(st, col) then
		col = nil
	end

	for row, list in pairs(st.clips or {}) do
		for _, rg in ipairs(list) do
			if rg[3] ~= col then
				vim.api.nvim_buf_set_extmark(buf, ns_conceal, row - 1, rg[1], {
					end_col = rg[2],
					conceal = "…",
					priority = 110,
				})
			end
		end
	end

	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local acol = st.active and st.active.col
	if acol then
		for row, line in ipairs(lines) do
			local s0, e0 = cell_range(line, acol)
			if s0 and e0 >= s0 then
				vim.api.nvim_buf_set_extmark(buf, ns_conceal, row - 1, s0 - 1, {
					end_col = e0,
					hl_group = "PrettyCsvCurCol",
					priority = 70,
				})
			end
		end
	end

	if col then
		local inner, target = {}, 1
		for row, line in ipairs(lines) do
			local s0, e0 = cell_range(line, col)
			if s0 then
				local clipped = false
				for _, rg in ipairs(st.clips[row] or {}) do
					clipped = clipped or rg[3] == col
				end
				local w = clipped and math.max(0, vim.fn.strdisplaywidth(line:sub(s0, e0)) - 2) or st.widths[col]
				inner[row] = { w = w, trail = e0 - 1 } -- 0-based byte of the trailing space
				target = math.max(target, w)
			end
		end
		for row, info in pairs(inner) do
			if info.w < target then
				vim.api.nvim_buf_set_extmark(buf, ns_conceal, row - 1, info.trail, {
					virt_text = { { string.rep(" ", target - info.w), "PrettyCsvCurCol" } },
					virt_text_pos = "inline",
				})
			end
		end
		st.exp = { col = col, w = target }
	end
end

--- Cheap update on cursor moves: only redo the work when the column changes.
local function update_active(buf)
	local st = states[buf]
	if not st then
		return
	end
	local new = cursor_cell(buf)
	if new and st.active and new.col == st.active.col then
		st.active = new
		return
	end
	M_apply_conceal(buf)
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
	end
	M_apply_conceal(buf)
	vim.schedule(function()
		pcall(vim.cmd, "redrawstatus")
	end)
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

-- Header highlight groups: the column color (or delimiter color) + bold underline.
local head_cache = {}
local function head_hl(name, base, current)
	local attrs = vim.api.nvim_get_hl(0, { name = base, link = false })
	local bg = current and vim.api.nvim_get_hl(0, { name = "PrettyCsvCurCol", link = false }).bg or nil
	if current then
		name = name .. "Cur"
	end
	local key = (attrs.fg or "none") .. ":" .. tostring(attrs.ctermfg) .. ":" .. tostring(bg)
	if head_cache[name] ~= key then
		head_cache[name] = key
		vim.api.nvim_set_hl(0, name, { fg = attrs.fg, bg = bg, ctermfg = attrs.ctermfg, bold = true, underline = true })
	end
	return name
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
	local exp = st.exp

	-- Build {text, highlight} pieces, one per cell / delimiter, mirroring the
	-- buffer's conceal + expansion.
	local pieces = {}
	local delim_hl = st.color and head_hl("PrettyCsvHeadDelim", "PrettyCsvDelim") or "PrettyCsvHeader"
	local ncells = select(2, line:gsub(DELIM, "")) + 1
	for c = 1, ncells do
		local s0, e0 = cell_range(line, c)
		if not s0 then
			break
		end
		local text = line:sub(s0, e0)
		if exp and exp.col == c then
			local inner = math.max(0, vim.fn.strdisplaywidth(text) - 2)
			if inner < exp.w and #text > 0 then
				text = text:sub(1, -2) .. string.rep(" ", exp.w - inner) .. " "
			end
		else
			for _, rg in ipairs(st.clips and st.clips[1] or {}) do
				if rg[3] == c then
					text = text:sub(1, rg[1] - (s0 - 1)) .. "…" .. text:sub(rg[2] - (s0 - 1) + 1)
				end
			end
		end
		local current = st.active and st.active.col == c
		local hl = current and head_hl("PrettyCsvHeader", "PrettyCsvHeader", true) or "PrettyCsvHeader"
		if st.color then
			hl = head_hl("PrettyCsvHead" .. ((c - 1) % #PALETTE + 1), "PrettyCsvCol" .. ((c - 1) % #PALETTE + 1), current)
		end
		pieces[#pieces + 1] = { text, hl }
		if c < ncells then
			pieces[#pieces + 1] = { DELIM, delim_hl }
		end
	end

	-- horizontal scroll + number/sign column offset
	local ok, view = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
	local leftcol = ok and view.leftcol or 0
	local textoff = vim.fn.getwininfo(win)[1].textoff
	local out = { "%#PrettyCsvHeader#" .. string.rep(" ", textoff) }
	local skipped, used = 0, 0
	-- The bar must never be wider than the window: Neovim would otherwise cut it
	-- from the LEFT (showing "<"), which shifts the whole header.
	local avail = vim.api.nvim_win_get_width(win) - textoff
	for _, piece in ipairs(pieces) do
		local kept = {}
		for ch in piece[1]:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
			if skipped >= leftcol then
				local cw = vim.fn.strdisplaywidth(ch)
				if used + cw <= avail then
					kept[#kept + 1] = ch
					used = used + cw
				end
			else
				skipped = skipped + vim.fn.strdisplaywidth(ch)
				if skipped > leftcol then
					local pad = math.min(skipped - leftcol, avail - used)
					kept[#kept + 1] = string.rep(" ", pad)
					used = used + pad
				end
			end
		end
		if #kept > 0 then
			out[#out + 1] = "%#" .. piece[2] .. "#" .. (table.concat(kept):gsub("%%", "%%%%"))
		end
	end
	return table.concat(out)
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
	states[view] = { userw = {}, widths = init_widths, clips = init_clips, color = color, }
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
	vim.wo[win].concealcursor = "nvic" -- the cursor column is expanded by hand (see update_active)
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
	vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
		group = group,
		buffer = view,
		callback = function()
			update_active(view)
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

	-- Edit the cell under the cursor in a rounded popup (<CR> or double-click).
	-- <CR> saves, <C-j> adds a newline, <Esc>/q (normal mode) cancels.
	local open_popup -- window id of the cell popup while it is open
	local function edit_cell()
		if open_popup and vim.api.nvim_win_is_valid(open_popup) then
			-- already open: just jump back into it
			vim.api.nvim_set_current_win(open_popup)
			vim.cmd("startinsert!")
			return
		end
		local cc = cursor_cell(view)
		if not cc then
			return
		end
		local line = vim.api.nvim_buf_get_lines(view, cc.row - 1, cc.row, false)[1] or ""
		local s0, e0 = cell_range(line, cc.col)
		if not s0 then
			vim.notify("PrettyCsv: no cell under the cursor", vim.log.levels.WARN)
			return
		end
		local text = vim.trim(line:sub(s0, e0)):gsub(NL, "\n")
		local head = vim.api.nvim_buf_get_lines(view, 0, 1, false)[1] or ""
		local hs, he = cell_range(head, cc.col)
		local title = hs and vim.trim(head:sub(hs, he)) or ("column " .. cc.col)
		if cc.row == 1 then
			title = "header · " .. title
		end

		local pop = vim.api.nvim_create_buf(false, true)
		local lines = vim.split(text, "\n", { plain = true })
		vim.api.nvim_buf_set_lines(pop, 0, -1, false, lines)
		vim.bo[pop].bufhidden = "wipe"
		vim.bo[pop].swapfile = false

		-- Centered, roomy popup with its own background and a border/title in the
		-- column's color.
		local pad = 2 -- left padding cells (statuscolumn)
		local width = 0
		for _, l in ipairs(lines) do
			width = math.max(width, vim.fn.strdisplaywidth(l))
		end
		width = math.min(math.max(width + pad + 6, 56), math.max(30, vim.o.columns - 12), 110)
		local text_w = width - pad
		local height = 0
		for _, l in ipairs(lines) do
			height = height + math.max(1, math.ceil(vim.fn.strdisplaywidth(l) / text_w))
		end
		height = math.min(math.max(height, 1), 14)

		local col_hl = vim.api.nvim_get_hl(0, { name = "PrettyCsvCol" .. ((cc.col - 1) % #PALETTE + 1), link = false })
		local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
		local comment = vim.api.nvim_get_hl(0, { name = "Comment", link = false })
		local bg = shade(0.14)
		vim.api.nvim_set_hl(0, "PrettyCsvPopup", { bg = bg, fg = normal.fg })
		vim.api.nvim_set_hl(0, "PrettyCsvPopupBorder", { bg = bg, fg = col_hl.fg })
		vim.api.nvim_set_hl(0, "PrettyCsvPopupTitle", { bg = bg, fg = col_hl.fg, bold = true })
		vim.api.nvim_set_hl(0, "PrettyCsvPopupFooter", { bg = bg, fg = comment.fg, italic = true })

		local origin = vim.api.nvim_get_current_win()
		local pwin = vim.api.nvim_open_win(pop, true, {
			relative = "editor",
			row = math.max(1, math.floor((vim.o.lines - height - 2) / 2) - 1),
			col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
			width = width,
			height = height,
			style = "minimal",
			border = "rounded",
			title = " ✎ " .. title:sub(1, width - 10) .. " ",
			title_pos = "left",
			footer = " ⏎ save   ^J newline   Esc cancel ",
			footer_pos = "right",
		})
		vim.wo[pwin].wrap = true
		vim.wo[pwin].linebreak = true
		vim.wo[pwin].statuscolumn = string.rep(" ", pad)
		vim.wo[pwin].cursorline = false
		vim.wo[pwin].winhighlight = table.concat({
			"NormalFloat:PrettyCsvPopup",
			"FloatBorder:PrettyCsvPopupBorder",
			"FloatTitle:PrettyCsvPopupTitle",
			"FloatFooter:PrettyCsvPopupFooter",
		}, ",")
		vim.cmd("startinsert!")

		-- While the popup is open, <Esc><Esc> in the table (focus outside the
		-- popup, e.g. after a mouse click) cancels it too.
		local back_keys = { "<C-w>h", "<C-w>j", "<C-w>k", "<C-w>l", "<C-w>w", "<C-w>W", "<C-w>p", "<C-w><C-w>", "<C-w>t", "<C-w>b" }
		local function drop_outside_map()
			open_popup = nil
			pcall(vim.keymap.del, "n", "<Esc><Esc>", { buffer = view })
			for _, k in ipairs(back_keys) do
				pcall(vim.keymap.del, "n", k, { buffer = view })
			end
		end
		local function close()
			drop_outside_map()
			if vim.api.nvim_win_is_valid(pwin) then
				vim.api.nvim_win_close(pwin, true)
			end
			vim.cmd("stopinsert")
			if vim.api.nvim_win_is_valid(origin) then
				vim.api.nvim_set_current_win(origin)
			end
		end
		local function save()
			local new = table.concat(vim.api.nvim_buf_get_lines(pop, 0, -1, false), "\n")
			new = new:gsub("\r?\n", NL)
			if new:find(DELIM, 1, true) then
				new = new:gsub(DELIM, "¦")
				vim.notify('PrettyCsv: "│" is the column marker; replaced with "¦"', vim.log.levels.WARN)
			end
			close()
			if not vim.api.nvim_buf_is_valid(view) then
				return
			end
			local cur = vim.api.nvim_buf_get_lines(view, cc.row - 1, cc.row, false)[1] or ""
			local a0, b0 = cell_range(cur, cc.col)
			if a0 then
				vim.api.nvim_buf_set_text(view, cc.row - 1, a0 - 1, cc.row - 1, b0, { " " .. new .. " " })
				realign(view)
			end
		end
		open_popup = pwin
		vim.keymap.set("n", "<Esc><Esc>", close, { buffer = view, desc = "Cancel cell popup" })
		-- Window-jump keys (and <CR>) in the table go straight back into the popup.
		for _, k in ipairs(back_keys) do
			vim.keymap.set("n", k, function()
				if vim.api.nvim_win_is_valid(pwin) then
					vim.api.nvim_set_current_win(pwin)
					vim.cmd("startinsert!")
				end
			end, { buffer = view, desc = "Back to cell popup" })
		end
		vim.api.nvim_create_autocmd("WinClosed", {
			pattern = tostring(pwin),
			once = true,
			callback = drop_outside_map,
		})
		-- Clicking outside leaves the popup in insert mode; drop back to normal mode
		-- so the <Esc><Esc> mapping above applies.
		vim.api.nvim_create_autocmd("WinLeave", {
			buffer = pop,
			callback = function()
				vim.cmd("stopinsert")
			end,
		})
		local o = { buffer = pop, nowait = true }
		vim.keymap.set({ "i", "n" }, "<CR>", save, o)
		vim.keymap.set("n", "<Esc>", close, o)
		vim.keymap.set("n", "q", close, o)
		vim.keymap.set({ "i", "n" }, "<C-c>", close, o)
	end
	-- <CR> in insert mode adds a line break INSIDE the cell (shown as "⏎") instead
	-- of splitting the table row. Use normal-mode o/O to add rows.
	vim.keymap.set("i", "<CR>", NL, { buffer = view, desc = "Line break inside the cell" })
	vim.keymap.set("n", "<CR>", edit_cell, { buffer = view, desc = "Edit cell in popup" })
	vim.keymap.set("n", "<2-LeftMouse>", edit_cell, { buffer = view, desc = "Edit cell in popup" })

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
		if not (st and st.widths) then
			return nil
		end
		-- Mouse byte columns are unreliable on concealed lines, so hit-test
		-- against the laid-out screen columns. Cell c spans W+2 cells (padding
		-- included) followed by one "│" cell; the expanded cursor cell is wider.
		local ok, v = pcall(vim.api.nvim_win_call, win, vim.fn.winsaveview)
		local x = mp.wincol - 1 - vim.fn.getwininfo(win)[1].textoff + (ok and v.leftcol or 0)
		local edge = 0
		for c = 1, #st.widths - 1 do
			local w = st.widths[c]
			if st.exp and st.exp.col == c then
				w = st.exp.w
			end
			edge = edge + w + 2 -- 0-based screen cell of the "│"
			if x >= edge - 1 and x <= edge + 1 then
				return c, mp
			end
			edge = edge + 1
		end
		return nil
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
