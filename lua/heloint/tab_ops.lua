-- :TabRename <name>  (no argument = reset to default)
vim.api.nvim_create_user_command("TabRename", function(opts)
  vim.t.name = opts.args ~= "" and opts.args or nil
  vim.cmd.redrawtabline()
end, { nargs = "?" })

function _G.MyTabline()
  local s = ""
  for i = 1, vim.fn.tabpagenr("$") do
    local name = vim.fn.gettabvar(i, "name", "")
    if name == "" then
      local buf = vim.fn.tabpagebuflist(i)[vim.fn.tabpagewinnr(i)]
      name = vim.fn.fnamemodify(vim.fn.bufname(buf), ":t")
      if name == "" then name = "[No Name]" end
    end
    s = s .. (i == vim.fn.tabpagenr() and "%#TabLineSel#" or "%#TabLine#")
      .. "%" .. i .. "T " .. i .. ": " .. name .. " "
  end
  return s .. "%#TabLineFill#"
end

vim.o.tabline = "%!v:lua.MyTabline()"
