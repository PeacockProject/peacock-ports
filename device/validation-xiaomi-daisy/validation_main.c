/*
 * Peacock hardware validation image entry point.
 *
 * Two backends share the same validation UI:
 *   - device: /dev/fb0 through prp_fbdev + evdev touch (static aarch64 build)
 *   - simulator: LVGL's in-tree SDL window (host build, screenshots)
 *
 * The binary is installed as /usr/bin/prp-gui so PRP's initramfs session
 * launcher (start_overlay_gui) starts it exactly like the recovery UI, but it
 * never runs PRP code paths: the package is a standalone validation image.
 *
 * CLI matches the PRP GUI launcher, plus simulator helpers:
 *   --config /etc/prp-gui.conf   device config (FBDEV/INPUT/SCALE)
 *   --caps PATH                  capabilities.toml override
 *   --view home|cap|system|display|touch
 *   --index N                    capability index for --view cap
 *   --phase N                    display colour phase 0..7
 *   --shot PATH.ppm              write one screenshot and exit (LV_USE_SNAPSHOT)
 *   --frames N                   render N frames then exit when shooting
 *   --touch-script               simulate a finger sweep in the touch test
 *   --list                       print the capability map and exit
 *   --fb PATH                    framebuffer override
 *   --scale PCT                  logical scale override (default from config/200)
 */

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>
#include <unistd.h>

#define LV_CONF_INCLUDE_SIMPLE 1
#include "lvgl/lvgl.h"

#ifdef SB_SIMULATOR
#include "lvgl/drivers/sdl/lv_sdl_mouse.h"
#include "lvgl/drivers/sdl/lv_sdl_window.h"
#else
#include <linux/input.h>
#include <sys/ioctl.h>
#include <sys/stat.h>

#include "lvgl/drivers/indev/lv_evdev.h"
#include "prp_fbdev.h"
#endif

#include "capabilities.h"
#include "validation_ui.h"

#ifdef SB_SIMULATOR
#define SB_DEFAULT_W 540
#define SB_DEFAULT_H 1140
#endif

typedef enum {
    VIEW_KEEP = 0,
    VIEW_HOME,
    VIEW_CAP,
    VIEW_SYSTEM,
    VIEW_DISPLAY,
    VIEW_TOUCH
} sb_view_t;

typedef struct {
    const char *config;
    const char *caps;
    sb_view_t view;
    int index;
    int phase;
    const char *shot;
    int frames;
    bool touch_script;
    bool list;
    const char *fb;
    int scale_pct;
    bool no_touch;
} sb_opts_t;

static volatile sig_atomic_t g_stop;

static void on_signal(int sig)
{
    (void)sig;
    g_stop = 1;
}

static uint64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static uint32_t tick_cb(void)
{
    return (uint32_t)now_ms();
}

static void msleep(unsigned ms)
{
    struct timespec ts = { .tv_sec = ms / 1000u, .tv_nsec = (long)(ms % 1000u) * 1000000L };
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) { }
}

static void usage(FILE *out)
{
    fprintf(out,
        "usage: prp-validation [options]\n"
        "  --config PATH     device config (FBDEV/INPUT/SCALE)\n"
        "  --caps PATH       capabilities.toml override\n"
        "  --view VIEW       home|cap|system|display|touch\n"
        "  --index N         capability index for --view cap\n"
        "  --phase N         display colour phase 0..7\n"
        "  --shot PATH.ppm   write one screenshot and exit\n"
        "  --frames N        frames to render before the shot\n"
        "  --touch-script    simulate touch input in the touch test\n"
        "  --list            print the capability map and exit\n"
        "  --fb PATH         framebuffer device (default /dev/fb0)\n"
        "  --scale PCT       logical scale percentage (default 200)\n"
        "  --no-touch        do not attach evdev touch\n");
}

static bool parse_args(int argc, char **argv, sb_opts_t *o)
{
    memset(o, 0, sizeof(*o));
    o->index = -1;
    o->phase = 0;
    o->frames = -1;

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        const char *v = (i + 1 < argc) ? argv[i + 1] : NULL;

        if (!strcmp(a, "--help") || !strcmp(a, "-h")) {
            usage(stdout);
            exit(0);
        } else if (!strcmp(a, "--config") && v) {
            o->config = v;
            i++;
        } else if (!strcmp(a, "--caps") && v) {
            o->caps = v;
            i++;
        } else if (!strcmp(a, "--view") && v) {
            if (!strcmp(v, "home")) o->view = VIEW_HOME;
            else if (!strcmp(v, "cap")) o->view = VIEW_CAP;
            else if (!strcmp(v, "system")) o->view = VIEW_SYSTEM;
            else if (!strcmp(v, "display")) o->view = VIEW_DISPLAY;
            else if (!strcmp(v, "touch")) o->view = VIEW_TOUCH;
            else {
                fprintf(stderr, "validation: unknown view '%s'\n", v);
                return false;
            }
            i++;
        } else if (!strcmp(a, "--index") && v) {
            o->index = atoi(v);
            i++;
        } else if (!strcmp(a, "--phase") && v) {
            o->phase = atoi(v);
            i++;
        } else if (!strcmp(a, "--shot") && v) {
            o->shot = v;
            i++;
        } else if (!strcmp(a, "--frames") && v) {
            o->frames = atoi(v);
            i++;
        } else if (!strcmp(a, "--touch-script")) {
            o->touch_script = true;
        } else if (!strcmp(a, "--list")) {
            o->list = true;
        } else if (!strcmp(a, "--fb") && v) {
            o->fb = v;
            i++;
        } else if (!strcmp(a, "--scale") && v) {
            o->scale_pct = atoi(v);
            i++;
        } else if (!strcmp(a, "--no-touch")) {
            o->no_touch = true;
        } else {
            fprintf(stderr, "validation: unknown option '%s'\n", a);
            return false;
        }
    }
    return true;
}

/* ------------------------------------------------------------------------- */
/* Device config                                                             */
/* ------------------------------------------------------------------------- */

typedef struct {
    char fbdev[128];
    char input[128];
    int scale_pct;
} dev_cfg_t;

static void cfg_defaults(dev_cfg_t *c)
{
    memset(c, 0, sizeof(*c));
    snprintf(c->fbdev, sizeof(c->fbdev), "/dev/fb0");
    c->scale_pct = 200;
}

static void trim(char *s)
{
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ' || s[n - 1] == '\t')) {
        s[--n] = '\0';
    }
    char *p = s;
    while (*p == ' ' || *p == '\t') p++;
    if (p != s) memmove(s, p, strlen(p) + 1);
}

static void read_dev_config(const char *path, dev_cfg_t *c)
{
    if (!path) return;
    FILE *f = fopen(path, "r");
    if (!f) return;

    char line[256];
    while (fgets(line, sizeof(line), f)) {
        trim(line);
        if (!line[0] || line[0] == '#') continue;
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = '\0';
        char *k = line;
        char *v = eq + 1;
        trim(k);
        trim(v);

        if (!strcasecmp(k, "FBDEV")) {
            snprintf(c->fbdev, sizeof(c->fbdev), "%s", v);
        } else if (!strcasecmp(k, "INPUT") || !strcasecmp(k, "EVDEV")) {
            snprintf(c->input, sizeof(c->input), "%s", v);
        } else if (!strcasecmp(k, "SCALE") || !strcasecmp(k, "SCALE_PCT")) {
            int pct = atoi(v);
            if (pct >= 50 && pct <= 400) c->scale_pct = pct;
        }
    }
    fclose(f);
}

/* ------------------------------------------------------------------------- */
/* Capability lookup (the UI keeps its own loaded copy)                      */
/* ------------------------------------------------------------------------- */

static int find_test_cap(sb_caps_t *caps, const char *test)
{
    for (int i = 0; i < caps->n_caps; i++) {
        if (!strcasecmp(caps->caps[i].test, test)) return i;
    }
    return -1;
}

static void print_cap_list(sb_caps_t *caps)
{
    printf("%s [%s] // %s // schema caps=%d path=%s\n",
           caps->name, caps->codename, caps->soc, caps->n_caps, caps->path);
    for (int i = 0; i < caps->n_caps; i++) {
        sb_cap_t *c = &caps->caps[i];
        printf("%2d  %-18s %-10s test=%-8s %s\n",
               i, c->id, sb_status_name(c->declared), c->test, c->summary);
    }
    if (caps->error[0]) printf("load error: %s\n", caps->error);
}

/* ------------------------------------------------------------------------- */
/* Screenshot                                                                */
/* ------------------------------------------------------------------------- */

#if LV_USE_SNAPSHOT
static int write_ppm(const char *path, lv_draw_buf_t *db)
{
    if (!path || !db || !db->data) return -1;
    uint32_t w = db->header.w;
    uint32_t h = db->header.h;
    uint32_t stride = db->header.stride;

    FILE *f = fopen(path, "wb");
    if (!f) {
        fprintf(stderr, "validation: cannot write %s: %s\n", path, strerror(errno));
        return -1;
    }
    fprintf(f, "P6\n%u %u\n255\n", w, h);
    /* LVGL's LV_COLOR_FORMAT_RGB888 is stored in lv_color_t byte order
     * (blue, green, red). PPM wants red, green, blue. */
    uint8_t *line = malloc((size_t)w * 3);
    if (!line) {
        fclose(f);
        return -1;
    }
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *src = db->data + (size_t)y * stride;
        for (uint32_t x = 0; x < w; x++) {
            line[x * 3 + 0] = src[x * 3 + 2];
            line[x * 3 + 1] = src[x * 3 + 1];
            line[x * 3 + 2] = src[x * 3 + 0];
        }
        if (fwrite(line, 1, (size_t)w * 3, f) != (size_t)w * 3) {
            free(line);
            fclose(f);
            return -1;
        }
    }
    free(line);
    fclose(f);
    fprintf(stderr, "validation: wrote %s (%ux%u)\n", path, w, h);
    return 0;
}

static int take_shot(const char *path, sb_view_t view)
{
    lv_obj_t *target = lv_screen_active();
    if (view == VIEW_DISPLAY || view == VIEW_TOUCH) target = lv_layer_top();
    if (!target) return -1;

    lv_draw_buf_t *snap = lv_snapshot_take(target, LV_COLOR_FORMAT_RGB888);
    if (!snap) {
        fprintf(stderr, "validation: snapshot failed\n");
        return -1;
    }
    int rc = write_ppm(path, snap);
    lv_draw_buf_destroy(snap);
    return rc;
}
#else
static int take_shot(const char *path, sb_view_t view)
{
    (void)path;
    (void)view;
    fprintf(stderr, "validation: --shot requires a build with LV_USE_SNAPSHOT\n");
    return -1;
}
#endif

/* ------------------------------------------------------------------------- */
/* View routing                                                              */
/* ------------------------------------------------------------------------- */

static void apply_view(sb_opts_t *o, sb_caps_t *caps)
{
    switch (o->view) {
        case VIEW_CAP:
            sb_validation_open_cap(o->index >= 0 ? o->index : 0);
            break;
        case VIEW_SYSTEM:
            sb_validation_open_system();
            break;
        case VIEW_DISPLAY: {
            int idx = find_test_cap(caps, "display");
            if (idx >= 0) {
                sb_validation_open_cap(idx);
                sb_validation_open_display_test();
                sb_validation_display_phase(o->phase);
            }
            break;
        }
        case VIEW_TOUCH: {
            int idx = find_test_cap(caps, "touch");
            if (idx >= 0) {
                sb_validation_open_cap(idx);
                sb_validation_open_touch_test();
                if (o->touch_script) sb_validation_touch_script();
            }
            break;
        }
        case VIEW_HOME:
        case VIEW_KEEP:
        default:
            break;
    }
}

/* ------------------------------------------------------------------------- */
/* Device backend                                                            */
/* ------------------------------------------------------------------------- */

#ifndef SB_SIMULATOR

static int bit_is_set(const unsigned long *bits, int bit)
{
    return (bits[bit / (int)(8 * sizeof(unsigned long))] >>
            (bit % (int)(8 * sizeof(unsigned long)))) & 1UL;
}

static bool pick_touch_event(char *out, size_t outsz)
{
    char best[64] = {0};
    int best_score = -9999;

    for (int i = 0; i < 32; i++) {
        char path[64];
        struct stat st;
        snprintf(path, sizeof(path), "/dev/input/event%d", i);
        if (stat(path, &st) != 0) continue;

        int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) continue;

        unsigned long ev_bits[(EV_MAX + 8 * sizeof(unsigned long)) / (8 * sizeof(unsigned long))];
        unsigned long abs_bits[(ABS_MAX + 8 * sizeof(unsigned long)) / (8 * sizeof(unsigned long))];
        unsigned long key_bits[(KEY_MAX + 8 * sizeof(unsigned long)) / (8 * sizeof(unsigned long))];
        memset(ev_bits, 0, sizeof(ev_bits));
        memset(abs_bits, 0, sizeof(abs_bits));
        memset(key_bits, 0, sizeof(key_bits));

        if (ioctl(fd, EVIOCGBIT(0, sizeof(ev_bits)), ev_bits) < 0 || !bit_is_set(ev_bits, EV_ABS)) {
            close(fd);
            continue;
        }
        if (ioctl(fd, EVIOCGBIT(EV_ABS, sizeof(abs_bits)), abs_bits) < 0) {
            close(fd);
            continue;
        }

        bool abs_xy = bit_is_set(abs_bits, ABS_X) && bit_is_set(abs_bits, ABS_Y);
        bool mt_xy = bit_is_set(abs_bits, ABS_MT_POSITION_X) && bit_is_set(abs_bits, ABS_MT_POSITION_Y);
        if (!abs_xy && !mt_xy) {
            close(fd);
            continue;
        }

        bool btn_touch = false;
        if (bit_is_set(ev_bits, EV_KEY) && ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(key_bits)), key_bits) >= 0) {
            btn_touch = bit_is_set(key_bits, BTN_TOUCH);
        }

        char name[256] = {0};
        (void)ioctl(fd, EVIOCGNAME(sizeof(name)), name);
        close(fd);

        int score = (btn_touch ? 4 : 0) + (mt_xy ? 3 : 0) + (abs_xy ? 2 : 0);
        if (strcasestr(name, "touch") || strcasestr(name, "goodix") ||
            strcasestr(name, "synaptics") || strcasestr(name, "gt9")) {
            score += 6;
        }
        if (strcasestr(name, "gpio-keys") || strcasestr(name, "power") ||
            strcasestr(name, "key") || strcasestr(name, "jack")) {
            score -= 8;
        }

        fprintf(stderr, "validation: touch cand %s name='%s' score=%d\n",
                path, name[0] ? name : "unknown", score);
        if (score > best_score) {
            best_score = score;
            snprintf(best, sizeof(best), "%s", path);
        }
    }

    if (best[0] && best_score > 0) {
        snprintf(out, outsz, "%s", best);
        return true;
    }
    return false;
}

static int run_device(sb_opts_t *o, sb_caps_t *caps)
{
    dev_cfg_t cfg;
    cfg_defaults(&cfg);
    read_dev_config(o->config, &cfg);
    if (o->scale_pct > 0) cfg.scale_pct = o->scale_pct;
    if (o->fb) snprintf(cfg.fbdev, sizeof(cfg.fbdev), "%s", o->fb);

    int factor = cfg.scale_pct / 100;
    if (factor < 1) factor = 1;
    if (factor > 4) factor = 4;

    lv_init();
    lv_tick_set_cb(tick_cb);

    prp_fbdev_t fb;
    if (!prp_fbdev_init(&fb, cfg.fbdev)) {
        fprintf(stderr, "validation: fbdev init failed (%s)\n", cfg.fbdev);
        return 1;
    }

    unsigned panel_w = fb.width;
    unsigned panel_h = fb.height;
    if (factor > 1) prp_fbdev_set_scale(factor);
    prp_fbdev_clear(&fb, 0x0000);

    int32_t w = (int32_t)(panel_w / (unsigned)factor);
    int32_t h = (int32_t)(panel_h / (unsigned)factor);

    const uint32_t buf_lines = 64;
    size_t buf_px = (size_t)w * buf_lines;
    lv_color16_t *buf1 = malloc(buf_px * sizeof(lv_color16_t));
    lv_color16_t *buf2 = malloc(buf_px * sizeof(lv_color16_t));
    if (!buf1 || !buf2) {
        fprintf(stderr, "validation: out of memory for draw buffers\n");
        return 1;
    }

    lv_display_t *disp = lv_display_create(w, h);
    if (!disp) {
        fprintf(stderr, "validation: display create failed\n");
        return 1;
    }
    lv_display_set_flush_cb(disp, prp_fbdev_flush);
    lv_display_set_buffers(disp, buf1, buf2,
                           (uint32_t)(buf_px * sizeof(lv_color16_t)),
                           LV_DISPLAY_RENDER_MODE_PARTIAL);

    char ev_path[128] = {0};
    bool ev_ok = false;
    if (!o->no_touch) {
        if (cfg.input[0]) snprintf(ev_path, sizeof(ev_path), "%s", cfg.input);
        for (int i = 0; i < 30; i++) {
            if (!ev_path[0] && !pick_touch_event(ev_path, sizeof(ev_path))) {
                msleep(100);
                continue;
            }
            lv_indev_t *indev = lv_evdev_create(LV_INDEV_TYPE_POINTER, ev_path);
            if (!indev) {
                snprintf(ev_path, sizeof(ev_path), "%s", cfg.input);
                msleep(100);
                continue;
            }
            lv_indev_set_display(indev, disp);
            lv_evdev_set_calibration(indev, 0, 0, (int)panel_w - 1, (int)panel_h - 1);
            ev_ok = true;
            break;
        }
    }
    fprintf(stderr, "validation: logical %dx%d factor=%d panel=%ux%u fb=%s touch=%s\n",
            (int)w, (int)h, factor, panel_w, panel_h, cfg.fbdev,
            ev_ok ? ev_path : "none");

    sb_validation_start(o->caps);
    char sum[512];
    sb_validation_summary(sum, sizeof(sum));
    fprintf(stderr, "validation: %s\n", sum);

    apply_view(o, caps);

    int frames = 0;
    while (!g_stop) {
        uint32_t idle = lv_timer_handler();
        sb_validation_tick();
        if (o->shot && frames >= (o->frames > 0 ? o->frames : 20)) {
            take_shot(o->shot, o->view);
            break;
        }
        frames++;
        msleep(idle > 20 ? 20 : (idle > 0 ? idle : 5));
    }

    return 0;
}

#endif /* !SB_SIMULATOR */

/* ------------------------------------------------------------------------- */
/* Simulator backend                                                         */
/* ------------------------------------------------------------------------- */

#ifdef SB_SIMULATOR

static int run_simulator(sb_opts_t *o, sb_caps_t *caps)
{
    int w = SB_DEFAULT_W;
    int h = SB_DEFAULT_H;

    lv_init();
    lv_tick_set_cb(tick_cb);

    lv_display_t *disp = lv_sdl_window_create(w, h);
    if (!disp) {
        fprintf(stderr, "validation: SDL display create failed\n");
        return 1;
    }
    lv_sdl_window_set_title(disp, "PEACOCK // HW_VALIDATOR");
    lv_sdl_window_set_zoom(disp, 1.0f);
    lv_sdl_mouse_create();

    sb_validation_start(o->caps);
    char sum[512];
    sb_validation_summary(sum, sizeof(sum));
    fprintf(stderr, "validation: %s\n", sum);

    apply_view(o, caps);

    int frames = 0;
    int shot_frames = o->frames > 0 ? o->frames : 24;
    while (!g_stop) {
        lv_timer_handler();
        sb_validation_tick();
        if (o->shot && frames >= shot_frames) {
            take_shot(o->shot, o->view);
            break;
        }
        frames++;
        msleep(10);
    }
    return 0;
}

#endif /* SB_SIMULATOR */

/* ------------------------------------------------------------------------- */

int main(int argc, char **argv)
{
    sb_opts_t o;
    if (!parse_args(argc, argv, &o)) {
        usage(stderr);
        return 2;
    }

    if (!o.caps) {
        char path[256];
        o.caps = sb_caps_default_path(path, sizeof(path));
        /* Copy out of the stack buffer: sb_caps_default_path may return buf. */
        static char caps_copy[256];
        snprintf(caps_copy, sizeof(caps_copy), "%s", o.caps);
        o.caps = caps_copy;
    }

    sb_caps_t caps;
    sb_caps_load(&caps, o.caps);

    if (o.list) {
        print_cap_list(&caps);
        return caps.error[0] ? 1 : 0;
    }

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);

#ifdef SB_SIMULATOR
    return run_simulator(&o, &caps);
#else
    return run_device(&o, &caps);
#endif
}
