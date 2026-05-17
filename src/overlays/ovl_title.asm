;=======================================================================================
; OVLTITLE - title / attract screen overlay.
;
; Shares the shared overlay window at OVL_WINDOW_BASE. ensure_ovltitle_loaded DMAs this
; overlay's Attic slot into the window before show_title_screen tail-calls it.
; Entry point draws the ELITE banner, "Load New Commander (Y/N)?" prompt, and
; copyright line, then runs the tumbling-Cobra attract loop until the player
; presses Y (or N or STOP).
;=======================================================================================

        .include "ovl_common.asm"
        .include "../../target/ovl_title_imports.lbl"

        * = OVL_WINDOW_BASE

ovl_title_entry:
        DRAWSTR elite_banner,    1, 11, $01     ; "---- E L I T E ----", white
        DRAWSTR load_cmdr_text, 14,  7, $01     ; "Load New Commander (Y/N)?"
        DRAWSTR copyright_text, 16,  7, $01
        jmp load_commander_screen               ; tail call -- rts returns to caller

        .include "title_screen.asm"
        .include "title_music.asm"

        .cerror * > OVL_WINDOW_BASE + OVL_WINDOW_SIZE, "OVLTITLE overflows OVL_WINDOW. Move code or split further."
