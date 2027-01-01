--- Ready-to-use LazyVim / lazy.nvim plugin spec for a clean first install.
---
--- Save this in your Neovim configuration's `lua/plugins/netbeans.lua`:
---
---   return dofile(vim.fn.expand("~/path/to/netbeans-lsp.nvim/lazyvim.lua"))({
---     profile = "full", -- or "core"
---     -- launcher = "...", jdk_home = "...", etc.
---   })
---
--- `dofile()` works before netbeans-lsp.nvim is on `runtimepath`, and options are passed
--- before the plugin dependencies are selected. Lazy.nvim then adds this
--- repository plus only the dependencies needed by the selected profile.

local source = debug.getinfo(1, 'S').source:sub(2)
local root = vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(source, ':p')))
local lazyvim = dofile(vim.fs.joinpath(root, 'lua', 'netbeans_lsp', 'integrations', 'lazyvim.lua'))

--- Build the plugin spec list for the given setup options.
--- @param opts table|nil
--- @return table[]
return function(opts)
  return {
    lazyvim.spec(opts),
  }
end
