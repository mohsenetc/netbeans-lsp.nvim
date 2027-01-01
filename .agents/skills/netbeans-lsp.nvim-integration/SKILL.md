---
name: netbeans-lsp.nvim-integration
description: Implement or diagnose netbeans-lsp.nvim integration with the headless Apache NetBeans Java language server, including launching, project import settings, archive navigation, and custom client handlers.
---

# NetBeans integration

1. Read the current launcher in `lua/netbeans_lsp/init.lua` and the relevant milestone in `doc/PLAN.md`. The prototype uses the `extension/nbcode` distribution from Apache's VSIX, starts it over stdio, and disables the fallback Java integration module that hides the full Java providers.
2. Verify protocol extensions against the matching Apache NetBeans source or the installed Apache bundle. JetBrains' plugin is a useful client design reference. Confirm the equivalent NetBeans mechanism before calling a backend-specific command.
3. Keep the server JDK, Gradle runtime, and Java target distinct. For import issues, inspect the detected build root, wrapper version, effective runtime, and the server's import log before changing any setting.
4. For archive navigation, capture the URI and range returned by an actual definition request. Exercise source loading and cursor placement with that URI. Open dependency sources read-only and handle absent sources explicitly.
5. Scope handlers and editor behavior to the NetBeans client. Preserve native LSP behavior and existing LazyVim completion and keymaps. Keep generated state in Neovim's data or cache directories.

[Apache NetBeans language-server source](https://github.com/apache/netbeans/tree/master/java/java.lsp.server) · [Apache extension integration](https://github.com/apache/netbeans-vscode)
