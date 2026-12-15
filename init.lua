-- Ensure external dependecy tools installs
require("setup_config")

-- Base
require("plugins")
require("defaults")
require("keymaps")

-- My junks
require("autocomplete")
require("theme")
require("grep")
require("quickfixlist")
require("terminal")
require("trailing_whitespaces")
require("wildignore")
require("blueprints")
require("file_ops")
require("git")
require("autotag")
require("tab_ops")
require("pretty_csv")

-- FORMATTING
require("conform_conf")

-- LSP
require("lsp_conf")

-- Treesitter
require("treesitter_conf")
require("treesitter_context_conf")

