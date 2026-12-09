# Emacs agent workspace

A standalone Emacs profile for Codex, Claude Code, and Antigravity. Open a project in Emacs and start a provider directly, or use the sidebar to switch among running shells.

## Set up a new machine

On a fresh Mac, clone this repository as `~/.emacs.d`. From a terminal, run

```sh
cd ~/.emacs.d
./setup.sh
emacs
```

Add `-nw` to the Emacs command for a terminal frame. The installer downloads five Emacs packages at pinned Git revisions and two versioned npm adapters into the checkout. It applies two Claude adapter patches for session resume and effort selection.

Use Emacs 30 or newer (tested with 31.1), Git, Node.js 22 or newer with npm, patch, Python 3, and SQLite with JSON output. Install and authenticate the providers you use on each machine. Codex history and archiving use the local Codex CLI and database. Antigravity shells require the `agy acp` command. Launch Emacs with provider binaries on PATH.

## Commands

| Action | Command |
| --- | --- |
| Start a fresh session directly | `M-x start-codex-shell`, `M-x start-claude-shell`, `M-x start-antigravity-shell` |
| Open the persistent working set | `M-x agent-workspace` |
| Rename the current conversation in Emacs | `C-c A r` or `M-x rename-session` |
| Toggle the agent workspace sidebar | `C-c A w` |
| Start with the provider picker | `C-c A n` |
| Browse saved sessions | `C-c A s` or `M-x agent-sessions` |
| Browse Claude sessions | `C-c A h` |
| Browse one of the other providers | `M-x codex-sessions`, `M-x antigravity-sessions` |
| Open a listed conversation (Desktop Antigravity rows offer import) | `RET` |
| View saved Claude or Codex messages | `v` in the session list |
| Archive the selected Claude or Codex conversation | `M-x archive-session` |
| Permanently delete a saved Codex, Claude Code, or Antigravity CLI conversation | `M-x session-delete` |
| Remove a row from the working set and keep the conversation | `d` on a child to hide that row, or on a parent to hide the group, in `M-x agent-workspace` |
| Paste a clipboard image into the prompt on macOS | `C-c A p` |
| Open a terminal in the current directory | `C-c t` |

## What travels

Git carries the configuration, helper scripts, installer and adapter patch. The tracked-file allowlist keeps generated profile data out of ordinary staging. Each machine uses its own provider sign-ins, histories, project paths and screenshots.

The live profile expects Antigravity at `/opt/homebrew/bin/agy`. If you use Magit, install it separately with `M-x package-install RET magit RET`.

macOS is the verified platform. Claude Desktop history uses the macOS application-data layout. Pasting clipboard images and previewing images with Quick Look also use macOS facilities. Desktop history and image workflows require the corresponding local data and programs.

## Continue an Antigravity Desktop conversation in Emacs

In `M-x antigravity-sessions`, press Enter on a row marked `[Desktop]` and choose **Import in Antigravity CLI**. The CLI runs in an Emacs terminal. Type `/resume`, switch to **Other** with Tab, select the conversation, and confirm the import. Exit the CLI with `/exit`. Open the Desktop row again, choose **Link an existing CLI copy**, and select the imported conversation. Emacs remembers that choice locally. Future opens use the CLI copy in Agent Shell. Conversations already saved by the CLI open directly.

## Optional cmux preference for Codex

To open generated HTML beside your terminal, add this paragraph to your own `~/.codex/AGENTS.md` on each machine that uses cmux.

> When `CMUX_WORKSPACE_ID` is set, open local HTML artifacts in the current cmux workspace with `cmux browser open "<absolute file URI>" --focus false`. Use a properly URL-encoded file URI. If cmux cannot open it, report the issue and provide the file link.

## Reviewing changes

The root `.gitignore` allows individual source files by name. To add a new helper, add its exact path to that list and review its contents. Emacs Customize writes to the ignored `custom-local.el`. Runtime state, credentials, downloaded packages, autosaves and session databases stay local. Before committing, review `git diff --cached`. Avoid force-adding ignored files.

## Claude adapter patches

The installer applies two local modifications to `@agentclientprotocol/claude-agent-acp` 0.115.0. The resume patch selects the Claude transcript for the requested working directory. The effort patch updates the Emacs effort setting after a typed `/effort` command. The upstream code in those diffs is covered by the [adapter license](patches/LICENSE-claude-agent-acp).
