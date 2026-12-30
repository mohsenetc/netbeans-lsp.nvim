--- Entry point for `:checkhealth nb-lsp`.
return {
  check = function()
    require('netbeans_lsp.healthcheck').check()
  end,
}
