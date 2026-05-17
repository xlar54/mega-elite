;=======================================================================================
; OVLFX - blocking flight effects.
;
; Shares the 4 KB overlay window. Resident wrappers in screen_routes.asm page
; this overlay before entering death, launch/dock tunnel, or hyperspace tunnel
; code paths.
;=======================================================================================

        .include "ovl_common.asm"
        .include "../../target/ovl_fx_imports.lbl"

        * = OVL_WINDOW_BASE

ovl_fx_entry:
        jmp ovlfx_player_death_sequence
        jmp ovlfx_launch_tunnel_animation
        jmp ovlfx_dock_tunnel_animation
        jmp ovlfx_hyperspace_tunnel_animation

        .include "flight_fx.asm"

        .cerror * > OVL_WINDOW_BASE + OVL_WINDOW_SIZE, "OVLFX overflows OVL_WINDOW. Move code or split further."
