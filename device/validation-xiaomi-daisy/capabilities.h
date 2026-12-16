/*
 * capabilities.toml — the per-device hardware map consumed by the validation
 * UI.
 *
 * The file lives in the device port (peacock-ports/device/<device>/) and is
 * installed into a validation image at /etc/prp/capabilities.toml. The schema
 * is intentionally small and test-oriented:
 *
 *   schema = 1
 *
 *   [device]
 *   name = "Xiaomi Mi A2 Lite"
 *   codename = "daisy"
 *   soc = "Qualcomm Snapdragon 625 (MSM8953)"
 *   arch = "aarch64"
 *   kernel = "linux-xiaomi-daisy"
 *   variant = "validation"
 *
 *   [[capability]]
 *   id = "display"
 *   label = "DISPLAY"
 *   kind = "display"          # selector: display touch camera usb gpu
 *                             # video modem wifi cellular bluetooth audio
 *                             # sensors gps battery generic
 *   glyph = "whitecube"       # SourceBox primitive: cube sphere cone whitecube
 *   status = "present"        # present | partial | absent | unknown
 *   summary = "5.84\" IPS // 1080x2280"
 *   detail = "ILI7807 FHD+ panel via MSM DRM"
 *   test = "display"          # builtin test id, "cmd", or "auto"
 *   test_label = "RUN PANEL TEST"
 *   test_cmd = "..."          # used when test = "cmd"; print RESULT:PASS/FAIL/INFO
 *   info = ["Driver: msm-drm", "Bus: DSI"]
 *
 * Multiple cameras are simply multiple [[capability]] entries with ids like
 * camera.rear.1 ... camera.rear.4 and camera.front.
 */
#ifndef SB_CAPABILITIES_H
#define SB_CAPABILITIES_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define SB_MAX_CAPS 32
#define SB_MAX_INFO 6
#define SB_TEST_CMD_MAX 768

typedef enum {
    SB_STATUS_PRESENT = 0,
    SB_STATUS_PARTIAL,
    SB_STATUS_ABSENT,
    SB_STATUS_UNKNOWN
} sb_status_t;

typedef enum {
    SB_RESULT_UNTESTED = 0,
    SB_RESULT_RUNNING,
    SB_RESULT_PASS,
    SB_RESULT_FAIL,
    SB_RESULT_INFO
} sb_result_t;

typedef struct {
    char id[48];
    char label[48];
    char kind[24];
    char glyph[16];
    char status[16];
    sb_status_t declared;
    char summary[160];
    char detail[256];
    char test[40];
    char test_label[48];
    char test_cmd[SB_TEST_CMD_MAX];
    char info[SB_MAX_INFO][192];
    int n_info;

    /* Runtime state, not parsed from TOML. */
    sb_result_t result;
    char result_note[160];
    uint32_t tested_ms;
} sb_cap_t;

typedef struct {
    char name[72];
    char codename[40];
    char soc[96];
    char arch[32];
    char kernel[72];
    char variant[48];
    char notes[256];

    sb_cap_t caps[SB_MAX_CAPS];
    int n_caps;

    char path[256];
    char error[192];
} sb_caps_t;

/* Load a capabilities file. Always fills out with safe defaults; returns false
 * when the file is missing or cannot be parsed (out->error says why). */
bool sb_caps_load(sb_caps_t *out, const char *path);

/* Default search: explicit CLI path, PRP_CAPABILITIES, /etc/prp/capabilities.toml,
 * /etc/peacock/capabilities.toml, ./capabilities.toml, mounted PRP rootfs. */
const char *sb_caps_default_path(char *buf, size_t bufsz);

sb_status_t sb_status_parse(const char *s);
sb_result_t sb_result_parse(const char *s);
const char *sb_status_name(sb_status_t s);
const char *sb_result_name(sb_result_t r);
uint32_t sb_status_color(sb_status_t s);
uint32_t sb_result_color(sb_result_t r);

#endif /* SB_CAPABILITIES_H */
