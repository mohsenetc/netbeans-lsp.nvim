--- Importable lazy.nvim / LazyVim plugin specification for the Full Java
--- profile. It declares only the optional integrations selected by the
--- resolved profile/options, without overwriting existing plugin configs or
--- keymaps.
---
--- This module requires the repository to be on Neovim's runtimepath (for
--- example after installation, or from the plugin spec itself). For a clean
--- first install before netbeans-lsp.nvim is on `runtimepath`, load the repository-level
--- `lazyvim.lua` spec builder with `dofile()` instead:
---
---   return dofile(vim.fn.expand("~/path/to/netbeans-lsp.nvim/lazyvim.lua"))({
---     profile = "full",
---   })

local M = {}

--- @return string absolute path of this module
local function source_file()
  local info = debug.getinfo(1, 'S')
  local path = vim.fn.fnamemodify(info.source:sub(2), ':p')
  return vim.fs.normalize(path)
end

--- Locate the repository root by walking up from this module until the
--- `lua/netbeans_lsp/init.lua` entry point is found.
--- @return string root
function M.plugin_root()
  local dir = vim.fs.dirname(source_file())
  for _ = 1, 8 do
    if vim.fn.filereadable(vim.fs.joinpath(dir, 'lua', 'netbeans_lsp', 'init.lua')) == 1 then
      return dir
    end
    local parent = vim.fs.dirname(dir)
    if not parent or parent == dir then
      break
    end
    dir = parent
  end
  error('netbeans-lsp.nvim: could not locate the repository root from ' .. source_file())
end

--- Load config.lua without assuming netbeans-lsp.nvim is already on runtimepath.
--- @return table
local function load_config()
  local ok, mod = pcall(require, 'netbeans_lsp.config')
  if ok then
    return mod
  end
  local root = M.plugin_root()
  return dofile(vim.fs.joinpath(root, 'lua', 'netbeans_lsp', 'config.lua'))
end

--- @param opts table|nil setup() options passed to netbeans-lsp.nvim
--- @return table lazy.nvim plugin specification
function M.spec(opts)
  opts = vim.deepcopy(opts or {})
  if not next(opts) then opts.wizard = true end
  opts.profile = opts.profile or 'full'
  local config = load_config()
  local cfg, err = config.resolve_setup(opts)
  if not cfg then
    error('netbeans-lsp.nvim: ' .. tostring(err))
  end
  local root = M.plugin_root()
  if vim.fn.filereadable(vim.fs.joinpath(root, 'lua', 'netbeans_lsp', 'init.lua')) ~= 1 then
    error('netbeans-lsp.nvim: invalid plugin root ' .. root)
  end

  local dependencies = {}
  if cfg.features.maven then
    dependencies[#dependencies + 1] = {
      'oclay1st/maven.nvim',
      cmd = { 'Maven', 'MavenInit', 'MavenExec', 'MavenFavorites' },
      dependencies = { 'MunifTanjim/nui.nvim' },
      opts = {},
    }
  end
  if cfg.features.gradle then
    dependencies[#dependencies + 1] = {
      'stevearc/overseer.nvim',
      cmd = { 'OverseerToggle', 'OverseerRun', 'OverseerQuickAction', 'OverseerTaskAction' },
      opts = {},
    }
  end
  if cfg.features.dap then
    -- Eager (no cmd trigger): netbeans-lsp.nvim setup checks for nvim-dap when
    -- deciding on socket transport at client start.
    dependencies[#dependencies + 1] = {
      'mfussenegger/nvim-dap',
      -- No opts: nvim-dap has no setup() function; netbeans-lsp.nvim registers its
      -- adapter itself and must not let lazy.nvim call one.
    }
  end

  if cfg.features.dap and cfg.dap.ui then
    dependencies[#dependencies + 1] = {
      'rcarriga/nvim-dap-ui',
      dependencies = { 'mfussenegger/nvim-dap', 'nvim-neotest/nvim-nio' },
      opts = {},
    }
  end

  return {
    dir = root,
    name = 'netbeans-lsp.nvim',
    lazy = false,
    main = 'netbeans_lsp',
    dependencies = dependencies,
    opts = opts,
  }
end

--- Installation path for plain Neovim (no plugin manager required).
--- @param opts table|nil setup() options
--- @return table { rtp, setup }
function M.plain(opts)
  local root = M.plugin_root()
  return {
    rtp = root,
    setup = function()
      if not vim.tbl_contains(vim.opt.runtimepath:get(), root) then
        vim.opt.runtimepath:prepend(root)
      end
      require('netbeans_lsp').setup(opts)
    end,
  }
end

return M
