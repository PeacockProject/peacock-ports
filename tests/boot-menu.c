// Link with LVGL 9.6, the OOBE lv_conf.h and boot_font_*.c. Run from a
// scratch directory. Optional argv[1] names a prefix for RGB565 captures.
#include "../base/peacock-oobe/boot_menu.c"
#include <assert.h>

static uint16_t capture[540 * 1140];
static lv_point_t touch;
static bool down;
static const char *prefix;
static void flush(lv_display_t *disp, const lv_area_t *area, uint8_t *data) {
    int width = lv_area_get_width(area);
    for (int y = area->y1; y <= area->y2; y++) {
        memcpy(capture + 540 * y + area->x1, data, width * 2);
        data += width * 2;
    }
    lv_display_flush_ready(disp);
}
static void snapshot(const char *suffix) {
    lv_refr_now(NULL);
    if (!prefix)
        return;
    char path[512];
    snprintf(path, sizeof path, "%s-%s.raw", prefix, suffix);
    FILE *out = fopen(path, "wb");
    assert(out);
    assert(fwrite(capture, 1, sizeof capture, out) == sizeof capture);
    fclose(out);
}
static void read_touch(lv_indev_t *indev, lv_indev_data_t *data) {
    (void)indev;
    data->point = touch;
    data->state = down ? LV_INDEV_STATE_PRESSED : LV_INDEV_STATE_RELEASED;
}
static int tap(int x, int y) {
    touch = (lv_point_t){x, y};
    down = true;
    lv_tick_inc(50);
    lv_timer_handler();
    down = false;
    lv_tick_inc(50);
    lv_timer_handler();
    int result = update();
    lv_refr_now(NULL);
    return result;
}
int main(int argc, char **argv) {
    prefix = argc > 1 ? argv[1] : NULL;
    lv_init();
    lv_display_t *display = lv_display_create(540, 1140);
    static uint16_t buffer[540 * 64];
    lv_display_set_buffers(display, buffer, NULL, sizeof buffer, LV_DISPLAY_RENDER_MODE_PARTIAL);
    lv_display_set_flush_cb(display, flush);
    lv_indev_t *pointer = lv_indev_create();
    lv_indev_set_type(pointer, LV_INDEV_TYPE_POINTER);
    lv_indev_set_read_cb(pointer, read_touch);
    char *args[] = {"6",
                    "0",
                    "Arch Linux",
                    "GNOME Mobile",
                    "Debian",
                    "Plasma Mobile",
                    "Alpine Linux",
                    "First-time setup"};
    volatile sig_atomic_t stop = 1;
    boot_menu_run(8, args, lv_screen_active(), 540, 1140, &stop);
    snapshot("menu");
    lv_tick_inc(5999);
    assert(update() == -1);
    lv_tick_inc(1);
    assert(update() == 0);
    render(false);
    update();
    lv_refr_now(NULL);
    assert(tap(100, 750) == -1);
    lv_tick_inc(6500);
    assert(m.paused && update() == -1);
    assert(tap(250, 1050) == -1 && m.editing);
    assert(tap(100, 460) == -1 && m.draft == 1);
    assert(tap(380, 900) == -1 && m.delay == 5);
    snapshot("settings");
    assert(tap(250, 1060) == -1 && !m.editing && m.selected == 0 && m.seconds == 6);
    assert(tap(100, 460) == 1 && m.selected == 0);
    int pair[2];
    assert(socketpair(AF_UNIX, SOCK_SEQPACKET, 0, pair) == 0);
    assert(dup2(pair[0], 3) == 3);
    assert(tap(250, 1050) == -1 && m.editing);
    assert(tap(100, 460) == -1 && m.draft == 1);
    assert(tap(380, 900) == -1 && m.delay == 5);
    assert(send(pair[1], "ok", 2, 0) == 2);
    assert(tap(250, 990) == -1 && !m.editing);
    char saved[40] = {0};
    assert(recv(pair[1], saved, sizeof saved, MSG_DONTWAIT) == 8 && !strcmp(saved, "save 1 5"));
    assert(m.seconds == 5 && m.selected == 1);
    lv_tick_inc(5000);
    assert(update() == 1);
    puts("LVGL touch, timeout, cancel, save and one-time boot passed");
}
