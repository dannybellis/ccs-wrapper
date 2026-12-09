# ccs

`ccs` is a bash function that pairs a named tmux session with a Claude Code session of the same name. Run `ccs auth-refactor` and you land in a tmux session called `auth-refactor` running Claude: a new conversation the first time, the same one every time after. `ccs --ls` lets you fuzzy-search all your Claude sessions, including ones you didn't start with `ccs`, and jump back into any of them.

## Usage

| Command | What it does |
|---|---|
| `ccs <name>` | Attaches to tmux session `<name>` if it's open. Otherwise creates it and, inside it, resumes the Claude session called `<name>` in the current directory, or starts a new one with that name. |
| `ccs --ls` | Opens a fuzzy finder over your sessions, newest first, with a preview of your recent prompts. **Enter** resumes the selected session; **Esc** exits without starting anything. Without fzf, or when piped (`ccs --ls \| grep gps`), it prints the list instead. Short form: `-l`. |
| `ccs -r <id>` | Resumes any session by ID, in the directory it belongs to. The first few characters shown by `ccs --ls` are enough. |
| `ccs --usage` | Shows your 5-hour, weekly and Fable usage and when each resets, without launching Claude. Needs a Claude account login (not an API key). Short form: `-u`. |
| `ccs --help` | Shows usage. |

- Names are per directory: `ccs api` in two projects gives two separate Claude sessions. tmux session names are global, though, so while one project's `api` is open in tmux, `ccs api` elsewhere attaches to it.
- `ccs <name>` also finds sessions you named outside ccs (with `claude -n` or `/rename`). If several in the current directory share the name, Claude's session picker opens so you can choose.
- Run from inside tmux, ccs switches to the session instead of nesting tmux.

## Install

### 1. Dependencies

| Tool | Needed for |
|---|---|
| bash, [tmux](https://github.com/tmux/tmux) | everything |
| [Claude Code](https://code.claude.com/docs/en/setup) | everything |
| [jq](https://jqlang.org) | `--ls`, `-r`, `--usage`, and finding sessions not started with ccs |
| [fzf](https://github.com/junegunn/fzf) | the interactive picker in `--ls` (optional) |
| curl | `--usage` (preinstalled on macOS and most Linux systems) |

**macOS** (with [Homebrew](https://brew.sh)):

```bash
brew install tmux jq fzf
curl -fsSL https://claude.ai/install.sh | bash    # or: brew install --cask claude-code
```

**Linux:**

```bash
sudo apt install tmux jq fzf        # Debian / Ubuntu
sudo dnf install tmux jq fzf        # Fedora
sudo pacman -S tmux jq fzf          # Arch

curl -fsSL https://claude.ai/install.sh | bash
```

Then run `claude` once to log in. Claude Code can also be installed from apt/dnf repositories; see the [setup docs](https://code.claude.com/docs/en/setup).

### 2. ccs

Copy `ccs.sh` somewhere permanent and load it from your bash startup file:

```bash
cp ccs.sh ~/.ccs.sh
echo 'source ~/.ccs.sh' >> ~/.bashrc          # Linux
echo 'source ~/.ccs.sh' >> ~/.bash_profile    # macOS (Terminal starts login shells)
```

Open a new terminal (or run `source ~/.ccs.sh`) and try `ccs --help`.

`ccs` is a bash function. On macOS, where zsh is the default shell, run it from bash (start `bash`, or switch with `chsh -s /bin/bash`).

## Good to know

- `--ls`, `-r` and name lookups read Claude Code's local transcripts in `~/.claude/projects`. That format isn't documented and can change between Claude Code versions, which could break listing until ccs is updated.
- Claude Code deletes transcripts after 30 days by default (the `cleanupPeriodDays` setting). After that, `ccs <name>` starts a fresh session.
- ccs keeps a small index of the sessions it created in `~/.local/state/ccs/sessions.tsv`.
- `--usage` reads Claude Code's login token (from the macOS keychain, or `~/.claude/.credentials.json` on Linux) and calls the same usage endpoint Claude Code uses. That endpoint isn't documented either, so it can change. On macOS, the first run may ask for permission to read the keychain item. If it reports HTTP 401, run `claude` once to refresh the login.
