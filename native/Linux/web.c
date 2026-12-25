/* SPDX-License-Identifier: GPL-3.0-or-later */
/* A page: a web view's content, WPE WebKit drawing through a platform of
   Portal's own.  Built into portal-web.so, which portal.so opens at the
   first web view (web.h): only this file includes WPE WebKit's headers.

   WPEPlatform asks a host for three classes, subclassed here: a display,
   which names the GPU and makes the rest; a toplevel, which carries the
   size and scale; and a view, which WebKit hands each finished frame, a
   DMABUF, in render_buffer.  The view gives that frame to the presenter's
   stage, as a terminal's renderer does (presenter.c): the presenter
   imports it as a wl_buffer, presents it to the Portal view at a frame
   callback, tells WebKit it was shown at the frame callback after that
   (wpe_view_buffer_rendered, which is when WebKit draws the next), and
   that its buffer is free once the compositor releases it
   (wpe_view_buffer_released).

   Threads.  WebKit runs on a thread of its own, iterating a GLib context
   of its own, so that a page draws, plays and scrolls while Lisp is busy
   or collecting.  Every call into WebKit goes to that thread (on_webkit),
   and what WebKit tells Portal comes back to Emacs's main thread through
   GLib's default context (on_main).  Two calls wait for WebKit's thread:
   making a page and ending one.  WebKit's thread waits for Emacs's only
   when a page asks for a window, which WebKit wants at once
   (web_create_window): while it waits, Emacs's thread refuses the window
   rather than wait for WebKit's itself (on_webkit_wait).  The four other
   questions the core answers, where a page may go, what to do with a
   response, where a download goes, and whether a page may use the camera
   or microphone, WebKit lets Portal answer later: each crosses to Emacs's
   thread, and its answer back.

   What a page is told and asked.  A hosted app's page gets the bridge,
   window.portalBridge, whose messages a script in a world of its own, in
   the top frame only, passes on: WPE WebKit does not say which frame
   posted a message, and no other frame can reach that world (bridge_*).
   The core's links script runs in another world of its own.  Navigations
   are asked about as WebKit decides on them; WebKit does not say whether
   one is the main frame's, so a link the user clicks counts as the main
   frame's, and the main frame's is asked about again as its response
   comes, which WebKit does say (web_decide).  Finding counts
   the matches but cannot say which is selected: WebKit's own index is not
   given out.  The appearance is the process's, WebKit's dark mode, not a
   page's: every page shows the one set last.  WPE WebKit has no printing.

   Input.  A key comes from the view's widget (input.c) with the text the
   input method committed for it, which an input method context of the
   page's hands to WebKit as the key's text.  WebKit does not say whether
   a page used a key: WPE's PageClientImpl::doneWithKeyEvent is empty.  The
   key script, in a world of its own in every frame, reports each trusted
   keydown after its dispatch, with its modifiers, its time and whether the
   page prevented its default; the time, which Portal gave the press, says
   which press the report is for (event_time); and an offered chord is
   used when the page prevented it (key_reported).

   What a toolkit would draw, Emacs asks.  WPE WebKit draws no dialog,
   menu or file chooser: it emits a signal, which a host answers then or
   later.  A script's dialog, a <select>'s menu, the context menu, a file
   chooser and a request for a camera or microphone are each a question,
   kept on WebKit's thread until answered, and sent to Lisp as a "question"
   message (portal_web_ask), which asks in the minibuffer and answers with
   portal_web_answer.  The clipboard is Emacs's: a page's copy goes to
   Emacs's kill ring, and its paste reads what the main thread last
   learned the clipboard holds (PortalClipboard). */
#define _GNU_SOURCE
#include <inttypes.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <wpe/webkit.h>
#include <glib/gstdio.h>
#include <wpe/wpe-platform.h>

#include "web.h"

#ifndef EGL_DRM_RENDER_NODE_FILE_EXT
#define EGL_DRM_RENDER_NODE_FILE_EXT 0x3377
#endif

/* What the page calls in portal.so. */
static const struct portal_web_host *host;

static struct {
    GMainContext *context; /* WebKit's thread's. */
    /* WebKit's thread and Emacs's main thread.  A call for one of them runs
       at once only on it: g_main_context_invoke would run it on any thread
       that can acquire the context. */
    GThread *owner, *main;
    WPEDisplay *display;
    const struct portal_wayland *wayland;
    /* Pages draw in memory, as decided at the first (webkit_start). */
    bool memory;
    /* Under LOCK, with DONE signalled at each change: the window a page
       asked for that Emacs's thread has not answered (web_create_window),
       and the calls Emacs's thread waits on (on_webkit_wait). */
    GMutex lock;
    GCond done;
    struct window_request *asking;
    /* WebKit's thread's: each page by its serial, for answers that come
       after a page may have gone. */
    GHashTable *pages;
    /* The main thread's: the appearance set last, which every page shows,
       and whether that is dark now. */
    portal_appearance appearance;
    bool dark;
    /* The core's links script, as a hosted page starts it. */
    char *links, *find_script;
} webkit;

/* Calls between threads. */

/* Run CALL with DATA on OWNER, the thread that iterates CONTEXT: now, if
   this is that thread, or else from CONTEXT, in the order asked. */
static void run_on(GThread *owner, GMainContext *context, GSourceFunc call, gpointer data,
                   GDestroyNotify free_data)
{
    if (owner && g_thread_self() == owner) {
        call(data);
        if (free_data)
            free_data(data);
        return;
    }
    GSource *source = g_idle_source_new();
    g_source_set_priority(source, G_PRIORITY_DEFAULT);
    g_source_set_callback(source, call, data, free_data);
    g_source_attach(source, context);
    g_source_unref(source);
}

/* Run CALL with DATA on WebKit's thread: now, if this is that thread. */
static void on_webkit(GSourceFunc call, gpointer data, GDestroyNotify free_data)
{
    run_on(webkit.owner, webkit.context, call, data, free_data);
}

struct waited {
    GSourceFunc call;
    gpointer data;
    bool done;
};

static gboolean waited_run(gpointer data)
{
    struct waited *waited = data;
    waited->call(waited->data);
    g_mutex_lock(&webkit.lock);
    waited->done = true;
    g_cond_broadcast(&webkit.done);
    g_mutex_unlock(&webkit.lock);
    return G_SOURCE_REMOVE;
}

/* A page's request for a window, which WebKit's thread waits on while
   Emacs's answers it (web_create_window): referenced by both. */
struct window_request {
    uint64_t serial; /* The opener's. */
    char *url;
    bool answered;            /* Under webkit.lock. */
    struct page *page;        /* The window's, once answered, or NULL. */
    struct portal_view *view; /* Emacs's thread's: the window's view, while it makes it. */
};

static void window_request_clear(gpointer data)
{
    g_free(((struct window_request *) data)->url);
}

static void window_request_release(gpointer data)
{
    g_atomic_rc_box_release_full(data, window_request_clear);
}

/* Answer the window request waiting, under webkit.lock: with PAGE, or with
   none. */
static void window_answer(struct window_request *asked, struct page *page)
{
    asked->answered = true;
    asked->page = page;
    if (webkit.asking == asked)
        webkit.asking = NULL;
    g_cond_broadcast(&webkit.done);
}

/* Run CALL with DATA on WebKit's thread and wait for it to return: only
   from Emacs's main thread.  WebKit's thread may be waiting for this one,
   for a window a page asked for: that page gets none, rather than both
   threads waiting for ever. */
static void on_webkit_wait(GSourceFunc call, gpointer data)
{
    struct waited waited = {.call = call, .data = data};
    run_on(NULL, webkit.context, waited_run, &waited, NULL);
    g_mutex_lock(&webkit.lock);
    while (!waited.done) {
        if (webkit.asking)
            window_answer(webkit.asking, NULL);
        g_cond_wait(&webkit.done, &webkit.lock);
    }
    g_mutex_unlock(&webkit.lock);
}

/* Run CALL with DATA on Emacs's main thread, from GLib's default context,
   which Emacs runs whenever it waits for input. */
static void on_main(GSourceFunc call, gpointer data, GDestroyNotify free_data)
{
    run_on(webkit.main, g_main_context_default(), call, data, free_data);
}

/* The page. */

/* The presses given to WebKit that the key script has not reported yet,
   at most this many. */
enum { PRESSES = 64 };

struct press {
    uint64_t number;
    guint32 time; /* The time WebKit was given it at: see event_time. */
    bool control, alt, meta;
    bool modifier; /* A modifier key's own press, whose modifiers WebKit adds. */
};

/* Presses are given to WebKit at least this many milliseconds apart, and a
   report is its press's if its time is within this much of the press's. */
enum { PRESS_SPACING = 5 };
static const double report_tolerance = 2.5;

struct page {
    struct portal_view *view; /* The main thread's. */
    uint64_t serial;
    struct portal_stage *stage;

    /* WebKit's thread's. */
    WebKitWebView *web;
    WPEView *wpe;
    WPEToplevel *toplevel;
    WPEInputMethodContext *method;
    /* The web view's context, for DIRECTORY or none: see context_of. */
    WebKitWebContext *context;
    char *directory;
    const char *typing; /* The text of the key being given to WebKit. */
    char *preedit;
    int preedit_cursor;
    bool mapped;
    /* A load started and has not committed, failed or ended: WebKit's URL
       is then where it is going, not a move of the document on screen. */
    bool provisional;
    /* What the main thread last told WebKit's of the view, for a web view
       made again (load_on_webkit). */
    int32_t width, height, scale;
    bool shown, focused;

    /* The latest frame WebKit rendered and the stage has not taken, and
       the WebKit view that rendered it, under LOCK: the presenter's thread
       takes them, and never reads WPE, which a web view made again
       replaces on WebKit's (page_remake). */
    pthread_mutex_t lock;
    WPEBuffer *latest;
    WPEView *latest_view;

    /* What WebKit said of the page, the main thread's. */
    char *url, *title, *error;
    bool loading;
    const char *cursor;
    bool terminated;

    /* Keys, the main thread's.  Each press given to WebKit is numbered and
       kept in PRESSES until the key script reports it, with the time it
       was given at, which travels with it: WebKit makes the keydown's
       time from it (event_time), and the report says that time on the
       document's clock.  So within a document a report's time less its
       press's is the same for every press, OFFSET, to the coarseness of
       the document's clock; and a report is the press's whose time it
       fits, which a press that never reports cannot take from another.
       Presses older than the one a report is for are dropped: theirs never
       came.  OFFSET is learned, CALIBRATED, from the first report that
       came with one press waiting, which is that press's, and follows each
       report after, as the document's clock drifts from Emacs's.  A report
       no later than a press dropped from a full queue is that press's.
       Three reports in a row that fit no press, as when the wall clock was
       set, leave the page ADRIFT: no report settles an offer, each giving
       up, until the document or its process goes.  Before calibration, a
       report is the oldest press's whose modifiers are its own, as WebKit
       dispatches presses in order and the script reports them in order.
       A press numbered OFFER_NUMBER is with the page while OFFERING: the
       report for that press, and for no other, settles it. */
    uint64_t pressed;
    GQueue presses;
    bool calibrated;
    double offset;
    unsigned misses;
    /* Calibration was lost: no report settles an offer until the document
       or its process goes (presses_clear), as reports still on their way
       could not be told from a new press's. */
    bool adrift;
    /* The time of the newest press dropped from PRESSES, or 0: a report of
       that time or before is a dropped press's. */
    guint32 dropped_until;
    /* Reports still to come, before calibration, for presses dropped from
       PRESSES, which a busy page let pile up past its length: the next
       this many are theirs.  Should one never come, no report settles an
       offer, which then gives up, until the document or its process goes.
       Calibrated, a dropped press's report fits no press. */
    unsigned dropped;
    bool offering;
    guint offer_timer;
    uint64_t offer_number;

    /* Questions asked and not answered, WebKit's thread's (struct
       question); and the main thread's media questions, by number, with
       what to grant once allowed (struct media). */
    GList *questions;
    GHashTable *media;

    /* The compositor took no DMABUF of the page's: it shows nothing. */
    atomic_bool unshowable;
    atomic_ullong rendered, memory_frames;

    /* Set when it is made: a hosted app's page, with the bridge and the
       links script. */
    bool hosted;
    /* WebKit's thread's, given to each web view it makes for the page: the
       zoom, the opacity and its script, and the URL of the document the
       main frame committed last, which the bridge's messages come from. */
    double zoom, opacity;
    WebKitUserScript *opacity_script;
    char *document;
    /* WebKit's thread's: the URLs of links its document is about to
       follow to download (download_link). */
    GSList *downloading;
    /* WebKit's thread's: its downloads running; and finding, the finds
       waiting their turn, the one running, and the finding they belong to,
       which each commit and each end of finding starts anew. */
    GList *downloads;
    GQueue finds;
    struct find *finding_now;
    uint64_t finding;
    /* WebKit's thread's: the pages that share this one's web process, a
       page and the windows it opened, counted; the last ends it. */
    unsigned *family;
    /* The main thread's copies, for describe. */
    double zoom_shown, opacity_shown;
    /* Image cursors WebKit gave no pixels for. */
    atomic_ullong empty_cursors;
};

static void finding_anew(struct page *page, bool lost);

/* What a frame taken holds: references to WebKit's buffer and view, given
   back on WebKit's thread. */
struct held {
    struct portal_linux_frame frame;
    WPEView *view;
    WPEBuffer *buffer;
};

static GQuark texture_quark;
static atomic_ullong textures;

/* The platform's classes. */

G_DECLARE_FINAL_TYPE(PortalDisplay, portal_display, PORTAL, DISPLAY, WPEDisplay)
G_DECLARE_FINAL_TYPE(PortalToplevel, portal_toplevel, PORTAL, TOPLEVEL, WPEToplevel)
G_DECLARE_FINAL_TYPE(PortalWPEView, portal_wpe_view, PORTAL, WPE_VIEW, WPEView)
G_DECLARE_FINAL_TYPE(PortalMethod, portal_method, PORTAL, METHOD, WPEInputMethodContext)
G_DECLARE_FINAL_TYPE(PortalClipboard, portal_clipboard, PORTAL, CLIPBOARD, WPEClipboard)

struct _PortalDisplay {
    WPEDisplay parent;
    WPEDRMDevice *device;
    EGLDisplay egl;
    bool looked;
};
G_DEFINE_FINAL_TYPE(PortalDisplay, portal_display, WPE_TYPE_DISPLAY)

struct _PortalToplevel {
    WPEToplevel parent;
};
G_DEFINE_FINAL_TYPE(PortalToplevel, portal_toplevel, WPE_TYPE_TOPLEVEL)
static void portal_toplevel_class_init(PortalToplevelClass *class) { (void) class; }
static void portal_toplevel_init(PortalToplevel *self) { (void) self; }

struct _PortalWPEView {
    WPEView parent;
    struct page *page;
};
G_DEFINE_FINAL_TYPE(PortalWPEView, portal_wpe_view, WPE_TYPE_VIEW)

struct _PortalMethod {
    WPEInputMethodContext parent;
    struct page *page;
};
G_DEFINE_FINAL_TYPE(PortalMethod, portal_method, WPE_TYPE_INPUT_METHOD_CONTEXT)

struct _PortalClipboard {
    WPEClipboard parent;
};
G_DEFINE_FINAL_TYPE(PortalClipboard, portal_clipboard, WPE_TYPE_CLIPBOARD)

/* The page whose WebKit view is being made: a view and its input method
   are made inside webkit_web_view's construction, which takes no data. */
static struct page *making;

static gboolean display_connect(WPEDisplay *display, GError **error)
{
    (void) display, (void) error;
    return TRUE;
}

static WPEView *display_create_view(WPEDisplay *display)
{
    PortalWPEView *view = g_object_new(portal_wpe_view_get_type(), "display", display, NULL);
    view->page = making;
    return WPE_VIEW(view);
}

static WPEToplevel *display_create_toplevel(WPEDisplay *display, guint max_views)
{
    (void) max_views;
    return WPE_TOPLEVEL(g_object_new(portal_toplevel_get_type(), "display", display, NULL));
}

static WPEInputMethodContext *display_create_method(WPEDisplay *display, WPEView *view)
{
    (void) display;
    PortalMethod *method = g_object_new(portal_method_get_type(), "view", view, NULL);
    method->page = PORTAL_WPE_VIEW(view)->page;
    if (method->page)
        method->page->method = WPE_INPUT_METHOD_CONTEXT(method);
    return WPE_INPUT_METHOD_CONTEXT(method);
}

/* An EGL display on Emacs's Wayland connection, as a terminal's
   (terminal.c), and from it the compositor's GPU, both of whose nodes
   WebKit needs to make its frames DMABUFs. */
static void display_look(PortalDisplay *self)
{
    if (self->looked)
        return;
    self->looked = true;
    PFNEGLGETPLATFORMDISPLAYEXTPROC display_of =
        (PFNEGLGETPLATFORMDISPLAYEXTPROC) eglGetProcAddress("eglGetPlatformDisplayEXT");
    EGLDisplay egl = display_of
                         ? display_of(EGL_PLATFORM_WAYLAND_KHR, webkit.wayland->display, NULL)
                         : EGL_NO_DISPLAY;
    EGLint major, minor;
    if (egl == EGL_NO_DISPLAY || !eglInitialize(egl, &major, &minor))
        return;
    self->egl = egl;
    PFNEGLQUERYDISPLAYATTRIBEXTPROC query_display =
        (PFNEGLQUERYDISPLAYATTRIBEXTPROC) eglGetProcAddress("eglQueryDisplayAttribEXT");
    PFNEGLQUERYDEVICESTRINGEXTPROC query_device =
        (PFNEGLQUERYDEVICESTRINGEXTPROC) eglGetProcAddress("eglQueryDeviceStringEXT");
    EGLAttrib device = 0;
    if (!query_display || !query_device || !query_display(egl, EGL_DEVICE_EXT, &device))
        return;
    const char *primary = query_device((EGLDeviceEXT) device, EGL_DRM_DEVICE_FILE_EXT);
    const char *render = query_device((EGLDeviceEXT) device, EGL_DRM_RENDER_NODE_FILE_EXT);
    if (primary)
        self->device = wpe_drm_device_new(primary, render);
}

/* The GPU, for frames WebKit makes DMABUFs; none for frames it draws in
   memory, which the presenter copies into shared memory.  What WebKit is
   told the first time it asks, at the first page's first load, holds for
   every page of the process: so pages draw in memory only as decided then
   (webkit_start), or where EGL names no GPU, as with a software renderer. */
static WPEDRMDevice *display_get_drm_device(WPEDisplay *display)
{
    PortalDisplay *self = PORTAL_DISPLAY(display);
    if (webkit.memory)
        return NULL;
    display_look(self);
    return self->device;
}

static gpointer display_get_egl_display(WPEDisplay *display, GError **error)
{
    PortalDisplay *self = PORTAL_DISPLAY(display);
    display_look(self);
    if (!self->egl)
        g_set_error_literal(error, WPE_EGL_ERROR, WPE_EGL_ERROR_NOT_AVAILABLE,
                            "Portal: no EGL display on Emacs's connection");
    return self->egl;
}

static WPEClipboard *display_get_clipboard(WPEDisplay *display)
{
    return g_object_new(portal_clipboard_get_type(), "display", display, NULL);
}

static void portal_display_class_init(PortalDisplayClass *class)
{
    WPEDisplayClass *display = WPE_DISPLAY_CLASS(class);
    display->connect = display_connect;
    display->create_view = display_create_view;
    display->create_toplevel = display_create_toplevel;
    display->get_drm_device = display_get_drm_device;
    display->get_egl_display = display_get_egl_display;
    display->create_input_method_context = display_create_method;
    display->get_clipboard = display_get_clipboard;
}
static void portal_display_init(PortalDisplay *self) { (void) self; }

/* The view: WebKit's frames, to the stage. */

static gboolean view_render_buffer(WPEView *view, WPEBuffer *buffer, const WPERectangle *damage,
                                   guint damage_count, GError **error)
{
    (void) damage, (void) damage_count, (void) error;
    struct page *page = PORTAL_WPE_VIEW(view)->page;
    if (!page) {
        wpe_view_buffer_rendered(view, buffer);
        wpe_view_buffer_released(view, buffer);
        return TRUE;
    }
    atomic_fetch_add(&page->rendered, 1);
    pthread_mutex_lock(&page->lock);
    WPEBuffer *untaken = page->latest;
    WPEView *untaken_view = page->latest_view;
    page->latest = g_object_ref(buffer);
    page->latest_view = g_object_ref(view);
    pthread_mutex_unlock(&page->lock);
    if (untaken) {
        /* Never taken: WebKit draws one at a time, so this does not come. */
        wpe_view_buffer_rendered(untaken_view, untaken);
        wpe_view_buffer_released(untaken_view, untaken);
        g_object_unref(untaken);
        g_object_unref(untaken_view);
    }
    host->stage_ready(page->stage);
    return TRUE;
}

struct pointer_shape {
    uint64_t serial;
    const char *name;
};

static gboolean cursor_on_main(gpointer data)
{
    struct pointer_shape *shape = data;
    struct portal_view *view = host->view_find(shape->serial);
    if (view) {
        ((struct page *) view->content)->cursor = shape->name;
        host->input_cursor(view, shape->name);
    }
    return G_SOURCE_REMOVE;
}

static void view_set_cursor_from_name(WPEView *view, const char *name)
{
    struct page *page = PORTAL_WPE_VIEW(view)->page;
    if (!page)
        return;
    struct pointer_shape *shape = g_new(struct pointer_shape, 1);
    shape->serial = page->serial;
    shape->name = name && strcmp(name, "default") ? g_intern_string(name) : NULL;
    on_main(cursor_on_main, shape, g_free);
}

struct pointer_image {
    uint64_t serial;
    GBytes *pixels;
    int width, height, stride, hotspot_x, hotspot_y;
};

static void pointer_image_free(gpointer data)
{
    struct pointer_image *image = data;
    g_bytes_unref(image->pixels);
    g_free(image);
}

static gboolean cursor_image_on_main(gpointer data)
{
    struct pointer_image *image = data;
    struct portal_view *view = host->view_find(image->serial);
    if (view && host->input_cursor_image(view, image->pixels, image->width, image->height,
                                         image->stride, image->hotspot_x, image->hotspot_y))
        ((struct page *) view->content)->cursor = "image";
    return G_SOURCE_REMOVE;
}

/* A page's own cursor, as CSS's cursor: url(...) gives: an image, in
   ARGB8888. */
static void view_set_cursor_from_bytes(WPEView *view, GBytes *bytes, guint width, guint height,
                                       guint stride, guint hotspot_x, guint hotspot_y)
{
    struct page *page = PORTAL_WPE_VIEW(view)->page;
    if (!page)
        return;
    /* WPE WebKit 2.54's release build gives every image cursor no pixels:
       the call that reads them is inside an assertion, which it compiles
       away (ViewPlatform::setCursor), fixed in WebKit since. */
    if (!width || !height || !g_bytes_get_size(bytes)) {
        atomic_fetch_add(&page->empty_cursors, 1);
        return;
    }
    if (width > 512 || height > 512)
        return;
    struct pointer_image *image = g_new(struct pointer_image, 1);
    *image = (struct pointer_image) {page->serial, g_bytes_ref(bytes), (int) width, (int) height,
                                     (int) stride, (int) hotspot_x, (int) hotspot_y};
    on_main(cursor_image_on_main, image, pointer_image_free);
}

static void portal_wpe_view_class_init(PortalWPEViewClass *class)
{
    WPE_VIEW_CLASS(class)->render_buffer = view_render_buffer;
    WPE_VIEW_CLASS(class)->set_cursor_from_name = view_set_cursor_from_name;
    WPE_VIEW_CLASS(class)->set_cursor_from_bytes = view_set_cursor_from_bytes;
}
static void portal_wpe_view_init(PortalWPEView *self) { (void) self; }

/* The input method context: what Portal's own input method committed and
   composed, given to WebKit as an input method's. */

static void method_get_preedit(WPEInputMethodContext *context, gchar **text, GList **underlines,
                               guint *cursor)
{
    struct page *page = PORTAL_METHOD(context)->page;
    if (text)
        *text = g_strdup(page && page->preedit ? page->preedit : "");
    if (underlines)
        *underlines = NULL;
    if (cursor)
        *cursor = page ? (guint) page->preedit_cursor : 0;
}

static gboolean method_filter_key(WPEInputMethodContext *context, WPEEvent *event)
{
    struct page *page = PORTAL_METHOD(context)->page;
    if (!page || !page->typing || wpe_event_get_event_type(event) != WPE_EVENT_KEYBOARD_KEY_DOWN)
        return FALSE;
    /* The key's text, as an input method's commit. */
    g_signal_emit_by_name(context, "committed", page->typing);
    return TRUE;
}

static void portal_method_class_init(PortalMethodClass *class)
{
    WPEInputMethodContextClass *method = WPE_INPUT_METHOD_CONTEXT_CLASS(class);
    method->get_preedit_string = method_get_preedit;
    method->filter_key_event = method_filter_key;
}
static void portal_method_init(PortalMethod *self) { (void) self; }

/* The clipboard, which is Emacs's.  WebKit reads a clipboard on its own
   thread and at once, and GTK's is the main thread's and answers later: so
   WebKit's thread reads what the main thread last learned the system's
   clipboard holds (held).  GTK in Emacs's process cannot read what Emacs
   itself put on the clipboard, and Emacs does not see what GTK puts there
   once Emacs has owned it: so Emacs says what it puts there
   (web_clipboard), what a page copies goes to Emacs, which puts it there
   and in its kill ring (copied_on_main), and GTK reads only what other
   programs put there, each time its owner changes (clipboard_owned). */

/* What the system's clipboard held when the main thread last learned it,
   by format, an interned string, to GBytes, under LOCK.  Text is
   "text/plain;charset=utf-8" and "text/plain". */
static struct {
    GMutex lock;
    GHashTable *formats;
} held;

static const char plain_utf8[] = "text/plain;charset=utf-8", plain[] = "text/plain",
                  html[] = "text/html";

static GBytes *clipboard_read(WPEClipboard *clipboard, const char *format)
{
    (void) clipboard;
    g_mutex_lock(&held.lock);
    GBytes *bytes = held.formats ? g_hash_table_lookup(held.formats, g_intern_string(format)) : NULL;
    if (bytes)
        g_bytes_ref(bytes);
    g_mutex_unlock(&held.lock);
    return bytes;
}

/* The page last given input or a menu's choice, WebKit's thread's: the
   page that copies, since a page copies only for its user. */
static struct page *acting;

/* What a page copied, the main thread's from SERIAL's page: WebKit holds
   it, with formats Emacs's clipboard does not, until the clipboard
   changes to something else. */
struct copied {
    uint64_t serial;
    GBytes *text;
};

static void copied_free(struct copied *copied)
{
    if (!copied)
        return;
    if (copied->text)
        g_bytes_unref(copied->text);
    g_free(copied);
}

static struct copied *copying;

/* A page copied: Emacs puts its text on the clipboard and in its kill
   ring, which it tells the pages of (web_clipboard), and WebKit keeps what
   it copied. */
static gboolean copied_on_main(gpointer data)
{
    struct copied *copied = data;
    copied_free(copying);
    copying = copied;
    struct portal_view *view = copied->serial ? host->view_find(copied->serial) : NULL;
    gsize size = 0;
    const char *text = copied->text ? g_bytes_get_data(copied->text, &size) : NULL;
    if (view && text)
        host->copied((portal_string) {view->target, view->target_length},
                     (portal_string) {text, size});
    return G_SOURCE_REMOVE;
}

/* WebKit's clipboard changed: a page copied, for LOCAL, or the system's
   changed, as the main thread learned. */
static void clipboard_changed(WPEClipboard *clipboard, GPtrArray *formats, gboolean local,
                              WPEClipboardContent *content)
{
    if (local && content) {
        struct copied *copied = g_new0(struct copied, 1);
        copied->serial = acting ? acting->serial : 0;
        const char *text = wpe_clipboard_content_get_text(content);
        if (text)
            copied->text = g_bytes_new(text, strlen(text));
        on_main(copied_on_main, copied, NULL);
    }
    WPE_CLIPBOARD_CLASS(portal_clipboard_parent_class)->changed(clipboard, formats, local, content);
}

static void portal_clipboard_class_init(PortalClipboardClass *class)
{
    WPE_CLIPBOARD_CLASS(class)->read = clipboard_read;
    WPE_CLIPBOARD_CLASS(class)->changed = clipboard_changed;
}
static void portal_clipboard_init(PortalClipboard *self) { (void) self; }

/* What the main thread read of the system's clipboard, for WebKit's: the
   reading of GENERATION, waiting for WAITING answers; and whether its
   owner named its formats, as another program does and Emacs's own
   selection, which GTK in Emacs's process cannot read, does not. */
struct reading {
    uint64_t generation;
    unsigned waiting;
    GBytes *text, *html;
    bool named;
};

static uint64_t readings;

/* Emacs took the clipboard last, as far as the main thread has learned:
   a reading that finds nothing is then Emacs's own selection. */
static bool emacs_owns;

static gboolean read_on_webkit(gpointer data)
{
    struct reading *reading = data;
    GHashTable *formats = g_hash_table_new_full(g_direct_hash, g_direct_equal, NULL,
                                                (GDestroyNotify) g_bytes_unref);
    GPtrArray *names = g_ptr_array_new();
    if (reading->text) {
        g_hash_table_insert(formats, (gpointer) g_intern_static_string(plain_utf8),
                            g_bytes_ref(reading->text));
        g_hash_table_insert(formats, (gpointer) g_intern_static_string(plain),
                            g_bytes_ref(reading->text));
        g_ptr_array_add(names, (gpointer) g_intern_static_string(plain));
        g_ptr_array_add(names, (gpointer) g_intern_static_string(plain_utf8));
    }
    if (reading->html) {
        g_hash_table_insert(formats, (gpointer) g_intern_static_string(html),
                            g_bytes_ref(reading->html));
        g_ptr_array_add(names, (gpointer) g_intern_static_string(html));
    }
    g_ptr_array_add(names, NULL);
    g_mutex_lock(&held.lock);
    if (held.formats)
        g_hash_table_unref(held.formats);
    held.formats = formats;
    g_mutex_unlock(&held.lock);
    WPEClipboard *clipboard = webkit.display ? wpe_display_get_clipboard(webkit.display) : NULL;
    if (clipboard)
        WPE_CLIPBOARD_CLASS(portal_clipboard_parent_class)
            ->changed(clipboard, names->len > 1 ? names : NULL, FALSE, NULL);
    g_ptr_array_unref(names);
    return G_SOURCE_REMOVE;
}

static void reading_free(gpointer data)
{
    struct reading *reading = data;
    if (reading->text)
        g_bytes_unref(reading->text);
    if (reading->html)
        g_bytes_unref(reading->html);
    g_free(reading);
}

static bool same_bytes(GBytes *a, GBytes *b)
{
    return a == b || (a && b && g_bytes_equal(a, b));
}

/* Whether the clipboard holds TEXT, which a page copied: WebKit has it
   already, with formats the clipboard does not.  Anything else is
   another's, and WebKit's copy no longer the clipboard's. */
static bool still_copied(GBytes *text)
{
    if (copying && text && same_bytes(text, copying->text))
        return true;
    copied_free(copying);
    copying = NULL;
    return false;
}

/* One of READING's three requests answered: once all have, unless the
   clipboard changed again since, WebKit's thread takes what they read.
   No text where no owner named formats is Emacs's own selection, which
   Emacs says itself (web_clipboard), if it took the clipboard last; else
   the clipboard was cleared.  No text where the owner named formats is
   another program's that pages cannot paste, as an image.  Either way a
   page then pastes nothing, not what the clipboard held before. */
static void reading_answered(struct reading *reading)
{
    if (--reading->waiting)
        return;
    bool nothing = !reading->text && !reading->html;
    if (reading->generation != readings || (nothing && !reading->named && emacs_owns)
        || still_copied(reading->text)) {
        reading_free(reading);
        return;
    }
    emacs_owns = false;
    on_webkit(read_on_webkit, reading, reading_free);
}

static void read_text(GtkClipboard *clipboard, const gchar *text, gpointer data)
{
    (void) clipboard;
    struct reading *reading = data;
    if (text)
        reading->text = g_bytes_new(text, strlen(text));
    reading_answered(reading);
}

static void read_targets(GtkClipboard *clipboard, GdkAtom *atoms, gint count, gpointer data)
{
    (void) clipboard;
    struct reading *reading = data;
    reading->named = atoms && count > 0;
    reading_answered(reading);
}

static void read_html(GtkClipboard *clipboard, GtkSelectionData *selection, gpointer data)
{
    (void) clipboard;
    struct reading *reading = data;
    gint length = selection ? gtk_selection_data_get_length(selection) : -1;
    if (length > 0)
        reading->html = g_bytes_new(gtk_selection_data_get_data(selection), (gsize) length);
    reading_answered(reading);
}

/* Read the system's clipboard for WebKit, as its owner changed. */
static void clipboard_owned(GtkClipboard *clipboard, GdkEvent *event, gpointer data);

/* Emacs took the clipboard, holding *TEXT, which GTK cannot read from
   Emacs's own process: WebKit's thread takes *TEXT as the system's.  For a
   null TEXT, Emacs lost it, as when another program cleared it: what it
   holds now is read, nothing no longer Emacs's own. */
static void web_clipboard(const portal_string *text)
{
    if (!text) {
        emacs_owns = false;
        clipboard_owned(gtk_clipboard_get(GDK_SELECTION_CLIPBOARD), NULL, NULL);
        return;
    }
    readings++;
    emacs_owns = true;
    struct reading *reading = g_new0(struct reading, 1);
    reading->text = g_bytes_new(text->data, text->length);
    if (still_copied(reading->text))
        reading_free(reading);
    else
        on_webkit(read_on_webkit, reading, reading_free);
}

static void clipboard_owned(GtkClipboard *clipboard, GdkEvent *event, gpointer data)
{
    (void) event, (void) data;
    readings++;
    struct reading *reading = g_new0(struct reading, 1);
    reading->generation = readings;
    reading->waiting = 3;
    gtk_clipboard_request_targets(clipboard, read_targets, reading);
    gtk_clipboard_request_text(clipboard, read_text, reading);
    gtk_clipboard_request_contents(clipboard, gdk_atom_intern_static_string(html), read_html,
                                   reading);
}

/* The stage's source. */

static struct portal_linux_frame *page_take(void *data)
{
    struct page *page = data;
    pthread_mutex_lock(&page->lock);
    WPEBuffer *buffer = page->latest;
    WPEView *view = page->latest_view;
    page->latest = NULL;
    page->latest_view = NULL;
    pthread_mutex_unlock(&page->lock);
    if (!buffer)
        return NULL;
    struct held *held = g_new0(struct held, 1);
    held->view = view;
    held->buffer = buffer;
    struct portal_linux_frame *frame = &held->frame;
    frame->own = held;
    frame->width = wpe_buffer_get_width(buffer);
    frame->height = wpe_buffer_get_height(buffer);
    /* A texture of its own for each of WebKit's buffers, for as long as
       it lives. */
    uint64_t texture = GPOINTER_TO_SIZE(g_object_get_qdata(G_OBJECT(buffer), texture_quark));
    if (!texture) {
        texture = atomic_fetch_add(&textures, 1) + 1;
        g_object_set_qdata(G_OBJECT(buffer), texture_quark, GSIZE_TO_POINTER(texture));
    }
    frame->texture = texture;
    if (WPE_IS_BUFFER_DMA_BUF(buffer)) {
        WPEBufferDMABuf *dmabuf = WPE_BUFFER_DMA_BUF(buffer);
        frame->fourcc = wpe_buffer_dma_buf_get_format(dmabuf);
        frame->modifier = wpe_buffer_dma_buf_get_modifier(dmabuf);
        frame->plane_count = MIN(wpe_buffer_dma_buf_get_n_planes(dmabuf), 4);
        for (uint32_t i = 0; i < frame->plane_count; i++) {
            frame->fds[i] = wpe_buffer_dma_buf_get_fd(dmabuf, i);
            frame->offsets[i] = wpe_buffer_dma_buf_get_offset(dmabuf, i);
            frame->strides[i] = wpe_buffer_dma_buf_get_stride(dmabuf, i);
        }
    } else {
        WPEBufferSHM *shm = WPE_BUFFER_SHM(buffer);
        atomic_fetch_add(&page->memory_frames, 1);
        frame->memory = true;
        frame->bgra = true;
        frame->pixels = g_bytes_get_data(wpe_buffer_shm_get_data(shm), NULL);
        frame->strides[0] = wpe_buffer_shm_get_stride(shm);
    }
    return frame;
}

static gboolean released_on_webkit(gpointer data)
{
    struct held *held = data;
    wpe_view_buffer_released(held->view, held->buffer);
    g_object_unref(held->buffer);
    g_object_unref(held->view);
    g_free(held);
    return G_SOURCE_REMOVE;
}

static void page_done(struct portal_linux_frame *frame)
{
    on_webkit(released_on_webkit, frame->own, NULL);
}

struct rendered {
    WPEView *view;
    WPEBuffer *buffer;
};

static gboolean rendered_on_webkit(gpointer data)
{
    struct rendered *rendered = data;
    wpe_view_buffer_rendered(rendered->view, rendered->buffer);
    g_object_unref(rendered->buffer);
    g_object_unref(rendered->view);
    g_free(rendered);
    return G_SOURCE_REMOVE;
}

static void page_shown(void *data, struct portal_linux_frame *frame)
{
    (void) data;
    struct held *held = frame->own;
    struct rendered *rendered = g_new(struct rendered, 1);
    rendered->view = g_object_ref(held->view);
    rendered->buffer = g_object_ref(held->buffer);
    on_webkit(rendered_on_webkit, rendered, NULL);
}

static gboolean unmap_on_webkit(gpointer data)
{
    struct page *page = data;
    if (page->wpe && page->mapped)
        wpe_view_unmap(page->wpe);
    page->mapped = false;
    return G_SOURCE_REMOVE;
}

/* The compositor refused a DMABUF of the page's, or a terminal's, after
   WebKit was told of the GPU: no page of this process can draw in memory
   (display_get_drm_device).  The page says it cannot be shown and stops
   drawing, rather than drawing frames that are each dropped; pages show
   again in the next Emacs, which knows from its first terminal. */
static void page_memory(void *data)
{
    struct page *page = data;
    if (webkit.memory || atomic_exchange(&page->unshowable, true))
        return;
    fprintf(stderr, "Portal: the compositor took no DMABUF of a page's: it cannot be shown "
                    "until Emacs starts again\n");
    on_webkit(unmap_on_webkit, page, NULL);
}

static const struct portal_stage_source page_source = {
    .take = page_take,
    .done = page_done,
    .shown = page_shown,
    .visible = NULL,
    .memory = page_memory,
};

/* WebKit's thread. */

static gpointer webkit_run(gpointer data)
{
    GMainLoop *loop = data;
    g_main_context_push_thread_default(g_main_loop_get_context(loop));
    g_main_loop_run(loop);
    return NULL;
}

static gboolean webkit_make(gpointer data)
{
    (void) data;
    texture_quark = g_quark_from_static_string("portal-web-texture");
    WPEDisplay *display = g_object_new(portal_display_get_type(), NULL);
    GError *error = NULL;
    if (!wpe_display_connect(display, &error)) {
        fprintf(stderr, "Portal: WebKit's display: %s\n", error->message);
        g_error_free(error);
        g_object_unref(display);
        return G_SOURCE_REMOVE;
    }
    wpe_display_set_primary(display);
    webkit.display = display;
    webkit.pages = g_hash_table_new(g_int64_hash, g_int64_equal);
    return G_SOURCE_REMOVE;
}

/* Start WebKit's thread and make the display there, once. */
static bool webkit_start(const struct portal_wayland *wayland, portal_text *error)
{
    static bool started;
    if (!started) {
        started = true;
        webkit.wayland = wayland;
        /* Pages draw in memory where the compositor takes no DMABUF: it
           has no way to, or it refused a terminal's already.
           PORTAL_TEST_WEB_MEMORY, for the checks, has them draw so as
           well, which only the process's first page can decide. */
        const char *test = getenv("PORTAL_TEST_WEB_MEMORY");
        webkit.memory = !wayland->dmabuf || host->dmabufs_refused() || (test && *test);
        webkit.main = g_thread_self();
        webkit.context = g_main_context_new();
        GMainLoop *loop = g_main_loop_new(webkit.context, FALSE);
        webkit.owner = g_thread_new("portal-webkit", webkit_run, loop);
        on_webkit_wait(webkit_make, NULL);
        GtkClipboard *clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
        g_signal_connect(clipboard, "owner-change", G_CALLBACK(clipboard_owned), NULL);
        clipboard_owned(clipboard, NULL, NULL);
    }
    return webkit.display != NULL || host->fail(error, "WebKit could not make a display for Portal");
}

/* What WebKit said, for the main thread. */

/* The key script, in a world of its own in every frame: each trusted
   keydown, once its dispatch is over, with its modifiers, whether the page
   prevented its default, and its time on the document's clock, in
   milliseconds. */
static const char key_script[] =
    "addEventListener('keydown', (event) => {"
    "  if (!event.isTrusted) return;"
    "  setTimeout(() => window.webkit.messageHandlers.portalKey.postMessage("
    "    [event.ctrlKey, event.altKey, event.metaKey, event.defaultPrevented,"
    "     performance.timeOrigin + event.timeStamp]), 0);"
    "}, true);";

static void offer_settle(struct page *page, bool used)
{
    if (!page->offering)
        return;
    page->offering = false;
    if (page->offer_timer)
        g_source_remove(page->offer_timer);
    page->offer_timer = 0;
    host->input_settle(page->view, used);
}

static void presses_clear(struct page *page)
{
    g_queue_clear_full(&page->presses, g_free);
    page->dropped = 0;
    page->dropped_until = 0;
    /* A new document's clock has an origin of its own. */
    page->calibrated = false;
    page->adrift = false;
    page->misses = 0;
}

struct key_report {
    uint64_t serial;
    bool control, alt, meta, prevented;
    double time;
};

/* The press REPORT is for, by order, before calibration: the oldest whose
   modifiers are the report's, those before it dropped. */
static struct press *press_by_order(struct page *page, const struct key_report *report)
{
    struct press *press;
    while ((press = g_queue_pop_head(&page->presses))) {
        if (press->modifier || (press->control == report->control &&
                                press->alt == report->alt && press->meta == report->meta))
            return press;
        g_free(press); /* It never reached a document: this report is a later one's. */
    }
    return NULL;
}

/* The press REPORT is for, by its time, those before it dropped; or NULL
   for a report of a press no longer kept. */
static struct press *press_by_time(struct page *page, const struct key_report *report)
{
    for (GList *link = page->presses.head; link; link = link->next) {
        struct press *press = link->data;
        double off = report->time - press->time - page->offset;
        if (off < -report_tolerance || off > report_tolerance)
            continue;
        while (g_queue_peek_head(&page->presses) != press)
            g_free(g_queue_pop_head(&page->presses));
        g_queue_pop_head(&page->presses);
        page->offset += off;
        page->misses = 0;
        return press;
    }
    /* A press dropped from a full queue, whose report came late: never
       another's. */
    if (page->dropped_until && report->time - page->offset <= page->dropped_until + report_tolerance)
        return NULL;
    /* Three in a row that fit no press, as when the wall clock was set: no
       report can be told to be a press's any more, so the presses go, an
       offer waiting gives up, and none is settled by a report until the
       document or its process goes. */
    if (!g_queue_is_empty(&page->presses) && ++page->misses >= 3) {
        g_queue_clear_full(&page->presses, g_free);
        page->calibrated = false;
        page->adrift = true;
    }
    return NULL;
}

static gboolean key_report_on_main(gpointer data)
{
    struct key_report *report = data;
    struct portal_view *view = host->view_find(report->serial);
    if (!view)
        return G_SOURCE_REMOVE;
    struct page *page = view->content;
    struct press *press;
    if (page->adrift) {
        return G_SOURCE_REMOVE;
    } else if (page->calibrated) {
        press = press_by_time(page, report);
    } else if (page->dropped) {
        page->dropped--;
        return G_SOURCE_REMOVE;
    } else {
        bool alone = g_queue_get_length(&page->presses) == 1;
        press = press_by_order(page, report);
        if (press && alone) {
            page->offset = report->time - press->time;
            page->calibrated = true;
            page->misses = 0;
            page->dropped = 0;
        }
    }
    if (press && page->offering && press->number == page->offer_number)
        offer_settle(page, report->prevented);
    g_free(press);
    return G_SOURCE_REMOVE;
}

static void key_reported(WebKitUserContentManager *manager, JSCValue *value, gpointer data)
{
    (void) manager;
    struct page *page = data;
    if (!jsc_value_is_array(value))
        return;
    struct key_report *report = g_new0(struct key_report, 1);
    report->serial = page->serial;
    bool *flags[] = {&report->control, &report->alt, &report->meta, &report->prevented};
    for (guint i = 0; i < G_N_ELEMENTS(flags); i++) {
        JSCValue *item = jsc_value_object_get_property_at_index(value, i);
        *flags[i] = jsc_value_to_boolean(item);
        g_object_unref(item);
    }
    JSCValue *item = jsc_value_object_get_property_at_index(value, G_N_ELEMENTS(flags));
    report->time = jsc_value_to_double(item);
    g_object_unref(item);
    on_main(key_report_on_main, report, g_free);
}

/* News of the page, for the main thread. */
enum news_kind {
    NEWS_LOADING,
    NEWS_COMMITTED,
    NEWS_LOADED,
    NEWS_URL, /* Within the document, as by a fragment or pushState. */
    NEWS_TITLE,
    NEWS_FAILED,
    NEWS_ENDED,
};

struct news {
    uint64_t serial;
    enum news_kind kind;
    char *text, *url;
    bool within; /* NEWS_URL: a move of the document on screen. */
};

static void news_free(gpointer data)
{
    struct news *news = data;
    g_free(news->text);
    g_free(news->url);
    g_free(news);
}

static void replace(char **field, char **with)
{
    g_free(*field);
    *field = g_steal_pointer(with);
}

static gboolean news_on_main(gpointer data)
{
    struct news *news = data;
    struct portal_view *view = host->view_find(news->serial);
    if (!view)
        return G_SOURCE_REMOVE;
    struct page *page = view->content;
    portal_string target = {view->target, view->target_length};
    switch (news->kind) {
    case NEWS_LOADING:
        page->loading = true;
        g_clear_pointer(&page->error, g_free);
        page->terminated = false;
        break;
    case NEWS_COMMITTED:
        /* The document before has gone, and with it the reports of the
           presses it had not reported: WebKit's thread passes its reports
           on before it says the next one committed. */
        presses_clear(page);
        replace(&page->url, &news->url);
        if (page->url)
            host->committed(target, (portal_string) {page->url, strlen(page->url)});
        break;
    case NEWS_LOADED:
        page->loading = false;
        break;
    case NEWS_URL:
        /* Its key reports stay; and the core hears only of a move of the
           document on screen, not of where a load is going. */
        replace(&page->url, &news->url);
        if (page->url && news->within)
            host->moved(target, (portal_string) {page->url, strlen(page->url)});
        break;
    case NEWS_TITLE:
        replace(&page->title, &news->text);
        break;
    case NEWS_FAILED:
        page->loading = false;
        replace(&page->error, &news->text);
        host->failed(target, 0, (portal_string) {page->error, strlen(page->error)});
        break;
    case NEWS_ENDED:
        /* No report comes for a press its process had. */
        page->loading = false;
        page->terminated = true;
        presses_clear(page);
        offer_settle(page, false);
        replace(&page->error, &news->text);
        host->failed(target, 0, (portal_string) {page->error, strlen(page->error)});
        break;
    }
    if (news->url && news->kind != NEWS_COMMITTED)
        replace(&page->url, &news->url);
    return G_SOURCE_REMOVE;
}

static void tell(struct page *page, enum news_kind kind, const char *text, const char *url)
{
    struct news *news = g_new0(struct news, 1);
    news->serial = page->serial;
    news->kind = kind;
    news->text = g_strdup(text);
    news->url = g_strdup(url);
    on_main(news_on_main, news, news_free);
}

static void web_terminated(WebKitWebView *web, WebKitWebProcessTerminationReason reason,
                           gpointer data)
{
    (void) web;
    ((struct page *) data)->provisional = false;
    /* Finds waiting on the page get no answer. */
    finding_anew(data, true);
    tell(data, NEWS_ENDED,
         reason == WEBKIT_WEB_PROCESS_EXCEEDED_MEMORY_LIMIT
             ? "The page's web process stopped: it used too much memory."
             : "The page's web process stopped.",
         NULL);
}

static void web_load_changed(WebKitWebView *web, WebKitLoadEvent event, gpointer data)
{
    struct page *page = data;
    const char *url = webkit_web_view_get_uri(web);
    if (event == WEBKIT_LOAD_STARTED) {
        page->provisional = true;
    } else if (event == WEBKIT_LOAD_COMMITTED) {
        page->provisional = false;
        g_free(page->document);
        page->document = g_strdup(url);
        g_slist_free_full(g_steal_pointer(&page->downloading), g_free);
        /* A find never runs on a page it was not asked of. */
        finding_anew(page, true);
    }
    if (event == WEBKIT_LOAD_STARTED)
        tell(data, NEWS_LOADING, NULL, url);
    else if (event == WEBKIT_LOAD_COMMITTED)
        tell(data, NEWS_COMMITTED, NULL, url);
    else if (event == WEBKIT_LOAD_FINISHED)
        tell(data, NEWS_LOADED, NULL, url);
}

static gboolean web_load_failed(WebKitWebView *web, WebKitLoadEvent event, char *url,
                                GError *error, gpointer data)
{
    (void) web, (void) event, (void) url;
    ((struct page *) data)->provisional = false;
    /* A load cancelled, as by another, or turned into a download. */
    if (!g_error_matches(error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED) &&
        !g_error_matches(error, WEBKIT_POLICY_ERROR,
                         WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE))
        tell(data, NEWS_FAILED, error->message, NULL);
    return FALSE;
}

static void web_uri(GObject *web, GParamSpec *property, gpointer data)
{
    (void) property;
    struct page *page = data;
    const char *url = webkit_web_view_get_uri(WEBKIT_WEB_VIEW(web));
    if (!url)
        return;
    struct news *news = g_new0(struct news, 1);
    news->serial = page->serial;
    news->kind = NEWS_URL;
    news->url = g_strdup(url);
    /* WebKit says where a load is going before it says it started. */
    news->within = !page->provisional && !webkit_web_view_is_loading(WEBKIT_WEB_VIEW(web));
    on_main(news_on_main, news, news_free);
}

static void web_title(GObject *web, GParamSpec *property, gpointer data)
{
    (void) property;
    tell(data, NEWS_TITLE, webkit_web_view_get_title(WEBKIT_WEB_VIEW(web)), NULL);
}

/* A view's target, for a call into the core. */
static portal_string target_of(const struct portal_view *view)
{
    return (portal_string) {view->target, view->target_length};
}

static portal_string borrowed(const char *text)
{
    return (portal_string) {text ? text : "", text ? strlen(text) : 0};
}

/* The page of SERIAL on WebKit's thread, or NULL once it has gone. */
static struct page *page_on_webkit(uint64_t serial)
{
    return g_hash_table_lookup(webkit.pages, &serial);
}

/* The bridge.  A hosted app's page posts with portalBridge.postMessage,
   which hands the message, as JSON text, to a script in a world of its
   own, in the top frame only, by an event on the document: no other
   frame's script can reach that world, so a message the native handler
   gets is the main frame's.  The script checks that it is a JSON object,
   with its own JSON, which the page cannot replace, and posts it with its
   type. */
/* WPE WebKit does not say either that a navigation is a link's with a
   download attribute, which WebKit downloads once the navigation is
   allowed; the core lets a hosted app download where it would send the app
   elsewhere.  So the same script says which link is about to be followed
   to download, clicked in the document or made and clicked out of it, as
   a page saving what it made does, and the relay passes it on before the
   navigation is asked about (web_decide).  Only the page's own markup says
   so, as on macOS, and it can only make a navigation a download. */
static const char bridge_script[] =
    "window.portalBridge = {"
    "  postMessage: (message) => document.dispatchEvent("
    "    new CustomEvent('portal-bridge-message', {detail: JSON.stringify(message)})),"
    "};"
    "(() => {"
    "  const say = (anchor) => {"
    "    if (anchor && anchor.hasAttribute('download') && anchor.href)"
    "      document.dispatchEvent(new CustomEvent('portal-download-link', {detail: anchor.href}));"
    "  };"
    "  const click = HTMLAnchorElement.prototype.click;"
    "  HTMLAnchorElement.prototype.click = function () { say(this); return click.call(this); };"
    "  addEventListener('click', (event) => {"
    "    if (event.target instanceof Element) say(event.target.closest('a[download]'));"
    "  }, true);"
    "})();";
static const char bridge_relay[] =
    "document.addEventListener('portal-bridge-message', (event) => {"
    "  let value;"
    "  try { value = JSON.parse(event.detail); } catch (error) { return; }"
    "  if (!value || typeof value !== 'object' || Array.isArray(value)) return;"
    "  window.webkit.messageHandlers.portal.postMessage("
    "    [JSON.stringify(value), typeof value.type === 'string' ? value.type : '']);"
    "});"
    "document.addEventListener('portal-download-link', (event) => {"
    "  if (typeof event.detail === 'string')"
    "    window.webkit.messageHandlers.portalDownload.postMessage(event.detail);"
    "});";

/* A link the page is about to follow to download URL: the navigation to
   it is asked about as a download, once. */
static void download_link(WebKitUserContentManager *manager, JSCValue *value, gpointer data)
{
    (void) manager;
    struct page *page = data;
    if (!jsc_value_is_string(value))
        return;
    char *url = jsc_value_to_string(value);
    if (g_slist_find_custom(page->downloading, url, (GCompareFunc) strcmp))
        g_free(url);
    else
        page->downloading = g_slist_prepend(page->downloading, url);
}

struct message {
    uint64_t serial;
    char *json, *type, *url;
};

static void message_free(gpointer data)
{
    struct message *message = data;
    g_free(message->json);
    g_free(message->type);
    g_free(message->url);
    g_free(message);
}

static gboolean message_on_main(gpointer data)
{
    struct message *message = data;
    struct portal_view *view = host->view_find(message->serial);
    if (view)
        host->posted(target_of(view), (portal_sender) {true, borrowed(message->url)},
                     borrowed(message->type), borrowed(message->json));
    return G_SOURCE_REMOVE;
}

static char *item_string(JSCValue *array, guint index)
{
    JSCValue *item = jsc_value_object_get_property_at_index(array, index);
    char *text = jsc_value_is_string(item) ? jsc_value_to_string(item) : NULL;
    g_object_unref(item);
    return text;
}

static void bridge_posted(WebKitUserContentManager *manager, JSCValue *value, gpointer data)
{
    (void) manager;
    struct page *page = data;
    if (!jsc_value_is_array(value))
        return;
    struct message *message = g_new0(struct message, 1);
    message->serial = page->serial;
    message->json = item_string(value, 0);
    message->type = item_string(value, 1);
    message->url = g_strdup(page->document);
    if (!message->json || !message->type) {
        message_free(message);
        return;
    }
    on_main(message_on_main, message, message_free);
}

/* What portal_web_post sends, and the page's answer. */
struct delivery {
    uint64_t serial, token;
    char *message;
};

static void delivery_free(gpointer data)
{
    struct delivery *delivery = data;
    g_free(delivery->message);
    g_free(delivery);
}

static gboolean delivery_on_main(gpointer data)
{
    struct delivery *delivery = data;
    struct portal_view *view = host->view_find(delivery->serial);
    if (view)
        host->failed(target_of(view), delivery->token, borrowed(delivery->message));
    return G_SOURCE_REMOVE;
}

static void delivered(GObject *web, GAsyncResult *result, gpointer data)
{
    struct delivery *delivery = data;
    GError *error = NULL;
    JSCValue *value = webkit_web_view_call_async_javascript_function_finish(WEBKIT_WEB_VIEW(web),
                                                                           result, &error);
    if (value)
        g_object_unref(value);
    if (!error) {
        delivery_free(delivery);
        return;
    }
    delivery->message = g_strdup(error->message);
    g_error_free(error);
    on_main(delivery_on_main, delivery, delivery_free);
}

struct posting {
    struct page *page;
    uint64_t token;
    char *json;
};

static void posting_free(gpointer data)
{
    struct posting *posting = data;
    g_free(posting->json);
    g_free(posting);
}

static gboolean post_on_webkit(gpointer data)
{
    struct posting *posting = data;
    struct page *page = posting->page;
    struct delivery *delivery = g_new0(struct delivery, 1);
    delivery->serial = page->serial;
    delivery->token = posting->token;
    if (!page->web) {
        delivery->message = g_strdup("The page is gone");
        on_main(delivery_on_main, delivery, delivery_free);
        return G_SOURCE_REMOVE;
    }
    /* The message crosses as a string, and the page's own JSON reads it:
       data, never script text. */
    GVariantDict arguments;
    g_variant_dict_init(&arguments, NULL);
    g_variant_dict_insert(&arguments, "message", "s", posting->json);
    webkit_web_view_call_async_javascript_function(
        page->web, "return await window.portalBridge.receive(JSON.parse(message));", -1,
        g_variant_dict_end(&arguments), NULL, NULL, NULL, delivered, delivery);
    return G_SOURCE_REMOVE;
}

/* The links script, the core's: each click on a link to a local file in a
   hosted app's main frame, which WebKit would not follow from the app
   host's page, asked about as a navigation of the main frame. */

struct followed {
    uint64_t serial;
    char *url;
};

static void followed_free(gpointer data)
{
    struct followed *followed = data;
    g_free(followed->url);
    g_free(followed);
}

static void page_load(struct page *page, const char *url);

static gboolean follow_on_webkit(gpointer data)
{
    struct followed *followed = data;
    struct page *page = page_on_webkit(followed->serial);
    if (page)
        page_load(page, followed->url);
    return G_SOURCE_REMOVE;
}

static gboolean follow_on_main(gpointer data)
{
    struct followed *followed = data;
    struct portal_view *view = host->view_find(followed->serial);
    if (!view)
        return G_SOURCE_REMOVE;
    switch (host->navigating(target_of(view), borrowed(followed->url), true, false)) {
    case PORTAL_NAVIGATION_ALLOW: {
        /* The script cancelled the click, so an allowed link loads here. */
        struct followed *again = g_new0(struct followed, 1);
        *again = (struct followed) {followed->serial, g_strdup(followed->url)};
        on_webkit(follow_on_webkit, again, followed_free);
        break;
    }
    case PORTAL_NAVIGATION_EXTERNAL:
        host->open_external(followed->url);
        break;
    default:
        break;
    }
    return G_SOURCE_REMOVE;
}

static void link_followed(WebKitUserContentManager *manager, JSCValue *value, gpointer data)
{
    (void) manager;
    struct page *page = data;
    if (!jsc_value_is_string(value))
        return;
    struct followed *followed = g_new0(struct followed, 1);
    followed->serial = page->serial;
    followed->url = jsc_value_to_string(value);
    on_main(follow_on_main, followed, followed_free);
}

/* Where a page may go, and what it does with a response: the core's
   answers, asked for on Emacs's thread while WebKit waits on the decision. */

/* The schemes WebKit loads itself; a link to any other, such as mailto:,
   leaves the page whichever frame it is in. */
static bool webkit_loads(const char *url)
{
    static const char *const schemes[] = {"http:", "https:", "file:", "data:", "about:", "blob:"};
    for (size_t i = 0; i < G_N_ELEMENTS(schemes); i++)
        if (!g_ascii_strncasecmp(url, schemes[i], strlen(schemes[i])))
            return true;
    return false;
}

struct decided {
    uint64_t serial;
    WebKitPolicyDecision *decision; /* WebKit's thread's reference. */
    char *url;
    bool response, main_frame, showable, attachment, download;
    portal_navigation answer;
    bool gone;
};

static void decided_free(gpointer data)
{
    struct decided *decided = data;
    g_object_unref(decided->decision);
    g_free(decided->url);
    g_free(decided);
}

static gboolean decided_on_webkit(gpointer data)
{
    struct decided *decided = data;
    if (decided->gone) {
        webkit_policy_decision_ignore(decided->decision);
        return G_SOURCE_REMOVE;
    }
    switch (decided->answer) {
    case PORTAL_NAVIGATION_ALLOW:
        webkit_policy_decision_use(decided->decision);
        break;
    case PORTAL_NAVIGATION_DOWNLOAD:
        webkit_policy_decision_download(decided->decision);
        break;
    default:
        webkit_policy_decision_ignore(decided->decision);
        break;
    }
    return G_SOURCE_REMOVE;
}

static gboolean decide_on_main(gpointer data)
{
    struct decided *decided = data;
    struct portal_view *view = host->view_find(decided->serial);
    if (!view) {
        decided->gone = true;
    } else {
        portal_string target = target_of(view), url = borrowed(decided->url);
        decided->answer = !decided->response || decided->main_frame
                              ? host->navigating(target, url, decided->main_frame,
                                                 decided->download)
                              : PORTAL_NAVIGATION_ALLOW;
        if (decided->response && decided->answer == PORTAL_NAVIGATION_ALLOW)
            decided->answer = host->responding(target, decided->showable, decided->attachment);
        if (decided->answer == PORTAL_NAVIGATION_EXTERNAL)
            host->open_external(decided->url);
    }
    on_webkit(decided_on_webkit, decided, decided_free);
    return G_SOURCE_REMOVE;
}

/* Whether RESPONSE's server asks for it to be saved, with
   Content-Disposition: attachment. */
static bool attachment_of(WebKitURIResponse *response)
{
    SoupMessageHeaders *headers = webkit_uri_response_get_http_headers(response);
    const char *disposition =
        headers ? soup_message_headers_get_one(headers, "Content-Disposition") : NULL;
    if (!disposition)
        return false;
    char *kind = g_strstrip(g_strndup(disposition, strcspn(disposition, ";")));
    bool attachment = !g_ascii_strcasecmp(kind, "attachment");
    g_free(kind);
    return attachment;
}

static gboolean web_decide(WebKitWebView *web, WebKitPolicyDecision *decision,
                           WebKitPolicyDecisionType type, gpointer data)
{
    (void) web;
    struct page *page = data;
    struct decided *decided = g_new0(struct decided, 1);
    decided->serial = page->serial;
    if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) {
        WebKitResponsePolicyDecision *response = WEBKIT_RESPONSE_POLICY_DECISION(decision);
        WebKitURIResponse *received = webkit_response_policy_decision_get_response(response);
        decided->response = true;
        decided->url = g_strdup(webkit_uri_response_get_uri(received));
        /* The main frame's navigation is asked about again here, where
           WebKit says it is the main frame's. */
        decided->main_frame = webkit_response_policy_decision_is_main_frame_main_resource(response);
        decided->showable = webkit_response_policy_decision_is_mime_type_supported(response);
        decided->attachment = attachment_of(received);
    } else {
        WebKitNavigationAction *action = webkit_navigation_policy_decision_get_navigation_action(
            WEBKIT_NAVIGATION_POLICY_DECISION(decision));
        decided->url = g_strdup(webkit_uri_request_get_uri(webkit_navigation_action_get_request(action)));
        /* A window counts as the main frame; a scheme WebKit does not load
           leaves the page whichever frame asks; and a link the user
           clicked counts as the main frame's, so that it is decided before
           its site answers, in another frame too.  Any other navigation is
           not known to be the main frame's until its response. */
        decided->main_frame =
            type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION || !webkit_loads(decided->url)
            || (webkit_navigation_action_get_navigation_type(action)
                    == WEBKIT_NAVIGATION_TYPE_LINK_CLICKED
                && webkit_navigation_action_is_user_gesture(action));
        GSList *link = g_slist_find_custom(page->downloading, decided->url, (GCompareFunc) strcmp);
        if (link) {
            decided->download = true;
            g_free(link->data);
            page->downloading = g_slist_delete_link(page->downloading, link);
        }
    }
    if (!decided->url)
        decided->url = g_strdup("");
    decided->decision = g_object_ref(decision);
    on_main(decide_on_main, decided, NULL);
    return TRUE;
}

/* Downloads.  The core numbers each as it starts and names its file when
   WebKit knows a name for it; WebKit waits on both.  A download is
   referenced by WebKit's thread while it runs, and by each message about
   it on its way. */

struct download {
    uint64_t serial;          /* Its page's. */
    WebKitDownload *download; /* WebKit's thread's, until it ends. */
    uint64_t number;          /* The main thread's: the core's, or 0. */
    char *file;               /* The main thread's: where the core said. */
};

static void download_clear(gpointer data)
{
    g_free(((struct download *) data)->file);
}

static void download_release(gpointer data)
{
    g_atomic_rc_box_release_full(data, download_clear);
}

enum download_event { DOWNLOAD_STARTED, DOWNLOAD_NAMED, DOWNLOAD_ENDED };

struct download_news {
    struct download *download;
    enum download_event event;
    char *text; /* The URL, the name WebKit suggests, or why it failed. */
    bool failed;
};

static void download_news_free(gpointer data)
{
    struct download_news *news = data;
    download_release(news->download);
    g_free(news->text);
    g_free(news);
}

static gboolean download_on_main(gpointer data);

static void download_tell(struct download *download, enum download_event event, const char *text,
                          bool failed)
{
    struct download_news *news = g_new0(struct download_news, 1);
    *news = (struct download_news) {g_atomic_rc_box_acquire(download), event, g_strdup(text),
                                    failed};
    on_main(download_on_main, news, download_news_free);
}

struct download_answer {
    struct download *download;
    char *file; /* Where to write it, or NULL to cancel it. */
};

static void download_answer_free(gpointer data)
{
    struct download_answer *answer = data;
    download_release(answer->download);
    g_free(answer->file);
    g_free(answer);
}

static gboolean download_answer_on_webkit(gpointer data)
{
    struct download_answer *answer = data;
    WebKitDownload *download = answer->download->download;
    if (!download)
        return G_SOURCE_REMOVE;
    if (answer->file)
        webkit_download_set_destination(download, answer->file);
    else
        webkit_download_cancel(download);
    return G_SOURCE_REMOVE;
}

static void download_answer(struct download *download, const char *file)
{
    struct download_answer *answer = g_new0(struct download_answer, 1);
    *answer = (struct download_answer) {g_atomic_rc_box_acquire(download), g_strdup(file)};
    on_webkit(download_answer_on_webkit, answer, download_answer_free);
}

static gboolean download_on_main(gpointer data)
{
    struct download_news *news = data;
    struct download *download = news->download;
    switch (news->event) {
    case DOWNLOAD_STARTED: {
        struct portal_view *view = host->view_find(download->serial);
        download->number =
            view ? host->download_started(target_of(view), borrowed(news->text)) : 0;
        if (!download->number)
            download_answer(download, NULL);
        break;
    }
    case DOWNLOAD_NAMED: {
        if (!download->number)
            break;
        portal_string file = host->download_destination(download->number, borrowed(news->text));
        download->file = file.length ? g_strndup(file.data, file.length) : NULL;
        download_answer(download, download->file);
        break;
    }
    case DOWNLOAD_ENDED:
        if (!download->number)
            break;
        /* WebKit has stopped writing: a failed download leaves no file,
           which was a new one, the core's choice. */
        if (news->failed && download->file)
            g_unlink(download->file);
        portal_string error = borrowed(news->text);
        host->download_finished(download->number, news->failed ? &error : NULL);
        break;
    }
    return G_SOURCE_REMOVE;
}

static gboolean download_named(WebKitDownload *download, gchar *name, gpointer data)
{
    (void) download;
    download_tell(data, DOWNLOAD_NAMED, name, false);
    return TRUE; /* Its destination comes later, or it is cancelled. */
}

static void download_failed(WebKitDownload *download, GError *error, gpointer data)
{
    (void) download;
    struct download *running = data;
    /* Kept for its end, which comes after. */
    g_object_set_data_full(G_OBJECT(running->download), "portal-failure",
                           g_strdup(error->message), g_free);
}

static void download_ended(WebKitDownload *download, gpointer data)
{
    struct download *running = data;
    const char *failure = g_object_get_data(G_OBJECT(download), "portal-failure");
    struct page *page = page_on_webkit(running->serial);
    if (page) {
        GList *link = g_list_find(page->downloads, running);
        if (link) {
            page->downloads = g_list_delete_link(page->downloads, link);
            download_release(running);
        }
    }
    download_tell(running, DOWNLOAD_ENDED, failure, failure != NULL);
    g_signal_handlers_disconnect_by_data(download, running);
    running->download = NULL;
    g_object_unref(download);
    download_release(running);
}

static void download_started(WebKitNetworkSession *session, WebKitDownload *download,
                             gpointer data)
{
    (void) session, (void) data;
    WebKitWebView *web = webkit_download_get_web_view(download);
    struct page *page = web ? g_object_get_data(G_OBJECT(web), "portal-page") : NULL;
    if (!page) {
        webkit_download_cancel(download);
        return;
    }
    struct download *running = g_atomic_rc_box_new0(struct download);
    running->serial = page->serial;
    running->download = g_object_ref(download);
    /* One reference for its running, one for the page's list. */
    page->downloads = g_list_prepend(page->downloads, g_atomic_rc_box_acquire(running));
    g_signal_connect(download, "decide-destination", G_CALLBACK(download_named), running);
    g_signal_connect(download, "failed", G_CALLBACK(download_failed), running);
    g_signal_connect(download, "finished", G_CALLBACK(download_ended), running);
    WebKitURIRequest *request = webkit_download_get_request(download);
    download_tell(running, DOWNLOAD_STARTED, request ? webkit_uri_request_get_uri(request) : "",
                  false);
}

/* Windows.  WebKit wants the view for a window a page asks for at once,
   made from the opener's, so its thread waits while Emacs's asks the core,
   which has the window's view made (web_create_window_view), without
   waiting on WebKit's.  Then this thread makes the window's web view. */

static gboolean window_on_main(gpointer data)
{
    struct window_request *asked = data;
    g_mutex_lock(&webkit.lock);
    bool waiting = !asked->answered;
    g_mutex_unlock(&webkit.lock);
    struct portal_view *opener = waiting ? host->view_find(asked->serial) : NULL;
    if (!waiting)
        return G_SOURCE_REMOVE;
    bool opened = opener && host->window(target_of(opener), borrowed(asked->url), asked);
    struct portal_view *view = asked->view;
    asked->view = NULL;
    g_mutex_lock(&webkit.lock);
    bool late = asked->answered;
    if (!late)
        window_answer(asked, opened && view ? view->content : NULL);
    g_mutex_unlock(&webkit.lock);
    /* WebKit's thread gave up while the core made the window: Emacs's
       thread waited on it meanwhile, as when the core closed another
       view.  The window's view stays, with no page in it. */
    if (late && opened && view) {
        static const char gone[] = "The page that asked for this window stopped waiting for it.";
        host->failed(target_of(view), 0, (portal_string) {gone, sizeof gone - 1});
    }
    return G_SOURCE_REMOVE;
}

static void page_make_window(struct page *page, struct page *opener);

static WebKitWebView *web_create_window(WebKitWebView *web, WebKitNavigationAction *action,
                                        gpointer data)
{
    (void) web;
    struct page *page = data;
    WebKitURIRequest *request = webkit_navigation_action_get_request(action);
    struct window_request *asked = g_atomic_rc_box_new0(struct window_request);
    asked->serial = page->serial;
    asked->url = g_strdup(request ? webkit_uri_request_get_uri(request) : "");
    g_mutex_lock(&webkit.lock);
    webkit.asking = asked;
    /* Emacs's thread may be waiting on this one already: it answers. */
    g_cond_broadcast(&webkit.done);
    g_mutex_unlock(&webkit.lock);
    on_main(window_on_main, g_atomic_rc_box_acquire(asked), window_request_release);
    g_mutex_lock(&webkit.lock);
    while (!asked->answered)
        g_cond_wait(&webkit.done, &webkit.lock);
    struct page *window = asked->page;
    g_mutex_unlock(&webkit.lock);
    window_request_release(asked);
    if (!window)
        return NULL;
    page_make_window(window, page);
    return window->web;
}

static gboolean closed_on_main(gpointer data)
{
    struct portal_view *view = host->view_find(GPOINTER_TO_SIZE(data));
    if (view)
        host->closed(target_of(view));
    return G_SOURCE_REMOVE;
}

static void web_closed(WebKitWebView *web, gpointer data)
{
    (void) web;
    on_main(closed_on_main, GSIZE_TO_POINTER(((struct page *) data)->serial), NULL);
}

/* Finding.  WebKit's find in page starts after the page's selection, so a
   script in a world of its own first puts the selection where finding
   starts, from what is on screen, as on macOS; WebKit then selects the
   match, lights every match, and counts them up to the most the core
   counts.  It does not say which of them is selected, so the index is
   unknown.  A find runs whole before the next starts. */

struct find {
    uint64_t serial, finding;
    portal_find request;
    char *text;
    bool searching; /* WebKit has its search: its report is this find's. */
};

static void find_free(struct find *find)
{
    if (!find)
        return;
    g_free(find->text);
    g_free(find);
}

static void find_next(struct page *page);

static gboolean found_on_main(gpointer data)
{
    int64_t *found = data; /* Serial, token, count. */
    struct portal_view *view = host->view_find((uint64_t) found[0]);
    if (view)
        host->found(target_of(view), (uint64_t) found[1], 0, found[2], -1);
    return G_SOURCE_REMOVE;
}

static void find_complete(struct page *page, struct find *find, int64_t count)
{
    page->finding_now = NULL;
    if (find->finding == page->finding) {
        int64_t *found = g_new(int64_t, 3);
        found[0] = (int64_t) find->serial;
        found[1] = (int64_t) find->request.token;
        found[2] = count;
        on_main(found_on_main, found, g_free);
    }
    find_free(find);
    find_next(page);
}

static struct page *find_script_done(GObject *web, GAsyncResult *result, struct find *find)
{
    JSCValue *value =
        webkit_web_view_call_async_javascript_function_finish(WEBKIT_WEB_VIEW(web), result, NULL);
    if (value)
        g_object_unref(value);
    struct page *page = page_on_webkit(find->serial);
    if (!page || page->finding_now != find) {
        find_free(find);
        return NULL;
    }
    return page;
}

static void find_restored(GObject *web, GAsyncResult *result, gpointer data)
{
    struct page *page = find_script_done(web, result, data);
    if (page)
        find_complete(page, data, 0);
}

/* An interrupted start can still move the selection. Order its undo
   after the script and search, before any subsequent find. */
static void find_script(struct page *page, struct find *find, bool restore,
                        GAsyncReadyCallback callback)
{
    GVariantDict args;
    char origin[24], attempt[24];
    g_snprintf(origin, sizeof origin, "%" PRIu64, find->request.origin);
    g_snprintf(attempt, sizeof attempt, "%" PRIu64, find->request.token);
    g_variant_dict_init(&args, NULL);
    g_variant_dict_insert(&args, "origin", "s", origin);
    g_variant_dict_insert(&args, "attempt", "s", attempt);
    g_variant_dict_insert(&args, "backward", "b", find->request.backward);
    g_variant_dict_insert(&args, "restore", "b", restore);
    webkit_web_view_call_async_javascript_function(page->web, webkit.find_script, -1,
                                                   g_variant_dict_end(&args), "portal-find",
                                                   NULL, NULL, callback, callback ? find : NULL);
}

static void find_report(struct page *page, int64_t count)
{
    struct find *find = page->finding_now;
    if (!find || !find->searching)
        return;
    if (find->finding == page->finding && !count && !find->request.recount && page->web) {
        find->searching = false;
        find_script(page, find, true, find_restored);
        return;
    }
    find_complete(page, find, count);
}

static void web_found(WebKitFindController *controller, guint count, gpointer data)
{
    (void) controller;
    /* More than the most asked for comes as the largest count there is. */
    find_report(data, (int64_t) count);
}

static void web_not_found(WebKitFindController *controller, gpointer data)
{
    (void) controller;
    find_report(data, 0);
}

static void find_started(GObject *web, GAsyncResult *result, gpointer data)
{
    struct find *find = data;
    struct page *page = find_script_done(web, result, find);
    if (!page)
        return;
    if (find->finding != page->finding || !page->web) {
        page->finding_now = NULL;
        find_free(find);
        find_next(page);
        return;
    }
    guint32 options = WEBKIT_FIND_OPTIONS_WRAP_AROUND;
    if (!find->request.case_sensitive)
        options |= WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE;
    if (find->request.backward)
        options |= WEBKIT_FIND_OPTIONS_BACKWARDS;
    find->searching = true;
    webkit_find_controller_search(webkit_web_view_get_find_controller(page->web), find->text,
                                  options, find->request.limit);
}

/* Start the next find waiting, unless one runs. */
static void find_next(struct page *page)
{
    while (!page->finding_now && !g_queue_is_empty(&page->finds)) {
        struct find *find = g_queue_pop_head(&page->finds);
        if (find->finding != page->finding || !page->web) {
            find_free(find);
            continue;
        }
        page->finding_now = find;
        if (find->request.recount) {
            find->searching = true;
            webkit_find_controller_count_matches(webkit_web_view_get_find_controller(page->web),
                find->text, find->request.case_sensitive ? 0 : WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE,
                find->request.limit);
        } else
            find_script(page, find, false, find_started);
    }
}

/* A new finding: the finds waiting and the one running belong to the last,
   and report nothing.  The one running ends itself when its script or its
   search answers (find_started, find_report), unless WebKit has LOST its
   search, with the document or the process that had it: it ends now. */
static void finding_anew(struct page *page, bool lost)
{
    page->finding++;
    g_queue_clear_full(&page->finds, (GDestroyNotify) find_free);
    if (lost && page->finding_now && page->finding_now->searching) {
        find_free(page->finding_now);
        page->finding_now = NULL;
    }
}


/* Questions: what a toolkit would draw for the page, asked by Emacs. */

enum question_kind {
    QUESTION_DIALOG, /* A script's alert, confirm, prompt, or leaving the page. */
    QUESTION_SELECT, /* A <select>'s menu. */
    QUESTION_MENU,   /* The context menu. */
    QUESTION_FILES,  /* A file chooser. */
    QUESTION_MEDIA,  /* The use of a camera or microphone. */
};

/* A question the page waits on, WebKit's thread's, from when it is asked
   until it is answered, which WebKit requires of every one. */
struct question {
    uint64_t number;
    enum question_kind kind;
    struct page *page;
    WebKitScriptDialog *dialog;
    WebKitOptionMenu *menu;
    GPtrArray *actions; /* The context menu's, a GAction for each item offered. */
    WebKitFileChooserRequest *files;
    WebKitPermissionRequest *permission;
};

static atomic_ullong questions_asked;

static struct question *question_new(struct page *page, enum question_kind kind)
{
    struct question *question = g_new0(struct question, 1);
    question->number = atomic_fetch_add(&questions_asked, 1) + 1;
    question->kind = kind;
    question->page = page;
    page->questions = g_list_append(page->questions, question);
    return question;
}

/* The question of PAGE numbered NUMBER, no longer kept, or NULL. */
static struct question *question_take(struct page *page, uint64_t number)
{
    for (GList *link = page->questions; link; link = link->next) {
        struct question *question = link->data;
        if (question->number == number) {
            page->questions = g_list_delete_link(page->questions, link);
            return question;
        }
    }
    return NULL;
}

static void option_menu_closed(WebKitOptionMenu *menu, gpointer data);

/* Answer QUESTION, no longer kept: CHOICE, the index chosen or -1 for
   dismissed, with TEXTS, NULL-terminated, what was written or chosen. */
static void question_answer(struct question *question, int64_t choice, char **texts)
{
    switch (question->kind) {
    case QUESTION_DIALOG: {
        WebKitScriptDialog *dialog = question->dialog;
        switch (webkit_script_dialog_get_dialog_type(dialog)) {
        case WEBKIT_SCRIPT_DIALOG_CONFIRM:
        case WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM:
            webkit_script_dialog_confirm_set_confirmed(dialog, choice == 0);
            break;
        case WEBKIT_SCRIPT_DIALOG_PROMPT:
            /* Cancelled, the page's prompt() returns null. */
            if (choice == 0)
                webkit_script_dialog_prompt_set_text(dialog, texts && texts[0] ? texts[0] : "");
            break;
        case WEBKIT_SCRIPT_DIALOG_ALERT:
            break;
        }
        webkit_script_dialog_close(dialog);
        webkit_script_dialog_unref(dialog);
        break;
    }
    case QUESTION_SELECT:
        g_signal_handlers_disconnect_by_func(question->menu, option_menu_closed, question);
        /* WebKit expects the menu closed after a choice too. */
        if (choice >= 0 && (guint64) choice < webkit_option_menu_get_n_items(question->menu))
            webkit_option_menu_activate_item(question->menu, (guint) choice);
        webkit_option_menu_close(question->menu);
        g_object_unref(question->menu);
        break;
    case QUESTION_MENU:
        if (choice >= 0 && (guint64) choice < question->actions->len) {
            acting = question->page;
            g_action_activate(g_ptr_array_index(question->actions, choice), NULL);
        }
        g_ptr_array_unref(question->actions);
        break;
    case QUESTION_FILES:
        if (choice == 0 && texts && texts[0])
            webkit_file_chooser_request_select_files(question->files,
                                                     (const char *const *) texts);
        else
            webkit_file_chooser_request_cancel(question->files);
        g_object_unref(question->files);
        break;
    case QUESTION_MEDIA:
        if (choice == 0)
            webkit_permission_request_allow(question->permission);
        else
            webkit_permission_request_deny(question->permission);
        g_object_unref(question->permission);
        break;
    }
    g_free(question);
}

/* Answer each question PAGE waits on as dismissed: its view is going. */
static void questions_dismiss(struct page *page)
{
    while (page->questions) {
        struct question *question = page->questions->data;
        page->questions = g_list_delete_link(page->questions, page->questions);
        question_answer(question, -1, NULL);
    }
}

/* WebKit closed a <select>'s menu itself, as when its page went: the
   question needs no answer, and Emacs no asking. */
static void withdraw(struct page *page, uint64_t number);

static void option_menu_closed(WebKitOptionMenu *menu, gpointer data)
{
    struct question *question = data;
    g_signal_handlers_disconnect_by_func(menu, option_menu_closed, question);
    struct question *kept = question_take(question->page, question->number);
    if (kept) {
        withdraw(kept->page, kept->number);
        g_object_unref(kept->menu);
        g_free(kept);
    }
}

struct asking {
    uint64_t serial;
    struct json json;
};

static void asking_free(gpointer data)
{
    struct asking *asking = data;
    free(asking->json.data);
    g_free(asking);
}

static gboolean ask_on_main(gpointer data)
{
    struct asking *asking = data;
    struct portal_view *view = host->view_find(asking->serial);
    /* A view that has gone answers its questions as it goes. */
    if (view && !asking->json.failed)
        host->ask((portal_string) {view->target, view->target_length},
                  (portal_string) {asking->json.data, asking->json.length});
    return G_SOURCE_REMOVE;
}

/* Start the question NUMBER, of KIND, for PAGE's view: what to send Emacs,
   with the members after these to follow. */
static struct asking *asking_new(struct page *page, uint64_t number, const char *kind)
{
    struct asking *asking = g_new0(struct asking, 1);
    asking->serial = page->serial;
    char head[96];
    int length = snprintf(head, sizeof head, "{\"type\":\"question\",\"question\":%" PRIu64 ",\"kind\":",
                          number);
    put(&asking->json, head, (size_t) length);
    put_string(&asking->json, (portal_string) {kind, strlen(kind)});
    return asking;
}

static void put_member(struct json *json, const char *name)
{
    put(json, ",", 1);
    put_string(json, (portal_string) {name, strlen(name)});
    put(json, ":", 1);
}

static void put_text(struct json *json, const char *name, const char *text)
{
    put_member(json, name);
    put_string(json, (portal_string) {text ? text : "", text ? strlen(text) : 0});
}

static void put_flag(struct json *json, const char *name, bool flag)
{
    put_member(json, name);
    put(json, flag ? "true" : "false", flag ? 4 : 5);
}

/* Send ASKING to Emacs, from the main thread. */
static void ask(struct asking *asking)
{
    put(&asking->json, "}", 1);
    on_main(ask_on_main, asking, asking_free);
}

/* Tell Emacs that PAGE no longer waits on its question NUMBER, which
   WebKit dropped: Emacs forgets it, unasked. */
static void withdraw(struct page *page, uint64_t number)
{
    ask(asking_new(page, number, "withdrawn"));
}

/* The host of PAGE's document, or NULL for one without, such as a file. */
static char *page_host(struct page *page)
{
    const char *url = page->web ? webkit_web_view_get_uri(page->web) : NULL;
    GUri *uri = url ? g_uri_parse(url, G_URI_FLAGS_NONE, NULL) : NULL;
    char *name = uri && g_uri_get_host(uri) && *g_uri_get_host(uri)
                     ? g_ascii_strdown(g_uri_get_host(uri), -1)
                     : NULL;
    if (uri)
        g_uri_unref(uri);
    return name;
}

static gboolean web_script_dialog(WebKitWebView *web, WebKitScriptDialog *dialog, gpointer data)
{
    (void) web;
    struct page *page = data;
    struct question *question = question_new(page, QUESTION_DIALOG);
    question->dialog = webkit_script_dialog_ref(dialog);
    const char *kind = "alert";
    switch (webkit_script_dialog_get_dialog_type(dialog)) {
    case WEBKIT_SCRIPT_DIALOG_ALERT:
        break;
    case WEBKIT_SCRIPT_DIALOG_CONFIRM:
        kind = "confirm";
        break;
    case WEBKIT_SCRIPT_DIALOG_PROMPT:
        kind = "prompt";
        break;
    case WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM:
        kind = "leave";
        break;
    }
    struct asking *asking = asking_new(page, question->number, kind);
    char *name = page_host(page);
    put_text(&asking->json, "host", name);
    g_free(name);
    put_text(&asking->json, "message", webkit_script_dialog_get_message(dialog));
    if (webkit_script_dialog_get_dialog_type(dialog) == WEBKIT_SCRIPT_DIALOG_PROMPT)
        put_text(&asking->json, "text", webkit_script_dialog_prompt_get_default_text(dialog));
    ask(asking);
    return TRUE;
}

static gboolean web_option_menu(WebKitWebView *web, WebKitOptionMenu *menu,
                                WebKitRectangle *rectangle, gpointer data)
{
    (void) web, (void) rectangle;
    struct page *page = data;
    struct question *question = question_new(page, QUESTION_SELECT);
    question->menu = g_object_ref(menu);
    g_signal_connect(menu, "close", G_CALLBACK(option_menu_closed), question);
    struct asking *asking = asking_new(page, question->number, "select");
    put_member(&asking->json, "items");
    put(&asking->json, "[", 1);
    guint count = webkit_option_menu_get_n_items(menu);
    for (guint i = 0; i < count; i++) {
        WebKitOptionMenuItem *item = webkit_option_menu_get_item(menu, i);
        put(&asking->json, i ? ",{\"label\":" : "{\"label\":", i ? 10 : 9);
        const char *label = webkit_option_menu_item_get_label(item);
        put_string(&asking->json, (portal_string) {label ? label : "", label ? strlen(label) : 0});
        put_flag(&asking->json, "enabled", webkit_option_menu_item_is_enabled(item));
        put_flag(&asking->json, "group", webkit_option_menu_item_is_group_label(item));
        put_flag(&asking->json, "grouped", webkit_option_menu_item_is_group_child(item));
        put_flag(&asking->json, "selected", webkit_option_menu_item_is_selected(item));
        put(&asking->json, "}", 1);
    }
    put(&asking->json, "]", 1);
    ask(asking);
    return TRUE;
}

/* Whether the context menu offers ACTION: not those that do nothing, nor
   those that wait for what Linux's pages cannot do yet, the inspector and
   full screen; nor a new window, which WebKit then gives a web process of
   its own, where Portal's windows share their opener's and end with it, so
   that one of WebKit's processes was left running.  A download goes as a
   page's own do. */
static bool offered(WebKitContextMenuAction action)
{
    switch (action) {
    case WEBKIT_CONTEXT_MENU_ACTION_NO_ACTION:
    case WEBKIT_CONTEXT_MENU_ACTION_NO_GUESSES_FOUND:
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK_IN_NEW_WINDOW:
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_IMAGE_IN_NEW_WINDOW:
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_FRAME_IN_NEW_WINDOW:
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_VIDEO_IN_NEW_WINDOW:
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_AUDIO_IN_NEW_WINDOW:
    case WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT:
    case WEBKIT_CONTEXT_MENU_ACTION_ENTER_VIDEO_FULLSCREEN:
        return false;
    default:
        return true;
    }
}

/* Add MENU's items to ACTIONS and ASKING, each under the labels of the
   submenus it is in, PATH. */
static void menu_items(WebKitContextMenu *menu, const char *path, GPtrArray *actions,
                       struct asking *asking)
{
    for (GList *link = webkit_context_menu_get_items(menu); link; link = link->next) {
        WebKitContextMenuItem *item = link->data;
        if (webkit_context_menu_item_is_separator(item))
            continue;
        const char *title = webkit_context_menu_item_get_title(item);
        WebKitContextMenu *submenu = webkit_context_menu_item_get_submenu(item);
        if (submenu) {
            char *inner = path ? g_strdup_printf("%s: %s", path, title ? title : "")
                               : g_strdup(title ? title : "");
            menu_items(submenu, inner, actions, asking);
            g_free(inner);
            continue;
        }
        GAction *action = webkit_context_menu_item_get_gaction(item);
        if (!action || !offered(webkit_context_menu_item_get_stock_action(item)))
            continue;
        put(&asking->json, actions->len ? "," : "", actions->len ? 1 : 0);
        g_ptr_array_add(actions, g_object_ref(action));
        char *label = path ? g_strdup_printf("%s: %s", path, title ? title : "")
                           : g_strdup(title ? title : "");
        put(&asking->json, "{\"label\":", 9);
        put_string(&asking->json, (portal_string) {label, strlen(label)});
        g_free(label);
        put_flag(&asking->json, "enabled", g_action_get_enabled(action));
        GVariant *state = g_action_get_state(action);
        if (state) {
            put_flag(&asking->json, "checked",
                     g_variant_is_of_type(state, G_VARIANT_TYPE_BOOLEAN)
                         && g_variant_get_boolean(state));
            g_variant_unref(state);
        }
        put(&asking->json, "}", 1);
    }
}

static gboolean web_context_menu(WebKitWebView *web, WebKitContextMenu *menu,
                                 WebKitHitTestResult *hit, gpointer data)
{
    (void) web, (void) hit;
    struct page *page = data;
    /* WebKit acts for the latest context menu only: an earlier one is
       answered by none. */
    for (GList *link = page->questions; link;) {
        GList *next = link->next;
        struct question *question = link->data;
        if (question->kind == QUESTION_MENU) {
            page->questions = g_list_delete_link(page->questions, link);
            withdraw(page, question->number);
            question_answer(question, -1, NULL);
        }
        link = next;
    }
    struct question *question = question_new(page, QUESTION_MENU);
    question->actions = g_ptr_array_new_with_free_func(g_object_unref);
    struct asking *asking = asking_new(page, question->number, "menu");
    put_member(&asking->json, "items");
    put(&asking->json, "[", 1);
    menu_items(menu, NULL, question->actions, asking);
    put(&asking->json, "]", 1);
    ask(asking);
    /* WebKit then lets the items' actions act for this menu. */
    return TRUE;
}

static gboolean web_file_chooser(WebKitWebView *web, WebKitFileChooserRequest *request,
                                 gpointer data)
{
    (void) web;
    struct page *page = data;
    struct question *question = question_new(page, QUESTION_FILES);
    question->files = g_object_ref(request);
    struct asking *asking = asking_new(page, question->number, "files");
    put_flag(&asking->json, "multiple", webkit_file_chooser_request_get_select_multiple(request));
    const struct {
        const char *name;
        const char *const *values;
    } lists[] = {{"types", webkit_file_chooser_request_get_mime_types(request)},
                 {"selected", webkit_file_chooser_request_get_selected_files(request)}};
    for (size_t i = 0; i < G_N_ELEMENTS(lists); i++) {
        put_member(&asking->json, lists[i].name);
        put(&asking->json, "[", 1);
        for (size_t j = 0; lists[i].values && lists[i].values[j]; j++) {
            put(&asking->json, j ? "," : "", j ? 1 : 0);
            put_string(&asking->json, (portal_string) {lists[i].values[j],
                                                       strlen(lists[i].values[j])});
        }
        put(&asking->json, "]", 1);
    }
    ask(asking);
    return TRUE;
}

/* What the user is asked to let a page use, and what to grant once they
   do: the main thread's, until answered. */
struct media {
    uint64_t serial, number;
    char *origin, *frame, *host;
    unsigned devices;
};

static void media_free(gpointer data)
{
    struct media *media = data;
    g_free(media->origin);
    g_free(media->frame);
    g_free(media->host);
    g_free(media);
}

struct answered {
    struct page *page;
    uint64_t number;
    int64_t choice;
    char **texts;
};

static void answered_free(gpointer data)
{
    struct answered *answered = data;
    g_strfreev(answered->texts);
    g_free(answered);
}

static gboolean answer_on_webkit(gpointer data)
{
    struct answered *answered = data;
    struct question *question = question_take(answered->page, answered->number);
    if (question)
        question_answer(question, answered->choice, answered->texts);
    return G_SOURCE_REMOVE;
}

/* Answer PAGE's question NUMBER with CHOICE, from the main thread. */
static void answer(struct page *page, uint64_t number, int64_t choice, char **texts)
{
    struct answered *answered = g_new0(struct answered, 1);
    *answered = (struct answered) {page, number, choice, texts};
    on_webkit(answer_on_webkit, answered, answered_free);
}

/* The core decides on a page's use of devices; the user, when it asks. */
static gboolean media_on_main(gpointer data)
{
    struct media *media = data;
    struct portal_view *view = host->view_find(media->serial);
    if (!view) {
        media_free(media);
        return G_SOURCE_REMOVE;
    }
    struct page *page = view->content;
    portal_string target = {view->target, view->target_length};
    portal_string origin = {media->origin, strlen(media->origin)};
    portal_string frame = {media->frame, strlen(media->frame)};
    switch (host->media(target, origin, frame, media->devices)) {
    case PORTAL_PERMISSION_GRANT:
        answer(page, media->number, 0, NULL);
        media_free(media);
        break;
    case PORTAL_PERMISSION_DENY:
        answer(page, media->number, -1, NULL);
        media_free(media);
        break;
    case PORTAL_PERMISSION_ASK: {
        struct asking *asking = asking_new(page, media->number, "media");
        put_text(&asking->json, "host", media->host);
        put_text(&asking->json, "origin", media->origin);
        put_flag(&asking->json, "camera", media->devices & PORTAL_MEDIA_CAMERA);
        put_flag(&asking->json, "microphone", media->devices & PORTAL_MEDIA_MICROPHONE);
        put(&asking->json, "}", 1);
        if (!asking->json.failed)
            host->ask(target, (portal_string) {asking->json.data, asking->json.length});
        asking_free(asking);
        g_hash_table_insert(page->media, &media->number, media);
        break;
    }
    }
    return G_SOURCE_REMOVE;
}

/* The page's origin, as portal_web_parse_url spells one: scheme://host,
   with :port unless it is the scheme's own. */
static char *page_origin(struct page *page)
{
    const char *url = page->web ? webkit_web_view_get_uri(page->web) : NULL;
    GUri *uri = url ? g_uri_parse(url, G_URI_FLAGS_SCHEME_NORMALIZE, NULL) : NULL;
    if (!uri)
        return g_strdup("");
    char *name = g_ascii_strdown(g_uri_get_host(uri) ? g_uri_get_host(uri) : "", -1);
    char *scheme = g_ascii_strdown(g_uri_get_scheme(uri), -1);
    char *origin = g_uri_get_port(uri) > 0
                       ? g_strdup_printf("%s://%s:%d", scheme, name, g_uri_get_port(uri))
                       : g_strdup_printf("%s://%s", scheme, name);
    g_free(name);
    g_free(scheme);
    g_uri_unref(uri);
    return origin;
}

/* A page asks to use a camera or microphone: the core's rules decide,
   which may leave it to the user.  WebKit names no frame that asks, so
   the frame is the page's own.  Every other permission is refused, as
   WebKit's default does. */
static gboolean web_permission(WebKitWebView *web, WebKitPermissionRequest *request,
                               gpointer data)
{
    (void) web;
    struct page *page = data;
    if (!WEBKIT_IS_USER_MEDIA_PERMISSION_REQUEST(request))
        return FALSE;
    WebKitUserMediaPermissionRequest *media = WEBKIT_USER_MEDIA_PERMISSION_REQUEST(request);
    unsigned devices = (webkit_user_media_permission_is_for_video_device(media)
                            ? PORTAL_MEDIA_CAMERA
                            : 0)
                     | (webkit_user_media_permission_is_for_audio_device(media)
                            ? PORTAL_MEDIA_MICROPHONE
                            : 0);
    if (!devices || webkit_user_media_permission_is_for_display_device(media)) {
        webkit_permission_request_deny(request);
        return TRUE;
    }
    struct question *question = question_new(page, QUESTION_MEDIA);
    question->permission = g_object_ref(request);
    struct media *asked = g_new0(struct media, 1);
    char *origin = page_origin(page);
    *asked = (struct media) {page->serial, question->number, origin, g_strdup(origin),
                             page_host(page), devices};
    on_main(media_on_main, asked, NULL);
    return TRUE;
}

static bool web_answer(struct portal_view *view, uint64_t number, int64_t choice,
                       const portal_string *texts, size_t count, portal_text *error)
{
    (void) error;
    struct page *page = view->content;
    struct media *media = g_hash_table_lookup(page->media, &number);
    if (media) {
        if (choice == 0)
            host->media_granted((portal_string) {view->target, view->target_length},
                                (portal_string) {media->origin, strlen(media->origin)},
                                (portal_string) {media->frame, strlen(media->frame)},
                                media->devices);
        g_hash_table_remove(page->media, &number);
    }
    char **copies = g_new0(char *, count + 1);
    for (size_t i = 0; i < count; i++)
        copies[i] = g_strndup(texts[i].data, texts[i].length);
    answer(page, number, choice, copies);
    return true;
}

/* The context for a page of DIRECTORY, or of none, made the first time and
   never freed: WebKit keeps its default one in a function's static, which
   exit() frees on the thread that exits, Emacs's main thread, aborting
   Emacs when WebKit is on another.

   WebKit's sandbox shows a web process only the paths its context was
   given, and takes none once the context has started a process; a page's
   media, which the web process reads itself, would not play from a file of
   the page's directory.  So a file's page goes in a context of its own
   directory's, which may read that directory, as a file's page may on
   macOS. */
static WebKitWebContext *context_of(const char *directory)
{
    static GHashTable *contexts;
    if (!contexts)
        contexts = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
    const char *key = directory ? directory : "";
    WebKitWebContext *context = g_hash_table_lookup(contexts, key);
    if (!context) {
        context = webkit_web_context_new();
        /* WebKit's web browser model keeps processes for reuse, one for
           the site a load was going to among them, which would outlive the
           view; a document browser's keeps none, and a small page cache. */
        webkit_web_context_set_cache_model(context, WEBKIT_CACHE_MODEL_DOCUMENT_BROWSER);
        if (directory)
            webkit_web_context_add_path_to_sandbox(context, directory, TRUE);
        g_hash_table_insert(contexts, g_strdup(key), context);
    }
    return context;
}

/* Tell the web view the size, scale and showing the main thread last
   gave: on WebKit's thread. */
static void view_apply(struct page *page)
{
    if (!page->wpe)
        return;
    if (page->width > 0 && page->height > 0) {
        wpe_toplevel_scale_changed(page->toplevel, page->scale);
        wpe_toplevel_resized(page->toplevel, page->width, page->height);
        wpe_view_resized(page->wpe, page->width, page->height);
    }
    if (page->shown && !page->mapped)
        wpe_view_map(page->wpe);
    else if (!page->shown && page->mapped)
        wpe_view_unmap(page->wpe);
    page->mapped = page->shown;
    if (page->focused)
        wpe_view_focus_in(page->wpe);
}

/* Show PAGE's background at its opacity, from its next document on and in
   the one it shows: no background below 1, and the root's
   --portal-view-opacity before the document's own scripts run, as
   portal_web_set_opacity says. */
static void opacity_apply(struct page *page)
{
    if (!page->web)
        return;
    bool clear = page->opacity < 1;
    WebKitColor colour = {1, 1, 1, clear ? 0 : 1};
    webkit_web_view_set_background_color(page->web, &colour);
    WebKitUserContentManager *content = webkit_web_view_get_user_content_manager(page->web);
    if (page->opacity_script) {
        webkit_user_content_manager_remove_script(content, page->opacity_script);
        g_clear_pointer(&page->opacity_script, webkit_user_script_unref);
    }
    /* The number as C writes it, whatever Emacs's locale. */
    char number[G_ASCII_DTOSTR_BUF_SIZE];
    g_ascii_formatd(number, sizeof number, "%.3f", page->opacity);
    char *source = clear ? g_strdup_printf("document.documentElement?.style.setProperty("
                                           "'--portal-view-opacity', '%s')",
                                           number)
                         : g_strdup("document.documentElement?.style.removeProperty("
                                    "'--portal-view-opacity')");
    if (clear) {
        page->opacity_script = webkit_user_script_new(source, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                                      WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
                                                      NULL, NULL);
        webkit_user_content_manager_add_script(content, page->opacity_script);
    }
    webkit_web_view_evaluate_javascript(page->web, source, -1, NULL, NULL, NULL, NULL, NULL);
    g_free(source);
}

/* A script in WORLD, or the page's own for NULL, of the frames FRAMES,
   from the start of each document. */
static void add_script(WebKitUserContentManager *content, const char *source,
                       WebKitUserContentInjectedFrames frames, const char *world)
{
    WebKitUserScript *script =
        world ? webkit_user_script_new_for_world(source, frames,
                                                 WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
                                                 world, NULL, NULL)
              : webkit_user_script_new(source, frames, WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
                                       NULL, NULL);
    webkit_user_content_manager_add_script(content, script);
    webkit_user_script_unref(script);
}

/* The page's scripts and their handlers, in a content manager of its own. */
static WebKitUserContentManager *page_content(struct page *page)
{
    WebKitUserContentManager *content = webkit_user_content_manager_new();
    webkit_user_content_manager_register_script_message_handler(content, "portalKey",
                                                                "portal-keys");
    g_signal_connect(content, "script-message-received::portalKey", G_CALLBACK(key_reported),
                     page);
    add_script(content, key_script, WEBKIT_USER_CONTENT_INJECT_ALL_FRAMES, "portal-keys");
    if (page->hosted) {
        webkit_user_content_manager_register_script_message_handler(content, "portal",
                                                                    "portal-bridge");
        g_signal_connect(content, "script-message-received::portal", G_CALLBACK(bridge_posted),
                         page);
        add_script(content, bridge_script, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, NULL);
        add_script(content, bridge_relay, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, "portal-bridge");
        webkit_user_content_manager_register_script_message_handler(content, "portalDownload",
                                                                    "portal-bridge");
        g_signal_connect(content, "script-message-received::portalDownload",
                         G_CALLBACK(download_link), page);
        webkit_user_content_manager_register_script_message_handler(content, "portalFollow",
                                                                    "portal-links");
        g_signal_connect(content, "script-message-received::portalFollow",
                         G_CALLBACK(link_followed), page);
        add_script(content, webkit.links, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME, "portal-links");
    }
    return content;
}

/* The page's web view is made: what it hears, and what it is given. */
static void page_made(struct page *page)
{
    page->wpe = webkit_web_view_get_wpe_view(page->web);
    if (!PORTAL_IS_WPE_VIEW(page->wpe)) {
        /* Not this display's: it would show nothing of Portal's. */
        if (page->family && !--*page->family)
            g_free(page->family);
        page->family = NULL;
        g_clear_object(&page->web);
        page->wpe = NULL;
        return;
    }
    g_hash_table_insert(webkit.pages, &page->serial, page);
    g_object_set_data(G_OBJECT(page->web), "portal-page", page);
    page->toplevel = wpe_view_get_toplevel(page->wpe);
    g_signal_connect(page->web, "web-process-terminated", G_CALLBACK(web_terminated), page);
    g_signal_connect(page->web, "load-changed", G_CALLBACK(web_load_changed), page);
    g_signal_connect(page->web, "load-failed", G_CALLBACK(web_load_failed), page);
    g_signal_connect(page->web, "notify::title", G_CALLBACK(web_title), page);
    g_signal_connect(page->web, "notify::uri", G_CALLBACK(web_uri), page);
    g_signal_connect(page->web, "decide-policy", G_CALLBACK(web_decide), page);
    g_signal_connect(page->web, "create", G_CALLBACK(web_create_window), page);
    g_signal_connect(page->web, "close", G_CALLBACK(web_closed), page);
    g_signal_connect(page->web, "permission-request", G_CALLBACK(web_permission), page);
    g_signal_connect(page->web, "script-dialog", G_CALLBACK(web_script_dialog), page);
    g_signal_connect(page->web, "show-option-menu", G_CALLBACK(web_option_menu), page);
    g_signal_connect(page->web, "context-menu", G_CALLBACK(web_context_menu), page);
    g_signal_connect(page->web, "run-file-chooser", G_CALLBACK(web_file_chooser), page);
    WebKitFindController *finder = webkit_web_view_get_find_controller(page->web);
    g_signal_connect(finder, "counted-matches", G_CALLBACK(web_found), page);
    g_signal_connect(finder, "found-text", G_CALLBACK(web_found), page);
    g_signal_connect(finder, "failed-to-find-text", G_CALLBACK(web_not_found), page);
    if (page->zoom != 1)
        webkit_web_view_set_zoom_level(page->web, page->zoom);
    if (page->opacity < 1)
        opacity_apply(page);
    page->mapped = false;
    view_apply(page);
}

/* Make the page's web view, in its context. */
static gboolean page_make(gpointer data)
{
    struct page *page = data;
    WebKitUserContentManager *content = page_content(page);
    WebKitNetworkSession *session = webkit_network_session_new_ephemeral();
    g_signal_connect(session, "download-started", G_CALLBACK(download_started), NULL);
    page->context = context_of(page->directory);
    page->provisional = false;
    /* A page may ask for a camera or microphone, as on macOS; the core's
       rules and the user decide (web_permission).  The checks use WebKit's
       own stand-ins for the devices. */
    WebKitSettings *settings = webkit_settings_new();
    webkit_settings_set_enable_media_stream(settings, TRUE);
    const char *mock = getenv("PORTAL_TEST_WEB_MOCK_CAPTURE");
    if (mock && *mock)
        webkit_settings_set_enable_mock_capture_devices(settings, TRUE);
    making = page;
    page->web = g_object_new(WEBKIT_TYPE_WEB_VIEW, "display", webkit.display, "web-context",
                             page->context, "network-session", session,
                             "user-content-manager", content, "settings", settings, NULL);
    making = NULL;
    g_object_unref(settings);
    g_object_unref(session);
    g_object_unref(content);
    page->family = g_new(unsigned, 1);
    *page->family = 1;
    page_made(page);
    return G_SOURCE_REMOVE;
}

/* Make the web view of PAGE, a window OPENER's page asked for, from
   OPENER's: its web process, context and session, which WebKit requires,
   with scripts of its own. */
static void page_make_window(struct page *page, struct page *opener)
{
    WebKitUserContentManager *content = page_content(page);
    page->context = opener->context;
    page->directory = g_strdup(opener->directory);
    page->provisional = false;
    making = page;
    page->web = g_object_new(WEBKIT_TYPE_WEB_VIEW, "related-view", opener->web,
                             "settings", webkit_web_view_get_settings(opener->web),
                             "user-content-manager", content, NULL);
    making = NULL;
    g_object_unref(content);
    page->family = opener->family;
    ++*page->family;
    page_made(page);
}

static gboolean download_cancel_on_webkit(gpointer data)
{
    struct download *download = data;
    if (download->download)
        webkit_download_cancel(download->download);
    return G_SOURCE_REMOVE;
}

static gboolean page_unmake(gpointer data)
{
    struct page *page = data;
    if (!page->web)
        return G_SOURCE_REMOVE;
    g_hash_table_remove(webkit.pages, &page->serial);
    g_object_set_data(G_OBJECT(page->web), "portal-page", NULL);
    g_signal_handlers_disconnect_by_data(page->web, page);
    g_signal_handlers_disconnect_by_data(webkit_web_view_get_find_controller(page->web), page);
    finding_anew(page, true);
    /* Closing a page cancels its downloads, each ending in its own time. */
    for (GList *link = page->downloads; link; link = link->next)
        on_webkit(download_cancel_on_webkit, link->data, download_release);
    g_clear_pointer(&page->downloads, g_list_free);
    g_clear_pointer(&page->opacity_script, webkit_user_script_unref);
    PORTAL_WPE_VIEW(page->wpe)->page = NULL;
    if (page->method)
        PORTAL_METHOD(page->method)->page = NULL;
    page->method = NULL;
    pthread_mutex_lock(&page->lock);
    WPEBuffer *latest = page->latest;
    WPEView *latest_view = page->latest_view;
    page->latest = NULL;
    page->latest_view = NULL;
    pthread_mutex_unlock(&page->lock);
    if (latest) {
        wpe_view_buffer_rendered(latest_view, latest);
        wpe_view_buffer_released(latest_view, latest);
        g_object_unref(latest);
        g_object_unref(latest_view);
    }
    /* WebKit requires an answer to each question, given before the view
       goes. */
    questions_dismiss(page);
    if (acting == page)
        acting = NULL;
    WebKitUserContentManager *content = webkit_web_view_get_user_content_manager(page->web);
    g_signal_handlers_disconnect_by_data(content, page);
    /* A load under way may have a process of its own, for the site it is
       going to, which ending the page's would leave running. */
    webkit_web_view_stop_loading(page->web);
    /* With a context of Portal's, a page's web process would outlive its
       view, and its network process and D-Bus proxy with it: each page has
       a process of its own, WebKit's process model since 2.40, ended here,
       unless a window it opened, or its opener, still shares it. */
    if (page->family && !--*page->family) {
        g_free(page->family);
        webkit_web_view_terminate_web_process(page->web);
    }
    page->family = NULL;
    g_clear_object(&page->web);
    page->wpe = NULL;
    return G_SOURCE_REMOVE;
}

/* The class. */

static void page_stop(void *content)
{
    struct page *page = content;
    offer_settle(page, false);
    /* The presenter no longer takes its frames or dispatches its queue. */
    host->stage_stop(page->stage);
}

static void page_free(struct page *page)
{
    if (page->media)
        g_hash_table_destroy(page->media);
    pthread_mutex_destroy(&page->lock);
    presses_clear(page);
    g_free(page->preedit);
    g_free(page->directory);
    g_free(page->url);
    g_free(page->title);
    g_free(page->error);
    g_free(page->document);
    g_slist_free_full(page->downloading, g_free);
    g_free(page);
}

static void page_destroy(void *content)
{
    struct page *page = content;
    on_webkit_wait(page_unmake, page);
    host->stage_free(page->stage);
    page_free(page);
}

struct configured {
    struct page *page;
    int32_t width, height, scale;
    bool shown;
};

static gboolean configure_on_webkit(gpointer data)
{
    struct configured *configured = data;
    struct page *page = configured->page;
    page->width = configured->width;
    page->height = configured->height;
    page->scale = configured->scale;
    page->shown = configured->shown;
    view_apply(page);
    return G_SOURCE_REMOVE;
}

static void page_configure(void *content, int32_t width, int32_t height, int32_t scale,
                           bool shown)
{
    struct page *page = content;
    struct configured *configured = g_new(struct configured, 1);
    *configured = (struct configured) {page, width, height, scale < 1 ? 1 : scale, shown};
    on_webkit(configure_on_webkit, configured, g_free);
    host->stage_configure(page->stage, shown);
}

static void page_frame(void *content, uint32_t time)
{
    (void) time;
    struct page *page = content;
    host->stage_frame(page->stage);
}

struct focused {
    struct page *page;
    bool focused;
};

static gboolean focus_on_webkit(gpointer data)
{
    struct focused *focused = data;
    struct page *page = focused->page;
    page->focused = focused->focused;
    if (!page->wpe)
        return G_SOURCE_REMOVE;
    if (page->focused)
        wpe_view_focus_in(page->wpe);
    else
        wpe_view_focus_out(page->wpe);
    return G_SOURCE_REMOVE;
}

static void page_focus(void *content, bool focused)
{
    struct focused *focus = g_new(struct focused, 1);
    *focus = (struct focused) {content, focused};
    on_webkit(focus_on_webkit, focus, g_free);
}

static WPEModifiers modifiers_of(GdkModifierType state)
{
    WPEModifiers modifiers = 0;
    if (state & GDK_CONTROL_MASK)
        modifiers |= WPE_MODIFIER_KEYBOARD_CONTROL;
    if (state & GDK_SHIFT_MASK)
        modifiers |= WPE_MODIFIER_KEYBOARD_SHIFT;
    if (state & GDK_MOD1_MASK)
        modifiers |= WPE_MODIFIER_KEYBOARD_ALT;
    if (state & (GDK_SUPER_MASK | GDK_MOD4_MASK | GDK_META_MASK))
        modifiers |= WPE_MODIFIER_KEYBOARD_META;
    if (state & GDK_LOCK_MASK)
        modifiers |= WPE_MODIFIER_KEYBOARD_CAPS_LOCK;
    if (state & GDK_BUTTON1_MASK)
        modifiers |= WPE_MODIFIER_POINTER_BUTTON1;
    if (state & GDK_BUTTON2_MASK)
        modifiers |= WPE_MODIFIER_POINTER_BUTTON2;
    if (state & GDK_BUTTON3_MASK)
        modifiers |= WPE_MODIFIER_POINTER_BUTTON3;
    return modifiers;
}

/* An input event, as the main thread copied it, for WebKit's thread. */
struct given {
    struct page *page;
    WPEEventType type;
    guint32 time;
    WPEModifiers modifiers;
    guint keycode, keyval, button;
    double x, y, dx, dy;
    bool precise, stop, touchpad;
    char *text;
};

static void given_free(gpointer data)
{
    struct given *given = data;
    g_free(given->text);
    g_free(given);
}

static gboolean given_on_webkit(gpointer data)
{
    struct given *given = data;
    struct page *page = given->page;
    WPEView *view = page->wpe;
    if (!view)
        return G_SOURCE_REMOVE;
    WPEEvent *event = NULL;
    WPEInputSource source = given->touchpad ? WPE_INPUT_SOURCE_TOUCHPAD : WPE_INPUT_SOURCE_MOUSE;
    switch (given->type) {
    case WPE_EVENT_KEYBOARD_KEY_DOWN:
    case WPE_EVENT_KEYBOARD_KEY_UP:
        event = wpe_event_keyboard_new(given->type, view, WPE_INPUT_SOURCE_KEYBOARD, given->time,
                                       given->modifiers, given->keycode, given->keyval);
        break;
    case WPE_EVENT_POINTER_DOWN:
    case WPE_EVENT_POINTER_UP: {
        guint count = given->type == WPE_EVENT_POINTER_DOWN
                          ? wpe_view_compute_press_count(view, given->x, given->y, given->button,
                                                         given->time)
                          : 0;
        event = wpe_event_pointer_button_new(given->type, view, source, given->time,
                                             given->modifiers, given->button, given->x, given->y,
                                             count);
        break;
    }
    case WPE_EVENT_POINTER_MOVE:
    case WPE_EVENT_POINTER_ENTER:
    case WPE_EVENT_POINTER_LEAVE:
        event = wpe_event_pointer_move_new(given->type, view, source, given->time,
                                           given->modifiers, given->x, given->y, given->dx,
                                           given->dy);
        break;
    case WPE_EVENT_SCROLL:
        event = wpe_event_scroll_new(view, source, given->time, given->modifiers, given->dx,
                                     given->dy, given->precise, given->stop, given->x, given->y);
        break;
    default:
        break;
    }
    if (!event)
        return G_SOURCE_REMOVE;
    acting = page;
    page->typing = given->text;
    wpe_view_event(view, event);
    page->typing = NULL;
    wpe_event_unref(event);
    return G_SOURCE_REMOVE;
}

/* The time an event is given to WebKit at, in milliseconds, never less
   than the last one's, and for a press at least PRESS_SPACING more: the
   identity of a press, which its keydown and the key script's report of it
   carry.  WebKit makes an event's time from the first it was given in the
   process and the time since (monotonicTimeForEventTimeInMilliseconds in
   WebKit's WebEventConversion.cpp), so every event's must be Portal's,
   counted from a start of its own, and none earlier than the first.  A
   press given in a burst, as by a program that types, is that much later
   to the page; a person's are spaced further apart.  From the module
   thread. */
static guint32 event_time(bool press)
{
    static gint64 start;
    static guint32 last;
    gint64 now = g_get_monotonic_time() / 1000;
    if (!start)
        start = now - 1;
    guint32 time = (guint32) (now - start);
    guint32 floor = press && last ? last + PRESS_SPACING : last;
    last = time > floor ? time : floor;
    return last;
}

static void give(struct page *page, struct given *given)
{
    given->page = page;
    on_webkit(given_on_webkit, given, given_free);
}

/* Give WebKit the key EVENT with TEXT, numbering a press; return its
   number, or 0 for a release. */
static uint64_t give_key(struct page *page, const GdkEventKey *event, const char *text)
{
    struct given *given = g_new0(struct given, 1);
    bool press = event->type == GDK_KEY_PRESS;
    given->type = press ? WPE_EVENT_KEYBOARD_KEY_DOWN : WPE_EVENT_KEYBOARD_KEY_UP;
    guint32 time = event_time(press);
    given->time = time;
    given->modifiers = modifiers_of(event->state);
    given->keycode = event->hardware_keycode;
    given->keyval = event->keyval;
    given->text = text && *text ? g_strdup(text) : NULL;
    /* A key that types another character than its own, as the press after
       a dead key does, is that character to the page, as in a browser: é
       and not e.  WebKit names a key by its keyval. */
    gunichar typed = given->text && !*g_utf8_next_char(given->text)
                         ? g_utf8_get_char(given->text)
                         : 0;
    if (press && typed && typed != gdk_keyval_to_unicode(event->keyval)
        && !(event->keyval >= GDK_KEY_dead_grave
             && event->keyval <= GDK_KEY_dead_longsolidusoverlay))
        given->keyval = gdk_unicode_to_keyval(typed);
    /* GIVEN is WebKit's thread's from here on. */
    give(page, given);
    if (!press)
        return 0;
    struct press *pressed = g_new(struct press, 1);
    *pressed = (struct press) {
        .number = ++page->pressed,
        .time = time,
        .control = event->state & GDK_CONTROL_MASK,
        .alt = event->state & GDK_MOD1_MASK,
        .meta = event->state & (GDK_SUPER_MASK | GDK_MOD4_MASK | GDK_META_MASK),
        .modifier = event->is_modifier,
    };
    g_queue_push_tail(&page->presses, pressed);
    while (g_queue_get_length(&page->presses) > PRESSES) {
        struct press *dropped = g_queue_pop_head(&page->presses);
        page->dropped_until = dropped->time;
        g_free(dropped);
        if (!page->calibrated && !page->adrift)
            page->dropped++;
    }
    return pressed->number;
}

static void page_key(void *content, const GdkEventKey *event, const char *text, bool composing)
{
    (void) composing;
    give_key(content, event, text);
}

struct typed {
    struct page *page;
    char *text;
    int cursor;
    bool preedit;
};

static void typed_free(gpointer data)
{
    struct typed *typed = data;
    g_free(typed->text);
    g_free(typed);
}

static gboolean typed_on_webkit(gpointer data)
{
    struct typed *typed = data;
    struct page *page = typed->page;
    if (!page->method)
        return G_SOURCE_REMOVE;
    if (!typed->preedit) {
        g_signal_emit_by_name(page->method, "committed", typed->text);
        return G_SOURCE_REMOVE;
    }
    bool was = page->preedit && *page->preedit, is = *typed->text;
    g_free(page->preedit);
    page->preedit = g_strdup(typed->text);
    page->preedit_cursor = typed->cursor;
    if (is && !was)
        g_signal_emit_by_name(page->method, "preedit-started");
    g_signal_emit_by_name(page->method, "preedit-changed");
    if (!is && was)
        g_signal_emit_by_name(page->method, "preedit-finished");
    return G_SOURCE_REMOVE;
}

static void page_text(void *content, const char *text)
{
    struct typed *typed = g_new0(struct typed, 1);
    *typed = (struct typed) {content, g_strdup(text), 0, false};
    on_webkit(typed_on_webkit, typed, typed_free);
}

static void page_preedit(void *content, const char *text, int cursor)
{
    struct typed *typed = g_new0(struct typed, 1);
    *typed = (struct typed) {content, g_strdup(text), cursor, true};
    on_webkit(typed_on_webkit, typed, typed_free);
}

/* A scroll, as WebKit's own Wayland seat gives it: a wheel's steps, or a
   touchpad's or a pointing stick's pixels, precise; up and left positive.
   GDK says which by the event's source device, one for each of the
   compositor's axis sources: a wheel, a finger, continuous. */
static void scroll_of(const GdkEvent *event, GdkDevice *device, struct given *given)
{
    switch (event->scroll.direction) {
    case GDK_SCROLL_UP:
        given->dy = 1;
        return;
    case GDK_SCROLL_DOWN:
        given->dy = -1;
        return;
    case GDK_SCROLL_LEFT:
        given->dx = 1;
        return;
    case GDK_SCROLL_RIGHT:
        given->dx = -1;
        return;
    case GDK_SCROLL_SMOOTH:
        break;
    }
    gdouble dx = 0, dy = 0;
    gdk_event_get_scroll_deltas(event, &dx, &dy);
    GdkInputSource source = device ? gdk_device_get_source(device) : GDK_SOURCE_MOUSE;
    given->stop = gdk_event_is_scroll_stop_event(event);
    if (source == GDK_SOURCE_TOUCHPAD || source == GDK_SOURCE_TRACKPOINT || given->stop) {
        /* GDK gives the compositor's pixels divided by ten. */
        given->precise = true;
        given->touchpad = source == GDK_SOURCE_TOUCHPAD;
        given->dx = -dx * 10;
        given->dy = -dy * 10;
    } else {
        /* A wheel's notch, 15 in the compositor's axis value, is 1.5 to
           GDK: one step to WebKit, as its own seat counts it. */
        given->dx = -dx / 1.5;
        given->dy = -dy / 1.5;
    }
}

static void page_pointer(void *content, const GdkEvent *event)
{
    struct page *page = content;
    struct given *given = g_new0(struct given, 1);
    gdouble x = 0, y = 0;
    gdk_event_get_coords(event, &x, &y);
    given->x = x;
    given->y = y;
    given->time = event_time(false);
    GdkModifierType state = 0;
    gdk_event_get_state(event, &state);
    given->modifiers = modifiers_of(state);
    GdkDevice *device = gdk_event_get_source_device(event);
    given->touchpad = device && gdk_device_get_source(device) == GDK_SOURCE_TOUCHPAD;
    switch (event->type) {
    case GDK_BUTTON_PRESS:
    case GDK_BUTTON_RELEASE:
        given->type =
            event->type == GDK_BUTTON_PRESS ? WPE_EVENT_POINTER_DOWN : WPE_EVENT_POINTER_UP;
        given->button = event->button.button;
        break;
    case GDK_MOTION_NOTIFY:
        given->type = WPE_EVENT_POINTER_MOVE;
        break;
    case GDK_ENTER_NOTIFY:
        given->type = WPE_EVENT_POINTER_ENTER;
        break;
    case GDK_LEAVE_NOTIFY:
        given->type = WPE_EVENT_POINTER_LEAVE;
        break;
    case GDK_SCROLL:
        given->type = WPE_EVENT_SCROLL;
        scroll_of(event, device, given);
        break;
    default:
        g_free(given);
        return;
    }
    give(page, given);
}

static gboolean offer_expired(gpointer data)
{
    struct page *page = data;
    page->offer_timer = 0;
    /* No report in time: a page with no document, or one too busy to say. */
    offer_settle(page, false);
    return G_SOURCE_REMOVE;
}

static void page_offer(void *content, const GdkEventKey *event)
{
    struct page *page = content;
    page->offering = true;
    if (page->offer_timer)
        g_source_remove(page->offer_timer);
    page->offer_timer = g_timeout_add(1000, offer_expired, page);
    page->offer_number = give_key(page, event, NULL);
}

static void page_describe(void *content, struct json *description)
{
    struct page *page = content;
    char facts[384];
    int length = snprintf(facts, sizeof facts,
                          "\"loading\":%s,\"rendered\":%llu,\"memory_frames\":%llu,"
                          "\"offering\":%s,\"unshowable\":%s,\"terminated\":%s,"
                          "\"keys_by_time\":%s,\"dark\":%s,\"zoom\":%d,\"backing\":%s,"
                          "\"empty_cursors\":%llu,",
                          page->loading ? "true" : "false", atomic_load(&page->rendered),
                          atomic_load(&page->memory_frames), page->offering ? "true" : "false",
                          atomic_load(&page->unshowable) ? "true" : "false",
                          page->terminated ? "true" : "false", page->calibrated ? "true" : "false",
                          webkit.dark ? "true" : "false", (int) (page->zoom_shown * 100 + 0.5),
                          page->opacity_shown < 1 ? "false" : "true",
                          atomic_load(&page->empty_cursors));
    put(description, facts, (size_t) length);
    host->stage_describe(page->stage, description);
    const struct {
        const char *name, *value;
    } strings[] = {{"\"url\":", page->url},
                   {"\"title\":", page->title},
                   {"\"error\":", page->error},
                   {"\"cursor\":", page->cursor}};
    for (size_t i = 0; i < G_N_ELEMENTS(strings); i++) {
        if (!strings[i].value)
            continue;
        put(description, strings[i].name, strlen(strings[i].name));
        put_string(description, (portal_string) {strings[i].value, strlen(strings[i].value)});
        put(description, ",", 1);
    }
}

static gboolean copy_on_webkit(gpointer data)
{
    struct page *page = data;
    if (page->web)
        webkit_web_view_execute_editing_command(page->web, WEBKIT_EDITING_COMMAND_COPY);
    return G_SOURCE_REMOVE;
}

static void page_copy(void *content)
{
    on_webkit(copy_on_webkit, content, NULL);
}

static void page_paste(void *content, const char *text)
{
    page_text(content, text);
}

static const struct portal_content_class page_class = {
    .stop = page_stop,
    .destroy = page_destroy,
    .configure = page_configure,
    .frame = page_frame,
    .focus = page_focus,
    .key = page_key,
    .text = page_text,
    .preedit = page_preedit,
    .pointer = page_pointer,
    .offer = page_offer,
    .describe = page_describe,
    .copy = page_copy,
    .paste = page_paste,
    .dead_keys = true,
};

/* The appearance every page shows: WebKit's dark mode is the process's,
   its primary display's setting, so the appearance set last is every
   page's.  The system's is the desktop's light or dark, followed. */

static gboolean dark_on_webkit(gpointer data)
{
    WPESettings *settings = wpe_display_get_settings(webkit.display);
    wpe_settings_set_boolean(settings, WPE_SETTING_DARK_MODE, GPOINTER_TO_INT(data),
                             WPE_SETTINGS_SOURCE_APPLICATION, NULL);
    return G_SOURCE_REMOVE;
}

static void appearance_apply(void)
{
    bool dark = webkit.appearance == PORTAL_APPEARANCE_DARK
             || (webkit.appearance == PORTAL_APPEARANCE_SYSTEM && host->desktop_dark());
    webkit.dark = dark;
    on_webkit(dark_on_webkit, GINT_TO_POINTER(dark), NULL);
}

static void desktop_changed(bool dark)
{
    (void) dark;
    if (webkit.appearance == PORTAL_APPEARANCE_SYSTEM)
        appearance_apply();
}

static bool web_set_appearance(struct portal_view *view, portal_appearance appearance,
                               portal_text *error)
{
    (void) view, (void) error;
    webkit.appearance = appearance;
    appearance_apply();
    return true;
}

/* A page, made on WebKit's thread or, for a window, by it later; NULL with
   *ERROR set if the presenter cannot show it. */
static struct page *page_new(struct portal_view *view, portal_text *error)
{
    struct page *page = g_new0(struct page, 1);
    page->view = view;
    page->serial = view->serial;
    page->zoom = page->zoom_shown = 1;
    page->opacity = page->opacity_shown = 1;
    g_queue_init(&page->presses);
    g_queue_init(&page->finds);
    pthread_mutex_init(&page->lock, NULL);
    page->media = g_hash_table_new_full(g_int64_hash, g_int64_equal, NULL, media_free);
    page->stage = host->stage_new(view, &page_source);
    if (!page->stage) {
        page_free(page);
        host->fail(error, "Portal is out of memory");
        return NULL;
    }
    return page;
}

static bool web_create(struct portal_view *view, const portal_option *options, size_t count,
                       portal_text *error)
{
    if (!webkit_start(view->wayland, error))
        return false;
    static bool following;
    if (!following) {
        following = true;
        host->desktop_listen(desktop_changed);
        webkit.find_script = g_strdup(host->find_script().data);
        portal_string links = host->links_script();
        webkit.links = g_strdup_printf(
            "(%.*s)((value) => window.webkit.messageHandlers.portalFollow.postMessage(value))",
            (int) links.length, links.data);
    }
    struct page *page = page_new(view, error);
    if (!page)
        return false;
    /* The core has checked the options: the last of each name counts. */
    portal_appearance appearance = PORTAL_APPEARANCE_SYSTEM;
    for (size_t i = 0; i < count; i++) {
        portal_string name = options[i].name;
        if (name.length == 6 && !memcmp(name.data, "hosted", 6))
            page->hosted = options[i].is_string || options[i].flag;
        else if (name.length == 10 && !memcmp(name.data, "appearance", 10))
            appearance = !options[i].is_string ? PORTAL_APPEARANCE_SYSTEM
                       : !strcmp(options[i].string.data, "dark") ? PORTAL_APPEARANCE_DARK
                                                                 : PORTAL_APPEARANCE_LIGHT;
        else if (name.length == 7 && !memcmp(name.data, "opacity", 7) && options[i].is_number)
            page->opacity = page->opacity_shown = options[i].number;
    }
    web_set_appearance(view, appearance, error);
    on_webkit_wait(page_make, page);
    if (!page->wpe || !host->stage_start(page->stage, page, error)) {
        on_webkit_wait(page_unmake, page);
        host->stage_stop(page->stage);
        host->stage_free(page->stage);
        bool failed = error->data != NULL;
        page_free(page);
        return failed ? false : host->fail(error, "WebKit made no page for Portal's display");
    }
    host->stage_configure(page->stage, false);
    view->class = &page_class;
    view->content = page;
    return true;
}

/* The view of the window that OPENER's page asked for: its page, with no
   web view yet, which WebKit's thread makes once the core has answered,
   while Emacs's goes on (web_create_window).  So nothing here waits on
   WebKit's thread, which waits on this one. */
static bool web_create_window_view(struct portal_view *view, struct portal_view *opener,
                                   void *request, portal_text *error)
{
    struct window_request *asked = request;
    struct page *page = page_new(view, error);
    if (!page)
        return false;
    if (!host->stage_start(page->stage, page, error)) {
        host->stage_stop(page->stage);
        host->stage_free(page->stage);
        page_free(page);
        return false;
    }
    (void) opener;
    host->stage_configure(page->stage, false);
    view->class = &page_class;
    view->content = page;
    asked->view = view;
    return true;
}

static bool web_is_page(const struct portal_view *view)
{
    return view->class == &page_class;
}

struct loaded {
    struct page *page;
    char *url;
    portal_history step;
};

static void loaded_free(gpointer data)
{
    struct loaded *loaded = data;
    g_free(loaded->url);
    g_free(loaded);
}

/* Make the page's web view again, in the context of DIRECTORY: a web view
   starts a history of its own. */
static void page_remake(struct page *page, char *directory)
{
    page_unmake(page);
    g_free(page->directory);
    page->directory = directory;
    page_make(page);
}

/* Load URL in PAGE, as a new document: in a web view made again for a file
   of another directory. */
static void page_load(struct page *page, const char *url)
{
    if (!page->web)
        return;
    char *file = g_str_has_prefix(url, "file:") ? g_filename_from_uri(url, NULL, NULL) : NULL;
    char *directory = file ? g_path_get_dirname(file) : NULL;
    g_free(file);
    if (directory && g_strcmp0(directory, page->directory))
        page_remake(page, g_steal_pointer(&directory));
    g_free(directory);
    if (page->web)
        webkit_web_view_load_uri(page->web, url);
}

static gboolean load_on_webkit(gpointer data)
{
    struct loaded *loaded = data;
    struct page *page = loaded->page;
    if (!page->web)
        return G_SOURCE_REMOVE;
    if (loaded->url)
        page_load(page, loaded->url);
    else if (loaded->step == PORTAL_BACK)
        webkit_web_view_go_back(page->web);
    else if (loaded->step == PORTAL_FORWARD)
        webkit_web_view_go_forward(page->web);
    else
        webkit_web_view_reload(page->web);
    return G_SOURCE_REMOVE;
}

static bool web_load(struct portal_view *view, portal_string url, portal_text *error)
{
    (void) error;
    struct loaded *loaded = g_new0(struct loaded, 1);
    loaded->page = view->content;
    loaded->url = g_strndup(url.data, url.length);
    on_webkit(load_on_webkit, loaded, loaded_free);
    return true;
}

static bool web_go(struct portal_view *view, portal_history step, portal_text *error)
{
    (void) error;
    struct loaded *loaded = g_new0(struct loaded, 1);
    loaded->page = view->content;
    loaded->step = step;
    on_webkit(load_on_webkit, loaded, loaded_free);
    return true;
}

static bool web_post(struct portal_view *view, portal_string json, uint64_t token,
                     portal_text *error)
{
    (void) error;
    struct posting *posting = g_new0(struct posting, 1);
    *posting = (struct posting) {view->content, token, g_strndup(json.data, json.length)};
    on_webkit(post_on_webkit, posting, posting_free);
    return true;
}

struct valued {
    struct page *page;
    double value;
};

static gboolean opacity_on_webkit(gpointer data)
{
    struct valued *valued = data;
    if (valued->value != valued->page->opacity) {
        valued->page->opacity = valued->value;
        opacity_apply(valued->page);
    }
    return G_SOURCE_REMOVE;
}

static bool web_set_opacity(struct portal_view *view, double opacity, portal_text *error)
{
    (void) error;
    struct page *page = view->content;
    page->opacity_shown = opacity;
    struct valued *valued = g_new(struct valued, 1);
    *valued = (struct valued) {page, opacity};
    on_webkit(opacity_on_webkit, valued, g_free);
    return true;
}

static gboolean zoom_on_webkit(gpointer data)
{
    struct valued *valued = data;
    valued->page->zoom = valued->value;
    if (valued->page->web)
        webkit_web_view_set_zoom_level(valued->page->web, valued->value);
    return G_SOURCE_REMOVE;
}

static bool web_set_zoom(struct portal_view *view, double factor, portal_text *error)
{
    (void) error;
    struct page *page = view->content;
    page->zoom_shown = factor;
    struct valued *valued = g_new(struct valued, 1);
    *valued = (struct valued) {page, factor};
    on_webkit(zoom_on_webkit, valued, g_free);
    return true;
}

struct finding {
    struct page *page;
    struct find *find;
};

static gboolean find_on_webkit(gpointer data)
{
    struct finding *finding = data;
    struct page *page = finding->page;
    finding->find->finding = page->finding;
    struct find *last = g_queue_peek_tail(&page->finds);
    if (last && portal_find_replaces(finding->find->request, last->request))
        find_free(g_queue_pop_tail(&page->finds));
    g_queue_push_tail(&page->finds, finding->find);
    find_next(page);
    return G_SOURCE_REMOVE;
}

static bool web_find(struct portal_view *view, portal_string text, portal_find request,
                     portal_text *error)
{
    (void) error;
    struct find *find = g_new0(struct find, 1);
    *find = (struct find) {.serial = view->serial, .request = request,
                           .text = g_strndup(text.data, text.length)};
    struct finding *finding = g_new(struct finding, 1);
    *finding = (struct finding) {view->content, find};
    on_webkit(find_on_webkit, finding, g_free);
    return true;
}

/* Finishing a search darkens the matches and keeps the page's selection,
   which the next find starts from (docs/adr/0004-a-page-owns-its-state.md). */
static gboolean find_done_on_webkit(gpointer data)
{
    struct page *page = data;
    finding_anew(page, false);
    if (page->web) {
        webkit_find_controller_search_finish(webkit_web_view_get_find_controller(page->web));
        if (page->finding_now && !page->finding_now->request.recount)
            find_script(page, page->finding_now, true, NULL);
    }
    return G_SOURCE_REMOVE;
}

static bool web_find_done(struct portal_view *view, portal_text *error)
{
    (void) error;
    on_webkit(find_done_on_webkit, view->content, NULL);
    return true;
}

static const struct portal_web_object object = {
    .interface = PORTAL_WEB_INTERFACE,
    .create = web_create,
    .create_window = web_create_window_view,
    .is_page = web_is_page,
    .load = web_load,
    .go = web_go,
    .post = web_post,
    .set_appearance = web_set_appearance,
    .set_opacity = web_set_opacity,
    .find = web_find,
    .find_done = web_find_done,
    .set_zoom = web_set_zoom,
    .answer = web_answer,
    .clipboard = web_clipboard,
};

__attribute__((visibility("default"))) const struct portal_web_object *
portal_web_object_open(const struct portal_web_host *given, char **error)
{
    if (given->interface != PORTAL_WEB_INTERFACE) {
        *error = strdup("portal-web.so is of another build of Portal: build Portal again");
        return NULL;
    }
    host = given;
    return &object;
}
