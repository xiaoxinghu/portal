/* SPDX-License-Identifier: GPL-3.0-or-later */
/* The platform interface of Portal's Emacs module.

   The C core in native/Core is the module's portable part.  emacs.c
   registers the Lisp interface (docs/adr/0002), converts arguments and
   results, and signals errors.  views.c owns every Portal view's identity
   and lifecycle, input.c decides who gets each key press, terminals.c keeps
   the rules of terminal views, fed.c those of a fed terminal, web.c those
   of web views and the bridge,
   shortcuts.c the system-wide shortcuts,
   status.c where the status panel goes, rex.c the connections to Rex
   servers, and channel.c owns the pipe that carries records to Emacs.
   The platform implements the operations below: the production module links
   the macOS backend, native/Backend.swift, or on Linux the one in native/Linux,
   and the core's tests link test/portal-fake-backend.c.  Nothing here knows
   about Emacs values or a UI toolkit.

   Every operation is a primitive (docs/adr/0003): something a platform must
   do, which the core cannot build from the others.  Portal's rules stay in
   the core, which the platform tells what happened with the calls at the
   end of this file.

   Threads: the core calls each operation synchronously, on the thread that
   runs the Emacs module call.  A backend may require a particular thread and
   fail otherwise; the macOS backend requires the main thread.  The platform
   calls into the core, below, only on that thread too.

   Borrowed data: a portal_string, and any array argument, belongs to the
   caller and is valid only until the call returns.  A portal_string is UTF-8
   with an explicit length, which may include NUL bytes; it is also
   NUL-terminated.  The callee copies whatever it keeps.

   Owned data: text an operation returns was allocated with malloc, and the
   core frees it.  It is valid UTF-8.  Structured results are JSON.

   Errors: an operation returns true on success.  On failure it returns false
   and sets *error to a message for a Lisp `error' signal, leaving its other
   outputs unset.

   Callbacks: none into Emacs.  Native work that outlives a call uses copies,
   and native notifications reach Emacs as records through the core's pipe, so
   no native code retains an Emacs environment or value.  The platform may
   call the core's functions at the end of this file whenever it runs on the
   module thread, with borrowed arguments, even from inside an operation the
   core called, except where a function says otherwise; they never reach
   Emacs.  The core in turn may call operations from inside those calls: a
   hosted app's link to a local file, for example, first gives Emacs the
   keyboard with portal_view_unfocus. */
#ifndef PORTAL_H
#define PORTAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* Borrowed UTF-8. */
typedef struct portal_string {
    const char *data;
    size_t length;
} portal_string;

/* Owned UTF-8: DATA was allocated with malloc. */
typedef struct portal_text {
    char *data;
    size_t length;
} portal_text;

/* One entry of portal--open's options plist, such as :directory "~/",
   :points 14 or :quick t.  Entries keep the plist's order; a later duplicate
   name wins. */
typedef struct portal_option {
    portal_string name; /* Without the leading colon. */
    bool is_string;
    portal_string string; /* When IS_STRING. */
    bool is_number;
    double number; /* When IS_NUMBER. */
    /* False for nil, true for t and for a number, so that any non-nil
       value that is not a string counts as true, as in Lisp. */
    bool flag;
} portal_option;

/* A rectangle in a frame, in Emacs's frame pixels, as
   `window-inside-pixel-edges' measures them: the origin is the top left of
   the frame's native content area, and y grows downward.  WIDTH and HEIGHT
   are positive, and every value fits in 32 bits.  The platform converts it
   to its own coordinates and scale; on macOS, Emacs's pixels are AppKit
   points, so only the y axis flips.  Screens and the status panel use the
   same type on another plane; see portal_screens. */
typedef struct portal_rect {
    int64_t x, y, width, height;
} portal_rect;

/* One dedicated launcher frame, independent of the Portal view registry.
   Attach moves a new hidden Emacs frame's content into a platform panel; it
   refuses a second attachment. The caller checks the supported Emacs build
   first and MUST detach before Emacs deletes the frame. Detach and hide are
   idempotent. Show uses logical points, centered in the pointer screen's usable
   area (SCREEN=-1), or the current screen index; a missing index falls back to
   the pointer. WIDTH is at least 200 and HEIGHT positive: the caller chooses a
   height its Emacs frame can legally have. Positive DX/DY mean right/down. The
   platform clamps to the screen, and reapplies placement when displays change.
   Describe returns JSON.
   No environment, Lisp value, or Portal view target is retained here. */
bool portal_launcher_attach(portal_string title, portal_text *error);
/* Capture the frontmost application BEFORE creating/selecting an Emacs frame.
   Repeated preparation while presented retains the original application. */
bool portal_launcher_prepare(portal_text *error);
bool portal_launcher_show(int64_t width, int64_t height, int64_t dx, int64_t dy,
                          int64_t screen, bool shadow, int64_t radius, portal_text *error);
/* Layout only, never presentation: resize the panel of presentation SESSION
   (the counter Describe reports as "session") to positive HEIGHT logical
   points, chosen as for Show. Its screen, left edge, width and top edge stay;
   the bottom edge is clamped to that screen's usable area. The session, focus
   and first responder are unchanged. A stale SESSION, a hidden panel or an
   unchanged rectangle does nothing. A display change centers the fitted height
   again, and later fits keep that new top edge. */
bool portal_launcher_fit(uint64_t session, int64_t height, portal_text *error);
/* RESTORE_FOCUS requests cancellation focus restoration, only while the panel
   still owns the keyboard. Success and click-away hide without activation. */
bool portal_launcher_hide(bool restore_focus, portal_text *error);
bool portal_launcher_detach(portal_text *error);
bool portal_launcher_describe(portal_text *state, portal_text *error);

/* A view kind (CONTEXT.md). */
typedef enum portal_kind { PORTAL_WEB, PORTAL_TERMINAL } portal_kind;

/* A native view, opaque to the core. */
typedef struct portal_view portal_view;

/* Native views.  The core owns every view from create to destroy, and never
   passes a view to the platform after destroying it: it resolves each Lisp
   target to its view, checks the view's kind, and keeps the bookkeeping that
   every kind shares: its identity, whether it is attached, and where.  Each
   primitive either does all it says or, on failure, changes nothing.  Only
   create and attach fail for reasons of their own; any primitive fails when
   the platform cannot run it at all, such as on the wrong thread.

   Create a view of KIND from OPTIONS, detached, with its page or session
   running.  TARGET, such as "web:3", names it in the records it sends; it is
   never reused.  On failure, the platform has already released anything it
   made.  Destroying VIEW ends its page or session, wherever it is; the core
   destroys each view once, when Lisp closes it. */
bool portal_view_create(portal_kind kind, portal_string target, const portal_option *options,
                        size_t count, portal_view **view, portal_text *error);
bool portal_view_destroy(portal_view *view, portal_text *error);
/* Attach VIEW to the frame whose title is FRAME now, at RECT.  The title is
   temporary and unique (docs/adr/0002), so a platform finds the frame again on
   every call and keeps nothing that could go stale.  VIEW may be detached or
   attached to this or another frame; it moves in one step, keeping its page
   or session.  A failed attach, such as for a frame that is gone, leaves VIEW
   where it was. */
bool portal_view_attach(portal_view *view, portal_string frame, portal_rect rect,
                        portal_text *error);
/* Detach an attached VIEW, keeping its page or session and its last size.
   Where a detached view lives is the platform's business: macOS parks it in
   an offscreen window. */
bool portal_view_detach(portal_view *view, portal_text *error);
/* Describe VIEW as a JSON object of flags, integers, integer arrays and
   strings: only what the platform alone knows, such as a page's title or a
   terminal's grid.  The core adds the view's "id", "kind", "visible" and
   "edges", so the platform never reports those. */
bool portal_view_describe(portal_view *view, portal_text *state, portal_text *error);
/* Emacs has drawn its frames as every attach and detach since the last call
   left them: the platform may show those changes now.  Emacs asks for a
   view's place while it lays its panes out, before it draws them.  A
   platform whose views would otherwise reach the screen before or after
   Emacs's own drawing holds both back from an attach or a detach until
   this call, and then for as long as it chooses, so that they change
   together; it never waits for a call that may not come.  macOS shows a
   view's new place with its window's next update, as it shows Emacs's
   drawing, and does nothing here. */
bool portal_frames_drawn(portal_text *error);
/* Take a still of VIEW: a picture of what it shows now, at its own size in
   its screen's pixels, drawn at OPACITY, from 0 to 1, over BACKGROUND, a
   color as 0xRRGGBB in sRGB, both of which the core has checked, and
   encoded as a PNG.  A still is a copy: nothing VIEW draws later shows in
   it.  Report it with portal_view_still_taken, below, and TOKEN, the
   core's name for this still, never 0 and never reused: during this call
   or after it returns.  Report no still, with no bytes, when VIEW has no
   true picture to give now: a page whose load has not ended, of which a
   still is blank, or a view that has drawn nothing yet.  Only the macOS
   backend takes stills so far; Linux's fails, saying so. */
bool portal_view_still(portal_view *view, uint64_t token, uint32_t background, double opacity,
                       portal_text *error);

/* Web views.  The core decides what a web view loads and how, where its page
   may navigate, which messages cross the bridge, and how large each site's
   pages show (native/Core/web.c); the platform loads pages, delivers
   messages, finds text, and reports what pages do through the calls into
   the core below.  A page's URL, title, loading state and
   errors come from portal_view_describe.

   A web view's options, passed to portal_view_create, are :hosted, a flag
   or a string, for a hosted app, whose view keeps no data between sessions
   and runs the bridge and the links script; :appearance, which the core
   has checked is "light", "dark" or false, starting the view in that
   portal_appearance, below: false for the system's; and :opacity, which
   the core has checked is false or, in a hosted view, a number from 0 to
   1, starting the view at that opacity, as portal_web_set_opacity says:
   false for a view that never takes one.  The platform ignores any other
   option.

   Load URL in WEB as a new document, adding it to WEB's history.  The core
   has checked that URL is an absolute http, https, file, data or about URL,
   and passes it as portal_web_parse_url spelled it.  A file URL may read the
   other files in its directory. */
bool portal_web_load(portal_view *web, portal_string url, portal_text *error);
/* Parse URL as this platform's web views do, and return in *PARSED how the
   platform spells the result, as it spells the URLs it reports to the core:
   characters such as spaces percent-encoded, and the host and port as
   parsed, such as a Unicode host in punycode, example.com for %65xample.com
   and 80 for 080.  The core keeps and compares URLs only in this
   spelling, so one parser, the platform's, decides when two are the same.
   Fails for a URL the platform cannot parse. */
bool portal_web_parse_url(portal_string url, portal_text *parsed, portal_text *error);
/* A step through a web view's history. */
typedef enum portal_history { PORTAL_BACK, PORTAL_FORWARD, PORTAL_RELOAD } portal_history;
/* Go back or forward in WEB's history, doing nothing where there is no page
   to go to, or load its page again without a new history entry. */
bool portal_web_go(portal_view *web, portal_history step, portal_text *error);
/* Pass JSON, which must be a JSON object, to the page in WEB, as the argument
   of its portalBridge.receive (docs/editor-bridge.md).  The argument crosses
   as data, never as script text.  Delivery finishes after this call returns;
   if it fails, such as when the page defines no receive function, call
   portal_web_failed with TOKEN.  Fails at once, changing nothing, for JSON
   that is not an object. */
bool portal_web_post(portal_view *web, portal_string json, uint64_t token, portal_text *error);
/* The appearance a web view's pages see, as CSS's prefers-color-scheme and
   the colors of their controls: the system's, following its changes, or
   always light or dark.  The system's is the user's own setting, whatever the
   window around the view shows: on macOS, an Emacs frame may force its own. */
typedef enum portal_appearance {
    PORTAL_APPEARANCE_SYSTEM,
    PORTAL_APPEARANCE_LIGHT,
    PORTAL_APPEARANCE_DARK,
} portal_appearance;
/* Show WEB's pages in APPEARANCE from now on, including the page on screen,
   without loading it again. */
bool portal_web_set_appearance(portal_view *web, portal_appearance appearance,
                               portal_text *error);
/* Show the background of WEB's pages at OPACITY, from 0 to 1, which the
   core has checked, from now on: the page on screen, without loading it
   again, and each page it loads later.  WEB is a hosted view created with
   an :opacity.  At 1 the view draws its backing behind the page as any
   other web view does.  Below 1 it draws none, nor any behind the page's
   overscroll, and the page learns OPACITY as the CSS custom property
   --portal-view-opacity on its root element before any of its own script
   runs, which the page's stylesheet applies to its own background: what is
   behind the view shows through it. */
bool portal_web_set_opacity(portal_view *web, double opacity, portal_text *error);
/* Create a web view, detached, for the window the page in OPENER asked for
   with portal_web_window, below, passing REQUEST through.  The platform
   makes it from REQUEST, as its toolkit may require: on macOS, WebKit's
   configuration for the window, which keeps OPENER's data store and gives
   the new page its opener.  The new view starts in OPENER's appearance,
   and loads what the page asked for by itself.  TARGET names it, as for
   portal_view_create, and it is the core's to destroy in the same way. */
bool portal_web_create_window(portal_view *opener, portal_string target, void *request,
                              portal_view **view, portal_text *error);
/* Equal origins reuse the same starting caret, even if a later edit
   replaces the first waiting request. Only typing may be coalesced. */
typedef struct {
    uint64_t token, origin;
    unsigned limit;
    bool backward, case_sensitive, typing;
    bool recount; /* Count the preceding search without moving its selection. */
} portal_find;

/* A move needs the match before it. A recount needs the search it
   accepts. Only a newer edit can discard a pending edit. */
static inline bool portal_find_replaces(portal_find next, portal_find pending)
{
    return next.typing && pending.typing && next.origin == pending.origin;
}

/* Script body for the isolated find world, shared by both WebKits. */
portal_string portal_web_find_script(void);

/* Find TEXT, which is not empty, in WEB's page as the platform's own find
   in page does, and highlight the match its way: the next match after the
   page's selection, or the previous one when REQUEST.backward, wrapping at
   the ends and ignoring case unless REQUEST.case_sensitive. Leave the keyboard
   where it is.  Finding finishes after this call returns: report how it
   went with portal_web_found and REQUEST.token, counting up to REQUEST.limit. */
bool portal_web_find(portal_view *web, portal_string text, portal_find request, portal_text *error);
/* Finding in WEB's page is done for now: clear what finding shows in it,
   such as the highlighted matches, and leave its selection where the last
   find left it, for the next find to start from. */
bool portal_web_find_done(portal_view *web, portal_text *error);
/* Show WEB's pages at FACTOR times their size, such as 1.5, from now on,
   including the page on screen, without loading it again.  The page lays
   itself out again for its smaller or larger viewport, as a browser's zoom
   does.  A new view starts at 1. */
bool portal_web_set_zoom(portal_view *web, double factor, portal_text *error);
/* Print WEB's page.  With a null FILE, show the system's print panel for
   it, as a browser does, on the frame WEB is attached to, which the core
   has checked: the user chooses a printer and settings, and prints or
   cancels, and the platform reports nothing.  Detaching or destroying WEB
   cancels a panel still open.  Otherwise print the page, as printing it on
   paper of the user's default size would lay it out, to FILE, an absolute
   path, as a PDF of those pages, replacing any file there, showing no
   panel, whether or not WEB is attached.  That printing finishes after this
   call returns: report it with portal_web_printed and FILE. */
bool portal_web_print(portal_view *web, const portal_string *file, portal_text *error);
#ifdef PORTAL_WEB_TOOLKIT
/* What a toolkit gives a web view, where the platform's web engine has
   none and Emacs is its toolkit: only Linux's backend, with WPE WebKit.
   The bindings offer these as portal--web-answer and portal--web-clipboard
   only where PORTAL_WEB_TOOLKIT is defined, as the Linux module's build
   does.

   Answer QUESTION, which WEB's page asked Emacs with portal_web_ask:
   CHOICE is the index of the choice the user made, the first button or an
   item of a menu, or -1 for a question dismissed, and TEXTS, COUNT of them,
   what the user wrote or chose besides, as a prompt's text or the files
   chosen.  A question the page no longer waits on, as when it has gone to
   another page, takes no answer, and that is no failure. */
bool portal_web_answer(portal_view *web, uint64_t question, int64_t choice,
                       const portal_string *texts, size_t count, portal_text *error);
/* Emacs has taken the clipboard, which holds *TEXT: pages paste *TEXT from
   now on, until the clipboard changes again; or, for a null TEXT, Emacs no
   longer owns it, and pages paste what it holds now.  Emacs serves its own
   selection to other programs, but the toolkit's clipboard in its own
   process cannot read it, so Emacs says what it holds, and when it stops
   holding it. */
bool portal_web_clipboard(const portal_string *text, portal_text *error);
#endif

/* Terminal views.  The core implements the terminal Lisp functions with
   these primitives, each on one terminal, and keeps Portal's rules: it checks
   a terminal's options before creating it, and a theme's name against
   portal_terminal_list_themes before applying it to any terminal.  A
   terminal's options, passed to portal_view_create, are :directory, the
   working directory, a string; :command, a shell command line to run instead
   of the login shell, a string or false; :argv, a JSON array containing a
   program name or path and literal arguments to run through the user's
   interactive login shell, a string or false, mutually exclusive with
   :command; :theme, a name the platform lists, or false for the default;
   :dark-theme, a name the platform lists, shown in place of :theme while
   the terminal's appearance is dark, or false for :theme's in both, given
   only with a :theme;
   :points, the size of its text, a number, which the platform passes
   through portal_terminal_points, or false for PORTAL_TERMINAL_POINTS;
   :opacity, that of its background, a number from 0 to 1, or false for 1,
   as portal_terminal_set_opacity says; :quick, a flag; and :fed, a flag,
   below. The shell loads startup files
   and resolves the program; no Lisp environment snapshot is passed to the
   platform.

   A fed terminal, one created with :fed, runs no process and has no pty:
   its program runs elsewhere, such as in a Rex server's block, and the
   core is its pty.  The core keeps its rules (native/Core/fed.h): the
   order of its output and of the grids that output is laid out for, where
   the terminal goes in its pane, and when its program's output must wait.
   The platform parses what the core gives it, says how much waits, and
   puts the terminal where the core says, with the fed terminal's
   primitives below; it tells the core its pane, its cell, each grid it
   takes and each crossing of its backlog's marks, with the calls at the
   end of this file.  What it would write to its program, the keys it
   encodes, its mouse reports, pastes and its own reports, such as focus
   changes, it gives the core with portal_terminal_input.  It answers no
   query in its output, as whoever produced that output has answered it: a
   second answer would reach the program as typing.  It takes neither
   :command nor :argv, its :directory is
   optional, and it never exits by itself.  It describes no "title",
   "pwd", "program" or "exited" and reports no change of them: the core
   describes those of the program it is fed from (rex.h).

   A terminal describes itself with "ready", whether its engine can draw and
   take input; "title", which the running program may set, "" until it does;
   "pwd", the working directory the running program last reported from this
   host, "" until it does; "program", the executable of the process group in
   the foreground of its pty, the shell at a prompt and the program while one
   runs, "" until known and once its process has ended; "columns" and "rows",
   its grid, 0 until known; "points", the size of its text, a number that
   may be fractional, 0 until known;
   and "exited", whether its process has ended.
   Nothing announces that a shell started a program, so a platform samples
   "program" at each report and about once a second.  Report each change of
   title, working directory, program or exit with portal_terminal_changed,
   below.  A process
   that exits leaves its view open, showing its last output, until Lisp
   closes it; destroying a view ends its process.  Any other fact a platform
   describes, such as macOS's "layer", the class of the renderer's layer, is
   a diagnostic for tests.

   List the names of the themes the terminal engine offers, in any order:
   *NAMES is an array of *COUNT texts, allocated with malloc like each text,
   and the core frees them all. */
bool portal_terminal_list_themes(portal_text **names, size_t *count, portal_text *error);
/* Describe the terminal engine as a JSON object, starting it first if it has
   not started: its "engine", such as "ghostty", its "version", the "mode"
   it was built in and the directory of "resources" it reads.  Only Linux's
   backend has it so far, where the engine is Portal's own build of Ghostty;
   the bindings offer it as portal--terminal-engine only where
   PORTAL_TERMINAL_ENGINE is defined, as the Linux module's build does.  The
   macOS module's Ghostty is the libghostty-spm release its pin names. */
bool portal_terminal_engine(portal_text *json, portal_text *error);
/* Apply to TERMINAL the theme LIGHT while its appearance is light and DARK
   while it is dark, both names the platform listed, and the same name for a
   theme fixed in both; or, with both null, the default theme, which may
   follow the appearance too.  A terminal's appearance is the system's, or
   what the platform's window for it says, and the terminal follows its
   changes by itself. */
bool portal_terminal_apply_theme(portal_view *terminal, const portal_string *light,
                                 const portal_string *dark, portal_text *error);
/* Show TERMINAL's background at OPACITY, from 0 to 1, which the core has
   checked, from now on, whatever theme or text size it is given later: the
   theme's background at that opacity, so that what is behind the view shows
   through it, and its text, cursor, selection and the cells a program gives
   a background of their own solid.  A fed terminal's pane, beside its grid,
   is the theme's background at the same opacity, and the grid shows no seam
   against it. */
bool portal_terminal_set_opacity(portal_view *terminal, double opacity, portal_text *error);
/* Show TERMINAL's text at POINTS, which may be fractional and which the
   core has clamped to PORTAL_TERMINAL_MIN_POINTS to
   PORTAL_TERMINAL_MAX_POINTS, from now on, whatever theme it is given
   later.  Its grid reflows, which it describes as new "columns" and
   "rows". */
bool portal_terminal_set_text_size(portal_view *terminal, double points, portal_text *error);
/* Paste TEXT as the user's paste, bracketed if the running program asked. */
bool portal_terminal_paste_text(portal_view *terminal, portal_string text, portal_text *error);
/* Press and release the Enter key. */
bool portal_terminal_press_enter(portal_view *terminal, portal_text *error);
/* Read all of TERMINAL's text, its scrollback and screen.  macOS reads it by
   selecting everything, and leaves that selection active. */
bool portal_terminal_read_text(portal_view *terminal, portal_text *text, portal_text *error);
/* A motion needs only the live geometry, without describing the whole
   view or acknowledging an outstanding terminal change. */
typedef struct portal_grid {
    int64_t columns, rows, offset, total;
} portal_grid;
bool portal_terminal_grid(portal_view *terminal, portal_grid *grid, portal_text *error);

/* Copy mode uses inclusive, zero-based cells in the whole screen, including
   scrollback. A negative point clears the highlight. Scroll to an absolute
   row, or by a signed number of prompts. An empty query ends the search. */
bool portal_terminal_read_cells(portal_view *terminal, int64_t columns, int64_t first, int64_t last, portal_text *text, portal_text *error);
bool portal_terminal_highlight(portal_view *terminal, int64_t columns, int64_t anchor, int64_t point, portal_text *error);
bool portal_terminal_scroll(portal_view *terminal, int64_t row, bool prompt, portal_text *error);
bool portal_terminal_find(portal_view *terminal, portal_string query, portal_text *error);
bool portal_terminal_find_step(portal_view *terminal, bool backward, portal_text *error);

/* A fed terminal's primitives, which the core's rules for it call
   (native/Core/fed.h).  Each fails, changing nothing, on a terminal that
   is not fed.

   Parse LENGTH bytes of TERMINAL's program's output, which may be any
   bytes, after the bytes given before them: off the module thread, in
   order, answering no query in them.  It returns without waiting for them
   to be parsed. */
bool portal_terminal_parse(portal_view *terminal, const char *bytes, size_t length,
                           portal_text *error);
/* Return once every byte given to TERMINAL with portal_terminal_parse has
   been parsed, or never will be, as when its engine is gone. */
bool portal_terminal_drain(portal_view *terminal, portal_text *error);
/* How many bytes given to TERMINAL with portal_terminal_parse wait to be
   parsed, in *BYTES. */
bool portal_terminal_pending(portal_view *terminal, size_t *bytes, portal_text *error);
/* Where a fed terminal goes in its pane, in the pane's units, AppKit's
   points or GTK's logical pixels.  X and Y are the rectangle's bottom-left
   corner from the pane's, with y growing upward, as AppKit has it; TOP is
   the same rectangle's top edge from the pane's top, with y growing
   downward, as GTK and Wayland have it.  Y is negative when the rectangle
   hangs below the pane, TOP when it rises above it.  FROM_BOTTOM says
   which corner of the pane the rectangle hangs from: a frame the terminal
   drew for another size, before or after it, hangs from the same corner,
   its bottom-left one or else its top-left. */
typedef struct portal_pane_rect {
    double x, y, width, height, top;
    bool from_bottom;
} portal_pane_rect;
/* Size TERMINAL to RECT and put it there in its pane, from now on, at its
   text size, never scaled: clipped by the pane, and with the theme's
   background, at the terminal's opacity, wherever the pane shows no
   terminal.  The core gives either the pane itself or a rectangle sized to
   a grid of the terminal's and hung from the pane's top-left corner, as a
   local terminal's grid is, or from its bottom-left, so that the prompt
   and cursor of a grid another client sizes stay in view.  Until the core
   first places it, which it does once the view is created, a fed terminal
   fills its pane, as an engine may need a size to start. */
bool portal_terminal_place(portal_view *terminal, portal_pane_rect rect, portal_text *error);
/* While HOLD, keep the frame TERMINAL shows now on the screen, where it is
   in its pane, whatever its engine draws and wherever the terminal is
   placed meanwhile; the pane beside it shows the theme's background.  With
   HOLD false, show the engine's latest frame at once.  The core holds a
   fed terminal's frame across a change of its grid, for a third of a
   second at most (native/Core/fed.h). */
bool portal_terminal_hold_frame(portal_view *terminal, bool hold, portal_text *error);
/* The size of a terminal's text, in points: the one it starts at without
   :points, and the smallest and largest it is shown at; and two numbers of
   a fed terminal. */
enum {
    /* A fed terminal's output waiting to be parsed, in bytes, past which
       its program waits, until it is down to the low mark again. */
    PORTAL_TERMINAL_BACKLOG = 1 << 19,
    PORTAL_TERMINAL_BACKLOG_LOW = PORTAL_TERMINAL_BACKLOG / 4,
    /* The padding a platform gives Ghostty inside a terminal, on each side,
       in points, with window-padding-x and -y, and window-padding-balance
       off: the core's geometry of a fed terminal counts on it.  Every
       terminal has it, fed or not. */
    PORTAL_TERMINAL_PADDING = 2,
    PORTAL_TERMINAL_POINTS = 14,
    PORTAL_TERMINAL_MIN_POINTS = 6,
    PORTAL_TERMINAL_MAX_POINTS = 72,
};

/* Input, for a view of any kind.  The core decides what each key press in a
   view does (native/Core/input.c): the view's app gets it, one of the view's
   shortcuts runs, or it starts a handoff, in which Emacs reads and runs a
   command (docs/terminal-input-bridge.md).  The platform captures keys,
   moves the keyboard, and keeps the native events: the core sees only
   portal_chord values, never replays them.

   Give VIEW the keyboard, if it is attached; or, if VIEW has the keyboard,
   return it to Emacs.  Either reports what changed with portal_input_focus
   before it returns, so the core knows the result. */
bool portal_view_focus(portal_view *view, portal_text *error);
bool portal_view_unfocus(portal_view *view, portal_text *error);
/* The key events VIEW holds, from a press the core answered
   PORTAL_KEY_HOLD (below): that press, its trigger, and the events after it.
   With REPLAY, deliver the events after the trigger again, in order, ahead
   of any new ones, as if they had just happened, and stop holding them; VIEW
   keeps its trigger.  Without, discard them all, trigger included.  Holding
   nothing, either does nothing. */
bool portal_view_replay(portal_view *view, bool replay, portal_text *error);
/* Deliver VIEW's trigger to the app, as a real press and release of that
   key where VIEW's keyboard input goes.  The core gives VIEW the keyboard
   first.  Fails if VIEW holds no trigger. */
bool portal_view_literal(portal_view *view, portal_text *error);
/* Copy what is selected in VIEW's app to the system clipboard, as the app's
   own Copy command does; with nothing selected, do nothing.  Paste the
   system clipboard where VIEW's keyboard input goes, as the app's own Paste
   command does: a terminal pastes text, bracketed if its program asked. */
bool portal_view_copy(portal_view *view, portal_text *error);
bool portal_view_paste(portal_view *view, portal_text *error);

/* Message sockets, for the core's Rex connections (native/Core/rex.c).  A
   message socket is a connection to a server on this machine that carries
   text messages both ways: a WebSocket (RFC 6455) over a Unix domain socket,
   which no system WebSocket client dials.  What the messages say is the
   core's business and Lisp's; the platform knows nothing of Rex.

   SOCKET is the core's name for the connection, never 0 and never given to
   another one.  Open starts connecting to the Unix socket at PATH and asking
   it for RESOURCE, such as "/api/control", with the subprotocol PROTOCOL,
   and returns at once: the platform dials, upgrades and reads off the
   module thread, so a server that answers slowly or never holds nothing up.
   Open fails only when it cannot start, as for a PATH too long for a socket
   address.  A BINARY socket carries bytes instead of text: its messages,
   both ways, are WebSocket binary messages, which may hold any bytes, and
   a text message from the server ends it as a broken protocol would.

   Send queues TEXT as one message.  Messages go out in the order they were
   sent, those sent before the connection is up once it is, and none after
   it has ended; sending never waits for the server.

   What arrives stays with the platform until the core reads it.  Read sets
   *MESSAGES to the *COUNT messages that arrived since the last read, oldest
   first, an array allocated with malloc like each text, which the core
   frees; a message is whatever text the server sent, with invalid UTF-8
   replaced, or on a binary socket the bytes it sent, as they are.  Read sets *ENDED to whether the connection has ended, so that
   these messages are its last, and then *REASON to why, for people: the
   server could not be reached, refused the upgrade, closed the connection,
   broke the protocol, or went away; and *CODE to the status of the
   server's close frame, such as 1000, or 0 when the connection ended
   without one, as when it dropped.  A connection ends once, and nothing
   arrives after it; otherwise *REASON stays unset and *CODE 0.

   What arrives on a binary socket and has not been read is bounded: past
   PORTAL_SOCKET_UNREAD bytes, the platform stops reading the socket until
   the core reads, so a core that stops reading holds the server back.

   Wait returns once Read would return a message or the end, or after
   MILLISECONDS, whichever comes first, and sets *READY to which: the one
   primitive that blocks the module thread, for a caller that needs an
   answer before going on.

   Close ends the connection, telling the server if it is up, and forgets
   SOCKET: the platform drops what the core has not read and reports nothing
   more for it.  The core closes every socket it opened, an ended one too.

   When a message or the end is ready to read on a socket that had nothing
   to read, call portal_socket_ready, below, from the platform's event loop
   on the module thread; never from inside one of these operations. */
bool portal_socket_open(uint64_t socket, portal_string path, portal_string resource,
                        portal_string protocol, bool binary, portal_text *error);
bool portal_socket_send(uint64_t socket, portal_string text, portal_text *error);
bool portal_socket_read(uint64_t socket, portal_text **messages, size_t *count, bool *ended,
                        int *code, portal_text *reason, portal_text *error);
enum { PORTAL_SOCKET_UNREAD = 1 << 20 };
bool portal_socket_wait(uint64_t socket, uint64_t milliseconds, bool *ready, portal_text *error);
bool portal_socket_close(uint64_t socket, portal_text *error);

/* Timers, implemented by the platform.  Call portal_timer_fired(TOKEN) once,
   from the platform's event loop on the module thread, no sooner than
   MILLISECONDS from now; never from inside this call.  A timer cannot fail
   and is never cancelled: the core cancels one by ignoring its token when it
   fires.  The core chooses TOKEN, which is never 0 and never reused. */
void portal_timer_start(uint64_t token, uint64_t milliseconds);

/* System-wide hot keys, for the core's shortcuts (shortcuts.h).  KEY is a
   physical key, by its position on a US keyboard whatever the input source:
   an uppercase letter 'A' to 'Z', a digit '0' to '9', ' ' for Space,
   PORTAL_ESCAPE_KEY, or PORTAL_FUNCTION_KEY + N for function key FN, N from
   1 to 20.  MODIFIERS are the portal_modifier bits held with it, exactly,
   and include Control, Meta or Super unless KEY is Escape.  Register fails,
   saying why, when the system or another application has the chord; the core never registers one chord under two
   hot keys.  HOTKEY is the core's name for the registration, never 0 and
   never given to another one, which the platform reports presses and
   releases with.  Registering HOTKEY again with its own chord restarts it:
   the platform keeps the chord, and reports nothing that happened before,
   such as a press still waiting in the system's queue.  Once unregister
   returns, the platform reports nothing more for HOTKEY. */
enum { PORTAL_ESCAPE_KEY = 0x1b, PORTAL_FUNCTION_KEY = 0x100 };
bool portal_hotkey_register(uint64_t hotkey, uint32_t key, uint32_t modifiers,
                            portal_text *error);
bool portal_hotkey_unregister(uint64_t hotkey, portal_text *error);

/* Press and release KEY with exactly MODIFIERS, the portal_modifier bits, in
   whatever application is frontmost, which may be Emacs: keys or modifiers
   the user still holds do not join the chord.  KEY is as for
   portal_hotkey_register, but a letter or digit names a character, not a
   position on a US keyboard: the key that types it, ignoring case, in the
   current keyboard layout, with Command held when MODIFIERS include Super,
   as an application matching the chord to its shortcuts reads it.  Finding
   that key is the platform's job.  Fails, posting nothing, when no key
   types the character, or when the system would drop the events, as macOS
   does without Accessibility permission; asking the user for a permission
   then is the platform's business too.  The events are only posted: the
   application handles them after this returns, or ignores them. */
bool portal_key_post(uint32_t key, uint32_t modifiers, portal_text *error);

/* The screens, for the core's status panel (status.h).  Each screen's AREA
   is the part windows may use, without menu bars or docks, in logical points
   on one plane for all screens: the origin is the top left of the primary
   screen, the one with the menu bar, and y grows downward.  The primary
   screen comes first, and exactly one screen, the one under the pointer, has
   POINTER set.  *SCREENS was allocated with malloc and the core frees it;
   *COUNT is at least 1. */
typedef struct portal_screen {
    portal_rect area;
    bool pointer;
} portal_screen;
bool portal_screens(portal_screen **screens, size_t *count, portal_text *error);

/* What a status means, which decides how the platform marks it: an icon or a
   color, and for PROGRESS an animation, such as a spinner.  NEUTRAL has no
   mark. */
typedef enum portal_status_tone {
    PORTAL_STATUS_NEUTRAL,
    PORTAL_STATUS_PROGRESS,
    PORTAL_STATUS_SUCCESS,
    PORTAL_STATUS_WARNING,
    PORTAL_STATUS_ERROR
} portal_status_tone;

/* The status panel: one small panel, above every application's windows and
   on every Space, that shows TEXT, such as what a command running in the
   background is doing.  The core decides its rectangle; how it looks inside
   it is the platform's.  The panel never takes the keyboard or the mouse:
   showing it changes neither the frontmost application nor where keys go.

   Measure sets *WIDTH and *HEIGHT to the size of a panel at most WIDTH wide,
   both positive, showing TEXT with TONE: as narrow as fits the text, wrapped
   to at most LINES lines, the last cut short if needed.  WIDTH and LINES are
   positive.  Show displays TEXT with TONE in RECT, a rectangle on the plane
   of portal_screens, wrapped to at most LINES lines and centered vertically,
   replacing what the panel showed, and shows the panel if hidden.  Hide hides
   it, and does nothing when it is hidden. */
bool portal_status_measure(portal_string text, portal_status_tone tone, int64_t width,
                           int64_t lines, int64_t *fitted_width, int64_t *height,
                           portal_text *error);
bool portal_status_show(portal_string text, portal_status_tone tone, portal_rect rect,
                        int64_t lines, portal_text *error);
bool portal_status_hide(portal_text *error);

/* Calls into the core, implemented by the core for the platform. */

/* Send Emacs the record "TYPE TARGET FIELD...", one line of COUNT + 2 words
   joined by spaces.  Each word is nonempty printable ASCII without spaces,
   and the line, with its newline, is at most PIPE_BUF bytes, so each write
   of it is atomic.  Records reach Emacs in the order they are sent: while
   the pipe is full or disconnected, a record waits with those sent after it
   and none is lost.  Returns false only for a record that will never be sent:
   malformed, too long, with no memory to hold it while it waits, or for a
   TARGET that names no open view, before create returns or once Lisp has
   closed it.  Payloads that may be longer stay with the platform, which
   announces them here. */
bool portal_notify(portal_string type, portal_string target, const portal_string *fields,
                   size_t count);
/* The still that portal_view_still asked of TARGET's view with TOKEN:
   LENGTH bytes of PNG, borrowed, or none, with a LENGTH of 0.  The core
   keeps a view's latest still for Emacs, in place of one Emacs has not
   taken, and tells Emacs with a "still TARGET" record, sending no other
   for that view until Emacs has taken the still.  It ignores a TOKEN that
   is not the last it asked TARGET's view with, and a target that names no
   open view, so a still that arrives late reaches nothing. */
void portal_view_still_taken(portal_string target, uint64_t token, const void *png,
                             size_t length);
/* The panel lost key status. Record: "launcher-blur SESSION". */
bool portal_launcher_blurred(uint64_t session);
/* A timer from portal_timer_start has fired. */
void portal_timer_fired(uint64_t token);
/* SOCKET, which had nothing to read, has a message or its end to read.  The
   core tells Emacs with a "rex ID" record, and sends no other for that
   connection until Emacs has received what waits.  The core ignores a
   socket it has closed. */
void portal_socket_ready(uint64_t socket);
/* The user pressed HOTKEY's chord, or released it, in any application.
   Report only what happened after HOTKEY was registered.  A press may repeat
   while the chord is held. */
void portal_hotkey_pressed(uint64_t hotkey);
void portal_hotkey_released(uint64_t hotkey);

/* What TARGET's terminal describes changed: its title, its working
   directory, its program or whether it exited.  The core tells Emacs with a "terminal TARGET" record,
   and sends no other for that view until Emacs has inspected it, so a
   program that retitles itself constantly never floods the pipe.  The core
   ignores a call for a target that names no open terminal. */
void portal_terminal_changed(portal_string target);
/* A command ended in TARGET's terminal: one its shell's integration marked
   from where its output starts to where it ends (OSC 133 C, then D), as the
   engine reports it.  STATUS is the exit status the engine gives for it, or
   negative when it gives none; NANOSECONDS is how long the engine timed it;
   TITLE is the terminal's title at this moment, "" when none was set,
   taken before whatever sets the next one, as the next prompt does.  Call
   it once for each such command, in the order they ended, and never for a
   fed terminal, whose output may be a replay of commands that ended long
   ago.  While Lisp has asked for that terminal's (terminals.h) the core
   keeps each for Emacs and tells it with a "command TARGET" record;
   otherwise it keeps nothing.  The core ignores a call for a target that names no open
   terminal, and one for a fed terminal.  Only the macOS backend calls it
   so far. */
void portal_terminal_command(portal_string target, int status, uint64_t nanoseconds,
                             portal_string title);
/* Whether the core would keep a command that ends now in some terminal.
   While it would not, a platform need not prepare one: with nobody
   following any terminal, a command that ends should cost nothing, not
   even a copy of its title. */
bool portal_terminal_commands_wanted(void);
/* TARGET, a fed terminal, would write LENGTH BYTES, any bytes, to its
   program: keys it encoded, a mouse report, a paste or a report of its
   own, as one write.  Writes reach the core in the order the terminal made
   them.  The core ignores a call for a target that names no fed terminal. */
void portal_terminal_input(portal_string target, const char *bytes, size_t length);
/* What a fed terminal TARGET tells the core's rules for it.  The core
   ignores a call for a target that names no fed terminal.

   Its pane is WIDTH by HEIGHT of the pane's units now, at SCALE pixels of
   the screen to each unit, and Ghostty pads the terminal with PADDING
   pixels on each side: its PORTAL_TERMINAL_PADDING points as Ghostty counts
   them, which on macOS is that many pixels at scale 1, 4 at scale 2, and on
   Linux 96 pixels to the inch kept whole, 5 at scale 2.  Told once known
   and at each change. */
void portal_terminal_pane(portal_string target, double width, double height, double scale,
                          double padding);
/* Its cell is WIDTH by HEIGHT pixels of the screen now, or 0 by 0 while it
   cannot say.  Told once known and at each change. */
void portal_terminal_cell(portal_string target, double width, double height);
/* Its engine has a grid of COLUMNS by ROWS cells now: the size it took
   after portal_terminal_place, or one on its way there.  Told at each
   change, on the module thread, though the engine may say it on a thread
   of its own. */
void portal_terminal_took_grid(portal_string target, uint32_t columns, uint32_t rows);
/* Whether the bytes waiting to be parsed, going from BEFORE to AFTER, rose
   past PORTAL_TERMINAL_BACKLOG or fell to PORTAL_TERMINAL_BACKLOG_LOW: a
   crossing, which the platform tells with portal_terminal_backlog.  It is
   pure, and unlike the other calls here may be called on any thread. */
bool portal_terminal_backlog_crossed(size_t before, size_t after);
/* Its output waiting to be parsed crossed a mark: the core reads
   portal_terminal_pending, and while more than the low mark waits, reads
   it again every 10 ms.  A crossing may be told late, and two in the other
   order than they happened. */
void portal_terminal_backlog(portal_string target);
/* POINTS, a terminal's text size from Lisp, clamped to
   PORTAL_TERMINAL_MIN_POINTS to PORTAL_TERMINAL_MAX_POINTS: the size a new
   terminal starts at.  Lisp derives sizes from Emacs's fonts, so one out of
   range is shown at the nearest limit, not refused; NaN is the smallest. */
double portal_terminal_points(double points);

/* Modifier keys, as Emacs names them.  Which keys are Meta and Super is the
   platform's business: on macOS, Option and Command. */
typedef enum portal_modifier {
    PORTAL_SHIFT = 1 << 0,
    PORTAL_CONTROL = 1 << 1,
    PORTAL_META = 1 << 2,
    PORTAL_SUPER = 1 << 3,
} portal_modifier;

/* A key press: CHARACTER, the Unicode code point the key types with Shift
   but no other modifier, such as 'b' for Control-B and '!' for Shift-1 on a
   US layout, or 0 for a key that types no single character; and the
   portal_modifier bits held.  The core ignores other bits, case, and Shift
   on a character Shift already made. */
typedef struct portal_chord {
    uint32_t character;
    uint32_t modifiers;
} portal_chord;

/* Whether CHORD is the configured return-to-Emacs key (Control-backtick until
   Lisp configures its own, as it does when the module loads). Check
   key-downs before holding or offering events, including
   during a handoff. On a match return focus and report portal_input_focus
   even if already unfocused, so the handoff ends without waiting for Lisp
   or the app. Releases and modifier changes never trigger escape. */
bool portal_input_is_escape(portal_chord chord);

/* What the platform does with a key press.  PASS: deliver it as it would
   without Portal.  TAKE: drop it.  HOLD: keep it as the view's trigger, and
   hold every key event after it in the view's window, in order, presses,
   repeats, releases and modifier changes alike, without asking the core,
   until portal_view_replay.  While a view holds a trigger, the key events in
   its window are its own, whichever view has the keyboard: the platform asks
   the core about each press there.

   OFFER: deliver it to the view's app, and hold every key event after it in
   the view's window, as for HOLD, until the app has handled it.  Only a web
   view's app is offered keys, as only its page knows whether it uses one.
   If the app used the press, deliver the held events again, in order, ahead
   of any new ones, as if they had just happened.  If not, call
   portal_input_unused with the press, and do what it answers.  An app that
   never answers, such as a page that stopped responding, used the press. */
typedef enum portal_key {
    PORTAL_KEY_PASS,
    PORTAL_KEY_TAKE,
    PORTAL_KEY_HOLD,
    PORTAL_KEY_OFFER,
} portal_key;

/* CHORD was pressed, or REPEAT-ed, in TARGET's view: the view has the
   keyboard, or holds a trigger in the window where the key was pressed.
   Press and repeat only: a release or a modifier change never needs the
   core.  TIME is when the key was pressed, in milliseconds on a clock that
   never goes back, such as the time since the system started: the event's
   own time, not when the platform got to it.  The core may return the
   keyboard to Emacs before answering TAKE, as for a second Escape typed
   quickly (portal-input-double-escape). */
portal_key portal_input_key(portal_string target, portal_chord chord, bool repeat, uint64_t time);
/* The app of TARGET's view did not use CHORD, a press or REPEAT the core
   answered PORTAL_KEY_OFFER.  The answer is TAKE: drop the press, and
   deliver what was held after it as for a press the app used; or HOLD: the
   press is now the view's trigger, and the events held after it stay held
   as for PORTAL_KEY_HOLD. */
portal_key portal_input_unused(portal_string target, portal_chord chord, bool repeat);

/* TARGET's view gained or lost the keyboard.  Report each change, whatever
   made it; one the platform makes for the core, before that call returns.
   Report the user moving the keyboard too, before anything changes: a click
   that will give the view the keyboard, and the platform's own way back to
   Emacs, the configured escape chord, which returns the keyboard without
   waiting for a handoff, even when the view does not have it.  A report that neither
   Emacs nor the core caused abandons the view's handoff. */
void portal_input_focus(portal_string target, bool focused);

/* Web views call these for what their pages do.  TARGET is the view's
   target, as portal_view_create received it; the core ignores a call for a
   target that names no open web view, such as one Lisp has closed, so an
   asynchronous completion can never reach a closed or newer view.

   What the platform observed natively about the frame that posted a message:
   whether it is the page's main frame, and the URL of the document in it.  A
   page's own claims, such as an origin it puts in a message, are not
   evidence. */
typedef struct portal_sender {
    bool main_frame;
    portal_string url;
} portal_sender;
/* The page in TARGET posted JSON, a JSON object the platform has checked,
   whose "type" member is TYPE, or "" when it has none or it is not a string.
   The core keeps it for Emacs only from a hosted app's main frame, showing
   the URL Emacs loaded last, spelled as portal_web_parse_url spells it,
   and never with a type the core itself sends. */
void portal_web_posted(portal_string target, portal_sender sender, portal_string type,
                       portal_string json);
/* What a web view does with a navigation its page asks for. */
typedef enum portal_navigation {
    PORTAL_NAVIGATION_ALLOW,    /* Load URL in the view. */
    PORTAL_NAVIGATION_EXTERNAL, /* Cancel, and open URL in the default browser. */
    PORTAL_NAVIGATION_EMACS,    /* Cancel: the core has handed URL to Emacs. */
    PORTAL_NAVIGATION_DOWNLOAD, /* Download URL, leaving the page as it is. */
} portal_navigation;
/* The page in TARGET asks to navigate to URL, in its main frame or, when
   MAIN_FRAME is false, in another frame, or, with DOWNLOAD, to download it,
   as a link with a download attribute does.  A request for a new window
   counts as the main frame.  Call it for each navigation the platform can
   refuse, and for each click on a link that the platform cannot follow at
   all, such as a hosted app's links to local files, which the shared links
   script reports (portal_web_links_script); for those, allow means load
   URL. */
portal_navigation portal_web_navigating(portal_string target, portal_string url,
                                        bool main_frame, bool download);
/* The response to a navigation in TARGET has arrived, before the platform
   shows it: SHOWABLE when the platform can show its type, and ATTACHMENT
   when the server asks for it to be saved, as Content-Disposition:
   attachment does.  The answer is PORTAL_NAVIGATION_ALLOW to show it or
   PORTAL_NAVIGATION_DOWNLOAD to download it instead. */
portal_navigation portal_web_responding(portal_string target, bool showable, bool attachment);
/* Downloads.  The platform runs each download the core answered
   PORTAL_NAVIGATION_DOWNLOAD, and asks the core where to save it once it
   knows the file's name; the core tells Emacs how each one goes.

   TARGET's page started downloading URL.  Return the core's number for the
   download, never 0 and never reused, which names it below; or 0 for a
   view that is gone, and the platform cancels the download. */
uint64_t portal_web_download_started(portal_string target, portal_string url);
/* DOWNLOAD's server or page suggests naming its file NAME, possibly empty.
   Return the absolute path of the file to write, a new name in the
   directory Lisp chose that no file and no other download has, valid until
   the platform reports DOWNLOAD finished.  Or return an empty path, and the
   platform cancels the download: the core has told Emacs why, if it could. */
portal_string portal_web_download_destination(uint64_t download, portal_string name);
/* DOWNLOAD has ended: its file is complete, for a null ERROR, or it failed
   or was cancelled, before or after it had a file, and ERROR says why.
   Report it once the platform has stopped writing and has removed what it
   wrote of a failed download's file.  The core ignores downloads it refused
   a file.  Closing a web view cancels its downloads, which tell Emacs
   nothing more. */
void portal_web_download_finished(uint64_t download, const portal_string *error);
/* The page in TARGET asks for a new window at URL, as window.open and links
   to target=_blank do, once portal_web_navigating has allowed it.  The core
   opens a web view for it with portal_web_create_window, passing REQUEST
   through, and returns whether it did; the platform then gives the page
   that view.  A hosted app opens a window only at its own origin, never
   about:blank or another site, and its windows close with it: closing its
   view sends a "closed" record for each still open, as portal_web_closed
   does.  Emacs hears of the view with an "opened NEW TARGET" record, NEW
   being the view's target, and gives it a buffer. */
bool portal_web_window(portal_string target, portal_string url, void *request);
/* The page in TARGET closed its window, as window.close does.  When TARGET
   is a window a page opened, the core tells Emacs with a "closed TARGET"
   record, and Emacs closes the view; it ignores any other view. */
void portal_web_closed(portal_string target);
/* The page in TARGET committed URL: a new document, or one from its history.
   For a window a page opened, the core tells Emacs with a "web TARGET"
   record, and sends no other for that view until Emacs has inspected it. */
void portal_web_committed(portal_string target, portal_string url);
/* The page in TARGET moved to URL within its document, as a fragment link,
   history.pushState and history.replaceState move it: the page the core
   knows is URL from now on, with no new document, so loading the URL it
   left loads again rather than reloading this one.  The Linux backend
   calls it; on macOS WebKit tells of no such move. */
void portal_web_moved(portal_string target, portal_string url);
/* A load of the page in TARGET has ended: it finished, or it failed and
   the view shows what it has.  While Emacs wants stills of the view
   (views.h) the core asks for one, as a still asked for during the load
   was none, and one taken before it shows the page that was.  Only the
   macOS backend calls it so far. */
void portal_web_loaded(portal_string target);
/* Something failed that the page cannot report: a load of TARGET's page, its
   web process, or, when TOKEN is not 0, the delivery of the message that
   portal_web_post sent with TOKEN.  MESSAGE says what, for the app's buffer;
   a delivery to a page that has since gone is ignored. */
void portal_web_failed(portal_string target, uint64_t token, portal_string message);
/* The most matches a platform counts for portal_web_found. */
#define PORTAL_WEB_FIND_MAX 1000
/* The find that portal_web_find started in TARGET with TOKEN finished.
   INDEX is the 1-based position of the selected match among the page's
   matches, or 0 for no match or when the platform cannot tell: never a
   guess, so that Emacs shows only a true position.  COUNT is the
   number of matches, 0 for none: -1 when the platform cannot count them, and
   a value above the requested limit when the list was capped.
   WRAPPED is 1 when finding went past the page's end to its start, or its
   start to its end going backward, to reach the match, 0 when it did not,
   and -1 when the platform cannot tell; it counts only with an INDEX. */
void portal_web_found(portal_string target, uint64_t token, int64_t index, int64_t count,
                      int wrapped);
/* The printing that portal_web_print started in TARGET to FILE ended: FILE
   is complete, for a null ERROR, or printing failed and ERROR says why.
   The core tells Emacs over TARGET's messages, unless the view is gone. */
void portal_web_printed(portal_string target, portal_string file, const portal_string *error);
/* Capture devices a page may ask to use, as flags. */
enum {
    PORTAL_MEDIA_CAMERA = 1,
    PORTAL_MEDIA_MICROPHONE = 2,
};
/* What the platform does with a page's request to use capture devices. */
typedef enum portal_permission {
    PORTAL_PERMISSION_DENY,  /* Refuse, without asking. */
    PORTAL_PERMISSION_GRANT, /* Allow, without asking. */
    PORTAL_PERMISSION_ASK,   /* Ask the user, and report a grant with portal_web_media_granted. */
} portal_permission;
/* The page in TARGET asks to use DEVICES, PORTAL_MEDIA_ flags, from a frame
   whose document comes from FRAME, in a page whose main frame's comes from
   ORIGIN.  Each is an origin as a URL, scheme://host or scheme://host:port,
   spelled as portal_web_parse_url spells it.  The core denies a hosted app
   and a view that is gone, grants what the user has granted ORIGIN and
   FRAME together since Emacs started, and asks about anything else.  The
   platform's system may still refuse, as macOS does when the user has not
   let the application itself use the device. */
portal_permission portal_web_media(portal_string target, portal_string origin,
                                   portal_string frame, unsigned devices);
/* The user let FRAME, in a page from ORIGIN, use DEVICES, when
   portal_web_media asked.  The core grants them to ORIGIN and FRAME together
   from now on, in every web view, until Emacs quits; a hosted app's grant
   counts for nothing. */
void portal_web_media_granted(portal_string target, portal_string origin, portal_string frame,
                              unsigned devices);
/* The page in TARGET asks the user something that a toolkit would draw,
   and waits for the answer: a dialog of its script, a <select>'s menu, its
   context menu, files to choose, or the use of a device.  Where the
   platform's engine draws none of these, Emacs asks instead.  JSON is the
   question, an object of the platform's whose "type" is "question", with
   the "question" the platform will be answered for with
   portal_web_answer and what Lisp needs to ask it (portal-web.el).  The
   core queues it for Emacs over TARGET's messages, unless the view is gone
   or JSON is no such object. */
void portal_web_ask(portal_string target, portal_string json);
/* The page in TARGET copied TEXT, where the platform's clipboard in Emacs's
   process is not Emacs's: the core tells Emacs with a "copied" message
   over TARGET's messages, and Emacs puts TEXT in its kill ring and on the
   clipboard. */
void portal_web_copied(portal_string target, portal_string text);
/* The browser script that every platform's hosted web views share.  The
   core owns its source, embedded when it is compiled from
   native/Core/scripts, so a platform needs no files at run time and no app
   host.  It is one JavaScript function expression taking REPORT, a function
   it calls with a value for the platform.  The platform starts it in its own
   isolated world, out of the page's reach, as "(SOURCE)(REPORT)" with REPORT
   its transport to a native handler.

   Links: in a hosted app's main frame from the start of each document,
   reports the URL of each link to a local file the user clicks, which a page
   from the app host could not follow.  Treat each as portal_web_navigating
   asks. */
portal_string portal_web_links_script(void);

#endif
