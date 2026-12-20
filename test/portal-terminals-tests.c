/* SPDX-License-Identifier: GPL-3.0-or-later */
/* The core's terminal rules, native/Core/terminals.c, with the fake
   platform: option checks before creation, the theme catalog and applying a
   theme to every terminal, an opacity to every terminal, a text size to one, paste and Enter, reading
   text, what a terminal describes, the records that announce its changes, and the commands
   that ended, kept while Lisp listens.  The fake counts the
   primitives the core calls, and any call naming a destroyed view or a view
   of the wrong kind.  Records go to a real pipe, which the tests read as
   Emacs would. */
#define _POSIX_C_SOURCE 200809L

#include <fcntl.h>
#include <math.h>
#include <unistd.h>

#include "channel.h"
#include "portal-core-tests.h"
#include "terminals.h"

static int records = -1; /* The pipe's read end. */

/* Whether the pipe holds exactly EXPECTED now; read it all. */
static bool sent(const char *expected)
{
    static char buffer[1024];
    ssize_t count = read(records, buffer, sizeof buffer - 1);
    buffer[count > 0 ? count : 0] = '\0';
    if (strcmp(buffer, expected))
        fprintf(stderr, "Expected records \"%s\", got \"%s\"\n", expected, buffer);
    return !strcmp(buffer, expected);
}

static portal_option string_option(const char *name, const char *value)
{
    return (portal_option) {.name = text(name), .is_string = true, .string = text(value)};
}

static portal_option flag_option(const char *name, bool flag)
{
    return (portal_option) {.name = text(name), .flag = flag};
}

static portal_option number_option(const char *name, double number)
{
    return (portal_option) {.name = text(name), .is_number = true, .number = number,
                            .flag = true};
}

/* Open a terminal with COUNT OPTIONS; return its target to free, or NULL
   with *ERROR set. */
static char *open_terminal(const portal_option *options, size_t count, portal_text *error)
{
    portal_text target = {0};
    if (!portal_views_open(text("terminal"), options, count, &target, error))
        return NULL;
    return target.data;
}

static char *open_in(const char *directory)
{
    portal_text error = {0};
    portal_option directory_option = string_option("directory", directory);
    char *target = open_terminal(&directory_option, 1, &error);
    CHECK(target != NULL);
    free(error.data);
    return target;
}

static portal_view *handle(const char *target)
{
    return portal_views_find(text(target), PORTAL_TERMINAL, NULL);
}

static void test_options_are_checked_before_creation(void)
{
    const portal_option directory = string_option("directory", "/tmp");
    const struct {
        portal_option options[3];
        size_t count;
        const char *message;
    } cases[] = {
        {.count = 0, .message = "A terminal view needs a :directory"},
        {{flag_option("directory", false)}, 1, "A terminal view needs a :directory"},
        {{string_option("command", "ls")}, 1, "A terminal view needs a :directory"},
        {{flag_option("directory", true)}, 1, "Option :directory must be a string"},
        {{directory, flag_option("command", true)}, 2, "Option :command must be a string"},
        {{directory, flag_option("argv", true)}, 2, "Option :argv must be a string"},
        {{directory, string_option("command", "ls"), string_option("argv", "[]")},
         3, "A terminal view accepts either :command or :argv"},
        {{directory, flag_option("theme", true)}, 2, "Option :theme must be a string"},
        {{directory, string_option("theme", "Gamma")}, 2, "Unknown terminal theme: Gamma"},
        /* Names are exact. */
        {{directory, string_option("theme", "alpha")}, 2, "Unknown terminal theme: alpha"},
        {{directory, string_option("theme", "")}, 2, "Unknown terminal theme: "},
        /* A later duplicate wins. */
        {{directory, string_option("theme", "Alpha"), string_option("theme", "Gamma")},
         3,
         "Unknown terminal theme: Gamma"},
        {{directory, flag_option("directory", false)}, 2, "A terminal view needs a :directory"},
        {{directory, number_option("theme", 3)}, 2, "Option :theme must be a string"},
        /* A pair: both names are checked, and the error names the unknown one. */
        {{directory, string_option("theme", "Alpha"), string_option("dark-theme", "Gamma")},
         3,
         "Unknown terminal theme: Gamma"},
        {{directory, string_option("theme", "Gamma"), string_option("dark-theme", "Alpha")},
         3,
         "Unknown terminal theme: Gamma"},
        {{directory, string_option("theme", "Alpha"), flag_option("dark-theme", true)},
         3,
         "Option :dark-theme must be a string"},
        {{directory, string_option("dark-theme", "Alpha")}, 2, "Option :dark-theme needs a :theme"},
        {{directory, flag_option("theme", false), string_option("dark-theme", "Alpha")},
         3,
         "Option :dark-theme needs a :theme"},
        {{directory, string_option("points", "14")}, 2, "Option :points must be a number"},
        {{directory, flag_option("points", true)}, 2, "Option :points must be a number"},
        {{directory, number_option("points", 14), string_option("points", "14")},
         3,
         "Option :points must be a number"},
        {{directory, string_option("opacity", "0.5")}, 2, "Option :opacity must be a number"},
        {{directory, flag_option("opacity", true)}, 2, "Option :opacity must be a number"},
        {{directory, number_option("opacity", 1.01)}, 2,
         "A terminal's opacity is a number from 0 to 1"},
        {{directory, number_option("opacity", -0.01)}, 2,
         "A terminal's opacity is a number from 0 to 1"},
        {{directory, number_option("opacity", NAN)}, 2,
         "A terminal's opacity is a number from 0 to 1"},
        {{directory, number_option("opacity", 0.5), number_option("opacity", 2)},
         3,
         "A terminal's opacity is a number from 0 to 1"},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        portal_text error = {0};
        size_t created = portal_fake_calls().created;
        CHECK(!open_terminal(cases[i].options, cases[i].count, &error));
        if (!says(&error, cases[i].message))
            fprintf(stderr, "In case %zu\n", i);
        CHECK(portal_fake_calls().created == created);
    }

    /* What the core cannot check, the platform receives as given. */
    portal_text error = {0};
    const portal_option valid[] = {
        flag_option("directory", true), directory, string_option("command", "ls -l"),
        flag_option("theme", false), flag_option("quick", true), string_option("name", "x"),
    };
    struct portal_fake_calls before = portal_fake_calls();
    char *target = open_terminal(valid, sizeof valid / sizeof *valid, &error);
    CHECK(target != NULL);
    CHECK(shows(target, "\"directory\":\"/tmp\"", "\"command\":\"ls -l\"", "\"theme\":false",
                "\"quick\":true", "\"name\":\"x\"", NULL));
    /* Without a theme there is nothing to look up. */
    CHECK(portal_fake_calls().listed == before.listed);
    close_view(target);

    /* A pair passes as given; the platform shows each in its appearance. */
    const portal_option paired[] = {directory, string_option("theme", "Alpha"),
                                    string_option("dark-theme", "Ωmega")};
    target = open_terminal(paired, 3, &error);
    CHECK(target && shows(target, "\"theme\":\"Alpha\"", "\"dark-theme\":\"Ωmega\"", NULL));
    close_view(target);

    /* A size passes as given, fractions too; the platform clamps it with
       portal_terminal_points, as the fake does. */
    const portal_option sized[] = {directory, number_option("points", 6),
                                   number_option("points", 24.48)};
    target = open_terminal(sized, 3, &error);
    CHECK(target && shows(target, "\"points\":24.48", NULL));
    close_view(target);
    const portal_option large[] = {directory, number_option("points", 300)};
    target = open_terminal(large, 2, &error);
    CHECK(target && shows(target, "\"points\":72", NULL));
    close_view(target);
    const portal_option unsized[] = {directory, flag_option("points", false)};
    target = open_terminal(unsized, 2, &error);
    CHECK(target && shows(target, "\"points\":false", NULL));
    close_view(target);

    /* An opacity passes as given, both ends included, and nil means 1. */
    const portal_option opaque[] = {directory, number_option("opacity", 0),
                                    number_option("opacity", 0.85)};
    target = open_terminal(opaque, 3, &error);
    CHECK(target && shows(target, "\"opacity\":0.85", NULL));
    close_view(target);
    const portal_option ends[] = {directory, number_option("opacity", 1)};
    target = open_terminal(ends, 2, &error);
    CHECK(target && shows(target, "\"opacity\":1", NULL));
    close_view(target);
    const portal_option unset[] = {directory, flag_option("opacity", false)};
    target = open_terminal(unset, 2, &error);
    CHECK(target && shows(target, "\"opacity\":false", NULL));
    close_view(target);

    const portal_option argv[] = {directory, string_option("argv", "[\"/bin/ls\",\"-l\"]")};
    target = open_terminal(argv, 2, &error);
    CHECK(target && shows(target, "\"argv\":\"[\\\"/bin/ls\\\",\\\"-l\\\"]\"", NULL));
    close_view(target);

    const portal_option themed[] = {directory, string_option("theme", "Ωmega")};
    before = portal_fake_calls();
    target = open_terminal(themed, 2, &error);
    CHECK(target && shows(target, "\"theme\":\"Ωmega\"", NULL));
    CHECK(portal_fake_calls().listed == before.listed + 1);
    close_view(target);

    /* A platform that cannot list its themes creates nothing. */
    portal_fake_refuse(true);
    before = portal_fake_calls();
    CHECK(!open_terminal(themed, 2, &error));
    CHECK(says(&error, "The fake refuses to run view primitives"));
    portal_fake_refuse(false);
    CHECK(same_calls(portal_fake_calls(), before));

    /* Web views have no such rules. */
    char *web = open_view("web", &error, NULL);
    CHECK(web != NULL);
    close_view(web);
}

static void test_the_theme_catalog_is_sorted(void)
{
    portal_text json = {0}, error = {0};
    CHECK(portal_terminals_themes(&json, &error));
    const char *expected = "[\"Alpha\",\"Back\\\\slash \\\"quoted\\\"\",\"Beta\",\"Ωmega\"]";
    CHECK(json.data && json.length == strlen(expected) && !strcmp(json.data, expected));
    if (json.data && strcmp(json.data, expected))
        fprintf(stderr, "Got %s\n", json.data);
    free(json.data);
    portal_fake_refuse(true);
    CHECK(!portal_terminals_themes(&json, &error));
    CHECK(says(&error, "The fake refuses to run view primitives"));
    portal_fake_refuse(false);
}

static void test_a_theme_reaches_every_terminal(void)
{
    portal_text error = {0};
    portal_string beta = text("Beta"), gamma = text("Gamma"),
                  quoted = text("Back\\slash \"quoted\"");
    /* A name is checked even with no terminal open. */
    CHECK(!portal_terminals_theme(&gamma, NULL, &error));
    CHECK(says(&error, "Unknown terminal theme: Gamma"));
    CHECK(portal_terminals_theme(&beta, NULL, &error));

    char *web = open_view("web", &error, NULL);
    char *first = open_in("/"), *second = open_in("/"), *third = open_in("/");
    struct portal_fake_calls before = portal_fake_calls();
    CHECK(portal_terminals_theme(&beta, NULL, &error));
    CHECK(portal_fake_calls().listed == before.listed + 1);
    CHECK(portal_fake_calls().themed == before.themed + 3);
    CHECK(shows(first, "\"theme\":\"Beta\"", NULL));
    CHECK(shows(second, "\"theme\":\"Beta\"", NULL));
    CHECK(shows(third, "\"theme\":\"Beta\"", NULL));
    char *state = inspect(web);
    CHECK(state && !strstr(state, "\"theme\""));
    free(state);

    /* An unknown name touches no terminal. */
    before = portal_fake_calls();
    CHECK(!portal_terminals_theme(&gamma, NULL, &error));
    CHECK(says(&error, "Unknown terminal theme: Gamma"));
    CHECK(portal_fake_calls().themed == before.themed);
    CHECK(shows(second, "\"theme\":\"Beta\"", NULL));

    /* The default needs no lookup. */
    before = portal_fake_calls();
    CHECK(portal_terminals_theme(NULL, NULL, &error));
    CHECK(portal_fake_calls().listed == before.listed);
    CHECK(shows(first, "\"theme\":false", NULL));
    CHECK(shows(third, "\"theme\":false", NULL));
    CHECK(portal_terminals_theme(&quoted, NULL, &error));
    CHECK(shows(third, "\"theme\":\"Back\\\\slash \\\"quoted\\\"\"", NULL));

    /* A closed terminal is not themed. */
    close_view(second);
    before = portal_fake_calls();
    CHECK(portal_terminals_theme(&beta, NULL, &error));
    CHECK(portal_fake_calls().themed == before.themed + 2);

    /* A refusing platform changes nothing. */
    portal_fake_refuse(true);
    before = portal_fake_calls();
    CHECK(!portal_terminals_theme(NULL, NULL, &error));
    CHECK(says(&error, "The fake refuses to run view primitives"));
    CHECK(!portal_terminals_theme(&beta, NULL, &error));
    CHECK(says(&error, "The fake refuses to run view primitives"));
    portal_fake_refuse(false);
    CHECK(same_calls(portal_fake_calls(), before));
    CHECK(shows(first, "\"theme\":\"Beta\"", NULL));
    close_view(first);
    close_view(third);
    close_view(web);
    CHECK(!portal_fake_calls().misused);
}

static void test_an_opacity_reaches_every_terminal(void)
{
    portal_text error = {0};
    /* It is checked even with no terminal open. */
    struct portal_fake_calls before = portal_fake_calls();
    CHECK(!portal_terminals_opacity(1.5, &error));
    CHECK(says(&error, "A terminal's opacity is a number from 0 to 1"));
    CHECK(portal_terminals_opacity(0.5, &error));
    CHECK(same_calls(portal_fake_calls(), before));

    char *web = open_view("web", &error, NULL);
    const portal_option fed[] = {flag_option("fed", true)};
    char *first = open_in("/"), *second = open_terminal(fed, 1, &error), *third = open_in("/");
    CHECK(second != NULL);
    before = portal_fake_calls();
    CHECK(portal_terminals_opacity(0.85, &error));
    CHECK(portal_fake_calls().opaque == before.opaque + 3);
    CHECK(shows(first, "\"opacity\":0.85", NULL));
    CHECK(shows(second, "\"opacity\":0.85", NULL));
    CHECK(shows(third, "\"opacity\":0.85", NULL));
    char *state = inspect(web);
    CHECK(state && !strstr(state, "\"opacity\""));
    free(state);

    /* One out of range, or not a number, touches no terminal. */
    const double refused[] = {-0.5, 1.000001, NAN, INFINITY};
    for (size_t i = 0; i < sizeof refused / sizeof *refused; i++) {
        before = portal_fake_calls();
        CHECK(!portal_terminals_opacity(refused[i], &error));
        CHECK(says(&error, "A terminal's opacity is a number from 0 to 1"));
        CHECK(same_calls(portal_fake_calls(), before));
    }
    CHECK(shows(second, "\"opacity\":0.85", NULL));

    /* Both ends are opacities. */
    CHECK(portal_terminals_opacity(0, &error));
    CHECK(shows(third, "\"opacity\":0", NULL));
    CHECK(portal_terminals_opacity(1, &error));
    CHECK(shows(first, "\"opacity\":1", NULL));

    /* A rejecting terminal stops it there, as a theme does. */
    const portal_option broken[] = {string_option("directory", "/"),
                                    string_option("broken", "Metal is gone")};
    char *fourth = open_terminal(broken, 2, &error), *fifth = open_in("/");
    before = portal_fake_calls();
    CHECK(!portal_terminals_opacity(0.25, &error));
    CHECK(says(&error, "Metal is gone"));
    CHECK(portal_fake_calls().opaque == before.opaque + 3);
    CHECK(shows(third, "\"opacity\":0.25", NULL));
    state = inspect(fifth);
    CHECK(state && !strstr(state, "\"opacity\""));
    free(state);

    /* A refusing platform changes nothing. */
    portal_fake_refuse(true);
    before = portal_fake_calls();
    CHECK(!portal_terminals_opacity(0.5, &error));
    CHECK(says(&error, "The fake refuses to run view primitives"));
    portal_fake_refuse(false);
    CHECK(same_calls(portal_fake_calls(), before));
    CHECK(shows(first, "\"opacity\":0.25", NULL));
    close_view(first);
    close_view(second);
    close_view(third);
    close_view(fourth);
    close_view(fifth);
    close_view(web);
    CHECK(!portal_fake_calls().misused);
}

static void test_a_pair_reaches_every_terminal(void)
{
    portal_text error = {0};
    portal_string alpha = text("Alpha"), omega = text("Ωmega"), gamma = text("Gamma");
    char *first = open_in("/"), *second = open_in("/");
    CHECK(portal_terminals_theme(&alpha, &omega, &error));
    CHECK(shows(first, "\"theme\":\"Alpha\"", "\"dark-theme\":\"Ωmega\"", NULL));
    CHECK(shows(second, "\"theme\":\"Alpha\"", "\"dark-theme\":\"Ωmega\"", NULL));

    /* A single name is the pair of itself. */
    CHECK(portal_terminals_theme(&omega, NULL, &error));
    CHECK(shows(first, "\"theme\":\"Ωmega\"", "\"dark-theme\":\"Ωmega\"", NULL));

    /* An unknown name on either side touches no terminal, and is named. */
    struct portal_fake_calls before = portal_fake_calls();
    CHECK(!portal_terminals_theme(&alpha, &gamma, &error));
    CHECK(says(&error, "Unknown terminal theme: Gamma"));
    CHECK(!portal_terminals_theme(&gamma, &alpha, &error));
    CHECK(says(&error, "Unknown terminal theme: Gamma"));
    CHECK(portal_fake_calls().themed == before.themed);
    CHECK(shows(second, "\"theme\":\"Ωmega\"", "\"dark-theme\":\"Ωmega\"", NULL));

    /* A dark theme alone is no theme. */
    CHECK(!portal_terminals_theme(NULL, &alpha, &error));
    CHECK(says(&error, "A dark terminal theme needs a light one"));
    CHECK(portal_fake_calls().themed == before.themed);

    /* The default is neither. */
    CHECK(portal_terminals_theme(NULL, NULL, &error));
    CHECK(shows(first, "\"theme\":false", "\"dark-theme\":false", NULL));
    close_view(first);
    close_view(second);
    CHECK(!portal_fake_calls().misused);
}

static void test_a_rejected_theme_stops_at_that_terminal(void)
{
    portal_text error = {0};
    portal_string beta = text("Beta");
    const portal_option alpha[] = {string_option("directory", "/"),
                                   string_option("theme", "Alpha")};
    const portal_option broken[] = {alpha[0], alpha[1], string_option("broken", "Metal is gone")};
    char *first = open_terminal(alpha, 2, &error);
    char *second = open_terminal(broken, 3, &error);
    char *third = open_terminal(alpha, 2, &error);
    /* Terminals before it are themed, and it and those after are not. */
    struct portal_fake_calls before = portal_fake_calls();
    CHECK(!portal_terminals_theme(&beta, NULL, &error));
    CHECK(says(&error, "Metal is gone"));
    CHECK(portal_fake_calls().themed == before.themed + 1);
    CHECK(shows(first, "\"theme\":\"Beta\"", NULL));
    CHECK(shows(third, "\"theme\":\"Alpha\"", NULL));
    close_view(second);
    CHECK(portal_terminals_theme(&beta, NULL, &error));
    CHECK(shows(third, "\"theme\":\"Beta\"", NULL));
    close_view(first);
    close_view(third);
    CHECK(!portal_fake_calls().misused);
}

static void test_points_are_clamped(void)
{
    CHECK(portal_terminal_points(14) == 14);
    CHECK(portal_terminal_points(24.48) == 24.48);
    CHECK(portal_terminal_points(6) == 6);
    CHECK(portal_terminal_points(72) == 72);
    CHECK(portal_terminal_points(5.99) == 6);
    CHECK(portal_terminal_points(72.01) == 72);
    CHECK(portal_terminal_points(-1) == 6);
    CHECK(portal_terminal_points(1.0 / 0.0) == 72);
    CHECK(portal_terminal_points(-1.0 / 0.0) == 6);
    CHECK(portal_terminal_points(0.0 / 0.0) == 6);
}

static void test_a_text_size_reaches_one_terminal(void)
{
    portal_text error = {0};
    char *first = open_in("/"), *second = open_in("/");
    struct portal_fake_calls before = portal_fake_calls();
    CHECK(portal_terminals_text_size(text(first), 24.48, &error));
    CHECK(portal_fake_calls().sized == before.sized + 1);
    CHECK(shows(first, "\"points\":24.48", NULL));
    char *state = inspect(second);
    CHECK(state && !strstr(state, "\"points\""));
    free(state);

    /* A size out of range is shown at the nearest limit, not refused. */
    CHECK(portal_terminals_text_size(text(second), 300, &error));
    CHECK(shows(second, "\"points\":72", NULL));
    CHECK(portal_terminals_text_size(text(second), 2.5, &error));
    CHECK(shows(second, "\"points\":6", NULL));
    CHECK(shows(first, "\"points\":24.48", NULL));

    /* The platform's refusal is the error. */
    portal_fake_refuse(true);
    CHECK(!portal_terminals_text_size(text(first), 18, &error));
    CHECK(says(&error, "The fake refuses to run view primitives"));
    portal_fake_refuse(false);
    CHECK(shows(first, "\"points\":24.48", NULL));
    close_view(first);
    close_view(second);
    CHECK(!portal_fake_calls().misused);
}

static void test_paste_then_enter(void)
{
    portal_text error = {0}, scrollback = {0};
    char *terminal = open_in("/");
    struct portal_fake_calls before = portal_fake_calls();
    CHECK(portal_terminals_paste(text(terminal), text("echo "), false, &error));
    CHECK(portal_fake_calls().entered == before.entered);
    CHECK(portal_terminals_paste(text(terminal), text("hi"), true, &error));
    CHECK(portal_fake_calls().entered == before.entered + 1);
    CHECK(portal_terminals_paste(text(terminal), (portal_string) {"", 0}, true, &error));
    CHECK(portal_terminals_text(text(terminal), &scrollback, &error));
    CHECK(scrollback.data && !strcmp(scrollback.data, "echo hi\n\n"));
    free(scrollback.data);
    /* Reading is repeatable. */
    CHECK(portal_terminals_text(text(terminal), &scrollback, &error));
    CHECK(scrollback.data && !strcmp(scrollback.data, "echo hi\n\n"));
    free(scrollback.data);

    /* A failed paste presses no Enter. */
    const portal_option broken[] = {string_option("directory", "/"),
                                    string_option("broken", "No surface")};
    char *failing = open_terminal(broken, 2, &error);
    before = portal_fake_calls();
    CHECK(!portal_terminals_paste(text(failing), text("rm -rf ~"), true, &error));
    CHECK(says(&error, "No surface"));
    CHECK(!portal_terminals_text(text(failing), &scrollback, &error));
    CHECK(says(&error, "No surface"));
    portal_fake_refuse(true);
    CHECK(!portal_terminals_paste(text(terminal), text("x"), true, &error));
    CHECK(says(&error, "The fake refuses to run view primitives"));
    CHECK(!portal_terminals_text(text(terminal), &scrollback, &error));
    CHECK(says(&error, "The fake refuses to run view primitives"));
    portal_fake_refuse(false);
    CHECK(portal_fake_calls().entered == before.entered);
    close_view(failing);
    close_view(terminal);
}

static void test_targets_must_name_open_terminals(void)
{
    portal_text error = {0}, scrollback = {0};
    char *web = open_view("web", &error, NULL);
    char *terminal = open_in("/");
    char *closed = open_in("/");
    char *stale = strdup(closed);
    close_view(closed);
    const char *targets[] = {web, stale, "terminal:0", "", "terminal"};
    struct portal_fake_calls before = portal_fake_calls();
    for (size_t i = 0; i < sizeof targets / sizeof *targets; i++) {
        char message[64];
        snprintf(message, sizeof message, "No Portal view %s", targets[i]);
        CHECK(!portal_terminals_paste(text(targets[i]), text("x"), true, &error));
        CHECK(says(&error, message));
        CHECK(!portal_terminals_text(text(targets[i]), &scrollback, &error));
        CHECK(says(&error, message));
        CHECK(!portal_terminals_text_size(text(targets[i]), 14, &error));
        CHECK(says(&error, message));
    }
    CHECK(same_calls(portal_fake_calls(), before));
    free(stale);
    close_view(terminal);
    close_view(web);
    CHECK(!portal_fake_calls().misused);
}

static void test_a_terminal_describes_itself(void)
{
    portal_text error = {0};
    char *terminal = open_in("/");
    CHECK(shows(terminal, "\"kind\":\"terminal\",\"visible\":false", "\"ready\":true",
                "\"title\":\"Fake terminal\"", "\"pwd\":\"\"", "\"columns\":80",
                "\"rows\":24", "\"exited\":false", NULL));
    /* A process that exits leaves its view open until Lisp closes it. */
    portal_fake_exit(handle(terminal));
    char expected[64];
    snprintf(expected, sizeof expected, "terminal %s\n", terminal);
    CHECK(sent(expected));
    CHECK(shows(terminal, "\"exited\":true", "\"ready\":true", NULL));
    CHECK(portal_views_place(text(terminal), (portal_edges) {0, 0, 10, 10}, text("one"),
                             &error));
    CHECK(shows(terminal, "\"visible\":true", "\"exited\":true", NULL));
    size_t destroyed = portal_fake_calls().destroyed;
    close_view(terminal);
    CHECK(portal_fake_calls().destroyed == destroyed + 1);
}

static void test_changes_announce_once_until_inspected(void)
{
    portal_text error = {0};
    char *terminal = open_in("/"), *other = open_in("/");
    char *web = open_view("web", &error, NULL);
    char expected[64], expected_other[64];
    snprintf(expected, sizeof expected, "terminal %s\n", terminal);
    snprintf(expected_other, sizeof expected_other, "terminal %s\n", other);
    CHECK(sent(""));
    /* Text of any length stays with the platform: Emacs inspects for it. */
    portal_fake_report(handle(terminal), "vim notes.md", "/tmp/a b é");
    CHECK(sent(expected));
    /* Until Emacs inspects, later changes send nothing more. */
    portal_fake_report(handle(terminal), "zsh", "/tmp");
    portal_fake_exit(handle(terminal));
    portal_terminal_changed(text(terminal));
    CHECK(sent(""));
    CHECK(shows(terminal, "\"title\":\"zsh\"", "\"pwd\":\"/tmp\"", "\"exited\":true",
                NULL));
    portal_terminal_changed(text(terminal));
    CHECK(sent(expected));
    /* Each terminal announces its own changes. */
    portal_terminal_changed(text(other));
    CHECK(sent(expected_other));
    CHECK(shows(other, "\"exited\":false", NULL));
    /* Web views, unknown targets and closed terminals announce nothing. */
    char *closed = strdup(other);
    close_view(other);
    const char *silent[] = {web, closed, "terminal:0", "", "terminal"};
    for (size_t i = 0; i < sizeof silent / sizeof *silent; i++)
        portal_terminal_changed(text(silent[i]));
    CHECK(sent(""));
    free(closed);
    close_view(terminal);
    close_view(web);
    CHECK(!portal_fake_calls().misused);
}

/* Whether the waiting commands are exactly EXPECTED, a JSON array in which
   each %s stands for the next of TARGETS; they wait no longer. */
static bool commands_are(const char *expected, const char *const *targets)
{
    char wanted[1024];
    size_t length = 0, next = 0;
    for (const char *c = expected; *c && length + 64 < sizeof wanted; c++)
        if (c[0] == '%' && c[1] == 's') {
            length += (size_t) snprintf(wanted + length, sizeof wanted - length, "%s",
                                        targets[next++]);
            c++;
        } else {
            wanted[length++] = *c;
        }
    wanted[length] = 0;
    portal_text json = {0}, error = {0};
    bool same = portal_terminals_commands(&json, &error) && !strcmp(json.data, wanted);
    if (!same)
        fprintf(stderr, "Expected commands %s, got %s\n", wanted,
                json.data ? json.data : error.data ? error.data : "nothing");
    free(json.data);
    free(error.data);
    return same;
}

static void test_commands_wait_for_emacs_while_it_listens(void)
{
    portal_text error = {0};
    const portal_option fed_option[] = {flag_option("fed", true)};
    char *terminal = open_in("/"), *other = open_in("/");
    char *fed = open_terminal(fed_option, 1, &error);
    char *web = open_view("web", &error, NULL);
    CHECK(fed != NULL);
    char record[64], record_other[64], expected[256];
    snprintf(record, sizeof record, "command %s\n", terminal);
    snprintf(record_other, sizeof record_other, "command %s\n", other);
    CHECK(sent(""));
    /* Nobody listens at first: nothing is kept and nothing is sent, and
       the platform is told it need prepare nothing. */
    CHECK(!portal_terminal_commands_wanted());
    portal_terminal_command(text(terminal), 0, 1, text("make"));
    CHECK(sent(""));
    CHECK(commands_are("[]", NULL));
    /* Listening, each command that ends waits with its own record, and
       Emacs receives them all at once in the order they ended, whichever
       terminal each ended in.  A status the engine did not give is left
       out, and a title may hold anything. */
    CHECK(portal_terminals_command_events(NULL, true, &error));
    CHECK(portal_terminal_commands_wanted());
    portal_terminal_command(text(terminal), 0, 1500000000, text("make"));
    portal_terminal_command(text(other), 3, 20, text("cc count.c"));
    portal_terminal_command(text(terminal), -1, 0, text("a \"b\" \\ \xc3\xa9\n"));
    portal_terminal_command(text(terminal), 255, UINT64_MAX, text(""));
    snprintf(expected, sizeof expected, "%s%s%s%s", record, record_other, record, record);
    CHECK(sent(expected));
    CHECK(commands_are(
        "[{\"target\":\"%s\",\"exit\":0,\"nanoseconds\":1500000000,\"title\":\"make\"},"
        "{\"target\":\"%s\",\"exit\":3,\"nanoseconds\":20,\"title\":\"cc count.c\"},"
        "{\"target\":\"%s\",\"nanoseconds\":0,\"title\":\"a \\\"b\\\" \\\\ \xc3\xa9\\u000a\"},"
        "{\"target\":\"%s\",\"exit\":255,\"nanoseconds\":18446744073709551615,\"title\":\"\"}]",
        (const char *[]) {terminal, other, terminal, terminal}));
    /* Received once: the reader of a later record finds none. */
    CHECK(commands_are("[]", NULL));
    /* Receiving leaves a terminal's change record alone. */
    portal_terminal_changed(text(terminal));
    portal_terminal_command(text(terminal), 0, 1, text("ls"));
    portal_terminal_changed(text(terminal));
    snprintf(expected, sizeof expected, "terminal %s\n%s", terminal, record);
    CHECK(sent(expected));
    CHECK(commands_are("[{\"target\":\"%s\",\"exit\":0,\"nanoseconds\":1,\"title\":\"ls\"}]",
                       (const char *[]) {terminal}));
    portal_terminal_changed(text(terminal));
    CHECK(sent(""));
    /* What waits for a terminal goes when its view closes; the others'
       wait on.  A fed terminal's output may be a replay: none of its
       commands is kept.  Nor is one for a web view or a target that names
       no view. */
    char *closed = strdup(other);
    portal_terminal_command(text(other), 0, 1, text("left behind"));
    portal_terminal_command(text(terminal), 0, 1, text("kept"));
    portal_terminal_command(text(other), 0, 1, text("left behind too"));
    snprintf(expected, sizeof expected, "%s%s%s", record_other, record, record_other);
    CHECK(sent(expected));
    close_view(other);
    const char *silent[] = {fed, web, closed, "terminal:0", "", "terminal"};
    for (size_t i = 0; i < sizeof silent / sizeof *silent; i++)
        portal_terminal_command(text(silent[i]), 0, 1, text("replayed"));
    CHECK(sent(""));
    CHECK(commands_are("[{\"target\":\"%s\",\"exit\":0,\"nanoseconds\":1,\"title\":\"kept\"}]",
                       (const char *[]) {terminal}));
    free(closed);
    /* Once Lisp stops listening, those that wait are dropped, and later
       ones are not kept, until it listens again. */
    portal_terminal_command(text(terminal), 0, 1, text("waiting"));
    CHECK(sent(record));
    CHECK(portal_terminals_command_events(NULL, false, &error));
    CHECK(!portal_terminal_commands_wanted());
    CHECK(commands_are("[]", NULL));
    portal_terminal_command(text(terminal), 0, 1, text("unheard"));
    CHECK(sent(""));
    CHECK(portal_terminals_command_events(NULL, true, &error));
    CHECK(commands_are("[]", NULL));
    portal_terminal_command(text(terminal), 1, 2, text("heard"));
    CHECK(sent(record));
    CHECK(commands_are("[{\"target\":\"%s\",\"exit\":1,\"nanoseconds\":2,\"title\":\"heard\"}]",
                       (const char *[]) {terminal}));
    CHECK(portal_terminals_command_events(NULL, false, &error));
    /* Asked for one terminal alone, only its commands are kept: another's
       that ended meanwhile is not there for whoever asks for that one
       later. */
    char *third = open_in("/");
    char record_third[64];
    snprintf(record_third, sizeof record_third, "command %s\n", third);
    portal_string one = text(terminal), two = text(third);
    CHECK(portal_terminals_command_events(&one, true, &error));
    CHECK(portal_terminals_command_events(&one, true, &error));
    CHECK(portal_terminal_commands_wanted());
    portal_terminal_command(text(third), 0, 1, text("before anyone asked"));
    portal_terminal_command(text(terminal), 0, 1, text("mine"));
    CHECK(sent(record));
    CHECK(portal_terminals_command_events(&two, true, &error));
    portal_terminal_command(text(third), 0, 1, text("asked for"));
    CHECK(sent(record_third));
    CHECK(commands_are("[{\"target\":\"%s\",\"exit\":0,\"nanoseconds\":1,\"title\":\"mine\"},"
                       "{\"target\":\"%s\",\"exit\":0,\"nanoseconds\":1,\"title\":\"asked for\"}]",
                       (const char *[]) {terminal, third}));
    /* A terminal no longer asked for loses what waits for it, and only it;
       asked for with every terminal too, it loses nothing until neither
       holds. */
    portal_terminal_command(text(terminal), 0, 1, text("stays"));
    portal_terminal_command(text(third), 0, 1, text("goes"));
    snprintf(expected, sizeof expected, "%s%s", record, record_third);
    CHECK(sent(expected));
    CHECK(portal_terminals_command_events(&two, false, &error));
    CHECK(commands_are("[{\"target\":\"%s\",\"exit\":0,\"nanoseconds\":1,\"title\":\"stays\"}]",
                       (const char *[]) {terminal}));
    CHECK(portal_terminals_command_events(NULL, true, &error));
    portal_terminal_command(text(terminal), 0, 1, text("both"));
    portal_terminal_command(text(third), 0, 1, text("every"));
    CHECK(sent(expected));
    CHECK(portal_terminals_command_events(NULL, false, &error));
    CHECK(commands_are("[{\"target\":\"%s\",\"exit\":0,\"nanoseconds\":1,\"title\":\"both\"}]",
                       (const char *[]) {terminal}));
    CHECK(portal_terminals_command_events(&one, false, &error));
    CHECK(!portal_terminal_commands_wanted());
    /* Closing a view ends the asking for it, and only an open terminal can
       be asked for; one no longer asked for need not be open. */
    CHECK(portal_terminals_command_events(&two, true, &error));
    char *gone = strdup(third);
    close_view(third);
    CHECK(!portal_terminal_commands_wanted());
    portal_string none = text(gone), page = text(web);
    CHECK(!portal_terminals_command_events(&none, true, &error));
    snprintf(expected, sizeof expected, "No Portal view %s", gone);
    CHECK(says(&error, expected));
    CHECK(!portal_terminals_command_events(&page, true, &error));
    snprintf(expected, sizeof expected, "No Portal view %s", web);
    CHECK(says(&error, expected));
    CHECK(portal_terminals_command_events(&none, false, &error));
    CHECK(!portal_terminal_commands_wanted());
    free(gone);
    CHECK(sent(""));
    CHECK(portal_terminals_command_events(NULL, false, &error));
    close_view(terminal);
    close_view(fed);
    close_view(web);
    CHECK(!portal_fake_calls().misused);
}

int main(void)
{
    int fds[2];
    if (pipe(fds) || fcntl(fds[0], F_SETFL, O_NONBLOCK) == -1)
        abort();
    records = fds[0];
    CHECK(portal_channel_connect(fds[1]));
    test_options_are_checked_before_creation();
    test_the_theme_catalog_is_sorted();
    test_a_theme_reaches_every_terminal();
    test_a_pair_reaches_every_terminal();
    test_a_rejected_theme_stops_at_that_terminal();
    test_an_opacity_reaches_every_terminal();
    test_points_are_clamped();
    test_a_text_size_reaches_one_terminal();
    test_paste_then_enter();
    test_targets_must_name_open_terminals();
    test_a_terminal_describes_itself();
    test_changes_announce_once_until_inspected();
    test_commands_wait_for_emacs_while_it_listens();
    CHECK(!portal_fake_calls().misused);
    portal_channel_connect(-1);
    close(records);
    if (failures) {
        fprintf(stderr, "%d checks failed\n", failures);
        return 1;
    }
    puts("The terminal rules passed");
    printf("%d checks passed\n", checks);
    return 0;
}
