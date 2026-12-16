/*
 * Peacock hardware validation UI.
 *
 * SourceBox-inspired visual language: void checkerboard, VGUI orange panels,
 * telemetry-yellow headers, red coordinate-style readouts, cyan accessories.
 * Everything shown is real device state from capabilities.toml and the probe
 * layer — there is no SourceBox lore in this build.
 */

#include "validation_ui.h"
#include "capabilities.h"
#include "probe.h"
#include "sb_theme.h"

#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define LV_CONF_INCLUDE_SIMPLE 1
#include "lvgl/lvgl.h"

LV_FONT_DECLARE(pk_mono_12);
LV_FONT_DECLARE(pk_mono_14);
LV_FONT_DECLARE(pk_mono_20);

extern char **environ;

#define SB_HEADER_H 30
#define SB_FOOTER_H 58
#define SB_JOB_MAX 16384
#define SB_LOG_MAX 16384
#define SB_TOUCH_MAX 2048
#define SB_TOUCH_COLS 12
#define SB_TOUCH_ROWS 24

/* ------------------------------------------------------------------------- */
/* Small helpers                                                             */
/* ------------------------------------------------------------------------- */

typedef struct {
    lv_obj_t *clock;
    lv_obj_t *battery;
} chrome_t;

static sb_caps_t g_caps;
static int g_w = 540;
static int g_h = 1140;

static lv_obj_t *g_scr_home;
static lv_obj_t *g_scr_detail;
static lv_obj_t *g_scr_system;
static lv_obj_t *g_home_scroll;
static lv_obj_t *g_home_grid;
static lv_obj_t *g_home_verdict;
static lv_obj_t *g_home_counts;
static lv_obj_t *g_home_runall_lbl;

static chrome_t g_home_chrome;
static chrome_t g_detail_chrome;
static chrome_t g_system_chrome;

static int g_detail_idx = -1;
static lv_obj_t *g_detail_result_lbl;
static lv_obj_t *g_detail_log_lbl;
static lv_obj_t *g_detail_log_scroll;
static char g_detail_log[SB_LOG_MAX];
static size_t g_detail_log_len;

static uint64_t g_last_status_ms;
static bool g_started;

static uint64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static lv_obj_t *mk_obj(lv_obj_t *parent, int x, int y, int w, int h)
{
    lv_obj_t *o = lv_obj_create(parent);
    lv_obj_remove_style_all(o);
    lv_obj_remove_flag(o, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_pos(o, x, y);
    lv_obj_set_size(o, w, h);
    return o;
}

static void set_bg(lv_obj_t *o, uint32_t color, lv_opa_t opa)
{
    lv_obj_set_style_bg_color(o, lv_color_hex(color), 0);
    lv_obj_set_style_bg_opa(o, opa, 0);
}

static void set_border(lv_obj_t *o, uint32_t color, int width, int radius)
{
    lv_obj_set_style_border_color(o, lv_color_hex(color), 0);
    lv_obj_set_style_border_width(o, width, 0);
    lv_obj_set_style_border_opa(o, LV_OPA_COVER, 0);
    lv_obj_set_style_radius(o, radius, 0);
}

static lv_obj_t *mk_label(lv_obj_t *parent, const char *text,
                          const lv_font_t *font, uint32_t color)
{
    lv_obj_t *l = lv_label_create(parent);
    lv_obj_remove_style_all(l);
    lv_label_set_text(l, text ? text : "");
    lv_obj_set_style_text_font(l, font, 0);
    lv_obj_set_style_text_color(l, lv_color_hex(color), 0);
    return l;
}

static lv_obj_t *mk_panel(lv_obj_t *parent, int x, int y, int w, int h,
                          uint32_t bg, uint32_t border)
{
    lv_obj_t *p = mk_obj(parent, x, y, w, h);
    set_bg(p, bg, LV_OPA_COVER);
    if (border) set_border(p, border, 1, 4);
    return p;
}

static lv_obj_t *mk_button(lv_obj_t *parent, int x, int y, int w, int h,
                           const char *text, lv_event_cb_t cb, void *ud,
                           uint32_t accent)
{
    lv_obj_t *b = mk_obj(parent, x, y, w, h);
    set_bg(b, SB_PANEL_SOFT, LV_OPA_COVER);
    set_border(b, accent ? accent : SB_ORANGE, 1, 3);
    lv_obj_add_flag(b, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_set_style_bg_color(b, lv_color_hex(0x3A2A12), LV_STATE_PRESSED);
    lv_obj_set_style_border_color(b, lv_color_hex(SB_ORANGE), LV_STATE_PRESSED);

    lv_obj_t *l = mk_label(b, text, &pk_mono_12, SB_TEXT);
    lv_obj_set_width(l, w - 8);
    lv_obj_set_style_text_align(l, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_align(l, LV_ALIGN_CENTER, 0, 0);
    if (cb) lv_obj_add_event_cb(b, cb, LV_EVENT_CLICKED, ud);
    return b;
}

static lv_obj_t *mk_badge(lv_obj_t *parent, int x, int y, int w, int h,
                          const char *text, uint32_t color)
{
    lv_obj_t *b = mk_obj(parent, x, y, w, h);
    set_bg(b, SB_BLACK, LV_OPA_50);
    set_border(b, color, 1, 3);
    lv_obj_t *l = mk_label(b, text, &pk_mono_12, color);
    lv_obj_set_width(l, w - 6);
    lv_obj_set_style_text_align(l, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_align(l, LV_ALIGN_CENTER, 0, 0);
    return b;
}

static void label_badge_set(lv_obj_t *badge, const char *text)
{
    lv_obj_t *l = lv_obj_get_child(badge, 0);
    if (l) lv_label_set_text(l, text);
}

static void truncate_copy(char *dst, size_t dstsz, const char *src, size_t max_chars)
{
    if (!dst || dstsz == 0) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    snprintf(dst, dstsz, "%.*s", (int)max_chars, src);
}

/* ------------------------------------------------------------------------- */
/* Device-frame background                                                   */
/* ------------------------------------------------------------------------- */

static void bg_draw_cb(lv_event_t *e)
{
    lv_layer_t *layer = lv_event_get_layer(e);
    lv_obj_t *obj = lv_event_get_target_obj(e);
    lv_area_t a;
    lv_obj_get_coords(obj, &a);

    const int step = 72;
    const uint32_t line_color = SB_TILE_B;
    const uint32_t line_dim = SB_TILE_A;

    for (int t = -(a.y2 - a.y1); t < (a.x2 - a.x1) + (a.y2 - a.y1); t += step) {
        lv_draw_line_dsc_t d;
        lv_draw_line_dsc_init(&d);
        d.color = lv_color_hex(line_color);
        d.width = 1;
        d.opa = LV_OPA_COVER;
        d.p1.x = a.x1 + t;
        d.p1.y = a.y1;
        d.p2.x = a.x1 + t + (a.y2 - a.y1);
        d.p2.y = a.y2;
        lv_draw_line(layer, &d);
    }
    for (int t = 0; t < (a.x2 - a.x1) + (a.y2 - a.y1); t += step) {
        lv_draw_line_dsc_t d;
        lv_draw_line_dsc_init(&d);
        d.color = lv_color_hex(line_dim);
        d.width = 1;
        d.opa = LV_OPA_COVER;
        d.p1.x = a.x1 + t;
        d.p1.y = a.y1;
        d.p2.x = a.x1 + t - (a.y2 - a.y1);
        d.p2.y = a.y2;
        lv_draw_line(layer, &d);
    }
}

static lv_obj_t *build_void(lv_obj_t *scr)
{
    lv_obj_set_style_bg_color(scr, lv_color_hex(SB_VOID), 0);
    lv_obj_set_style_bg_opa(scr, LV_OPA_COVER, 0);
    lv_obj_remove_flag(scr, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_t *bg = mk_obj(scr, 0, 0, g_w, g_h);
    set_bg(bg, SB_VOID, LV_OPA_COVER);
    lv_obj_add_event_cb(bg, bg_draw_cb, LV_EVENT_DRAW_MAIN, NULL);
    return bg;
}

/* ------------------------------------------------------------------------- */
/* Header / footer chrome                                                    */
/* ------------------------------------------------------------------------- */

static void build_header(lv_obj_t *scr, chrome_t *chrome, const char *mid)
{
    lv_obj_t *bar = mk_obj(scr, 0, 0, g_w, SB_HEADER_H);
    set_bg(bar, SB_BLACK, LV_OPA_60);
    lv_obj_t *rule = mk_obj(bar, 0, SB_HEADER_H - 1, g_w, 1);
    set_bg(rule, SB_LINE, LV_OPA_COVER);

    lv_obj_t *dot = mk_obj(bar, 12, 12, 6, 6);
    set_bg(dot, SB_ORANGE, LV_OPA_COVER);

    lv_obj_t *brand = mk_label(bar, "[PEACOCK.SYS]", &pk_mono_12, SB_ORANGE);
    lv_obj_set_pos(brand, 24, 8);

    lv_obj_t *title = mk_label(bar, mid, &pk_mono_12, SB_DIM);
    lv_obj_set_pos(title, 142, 8);
    lv_obj_set_width(title, g_w - 142 - 102);
    lv_label_set_long_mode(title, LV_LABEL_LONG_DOT);

    chrome->battery = mk_label(bar, "--", &pk_mono_12, SB_TEXT);
    lv_obj_set_width(chrome->battery, 38);
    lv_obj_set_style_text_align(chrome->battery, LV_TEXT_ALIGN_RIGHT, 0);
    lv_obj_set_pos(chrome->battery, g_w - 92, 8);

    chrome->clock = mk_label(bar, "--:--", &pk_mono_12, SB_YELLOW);
    lv_obj_set_width(chrome->clock, 44);
    lv_obj_set_style_text_align(chrome->clock, LV_TEXT_ALIGN_RIGHT, 0);
    lv_obj_set_pos(chrome->clock, g_w - 48, 8);
}

static void build_footer_back(lv_obj_t *scr, lv_event_cb_t back_cb,
                              lv_event_cb_t sys_cb, lv_event_cb_t home_cb)
{
    int y = g_h - SB_FOOTER_H;
    lv_obj_t *bar = mk_obj(scr, 0, y, g_w, SB_FOOTER_H);
    set_bg(bar, SB_PANEL_DARK, LV_OPA_COVER);
    lv_obj_t *rule = mk_obj(bar, 0, 0, g_w, 1);
    set_bg(rule, SB_ORANGE_DIM, LV_OPA_COVER);

    mk_button(bar, 8, 10, 146, 36, "[ < ] BACK", back_cb, NULL, SB_ORANGE);
    mk_button(bar, 162, 10, 146, 36, "[ O ] SYSTEM", sys_cb, NULL, SB_CYAN);
    mk_button(bar, 316, 10, 216, 36, "[ # ] HOME", home_cb, NULL, SB_ORANGE);
}

/* ------------------------------------------------------------------------- */
/* Capability icons                                                          */
/* ------------------------------------------------------------------------- */

static uint32_t shade(uint32_t c, int pct)
{
    if (pct < 0) pct = 0;
    int r = (int)((c >> 16) & 0xFF) * pct / 100;
    int g = (int)((c >> 8) & 0xFF) * pct / 100;
    int b = (int)(c & 0xFF) * pct / 100;
    if (r > 255) r = 255;
    if (g > 255) g = 255;
    if (b > 255) b = 255;
    return ((uint32_t)r << 16) | ((uint32_t)g << 8) | (uint32_t)b;
}

static uint32_t mix_white(uint32_t c, int pct)
{
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    int r = (int)((c >> 16) & 0xFF);
    int g = (int)((c >> 8) & 0xFF);
    int b = (int)(c & 0xFF);
    r += (255 - r) * pct / 100;
    g += (255 - g) * pct / 100;
    b += (255 - b) * pct / 100;
    return ((uint32_t)r << 16) | ((uint32_t)g << 8) | (uint32_t)b;
}

static void dfill_tri(lv_layer_t *l, int x1, int y1, int x2, int y2,
                      int x3, int y3, uint32_t color, lv_opa_t opa)
{
    lv_draw_triangle_dsc_t d;
    lv_draw_triangle_dsc_init(&d);
    d.color = lv_color_hex(color);
    d.opa = opa;
    d.p[0].x = x1;
    d.p[0].y = y1;
    d.p[1].x = x2;
    d.p[1].y = y2;
    d.p[2].x = x3;
    d.p[2].y = y3;
    lv_draw_triangle(l, &d);
}

static void dfill_quad(lv_layer_t *l, int x1, int y1, int x2, int y2,
                       int x3, int y3, int x4, int y4,
                       uint32_t color, lv_opa_t opa)
{
    dfill_tri(l, x1, y1, x2, y2, x3, y3, color, opa);
    dfill_tri(l, x1, y1, x3, y3, x4, y4, color, opa);
}

static void dfill_rect(lv_layer_t *l, int x1, int y1, int x2, int y2,
                       uint32_t color, int radius, lv_opa_t opa)
{
    lv_draw_rect_dsc_t d;
    lv_draw_rect_dsc_init(&d);
    d.bg_color = lv_color_hex(color);
    d.bg_opa = opa;
    d.radius = radius;
    lv_area_t a;
    lv_area_set(&a, x1, y1, x2, y2);
    lv_draw_rect(l, &d, &a);
}

static void dfill_circle(lv_layer_t *l, int cx, int cy, int r,
                         uint32_t color, lv_opa_t opa)
{
    if (r <= 0) return;
    dfill_rect(l, cx - r, cy - r, cx + r, cy + r, color, LV_RADIUS_CIRCLE, opa);
}

static void dline(lv_layer_t *l, int x1, int y1, int x2, int y2,
                  uint32_t color, int width, lv_opa_t opa)
{
    lv_draw_line_dsc_t d;
    lv_draw_line_dsc_init(&d);
    d.color = lv_color_hex(color);
    d.width = width;
    d.opa = opa;
    d.round_start = 1;
    d.round_end = 1;
    d.p1.x = x1;
    d.p1.y = y1;
    d.p2.x = x2;
    d.p2.y = y2;
    lv_draw_line(l, &d);
}

/* Compatibility helpers used by the touch-test overlay. */
static void dl(lv_layer_t *l, int x1, int y1, int x2, int y2,
               uint32_t color, int width)
{
    dline(l, x1, y1, x2, y2, color, width, LV_OPA_COVER);
}

static void dr(lv_layer_t *l, int x1, int y1, int x2, int y2,
               uint32_t fill, uint32_t border, int width, int radius)
{
    lv_draw_rect_dsc_t d;
    lv_draw_rect_dsc_init(&d);
    if (fill) {
        d.bg_color = lv_color_hex(fill);
        d.bg_opa = LV_OPA_COVER;
    }
    if (border && width > 0) {
        d.border_color = lv_color_hex(border);
        d.border_width = width;
        d.border_opa = LV_OPA_COVER;
    }
    d.radius = radius;
    lv_area_t a;
    lv_area_set(&a, x1, y1, x2, y2);
    lv_draw_rect(l, &d, &a);
}

/* Isometric cube: the CUBE.MDL primitive. In emissive mode this is the
 * INTERLOPER F white cube (W_CUBE.BSP): near-white faces, amber edge light
 * and a soft glow. */
static void draw_cube(lv_layer_t *l, int cx, int cy, bool emissive)
{
    const int rx = 21;   /* half width  */
    const int ty = 24;   /* top vertex  */
    const int by = 20;   /* body drop   */

    const int tv_y = cy - ty;
    const int sh_y = cy - ty / 2;
    const int mid_y = cy;
    const int bl_y = cy + by - ty / 2;
    const int bc_y = cy + by;

    uint32_t top, left, right, edge;
    if (emissive) {
        top = 0xFFFFFF;
        left = 0xE9EFFA;
        right = 0xCFDDF2;
        edge = 0xF5A524;
        dfill_circle(l, cx, cy, 31, SB_ORANGE, 16);
        dfill_circle(l, cx, cy, 27, SB_ORANGE, 28);
        dfill_circle(l, cx, cy, 23, SB_YELLOW, 40);
    } else {
        top = 0x60A5FA;
        left = 0x3B82F6;
        right = 0x1E40AF;
        edge = 0x93C5FD;
    }

    /* top face */
    dfill_quad(l, cx, tv_y, cx + rx, sh_y, cx, mid_y, cx - rx, sh_y,
               top, LV_OPA_COVER);
    /* left face */
    dfill_quad(l, cx - rx, sh_y, cx, mid_y, cx, bc_y, cx - rx, bl_y,
               left, LV_OPA_COVER);
    /* right face */
    dfill_quad(l, cx, mid_y, cx + rx, sh_y, cx + rx, bl_y, cx, bc_y,
               right, LV_OPA_COVER);

    /* lit edges */
    lv_opa_t eo = emissive ? 230 : 150;
    dline(l, cx, tv_y, cx - rx, sh_y, edge, 1, eo);
    dline(l, cx, tv_y, cx + rx, sh_y, edge, 1, eo);
    dline(l, cx - rx, sh_y, cx, mid_y, edge, 1, eo);
    dline(l, cx + rx, sh_y, cx, mid_y, edge, 1, eo);
    dline(l, cx, mid_y, cx, bc_y, edge, 1, eo);
    dline(l, cx - rx, sh_y, cx - rx, bl_y, edge, 1, eo);
    dline(l, cx + rx, sh_y, cx + rx, bl_y, edge, 1, eo);
}

/* SPHERE.MDL: red shaded sphere with an offset radial gradient. */
static void draw_sphere(lv_layer_t *l, int cx, int cy)
{
    const int R = 24;
    const int steps = 9;
    const uint32_t accent = SB_RED;

    dfill_circle(l, cx, cy, R, shade(accent, 38), LV_OPA_COVER);
    for (int i = 1; i <= steps; i++) {
        int rr = R - (i * (R - 4)) / steps;
        int off = (i * 9) / steps;
        uint32_t c = mix_white(shade(accent, 78 + i * 5), (i * 100) / steps);
        dfill_circle(l, cx - off, cy - off, rr, c, LV_OPA_COVER);
    }
    dfill_circle(l, cx - 9, cy - 10, 3, 0xFFFFFF, 210);
    dfill_circle(l, cx - 9, cy - 10, 2, 0xFFFFFF, 255);
}

/* CONE.MDL: cyan cone with a shaded body and elliptical base. */
static void draw_cone(lv_layer_t *l, int cx, int cy)
{
    const uint32_t accent = SB_CYAN;
    const int apex_y = cy - 25;
    const int base_y = cy + 16;
    const int rx = 19;
    const int er = 8; /* base ellipse half-height */

    /* back half of the base */
    dfill_rect(l, cx - rx, base_y - er, cx + rx, base_y + er,
               shade(accent, 30), LV_RADIUS_CIRCLE, LV_OPA_COVER);

    /* body */
    dfill_tri(l, cx, apex_y, cx - rx, base_y, cx + rx, base_y,
              shade(accent, 68), LV_OPA_COVER);
    /* shadowed right flank */
    dfill_tri(l, cx, apex_y, cx + rx, base_y, cx + 2, base_y,
              shade(accent, 36), LV_OPA_COVER);
    /* lit left flank */
    dfill_tri(l, cx, apex_y, cx - 6, base_y, cx - rx, base_y,
              mix_white(accent, 34), LV_OPA_COVER);

    /* front half of the base, covering the body's bottom edge */
    dfill_rect(l, cx - rx, base_y - er + 4, cx + rx, base_y + er,
               shade(accent, 48), LV_RADIUS_CIRCLE, LV_OPA_COVER);
    dfill_rect(l, cx - rx + 4, base_y - er + 7, cx + rx - 4, base_y + er - 2,
               shade(accent, 70), LV_RADIUS_CIRCLE, LV_OPA_COVER);

    /* apex glint */
    dfill_circle(l, cx - 2, apex_y + 4, 2, mix_white(accent, 70), 230);
}

static void icon_draw_cb(lv_event_t *e)
{
    lv_obj_t *obj = lv_event_get_target_obj(e);
    sb_cap_t *cap = lv_event_get_user_data(e);
    lv_layer_t *l = lv_event_get_layer(e);
    lv_area_t a;
    lv_obj_get_coords(obj, &a);

    const int cx = (a.x1 + a.x2) / 2;
    const int cy = (a.y1 + a.y2) / 2;
    const char *glyph = (cap && cap->glyph[0]) ? cap->glyph : "sphere";

    if (!strcasecmp(glyph, "cube")) {
        draw_cube(l, cx, cy, false);
    } else if (!strcasecmp(glyph, "cone")) {
        draw_cone(l, cx, cy);
    } else if (!strcasecmp(glyph, "whitecube")) {
        draw_cube(l, cx, cy, true);
    } else {
        draw_sphere(l, cx, cy);
    }
}

/* ------------------------------------------------------------------------- */
/* Shell job runner                                                          */
/* ------------------------------------------------------------------------- */

typedef struct {
    int fd;
    pid_t pid;
    bool running;
    int cap_idx;
    uint64_t start_ms;
    char buf[SB_JOB_MAX];
    size_t len;
} sb_job_t;

static sb_job_t g_job = {.fd = -1, .pid = -1, .running = false, .cap_idx = -1};

static void detail_log_append(const char *text);
static void detail_log_appendf(const char *fmt, ...);

static void job_append(const char *data, size_t n)
{
    if (n == 0) return;
    if (g_job.len + n >= sizeof(g_job.buf) - 1) {
        size_t drop = (g_job.len + n) - (sizeof(g_job.buf) - 1);
        if (drop >= g_job.len) {
            g_job.len = 0;
        } else {
            memmove(g_job.buf, g_job.buf + drop, g_job.len - drop);
            g_job.len -= drop;
        }
    }
    memcpy(g_job.buf + g_job.len, data, n);
    g_job.len += n;
    g_job.buf[g_job.len] = '\0';
}

static sb_result_t parse_result_text(const char *s)
{
    const char *best = NULL;
    for (const char *p = s; p && *p; p++) {
        if (strncasecmp(p, "RESULT:", 7) == 0) best = p + 7;
    }
    if (!best) return SB_RESULT_INFO;
    return sb_result_parse(best);
}

static void job_start(int cap_idx)
{
    if (!g_caps.caps[cap_idx].test_cmd[0]) return;
    if (g_job.running) return;

    int pfd[2];
    if (pipe(pfd) != 0) {
        detail_log_append("[err] pipe failed\n");
        return;
    }
    (void)fcntl(pfd[0], F_SETFL, O_NONBLOCK);

    posix_spawn_file_actions_t fa;
    int rc = posix_spawn_file_actions_init(&fa);
    if (rc != 0) {
        close(pfd[0]);
        close(pfd[1]);
        return;
    }
    (void)posix_spawn_file_actions_adddup2(&fa, pfd[1], STDOUT_FILENO);
    (void)posix_spawn_file_actions_adddup2(&fa, pfd[1], STDERR_FILENO);
    (void)posix_spawn_file_actions_addclose(&fa, pfd[0]);
    (void)posix_spawn_file_actions_addclose(&fa, pfd[1]);

    char *const argv[] = { (char *)"sh", (char *)"-c", g_caps.caps[cap_idx].test_cmd, NULL };
    pid_t pid = -1;
    rc = posix_spawn(&pid, "/bin/sh", &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    if (rc != 0) {
        close(pfd[0]);
        close(pfd[1]);
        detail_log_appendf("[err] posix_spawn failed: %s\n", strerror(rc));
        return;
    }
    close(pfd[1]);

    memset(&g_job, 0, sizeof(g_job));
    g_job.fd = pfd[0];
    g_job.pid = pid;
    g_job.running = true;
    g_job.cap_idx = cap_idx;
    g_job.start_ms = now_ms();
    g_caps.caps[cap_idx].result = SB_RESULT_RUNNING;
}

static void job_finish(int status)
{
    if (!g_job.running) return;
    if (g_job.fd >= 0) {
        close(g_job.fd);
        g_job.fd = -1;
    }
    if (g_job.pid > 0) (void)waitpid(g_job.pid, NULL, WNOHANG);
    g_job.running = false;

    if (g_job.cap_idx < 0 || g_job.cap_idx >= g_caps.n_caps) return;
    sb_cap_t *cap = &g_caps.caps[g_job.cap_idx];
    sb_result_t r = parse_result_text(g_job.buf);
    if (!strstr(g_job.buf, "RESULT:")) {
        r = (status == 0) ? SB_RESULT_INFO : SB_RESULT_FAIL;
    }
    cap->result = r;
    cap->tested_ms = (uint32_t)now_ms();
    snprintf(cap->result_note, sizeof(cap->result_note), "cmd exit %d", status);

    if (g_detail_idx == g_job.cap_idx) {
        detail_log_appendf("\n[exit %d // %s]\n", status, sb_result_name(r));
    }
}

static void job_poll(void)
{
    if (!g_job.running) return;

    char buf[1024];
    bool eof = false;
    for (;;) {
        ssize_t n = read(g_job.fd, buf, sizeof(buf));
        if (n > 0) {
            job_append(buf, (size_t)n);
            if (g_detail_idx == g_job.cap_idx) {
                char tmp[1025];
                size_t c = (size_t)n < sizeof(tmp) - 1 ? (size_t)n : sizeof(tmp) - 1;
                memcpy(tmp, buf, c);
                tmp[c] = '\0';
                detail_log_append(tmp);
            }
            continue;
        }
        if (n == 0) eof = true;
        break;
    }

    if (eof) {
        int status = 0;
        pid_t r = waitpid(g_job.pid, &status, WNOHANG);
        if (r == g_job.pid) {
            if (WIFEXITED(status)) status = WEXITSTATUS(status);
            else status = 1;
            job_finish(status);
            return;
        }
    }

    if (now_ms() - g_job.start_ms > 30000u) {
        if (g_job.pid > 0) kill(g_job.pid, SIGKILL);
        int status = 1;
        (void)waitpid(g_job.pid, &status, 0);
        detail_log_append("\n[timeout] command killed after 30 s\n");
        job_finish(1);
    }
}

/* ------------------------------------------------------------------------- */
/* Home screen                                                               */
/* ------------------------------------------------------------------------- */

static void home_update_status(void);
static void run_all_start_cb(lv_event_t *e);
static void reset_cb(lv_event_t *e);
static void detail_sys_cb(lv_event_t *e);

static void card_click_cb(lv_event_t *e)
{
    sb_cap_t *cap = lv_event_get_user_data(e);
    int idx = (int)(cap - g_caps.caps);
    if (idx >= 0 && idx < g_caps.n_caps) sb_validation_open_cap(idx);
}

static void build_card(lv_obj_t *parent, int idx)
{
    sb_cap_t *cap = &g_caps.caps[idx];
    lv_obj_t *card = mk_panel(parent, 0, 0, 252, 124, SB_PANEL_DARK, SB_LINE);
    lv_obj_set_style_radius(card, 10, 0);
    lv_obj_add_flag(card, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(card, card_click_cb, LV_EVENT_CLICKED, cap);
    lv_obj_set_style_bg_color(card, lv_color_hex(0x141418), LV_STATE_PRESSED);
    lv_obj_set_style_border_color(card, lv_color_hex(SB_ORANGE), LV_STATE_PRESSED);

    lv_obj_t *accent = mk_obj(card, 0, 0, 3, 124);
    set_bg(accent, sb_result_color(cap->result), LV_OPA_COVER);

    /* 64px primitive glyph viewport: cube / sphere / cone / white cube. */
    lv_obj_t *ibox = mk_panel(card, 12, 30, 64, 64, 0x07070A, SB_LINE);
    lv_obj_set_style_radius(ibox, 12, 0);
    lv_obj_set_style_border_opa(ibox, LV_OPA_60, 0);
    lv_obj_add_event_cb(ibox, icon_draw_cb, LV_EVENT_DRAW_MAIN, cap);

    lv_obj_t *lab = mk_label(card, cap->label, &pk_mono_12, SB_TEXT);
    lv_obj_set_pos(lab, 88, 10);
    lv_obj_set_width(lab, 154);
    lv_label_set_long_mode(lab, LV_LABEL_LONG_DOT);

    lv_obj_t *sum = mk_label(card, cap->summary, &pk_mono_12, SB_DIM);
    lv_obj_set_pos(sum, 88, 28);
    lv_obj_set_size(sum, 154, 34);
    lv_label_set_long_mode(sum, LV_LABEL_LONG_WRAP);

    lv_obj_t *id = mk_label(card, cap->id, &pk_mono_12, SB_FAINT);
    lv_obj_set_pos(id, 88, 64);
    lv_obj_set_width(id, 154);
    lv_label_set_long_mode(id, LV_LABEL_LONG_DOT);

    lv_obj_t *dot = mk_obj(card, 12, 103, 6, 6);
    set_bg(dot, sb_status_color(cap->declared), LV_OPA_COVER);
    lv_obj_t *st = mk_label(card, sb_status_name(cap->declared), &pk_mono_12, SB_DIM);
    lv_obj_set_pos(st, 22, 99);

    char rb[24];
    snprintf(rb, sizeof(rb), "%s", sb_result_name(cap->result));
    mk_badge(card, 146, 96, 94, 20, rb, sb_result_color(cap->result));
}

static void home_rebuild_cards(void)
{
    if (!g_home_grid) return;
    lv_obj_clean(g_home_grid);
    for (int i = 0; i < g_caps.n_caps; i++) build_card(g_home_grid, i);
}

static void home_update_status(void)
{
    int pass = 0, fail = 0, info = 0, running = 0;
    for (int i = 0; i < g_caps.n_caps; i++) {
        switch (g_caps.caps[i].result) {
            case SB_RESULT_PASS: pass++; break;
            case SB_RESULT_FAIL: fail++; break;
            case SB_RESULT_INFO: info++; break;
            case SB_RESULT_RUNNING: running++; break;
            default: break;
        }
    }
    int tested = pass + fail + info + running;

    if (g_home_verdict) {
        char b[48];
        if (tested == 0) snprintf(b, sizeof(b), "UNVERIFIED");
        else if (running) snprintf(b, sizeof(b), "RUNNING %d%%", (tested * 100) / (g_caps.n_caps ? g_caps.n_caps : 1));
        else snprintf(b, sizeof(b), "%d/%d TESTED", tested, g_caps.n_caps);
        label_badge_set(g_home_verdict, b);
    }
    if (g_home_counts) {
        char b[96];
        snprintf(b, sizeof(b), "PASS %d  //  FAIL %d  //  INFO %d", pass, fail, info);
        lv_label_set_text(g_home_counts, b);
        lv_obj_set_style_text_color(g_home_counts,
            lv_color_hex(fail ? SB_RED : (pass ? SB_GREEN : SB_FAINT)), 0);
    }
    if (g_home_runall_lbl) {
        if (g_job.running) lv_label_set_text(g_home_runall_lbl, "RUNNING...");
        else lv_label_set_text(g_home_runall_lbl, "RUN ALL");
    }
}

static void build_home(void)
{
    g_scr_home = lv_obj_create(NULL);
    build_void(g_scr_home);
    build_header(g_scr_home, &g_home_chrome, "// HW_VALIDATOR");

    g_home_scroll = mk_obj(g_scr_home, 0, SB_HEADER_H, g_w, g_h - SB_HEADER_H - SB_FOOTER_H);
    lv_obj_add_flag(g_home_scroll, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(g_home_scroll, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(g_home_scroll, LV_SCROLLBAR_MODE_OFF);
    lv_obj_set_style_pad_all(g_home_scroll, 0, 0);
    lv_obj_set_style_bg_opa(g_home_scroll, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(g_home_scroll, 0, 0);

    lv_obj_t *banner = mk_panel(g_home_scroll, 12, 10, 516, 132, SB_PANEL_DARK, SB_ORANGE_DIM);

    lv_obj_t *t1 = mk_label(banner, "DEVICE.MAP", &pk_mono_12, SB_YELLOW);
    lv_obj_set_pos(t1, 10, 8);
    lv_obj_t *t2 = mk_label(banner, "//", &pk_mono_12, SB_FAINT);
    lv_obj_set_pos(t2, 92, 8);
    lv_obj_t *t3 = mk_label(banner, g_caps.codename, &pk_mono_12, SB_YELLOW);
    lv_obj_set_pos(t3, 112, 8);

    g_home_verdict = mk_badge(banner, 408, 6, 96, 18, "UNVERIFIED", SB_YELLOW);

    lv_obj_t *name = mk_label(banner, g_caps.name, &pk_mono_14, SB_TEXT);
    lv_obj_set_pos(name, 10, 28);
    lv_obj_set_width(name, 490);
    lv_label_set_long_mode(name, LV_LABEL_LONG_DOT);

    lv_obj_t *soc = mk_label(banner, "SOC", &pk_mono_12, SB_ORANGE);
    lv_obj_set_pos(soc, 10, 50);
    char sbuf[80];
    truncate_copy(sbuf, sizeof(sbuf), g_caps.soc, 44);
    lv_obj_t *socv = mk_label(banner, sbuf, &pk_mono_12, SB_RED);
    lv_obj_set_pos(socv, 52, 50);
    lv_obj_set_width(socv, 450);
    lv_label_set_long_mode(socv, LV_LABEL_LONG_DOT);

    lv_obj_t *krn = mk_label(banner, "KRNL", &pk_mono_12, SB_ORANGE);
    lv_obj_set_pos(krn, 10, 68);
    lv_obj_t *krnv = mk_label(banner, g_caps.kernel, &pk_mono_12, SB_CYAN);
    lv_obj_set_pos(krnv, 52, 68);

    lv_obj_t *arch = mk_label(banner, "ARCH", &pk_mono_12, SB_ORANGE);
    lv_obj_set_pos(arch, 10, 86);
    char abuf[64];
    snprintf(abuf, sizeof(abuf), "%s // %s", g_caps.arch, g_caps.variant);
    lv_obj_t *archv = mk_label(banner, abuf, &pk_mono_12, SB_CYAN);
    lv_obj_set_pos(archv, 52, 86);

    g_home_counts = mk_label(banner, "PASS 0  //  FAIL 0  //  INFO 0", &pk_mono_12, SB_FAINT);
    lv_obj_set_pos(g_home_counts, 10, 108);
    lv_obj_set_style_text_letter_space(g_home_counts, 1, 0);

    lv_obj_t *sel = mk_label(g_home_scroll, "SELECT CAPABILITY ENTITY", &pk_mono_12, SB_FAINT);
    lv_obj_set_style_text_letter_space(sel, 2, 0);
    lv_obj_set_pos(sel, 12, 152);

    g_home_grid = mk_obj(g_home_scroll, 12, 172, 516, 10);
    lv_obj_set_height(g_home_grid, LV_SIZE_CONTENT);
    lv_obj_set_flex_flow(g_home_grid, LV_FLEX_FLOW_ROW_WRAP);
    lv_obj_set_flex_align(g_home_grid, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START);
    lv_obj_set_style_pad_row(g_home_grid, 10, 0);
    lv_obj_set_style_pad_column(g_home_grid, 12, 0);
    lv_obj_set_style_pad_all(g_home_grid, 0, 0);
    home_rebuild_cards();

    /* Footer dock */
    int fy = g_h - SB_FOOTER_H;
    lv_obj_t *bar = mk_obj(g_scr_home, 0, fy, g_w, SB_FOOTER_H);
    set_bg(bar, SB_PANEL_DARK, LV_OPA_COVER);
    lv_obj_t *rule = mk_obj(bar, 0, 0, g_w, 1);
    set_bg(rule, SB_ORANGE_DIM, LV_OPA_COVER);

    lv_obj_t *b1 = mk_button(bar, 8, 10, 168, 36, "RUN ALL", run_all_start_cb, NULL, SB_ORANGE);
    g_home_runall_lbl = lv_obj_get_child(b1, 0);

    mk_button(bar, 184, 10, 168, 36, "[ O ] SYSTEM", detail_sys_cb, NULL, SB_CYAN);
    mk_button(bar, 360, 10, 172, 36, "RESET", reset_cb, NULL, SB_ORANGE);
}

/* ------------------------------------------------------------------------- */
/* Detail screen                                                             */
/* ------------------------------------------------------------------------- */

static void detail_log_append(const char *text)
{
    if (!text || !*text) return;
    size_t n = strlen(text);
    if (g_detail_log_len + n >= sizeof(g_detail_log) - 1) {
        size_t drop = (g_detail_log_len + n) - (sizeof(g_detail_log) - 1);
        if (drop >= g_detail_log_len) {
            g_detail_log_len = 0;
        } else {
            memmove(g_detail_log, g_detail_log + drop, g_detail_log_len - drop);
            g_detail_log_len -= drop;
        }
        g_detail_log[g_detail_log_len] = '\0';
    }
    memcpy(g_detail_log + g_detail_log_len, text, n);
    g_detail_log_len += n;
    g_detail_log[g_detail_log_len] = '\0';

    if (g_detail_log_lbl) {
        lv_label_set_text(g_detail_log_lbl, g_detail_log);
        if (g_detail_log_scroll) {
            lv_obj_scroll_to_y(g_detail_log_scroll, LV_COORD_MAX, LV_ANIM_OFF);
        }
    }
}

static void detail_log_appendf(const char *fmt, ...)
{
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    detail_log_append(buf);
}

static void detail_update_result(void)
{
    if (g_detail_idx < 0 || g_detail_idx >= g_caps.n_caps) return;
    sb_cap_t *cap = &g_caps.caps[g_detail_idx];
    if (g_detail_result_lbl) {
        lv_label_set_text(g_detail_result_lbl, sb_result_name(cap->result));
        lv_obj_set_style_text_color(g_detail_result_lbl,
            lv_color_hex(sb_result_color(cap->result)), 0);
    }
    home_update_status();
}

static void run_probe_for(int idx)
{
    if (idx < 0 || idx >= g_caps.n_caps) return;
    sb_cap_t *cap = &g_caps.caps[idx];
    cap->result = SB_RESULT_RUNNING;
    detail_update_result();
    detail_log_appendf("\n$ probe %s // %s\n", cap->test, cap->id);

    sb_probe_t p;
    sb_probe_run(cap, &p);
    cap->result = p.result;
    cap->tested_ms = (uint32_t)now_ms();
    snprintf(cap->result_note, sizeof(cap->result_note), "probe");
    detail_log_append(p.text);
    detail_update_result();
}

static void run_probe_cb(lv_event_t *e)
{
    int idx = (int)(intptr_t)lv_event_get_user_data(e);
    run_probe_for(idx);
}

static void run_cmd_cb(lv_event_t *e)
{
    int idx = (int)(intptr_t)lv_event_get_user_data(e);
    if (idx < 0 || idx >= g_caps.n_caps) return;
    sb_cap_t *cap = &g_caps.caps[idx];
    if (!cap->test_cmd[0]) return;
    detail_log_appendf("\n$ %s\n", cap->test_cmd);
    job_start(idx);
    detail_update_result();
}

static void interactive_cb(lv_event_t *e)
{
    int idx = (int)(intptr_t)lv_event_get_user_data(e);
    if (idx < 0 || idx >= g_caps.n_caps) return;
    const char *test = g_caps.caps[idx].test;
    if (!strcasecmp(test, "display")) sb_validation_open_display_test();
    else if (!strcasecmp(test, "touch")) sb_validation_open_touch_test();
}

static void detail_back_cb(lv_event_t *e) { (void)e; sb_validation_open_home(); }
static void detail_sys_cb(lv_event_t *e) { (void)e; sb_validation_open_system(); }
static void home_cb(lv_event_t *e) { (void)e; sb_validation_open_home(); }

static void build_detail(int idx)
{
    sb_cap_t *cap = &g_caps.caps[idx];
    g_detail_idx = idx;
    g_detail_chrome.clock = NULL;
    g_detail_chrome.battery = NULL;
    g_detail_log_lbl = NULL;
    g_detail_log_scroll = NULL;
    g_detail_result_lbl = NULL;
    g_detail_log_len = 0;
    g_detail_log[0] = '\0';

    if (!g_scr_detail) g_scr_detail = lv_obj_create(NULL);
    lv_obj_clean(g_scr_detail);
    build_void(g_scr_detail);

    char mid[96];
    snprintf(mid, sizeof(mid), "// ENTITY // %s", cap->id);
    build_header(g_scr_detail, &g_detail_chrome, mid);

    lv_obj_t *head = mk_panel(g_scr_detail, 12, SB_HEADER_H + 10, 516, 164, SB_PANEL_DARK, SB_ORANGE);

    lv_obj_t *lab = mk_label(head, cap->label, &pk_mono_20, SB_TEXT);
    lv_obj_set_pos(lab, 12, 10);

    lv_obj_t *id = mk_label(head, cap->id, &pk_mono_12, SB_FAINT);
    lv_obj_set_pos(id, 12, 38);

    lv_obj_t *sum = mk_label(head, cap->summary, &pk_mono_12, SB_YELLOW);
    lv_obj_set_pos(sum, 12, 56);
    lv_obj_set_width(sum, 490);
    lv_label_set_long_mode(sum, LV_LABEL_LONG_WRAP);

    lv_obj_t *det = mk_label(head, cap->detail, &pk_mono_12, SB_DIM);
    lv_obj_set_pos(det, 12, 76);
    lv_obj_set_size(det, 490, 34);
    lv_label_set_long_mode(det, LV_LABEL_LONG_WRAP);

    lv_obj_t *decl = mk_label(head, "DECLARED", &pk_mono_12, SB_ORANGE);
    lv_obj_set_pos(decl, 12, 120);
    lv_obj_t *declv = mk_label(head, sb_status_name(cap->declared), &pk_mono_12,
                               sb_status_color(cap->declared));
    lv_obj_set_pos(declv, 92, 120);

    lv_obj_t *res = mk_label(head, "RESULT", &pk_mono_12, SB_ORANGE);
    lv_obj_set_pos(res, 260, 120);
    g_detail_result_lbl = mk_label(head, sb_result_name(cap->result), &pk_mono_12,
                                   sb_result_color(cap->result));
    lv_obj_set_pos(g_detail_result_lbl, 322, 120);

    lv_obj_t *test = mk_label(head, "TEST", &pk_mono_12, SB_ORANGE);
    lv_obj_set_pos(test, 12, 140);
    char tbuf[96];
    snprintf(tbuf, sizeof(tbuf), "%s // %s", cap->test, cap->test_label[0] ? cap->test_label : "AUTO");
    lv_obj_t *testv = mk_label(head, tbuf, &pk_mono_12, SB_CYAN);
    lv_obj_set_pos(testv, 60, 140);

    int info_h = 30 + (cap->n_info > 0 ? cap->n_info * 18 : 18);
    lv_obj_t *info = mk_panel(g_scr_detail, 12, SB_HEADER_H + 184, 516, info_h, SB_PANEL_DARK, SB_LINE);
    lv_obj_t *ih = mk_label(info, "TELEMETRY", &pk_mono_12, SB_YELLOW);
    lv_obj_set_style_text_letter_space(ih, 2, 0);
    lv_obj_set_pos(ih, 10, 6);
    if (cap->n_info == 0) {
        lv_obj_t *none = mk_label(info, "(no extra telemetry)", &pk_mono_12, SB_FAINT);
        lv_obj_set_pos(none, 10, 26);
    } else {
        for (int i = 0; i < cap->n_info; i++) {
            lv_obj_t *ln = mk_label(info, cap->info[i], &pk_mono_12, SB_DIM);
            lv_obj_set_pos(ln, 10, 26 + i * 18);
            lv_obj_set_width(ln, 496);
            lv_label_set_long_mode(ln, LV_LABEL_LONG_DOT);
        }
    }

    int ay = SB_HEADER_H + 184 + info_h + 12;
    mk_button(g_scr_detail, 12, ay, 160, 38, "[ > ] RUN PROBE",
              run_probe_cb, (void *)(intptr_t)idx, SB_ORANGE);
    if (cap->test_cmd[0]) {
        mk_button(g_scr_detail, 184, ay, 160, 38, "[ $ ] RUN CMD",
                  run_cmd_cb, (void *)(intptr_t)idx, SB_CYAN);
    } else {
        lv_obj_t *b = mk_obj(g_scr_detail, 184, ay, 160, 38);
        set_bg(b, SB_PANEL_DARK, LV_OPA_COVER);
        set_border(b, SB_LINE, 1, 3);
        lv_obj_t *l = mk_label(b, "[ $ ] RUN CMD", &pk_mono_12, SB_FAINT);
        lv_obj_align(l, LV_ALIGN_CENTER, 0, 0);
    }
    if (!strcasecmp(cap->test, "display") || !strcasecmp(cap->test, "touch")) {
        mk_button(g_scr_detail, 356, ay, 172, 38, "[ # ] INTERACTIVE",
                  interactive_cb, (void *)(intptr_t)idx, SB_ORANGE);
    } else {
        lv_obj_t *b = mk_obj(g_scr_detail, 356, ay, 172, 38);
        set_bg(b, SB_PANEL_DARK, LV_OPA_COVER);
        set_border(b, SB_LINE, 1, 3);
        lv_obj_t *l = mk_label(b, "[ # ] INTERACTIVE", &pk_mono_12, SB_FAINT);
        lv_obj_align(l, LV_ALIGN_CENTER, 0, 0);
    }

    int log_y = ay + 50;
    int log_h = g_h - SB_FOOTER_H - log_y - 10;
    lv_obj_t *logp = mk_panel(g_scr_detail, 12, log_y, 516, log_h, SB_BLACK, SB_LINE);
    lv_obj_set_style_bg_opa(logp, LV_OPA_COVER, 0);
    lv_obj_t *lh = mk_label(logp, "// TEST LOG", &pk_mono_12, SB_ORANGE);
    lv_obj_set_pos(lh, 10, 6);

    g_detail_log_scroll = mk_obj(logp, 8, 24, 500, log_h - 32);
    lv_obj_add_flag(g_detail_log_scroll, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(g_detail_log_scroll, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(g_detail_log_scroll, LV_SCROLLBAR_MODE_OFF);

    g_detail_log_lbl = mk_label(g_detail_log_scroll, g_detail_log, &pk_mono_12, SB_TEXT);
    lv_obj_set_width(g_detail_log_lbl, 488);
    lv_label_set_long_mode(g_detail_log_lbl, LV_LABEL_LONG_WRAP);

    build_footer_back(g_scr_detail, detail_back_cb, detail_sys_cb, home_cb);

    detail_log_appendf("== ENTITY // %s ==\n", cap->id);
    detail_log_appendf("declared: %s\n", sb_status_name(cap->declared));
    detail_log_appendf("test:     %s\n", cap->test);
    if (cap->tested_ms) detail_log_appendf("last:     %u ms\n", cap->tested_ms);
    detail_log_append("\n> READY. RUN PROBE OR INTERACTIVE TEST.\n");
}

/* ------------------------------------------------------------------------- */
/* System diagnostics                                                        */
/* ------------------------------------------------------------------------- */

static void build_system(void)
{
    g_system_chrome.clock = NULL;
    g_system_chrome.battery = NULL;
    if (!g_scr_system) g_scr_system = lv_obj_create(NULL);
    lv_obj_clean(g_scr_system);
    build_void(g_scr_system);
    build_header(g_scr_system, &g_system_chrome, "// SYS_DIAGNOSTICS");

    lv_obj_t *scroll = mk_obj(g_scr_system, 12, SB_HEADER_H + 10, 516, g_h - SB_HEADER_H - SB_FOOTER_H - 20);
    lv_obj_add_flag(scroll, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(scroll, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(scroll, LV_SCROLLBAR_MODE_OFF);
    lv_obj_t *panel = mk_panel(scroll, 0, 0, 516, 10, SB_BLACK, SB_LINE);
    lv_obj_set_height(panel, LV_SIZE_CONTENT);
    lv_obj_set_style_pad_all(panel, 10, 0);

    static char sysbuf[SB_PROBE_TEXT_MAX];
    sb_probe_system(sysbuf, sizeof(sysbuf));
    lv_obj_t *text = mk_label(panel, sysbuf, &pk_mono_12, SB_TEXT);
    lv_obj_set_width(text, 490);
    lv_label_set_long_mode(text, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_line_space(text, 2, 0);

    build_footer_back(g_scr_system, home_cb, (lv_event_cb_t)NULL, home_cb);
}

/* ------------------------------------------------------------------------- */
/* Interactive tests                                                         */
/* ------------------------------------------------------------------------- */

static lv_obj_t *g_disp_overlay;
static int g_disp_phase;
static lv_obj_t *g_disp_phase_lbl;
static lv_obj_t *g_disp_bars[7];

static void display_overlay_close(bool pass);
static void display_overlay_show(int phase);

static void display_exit_cb(lv_event_t *e)
{
    (void)e;
    display_overlay_close(false);
}

static void display_next_cb(lv_event_t *e)
{
    (void)e;
    g_disp_phase++;
    if (g_disp_phase >= 8) {
        display_overlay_close(true);
        return;
    }
    display_overlay_show(g_disp_phase);
}

static void display_overlay_show(int phase)
{
    g_disp_phase = phase;
    if (!g_disp_overlay) return;

    const uint32_t colors[7] = {
        0xE62E2E, 0x4ADE80, 0x5CE1E6, 0xFFFFFF, 0x000000, 0x808080, 0xD87D1E
    };

    for (int i = 0; i < 7; i++) {
        if (g_disp_bars[i]) lv_obj_add_flag(g_disp_bars[i], LV_OBJ_FLAG_HIDDEN);
    }
    lv_obj_set_style_bg_grad_dir(g_disp_overlay, LV_GRAD_DIR_NONE, 0);

    if (phase < 7) {
        lv_obj_set_style_bg_color(g_disp_overlay, lv_color_hex(colors[phase]), 0);
        lv_obj_set_style_bg_opa(g_disp_overlay, LV_OPA_COVER, 0);
    } else if (phase == 7) {
        lv_obj_set_style_bg_color(g_disp_overlay, lv_color_hex(0x000000), 0);
        lv_obj_set_style_bg_opa(g_disp_overlay, LV_OPA_COVER, 0);
        for (int i = 0; i < 7; i++) {
            if (g_disp_bars[i]) lv_obj_remove_flag(g_disp_bars[i], LV_OBJ_FLAG_HIDDEN);
        }
    }

    lv_obj_move_foreground(g_disp_overlay);

    static const char *names[8] = {
        "RGB RED", "RGB GREEN", "RGB CYAN", "WHITE", "BLACK", "GREY", "ORANGE", "COLOUR BARS"
    };
    if (g_disp_phase_lbl) {
        lv_label_set_text_fmt(g_disp_phase_lbl, "PHASE %d/8 // %s", phase + 1, names[phase & 7]);
    }
    lv_obj_invalidate(g_disp_overlay);
}

static void display_overlay_close(bool pass)
{
    if (g_disp_overlay) {
        lv_obj_delete(g_disp_overlay);
        g_disp_overlay = NULL;
    }
    for (int i = 0; i < 7; i++) g_disp_bars[i] = NULL;
    g_disp_phase_lbl = NULL;

    if (pass && g_detail_idx >= 0 && g_detail_idx < g_caps.n_caps) {
        g_caps.caps[g_detail_idx].result = SB_RESULT_PASS;
        g_caps.caps[g_detail_idx].tested_ms = (uint32_t)now_ms();
        snprintf(g_caps.caps[g_detail_idx].result_note, sizeof(g_caps.caps[g_detail_idx].result_note),
                 "display cycle complete");
    }
    home_update_status();
    detail_update_result();
}

void sb_validation_open_display_test(void)
{
    if (g_disp_overlay) return;
    if (g_detail_idx < 0 || g_detail_idx >= g_caps.n_caps) return;

    g_disp_overlay = mk_obj(lv_layer_top(), 0, 0, g_w, g_h);
    lv_obj_add_flag(g_disp_overlay, LV_OBJ_FLAG_CLICKABLE);
    set_bg(g_disp_overlay, 0xE62E2E, LV_OPA_COVER);
    lv_obj_add_event_cb(g_disp_overlay, display_next_cb, LV_EVENT_CLICKED, NULL);

    for (int i = 0; i < 7; i++) {
        lv_obj_t *bar = mk_obj(g_disp_overlay, i * (g_w / 7), 0, g_w / 7 + 1, g_h);
        const uint32_t bars[7] = {
            0xFFFFFF, 0xE5C158, 0x5CE1E6, 0x4ADE80, 0xE62E2E, 0xD87D1E, 0x3030E6
        };
        set_bg(bar, bars[i], LV_OPA_COVER);
        lv_obj_add_flag(bar, LV_OBJ_FLAG_HIDDEN);
        lv_obj_remove_flag(bar, LV_OBJ_FLAG_CLICKABLE);
        g_disp_bars[i] = bar;
    }

    lv_obj_t *head = mk_obj(g_disp_overlay, 0, 0, g_w, 48);
    set_bg(head, SB_BLACK, LV_OPA_70);
    lv_obj_t *hl = mk_label(head, "PANEL TEST // 1080x2280 // TAP TO CYCLE", &pk_mono_12, SB_TEXT);
    lv_obj_set_pos(hl, 12, 16);
    lv_obj_t *x = mk_button(head, g_w - 62, 8, 52, 32, "[X]", display_exit_cb, NULL, SB_ORANGE);
    (void)x;

    lv_obj_t *foot = mk_obj(g_disp_overlay, 0, g_h - 64, g_w, 64);
    set_bg(foot, SB_BLACK, LV_OPA_70);
    g_disp_phase_lbl = mk_label(foot, "PHASE 1/8 // RGB RED", &pk_mono_14, SB_TEXT);
    lv_obj_set_pos(g_disp_phase_lbl, 12, 10);
    lv_obj_t *hint = mk_label(foot, "look for dead pixels / banding / tint", &pk_mono_12, SB_DIM);
    lv_obj_set_pos(hint, 12, 36);

    display_overlay_show(0);
}

void sb_validation_display_phase(int phase)
{
    if (phase < 0) phase = 0;
    if (phase > 7) phase = 7;
    display_overlay_show(phase);
}

static lv_obj_t *g_touch_overlay;
static lv_point_t g_touch_pts[SB_TOUCH_MAX];
static int g_touch_n;
static bool g_touch_seen[SB_TOUCH_ROWS][SB_TOUCH_COLS];
static int g_touch_coverage;
static lv_obj_t *g_touch_cov_lbl;
static bool g_touch_pass;

static void touch_reset(void)
{
    g_touch_n = 0;
    g_touch_coverage = 0;
    g_touch_pass = false;
    memset(g_touch_seen, 0, sizeof(g_touch_seen));
    if (g_touch_cov_lbl) {
        lv_label_set_text(g_touch_cov_lbl, "COVERAGE 0% // TARGET 75%");
        lv_obj_set_style_text_color(g_touch_cov_lbl, lv_color_hex(SB_YELLOW), 0);
    }
    if (g_touch_overlay) lv_obj_invalidate(g_touch_overlay);
}

static void touch_mark(lv_point_t p)
{
    if (p.x < 0 || p.y < 0 || p.x >= g_w || p.y >= g_h) return;
    int c = (p.x * SB_TOUCH_COLS) / g_w;
    int r = (p.y * SB_TOUCH_ROWS) / g_h;
    if (c < 0) c = 0;
    if (c >= SB_TOUCH_COLS) c = SB_TOUCH_COLS - 1;
    if (r < 0) r = 0;
    if (r >= SB_TOUCH_ROWS) r = SB_TOUCH_ROWS - 1;
    if (!g_touch_seen[r][c]) {
        g_touch_seen[r][c] = true;
        g_touch_coverage++;
        if (g_touch_cov_lbl) {
            int pct = (g_touch_coverage * 100) / (SB_TOUCH_COLS * SB_TOUCH_ROWS);
            lv_label_set_text_fmt(g_touch_cov_lbl, "COVERAGE %d%% // TARGET 75%%", pct);
            if (pct >= 75) {
                lv_obj_set_style_text_color(g_touch_cov_lbl, lv_color_hex(SB_GREEN), 0);
                if (!g_touch_pass && g_detail_idx >= 0) {
                    g_touch_pass = true;
                    g_caps.caps[g_detail_idx].result = SB_RESULT_PASS;
                    g_caps.caps[g_detail_idx].tested_ms = (uint32_t)now_ms();
                    snprintf(g_caps.caps[g_detail_idx].result_note,
                             sizeof(g_caps.caps[g_detail_idx].result_note), "touch coverage >= 75%%");
                    home_update_status();
                    detail_update_result();
                }
            }
        }
    }
    if (g_touch_n < SB_TOUCH_MAX) {
        if (g_touch_n == 0 ||
            abs((int)p.x - (int)g_touch_pts[g_touch_n - 1].x) +
            abs((int)p.y - (int)g_touch_pts[g_touch_n - 1].y) > 2) {
            g_touch_pts[g_touch_n++] = p;
        }
    }
    if (g_touch_overlay) lv_obj_invalidate(g_touch_overlay);
}

static void touch_draw_cb(lv_event_t *e)
{
    lv_layer_t *l = lv_event_get_layer(e);
    lv_obj_t *obj = lv_event_get_target_obj(e);
    lv_area_t a;
    lv_obj_get_coords(obj, &a);

    for (int r = 0; r < SB_TOUCH_ROWS; r++) {
        for (int c = 0; c < SB_TOUCH_COLS; c++) {
            if (!g_touch_seen[r][c]) continue;
            int x1 = a.x1 + (c * g_w) / SB_TOUCH_COLS;
            int y1 = a.y1 + (r * g_h) / SB_TOUCH_ROWS;
            int x2 = a.x1 + ((c + 1) * g_w) / SB_TOUCH_COLS;
            int y2 = a.y1 + ((r + 1) * g_h) / SB_TOUCH_ROWS;
            dr(l, x1, y1, x2, y2, 0x123A22, SB_GREEN_DARK, 1, 0);
        }
    }

    for (int c = 0; c <= SB_TOUCH_COLS; c++) {
        int x = a.x1 + (c * g_w) / SB_TOUCH_COLS;
        lv_draw_line_dsc_t d;
        lv_draw_line_dsc_init(&d);
        d.color = lv_color_hex(SB_LINE);
        d.width = 1;
        d.opa = LV_OPA_COVER;
        d.p1.x = x;
        d.p1.y = a.y1;
        d.p2.x = x;
        d.p2.y = a.y2;
        lv_draw_line(l, &d);
    }
    for (int r = 0; r <= SB_TOUCH_ROWS; r++) {
        int y = a.y1 + (r * g_h) / SB_TOUCH_ROWS;
        lv_draw_line_dsc_t d;
        lv_draw_line_dsc_init(&d);
        d.color = lv_color_hex(SB_LINE);
        d.width = 1;
        d.opa = LV_OPA_COVER;
        d.p1.x = a.x1;
        d.p1.y = y;
        d.p2.x = a.x2;
        d.p2.y = y;
        lv_draw_line(l, &d);
    }

    for (int i = 1; i < g_touch_n; i++) {
        dl(l, g_touch_pts[i - 1].x, g_touch_pts[i - 1].y,
           g_touch_pts[i].x, g_touch_pts[i].y, SB_CYAN, 3);
    }
    for (int i = 0; i < g_touch_n; i += 3) {
        dr(l, g_touch_pts[i].x - 2, g_touch_pts[i].y - 2,
           g_touch_pts[i].x + 2, g_touch_pts[i].y + 2, SB_CYAN, 0, 0, 2);
    }
}

static void touch_exit_cb(lv_event_t *e)
{
    (void)e;
    if (g_touch_overlay) {
        lv_obj_delete(g_touch_overlay);
        g_touch_overlay = NULL;
    }
    g_touch_cov_lbl = NULL;
    home_update_status();
    detail_update_result();
}

static void touch_reset_cb(lv_event_t *e)
{
    (void)e;
    touch_reset();
}

void sb_validation_open_touch_test(void)
{
    if (g_touch_overlay) return;
    if (g_detail_idx < 0 || g_detail_idx >= g_caps.n_caps) return;

    g_touch_overlay = mk_obj(lv_layer_top(), 0, 0, g_w, g_h);
    set_bg(g_touch_overlay, 0x070709, LV_OPA_COVER);
    lv_obj_add_flag(g_touch_overlay, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(g_touch_overlay, touch_draw_cb, LV_EVENT_DRAW_MAIN, NULL);

    lv_obj_t *head = mk_obj(g_touch_overlay, 0, 0, g_w, 48);
    set_bg(head, SB_BLACK, LV_OPA_70);
    lv_obj_t *hl = mk_label(head, "TOUCH TRACE // GOODIX GT917D // DRAW THE GRID", &pk_mono_12, SB_YELLOW);
    lv_obj_set_pos(hl, 12, 16);
    mk_button(head, g_w - 62, 8, 52, 32, "[X]", touch_exit_cb, NULL, SB_ORANGE);

    lv_obj_t *foot = mk_obj(g_touch_overlay, 0, g_h - 64, g_w, 64);
    set_bg(foot, SB_BLACK, LV_OPA_70);
    g_touch_cov_lbl = mk_label(foot, "COVERAGE 0% // TARGET 75%", &pk_mono_14, SB_YELLOW);
    lv_obj_set_pos(g_touch_cov_lbl, 12, 10);
    lv_obj_t *hint = mk_label(foot, "drag a finger over every cell", &pk_mono_12, SB_DIM);
    lv_obj_set_pos(hint, 12, 36);
    mk_button(foot, g_w - 120, 14, 108, 36, "[ RESET ]", touch_reset_cb, NULL, SB_ORANGE);

    touch_reset();
}

/* Simulated touch path for layout screenshots: a serpentine sweep that marks
 * every grid cell, the same shape a finger drag produces on the panel. */
void sb_validation_touch_script(void)
{
    if (!g_touch_overlay) return;
    const int cell_w = g_w / SB_TOUCH_COLS;
    const int cell_h = g_h / SB_TOUCH_ROWS;
    for (int r = 0; r < SB_TOUCH_ROWS; r++) {
        for (int i = 0; i < SB_TOUCH_COLS; i++) {
            int c = (r & 1) ? (SB_TOUCH_COLS - 1 - i) : i;
            lv_point_t p = {
                .x = c * cell_w + cell_w / 2,
                .y = r * cell_h + cell_h / 2,
            };
            touch_mark(p);
        }
    }
}

/* ------------------------------------------------------------------------- */
/* Navigation                                                                */
/* ------------------------------------------------------------------------- */

void sb_validation_open_home(void)
{
    home_rebuild_cards();
    home_update_status();
    lv_screen_load(g_scr_home);
}

void sb_validation_open_cap(int index)
{
    if (index < 0 || index >= g_caps.n_caps) return;
    build_detail(index);
    lv_screen_load(g_scr_detail);
}

void sb_validation_open_system(void)
{
    build_system();
    lv_screen_load(g_scr_system);
}

/* ------------------------------------------------------------------------- */
/* Status bar / run-all / startup                                            */
/* ------------------------------------------------------------------------- */

static bool read_one_line(const char *path, char *out, size_t outsz)
{
    FILE *f = fopen(path, "r");
    if (!f) return false;
    bool ok = fgets(out, (int)outsz, f) != NULL;
    fclose(f);
    if (ok) out[strcspn(out, "\r\n")] = '\0';
    return ok;
}

static void read_battery(char *out, size_t outsz)
{
    char buf[32];

    const char *fixed[] = {
        "/sys/class/power_supply/battery/capacity",
        "/sys/class/power_supply/bms/capacity",
        "/sys/class/power_supply/BAT0/capacity",
        NULL
    };
    for (int i = 0; fixed[i]; i++) {
        if (read_one_line(fixed[i], buf, sizeof(buf))) {
            snprintf(out, outsz, "%s%%", buf);
            return;
        }
    }

    glob_t g;
    if (glob("/sys/class/power_supply/*/capacity", 0, NULL, &g) == 0) {
        for (size_t i = 0; i < g.gl_pathc; i++) {
            if (read_one_line(g.gl_pathv[i], buf, sizeof(buf))) {
                globfree(&g);
                snprintf(out, outsz, "%s%%", buf);
                return;
            }
        }
        globfree(&g);
    }
    snprintf(out, outsz, "--");
}

static void update_status_bar(void)
{
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    char clock[16];
    snprintf(clock, sizeof(clock), "%02d:%02d", tm.tm_hour, tm.tm_min);

    char batt[16];
    read_battery(batt, sizeof(batt));

    chrome_t *all[3] = { &g_home_chrome, &g_detail_chrome, &g_system_chrome };
    for (int i = 0; i < 3; i++) {
        if (all[i]->clock) lv_label_set_text(all[i]->clock, clock);
        if (all[i]->battery) {
            lv_label_set_text(all[i]->battery, batt);
            uint32_t c = SB_TEXT;
            int pct = atoi(batt);
            if (strstr(batt, "%") && pct <= 15) c = SB_RED;
            lv_obj_set_style_text_color(all[i]->battery, lv_color_hex(c), 0);
        }
    }
}

static bool g_run_all;
static int g_run_idx;
static uint64_t g_run_next_ms;

static void run_all_start_cb(lv_event_t *e)
{
    (void)e;
    if (g_run_all) return;
    g_run_all = true;
    g_run_idx = 0;
    g_run_next_ms = now_ms();
    home_update_status();
}

static void run_all_step(void)
{
    if (!g_run_all) return;
    if (g_job.running) return;
    if (g_run_idx >= g_caps.n_caps) {
        g_run_all = false;
        home_update_status();
        return;
    }
    uint64_t now = now_ms();
    if (now < g_run_next_ms) return;

    int idx = g_run_idx++;
    sb_cap_t *cap = &g_caps.caps[idx];
    if (cap->test_cmd[0]) {
        job_start(idx);
    } else {
        if (idx == g_detail_idx) detail_log_appendf("\n$ auto-probe %s\n", cap->test);
        sb_probe_t p;
        sb_probe_run(cap, &p);
        cap->result = p.result;
        cap->tested_ms = (uint32_t)now_ms();
        snprintf(cap->result_note, sizeof(cap->result_note), "run-all probe");
        if (idx == g_detail_idx) detail_log_append(p.text);
    }
    g_run_next_ms = now + 180;
    home_update_status();
    detail_update_result();
}

static void reset_cb(lv_event_t *e)
{
    (void)e;
    g_run_all = false;
    for (int i = 0; i < g_caps.n_caps; i++) {
        g_caps.caps[i].result = SB_RESULT_UNTESTED;
        g_caps.caps[i].tested_ms = 0;
        g_caps.caps[i].result_note[0] = '\0';
    }
    home_rebuild_cards();
    home_update_status();
    detail_update_result();
}

void sb_validation_start(const char *caps_path)
{
    if (g_started) return;
    g_started = true;

    lv_display_t *disp = lv_display_get_default();
    if (disp) {
        g_w = lv_display_get_horizontal_resolution(disp);
        g_h = lv_display_get_vertical_resolution(disp);
    }

    char path[256];
    if (!caps_path) caps_path = sb_caps_default_path(path, sizeof(path));
    sb_caps_load(&g_caps, caps_path);

    build_home();
    home_update_status();
    update_status_bar();
    lv_screen_load(g_scr_home);
}

void sb_validation_tick(void)
{
    if (!g_started) return;
    uint64_t now = now_ms();
    if (now - g_last_status_ms >= 250u) {
        g_last_status_ms = now;
        update_status_bar();
    }

    job_poll();
    run_all_step();

    if (g_touch_overlay) {
        lv_indev_t *indev = lv_indev_active();
        if (indev && lv_indev_get_state(indev) == LV_INDEV_STATE_PRESSED) {
            lv_point_t p;
            lv_indev_get_point(indev, &p);
            touch_mark(p);
        }
    }
}

void sb_validation_summary(char *buf, unsigned bufsz)
{
    if (!buf || bufsz == 0) return;
    int pass = 0, fail = 0, info = 0;
    for (int i = 0; i < g_caps.n_caps; i++) {
        if (g_caps.caps[i].result == SB_RESULT_PASS) pass++;
        else if (g_caps.caps[i].result == SB_RESULT_FAIL) fail++;
        else if (g_caps.caps[i].result == SB_RESULT_INFO) info++;
    }
    snprintf(buf, bufsz, "%s [%s] caps=%d pass=%d fail=%d info=%d path=%s",
             g_caps.name, g_caps.codename, g_caps.n_caps, pass, fail, info, g_caps.path);
}
