/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Terminal views: Portal's rules for them, on the platform's terminal
   primitives.  views.c owns their identity and lifecycle, and asks this file
   to check a terminal's options before the platform creates it.  The
   platform owns the terminal engine, its process and its theme catalog, and
   reports changes to what a terminal describes.  The core keeps no theme,
   opacity or text size: Lisp holds the theme and the opacity and works out
   each terminal's size, and passes them to each new terminal.  It keeps the
   commands that ended, while Lisp asks for them, until Emacs takes them. */
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "core.h"
#include "rex.h"
#include "terminals.h"
#include "views.h"

/* The last option NAME in OPTIONS, since a later duplicate wins; or NULL. */
static const portal_option *option(const portal_option *options, size_t count, const char *name)
{
    const portal_option *found = NULL;
    for (size_t i = 0; i < count; i++)
        if (is(options[i].name, name))
            found = &options[i];
    return found;
}

/* The platform's theme names. */
struct names {
    portal_text *items;
    size_t count;
};

static bool list_names(struct names *names, portal_text *error)
{
    *names = (struct names) {0};
    return portal_terminal_list_themes(&names->items, &names->count, error);
}

static void free_names(struct names *names)
{
    for (size_t i = 0; i < names->count; i++)
        free(names->items[i].data);
    free(names->items);
}

/* Whether the platform lists the theme NAME; if not, set *ERROR. */
static bool known(portal_string name, portal_text *error)
{
    struct names names;
    if (!list_names(&names, error))
        return false;
    bool found = false;
    for (size_t i = 0; !found && i < names.count; i++)
        found = names.items[i].length == name.length
            && !memcmp(names.items[i].data, name.data, name.length);
    free_names(&names);
    return found || fail(error, "Unknown terminal theme: ", name);
}

bool portal_terminals_fed(const portal_option *options, size_t count)
{
    const portal_option *fed = option(options, count, "fed");
    return fed && fed->flag;
}

double portal_terminal_points(double points)
{
    /* NaN fails both comparisons. */
    return points > PORTAL_TERMINAL_MAX_POINTS ? PORTAL_TERMINAL_MAX_POINTS
        : points >= PORTAL_TERMINAL_MIN_POINTS ? points
                                               : PORTAL_TERMINAL_MIN_POINTS;
}

bool portal_terminals_check(const portal_option *options, size_t count, portal_text *error)
{
    const char *const strings[] = {"directory", "command", "argv", "theme", "dark-theme"};
    for (size_t i = 0; i < sizeof strings / sizeof *strings; i++) {
        const portal_option *value = option(options, count, strings[i]);
        if (value && !value->is_string && value->flag) {
            char message[64];
            snprintf(message, sizeof message, "Option :%s must be a string", strings[i]);
            return fail_with(error, message);
        }
    }
    const portal_option *directory = option(options, count, "directory");
    const portal_option *command = option(options, count, "command");
    const portal_option *argv = option(options, count, "argv");
    if (portal_terminals_fed(options, count)) {
        /* Its program runs elsewhere. */
        if ((command && command->is_string) || (argv && argv->is_string))
            return fail_with(error, "A fed terminal runs no :command or :argv");
    } else if (!directory || !directory->is_string) {
        return fail_with(error, "A terminal view needs a :directory");
    }
    if (command && command->is_string && argv && argv->is_string)
        return fail_with(error, "A terminal view accepts either :command or :argv");
    const portal_option *points = option(options, count, "points");
    if (points && !points->is_number && (points->is_string || points->flag))
        return fail_with(error, "Option :points must be a number");
    const portal_option *opacity = option(options, count, "opacity");
    if (opacity && !opacity->is_number && (opacity->is_string || opacity->flag))
        return fail_with(error, "Option :opacity must be a number");
    if (opacity && opacity->is_number && !portal_terminal_opacity_valid(opacity->number, error))
        return false;
    const portal_option *theme = option(options, count, "theme");
    const portal_option *dark = option(options, count, "dark-theme");
    bool named = theme && theme->is_string, paired = dark && dark->is_string;
    if (paired && !named)
        return fail_with(error, "Option :dark-theme needs a :theme");
    return (!named || known(theme->string, error)) && (!paired || known(dark->string, error));
}

bool portal_terminal_opacity_valid(double opacity, portal_text *error)
{
    /* NaN fails both comparisons. */
    return (opacity >= 0 && opacity <= 1)
        || fail_with(error, "A terminal's opacity is a number from 0 to 1");
}

/* Byte order, which for UTF-8 is code point order. */
static int compare(const void *a, const void *b)
{
    const portal_text *x = a, *y = b;
    int order = memcmp(x->data, y->data, x->length < y->length ? x->length : y->length);
    return order ? order : (x->length > y->length) - (x->length < y->length);
}

bool portal_terminals_themes(portal_text *json, portal_text *error)
{
    struct names names;
    if (!list_names(&names, error))
        return false;
    if (names.count)
        qsort(names.items, names.count, sizeof *names.items, compare);
    /* Brackets and a NUL, and for each name its quotes, a comma, and each
       byte escaped at most as \u00XX. */
    size_t size = 3;
    for (size_t i = 0; i < names.count; i++)
        size += 3 + 6 * names.items[i].length;
    char *text = malloc(size);
    if (!text) {
        free_names(&names);
        return fail_with(error, "Portal is out of memory");
    }
    size_t length = 0;
    text[length++] = '[';
    for (size_t i = 0; i < names.count; i++) {
        if (i)
            text[length++] = ',';
        text[length++] = '"';
        for (size_t k = 0; k < names.items[i].length; k++) {
            unsigned char c = (unsigned char) names.items[i].data[k];
            if (c == '"' || c == '\\') {
                text[length++] = '\\';
                text[length++] = (char) c;
            } else if (c < 0x20) {
                length += (size_t) snprintf(text + length, 7, "\\u%04x", c);
            } else {
                text[length++] = (char) c;
            }
        }
        text[length++] = '"';
    }
    text[length++] = ']';
    text[length] = '\0';
    free_names(&names);
    *json = (portal_text) {text, length};
    return true;
}

struct theme {
    const portal_string *light, *dark;
    portal_text *error;
};

static bool apply(portal_view *terminal, void *context)
{
    struct theme *theme = context;
    return portal_terminal_apply_theme(terminal, theme->light, theme->dark, theme->error);
}

bool portal_terminals_theme(const portal_string *light, const portal_string *dark,
                            portal_text *error)
{
    if (dark && !light)
        return fail_with(error, "A dark terminal theme needs a light one");
    /* Check the names before touching any terminal, even with none open. */
    if ((light && !known(*light, error)) || (dark && !known(*dark, error)))
        return false;
    /* A single name is the pair of itself. */
    struct theme theme = {light, dark ? dark : light, error};
    return portal_views_each(PORTAL_TERMINAL, apply, &theme);
}

struct opacity {
    double opacity;
    portal_text *error;
};

static bool set_opacity(portal_view *terminal, void *context)
{
    struct opacity *opacity = context;
    return portal_terminal_set_opacity(terminal, opacity->opacity, opacity->error);
}

bool portal_terminals_opacity(double opacity, portal_text *error)
{
    /* Check it before touching any terminal, even with none open. */
    if (!portal_terminal_opacity_valid(opacity, error))
        return false;
    struct opacity context = {opacity, error};
    return portal_views_each(PORTAL_TERMINAL, set_opacity, &context);
}

bool portal_terminals_text_size(portal_string target, double points, portal_text *error)
{
    portal_view *terminal = portal_views_find(target, PORTAL_TERMINAL, error);
    return terminal
        && portal_terminal_set_text_size(terminal, portal_terminal_points(points), error);
}

bool portal_terminals_paste(portal_string target, portal_string text, bool enter,
                            portal_text *error)
{
    portal_view *terminal = portal_views_find(target, PORTAL_TERMINAL, error);
    return terminal && portal_terminal_paste_text(terminal, text, error)
        && (!enter || portal_terminal_press_enter(terminal, error));
}

bool portal_terminals_text(portal_string target, portal_text *text, portal_text *error)
{
    portal_view *terminal = portal_views_find(target, PORTAL_TERMINAL, error);
    return terminal && portal_terminal_read_text(terminal, text, error);
}

bool portal_terminals_grid(portal_string target, portal_grid *grid, portal_text *error)
{
    portal_view *terminal = portal_views_find(target, PORTAL_TERMINAL, error);
    return terminal && portal_terminal_grid(terminal, grid, error);
}

bool portal_terminals_read_cells(portal_string target, int64_t columns, int64_t first, int64_t last, portal_text *text, portal_text *error)
{
    portal_view *terminal = portal_views_find(target, PORTAL_TERMINAL, error);
    if (!terminal)
        return false;
    if (columns < 1 || columns > UINT16_MAX || first < 0 || last < first
        || first / columns > UINT32_MAX || last / columns > UINT32_MAX)
        return fail_with(error, "Invalid terminal cell range");
    return portal_terminal_read_cells(terminal, columns, first, last, text, error);
}

bool portal_terminals_highlight(portal_string target, int64_t columns, int64_t anchor, int64_t point, portal_text *error)
{
    portal_view *terminal = portal_views_find(target, PORTAL_TERMINAL, error);
    if (!terminal)
        return false;
    if (columns < 1 || columns > UINT16_MAX || anchor < 0 || point < -1
        || anchor / columns > UINT32_MAX || point / columns > UINT32_MAX)
        return fail_with(error, "Invalid terminal cell range");
    return portal_terminal_highlight(terminal, columns, anchor, point, error);
}

bool portal_terminals_scroll(portal_string target, int64_t row, bool prompt, portal_text *error)
{
    portal_view *terminal = portal_views_find(target, PORTAL_TERMINAL, error);
    if (!terminal)
        return false;
    if (prompt ? (row < INT16_MIN || row > INT16_MAX) : (row < 0 || row > UINT32_MAX))
        return fail_with(error, "Invalid terminal scroll distance");
    return portal_terminal_scroll(terminal, row, prompt, error);
}

bool portal_terminals_find(portal_string target, portal_string query, portal_text *error)
{
    portal_view *terminal = portal_views_find(target, PORTAL_TERMINAL, error);
    if (!terminal)
        return false;
    return portal_terminal_find(terminal, query, error);
}

bool portal_terminals_find_step(portal_string target, bool backward, portal_text *error)
{
    portal_view *terminal = portal_views_find(target, PORTAL_TERMINAL, error);
    if (!terminal)
        return false;
    return portal_terminal_find_step(terminal, backward, error);
}

void portal_terminal_changed(portal_string target)
{
    portal_views_announce(target, PORTAL_TERMINAL, "terminal");
}

/* Commands that ended. */

/* A command that ended, waiting for Emacs: its terminal's target, then one
   JSON object, which names the target too. */
struct command {
    struct command *next;
    size_t target, length; /* How many bytes of DATA each takes. */
    char data[];
};

static struct {
    bool every;    /* Whether Lisp asked for every terminal's. */
    char **heard;  /* The targets of the terminals it asked for one by one. */
    size_t count;
    struct command *first, *last; /* Every terminal's, oldest first. */
} commands;

/* Where TARGET is in commands.heard, or commands.count if it is not. */
static size_t heard_at(portal_string target)
{
    size_t at = 0;
    while (at < commands.count
           && (strlen(commands.heard[at]) != target.length
               || memcmp(commands.heard[at], target.data, target.length)))
        at++;
    return at;
}

/* Whether Lisp asked for the commands of TARGET's terminal. */
static bool heard(portal_string target)
{
    return commands.every || heard_at(target) < commands.count;
}

/* Drop the waiting commands of *TARGET, or for NULL of every terminal;
   with UNHEARD, only those of terminals Lisp no longer asks for. */
static void drop_commands(const portal_string *target, bool unheard)
{
    struct command **link = &commands.first;
    commands.last = NULL;
    while (*link) {
        struct command *command = *link;
        portal_string its = {command->data, command->target};
        if ((!target || (its.length == target->length
                         && !memcmp(its.data, target->data, its.length)))
            && !(unheard && heard(its))) {
            *link = command->next;
            free(command);
        } else {
            commands.last = command;
            link = &command->next;
        }
    }
}

static void forget(portal_string target)
{
    size_t at = heard_at(target);
    if (at == commands.count)
        return;
    free(commands.heard[at]);
    commands.heard[at] = commands.heard[--commands.count];
    if (!commands.count) {
        free(commands.heard);
        commands.heard = NULL;
    }
}

bool portal_terminals_command_events(const portal_string *target, bool listen,
                                     portal_text *error)
{
    if (!target) {
        commands.every = listen;
    } else if (!listen) {
        forget(*target);
    } else if (!portal_views_find(*target, PORTAL_TERMINAL, error)) {
        return false;
    } else if (heard_at(*target) == commands.count) {
        char **heard = realloc(commands.heard, (commands.count + 1) * sizeof *heard);
        char *copy = heard ? malloc(target->length + 1) : NULL;
        if (heard)
            commands.heard = heard;
        if (!copy)
            return fail_with(error, "Portal is out of memory");
        memcpy(copy, target->data, target->length);
        copy[target->length] = 0;
        commands.heard[commands.count++] = copy;
    }
    if (!listen)
        drop_commands(NULL, true);
    return true;
}

bool portal_terminal_commands_wanted(void)
{
    return commands.every || commands.count;
}

void portal_terminals_closed(portal_string target)
{
    drop_commands(&target, false);
    forget(target);
}

bool portal_terminals_commands(portal_text *json, portal_text *error)
{
    struct json array = {0};
    put(&array, "[", 1);
    for (const struct command *command = commands.first; command; command = command->next) {
        if (command != commands.first)
            put(&array, ",", 1);
        put(&array, command->data + command->target, command->length);
    }
    put(&array, "]", 1);
    if (array.failed) {
        /* They wait on, for a call with memory to spare. */
        free(array.data);
        return fail_with(error, "Portal is out of memory");
    }
    drop_commands(NULL, false);
    *json = (portal_text) {array.data, array.length};
    return true;
}

/* Without memory for it, the command is lost. */
void portal_terminal_command(portal_string target, int status, uint64_t nanoseconds,
                             portal_string title)
{
    if (!heard(target) || !portal_views_find(target, PORTAL_TERMINAL, NULL)
        || portal_views_fed(target))
        return;
    struct json json = {0};
    char numbers[64];
    put(&json, "{\"target\":", 10);
    put_string(&json, target);
    if (status >= 0)
        put(&json, numbers, (size_t) snprintf(numbers, sizeof numbers, ",\"exit\":%d", status));
    put(&json, numbers,
        (size_t) snprintf(numbers, sizeof numbers, ",\"nanoseconds\":%" PRIu64 ",\"title\":",
                          nanoseconds));
    put_string(&json, title);
    put(&json, "}", 1);
    struct command *command =
        json.failed ? NULL : malloc(sizeof *command + target.length + json.length);
    if (command) {
        *command = (struct command) {.target = target.length, .length = json.length};
        memcpy(command->data, target.data, target.length);
        memcpy(command->data + target.length, json.data, json.length);
        if (commands.last)
            commands.last->next = command;
        else
            commands.first = command;
        commands.last = command;
        /* One record for each.  Its reader takes every command that waits,
           so that those of several terminals reach Emacs in the order they
           ended: a later record may find none, and a record the pipe
           refused is made up for by the next. */
        portal_notify((portal_string) {"command", 7}, target, NULL, 0);
    }
    free(json.data);
}

void portal_terminal_input(portal_string target, const char *bytes, size_t length)
{
    if (portal_views_fed(target))
        portal_rex_input(target, bytes, length);
}
