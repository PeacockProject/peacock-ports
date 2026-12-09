/*
 * Peacock hardware validation UI.
 *
 * A SourceBox-flavoured capability browser and test bench. The device map is
 * read from capabilities.toml; every card is one real hardware capability.
 */
#ifndef SB_VALIDATION_UI_H
#define SB_VALIDATION_UI_H

#include <stdbool.h>

/* Build the validation UI on the active LVGL display.
 * caps_path == NULL uses the standard search. */
void sb_validation_start(const char *caps_path);

/* Poll the shell job, the run-all queue and the status bar. Call once per
 * main-loop pass (the LVGL timer handler is not enough because shell jobs must
 * keep draining while the UI is idle). */
void sb_validation_tick(void);

/* Navigation helpers used by the simulator and by interactive tests. */
void sb_validation_open_home(void);
void sb_validation_open_cap(int index);
void sb_validation_open_system(void);
void sb_validation_open_display_test(void);
void sb_validation_open_touch_test(void);

/* Simulator / screenshot helpers. */
void sb_validation_display_phase(int phase);
void sb_validation_touch_script(void);

/* Diagnostics for the boot log. */
void sb_validation_summary(char *buf, unsigned bufsz);

#endif /* SB_VALIDATION_UI_H */
