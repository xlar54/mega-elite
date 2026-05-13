;=======================================================================================
; OVLSTAT - status page overlay.
;
; Shares the shared overlay window at OVL_WINDOW_BASE. ensure_ovlstat_loaded DMAs this
; overlay's Attic slot into the window before the show_status_screen tail-call.
; The status code's only external dependencies are resident routines
; (init_bitmap, clear_bitmap, draw_petscii_string, draw_petscii) and resident
; state (commander_* variables, *_system_name buffers); everything else --
; strings, pointer tables, cash formatter -- is self-contained inside
; status_screen.asm.
;=======================================================================================

        .include "ovl_common.asm"
        .include "../../target/ovl_status_imports.lbl"

        * = OVL_WINDOW_BASE                ; shared overlay window

ovl_status_entry:
        jmp draw_status_screen

        .include "status_screen.asm"

        .cerror * > OVL_WINDOW_BASE + OVL_WINDOW_SIZE, "OVLSTAT overflows OVL_WINDOW ($A600..$BFFF). Move code or split further."
