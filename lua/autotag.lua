local self_closing = {}
for _, t in ipairs({
    "area", "base", "br", "col", "embed", "hr", "img", "input",
    "link", "meta", "param", "source", "track", "wbr",
}) do
    self_closing[t] = true
end

local html_filetypes = {
    "html",
    "markdown",
    "javascriptreact",
    "typescriptreact",
    "vue",
    "svelte",
    "xml",
    "htmlangular",
}

-- Called (scheduled) right after a ">" was inserted.
-- Looks at the text before the cursor to decide whether to insert a closing tag.
local function close_tag(bufnr)
    if not vim.api.nvim_buf_is_valid(bufnr) or vim.api.nvim_get_current_buf() ~= bufnr then
        return
    end

    local row, col = unpack(vim.api.nvim_win_get_cursor(0))
    local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ""
    local before = line:sub(1, col)

    -- Must end with ">" (the one just typed).
    if before:sub(-1) ~= ">" then
        return
    end
    local inner = before:sub(1, -2)

    -- "<br/>" / "<Foo />" and arrow functions "=>" don't open a tag.
    if inner:match("[/=]$") then
        return
    end

    -- Last "<" on the line, followed by a tag name, with no "<" or ">" after it.
    local tag = inner:match("<([%a][%w:%.%-_]*)[^<>]*$")
    if not tag or self_closing[tag:lower()] then
        return
    end

    -- Don't add a closing tag if one already follows the cursor.
    local after = line:sub(col + 1)
    if after:match("^</" .. vim.pesc(tag) .. "%s*>") then
        return
    end

    local closing = "</" .. tag .. ">"
    vim.api.nvim_buf_set_text(bufnr, row - 1, col, row - 1, col, { closing })
    vim.api.nvim_win_set_cursor(0, { row, col })
end

vim.api.nvim_create_autocmd("FileType", {
    group = vim.api.nvim_create_augroup("autotag", { clear = true }),
    pattern = html_filetypes,
    callback = function(args)
        local bufnr = args.buf
        -- One group per buffer, so repeated FileType events don't stack autocmds.
        local group = vim.api.nvim_create_augroup("autotag_buf_" .. bufnr, { clear = true })

        vim.api.nvim_create_autocmd("InsertCharPre", {
            group = group,
            buffer = bufnr,
            callback = function()
                if vim.v.char == ">" then
                    -- Buffer can't be modified inside InsertCharPre; wait until the char is in.
                    vim.schedule(function()
                        close_tag(bufnr)
                    end)
                end
            end,
        })
    end,
})
