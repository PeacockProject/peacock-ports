// Boot mode shares fbdev discovery and packing with PRP's legacy CLI.
// fd 0 is a private datagram socket from PID 1, never a guest command channel.
#include "boot_assets.h"
#include <signal.h>
#include <sys/socket.h>

static volatile sig_atomic_t stopping;
static void boot_signal(int sig) {
    (void)sig;
    stopping = 1;
}
static uint64_t uptime_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_BOOTTIME, &t);
    return (uint64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static unsigned char *decode(const unsigned char *data, int n, int width, int height,
                             int channels) {
    int w, h, source;
    unsigned char *p = stbi_load_from_memory(data, n, &w, &h, &source, channels);
    if (!p || w != width || h != height)
        exit(1);
    return p;
}
static int unit;
static unsigned char *glyphs, *logo, *word;
static int scaled(int n) { return (n * unit + 270) / 540; }
static unsigned blend(unsigned a, unsigned b, int t) {
    unsigned rb = (((a & 0xff00ff) * (256 - t) + (b & 0xff00ff) * t) >> 8) & 0xff00ff;
    return rb | ((((a & 0xff00) * (256 - t) + (b & 0xff00) * t) >> 8) & 0xff00);
}
#define BG 0x030508
static void pixel(int x, int y, unsigned rgb) {
    if ((unsigned)x >= vinfo.xres || (unsigned)y >= vinfo.yres)
        return;
    unsigned value = pack_pixel(rgb);
    char *dst = fb_mem + (size_t)(y + vinfo.yoffset) * finfo.line_length +
                (x + vinfo.xoffset) * bytes_per_pixel;
    memcpy(dst, &value, bytes_per_pixel);
}
static void mask_text(const unsigned char *mask, int stride, int w, int h, int left, int top,
                      int width, int height, unsigned color) {
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++) {
            int alpha = mask[(y * h / height) * stride + x * w / width];
            if (alpha)
                pixel(left + x, top + y, blend(BG, color, alpha));
        }
}
static int glyph(unsigned char ch) { return ch >= 32 && ch <= 126 ? ch - 32 : 31; }
static void line(const char *msg, int y, unsigned color) {
    int length = 0;
    for (const char *p = msg; *p; p++)
        length += advances[glyph(*p)];
    if (!length)
        return;
    int size = unit;
    if (length * size > vinfo.xres * 990)
        size = vinfo.xres * 990 / length;
    int start = ((int)vinfo.xres - length * size / 1080) / 2, pen = 0;
    for (; *msg; msg++) {
        int i = glyph(*msg);
        mask_text(glyphs + (i / 16) * 60 * 768 + (i % 16) * 48, 768, 48, 60,
                  start + pen * size / 1080, y - 30 * size / 1080, 48 * size / 1080,
                  60 * size / 1080, color);
        pen += advances[i];
    }
}
static void status_line(const char *msg) {
    int y = vinfo.yres * 82 / 100;
    for (int row = y - scaled(48); row <= y + scaled(48); row++)
        for (int x = 0; x < (int)vinfo.xres; x++)
            pixel(x, row, BG);
    if (*msg == '!') {
        line(msg + 1, y - scaled(19), 0xff8991);
        line("Opening PRP recovery", y + scaled(19), 0xe0e8ef);
    } else
        line(msg, y, 0xbfcdd8);
}
static unsigned tint(int x, int y) {
    static const unsigned colors[] = {0xf2fbff, 0xa1faed, 0x0dd4b8, 0x1fadf0, 0x7585ff};
    int k = ((x - 150) * 420 - (y - 360) * 155) / 196;
    if (k <= 0)
        return colors[0];
    if (k >= 1024)
        return colors[4];
    return blend(colors[k / 256], colors[k / 256 + 1], k % 256);
}
// Precompute non-background pixels once. Only touch
// the feather region on subsequent frames, including on padded scanlines.
struct sample {
    unsigned short x, y;
    unsigned char alpha, phase, power, previous;
    unsigned color;
};
static struct sample *points;
static int count;
static int prepare_mark(void) {
    int w = scaled(278), h = scaled(320);
    points = malloc((size_t)w * h * sizeof(*points));
    if (!points)
        return -1;
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            int sx = x * 624 / w, sy = y * 720 / h;
            unsigned char *m = logo + 3 * (sy * 624 + sx);
            if (m[0] || m[2])
                points[count++] = (struct sample){x, y, m[0], m[1], m[2], 0, tint(sx, sy)};
        }
    return 0;
}
static void frame(uint64_t ms, int failed, int initial) {
    int w = scaled(278), h = scaled(320);
    int left = ((int)vinfo.xres - w) / 2, top = vinfo.yres * 40 / 100 - h / 2;
    int phase = (ms % 2650) * 256 / 2650;
    int pulse[256];
    for (int i = 0; i < 256; i++) {
        int d = ((i - phase + 384) % 256) - 128;
        pulse[i] = d * d < 1024 ? (1024 - d * d) / 4 : 0;
    }
    for (int i = 0; i < count; i++) {
        struct sample p = points[i];
        int light = pulse[p.phase] * p.power / 256;
        if (!initial && p.previous == light)
            continue;
        points[i].previous = light;
        unsigned color = failed ? 0xff8991 : p.color;
        unsigned bg = blend(BG, failed ? 0xff5050 : 0x27dfee, light / 4);
        pixel(left + p.x, top + p.y, blend(bg, blend(color, 0xfaffff, light), p.alpha));
    }
}
static int boot_mode(int argc, char **argv) {
    int preview = !strcmp(argv[1], "--preview");
    int early = !strcmp(argv[1], "--root");
    if (argc < 3 || strlen(argv[2]) > 96)
        return 2;
    char msg[98];
    strcpy(msg, argv[2]);
    int frames = 0;
    signal(SIGTERM, boot_signal);
    signal(SIGINT, boot_signal);
    int switching = 0;
    if (preview) {
        if (argc != 6)
            return 2;
        vinfo.xres = atoi(argv[3]);
        vinfo.yres = atoi(argv[4]);
        frames = atoi(argv[5]);
        if (vinfo.xres > 8192 || vinfo.yres > 8192 || frames < 1)
            return 2;
        vinfo.red = (struct fb_bitfield){16, 8, 0};
        vinfo.green = (struct fb_bitfield){8, 8, 0};
        vinfo.blue = (struct fb_bitfield){0, 8, 0};
        bytes_per_pixel = 4;
        finfo.line_length = vinfo.xres * 4;
        screensize = (long)vinfo.yres * finfo.line_length;
        fb_mem = calloc(1, screensize);
        if (!fb_mem)
            return 1;
    } else if (splash_init(argc > 3 ? argv[3] : NULL))
        return 1;
    int rc = 1;
    if (vinfo.xres < 160 || vinfo.yres < 160)
        goto out;
    unit = vinfo.xres;
    if (unit > vinfo.yres * 3 / 4)
        unit = vinfo.yres * 3 / 4;
    if (unit > 1440)
        unit = 1440;
    glyphs = decode(atlas_png, sizeof atlas_png, 768, 360, 1);
    word = decode(title_png, sizeof title_png, 512, 112, 1);
    logo = decode(feathers_png, sizeof feathers_png, 624, 720, 3);
    // A fast root mount can finish during PNG decoding. Complete its first
    // frame within the bounded shutdown window instead of leaving a blank panel.
    if ((!early && stopping) || prepare_mark())
        goto out;
    free(logo);
    logo = NULL;
    // Build a packed scanline once. Respect the active page, xoffset and pitch.
    size_t len = (size_t)vinfo.xres * bytes_per_pixel;
    char *row = malloc(len);
    if (!row)
        goto out;
    unsigned bg = pack_pixel(BG);
    for (size_t x = 0; x < len; x += bytes_per_pixel)
        memcpy(row + x, &bg, bytes_per_pixel);
    for (unsigned y = 0; (early || !stopping) && y < vinfo.yres; y++)
        memcpy(fb_mem + (size_t)(y + vinfo.yoffset) * finfo.line_length +
                   vinfo.xoffset * bytes_per_pixel,
               row, len);
    free(row);
    if (!early && stopping)
        goto out;
    mask_text(word, 512, 512, 112, ((int)vinfo.xres - scaled(256)) / 2,
              vinfo.yres * 40 / 100 + scaled(190), scaled(256), scaled(56), 0xf3f8ff);
    status_line(msg);
    uint64_t start = uptime_ms();
    for (int n = 0; !stopping || (early && n == 0); n++) {
        uint64_t now = uptime_ms();
        if (preview) {
            if (n >= frames)
                break;
        } else if (now - start > 180000)
            break;
        else if (early) {
            if (!switching && access("/tmp/peacock-switching", F_OK) == 0) {
                switching = 1;
                status_line("Switching root");
            }
        } else {
            char next[97];
            ssize_t len = recv(0, next, 96, MSG_DONTWAIT);
            if (len > 0) {
                next[len] = 0;
                strcpy(msg, next);
                status_line(msg);
            } else if (len == 0 || (errno != EAGAIN && errno != EINTR))
                break;
        }
        frame(preview ? (uint64_t)n * 1000 / 30 : now, msg[0] == '!', n == 0);
        if (preview) {
            if (fwrite(fb_mem, 1, screensize, stdout) != (size_t)screensize)
                break;
            continue;
        }
        if (!stopping || early)
            ioctl(fb_fd, FBIOPAN_DISPLAY, &vinfo);
        uint64_t elapsed = uptime_ms() - now;
        if (!stopping && elapsed < 33)
            usleep((33 - elapsed) * 1000);
    }
    rc = 0;
out:
    free(points);
    free(logo);
    free(word);
    free(glyphs);
    if (preview)
        free(fb_mem);
    else
        splash_close();
    return rc;
}
