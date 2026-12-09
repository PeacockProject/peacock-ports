#include "probe.h"
#include "sb_theme.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/utsname.h>
#include <unistd.h>

#if defined(__has_include)
#  if __has_include(<linux/videodev2.h>)
#    include <linux/videodev2.h>
#    define SB_HAVE_V4L2 1
#  endif
#endif
#ifndef SB_HAVE_V4L2
#  define SB_HAVE_V4L2 0
#endif

static void p_add(sb_probe_t *p, const char *fmt, ...) {
    if (!p || p->len >= sizeof(p->text) - 1) return;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(p->text + p->len, sizeof(p->text) - p->len, fmt, ap);
    va_end(ap);
    if (n > 0) {
        size_t used = (size_t)n;
        if (used >= sizeof(p->text) - p->len) used = sizeof(p->text) - p->len - 1;
        p->len += used;
        p->text[p->len] = '\0';
    }
}

static bool read_trim(const char *path, char *buf, size_t bufsz) {
    if (!buf || bufsz == 0) return false;
    buf[0] = '\0';
    FILE *f = fopen(path, "r");
    if (!f) return false;
    if (!fgets(buf, (int)bufsz, f)) {
        fclose(f);
        buf[0] = '\0';
        return false;
    }
    fclose(f);
    size_t n = strlen(buf);
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ' || buf[n - 1] == '\t')) {
        buf[--n] = '\0';
    }
    return buf[0] != '\0';
}

static int glob_count(const char *pattern) {
    glob_t g;
    memset(&g, 0, sizeof(g));
    int rc = glob(pattern, 0, NULL, &g);
    int n = (rc == 0) ? (int)g.gl_pathc : 0;
    globfree(&g);
    return n;
}

static int list_glob(sb_probe_t *p, const char *pattern, const char *label) {
    glob_t g;
    memset(&g, 0, sizeof(g));
    int rc = glob(pattern, 0, NULL, &g);
    if (rc != 0 || g.gl_pathc == 0) {
        globfree(&g);
        return 0;
    }
    p_add(p, "%s:\n", label);
    size_t shown = 0;
    for (size_t i = 0; i < g.gl_pathc && shown < 24; i++, shown++) {
        p_add(p, "  %s\n", g.gl_pathv[i]);
    }
    if (g.gl_pathc > shown) p_add(p, "  ... %zu more\n", g.gl_pathc - shown);
    globfree(&g);
    return (int)g.gl_pathc;
}

static void file_value(sb_probe_t *p, const char *path, const char *label) {
    char buf[256];
    if (read_trim(path, buf, sizeof(buf))) p_add(p, "%-18s %s\n", label, buf);
}

static void symlink_value(sb_probe_t *p, const char *path, const char *label) {
    char buf[512];
    ssize_t n = readlink(path, buf, sizeof(buf) - 1);
    if (n < 0) return;
    buf[n] = '\0';
    const char *base = strrchr(buf, '/');
    p_add(p, "%-18s %s\n", label, base ? base + 1 : buf);
}

static void parse_input_devices(sb_probe_t *p, int *touch_count) {
    FILE *f = fopen("/proc/bus/input/devices", "r");
    if (!f) {
        p_add(p, "input: /proc/bus/input/devices unavailable\n");
        return;
    }
    char line[512];
    char name[256] = {0};
    char handlers[256] = {0};
    int touch = 0;
    p_add(p, "input devices:\n");
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "N: Name=", 8) == 0) {
            snprintf(name, sizeof(name), "%s", line + 8);
            size_t n = strlen(name);
            while (n && (name[n - 1] == '\n' || name[n - 1] == '\r')) name[--n] = '\0';
        } else if (strncmp(line, "H: Handlers=", 12) == 0) {
            snprintf(handlers, sizeof(handlers), "%s", line + 12);
            size_t n = strlen(handlers);
            while (n && (handlers[n - 1] == '\n' || handlers[n - 1] == '\r')) handlers[--n] = '\0';
            p_add(p, "  %-42s %s\n", name[0] ? name : "(unnamed)", handlers);
            const char *lname = name;
            if (strcasestr(lname, "touch") || strcasestr(lname, "goodix") ||
                strcasestr(lname, "ft5") || strcasestr(lname, "synaptics") ||
                strcasestr(lname, "atmel") || strcasestr(lname, "elan")) {
                touch++;
            }
            name[0] = '\0';
            handlers[0] = '\0';
        }
    }
    fclose(f);
    if (touch_count) *touch_count = touch;
}

static int probe_display(sb_probe_t *p) {
    int found = 0;
    char buf[256];
    p_add(p, "framebuffer:\n");
    if (read_trim("/sys/class/graphics/fb0/virtual_size", buf, sizeof(buf))) {
        p_add(p, "  fb0 virtual_size  %s\n", buf);
        found++;
    } else {
        p_add(p, "  /dev/fb0 not exposed\n");
    }
    file_value(p, "/sys/class/graphics/fb0/bits_per_pixel", "  fb0 bpp");
    file_value(p, "/sys/class/graphics/fb0/stride", "  fb0 stride");
    file_value(p, "/sys/class/graphics/fb0/modes", "  fb0 modes");

    glob_t g;
    memset(&g, 0, sizeof(g));
    if (glob("/sys/class/drm/card[0-9]*-*", 0, NULL, &g) == 0) {
        p_add(p, "drm connectors:\n");
        for (size_t i = 0; i < g.gl_pathc; i++) {
            const char *base = strrchr(g.gl_pathv[i], '/');
            base = base ? base + 1 : g.gl_pathv[i];
            char status_path[512], mode_path[512];
            snprintf(status_path, sizeof(status_path), "%s/status", g.gl_pathv[i]);
            snprintf(mode_path, sizeof(mode_path), "%s/modes", g.gl_pathv[i]);
            char status[64] = "?", mode[128] = "";
            read_trim(status_path, status, sizeof(status));
            read_trim(mode_path, mode, sizeof(mode));
            p_add(p, "  %-22s %-12s %s\n", base, status, mode[0] ? mode : "(no mode)");
            if (!strcasecmp(status, "connected")) found++;
        }
    }
    globfree(&g);
    return found;
}

static int probe_touch(sb_probe_t *p) {
    int touch = 0;
    parse_input_devices(p, &touch);
    p_add(p, "\nevent nodes:\n");
    int events = list_glob(p, "/dev/input/event*", "  /dev/input");
    if (!events) p_add(p, "  no /dev/input/event* nodes\n");
    file_value(p, "/sys/class/input/input0/name", "input0 name");
    return touch;
}

#if SB_HAVE_V4L2
static void fourcc_str(uint32_t v, char out[5]) {
    out[0] = (char)(v & 0xff);
    out[1] = (char)((v >> 8) & 0xff);
    out[2] = (char)((v >> 16) & 0xff);
    out[3] = (char)((v >> 24) & 0xff);
    out[4] = '\0';
}

static const char *v4l2_buf_name(uint32_t type) {
    switch (type) {
        case V4L2_BUF_TYPE_VIDEO_CAPTURE: return "capture";
        case V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE: return "capture-mplane";
        case V4L2_BUF_TYPE_VIDEO_OUTPUT: return "output";
        case V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE: return "output-mplane";
#ifdef V4L2_BUF_TYPE_VIDEO_M2M
        case V4L2_BUF_TYPE_VIDEO_M2M: return "m2m";
#endif
#ifdef V4L2_BUF_TYPE_VIDEO_M2M_MPLANE
        case V4L2_BUF_TYPE_VIDEO_M2M_MPLANE: return "m2m-mplane";
#endif
        default: return "other";
    }
}

static int probe_v4l2(sb_probe_t *p) {
    int found = 0;
    p_add(p, "v4l2 devices:\n");
    for (int i = 0; i < 64; i++) {
        char dev[64];
        snprintf(dev, sizeof(dev), "/dev/video%d", i);
        int fd = open(dev, O_RDWR | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) fd = open(dev, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd < 0) continue;
        struct v4l2_capability vc;
        memset(&vc, 0, sizeof(vc));
        if (ioctl(fd, VIDIOC_QUERYCAP, &vc) != 0) {
            p_add(p, "  %-12s (QUERYCAP failed: %s)\n", dev, strerror(errno));
            close(fd);
            continue;
        }
        uint32_t caps = vc.device_caps ? vc.device_caps : vc.capabilities;
        p_add(p, "  %-12s driver=%.16s card=%.32s bus=%.32s caps=0x%08x\n",
              dev, (const char *)vc.driver, (const char *)vc.card,
              (const char *)vc.bus_info, caps);
        const char *flags = "";
        if (caps & V4L2_CAP_VIDEO_CAPTURE) flags = "capture";
        else if (caps & V4L2_CAP_VIDEO_CAPTURE_MPLANE) flags = "capture-mplane";
        else if (caps & V4L2_CAP_VIDEO_M2M_MPLANE) flags = "m2m-mplane";
        else if (caps & V4L2_CAP_VIDEO_M2M) flags = "m2m";
        else if (caps & V4L2_CAP_STREAMING) flags = "streaming";
        if (flags[0]) p_add(p, "               mode=%s\n", flags);

        for (int j = 0; j < 8; j++) {
            struct v4l2_input in;
            memset(&in, 0, sizeof(in));
            in.index = (uint32_t)j;
            if (ioctl(fd, VIDIOC_ENUMINPUT, &in) != 0) break;
            p_add(p, "               input %d: %s (%s)\n", j, (const char *)in.name,
                  in.type == V4L2_INPUT_TYPE_CAMERA ? "camera" : "other");
        }

        const uint32_t types[] = {
            V4L2_BUF_TYPE_VIDEO_CAPTURE,
            V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE,
            V4L2_BUF_TYPE_VIDEO_OUTPUT,
            V4L2_BUF_TYPE_VIDEO_OUTPUT_MPLANE,
#ifdef V4L2_BUF_TYPE_VIDEO_M2M
            V4L2_BUF_TYPE_VIDEO_M2M,
#endif
#ifdef V4L2_BUF_TYPE_VIDEO_M2M_MPLANE
            V4L2_BUF_TYPE_VIDEO_M2M_MPLANE,
#endif
        };
        for (size_t t = 0; t < sizeof(types) / sizeof(types[0]); t++) {
            for (int j = 0; j < 12; j++) {
                struct v4l2_fmtdesc f;
                memset(&f, 0, sizeof(f));
                f.index = (uint32_t)j;
                f.type = types[t];
                if (ioctl(fd, VIDIOC_ENUM_FMT, &f) != 0) break;
                char cc[5];
                fourcc_str(f.pixelformat, cc);
                p_add(p, "               %-16s %-4s %s\n",
                      v4l2_buf_name(types[t]), cc, (const char *)f.description);
            }
        }
        found++;
        close(fd);
    }
    if (!found) p_add(p, "  no queryable /dev/video* nodes\n");
    return found;
}
#else
static int probe_v4l2(sb_probe_t *p) {
    p_add(p, "v4l2: linux/videodev2.h unavailable at build time\n");
    int n = list_glob(p, "/dev/video*", "  video nodes");
    return n;
}
#endif

static int probe_usb(sb_probe_t *p) {
    int found = 0;
    glob_t g;
    memset(&g, 0, sizeof(g));
    if (glob("/sys/class/udc/*", 0, NULL, &g) == 0) {
        p_add(p, "usb device controllers:\n");
        for (size_t i = 0; i < g.gl_pathc; i++) {
            const char *base = strrchr(g.gl_pathv[i], '/');
            base = base ? base + 1 : g.gl_pathv[i];
            char path[512], speed[64] = "", state[64] = "";
            snprintf(path, sizeof(path), "%s/current_speed", g.gl_pathv[i]);
            read_trim(path, speed, sizeof(speed));
            snprintf(path, sizeof(path), "%s/state", g.gl_pathv[i]);
            read_trim(path, state, sizeof(state));
            p_add(p, "  %-24s speed=%-10s state=%s\n", base, speed[0] ? speed : "?", state);
            found++;
        }
    }
    globfree(&g);
    if (!found) p_add(p, "usb device controllers: none\n");

    memset(&g, 0, sizeof(g));
    if (glob("/sys/bus/usb/devices/*/product", 0, NULL, &g) == 0) {
        p_add(p, "usb bus devices:\n");
        for (size_t i = 0; i < g.gl_pathc && i < 16; i++) {
            char product[128] = "", vendor[128] = "", speed[64] = "";
            read_trim(g.gl_pathv[i], product, sizeof(product));
            char path[512];
            snprintf(path, sizeof(path), "%s/idVendor", g.gl_pathv[i]);
            read_trim(path, vendor, sizeof(vendor));
            snprintf(path, sizeof(path), "%s/speed", g.gl_pathv[i]);
            read_trim(path, speed, sizeof(speed));
            p_add(p, "  %04s %-28s %s\n", vendor, product, speed);
            found++;
        }
    }
    globfree(&g);
    return found;
}

static int probe_gpu(sb_probe_t *p) {
    int found = 0;
    found += list_glob(p, "/dev/dri/*", "dri nodes");
    glob_t g;
    memset(&g, 0, sizeof(g));
    if (glob("/sys/class/drm/card[0-9]*/device", 0, NULL, &g) == 0) {
        p_add(p, "drm devices:\n");
        for (size_t i = 0; i < g.gl_pathc; i++) {
            char path[512], vendor[64] = "", device[64] = "", uevent[256] = "";
            snprintf(path, sizeof(path), "%s/vendor", g.gl_pathv[i]);
            read_trim(path, vendor, sizeof(vendor));
            snprintf(path, sizeof(path), "%s/device", g.gl_pathv[i]);
            read_trim(path, device, sizeof(device));
            snprintf(path, sizeof(path), "%s/uevent", g.gl_pathv[i]);
            FILE *f = fopen(path, "r");
            if (f) {
                char line[256];
                while (fgets(line, sizeof(line), f)) {
                    if (strncmp(line, "DRIVER=", 7) == 0 || strncmp(line, "OF_COMPATIBLE", 13) == 0) {
                        size_t n = strlen(uevent);
                        snprintf(uevent + n, sizeof(uevent) - n, "%s", line);
                    }
                }
                fclose(f);
            }
            p_add(p, "  %s vendor=%s device=%s\n", g.gl_pathv[i], vendor, device);
            if (uevent[0]) {
                char *nl = strchr(uevent, '\n');
                if (nl) *nl = ' ';
                p_add(p, "    %s\n", uevent);
            }
            if (vendor[0] || device[0]) found++;
        }
    }
    globfree(&g);
    return found;
}

static int probe_net(sb_probe_t *p, const char *label, const char *pattern, const char *extra_pattern) {
    int found = 0;
    glob_t g;
    memset(&g, 0, sizeof(g));
    if (glob(pattern, 0, NULL, &g) == 0) {
        p_add(p, "%s interfaces:\n", label);
        for (size_t i = 0; i < g.gl_pathc; i++) {
            const char *base = strrchr(g.gl_pathv[i], '/');
            base = base ? base + 1 : g.gl_pathv[i];
            char path[512], state[64] = "", mac[64] = "", type[64] = "";
            snprintf(path, sizeof(path), "%s/operstate", g.gl_pathv[i]);
            read_trim(path, state, sizeof(state));
            snprintf(path, sizeof(path), "%s/address", g.gl_pathv[i]);
            read_trim(path, mac, sizeof(mac));
            snprintf(path, sizeof(path), "%s/type", g.gl_pathv[i]);
            read_trim(path, type, sizeof(type));
            p_add(p, "  %-12s state=%-8s type=%-6s mac=%s\n", base, state, type, mac);
            found++;
        }
    }
    globfree(&g);
    if (extra_pattern) found += glob_count(extra_pattern);
    if (!found) p_add(p, "%s interfaces: none\n", label);
    return found;
}

static int probe_bluetooth(sb_probe_t *p) {
    int found = 0;
    found += list_glob(p, "/sys/class/bluetooth/*", "bluetooth devices");
    found += list_glob(p, "/sys/class/hci/*", "hci devices");
    found += list_glob(p, "/dev/vhci", "vhci node");
    glob_t g;
    memset(&g, 0, sizeof(g));
    if (glob("/sys/class/rfkill/*", 0, NULL, &g) == 0) {
        p_add(p, "rfkill:\n");
        for (size_t i = 0; i < g.gl_pathc; i++) {
            char type[64] = "", name[64] = "", state[64] = "";
            char path[512];
            snprintf(path, sizeof(path), "%s/type", g.gl_pathv[i]);
            read_trim(path, type, sizeof(type));
            snprintf(path, sizeof(path), "%s/name", g.gl_pathv[i]);
            read_trim(path, name, sizeof(name));
            snprintf(path, sizeof(path), "%s/soft", g.gl_pathv[i]);
            read_trim(path, state, sizeof(state));
            p_add(p, "  %-10s %-24s soft=%s\n", type, name, state);
            if (!strcasecmp(type, "bluetooth")) found++;
        }
    }
    globfree(&g);
    return found;
}

static int probe_audio(sb_probe_t *p) {
    int found = 0;
    char buf[512];
    FILE *f = fopen("/proc/asound/cards", "r");
    if (f) {
        p_add(p, "alsa cards:\n");
        while (fgets(buf, sizeof(buf), f)) {
            if (buf[0] && buf[0] != ' ') {
                p_add(p, "  %s", buf);
                found++;
            }
        }
        fclose(f);
    }
    found += list_glob(p, "/dev/snd/*", "snd nodes");
    return found;
}

static int probe_sensors(sb_probe_t *p) {
    int found = 0;
    glob_t g;
    memset(&g, 0, sizeof(g));
    if (glob("/sys/bus/iio/devices/iio:device*", 0, NULL, &g) == 0) {
        p_add(p, "iio devices:\n");
        for (size_t i = 0; i < g.gl_pathc; i++) {
            char path[512], name[128] = "";
            snprintf(path, sizeof(path), "%s/name", g.gl_pathv[i]);
            read_trim(path, name, sizeof(name));
            p_add(p, "  %s\n", name[0] ? name : g.gl_pathv[i]);
            found++;
        }
    }
    globfree(&g);
    found += list_glob(p, "/sys/class/input/input*/name", "input names");
    return found;
}

static int probe_gps(sb_probe_t *p) {
    return list_glob(p, "/sys/class/gnss/*", "gnss devices") +
           glob_count("/dev/gnss*");
}

static int probe_battery(sb_probe_t *p) {
    int found = 0;
    glob_t g;
    memset(&g, 0, sizeof(g));
    if (glob("/sys/class/power_supply/*", 0, NULL, &g) == 0) {
        p_add(p, "power supplies:\n");
        for (size_t i = 0; i < g.gl_pathc; i++) {
            const char *base = strrchr(g.gl_pathv[i], '/');
            base = base ? base + 1 : g.gl_pathv[i];
            char path[512], type[64] = "", status[64] = "", cap[64] = "";
            snprintf(path, sizeof(path), "%s/type", g.gl_pathv[i]);
            read_trim(path, type, sizeof(type));
            snprintf(path, sizeof(path), "%s/status", g.gl_pathv[i]);
            read_trim(path, status, sizeof(status));
            snprintf(path, sizeof(path), "%s/capacity", g.gl_pathv[i]);
            read_trim(path, cap, sizeof(cap));
            p_add(p, "  %-18s type=%-12s status=%-12s capacity=%s\n",
                  base, type, status, cap[0] ? cap : "?");
            if (!strcasecmp(type, "Battery")) found++;
        }
    }
    globfree(&g);
    return found;
}

static int probe_generic(sb_probe_t *p) {
    struct utsname u;
    if (uname(&u) == 0) {
        p_add(p, "kernel:   %s %s %s\n", u.sysname, u.release, u.machine);
        p_add(p, "host:     %s\n", u.nodename);
    }
    char buf[256];
    if (read_trim("/proc/device-tree/model", buf, sizeof(buf))) p_add(p, "model:    %s\n", buf);
    if (read_trim("/proc/device-tree/compatible", buf, sizeof(buf))) p_add(p, "compat:   %s\n", buf);
    file_value(p, "/proc/cmdline", "cmdline:");
    file_value(p, "/sys/class/graphics/fb0/virtual_size", "fb0:");
    return 1;
}

void sb_probe_run(const sb_cap_t *cap, sb_probe_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->result = SB_RESULT_INFO;
    if (!cap) {
        p_add(out, "no capability selected\n");
        return;
    }
    p_add(out, "== %s // %s ==\n", cap->label, cap->id);
    p_add(out, "declared: %s\n", sb_status_name(cap->declared));
    p_add(out, "test:     %s\n\n", cap->test[0] ? cap->test : "auto");

    const char *test = cap->test;
    int found = 0;
    if (!strcasecmp(test, "display") || !strcasecmp(test, "display-info") ||
        !strcasecmp(test, "panel")) {
        found = probe_display(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "touch") || !strcasecmp(test, "touchscreen")) {
        found = probe_touch(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "camera") || !strcasecmp(test, "cam")) {
        found = probe_v4l2(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "video") || !strcasecmp(test, "vdec") ||
               !strcasecmp(test, "decode")) {
        found = probe_v4l2(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "usb")) {
        found = probe_usb(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "gpu") || !strcasecmp(test, "3d") ||
               !strcasecmp(test, "dri")) {
        found = probe_gpu(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "modem") || !strcasecmp(test, "wwan")) {
        found = probe_net(out, "wwan", "/sys/class/net/wwan*", "/dev/wwan*");
        found += glob_count("/dev/cdc-wdm*");
        found += glob_count("/dev/qmi*");
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "wifi") || !strcasecmp(test, "wlan")) {
        found = probe_net(out, "wlan", "/sys/class/net/wlan*", "/sys/class/ieee80211/*");
        found += glob_count("/sys/class/ieee80211/*");
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "cellular") || !strcasecmp(test, "lte")) {
        found = probe_net(out, "wwan", "/sys/class/net/wwan*", "/sys/class/wwan/*");
        found += glob_count("/dev/wwan*");
        found += glob_count("/dev/cdc-wdm*");
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "bluetooth") || !strcasecmp(test, "bt")) {
        found = probe_bluetooth(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "audio") || !strcasecmp(test, "sound")) {
        found = probe_audio(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "sensors") || !strcasecmp(test, "imu")) {
        found = probe_sensors(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "gps") || !strcasecmp(test, "gnss")) {
        found = probe_gps(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else if (!strcasecmp(test, "battery") || !strcasecmp(test, "power")) {
        found = probe_battery(out);
        out->result = found > 0 ? SB_RESULT_PASS :
            (cap->declared == SB_STATUS_PRESENT || cap->declared == SB_STATUS_PARTIAL
                 ? SB_RESULT_FAIL : SB_RESULT_INFO);
    } else {
        probe_generic(out);
        out->result = SB_RESULT_INFO;
    }

    p_add(out, "\nRESULT:%s\n", sb_result_name(out->result));
}

void sb_probe_system(char *buf, size_t bufsz) {
    if (!buf || bufsz == 0) return;
    sb_probe_t p;
    memset(&p, 0, sizeof(p));
    p.len = 0;
    p.text[0] = '\0';

    struct utsname u;
    if (uname(&u) == 0) {
        p_add(&p, "PEACOCKOS // HARDWARE VALIDATION\n");
        p_add(&p, "%s %s %s\n\n", u.sysname, u.release, u.machine);
    }
    char tmp[256];
    if (read_trim("/proc/device-tree/model", tmp, sizeof(tmp)))
        p_add(&p, "model      %s\n", tmp);
    if (read_trim("/proc/device-tree/compatible", tmp, sizeof(tmp)))
        p_add(&p, "compatible %s\n", tmp);
    if (read_trim("/proc/cmdline", tmp, sizeof(tmp)))
        p_add(&p, "cmdline    %s\n", tmp);

    FILE *f = fopen("/proc/meminfo", "r");
    if (f) {
        char line[256];
        while (fgets(line, sizeof(line), f)) {
            if (strncmp(line, "MemTotal:", 9) == 0 || strncmp(line, "MemAvailable:", 13) == 0)
                p_add(&p, "%s", line);
        }
        fclose(f);
    }

    p_add(&p, "\n-- DISPLAY --\n");
    probe_display(&p);
    p_add(&p, "\n-- INPUT --\n");
    probe_touch(&p);
    p_add(&p, "\n-- VIDEO --\n");
    probe_v4l2(&p);
    p_add(&p, "\n-- GRAPHICS --\n");
    probe_gpu(&p);
    p_add(&p, "\n-- USB --\n");
    probe_usb(&p);
    p_add(&p, "\n-- NETWORK --\n");
    probe_net(&p, "wlan", "/sys/class/net/wlan*", "/sys/class/ieee80211/*");
    probe_net(&p, "wwan", "/sys/class/net/wwan*", "/sys/class/wwan/*");
    probe_net(&p, "ethernet", "/sys/class/net/eth*", NULL);
    p_add(&p, "\n-- BLUETOOTH --\n");
    probe_bluetooth(&p);
    p_add(&p, "\n-- POWER --\n");
    probe_battery(&p);
    p_add(&p, "\n-- ALSA --\n");
    probe_audio(&p);
    p_add(&p, "\n-- SENSORS --\n");
    probe_sensors(&p);

    snprintf(buf, bufsz, "%s", p.text);
}
