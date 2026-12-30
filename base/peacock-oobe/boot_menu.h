#pragma once
#include "lvgl/lvgl.h"
#include <signal.h>

// Arguments after --boot-menu: seconds, default index, then label/detail pairs.
int boot_menu_run(int argc, char **argv, lv_obj_t *screen, int w, int h, volatile sig_atomic_t *stop);
