/*
 * SourceBox-inspired palette for the hardware validation UI.
 *
 * The reference is the "SOURCEBOX_OS // Mobile ARG UI" prototype: a dark
 * void, tilted checkerboard, 2004 Source/VGUI orange panels, telemetry
 * yellow, warning red, and cyan accessories. These values are deliberately
 * kept out of prp_theme.h; the recovery UI and the validation UI are two
 * different visual languages.
 */
#ifndef SB_THEME_H
#define SB_THEME_H

#define SB_VOID        0x050507
#define SB_TILE_A      0x0C0C0F
#define SB_TILE_B      0x141419
#define SB_PANEL       0x262628
#define SB_PANEL_DARK  0x0A0A0D
#define SB_PANEL_SOFT  0x1D1D1F
#define SB_LINE        0x27272A
#define SB_ORANGE      0xD87D1E
#define SB_ORANGE_DIM  0x6B3E0F
#define SB_YELLOW      0xE5C158
#define SB_YELLOW_DIM  0x6E5A23
#define SB_RED         0xE62E2E
#define SB_RED_DARK    0x3A1010
#define SB_BLUE        0x3B82F6
#define SB_BLUE_DIM    0x1D4ED8
#define SB_CYAN        0x5CE1E6
#define SB_CYAN_DIM    0x1F5B5E
#define SB_GREEN       0x4ADE80
#define SB_GREEN_DARK  0x123A22
#define SB_TEXT        0xE4E4E7
#define SB_DIM         0x9CA3AF
#define SB_FAINT       0x52525B
#define SB_BLACK       0x000000

#endif /* SB_THEME_H */
