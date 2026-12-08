// PRP fbdev backend for LVGL.
// LVGL renders RGB565 (LV_COLOR_FORMAT_DEFAULT=RGB565, 16bpp); the flush converts
// to the framebuffer's native 16/24/32-bpp layout.

#include "prp_fbdev.h"

#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

static prp_fbdev_t g_fb;

#ifdef PRP_BENCH
#include <time.h>
static prp_fbdev_stats_t g_stats;

void prp_fbdev_stats_reset(void) {
    memset(&g_stats, 0, sizeof(g_stats));
}

void prp_fbdev_stats_get(prp_fbdev_stats_t *out) {
    if(out) *out = g_stats;
}
#endif

static inline uint32_t scale_chan(uint32_t v, uint32_t in_bits, uint32_t out_bits) {
    if(in_bits == 0 || out_bits == 0) return 0;
    const uint32_t in_max = (1u << in_bits) - 1u;
    const uint32_t out_max = (1u << out_bits) - 1u;
    return (v * out_max + in_max / 2u) / in_max;
}

static inline uint32_t get_r565(uint16_t c) { return (c >> 11) & 0x1Fu; }
static inline uint32_t get_g565(uint16_t c) { return (c >> 5) & 0x3Fu; }
static inline uint32_t get_b565(uint16_t c) { return c & 0x1Fu; }

static inline uint32_t pack_pixel(const prp_fbdev_t *fb, uint16_t rgb565) {
    uint32_t r = scale_chan(get_r565(rgb565), 5, fb->rlen);
    uint32_t g = scale_chan(get_g565(rgb565), 6, fb->glen);
    uint32_t b = scale_chan(get_b565(rgb565), 5, fb->blen);
    /*
     * Many Android-era fbdev drivers expose a "transp" bitfield but it's either
     * ignored by the display engine or can be reported inconsistently. Setting
     * alpha to a non-zero value has caused visible color artifacts on some devices
     * (e.g. full-screen red tint). For PRP we prefer deterministic RGB output,
     * so we always write alpha as 0.
     */
    uint32_t a = 0;

    uint32_t out = 0;
    out |= (r & ((1u << fb->rlen) - 1u)) << fb->roff;
    out |= (g & ((1u << fb->glen) - 1u)) << fb->goff;
    out |= (b & ((1u << fb->blen) - 1u)) << fb->boff;
    if(fb->alen) out |= (a & ((1u << fb->alen) - 1u)) << fb->aoff;
    return out;
}

// RGB565 -> native framebuffer pixel, precomputed once at init. The old flush
// ran three integer divisions (scale_chan takes runtime bit counts, so the
// compiler cannot turn them into shifts) per pixel, per duplicated row; a
// full-screen 2x flush spent well over 100 ms doing arithmetic. 256 KiB of
// BSS is cheap next to LVGL's pool; pages are only touched for colors used.
static uint32_t g_pal32[65536];
static bool g_pal32_ready;

static void build_palette(const prp_fbdev_t *fb) {
    g_pal32_ready = false;
    if(fb->bpp != 24 && fb->bpp != 32) return;
    for(uint32_t c = 0; c < 65536u; c++) {
        g_pal32[c] = pack_pixel(fb, (uint16_t)c);
    }
    g_pal32_ready = true;
}

bool prp_fbdev_init(prp_fbdev_t *fb, const char *path) {
    if(!fb || !path) return false;
    memset(fb, 0, sizeof(*fb));

    int fd = open(path, O_RDWR | O_CLOEXEC);
    if(fd < 0) {
        perror("prp_fbdev: open");
        return false;
    }

    struct fb_fix_screeninfo finfo;
    struct fb_var_screeninfo vinfo;
    if(ioctl(fd, FBIOGET_FSCREENINFO, &finfo) != 0) {
        perror("prp_fbdev: FBIOGET_FSCREENINFO");
        close(fd);
        return false;
    }
    if(ioctl(fd, FBIOGET_VSCREENINFO, &vinfo) != 0) {
        perror("prp_fbdev: FBIOGET_VSCREENINFO");
        close(fd);
        return false;
    }

    uint32_t mem_len = (uint32_t)finfo.smem_len;
    uint8_t *mem = mmap(NULL, mem_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if(mem == MAP_FAILED) {
        perror("prp_fbdev: mmap");
        close(fd);
        return false;
    }

    fb->fd = fd;
    fb->mem = mem;
    fb->mem_len = mem_len;
    fb->width = vinfo.xres;
    fb->height = vinfo.yres;
    fb->bpp = vinfo.bits_per_pixel;
    fb->line_length = (uint32_t)finfo.line_length;
    fb->xoffset = vinfo.xoffset;
    fb->yoffset = vinfo.yoffset;

    fb->roff = vinfo.red.offset;
    fb->rlen = vinfo.red.length;
    fb->goff = vinfo.green.offset;
    fb->glen = vinfo.green.length;
    fb->boff = vinfo.blue.offset;
    fb->blen = vinfo.blue.length;
    fb->aoff = vinfo.transp.offset;
    fb->alen = vinfo.transp.length;

    // Keep a global for the LVGL flush callback.
    g_fb = *fb;
    build_palette(&g_fb);

    // Debug: write fb format info for on-device troubleshooting.
    FILE *df = fopen("/tmp/prp-gui-fbinfo.txt", "w");
    if(df) {
        fprintf(df, "path=%s\n", path);
        fprintf(df, "xres=%u yres=%u xoff=%u yoff=%u bpp=%u line_len=%u smem_len=%u\n",
                vinfo.xres, vinfo.yres, vinfo.xoffset, vinfo.yoffset, vinfo.bits_per_pixel,
                (unsigned)finfo.line_length, (unsigned)finfo.smem_len);
        fprintf(df, "red off=%u len=%u\n", vinfo.red.offset, vinfo.red.length);
        fprintf(df, "green off=%u len=%u\n", vinfo.green.offset, vinfo.green.length);
        fprintf(df, "blue off=%u len=%u\n", vinfo.blue.offset, vinfo.blue.length);
        fprintf(df, "transp off=%u len=%u\n", vinfo.transp.offset, vinfo.transp.length);
        fclose(df);
    }

    return fb->width > 0 && fb->height > 0 && fb->line_length > 0;
}

void prp_fbdev_deinit(prp_fbdev_t *fb) {
    if(!fb) return;
    if(fb->mem && fb->mem_len) {
        munmap(fb->mem, fb->mem_len);
    }
    if(fb->fd > 0) close(fb->fd);
    memset(fb, 0, sizeof(*fb));
    memset(&g_fb, 0, sizeof(g_fb));
}

static inline uint8_t *row_ptr(const prp_fbdev_t *fb, int32_t x, int32_t y) {
    uint32_t bytespp = fb->bpp / 8u;
    uint32_t px_off = (uint32_t)(x + (int32_t)fb->xoffset);
    uint32_t py_off = (uint32_t)(y + (int32_t)fb->yoffset);
    uint32_t off = py_off * fb->line_length + px_off * bytespp;
    if(off >= fb->mem_len) return NULL;
    return fb->mem + off;
}

void prp_fbdev_clear(prp_fbdev_t *fb, uint16_t rgb565) {
    if(!fb || !fb->mem || fb->width == 0 || fb->height == 0 || fb->line_length == 0) return;
    const uint32_t bytespp = fb->bpp / 8u;
    if(bytespp == 0) return;

    const uint32_t px = fb->width;
    const uint32_t packed = pack_pixel(fb, rgb565);

    for(uint32_t y = 0; y < fb->height; y++) {
        uint8_t *dst = row_ptr(fb, 0, (int32_t)y);
        if(!dst) break;
        if(fb->bpp == 16) {
            uint16_t *d16 = (uint16_t *)dst;
            const uint16_t p16 = (uint16_t)packed;
            for(uint32_t x = 0; x < px; x++) d16[x] = p16;
        } else if(fb->bpp == 32) {
            uint32_t *d32 = (uint32_t *)dst;
            for(uint32_t x = 0; x < px; x++) d32[x] = packed;
        } else if(fb->bpp == 24) {
            const uint8_t b0 = (uint8_t)(packed & 0xFFu);
            const uint8_t b1 = (uint8_t)((packed >> 8) & 0xFFu);
            const uint8_t b2 = (uint8_t)((packed >> 16) & 0xFFu);
            for(uint32_t x = 0; x < px; x++) {
                dst[x * 3 + 0] = b0;
                dst[x * 3 + 1] = b1;
                dst[x * 3 + 2] = b2;
            }
        } else {
            // Unknown bpp: safest is a zero-fill of the active line region.
            memset(dst, 0, (size_t)px * (size_t)bytespp);
        }
    }
    // Make sure the display sees the new contents promptly.
    (void)msync(fb->mem, fb->mem_len, MS_SYNC);
}

// Integer upscale factor (1 = render 1:1). When >1, LVGL renders at a logical
// resolution and each logical pixel is written as a factor×factor block.
static int g_scale = 1;
void prp_fbdev_set_scale(int factor) { g_scale = (factor < 1) ? 1 : factor; }

// Scratch line for the upscale path: one logical row converted to native
// framebuffer pixels, reused for every duplicated physical row.
static uint8_t *g_line_buf;
static size_t g_line_cap;

static uint8_t *line_reserve(size_t need) {
    if(need > g_line_cap) {
        uint8_t *p = (uint8_t *)realloc(g_line_buf, need);
        if(!p) return NULL;
        g_line_buf = p;
        g_line_cap = need;
    }
    return g_line_buf;
}

static void flush_impl(lv_display_t *disp, const lv_area_t *area, uint8_t *px_map) {
    const prp_fbdev_t *fb = &g_fb;
    /* v9 renders RGB565: reinterpret the draw buffer as native-order 16-bit
     * pixels (lv_color16_t is a bitfield struct with no `.full` in 9.6). */
    const uint16_t *color_p = (const uint16_t *)px_map;
    if(!fb->mem || fb->width == 0 || fb->height == 0) {
        lv_display_flush_ready(disp);
        return;
    }

    if(area->x2 < 0 || area->y2 < 0 || area->x1 > (int32_t)fb->width - 1 || area->y1 > (int32_t)fb->height - 1) {
        lv_display_flush_ready(disp);
        return;
    }

    int32_t x1 = area->x1 < 0 ? 0 : area->x1;
    int32_t y1 = area->y1 < 0 ? 0 : area->y1;
    int32_t x2 = area->x2 > (int32_t)fb->width - 1 ? (int32_t)fb->width - 1 : area->x2;
    int32_t y2 = area->y2 > (int32_t)fb->height - 1 ? (int32_t)fb->height - 1 : area->y2;

    const int32_t w = (x2 - x1 + 1);
    if(w <= 0) {
        lv_display_flush_ready(disp);
        return;
    }

    // 24/32bpp framebuffers convert every source pixel through the palette.
    // (16bpp is assumed to already be RGB565.)
    if((fb->bpp == 24 || fb->bpp == 32) && !g_pal32_ready) build_palette(fb);

    // Upscale path: LVGL rendered at a logical resolution; write each logical
    // pixel as a g_scale×g_scale block. area/color_p are in logical coords.
    // Convert each logical row once into a scratch line, then duplicate that
    // line with memcpy — the old code repacked and bounds-checked every
    // physical pixel.
    if(g_scale > 1) {
        const int s = g_scale;
        const uint32_t bytespp = fb->bpp / 8u;
        if(bytespp == 0) {
            lv_display_flush_ready(disp);
            return;
        }

        const int32_t fx = x1 * s;
        const size_t line_px = (size_t)w * (size_t)s;
        const size_t line_bytes = line_px * bytespp;

        int32_t copy_px = (int32_t)line_px;
        if(fx >= (int32_t)fb->width) {
            lv_display_flush_ready(disp);
            return;
        }
        if(fx + copy_px > (int32_t)fb->width) copy_px = (int32_t)fb->width - fx;
        if(copy_px <= 0) {
            lv_display_flush_ready(disp);
            return;
        }
        const size_t copy_bytes = (size_t)copy_px * bytespp;

        uint8_t *line = line_reserve(line_bytes);
        if(!line) {
            lv_display_flush_ready(disp);
            return;
        }

        for(int32_t ly = y1; ly <= y2; ly++) {
            if(fb->bpp == 32) {
                uint32_t *out = (uint32_t *)line;
                for(int32_t lx = 0; lx < w; lx++) {
                    const uint32_t p = g_pal32[color_p[lx]];
                    for(int k = 0; k < s; k++) *out++ = p;
                }
            } else if(fb->bpp == 24) {
                uint8_t *out = line;
                for(int32_t lx = 0; lx < w; lx++) {
                    const uint32_t p = g_pal32[color_p[lx]];
                    for(int k = 0; k < s; k++) {
                        *out++ = (uint8_t)(p & 0xFFu);
                        *out++ = (uint8_t)((p >> 8) & 0xFFu);
                        *out++ = (uint8_t)((p >> 16) & 0xFFu);
                    }
                }
            } else if(fb->bpp == 16) {
                uint16_t *out = (uint16_t *)line;
                for(int32_t lx = 0; lx < w; lx++) {
                    const uint16_t c = color_p[lx];
                    for(int k = 0; k < s; k++) *out++ = c;
                }
            } else {
                break;   // unsupported bpp
            }

            const int32_t fy0 = ly * s;
            for(int sy = 0; sy < s; sy++) {
                const int32_t fy = fy0 + sy;
                if(fy >= (int32_t)fb->height) break;
                uint8_t *dst = row_ptr(fb, fx, fy);
                if(!dst) break;
                if((size_t)(dst - fb->mem) + copy_bytes > fb->mem_len) break;
                memcpy(dst, line, copy_bytes);
            }
            color_p += w;
        }
        lv_display_flush_ready(disp);
        return;
    }

    // Fast path: framebuffer is RGB565 and LVGL is RGB565.
    if(fb->bpp == 16) {
        for(int32_t y = y1; y <= y2; y++) {
            uint8_t *dst = row_ptr(fb, x1, y);
            if(!dst) break;
            const size_t bytes = (size_t)w * 2u;
            if((size_t)(dst - fb->mem) + bytes > fb->mem_len) break;
            memcpy(dst, (const void *)color_p, bytes);
            color_p += w;
        }
        lv_display_flush_ready(disp);
        return;
    }

    // Common Android path: framebuffer is 32bpp (ARGB/XRGB), LVGL is RGB565.
    if(fb->bpp == 32) {
        for(int32_t y = y1; y <= y2; y++) {
            uint8_t *dst = row_ptr(fb, x1, y);
            if(!dst) break;
            const size_t bytes = (size_t)w * 4u;
            if((size_t)(dst - fb->mem) + bytes > fb->mem_len) break;
            uint32_t *dst32 = (uint32_t *)dst;
            for(int32_t x = 0; x < w; x++) {
                dst32[x] = g_pal32[color_p[x]];
            }
            color_p += w;
        }
        lv_display_flush_ready(disp);
        return;
    }

    // 24bpp: pack into 3 bytes per pixel in little-endian order.
    if(fb->bpp == 24) {
        for(int32_t y = y1; y <= y2; y++) {
            uint8_t *dst = row_ptr(fb, x1, y);
            if(!dst) break;
            const size_t bytes = (size_t)w * 3u;
            if((size_t)(dst - fb->mem) + bytes > fb->mem_len) break;
            for(int32_t x = 0; x < w; x++) {
                const uint32_t p = g_pal32[color_p[x]];
                // This assumes packed 24bpp in the lower 24 bits.
                dst[x * 3 + 0] = (uint8_t)(p & 0xFFu);
                dst[x * 3 + 1] = (uint8_t)((p >> 8) & 0xFFu);
                dst[x * 3 + 2] = (uint8_t)((p >> 16) & 0xFFu);
            }
            color_p += w;
        }
        lv_display_flush_ready(disp);
        return;
    }

    // Unsupported format: just mark flush complete.
    lv_display_flush_ready(disp);
}

void prp_fbdev_flush(lv_display_t *disp, const lv_area_t *area, uint8_t *px_map) {
#ifdef PRP_BENCH
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    flush_impl(disp, area, px_map);
    clock_gettime(CLOCK_MONOTONIC, &t1);

    int64_t dus = (int64_t)(t1.tv_sec - t0.tv_sec) * 1000000 +
                  (int64_t)(t1.tv_nsec - t0.tv_nsec) / 1000;
    uint64_t us = dus > 0 ? (uint64_t)dus : 0;
    g_stats.calls++;
    g_stats.us_total += us;
    if(us > g_stats.us_max) g_stats.us_max = us;
    if(area) {
        int32_t w = area->x2 - area->x1 + 1;
        int32_t h = area->y2 - area->y1 + 1;
        if(w > 0 && h > 0) {
            g_stats.pixels += (uint64_t)w * (uint64_t)h *
                              (uint64_t)g_scale * (uint64_t)g_scale;
        }
    }
#else
    flush_impl(disp, area, px_map);
#endif
}
