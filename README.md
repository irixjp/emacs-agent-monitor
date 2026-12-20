# agent-monitor

![demo](assets/how_it_works.gif)

## Overview

agent-monitor is an Emacs package that provides a dashboard for the AI coding agents (Claude Code, Codex, and Antigravity CLI `agy`) running in your vterm or ghostel buffers.

For each agent it shows the state the agent reports (`ASKING` / `IDLE` / `BUSY` / `DONE`), its working directory, model, tokens in its context window, last prompt, and what it is doing right now, and jumps to its terminal buffer.

## Features

- List the Claude Code, Codex, and agy sessions running in vterm or ghostel buffers
- Status display: `ASKING` (waiting for user response), `DONE` (finished a turn you have not acted on), `IDLE` (waiting for prompt), `BUSY` (working), `ERROR`, `RUNNING` (no status reported yet; for Claude, `IDLE?` / `BUSY?` guessed from its transcript instead), with time spent in the state and, when the agent reports it, the percentage done (`[BUSY 40% 1:23]`)
- Show what the agent is doing (`Now:`) and Claude subagents
- Show session title, model name, tokens in the context window (`Context: 84.6K`), working directory, last prompt, and last reply (agy: title, working directory, last prompt, and the first line of its last reply)
- Mark each card's agent with a Nerd Fonts icon, when a font has it
- Jump to the corresponding terminal buffer with `RET` / `o`
- A desktop notification and an unread mark (`●`) when an agent asks, finishes, or fails while you are not looking at its buffer
- Write a prompt in an Emacs buffer and send it (`s`), with a history of the prompts sent (`M-p` / `M-n`, or pick one with `M-r`); interrupt a working agent (`C-c C-k`)
- Finds agents asynchronously (`ps`, `lsof`); the only external command run synchronously is `sqlite3` for Codex and agy, which a collection runs only after their databases change

## Requirements

- Emacs 27.1+
- [vterm](https://github.com/akermu/emacs-libvterm) and/or [ghostel](https://github.com/dakra/ghostel)
- [Claude Code](https://docs.anthropic.com/en/docs/claude-code), [Codex](https://openai.com/index/introducing-codex/) CLI, and/or [Antigravity CLI](https://antigravity.google/) (`agy` 1.4.0+)
- `ps` and `lsof` on `PATH`
- `sqlite3` on `PATH` (for Codex and agy)
- `jq` on `PATH` (for the optional Codex activity hook)

## Installation

Add the package directory to your `load-path`, require it, and turn on
`agent-monitor-osc-mode` before any agent starts (see [How it works](#how-it-works)):

```emacs-lisp
(add-to-list 'load-path "/path/to/emacs-agent-monitor")
(require 'agent-monitor)
(agent-monitor-osc-mode 1)
```

The mode does not load vterm or ghostel; it starts working in each once
that terminal is loaded. With ghostel only, turning it on in your init
file is optional: ghostel answers the probe itself, and `M-x
agent-monitor` turns the mode on.

## Usage

```
M-x agent-monitor
```

This opens the `*agent-monitor*` dashboard buffer. Status changes show at
once. A new agent shows as soon as it reports its first status over OSC
7501; otherwise new and ended agents are picked up every 30 seconds
(`agent-monitor-refresh-interval`) or with `g`.

### Keybindings

Each buffer of agent-monitor lists its main keys at its top (in the
prompt buffer, in its header line), and `?` (`C-c ?` in the prompt
buffer) lists them all. Similar actions have the same key in every
buffer: `s` writes a prompt, `o` / `d` / `G` open the terminal, dired,
and `magit-status`, `g` reads again, `C-c C-k` stops the agent (in the
prompt buffer, drops the prompt), `M-p` / `M-n` go back and forth in
a history, and `q` closes.

In the dashboard (`agent-monitor-dashboard-mode-map`):

| Key   | Action                                    |
|-------|-------------------------------------------|
| `RET` | Jump to the terminal buffer               |
| `o`   | Open terminal buffer in another window    |
| `d`   | Open dired in the session's directory     |
| `G`   | Open `magit-status` in the session's directory |
| `D`   | Show session detail (recent prompts, etc) |
| `g`   | Refresh dashboard                         |
| `n`   | Next session                              |
| `p`   | Previous session                          |
| `q`   | Quit dashboard                            |
| `i`   | Show / hide quiet idle sessions (with `agent-monitor-dashboard-stale-after` set) |
| `v`   | Switch between compact and full cards     |
| `R`   | Resume a past session (`agent-monitor-resume`) |
| `x`   | Start a new session: pick a directory and a command (`agent-monitor-launch`) |
| `s`   | Write a prompt to the agent, sent with `C-c C-c` (IDLE / DONE only) |
| `r`   | Show the agent's last reply in full       |
| `C-c C-k` | Interrupt the agent: press Esc in its terminal (BUSY / ASKING only) |
| `?`   | List the keys                             |

In the reply buffer `r` opens (`agent-monitor-reply-keys-mode-map`):

| Key   | Action                                    |
|-------|-------------------------------------------|
| `s`   | Write a prompt to the agent; the reply buffer is killed once it is sent |
| `M-p` / `M-n` | Show the reply before / after     |
| `o` / `d` / `G` | As in the dashboard             |
| `g`   | Read the transcript again and show the newest reply |
| `x`   | Start a new session, as in the dashboard  |
| `C-c C-k` | Interrupt the agent, as in the dashboard |
| `q`   | Kill the buffer and go back               |
| `?`   | List the keys                             |
| `n` / `p` | Next / previous line                  |
| `f` / `b` | Next / previous character             |
| `l`   | Recenter (`recenter-top-bottom`)          |
| `v` / `V` | Scroll a page forward / back          |
| `N` / `P` | Next / previous heading (with markdown-mode) |

Other keys, such as `TAB` to fold a heading and `SPC` / `DEL` to scroll,
are those of `gfm-view-mode`.

In the prompt buffer `s` opens (`agent-monitor-prompt-mode-map`):

| Key       | Action                                |
|-----------|---------------------------------------|
| `C-c C-c` | Send the prompt                       |
| `C-c C-k` | Close the buffer, dropping the prompt |
| `M-p` / `M-n` | Bring back the prompt sent before / after |
| `M-r`     | Pick a prompt sent before, with completion |
| `C-c ?`   | List the keys                         |

In the detail buffer `D` opens (`agent-monitor-detail-mode-map`): `s`,
`o`, `d`, `G`, and `C-c C-k` as in the dashboard, `g` to read the
detail again, `q` to kill the buffer and go back, and `?` to list the
keys.

#### Changing keys

Bind keys in the keymaps above. The hints at the top of each buffer and
the list `?` shows look the keys up in the keymap, so they follow:

```emacs-lisp
(with-eval-after-load 'agent-monitor-dashboard
  ;; Interrupt with C-c C-c again in the dashboard.
  (define-key agent-monitor-dashboard-mode-map (kbd "C-c C-k") nil)
  (define-key agent-monitor-dashboard-mode-map (kbd "C-c C-c") #'agent-monitor-interrupt)
  ;; Go through past replies with [ and ].
  (define-key agent-monitor-reply-keys-mode-map (kbd "[") #'agent-monitor-reply-older)
  (define-key agent-monitor-reply-keys-mode-map (kbd "]") #'agent-monitor-reply-newer))
```

A key you add shows in the list `?` shows, with the first line of its
command's documentation. Which commands the hints show, and their
names, are in `agent-monitor-dashboard-keybinding-hint`,
`agent-monitor-dashboard-reply-keybinding-hint`,
`agent-monitor-dashboard-prompt-keybinding-hint`, and
`agent-monitor-dashboard-detail-keybinding-hint`; a command with no
key is left out of the hint.

### Sending a prompt

`s` opens a buffer below the dashboard to write a prompt for the session
at point. Its first line (the tab line) shows the agent, its directory,
and its current state, and its second line (the header line) its keys;
`C-c ?` lists them. `C-c C-c` sends the text, newlines included, as a paste
followed by Enter, then closes the buffer; `C-c C-k` closes it and drops
the text. Each session has its own buffer, so a draft stays if you
leave the buffer without sending (for example with `C-x 0`) and reopen it
with `s`.

You can write while the agent works, but the text is sent only while the
agent's latest OSC 7501 report is `IDLE` or `DONE`; in any other state
(`BUSY`, `ASKING`, `ERROR`, `RUNNING`) `C-c C-c` sends nothing and keeps
the text, so it cannot land in a pending question. A Claude that has
not reported (`IDLE?` / `BUSY?`, see
[OSC 7501 status reports](#osc-7501-status-reports)) takes it when its
transcript, read again as you send, says its turn ended; waiting for a
permission or an answer reads as working, so the text is not sent then. Text you left half
typed in the agent's own input box is not cleared and ends up in front of
the prompt.

Enter follows the paste 0.2 seconds later
(`agent-monitor-data-send-enter-delay`), since an agent may leave a paste
unsent when Enter arrives with its end. An ESC in the text is sent as
`␛` (U+241B): `ESC [ 2 0 1 ~` would end the paste early and type the
rest as keys. If the agent does not start working within 5 seconds, the
echo area says the prompt may not have been submitted; nothing is sent
again. This check needs `agent-monitor-osc-mode`, and is not made for
a slash command (text starting with `/`, as `/clear`), which starts no
work, or for a Claude that has not reported; for that one the transcript
is read again a few seconds later instead, so its card turns `BUSY?`.

For a Claude session, a `/` at the start of the prompt completes Claude
Code's slash commands through `completion-at-point` (Corfu shows them
as soon as `/` is typed, with `corfu-auto`): `/quit`, `/clear`,
`/usage`, `/btw`, and `/rename` by default. Set
`agent-monitor-dashboard-prompt-commands` to the commands (without
the slash) to offer. A command is sent like any prompt, so only to an
`IDLE` or `DONE` agent, `/btw` included. The completion is added to the
buffer's `completion-at-point-functions` after the mode hooks run, so
it comes first even when a hook rebuilds the list.

Each prompt sent is saved, newest first, in one history shared by all
sessions and kept across restarts, in
`agent-monitor-dashboard-prompt-history-file` (default
`agent-monitor-prompt-history.eld` in `user-emacs-directory`, readable
by you only; nil keeps none). It keeps the last 100 prompts
(`agent-monitor-dashboard-prompt-history-length`); sending a prompt
again moves it to the top. In the prompt buffer, `M-p` replaces the
text with the prompt before the one shown, starting from the newest,
and `M-n` with the one after; past the newest, `M-n` brings back what
you were writing. `M-r` picks one of them with completion, newest
first (with vertico or the like, as a list you narrow down by typing);
then `M-p` and `M-n` go on from the one picked. A prompt brought back
is edited and sent like any other. A prompt not sent (the agent was not `IDLE` or `DONE`) is not
saved. The file is read again before each save, so prompts sent from
another Emacs stay. Prompts are saved as plain text, without text
properties. If the file cannot be read as a history, it is renamed with
`.bad-` and the time appended before a new one is started.

The buffer is in `agent-monitor-prompt-mode`, derived from `text-mode`.
Add keys through its hook, for example to paste dictated text with
`M-v`:

```emacs-lisp
(add-hook 'agent-monitor-prompt-mode-hook
          (lambda () (local-set-key (kbd "M-v") #'yank)))
```

### Interrupting an agent

`C-c C-k` in the dashboard presses Esc in the terminal of the session at
point, which stops a `BUSY` agent; for an `ASKING` one, it declines the
permission or question. A Claude that has not reported counts as `BUSY`
when its transcript, read again then, says it is working (`BUSY?`). In
other states it sends nothing: C-c is never
sent, since twice at an idle prompt it quits Claude Code. The echo area
then says whether the agent stopped within 3 seconds (this needs
`agent-monitor-osc-mode`, and a report from the agent). `C-c C-k` does the same in the reply buffer
and in the detail buffer, for the session they show.

### Notifications and unread marks

When an agent starts asking (`ASKING`), finishes a turn (`DONE`), or
fails (`ERROR`) while you are not looking at its buffer, the buffer is
marked unread: its card shows a yellow `●` before the state
(`agent-monitor-unread`, `gold`) and moves up, right after the `ASKING`
cards. You are looking at a buffer when it is in the selected window of a frame
that has focus (or whose focus Emacs cannot tell, as on a terminal
without focus reporting), as ghostel decides it. The mark goes once you
select a window showing the buffer, press a key in it, or the agent
reports another state. For a `DONE` card, reading its reply with `r`
also clears the mark.

If the state still holds 1 second later (`agent-monitor-notify-delay`),
a notification is sent, so a permission granted on its own right away
sends none. At most one is sent per buffer every 5 seconds. The title is
the buffer name; the text is the state and what the agent reports
(`ASKING (permission): approve Bash: …`). By default it goes through
osascript on macOS (the first one may ask you to allow notifications
from Script Editor), D-Bus notifications where Emacs has D-Bus, and the
echo area otherwise. Choose the states with
`agent-monitor-notify-states`, and the way with
`agent-monitor-notify-function` (nil for none):

```emacs-lisp
;; Notify only when an agent asks
(setq agent-monitor-notify-states '("blocked"))
;; Echo area only
(setq agent-monitor-notify-function #'agent-monitor-notify-message)
```

Notifications and marks work with the dashboard closed, but need
`agent-monitor-osc-mode`, which sees the state changes.

ghostel notifies about the same changes itself, through
`ghostel-status-notify` in `ghostel-program-status-functions` (by default
with the [alert](https://github.com/jwiegley/alert) package, or in the
echo area without it). While that function is on the hook,
agent-monitor sends no notification for ghostel buffers, so a change is
not announced twice; the marks work all the same. To get agent-monitor's
notifications instead:

```emacs-lisp
(with-eval-after-load 'ghostel-status
  (remove-hook 'ghostel-program-status-functions #'ghostel-status-notify))
```

### Reading a reply in full

`r` shows the session's last reply in `*agent-monitor-reply*`, in the
dashboard's window, under the session's state, directory, and the
prompt it answered. When [markdown-mode](https://github.com/jrblevin/markdown-mode)
can be loaded, the buffer is in `gfm-view-mode`, so headings, emphasis,
and code blocks show with their markup hidden; otherwise the reply shows
as written, markup included. For Claude and Codex it is read from the
newest part of the transcript (or rollout file), whatever the agent's
state: for a finished turn it is the last message of the turn (other
text written before tool calls in the same turn is not included); for a
turn still under way, the newest prompt and the last text the agent
wrote since, or `(Nothing written in this turn yet.)`. While the agent
is `BUSY` or `ASKING`, the newest page also shows what it reports doing
or waiting for (`Now:`, as on the card) before the reply: Claude Code
writes a message to the transcript only once its tool call ends, so
while it asks a question, or runs a tool, the text written right before
is not there yet, and `Now:` shows what the agent reports instead: the
tool it runs, or what it waits for (for a question, Claude Code 2.1.340
reports only `input needed`; the question itself is in the terminal
buffer, which `o` opens). An interrupted
turn shows the last text written before the interruption, and the output
of a local command such as `/model` is not a turn. The header shows
when the reply was written (or, before any, when the prompt was sent),
in local time, as `2026-12-09 11:44`. For agy the reply is the first
line of it, the only part agy reports (over OSC 7501, when it finishes
a turn), and the buffer says so. If a card's reply is shown while the
agent is `BUSY`, `ASKING`, or `ERROR`, it is from the previous turn, and
the buffer says so.

In that buffer, listed at its top, `s` writes a prompt to the same agent,
as in the dashboard, and the reply buffer is killed, going back to the
dashboard, once it is sent; `M-p` shows the reply before, and `M-n` the one after, each
under the prompt it answered (the header says how many turns back);
`o` opens the agent's terminal buffer in another window, `d` opens dired
in its directory, and `G` opens `magit-status` there, as in the dashboard.
For Claude, a question asked with AskUserQuestion counts as a reply
too: the text written right before it (or, without one, the questions)
shows as a reply, and the answers as the next prompt, one
`question → answer` per line; `g`
reads the transcript again and shows the newest turn (the buffer does
not update by itself); `q` kills the buffer and goes back. To read,
`n` / `p` move by line, `f` / `b` by character, `v` / `V` by page,
`N` / `P` by heading, and `l` recenters; `?` lists all the keys (see
[Keybindings](#keybindings)). These keys take precedence over those of
`gfm-view-mode`.

The buffer's `default-directory` is the session's working directory, so
a relative path in the reply (such as `lisp/foo.el:22`) opens from there
with `ffap` or `C-x C-f`; `ffap` opens the file, without going to the
line.

Past replies come from Claude's transcript and Codex's rollout file,
read backward from the end 256 KB at a time
(`agent-monitor-data-history-chunk`), only as far as the reply asked
for, so a long session does not have to be read whole. A reply's
prompt is looked for up to 8 MB further back; a turn whose tools
printed more than that shows `Prompt: (too far back to find)`. agy
keeps no replies, so `M-p` has nothing to go back to.

The hooks of `text-mode`, `markdown-mode`, `gfm-mode`, and
`gfm-view-mode` do not run in the reply buffer, and the buffer does not
enter `view-mode` even with `view-read-only` set, so what you set up for
Markdown files stays out of it and the buffer stays read-only. Add what
the reply buffer should have to `agent-monitor-reply-hook` instead.

Tables are lined up: an agent often writes a table without padding its
cells, so each cell is padded, markup included, to its column's width.
A table wider than the window, less 5 columns kept free on the right,
is redrawn to fit that width instead: each cell wraps
within its column, a rule separates the rows, and the cells lose their
bold, code, and link markup (a wrap inside it would break it). The
table is redrawn when the window's width changes. Tables in code
blocks are left as written. Columns are padded by
character width, so they line up only in a font where wide characters
take exactly two columns; to align them by pixels, use
[valign](https://github.com/casouri/valign):

```emacs-lisp
(add-hook 'agent-monitor-reply-hook #'valign-mode)
```

### Resuming past sessions

`M-x agent-monitor-resume` (or `R` in the dashboard) lists the sessions of the
last `agent-monitor-resume-days` (30) days from every Claude config dir,
Codex home, and agy data dir, newest first, and resumes the one you pick in a new terminal in
another window (with ghostel, the window `agent-monitor-resume-display`
names), in the session's working directory. The terminal is
ghostel, or vterm with `(setq agent-monitor-resume-terminal 'vterm)`:

```
[personal]      claude …opbox/home/src/coding-agent 11/24 14:05  last prompt…
[redhat_vertex] claude ~/.claude.conf               11/24 13:30  last prompt…
[personal]      codex  …ivate/tmp/osc7501-test/work 11/24 13:12  thread title
[default]       agy    ~/src/coding-agent           11/24 12:40  conversation title
```

Claude sessions come from each config dir's `history.jsonl` (labelled with
the last prompt that is not a slash command; sessions whose transcript is
gone are skipped). Codex sessions are the interactive (`cli`) threads in
each home's `state_5.sqlite`. agy sessions are the conversations in
`conversation_summaries.db` with a prompt in `history.jsonl` (print-mode
runs such as `agy -p` write none), labelled with the title, or the last
prompt when there is none. A session that is running in a terminal right
now is marked `(running)`, and picking it shows that buffer instead of
starting a second copy of the conversation.

The command typed into the new terminal comes from `agent-monitor-resume-commands`,
which maps each directory to the command that starts that agent with it.
With per-account shell aliases:

```emacs-lisp
(setq agent-monitor-resume-commands
      '(("~/.claude_personal" . "claude-personal")
        ("~/.codex_personal"  . "codex-personal")))
```

This types `claude-personal --resume <id>` or `codex-personal resume <id>`
(`agy --resume <id>` for agy). The default lists `~/.claude`, `~/.codex`,
and `~/.gemini/antigravity-cli`; if you set the variable, add the agy
directory yourself. Directories missing from the alist are not listed.

### Starting a new session

`M-x agent-monitor-launch` (or `x` in the dashboard or the reply buffer)
asks for a directory and for a command, then opens a new terminal in
that directory and types the command into its shell. The terminal is
the one `agent-monitor-resume-terminal` names (vterm or ghostel).
With ghostel, `agent-monitor-resume-display` and `agent-monitor-resume-select`
choose the window (see [The window of a new terminal](#the-window-of-a-new-terminal)).

The directory is read with
[consult-dir](https://github.com/karthink/consult-dir) when it is
installed, so its sources (bookmarks, projects, recent directories; see
`consult-dir-sources`) are offered, and with `read-directory-name`
otherwise.

The directories you started sessions in are remembered, newest first,
in `agent-monitor-launch-directory-history`, up to
`agent-monitor-launch-recent-directories` of them. With consult-dir they
are offered first, as the group "Recent launches" above its own sources
(narrow to them with `x`), so the directory of the last session is the
first candidate; one that no longer exists is left out. A directory may
be listed again by a source of consult-dir. To keep the list across
Emacs sessions, let `savehist-mode` save it:

```emacs-lisp
(with-eval-after-load 'savehist
  (add-to-list 'savehist-additional-variables
               'agent-monitor-launch-directory-history))
```

The commands come from `agent-monitor-launch-commands`, offered in the
order given, with the first one selected. Each is typed into the shell,
so shell aliases work:

```emacs-lisp
(setq agent-monitor-launch-commands
      '("claude-redhat-vertex" "claude-personal"
        "codex-redhat" "codex-personal" "agy"))
```

When it is nil (the default), the commands of
`agent-monitor-resume-commands` are offered.

### The window of a new terminal

With ghostel (the default `agent-monitor-resume-terminal`), the
terminal that `R` and `x` open is shown as `agent-monitor-resume-display`
says:

| Value | Where |
|-------|-------|
| `same-card-window` (default) | The window of the terminal of the card at point in the dashboard, or of the top card when point is on none: the window showing that terminal or, when it is not shown, the one that last showed it (the window `o` uses). When the selected frame has neither, as `other-window` |
| `other-window` | Another window |
| `same-window` | The selected window (the dashboard, when you press `R` or `x` there) |
| `below`, `right` | A new window below or right of the selected one |
| `new-tab`, `new-frame` | A new tab or frame |

It can also be a `display-buffer` action:

```emacs-lisp
(setq agent-monitor-resume-display
      '((display-buffer-in-side-window) (side . right) (window-width . 0.5)))
```

Except for `other-window`, this setting takes precedence over
`display-buffer-alist`. With `agent-monitor-resume-select` nil (the
default), the window you were in stays selected, so you can go on in
the dashboard; set it to t to move to the new terminal. It has no
effect with `same-window`. vterm ignores both settings and always opens
another window, which it selects.

### Cards for a small window

The dashboard is meant to stay open in a small window, so by default
(`agent-monitor-dashboard-compact`) every card, whatever its state,
shows each of its fields on one line, cut with `…` where it does not
fit:

```
[ASKING 1:15] claude: Refactor the dashboard re…
Path: /tmp/work/projects/emacs-agent-monitor
Model: claude-opus-5-5  Context: 84.6K
Prompt: Make every card show all of its fields …
Now: approve Bash: emacs -Q --batch -L . -l ert
```

| Line | Shown |
|---|---|
| status line | always: `●` when unread (see [Notifications and unread marks](#notifications-and-unread-marks)), state, time in it, agent with its icon (see [Icons of the agents](#icons-of-the-agents)), title |
| `Path:` | always; a long path is cut at its start, so the project stays |
| `Model:` | when the model or the context is known |
| `Prompt:` | always (`(none)` before the first prompt) |
| `Now:` | when the agent reports what it is doing or waits for |
| `Reply:` | for `DONE` and `IDLE`: the start of what the agent last said |

`v` switches to the full cards, where `Prompt:` and `Reply:` take up to
3 lines and `Now:` up to 2. `ASKING` cards are tinted
(`agent-monitor-card-asking`) so the cards waiting on you stand out. The
full reply is in the reply buffer (`r`) and the detail view (`D`).

The header line counts the sessions by state; a count that is not zero
has the color of its cards.

The `Model:` line also shows the tokens in the context window as of the
agent's last request: `Model: claude-opus-5-5  Context: 84.6K`. It is
left out until the first reply of a session (and after `/clear`), and
for agy. The count is blue under 200K (`agent-monitor-context-low`),
dark yellow from 200K to under 300K (`agent-monitor-context-mid`),
bold bright yellow from 300K to under 400K (`agent-monitor-context-high`),
bold dark red from 400K to under 600K
(`agent-monitor-context-very-high`), and bold red from 600K
(`agent-monitor-context-critical`).

`Reply:` is shown for `DONE` and `IDLE`, in both views: it is the result
of the turn that ended last. `IDLE` shows it too because ghostel turns
`DONE` into `IDLE` once you look at the buffer (see [ghostel](#ghostel)).
While an agent works or asks, the reply on record is from the previous
turn, so it is left out. Right after you interrupt a turn with Esc, the
card is `IDLE` with the interrupted prompt and the reply of the turn
before it, since the interrupted turn has none.

#### Icons of the agents

On the first line of a card, an icon before the agent's name tells the
agents apart. It is set per session type in
`agent-monitor-dashboard-type-icons`. The defaults
are [Nerd Fonts](https://www.nerdfonts.com/) glyphs:

| Agent | Glyph | Code point |
|---|---|---|
| Claude Code | `nf-cod-claude` | U+EC82 |
| Codex | `nf-cod-openai` | U+EC81 |
| agy | `nf-fa-google` | U+F1A0 |

Each icon has the color of its maker, in a face of its own:
`agent-monitor-icon-claude` (orange, `#D97757`),
`agent-monitor-icon-codex` (green, `#10A37F`), and
`agent-monitor-icon-agy` (blue, `#4285F4`).

`nf-cod-claude` and `nf-cod-openai` are recent: Nerd Fonts 3.5.1 has
them and 3.4.0 does not. An icon is left out when Emacs has no font for
it, so without such a font the line looks as it did before. If your
font lacks the two glyphs and another installed font has them, assign
that font to them:

```emacs-lisp
(set-fontset-font t '(#xEC81 . #xEC82) (font-spec :family "Hack Nerd Font Mono"))
```

In a terminal Emacs cannot tell which glyphs the terminal's font has,
and shows the icons whenever the terminal takes UTF-8. Set the
variable to nil for no icons, or leave a type out of it.

Sessions are never hidden by default. To collapse sessions that have
been `IDLE` for a long time into one summary line, set
`agent-monitor-dashboard-stale-after` to a number of seconds; `i` then
shows or hides them.

### Configuration

```emacs-lisp
;; Seconds between scans for agents started or ended (default: 30)
(setq agent-monitor-refresh-interval 30)

;; Seconds between elapsed-time updates, or nil to stop them (default: 10).
;; An update rewrites only the time labels, and only while the dashboard
;; is on a visible frame; state changes redraw immediately regardless.
(setq agent-monitor-dashboard-tick-interval 10)

;; Show each field of a card on one line, for a small window (default: t)
(setq agent-monitor-dashboard-compact t)

;; Collapse sessions IDLE for this many seconds, or nil to never (default: nil)
(setq agent-monitor-dashboard-stale-after nil)

;; Icon of each session type before its name on a card, or nil for none
;; (default: Nerd Fonts glyphs for claude, codex, and agy)
(setq agent-monitor-dashboard-type-icons
      '(("claude" . "\uec82") ("codex" . "\uec81") ("agy" . "\uf1a0")))

;; Seconds to gather OSC 7501 status changes before one redraw (default: 0.3)
(setq agent-monitor-dashboard-osc-debounce 0.3)

;; Messages and titles reported over OSC 7501 longer than this are cut
;; for display (default: 400)
(setq agent-monitor-osc-text-max-length 400)

;; Seconds to wait after opening a terminal before typing the command
;; that resumes or starts a session (default: 1.0)
(setq agent-monitor-resume-send-delay 1.0)

;; Terminal `agent-monitor-resume' and `agent-monitor-launch' start a
;; session in: ghostel or vterm (default: ghostel)
(setq agent-monitor-resume-terminal 'ghostel)

;; Window of a new ghostel terminal: same-card-window, other-window,
;; same-window, below, right, new-tab, new-frame, or a display-buffer
;; action (default: same-card-window)
(setq agent-monitor-resume-display 'same-card-window)

;; Select the new ghostel terminal's window (default: nil)
(setq agent-monitor-resume-select nil)

;; Commands `agent-monitor-launch' offers, or nil for those of
;; `agent-monitor-resume-commands' (default: nil)
(setq agent-monitor-launch-commands nil)

;; How many directories `agent-monitor-launch' remembers and offers
;; first (default: 10)
(setq agent-monitor-launch-recent-directories 10)

;; Seconds between a pasted prompt and the Enter that submits it (default: 0.2)
(setq agent-monitor-data-send-enter-delay 0.2)

;; File keeping the prompts sent, or nil for none, and how many it keeps
;; (default: agent-monitor-prompt-history.eld in `user-emacs-directory', 100)
(setq agent-monitor-dashboard-prompt-history-file
      (expand-file-name "agent-monitor-prompt-history.eld" user-emacs-directory))
(setq agent-monitor-dashboard-prompt-history-length 100)

;; Claude Code slash commands completed after a / that begins a prompt
(setq agent-monitor-dashboard-prompt-commands
      '("quit" "clear" "usage" "btw" "rename"))

;; States that send a notification, the function sending it (nil for
;; none), and the seconds a state must hold first
(setq agent-monitor-notify-states '("blocked" "done" "error"))
(setq agent-monitor-notify-function #'agent-monitor-notify-default)
(setq agent-monitor-notify-delay 1.0)
```

#### Several accounts

If you run the agents with different `CLAUDE_CONFIG_DIR` or `CODEX_HOME`
values (for example one per account, via shell aliases), list every
directory:

```emacs-lisp
(setq agent-monitor-claude-config-dirs '("~/.claude_work" "~/.claude_personal"))
(setq agent-monitor-codex-homes '("~/.codex_work" "~/.codex_personal"))
```

They default to `~/.claude` (or `$CLAUDE_CONFIG_DIR`) and `~/.codex`.
agy's data directory is `agent-monitor-agy-dirs` (default
`~/.gemini/antigravity-cli`).

## How it works

| What | Where it comes from |
|---|---|
| Which agents run, and in which terminal | One `ps`: every `claude` / `codex` / `agy` process whose ancestor is the shell of a live vterm or ghostel buffer. Agents in other terminals are not listed, nor is `agy` run in print mode (`-p`, `--print`, `--prompt`). |
| Working directory | `lsof`. For Claude, the `cwd` in `sessions/<pid>.json` in its config dir takes precedence once the file exists. |
| Status, Claude's and agy's `Now:`, subagents, agy's title and reply | OSC 7501 reports the agent sends to the terminal |
| Title, model, last prompt, last reply | Claude: the JSONL transcript. Codex: `state_5.sqlite` and `thread_history_1.sqlite` (opened read-only), and the rollout file. agy: title from `conversation_summaries.db` (opened read-only) until agy reports one over OSC 7501, last prompt from `history.jsonl`, and the first line of the last reply from the message of its OSC 7501 `done` report; no model (agy stores it, and the whole reply, only in protobuf blobs). |
| Tokens in the context window | Claude: the `usage` of the newest assistant message in the transcript (input, cache-write, and cache-read tokens). Codex: `last_token_usage.total_tokens` of the newest `token_count` event in the rollout file. agy: none. |
| Codex's `Now:` | The record written by `hooks/codex-activity.sh` (optional) |

`ps` and `lsof` run asynchronously. The agent's data is read again when the
agent reports a new state, and once more 1.5 and 4 seconds later, because
some of it is written a moment after the report: Claude writes the
transcript with the first prompt and its title shortly after, and Codex
writes the final reply after its Stop hooks.

Before the first prompt Claude has no transcript yet, so the card shows the
session name from `sessions/<pid>.json` and no model or prompt.

agy's conversation is the newest one in the agent's working directory
that was updated after that `agy` process started, so a conversation of
an earlier agy in the same directory is never shown. Until the first
prompt the card shows the directory name. Once agy reports the
conversation title over OSC 7501, the card shows that title, which
belongs to the terminal it came from. Two agy sessions in the same
directory both show the newest conversation's prompt.

### OSC 7501 status reports

Claude Code, Codex, and agy report their own state to the terminal with OSC 7501
(the Program Status Protocol): `idle` / `working` / `done` / `blocked` /
`error`, the reason for a block (`permission`, `question`, `auth`), a short
message, and child records for subagents. In vterm, `agent-monitor-osc-mode`
reads these reports from the output; ghostel reads them itself (see
[ghostel](#ghostel) below). They are the main source of the status;
for a Claude that has not reported, the status is guessed from its
transcript (see below).

Claude Code and agy send nothing until the terminal answers their
`ESC ] 7501 ; ?` probe, and they probe only once, at startup. vterm does not answer it, so once vterm is loaded the
mode adds `:before` advice to `vterm--filter` that answers the probe and
records the reports. The output handed to vterm is not changed. Turn the mode
on in your init file, as in [Installation](#installation), so every agent
you start is covered. `M-x agent-monitor` also turns it on unless
`agent-monitor-osc-enable` is nil, but a Claude or agy session started
before that never reports: agy stays `RUNNING`, and Claude shows a
status guessed from its transcript.

What each agent sends (checked with Claude Code 2.1.330, Codex 0.170.0, and agy 1.5.25):

| | Claude Code | Codex | agy |
|---|---|---|---|
| Needs the probe answered | yes | no | yes (or `AGY_CLI_OSC7501=on`) |
| `Now:` text | what it is doing (`Writing foo.el`), what it waits for (`approve Bash: …`, `answer: Q? (A · B)`; 2.1.340 sends only `input needed` for an AskUserQuestion question) | none (see below) | what it waits for (`Sign in required`; per its changelog also the pending command or question) |
| Subagents | one child record each, shown under the session | none | not checked |
| Progress (`[BUSY 40% …]`) | while `BUSY` or `ASKING` with a task list: the share of its tasks completed (read from the code of 2.1.337) | none (0.174.0) | not checked |
| After Esc / a denied permission | `idle` right away | `idle` right away | not checked |
| Title (Claude Code 2.1.353, Codex 0.178.0, agy 1.5.32) | none (it sets it as the terminal title, OSC 0) | none | the conversation title, from the report after it is made; shown as the card's title |
| Message on `done` (Claude Code 2.1.353, Codex 0.178.0, agy 1.5.32) | none | none | the first line of its reply; shown as the card's `Reply:`, not as `Now:` |

| OSC 7501 state | Dashboard |
|---|---|
| `working` | `BUSY` |
| `blocked` | `ASKING` |
| `done` | `DONE` |
| `idle` | `IDLE` |
| `error` | `ERROR` |
| (no report yet) | `RUNNING`; for Claude, `IDLE?` or `BUSY?` guessed from its transcript |

Without a report, Claude's status is guessed from the newest user or
assistant message of its transcript, skipping subagent and meta
messages: `IDLE?` when it is an assistant message that ended its turn
(`stop_reason` `end_turn`, `stop_sequence`, `max_tokens`, or `refusal`),
the note that you interrupted the turn, the record of a local command
such as `/clear` or `/model`, or the summary after compaction; `BUSY?`
otherwise. Waiting for a permission or an answer cannot be told from
the transcript and shows as `BUSY?`. The guess has no time in the state
and sends no notification, and it follows the transcript only as often
as the dashboard collects (`agent-monitor-refresh-interval`); the
transcript is read for it with the rest of the card's data, so nothing
more is read. The detail view (`D`) says
`Status reported: no (estimated from transcript)`. A report, once one
arrives, always wins over the guess.

`DONE` means the agent finished a turn and nothing has happened since. It
stays until the agent reports another state: your next prompt makes it
`working`, Esc makes it `idle`. In ghostel it also becomes `IDLE` once
you look at the buffer (see below).

A report is applied only to an agent of the kind that sent it, so a buffer
that switched from Claude to Codex does not show a stale state. Reports live
in memory only. `D` (detail) shows whether the session's status is reported.

Side effect: once the probe is answered, Claude Code stops putting its
spinner glyph in the terminal title, and the title becomes a summary of the
current task. With `vterm-buffer-name-string` set, buffer names change the
same way. agent-monitor does not read titles.

#### ghostel

ghostel parses OSC 7501 itself, answers the probe, and keeps the reports
of each buffer (`ghostel-program-status`); the dashboard reads them from
there. So in ghostel an agent started before `agent-monitor-osc-mode` is
on reports its status too; only the time spent in the state is missing
until its next change, which the mode records through
`ghostel-program-status-functions`.

The status follows ghostel's records, which differ from vterm's in one
way: ghostel acknowledges `done` as `idle` when you look at the buffer
(`ghostel-status-auto-acknowledge`, default `seen`), so the dashboard
shows `IDLE` from then on. Set that variable to `input` or nil to keep
`DONE` until you type into the terminal or the agent reports again; this
also changes ghostel's own mode line.

### What Codex is doing (`Now:`), from a hook

Codex reports its state over OSC 7501 but no message, and nothing changes
between tools within a turn. To see the current tool on the `Now:` line
(`Bash: pnpm test`, `apply_patch: src/a.ts`, `approve Bash: …`), register
`hooks/codex-activity.sh` in `$CODEX_HOME/hooks.json` of each home:

```json
{
  "hooks": {
    "UserPromptSubmit":  [{ "hooks": [{ "type": "command", "command": "/path/to/emacs-agent-monitor/hooks/codex-activity.sh", "timeout": 5 }] }],
    "PreToolUse":        [{ "matcher": "*", "hooks": [{ "type": "command", "command": "/path/to/emacs-agent-monitor/hooks/codex-activity.sh", "timeout": 5, "async": true }] }],
    "PermissionRequest": [{ "matcher": "*", "hooks": [{ "type": "command", "command": "/path/to/emacs-agent-monitor/hooks/codex-activity.sh", "timeout": 5, "async": true }] }],
    "Stop":              [{ "hooks": [{ "type": "command", "command": "/path/to/emacs-agent-monitor/hooks/codex-activity.sh", "timeout": 5 }] }],
    "Interrupt":         [{ "hooks": [{ "type": "command", "command": "/path/to/emacs-agent-monitor/hooks/codex-activity.sh", "timeout": 1 }] }],
    "SessionEnd":        [{ "hooks": [{ "type": "command", "command": "/path/to/emacs-agent-monitor/hooks/codex-activity.sh", "timeout": 1 }] }]
  }
}
```

Codex runs a new or changed hook only after you trust it: start Codex
with that `CODEX_HOME` and review the hooks with `/hooks`. The script needs
`jq`. It overwrites one line per session in
`$CODEX_HOME/agent-monitor-activity/<session_id>` (event, time, Codex pid,
summary) and deletes the file on `SessionEnd`; it never blocks or changes
what Codex does. The dashboard uses the record only for a session whose
pid matches and only if it is newer than the session's current state, and
re-reads it every `agent-monitor-dashboard-activity-interval` (2) seconds while
a Codex session is `BUSY` or `ASKING` and the dashboard is visible.


## Architecture

```
agent-monitor.el            Entry point, M-x agent-monitor
agent-monitor-data.el       Session struct, finding agents in vterm and
                            ghostel buffers (ps / lsof), status from OSC 7501
agent-monitor-osc.el        OSC 7501 (Program Status Protocol): answers the
                            probe in vterm and keeps each buffer's reports;
                            reads ghostel's records
agent-monitor-notify.el     Unread marks and notifications on changes of
                            state; waiting for the next change
agent-monitor-claude.el     Claude: sessions/<pid>.json and the transcript
agent-monitor-codex.el      Codex: SQLite databases, rollout file, hook record
agent-monitor-agy.el        agy: conversation_summaries.db and history.jsonl
agent-monitor-dashboard.el  Dashboard UI rendering and keybindings
agent-monitor-resume.el     Resume past Claude, Codex, and agy sessions
agent-monitor-launch.el     Start a new session in a chosen directory
hooks/codex-activity.sh     Codex hook that records what Codex is doing
```

## License

GPL-3.0-or-later
