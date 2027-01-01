---
name: netbeans-lsp.nvim-verify
description: Verify netbeans-lsp.nvim using real NetBeans and Neovim sessions, reproduce Java import and Lombok diagnostics, and check navigation, cache behavior, and server shutdown.
---

# Verify netbeans-lsp.nvim

Start with a disposable project and isolated Neovim state. Record the Neovim, NetBeans bundle, and JDK versions. Use the actual project only when it is relevant and the user has authorized the check.

- **Import and editing.** Confirm one NetBeans client attached at the expected build root. Wait for project import and indexing before assessing missing dependencies. Exercise hover, completion, go-to-definition, or diagnostics as needed. For diagnostics, introduce a known unsaved type error and confirm it clears after the fix.
- **Generated symbols.** Verify the Lombok version Gradle actually resolved on the processor path and the compiler bundled with NetBeans. The prototype's NetBeans 32.0.1 bundle uses Java 27-based `nb-javac`. On that bundle, an isolated sample reproduced missing `@Data` accessors and `@Slf4j` fields with Lombok 1.18.28 and cleared them with 1.18.48. Recheck compatibility for a different bundle.
- **Project tree and lifecycle.** Compare files, including hidden files, before and after project import when checking writes. Distinguish tool-owned build caches from editor metadata. For shutdown work, confirm the language-server launcher exits after Neovim quits. Test sequential reopen and concurrent sessions when changing cache handling.

Use the smallest fixture that reproduces the problem. Keep workspace-only downloads and one-off logs out of the repository. Report which workflows passed and which remain unverified.

[NetBeans Lombok compatibility notes](https://github.com/apache/netbeans/discussions/8221) · [Gradle runtime compatibility](https://docs.gradle.org/current/userguide/compatibility.html)
