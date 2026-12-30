# claude-code.el

Spawn, resume and monitor [Claude Code](https://www.anthropic.com/claude-code) CLI sessions per project from Emacs. Each instance runs in a [Ghostel](https://github.com/dakra/ghostel) terminal, and an ibuffer-style view manages them.

Status: early. A personal package with no backwards-compatibility guarantees.

## Requirements

- Emacs 30.1+ on Linux or macOS
- [Ghostel](https://github.com/dakra/ghostel)
- On each host with sessions: the `claude` CLI, `sh`, coreutils, `grep` and `awk`
- Remote hosts run Linux and are reached by TRAMP over SSH
- For the MCP server: a running Emacs server, and `sh`, `base64` and `emacsclient` on the `PATH` of each `claude` that uses it
- For desktop notifications: on Linux, Emacs built with D-Bus and a notification daemon; on macOS, a graphical Emacs built with NS. On GNOME, a click shows the instance without giving Emacs keyboard focus, so click once more before typing.

ripgrep is optional and reads sessions faster: set `xref-search-program` to `ripgrep` and install it on each host with sessions.

## Install

Put `claude-code.el` and `claude-code-mcp.el` on your `load-path` and `(require 'claude-code-mcp)`, which loads both, or:

```elisp
(use-package claude-code
  :vc (:url "https://github.com/emlautarom1/claude-code.el" :rev :newest)
  :commands (claude-code-sessions claude-code-spawn-menu claude-code-find-session))
```

## Usage

`M-x claude-code-sessions` opens the current project's sessions view, grouped by liveness or by status. `M-x claude-code-spawn-menu`, or `c` in the view, creates a session with options; opened from inside a worktree Claude made, it starts out naming that worktree. Both prompt for a project when the buffer has none.

| Key | Action |
|---|---|
| `RET` | focus an alive session, resume a dead one, or fold or unfold a group |
| `o` | like `RET`, in another window |
| `C-o` | show an alive session in another window, keeping the view selected |
| `TAB` | fold or unfold the group at point |
| `c` | create a session |
| `n` / `p` | next / previous line |
| `k` | kill the marked running sessions, or the one at point |
| `d` | delete the marked dead sessions, or the one at point |
| `r` | rename the alive session at point |
| `i` | interrupt the alive session at point |
| `s` | send a line of text to the alive session at point |
| `t` | show the session's transcript in another window |
| `v` | show the VC status of the session's tree |
| `w` | copy the ids of the marked sessions, or of the one at point |
| `W` | open the pull requests of the marked sessions, or of the one at point |
| `m` / `u` | mark / unmark |
| `G` | group by liveness or by status |
| `(` | hide or show the CPU%, Mem, Id and Active columns |
| `g` | refresh |
| `?` | list every key |

A row's status is followed by `✓` when its last turn finished or `✗` when it failed, until you select the instance or send it input (see `ghostel-status-auto-acknowledge`). On a row, the echo area shows Claude's message on the last turn, if it sent one, and the session's recap, the summary Claude writes while you are away from it. The PR column shows the pull request Claude last linked the session to, and a click opens it.

Instance buffers are in `claude-code-instance-mode`: a `display-buffer-alist` entry for `(derived-mode . claude-code-instance-mode)` decides where they open, and keys for them go in its map:

```elisp
(use-package claude-code
  :bind (:map claude-code-instance-mode-map
              ("C-c C-k" . claude-code-sessions)
              ("C-c C-w" . claude-code-copy-session-id-as-kill)))
```

`M-x claude-code-find-session` finds a session on the current buffer's host, or on one you choose with `C-u`, by its name or what its conversation says. It offers the sessions a person drove, grouped by project; typing narrows to those whose name, a prompt you typed or a reply holds every word, ignoring case, with name matches first; when none does, your completion styles match their names. Picking a session acts as `RET` on it in its project's view.

An instance buffer's `default-directory` follows the directory Claude works in, so `C-x p`, `C-x v` and Magit act on the session's worktree.

While Claude works or waits on you, killing its buffer or exiting Emacs asks for confirmation.

An instance that finishes a turn, waits on you or fails raises a desktop notification, unless it is on screen in a focused frame. Clicking the notification jumps to Emacs. While a local instance runs a background shell task, such as a dev server, its finished turns raise no notification.

## Options

- `claude-code-renderer` forces Claude's `inline` or `fullscreen` renderer over its `tui` setting.
- `claude-code-notify-function` replaces the notification handler; nil turns notifications off.
- `claude-code-query-before-killing` non-nil asks before killing an instance that works or waits on you.

## Emacs as an MCP server

Each local instance Emacs launches while its Emacs server runs gets Emacs as the `emacs` MCP server; a launch with no server running warns and goes without. `claude-code-mcp-enabled` set to nil launches every instance without it, which an enterprise MCP config requires, since Claude then refuses to start with it. Claude's `/mcp` turns it off for one project. An instance keeps the server across a restart of the Emacs server under the same name, unless it calls Emacs while the server is down; `/mcp` then reconnects it.

> **Warning:** `claude-code-mcp-auto-approve` is on by default, so every local instance Emacs launches can run arbitrary Elisp in your Emacs without asking, and so can any instance started through the server, whoever asked for it. Set it to nil to leave each call to Claude's permission mode, or set `claude-code-mcp-enabled` to nil.

## Programmatic use

```elisp
(let ((root (project-root (project-current t))))
  ;; Start an instance with a first prompt; returns (SESSION-ID . BUFFER).
  (claude-code-spawn root :prompt "Explain this repository")
  ;; List the project's sessions as `claude-code-session' structs.
  (claude-code-project-sessions root)
  ;; Resume a dead session by id; returns its buffer.
  (claude-code-resume root "SESSION-ID"))
```

## Development

```sh
make compile   # byte-compile with warnings as errors
make test      # run the ERT suite
make lint      # checkdoc
```

`make test` runs against fixtures and never launches `claude`. `make integration` runs the live tests, which use the real CLIs, file system and third-party dependencies.
