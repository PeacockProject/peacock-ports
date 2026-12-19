// PeacockOS first-boot OOBE wizard (see oobe_wizard.h). Chrome/styling shared in spirit with the
// PRP install wizard; the middle pages render one flavor configure.toml oobe-stage each, and the
// Progress page applies the blueprint by forking `peacock-oobe --apply` and parsing its
// STEP/PROGRESS/LOG/DONE/ERROR protocol. SDL sim (no /sbin/peacock-oobe) mocks the apply.

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <net/if.h>

#define LV_CONF_INCLUDE_SIMPLE 1
#include "lvgl/lvgl.h"

#include "prp_theme.h"
#include "oobe_wizard.h"
#include "blueprint.h"
#include "prp_net_ui.h"

extern char **environ;

LV_FONT_DECLARE(pk_serif_30);
LV_FONT_DECLARE(pk_serif_44);
LV_FONT_DECLARE(pk_mono_16);
LV_FONT_DECLARE(pk_mono_20);

/* Legacy global OOBE state. peacock-init now passes a per-flavor path via
 * cfg.answers_file; this default remains for direct/simulator invocations. */
#define OOBE_STATE_DIR "/var/lib/peacock/oobe"
#define OOBE_ANSWERS   OOBE_STATE_DIR "/answers.toml"

static struct {
    oobe_cfg_t cfg;
    int bridge, paired, forwarding;
    unsigned revision;
    lv_obj_t *pair_label;
    char code[32], error[180], step[200];
    lv_timer_t *bridge_timer;
    int page, n_stages;       // pages: 0=welcome, 1=network, 2..n+1=stage, n+2=confirm, n+3=progress, n+4=done
    int margin, gap;
    const lv_font_t *f_title, *f_body, *f_small;

    lv_obj_t *root, *title, *stepind, *content, *footer, *back, *back_lbl, *next, *next_lbl, *kb;

    bp_blueprint *bp;
    bp_answers *ans;
    const bp_stage *ord[64];  // visible (wizard-page) stages
    const bp_stage *all[64];  // full phase order, including hidden apply-only stages
    int n_all;

    // widgets of the current stage page, for capture
    lv_obj_t *bp_w[24];
    const bp_field *bp_f[24];
    int n_bp_w;

    // captured passwords — applied via --secret, never written to the answers store
    char sec_k[8][32];
    char sec_v[8][160];
    int n_sec;

    lv_obj_t *bar, *log;
    char log_buf[4096];       // rolling tail; package managers print far more than the old 2 KB cap
    lv_timer_t *prog_timer;
    int prog_i;
    int in_poll, log_dirty;   // coalesce label updates while draining the apply pipe

    int apply_fd;
    pid_t apply_pid;
    char ibuf[1024];
    size_t ilen;
    // Bit i set = the user edited W.ord[i]'s answers, so it must stay pending across a Retry.
    unsigned long long stage_edited;

    // network/connectivity gate (page 1): the wifi connect status line + a poll timer that watches
    // for connectivity and kicks the fetch once online. net_kicked_fetch guards a one-shot fork.
    lv_obj_t *net_status;
    lv_timer_t *net_gate_timer;
    int net_kicked_fetch;

    // background configure.toml + catalog fetch (NEVER block the LVGL thread on the network)
    pid_t fetch_pid;
    lv_timer_t *fetch_timer;
    int fetch_stage;          // 0 = configure.toml, 1 = shared desktop/login catalog
    // fetch retry/backoff: a DHCP or mirror hiccup right after association must not strand the user
    // on "couldn't reach setup" for the whole session.
    int fetch_tries;
    int fetch_retry_pending;
    lv_timer_t *fetch_retry_timer;
    // Whether the configure blueprint was actually fetched+parsed. If it never loaded (offline,
    // fetch failed) the OOBE accomplished nothing real, so we exit non-zero → peacock-init does NOT
    // mark .done and re-runs the OOBE next boot instead of bricking into an unconfigured flavor.
    int bp_ready;
} W;

static int clampi(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }
#define PAGE_WELCOME 0
#define PAGE_NETWORK 1
#define FIRST_STAGE_PAGE 2
static int PAGE_CONFIRM(void) { return FIRST_STAGE_PAGE + W.n_stages; }
static int PAGE_PROGRESS(void) { return PAGE_CONFIRM() + 1; }
static int PAGE_DONE(void) { return PAGE_CONFIRM() + 2; }

/* Split the phase order into visible wizard pages and the full apply order. Hidden stages are
 * implementation details (native repo setup, mobile autologin): the wizard never shows a page for
 * them, but `--apply` still runs them in order. */
static void build_stage_order(void) {
    W.n_all = W.bp ? (int)bp_phase_order(W.bp, BP_PHASE_OOBE, W.all) : 0;
    W.n_stages = 0;
    for(int i = 0; i < W.n_all && W.n_stages < 64; i++)
        if(!W.all[i]->hidden) W.ord[W.n_stages++] = W.all[i];
}

static void render_page(void);
static void start_fetch_if_needed(void);
static void render_network(void);
static void fetch_poll_cb(lv_timer_t *t);
static void set_footer(bool show_back, const char *next_txt, bool footer_visible);

/* "online" = an IPv4 default route exists via a real network link. A bare "any interface has an
 * IP" check is wrong on PeacockOS: the RNDIS debug gadget (usb0, 172.16.42.1) is up on every
 * boot and looked like internet, so the one-shot blueprint fetch fired before Wi-Fi associated
 * and never retried. Parse /proc/net/route: destination 00000000, RTF_UP|RTF_GATEWAY, and skip
 * the usb* gadget / loopback. Covers connect-on-boot Wi-Fi and an in-OOBE connect. */
static int net_is_online(void) {
    FILE *f = fopen("/proc/net/route", "r");
    if(!f) return 0;
    char line[256];
    int online = 0;
    if(!fgets(line, sizeof line, f)) { fclose(f); return 0; } /* header */
    while(fgets(line, sizeof line, f)) {
        char iface[64];
        unsigned long dest, gw, flags;
        if(sscanf(line, "%63s %lx %lx %lx", iface, &dest, &gw, &flags) != 4) continue;
        (void)gw;
        if(dest != 0) continue;                        /* not a default route */
        if(!(flags & 0x1)) continue;                   /* RTF_UP */
        if(!(flags & 0x2)) continue;                   /* RTF_GATEWAY */
        if(strncmp(iface, "usb", 3) == 0) continue;    /* RNDIS debug gadget, not internet */
        if(strncmp(iface, "lo", 2) == 0) continue;
        online = 1; break;
    }
    fclose(f);
    return online;
}

static void desktop_start(lv_obj_t *header);
static void desktop_stop(void);

static void wizard_close(void) {
    desktop_stop();
    if(W.prog_timer) { lv_timer_del(W.prog_timer); W.prog_timer = NULL; }
    if(W.net_gate_timer) { lv_timer_del(W.net_gate_timer); W.net_gate_timer = NULL; }
    if(W.fetch_timer) { lv_timer_del(W.fetch_timer); W.fetch_timer = NULL; }
    if(W.fetch_retry_timer) { lv_timer_del(W.fetch_retry_timer); W.fetch_retry_timer = NULL; }
    if(W.fetch_pid > 0) { int st; kill(W.fetch_pid, SIGTERM); waitpid(W.fetch_pid, &st, 0); W.fetch_pid = 0; }
    if(W.apply_fd >= 0) { close(W.apply_fd); W.apply_fd = -1; }
    if(W.apply_pid > 0) { int st; kill(W.apply_pid, SIGTERM); waitpid(W.apply_pid, &st, 0); W.apply_pid = 0; }
    if(W.root) { lv_obj_del(W.root); W.root = NULL; }
    if(W.bp) { bp_free(W.bp); W.bp = NULL; }
    if(W.ans) { bp_answers_free(W.ans); W.ans = NULL; }
}

/* ---- style helpers (mirrors prp_wizard.c) ---- */
static void style_card(lv_obj_t *o) {
    lv_obj_set_style_bg_color(o, lv_color_hex(PK_PANEL), 0);
    lv_obj_set_style_bg_opa(o, LV_OPA_COVER, 0);
    lv_obj_set_style_border_color(o, lv_color_hex(PK_LINE), 0);
    lv_obj_set_style_border_width(o, 1, 0);
    lv_obj_set_style_radius(o, 12, 0);
}
static void style_btn(lv_obj_t *btn, lv_obj_t *lbl, bool primary) {
    lv_obj_set_style_bg_color(btn, lv_color_hex(primary ? PK_PANEL : PK_PANEL2), 0);
    lv_obj_set_style_bg_opa(btn, LV_OPA_COVER, 0);
    lv_obj_set_style_border_color(btn, lv_color_hex(primary ? PK_TEAL : PK_LINE), 0);
    lv_obj_set_style_border_width(btn, primary ? 2 : 1, 0);
    lv_obj_set_style_radius(btn, 12, 0);
    lv_obj_set_style_bg_color(btn, lv_color_hex(PK_TEALDK), LV_STATE_PRESSED);
    if(lbl) lv_obj_set_style_text_color(lbl, lv_color_hex(primary ? PK_CREAM : PK_DIM), 0);
}
static lv_obj_t *mk_label(lv_obj_t *p, const char *txt, const lv_font_t *f, uint32_t color) {
    lv_obj_t *l = lv_label_create(p);
    lv_label_set_text(l, txt);
    lv_obj_set_style_text_font(l, f, 0);
    lv_obj_set_style_text_color(l, lv_color_hex(color), 0);
    return l;
}
static lv_obj_t *mk_field_label(lv_obj_t *p, const char *txt) {
    return mk_label(p, txt, W.f_small, PK_DIM);
}

/* ---- keyboard wiring ---- */
static void kb_show_for(lv_obj_t *ta) {
    lv_keyboard_set_textarea(W.kb, ta);
    lv_obj_clear_flag(W.kb, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(W.kb);
}
static void ta_event_cb(lv_event_t *e) {
    lv_event_code_t code = lv_event_get_code(e);
    lv_obj_t *ta = lv_event_get_target(e);
    if(code == LV_EVENT_FOCUSED || code == LV_EVENT_CLICKED) {
        /* Clicked matters after the keyboard's own hide button: LVGL only sends FOCUSED when the
         * tapped object changes, and the same textarea is still the last one pressed. */
        kb_show_for(ta);
    } else if(code == LV_EVENT_DEFOCUSED) {
        lv_obj_add_flag(W.kb, LV_OBJ_FLAG_HIDDEN);
        lv_keyboard_set_textarea(W.kb, NULL);
    }
}
static void kb_event_cb(lv_event_t *e) {
    lv_event_code_t code = lv_event_get_code(e);
    if(code == LV_EVENT_READY || code == LV_EVENT_CANCEL) {
        lv_obj_add_flag(W.kb, LV_OBJ_FLAG_HIDDEN);
    }
}
static lv_obj_t *mk_dropdown(const char *label, const char *opts) {
    lv_obj_t *wrap = lv_obj_create(W.content);
    lv_obj_set_width(wrap, lv_pct(100));
    lv_obj_set_height(wrap, LV_SIZE_CONTENT);
    lv_obj_set_style_bg_opa(wrap, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(wrap, 0, 0);
    lv_obj_set_style_pad_all(wrap, 0, 0);
    lv_obj_set_style_pad_row(wrap, 4, 0);
    lv_obj_set_flex_flow(wrap, LV_FLEX_FLOW_COLUMN);
    lv_obj_clear_flag(wrap, LV_OBJ_FLAG_SCROLLABLE);
    mk_field_label(wrap, label);
    lv_obj_t *dd = lv_dropdown_create(wrap);
    lv_dropdown_set_options(dd, opts && *opts ? opts : "(not set)");
    lv_obj_set_width(dd, lv_pct(100));
    lv_obj_set_style_text_font(dd, W.f_body, 0);
    lv_obj_set_style_text_font(dd, W.f_body == &pk_mono_20 ? &lv_font_montserrat_20
                                                                : &lv_font_montserrat_16,
                               LV_PART_INDICATOR);
    return dd;
}
static lv_obj_t *mk_textfield(const char *label, const char *placeholder, bool password) {
    lv_obj_t *wrap = lv_obj_create(W.content);
    lv_obj_set_width(wrap, lv_pct(100));
    lv_obj_set_height(wrap, LV_SIZE_CONTENT);
    lv_obj_set_style_bg_opa(wrap, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(wrap, 0, 0);
    lv_obj_set_style_pad_all(wrap, 0, 0);
    lv_obj_set_style_pad_row(wrap, 4, 0);
    lv_obj_set_flex_flow(wrap, LV_FLEX_FLOW_COLUMN);
    lv_obj_clear_flag(wrap, LV_OBJ_FLAG_SCROLLABLE);
    mk_field_label(wrap, label);
    lv_obj_t *ta = lv_textarea_create(wrap);
    lv_textarea_set_one_line(ta, true);
    lv_textarea_set_placeholder_text(ta, placeholder);
    lv_textarea_set_password_mode(ta, password);
    lv_obj_set_width(ta, lv_pct(100));
    lv_obj_set_style_text_font(ta, W.f_body, 0);
    lv_obj_add_event_cb(ta, ta_event_cb, LV_EVENT_FOCUSED, NULL);
    lv_obj_add_event_cb(ta, ta_event_cb, LV_EVENT_DEFOCUSED, NULL);
    lv_obj_add_event_cb(ta, ta_event_cb, LV_EVENT_CLICKED, NULL);
    return ta;
}
static lv_obj_t *mk_toggle(const char *label, bool on) {
    lv_obj_t *wrap = lv_obj_create(W.content);
    lv_obj_set_width(wrap, lv_pct(100));
    lv_obj_set_height(wrap, LV_SIZE_CONTENT);
    lv_obj_set_style_bg_opa(wrap, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(wrap, 0, 0);
    lv_obj_set_style_pad_all(wrap, 0, 0);
    lv_obj_set_style_pad_row(wrap, 4, 0);
    lv_obj_set_flex_flow(wrap, LV_FLEX_FLOW_COLUMN);
    lv_obj_clear_flag(wrap, LV_OBJ_FLAG_SCROLLABLE);
    mk_field_label(wrap, label);
    lv_obj_t *sw = lv_switch_create(wrap);
    lv_obj_set_size(sw, clampi(W.cfg.screen_h / 22, 64, 110),
                    clampi(W.cfg.screen_h / 32, 36, 56));
    lv_obj_set_style_bg_color(sw, lv_color_hex(PK_PANEL2), LV_PART_MAIN);
    lv_obj_set_style_bg_opa(sw, LV_OPA_COVER, LV_PART_MAIN);
    lv_obj_set_style_border_width(sw, 1, LV_PART_MAIN);
    lv_obj_set_style_border_color(sw, lv_color_hex(PK_LINE), LV_PART_MAIN);
    lv_obj_set_style_bg_color(sw, lv_color_hex(PK_TEAL),
                              LV_PART_INDICATOR | LV_STATE_CHECKED);
    lv_obj_set_style_bg_opa(sw, LV_OPA_COVER,
                            LV_PART_INDICATOR | LV_STATE_CHECKED);
    lv_obj_set_style_bg_color(sw, lv_color_hex(PK_CREAM), LV_PART_KNOB);
    if(on) lv_obj_add_state(sw, LV_STATE_CHECKED);
    return sw;
}

/* ---- polymorphic blueprint fields (from P1) ---- */
static void dropdown_select_in(lv_obj_t *dd, const char *opts, const char *val) {
    if(!dd || !opts || !val || !*val) return;
    int idx = 0;
    for(const char *p = opts; p; ) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        if(strlen(val) == len && strncmp(p, val, len) == 0) { lv_dropdown_set_selected(dd, idx); return; }
        idx++;
        p = nl ? nl + 1 : NULL;
    }
}
static void render_stage_fields(const bp_stage *st) {
    W.n_bp_w = 0;
    for(size_t i = 0; i < st->n_fields; i++) {
        const bp_field *f = &st->fields[i];
        if(!bp_when_eval(f->when, W.ans)) continue;
        const char *cur = f->key ? bp_answers_get(W.ans, f->key) : NULL;
        char *defv = bp_expand(f->def ? f->def : "", W.ans);
        const char *initv = (cur && *cur) ? cur : defv;
        lv_obj_t *w = NULL;
        switch(f->type) {
            case BP_FIELD_DROPDOWN:
                w = mk_dropdown(f->label, f->options);
                dropdown_select_in(w, f->options, initv);
                break;
            case BP_FIELD_TOGGLE:
                w = mk_toggle(f->label, initv && (!strcmp(initv, "true") || !strcmp(initv, "1")));
                break;
            case BP_FIELD_PASSWORD:
                w = mk_textfield(f->label, f->placeholder ? f->placeholder : "", true);
                break;
            case BP_FIELD_TEXT:
                w = mk_textfield(f->label, f->placeholder ? f->placeholder : "", false);
                if(initv && *initv) lv_textarea_set_text(w, initv);
                break;
            case BP_FIELD_INFO:
                mk_label(W.content, f->label, W.f_body, PK_DIM);
                break;
        }
        free(defv);
        if(w && f->key && W.n_bp_w < 24) { W.bp_w[W.n_bp_w] = w; W.bp_f[W.n_bp_w] = f; W.n_bp_w++; }
    }
}
/* Returns 0 to block advancing (validation failed). Passwords go to secrets, not the store. */
static int capture_stage_fields(void) {
    int changed = 0, cur_idx = -1;
    const bp_stage *cur_stage = NULL;
    if(W.page >= FIRST_STAGE_PAGE && W.page < PAGE_CONFIRM()) {
        cur_idx = W.page - FIRST_STAGE_PAGE;
        cur_stage = W.ord[cur_idx];
    }
    for(int i = 0; i < W.n_bp_w; i++) {
        const bp_field *f = W.bp_f[i];
        char val[256] = "";
        if(f->type == BP_FIELD_DROPDOWN)
            lv_dropdown_get_selected_str(W.bp_w[i], val, sizeof val);
        else if(f->type == BP_FIELD_TOGGLE)
            snprintf(val, sizeof val, "%s",
                     lv_obj_has_state(W.bp_w[i], LV_STATE_CHECKED) ? "true" : "false");
        else
            snprintf(val, sizeof val, "%s", lv_textarea_get_text(W.bp_w[i]));
        if(f->required && !*val) return 0;
        if(!bp_validate(f->validate, val)) return 0;
        if(f->type == BP_FIELD_PASSWORD) {
            int found = -1;
            for(int s = 0; s < W.n_sec; s++) if(!strcmp(W.sec_k[s], f->key)) { found = s; break; }
            if(found < 0 && W.n_sec < 8) { found = W.n_sec++; snprintf(W.sec_k[found], sizeof W.sec_k[found], "%s", f->key); }
            if(found >= 0) snprintf(W.sec_v[found], sizeof W.sec_v[found], "%s", val);
            changed = 1; /* passwords are never stored, so we cannot compare — re-run the stage */
        } else {
            const char *old = bp_answers_get(W.ans, f->key);
            if(!old || strcmp(old, val) != 0) changed = 1;
            bp_answers_set(W.ans, f->key, val);
        }
    }
    /* If the user actually edited a stage after an earlier partial apply, mark it pending so the
     * retry re-applies the new answer instead of skipping it as already done. */
    if(changed && cur_stage && cur_stage->id) {
        bp_set_stage_status(W.ans, cur_stage->id, "pending");
        if(cur_idx >= 0 && cur_idx < 64) W.stage_edited |= 1ULL << cur_idx;
    }
    return 1;
}

/* ---- pages ---- */
static void render_welcome(void) {
    char line[240];
    const char *dev = (W.cfg.device_name && *W.cfg.device_name) ? W.cfg.device_name : "this device";
    const char *flav = (W.cfg.flavor_name && *W.cfg.flavor_name) ? W.cfg.flavor_name : "PeacockOS";
    snprintf(line, sizeof line,
             "Let's set up PeacockOS on %s. A few quick questions and the %s desktop will be ready.",
             dev, flav);
    lv_obj_t *b = mk_label(W.content, line, W.f_small, PK_DIM);
    lv_obj_set_width(b, lv_pct(100));
    lv_label_set_long_mode(b, LV_LABEL_LONG_WRAP);
}

/* ---- network / connectivity gate (page 1) ---- */
static void net_wifi_btn_cb(lv_event_t *e) {
    (void)e;
    /* Full-screen scan/connect overlay (vendored prp_net_ui), driving peacock-net. On "Done" it
     * closes back to this page; the gate timer below then sees the new connection. */
    prp_net_ui_show(W.cfg.screen_w, W.cfg.screen_h, W.cfg.scale_pct, NULL);
}

/* Poll connectivity while on the network page: once online AND the clock is
 * valid, kick the blueprint fetch; reflect the daemons' state in the status
 * line and gate the footer's Continue button. peacock-net and peacock-ntp run
 * asynchronously, so this page can open while Wi-Fi is still associating or
 * NTP is still landing. */
#define NETD_STATE "/run/peacock/netd.state"
#define TIMED_STATE "/run/peacock/timed.state"

/* TLS verification needs a real date. With no writable RTC the base starts at
 * 1970 and peacock-ntp sets the clock; 2024-01-01 is a safe floor. */
static int clock_is_valid(void) {
    return time(NULL) >= (time_t)1704067200;
}

/* Read one key=value line from a daemon's atomically-replaced state file. */
static int read_state_file(const char *path, const char *key, char *out, size_t cap) {
    FILE *f = fopen(path, "r");
    if(!f) return 0;
    char line[256];
    size_t klen = strlen(key);
    int found = 0;
    while(fgets(line, sizeof line, f)) {
        if(strncmp(line, key, klen) != 0 || line[klen] != '=') continue;
        char *v = line + klen + 1;
        size_t n = strcspn(v, "\r\n");
        if(n >= cap) n = cap - 1;
        memcpy(out, v, n);
        out[n] = '\0';
        found = 1;
        break;
    }
    fclose(f);
    return found;
}

static int read_netd_state(const char *key, char *out, size_t cap) {
    return read_state_file(NETD_STATE, key, out, cap);
}

/* Clock state moved to peacock-ntp's timed.state when NTP was split out of
 * peacock-net. Bases from before the split reported time=synced inside
 * netd.state, so fall back to that field when timed.state is absent. */
static int read_time_state(char *out, size_t cap) {
    if(read_state_file(TIMED_STATE, "state", out, cap)) return 1;
    return read_netd_state("time", out, cap);
}

static void net_gate_tick(lv_timer_t *t) {
    (void)t;
    if(W.page != PAGE_NETWORK) {
        if(W.net_gate_timer) { lv_timer_del(W.net_gate_timer); W.net_gate_timer = NULL; }
        return;
    }
    char phase[32] = "", tstate[32] = "";
    int have_daemon = read_netd_state("phase", phase, sizeof phase);
    read_time_state(tstate, sizeof tstate);
    int daemon_online = have_daemon && strcmp(phase, "online") == 0;
    int online = W.forwarding || daemon_online || net_is_online() || prp_net_ui_connected();
    int time_ok = clock_is_valid() || strcmp(tstate, "synced") == 0;
    if(online && time_ok) start_fetch_if_needed();
    int fetch_done = (W.net_kicked_fetch && W.fetch_pid == 0 && !W.fetch_retry_pending);

    const char *msg; const char *next_txt = "Continue"; int show_next = 1;
    uint32_t scol = PK_DIM;
    if(W.bp_ready) {
        msg = "Connected. Your setup is ready.";
    } else if(!online) {
        if(!strcmp(phase, "starting")) msg = "Starting the network...";
        else if(!strcmp(phase, "connecting")) msg = "Connecting to saved Wi-Fi...";
        else if(!strcmp(phase, "no-interface")) { msg = "Wi-Fi hardware not found."; scol = PK_ERROR; }
        else if(!strcmp(phase, "failed")) { msg = "Couldn't connect. Pick a network below."; scol = PK_ERROR; }
        else msg = "Connect to Wi-Fi to download your setup.";
        show_next = 0;
    } else if(!time_ok) {
        if(!strcmp(tstate, "failed")) { msg = "Connected. Clock sync failed, retrying..."; scol = PK_WARN; }
        else if(!strcmp(tstate, "syncing")) msg = "Connected. Setting the clock...";
        else msg = "Connected. Waiting for the clock...";
        show_next = 0;
    } else if(W.fetch_retry_pending) {
        msg = "Couldn't reach setup. Retrying...";
        scol = PK_WARN;
        show_next = 0;
    } else if(!fetch_done) {
        msg = "Connected. Loading your setup...";
        show_next = 0;
    } else {
        /* online and clock-valid, but the fetch failed (no blueprint / unreachable mirror). Let
         * them through; the OOBE exits non-zero so peacock-init re-runs it next boot. */
        msg = "Couldn't reach setup. Continue and it'll retry on the next boot.";
        next_txt = "Continue anyway";
        scol = PK_WARN;
    }
    if(W.net_status) {
        lv_label_set_text(W.net_status, msg);
        lv_obj_set_style_text_color(W.net_status, lv_color_hex(scol), 0);
    }
    if(W.next_lbl) lv_label_set_text(W.next_lbl, next_txt);
    if(W.next) {
        if(show_next) lv_obj_clear_flag(W.next, LV_OBJ_FLAG_HIDDEN);
        else          lv_obj_add_flag(W.next, LV_OBJ_FLAG_HIDDEN);
    }
}

static void render_network(void) {
    lv_obj_t *d = mk_label(W.content, "PeacockOS downloads your setup over the internet. "
                           "Connect to Wi-Fi to continue.", W.f_small, PK_DIM);
    lv_obj_set_width(d, lv_pct(100));
    lv_label_set_long_mode(d, LV_LABEL_LONG_WRAP);

    lv_obj_t *wbtn = lv_btn_create(W.content);
    lv_obj_set_width(wbtn, lv_pct(100));
    lv_obj_set_height(wbtn, clampi(W.cfg.screen_h / 15, 56, 120));
    lv_obj_t *wl = mk_label(wbtn, "Connect to Wi-Fi", W.f_body, PK_CREAM);
    lv_obj_center(wl);
    style_btn(wbtn, wl, true);
    lv_obj_add_event_cb(wbtn, net_wifi_btn_cb, LV_EVENT_CLICKED, NULL);

    W.net_status = mk_label(W.content, "", W.f_small, PK_DIM);
    lv_obj_set_width(W.net_status, lv_pct(100));
    lv_label_set_long_mode(W.net_status, LV_LABEL_LONG_WRAP);

    if(!W.net_gate_timer) W.net_gate_timer = lv_timer_create(net_gate_tick, 500, NULL);
    net_gate_tick(NULL); /* immediate first update so the page isn't blank for 500ms */
}

static void render_stage(int idx) {
    const bp_stage *st = W.ord[idx];
    if(st->description) {
        lv_obj_t *d = mk_label(W.content, st->description, W.f_small, PK_DIM);
        lv_obj_set_width(d, lv_pct(100));
        lv_label_set_long_mode(d, LV_LABEL_LONG_WRAP);
    }
    render_stage_fields(st);
}

static void summary_row_cb(lv_event_t *e) {
    int stage = (int)(intptr_t)lv_event_get_user_data(e);
    if(stage < 0 || stage >= W.n_stages) return;
    W.page = FIRST_STAGE_PAGE + stage;
    render_page();
}

/* First visible stage page whose fields include key, or -1 when the key only lives in an
 * apply-only hidden stage. Those summary rows stay non-clickable. */
static int visible_stage_for_key(const char *key) {
    if(!W.bp || !key) return -1;
    for(int s = 0; s < W.n_stages; s++) {
        const bp_stage *st = W.ord[s];
        if(!st) continue;
        for(size_t i = 0; i < st->n_fields; i++) {
            const bp_field *f = &st->fields[i];
            if(f->key && strcmp(f->key, key) == 0) return s;
        }
    }
    return -1;
}

static int visible_stage_for_password(void) {
    if(!W.bp) return -1;
    for(int s = 0; s < W.n_stages; s++) {
        const bp_stage *st = W.ord[s];
        if(!st) continue;
        for(size_t i = 0; i < st->n_fields; i++)
            if(st->fields[i].type == BP_FIELD_PASSWORD) return s;
    }
    return -1;
}

/* Blueprint values store raw option ids for a few fixed choices. Show the human form in the
 * summary without rewriting the stored answer that apply uses. */
static const char *summary_value(const char *v) {
    if(!v || !*v) return "Not set";
    if(strcmp(v, "none") == 0) return "None";
    if(strcmp(v, "true") == 0) return "On";
    if(strcmp(v, "false") == 0) return "Off";
    return v;
}

static void summary_row(const char *k, const char *v, int stage) {
    lv_obj_t *row = lv_obj_create(W.content);
    lv_obj_set_width(row, lv_pct(100));
    lv_obj_set_height(row, LV_SIZE_CONTENT);
    lv_obj_set_style_bg_opa(row, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_color(row, lv_color_hex(PK_LINE), 0);
    lv_obj_set_style_border_width(row, 1, 0);
    lv_obj_set_style_border_side(row, LV_BORDER_SIDE_BOTTOM, 0);
    lv_obj_set_style_radius(row, 0, 0);
    lv_obj_set_style_pad_hor(row, 0, 0);
    lv_obj_set_style_pad_ver(row, clampi(W.gap, 8, 14), 0);
    lv_obj_set_style_pad_column(row, 10, 0);
    lv_obj_set_flex_flow(row, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(row, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_clear_flag(row, LV_OBJ_FLAG_SCROLLABLE);
    if(stage >= 0) {
        lv_obj_set_style_bg_color(row, lv_color_hex(PK_PANEL2), LV_STATE_PRESSED);
        lv_obj_set_style_bg_opa(row, LV_OPA_COVER, LV_STATE_PRESSED);
        lv_obj_set_style_border_color(row, lv_color_hex(PK_TEAL), LV_STATE_PRESSED);
        lv_obj_add_event_cb(row, summary_row_cb, LV_EVENT_CLICKED, (void *)(intptr_t)stage);
    } else {
        lv_obj_clear_flag(row, LV_OBJ_FLAG_CLICKABLE);
    }
    lv_obj_t *kl = mk_field_label(row, k);
    lv_obj_set_width(kl, lv_pct(42));
    lv_obj_t *vl = mk_label(row, summary_value(v), W.f_body, PK_CREAM);
    lv_obj_set_flex_grow(vl, 1);
    lv_label_set_long_mode(vl, LV_LABEL_LONG_DOT);
}

/* Resolve a stored answer key to its blueprint field label, across every stage including hidden
 * apply-only ones, so the confirm page never exposes schema keys like "dm" or "host". */
static const char *bp_field_label_for_key(const char *key) {
    if(!W.bp || !key) return NULL;
    for(size_t s = 0; s < W.bp->n_stages; s++) {
        const bp_stage *st = &W.bp->stages[s];
        for(size_t i = 0; i < st->n_fields; i++) {
            const bp_field *f = &st->fields[i];
            if(f->key && strcmp(f->key, key) == 0 && f->label && *f->label) return f->label;
        }
    }
    return NULL;
}

static const char *bp_password_label(void) {
    if(!W.bp) return NULL;
    for(size_t s = 0; s < W.bp->n_stages; s++) {
        const bp_stage *st = &W.bp->stages[s];
        for(size_t i = 0; i < st->n_fields; i++) {
            const bp_field *f = &st->fields[i];
            if(f->type == BP_FIELD_PASSWORD && bp_when_eval(f->when, W.ans) &&
               f->label && *f->label) return f->label;
        }
    }
    return NULL;
}

static void render_confirm(void) {
    lv_obj_t *hint = mk_label(W.content, "Tap a row to change that answer.", W.f_small, PK_DIM);
    lv_obj_set_width(hint, lv_pct(100));
    lv_label_set_long_mode(hint, LV_LABEL_LONG_WRAP);

    /* Show every captured answer with its blueprint field label (passwords are never in the store). */
    for(size_t i = 0; i < W.ans->n; i++) {
        const char *key = W.ans->keys[i];
        const char *label = bp_field_label_for_key(key);
        summary_row(label ? label : key, W.ans->vals[i], visible_stage_for_key(key));
    }
    if(W.n_sec) {
        const char *pl = bp_password_label();
        summary_row(pl ? pl : "Password", "Set (hidden)", visible_stage_for_password());
    }
}

/* ---- progress / apply ---- */
static void log_show(void) {
    if(!W.log) return;
    lv_label_set_text(W.log, W.log_buf);
    lv_obj_t *cont = lv_obj_get_parent(W.log);
    if(cont) lv_obj_scroll_to_y(cont, LV_COORD_MAX, LV_ANIM_OFF);
}

/* Append one line, dropping the oldest lines when full. Package managers can print hundreds of
 * lines; the old snprintf-at-the-end stopped updating after 2 KB, so a busy install looked idle. */
static void wlog(const char *line) {
    const size_t cap = sizeof W.log_buf;
    size_t add = strlen(line);
    if(add > cap - 2) { line += add - (cap - 2); add = cap - 2; }
    size_t len = strlen(W.log_buf);
    while(len && len + add + 2 > cap) {
        char *nl = strchr(W.log_buf, '\n');
        size_t drop = nl ? (size_t)(nl - W.log_buf) + 1 : len;
        memmove(W.log_buf, W.log_buf + drop, len - drop + 1);
        len -= drop;
    }
    snprintf(W.log_buf + len, cap - len, "%s%s", len ? "\n" : "", line);
    W.log_dirty = 1;
    if(!W.in_poll) { log_show(); W.log_dirty = 0; }
}

static int peacock_oobe_present(void) { return access("/sbin/peacock-oobe", X_OK) == 0; }

static void apply_finish(int ok) {
    if(W.apply_fd >= 0) { close(W.apply_fd); W.apply_fd = -1; }
    if(W.apply_pid > 0) { int st; (void)waitpid(W.apply_pid, &st, WNOHANG); W.apply_pid = 0; }
    if(W.prog_timer) { lv_timer_del(W.prog_timer); W.prog_timer = NULL; }
    if(ok) { W.page = PAGE_DONE(); render_page(); return; }
    wlog("");
    wlog("Setup hit a snag. Tap Retry to try again, or Back to change answers.");
    if(W.title) lv_label_set_text(W.title, "Setup hit a snag");
    /* Keep the progress page and expose Retry/Back; the completed stages are persisted, so a retry
     * resumes at the stage that failed instead of redoing account/hostname/etc. */
    set_footer(true, "Retry", true);
}

/* Drop ANSI escapes and control bytes from package-manager output before showing it. */
static void clean_line(char *s) {
    char *w = s;
    for(char *p = s; *p; ) {
        if((unsigned char)p[0] == 0x1b && p[1] == '[') {
            p += 2;
            while(*p && !((*p >= 'A' && *p <= 'Z') || (*p >= 'a' && *p <= 'z'))) p++;
            if(*p) p++;
        } else if((unsigned char)*p < 0x20 && *p != '\t') {
            p++;
        } else {
            *w++ = *p++;
        }
    }
    *w = '\0';
}

static void parse_apply_line(char *line) {
    if(strncmp(line, "PROGRESS ", 9) == 0) {
        if(W.bar) lv_bar_set_value(W.bar, atoi(line + 9), LV_ANIM_ON);
    } else if(strncmp(line, "STEP ", 5) == 0) {
        snprintf(W.step, sizeof W.step, "%s", line + 5);
        char buf[200]; snprintf(buf, sizeof buf, "- %s", line + 5); wlog(buf);
    } else if(strncmp(line, "LOG ", 4) == 0) {
        char buf[220]; snprintf(buf, sizeof buf, "   %s", line + 4); wlog(buf);
    } else if(strcmp(line, "DONE") == 0) {
        if(W.bar) lv_bar_set_value(W.bar, 100, LV_ANIM_ON);
        apply_finish(1);
    } else if(strncmp(line, "ERROR ", 6) == 0) {
        char buf[240]; snprintf(buf, sizeof buf, "! %s", line + 6); wlog(buf);
        apply_finish(0);
    } else if(line[0]) {
        /* apk/xbps/pacman/dnf/zypper output and other stage chatter. Forward it: a long download
         * with no visible output looks hung even while it is working. */
        clean_line(line);
        if(line[0]) wlog(line);
    }
}

static void apply_poll(lv_timer_t *t) {
    (void)t;
    if(W.apply_fd < 0) return;
    char rd[1024];
    W.in_poll = 1;
    for(;;) {
        ssize_t n = read(W.apply_fd, rd, sizeof rd);
        if(n < 0) {
            if(errno == EAGAIN || errno == EWOULDBLOCK) break;
            wlog("Setup process read failed.");
            apply_finish(0);
            break;
        }
        if(n == 0) {
            wlog("Setup process exited.");
            apply_finish(0);
            break;
        }
        for(ssize_t i = 0; i < n; i++) {
            char c = rd[i];
            /* xbps and friends repaint progress with \r; split on it so each update is a line. */
            if(c == '\n' || c == '\r' || W.ilen + 1 >= sizeof W.ibuf) {
                W.ibuf[W.ilen] = '\0';
                if(W.ibuf[0]) parse_apply_line(W.ibuf);
                W.ilen = 0;
                if(W.apply_fd < 0) {
                    W.in_poll = 0;
                    if(W.log_dirty) { log_show(); W.log_dirty = 0; }
                    return;
                }
            } else {
                W.ibuf[W.ilen++] = c;
            }
        }
    }
    W.in_poll = 0;
    if(W.log_dirty) { log_show(); W.log_dirty = 0; }
}

static const char *answers_path(void) {
    return (W.cfg.answers_file && W.cfg.answers_file[0]) ? W.cfg.answers_file : OOBE_ANSWERS;
}

static int start_real_apply(void) {
    /* Never exec with a missing --base/--pubkey: fork/exec argv strings are pointers, and a NULL
     * entry silently truncates the argument list (the applier then prints usage and exits 2). */
    if(!W.bp_ready || !W.ans) { wlog("FAILED: setup blueprint not loaded"); return 0; }
    if(!W.cfg.blueprint_local &&
       (!W.cfg.blueprint_base_url || !W.cfg.blueprint_pubkey)) {
        wlog("FAILED: no blueprint source configured");
        return 0;
    }
    /* The applier saves stage_status as each stage finishes, but W.ans was loaded once when the
     * wizard started. Saving it blindly overwrites that progress with the startup copy and makes
     * every Retry re-run account/hostname/timezone from the top. Merge the on-disk statuses back in,
     * except for stages the user edited (those stay pending and re-apply). */
    bp_answers *disk = bp_answers_load(answers_path());
    for(int i = 0; i < W.n_stages && i < 64; i++) {
        if(W.stage_edited & (1ULL << i)) continue;
        const char *s = (W.ord[i] && W.ord[i]->id) ? bp_stage_status(disk, W.ord[i]->id) : NULL;
        if(s) bp_set_stage_status(W.ans, W.ord[i]->id, s);
    }
    /* Hidden stages have no page, so they can never be edited: always trust the applier's status. */
    for(int i = 0; i < W.n_all && i < 64; i++) {
        if(!W.all[i]->hidden) continue;
        const char *s = W.all[i]->id ? bp_stage_status(disk, W.all[i]->id) : NULL;
        if(s) bp_set_stage_status(W.ans, W.all[i]->id, s);
    }
    W.ans->install_done = disk->install_done;
    W.ans->oobe_done = disk->oobe_done;
    bp_answers_free(disk);
    W.stage_edited = 0;
    bp_answers_save(W.ans, answers_path());
    signal(SIGPIPE, SIG_IGN); /* a child that dies early must not kill the wizard on the secret write */
    int fds[2], sfds[2];
    if(pipe(fds) != 0) { wlog("FAILED: pipe()"); return 0; }
    if(pipe(sfds) != 0) { close(fds[0]); close(fds[1]); wlog("FAILED: secret pipe()"); return 0; }
    /* Build argv in the parent. With pthread draw units the fork child may only
     * call async-signal-safe functions, so it must not allocate or format args. */
    char *argv[48]; int ac = 0;
    argv[ac++] = "peacock-oobe"; argv[ac++] = "--apply";
    argv[ac++] = "--kind"; argv[ac++] = "oobe";
    argv[ac++] = "--root"; argv[ac++] = (char *)(W.cfg.root ? W.cfg.root : "/");
    if(W.cfg.blueprint_local) {
        argv[ac++] = "--local"; argv[ac++] = (char *)W.cfg.blueprint_local;
    } else {
        argv[ac++] = "--base"; argv[ac++] = (char *)W.cfg.blueprint_base_url;
        argv[ac++] = "--pubkey"; argv[ac++] = (char *)W.cfg.blueprint_pubkey;
    }
    argv[ac++] = "--answers"; argv[ac++] = (char *)answers_path();
    argv[ac++] = "--secret-fd"; argv[ac++] = "3";
    argv[ac] = NULL;

    pid_t pid = fork();
    if(pid < 0) {
        close(fds[0]); close(fds[1]); close(sfds[0]); close(sfds[1]);
        wlog("FAILED: fork()"); return 0;
    }
    if(pid == 0) {
        dup2(fds[1], 1); dup2(fds[1], 2);
        close(fds[0]); close(fds[1]);
        /* Secrets arrive on fd 3 as key=value lines, never in argv. */
        if(sfds[0] != 3) { if(dup2(sfds[0], 3) < 0) _exit(126); close(sfds[0]); }
        close(sfds[1]);
        execve("/proc/self/exe", argv, environ);
        _exit(127);
    }
    close(fds[1]);
    close(sfds[0]);
    if(W.n_sec > 0) {
        FILE *sf = fdopen(sfds[1], "w");
        if(sf) {
            for(int i = 0; i < W.n_sec; i++) fprintf(sf, "%s=%s\n", W.sec_k[i], W.sec_v[i]);
            fclose(sf);
        } else {
            close(sfds[1]);
        }
    } else {
        close(sfds[1]);
    }
    (void)fcntl(fds[0], F_SETFL, O_NONBLOCK);
    W.apply_fd = fds[0];
    W.apply_pid = pid;
    W.ilen = 0;
    W.prog_timer = lv_timer_create(apply_poll, 150, NULL);
    return 1;
}

static const char *k_mock[] = {
    "Creating your account", "Naming the device", "Setting timezone", "Setting locale",
    "Installing the desktop", "Finishing up",
};
static void mock_timer_cb(lv_timer_t *t) {
    const int n = (int)(sizeof k_mock / sizeof k_mock[0]);
    if(W.prog_i >= n) { lv_timer_del(t); W.prog_timer = NULL; W.page = PAGE_DONE(); render_page(); return; }
    if(W.bar) lv_bar_set_value(W.bar, (W.prog_i + 1) * 100 / n, LV_ANIM_ON);
    char buf[120]; snprintf(buf, sizeof buf, "- %s", k_mock[W.prog_i]); wlog(buf);
    W.prog_i++;
}

static void render_progress(void) {
    W.bar = lv_bar_create(W.content);
    lv_obj_set_width(W.bar, lv_pct(100));
    lv_obj_set_height(W.bar, 12);
    lv_obj_set_style_radius(W.bar, 6, 0);
    lv_obj_set_style_bg_color(W.bar, lv_color_hex(PK_PANEL2), LV_PART_MAIN);
    lv_obj_set_style_bg_color(W.bar, lv_color_hex(PK_TEAL), LV_PART_INDICATOR);
    lv_bar_set_value(W.bar, 0, LV_ANIM_OFF);

    lv_obj_t *box = lv_obj_create(W.content);
    lv_obj_set_width(box, lv_pct(100));
    lv_obj_set_flex_grow(box, 1);
    style_card(box);
    lv_obj_set_style_bg_color(box, lv_color_hex(PK_PANEL2), 0);
    lv_obj_set_style_pad_all(box, 12, 0);
    lv_obj_set_scroll_dir(box, LV_DIR_VER);
    W.log = lv_label_create(box);
    lv_obj_set_width(W.log, lv_pct(100));
    lv_label_set_long_mode(W.log, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_font(W.log, W.f_small, 0);
    lv_obj_set_style_text_color(W.log, lv_color_hex(PK_CREAM), 0);
    lv_label_set_text(W.log, "");

    W.step[0] = 0;
    W.prog_i = 0;
    W.log_buf[0] = '\0';
    W.apply_fd = -1;
    W.apply_pid = 0;
    if(peacock_oobe_present()) {
        wlog("Applying your setup...");
        if(!start_real_apply()) { wizard_close(); exit(75); } /* nothing applied → retry next boot */
    } else {
        W.prog_timer = lv_timer_create(mock_timer_cb, 600, NULL);
    }
}

static void done_close_cb(lv_event_t *e) {
    (void)e;
    int ok = W.bp_ready; /* capture before wizard_close() wipes W */
    wizard_close();
    /* EX_TEMPFAIL (75): the configure blueprint never loaded (offline / fetch failed), so nothing
     * was actually set up — exit non-zero so peacock-init does NOT write .done and re-runs the OOBE
     * next boot instead of bricking into an unconfigured flavor. */
    exit(ok ? 0 : 75);
}

static void render_done(void) {
    lv_obj_set_flex_align(W.content, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_t *b = mk_label(W.content, "Your PeacockOS desktop is configured. Tap continue to start it.",
                           W.f_small, PK_DIM);
    lv_obj_set_width(b, lv_pct(85));
    lv_label_set_long_mode(b, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_align(b, LV_TEXT_ALIGN_CENTER, 0);

    lv_obj_t *go = lv_btn_create(W.content);
    lv_obj_set_width(go, lv_pct(70));
    lv_obj_set_height(go, clampi(W.cfg.screen_h / 14, 60, 130));
    lv_obj_t *gl = mk_label(go, "Continue", W.f_body, PK_CREAM);
    lv_obj_center(gl);
    style_btn(go, gl, true);
    lv_obj_add_event_cb(go, done_close_cb, LV_EVENT_CLICKED, NULL);
}

/* ---- navigation ---- */
static int capture_page(void) {
    if(W.page >= FIRST_STAGE_PAGE && W.page < PAGE_CONFIRM()) return capture_stage_fields();
    return 1;
}
static void next_cb(lv_event_t *e) {
    (void)e;
    if(!capture_page()) return; /* validation failed — stay */
    if(W.page >= FIRST_STAGE_PAGE && W.page < PAGE_CONFIRM()) {
        // Ask again only when a selection exposes an additional question.
        const bp_stage *st = W.ord[W.page - FIRST_STAGE_PAGE];
        for(size_t i = 0; i < st->n_fields; i++) {
            const bp_field *f = &st->fields[i];
            if(!f->key || f->type == BP_FIELD_INFO || !bp_when_eval(f->when, W.ans)) continue;
            int j = 0;
            while(j < W.n_bp_w && W.bp_f[j] != f) j++;
            if(j == W.n_bp_w && j < 24) { render_page(); return; }
        }
    }
    if(W.page == PAGE_PROGRESS()) {
        /* Only reachable after apply_finish(0) exposed the Retry button. */
        if(W.apply_fd < 0) render_page();
        return;
    }
    if(W.page == PAGE_NETWORK) {
        /* Gate: advance only once the blueprint is loaded. Never walk into empty stage pages: with
         * no blueprint n_stages is 0, and the apply would launch without even a --base (the old
         * bug exec'd a truncated argv → usage + exit 2 → "Setup hit a snag"). No blueprint means
         * nothing real was configured, so exit 75 and let peacock-init retry next boot. */
        int online = net_is_online() || prp_net_ui_connected();
        int fetch_done = (W.net_kicked_fetch && W.fetch_pid == 0 && !W.fetch_retry_pending);
        if(!(W.bp_ready || (online && fetch_done))) return;
        if(!W.bp_ready) { wizard_close(); exit(75); }
        W.page++; render_page(); return;
    }
    if(W.page == PAGE_CONFIRM()) { W.page = PAGE_PROGRESS(); render_page(); return; }
    if(W.page < PAGE_DONE()) { W.page++; render_page(); }
}
static void back_cb(lv_event_t *e) {
    (void)e;
    if(W.page > 0) { W.page--; render_page(); }
}
static void set_footer(bool show_back, const char *next_txt, bool footer_visible) {
    if(footer_visible) lv_obj_clear_flag(W.footer, LV_OBJ_FLAG_HIDDEN);
    else lv_obj_add_flag(W.footer, LV_OBJ_FLAG_HIDDEN);
    if(show_back) lv_obj_clear_flag(W.back, LV_OBJ_FLAG_HIDDEN);
    else lv_obj_add_flag(W.back, LV_OBJ_FLAG_HIDDEN);
    if(next_txt) lv_label_set_text(W.next_lbl, next_txt);
}

static void render_page(void) {
    W.revision++;
    W.error[0] = 0;
    W.net_status = NULL;
    lv_obj_clear_flag(W.next, LV_OBJ_FLAG_HIDDEN);
    lv_obj_clean(W.content);
    lv_obj_scroll_to_y(W.content, 0, LV_ANIM_OFF);
    W.log = NULL; /* the label above just died; apply_poll must not touch it after a page switch */
    W.bar = NULL;
    lv_obj_set_flex_align(W.content, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START);
    lv_obj_set_scroll_dir(W.content, LV_DIR_VER);

    char ind[24];
    snprintf(ind, sizeof ind, "STEP %d / %d", W.page + 1, PAGE_DONE() + 1);
    lv_label_set_text(W.stepind, ind);

    if(W.page == PAGE_WELCOME) {
        lv_label_set_text(W.title, "Welcome to PeacockOS"); render_welcome();
        set_footer(false, "Get started", true);
    } else if(W.page == PAGE_NETWORK) {
        lv_label_set_text(W.title, "Get online"); render_network();
        set_footer(true, "Continue", true);
    } else if(W.page >= FIRST_STAGE_PAGE && W.page < PAGE_CONFIRM()) {
        const bp_stage *st = W.ord[W.page - FIRST_STAGE_PAGE];
        const char *ttl = (st && st->title && *st->title) ? st->title :
                          (st && st->id && *st->id) ? st->id : "Setup";
        lv_label_set_text(W.title, ttl);
        render_stage(W.page - FIRST_STAGE_PAGE);
        set_footer(true, "Next", true);
    } else if(W.page == PAGE_CONFIRM()) {
        lv_label_set_text(W.title, "Ready to finish setup"); render_confirm();
        set_footer(true, "Finish", true);
    } else if(W.page == PAGE_PROGRESS()) {
        lv_label_set_text(W.title, "Hang tight"); render_progress();
        set_footer(false, "", false);
    } else {
        lv_label_set_text(W.title, "You're ready to go"); render_done();
        set_footer(false, "", false);
    }
    style_btn(W.next, W.next_lbl, W.page == PAGE_CONFIRM());
}

/* Poll the background configure.toml + catalog fetch (started in start_fetch_if_needed). Loads the
 * blueprint, then fetches the shared desktop/login catalog it binds to; never blocks. Failed
 * attempts are retried with backoff (5s, 10s, 15s) before the gate offers "Continue anyway". */
#define OOBE_CONFIGURE_PATH "/tmp/oobe-configure.toml"
#define OOBE_CATALOG_PATH   "/tmp/oobe-catalog.toml"

static void fetch_spawn(void) {
    if(!(W.cfg.blueprint_base_url && W.cfg.blueprint_pubkey)) return; /* nothing to fetch */
    W.fetch_tries++;

    /* Resolve the URL in the parent. With pthread draw units, the fork child may
     * only call async-signal-safe functions until exec: no snprintf, malloc,
     * crypto or stdio. The --fetch-verify helper does the real work in a fresh
     * process (see main.c). */
    char url[700];
    const char *out = OOBE_CONFIGURE_PATH;
    if(W.fetch_stage == 0) {
        snprintf(url, sizeof url, "%s/configure.toml", W.cfg.blueprint_base_url);
    } else {
        if(!W.bp || !W.bp->catalog_file) return;
        if(bp_catalog_url(W.cfg.blueprint_base_url, W.bp->catalog_file, url, sizeof url) != 0) return;
        out = OOBE_CATALOG_PATH;
    }
    char *const argv[] = {
        (char *)"peacock-oobe", (char *)"--fetch-verify",
        url, (char *)W.cfg.blueprint_pubkey, (char *)out, NULL
    };

    W.fetch_pid = fork();
    if(W.fetch_pid == 0) {
        execve("/proc/self/exe", argv, environ);
        _exit(127);
    }
    if(W.fetch_pid < 0) { W.fetch_pid = 0; return; } /* gate retries below */
    if(!W.fetch_timer) W.fetch_timer = lv_timer_create(fetch_poll_cb, 200, NULL);
}

#define OOBE_FETCH_MAX_TRIES 4
static void fetch_retry_cb(lv_timer_t *t) {
    lv_timer_del(t);
    W.fetch_retry_timer = NULL;
    W.fetch_retry_pending = 0;
    fetch_spawn();
}

static void fetch_schedule_retry(void) {
    if(W.fetch_tries >= OOBE_FETCH_MAX_TRIES) return; /* final failure: let the gate offer Continue */
    W.fetch_retry_pending = 1;
    if(W.fetch_retry_timer) lv_timer_del(W.fetch_retry_timer);
    W.fetch_retry_timer = lv_timer_create(fetch_retry_cb, 5000 * W.fetch_tries, NULL);
}

static void fetch_poll_cb(lv_timer_t *t) {
    if(W.fetch_pid <= 0) { lv_timer_del(t); W.fetch_timer = NULL; return; }
    int st;
    if(waitpid(W.fetch_pid, &st, WNOHANG) != W.fetch_pid) return; /* still fetching */
    W.fetch_pid = 0;
    int ok = WIFEXITED(st) && WEXITSTATUS(st) == 0;
    if(ok && W.fetch_stage == 0) {
        char err[256];
        W.bp = bp_load(OOBE_CONFIGURE_PATH, err, sizeof err);
        if(W.bp && W.bp->catalog_file) {
            W.fetch_stage = 1;
            fetch_spawn(); /* keep the same poll timer for the catalog */
            return;
        }
        if(W.bp) {
            build_stage_order();
            W.bp_ready = 1;
            lv_timer_del(t); W.fetch_timer = NULL;
            if(W.page <= PAGE_NETWORK) render_page();
            return;
        }
    } else if(ok && W.fetch_stage == 1) {
        char err[256];
        if(W.bp && bp_bind_catalog(W.bp, OOBE_CATALOG_PATH, err, sizeof err) == 0) {
            if(W.ans) bp_canonicalize_catalog_answers(W.bp, W.ans);
            build_stage_order();
            W.bp_ready = 1;
            lv_timer_del(t); W.fetch_timer = NULL;
            if(W.page <= PAGE_NETWORK) render_page();
            return;
        }
    }
    fetch_schedule_retry();
    if(W.page <= PAGE_NETWORK) render_page();
}

/* Fork the configure.toml fetch+verify in a child (so the LVGL thread never blocks). With no base
 * URL there's nothing to fetch — mark it kicked so the gate lets the user continue (→ the OOBE
 * exits non-zero and retries next boot rather than dead-ending). */
static void start_fetch_if_needed(void) {
    if(W.bp || W.bp_ready || W.net_kicked_fetch) return;
    W.net_kicked_fetch = 1;
    if(!(W.cfg.blueprint_base_url && W.cfg.blueprint_pubkey)) return;
    W.fetch_tries = 0;
    W.fetch_stage = 0;
    fetch_spawn();
    if(W.fetch_pid == 0) fetch_schedule_retry();
}

void prp_oobe_show(const oobe_cfg_t *cfg) {
    if(W.root) return;
    memset(&W, 0, sizeof W);
    W.cfg = *cfg;
    W.bridge = W.apply_fd = -1;

    /* Load the configure.toml. A local copy (sim/offline) loads inline (fast, no network). The
     * REMOTE blueprint is NOT fetched here — the network gate (page 1) fetches it lazily once we're
     * actually online (see start_fetch_if_needed), so the fetch never races a down link and the UI
     * stays instant. */
    if(cfg->blueprint_local) {
        char localbuf[640], err[256];
        snprintf(localbuf, sizeof localbuf, "%s/configure.toml", cfg->blueprint_local);
        W.bp = bp_load(localbuf, err, sizeof err);
        if(W.bp && W.bp->catalog_file) {
            char cat[700];
            if(bp_catalog_local_path(cfg->blueprint_local, W.bp->catalog_file,
                                     cat, sizeof cat) != 0 ||
               bp_bind_catalog(W.bp, cat, err, sizeof err) != 0) {
                bp_free(W.bp);
                W.bp = NULL;
            }
        }
    }
    /* Reload persisted answers so a resumed OOBE keeps its stage status. */
    W.ans = bp_answers_load(answers_path());
    if(W.bp) bp_canonicalize_catalog_answers(W.bp, W.ans);
    build_stage_order();
    W.bp_ready = (W.bp != NULL); /* local copy is ready now; remote is set by fetch_poll_cb */

    const int w = cfg->screen_w, h = cfg->screen_h;
    const int scale = clampi(cfg->scale_pct, 50, 200);
    W.margin = clampi((h / 36) * scale / 100, 12, 64);
    W.gap = clampi((h / 64) * scale / 100, 8, 32);
    bool large = (h >= 1400 || w >= 800 || scale >= 125);
    W.f_title = large ? &pk_serif_44 : &pk_serif_30;
    W.f_body = large ? &pk_mono_20 : &pk_mono_16;
    W.f_small = &pk_mono_16;

    lv_obj_t *scr = lv_scr_act();
    W.root = lv_obj_create(scr);
    lv_obj_set_size(W.root, w, h);
    lv_obj_center(W.root);
    lv_obj_set_style_bg_color(W.root, lv_color_hex(PK_BG), 0);
    lv_obj_set_style_bg_opa(W.root, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(W.root, 0, 0);
    lv_obj_set_style_radius(W.root, 0, 0);
    lv_obj_set_style_pad_all(W.root, 0, 0);
    lv_obj_set_flex_flow(W.root, LV_FLEX_FLOW_COLUMN);
    lv_obj_clear_flag(W.root, LV_OBJ_FLAG_SCROLLABLE);

    lv_obj_t *header = lv_obj_create(W.root);
    lv_obj_set_width(header, lv_pct(100));
    lv_obj_set_height(header, LV_SIZE_CONTENT);
    lv_obj_set_style_bg_opa(header, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(header, 0, 0);
    lv_obj_set_style_pad_all(header, W.margin, 0);
    lv_obj_set_style_pad_bottom(header, W.gap, 0);
    lv_obj_set_style_pad_row(header, 2, 0);
    lv_obj_set_flex_flow(header, LV_FLEX_FLOW_COLUMN);
    lv_obj_clear_flag(header, LV_OBJ_FLAG_SCROLLABLE);
    char ind0[24];
    snprintf(ind0, sizeof ind0, "STEP 1 / %d", PAGE_DONE() + 1);
    W.stepind = mk_field_label(header, ind0);
    W.title = mk_label(header, "Welcome to PeacockOS", W.f_title, PK_CREAM);

    W.content = lv_obj_create(W.root);
    lv_obj_set_width(W.content, lv_pct(100));
    lv_obj_set_flex_grow(W.content, 1);
    lv_obj_set_style_bg_opa(W.content, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(W.content, 0, 0);
    lv_obj_set_style_pad_left(W.content, W.margin, 0);
    lv_obj_set_style_pad_right(W.content, W.margin, 0);
    lv_obj_set_style_pad_row(W.content, W.gap, 0);
    lv_obj_set_flex_flow(W.content, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_scrollbar_mode(W.content, LV_SCROLLBAR_MODE_OFF);

    W.footer = lv_obj_create(W.root);
    lv_obj_set_width(W.footer, lv_pct(100));
    lv_obj_set_height(W.footer, LV_SIZE_CONTENT);
    lv_obj_set_style_bg_opa(W.footer, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(W.footer, 0, 0);
    lv_obj_set_style_pad_all(W.footer, W.margin, 0);
    lv_obj_set_style_pad_column(W.footer, W.gap, 0);
    lv_obj_set_flex_flow(W.footer, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(W.footer, LV_FLEX_ALIGN_SPACE_BETWEEN, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_clear_flag(W.footer, LV_OBJ_FLAG_SCROLLABLE);

    const int bh = clampi(h / 15, 56, 120);
    W.back = lv_btn_create(W.footer);
    lv_obj_set_height(W.back, bh);
    lv_obj_set_flex_grow(W.back, 1);
    W.back_lbl = mk_label(W.back, "Back", W.f_body, PK_DIM);
    lv_obj_center(W.back_lbl);
    style_btn(W.back, W.back_lbl, false);
    lv_obj_add_event_cb(W.back, back_cb, LV_EVENT_CLICKED, NULL);

    W.next = lv_btn_create(W.footer);
    lv_obj_set_height(W.next, bh);
    lv_obj_set_flex_grow(W.next, 2);
    W.next_lbl = mk_label(W.next, "Get started", W.f_body, PK_CREAM);
    lv_obj_center(W.next_lbl);
    style_btn(W.next, W.next_lbl, true);
    lv_obj_add_event_cb(W.next, next_cb, LV_EVENT_CLICKED, NULL);

    W.kb = lv_keyboard_create(W.root);
    lv_obj_add_flag(W.kb, LV_OBJ_FLAG_FLOATING);
    lv_obj_set_size(W.kb, w, clampi(h * 2 / 5, 180, 520));
    lv_obj_align(W.kb, LV_ALIGN_BOTTOM_MID, 0, 0);
    lv_obj_add_flag(W.kb, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_event_cb(W.kb, kb_event_cb, LV_EVENT_READY, NULL);
    lv_obj_add_event_cb(W.kb, kb_event_cb, LV_EVENT_CANCEL, NULL);

    W.page = 0;
    render_page();
    desktop_start(header);
}

#include "oobe_desktop.h"
