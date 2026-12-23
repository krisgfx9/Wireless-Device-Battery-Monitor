/* taskbar_widgets.h - Taskbar Widgets protocol v1 for C and C++
   https://github.com/Tsprnay/taskbar-widgets-protocol

   In exactly one source file, before including this header:

       #define TASKBAR_WIDGETS_IMPLEMENTATION
       #include "taskbar_widgets.h"

   The file builds as C99 and as C++11 or later. The layout
   (tbw_compute and below) is plain C99 and builds anywhere. The rest needs
   Windows and links with user32, advapi32, ole32 and oleaut32; MSVC picks these up by
   itself, MinGW needs -luser32 -ladvapi32 -lole32 -loleaut32.

   A widget's loop, see SPEC.md section 5:

       tbw_widget w;
       tbw_taskbar bar;
       tbw_measurer m = {0};
       tbw_snapshot s;
       tbw_layout l;
       tbw_slot slot;
       int32_t tray;
       uint32_t space, reserved;

       tbw_taskbars(&bar, 1);
       tbw_register(&w, "author.name");
       tbw_set_width(&w, bar.monitor, 160, 48);
       for (;;) {
           tbw_snapshot_read(&w, &s);
           tbw_compute(&s.input, bar.monitor, &l);
           if (tbw_is_leader(&l, &s.input, w.id) &&
               tbw_measurer_update(&m, &bar, &s, &tray, &space, &reserved))
               tbw_set_space(&w, bar.monitor, space, reserved);
           if (tbw_place(&l, &s.input, w.id, &slot) == TBW_AT && tbw_tray_left(&bar, &tray))
               move the window to tbw_rect(&bar, tray, &slot);
           tbw_wait(&w, &s, 1000);
           tbw_snapshot_free(&s);
       }

   tbw_measure, tbw_fingerprint and tbw_measurer_update wait for Explorer: call them from a
   thread that owns no window inside the taskbar. They keep a UI Automation client for that
   thread and leave COM initialized there. Functions that return int give 0 on success or a Win32 error code, except
   where noted. */

#ifndef TASKBAR_WIDGETS_H
#define TASKBAR_WIDGETS_H

#include <stdint.h>

#define TBW_GAP 4
#define TBW_MAX_WIDTH 600
#define TBW_MAX_LIVE 64
#define TBW_MAX_ID 64
#define TBW_MAX_MONITOR 255

#ifdef __cplusplus
extern "C" {
#endif

/* One key under Widgets\<id>\Monitors. */
typedef struct tbw_record {
    const char *monitor;
    int has_want, has_min;
    uint32_t want, min;
} tbw_record;

/* One key under Widgets. alive: Pid is running and started at Started. */
typedef struct tbw_entry {
    const char *id;
    int alive;
    int has_hidden;
    uint32_t hidden;
    const tbw_record *monitors;
    int monitor_count;
} tbw_entry;

/* Space and Reserved of a monitor that has Space; reserved is 0 when missing. */
typedef struct tbw_space {
    const char *monitor;
    uint32_t space, reserved;
} tbw_space;

/* What the registry holds. */
typedef struct tbw_input {
    const char *const *order;
    int order_count;
    const tbw_entry *widgets;
    int widget_count;
    const tbw_space *spaces;
    int space_count;
} tbw_input;

/* offset: logical pixels from the left edge of the tray to the widget's right edge. */
typedef struct tbw_slot {
    int widget;
    uint32_t offset, width;
} tbw_slot;

/* The layout of one monitor. Widgets are indices into tbw_input.widgets. */
typedef struct tbw_layout {
    int live[TBW_MAX_LIVE];
    int live_count;
    int leader;
    int has_space;
    tbw_slot slots[TBW_MAX_LIVE];
    int slot_count;
    int squeezed[TBW_MAX_LIVE];
    int squeezed_count;
} tbw_layout;

/* Results of tbw_place. TBW_UNKNOWN: no Space yet, place the widget the way it did before
   the protocol. TBW_HIDDEN: hidden by the user, squeezed out or not on this monitor. */
enum { TBW_UNKNOWN, TBW_HIDDEN, TBW_AT };

/* 1 if id is author.name in lowercase ASCII letters, digits and '-', at most 64 bytes. */
int tbw_valid_id(const char *id);
/* Registry key name for a monitor from its device path. out holds 256 bytes. */
void tbw_monitor_key(const uint16_t *path, char *out);
void tbw_compute(const tbw_input *in, const char *monitor, tbw_layout *out);
/* Index of the widget with this id, or -1. */
int tbw_find(const tbw_input *in, const char *id);
int tbw_place(const tbw_layout *l, const tbw_input *in, const char *id, tbw_slot *slot);
int tbw_is_leader(const tbw_layout *l, const tbw_input *in, const char *id);
/* Physical edges of a slot; tray_left is in physical pixels, dpi is 96 at 100 %. */
void tbw_to_physical(int32_t tray_left, uint32_t dpi, const tbw_slot *slot, int32_t *left, int32_t *right);
/* Physical pixels to logical ones, rounded down. */
uint32_t tbw_to_logical(int32_t physical, uint32_t dpi);

#ifdef __cplusplus
}
#endif

#ifdef _WIN32

#include <windows.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TBW_MAX_WAIT 63
#define TBW_MAX_MONITORS 16

typedef struct tbw_width {
    char monitor[TBW_MAX_MONITOR + 1];
    uint32_t want, min;
} tbw_width;

/* widths: what tbw_set_width was given, to write again if the key is deleted. */
typedef struct tbw_widget {
    char id[TBW_MAX_ID + 1];
    HKEY root, key;
    HANDLE event;
    int armed;
    ULONGLONG start;
    tbw_width widths[TBW_MAX_MONITORS];
    int width_count;
} tbw_widget;

/* The registry as one widget saw it. Free with tbw_snapshot_free. */
typedef struct tbw_snapshot {
    tbw_input input;
    HANDLE processes[TBW_MAX_WAIT];
    int process_count;
    /* Process ids of the live widgets. */
    DWORD *pids;
    int pid_count;
    void **blocks;
    int block_count, block_cap;
} tbw_snapshot;

typedef struct tbw_taskbar {
    HWND hwnd;
    char monitor[TBW_MAX_MONITOR + 1];
} tbw_taskbar;

/* When one taskbar was measured last and what came out. Start with zeros. Keep one for each
   taskbar, on the thread that measures. */
typedef struct tbw_measurer {
    uint64_t fingerprint;
    ULONGLONG at;
    int started, again, found;
    int32_t tray_left;
    uint32_t space, reserved;
} tbw_measurer;

/* Creates the protocol key if needed and writes Pid and Started. */
int tbw_register(tbw_widget *w, const char *id);
/* Removes Pid and Started and closes the keys. */
void tbw_unregister(tbw_widget *w);
/* Logical pixels. Writes only what changed. */
int tbw_set_width(tbw_widget *w, const char *monitor, uint32_t want, uint32_t min);
int tbw_remove_monitor(tbw_widget *w, const char *monitor);
/* What the leader measured. Only the leader calls this. Writes only what changed. */
int tbw_set_space(tbw_widget *w, const char *monitor, uint32_t space, uint32_t reserved);
/* Changes made after this call end the next tbw_wait. */
int tbw_snapshot_read(tbw_widget *w, tbw_snapshot *s);
void tbw_snapshot_free(tbw_snapshot *s);
/* Until the registry changes or a widget in s exits. 1 on a change, 0 on timeout. */
int tbw_wait(tbw_widget *w, const tbw_snapshot *s, DWORD timeout_ms);

void tbw_monitor_name(HMONITOR monitor, char *out);
/* Visible taskbars, the main one first. Returns how many were written. */
int tbw_taskbars(tbw_taskbar *out, int max);
UINT tbw_taskbar_dpi(const tbw_taskbar *bar);
/* Left edge of the notification area, screen coordinates. 0 if the taskbar has none. */
int tbw_tray_left(const tbw_taskbar *bar, int32_t *x);
/* UI Automation; see the note above. s tells which programs are widgets. 1 on success. */
int tbw_measure(const tbw_taskbar *bar, const tbw_snapshot *s, int32_t *tray_left, uint32_t *space,
                uint32_t *reserved);
/* A cheap summary of what tbw_measure depends on, SPEC.md section 7.4. Where only UI
   Automation finds the tray, it reads the tray the last tbw_measure on this thread found. */
uint64_t tbw_fingerprint(const tbw_taskbar *bar, const tbw_snapshot *s);
/* Calls tbw_measure when the fingerprint changed, a second after such a change, and at least
   every 30 seconds. Gives the latest result; 0 if there is none yet. */
int tbw_measurer_update(tbw_measurer *m, const tbw_taskbar *bar, const tbw_snapshot *s, int32_t *tray_left,
                        uint32_t *space, uint32_t *reserved);
/* Where a slot goes, screen coordinates. */
RECT tbw_rect(const tbw_taskbar *bar, int32_t tray_left, const tbw_slot *slot);

#ifdef __cplusplus
}
#endif

#endif /* _WIN32 */
#endif /* TASKBAR_WIDGETS_H */

#ifdef TASKBAR_WIDGETS_IMPLEMENTATION
#ifndef TASKBAR_WIDGETS_IMPLEMENTED
#define TASKBAR_WIDGETS_IMPLEMENTED

#include <string.h>

int tbw_valid_id(const char *id)
{
    int dot = -1, i;
    for (i = 0; id[i]; i++) {
        char c = id[i];
        if (i >= TBW_MAX_ID)
            return 0;
        if (c == '.') {
            if (dot >= 0 || i == 0)
                return 0;
            dot = i;
        } else if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-')) {
            return 0;
        }
    }
    return dot > 0 && id[dot + 1] != 0;
}

void tbw_monitor_key(const uint16_t *path, char *out)
{
    int n = 0;
    if (path[0] == '\\' && path[1] == '\\' && (path[2] == '?' || path[2] == '.') && path[3] == '\\')
        path += 4;
    for (; *path && n < TBW_MAX_MONITOR; path++) {
        uint16_t u = *path;
        if (u == '\\')
            out[n++] = '#';
        else if (u >= 'A' && u <= 'Z')
            out[n++] = (char)(u - 'A' + 'a');
        else if (u >= 0x20 && u <= 0x7E)
            out[n++] = (char)u;
        else
            out[n++] = '_';
    }
    out[n] = 0;
}

int tbw_find(const tbw_input *in, const char *id)
{
    int i;
    for (i = 0; i < in->widget_count; i++)
        if (strcmp(in->widgets[i].id, id) == 0)
            return i;
    return -1;
}

static int tbw__size(const tbw_input *in, int i, const char *monitor, uint32_t *want, uint32_t *min)
{
    const tbw_entry *e = &in->widgets[i];
    const tbw_record *r = 0;
    int k;
    if (!e->alive || (e->has_hidden && e->hidden == 1) || !tbw_valid_id(e->id))
        return 0;
    for (k = 0; k < e->monitor_count && !r; k++)
        if (strcmp(e->monitors[k].monitor, monitor) == 0)
            r = &e->monitors[k];
    if (!r || !r->has_want)
        return 0;
    *want = r->want < TBW_MAX_WIDTH ? r->want : TBW_MAX_WIDTH;
    if (*want == 0)
        return 0;
    *min = r->has_min ? r->min : *want;
    if (*min > *want)
        *min = *want;
    if (*min < 1)
        *min = 1;
    return 1;
}

static int tbw__in_order(const tbw_input *in, const char *id, int before)
{
    int i;
    for (i = 0; i < before; i++)
        if (strcmp(in->order[i], id) == 0)
            return 1;
    return 0;
}

/* Widths for the first n widgets, or 0 if even their Min does not fit. */
static int tbw__fit(const uint32_t *want, const uint32_t *min, int n, uint32_t space, uint32_t *width)
{
    uint64_t gaps = (uint64_t)TBW_GAP * (uint64_t)(n + 1), avail, wsum = 0, msum = 0, deficit, flex, rest;
    uint64_t cut[TBW_MAX_LIVE];
    int i;
    if (n == 0)
        return 1;
    if ((uint64_t)space < gaps)
        return 0;
    avail = space - gaps;
    for (i = 0; i < n; i++) {
        wsum += want[i];
        msum += min[i];
    }
    if (wsum <= avail) {
        for (i = 0; i < n; i++)
            width[i] = want[i];
        return 1;
    }
    if (msum > avail)
        return 0;
    deficit = wsum - avail;
    flex = wsum - msum;
    rest = deficit;
    for (i = 0; i < n; i++) {
        cut[i] = deficit * (want[i] - min[i]) / flex;
        rest -= cut[i];
    }
    for (i = n - 1; i >= 0 && rest > 0; i--) {
        if (want[i] - min[i] > cut[i]) {
            cut[i]++;
            rest--;
        }
    }
    for (i = 0; i < n; i++)
        width[i] = want[i] - (uint32_t)cut[i];
    return 1;
}

void tbw_compute(const tbw_input *in, const char *monitor, tbw_layout *out)
{
    uint32_t want[TBW_MAX_LIVE], min[TBW_MAX_LIVE], width[TBW_MAX_LIVE], offset;
    const char *last = 0;
    int i, n, has = 0;
    uint32_t space = 0, reserved = 0;

    memset(out, 0, sizeof *out);
    out->leader = -1;
    for (i = 0; i < in->order_count && out->live_count < TBW_MAX_LIVE; i++) {
        int w = tbw_find(in, in->order[i]);
        n = out->live_count;
        if (w >= 0 && !tbw__in_order(in, in->order[i], i) && tbw__size(in, w, monitor, &want[n], &min[n]))
            out->live[out->live_count++] = w;
    }
    /* The rest by id: each round takes the smallest id after the last one taken. */
    while (out->live_count < TBW_MAX_LIVE) {
        int best = -1;
        uint32_t bw = 0, bm = 0, ww, mm;
        for (i = 0; i < in->widget_count; i++) {
            const char *id = in->widgets[i].id;
            if (last && strcmp(id, last) <= 0)
                continue;
            if (best >= 0 && strcmp(id, in->widgets[best].id) >= 0)
                continue;
            if (tbw__in_order(in, id, in->order_count) || !tbw__size(in, i, monitor, &ww, &mm))
                continue;
            best = i;
            bw = ww;
            bm = mm;
        }
        if (best < 0)
            break;
        last = in->widgets[best].id;
        want[out->live_count] = bw;
        min[out->live_count] = bm;
        out->live[out->live_count++] = best;
    }
    if (out->live_count > 0)
        out->leader = out->live[0];

    for (i = 0; i < in->space_count && !has; i++) {
        if (strcmp(in->spaces[i].monitor, monitor) == 0) {
            has = 1;
            space = in->spaces[i].space;
            reserved = in->spaces[i].reserved;
        }
    }
    if (!has)
        return;
    out->has_space = 1;
    n = out->live_count;
    while (!tbw__fit(want, min, n, space > reserved ? space - reserved : 0, width))
        n--;
    offset = reserved + TBW_GAP;
    for (i = 0; i < n; i++) {
        out->slots[i].widget = out->live[i];
        out->slots[i].offset = offset;
        out->slots[i].width = width[i];
        offset += width[i] + TBW_GAP;
    }
    out->slot_count = n;
    for (i = n; i < out->live_count; i++)
        out->squeezed[out->squeezed_count++] = out->live[i];
}

int tbw_place(const tbw_layout *l, const tbw_input *in, const char *id, tbw_slot *slot)
{
    int i, live = 0;
    for (i = 0; i < l->live_count; i++)
        live |= strcmp(in->widgets[l->live[i]].id, id) == 0;
    if (!live)
        return TBW_HIDDEN;
    if (!l->has_space)
        return TBW_UNKNOWN;
    for (i = 0; i < l->slot_count; i++) {
        if (strcmp(in->widgets[l->slots[i].widget].id, id) == 0) {
            *slot = l->slots[i];
            return TBW_AT;
        }
    }
    return TBW_HIDDEN;
}

int tbw_is_leader(const tbw_layout *l, const tbw_input *in, const char *id)
{
    return l->leader >= 0 && strcmp(in->widgets[l->leader].id, id) == 0;
}

static int64_t tbw__px(uint32_t d, uint32_t dpi)
{
    return (int64_t)(((uint64_t)d * dpi + 48) / 96);
}

void tbw_to_physical(int32_t tray_left, uint32_t dpi, const tbw_slot *slot, int32_t *left, int32_t *right)
{
    if (dpi == 0)
        dpi = 96;
    *left = (int32_t)(tray_left - tbw__px(slot->offset + slot->width, dpi));
    *right = (int32_t)(tray_left - tbw__px(slot->offset, dpi));
}

uint32_t tbw_to_logical(int32_t physical, uint32_t dpi)
{
    if (dpi == 0)
        dpi = 96;
    return physical > 0 ? (uint32_t)((int64_t)physical * 96 / dpi) : 0;
}

#ifdef _WIN32

#include <limits.h>
#include <stdlib.h>
#include <ole2.h>
#include <uiautomation.h>

#ifdef _MSC_VER
#pragma comment(lib, "user32")
#pragma comment(lib, "advapi32")
#pragma comment(lib, "ole32")
#pragma comment(lib, "oleaut32")
#endif

#ifndef REG_NOTIFY_THREAD_AGNOSTIC
#define REG_NOTIFY_THREAD_AGNOSTIC 0x10000000L
#endif

/* COM calls and GUID arguments are spelled differently in C and C++. */
#ifdef __cplusplus
#define TBW__COM(o, m, ...) (o)->m(__VA_ARGS__)
#define TBW__RELEASE(o) (o)->Release()
#define TBW__REF(g) (g)
#else
#define TBW__COM(o, m, ...) (o)->lpVtbl->m((o), __VA_ARGS__)
#define TBW__RELEASE(o) (o)->lpVtbl->Release(o)
#define TBW__REF(g) (&(g))
#endif

#define TBW__ROOT L"Software\\TaskbarWidgets\\v1"
#define TBW__PATH 300

/* Defined here so that no uuid library is needed. */
static const GUID tbw__clsid_uia8 = {0xe22ad333, 0xb25f, 0x460c, {0x83, 0xd0, 0x05, 0x81, 0x10, 0x73, 0x95, 0xc9}};
static const GUID tbw__iid_uia = {0x30cbe57d, 0xd9d0, 0x452a, {0xab, 0x13, 0x7a, 0xc5, 0xac, 0x48, 0x25, 0xee}};
static const GUID tbw__iid_uia2 = {0x34723aff, 0x0c9d, 0x49d0, {0x98, 0x96, 0x7a, 0xb5, 0x2d, 0xf8, 0xcd, 0x8a}};

static void tbw__wide(WCHAR *out, const char *prefix, const char *name)
{
    char buf[TBW__PATH];
    size_t a = strlen(prefix), b = strlen(name);
    if (a + b >= sizeof buf)
        b = sizeof buf - 1 - a;
    memcpy(buf, prefix, a);
    memcpy(buf + a, name, b);
    buf[a + b] = 0;
    if (!MultiByteToWideChar(CP_UTF8, 0, buf, -1, out, TBW__PATH))
        out[0] = 0;
}

static int tbw__dword(HKEY key, const WCHAR *sub, const WCHAR *name, DWORD *v)
{
    DWORD size = (DWORD)sizeof *v;
    return RegGetValueW(key, sub, name, RRF_RT_REG_DWORD, NULL, v, &size) == ERROR_SUCCESS;
}

static int tbw__qword(HKEY key, const WCHAR *sub, const WCHAR *name, ULONGLONG *v)
{
    DWORD size = (DWORD)sizeof *v;
    return RegGetValueW(key, sub, name, RRF_RT_REG_QWORD, NULL, v, &size) == ERROR_SUCCESS;
}

static LSTATUS tbw__set(HKEY key, const WCHAR *sub, const WCHAR *name, DWORD type, const void *v, DWORD size)
{
    return RegSetKeyValueW(key, sub, name, type, v, size);
}

static int tbw__started(HANDLE process, ULONGLONG *t)
{
    FILETIME c, e, k, u;
    if (!GetProcessTimes(process, &c, &e, &k, &u))
        return 0;
    *t = (ULONGLONG)c.dwHighDateTime << 32 | c.dwLowDateTime;
    return 1;
}

static LSTATUS tbw__open(const char *id, HKEY *root, HKEY *key)
{
    WCHAR path[TBW__PATH];
    LSTATUS st;
    st = RegCreateKeyExW(HKEY_CURRENT_USER, TBW__ROOT, 0, NULL, 0, KEY_READ | KEY_WRITE, NULL, root, NULL);
    if (st != ERROR_SUCCESS)
        return st;
    tbw__wide(path, "Widgets\\", id);
    st = RegCreateKeyExW(*root, path, 0, NULL, 0, KEY_READ | KEY_WRITE, NULL, key, NULL);
    if (st != ERROR_SUCCESS) {
        RegCloseKey(*root);
        *root = 0;
    }
    return st;
}

static LSTATUS tbw__announce(HKEY key, ULONGLONG start)
{
    DWORD pid = GetCurrentProcessId();
    /* Started first: a reader that sees the new Pid must also see its start time. */
    LSTATUS st = tbw__set(key, NULL, L"Started", REG_QWORD, &start, (DWORD)sizeof start);
    return st != ERROR_SUCCESS ? st : tbw__set(key, NULL, L"Pid", REG_DWORD, &pid, (DWORD)sizeof pid);
}

static LSTATUS tbw__write_width(HKEY key, const char *monitor, uint32_t want, uint32_t min)
{
    WCHAR sub[TBW__PATH];
    DWORD old_want, old_min, v;
    LSTATUS st;
    tbw__wide(sub, "Monitors\\", monitor);
    if (tbw__dword(key, sub, L"Want", &old_want) && tbw__dword(key, sub, L"Min", &old_min) &&
        old_want == want && old_min == min)
        return 0;
    v = min;
    st = tbw__set(key, sub, L"Min", REG_DWORD, &v, (DWORD)sizeof v);
    v = want;
    return st != ERROR_SUCCESS ? st : tbw__set(key, sub, L"Want", REG_DWORD, &v, (DWORD)sizeof v);
}

int tbw_register(tbw_widget *w, const char *id)
{
    LSTATUS st;
    memset(w, 0, sizeof *w);
    if (!tbw_valid_id(id))
        return ERROR_INVALID_PARAMETER;
    memcpy(w->id, id, strlen(id) + 1);
    st = tbw__open(id, &w->root, &w->key);
    if (st != ERROR_SUCCESS)
        return st;
    w->event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!w->event || !tbw__started(GetCurrentProcess(), &w->start))
        st = (LSTATUS)GetLastError();
    if (st == ERROR_SUCCESS)
        st = tbw__announce(w->key, w->start);
    if (st != ERROR_SUCCESS) {
        if (w->event)
            CloseHandle(w->event);
        if (w->key)
            RegCloseKey(w->key);
        RegCloseKey(w->root);
        memset(w, 0, sizeof *w);
    }
    return st;
}

void tbw_unregister(tbw_widget *w)
{
    DWORD pid;
    if (!w->root)
        return;
    /* A newer copy of the same widget may have registered since. */
    if (tbw__dword(w->key, NULL, L"Pid", &pid) && pid == GetCurrentProcessId()) {
        RegDeleteValueW(w->key, L"Pid");
        RegDeleteValueW(w->key, L"Started");
    }
    CloseHandle(w->event);
    RegCloseKey(w->key);
    RegCloseKey(w->root);
    memset(w, 0, sizeof *w);
}

/* Registers again after someone deleted the widget's Pid or the whole key (SPEC.md section 5). */
static void tbw__restore(tbw_widget *w)
{
    HKEY root, key;
    int i;
    if (tbw__open(w->id, &root, &key) != ERROR_SUCCESS)
        return;
    if (tbw__announce(key, w->start) == ERROR_SUCCESS) {
        for (i = 0; i < w->width_count; i++)
            tbw__write_width(key, w->widths[i].monitor, w->widths[i].want, w->widths[i].min);
        RegCloseKey(w->key);
        RegCloseKey(w->root);
        w->root = root;
        w->key = key;
        w->armed = 0;
        return;
    }
    RegCloseKey(key);
    RegCloseKey(root);
}

static int tbw__width_index(const tbw_widget *w, const char *monitor)
{
    int i;
    for (i = 0; i < w->width_count; i++)
        if (strcmp(w->widths[i].monitor, monitor) == 0)
            return i;
    return -1;
}

int tbw_set_width(tbw_widget *w, const char *monitor, uint32_t want, uint32_t min)
{
    int i;
    if (want < 1)
        want = 1;
    if (want > TBW_MAX_WIDTH)
        want = TBW_MAX_WIDTH;
    if (min > want)
        min = want;
    if (min < 1)
        min = 1;
    i = tbw__width_index(w, monitor);
    if (i < 0 && w->width_count < TBW_MAX_MONITORS && strlen(monitor) <= TBW_MAX_MONITOR) {
        i = w->width_count++;
        memcpy(w->widths[i].monitor, monitor, strlen(monitor) + 1);
    }
    if (i >= 0) {
        w->widths[i].want = want;
        w->widths[i].min = min;
    }
    return tbw__write_width(w->key, monitor, want, min);
}

int tbw_remove_monitor(tbw_widget *w, const char *monitor)
{
    WCHAR sub[TBW__PATH];
    LSTATUS st;
    int i = tbw__width_index(w, monitor);
    if (i >= 0)
        w->widths[i] = w->widths[--w->width_count];
    tbw__wide(sub, "Monitors\\", monitor);
    st = RegDeleteTreeW(w->key, sub);
    return st == ERROR_FILE_NOT_FOUND ? 0 : st;
}

int tbw_set_space(tbw_widget *w, const char *monitor, uint32_t space, uint32_t reserved)
{
    WCHAR sub[TBW__PATH];
    DWORD old, v = reserved;
    LSTATUS st = 0;
    tbw__wide(sub, "Monitors\\", monitor);
    if (!tbw__dword(w->root, sub, L"Reserved", &old) || old != v)
        st = tbw__set(w->root, sub, L"Reserved", REG_DWORD, &v, (DWORD)sizeof v);
    v = space;
    if (st == 0 && (!tbw__dword(w->root, sub, L"Space", &old) || old != v))
        st = tbw__set(w->root, sub, L"Space", REG_DWORD, &v, (DWORD)sizeof v);
    return st;
}

static void *tbw__alloc(tbw_snapshot *s, size_t size)
{
    void *p;
    if (s->block_count == s->block_cap) {
        int cap = s->block_cap ? s->block_cap * 2 : 16;
        void **b = (void **)realloc(s->blocks, (size_t)cap * sizeof *b);
        if (!b)
            return 0;
        s->blocks = b;
        s->block_cap = cap;
    }
    p = calloc(1, size ? size : 1);
    if (p)
        s->blocks[s->block_count++] = p;
    return p;
}

static char *tbw__utf8(tbw_snapshot *s, const WCHAR *text, int len)
{
    int n = WideCharToMultiByte(CP_UTF8, 0, text, len, NULL, 0, NULL, NULL);
    char *out = (char *)tbw__alloc(s, (size_t)n + 1);
    if (out)
        WideCharToMultiByte(CP_UTF8, 0, text, len, out, n, NULL, NULL);
    return out;
}

static DWORD tbw__subkeys(HKEY key)
{
    DWORD n = 0;
    LSTATUS st = RegQueryInfoKeyW(key, NULL, NULL, NULL, &n, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
    return st == ERROR_SUCCESS ? n : 0;
}

static char *tbw__subkey(tbw_snapshot *s, HKEY key, DWORD i)
{
    WCHAR name[256];
    DWORD len = 256;
    if (RegEnumKeyExW(key, i, name, &len, NULL, NULL, NULL, NULL) != ERROR_SUCCESS)
        return 0;
    return tbw__utf8(s, name, (int)len);
}

static int tbw__alive(tbw_snapshot *s, DWORD pid, ULONGLONG start)
{
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, pid);
    int wait = 1;
    DWORD code;
    ULONGLONG t;
    if (!h && GetLastError() == ERROR_ACCESS_DENIED) {
        h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
        wait = 0;
    }
    /* Running, but in another session or protected: there is nothing more to check. */
    if (!h)
        return GetLastError() == ERROR_ACCESS_DENIED;
    if (!GetExitCodeProcess(h, &code) || code != STILL_ACTIVE || !tbw__started(h, &t) || t != start) {
        CloseHandle(h);
        return 0;
    }
    if (wait && pid != GetCurrentProcessId() && s->process_count < TBW_MAX_WAIT)
        s->processes[s->process_count++] = h;
    else
        CloseHandle(h);
    return 1;
}

static void tbw__read_order(tbw_snapshot *s, HKEY root)
{
    DWORD size = 0, flags = RRF_RT_REG_MULTI_SZ;
    WCHAR *buf, *p;
    const char **order;
    int n = 0;
    if (RegGetValueW(root, NULL, L"Order", flags, NULL, NULL, &size) != ERROR_SUCCESS)
        return;
    buf = (WCHAR *)tbw__alloc(s, size + 2 * sizeof(WCHAR));
    if (!buf || RegGetValueW(root, NULL, L"Order", flags, NULL, buf, &size) != ERROR_SUCCESS)
        return;
    for (p = buf; *p; p += wcslen(p) + 1)
        n++;
    order = (const char **)tbw__alloc(s, (size_t)n * sizeof *order);
    if (!order)
        return;
    for (p = buf; *p; p += wcslen(p) + 1) {
        char *id = tbw__utf8(s, p, (int)wcslen(p));
        if (id)
            order[s->input.order_count++] = id;
    }
    s->input.order = order;
}

static void tbw__read_widget(tbw_snapshot *s, HKEY widgets, const char *id, tbw_entry *e)
{
    WCHAR path[TBW__PATH];
    HKEY key, mons;
    DWORD pid, v, i, n;
    ULONGLONG start;
    tbw_record *r;
    e->id = id;
    tbw__wide(path, "", id);
    if (RegOpenKeyExW(widgets, path, 0, KEY_READ, &key) != ERROR_SUCCESS)
        return;
    e->alive = tbw__dword(key, NULL, L"Pid", &pid) && tbw__qword(key, NULL, L"Started", &start) &&
               tbw__alive(s, pid, start);
    if (e->alive && s->pids)
        s->pids[s->pid_count++] = pid;
    e->has_hidden = tbw__dword(key, NULL, L"Hidden", &v);
    e->hidden = e->has_hidden ? v : 0;
    if (RegOpenKeyExW(key, L"Monitors", 0, KEY_READ, &mons) == ERROR_SUCCESS) {
        n = tbw__subkeys(mons);
        r = (tbw_record *)tbw__alloc(s, n * sizeof *r);
        for (i = 0; r && i < n; i++) {
            tbw_record *m = &r[e->monitor_count];
            if (!(m->monitor = tbw__subkey(s, mons, i)))
                continue;
            tbw__wide(path, "", m->monitor);
            m->has_want = tbw__dword(mons, path, L"Want", &v);
            m->want = m->has_want ? v : 0;
            m->has_min = tbw__dword(mons, path, L"Min", &v);
            m->min = m->has_min ? v : 0;
            e->monitor_count++;
        }
        e->monitors = r;
        RegCloseKey(mons);
    }
    RegCloseKey(key);
}

int tbw_snapshot_read(tbw_widget *w, tbw_snapshot *s)
{
    WCHAR path[TBW__PATH];
    HKEY key;
    DWORD i, n, v;
    memset(s, 0, sizeof *s);
    if (!tbw__dword(w->key, NULL, L"Pid", &v))
        tbw__restore(w);
    if (!w->armed) {
        DWORD filter = REG_NOTIFY_CHANGE_NAME | REG_NOTIFY_CHANGE_LAST_SET | REG_NOTIFY_THREAD_AGNOSTIC;
        w->armed = RegNotifyChangeKeyValue(w->root, TRUE, filter, w->event, TRUE) == ERROR_SUCCESS;
    }
    tbw__read_order(s, w->root);
    if (RegOpenKeyExW(w->root, L"Widgets", 0, KEY_READ, &key) == ERROR_SUCCESS) {
        tbw_entry *e;
        n = tbw__subkeys(key);
        e = (tbw_entry *)tbw__alloc(s, n * sizeof *e);
        s->pids = (DWORD *)tbw__alloc(s, n * sizeof *s->pids);
        for (i = 0; e && i < n; i++) {
            char *id = tbw__subkey(s, key, i);
            if (id && tbw_valid_id(id))
                tbw__read_widget(s, key, id, &e[s->input.widget_count++]);
        }
        s->input.widgets = e;
        RegCloseKey(key);
    }
    if (RegOpenKeyExW(w->root, L"Monitors", 0, KEY_READ, &key) == ERROR_SUCCESS) {
        tbw_space *sp;
        n = tbw__subkeys(key);
        sp = (tbw_space *)tbw__alloc(s, n * sizeof *sp);
        for (i = 0; sp && i < n; i++) {
            char *name = tbw__subkey(s, key, i);
            if (!name)
                continue;
            tbw__wide(path, "", name);
            if (tbw__dword(key, path, L"Space", &v)) {
                tbw_space *m = &sp[s->input.space_count++];
                m->monitor = name;
                m->space = v;
                m->reserved = tbw__dword(key, path, L"Reserved", &v) ? v : 0;
            }
        }
        s->input.spaces = sp;
        RegCloseKey(key);
    }
    return 0;
}

void tbw_snapshot_free(tbw_snapshot *s)
{
    int i;
    for (i = 0; i < s->process_count; i++)
        CloseHandle(s->processes[i]);
    for (i = 0; i < s->block_count; i++)
        free(s->blocks[i]);
    free(s->blocks);
    memset(s, 0, sizeof *s);
}

int tbw_wait(tbw_widget *w, const tbw_snapshot *s, DWORD timeout_ms)
{
    HANDLE h[TBW_MAX_WAIT + 1];
    DWORD r;
    int i;
    h[0] = w->event;
    for (i = 0; i < s->process_count; i++)
        h[i + 1] = s->processes[i];
    r = WaitForMultipleObjects((DWORD)s->process_count + 1, h, FALSE, timeout_ms);
    if (r == WAIT_OBJECT_0)
        w->armed = 0;
    return r != WAIT_TIMEOUT;
}

static int tbw__device_path(const WCHAR *gdi, WCHAR *out)
{
    UINT32 np = 0, nm = 0, i;
    DISPLAYCONFIG_PATH_INFO *paths;
    DISPLAYCONFIG_MODE_INFO *modes;
    int found = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &np, &nm) != ERROR_SUCCESS)
        return 0;
    paths = (DISPLAYCONFIG_PATH_INFO *)calloc(np ? np : 1, sizeof *paths);
    modes = (DISPLAYCONFIG_MODE_INFO *)calloc(nm ? nm : 1, sizeof *modes);
    if (paths && modes && QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &np, paths, &nm, modes, NULL) == ERROR_SUCCESS) {
        for (i = 0; i < np && !found; i++) {
            DISPLAYCONFIG_SOURCE_DEVICE_NAME src;
            DISPLAYCONFIG_TARGET_DEVICE_NAME dst;
            memset(&src, 0, sizeof src);
            src.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            src.header.size = (UINT32)sizeof src;
            src.header.adapterId = paths[i].sourceInfo.adapterId;
            src.header.id = paths[i].sourceInfo.id;
            if (DisplayConfigGetDeviceInfo(&src.header) != ERROR_SUCCESS || wcscmp(src.viewGdiDeviceName, gdi) != 0)
                continue;
            memset(&dst, 0, sizeof dst);
            dst.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
            dst.header.size = (UINT32)sizeof dst;
            dst.header.adapterId = paths[i].targetInfo.adapterId;
            dst.header.id = paths[i].targetInfo.id;
            if (DisplayConfigGetDeviceInfo(&dst.header) == ERROR_SUCCESS && dst.monitorDevicePath[0]) {
                memcpy(out, dst.monitorDevicePath, sizeof dst.monitorDevicePath);
                found = 1;
            }
        }
    }
    free(paths);
    free(modes);
    return found;
}

void tbw_monitor_name(HMONITOR monitor, char *out)
{
    MONITORINFOEXW info;
    WCHAR path[128];
    out[0] = 0;
    memset(&info, 0, sizeof info);
    info.cbSize = (DWORD)sizeof info;
    if (!GetMonitorInfoW(monitor, (MONITORINFO *)&info))
        return;
    /* Remote sessions have no display paths: the device name has to do. */
    tbw_monitor_key((const uint16_t *)(tbw__device_path(info.szDevice, path) ? path : info.szDevice), out);
}

int tbw_taskbars(tbw_taskbar *out, int max)
{
    HWND bar = FindWindowW(L"Shell_TrayWnd", NULL), next = NULL;
    int n = 0;
    while (bar) {
        if (IsWindowVisible(bar) && n < max) {
            out[n].hwnd = bar;
            tbw_monitor_name(MonitorFromWindow(bar, MONITOR_DEFAULTTONEAREST), out[n].monitor);
            n++;
        }
        bar = next = FindWindowExW(NULL, next, L"Shell_SecondaryTrayWnd", NULL);
    }
    return n;
}

typedef UINT(WINAPI *tbw__dpi_for_window)(HWND);

UINT tbw_taskbar_dpi(const tbw_taskbar *bar)
{
    /* Looked up at run time: SDK headers declare it only for a high enough WINVER, and
       MinGW sets a low one before this header can. */
    static tbw__dpi_for_window get;
    UINT dpi;
    if (!get)
        get = (tbw__dpi_for_window)(void (*)(void))GetProcAddress(GetModuleHandleW(L"user32.dll"), "GetDpiForWindow");
    dpi = get ? get(bar->hwnd) : 0;
    return dpi ? dpi : 96;
}

int tbw_tray_left(const tbw_taskbar *bar, int32_t *x)
{
    HWND tray = FindWindowExW(bar->hwnd, NULL, L"TrayNotifyWnd", NULL);
    RECT r;
    if (!tray || !IsWindowVisible(tray) || !GetWindowRect(tray, &r))
        return 0;
    *x = r.left;
    return 1;
}

static IUIAutomationCondition *tbw__condition(IUIAutomation *uia, PROPERTYID property, const WCHAR *value)
{
    IUIAutomationCondition *c = 0;
    VARIANT v;
    VariantInit(&v);
    V_VT(&v) = VT_BSTR;
    V_BSTR(&v) = SysAllocString(value);
    if (V_BSTR(&v))
        TBW__COM(uia, CreatePropertyCondition, property, v, &c);
    VariantClear(&v);
    return c;
}

static IUIAutomationCondition *tbw__or(IUIAutomation *uia, IUIAutomationCondition *a, IUIAutomationCondition *b)
{
    IUIAutomationCondition *c = 0;
    if (a && b)
        TBW__COM(uia, CreateOrCondition, a, b, &c);
    if (a)
        TBW__RELEASE(a);
    if (b)
        TBW__RELEASE(b);
    return c;
}

/* One part found by tbw_measure: 1 for the tray, 0 for what stands left of it, -1 to skip. */
static int tbw__part(IUIAutomationElementArray *all, int i, RECT *r)
{
    IUIAutomationElement *e = 0;
    BSTR id = 0;
    int kind = -1;
    if (FAILED(TBW__COM(all, GetElement, i, &e)) || !e)
        return -1;
    if (SUCCEEDED(TBW__COM(e, get_CachedBoundingRectangle, r)) && SUCCEEDED(TBW__COM(e, get_CachedAutomationId, &id)) &&
        r->right > r->left && r->bottom > r->top)
        kind = id && wcscmp(id, L"SystemTrayIcon") == 0;
    SysFreeString(id);
    TBW__RELEASE(e);
    return kind;
}

typedef HRESULT(WINAPI *tbw__dwm_attribute)(HWND, DWORD, PVOID, DWORD);

/* Formally visible, but not shown, like the windows of suspended store apps. dwmapi is
   loaded at run time, so that programs using this header link nothing more. */
static int tbw__cloaked(HWND w)
{
    static tbw__dwm_attribute get;
    static int tried;
    DWORD v = 0;
    if (!tried) {
        HMODULE dwm = LoadLibraryW(L"dwmapi.dll");
        get = dwm ? (tbw__dwm_attribute)(void (*)(void))GetProcAddress(dwm, "DwmGetWindowAttribute") : 0;
        tried = 1;
    }
    return get && SUCCEEDED(get(w, 14 /* DWMWA_CLOAKED */, &v, (DWORD)sizeof v)) && v;
}

#define TBW__MAX_FOREIGN 256

typedef struct tbw__foreign {
    const tbw_snapshot *s;
    DWORD explorer;
    RECT bar;
    LONG least;
    RECT found[TBW__MAX_FOREIGN];
    int count;
} tbw__foreign;

static void tbw__consider(tbw__foreign *f, HWND w)
{
    DWORD pid = 0;
    RECT r;
    int i;
    GetWindowThreadProcessId(w, &pid);
    if (pid == f->explorer || f->count == TBW__MAX_FOREIGN || !IsWindowVisible(w) || !GetWindowRect(w, &r))
        return;
    for (i = 0; i < f->s->pid_count; i++)
        if (f->s->pids[i] == pid)
            return;
    if (r.left < f->bar.left || r.right > f->bar.right || r.top < f->bar.top || r.bottom > f->bar.bottom ||
        r.right - r.left < f->least || r.bottom - r.top < f->least ||
        r.right - r.left > (f->bar.right - f->bar.left) / 3 || tbw__cloaked(w))
        return;
    f->found[f->count++] = r;
}

/* Logical pixels next to the tray taken by programs outside the protocol, SPEC.md
   section 7.3. */
static uint32_t tbw__reserved(const tbw_taskbar *bar, const tbw_snapshot *s, LONG tray, UINT dpi)
{
    tbw__foreign f;
    HWND w;
    LONG edge = tray, reach = (LONG)((12 * dpi + 48) / 96);
    int i, k;
    memset(&f, 0, sizeof f);
    f.s = s;
    f.least = (LONG)((8 * dpi + 48) / 96);
    GetWindowThreadProcessId(bar->hwnd, &f.explorer);
    GetWindowRect(bar->hwnd, &f.bar);
    for (w = GetWindow(bar->hwnd, GW_CHILD); w; w = GetWindow(w, GW_HWNDNEXT))
        tbw__consider(&f, w);
    /* Topmost windows come first. The cap guards against the order changing during the walk. */
    w = GetTopWindow(NULL);
    for (k = 0; w && k < 1000 && (GetWindowLongW(w, GWL_EXSTYLE) & WS_EX_TOPMOST); k++) {
        tbw__consider(&f, w);
        w = GetWindow(w, GW_HWNDNEXT);
    }
    for (;;) {
        LONG left = edge;
        for (i = 0; i < f.count; i++) {
            LONG d = f.found[i].right - edge;
            if (f.found[i].left < left && d <= reach && d >= -reach)
                left = f.found[i].left;
        }
        if (left == edge)
            break;
        edge = left;
    }
    return tbw_to_logical(tray - edge, dpi);
}

#if defined(_MSC_VER)
#define TBW__THREAD __declspec(thread)
#else
#define TBW__THREAD __thread
#endif

/* The client with its search condition and cache request. Making them costs more than a
   search, so each thread keeps its own. */
static TBW__THREAD IUIAutomation *tbw__uia;
static TBW__THREAD IUIAutomationCondition *tbw__cond;
static TBW__THREAD IUIAutomationCacheRequest *tbw__cache;

/* The leftmost tray element the last search found on each taskbar. Reading where it is now
   costs one call, a search costs thousands. */
typedef struct tbw__tray {
    HWND bar;
    IUIAutomationElement *element;
} tbw__tray;

static TBW__THREAD tbw__tray tbw__trays[TBW_MAX_MONITORS];

/* Takes over the reference to element, which may be 0. */
static void tbw__keep_tray(HWND bar, IUIAutomationElement *element)
{
    tbw__tray *spare = 0;
    int i;
    for (i = 0; i < TBW_MAX_MONITORS; i++) {
        tbw__tray *t = &tbw__trays[i];
        if (t->element && (t->bar == bar || !IsWindow(t->bar))) {
            TBW__RELEASE(t->element);
            t->element = 0;
        }
        if (!t->element)
            spare = t;
    }
    if (element && spare) {
        spare->bar = bar;
        spare->element = element;
    } else if (element) {
        TBW__RELEASE(element);
    }
}

static int tbw__kept_tray_left(HWND bar, int32_t *x)
{
    RECT r;
    int i;
    for (i = 0; i < TBW_MAX_MONITORS; i++) {
        tbw__tray *t = &tbw__trays[i];
        if (!t->element || t->bar != bar)
            continue;
        if (SUCCEEDED(TBW__COM(t->element, get_CurrentBoundingRectangle, &r)) && r.right > r.left) {
            *x = r.left;
            return 1;
        }
        /* Gone with the element: the next search finds the tray again. */
        TBW__RELEASE(t->element);
        t->element = 0;
    }
    return 0;
}

static int tbw__client(void)
{
    static const WCHAR *const ids[] = {L"SystemTrayIcon", L"StartButton", L"SearchButton", L"TaskViewButton",
                                       L"WidgetsButton"};
    /* Explorer can hang; without a limit a call may wait for minutes. */
    const UINT timeout_ms = 2000;
    IUIAutomation *uia = 0;
    IUIAutomation2 *uia2 = 0;
    IUIAutomationCondition *cond = 0;
    IUIAutomationCacheRequest *cache = 0;
    HRESULT init;
    size_t k;
    if (tbw__uia)
        return 1;
    init = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (FAILED(CoCreateInstance(TBW__REF(tbw__clsid_uia8), NULL, CLSCTX_INPROC_SERVER, TBW__REF(tbw__iid_uia), (void **)&uia)))
        goto fail;
    if (SUCCEEDED(TBW__COM(uia, QueryInterface, TBW__REF(tbw__iid_uia2), (void **)&uia2))) {
        TBW__COM(uia2, put_ConnectionTimeout, timeout_ms);
        TBW__COM(uia2, put_TransactionTimeout, timeout_ms);
        TBW__RELEASE(uia2);
    }
    cond = tbw__condition(uia, UIA_ClassNamePropertyId, L"Taskbar.TaskListButtonAutomationPeer");
    for (k = 0; k < sizeof ids / sizeof *ids; k++)
        cond = tbw__or(uia, cond, tbw__condition(uia, UIA_AutomationIdPropertyId, ids[k]));
    if (!cond || FAILED(TBW__COM(uia, CreateCacheRequest, &cache)) ||
        FAILED(TBW__COM(cache, AddProperty, UIA_BoundingRectanglePropertyId)) ||
        FAILED(TBW__COM(cache, AddProperty, UIA_AutomationIdPropertyId)))
        goto fail;
    /* COM stays initialized for as long as the thread keeps the client. */
    tbw__uia = uia;
    tbw__cond = cond;
    tbw__cache = cache;
    return 1;

fail:
    if (cache)
        TBW__RELEASE(cache);
    if (cond)
        TBW__RELEASE(cond);
    if (uia)
        TBW__RELEASE(uia);
    if (SUCCEEDED(init))
        CoUninitialize();
    return 0;
}

int tbw_measure(const tbw_taskbar *bar, const tbw_snapshot *s, int32_t *tray_left, uint32_t *space,
                uint32_t *reserved)
{
    IUIAutomationElement *root = 0;
    IUIAutomationElementArray *all = 0;
    UINT dpi = tbw_taskbar_dpi(bar);
    LONG tray, apps = LONG_MIN;
    int32_t fast;
    RECT b, r;
    int i, n = 0, ok = 0, leftmost = -1;
    LONG left = LONG_MAX;
    IUIAutomationElement *icon = 0;

    if (!tbw__client() || FAILED(TBW__COM(tbw__uia, ElementFromHandle, bar->hwnd, &root)) || !root ||
        FAILED(TBW__COM(root, FindAllBuildCache, TreeScope_Descendants, tbw__cond, tbw__cache, &all)) || !all ||
        FAILED(TBW__COM(all, get_Length, &n)))
        goto done;

    for (i = 0; i < n; i++)
        if (tbw__part(all, i, &r) == 1 && r.left < left) {
            left = r.left;
            leftmost = i;
        }
    if (leftmost >= 0 && FAILED(TBW__COM(all, GetElement, leftmost, &icon)))
        icon = 0;
    tbw__keep_tray(bar->hwnd, icon);
    tray = tbw_tray_left(bar, &fast) ? fast : left;
    GetWindowRect(bar->hwnd, &b);
    if (tray == LONG_MAX)
        tray = b.right - (LONG)((8 * dpi + 48) / 96);
    for (i = 0; i < n; i++)
        if (tbw__part(all, i, &r) == 0 && r.left < tray && r.right > apps)
            apps = r.right;
    if (apps == LONG_MIN)
        apps = b.left;
    *tray_left = tray;
    *space = tbw_to_logical(tray - apps, dpi);
    *reserved = tbw__reserved(bar, s, tray, dpi);
    ok = 1;

done:
    if (all)
        TBW__RELEASE(all);
    if (root)
        TBW__RELEASE(root);
    return ok;
}

static uint64_t tbw__mix(uint64_t x)
{
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    x *= 0xc4ceb9fe1a85ec53ULL;
    return x ^ (x >> 33);
}

static uint64_t tbw__rect_bits(const RECT *r)
{
    uint64_t lr = (uint64_t)(uint32_t)r->left << 32 | (uint32_t)r->right;
    uint64_t tb = (uint64_t)(uint32_t)r->top << 32 | (uint32_t)r->bottom;
    return lr ^ tbw__mix(tb);
}

/* What one window adds to the fingerprint; 0 if the measure does not depend on it. */
static uint64_t tbw__window_bits(const tbw_snapshot *s, HWND w, int child, const RECT *bar, DWORD explorer)
{
    DWORD ex, pid = 0;
    uint64_t h;
    RECT r;
    int i, counts = 0;
    if (!IsWindowVisible(w))
        return 0;
    ex = (DWORD)GetWindowLongW(w, GWL_EXSTYLE);
    h = tbw__mix((uint64_t)(uintptr_t)w ^ (uint64_t)tbw__cloaked(w) << 63);
    if ((child || (ex & WS_EX_TOPMOST)) && GetWindowRect(w, &r) && r.left >= bar->left && r.right <= bar->right &&
        r.top >= bar->top && r.bottom <= bar->bottom) {
        GetWindowThreadProcessId(w, &pid);
        counts = pid != explorer;
        for (i = 0; counts && i < s->pid_count; i++)
            counts = s->pids[i] != pid;
        if (counts)
            h = tbw__mix(h ^ tbw__rect_bits(&r));
    }
    if (!child && !(ex & WS_EX_TOOLWINDOW) && (!GetWindow(w, GW_OWNER) || (ex & WS_EX_APPWINDOW))) {
        h = tbw__mix(h ^ (uint64_t)(uintptr_t)MonitorFromWindow(w, MONITOR_DEFAULTTONULL));
        counts = 1;
    }
    return counts ? h : 0;
}

uint64_t tbw_fingerprint(const tbw_taskbar *bar, const tbw_snapshot *s)
{
    DWORD explorer = 0;
    int32_t tray;
    uint64_t h;
    RECT b;
    HWND w;
    int i;
    memset(&b, 0, sizeof b);
    GetWindowRect(bar->hwnd, &b);
    GetWindowThreadProcessId(bar->hwnd, &explorer);
    h = tbw__mix((uint64_t)(uintptr_t)bar->hwnd);
    h = tbw__mix(h ^ tbw__rect_bits(&b));
    h = tbw__mix(h ^ tbw_taskbar_dpi(bar));
    if (tbw_tray_left(bar, &tray) || tbw__kept_tray_left(bar->hwnd, &tray))
        h = tbw__mix(h ^ (uint32_t)tray);
    else
        h = tbw__mix(~h);
    /* Sums do not depend on the order: windows that only change places in the Z order do not
       count. */
    for (i = 0; i < s->pid_count; i++)
        h += tbw__mix((uint64_t)s->pids[i] | (uint64_t)1 << 40);
    for (w = GetWindow(bar->hwnd, GW_CHILD); w; w = GetWindow(w, GW_HWNDNEXT))
        h += tbw__window_bits(s, w, 1, &b, explorer);
    w = GetTopWindow(NULL);
    for (i = 0; w && i < 10000; i++) {
        h += tbw__window_bits(s, w, 0, &b, explorer);
        w = GetWindow(w, GW_HWNDNEXT);
    }
    return h;
}

/* Whether to measure now; since: milliseconds since the last measure. Explorer animates new
   buttons in, so a change is measured once more after a second. */
static int tbw__due(int started, ULONGLONG since, int changed, int again)
{
    return !started || changed || since >= 30000 || (again && since >= 1000);
}

int tbw_measurer_update(tbw_measurer *m, const tbw_taskbar *bar, const tbw_snapshot *s, int32_t *tray_left,
                        uint32_t *space, uint32_t *reserved)
{
    uint64_t fingerprint = tbw_fingerprint(bar, s);
    int changed = fingerprint != m->fingerprint;
    if (tbw__due(m->started, GetTickCount64() - m->at, changed, m->again)) {
        int ok = tbw_measure(bar, s, &m->tray_left, &m->space, &m->reserved);
        /* Taken again: measuring finds the tray where only UI Automation does, and something
           may have changed meanwhile. */
        m->fingerprint = tbw_fingerprint(bar, s);
        m->again = changed || !ok || m->fingerprint != fingerprint;
        m->found |= ok;
        m->started = 1;
        m->at = GetTickCount64();
    }
    if (!m->found)
        return 0;
    *tray_left = m->tray_left;
    *space = m->space;
    *reserved = m->reserved;
    return 1;
}

RECT tbw_rect(const tbw_taskbar *bar, int32_t tray_left, const tbw_slot *slot)
{
    RECT b, r;
    int32_t left, right;
    GetWindowRect(bar->hwnd, &b);
    tbw_to_physical(tray_left, tbw_taskbar_dpi(bar), slot, &left, &right);
    r.left = left;
    r.top = b.top;
    r.right = right;
    r.bottom = b.bottom;
    return r;
}

#endif /* _WIN32 */
#endif /* TASKBAR_WIDGETS_IMPLEMENTED */
#endif /* TASKBAR_WIDGETS_IMPLEMENTATION */

/* Copyright (c) 2026 Tsprnay. Available under the MIT license or the Apache License 2.0,
   at your option: see LICENSE-MIT and LICENSE-APACHE at
   https://github.com/Tsprnay/taskbar-widgets-protocol */
