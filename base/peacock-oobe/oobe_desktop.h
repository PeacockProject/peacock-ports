// Included by oobe_wizard.c. Only the LVGL thread touches the wizard.
// A lost or slow desktop must never block drawing, touch or local apply.
static void json_string(FILE *out, const char *s) {
    fputc('"', out);
    for (; s && *s; s++) {
        if (*s == '"' || *s == '\\') fputc('\\', out);
        if ((unsigned char)*s < 32)
            fprintf(out, "\\u%04x", (unsigned char)*s);
        else
            fputc(*s, out);
    }
    fputc('"', out);
}

static void desktop_field(FILE *out, int index, const bp_field *f, const char *label, const char *val) {
    static const char *types[] = {"dropdown", "text", "password", "toggle", "info"};
    fprintf(out, "%s{\"type\":\"%s\",\"label\":", index ? "," : "", f ? types[f->type] : "info");
    json_string(out, label);
    fputs(",\"value\":", out);
    json_string(out, val);
    if (f) {
        fputs(",\"placeholder\":", out);
        json_string(out, f->placeholder);
        fputs(",\"options\":", out);
        json_string(out, f->options);
        fprintf(out, ",\"required\":%s", f->required ? "true" : "false");
    }
    fputc('}', out);
}

static int needs_internet(void) {
    if (W.forwarding || W.cfg.blueprint_local || W.page < PAGE_NETWORK || W.page == PAGE_DONE()) return 0;
    return !net_is_online() || !clock_is_valid() || W.fetch_retry_pending ||
           (W.page == PAGE_PROGRESS() && !W.prog_timer) ||
           (W.page == PAGE_NETWORK && !W.bp_ready && W.net_kicked_fetch && !W.fetch_pid);
}

static void desktop_page(FILE *out) {
    int network = W.page == PAGE_NETWORK, progress = W.page == PAGE_PROGRESS();
    int busy = progress && W.prog_timer;
    const char *action = "next", *label = lv_label_get_text(W.next_lbl), *description = "";
    if (network) {
        description = W.net_status ? lv_label_get_text(W.net_status) : "";
        if (!W.bp_ready) {
            action = W.net_kicked_fetch && !W.fetch_pid && !W.fetch_retry_pending ? "retry" : "";
            label = "Retry download";
            if (*action) description = "The phone could not download or verify setup files.";
        }
    } else if (progress) {
        action = busy ? "" : "retry";
        description = busy ? W.step : "Setup failed. Check the phone for details and retry.";
    } else if (W.page == PAGE_DONE()) {
        action = "finish";
        label = "Start PeacockOS";
    } else if (W.page == PAGE_WELCOME)
        description = W.cfg.flavor_name;
    else if (W.page < PAGE_CONFIRM())
        description = W.ord[W.page - FIRST_STAGE_PAGE]->description;

    fprintf(out, "{\"revision\":%u,\"title\":", W.revision);
    json_string(out, lv_label_get_text(W.title));
    fputs(",\"description\":", out);
    json_string(out, description);
    fputs(",\"error\":", out);
    json_string(out, W.error);
    fputs(",\"action\":", out);
    json_string(out, action);
    fputs(",\"label\":", out);
    json_string(out, label);
    fprintf(out, ",\"back\":%s,\"internet\":%s,\"forwarding\":%s,\"progress\":%d,\"fields\":[",
            W.page > 0 && W.page < PAGE_DONE() && !busy ? "true" : "false",
            needs_internet() ? "true" : "false", W.forwarding ? "true" : "false",
            W.bar ? (int)lv_bar_get_value(W.bar) : -1);
    int count = 0;
    if (W.page >= FIRST_STAGE_PAGE && W.page < PAGE_CONFIRM()) {
        const bp_stage *st = W.ord[W.page - FIRST_STAGE_PAGE];
        int pos = 0;
        for (size_t i = 0; i < st->n_fields; i++) {
            const bp_field *f = &st->fields[i];
            if (f->type == BP_FIELD_INFO && bp_when_eval(f->when, W.ans)) {
                desktop_field(out, count++, NULL, f->label, "");
                continue;
            }
            if (pos >= W.n_bp_w || W.bp_f[pos] != f) continue;
            lv_obj_t *widget = W.bp_w[pos++];
            char selected[256] = "";
            const char *v = "";
            if (f->type == BP_FIELD_DROPDOWN) {
                lv_dropdown_get_selected_str(widget, selected, sizeof selected);
                v = selected;
            } else if (f->type == BP_FIELD_TEXT)
                v = lv_textarea_get_text(widget);
            else if (f->type == BP_FIELD_TOGGLE)
                v = lv_obj_has_state(widget, LV_STATE_CHECKED) ? "true" : "false";
            desktop_field(out, count++, f, f->label, v);
        }
    } else if (W.page == PAGE_CONFIRM()) {
        for (size_t i = 0; i < W.ans->n; i++) {
            const char *label = bp_field_label_for_key(W.ans->keys[i]);
            desktop_field(out, count++, NULL, label ? label : W.ans->keys[i], W.ans->vals[i]);
        }
        if (W.n_sec) desktop_field(out, count++, NULL, "Password", "Set");
    }
    fputs("]}", out);
}

static int offered(const char *options, const char *v) {
    for (const char *p = options; p && *p;) {
        size_t n = strcspn(p, "\n");
        if (strlen(v) == n && !memcmp(p, v, n)) return 1;
        p = p[n] ? p + n + 1 : NULL;
    }
    return 0;
}

// Each value is NUL-delimited, in the exact order of the editable widgets.
// Validate the entire reply before changing any widget or capturing secrets.
static int desktop_fill(char *cursor, char *end) {
    const char *values[24];
    for (int i = 0; i < W.n_bp_w; i++) {
        if (cursor >= end) return 0;
        const char *v = values[i] = cursor;
        cursor += strlen(v) + 1;
        const bp_field *f = W.bp_f[i];
        if ((f->required && !*v) || !bp_validate(f->validate, v) ||
            (f->type == BP_FIELD_DROPDOWN && !offered(f->options, v)) ||
            (f->type == BP_FIELD_TOGGLE && strcmp(v, "true") && strcmp(v, "false")) ||
            (f->type == BP_FIELD_PASSWORD && strlen(v) >= sizeof W.sec_v[0])) {
            snprintf(W.error, sizeof W.error, "Check the value for %s.", f->label);
            return 0;
        }
    }
    if (cursor != end + 1) return 0;
    for (int i = 0; i < W.n_bp_w; i++) {
        const bp_field *f = W.bp_f[i];
        if (f->type == BP_FIELD_DROPDOWN)
            dropdown_select_in(W.bp_w[i], f->options, values[i]);
        else if (f->type == BP_FIELD_TOGGLE)
            lv_obj_set_state(W.bp_w[i], LV_STATE_CHECKED, !strcmp(values[i], "true"));
        else
            lv_textarea_set_text(W.bp_w[i], values[i]);
    }
    return 1;
}

static void desktop_offline(void) {
    if (W.forwarding) {
        unsetenv("http_proxy");
        unsetenv("https_proxy");
        unsetenv("HTTP_PROXY");
        unsetenv("HTTPS_PROXY");
    }
    W.paired = W.forwarding = 0;
    if (W.pair_label) lv_label_set_text_fmt(W.pair_label, "Desktop code  %s", W.code);
}

static void desktop_command(char *msg, size_t n) {
    if (!strncmp(msg, "code ", 5)) {
        snprintf(W.code, sizeof W.code, "%.30s", msg + 5);
        desktop_offline();
        return;
    }
    if (!strcmp(msg, "offline")) {
        desktop_offline();
        return;
    }
    if (!strcmp(msg, "paired")) {
        W.paired = 1;
        lv_label_set_text(W.pair_label, "PeacockGUI connected");
        return;
    }
    unsigned rev;
    char action[16];
    if (!W.paired || sscanf(msg, "%15s %u", action, &rev) != 2 || rev != W.revision) return;
    if (!strcmp(action, "proxy-error")) {
        snprintf(W.error, sizeof W.error, "Could not start USB internet sharing. Try sharing again or use Wi-Fi.");
        return;
    }
    if (!strcmp(action, "internet") && needs_internet()) {
        int port;
        long long epoch;
        if (sscanf(msg, "internet %u %d %lld", &rev, &port, &epoch) != 3 || port < 1 || port > 65535)
            return;
        if (!clock_is_valid() && epoch >= 1704067200 && epoch < 4102444800LL) {
            struct timespec ts = {.tv_sec = (time_t)epoch};
            if (clock_settime(CLOCK_REALTIME, &ts)) {
                snprintf(W.error, sizeof W.error, "Unable to set the phone clock.");
                return;
            }
        }
        char url[64];
        snprintf(url, sizeof url, "http://127.0.0.1:%d", port);
        setenv("http_proxy", url, 1);
        setenv("https_proxy", url, 1);
        setenv("HTTP_PROXY", url, 1);
        setenv("HTTPS_PROXY", url, 1);
        W.forwarding = 1;
        W.error[0] = 0;
        if (W.page == PAGE_NETWORK) net_gate_tick(NULL);
        return;
    }
    if (W.page == PAGE_DONE()) {
        if (!strcmp(action, "finish")) done_close_cb(NULL);
        return;
    }
    if (W.page == PAGE_PROGRESS() && W.prog_timer) return;
    if (!strcmp(action, "back")) {
        back_cb(NULL);
        return;
    }
    if (!strcmp(action, "retry")) {
        if (W.page == PAGE_PROGRESS())
            next_cb(NULL);
        else if (W.page == PAGE_NETWORK && !W.bp_ready && !W.fetch_pid && !W.fetch_retry_pending) {
            // A failed catalog download leaves the parsed blueprint in W.bp.
            // Resume that fetch directly as the initial gate skips loaded blueprints.
            if (W.bp && W.fetch_stage == 1) {
                W.fetch_tries = 0;
                fetch_spawn();
                if (!W.fetch_pid) fetch_schedule_retry();
                return;
            }
            W.net_kicked_fetch = 0;
            net_gate_tick(NULL);
        }
        return;
    }
    if (strcmp(action, "next") || W.page == PAGE_PROGRESS() || (W.page == PAGE_NETWORK && !W.bp_ready))
        return;
    if (W.page >= FIRST_STAGE_PAGE && W.page < PAGE_CONFIRM() &&
        !desktop_fill(msg + strlen(msg) + 1, msg + n))
        return;
    next_cb(NULL);
}

static void desktop_stop(void) {
    if (W.bridge_timer) {
        lv_timer_del(W.bridge_timer);
        W.bridge_timer = NULL;
    }
    if (W.bridge >= 0) {
        close(W.bridge);
        W.bridge = -1;
    }
    desktop_offline();
    if (W.pair_label) lv_label_set_text(W.pair_label, "");
}

static void desktop_tick(lv_timer_t *timer) {
    (void)timer;
    char buf[8192];
    ssize_t n = recv(W.bridge, buf, sizeof buf - 1, MSG_DONTWAIT);
    if (n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR)) {
        desktop_stop();
        return;
    }
    if (n > 0) {
        buf[n] = 0;
        desktop_command(buf, (size_t)n);
        explicit_bzero(buf, sizeof buf);
    }
    if (!W.paired) return;
    char *page = NULL;
    size_t len = 0;
    FILE *out = open_memstream(&page, &len);
    if (!out) return;
    desktop_page(out);
    if (fclose(out) == 0 && len < 65536) send(W.bridge, page, len, MSG_DONTWAIT | MSG_NOSIGNAL);
    free(page);
}

#ifndef OOBED_PATH
#define OOBED_PATH "/sbin/oobed"
#endif

static void desktop_start(lv_obj_t *header) {
    int fds[2];
    if (access(OOBED_PATH, X_OK) || socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, fds)) return;
    pid_t child = fork();
    if (!child) {
        close(fds[0]);
        if (dup2(fds[1], 3) < 0 || fcntl(3, F_SETFD, 0) < 0) _exit(126);
        execve(OOBED_PATH, (char *[]){"oobed", NULL}, environ);
        _exit(127);
    }
    close(fds[1]);
    if (child < 0) {
        close(fds[0]);
        return;
    }
    W.bridge = fds[0];
    W.pair_label = mk_field_label(header, "");
    W.bridge_timer = lv_timer_create(desktop_tick, 150, NULL);
}
