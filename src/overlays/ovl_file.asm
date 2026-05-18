;=======================================================================================
; OVLFILE - commander save/load overlay.
;
; Entry table:
;   +0  @ docked file menu
;   +3  title-screen "Load New Commander" prompt
;=======================================================================================

        .include "ovl_common.asm"
        .include "../../target/ovl_file_imports.lbl"

        * = OVL_WINDOW_BASE

ovl_file_entry:
        jmp draw_file_menu
        jmp draw_title_load_commander

        .include "file_screens.asm"
        .include "dock_helpers.asm"

        .cerror * > OVL_WINDOW_BASE + OVL_WINDOW_SIZE, "OVLFILE overflows OVL_WINDOW. Move code or split further."
