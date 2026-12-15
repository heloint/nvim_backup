local CONFIG_DIR = vim.fs.normalize(os.getenv("XDG_CONFIG_HOME") or (vim.uv.os_homedir() .. "/.config"))
local NVIM_CONFIG_DIR = CONFIG_DIR .. "/nvim"
local NVIM_CONFIG_BIN = NVIM_CONFIG_DIR .. "/bin"
local NVIM_CONFIG_TOOLS = NVIM_CONFIG_DIR .. "/tools"

---@class (exact) EnsureLinkedBinaryArgs
---@field label string Label to be used in the logging.
---@field executable_name string Name of the executable to be called.
---@field binary_src_path string Path to the binary to be linked.
---@field binary_link_path string Path where the `binary_src_path` should be linked.

---@param args EnsureLinkedBinaryArgs
local function ensure_linked_binary(args)
    -- Healthcheck if we have the executable available in the system.
    local healthcheck = vim.system({ "which", args.executable_name }, { text = true }):wait()
    if healthcheck.code == 0 then
        return
    end

    -- Link the provided pre-built ripgrep binary.
    vim.notify("Linking " .. args.label .. " binary...", vim.log.levels.INFO)
    vim.uv.fs_symlink(args.binary_src_path, args.binary_link_path)
    vim.notify("Successfully linked " .. args.label .. " binary...", vim.log.levels.INFO)
end

local function ensure_install_cc()
    -- Healthcheck if we have ripgrep available in the system.
    local healthcheck = vim.system({ "which", "cc" }, { text = true }):wait()
    if healthcheck.code == 0 then
        return
    end

    vim.notify("Bootstrapping Zig as C compiler (cc)...", vim.log.levels.INFO)

    local zig_healthcheck = vim.system({ "which", "zig" }, { text = true }):wait()
    if zig_healthcheck.code ~= 0 then
        -- Extract tarball
        local tarball_src_path = NVIM_CONFIG_TOOLS .. "/zig-x86_64-linux-0.17.1.tar.xz"
        local tarball_target_dir = NVIM_CONFIG_TOOLS .. "/zig-x86_64-linux-0.17.1"

        vim.notify("Extracting " .. tarball_src_path .. " to " .. tarball_target_dir, vim.log.levels.INFO)
        vim.fn.mkdir(tarball_target_dir, "p")
        local tarball_extract = vim.system({
            "tar", "xf", tarball_src_path,
            "-C", tarball_target_dir, "--strip-components=1"
        }, { text = true }):wait()
        if tarball_extract.code ~= 0 then
            vim.notify("Failed to extract " .. tarball_src_path .. "!" .. tarball_extract.stderr, vim.log.levels.ERROR)
            return
        end

        -- Soft link zig pre-built binary.
        local binary_src_path = tarball_target_dir .. "/zig"
        local binary_link_path = NVIM_CONFIG_BIN .. "/zig"
        vim.notify("Soft linking " .. binary_src_path .. "to" .. binary_link_path, vim.log.levels.INFO)
        vim.uv.fs_symlink(binary_src_path, binary_link_path)
    end

    -- Link our custom CC wrapper (some arguments are not compatible, so we normalize them)
    local wrapper_src_path = NVIM_CONFIG_TOOLS .. "/zig-cc-wrapper.sh"
    local wrapper_link_path = NVIM_CONFIG_BIN .. "/cc"
    vim.notify("Soft linking " .. wrapper_src_path .. " to " .. wrapper_link_path, vim.log.levels.INFO)
    vim.uv.fs_symlink(wrapper_src_path, wrapper_link_path)
end


local function main()
    vim.fn.mkdir(NVIM_CONFIG_BIN, "p")
    vim.env.PATH = vim.env.PATH .. ":" .. NVIM_CONFIG_BIN
    ensure_linked_binary({
        label = "ripgrep",
        executable_name = "rg",
        binary_src_path = NVIM_CONFIG_TOOLS .. "/ripgrep-16.0.0-x86_64-unknown-linux-gnu",
        binary_link_path = NVIM_CONFIG_BIN .. "/rg"
    })
    ensure_linked_binary({
        label = "xclip",
        executable_name = "xclip",
        binary_src_path = NVIM_CONFIG_TOOLS .. "/xclip-linux-x86",
        binary_link_path = NVIM_CONFIG_BIN .. "/xclip"
    })
    ensure_linked_binary({
        label = "tree-sitter-cli",
        executable_name = "tree-sitter",
        binary_src_path = NVIM_CONFIG_TOOLS .. "/tree-sitter-cli-0.27.3-linux-x64",
        binary_link_path = NVIM_CONFIG_BIN .. "/tree-sitter",
    })
    ensure_install_cc()
end

main()
