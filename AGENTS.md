# netbeans-lsp.nvim contributor guidance

This repository is a Lua integration for Apache NetBeans' headless Java language server. The entry point is `lua/netbeans_lsp/init.lua`. Read [the roadmap](doc/PLAN.md) before expanding the feature scope.

- Preserve the existing `require("netbeans_lsp").setup(opts)` entry point, launcher and JDK overrides, and compatibility with Neovim's native LSP and LazyVim.
- Use standard Neovim LSP behavior for standard features. Verify NetBeans-specific requests, commands, URI formats, and settings against upstream source or the supported bundle.
- Treat the language-server JDK, the Gradle runtime JDK, and the project's Java target as independent settings. Keep the plugin's runtime, logs, indexes, and metadata outside the source tree.
- Use disposable public fixtures for development checks. Treat a user's real Java projects, editor configuration, and live sessions as separate from the plugin repository. Modify them only when the user requests it.
- Test the changed behavior against a real headless NetBeans bundle where practical. Report the versions and scenarios exercised.

## Repository skills

- [netbeans-lsp.nvim-integration](.agents/skills/netbeans-lsp.nvim-integration/SKILL.md) covers server startup, project import, archive navigation, and client-side protocol integration.
- [netbeans-lsp.nvim-verify](.agents/skills/netbeans-lsp.nvim-verify/SKILL.md) covers smoke tests and diagnosis of import, generated-code, and server lifecycle problems.
