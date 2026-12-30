// Host-only regression test. No display or privileged device access needed.
// cc -O2 tests/boot-splash.c -lm -o /tmp/test-splash && /tmp/test-splash
#define main splash_cli
#include "../base/peacock-splash/splash.c"
#undef main
#include <assert.h>

static void verify(int bpp) {
    bytes_per_pixel = bpp / 8;
    vinfo.xres = 360;
    vinfo.yres = 780;
    vinfo.xoffset = 5;
    vinfo.yoffset = 787;
    vinfo.bits_per_pixel = bpp;
    vinfo.red = (struct fb_bitfield){bpp == 16 ? 11 : 16, bpp == 16 ? 5 : 8, 0};
    vinfo.green = (struct fb_bitfield){bpp == 16 ? 5 : 8, bpp == 16 ? 6 : 8, 0};
    vinfo.blue = (struct fb_bitfield){0, bpp == 16 ? 5 : 8, 0};
    finfo.line_length = 373 * bytes_per_pixel + 3;
    screensize = (vinfo.yres + vinfo.yoffset + 1) * finfo.line_length;
    fb_mem = malloc(screensize);
    memset(fb_mem, 0x55, screensize);
    unit = vinfo.xres;
    count = 0;
    assert(prepare_mark() == 0);
    frame(0, 0, 1);
    char *previous = malloc(screensize);
    memcpy(previous, fb_mem, screensize);
    frame(745, 0, 0);
    assert(memcmp(previous, fb_mem, screensize) != 0);
    frame(2650, 0, 0);
    assert(memcmp(previous, fb_mem, screensize) == 0);
    status_line("Starting Plasma Mobile");
    status_line("!Boot failed. Debian timed out.");
    frame(2100, 1, 1);
    pixel(0, 0, 0xff0000);
    unsigned value = 0;
    size_t start = vinfo.yoffset * finfo.line_length + vinfo.xoffset * bytes_per_pixel;
    memcpy(&value, fb_mem + start, bytes_per_pixel);
    assert(value == (bpp == 16 ? 0xf800 : 0xff0000));
    for (long off=0; off<screensize; ++off) {
        unsigned row=off/finfo.line_length, x=off%finfo.line_length;
        if (row < vinfo.yoffset || row >= vinfo.yoffset+vinfo.yres ||
            x < vinfo.xoffset*bytes_per_pixel || x >= (vinfo.xoffset+vinfo.xres)*bytes_per_pixel)
            assert(fb_mem[off] == 0x55);
    }
    free(previous);
    free(fb_mem);
    free(points);
}

int main(void) {
    logo = decode(feathers_png, sizeof feathers_png, 624, 720, 3);
    glyphs = decode(atlas_png, sizeof atlas_png, 768, 360, 1);
    verify(16);
    verify(24);
    verify(32);
    free(logo);
    free(glyphs);
    return 0;
}
