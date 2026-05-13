;=======================================================================================
; OVLNAV - navigation overlay (galactic chart + local chart + system data + chart distance).
;
; Shares the overlay window at OVL_WINDOW_BASE. ensure_ovlnav_loaded DMAs this
; overlay's Attic slot into the window before the show_* tail-calls. The 4-entry
; JMP table at the top of the overlay is the only address resident dispatch
; code knows; entry offsets are defined in screen_routes.asm as OVLNAV_EP_*.
;=======================================================================================

        .include "ovl_common.asm"
        .include "../../target/ovl_nav_imports.lbl"

        * = OVL_WINDOW_BASE

ovl_nav_entry:
        jmp draw_galactic_chart         ; OVLNAV_EP_GALACTIC_CHART = 0
        jmp draw_local_chart            ; OVLNAV_EP_LOCAL_CHART    = 3
        jmp draw_system_data_screen     ; OVLNAV_EP_SYSTEM_DATA    = 6
        jmp draw_chart_distance         ; OVLNAV_EP_CHART_DISTANCE = 9

        .include "nav_screens.asm"
        .include "dock_helpers.asm"
        .include "nav_strings.asm"

        .cerror * > OVL_WINDOW_BASE + OVL_WINDOW_SIZE, "OVLNAV overflows OVL_WINDOW ($A600..$BFFF). Move code or split further."
