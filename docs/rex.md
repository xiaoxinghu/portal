# Connect to a Rex server

[Documentation index](README.md) · [Build and run](../README.md#build-and-run)

[Rex](https://www.superlogical.com/rex/docs) is a terminal multiplexer: its
server runs your terminals' programs, so they outlive the applications that
show them. Portal is becoming a client of that server. Today it can connect to
one, give each of its blocks a buffer that follows the server and shows the
block's screen, a terminal you type in with its title, directory and
program, know what the program in each block says it is doing, such as an
agent waiting for you, make, rename and destroy sessions, start new terminals in them, end
a block by killing its buffer, put blocks back in their windows after Emacs
restarts, and call its methods and receive its events from Lisp; see
[what is not built](#what-is-not-built).

Rex is optional. Portal's own [terminals](terminals.md) run their shells
themselves and need no Rex installed.

- [Connect and disconnect](#connect-and-disconnect)
- [A buffer for every block](#a-buffer-for-every-block)
- [A block's screen](#a-blocks-screen)
- [Sessions and new terminals](#sessions-and-new-terminals)
- [End a block](#end-a-block)
- [A block's details](#a-blocks-details)
- [What a block's program is doing](#what-a-blocks-program-is-doing)
- [Portal's terminal commands](#portals-terminal-commands)
- [Restore the arrangement](#restore-the-arrangement)
- [Appearance](#appearance)
- [Call the server](#call-the-server)
- [Receive events](#receive-events)
- [What to build on](#what-to-build-on)
- [When a connection is lost](#when-a-connection-is-lost)
- [Ghostty versions](#ghostty-versions)
- [On Linux](#on-linux)
- [What is not built](#what-is-not-built)

For the words used here, see [the domain vocabulary](../CONTEXT.md#rex); for
where the code sits, [Rex connections](architecture.md#rex-connections).

## Connect and disconnect

`M-x portal-rex-connect` connects to the Rex server on this machine, through
its Unix socket. On macOS that is
`~/Library/Application Support/rex/server.sock`, where Rex's Mac application
starts its server; on Linux, `$XDG_RUNTIME_DIR/rex/server.sock`, where
[systemd listens for it](#on-linux). Set `portal-rex-socket` if yours
listens elsewhere. With a prefix argument the command reads a socket's path
instead, and from Lisp it takes one:

```elisp
(portal-rex-connect)                        ; this machine's server
(portal-rex-connect "~/elsewhere/server.sock")
```

It returns the connection once the server has taken it, and says why when it
cannot: no socket at that path, nothing listening on it, a server that is not
Rex's, or one that does not answer within `portal-rex-timeout` seconds
(default 5). Emacs can be connected to several servers at once, each with its
own connection. Connecting again to a server Emacs is connected to returns
the connection it has. `(portal-rex-connections)` lists them.

`M-x portal-rex-disconnect` ends a connection, asking which when there are
several, a [lost](#when-a-connection-is-lost) one among them. Disconnecting,
like quitting Emacs, kills the buffers of that server's blocks at once and
ends nothing on the server: its sessions and blocks carry on.

Portal speaks one revision of Rex's API, 12, and tells the server so. A newer
server translates to and from it, so updating Rex needs no change in Portal.
`(portal-rex-connection-welcome CONNECTION)` holds the server's welcome.

## A buffer for every block

While Emacs is connected to a server, each block on it has exactly one
buffer, and each such buffer has one block. Connecting makes them, for the
blocks of every session, detached blocks and those made by other clients
included. Portal keeps no list of its own: `C-x b` and Ibuffer are the list.

A buffer is named `*rex: SESSION/BLOCK*` from the two labels, such as
`*rex: work/api*`. Two blocks with the same labels are told apart as Emacs
tells any two buffers apart, `*rex: work/shell*` and `*rex: work/shell*<2>`.

The buffers follow the server, with Emacs idle:

| On the server | In Emacs |
| --- | --- |
| A block is made, in Rex's app, by `rex run` or by any other client | It gets a buffer. |
| A block closes, or its program ends | Its buffer is killed. |
| A session is destroyed | Its blocks' buffers are killed. |
| A block or a session is relabelled | The buffers it names are renamed. |
| Emacs disconnects, or the server refuses it for good | That server's buffers are killed. |
| The connection is lost | The buffers stay, marked, until it is back, then match the server again: see [When a connection is lost](#when-a-connection-is-lost). |

These kills never ask, and none of them ends anything on the server.

A buffer is in `portal-terminal-mode`, the mode of Portal's
[terminals](terminals.md). Until a window shows it, it has no terminal view
and its text says which block it is; once one does, it shows
[the block's screen](#a-blocks-screen).

Killing one of these buffers yourself ends its block, asking first while
the block may be busy: see [End a block](#end-a-block). To put a terminal
out of the way and keep it running, bury its buffer instead.

Two things to know about names:

- The server does not say when a detached block is relabelled. Its buffer
  takes the new name at the next change to its session that the server
  does report, such as a block made or a window changed.
- A name you give one of these buffers with `rename-buffer` lasts until its
  block or session is next relabelled; `portal-terminal-rename` relabels the
  block instead, as [below](#sessions-and-new-terminals).

### What a buffer knows

Each buffer holds three buffer-local variables, which no change of major
mode clears:

| Variable | Holds |
| --- | --- |
| `portal-rex-block-connection` | The connection to the block's server. It is nil in every other buffer. |
| `portal-rex-block-id` | The block's ID, such as `"block:01a1…"`, which never changes and is never reused. |
| `portal-rex-session-id` | The ID of the session that currently holds the block. |
| `portal-rex-block-directory` | The block's directory on its server's machine, as [its details](#a-blocks-details) give it, or nil until the server has said where the block is, shown or not. |

A session is an attribute of a buffer, as a directory is: it has no buffer of
its own, and every grouping is yours to build from these.
`(portal-rex-session-label BUFFER)` returns what the buffer's session is
called now, or nil for a buffer that is no block's.
`(portal-rex-buffers CONNECTION SESSION-ID)` returns the buffers of a
session's blocks, of a whole server's without the session, and of every
connected server's without either.
`(portal-rex-block-buffer CONNECTION BLOCK-ID)` returns one block's buffer.

`(portal-rex-connection-sessions CONNECTION)` holds the server's sessions as
`session.list` returns them, a vector of plists with `:session_id` and
`:label`, in the server's order. The server's events keep it current. Two
sessions may have the same label.

### Ibuffer

In Ibuffer, `M-x ibuffer-filter-by-portal-rex-session` limits the list to
the blocks of the sessions with one label, completing over the connected
servers' sessions. The filter is `portal-rex-session`, for a saved filter
or a filter group:

```elisp
(setq ibuffer-saved-filter-groups
      '(("default"
         ("work" (portal-rex-session . "work"))
         ("play" (portal-rex-session . "play")))))
```

It goes by what a session is called now, so a renamed session's buffers
move with its label. Portal groups nothing else.

## A block's screen

The first time a window shows a block's buffer, the buffer gets a
terminal view, as one of Portal's [terminals](terminals.md) has, and the
view shows the block's screen: what it shows on the server, with its
history above it. Typing in the view types into the block's program,
which runs on the server, so a shell, vim or an agent behaves as in any
terminal. The view is an ordinary terminal view in every other way: it
stays in its pane, takes the keyboard with RET or a click, follows the
frame's text size and [`portal-terminal-theme`](#appearance), and other
panes showing the buffer show where it is.

From then on the view keeps up with the block while Emacs is connected,
whether a window shows the buffer or not, so a buffer you bury and show
again shows the screen as it is now, at once.

`C-c C-k` closes the view and leaves the block running; the view opens
again, with a fresh screen, the next time a window starts to show the
buffer. Killing the buffer closes it too.

### Size

A block has one size, that of the Rex client last used with it, and the
other clients draw it at that size as well as they can. Emacs uses a block
when you select the pane that shows it, come back to Emacs with that pane
selected, or type into it, and the block then takes the pane's size;
leaving the pane, burying the buffer or switching to another app gives
nothing up, so the block keeps Emacs's size until another client is used.
A block another client sizes is drawn at that size from the pane's
bottom-left corner, never scaled: clipped at the top and the right where it
is larger than the pane, with the terminal's background above it and to
its right where it is smaller, so a shell's prompt stays in view. A block
Emacs sizes, or that no client does, is drawn from the pane's top-left
corner, as a terminal of Portal's own is, so a pane that grows or shrinks
from below uncovers or covers its last lines and its top stays put.

A new size of the pane goes to the server once it has stayed the same for
an eighth of a second: dragging a frame's edge resizes the block once,
when you stop, and a pane that comes back to the block's size before then
sends nothing. The minibuffer, while it is open over the bottom of a
block's pane, sends nothing either: it covers the block's last lines, and
once it closes, the pane is the block's size again. Only if the pane is
another size then, as after a command that split it, or the frame or the
windows change meanwhile, or you select the pane with the minibuffer
still open, does the new size go. When the block takes a new size, its
pane keeps showing the screen it had until the program has redrawn for
the new one, a third of a second at most, so nothing half drawn shows on
the way.

While another client sizes a block, its buffer's mode line says so after
the mode's name: `:sized by Rex.app`, by the name that client gives
itself, or `:sized elsewhere` when the server cannot say, as for a client
that has gone. The mouse over the mark shows the size. Selecting the pane
takes the block back, and the mark goes.

A pane that shows a block without being in use only asks for it: the
block is Emacs's if no other client has it, and stays another's
otherwise. So blocks in several panes keep Rex's app's sizes while you
work there, and a narrower or wider pane is drawn without resizing
anything. Emacs still sends the server each new size of the pane, which
the server keeps and applies the moment Emacs takes the block. Hiding a
block's view, or burying its buffer, never gives the block up: the server
passes a block whose client goes away to the client that claimed it last.

### What the first paint loses

The server sends a block's screen as the escape sequences that redraw it:
text, history, colours, styles, hyperlinks and the modes a program set,
such as mouse reporting or the keyboard protocol. Lines the terminal
wrapped come as the program wrote them, so they wrap again at the next
size as they do on the server. Portal leaves out the
server's palette, as [Appearance](#appearance) says. Three more things do
not come through:

- **The cursor's shape.** A program that set a bar or an underline cursor
  shows a block until it sets it again.
- **The primary screen under an alternate one.** Shown while a full-screen
  program such as vim runs, the screen is vim's; when vim exits, the shell's
  screen and history are blank in Emacs, though not on the server.
- **What a program prints while the view opens.** The screen is taken a
  moment after the block's output starts to arrive, so output in between is
  drawn twice; a program that moves its cursor relative to where it is,
  such as a shell redrawing its prompt, can then draw over a line. Emacs
  waits for the pane's size to settle before it starts, which avoids the
  common case, a program redrawing for a new size.

Each happens only when a view opens on a block, once per block while Emacs
stays connected.

### Typing, focus and queries

Keys, mouse clicks and pastes are encoded by the view as for any terminal,
and typed into the block in order. A click past column 95 in a program
using the oldest mouse protocol (X10, without SGR) reaches the program
wrong, as that protocol writes such a column as a byte the server's API
cannot carry; programs using SGR mouse reporting, as most do, are not
affected.

The server's terminal answers a program's queries, such as which terminal
it is or where the cursor is, so the view answers none of them: a program
gets one answer, the server's. Likewise, whether the view has the keyboard
goes to the server, which reports focus to a program that asked, and the
view's own focus, size and colour-scheme reports are dropped.

### A program that floods

A program that writes faster than the view can draw, such as `yes` or a
build that prints megabytes, does not slow Emacs down, whether its buffer is
shown or buried. Emacs reads the block's output only as fast as the view
takes it in: while the view has more than half a megabyte waiting to be
drawn, Emacs stops reading, and the server holds the rest. Typing, `C-c`
among it, reaches the block at once all the while. Emacs's memory stays
bounded however long the program runs.

A server holds only so much for a client that reads slowly. When it can
hold no more, it asks for a new stream; Emacs paints the block's screen
afresh, as at first show, and carries on from there. What scrolled past
meanwhile is in the block's history on the server, as the paint has it.

### When a stream drops

A block's output comes on a stream of its own, beside the connection that
carries everything else. When that stream drops, Emacs opens it again at
once and the server carries on from the first byte Emacs did not have, so
nothing is lost or drawn twice. When the server cannot do that, because it
could not keep the output or asks for a new stream, Emacs paints the
screen afresh instead, as at first show. Either way nothing needs a
command, and the view stays as it is meanwhile.

### When it goes wrong

A block whose screen cannot be shown, because the server refused part of
it, loses its view, and its buffer says why; showing the buffer again tries
again. So does a block whose stream keeps ending before it shows anything,
after three tries. A block whose stream ends for good, as when the server
fails it, keeps its last screen, and Emacs says so in the echo area; from
then on nothing typed there reaches the block, so a screen that no longer
changes never runs a command unseen.

## Sessions and new terminals

Portal gives the commands, and decides nothing about what a session is for:
one user option says which session a new terminal joins, and your
configuration can map sessions to projects, or to anything else.

| Command | Does |
| --- | --- |
| `portal-rex-new-terminal` | Starts a shell in a new terminal, in the directory of the current buffer, and shows its buffer in the selected window. The session is the one `portal-rex-session-function` returns. |
| `portal-rex-session-create` | Makes an empty session, reading its label; an empty label lets the server choose one, such as `quiet-meadow`. |
| `portal-rex-session-rename` | Gives a session a new label; its buffers are renamed. |
| `portal-rex-session-destroy` | Destroys a session, after asking, with how many blocks will end. Every program in it ends, as when a terminal window closes, and its buffers are killed. |
| `portal-terminal-rename` | In a block's buffer, gives the block a new label. |

A command works on the server of the current buffer's block, or on the only
server Emacs is connected to, and asks which when there are several. The
session commands read the session, the current buffer's being the default.
Each command returns once the server has made the change and Emacs has
followed it: a new session is among the connection's sessions, a new
terminal has its buffer, a renamed block's buffer has its new name.

A new terminal gets a window of its own in its session, a tab in Rex's app,
without becoming the session's active one, so starting terminals from Emacs
does not change the tab another client is looking at. Its buffer comes as
any new block's does, and its `default-directory` is the directory it
started in. When the server refuses, such as when the session has as many
windows as it allows, the command says so in the server's words, and nothing
is made.

A block's label is its buffer's name: renaming a block's buffer with
`portal-terminal-rename` relabels the block, on the server, and the buffer
takes the name `*rex: SESSION/LABEL*`. A name given with `rename-buffer`
instead lasts only until a label next changes. An empty label gives a block
a default made from its ID, and a session back the label the server chose
when it made it.

`M-x portal-rex-move-block` in a block's buffer, or `m` on its sidebar row,
asks which other session on the same server should hold it. The program,
scrollback and Emacs buffer stay; a displayed terminal reconnects through
the new session. Rex transfers **windows**, so the command checks that the
block has a window of its own (the default for terminals Portal starts).
It refuses a detached block or a shared window rather than transferring
its neighbours. Rex checks and transfers in separate calls, so don't split
that window from another client during the move. A running program keeps
the `REX_SESSION` it started with.

This command alone needs a CLI and server supporting
`session.transfer_window` (API revision 22 or later). Portal looks for `rex`
on Emacs's `exec-path`, then on macOS in the server bundle installed by
Rex or in `/Applications/Rex Server.app`. For another installation, set
`portal-rex-executable` to its full path. Portal uses the CLI for the move
because its persistent connection speaks revision 12.

From Lisp, the commands take the connection, nil for the only one, and the
session's ID, and return what they made:

```elisp
(let ((session (portal-rex-session-create nil "work")))
  (portal-rex-new-terminal nil session "~/src/api/")    ; ⇒ its buffer
  (portal-rex-session-rename nil session "api")
  (portal-rex-session-destroy nil session))              ; asks nothing
```

`(portal-rex-find-session CONNECTION LABEL)` returns the ID of the first
session with that label, or nil. Two sessions may share a label.

### Start a program

`(portal-rex-start CONNECTION SESSION-ID DIRECTORY PROGRAM ARGUMENTS LABEL)`
starts a program in a new block and returns the block's buffer, which no
window shows: it changes no window, so the caller shows the buffer where it
wants it, or leaves the program to run unseen, listed in the
[sidebar](terminals.md#the-sidebar) and the pickers like any block.
`portal-rex-new-terminal` is this, without a program, and showing the buffer.

```elisp
(portal-rex-start nil session "~/src/api/" "tail" '("-f" "log/dev.log") "logs")
;; ⇒ #<buffer *rex: work/logs*>
```

PROGRAM, ARGUMENTS and LABEL are optional. Without PROGRAM the block runs
your shell. ARGUMENTS are strings that reach the program unchanged, with no
shell quoting to do. The server runs the program through your login shell,
so it is found on the `PATH` your shell's startup files set, and a missing
program is reported inside the terminal. LABEL labels the block, and so
names its buffer; without it the server chooses a label. The buffer is in
DIRECTORY and belongs to its project, as a terminal started there does.

The function decides nothing else: which session, which program and what to
do with the buffer are the caller's. A command that reads a line and starts a
program on it in the project's session is a few lines of configuration:

```elisp
(defun my-run-in-block (command)
  "Run COMMAND, a program and its arguments, in a block of the project's session."
  (interactive "sRun in a block: ")
  (let* ((words (split-string-and-unquote command))
         (root (project-root (project-current t)))
         (name (project-name (project-current)))
         (session (or (portal-rex-find-session nil name)
                      (portal-rex-session-create nil name))))
    (portal-rex-start nil session root (car words) (cdr words) (car words))))
```

For what `portal-rex-start` does not take, such as a block beside another
or a terminal with text typed into it as it starts, call the server's
`session.new_window` or `session.new_split` yourself, as
[below](#call-the-server): the block's buffer comes a moment after the call
returns, and `portal-rex-sessions-changed-functions` runs when it has.

### Which session a new terminal joins

`portal-rex-session-function` holds a function that is called with the
connection, in the buffer the command started from, and returns the ID of
the session for the new terminal. It may make the session, and may ask.

The default, `portal-rex-session-default`, takes the current buffer's
session when that buffer is a block's, so a terminal started from a terminal
joins its session. Elsewhere it asks, completing over the server's sessions;
a name that no session has makes a session with it. A label that several
sessions share is offered once for each, with its ID.

To give each project a session named after it, made the first time a
terminal starts there, set the option to a function of your own:

<!-- example: rex-project-session -->
```elisp
(defun my-rex-project-session (connection)
  "Return the session named after the current project, making it if missing."
  (if-let* ((project (project-current)))
      (let ((name (project-name project)))
        (or (portal-rex-find-session connection name)
            (portal-rex-session-create connection name)))
    (portal-rex-session-default connection)))

(setq portal-rex-session-function #'my-rex-project-session)
```

A terminal started in a project then joins that project's session, and one
started outside any project asks as the default does. A Rex terminal's
buffer is in the directory it started in, so one started from it joins the
same project's session. Portal's tests run this example as written here.

## End a block

Every block is a buffer, so killing a block's buffer ends the block, with
Rex's `block.close`, as closing its tab in Rex's app would: its program
ends, and its tab goes from the app. There is no "keep it running" answer.
To put a terminal out of the way without ending it, bury its buffer:
`bury-buffer`, `quit-window`, or switch to another. Its block runs on, and
its buffer is there in `C-x b` and Ibuffer.

A kill must not cost a long-running job by accident, so it asks first when
the block may be busy:

| When it is killed, the block | Killing its buffer |
| --- | --- |
| Is at its shell's prompt | Ends it at once, without a question. |
| Runs a program, an editor, an agent, `ssh` or a pager included | Asks first, naming the program: `Rex block work/api is running sleep; end it?` No keeps the buffer and the block. |
| Cannot be told: no answer within a quarter of a second, an error, a block still starting | Asks first, as for a busy one, saying why. |
| Has a program that has exited | Ends it, without a question. |

Portal keeps no record of which blocks are busy: it asks the server at kill
time, with two calls sent together, and waits a quarter of a second at most,
so a server that has stopped answering costs that and a question, never a
hang. A block is idle when its foreground is its own shell (under `login`,
as every shell block on macOS is, its direct child) and the shell's line
editor is reading. Anything deeper, such as a subshell, a nested shell or
a pager under `git`, is busy, and so is a block started with a command
rather than a shell. Two things read as idle that are not quite: a shell
with jobs in the background or stopped, a `^Z`'d editor among them, which
end with the block without a question; and a program reading through the
shell's line editor, such as zsh's `vared`.

`portal-terminal-confirm-kill`, the option of Portal's own terminals, says
when to ask:

| Value | Asks |
| --- | --- |
| `t`, the default | When the block may be busy, as above. |
| `always` | For every block whose program runs, an idle one too: `End Rex block work/api, zsh at its prompt?` |
| `nil` | Never, and the server is not asked whether it is busy. |

The same rule holds however the buffer is killed: `C-x k`, Ibuffer, Embark,
`portal-terminal-kill-pane`, and `portal-terminal-close` (`C-c C-k`), which
in a block's buffer ends the block. `portal-terminal-close-all` ends every
terminal whose view is open, the blocks shown in Emacs among them, and
leaves blocks never shown alone. Killing several at once, as Ibuffer kills
its marked buffers, ends the idle ones and asks about each busy one by
name.

Nothing else ends a block:

- Quitting Emacs and disconnecting kill the buffers and end nothing:
  connect again, and every block has its buffer again. A lost connection
  keeps them, and Emacs connects again by itself.
- The buffers Portal kills because the server says a block closed or a
  session was destroyed ask nothing and call nothing.
- A server that is lost while a kill asks it, or while the question waits
  for you, can be told nothing: the kill only kills the buffer, and says
  the block still runs.
- A kill that runs no question, as when a program binds
  `kill-buffer-query-functions` to nil, cannot know the block is idle, so it
  kills only the buffer and says so; the block gets a buffer again when
  Emacs next connects.

Once the kill goes ahead, the buffer goes at once, and the server is asked
to close the block without Emacs waiting for it. A server that refuses says
why in the echo area, and the block runs on.

## A block's details

A block's buffer knows what its terminal reports, as a local terminal's
buffer does: its title, its directory, the program in its foreground, and
whether that program has exited. `portal-terminal-metadata` returns them,
[choosing a terminal](terminals.md#choosing-terminals) shows them, and the
directory becomes the buffer's `default-directory`, so `C-x C-f`, Dired and
a new terminal start where the block's shell is. They come from the
server, which watches the block's program, not from Emacs:

| Detail | What it is |
| --- | --- |
| `:title` | The title a program set last. |
| `:directory` | The directory the block's program last reported from this machine, as a shell with Ghostty's integration does at each prompt (OSC 7). Until it reports one, the working directory of the program in the foreground, which follows a plain `cd` too. A directory reported from another machine, such as by a shell reached with ssh inside the block, changes nothing. |
| `:program` | The program in the foreground, named as Rex names one: the script an interpreter runs, else the name it was started under, else its executable's, a login shell's without its leading `-`. So it is `zsh`, `vim` or `/opt/tool/cli.js`, not always a path as for a local terminal. |
| `:exited` | Whether the block's program has ended and the block stayed. |

A block whose program ends usually ends with it: `exit` at its shell
closes the block, and Emacs kills its buffer, with nothing shown on the
way. A block made to stay after its program ends, such as one started with
`rex run --keep-open`, keeps its buffer, and its mode line shows
`:exited` a quarter of a second later, as a local terminal's does.

Until a window first shows a block's buffer, Portal knows its directory,
its program and its title, but not its exit: the buffer is listed by its
name, project, directory, title, program and
[status](#what-a-blocks-program-is-doing). The program is what tells an
idle agent, which reports no status, from a shell, the directory is
what places a block among your projects, and the title is what the
[sidebar](terminals.md#the-sidebar) shows for a block nobody named, so
Portal asks each block for all three once it has a buffer, as it asks
its status, without waiting for the answers, and again when a lost
connection comes back; from then on
the server's events keep them current, shown or not. The directory is
found as for a shown block, the last one reported from this machine,
else the foreground's, and becomes the buffer's `default-directory` when
it exists here; until the server has said, a block made elsewhere has
your home as its `default-directory`. Straight after connecting, a block
running Claude Code is `claude` in the chooser and the
[sidebar](terminals.md#the-sidebar), in the directory it was started in.
A server that cannot say leaves any of them unknown until a window shows
the block, and says nothing. When a window first shows the buffer, Portal
asks the block for each of its details once, and follows their changes
from then on, whether a window shows it or not; while it is shown, the
directory, the program and the title are the ones told last, by the
view or by Emacs, which hear of each change from the same events.
Closing the view with `C-c C-k` forgets the exit until the view opens
again; the directory, the program and the title stay.

A block's project is not its directory's. As for any terminal, it is the
project the block was started in from Emacs, or the one
`portal-terminal-set-project` gave it, and moving never changes it; a
block made elsewhere, or found again after Emacs restarts, belongs to no
project until you give it one. A configuration that groups blocks by
where they are can take `portal-project-root` of the `:directory`
`portal-terminal-metadata` gives.

`portal-rex-block-directory` holds the block's directory as a path on its
server's machine. Every server Portal connects to is on this machine, so it
is also the buffer's `default-directory`. Portal never makes a TRAMP
directory of it.

## What a block's program is doing

A program in a block can tell Rex what it is doing: working, with a line
of text; blocked on a question, a permission or a sign-in; done; or
failed. Rex keeps the latest report, and Portal follows it for every
block on the server, shown or not. Claude Code reports this by itself,
with nothing to set up: it is working while a turn runs, its message
naming the tool it is running; blocked while it asks you something;
done when the turn ends; and failed when the API does. An interrupted
turn, or a permission you refused, leaves it with nothing to say.

`(plist-get (portal-terminal-metadata BUFFER) :status)` gives a block's
status, or nil:

| Key | Holds |
| --- | --- |
| `:state` | `blocked`, `error`, `done` or `working`. |
| `:kind` | Why it is blocked, such as `"permission"`, `"question"` or `"auth"`, or nil. |
| `:message` | The program's one line, such as `"approve Bash: git push"`, or nil. |
| `:app` | The program that reported, such as `"claude-code"`, or nil. |
| `:time` | When Emacs heard of the report, as `float-time` gives it. |
| `:waiting` | Non-nil while the block waits for you. |
| `:seen` | Non-nil once its buffer has been used since the report arrived. |

A program may keep several reports at once, as Claude Code keeps one for
each subagent and background shell beside its own: the status is the most
urgent of them, blocked first, then failed, done and working. Their text
is shown as plain text: control characters become spaces, and marks that
reorder text are taken out.

A block *waits* while it is blocked, done or failed: until its program
reports again, working, idle or anything else, or the block ends. The
status is what the program last reported, and looking at a block changes
nothing it is: a finished block waits as a blocked one does, so that the
blocks that wait are the ones you have not finished with. To be done with
one, end it, by killing its buffer as [End a block](#end-a-block) says;
there is no state for a block read and kept. What an agent said is the
agent's to keep: Claude Code reopens a conversation with
`claude --resume`, which [`portal-rex-start`](#start-a-program) can run in
a new block.

A report is *seen* once you have used the block's buffer after it arrived:
once its terminal has been in the selected window of the frame you are
typing in. A report that arrives while you are using the buffer is seen
at once; reports that were there when Emacs connected count as new.
`:seen` is only said: it tells a block that has just finished from one you
have read, and the [pickers](#in-the-terminal-pickers) and the
[sidebar](#in-the-sidebar) dim a finished block's mark once it is seen.
A seen block still waits, is counted and is gone to.

`portal-rex-status-functions` runs whenever a block's status changes,
with its buffer, the old status and the new one, a report becoming seen
included, with `:seen` changed and the rest as it was. Changes come in the
order they happened, and every function
sees one before any sees the next, even when one of them calls
`portal-rex-call` and changes arrive while it waits. Its functions run as
those of [`portal-rex-event-functions`](#receive-events) do, and must not
prompt:

```elisp
(add-hook 'portal-rex-status-functions
          (lambda (_buffer old new)
            (when (and (eq (plist-get new :state) 'blocked)
                       (not (eq (plist-get old :state) 'blocked)))
              (ding t))))
```

Portal asks each block for its reports once it has a buffer, without
waiting for the answers, and again when a lost connection comes back:
the server replays nothing that was reported meanwhile. From then on the
server's events keep them current, a moment after the program reports.
The server forgets a report that has gone stale by itself: a program that
was working or blocked and has exited, or was killed, has none. A done or
failed report stays until the program reports again. A server without
the method gives no block a status, and says nothing.

### In the mode line

A block's own buffer names its program's state in its mode line, after
the mode name and before `:disconnected`, as a terminal says `:exited`:
`:working`, `:blocked`, `:done` or `:failed`, the three that wait in the
`portal-rex-waiting` face, which inherits `warning`. Hovering it shows the
program's message. A done or failed block shows it, seen or not, until its
program reports again. This needs no mode.

`portal-rex-status-mode`, a global minor mode that is off by default,
says how many blocks wait for you, in every window's mode line:

```elisp
(portal-rex-status-mode 1)
```

It adds `Rex 2●` to `global-mode-string` while two blocks wait, and
nothing while none does. Seen blocks are counted: the count comes down as
programs report again and blocks end, and the point is to bring it to
zero. The block in the selected window is not counted: you are looking at
it. The default mode line shows `global-mode-string`,
and so do doom-modeline and the tab bar's `tab-bar-format-global`; Portal
changes none of them. Hovering the count names each waiting block, the
one that has waited longest first, with its state and message, and
clicking it runs [`portal-rex-next-waiting`](#go-to-the-next-one). Every
mode line is redrawn when a block starts or stops waiting, or a waiting
block's buffer is killed, and at no other time: there is no timer.
`(portal-rex-waiting-buffers)` returns the same blocks, as buffers.

### Go to the next one

`M-x portal-rex-next-waiting` takes you to the block that has waited
longest, in the selected window, with the keyboard in its terminal, as
the [pickers](#in-the-terminal-pickers) select one. Run again, it goes to
the next, in the order they began to wait, as `erc-track-switch-buffer`
goes through channels with activity. When no other block waits, it takes
you back to the buffer and window you were in before the first run, and
says so; with nothing waiting at all, it says `No agent is waiting`.

A block you go to is seen and still waits, until its program reports
again or you end it: answer it, start its next turn or kill its buffer.
The next run passes over it to the blocks that began to wait after it, so
a round goes to each block that waits once; it is gone to again in the
next round, once you are back. A round goes on while
the selected window shows the block it went to last; run from anywhere
else, it begins a new one there.

No key is bound. A Command chord reaches Emacs from inside a terminal too,
so it works from the block you have just answered:

```elisp
(keymap-global-set "s-;" #'portal-rex-next-waiting)
```

### In the echo area

The echo area says when a block starts to wait, naming its buffer, and
`*Messages*` keeps the line:

```
portal: *rex: portal/claude* asks: Clean up the task now?
portal: *rex: portal/claude* needs permission: approve Bash: git push
portal: *rex: portal/claude* needs a credential
portal: *rex: portal/claude* is done
portal: *rex: portal/claude* failed: There's an issue with the selected model
```

It says nothing when a block starts working or stops waiting, nor when a
report becomes seen, nor for the block in the selected window. It never interrupts the minibuffer: what
happens while you type there is said once it closes, if the block still
waits. A block is said at most once in 5 seconds: a change sooner than
that is said when they are up, as the block is then. The line is cut to
the frame's width. Set `portal-rex-status-announce` to nil to keep the
echo area quiet; `portal-rex-echo-status` is the function on
`portal-rex-status-functions` that says it.

### In the terminal pickers

The [terminal pickers](terminals.md#choosing-terminals) show each block's
status in a column after its name, with its message beside it, and list
the blocks that wait first, the one that has waited longest at the top.
A done or failed block's mark and word are dimmed, in
`portal-terminal-status-seen`, once it is seen. With Consult, `w` narrows
`consult-buffer` and the pickers to the blocks
that wait.

### In the sidebar

`M-x portal-terminal-sidebar` shows every terminal in a narrow side window,
each session's blocks under its heading, with the same marks, a second line
for a block that is blocked or failed, a finished block's mark dimmed once
it is seen, and rows that keep their places whatever their status: the
[terminal guide](terminals.md#the-sidebar)
describes it. A folded session's heading shows the mark of its most urgent
block.

## Portal's terminal commands

A block's buffer is a terminal to Portal's own terminal commands, from the
moment Emacs connects:

| Command | On a block's buffer |
| --- | --- |
| `portal-terminal-choose`, `portal-terminal-select`, the Consult source | Listed with the other terminals, whether shown yet or not, and annotated with its program. Choosing one shows it, which opens its view; so does previewing one in Consult, which claims the block. |
| `portal-terminal-choose-project` | Lists it when it belongs to the project: a block started with `portal-rex-new-terminal` belongs to the project it started in, and one made elsewhere to none, until `portal-terminal-set-project` assigns it. |
| `portal-terminal-next`, `-previous`, `-select-index` | Go to it in the [sidebar's](terminals.md#the-sidebar) order, shown yet or not: by default each session's blocks, the sessions in the server's order and a session's blocks in the order their buffers were made, then Portal's own terminals in the order they were made. |
| `portal-terminal-last` | Returns to it when it was the terminal used last in the pane. |
| `portal-terminal` | Returns to the first terminal, which may be a block's. |
| `portal-terminal-set-project` | Assigns it to a project, or to none. |
| `portal-terminal-rename` | Relabels the block on its server, and the buffer takes its new name, as [above](#sessions-and-new-terminals). |
| `portal-terminal-new`, `-split-below`, `-split-right`, `portal-terminal-start` | Start one of Portal's own terminals, in the block's directory. `portal-rex-new-terminal` starts a block instead. |
| `portal-terminal-focus` (`RET`) | Gives the view the keyboard, opening it first if a window shows the buffer. |
| `portal-terminal-zoom` | Zooms the pane, as for any buffer. |
| `portal-terminal-close` (`C-c C-k`), `portal-terminal-kill-pane`, `kill-buffer` | End the block, which kills the buffer, asking first while it may be busy, as [above](#end-a-block). |
| `portal-terminal-close-all` | Ends every terminal whose view is open, a block shown in Emacs as `portal-terminal-close` does; blocks never shown are left alone. |
| Embark's terminal actions | Select, rename, set the project and kill as above; Dired and copying the directory need the block's directory, known once the server has said it, shown or not; "another shell" starts one of Portal's own terminals there. |
| `portal-terminal-toggle`, the quick terminal | Never a block's buffer: a project's quick terminal is always one of Portal's own. Toggled from a block's buffer, it goes by the project being edited, as from any other. |

A block reports no command that ends: [`portal-terminal-command-functions`](terminals.md#when-a-command-ends)
runs only for Portal's own terminals. A block's screen is drawn from what
its server sends, and the server sends output again, to a view that opens
and to a stream made anew: marks in it could report commands that ended long
ago.

## Restore the arrangement

Rex keeps the programs, and Emacs keeps the arrangement: which block each
window shows. Emacs's own means save it, bookmarks and the desktop, and
find each block again by its ID, which never changes and is never reused.
Rex's own windows, splits and tabs play no part.

### Bookmarks

`C-x r m` (`bookmark-set`) in a block's buffer makes a bookmark of the
block, called `rex: SESSION/BLOCK` from its labels. It records the block's
server and ID, and the labels only to read. `C-x r b` (`bookmark-jump`)
connects to the server if Emacs is not connected, and shows the block's
buffer. When it cannot, it says why: the block has closed, the server is
not running, or the bookmark names a server on another machine, which
Portal cannot reach yet.

### The desktop

With `desktop-save-mode` on, the desktop saves each block's buffer with the
same record, and restoring it puts every block back in its windows, across
tabs and splits, its program still running. Restoring waits for no server,
so Emacs starts as fast as it does without Rex:

1. While the desktop is read, each block's buffer comes back at once, under
   its old name, as a placeholder that says which block it stands for and
   what it waits for. The windows and tabs show the placeholders.
2. Once Emacs has started, it connects to the servers the placeholders
   name, without waiting for them: their answers arrive as events do,
   between commands.
3. As each block is listed, its placeholder becomes the block's buffer, in
   the windows that show it, which show the block's screen.

Then Emacs says once, in the echo area, what it could not restore:

| When | The placeholder |
| --- | --- |
| The block has closed | Is killed: the block's ID is never used again. |
| The server is not running, or does not answer within `portal-rex-timeout` seconds | Waits, and says why. `M-x portal-rex-connect` restores it once the server is up. |
| The record names a server on another machine | Waits: Portal connects only to the server on this machine. |

A desktop read while Emacs is connected to the server gives the blocks'
buffers themselves. Placeholders are saved as their blocks' buffers are,
so a desktop saved while a server was down still holds its blocks.

A block is to these what a file is: its record is its identity, as a
path is a file's, and its buffer's name is only a name. So what comes back
is what comes back for files:

- A tab or a window configuration that Emacs holds while it runs, in
  `tab-bar-history` or a register, holds the buffer itself. A placeholder
  is the block's buffer once restored, so these keep showing the block.
- Frames, tabs and splits saved in the desktop name their buffers, and a
  block's buffer comes back under the name it was saved with, so they find
  it, as they find a file's. A block relabelled while Emacs was not running
  takes its new name, and a saved window or tab not shown yet loses it, as
  it loses a file renamed meanwhile; the block's buffer is there all the
  same.
- The desktop saves only the buffers that `desktop-buffers-not-to-save`
  lets through. A regexp that leaves out every buffer whose name starts
  with `*` leaves out the blocks' buffers too.
- `desktop-revert` and `desktop-change-dir` kill every buffer first, which
  would [end the blocks](#end-a-block). The blocks' buffers and the
  placeholders are kept instead, by their names, `*rex: …*`, and the desktop
  read after finds them. A block's buffer you renamed by hand is not.

### Connect at startup

Set `portal-rex-connect-at-startup` to connect to this machine's server once
Emacs has started, as a desktop with Rex buffers does whatever it says. It
is off by default. Emacs does not wait for the server here either, and
says once why it could not connect.

### The record

A bookmark and the desktop hold the same alist:

```elisp
((server . "~/Library/Application Support/rex/server.sock")
 (block . "block:01a1…")
 (session . "session:01a1…")
 (block-label . "api")
 (session-label . "work"))
```

`server` is the server's socket, or the label of a host in Rex's host
list once servers on other machines are built. `block` is what finds the
block. The session's ID and the labels name the block in messages and in
a placeholder.

## Appearance

A block's view is drawn with Portal's terminal theme and the frame's text
size, as any terminal view is: `portal-terminal-theme` and
`text-scale-adjust` apply to it, and change it at once.

Portal's theme wins over the server's. The server's first paint carries its
terminal's whole palette, which would give a block Rex's sixteen colours on
Portal's background and text colours, so Portal asks for the paint without
it, and leaves out the default colours the server sends on the stream. What
you see is a block in the same colours as every other terminal in Emacs,
whatever theme Rex's app uses. A palette a program sets while the view is
open still applies; one it set before the view opened is not repainted.

## Call the server

`portal-rex-call` calls one of the server's methods and returns its result:

```elisp
(portal-rex-call nil "session.list")
;; ⇒ (:sessions [(:session_id "session:01a1…" :label "work") …])

(portal-rex-call connection "session.set_label"
                 '(:session_id "session:01a1…" :label "api"))
```

Its first argument is a connection, or nil for the only one. The method's
arguments are a plist, or nil for none; [Rex's reference](https://www.superlogical.com/rex/docs/reference/api)
lists every method with what it takes and returns. JSON crosses as
`json-serialize` and `json-parse-string` have it, with objects as plists: an
array is a vector, and null and false are `:null` and `:false`.

The call waits for the answer, at most `portal-rex-timeout` seconds or the
timeout given as its fourth argument, and Emacs does nothing else meanwhile;
`C-g` ends the wait.
A call that fails signals `portal-rex-error`, whose data is a sentence and the
error as a plist:

| `:code` | What happened |
| --- | --- |
| One of the server's, such as `"method_not_found"`, `"bad_request"` or `"conflict"` | The server refused the call. `:message` and `:status` are the server's. |
| `"portal_timeout"` | No answer came in time. |
| `"portal_disconnected"` | The connection ended or was lost first, or had. |

```elisp
(condition-case failure
    (portal-rex-call nil "no.such_method")
  (portal-rex-error (plist-get (nth 2 failure) :code)))
;; ⇒ "method_not_found"
```

`portal-rex-call-async` takes the same connection, method and arguments, and
a function, and returns at once. The function is called with the result and
nil, or with nil and the error plist. It runs from a process filter, so it
must not prompt.

```elisp
(portal-rex-call-async nil "session.list" nil
                       (lambda (result failure)
                         (message "%S" (or failure (plist-get result :sessions)))))
```

### A block's methods

A block has methods of its own, which the program that made it provides: a
terminal's are named `com.superlogical.terminal.` and a word, and
`(portal-rex-call nil "help.all")` describes them all. One is called like
any method, with the block's session and ID and its own arguments as
`:args`. A block's buffer [holds the first two](#what-a-buffer-knows):

```elisp
(defun my-block-call (buffer method &optional arguments)
  "Call METHOD of the terminal in block BUFFER with ARGUMENTS, a plist."
  (with-current-buffer buffer
    (portal-rex-call portal-rex-block-connection
                     (concat "com.superlogical.terminal." method)
                     (list :session_id portal-rex-session-id
                           :block_id portal-rex-block-id
                           :args arguments))))

(my-block-call buffer "write" '(:data "make test\n"))   ; types into the block
(plist-get (my-block-call buffer "format" '(:format "text" :trim t))
           :content)                                    ; ⇒ its screen and scrollback
```

`write` types text as if you had typed it, shown or not, and `format` returns
what the terminal holds. These are the server's, so they work on a block no
window has ever shown. Portal's [own terminals](terminals.md) have no such
calls: a terminal to script is a block.

## Receive events

A connection receives the events of the server, of its clients and of
every session and block on it: sessions created, renamed and destroyed,
blocks created and closed, windows changing, and what each block reports
about its own terminal, such as `block_event` with `title_changed`,
`size_changed` and the status of its program, whether a window has shown
the block or not. It asks for them with `session.attach_all` and the scope
`all`, which joins no session as a client. With programs busy in several
blocks that is an event every few seconds, and a block being resized, as
by dragging a window in Rex's app, sends one per resize: a function on
the hook must be cheap.
[Rex's event reference](https://www.superlogical.com/rex/docs/reference/events)
lists them.

Each event runs `portal-rex-event-functions` with the connection and the
event as the server sent it, parsed like a result:

```elisp
(add-hook 'portal-rex-event-functions
          (lambda (_connection event)
            (message "Rex: %s" (plist-get (plist-get event :payload) :type))))
```

```elisp
(:type "event" :seq 7
 :payload (:type "session_created"
           :payload (:session (:session_id "session:01a1…" :label "work"))))
```

An event of one session comes wrapped once more, as a `session_event` whose
payload has the `:session_id` and the `:event`. Events of one connection
arrive in order, with `:seq` rising by one, and every function on the hook
sees one event before any sees the next. The functions run from a process
filter, or inside a `portal-rex-call` that was waiting when the event came,
in both cases with quitting inhibited, so they must not prompt. A function
may call `portal-rex-call` itself: it gets its answer, and the events that
arrive while it waits run after it returns; `C-g` cannot cut that wait
short, so give it a short timeout.

Portal has followed an event before the hook runs for it: the connection's
sessions have the change, and a closed block's buffer is gone. A new block's
buffer comes a moment later, as its event carries only the block's ID and
Portal asks the server for the label. The first event the hook sees is the
first change after the sessions the connection started with.

To follow what Emacs holds rather than what the server sends,
`portal-rex-sessions-changed-functions` runs with the connection after its
sessions change, after one of its blocks' buffers is made, renamed or killed,
and after it attaches, on connecting and on coming back from a loss, or ends.
One change of the server's can run it several times, as when a session's
blocks are listed, and it can run while a buffer is being killed: a function
on it should leave its work to a timer, as the
[sidebar](terminals.md#the-sidebar) does.

## What to build on

Portal's commands for blocks are made of a few functions and hooks, and
anything else that works with blocks can be made of the same ones, in your
configuration or a package: a command that starts a program for each task,
a list of your own, a notification. Portal knows nothing of what the
programs in its terminals are for.

| To | Use |
| --- | --- |
| Reach a server | `portal-rex-connect`, `portal-rex-connections`, `portal-rex-live-p` |
| Call it, and hear from it | `portal-rex-call`, `portal-rex-call-async`, `portal-rex-event-functions` |
| Find sessions and blocks | `portal-rex-connection-sessions`, `portal-rex-find-session`, `portal-rex-buffers`, `portal-rex-block-buffer`, `portal-rex-session-label`, and [what a buffer knows](#what-a-buffer-knows) |
| Follow them as they change | `portal-rex-sessions-changed-functions` |
| Change sessions | `portal-rex-session-create`, `portal-rex-session-rename`, `portal-rex-session-destroy` |
| Start a program | `portal-rex-start` |
| Know a terminal | `portal-terminal-buffers`, `portal-terminal-metadata` |
| Read what it shows | `portal-terminal-tail` |
| Know what its program is doing | The metadata's `:status`, `portal-rex-status-functions`, `portal-rex-waiting-buffers` |
| Show one, rename it, end it | `portal-terminal-select`, `portal-terminal-rename` in its buffer, `kill-buffer` |

The rest, the interactive commands, the mode line, the pickers and the
sidebar among them, is made of these, and is there to use or to replace.

## When a connection is lost

A connection is lost when it drops, as when the server stops or restarts,
or the Mac sleeps long enough for the server to stop waiting for it.
Emacs says so once in the echo area, such as "Lost the Rex server at
~/Library/Application Support/rex/server.sock: The connection to the
server was lost; connecting again", and then connects again by itself:
after a fifth of a second, then twice as long after each try that fails,
up to every five seconds, for as long as it takes. Meanwhile:

- Every block's buffer stays, with its view and its last screen, and its
  mode line says `:disconnected`. A block whose stream is still up keeps
  drawing.
- Typing in a block's view goes nowhere, and Emacs says so: nothing typed
  while the server cannot hear it is sent later.
- Calls still waiting fail with `"portal_disconnected"`, as do new ones,
  and the commands that change the server say it is not connected.
  `(portal-rex-connections)` leaves the connection out until it is back;
  `portal-rex-connect` returns it, and `portal-rex-disconnect` ends it,
  which kills its buffers.

Once the server takes the connection back, Emacs makes the buffers match
what the server has, as on first connecting: a block that closed meanwhile
loses its buffer, a new one gets one, and so does every block of a server
that restarted with other sessions or none. One message says what went,
such as "Back on the Rex server at ~/Library/Application
Support/rex/server.sock; its block *rex: work/build* went meanwhile". Then
each view goes on from where it was: a block whose stream dropped resumes
it, and a block the server no longer knows Emacs showed, as after a
restart, is painted afresh.

Emacs comes back as the same client when the server still keeps it, which
it does for a while after a drop, so its blocks stay sized as they were.
After that, or from a server that restarted, it comes back as a new one.

A connection ends for good only when the server refuses the client in a
way that trying again would not change, such as a broken protocol or an
API revision it does not speak, whether while connected or as a try is
answered: then its buffers are killed, Emacs says it has stopped
connecting, and `portal-rex-connect` connects afresh.

## Ghostty versions

A Rex server runs each block's program in a terminal of its own Ghostty.
Portal draws a block's screen by feeding the same output to its own
Ghostty: on macOS the one in the
[libghostty-spm](terminals.md#native-ghostty-terminal) release Portal pins,
on Linux Portal's own build of the Ghostty that `native/ghostty.json` pins,
with the same two patches for a surface fed by its host. The two are seldom the same Ghostty, and nothing checks
them: Portal connects to any server whose API it speaks, whatever its Ghostty.

While they agree on every sequence a program sends, the screens match. When
the server's Ghostty knows a sequence Portal's does not, the screens differ,
silently, until the program draws that part again: a program that inserted a
column with DECIC, say, leaves `ab  cdefgh` on the server and `abcdefgh` in
Emacs. Portal's Ghostty is usually the older, as Rex updates itself and Portal
moves only when its pin does.

To see how far apart they are, run the report from a checkout of Portal:

```sh
scripts/ghostty-version.py
```

It prints Portal's Ghostty, that of the newest release and that of the
installed Rex server, how many of the server's commits each lacks, and whether
a newer release would help. On macOS the releases are libghostty-spm's and the
server is in Rex's bundle; on Linux they are Ghostty's own, Portal's the one
`native/ghostty.json` pins, and the server is `rex` on `PATH`, whose program
names a libghostty-vt release rather than a commit: the report reads the
commit from that release's tag. It is the only check there is;
[Contributing](../CONTRIBUTING.md#the-ghostty-dependency) says how to bump the
pin when it would.

## On Linux

On Linux, in Emacs built with pgtk on Wayland, everything here works as
on macOS: a window shows a block's screen, typed into, at its pane's size
or another client's, from the pane's top-left corner or, for another
client's, its bottom-left, and the rest follows from it, the block's title, directory and program included.
[The terminal guide](terminals.md#on-linux) says what a terminal there
does differently, which a block's does too.

One thing differs with the server, not with Portal. A block whose client
has gone, as one made by `rex new` once the command returns, stays that
client's on Rex 0.1.0 for macOS until another client takes it, so a pane
not in use draws it at that client's size and says `:sized elsewhere`.
The Linux server of November 2026 lets such a block go, and a pane that
shows it, in use or not, takes it at the pane's size.

Rex's package for Linux is one program, `rex`, the server and its command
line, with no application. `systemctl --user enable --now rex.socket` has
systemd listen at `$XDG_RUNTIME_DIR/rex/server.sock`, Portal's default
there, and start the server at the first connection, Emacs's included.
A record in a bookmark or a desktop names its server by that socket's
path, which differs between a Mac and a Linux machine as between any two
machines.

## What is not built

Portal's Rex client is being built in steps. Not built yet:

- Servers on other machines.
