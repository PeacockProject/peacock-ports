#include "capabilities.h"
#include "sb_theme.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#include "toml.h"

static void copy_str(char *dst, size_t dstsz, toml_datum_t d) {
    if (d.ok && d.u.s) {
        snprintf(dst, dstsz, "%s", d.u.s);
        free(d.u.s);
    }
}

static void copy_key(char *dst, size_t dstsz, toml_table_t *tab, const char *key) {
    toml_datum_t d = toml_string_in(tab, key);
    copy_str(dst, dstsz, d);
}

static void trim_inplace(char *s) {
    if (!s) return;
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ' || s[n - 1] == '\t')) {
        s[--n] = '\0';
    }
    char *p = s;
    while (*p == ' ' || *p == '\t') p++;
    if (p != s) memmove(s, p, strlen(p) + 1);
}

static void default_label(const char *id, char *out, size_t outsz) {
    size_t j = 0;
    bool upper = true;
    for (size_t i = 0; id && id[i] && j + 1 < outsz; i++) {
        unsigned char c = (unsigned char)id[i];
        if (c == '.' || c == '_' || c == '-' || c == ' ') {
            if (j > 0 && out[j - 1] != ' ') out[j++] = ' ';
            upper = true;
            continue;
        }
        out[j++] = upper ? (char)toupper(c) : (char)tolower(c);
        upper = false;
    }
    while (j > 0 && out[j - 1] == ' ') j--;
    out[j] = '\0';
    if (j == 0) snprintf(out, outsz, "CAPABILITY");
}

sb_status_t sb_status_parse(const char *s) {
    if (!s || !*s) return SB_STATUS_UNKNOWN;
    if (!strcasecmp(s, "present") || !strcasecmp(s, "ok") || !strcasecmp(s, "works") ||
        !strcasecmp(s, "yes") || !strcasecmp(s, "supported") || !strcasecmp(s, "stable") ||
        !strcasecmp(s, "working")) {
        return SB_STATUS_PRESENT;
    }
    if (!strcasecmp(s, "partial") || !strcasecmp(s, "wip") || !strcasecmp(s, "testing") ||
        !strcasecmp(s, "degraded") || !strcasecmp(s, "limited")) {
        return SB_STATUS_PARTIAL;
    }
    if (!strcasecmp(s, "absent") || !strcasecmp(s, "none") || !strcasecmp(s, "no") ||
        !strcasecmp(s, "missing") || !strcasecmp(s, "broken") || !strcasecmp(s, "unsupported")) {
        return SB_STATUS_ABSENT;
    }
    return SB_STATUS_UNKNOWN;
}

sb_result_t sb_result_parse(const char *s) {
    if (!s || !*s) return SB_RESULT_UNTESTED;
    if (!strcasecmp(s, "pass") || !strcasecmp(s, "passed") || !strcasecmp(s, "ok") ||
        !strcasecmp(s, "verified") || !strcasecmp(s, "present")) {
        return SB_RESULT_PASS;
    }
    if (!strcasecmp(s, "fail") || !strcasecmp(s, "failed") || !strcasecmp(s, "error") ||
        !strcasecmp(s, "absent")) {
        return SB_RESULT_FAIL;
    }
    if (!strcasecmp(s, "info") || !strcasecmp(s, "telemetry") || !strcasecmp(s, "skip") ||
        !strcasecmp(s, "skipped") || !strcasecmp(s, "unknown")) {
        return SB_RESULT_INFO;
    }
    if (!strcasecmp(s, "running")) return SB_RESULT_RUNNING;
    return SB_RESULT_UNTESTED;
}

const char *sb_status_name(sb_status_t s) {
    switch (s) {
        case SB_STATUS_PRESENT: return "PRESENT";
        case SB_STATUS_PARTIAL: return "PARTIAL";
        case SB_STATUS_ABSENT: return "ABSENT";
        default: return "UNKNOWN";
    }
}

const char *sb_result_name(sb_result_t r) {
    switch (r) {
        case SB_RESULT_RUNNING: return "RUNNING";
        case SB_RESULT_PASS: return "PASS";
        case SB_RESULT_FAIL: return "FAIL";
        case SB_RESULT_INFO: return "INFO";
        default: return "UNTESTED";
    }
}

uint32_t sb_status_color(sb_status_t s) {
    switch (s) {
        case SB_STATUS_PRESENT: return SB_GREEN;
        case SB_STATUS_PARTIAL: return SB_YELLOW;
        case SB_STATUS_ABSENT: return SB_RED;
        default: return SB_FAINT;
    }
}

uint32_t sb_result_color(sb_result_t r) {
    switch (r) {
        case SB_RESULT_PASS: return SB_GREEN;
        case SB_RESULT_FAIL: return SB_RED;
        case SB_RESULT_INFO: return SB_CYAN;
        case SB_RESULT_RUNNING: return SB_YELLOW;
        default: return SB_ORANGE;
    }
}

static void cap_defaults(sb_cap_t *cap) {
    memset(cap, 0, sizeof(*cap));
    cap->declared = SB_STATUS_UNKNOWN;
    cap->result = SB_RESULT_UNTESTED;
}

static void add_error_cap(sb_caps_t *out, const char *summary) {
    if (out->n_caps >= SB_MAX_CAPS) return;
    sb_cap_t *cap = &out->caps[out->n_caps++];
    cap_defaults(cap);
    snprintf(cap->id, sizeof(cap->id), "capabilities.error");
    snprintf(cap->label, sizeof(cap->label), "CAPABILITIES");
    snprintf(cap->kind, sizeof(cap->kind), "generic");
    snprintf(cap->glyph, sizeof(cap->glyph), "sphere");
    snprintf(cap->status, sizeof(cap->status), "absent");
    cap->declared = SB_STATUS_ABSENT;
    snprintf(cap->summary, sizeof(cap->summary), "%s", summary ? summary : "capabilities.toml unavailable");
    snprintf(cap->detail, sizeof(cap->detail), "%s",
             "The validation UI could not load the device capability map. "
             "Check /etc/prp/capabilities.toml.");
    snprintf(cap->test, sizeof(cap->test), "generic");
}

/* Map a capability kind to one of the four SourceBox primitives when the
 * device map does not name a glyph explicitly. */
static const char *default_glyph(const char *kind) {
    if (!strcasecmp(kind, "display") || !strcasecmp(kind, "touch") ||
        !strcasecmp(kind, "camera") || !strcasecmp(kind, "audio") ||
        !strcasecmp(kind, "sound")) {
        return "whitecube"; /* human interface */
    }
    if (!strcasecmp(kind, "usb") || !strcasecmp(kind, "gpu") ||
        !strcasecmp(kind, "3d") || !strcasecmp(kind, "video") ||
        !strcasecmp(kind, "compute")) {
        return "cube"; /* compute / data */
    }
    if (!strcasecmp(kind, "modem") || !strcasecmp(kind, "wifi") ||
        !strcasecmp(kind, "wlan") || !strcasecmp(kind, "cellular") ||
        !strcasecmp(kind, "bluetooth") || !strcasecmp(kind, "bt") ||
        !strcasecmp(kind, "gps") || !strcasecmp(kind, "gnss")) {
        return "cone"; /* radios / spatial */
    }
    return "sphere"; /* system state */
}

static void parse_cap_table(sb_cap_t *cap, toml_table_t *tab, int index) {
    cap_defaults(cap);
    copy_key(cap->id, sizeof(cap->id), tab, "id");
    copy_key(cap->label, sizeof(cap->label), tab, "label");
    copy_key(cap->kind, sizeof(cap->kind), tab, "kind");
    copy_key(cap->glyph, sizeof(cap->glyph), tab, "glyph");
    copy_key(cap->status, sizeof(cap->status), tab, "status");
    copy_key(cap->summary, sizeof(cap->summary), tab, "summary");
    copy_key(cap->detail, sizeof(cap->detail), tab, "detail");
    copy_key(cap->test, sizeof(cap->test), tab, "test");
    copy_key(cap->test_label, sizeof(cap->test_label), tab, "test_label");
    copy_key(cap->test_cmd, sizeof(cap->test_cmd), tab, "test_cmd");

    if (!cap->id[0]) snprintf(cap->id, sizeof(cap->id), "cap.%d", index);
    if (!cap->kind[0]) snprintf(cap->kind, sizeof(cap->kind), "generic");
    trim_inplace(cap->glyph);
    if (!cap->glyph[0] || (strcasecmp(cap->glyph, "cube") &&
                           strcasecmp(cap->glyph, "sphere") &&
                           strcasecmp(cap->glyph, "cone") &&
                           strcasecmp(cap->glyph, "whitecube"))) {
        snprintf(cap->glyph, sizeof(cap->glyph), "%s", default_glyph(cap->kind));
    }
    if (!cap->status[0]) snprintf(cap->status, sizeof(cap->status), "unknown");
    cap->declared = sb_status_parse(cap->status);

    if (!cap->label[0]) default_label(cap->id, cap->label, sizeof(cap->label));
    trim_inplace(cap->label);
    trim_inplace(cap->summary);
    trim_inplace(cap->detail);

    if (!cap->test[0]) {
        if (!strcasecmp(cap->kind, "display")) snprintf(cap->test, sizeof(cap->test), "display");
        else if (!strcasecmp(cap->kind, "touch")) snprintf(cap->test, sizeof(cap->test), "touch");
        else if (!strcasecmp(cap->kind, "camera")) snprintf(cap->test, sizeof(cap->test), "camera");
        else if (!strcasecmp(cap->kind, "video")) snprintf(cap->test, sizeof(cap->test), "video");
        else if (!strcasecmp(cap->kind, "usb")) snprintf(cap->test, sizeof(cap->test), "usb");
        else if (!strcasecmp(cap->kind, "gpu")) snprintf(cap->test, sizeof(cap->test), "gpu");
        else if (!strcasecmp(cap->kind, "modem")) snprintf(cap->test, sizeof(cap->test), "modem");
        else if (!strcasecmp(cap->kind, "wifi")) snprintf(cap->test, sizeof(cap->test), "wifi");
        else if (!strcasecmp(cap->kind, "cellular")) snprintf(cap->test, sizeof(cap->test), "cellular");
        else if (!strcasecmp(cap->kind, "bluetooth")) snprintf(cap->test, sizeof(cap->test), "bluetooth");
        else if (!strcasecmp(cap->kind, "audio")) snprintf(cap->test, sizeof(cap->test), "audio");
        else if (!strcasecmp(cap->kind, "sensors")) snprintf(cap->test, sizeof(cap->test), "sensors");
        else if (!strcasecmp(cap->kind, "gps")) snprintf(cap->test, sizeof(cap->test), "gps");
        else if (!strcasecmp(cap->kind, "battery")) snprintf(cap->test, sizeof(cap->test), "battery");
        else snprintf(cap->test, sizeof(cap->test), "generic");
    }

    toml_array_t *info = toml_array_in(tab, "info");
    if (info) {
        int n = toml_array_nelem(info);
        if (n > SB_MAX_INFO) n = SB_MAX_INFO;
        for (int i = 0; i < n; i++) {
            toml_datum_t d = toml_string_at(info, i);
            if (d.ok && d.u.s) {
                snprintf(cap->info[cap->n_info], sizeof(cap->info[0]), "%s", d.u.s);
                trim_inplace(cap->info[cap->n_info]);
                free(d.u.s);
                if (cap->info[cap->n_info][0]) cap->n_info++;
            }
        }
    }
}

bool sb_caps_load(sb_caps_t *out, const char *path) {
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    snprintf(out->name, sizeof(out->name), "Unknown device");
    snprintf(out->codename, sizeof(out->codename), "-");
    snprintf(out->soc, sizeof(out->soc), "unknown");
    snprintf(out->arch, sizeof(out->arch), "unknown");
    snprintf(out->kernel, sizeof(out->kernel), "unknown");
    snprintf(out->variant, sizeof(out->variant), "validation");
    snprintf(out->path, sizeof(out->path), "%s", path ? path : "");

    if (!path || !*path) {
        snprintf(out->error, sizeof(out->error), "no capabilities path");
        add_error_cap(out, out->error);
        return false;
    }

    FILE *fp = fopen(path, "r");
    if (!fp) {
        snprintf(out->error, sizeof(out->error), "cannot open %s", path);
        add_error_cap(out, out->error);
        return false;
    }

    char errbuf[160] = {0};
    toml_table_t *root = toml_parse_file(fp, errbuf, sizeof(errbuf));
    fclose(fp);
    if (!root) {
        snprintf(out->error, sizeof(out->error), "parse: %s",
                 errbuf[0] ? errbuf : "invalid TOML");
        add_error_cap(out, out->error);
        return false;
    }

    toml_table_t *dev = toml_table_in(root, "device");
    if (dev) {
        copy_key(out->name, sizeof(out->name), dev, "name");
        copy_key(out->codename, sizeof(out->codename), dev, "codename");
        copy_key(out->soc, sizeof(out->soc), dev, "soc");
        copy_key(out->arch, sizeof(out->arch), dev, "arch");
        copy_key(out->kernel, sizeof(out->kernel), dev, "kernel");
        copy_key(out->variant, sizeof(out->variant), dev, "variant");
        copy_key(out->notes, sizeof(out->notes), dev, "notes");
    }

    toml_array_t *caps = toml_array_in(root, "capability");
    if (!caps) caps = toml_array_in(root, "capabilities");
    if (caps) {
        int n = toml_array_nelem(caps);
        for (int i = 0; i < n && out->n_caps < SB_MAX_CAPS; i++) {
            toml_table_t *tab = toml_table_at(caps, i);
            if (!tab) continue;
            parse_cap_table(&out->caps[out->n_caps], tab, out->n_caps);
            if (!out->caps[out->n_caps].id[0]) continue;
            out->n_caps++;
        }
    }

    toml_free(root);

    if (out->n_caps == 0) {
        snprintf(out->error, sizeof(out->error), "no [[capability]] entries in %s", path);
        add_error_cap(out, out->error);
        return false;
    }
    if (!out->name[0]) snprintf(out->name, sizeof(out->name), "Unknown device");
    return true;
}

const char *sb_caps_default_path(char *buf, size_t bufsz) {
    const char *env = getenv("PRP_CAPABILITIES");
    if (env && *env) {
        snprintf(buf, bufsz, "%s", env);
        return buf;
    }
    static const char *const paths[] = {
        "/etc/prp/capabilities.toml",
        "/etc/peacock/capabilities.toml",
        "/mnt/prp_rootfs/etc/prp/capabilities.toml",
        "/mnt/prp_rootfs/etc/peacock/capabilities.toml",
        "capabilities.toml",
        NULL
    };
    for (int i = 0; paths[i]; i++) {
        if (access(paths[i], R_OK) == 0) {
            snprintf(buf, bufsz, "%s", paths[i]);
            return buf;
        }
    }
    snprintf(buf, bufsz, "%s", "/etc/prp/capabilities.toml");
    return buf;
}
