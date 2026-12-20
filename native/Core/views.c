/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Portal views: every view's identity and the lifecycle bookkeeping that
   every kind shares.  A view is registered here from a successful create
   until close, and the platform view it holds is never used outside that
   span.  The platform renders views; Lisp chooses where (portal-view.el).
   Each view keeps its input here too, which input.c manages, what web.c
   keeps for it, and its stills.

   The registry is a list in creation order.  Emacs has few views at once,
   so finding a target walks the list. */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "channel.h"
#include "core.h"
#include "fed.h"
#include "rex.h"
#include "terminals.h"
#include "views.h"
#include "web.h"

/* A view's stills (views.h). */
struct still {
    bool wanted;
    bool announced; /* Its "still" record waits for Emacs to take the still. */
    uint32_t background;
    double opacity;
    uint64_t token; /* The still asked of the platform last, or 0 once it came. */
    char *png;      /* The latest still, LENGTH bytes waiting for Emacs, or NULL. */
    size_t length;
};

struct view {
    struct view *next;
    portal_view *native;
    portal_kind kind;
    struct portal_web_state *web; /* A web view's pages and bridge (web.c). */
    uint64_t id;
    bool attached;
    bool announced; /* Its portal_views_announce record waits for an inspection. */
    struct portal_fed *fed; /* A fed terminal's rules (fed.h), or NULL. */
    uint32_t grid[4]; /* A fed terminal's pane's columns, rows and cell size (fed.h). */
    portal_edges edges; /* Where it is attached, while ATTACHED. */
    struct still still;
    struct portal_input input;
    size_t length;
    char target[]; /* LENGTH bytes, NUL-terminated, such as "web:3". */
};

static struct {
    struct view *first, *last; /* Open views, oldest first. */
    uint64_t ids;              /* The last ID given out. */
    uint64_t stills;           /* The last still's token given out. */
} views;

static const char *const kinds[] = {[PORTAL_WEB] = "web", [PORTAL_TERMINAL] = "terminal"};

static struct view *find(portal_string target, int kind, portal_text *error)
{
    for (struct view *view = views.first; view; view = view->next)
        if (view->length == target.length && !memcmp(view->target, target.data, target.length)
            && (kind == PORTAL_ANY_KIND || (int) view->kind == kind))
            return view;
    if (error)
        fail(error, "No Portal view ", target);
    return NULL;
}

portal_view *portal_views_find(portal_string target, int kind, portal_text *error)
{
    struct view *view = find(target, kind, error);
    return view ? view->native : NULL;
}

bool portal_views_attached(portal_string target)
{
    struct view *view = find(target, PORTAL_ANY_KIND, NULL);
    return view && view->attached;
}

struct portal_input *portal_views_input(portal_string target)
{
    struct view *view = find(target, PORTAL_ANY_KIND, NULL);
    return view ? &view->input : NULL;
}

portal_view *portal_views_find_web(portal_string target, struct portal_web_state **web,
                                   portal_text *error)
{
    struct view *view = find(target, PORTAL_WEB, error);
    if (!view)
        return NULL;
    *web = view->web;
    return view->native;
}

/* Register a new view of KIND, which the platform creates from OPTIONS, or,
   when OPENER is not NULL, as the window OPENER's page asked for with
   REQUEST.  Return it, with a copy of its target in *COPY unless COPY is
   NULL; on failure return NULL with *ERROR set, having registered nothing. */
static struct view *add(portal_kind kind, const portal_option *options, size_t count,
                        portal_view *opener, void *request, char **copy, portal_text *error)
{
    /* An open that gets this far spends its ID even if it fails, so no two
       opens share one. */
    uint64_t id = ++views.ids;
    char name[32];
    size_t length = (size_t) snprintf(name, sizeof name, "%s:%" PRIu64, kinds[kind], id);
    /* Allocate all the core needs first: once the platform has a view,
       nothing but the platform can fail. */
    struct view *view = malloc(sizeof *view + length + 1);
    char *target = copy ? malloc(length + 1) : NULL;
    struct portal_web_state *web = kind == PORTAL_WEB ? portal_web_state_new(options, count) : NULL;
    bool is_fed = !opener && kind == PORTAL_TERMINAL && portal_terminals_fed(options, count);
    struct portal_fed *fed = is_fed ? portal_fed_new((portal_string) {name, length}) : NULL;
    if (!view || (copy && !target) || (kind == PORTAL_WEB && !web) || (is_fed && !fed)) {
        free(view);
        free(target);
        portal_web_state_free(web);
        portal_fed_free(fed);
        fail_with(error, "Portal is out of memory");
        return NULL;
    }
    *view = (struct view) {.kind = kind, .web = web, .fed = fed, .id = id, .length = length};
    memcpy(view->target, name, length + 1);
    portal_string own = {view->target, length};
    if (!(opener ? portal_web_create_window(opener, own, request, &view->native, error)
                 : portal_view_create(kind, own, options, count, &view->native, error))) {
        free(view);
        free(target);
        portal_web_state_free(web);
        portal_fed_free(fed);
        return NULL;
    }
    portal_input_open(&view->input, view->native, own, kind, options, count);
    if (views.last)
        views.last->next = view;
    else
        views.first = view;
    views.last = view;
    if (copy) {
        memcpy(target, name, length + 1);
        *copy = target;
    }
    if (fed)
        portal_fed_opened(fed, view->native);
    return view;
}

bool portal_views_open(portal_string kind_name, const portal_option *options, size_t count,
                       portal_text *target, portal_text *error)
{
    portal_kind kind;
    if (is(kind_name, "web"))
        kind = PORTAL_WEB;
    else if (is(kind_name, "terminal"))
        kind = PORTAL_TERMINAL;
    else
        return fail(error, "Unknown Portal view kind: ", kind_name);
    if (kind == PORTAL_TERMINAL && !portal_terminals_check(options, count, error))
        return false;
    if (kind == PORTAL_WEB && !portal_web_views_check(options, count, error))
        return false;
    char *copy;
    struct view *view = add(kind, options, count, NULL, NULL, &copy, error);
    if (!view)
        return false;
    *target = (portal_text) {copy, view->length};
    return true;
}

bool portal_views_open_window(portal_view *opener, void *request, portal_string *target,
                              struct portal_web_state **web)
{
    portal_text error = {0};
    struct view *view = add(PORTAL_WEB, NULL, 0, opener, request, NULL, &error);
    free(error.data); /* No one asked, so no one hears why. */
    if (!view)
        return false;
    *target = (portal_string) {view->target, view->length};
    *web = view->web;
    return true;
}

/* EDGES as a rectangle, if it has positive dimensions and fits in 32 bits. */
static bool rectangle(portal_edges edges, portal_rect *rect, portal_text *error)
{
    int64_t values[] = {edges.left, edges.top, edges.right, edges.bottom};
    for (size_t i = 0; i < 4; i++)
        if (values[i] < INT32_MIN || values[i] > INT32_MAX)
            return fail_with(error, "Pane edges must fit in 32 bits");
    if (edges.right <= edges.left || edges.bottom <= edges.top)
        return fail_with(error, "Expected [LEFT TOP RIGHT BOTTOM] with positive dimensions");
    *rect = (portal_rect) {edges.left, edges.top, edges.right - edges.left,
                           edges.bottom - edges.top};
    return true;
}

bool portal_views_place(portal_string target, portal_edges edges, portal_string title,
                        portal_text *error)
{
    portal_rect rect;
    struct view *view = find(target, PORTAL_ANY_KIND, error);
    if (!view || !rectangle(edges, &rect, error))
        return false;
    /* The frame may differ even when EDGES do not, so every place attaches. */
    if (!portal_view_attach(view->native, title, rect, error))
        return false;
    view->attached = true;
    view->edges = edges;
    return true;
}

bool portal_views_hide(portal_string target, portal_text *error)
{
    struct view *view = find(target, PORTAL_ANY_KIND, error);
    if (!view || !portal_input_close(&view->input, error))
        return false;
    if (view->attached && !portal_view_detach(view->native, error))
        return false;
    view->attached = false;
    return true;
}

bool portal_views_close(portal_string target, portal_text *error)
{
    struct view *view = find(target, PORTAL_ANY_KIND, error), *previous = NULL;
    if (!view || !portal_input_close(&view->input, error))
        return false;
    for (struct view *other = views.first; other != view; other = other->next)
        previous = other;
    struct view **link = previous ? &previous->next : &views.first;
    *link = view->next;
    if (views.last == view)
        views.last = previous;
    if (!portal_view_destroy(view->native, error)) {
        /* Nothing changed, so the view is open where it was. */
        *link = view;
        if (!view->next)
            views.last = view;
        return false;
    }
    if (view->fed)
        portal_rex_closed(target);
    if (view->kind == PORTAL_TERMINAL)
        portal_terminals_closed(target);
    portal_fed_free(view->fed);
    portal_web_closing((portal_string) {view->target, view->length}, view->web);
    portal_web_state_free(view->web);
    free(view->still.png);
    free(view);
    return true;
}

/* Ask the platform for a still of VIEW, as VIEW's stills are wanted.  The
   platform may report it before it returns, so the token is VIEW's first. */
static bool ask_for_still(struct view *view, portal_text *error)
{
    uint64_t previous = view->still.token;
    view->still.token = ++views.stills;
    if (portal_view_still(view->native, view->still.token, view->still.background,
                          view->still.opacity, error))
        return true;
    /* Nothing changed: the still asked for before this one may still come. */
    view->still.token = previous;
    return false;
}

bool portal_views_still(portal_string target, bool wanted, uint32_t background, double opacity,
                        portal_text *error)
{
    struct view *view = find(target, PORTAL_ANY_KIND, error);
    if (!view)
        return false;
    if (!wanted) {
        free(view->still.png);
        view->still = (struct still) {0};
        return true;
    }
    if (background > 0xffffff)
        return fail_with(error, "A still's background must be a color, 0xRRGGBB");
    if (!(opacity >= 0 && opacity <= 1))
        return fail_with(error, "A still's opacity must be a number from 0 to 1");
    bool was_wanted = view->still.wanted;
    uint32_t old_background = view->still.background;
    double old_opacity = view->still.opacity;
    view->still.wanted = true;
    view->still.background = background;
    view->still.opacity = opacity;
    if (ask_for_still(view, error))
        return true;
    view->still.wanted = was_wanted;
    view->still.background = old_background;
    view->still.opacity = old_opacity;
    return false;
}

bool portal_views_take_still(portal_string target, portal_text *png, portal_text *error)
{
    struct view *view = find(target, PORTAL_ANY_KIND, error);
    if (!view)
        return false;
    *png = (portal_text) {view->still.png, view->still.length};
    view->still.png = NULL;
    view->still.length = 0;
    view->still.announced = false;
    return true;
}

void portal_view_still_taken(portal_string target, uint64_t token, const void *png,
                             size_t length)
{
    struct view *view = find(target, PORTAL_ANY_KIND, NULL);
    if (!view || !token || view->still.token != token)
        return;
    view->still.token = 0;
    /* None: the still that waits, if one does, is still the latest. */
    char *copy = png && length ? malloc(length) : NULL;
    if (!copy)
        return;
    memcpy(copy, png, length);
    free(view->still.png);
    view->still.png = copy;
    view->still.length = length;
    if (!view->still.announced)
        view->still.announced =
            portal_channel_send((portal_string) {"still", 5}, target, NULL, 0);
}

void portal_web_loaded(portal_string target)
{
    struct view *view = find(target, PORTAL_WEB, NULL);
    if (!view || !view->still.wanted)
        return;
    portal_text error = {0};
    ask_for_still(view, &error);
    free(error.data); /* No one asked, so no one hears why. */
}

/* Whether C is JSON whitespace. */
static bool blank(char c)
{
    return c == ' ' || c == '\t' || c == '\n' || c == '\r';
}

bool portal_views_inspect(portal_string target, portal_text *state, portal_text *error)
{
    struct view *view = find(target, PORTAL_ANY_KIND, NULL);
    if (!view) {
        char *null = malloc(5);
        if (!null)
            return fail_with(error, "Portal is out of memory");
        memcpy(null, "null", 5);
        *state = (portal_text) {null, 4};
        return true;
    }
    /* This description shows every change so far; the next one announces. */
    view->announced = false;
    portal_text described = {0};
    if (!portal_view_describe(view->native, &described, error))
        return false;
    /* Splice the core's properties into the platform's object: {"id":...,REST}.
       Any JSON whitespace may surround the object or fill an empty one. */
    const char *data = described.data;
    size_t start = 0, end = described.length;
    while (start < end && blank(data[start]))
        start++;
    while (end > start && blank(data[end - 1]))
        end--;
    if (end - start < 2 || data[start] != '{' || data[end - 1] != '}') {
        free(described.data);
        return fail_with(error, "The platform described a view with no JSON object");
    }
    size_t rest = start + 1; /* The object's first member, or its '}'. */
    while (blank(data[rest]))
        rest++;
    char prefix[256];
    if (view->attached)
        snprintf(prefix, sizeof prefix,
                 "{\"id\":%" PRIu64 ",\"kind\":\"%s\",\"visible\":true,"
                 "\"edges\":[%" PRId64 ",%" PRId64 ",%" PRId64 ",%" PRId64 "]",
                 view->id, kinds[view->kind], view->edges.left, view->edges.top,
                 view->edges.right, view->edges.bottom);
    else
        snprintf(prefix, sizeof prefix,
                 "{\"id\":%" PRIu64 ",\"kind\":\"%s\",\"visible\":false,\"edges\":[]", view->id,
                 kinds[view->kind]);
    struct json json = {0};
    put(&json, prefix, strlen(prefix));
    /* What only the core knows of a block shown in a fed terminal. */
    if (view->fed)
        portal_rex_describe(target, &json);
    if (rest == end - 1) {
        put(&json, "}", 1);
    } else {
        put(&json, ",", 1);
        put(&json, data + rest, end - rest);
    }
    free(described.data);
    if (json.failed) {
        free(json.data);
        return fail_with(error, "Portal is out of memory");
    }
    *state = (portal_text) {json.data, json.length};
    return true;
}

bool portal_views_each(portal_kind kind, bool (*visit)(portal_view *view, void *context),
                       void *context)
{
    for (struct view *view = views.first; view; view = view->next)
        if (view->kind == kind && !visit(view->native, context))
            return false;
    return true;
}

bool portal_views_each_web(bool (*visit)(portal_view *native, struct portal_web_state *state,
                                         void *context),
                           void *context)
{
    for (struct view *view = views.first; view; view = view->next)
        if (view->kind == PORTAL_WEB && !visit(view->native, view->web, context))
            return false;
    return true;
}

bool portal_views_each_web_target(bool (*visit)(portal_string target,
                                                struct portal_web_state *state, void *context),
                                  void *context)
{
    for (struct view *view = views.first; view; view = view->next)
        if (view->kind == PORTAL_WEB
            && !visit((portal_string) {view->target, view->length}, view->web, context))
            return false;
    return true;
}

bool portal_views_fed(portal_string target)
{
    struct view *view = find(target, PORTAL_TERMINAL, NULL);
    return view && view->fed;
}

bool portal_views_set_grid(portal_string target, const uint32_t grid[static 4])
{
    struct view *view = find(target, PORTAL_TERMINAL, NULL);
    if (!view || !view->fed)
        return false;
    memcpy(view->grid, grid, sizeof view->grid);
    return true;
}

bool portal_views_grid(portal_string target, uint32_t grid[static 4])
{
    struct view *view = find(target, PORTAL_TERMINAL, NULL);
    if (!view || !view->fed)
        return false;
    memcpy(grid, view->grid, sizeof view->grid);
    return true;
}

void portal_views_announce(portal_string target, portal_kind kind, const char *type)
{
    struct view *view = find(target, (int) kind, NULL);
    if (view && !view->announced)
        view->announced = portal_channel_send((portal_string) {type, strlen(type)}, target,
                                              NULL, 0);
}

/* A platform's late record, for a view that is gone or not yet open, would
   reach Emacs with a target no buffer has.  It never leaves the core. */
bool portal_notify(portal_string type, portal_string target, const portal_string *fields,
                   size_t count)
{
    return find(target, PORTAL_ANY_KIND, NULL)
        && portal_channel_send(type, target, fields, count);
}
