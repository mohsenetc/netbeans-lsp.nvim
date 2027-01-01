--- Entry point for `:checkhealth netbeans-lsp.nvim`.
return {
  check = function()
    require('netbeans_lsp.healthcheck').check()
  end,
}
