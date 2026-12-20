/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Terminal views, as the Emacs bindings use them.  terminals.c implements
   these with the terminal primitives of portal.h.  Only the core, tests and
   the standalone checks include this header.

   A TARGET that names no open terminal fails with "No Portal view TARGET",
   as in views.h, and reaches no platform view. */
#ifndef PORTAL_TERMINALS_H
#define PORTAL_TERMINALS_H

#include "portal.h"

/* Check a terminal's OPTIONS before the platform creates it: :directory must
   be a string, unless :fed is non-nil; :command, :argv and :theme a string
   or nil; :command and :argv mutually exclusive, and neither with :fed;
   :theme a name the platform lists; :points nil or a number, which may
   be out of range: the platform clamps it with portal_terminal_points; and
   :opacity nil or a number from 0 to 1.  A later duplicate option wins, and
   other options pass. */
bool portal_terminals_check(const portal_option *options, size_t count, portal_text *error);

/* Whether OPTIONS make a fed terminal (portal.h): :fed, non-nil.  Rex
   shows its blocks in fed terminals (rex.h). */
bool portal_terminals_fed(const portal_option *options, size_t count);

/* The platform's theme names as a sorted JSON array of strings. */
bool portal_terminals_themes(portal_text *json, portal_text *error);

/* Apply the theme LIGHT, or LIGHT in the light appearance and DARK in the
   dark one, or the default for a null LIGHT, to every open terminal, oldest
   first.  A DARK needs a LIGHT.  An unknown name changes none, and the
   error names it.  If a terminal rejects the theme, the error is its own,
   the terminals before it keep the new theme, and it and those after it
   keep their old one. */
bool portal_terminals_theme(const portal_string *light, const portal_string *dark,
                            portal_text *error);

/* Whether OPACITY is a terminal's opacity: a number from 0 to 1, not NaN;
   if not, set *ERROR. */
bool portal_terminal_opacity_valid(double opacity, portal_text *error);

/* Show every open terminal's background at OPACITY, from 0 to 1, oldest
   first.  An OPACITY out of range changes none.  If a terminal rejects it,
   the error is its own, the terminals before it keep the new opacity, and
   it and those after it keep their old one. */
bool portal_terminals_opacity(double opacity, portal_text *error);

/* Show TARGET's text at POINTS, clamped with portal_terminal_points.  Other
   terminals keep their size. */
bool portal_terminals_text_size(portal_string target, double points, portal_text *error);

/* Paste TEXT into TARGET, then press Enter as a separate key if ENTER.  If
   the paste fails, Enter is not pressed. */
bool portal_terminals_paste(portal_string target, portal_string text, bool enter,
                            portal_text *error);

/* All of TARGET's text: scrollback and screen. */
bool portal_terminals_text(portal_string target, portal_text *text, portal_text *error);

bool portal_terminals_grid(portal_string target, portal_grid *grid, portal_text *error);

/* Copy mode uses inclusive, zero-based cells in the whole screen, including
   scrollback. A negative point clears the highlight. Scroll to an absolute
   row, or by a signed number of prompts. An empty query ends the search. */
bool portal_terminals_read_cells(portal_string target, int64_t columns, int64_t first, int64_t last, portal_text *text, portal_text *error);
bool portal_terminals_highlight(portal_string target, int64_t columns, int64_t anchor, int64_t point, portal_text *error);
bool portal_terminals_scroll(portal_string target, int64_t row, bool prompt, portal_text *error);
bool portal_terminals_find(portal_string target, portal_string query, portal_text *error);
bool portal_terminals_find_step(portal_string target, bool backward, portal_text *error);

/* Commands that end (portal_terminal_command).  The core keeps one only if
   Lisp listens to its terminal when it ends, and Lisp listens to none at
   first.  With LISTEN, keep each that ends from now on in *TARGET's
   terminal, or for a NULL TARGET in every terminal, and announce it with a
   "command TARGET" record; a fed terminal's are never kept.  Without, no
   longer: the two are asked for apart, so a terminal is listened to while
   either holds, and the commands that wait for a terminal Lisp listens to
   no longer are dropped.  One that ended in a terminal before Lisp
   listened to it is thus never handed over.  Closing a view ends the
   listening to it.  Fails if TARGET is to be listened to and names no open
   terminal. */
bool portal_terminals_command_events(const portal_string *target, bool listen,
                                     portal_text *error);
/* The commands that ended and wait for Emacs, of every terminal, oldest
   first, as a JSON array of objects: "target", the terminal; "exit", the
   status, left out when the engine gave none; "nanoseconds", how long the
   command took; and "title", the terminal's title when it ended.  They
   wait no longer.  All of them, not one terminal's, so that commands of
   several terminals keep the order they ended in; a record may thus
   announce a command an earlier call already returned, and then the array
   may be empty. */
bool portal_terminals_commands(portal_text *json, portal_text *error);
/* TARGET's view has closed: drop what waits for it.  For views.c. */
void portal_terminals_closed(portal_string target);

#endif
