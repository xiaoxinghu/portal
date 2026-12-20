# Work with terminals

[Documentation index](README.md) · [Build and run](../README.md#build-and-run)

- [Quick project terminal](#quick-project-terminal)
- [Independent terminals](#native-ghostty-terminal)
- [Search and keyboard copy](#search-and-keyboard-copy)
- [Names, projects and directories](#names-projects-and-directories)
- [Choosing terminals](#choosing-terminals)
- [The sidebar](#the-sidebar)
- [Consult and Embark](#consult-and-embark)
- [Appearance and native bindings](#appearance-and-native-bindings)

For native test procedures, see [Testing Portal](testing.md#view-graphical-checks).

## Quick project terminal

`M-x portal-terminal-toggle` summons a scratch terminal in the frame's bottom
half. Repeat to dismiss and return to editing, even without terminal focus.
No global shortcut is installed. Call `(portal-terminal-toggle)` from Lisp or
bind any Emacs key sequence in your configuration:

```elisp
(keymap-global-set "s-`" #'portal-terminal-toggle)
```

Command chords reach Emacs, so the same key dismisses the panel with Ghostty
focus. See [the input bridge](terminal-input-bridge.md) for native event delivery
to Elisp and native bindings that claim chords, such as Control chords, otherwise
sent to terminal programs.

Each project has one quick shell, summonable from any frame. Panels and remembered
heights belong to frames; summoning elsewhere moves the same shell to that panel.
New shells start at the current file/Dired buffer's project root, found by
`portal-project-function` (default: `project.el`). Help and auxiliary buffers use
the frame's last selected file/Dired directory. Outside projects, the file's
directory applies; without editing context, `portal-terminal-quick-directory`
defaults to home. Remote contexts are rejected.

Dismissal hides the panel, preserving shell, directory, environment, partial
input, scrollback and foreground programs. Reopening never sends `cd` or replaces
the shell. `npm run dev` keeps running while hidden; reopen and interrupt with
`C-c`. File/project switching leaves visible panels unchanged; dismiss and
resummon to select the new project's shell.

Bind these quick-terminal commands to Command chords:
`portal-terminal-quick-dismiss` hides without ending the shell;
`portal-terminal-quick-reset` confirms, then starts a fresh shell at the project
root; `portal-terminal-quick-forget` confirms, then forgets the project's shell.
Reset/forget target the visible panel, otherwise the editing project. Escape,
`q` and `C-g` remain terminal input. Clicking the editor leaves the panel visible.
`portal-terminal-quick-height` sets initial height (default `0.5`); dismissal
remembers manual resizing.

Quick terminals have no ordinary selection, numbering, cycling, naming or
multiple-instance workflow. Busy shells stay busy until completion or
interrupt/reset. Frame deletion only hides the shell; quitting Emacs ends it,
with no restart persistence. Exited shells do not silently restart: use reset.

Run the buffer/window/project tests with `ctest --test-dir build -R quick-terminal`.
`ctest --test-dir build -R terminal-metadata` uses the fake native module to check
names, projects and directory reports: same-name project disambiguation,
root lookups after renames, hidden reports, changes during opening, ignored
directory reports, reassignment, exits/kills, all-field completion with Emacs
styles, and quick-terminal name/project retention. The graphical suite tests
Command-chord toggling from inside the panel and a real foreground process
continuing while it is hidden.

## Native Ghostty terminal

To compare terminal performance, run `./benchmark.sh --label portal` inside the
embedded shell and `./benchmark.sh --label ghostty` in standalone Ghostty.
See [benchmark methodology and FPS research](terminal-benchmark.md) for
latency, frame timing, optional Instruments captures and interpretation limits.

After `./build.sh`, load `portal.el` and run `M-x portal-terminal`, or launch a
fresh graphical Emacs:

```sh
emacs -Q -L "$PWD" -l "$PWD/portal.el" --eval '(portal-terminal)'
```

The pane embeds a real Ghostty Metal surface. Ghostty owns the PTY, shell,
terminal state, fonts, rendering, selection and scrollback. Your normal shell
starts in the current local `default-directory`; interactive commands, Vim and
other TUIs use the real protocol engine, not Emacs text, WebKit or Bun.

- Click or press `RET` in the terminal buffer to focus it.
- The shell gets typing, Escape and Control/Option chords such as
  `C-g`, `C-c` and tmux's `C-b`. Emacs handles Command chords and
  `portal-terminal-emacs-keys` (`M-x` by default) in the terminal buffer,
  then returns focus.
- Control-backtick (configurable via `portal-input-escape-key`),
  Escape twice [once turned on](keyboard.md#escape-twice), or
  **Return to Emacs** leaves Emacs in control. Use normal
  bindings, including [keyboard copy](#search-and-keyboard-copy), then
  `RET` to re-enter Ghostty.
- Mouse-select and use `Command-C` / `Command-V` for the macOS clipboard;
  trackpad or mouse wheel scrolls. Non-Latin IME composition remains manually
  unverified.
- The mouse pointer over a terminal is the one Ghostty asks for: the I-beam
  over its text, the hand over a link while Command is held, and the arrow
  while a program, such as Vim or tmux, has the mouse. A fed terminal's pane
  shows it beside the grid too.
- `quit-window`, buffer switching and frame deletion only hide terminals;
  redisplay returns the same running shell. Buffer kill or
  `portal-terminal-close` ends its shell; `portal-terminal-close-all` ends all
  embedded shells, and the [Rex blocks](rex.md#end-a-block) shown in Emacs.

These commands have no keys; bind them in Emacs, using Command chords for
access inside terminals:

| Command | Action |
| --- | --- |
| `portal-terminal-new` | New independent terminal buffer |
| `portal-terminal-split-below` / `-split-right` | Split below / right with a new shell |
| `portal-terminal-next` / `-previous` | Next / previous terminal in the [sidebar's](#the-sidebar) order, from the last to the first |
| `portal-terminal-last` | The terminal used last in this pane |
| `portal-terminal-select-index` | Select a terminal by the digit of its key, such as `s-1`, counting the sidebar's rows from 0 |
| `portal-terminal-choose` | Choose a terminal by name, project, directory or title |
| `portal-terminal-rename` | Rename the terminal buffer |
| `portal-terminal-zoom` | Zoom the pane; repeat to restore the layout |
| `portal-terminal-kill-pane` | End the shell, asking first while it runs, and close its pane |

```elisp
(keymap-global-set "s-n" #'portal-terminal-new)
(keymap-global-set "s-]" #'portal-terminal-next)
(keymap-global-set "s-[" #'portal-terminal-previous)
(keymap-global-set "s-w" #'portal-terminal-choose)
```

These are Emacs operations: terminal buffers replace tmux windows, Emacs windows
replace panes. Emacs handles splits, buffers and switching; terminals have no
tab/split keys. Run tmux inside a terminal to retain `C-b`. There are no saved
per-terminal pane layouts or tmux copy mode. Each buffer has one Portal view,
which stays in its pane whichever pane is selected; other panes showing the
buffer say the terminal is showing elsewhere, over a dimmed
[still](#a-still-under-the-placard) of it, and `RET` or a click there brings
it ([ADR 0001](adr/0001-one-portal-view-per-buffer.md)). Splitting a terminal
leaves it where it was, so the new pane is free for another buffer. Views
belong to no frame: switching to a terminal elsewhere moves its view, shell and
scrollback. After `C-c C-k` the buffer stays and says the terminal has ended. Selection,
numbering and cycling cover every terminal. Different buffers can display and
run simultaneously.

### Search and keyboard copy

Press **Command-F** inside a terminal. Type in the Emacs minibuffer while
Ghostty highlights matches in the terminal and its scrollback. Command-G
moves to the next match (toward older output), Command-Shift-G to the
previous one. In the minibuffer, `C-s` and `C-r` do the same. `RET` keeps
the highlights and finishes the command. `C-g` cancels. Search counts come
from Ghostty as it finds matches.

To copy from the keyboard, press **Control-backtick** to give Emacs the
keys. Try `C-p C-a C-SPC C-e M-w` to copy the row above the prompt. The
first motion shows a copy cursor on the live terminal. `C-c C-t` toggles
it explicitly. The shell keeps running, and until you leave Ghostty's input
these Control and Meta keys still go to the program.

| Operation | Emacs | Evil normal state |
| --- | --- | --- |
| Move a cell or row | `C-b`, `C-f`, `C-p`, `C-n` or arrows | `h`, `l`, `k`, `j` |
| Move by words | `M-b`, `M-f` | `b`, `w`, `e` |
| Start or end of row | `C-a`, `C-e` | `0`, `$` |
| Oldest or newest row | `M-<`, `M->` | `gg`, `G` |
| Page up or down | `M-v`, `C-v` | `C-b`, `C-f` (`C-u`, `C-d` for half pages) |
| Previous or next shell prompt | `C-c C-p`, `C-c C-n` | `{`, `}` |
| Start selection | `C-SPC` | `v` for cells, `V` for rows |
| Copy to the kill ring | `M-w` | `y` |
| Find, next, previous | `C-s`, Command-G, Command-Shift-G | `/`, `n`, `N` |
| Follow a visible link | `RET` | `RET` |
| Cancel selection, then leave copy mode | `C-g` | Escape |
| Resume typing | `C-c C-c` in copy mode, or `RET` away from a link | `i` |

Emacs regions end just before the later position. Evil visual selections
include both ends. Evil keys apply only in Evil normal state. Rebind motions
in `portal-terminal-mode-map` and the extra copy keys in
`portal-terminal-copy-mode-map`. Command-F also works when Emacs has the
keyboard. Use `M-x portal-terminal-find-end` to clear highlights.

`RET` recognizes HTTP, HTTPS and mailto addresses printed on one row.
Labels that hide the destination still need a native mouse click.
Prompt jumps need shell integration. Finding or jumping to a prompt drops
the copy cursor. The next motion starts from the last populated row in
view. Copying reads the live cells, so output can overwrite them or push
them out of history. A change in column count invalidates the selection.

### Names, projects and directories

Portal names buffers once at startup: `*terminal: portal*` for project `portal`
shells, `*claude: portal*` for `portal-terminal-start` running `claude`; Emacs
adds `<2>` for repeats. Matching root names, such as worktrees both called
`portal`, become `research/portal`; outside projects, names use the abbreviated
start directory. Rename with `portal-terminal-rename` or `rename-buffer`;
Portal never renames again, regardless of program titles.

Terminals belong to their starting directory's project, found by
`portal-project-function` using `project.el` by default; Projectile users can
set it to `projectile-project-root`. Shell directory changes leave assignment unchanged.
`M-x portal-terminal-set-project` reassigns, or clears with a prefix. Quick
terminals always retain their original project.

Shell directory reports update the buffer's `default-directory` (used by
`C-x C-f`, Dired and new terminals) and `list-buffers-directory` (shown by Ibuffer
and `list-buffers`). Ghostty's bundled integration reports at every zsh/bash
prompt; any program can report via OSC 7. Ghostty accepts only this host's
reports. Portal rejects nonexistent/nonlocal directories, such as container
paths, and never passes reports to TRAMP. Until a report arrives, the buffer
retains the starting directory.

Each terminal also reports its foreground program: the executable of the
process group in the foreground of its pty, the shell at a prompt and the
program while one runs. Nothing announces that a shell started a program, so
Portal samples it at each title and directory report and about once a second.
A terminal multiplexer stops directory reports at itself; the program fact
still names it, so user configuration can recognise one and follow its state
through its own interface.

Program exit adds `:exited` to the mode line; buffer and last output remain
until killed.

Packages can use `(portal-terminal-buffers PROJECT QUICK)` to list terminals in
creation order. PROJECT filters by assigned root, regardless of current shell
directories; QUICK includes quick terminals. `(portal-terminal-metadata BUFFER)`
returns `:name`, `:project`, `:directory`, `:title`, `:program`, `:progress`,
`:exited`, `:quick` and `:status`, cached from native change reports even
while hidden. `:status` is what a [Rex block's](rex.md#what-a-blocks-program-is-doing)
program says it is doing, such as an agent waiting for you, and nil for
every other terminal.
These are only facts: titles are program-set, not process names; `:program` is
an executable path, the shell's at a prompt, or nil until one is known; live
shells may be busy or idle.

`(portal-terminal-tail LINES BUFFER)` returns the last LINES lines of a
terminal's text, for a package that follows what a terminal prints. The lines
end at the last one with text, not at the bottom of the screen, so a short
session reads back as its text rather than as the blank rows under it, and
they reach into the scrollback. A line is a row, or the rows of one
soft-wrapped line joined, so it can be longer than the terminal is wide: bound
what you keep by characters. A blank row among the lines is an empty line, and
the blanks that end a line are left out. The terminal may be shown or hidden,
one of Portal's own or a Rex block, and reading changes nothing: not the
selection, the scroll position or who has the keyboard. The text is the
screen's at one moment of the call, as Ghostty holds it, so the newest output
is in it, whatever Portal was last told of the screen's size: a hidden
terminal draws nothing, and Portal hears of its new rows only once it is shown
again. While a full-screen program runs, it is that program's screen. The
function returns "" for a terminal with no text and nil for a buffer with no
terminal to read: one that is not a terminal's, a Rex block's before a window
first shows it, and any terminal's once its view has closed. A terminal whose
program exited keeps its text while its view stays.

The buffer of a [Rex block](rex.md#a-buffer-for-every-block) is a terminal
too, from the moment Emacs connects, whether or not a window has shown it
yet: it is listed, chosen and cycled to like the others, and showing it
opens its view. Its details come from its server, as
[the Rex guide](rex.md#a-blocks-details) says; until a window first shows
it, Portal knows only its name, project, directory, program and status.

`(portal-terminal-start DIRECTORY PROGRAM ARGUMENTS NAME)` runs PROGRAM with
literal ARGUMENTS in a new terminal, optionally named NAME, and shows it with
`pop-to-buffer` under Emacs display rules. The native adapter starts the
user's interactive login shell, lets it load startup files, restores DIRECTORY,
then runs the program with `exec`. The shell's PATH resolves programs; Emacs
need not find them. Arguments are quoted literally, including spaces, quotes,
Unicode and shell metacharacters. Launches support POSIX-compatible shells
(`sh`, `bash`, `zsh`, `dash`, `ksh`) and fish. The shell owns its environment:
Lisp-side `setenv`, buffer-local `process-environment` and `exec-path` cannot
affect launched programs. The shell reports missing programs inside the
terminal.

### When a command ends

`portal-terminal-command-functions` is an abnormal hook that runs when a
command ends in a terminal, as a finished build or a failed test does. Each
function is called with one plist, in the buffer of the terminal the command
ran in, once for each command, in the order they ended, across terminals too:

```elisp
(add-hook 'portal-terminal-command-functions
          (lambda (command)
            (unless (eql (plist-get command :exit) 0)
              (message "%s: %s failed after %.1f s" (buffer-name)
                       (or (plist-get command :title) "a command")
                       (plist-get command :duration)))))
```

| Key | Value |
| --- | --- |
| `:exit` | The command's exit status, an integer from 0 to 255, or nil if Ghostty reports none. |
| `:duration` | How long the command took, in seconds, a float. |
| `:title` | The terminal's title when the command ended, a string, or nil if it had none. |

- **Which commands.** Those the shell's integration marks: it tells the
  terminal where a command's output starts and where it ends (OSC 133 C and
  D), and Ghostty reports the command once both have come. Ghostty loads its
  integration by itself into the shells it knows; zsh is the one tried with
  Portal. A shell without it reports nothing. Nor does a prompt drawn again
  without a command, as after an empty line. A line of several commands,
  such as `cc count.c && ./a.out`, is one command, with the status of the
  line. A full-screen program is one too, reported when it exits.
- **The title is not a command line.** It is whatever the terminal's title
  was when the command ended. Ghostty's integration for zsh sets the title
  to the command as it starts, its first line when it has several, so that
  is what the title holds unless the program set one of its own. Portal
  takes it as the command ends: the next prompt sets another at once, and
  that is the one `portal-terminal-metadata` has by the time the hook runs.
- **A status Ghostty cannot hold.** The Ghostty Portal ships turns a missing
  status into 0 and one outside 0 to 255 into 1, so `:exit` is never nil
  with it, and a 0 or a 1 may stand for either. The shell's own statuses
  need no such care: an `exit 300` is 44 before Ghostty sees it.
- **The time is Ghostty's**, from when it handled the command's start to
  when it handled its end, both on Emacs's main thread. While Emacs is busy
  neither is handled, so a command that started or ended meanwhile reads
  shorter or longer by up to that long.
- **No output comes with it**, and by the time the hook runs the terminal
  may show the next prompt, or the next command. Only Ghostty can tell
  which text was a command's.
- **The marks are all Ghostty goes by.** Output that holds them, as `cat`
  of a recorded session does, reports the commands in it again. That is
  why a [Rex block](rex.md#portals-terminal-commands), whose server sends
  output again, reports none, whatever its shell marks.
- **Only where something listens.** Portal asks a terminal for its commands
  only while a function would run for it: one on the hook for every
  terminal or, added with `add-hook`'s LOCAL argument, one in that
  terminal's buffer. A command that ended in a terminal nobody listened to
  is never reported, whoever listens later. One that ended in a terminal
  somebody did listen to is heard by the functions on the hook when it
  runs, a moment later, so by one added in between as well.
- **The functions run from a timer**, once Emacs has read from the native
  module, never inside its process filter. So they may wait for process
  output, or prompt, though a prompt will come while you are doing something
  else. They run for one command at a time: a command that ends while a
  function waits is run after those that ended before it. Each function is
  called in the terminal's buffer, whatever buffer the one before it left
  current, and none is once that buffer is killed. An error in a function
  is shown as a message, after the debugger when `debug-on-error` is set;
  the other functions still hear of that command, and all of them of later
  ones.

### Choosing terminals

`M-x portal-terminal-choose` lists all terminals;
`M-x portal-terminal-choose-project` filters by current project: the terminal's
assignment, or the edited file/Dired buffer's project, regardless of shell
movement. `M-a` switches lists, preserving input. Candidates show name, project,
directory and title; completion matches every field. Category `portal-terminal`
tries `basic` and `substring` before your styles, like Emacs buffers; customize
with `completion-category-overrides`. With Orderless, `portal api npm` finds a
terminal titled `npm run dev` in project `portal`'s `api/` directory. Each
candidate is annotated with the program in its foreground, by file name, and
with whether it is quick or has exited. [Rex blocks'](rex.md#portals-terminal-commands)
buffers are listed with the rest.

When a [Rex block's program says what it is doing](rex.md#what-a-blocks-program-is-doing),
as Claude Code does, its candidate shows it in a column after the name: a mark
and a word, the same width in every row. A blocked program shows why, such as
`question`, `permission` or `auth`, or `blocked`; then `failed`, `done` and
`working`. Other terminals have a blank column, so the rest of the line stays
aligned; with no status in the list there is no column, and the list looks as
it always has. The program's message follows in the annotation, cut to
`portal-terminal-status-message-width` columns, or, for a block that waits
without one, how long ago it reported:

```
*rex: work/claude*     ● question  portal  ~/portal  Clean up the task now?
*rex: work/ken*        ✓ done      ken     ~/ken     12 min ago  zsh
*rex: work/claude<2>*  ⋯ working   portal  ~/portal  Reading slides.ts
*terminal: portal*                 portal  ~/portal  zsh
```

The words are part of the candidate, so typing `question` or `working`
keeps those blocks. The faces `portal-terminal-status-blocked`, `-error`,
`-done` and `-working` inherit `warning`, `error`, `success` and `link`.
A done or failed block that has been
[seen](rex.md#what-a-blocks-program-is-doing) is in
`portal-terminal-status-seen` instead, which inherits `shadow`: it still
waits, and no longer looks new. `portal-terminal-status-marks` sets the
marks, for a font without them.

Blocks that [wait for you](rex.md#what-a-blocks-program-is-doing), blocked,
done or failed, seen or not, come first, the one that has waited longest at
the top. Recently selected terminals follow; the current one comes last,
waiting or not. `RET` on empty input takes the first. Order, columns and
messages are fixed at opening; previews do not count as selections. `portal-terminal-next`, `-previous` and `-select-index` keep
the [sidebar's](#the-sidebar) order whatever was selected.

The New group starts terminals at the project root, or current directory
outside projects. "New named terminal…" prompts first: `server` yields
`*server: portal*`. Completion requires a listed entry; typing alone never starts
a shell. Quick terminals require `portal-terminal-choose-quick` and open in their
panels. Choosing from a quick panel opens in the editing window behind it,
leaving the panel visible; cancelling returns to it.

Killing a buffer with a running program always asks first, whether through
`C-x k`, Ibuffer, Embark or `portal-terminal-kill-pane`. Ghostty programs are
not Emacs processes, so Emacs's own process question never appears. Set
`portal-terminal-confirm-kill` to nil to skip confirmation. Its default, t,
asks while the program may be busy: Portal cannot tell a shell of its own at
its prompt from a busy one, so it asks for every running program, as
`always` does, while a [Rex block](rex.md#end-a-block) at its prompt ends
without a question. Exited programs need none; quick reset/forget retain
their own questions. `M-x portal-terminal-select`
selects by name, where terminals of its kind show.

### The sidebar

`M-x portal-terminal-sidebar` shows `*Portal terminals*`, a narrow side window
that lists every terminal and keeps itself current; the same command hides it.
What it lists, and how, [can be your own](#making-it-your-own). By default
each [Rex session](rex.md#sessions-and-new-terminals) has a heading, in the
server's order, with its blocks under it in the order their buffers were made;
Portal's own terminals follow, with no heading, in the order they were made:

```
 workspace
  Z  ai                      zsh
  Z  shell                   zsh
  C  general            claude ⋯
 portal
  C  linux-web-vi… claude-code ●
     approve Bash: git push
 obento
 Z  terminal: workspace     zsh
```

A row starts with its program's initial, dimmed, and the terminal's name:
the block's label, or the buffer's name without its asterisks. A terminal
nobody named shows the title its program set instead, such as the summary
Claude Code makes of its first prompt: a block while its label is one Rex
gives by default (`shell`, or `Block` and eight hex digits), a terminal of
Portal's own while its buffer keeps the name Portal gave it. A name given
wins, by `portal-terminal-rename`, `rename-buffer`, Rex.app or
`rex block rename`; the buffer's name never changes with the title. Any
program can name its terminal this way by printing a title (OSC 2), so an
agent's own prompt hook can title it with a model of your choosing:

```sh
printf '\033]2;%s\007' "$title" > /dev/tty
```

A terminal whose program is not known has the label alone.
With a [Nerd Font](https://www.nerdfonts.com/), the program's icon takes
the initial's place and stands for its name at the right. A row ends with the mark of what its
[program is doing](rex.md#what-a-blocks-program-is-doing), in the pickers'
faces and with `portal-terminal-status-marks`, a seen finished one dimmed; the mark's place is kept on a
row without a status, so a label is cut the same as one comes and goes. The program is
the app that reports its status, else the file name of the program in the
terminal's foreground, once that is known: for a Rex block, a moment
after Emacs connects, whether a window has shown it or not. A blocked or failed row has a
second line, with what its program said, cut to the window. A working row has
the mark alone and its name in `portal-terminal-sidebar-working` (italic by
default).

`portal-terminal-sidebar-program-icons` maps a program to its icon, a string,
and `portal-terminal-sidebar-program-faces` maps a program to its icon's face
or color (brand colors out of the box for Claude Code, Codex, Copilot,
Antigravity, tmux, Neovim, Vim and Emacs; plain shells stay in the default face).
Out of the box they are the Nerd Fonts' glyphs for Claude Code, Codex, Copilot,
Antigravity, pi, zsh, bash, fish, tmux, Neovim, Vim and Emacs; Claude's and OpenAI's came
with Nerd Fonts 3.5. An icon is used only when every frame that shows the
sidebar draws it as meant, each icon checked on its own: every character needs a font, and a
private-use character, which any font may draw as something else, a font
whose name matches `portal-terminal-sidebar-icon-fonts`, by default a Nerd
Font's. A program whose icon is not used, or that has none, has its initial
in the icon's place and its name, dimmed, at the right: at the end of the row,
or before the mark once the row has one. On a row too narrow for both, the
name is left out. After changing fonts, `g` draws the sidebar afresh.

Rows never move with their status. A session's
heading is bold, an empty session's dimmed, and Portal's own terminals have
the face `portal-terminal-sidebar-terminal`. With a second Rex server
connected, each server's socket heads its sessions. Quick terminals are left
out. The row of the terminal in use is marked with a left-edge bar
(`portal-terminal-sidebar-current-indicator`) and bold text
(`portal-terminal-sidebar-current`): that of the selected window, or, from
the sidebar, of the window used last. Hovering a clickable row or heading
highlights only that item with `portal-terminal-sidebar-hover`; moving point
with the keyboard while the sidebar is selected highlights the item at point
the same way with `portal-terminal-sidebar-cursor`.

`portal-terminal-next` and `-previous` walk the terminals in this order,
moving the highlight down or up a row and from the last row to the first;
from a buffer that is not a terminal, next goes to the first and previous to
the last. `portal-terminal-select-index` counts the same rows from 0. The
order is the terminals', not the window's: it is the same with the sidebar
hidden, a folded session's blocks count as rows, and a block keeps its place
whether it has been shown or not.

The sidebar is drawn afresh, at most ten times a second and only while a
window shows it, when a status changes, a session or block comes, goes or is
renamed, a connection ends or comes back, and a terminal starts, ends, is
renamed or runs another program. Point stays on its row. Hidden and shown
again, by the command or by going back to a tab that shows it, it is drawn
afresh at once if anything changed meanwhile. It asks the server nothing.

The defaults follow Emacs list interfaces, with Evil navigation in normal
state. `c` means create: `n` stays next item in Emacs and next search match
in Evil. `D` ends a terminal immediately, subject to
`portal-terminal-confirm-kill`; there is no mark-and-execute deletion queue.

| Action | Emacs | Evil normal state |
| --- | --- | --- |
| Next / previous visible item | `n` / `p`, `↓` / `↑` | `j` / `k`, `↓` / `↑` |
| First / last visible item | `M-<` / `M->` | `gg` / `G` |
| Visit terminal in the window used last; on a heading, toggle its fold | `RET`, `mouse-1` | `RET`, `mouse-1` |
| Visit terminal in another window | `o` | `o` |
| Display terminal, staying in the sidebar | `C-o` | `C-o` |
| Toggle the group's fold (from a row, its containing group) | `TAB` | `TAB`, `za` |
| Collapse an open group; otherwise go to the parent heading | `←` | `h`, `←` |
| Expand a folded group; otherwise enter its first child | `→` | `l`, `→` |
| Collapse / expand every group | Named commands below | `zM` / `zR` |
| Create terminal in context | `c` | `c` |
| Rename terminal or Rex session heading | `r` | `r` |
| [Move a Rex block to another session](rex.md#sessions-and-new-terminals) | `m` | `m` |
| End terminal, staying in the sidebar | `D` | `D` |
| Open terminal's directory in Dired | `d` | `d` |
| Copy terminal's directory to the kill ring | `W` | `W` |
| Toggle automatic preview | `v` | `v` |
| Draw afresh | `g` | `gr` |
| Search sidebar text | `C-s` / `C-r` | `/` / `?`, then `n` / `N` |
| Describe the mode and its keys | `C-h m` | `C-h m` |
| Hide sidebar, restoring a temporary preview | `q` | `q` |

Item motions skip detail and diagnostic lines, and stop at the ends of the
list. Next/previous accept a numeric count; first/last land on an item, not
the trailing blank line. On a terminal row, left moves to its group without
folding; right does nothing. Empty groups have no children to enter. Server
titles cannot fold. `portal-terminal-sidebar-collapse-all` and
`portal-terminal-sidebar-expand-all` act on nested groups too, including
ones hidden by an outer fold.

`c` starts a block in the row's Rex session, or a local terminal from a local
row; on a session heading, it starts a block in that session. Its directory
is that of the window used last, not necessarily the terminal at point.
`r` calls `portal-terminal-rename` in the row's buffer: a local terminal's
buffer is renamed, and a Rex block's label is changed on its server. On a
Rex session heading, `r` renames the session, even when empty or folded.
Custom group headings and server titles cannot be renamed. `D` never ends
a whole session from its heading.

`d` opens Dired outside the sidebar, restoring any temporary preview first;
`W` stays in the sidebar. Both use the selected terminal's reported directory,
not the sidebar's own directory, and report an error if it is unknown (a Rex
block's directory may be unknown until it has been shown). `v` changes preview
only in the sidebar buffer; turning it off restores the pre-preview buffer.
Customize `portal-terminal-sidebar-preview` for the default in new sidebar
buffers.

A folded session's rows are left out; its heading ends with how many blocks it has
and the mark of its most urgent one, where a row's mark is, so a block that
starts to wait shows there. Folds stay through redraws and renames, and are not saved. While
the sidebar is selected, moving point to a terminal row previews it in the
window used last without selecting it (`portal-terminal-sidebar-preview`, on by
default); visiting with `RET` or a click keeps it, while moving to a heading or
leaving the sidebar restores that window's original buffer. With
[`portal-terminal-embark-mode`](#consult-and-embark) on, a row is a terminal
target, so Embark's actions rename it, set its project or end it.
`M-x portal-terminal-sidebar-select` selects the sidebar, showing it first.
Portal binds neither command to a global key. When Evil is loaded, the sidebar
starts in normal state with the defaults above, leaving search and the user's
leader alone. Set `portal-terminal-sidebar-evil-keys` to nil before loading
Evil or the sidebar to opt out of Portal's Evil setup.

#### Customizing the keys

Every action is a named command; the keys are ordinary keymap defaults, not
hard-coded input handlers. Change `portal-terminal-sidebar-mode-map` after
loading the sidebar. Evil's normal-state bindings take precedence over that
map, so change those too after both packages have loaded. Portal installs
them once, not each time the sidebar opens or redraws.

For example, move rename from `r` to `R`, end-terminal from `D` to `X`, and
disable the preview-toggle key, without changing the preview option:

```elisp
(with-eval-after-load 'portal-terminal-sidebar
  (keymap-set portal-terminal-sidebar-mode-map "r" #'undefined)
  (keymap-set portal-terminal-sidebar-mode-map "R" #'portal-terminal-sidebar-rename)
  (keymap-set portal-terminal-sidebar-mode-map "D" #'undefined)
  (keymap-set portal-terminal-sidebar-mode-map "X" #'portal-terminal-sidebar-kill)
  (keymap-set portal-terminal-sidebar-mode-map "v" #'undefined)
  (with-eval-after-load 'evil
    (evil-define-key 'normal portal-terminal-sidebar-mode-map
      "r" #'undefined "R" #'portal-terminal-sidebar-rename
      "D" #'undefined "X" #'portal-terminal-sidebar-kill
      "v" #'undefined)))
```

`undefined` disables a key, rather than exposing an inherited binding.
Use `keymap-unset` in the ordinary map, or a nil binding with
`evil-define-key`, when falling back to the underlying keymaps is intended.
`M-x` can still run a command whose key you have disabled.

#### Display and width

The sidebar is shown by `display-buffer` with
`portal-terminal-sidebar-display-action`: a side window on the left whose width
balancing and frame resizes leave alone, and that `C-x 1` keeps. An entry in
`display-buffer-alist` wins over it, to put it elsewhere:

```elisp
(add-to-list 'display-buffer-alist
             '("\\`\\*Portal terminals\\*\\'" display-buffer-in-side-window
               (side . right) (preserve-size . (t . nil))
               (window-parameters . ((no-delete-other-windows . t)))))
```

Drag its edge, or use `C-x {` and `C-x }` in it, to resize it: the width is
kept in `portal-terminal-sidebar-width`, 32 columns until then, and the sidebar
comes back at it in any tab or frame. With `savehist-mode` on, the width lasts
across Emacs sessions. A `window-width` in your `display-buffer-alist` entry
wins each time it is shown. A side window belongs to its tab: a new tab starts
without the sidebar. Showing or hiding it changes the width of the terminals
beside it, whose programs redraw for the new size.

At the bottom, the sidebar's mode line shows the count of terminals in each
non-zero status on the left, with their marks and faces, and the total count of
terminals in the sidebar on the right; clicking the status counts when any
terminal waits runs `portal-rex-next-waiting`. With `doom-modeline-mode` on, it
uses a `doom-modeline` layout with `bar` so its height aligns with the main
window's mode line. Set `portal-terminal-sidebar-mode-line` to nil to hide it.

#### Making it your own

What the sidebar lists, in what groups and order, and what a row says,
are two functions'. Portal keeps the rest whatever they return: the window
and its width, the columns and how a row is cut, the row in use, preview,
folds, point on its row, and drawing afresh as terminals change.

`portal-terminal-sidebar-entries-function` takes no argument and returns
the sidebar's whole content, in order, as a list of entries. An entry is a
terminal's buffer, a row, or a group, `(KEY HEADING . ENTRIES)`: a
heading, with `ENTRIES`, a list of entries again, under it. So a group
inside a group, a group with nothing in it and a terminal under no
heading are all the one shape. `KEY` is anything but nil or a buffer,
compared with `equal` and unique among its siblings: with the keys of the
groups above it, it names the group from one draw to the next, for its
fold and for point on its heading. `HEADING` is a plist: `:label`, the
heading's text, its faces kept; `:folded`, non-nil when the group starts
folded; `:fixed`, non-nil for a title that neither folds nor takes a
click, as a server's heading is; and `:cut`, `start` to cut a long label
at its start, keeping its end. `TAB` folds or opens a group by hand, and
from then on it stays so whatever `:folded` says, until Emacs ends; until
then it folds and opens as `:folded` says at each draw. A folded heading
ends with how many terminals it has and the mark of the most urgent. The
default, `portal-terminal-sidebar-default-entries`, is the list above,
each session's key `(session . ID)` and each server's `(server . SOCKET)`.

`portal-terminal-sidebar-row-function` takes a terminal's buffer and
returns a plist of its row's parts, each a string, its faces kept, or nil:
`:icon`, in a column as wide as the widest; `:label`; `:note`, at the
right, left out on a row too narrow for it; `:mark`, at the right end and
never left out; `:detail`, a second line, under the label; and
`:detail-note`, at the right of the second line, under the mark, left out
first when the line is too narrow. The default,
`portal-terminal-sidebar-default-row`, is the row described above: call it
and change one part. This one puts a block's session under its label,
muted, and what its program waits for at the right of that line, in the
status's colour:

<!-- example: sidebar-row-session-line -->
```elisp
(setq portal-terminal-sidebar-row-function
      (lambda (buffer)
        (let* ((row (portal-terminal-sidebar-default-row buffer))
               (session (portal-rex-session-label buffer))
               (status (plist-get (portal-terminal-metadata buffer) :status))
               (word (pcase (and (plist-get status :waiting) (plist-get status :state))
                       ('nil nil)
                       ('blocked (or (plist-get status :kind) "blocked"))
                       ('error "failed")
                       (state (symbol-name state)))))
          ;; Parts put first win: `plist-get' finds the first.
          (append (list :detail (and session (propertize session 'face 'shadow))
                        :detail-note (and word (propertize word 'face
                                                           (get-text-property
                                                            0 'face (plist-get row :mark)))))
                  row))))
```

`portal-terminal-sidebar-buffers` is the terminals of the entries, in
order, folded or not, and `portal-terminal-next`, `-previous` and
`-select-index` walk it. Given a list of entries, it returns theirs, as
the example below takes the default's order; the entries function must
not call it without one, which would call itself.
`portal-terminal-sidebar-entry-at-point` is the buffer of the row at
point or the key of the heading, for a command of your own bound in
`portal-terminal-sidebar-mode-map`. On a heading of your own, `c` starts
a terminal as on the first row under it, or one of Portal's own when
there is none; on a heading whose key is `(session . ID)`, a block of
that Rex session, empty or not.

The sidebar is drawn afresh when Portal sees a change: a status, a
session or block, a terminal that starts, ends or is renamed, and a
terminal whose row the row function would now draw otherwise, faces
included, or whose project, directory or program changed. A title
redraws it only where a row shows it, at most ten times a second, and
progress never does. For anything else your functions read, such as the time,
call `portal-terminal-sidebar-refresh`, which draws it soon.
A function that signals, or returns what is no entry or no row, never
leaves the sidebar blank or breaks a timer: the sidebar says what went
wrong where it could not draw.

This groups terminals by project, with the terminals of no project under
no heading. They keep the default's order, so a row moves only when its
terminal's project changes, and a project's group comes where its first
terminal would. It also puts
on each row that has a status the time since its program reported it,
in place of the program's name:

<!-- example: sidebar-by-project -->
```elisp
(defun my/sidebar-by-project ()
  "The terminals grouped by project, those of none after them."
  (let (projects loose)
    (dolist (buffer (portal-terminal-sidebar-buffers
                     (portal-terminal-sidebar-default-entries)))
      (if-let* ((root (plist-get (portal-terminal-metadata buffer) :project)))
          (push buffer (alist-get root projects nil nil #'equal))
        (push buffer loose)))
    (append (mapcar (lambda (project)
                      `(,(car project)
                        (:label ,(propertize (file-name-nondirectory
                                              (directory-file-name (car project)))
                                             'face 'bold))
                        ,@(reverse (cdr project))))
                    (reverse projects))
            (reverse loose))))

(defun my/since (time)
  "Return how long ago TIME was, as a few characters."
  (let ((seconds (- (float-time) time)))
    (cond ((< seconds 60) "now")
          ((< seconds 3600) (format "%dm" (floor seconds 60)))
          ((< seconds 86400) (format "%dh" (floor seconds 3600)))
          (t (format "%dd" (floor seconds 86400))))))

(defun my/sidebar-row (buffer)
  "Portal's row for BUFFER, with the time since its program's report."
  (let ((row (portal-terminal-sidebar-default-row buffer))
        (time (plist-get (plist-get (portal-terminal-metadata buffer) :status) :time)))
    (if time (plist-put row :note (my/since time)) row)))

(setq portal-terminal-sidebar-entries-function #'my/sidebar-by-project
      portal-terminal-sidebar-row-function #'my/sidebar-row)
;; The time changes while nothing else does.
(run-at-time 60 60 #'portal-terminal-sidebar-refresh)
```

### Consult and Embark

Loading `portal.el` and Consult, in either order, enables
`portal-terminal-consult-mode` without configuration. `consult-buffer` accepts
`t SPC` for Portal-only terminals; pickers use Consult with your completion UI.
Portal never requires Consult. When a terminal picker opens before anything
has loaded Consult, and Consult is installed, the picker loads it, so the first
picker after startup already previews, even when your config loads Consult
lazily. Vertico, Orderless and Marginalia use ordinary completion.

Opt out with `portal-terminal-consult-auto-enable` set to nil before loading
Portal and Consult: pickers then never load Consult either. Or disable active
integration with `M-x portal-terminal-consult-mode`; it stays off.

Enable the optional Embark adapter and project picker binding in your config:

```elisp
(with-eval-after-load 'embark
  (require 'portal-terminal-embark)
  (portal-terminal-embark-mode))
(keymap-set project-prefix-map "t" #'portal-terminal-choose-project) ; C-x p t
```

`portal-terminal-consult-mode` adds Consult preview and narrowing to pickers:
`t` for terminals, `w` for the blocks that wait for you, `n` for New.
`consult-buffer` and `consult-project-buffer` add a Terminal group, hidden until
narrowing with `t` (`t SPC`, or `consult-narrow-key` then `t`). It contains all
terminals or those assigned to Consult's project; the default list still shows
each once as a buffer. `consult-buffer` adds a Waiting group too, hidden until
narrowing with `w`: the Rex blocks that wait for you, longest waiting first,
so "who needs me" is `w SPC`. In a picker, `w` keeps those of the terminals
it lists.

`M-.` previews the terminal at point in the originating window, or the editing
window behind a quick panel. The live view moves there, even across frames,
and returns on moving on/cancelling; only acceptance counts as selection.
Programs see the preview window's size, so preview waits for `M-.` by default.
Previews never take focus: typing stays in the minibuffer. Quick terminals are
not previewed. To preview on movement or change narrowing keys:

```elisp
(consult-customize portal-terminal-consult-source portal-terminal-consult-project-source
                   :preview-key '(:debounce 0.3 any) :narrow ?T)
```

The Waiting group is `portal-terminal-consult-waiting-source`, customized the
same way.

`consult-buffer`'s Buffer group previews terminals like other buffers, using
`consult-preview-key`. Marginalia replaces Portal's annotations in Consult's
groups, the program's message among them, with buffer mode/directory
annotations; the status column is part of the candidate and stays.

`portal-terminal-embark-mode` keeps terminal candidates as buffers: Embark buffer
actions work; `E` exports to Ibuffer. Live-terminal targets in any prompt,
Ibuffer or Embark Collect also get these actions; other buffers retain Embark's
buffer map:

| Key | Action |
| --- | --- |
| `RET` | Select it where terminals of its kind show |
| `r` | Rename it |
| `d` | Open Dired in its directory |
| `c` | Start another shell in its directory: a new shell, not a copy |
| `W` | Copy its directory |
| `p` | Assign it to another project, or with `C-u` to none |
| `k` | End it, asking as killing it asks |

Actions target sessions even after same-prompt renames. Candidates mixed with
New export to Embark Collect, like mixed Consult lists; narrow with `t` for Ibuffer.

Projectile users set both project functions. `consult-project-function` takes
MAY-PROMPT; the old `consult-project-root-function` no longer exists.

```elisp
(setq portal-project-function #'projectile-project-root
      consult-project-function (lambda (_may-prompt) (projectile-project-root)))
```

With terminal focus, Command bindings reach Emacs, including in quick terminals:

```elisp
(keymap-global-set "s-b" #'consult-buffer)
(keymap-global-set "s-t" #'portal-terminal-choose-project)
```

Minibuffer closure focuses the chosen terminal; cancellation refocuses the
originating terminal.

Adapters are tested with GNU ELPA Consult 3.10, Embark 1.2, Vertico 2.15,
Orderless 1.8, and MELPA Consult 20260829.1558 and Embark 20260610.302. Internal
APIs—Consult's `consult--multi` and `consult--buffer-preview` source helpers and
Embark's `embark--targets`—are confined to `portal-terminal-consult.el` and
`portal-terminal-embark.el`.

`ctest --test-dir build -R terminal-choose` checks pickers using Emacs completion
and the fake native module: recent-use order, cycling in the order made, assigned
projects, `M-a`, New, quick panels, closed terminals and kill confirmation, and
the status column, its order and its filtering.
`-R 'terminal-(consult|embark)'` checks adapters against the releases above,
downloaded to `build/elpa` and hash-verified by CMake. A keyboard macro types into
a real minibuffer, exercising Consult narrowing/preview/lookup and Embark targets,
actions and Ibuffer export as in normal use.

## Appearance and native bindings

Configure in Lisp after loading `portal.el` (changes apply to running terminals):

```elisp
(setq portal-terminal-theme '("Catppuccin Latte" . "Catppuccin Mocha")) ; light, dark
(setq portal-terminal-theme "Dracula") ; the same in light and dark
(setq portal-terminal-theme nil)       ; Alabaster in light, Afterglow in dark
```

`portal-terminal-theme` takes an exact, case-sensitive name from
`(portal-terminal-themes)`, or a pair of them, light first, set through
`setq` or Customize, even before loading Portal in your init file. A pair
shows its first theme while a terminal's appearance is light and its second
while it is dark, and switches by itself when the appearance changes, as
Ghostty's own `theme = light:...,dark:...` does. `nil` does the same with
Alabaster and Afterglow. A single name stays fixed in both. Changes recolor
running terminals, including hidden ones, and apply to new ones without
restarting shells; an unknown name, in a pair too, is refused, naming it,
before any terminal changes.

A terminal's appearance is the system's. On macOS it is that of the Emacs
frame showing the terminal, which is the system's unless the frame sets
`ns-appearance`. On Linux it is the
desktop's light or dark preference, which the XDG desktop portal says.
A Rex block's view follows the same theme, its pane beside the grid too.

In a frame that is itself see-through, such as one with a frosted
background, terminals can be see-through too:

```elisp
(setq portal-terminal-opacity 0.85) ; from 0 to 1; the default, 1, is opaque
```

Below 1, every terminal draws its theme's background at that opacity, so
the frame shows through it. Its text, cursor and selection stay solid,
and so do cells a program gives a background of its own: a colored
`ls`, a status line, and a full-screen program that paints its whole
screen, such as vim with a color scheme or htop. That is Ghostty's rule
for `background-opacity`, and Portal keeps it. A
[Rex block](rex.md) held smaller than its pane is glass across the pane,
with no seam around its grid. Changes apply to running terminals, hidden
ones included, and to new ones, and outlast theme and text size changes.

The text Emacs keeps in a view's buffer, the placard that says where the
view is, is hidden in the pane that has the view, so it never shows
through; other panes showing the buffer still show it.

## A still under the placard

A buffer's view is in one pane. Every other pane showing the buffer shows
the placard, two lines that say where the view is, and under them a
dimmed picture of the view: a still. It tells the panes of several
terminals or pages apart at a glance, and it is a picture only. It does
not follow the view: a terminal that prints more, or a video that plays,
leaves it as it was.

Portal takes the still at three moments and at no other, never on a timer:

- when a pane that shows the placard appears, as after a split;
- when the view moves to another pane, as `RET` or a click on the placard
  moves it;
- when the view's page finishes a load, for a page or a Markdown preview. A
  page that is still loading has no still until then. A drawing's page has
  finished loading before it has the drawing, so its still is taken when
  the drawing is on the canvas.

Each pane fits the still to itself: no larger than the view was, and no
larger than the room under the placard, with its proportions kept. A pane
that changes size fits the same picture again; one too short for a line
of it shows the placard alone. A drawing's buffer holds the drawing's
JSON, not a placard, so its still shows above that text, at the buffer's
start, where the pane goes when its still first shows.

The picture is drawn at a little under half strength over the frame's
background color, as it was when the still was taken, so it does not read
as the view itself, nor a terminal's as one that hangs. The view's own
pane has no still. Set `portal-view-stills` to nil for the placard alone:

```elisp
(setopt portal-view-stills nil)
```

Portal takes stills on macOS. On Linux those panes show the placard
alone.

In an ordinary, opaque frame the terminal shows Emacs's own background
through itself instead, tinting it. So set the opacity where the frame
becomes see-through, and back to 1 where it stops. With the frost
package, for example, whose global `frost-mode` makes the frame frosted:

```elisp
(add-hook 'frost-mode-hook
          (lambda () (setq portal-terminal-opacity (if frost-mode 0.85 1))))
```

Portal does not ask whether a frame is see-through: the setting is the
whole of it.

A terminal's text is the size of Emacs text: the height of the `default`
face in the frame that shows it, times its buffer's text scale. Portal has
no size setting of its own. Whatever changes the base font changes the
terminals with it, reflowing their grids without restarting shells:
`global-text-scale-adjust` (`C-x C-M-=`, `C-x C-M--`, `C-x C-M-0`) for every
frame, `set-face-attribute` on one frame, `set-frame-font`, or a theme. A
terminal in a frame with a larger font is larger, and one shown in another
frame takes that frame's size. `text-scale-adjust` zooms one terminal, as it
zooms any buffer: `C-x C-=`, `C-x C--` and `C-x C-0`, or Command-=, Command--
and Command-0, which reach Emacs from inside Ghostty too
([keys](keyboard.md#terminal-commands)). The mode line shows the usual text
scale lighter, such as `+1`. Sizes may be fractional, and a terminal shows
nothing smaller than 6 points or larger than 72. A hidden terminal takes its
size when it is shown again.

To keep terminals a step smaller than the rest of Emacs text, zoom each
new one out:

```elisp
(add-hook 'portal-terminal-mode-hook (lambda () (text-scale-set -1)))
```

Command chords run in the terminal buffer using its keymaps. Minibuffer
interaction finishes before focus returns to the selected terminal. Ordinary
buffer selection leaves Emacs in control. Custom commands can call
`portal-terminal-unfocus` to stay in Emacs even with a terminal selected;
errors also leave focus in Emacs.

`portal-terminal-native-map` adds opt-in standalone/nested shortcuts to all
terminals, claiming otherwise program-bound chords such as Control;
`portal-terminal-quick-native-map` overlays it for quick terminals. Make live
changes with `portal-terminal-bind-key` / `portal-terminal-unbind-key`, or call
`portal-terminal-refresh-bindings` after direct edits. Maps start empty with no
global shortcuts. First chords are one modified ASCII key in `kbd` notation:
Meta means Option, Super means Command. Remaining keys use normal Emacs notation.

The C core catches Command and registered first chords, notifying Emacs through
the pipe shared by every Portal view
([details](terminal-input-bridge.md#the-notification-pipe)). It holds fast follow-up
keys until Lisp can read the keymap and run the command. Ordinary I/O stays
native, without polling timers or Lisp terminal redraws.

The terminal uses the pinned [GhosttyTerminal Swift wrapper](https://github.com/Lakr233/libghostty-spm/tree/2.2.2026110702)
and its Ghostty build, with Portal's
[patches](../CONTRIBUTING.md#the-ghostty-dependency). Release 2.2.2026110702 ships Ghostty
[`042b16b`](https://github.com/ghostty-org/ghostty/commit/042b16b6146ada29877dfeeea9f286889e4adeb1)
of 2026-11-01. The Rex server the [test VM](test-vm.md) pins,
0.1.0-preview.14, carries Ghostty `5813c9461` of 2026-11-06, 169 commits
later, so a terminal the server runs can use sequences Portal's copy does not
know yet; `scripts/ghostty-version.py` reports
[how far apart they are](rex.md#ghostty-versions). Themes come from the wrapper's bundled catalog;
standalone Ghostty preferences are not loaded.
Ghostty app-level window/tab commands are unimplemented; its Command bindings
never apply, since the core routes them to Portal shortcuts or Emacs. The buffer
holds instructions. [Keyboard copy](#search-and-keyboard-copy)
addresses cells and searches Ghostty directly. Arbitrary Emacs text commands
still operate on the instructions. Native input/presentation still shares Emacs's main thread:
latency parity during GC or long-running Lisp is not guaranteed.

`(portal--inspect (portal-view-target))` reports actual native surface, grid,
bounds, focus and title for the selected terminal. `(portal--terminal-text TARGET)`
selects and returns all native scrollback text, leaving selection active.
Neither is normally polled. Restart Emacs after rebuilding a loaded module.

## On Linux

In an Emacs built with pgtk, on Wayland, a terminal is the same Ghostty,
built by Portal from source with its own patches
([Ghostty on Linux](../CONTRIBUTING.md#ghostty-on-linux)), and drawn on a
surface of its own over the pane ([how](architecture.md#terminals-on-linux)).
What differs from macOS:

- **Keys.** Copy and paste are Control-Shift-C and
  Control-Shift-V, as in other Linux terminals, and Control-Insert and
  Shift-Insert, as in Emacs; Ghostty's other Linux key bindings are off, so
  other Alt and Control chords reach the shell except `M-x` (Alt-X), which goes
  to Emacs. Super chords go to Emacs, as
  Command chords do on macOS. Shift-Insert pastes the clipboard, as Emacs's
  `yank` does, not the primary selection; a middle click pastes that. Where
  the desktop takes Super-C and Super-V for itself, as Omarchy's universal
  copy and paste do, have it send Emacs Control-Insert and Shift-Insert:
  they copy and paste whatever Emacs's pane shows, a terminal or a buffer.
- **Themes** are the catalog of the Ghostty Portal builds, with the same
  names. Without `portal-terminal-theme`, a terminal is Alabaster or
  Afterglow as the desktop prefers light or dark, which the XDG desktop
  portal says, and changes with it; with a pair, its light or its dark
  theme the same way. Portal picks the name itself, not Ghostty's
  `light:...,dark:...`, which would reread the configuration without the
  command and directory the terminal was made with.
- **The clipboard** is the desktop's, and selecting text copies it to the
  primary selection. A paste that Ghostty would ask about, such as text with
  a newline in it, goes ahead: you asked for it. A program asking to read
  the clipboard is refused, since there is nobody to ask.
- **Commands that end** are not reported yet:
  [`portal-terminal-command-functions`](#when-a-command-ends) never runs.
- **Rex blocks** show their screens as on macOS
  ([the Rex guide](rex.md#on-linux)). Portal feeds a block's terminal on a
  thread of its own, where on macOS the Ghostty wrapper does, and a block
  that another client sizes is drawn from the pane's bottom-left corner,
  and any other from its top-left, over the theme's background at the
  terminal's opacity, as there.
