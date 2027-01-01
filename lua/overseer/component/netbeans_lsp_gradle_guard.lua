--- Overseer component used by netbeans-lsp.nvim Gradle task definitions.
---
--- Re-resolves the task's invocation and rechecks the project trust policy
--- immediately before Overseer starts the process, so revoking trust or
--- retargeting a wrapper symlink after task creation cannot dispatch a build.

local function get_integration()
  local ok, mod = pcall(require, 'netbeans_lsp.integrations.gradle')
  return ok and type(mod) == 'table' and mod or nil
end

--- @type overseer.ComponentFileDefinition
return {
  desc = 'Validate netbeans-lsp.nvim Gradle trust and invocation before starting',
  params = {},
  editable = false,
  constructor = function()
    return {
      on_pre_start = function(_, task)
        local metadata = type(task.metadata) == 'table' and task.metadata.netbeans_lsp_gradle or nil
        if type(metadata) ~= 'table' then
          return true
        end
        local integration = get_integration()
        if
          not integration
          or type(integration._prepare_task_start) ~= 'function'
        then
          local message = 'Gradle integration is unavailable'
          metadata.blocked_error = message
          vim.notify('NetBeans LSP: ' .. message, vim.log.levels.WARN)
          return false
        end
        local allowed, err, invocation = integration._prepare_task_start(metadata)
        if not allowed then
          local message = err or 'Gradle task start was blocked'
          metadata.blocked_error = message
          vim.notify('NetBeans LSP: ' .. message, vim.log.levels.WARN)
          return false
        end
        metadata.blocked_error = nil
        local command = { invocation.executable }
        vim.list_extend(command, invocation.args or {})
        task.cmd = command
        task.cwd = invocation.cwd
        task.env = invocation.env and next(invocation.env) ~= nil and invocation.env or nil
        return true
      end,
    }
  end,
}
