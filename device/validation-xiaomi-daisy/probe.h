#ifndef SB_PROBE_H
#define SB_PROBE_H

#include <stddef.h>

#include "capabilities.h"

#define SB_PROBE_TEXT_MAX 12288

typedef struct {
    char text[SB_PROBE_TEXT_MAX];
    size_t len;
    sb_result_t result;
} sb_probe_t;

/* Run the built-in probe for a capability. This is synchronous and only reads
 * kernel-exposed state (sysfs, /proc, /dev ioctls); it never changes hardware. */
void sb_probe_run(const sb_cap_t *cap, sb_probe_t *out);

/* Human-readable system snapshot for the diagnostics screen. */
void sb_probe_system(char *buf, size_t bufsz);

#endif /* SB_PROBE_H */
