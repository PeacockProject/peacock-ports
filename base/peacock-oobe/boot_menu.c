#include "boot_menu.h"
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

LV_FONT_DECLARE(boot_font_18);
LV_FONT_DECLARE(boot_font_24);
LV_FONT_DECLARE(boot_font_38);
static const uint8_t pixels[] = {
#include "boot_mark.inc"
};
static const lv_image_dsc_t mark = {.header = {.magic = LV_IMAGE_HEADER_MAGIC,
                                               .cf = LV_COLOR_FORMAT_RGB565,
                                               .w = 48,
                                               .h = 56,
                                               .stride = 96},
                                    .data_size = sizeof pixels,
                                    .data = pixels};

enum { BG = 0x030508, INK = 0xf1f6fa, DIM = 0xa3b1c2, ACCENT = 0x55e1d2, LINE = 0x1d2831 };
enum { SETTINGS = -1, SAVE = -2, CANCEL = -3, LESS = -4, MORE = -5, IDLE = -6 };
static struct {
    lv_obj_t *screen, *clock, *list, *duration, *hint;
    int w, h, margin, width, count, selected, seconds, draft, delay, action, last;
    char **labels;
    bool editing, paused;
    uint32_t start;
} m;

static void pause_timer(lv_event_t *e) {
    (void)e;
    if (!m.editing && !m.paused) {
        m.paused = true;
        lv_label_set_text(m.clock, "Countdown paused");
    }
}
static void tapped(lv_event_t *e) { m.action = (int)(intptr_t)lv_event_get_user_data(e); }
static lv_obj_t *text(lv_obj_t *parent, const char *msg, const lv_font_t *font, unsigned color, int x,
                      int y, int width, lv_text_align_t align) {
    lv_obj_t *l = lv_label_create(parent);
    lv_obj_set_style_text_font(l, font, 0);
    lv_obj_set_style_text_color(l, lv_color_hex(color), 0);
    lv_obj_set_style_text_align(l, align, 0);
    lv_obj_set_width(l, width);
    lv_label_set_long_mode(l, LV_LABEL_LONG_DOT);
    lv_label_set_text(l, msg);
    lv_obj_set_pos(l, x, y);
    return l;
}
static lv_obj_t *button(lv_obj_t *parent, int action, int x, int y, int width, int height,
                        const char *label) {
    lv_obj_t *b = lv_button_create(parent);
    lv_obj_remove_style_all(b);
    lv_obj_set_size(b, width, height);
    lv_obj_set_pos(b, x, y);
    lv_obj_set_style_bg_opa(b, LV_OPA_COVER, 0);
    lv_obj_set_style_bg_color(b, lv_color_hex(action == SAVE ? ACCENT : BG), 0);
    lv_obj_set_style_bg_color(b, lv_color_hex(action == SAVE ? 0x3db7aa : 0x10302e), LV_STATE_PRESSED);
    lv_obj_set_style_radius(b, action < 0 ? 12 : 0, 0);
    lv_obj_add_event_cb(b, pause_timer, LV_EVENT_PRESSED, NULL);
    lv_obj_add_event_cb(b, tapped, LV_EVENT_CLICKED, (void *)(intptr_t)action);
    if (action == LESS || action == MORE) {
        lv_obj_set_style_border_width(b, 1, 0);
        lv_obj_set_style_border_color(b, lv_color_hex(0x324352), 0);
    }
    if (label) {
        lv_obj_t *l = text(b, label, m.w < 410 ? &boot_font_18 : &boot_font_24,
                           action == SAVE ? BG : INK, 0, 0, width, LV_TEXT_ALIGN_CENTER);
        lv_obj_center(l);
    }
    return b;
}
static void indicate_default(void) {
    for (int i = 0; i < m.count; i++) {
        lv_obj_t *row = lv_obj_get_child(m.list, i);
        lv_obj_t *badge = lv_obj_get_child(row, -1);
        bool chosen = i == (m.editing ? m.draft : m.selected);
        lv_label_set_text(badge, m.editing ? (chosen ? "Default" : "") : (chosen ? "Default  →" : "→"));
        lv_obj_set_style_text_color(badge, lv_color_hex(chosen ? ACCENT : DIM), 0);
    }
}
static void duration(void) { lv_label_set_text_fmt(m.duration, "%ds", m.delay); }
static void render(bool editing) {
    m.editing = editing;
    m.paused = editing;
    m.last = -1;
    lv_obj_clean(m.screen);
    int x = m.margin, w = m.width, h = m.h;
    bool compact = h < 740 || m.w < 410;
    int top = compact ? 12 : h / 17;
    int heading = top + (compact ? 62 : h / 9);
    int start = heading + (compact ? 80 : 124);
    int bottom = h - (compact ? 120 : 180);
    int bh = compact ? 52 : 66;
    lv_obj_t *im = lv_image_create(m.screen);
    lv_image_set_src(im, &mark);
    lv_obj_set_pos(im, x, top);
    text(m.screen, "PeacockOS", &boot_font_24, INK, x + 60, top + 12, w - 60, LV_TEXT_ALIGN_LEFT);
    text(m.screen, editing ? "Boot settings" : "Choose a flavor",
         compact ? &boot_font_24 : &boot_font_38, INK, x, heading, w, LV_TEXT_ALIGN_LEFT);
    m.hint = text(m.screen,
         editing ? "Set the default for future boots." : "Tap a flavor to start it this time.",
         &boot_font_18, DIM, x, heading + (compact ? 36 : 57), w, LV_TEXT_ALIGN_LEFT);
    if (editing) {
        int y = bottom - bh - 16;
        text(m.screen, "Countdown", &boot_font_18, INK, x, y + (bh - 22) / 2, w - 150,
             LV_TEXT_ALIGN_LEFT);
        button(m.screen, LESS, x + w - 150, y, 48, bh, "−");
        button(m.screen, MORE, x + w - 48, y, 48, bh, "+");
        m.duration = text(m.screen, "", &boot_font_18, INK, x + w - 102, y + (bh - 22) / 2, 54,
                          LV_TEXT_ALIGN_CENTER);
        duration();
        button(m.screen, SAVE, x, bottom, w, bh, "Save settings");
        button(m.screen, CANCEL, x, bottom + bh + 4, w, bh, "Cancel");
    } else {
        m.clock = text(m.screen, "", compact ? &boot_font_18 : &boot_font_24, ACCENT, x, bottom + 12, w,
                       LV_TEXT_ALIGN_CENTER);
        button(m.screen, SETTINGS, x, bottom + bh, w, bh, "Boot settings");
    }
    m.list = lv_obj_create(m.screen);
    lv_obj_remove_style_all(m.list);
    lv_obj_set_pos(m.list, x, start);
    lv_obj_set_size(m.list, w, bottom - start - (editing ? bh + 20 : 8));
    lv_obj_set_scroll_dir(m.list, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(m.list, LV_SCROLLBAR_MODE_AUTO);
    lv_obj_add_event_cb(m.list, pause_timer, LV_EVENT_PRESSED, NULL);
    int rowh = compact ? 80 : 106;
    for (int i = 0; i < m.count; i++) {
        lv_obj_t *row = button(m.list, i, 0, i * rowh, w, rowh, NULL);
        lv_obj_set_style_border_side(row, LV_BORDER_SIDE_BOTTOM, 0);
        lv_obj_set_style_border_width(row, 1, 0);
        lv_obj_set_style_border_color(row, lv_color_hex(LINE), 0);
        const char *detail = m.labels[2 * i + 1];
        int center = rowh / 2;
        text(row, m.labels[2 * i], compact ? &boot_font_18 : &boot_font_24, INK, 0,
             center - (*detail ? 27 : 14), w - 96, LV_TEXT_ALIGN_LEFT);
        if (*detail)
            text(row, detail, &boot_font_18, DIM, 0, center + 3, w - 10, LV_TEXT_ALIGN_LEFT);
        text(row, "", &boot_font_18, ACCENT, w - 96, center - 14, 96, LV_TEXT_ALIGN_RIGHT);
    }
    indicate_default();
    m.start = lv_tick_get();
}
static bool send_record(const char *s) {
    size_t len = strlen(s);
    return send(3, s, len, MSG_NOSIGNAL | MSG_DONTWAIT) == (ssize_t)len;
}
static bool request(const char *op, int i, int seconds) {
    char msg[64];
    snprintf(msg, sizeof msg, "%s %d %d", op, i, seconds);
    return send_record(msg);
}
static bool save(void) {
    if (!request("save", m.draft, m.delay))
        return false;
    struct pollfd p = {.fd = 3, .events = POLLIN};
    char answer[8];
    if (poll(&p, 1, 2000) != 1 || recv(3, answer, sizeof answer, MSG_DONTWAIT) != 2 ||
        memcmp(answer, "ok", 2))
        return false;
    m.selected = m.draft;
    m.seconds = m.delay;
    return true;
}

// Run actions outside the LVGL callback so the pressed object stays valid
// until the driver finishes dispatching its release event.
static int update(void) {
    int a = m.action;
    m.action = IDLE;
    if (a >= 0) {
        if (!m.editing)
            return a;
        m.draft = a;
        indicate_default();
    } else if (a == SETTINGS) {
        m.draft = m.selected;
        m.delay = m.seconds;
        render(true);
    } else if (a == CANCEL)
        render(false);
    else if (a == LESS || a == MORE) {
        if (a == LESS && m.delay > 1)
            m.delay--;
        if (a == MORE && m.delay < 30)
            m.delay++;
        duration();
    } else if (a == SAVE) {
        if (save())
            render(false);
        else
            lv_label_set_text(m.hint, "Could not save. Try again.");
    }
    if (!m.paused) {
        int left = m.seconds - (int)(lv_tick_elaps(m.start) / 1000);
        if (left <= 0)
            return m.selected;
        if (left != m.last) {
            lv_label_set_text_fmt(m.clock, "%s starts in %ds", m.labels[2 * m.selected], left);
            m.last = left;
        }
    }
    return -1;
}
int boot_menu_run(int argc, char **argv, lv_obj_t *screen, int w, int h, volatile sig_atomic_t *stop) {
    if (argc < 6 || argc % 2 || w < 300 || h < 460)
        return -1;
    m.screen = screen;
    m.w = w;
    m.h = h;
    m.margin = w / 15;
    m.width = w - 2 * m.margin;
    m.seconds = atoi(argv[0]);
    m.selected = atoi(argv[1]);
    m.labels = argv + 2;
    m.count = (argc - 2) / 2;
    m.action = IDLE;
    if (m.seconds < 1 || m.seconds > 30 || m.selected < 0 || m.selected >= m.count)
        return -1;
    lv_obj_set_style_bg_color(screen, lv_color_hex(BG), 0);
    lv_obj_set_scrollable(screen, false);
    lv_obj_set_clickable(screen, true);
    lv_obj_add_event_cb(screen, pause_timer, LV_EVENT_PRESSED, NULL);
    render(false);
    update();
    lv_refr_now(NULL);
    m.start = lv_tick_get();
    uint32_t last = m.start;
    while (!*stop) {
        lv_timer_handler();
        int picked = update();
        if (picked >= 0)
            return picked;
        if (lv_tick_elaps(last) >= 1000) {
            if (!send_record("alive"))
                break;
            last = lv_tick_get();
        }
        usleep(5000);
    }
    return -1;
}
