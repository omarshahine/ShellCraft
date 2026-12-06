# ShellCraft

A native macOS app for managing your shell configuration through a GUI. No more hunting through dotfiles — edit your aliases, PATH, SSH keys, Git config, and more from a single window.

![macOS 26.0+](https://img.shields.io/badge/macOS-26.0+-blue) ![Swift 6](https://img.shields.io/badge/Swift-6-orange) ![No Dependencies](https://img.shields.io/badge/dependencies-none-green)

## What It Does

ShellCraft reads your actual config files (`.zshrc`, `.gitconfig`, SSH configs, etc.), lets you edit them through a structured UI, and writes changes back safely — preserving comments, formatting, and anything it doesn't understand.

### Sections

| Section | What It Manages |
|---------|----------------|
| **Aliases** | Shell aliases from `.zshrc` |
| **Functions** | Shell functions from `.zshrc` |
| **PATH** | `$PATH` entries with drag-to-reorder |
| **Environment** | Environment variables from `.zshrc` |
| **Oh My Zsh** | Themes, plugins, and settings |
| **Git** | `.gitconfig` and global `.gitignore` |
| **SSH** | SSH config hosts, key generation, key management |
| **Secrets** | macOS Keychain secrets with encrypted export/import |
| **Homebrew** | Installed packages and casks |
| **Claude Code** | `settings.json`, permissions, hooks, plugins, MCP servers |
| **Tools** | Custom CLI tools |

Every section supports import/export and shows a save bar when you have unsaved changes.

### Optional Tools

ShellCraft manages these tools when they're installed. Each section shows a helpful empty state if the tool is missing — nothing is required.

| Tool | Sections It Unlocks | Install |
|------|-------------------|---------|
| [Oh My Zsh](https://ohmyz.sh) | Themes, plugins, Oh My Zsh settings | `sh -c "$(curl -fsSL https://raw.github.com/ohmyzsh/ohmyzsh/master/tools/install.sh)"` |
| [Homebrew](https://brew.sh) | Package and cask management | `/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"` |
| [Claude Code](https://claude.ai/download) | Settings, permissions, hooks, plugins, MCP servers | `npm install -g @anthropic-ai/claude-code` |
| [Git](https://git-scm.com) | Git config and gitignore | Included with Xcode Command Line Tools |

The core sections (Aliases, Functions, PATH, Environment, SSH, Secrets) work with just a default macOS install.

## Getting Started

### Prerequisites

- macOS 26.0 (Tahoe) or later
- Xcode 27.1 (pinned build toolchain in `.xcode-version`)
- Xcode 27.2 or later for JSON project generation
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

### Build & Run

Follow the supported build and launch route in
[the Xcode workflow guide](Documentation/Development/Xcode-Golden-Path.md).
For an explicitly authorized CLI-only validation run, chain each step so a
failed build cannot launch an older app:

```bash
xcodegen generate &&
  xcodebuild -project ShellCraft.xcodeproj -scheme ShellCraft -configuration Debug \
    -derivedDataPath ~/Library/Developer/Xcode/DerivedData/ShellCraft build &&
  open ~/Library/Developer/Xcode/DerivedData/ShellCraft/Build/Products/Debug/ShellCraft.app
```

XcodeGen automatically fixes the Icon Composer reference before converting the
project to `ShellCraft.xcodeproj/project.xcproj`. Install Xcode 27.2 or later for
conversion alongside the pinned 27.1 build toolchain. The finalizer chooses the
converter per process; it does not change `xcode-select` or `.xcode-version`.

### Regression checks

Follow [the Xcode workflow guide](Documentation/Development/Xcode-Golden-Path.md):
use native Xcode MCP `RunAllTests` with the `ShellCraft` scheme for unit tests,
or `ShellCraftUITests` for UI tests. If native testing is unavailable, use the
pinned XcodeBuildMCP macOS test operation with the same scheme. Direct
`xcodebuild` below is a last-resort fallback after both supported routes are
unavailable, or for an explicitly authorized CLI-only validation run.

```sh
xcodebuild test -project ShellCraft.xcodeproj -scheme ShellCraft \
  -destination 'platform=macOS' -only-testing:ShellCraftTests CODE_SIGNING_ALLOWED=NO
python3 scripts/test-configuration.py
bash -n scripts/finalize-project.sh
bash -n release.sh
```

The dedicated `ShellCraftUITests` scheme uses the `UITesting` configuration,
which builds an isolated application identifier. Tests launch that target and
verify fixture mode before editing, so a Release build fails closed. Use the
same supported MCP test routing above, or this last-resort CLI fallback:

```sh
xcodebuild test -project ShellCraft.xcodeproj -scheme ShellCraftUITests \
  -destination 'platform=macOS' -only-testing:ShellCraftUITests \
  -derivedDataPath /tmp/ShellCraft-sweep-ui \
  CODE_SIGNING_ALLOWED=NO
```

## Architecture

- **MVVM** with `@MainActor @Observable` ViewModels
- **Pure SwiftUI + AppKit** — no third-party dependencies
- **Round-trip safe writes** — config files are parsed into memory; only targeted lines are modified on save
- **XcodeGen** — `project.yml` is the source of truth, never edit `.xcodeproj` directly

See [AGENTS.md](AGENTS.md) for detailed architecture docs, conventions, and contributor instructions.

## Key Design Decisions

Aliases without category metadata use automatic inference. Explicit selections,
including ones matching the current inference, use an inline shell comment
such as `# shellcraft-category: Network`.
The comment travels with exports and imports, preserving the selected category
without changing the alias command the shell runs.
The editor offers Automatic separately from General, so an explicit General
selection remains General even when the command would infer another category.

Existing environment assignments retain their shell quoting until their values
are edited. Key-only edits and import/export preserve the original expression;
new editor values use quoted assignments to retain whitespace and substitutions.
Keychain lookup expressions retain the selected service and account when a
variable is renamed. Service edits encode the name as one shell argument and
use the same lookup for Save and Export.

**Why not just edit the files directly?** You can, and ShellCraft will pick up external changes. But a GUI makes it easier to discover what's configured, avoid syntax errors, and manage things like SSH keys and Keychain secrets that are awkward from the terminal.

**Why no SPM dependencies?** Everything ShellCraft needs is in the platform SDKs. No dependency management, no version conflicts, no supply chain risk.

**Why XcodeGen?** The `.xcodeproj` format is hostile to version control. `project.yml` is human-readable and merge-friendly.

## License

MIT — see [LICENSE](LICENSE) for details.
