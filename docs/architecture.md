# Implementation and native boundaries

[Documentation index](README.md) · [Build and run](../README.md#build-and-run)

Portal's single native module has C Emacs bindings and a C core over a Swift
macOS backend; a Linux backend, in C, has views, input, terminals with a
local shell and pages. Navigate by boundaries, not separate feature
libraries:

- [`portal-view.el`](../portal-view.el) owns Lisp-side view lifetime, placement and
  notifications; [ADR 0001](adr/0001-one-portal-view-per-buffer.md) and
  [ADR 0002](adr/0002-portal-view-native-seam.md) define one view per buffer and
  the shared lifecycle.
- [`native/Core/include/portal.h`](../native/Core/include/portal.h) is the canonical
  platform interface for ownership, thread rules, primitives and callbacks;
  consult it rather than a copied API inventory.
  [ADR 0003](adr/0003-platform-interface-primitives.md) explains why the core owns
  policy and the platform supplies primitives.
- [`native/Backend.swift`](../native/Backend.swift) implements those primitives;
  [`native/Package.swift`](../native/Package.swift) defines the native library and
  pinned Ghostty dependency.
- [`native/Linux`](../native/Linux) is the same interface for an Emacs built
  with pgtk, on GTK 3 and Wayland, which CMake links with the core into
  `portal.so`, with Portal's own build of Ghostty's library, which it
  starts. [Views on Linux](#views-on-linux) says how a view gets into a
  frame there, [terminals on Linux](#terminals-on-linux) how Ghostty's
  frames reach it, and [pages on Linux](#pages-on-linux) how WPE WebKit's
  do; what it lacks, each operation says as it fails
  ([building on Linux](../CONTRIBUTING.md#building-on-linux)).
- The [input bridge](terminal-input-bridge.md), [hosted-app bridge](editor-bridge.md)
  and [launcher panel](launcher-native-panel.md) explain their protocols and platform-specific hazards.
- [`portal-rex.el`](../portal-rex.el) is Emacs's end of a connection to a Rex
  server; [Rex connections](#rex-connections) says what sits on each side of
  the two native interfaces.

## Shared native host

Each feature exposes its view and keyboard handler through `NativeSurface`.
`NativeHost` knows neither WebKit nor Ghostty: it attaches views to their frames,
remembers the original Emacs responder, and routes keys through one event monitor
to the focused surface or a pending Portal command. Key releases after a focus
change never reach the newly focused feature.

Features own their state and cleanup: closing a web view leaves terminals intact,
and vice versa.

The mouse pointer over a view is the view's, though Emacs keeps one cursor
rectangle over its whole frame, views included. A terminal holds the pointer
Ghostty asks for in a cursor rectangle of its own, which wins over Emacs's.
WebKit sets no pointer while the window applies a cursor rectangle's, so a
surface that says it sets the pointer itself (`setsPointer`, a web page's)
needs the window's rectangles off while the mouse is in it. That switch is
window-wide, so `NativeHost`, one per frame, owns it: a tracking area on each
such surface turns the rectangles off on entering and back on once the mouse
is in none, counting the surfaces it is in. A surface hidden, removed or
moved to another window, as for fullscreen, leaves the count, since no exit
comes then. Each switch has AppKit work the pointer out again, and while the
rectangles are off, `NativeHost` puts back the pointer AppKit resets to the
arrow when Emacs redoes its rectangle. Turning a terminal's rectangle off
would lose its pointer, so a terminal never sets `setsPointer`. A drag keeps
the pointer it started with: the tracking area is not active during one.

## C bindings and platform interface

The C bindings register every Lisp function, convert arguments and results, and
route lifecycle functions to the core's view registry, input to its handoff,
and terminal and web functions to their respective core rules. The core owns Portal's rules; `portal.h` contains only platform
primitives and callbacks into the core
([ADR 0003](adr/0003-platform-interface-primitives.md)). `native/Backend.swift`
implements the macOS primitives. They use plain C types: borrowed UTF-8 arguments
with explicit lengths, `malloc` results freed by the core, and explicit errors
converted to Lisp `error`. Structured results, such as `portal--inspect`'s state,
cross as JSON parsed by the bindings with `json-parse-string`. The bindings
validate argument strings as UTF-8 because Emacs copies unibyte strings' raw
bytes unchanged.

## Notification pipe

The notification pipe was Portal's first core rule, in `native/Core/channel.c`.
`portal--channel` supplies its descriptor; platform code sends records through
the core's `portal_notify`
([details](terminal-input-bridge.md#the-notification-pipe)). The platform supplies
one primitive: a timer calling back into the core. Calls into the core run on the module thread,
never reaching Emacs.

## View identity and failure rules

Terminal and web views run on the shared Portal view lifecycle
([ADR 0002](adr/0002-portal-view-native-seam.md)). `portal-view.el` makes
every native lifecycle call: `portal--open KIND OPTIONS` returns a target such as
`terminal:3` or `web:4`, and a window a page opens arrives with one
([below](#web-navigation-and-bridge)). `portal--place`, `portal--hide`,
`portal--close` and `portal--inspect` take that target.

The C core owns view identity in `native/Core/views.c`. Target IDs are global
across kinds and never reused, even after failed opens: stale targets cannot
reach newer views. The core holds platform views from creation to destruction,
checks their kind for kind-specific operations, and tracks attachment and edges.
The platform supplies six primitives: create a view of a kind, destroy it,
attach it at a rectangle in a frame with a given title, detach it, describe
platform-only facts, such as page title or terminal grid, and take a
[still](#geometry-attachment-and-lifetime) of it. `portal--inspect`
combines that description with the core's `:id`, `:kind`, `:visible` and `:edges`.
Closing removes the target before platform destruction, ensuring exactly one
destruction and preventing intervening platform activity from reaching the view.
The core drops platform records for targets without open views. Failed primitives
change nothing: failed opens register nothing; failed placements, including into
deleted frames, leave the same views open at their previous location for Lisp to
retry placement or close.

## Terminal rules and metadata

The core owns terminal rules in `native/Core/terminals.c`. The platform supplies
terminal and engine primitives to list themes, apply a theme (a light and a
dark name, the same name for a fixed theme, or the default),
set the text size, paste text, press Enter, and read all text.
For keyboard copy, `portal-terminal-copy.el` tracks the point and mark in
cells from the start of retained history. It asks for a cell range, a
highlight, a scroll to a row or by prompts, a search query or a step through
matches. On macOS the highlight is a transparent view over Ghostty and on
Linux it is a Ghostty selection. The terminal stays live. Each motion reads
the current grid dimensions and scroll position through `portal--terminal-grid`,
which leaves pending terminal notifications alone. Match counts and selected
indices trigger terminal change records and are read through `portal--inspect`.

Before creation,
the core validates options: `:directory` must be a string, except for a
[fed terminal](#rex-connections), made with `:fed`, which runs no process
and takes neither `:command` nor `:argv`; `:command`, `:argv` and
`:theme` and `:dark-theme` a string or nil; `:command` and `:argv` mutually
exclusive; `:theme` a platform-listed name, and `:dark-theme`, the name shown
while the terminal's appearance is dark, one too and only with a `:theme`; and
`:points` nil or a number. The adapter decodes `:argv` into literal arguments and
executes them through the user's interactive login shell. The core likewise
validates theme names, both of a pair, before applying them to all open
terminals, oldest first; unknown names change none, and the error names the
unknown one. A single name reaches the platform as the pair of itself. If a terminal rejects a theme, it supplies the error:
earlier terminals keep the new theme; it and later terminals keep the old one.
`portal--terminal-themes` returns platform names sorted by code point.
`portal--terminal-text-size` sizes one terminal's text, in points, which may
be fractional: Lisp works the size out from the frame's `default` face and the
buffer's text scale (`portal-terminal.el`), and sends it when it changes. The
core clamps it to 6 to 72 points, as the platform clamps `:points` at creation
with the core's `portal_terminal_points`, since a derived size has nobody to
refuse it to. macOS sets it with Ghostty's `set_font_size` binding, which a
later theme keeps.
`portal--terminal-paste` pastes and, with ENTER, presses Enter separately only
on success. Enter has its own primitive because input replays real native events
without synthetic keys. Reading text on macOS selects all, leaving the selection
active. The macOS platform owns Ghostty types, binding strings such as
`select_all`, and the system-appearance default theme. A terminal follows its
own appearance: on macOS its view's, which libghostty-spm's `TerminalTheme`
reads, with a configuration for each side; on Linux the desktop's, which the
backend reconfigures each terminal of the default or a pair for.

Every platform reports a terminal's `:ready`, `:title`, `:pwd`, `:program`,
`:columns`, `:rows`, `:points`, a number that may be fractional, and `:exited`;
for a [fed terminal](#rex-connections) the core reports `:title`, `:pwd`,
`:program` and `:exited` instead, those of the block it shows. `:title` and `:pwd` hold values last set and
reported by the running program, initially `""`; Ghostty forwards only
percent-decoded working directories reported from this host. `:program` is the
executable of the pty's foreground process group, `""` until known and once the
process has ended. No callback announces a program starting, so macOS reads
Ghostty's foreground pid at each report and once a second, and resolves it
with `proc_pidpath`. Test diagnostics include `:layer`, the macOS renderer's
layer class, and input-owned `:focused`. Process exit leaves the view, last output
and buffer open until Lisp closes them; nothing restarts the shell. Closing
(destroying) the view ends the process. As with every kind, the core never passes
closed terminals to the platform: stale targets fail with "No Portal view TARGET",
and themes and text sizes reach only open terminals.

The platform reports title, working-directory, program and exit changes through
`portal_terminal_changed`. The core sends one `terminal TARGET` record until
`portal--inspect` describes that view, preventing frequent retitling from flooding
the pipe. Texts of any length stay with the platform; `portal-terminal.el`
inspects and caches them in the buffer. Changes during opening have no target,
so the core drops their records; Lisp inspects each new terminal once. On macOS,
Ghostty immediately reports exit as a surface-close request because Portal disables
`wait-after-command` and counts no exit as a failed launch. Portal retains the
view; the first post-exit key returns the keyboard to Emacs.

A command that ends is the platform's to report as well, with
`portal_terminal_command`: the status and the time the engine gives for it,
and the terminal's title at that moment. The platform takes the title then,
since Ghostty reports the next prompt's in the same turn of the main thread,
before Emacs runs. On macOS `HostedTerminal` hears of it as libghostty-spm's
`TerminalSurfaceCommandFinishedDelegate`; the Linux backend does not call it
yet. The rest is the core's rule. It keeps a command only if Lisp listens
to its terminal when it ends. `portal--terminal-command-events` turns that
on and off for one terminal, and Lisp keeps it on for exactly those for
which a function of `portal-terminal-command-functions` would run: one of
the buffer's own value, or one of the default value unless the buffer's own
leaves out `t`. It works that out again whenever one of the three things
it depends on changes: the hook's value anywhere, which a variable watcher
sees; a view opening, on `portal-view-open-hook`, however it was opened; and
a view closing, which ends the listening in the core. So a terminal nobody
follows queues nothing, and a function
added later never hears of a command that ended in one; while Lisp listens
to no terminal the platform, which asks `portal_terminal_commands_wanted`
first, prepares nothing either. The core keeps none for a [fed terminal](#rex-connections), whose
output may be a replay. Each kept command waits in the core, with one
`command TARGET` record for it: unlike a title, a command is an event, so
none replaces another. On a record `portal--terminal-commands` hands over
every command that waits, oldest first, whichever terminal each ended in,
so those of several terminals reach Lisp in the order they ended, and a
later record may find none left. The record's handler only queues them,
as [the pipe's](#notification-pipe) filter asks of every handler; a timer
runs the functions once the filter has returned, for one command at a
time, so a function may wait for process output and what arrives then
waits behind what was already taken. Closing a view drops what waits for
it and ends the listening to it.
[The terminal guide](terminals.md#when-a-command-ends) says what Lisp makes
of them.

## Web navigation and bridge

The core owns web rules in `native/Core/web.c`
([details](editor-bridge.md#transport)). It validates each Lisp-loaded URL, asking
the platform to load it or reload the document already displayed. For every
hosted-page navigation, the core decides: stay on the app host's origin, open
other sites in the default browser, or hand local files to Emacs. The core owns the bridge queue and its
single outstanding `bridge` record, accepting messages based on platform-observed
sender facts, never page claims.

The core also decides what downloads: a link the page asks to download, as
with a `download` attribute, and a response the platform cannot show or that
its server marks as an attachment. The platform runs each download and asks
the core where to save it once the file's name is known; the core picks a new
name in the directory Lisp set with `portal--web-download-directory`,
numbering it while a file or another download has that name, and queues
`download` messages for Emacs as each starts, finishes or fails. Every web
view has this queue; only a hosted app's page may post to it. Closing a view
cancels its downloads.

Platform primitives parse URLs into platform spelling and, per view, load a URL,
navigate history (back, forward or reload, as an enum), post messages and set
the appearance; `portal--web-go` steps the history by name. The core stores
URLs in platform/WebKit spelling: percent-encoded spaces and punycode Unicode
hosts. Byte-for-byte comparisons leave equivalence to one parser. Platform
callbacks report posted messages, navigation requests, page commits and
failures. They identify views by target, so post-close completions reach nothing.

A page may open a window, as `window.open` and links to `target=_blank` do.
WebKit asks for the new view at once and requires it to be made from the
configuration it passes, which carries the opener's data store and opener
relationship, so the platform reports the request with `portal_web_window`
from inside WebKit's callback, with the URL asked for. The core decides,
gives the view a target, and has the platform make it with
`portal_web_create_window`, before sending `opened NEW OPENER`. A hosted app
opens a window only on its own address's origin, as a drawing opens its slide
window, and that window is an ordinary web view, with no bridge. It closes
with the app: closing the app's view sends `closed TARGET` for each of its
windows still open, which Lisp handles as a window closing itself. This is the
one view Lisp does not open: `portal-web.el` gives the target a buffer with
`portal-view-adopt`, after which it is like any other view. Each page a
window commits sends `web TARGET`, one record until Lisp inspects the view,
and Lisp renames the buffer after it. A window's page closing itself sends
`closed TARGET`, and Lisp kills its buffer, closing the view.

The core also owns zoom per site and finding's results. Lisp gives a host a
level with `portal--web-zoom HOST PERCENT`; the core keeps the levels, shows
every open page from that host at its level, and on each page commit applies
the new page's host's level, so navigation and new views follow the site.
Pages without a host share `""`.

`portal--web-find` returns a token. The core gives each new search or explicit
move its own origin and direction. Edits and acceptance share that origin,
so even a request that replaces the first waiting edit can place the start.
Each platform serializes WebKit searches and replaces a pending edit for the
same origin. Explicit moves stay in order. Accepting unchanged text counts
matches after the preceding search finishes without moving the selection.
This also works where a script cannot place a caret, such as in a PDF.

The shared `native/Core/scripts/find.js` keeps the starting range and previous
selection in the page's isolated world. It follows the selected frame where
the document is accessible. A failed or cancelled search asks the script to
restore the selection if it has been cleared. The request token keeps a late
restore from interfering with a newer search.

Only the latest result on the same page reaches Emacs. Lisp checks the token
again before display in case another edit overtook a report in the pipe.
In the `found TARGET FOUND INDEX COUNT PAGE WRAPPED TOKEN` record, FOUND is
`1` or `0`, INDEX the selected match's position from 1, 0 when the platform
cannot tell, COUNT the matches, -1 when the platform cannot count, or
`100+` while typing and `1000+` otherwise when capped, PAGE the generation, which every commit
changes, reloads included, and WRAPPED `1` when finding went around the
page's end to reach the match, `0` when not, and `-1` without an INDEX. The
platform says whether a find wrapped, as only it knows where the find
started: from what is on screen, not from the match before. `portal--web-find-done` ends finding in a page for now: the platform
clears what it shows while finding, such as every match lit, and keeps the
selection. The platform supplies three primitives for these: find text,
finding done, and set a view's zoom factor.

A page owns its selection, its find highlights and its scroll position
([ADR 0004](adr/0004-a-page-owns-its-state.md)): moving the keyboard between
Emacs and the page never changes them. On macOS, WebKit clears a page's
selection when the page gives up the keyboard, as it does to Emacs for each
command Emacs runs from it, so each commit sets the page to keep an inactive
selection with `WKPageSetMaintainsInactiveSelection`, which navigation
resets. A find starts from what is on screen: a script in its own world
collapses a selection in view to its end, or its start going backward, and
otherwise puts a caret at the first line of text in view, or the last.
WebKit's private find, which Safari's find bar uses, behind `responds(to:)`
checks, then selects the match and lights every match. Its own match index
is a counter that drifts from the selection, so the platform asks for the
list of matches that the system find bar's client call returns, counts them,
and locates the selection's rect among them: a main frame's match is found
that way, a subframe's or one in Live Text is not, and its position is
unknown. The script that placed the start keeps it, and a main frame's
match before it in the document's order, which is the order finding goes in,
or after it going backward, wrapped; screen position would mislead in
right-to-left text or columns. Asking for the list ends WebKit's find delegate reports for the
view, so nothing relies on those. Without the private calls, the public find
only says whether it matched.

The core decides whether a page may use the camera or microphone. The
platform reports each request with `portal_web_media`: the origins of the
page and of the frame asking, and the devices. The core denies hosted apps,
grants what the user has granted that pair of origins since Emacs started,
and otherwise has the platform ask, which reports each grant with
`portal_web_media_granted`. Grants live in the core, shared by every view,
and are never written down. On macOS the question is a sheet that waits
with the page's JavaScript dialogs, in the order the page asked, and
follows the page as they do.

The shared JavaScript for local links lives in `native/Core/scripts`, compiled
into the core with `#embed`; platforms need neither script files nor the app
host at runtime. The script is a function started in an isolated world with
platform-specific transport; only platform glue names WebKit. Hosted apps see only `window.portalBridge`, with `postMessage`
and `receive`.

## Keyboard ownership in the mode line

The core's `native/Core/input.c` sends a `focus TARGET 1` or `focus TARGET 0`
record on each change of whether a view has the keyboard, whatever made it:
RET or a click into the view, the escape key, a handoff to Emacs, a click
elsewhere, or hiding the view. `portal-input.el` keeps the answer in the
buffer and puts `portal-input-mode-line-process` in `mode-line-process`, the
slot Emacs reserves for a buffer's state after its mode name, so the default
mode line and packages that render that variable, such as doom-modeline, show
`Ghostty ●` while the view has the keyboard and `Ghostty ○` while Emacs has
it, with the terminal's `:exited` after it. While the view has the keyboard
the buffer also remaps `mode-line-active` to
`portal-mode-line-app-line`, so the pane's whole mode line changes color under
every mode line package; `portal-view-close-hook` lets the input module drop
the remap when a view closes before a last record could reach its buffer.
The buffer also remaps `portal-mode-line-focus` to the light's face and runs
`portal-input-focus-change-hook` on each change, so a configuration can show
the state in any mode line part, such as a major mode's icon.
Nothing native draws over Emacs: the view fills the pane's body, and the mode
line stays Emacs's.

## System-wide keys

The core's `native/Core/shortcuts.c` parses chord notation such as
`Control-Option-Command-P` and owns global shortcuts' IDs and held state. The
platform supplies three primitives: register a hot key, unregister it, and post
a chord. Registering takes a key by its position on a US keyboard and reports
presses and releases through `portal_hotkey_pressed` and
`portal_hotkey_released`; the core turns each press into one `shortcut ID`
record.

`portal_key_post`, behind `portal-post-key` in `portal-system.el`, presses and
releases a chord in the frontmost application, which may be Emacs. It takes the
same parsed key, except that a letter or digit names a character: the platform
finds the key that types it in the current layout, with Command held when the
chord has Command, and fails without posting when none does. On macOS, that is
`UCKeyTranslate` over the current layout, or the current ASCII-capable one for
input sources without layout data. It posts exactly the chord's modifiers, never
ones the user holds. Without Accessibility permission, macOS silently drops posted
events, so the primitive fails first when `AXIsProcessTrusted()` is false, and
asks for the permission then, through `AXIsProcessTrustedWithOptions`: macOS
shows its own alert and adds Emacs to the Device Control and Data Access list
(Accessibility before macOS 27) switched off, so the user only flips the
switch. Every failed post asks: each is the user's own request, macOS shows
one alert at a time, and an alert closes with the Emacs that asked. Only a
post asks; loading Portal or setting a global shortcut never does. A
grant applies to the running Emacs: the next post works without a restart.

## Status panel

`portal-status-show` and `portal-status-hide` in `portal-system.el` show a
line of text above every application, such as what a command bound to a
global shortcut is doing while another application is frontmost. Lisp
decides what the text says, validates the options, turns the default offset
into points and runs the `:timeout` timer.

The core's `native/Core/status.c` decides where the panel goes and how big it
is. It picks a screen: the one asked for, else the one under the pointer,
which stays the panel's screen while it is shown and still exists. It sizes
the panel: a fixed width, or the platform's measurement at the widest
allowed, then the minimum width, all within the screen's usable area. It
anchors the panel to one of nine positions, moves it by the offset, inward
from anchored edges, and keeps it inside that area.

The platform supplies four primitives: list the screens' usable areas on one
plane, with the primary first and which one has the pointer; measure a panel
for text, tone and line limit at a maximum width; show text with a tone in a
rectangle; and hide. On macOS, `native/StatusPanel.swift` makes one
borderless nonactivating `NSPanel` at status-bar level, on every Space and
over fullscreen apps, that never becomes key or main and ignores the mouse,
so showing it neither activates Emacs nor moves the keyboard. It draws the
HUD material with a hairline edge, rounded to at most 18 points, a spinner
or an SF Symbol for the tone, and wrapped text; it fades in and out and asks
VoiceOver to announce new text.

## Rex connections

Portal is becoming a client of [Rex servers](rex.md). A connection to one has
three layers, split as [ADR 0003](adr/0003-platform-interface-primitives.md)
splits everything: the platform gives a primitive that knows nothing of Rex,
and Rex's rules live once, above it.

**The platform carries messages.** Its primitive is the message socket: text
messages to and from a server on a Unix socket, as a WebSocket. It opens one
for a path, a resource and a subprotocol, queues a message to send, hands
over the messages that arrived, waits a bounded time for one, and closes;
it reports that a socket has something to read with `portal_socket_ready`.
Both backends' socket is `native/Shared/message-socket.c`, which frames
WebSocket by hand in portable C, on POSIX sockets, `poll` and threads, with
no toolkit and no event loop. Neither of macOS's clients reaches a Unix
socket: `URLSessionWebSocketTask` cannot name one, and Network.framework's
WebSocket aborts on a `.unix` endpoint. Each socket has one thread, which
dials, upgrades, reads and writes, waiting in `poll` for the server, for
something to send and for the module thread, which wakes it through a
pipe, so a slow or silent server never holds Emacs's thread. It checks the
upgrade (the status, the accept key, the subprotocol), answers pings and a
server's close, joins fragments, and ends a connection whose server breaks
the framing, with a reason for people. It has the five operations as
`portal.h` words them and asks a backend for one thing, a function it calls
off the module thread when a socket that had nothing to read has
something, which the backend turns into `portal_socket_ready` on the module
thread: the Linux backend through GLib's main loop, the macOS one through
the main queue, which Emacs's run loop drains. The Swift package builds the
file as its `PortalShared` target, whose module map is what Swift imports.
`native/Shared` is for such code: a platform's duty that needs nothing of
the platform, so that backends share it and do not each write it.

**The core owns the connection** (`native/Core/rex.c`): its ID, never
reused, which is also its first socket's name; the endpoint it asks for,
`/api/control` with `rex.control.v1`; the hello that opens the protocol,
with one API revision as both the oldest and the newest Portal speaks, so
the server translates and Portal never sees another; each request's
envelope and number; and the one outstanding `rex ID` record. As with a
hosted app's bridge, messages stay out of the pipe: they wait in the core,
the first one waiting sends the record, and no other goes until Emacs has
received them all. The core reads the responses to requests it made
itself, to show a block (below), and takes them out before Emacs sees the
rest, and the events of the blocks it shows, which it passes on; for those
it reads the few values it needs with `native/Core/json.c`,
which finds a member by skipping what comes before it. `portal--rex-open`,
`portal--rex-request`, `portal--rex-receive`, `portal--rex-wait`,
`portal--rex-close`, `portal--rex-show` and `portal--rex-resume` are its Lisp functions.

**Lisp reads the messages** (`portal-rex.el`): the server's welcome,
responses matched to their callers by number, and events for
`portal-rex-event-functions`. What a session or a block means, and what Emacs
does about one, belongs here and in the files built on it, never in the
platform. Messages of one connection are handled in arrival order from one
queue. Events run one at a time, so that every function on the hook sees
one before any sees the next: while an event's functions run, one that
waits for the server is given the responses that arrive, and the events
keep their places in the queue until it returns. A connection's end joins
the queue behind its last messages, so what arrived before it still runs;
it is reported lost, and fails the requests still waiting.

A connection that had its welcome and then drops is lost, not ended: the
server keeps the client a while, so the core connects again by itself, on
a new socket each time, with the reconnect token of the last welcome in
its hello, and backs off from 0.2 to 5 seconds between tries. It tells
Lisp with a message of its own among the server's, `portal_lost`, which
keeps its place in the queue as an end does, and Lisp hears of the return
as the new welcome, whose `client` says whether the server `resumed` the
client. Lisp keeps the buffers, attaches again, makes the buffers match
the server, and only then calls `portal--rex-resume`, so that a block that
went meanwhile is never shown failing. A close that refuses this client
for good, a broken protocol or no common revision, still ends the
connection. Taking messages
from the module and handling them is one step that a quit cannot cut into:
it runs with quitting inhibited from a waiting call as Emacs runs it from
the pipe's filter, and the quit takes effect between the wait's turns. A
hook function or callback that leaves some other way, as by the debugger,
leaves the rest of the queue to a timer. Connecting
asks for events with `session.attach_all`; the sessions in its answer are as
they were at the answer's `seq`, so events that arrived before the answer
are held, those up to that `seq` are dropped as already in the list, and the
later ones follow it.

**A block is a buffer**, and Lisp alone makes it one: the buffers need no
native view, so nothing below Lisp knows of them. A connection holds its
server's sessions and, by block ID, each block's buffer; a buffer holds its
connection, its block's ID and its session's. Portal follows an event before
the hook runs for it. The events say that a block came or went, not what it
is called: `block_created` carries an ID, a new label arrives only as
`session_view_changed`, and a detached block's sends nothing. So those two
events, a new session and connecting each ask the session for all its
blocks, `session.list_blocks`, and the buffers are made to match the answer:
made, renamed, or killed when their block is not in it. One such question is
out for a session at a time; a change that arrives meanwhile asks once more
when the answer comes, since that answer may be the older. An answer can
also list a block that closed after the server wrote it, so the blocks
closed while a question is out are remembered and get no buffer, which is
safe because an ID is never reused. Killing a buffer for the server never
asks and never calls the server. A buffer killed by hand ends its block: a
`kill-buffer-query-functions` entry, run after every other, asks the server
whether the block is busy (`input_mode` and `process`, sent together, a
quarter of a second at most) and asks the user when it may be, and only
once the kill goes ahead does `kill-buffer-hook` send `block.close`, without
waiting. Nothing records which blocks are busy. The dead buffer stays in
its connection's table until its block closes, so that the block gets no
second buffer.

**Changes made from Emacs go through the server.** The commands that make,
rename and destroy sessions, start a terminal or relabel a block call the
server and change no buffer themselves: the buffers follow the server's
events, as they follow any other client's change. Each command waits until
Emacs has followed it, so that what it made is there when it returns: a
new session's event, a new block's listing. A detached block's new label
sends no event, so relabelling a block asks for its session's blocks. Which
session a new terminal joins is a user option's, never a rule of Portal's.

A connection takes its messages two ways, which share one path from
`portal--rex-receive` on. With Emacs idle, the reader's thread reports from
the main run loop, the core sends the record, and the pipe's filter
receives. A caller that needs an answer before going on, as
`portal-rex-call` does, instead blocks in `portal--rex-wait`, the one
primitive that waits, in turns of at most 50 ms so that a quit gets through,
and receives directly; the record that follows finds nothing. The second
way needs no run loop, so batch Emacs can test the real module's sockets;
the core's own timers need one. Batch Emacs on macOS runs none, so there a
lost connection never comes back. On Linux Emacs dispatches GLib's main
context while it waits, as in `sleep-for`, in batch too: a test that waits
there past the first try, 200 ms after the loss, keeps the server from
welcoming the client back.
Messages that arrive while Emacs is busy wait in memory, without a limit:
the control protocol's are small, and one above 16 MiB ends its connection.
A block's stream is bounded instead: past a megabyte unread, the platform
stops reading its socket until the core reads.

**A block's screen is a fed terminal.** A terminal view usually runs a
shell in a pty of its own. A fed terminal, a terminal view opened with
`:fed`, runs no process: its program runs in a Rex server's block, and the
core is its pty. On macOS the platform makes it from libghostty-spm's
`InMemoryTerminalSession` with `suppressesTerminalResponses`, Portal's patch
(see [Contributing](../CONTRIBUTING.md#the-ghostty-dependency)); on Linux
from the same two Ghostty patches, a host-managed surface fed with
`ghostty_surface_write_buffer_replay` by a thread of Portal's own
([Terminals on Linux](#terminals-on-linux)). Either way it parses the
bytes the core gives it (`portal_terminal_parse`), off the main thread and
in order, answering no query in them, since the server has answered each
already and a second answer would reach the program as typing; it hands
the core what it would write to its program, keys, mouse reports, pastes
and its own reports, in order on the main thread (`portal_terminal_input`);
and it does what the core's rules for it ask, below. On macOS the view
Portal places is a clipping pane, filled with the theme's background, with
the terminal inside it at its top-left, or at its bottom-left while
another client sizes the block, sized to its grid; on Linux the
view's frames are placed in its pane over a backdrop of that background
([Views on Linux](#views-on-linux)). Everything else, its theme, text size,
placement, input and lifetime, is any terminal view's.

**A fed terminal's rules are the core's.** Of what a fed terminal needs
besides Ghostty's drawing, three things are rules with no graphics in
them, and `native/Core/fed.c` keeps them, as
[ADR 0003](adr/0003-platform-interface-primitives.md) has it: the order of
output and grids, a grid waiting for the output before it and holding the
output after it until the terminal has taken it, a quarter of a second at
most; the geometry, a terminal that holds a grid sized to it with
Ghostty's 2-point padding and half a cell to spare and hung from its
pane's top-left corner, or its bottom-left while another client sizes the
block, the frame on the screen held across a change of grid until the
program has redrawn (`portal_terminal_hold_frame`), and the grid its pane
would hold, which sizes the block; and the backlog, past half a megabyte given and not yet parsed
the stream waiting unread until a quarter of that is left, looked at again
every 10 ms meanwhile. Rex gives a block's output and grids to the rules
(`portal_fed_feed`, `portal_fed_hold_grid`), and the rules ask the
platform, with `portal.h`'s fed terminal primitives, to parse bytes
(`portal_terminal_parse`), wait until they are parsed
(`portal_terminal_drain`), say how many wait (`portal_terminal_pending`)
and put the terminal at a rectangle in its pane (`portal_terminal_place`);
their two timers are the core's `portal_timer_start`. The platform tells
them its pane, its scale and Ghostty's padding in pixels
(`portal_terminal_pane`), its cell (`portal_terminal_cell`), each grid it
takes (`portal_terminal_took_grid`) and each crossing of the backlog's
marks (`portal_terminal_backlog`, with the pure
`portal_terminal_backlog_crossed` for a platform that counts the bytes
itself, as Linux's feeder does). Ghostty's padding is 2 points
(`PORTAL_TERMINAL_PADDING`) for every terminal on both systems, which is 2
pixels for each of the pane's units on macOS, and on Linux, where Ghostty
counts 96 pixels to the inch and keeps whole ones, 5 at scale 2. The
`fed-core` suite runs the rules against the fake platform, which takes the
grid it is placed at as a terminal would. On macOS the package's in-memory
session parses, counts and says when its count crosses the marks, and the
terminal's frame inside its clipping pane is the rectangle.

Lisp opens one in a block's buffer the first time a window shows the
buffer, and calls `portal--rex-show` with the view's target, the
connection and the block. From then on, in `native/Core/rex.c`, the core
works the block on its own requests, numbered among Lisp's on the same
connection, so that Emacs is one client of the server:

1. `session.attach`, once per session per connection, which `data.connect`
   and `session.own_block` need; then `session.own_block` with `request`,
   which makes Emacs the owner only of a block no other client owns.
2. It waits for the grid of the terminal's pane to stay the same for
   100 ms, as a view placed in a pane reports a grid or two on the way,
   and sends it with `com.superlogical.terminal.resize`, cells in pixels
   included, whoever owns the block: the server keeps the size a client
   that is not the owner asks for, and applies it the moment that client
   becomes the owner.
3. `data.connect` gives a ticket for the block's stream, which the core
   opens on a second message socket, a binary one, at `/api/data`, and
   greets with the ticket. The stream starts with a snapshot of the
   terminal, which the core skips record by record without decoding.
4. It asks for the screen with `com.superlogical.terminal.format` in `vt`
   form with every `extra_*` flag and `unwrap`, so that history the
   terminal wrapped reflows as the server's does, in parts through
   `blob_read` when large,
   holding the stream's bytes meanwhile, then feeds the paint and the held
   bytes. From then on the stream's bytes are fed as they come, with Rex's
   own messages (`ESC _ rex1;NONCE;JSON ESC \`, the nonce from the
   stream's welcome) cut out, even when one is split across messages.

What the terminal writes goes to the block as
`com.superlogical.terminal.write`, one request at a time, since the server
runs block methods concurrently and two could land out of order; what is
written meanwhile joins the next. A change of who has the keyboard goes as
a `block.event` `focus`, in its place among the writes, and the terminal's
own focus, size and colour-scheme reports are dropped by their shapes: the
server makes those for itself, and a program would otherwise get two. A
new grid of the pane goes to the server, the latest of several. Once a
stream has failed or ended, what was queued is dropped and nothing more is
typed: the terminal's last screen no longer changes, and must not run
commands unseen.

**The client last used sizes a block.** A block has one owner, whose size
it has. Lisp takes a shown block, `session.own_block` with `take` through
`portal--rex-take`, when its view's pane becomes the pane in use: selected,
in the frame with the keyboard, after a selection, a window change, the
view's move to another pane (`portal-view-moved-hook`) or Emacs getting the
keyboard back (`after-focus-change-function`). The core takes it before a
key typed into a block Emacs does not own. A take is an operation like a
write, in its place among them, and one waiting stands for the next. Who
owns the block comes from each claim's answer and from
`block_owner_changed` on the control connection, by `seq`, and the core
knows which client is Emacs from the server's welcome; another owner's
name comes from `client.inspect`, while that client is connected. The
core describes them as the block's `owner` and `owner_name`, and Lisp
shows a mark in the mode line while another client owns the block.
Whoever owns it, the stream's bytes are laid out for the block's grid, so
the terminal always holds that grid: from the paint, and from each `resize`
message at its place in the stream. The platform parses the output before
it, sets the terminal's frame, and holds the output after it until the
in-memory session reports the new grid, which Ghostty takes 25 to 35 ms
to apply, or a quarter of a second has passed.

**The stream holds up.** While the terminal reports a backlog, the core
leaves the stream unread, so the platform stops reading the socket and the
server holds the output: flow control, not a buffer that grows. So does a
first paint that holds more than 4 MiB of the stream. The core counts
every byte of the stream after its welcome, and keeps the latest
welcome's reconnect token. A stream that drops, or that the server closes
in any way short of the block's end (1000, or 4000 and up) or its failure
(1008, 1011), is resumed on a new data connection with a RESUME of the
token and the count, and the server continues from the next byte. One the
server closes with 1013, `data reconnect required`, as when it held more
than it could for a slow client, or whose RESUME it refuses, starts over:
a new ticket, a HELLO, and a new paint on the terminal, reset first with
`ESC c` and `ESC [ 3 J`. Three ends in a row before the stream shows
anything fail the show. While the connection is lost, the block takes no
typing, says so when something is typed, and waits: `portal--rex-resume`
resumes a stream that dropped meanwhile, and starts again from the
beginning a block the server no longer knows Emacs showed, a new client's
or one that was not live yet. A fresh stream drops everything of the old
one, and answers to what the old one asked drive nothing. Size and focus
are sent as they change, and their changes while lost go nowhere, so
every way back ends in one step that sends both as they are now, once the
block is claimed.

**A block's details are the terminal's.** A terminal's title, directory,
program and exit reach Lisp the same way whatever runs it: the terminal
record, then `portal--inspect`, which `portal-terminal.el` caches. For a
fed terminal the platform describes none of them, since its replica's
parse would know only part, and the core describes the block's. As it
claims the block, the core asks the block's terminal once for its
`title`, `pwd` and `process`, and from then on reads the block's events
on the control connection, which arrive because it has attached to the
session: `title_changed`, `pwd_changed`, `process_changed` and
`child_exited`, and `block_closed`. An event can overtake the answer to
an earlier request, so each detail keeps the `seq` of what set it, and
an older one changes nothing. A reported directory counts when it comes
from this Mac, as Ghostty's own rule has it, and the foreground process's
working directory stands in until one has. The label of a process is
Rex's own: its script, else its argv0, else its name. A block's program
usually ends just before its block closes, which kills its buffer, so the
core waits a quarter of a second after `child_exited` before it reports
the exit, or a stream that ended meanwhile, and reports neither once the
block has closed: a buffer about to go never shows them. Until then
`portal--inspect` describes the stream as it was before it ended, since
Emacs may read a `rex-block` record sent before the end after it, ahead
of the `block_closed` behind it. The first paint
asks for no palette, so the terminal keeps its theme's.

Lisp knows a block's program, directory and title before the core does.
It attaches to every block's events, shown or not (`event_scope` `all`),
so `portal-rex.el` asks each listed block for its `process`, its `pwd`
and its `title` once, as it asks its status, and again after a loss, and
follows `process_changed`, `pwd_changed` and `title_changed` with the
same `seq` rule, label and
directory rule as the core, besides root's `login`, which stands for a
block that is starting and names neither program nor directory. A
directory counts as the terminal's when it is an existing local one, as
a local terminal's report does; it never changes the block's project.
While the block is shown the core follows the same events, and the
program and title told last are kept: `portal-terminal.el` takes a
terminal's described program and title only when that description
changes, so a record that says the same again, or nothing before the
core has asked, keeps what Lisp heard since. An empty described
directory changes nothing either.

The stream and its terminal stay until the buffer goes, shown or not, so
the first paint happens once per block per Emacs, and a buffer shown again
is current at once. Closing the view closes the stream, which ends it on
the server, not the block. The core reports a change of state, the stream
live, failed or ended, with one `rex-block TARGET` record until
`portal--inspect` describes the view, whose `:rex` says it. Typed bytes
and the block's output never cross Emacs, but they do cross its main
thread: a stream's messages reach the core from the main run loop, as the
control connection's do, so output pauses while Emacs is busy in Lisp.

## Geometry, attachment and lifetime

Rectangles use Emacs frame pixels from the content area's top left, as reported
by `window-inside-pixel-edges`. On macOS these are AppKit points; the platform
only flips y. On window changes, `portal-view.el` picks one window per view,
across frames: the view's current window while it shows the buffer, unless
the buffer was just switched into the selected pane; else the selected window
if it shows the buffer, then any other showing it
([ADR 0001](adr/0001-one-portal-view-per-buffer.md)). Without one, it hides the view. Cached
geometry avoids seam calls when nothing moves. Each placement briefly renames
the frame so Swift can find its native window; frame information is never cached.
Cross-frame placement moves the view in one call. After placing or hiding a
view in a pgtk frame, `portal-view.el` tells the module once Emacs has drawn
(`portal--drawn`), which [a view on Linux](#views-on-linux) waits for.

Swift's `NativeView` attaches both kinds, each implementing `PortalView`.
Detached and new views occupy a never-shown offscreen window, keeping every view
in a window and its session or page running. Only a fullscreen web page leaves
these windows, for one of WebKit's that WebKit later returns it from:
`NativeInput` sees the view arrive in a window that is not its host's, and
keeps who had the keyboard from the core until the view is back, once WebKit
has hidden its window. Keys in that window are the page's, and `NativeHost`
drops WebKit's re-sends of those the page does not use, which would otherwise
reach Emacs. `NativeView` moves, hides or closes the view only once it is
back, as Emacs last asked; closing first asks WebKit to leave fullscreen. Frame deletion hides its views;
the next sync places them wherever their buffers remain visible. Killing a buffer
or changing its major mode closes its view. Kind-specific operations have separate
exports, such as `portal--web-load TARGET URL`. Batch tests substitute
`test/portal-fake-native.el` for the native module.

A pane that shows a view's buffer without the view shows a still of it
([what it shows](terminals.md#a-still-under-the-placard)). The platform
takes the picture and the core keeps the rule. `portal--still TARGET
BACKGROUND OPACITY` wants stills of a view from then on: the core asks the
platform for one at once (`portal_view_still`), and for another each time
the platform says a page's load ended (`portal_web_loaded`), until
`portal--still TARGET nil`. The platform answers each asking with
`portal_view_still_taken`, during the call or later, with a PNG or with
none; the core keeps only the answer to its latest asking, so a still that
comes late never replaces a newer one, and sends one `still TARGET` record
for whatever waits. `portal--still-data` hands Lisp the PNG, as a unibyte
string, once. On macOS a page's still is WebKit's `takeSnapshot`, and none
while the page loads, when WebKit's snapshot is white; a terminal's is a
copy of the IOSurface that is the contents of Ghostty's layer, taken while
the surface is locked, and never the surface itself, which Ghostty draws
into again. Should the layer's contents be anything else, AppKit draws the
view into a bitmap, as it does for a fed terminal's pane. The platform
dims the picture too, drawing it at OPACITY over BACKGROUND: Emacs's own
way to dim an image, the `disabled` conversion, paints a grey block on
macOS. Linux's primitive fails, and `portal-view.el` asks no more after a
refusal.

`portal-view.el` asks when a pane showing the buffer without the view
appears and when the view moves. A hosted app that draws its document
only after its page has loaded asks once more then, with
`portal-view-retake-still`: a drawing's app has the drawing from Emacs
after WebKit's load ended, so the still from that moment shows an empty
editor. `portal-view.el` shows the still in each such pane as
an image in an empty overlay of that pane's own: at the buffer's end under
a placard, at its start above a buffer's own text, where the pane goes
the first time it has a still to show. `:max-width` and
`:max-height` fit it to the pane's body under the placard, and to the
view's size when the still was taken, so a still of a Retina view is not
shown at twice its size. Each new still or size replaces the overlay's
image, and the image it replaces is flushed from Emacs's image cache,
which would otherwise hold a decoded copy of each until it evicted it.

The frame-title trick and geometry cache eliminate polling timers. Native code
retains no Emacs values or environment pointers after module calls: C bindings
copy arguments, and the backend sees only copies. Native navigation callbacks
report to the core, never Lisp.

## Views on Linux

On Linux a view has two parts in its Emacs frame, which is a GTK 3 window on
Wayland (`native/Linux/views.c`, `input.c`):

- **Its pixels are a Wayland subsurface** of the window's surface, over the
  pane, with a viewport that sizes it. It is the module's own surface, which
  no toolkit draws: a view's content attaches buffers to it. Its input
  region is empty, so the pointer goes through it.
- **Its input is an invisible GTK widget**, a `GtkEventBox` with an
  input-only window, in the `GtkFixed` that Emacs draws in, at the pane's
  place. The pointer over the pane is the widget's, and the widget takes
  GTK's keyboard focus while the view has the keyboard.

`window-inside-pixel-edges` is the widget's rectangle in the `GtkFixed` as it
is. The subsurface's position adds where the `GtkFixed` is in the window:
GTK's menu bar and tool bar move it, and a tab bar, which Emacs draws
itself, is inside it. The frame is found by its title, as on macOS:
`gtk_window_list_toplevels` and the temporary title. A child frame has no
window of its own on pgtk, so a view cannot be placed in one.

**A change is a transaction on the window.** Emacs asks for a view's place
from a hook that runs before it draws its own new layout; GTK paints
whenever Emacs looks for input, in the middle of a redisplay too; and a
view's content draws for a new size on a thread of its own. Left alone, each
reaches the screen when it is ready, and the view is a frame ahead of the
panes around it, or behind. So `portal_view_attach` and `portal_view_detach`
only note what Emacs wants and freeze the window's updates
(`gdk_window_freeze_updates`). `portal-view.el` tells the module when Emacs
has drawn: `portal--drawn`, the primitive `portal_frames_drawn`, from a
timer, since timers run once redisplay is done. The window thaws when each
of its views that needs a frame for its new size has been presented one, or
50 ms later, and never later than 150 ms after it froze. GTK then paints
Emacs's new layout, and the view changes in that paint: its position is sent
before GTK commits the window's surface, which is when the protocol applies
it, and its own surface is committed just after, from the frame clock's
`after-paint`, in the same write to the compositor. macOS needs none of
this, and does nothing with the call.

**A content draws on its own thread, and the view's lock says who commits.**
A view's content, a test pattern today and a terminal's presenter later,
makes `wl_buffer`s and shows them with `portal_linux_present`, from any
thread, so its frames keep coming while Lisp is busy. The subsurface, its
position and its end are the main thread's alone. The surface's own state,
which a commit applies, is set only under the view's lock, and whoever
holds the lock commits before letting go. Under it the content's thread only
shows frames of the size the screen has; the main thread hides the view,
cuts a frame to a pane that shrank, and commits the frame the content
presented for a pane's new size or for a view about to be shown, which is
held until the window thaws. Frame callbacks and the buffers' releases
arrive on the view's own event queue, which the content's thread
dispatches. `native/Linux/linux.h` has the contract a content is written
to.

**A content's frames may be placed in the pane, over a backdrop.** A
frame of the pane's size is shown from its top left. A content whose frames
are another size, as a fed terminal's that holds a grid, says where they go
in the pane (`portal_linux_view_place`): a rectangle in device pixels from
the pane's top left, which may rise above it or run past it. That is a
change of the view as a new pane size is, taken by the screen with the
first frame presented for it; the subsurface sits where what shows of the
frame starts, and the viewport cuts the frame to the pane, on whole pixels
of Emacs's, losing less than one of them of the frame's padding at an edge.
A view made with a backdrop has a second subsurface just below its own,
which the main thread alone commits: one pixel of a colour, stretched over
the pane, shown while the view is. Two things of Hyprland's, as of 0.56.2,
are allowed for: it crops a buffer with the viewport's source before it
turns it over, where the viewporter protocol has the source in the frame
as turned, so a flipped view's source is turned too on Hyprland, which the
backend knows by its globals; and it applies a surface's new size only with
a buffer, so the backdrop attaches its pixel again with each size.

**Keys go to a handler on the window first**, before `GtkWindow`'s own keys,
such as F10 for the menu bar, and before the focused widget. There the core
decides, as on macOS: the handler asks it about each press in a view that
has the keyboard or holds a trigger. A key for the view goes to its
`GtkIMContext`, which takes the keys that type and compose, and then to its
content; a key for Emacs is left to GTK. Held events are copies, delivered
again through `gtk_main_do_event` from the main loop, ahead of GDK's own
events.

**Emacs's frame stays focused while a view has the keyboard.** When the
view's widget takes GTK's focus, Emacs's own widget loses it, and Emacs
would report its frame unfocused, though its window has the keyboard still:
`frame-focus-state` nil, `focus-out-hook` and `after-focus-change-function`
run, each time a key is typed into a terminal. On macOS a frame is focused
while its window is the key window, whatever in it has the keyboard, and
Portal keeps Linux the same. Advice around `handle-focus-out`, in place
while a view is open on pgtk, drops the event while a view of that frame
has the keyboard of a window that has it. The window itself losing the
keyboard must still reach Emacs, which hears of focus from its own widget
alone, so the backend gives GTK's focus back to that widget just before
the window loses the keyboard, and to the view's again when the window has
it back. The view has its window's keyboard all along, as far as the core
and the mode line say.

**A view hides while a child frame is over its pane.** pgtk draws a child
frame, such as a completion popup, in its parent's surface, which a
subsurface covers. The backend watches the child frames in the `GtkFixed`
and shows nothing of a view that one overlaps, until it has gone or moved;
Emacs still has the view in its pane, and the description says `occluded`.

**Lifetime.** A subsurface cannot change its parent, so a view placed in
another frame gets a new surface there, and its widget moves; the content
only ever presents buffers, which any surface takes. A detached view is
parked: its surface shows nothing and its widget is out of the frame. A
frame deleted with views in it forgets them, and they stay open. GTK
destroys a window's surface when it hides the window, and the views' with
it, which come back with the window's next. Ending a view goes in an order
that keeps a queue from outliving what was made on it: the content stops
drawing, the surface goes, so that nothing the content frees next is on
the screen, the content destroys its buffers, the queue is round-tripped
and destroyed, then the input method and the widget.

## Terminals on Linux

A terminal on Linux is a view whose content is a Ghostty surface running a
local shell, or fed a Rex block's output (`native/Linux/terminal.c`), drawn by Portal's own build of
Ghostty's library and shown by a presenter of Portal's
(`native/Linux/presenter.c`). macOS needs no presenter: Ghostty's Metal
layer puts its frames on the screen itself.

**Ghostty draws on threads of its own.** Each surface's renderer draws into
a texture, exports it as a DMABUF and announces the frame on its render
thread, through a callback given with the surface; the IO thread runs the
shell. Ghostty's app is ticked on Emacs's main thread from GLib's main loop,
whenever Ghostty asks, whether or not any terminal is shown: that tick is
where its titles, directories, exits and clipboard requests reach Portal.

**One presenter thread shows every terminal's frames.** It reads the
display on a Wayland queue of its own and dispatches each terminal view's
queue, so the views' frame callbacks and the buffers' releases are heard
there. When a view's last frame has reached the screen, at its frame
callback, the presenter takes the latest frame Ghostty has and presents it
to the view: it commits as often as the compositor shows, not once for each
frame the renderer makes, which is many times more under output. A buffer
is imported once for each of the renderer's textures and kept, and a frame
is kept until the compositor releases its buffer: the renderer does not
draw into a texture whose frame is held, so no frame on the screen is drawn
into. The first DMABUF of each format is asked for and waited for, and a
compositor that refuses it makes each terminal that draws in that format
draw into memory, which the presenter copies into `wl_shm` buffers. Frames keep
coming while Lisp is busy, since neither thread waits for Emacs's.

**Locks.** The presenter's lock keeps its list of terminals, and what it
does for one, apart from the main thread adding and removing one. A
terminal's own lock keeps its Ghostty surface from being freed while
another thread calls into it: the presenter, which takes frames, and a
thread of GLib's pool, which shows and hides the surface. Ghostty takes the
terminal's lock to show a surface, which its IO thread holds most of the
time under a flood of output, so that call never runs on Emacs's main
thread. The view's lock, which says who commits, comes after both.

**Keys** reach the terminal after the core has decided, as any view's do,
with the text the input method committed for the key, as Ghostty's own GTK
view sends them: the key code is the one the US layout gives the key's
keyval, where the keyval is one Portal knows, so that a chord means the
same on any Latin layout and from a virtual keyboard.

**Configuration.** No file of an installed Ghostty is read, as on macOS.
Each terminal's configuration is made from its theme, opacity and text size
and applied again at each change. Without a theme it is Alabaster or
Afterglow as the desktop is light or dark, which the XDG desktop portal
says; Portal chooses, since a configuration whose theme depends on the
scheme is rebuilt by Ghostty from its lines, without the command the
surface was made with. Ghostty's own key bindings are cleared but for its
Copy and Paste: Control-Shift-C and Control-Shift-V, and Emacs's own
Control-Insert and Shift-Insert, the latter pasting the clipboard.

**A fed terminal is fed by a thread of its own.** Its surface has Ghostty's
host-managed backend: it runs no program, and hands what it would write to
a pty, and each grid it takes, to two callbacks on Ghostty's IO thread,
which bring them to the main thread in order, to `portal_terminal_input`
and to the rules. The core's output goes on a queue that the terminal's
feeder thread parses with `ghostty_surface_write_buffer_replay`, 64 KiB at a
time so that the renderer draws between, counting the bytes not parsed yet,
which the backlog rule reads; macOS has the package's session for this.
The core's rules (`native/Core/fed.c`) decide the rest: the order of
output and grids, where the terminal goes in its pane, sized to its grid or
to the pane, and when the stream waits for a backlog. Where they put the
terminal is its surface's size and its view's
placement, over a backdrop of the theme's background at the terminal's
opacity; below an opacity of 1 Ghostty draws its own background clear, as
on macOS. A pointer's place is the surface's, from where the terminal is.
Its title, directory and program are the core's, as on macOS: nothing is
sampled.

**Closing a terminal** goes: its clipboard requests denied; a fed
terminal's feeder ended, and its timers; the presenter
forgets it and nothing calls into the surface; the surface freed, which
ends the shell, after which Ghostty announces no frame; the view's surface
destroyed; the buffers destroyed and the frames they showed freed, which
Ghostty allows after its surface is gone; the view's queue round-tripped
and destroyed.

## Pages on Linux

A web view on Linux is a view whose content is a page of WPE WebKit's
(`native/Linux/web.c`), drawn through a WPEPlatform of Portal's own and
shown by the presenter that shows terminals. macOS has WebKit's own view.

**A page is a second object, opened at the first web view.** `portal.so`
links nothing of WPE WebKit, so that it loads and runs terminals where WPE
WebKit is not installed: Ubuntu 26.04, which the release archives are built
on, packages none. The page is `portal-web.so`, beside `portal.so`, which
the build makes where WPE WebKit's development files are and links to
`libWPEWebKit-2.0.so.1`; `portal.so` opens it at the first web view, after
checking that WPE WebKit's library opens, and fails saying what to install
when it does not, or when the build made none (`native/Linux/web.h`). The
object exports one function, which takes the module's functions it calls
and returns its own: it links nothing of `portal.so` either, which keeps
every symbol but Emacs's entry points inside each.

**WebKit runs on a thread of its own**, iterating a GLib context of its own,
so a page draws, plays and scrolls while Lisp is busy or collecting. On
Emacs's main thread a page stopped for as long as Lisp was busy, and for
each collection; on the presenter's thread it would share the thread that
shows every terminal with WebKit's UI process. Every call into WebKit is
queued to its thread, in order; what WebKit tells Portal, a load, a title,
a key report, a cursor, is queued back to Emacs's, from GLib's default
context, which Emacs runs whenever it waits for input. Making a page and
ending one wait for WebKit's thread; WebKit's thread never waits for
Emacs's. A frame costs two queued calls, its `rendered` and its `released`.

**Frames go through the presenter's stages, as a terminal's do.** A stage
takes its frames from a source (`struct portal_stage_source` in
`native/Linux/linux.h`): Ghostty's surface for a terminal, the page for a
web view. WebKit hands each finished frame, a DMABUF, to the platform's
view, which keeps the latest for the presenter; the presenter imports and
presents it at the view's frame callback, keeps it until the compositor
releases its buffer, and tells WebKit when the frame reached the screen,
which a source may ask to hear and WebKit does: it draws the next frame
only then. The first DMABUF of each format and modifier is asked for and
waited for, a terminal's and a page's apart: a refusal is then an answer,
not a protocol error that would end Emacs's connection.

**WebKit is told of the GPU once for the process**, at the first page's
first load: a page draws DMABUFs from the compositor's GPU, which an EGL
display on Emacs's own connection names, or in memory, which the presenter
copies into shared memory. Pages draw in memory where the compositor takes
no DMABUF, or refused a terminal's before the first page, and where EGL
names no GPU; at a page as large as a pane, about 20 frames a second. A
compositor that refuses a page's DMABUF later cannot have that page, or any
other, in memory until Emacs starts again: the page says it cannot be
shown.

**What WebKit needs of a process that is Emacs's.** A context of Portal's,
never freed: WebKit's default one is freed by `exit()` on Emacs's main
thread, which aborts Emacs when WebKit is on another. Each page's web
process is ended with its view, which a context of Portal's would otherwise
keep running, and its network process with it. Portal's contexts are
document browsers to WebKit (`WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER`): a web
browser's keeps web processes for reuse, among them one started for the
site a load was going to, which would outlive the view. JavaScriptCore stops
threads for its collector with a signal and takes the signal's handler
over: Portal names one that Emacs does not use, `SIGRTMIN + 6`, in
`JSC_SIGNAL_FOR_GC` before WebKit starts, since it would take SIGUSR1, which
Emacs binds. WebKit's sandbox shows a web process only the paths its
context was given before it started any: a page of a file goes in a context
of its directory's, made once, so that the media its web process reads
there play; a page that moves to a file of another directory is a web view
made again there, starting a history of its own.

**Keys and the offer.** A key reaches the page's WebKit view with the text
Portal's input method committed for it, which an input method context of
the page's hands to WebKit. WPE WebKit does not say whether a page used a
key. A script in a world of its own in every frame reports each trusted
keydown once its dispatch is over, with its modifiers, its time on the
document's clock and whether the page prevented its default. The time says
which press a report is for: every event is given to WebKit at a time of
Portal's own, never decreasing, presses at least 5 ms apart, and WebKit
makes the keydown's time from it, keeping the differences to the
millisecond, so within a document a report's time less its press's is the
same for every press. That constant is learned from the first report that
came with one press waiting, and followed as the document's clock drifts;
a report then belongs to the press whose time it fits within 2.5 ms, and
presses older than that one are dropped, their reports never coming.
Before that, and after three reports in a row fit no press, a report is
the oldest press's whose modifiers it has. An offered chord is used when
the page prevented its default, and only its own report settles it: one
that comes after its offer gave up, the page busy past the second an offer
waits, is that press's, never a later one's. A chord WebKit's own editing
acts on without the page preventing it reaches both the page and Emacs,
where on macOS WebKit hands back what neither used.

**A page's URL follows its document.** WebKit changes a view's URL without a
load for a fragment link and `history.pushState`; the page tells the core
with `portal_web_moved`, which changes the page the core knows without a
new document, so that loading the URL the page left loads it rather than
reloading the one it moved to. Where a load is going is not such a move:
WebKit changes the URL then too, before the load starts, and the core hears
of none while a load is under way. macOS's WebKit tells of no such move,
and its core keeps the committed URL.

**The pointer** goes to the page at the pane's coordinates, with WPE's own
press counting for double clicks. A wheel's notch is one of WebKit's steps,
as WebKit's own Wayland seat counts it; a touchpad's or pointing stick's
scroll is in pixels, precise, as GDK's source device for the event says.
The pointer's shape is the page's, by its CSS name, or its own image,
which WebKit gives in device pixels and GDK shows at the frame's scale.

**What a toolkit would draw, Emacs asks.** WPE WebKit draws no dialog, menu
or file chooser: it emits a signal, which the host may answer later. A
script's dialog, a `<select>`'s menu, the context menu, a file chooser and a
request for a camera or microphone are each a question, kept on WebKit's
thread until it is answered, numbered, and sent to Emacs as a `question`
message over the view's messages (`portal_web_ask`), with what Lisp needs to
ask it. `portal-web.el` asks it in the minibuffer and answers with
`portal--web-answer` (`portal_web_answer`): an index, or -1 for dismissed,
and the texts written or chosen. WebKit requires an answer to each, so a
closing view answers what is left as dismissed. A question WebKit drops, a
`<select>`'s menu its page closed or a context menu a newer one replaced,
goes to Emacs as `withdrawn`, and Emacs forgets it unasked; an answer to it
already on its way is ignored. A request
for devices goes to the core's rules first on Emacs's thread, as on macOS;
WebKit names no frame that asks, so the frame is the page's own. Only
Linux's module has these bindings, under `PORTAL_WEB_TOOLKIT`.

**The clipboard is Emacs's.** WebKit reads a clipboard on its own thread and
at once; GTK's answers on Emacs's thread, later. So WebKit's clipboard
(`PortalClipboard`) reads what Emacs's thread last learned it holds. In
Emacs's own process neither side sees the other: GTK cannot read what
Emacs's pgtk selection holds, and Emacs, once it has owned the clipboard,
answers with its own value after GTK has taken it. So what a page copies
goes to Lisp as a `copied` message, which `kill-new` puts in the kill ring
and on the clipboard; what Emacs puts there, Lisp says with
`portal--web-clipboard`, from `gui-backend-set-selection`, and when it loses
the clipboard, from `pgtk-lost-selection-functions`; and GTK reads
only what other programs put there, each time the clipboard's owner
changes. A reading with no text is Emacs's own selection when Emacs took
the clipboard last and no owner named its formats; otherwise the clipboard
was cleared or holds what a page cannot paste, such as an image, and pages
paste nothing rather than what it held before. WebKit keeps what a page copied, with formats beyond text, until
the clipboard holds something else.

**A dead key is a browser's.** The input method composes it, and a page's
content asks for both presses as keys (`dead_keys`): the dead key's with no
text, which WebKit names `Dead`, and the press that ends it with the
character composed, given to WebKit as that character's keyval, so the page
sees `é` and not `e`. The preedit between them goes nowhere: WebKit makes
an `Unidentified` keydown of anything an input method does apart from a key.
WPE's own keymap is left as it is: a key's `code` comes from its keycode
and its `key` from GDK's keyval, both right on a layout other than US.

**What the core is asked, and what the page is told.** WPE WebKit lets
Portal answer a navigation, a response, a download's file and a request
for the camera or microphone later: each crosses to Emacs's thread, where
the core answers, and the answer back. A window a page asks for WebKit
wants at once, made from the opener's web view, so WebKit's thread waits
while Emacs's asks the core, which has the window's view made with no web
view yet; WebKit's thread then makes it. Emacs's thread never waits on
WebKit's meanwhile: when it already is, opening or closing another view,
it refuses the window instead, and the page gets none. A window shares its
opener's web process, which ends with the last of them.

WPE WebKit does not say which frame posted a message or asks to navigate.
So a hosted app's bridge is a script in a world of its own, in the top
frame only, which no other frame's script can reach: the page's
`portalBridge.postMessage` hands it the message by an event on the
document, and it checks that the message is a JSON object and posts it on.
The core's links script runs in another world. A link the user clicks
counts as the main frame's navigation, decided before its site answers;
any other navigation is asked about again as its response comes, which
WebKit says is the main frame's or not: a hosted app's script that moves
its page to another site is caught there, and the site opens in the
browser.

A find puts the selection where finding starts, from what is on screen,
with a script of its own world, as macOS does, and WebKit then selects the
next match and counts them; it does not say which of them is selected, so
the index is unknown, as with macOS's public find. Both restore the selection
after WebCore clears it on failure. Appearance is WebKit's dark mode,
which is the process's, its primary display's setting, so every page
shows the appearance set last; the system's is the desktop's, which the
XDG desktop portal says and terminals follow too. Opacity below 1 clears
the page's background, so WebKit's frames carry alpha, which the
compositor blends with Emacs's pane under the view. WPE WebKit has no
printing at all: printing fails, saying so.

**Closing a page** goes: an offer still waiting answered "not used"; the
presenter forgets it; the view's surface destroyed; its downloads
cancelled, each ending in its own time, its file removed; its WebKit
view's process ended, unless a window it opened or its opener still shares
it, and the view released, on WebKit's thread, which Emacs's waits for;
the stage's buffers destroyed, the frames they held given back to WebKit.
