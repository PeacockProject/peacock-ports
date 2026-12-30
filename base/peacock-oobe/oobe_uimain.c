// peacock-oobe framebuffer UI entry (LVGL + fbdev + evdev), mirrors PRP's prp_gui.c boot: init
// fbdev, optional DPI upscale, register display + touch, run the OOBE wizard loop. Reached when
// peacock-oobe is invoked WITHOUT --apply (peacock-init runs it on first boot). The wizard forks
// `peacock-oobe --apply` for the actual work and exit(0)s on Continue.
#define _POSIX_C_SOURCE 200809L
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <linux/input.h>

#define LV_CONF_INCLUDE_SIMPLE 1
#include "lvgl/lvgl.h"
#include "lvgl/drivers/indev/lv_evdev.h"

#include "prp_fbdev.h"
#include "prp_theme.h"
#include "prp_touch.h"
#include "oobe_wizard.h"
#include "boot_menu.h"

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int s) { (void)s; g_stop = 1; }

// Real monotonic time so a slow render/page build does not drag LVGL's timers
// behind wall time; the old fixed lv_tick_inc(5) accumulated only 5 ms per pass.
static uint32_t tick_get_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)((uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u);
}

// LVGL 9's evdev driver calibrates the panel's raw ABS range to the display
// resolution at read time, so no manual DPI division is needed even though we
// render at a logical (downscaled) resolution.

// Read one trimmed line from a file into a static buffer; NULL if absent/empty.
static char *read_trim(const char *path) {
    FILE *f = fopen(path, "r");
    if(!f) return NULL;
    static char buf[256];
    if(!fgets(buf, sizeof buf, f)) { fclose(f); return NULL; }
    fclose(f);
    size_t n = strlen(buf);
    while(n && (buf[n-1] == '\n' || buf[n-1] == '\r' || buf[n-1] == ' ' || buf[n-1] == '\t')) buf[--n] = '\0';
    return buf[0] ? buf : NULL;
}

// Read a model string (DT / DMI) that may end in NUL bytes rather than a newline.
static int read_model_file(const char *path, char *out, size_t cap) {
    FILE *f = fopen(path, "r");
    if(!f) return 0;
    char buf[256];
    size_t n = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[n] = '\0';
    for(size_t i = 0; i < n; i++)
        if(buf[i] == '\0' || buf[i] == '\n' || buf[i] == '\r') { buf[i] = '\0'; break; }
    size_t len = strlen(buf);
    while(len && (buf[len-1] == ' ' || buf[len-1] == '\t')) buf[--len] = '\0';
    if(!len) return 0;
    snprintf(out, cap, "%s", buf);
    return 1;
}

// Hardware name for the welcome copy: device-tree model first (phones/ARM boards), then DMI.
static int detect_device_name(char *out, size_t cap) {
    static const char *paths[] = {
        "/proc/device-tree/model",
        "/sys/firmware/devicetree/base/model",
        "/sys/class/dmi/id/product_name",
        "/sys/class/dmi/id/board_name",
        "/sys/class/dmi/id/sys_vendor",
    };
    for(size_t i = 0; i < sizeof paths / sizeof paths[0]; i++)
        if(read_model_file(paths[i], out, cap)) return 1;
    return 0;
}

// Friendly display name for an active-flavor slug (never show the raw lowercase slug).
static const char *flavor_display_name(const char *slug) {
    static const struct { const char *slug, *name; } map[] = {
        {"arch", "Arch"}, {"fedora", "Fedora"}, {"debian", "Debian"},
        {"alpine", "Alpine Linux"}, {"opensuse", "openSUSE"},
        {"kali", "Kali Linux"}, {"void", "Void Linux"},
    };
    if(!slug || !*slug) return NULL;
    for(size_t i = 0; i < sizeof map / sizeof map[0]; i++)
        if(strcmp(slug, map[i].slug) == 0) return map[i].name;
    return "PeacockOS";
}

int oobe_run_ui(const char *root, int scale, const char *fbdev, const char *answers_file, int menu_argc, char **menu_argv) {
    bool menu = menu_argv != NULL;
    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);
    // Retry USB networking in case the controller was unavailable when PID 1 started.
    // The helper is idempotent and runs in the background.
    if(!menu && access("/sbin/peacock-netdbg", X_OK) == 0) system("/sbin/peacock-netdbg &");
    if(!fbdev || !*fbdev) fbdev = access("/dev/fb0", F_OK) == 0 ? "/dev/fb0" : "/dev/graphics/fb0";

    lv_init();
    lv_tick_set_cb(tick_get_ms);
    prp_fbdev_t fb;
    if(!prp_fbdev_init(&fb, fbdev)) { fprintf(stderr, "peacock-oobe: fbdev init failed (%s)\n", fbdev); return 1; }
    prp_fbdev_clear(&fb, 0x0000);

    int sw = fb.width, sh = fb.height;
    // DPI upscale: explicit --scale wins; otherwise auto from panel width (peacock-init passes no
    // scale, and a high-DPI phone panel renders an unreadable, barely-tappable UI at 1x). Mirrors
    // PRP's logical-render + fbdev upscale. daisy (1080 wide) -> 2x logical 540-wide.
    int factor = (scale > 0) ? scale / 100 : (fb.width >= 1600 ? 3 : fb.width >= 880 ? 2 : 1);
    if(factor < 1) factor = 1;
    if(factor > 1) {
        sw = (int)fb.width / factor;
        sh = (int)fb.height / factor;
        prp_fbdev_set_scale(factor);
        fprintf(stderr, "peacock-oobe: DPI %dx -> logical %dx%d (panel %ux%u)\n",
                factor, sw, sh, fb.width, fb.height);
    }

    // v9 lv_color_t is 24-bit, but the render format is RGB565: size the draw
    // buffers with lv_color16_t and pass the size in BYTES.
    const uint32_t buf_lines = 64;
    size_t buf_px = (size_t)sw * (size_t)buf_lines;
    lv_color16_t *b1 = (lv_color16_t *)malloc(buf_px * sizeof(lv_color16_t));
    lv_color16_t *b2 = (lv_color16_t *)malloc(buf_px * sizeof(lv_color16_t));
    if(!b1 || !b2) { fprintf(stderr, "peacock-oobe: OOM\n"); return 1; }

    lv_display_t *disp = lv_display_create(sw, sh);
    if(!disp) { fprintf(stderr, "peacock-oobe: display create failed\n"); return 1; }
    lv_display_set_flush_cb(disp, prp_fbdev_flush);
    lv_display_set_buffers(disp, b1, b2,
                           (uint32_t)(buf_px * sizeof(lv_color16_t)),
                           LV_DISPLAY_RENDER_MODE_PARTIAL);
    lv_obj_t *scr = lv_display_get_screen_active(disp);
    lv_obj_set_style_bg_color(scr, lv_color_hex(PK_BG), 0);
    lv_obj_set_style_bg_opa(scr, LV_OPA_COVER, 0);

    // Pick the ACTUAL touchscreen (scored by ABS/MT/BTN_TOUCH/DIRECT/name), not the first event
    // node — grabbing gpio-keys is why "Get started" couldn't be tapped. Input nodes can appear a
    // touch after fbdev, so retry briefly. v9's evdev driver calibrates raw ABS coordinates to this
    // display's (logical) resolution, but Android touch drivers report panel pixels even when
    // EVIOCGABS claims 0..4095 (daisy's Goodix does), so pin the true input range explicitly.
    bool ok = false;
    char ev[64] = {0};
    for(int tries = 0; tries < (menu ? 5 : 30) && !ok; tries++) {
        if(pick_touch_event(ev, sizeof ev)) {
            lv_indev_t *indev = lv_evdev_create(LV_INDEV_TYPE_POINTER, ev);
            if(indev) {
                lv_indev_set_display(indev, disp);
                lv_evdev_set_calibration(indev, 0, 0, (int)fb.width - 1, (int)fb.height - 1);
                ok = true;
            }
        }
        if(!ok) usleep(200000);
    }
    if(ok) {
        fprintf(stderr, "peacock-oobe: touch input %s\n", ev);
    } else {
        fprintf(stderr, "peacock-oobe: no touch input\n");
    }

    if(menu) {
        int selected = ok ? boot_menu_run(menu_argc, menu_argv, scr, sw, sh, &g_stop) : -1;
        prp_fbdev_deinit(&fb);
        if(selected < 0) return 1;
        return dprintf(3, "boot %d", selected) < 0;
    }

    // Active flavor for the title and blueprint directory.
    static char flavor[64] = "";
    // A one-time boot can differ from the persistent default. PID 1 supplies
    // /flavors/<id> for the exact root whose signed blueprint must run.
    const char *id = root && strncmp(root, "/flavors/", 9) == 0 ? root+9 : NULL;
    if(!id || !*id || strchr(id, '/')) id = read_trim("/etc/peacock/active-flavor");
    if(id) snprintf(flavor, sizeof flavor, "%s", id);
    else if(root) { const char *b = strrchr(root, '/'); snprintf(flavor, sizeof flavor, "%s", b ? b + 1 : root); }

    static char device[256] = "";
    if(!detect_device_name(device, sizeof device)) device[0] = '\0';

    // Blueprint source: <genmirror blueprints base>/<flavor>, from /etc/peacock/blueprints-base.
    static char bp_base[512] = "";
    char *gb = read_trim("/etc/peacock/blueprints-base");
    if(gb && flavor[0]) snprintf(bp_base, sizeof bp_base, "%s/%s", gb, flavor);

    // DEBUG: snapshot the input topology + the pick so we can diagnose touch after a boot.
    FILE *d = fopen("/var/log/peacock/oobe-touch-debug.log", "w");
    if(d) {
        fprintf(d, "panel %ux%u factor %d logical %dx%d\npicked: %s\n",
                fb.width, fb.height, factor, sw, sh, ok ? ev : "NONE");
        for(int i = 0; i < 16; i++) {
            char p[64]; snprintf(p, sizeof p, "/dev/input/event%d", i);
            int fd = open(p, O_RDONLY | O_NONBLOCK);
            if(fd < 0) continue;
            char nm[128] = "";
            unsigned long evb = 0, absb[2] = {0}, prop = 0;
            ioctl(fd, EVIOCGNAME(sizeof nm), nm);
            ioctl(fd, EVIOCGBIT(0, sizeof evb), &evb);
            ioctl(fd, EVIOCGBIT(EV_ABS, sizeof absb), absb);
#ifdef EVIOCGPROP
            ioctl(fd, EVIOCGPROP(sizeof prop), &prop);
#endif
            close(fd);
            fprintf(d, "  event%d ev=%lx abs=%lx prop=%lx name=%s\n", i, evb, absb[0], prop, nm);
        }
        fflush(d); fsync(fileno(d)); fclose(d); sync(); // survive an unclean reboot
    }

    oobe_cfg_t cfg = {0};
    cfg.screen_w = sw;
    cfg.screen_h = sh;
    cfg.scale_pct = 100;
    cfg.device_name = device[0] ? device : NULL;
    cfg.flavor = flavor[0] ? flavor : NULL;
    cfg.flavor_name = flavor[0] ? flavor_display_name(flavor) : NULL;
    cfg.root = root ? root : "/";
    cfg.blueprint_base_url = bp_base[0] ? bp_base : NULL;
    cfg.blueprint_pubkey = "/etc/feather/genmirror.pub";
    cfg.blueprint_local = NULL;
    cfg.answers_file = answers_file;
    prp_oobe_show(&cfg);

    while(!g_stop) {
        lv_timer_handler();
        usleep(5000);
    }
    return 0;
}
