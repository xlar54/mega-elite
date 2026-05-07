;=======================================================================================
; ships.asm - per-ship persistent state and spawn routines for the cobras.
;
; A ship's persistent state (the things that survive frame-to-frame and don't
; live in render or physics scratch) is:
;
;   * world-relative position (lo/hi/sgn per axis)
;   * orientation block (12 bytes: nosev/roofv/sidev, packed sign byte each)
;   * forward speed (8-bit unsigned)
;   * self-rotation rates (alpha/beta, sign-magnitude)
;   * blueprint pointer (which ship from SHIPS.bin)
;   * cached camera-frame position (snapshotted by render, read by radar)
;   * cached scanner dot position (snapshotted by render, read by undraw)
;
; respawn_cobra_a / respawn_cobra_b reset that state for one ship to a
; just-spawned configuration: positioned offset from the player at the far
; end of the spawn-distance window, yawed to face roughly toward the camera,
; with zero velocity and rotation. Called at game start and again whenever
; a ship has been killed and the death-flash window has expired.
;=======================================================================================

;---------------------------------------------------------------------------------------
; Spawn constants. Cobras A and B start mirrored across world-x so the
; chase AI has non-trivial geometry to act on from frame 1 -- without an
; off-centre start, the dot products of orient vs (-pos) all collapse to
; zero and neither ship picks up any AI rotation.
;
; Cobra A: spawn left of the player (x sign bit set) and yaw the orientation
; so its nose roughly points back toward the camera.
; Cobra B (the wingman): spawn right of the player at +800 world-x, used
; mainly as a fixed reference for the radar. Same z, mirrored x. Order
; matters in _ac_render: B is drawn first so target_c[xyz]_world ends the
; frame holding A's data, which is what check_laser_hit and the death-flash
; logic expect.
;---------------------------------------------------------------------------------------
COBRA_B_WX_LO   = <800
COBRA_B_WX_HI   = >800
COBRA_B_WX_SGN  = $00                   ; positive = to the right of the player
COBRA_B_INIT_Z  = 3500                  ; starting world-z for cobra B

COBRA_A_WX_LO   = <800
COBRA_A_WX_HI   = >800
COBRA_A_WX_SGN  = $80                   ; bit 7 = negative -> left of player
COBRA_A_INIT_YAW = 224                  ; ~315 deg, mirror of B's 32 deg yaw


;---------------------------------------------------------------------------------------
; respawn_cobra_a / respawn_cobra_b - reset one ship's persistent state to
; just-spawned values: park at COBRA_Z_MAX, x-offset per the spawn constants,
; y=0, orientation yawed to face the camera, no inherited velocity or
; rotation. Both routines clobber A and use cur_orient_ptr.
;---------------------------------------------------------------------------------------
respawn_cobra_a:
        lda #COBRA_A_WX_LO
        sta cb_a_wx_lo
        lda #COBRA_A_WX_HI
        sta cb_a_wx_hi
        lda #COBRA_A_WX_SGN
        sta cb_a_wx_sgn
        lda #0
        sta cb_a_wy_lo
        sta cb_a_wy_hi
        sta cb_a_wy_sgn
        sta cb_a_z_sgn                  ; z is positive after respawn (in front)
        lda #<COBRA_Z_MAX
        sta cb_a_zdist
        lda #>COBRA_Z_MAX
        sta cb_a_zdist+1
        lda #<cb_a_nosev
        sta cur_orient_ptr
        lda #>cb_a_nosev
        sta cur_orient_ptr+1
        lda #COBRA_A_INIT_YAW
        jsr set_orientation_from_yaw
        rts

respawn_cobra_b:
        lda #COBRA_B_WX_LO
        sta cb_b_wx_lo
        lda #COBRA_B_WX_HI
        sta cb_b_wx_hi
        lda #COBRA_B_WX_SGN
        sta cb_b_wx_sgn
        lda #0
        sta cb_b_wy_lo
        sta cb_b_wy_hi
        sta cb_b_wy_sgn
        sta cb_b_z_sgn
        lda #<COBRA_Z_MAX
        sta cb_b_zdist
        lda #>COBRA_Z_MAX
        sta cb_b_zdist+1
        lda #<cb_b_nosev
        sta cur_orient_ptr
        lda #>cb_b_nosev
        sta cur_orient_ptr+1
        lda #32
        jsr set_orientation_from_yaw
        rts


;---------------------------------------------------------------------------------------
; Per-ship world-relative position. Cobras A and B now share the same field
; layout (8 bytes: wx_lo/hi/sgn, wy_lo/hi/sgn, zdist (2 bytes), z_sgn) so
; tactics and mveit can address either ship through a single pointer. The
; offsets within each block match Elite's INWK_X_LO..INWK_Z_SGN positions
; once you sub in the 2-byte z magnitude in place of Elite's z_lo+z_hi pair.
;---------------------------------------------------------------------------------------
cb_a_wx_lo:          .byte 0
cb_a_wx_hi:          .byte 0
cb_a_wx_sgn:         .byte 0
cb_a_wy_lo:          .byte 0
cb_a_wy_hi:          .byte 0
cb_a_wy_sgn:         .byte 0
cb_a_zdist:          .word 0
cb_a_z_sgn:          .byte 0

cb_b_wx_lo:          .byte 0
cb_b_wx_hi:          .byte 0
cb_b_wx_sgn:         .byte 0
cb_b_wy_lo:          .byte 0
cb_b_wy_hi:          .byte 0
cb_b_wy_sgn:         .byte 0
cb_b_zdist:          .word 0
cb_b_z_sgn:          .byte 0


;---------------------------------------------------------------------------------------
; Per-ship world-frame orientation matrix (Elite-style 3 orthonormal vectors).
; Each ship carries:
;   nosev = ship-local +Z (nose) direction in world frame
;   roofv = ship-local +Y (top)  direction in world frame
;   sidev = ship-local +X (right) direction in world frame
; Stored in packed sign-byte format (matches blueprint vertex layout): four
; bytes per vector -- xmag, ymag, zmag, sign_byte where bit7=sgn_x,
; bit6=sgn_y, bit5=sgn_z. Set via set_orientation_from_yaw or by hand.
;
; cur_orient_ptr (zero page) addresses the active ship's 12-byte block (nosev
; first, roofv at +4, sidev at +8). compute_effective_orientation reads
; through this pointer and bakes camera rotation into the eff_* scratch.
;---------------------------------------------------------------------------------------
cb_a_nosev:          .fill 4, 0
cb_a_roofv:          .fill 4, 0
cb_a_sidev:          .fill 4, 0

cb_b_nosev:          .fill 4, 0
cb_b_roofv:          .fill 4, 0
cb_b_sidev:          .fill 4, 0


;---------------------------------------------------------------------------------------
; Per-ship forward speed (8-bit unsigned). Each frame, ship.position +=
; ship.nosev * ship.speed (in world frame), giving each cobra independent
; motion along its own facing. See compute_ship_velocity.
;---------------------------------------------------------------------------------------
cb_a_speed:          .byte 0
cb_b_speed:          .byte 0


;---------------------------------------------------------------------------------------
; Per-ship self-rotation counters. Match Elite's INWK byte 29 (roll/alpha)
; and byte 30 (pitch/beta): a single byte per axis with bit 7 = sign and
; bits 0..6 = duration (or rate, in our current pre-damping shape). Zero
; means "no self-rotation". Set by tactics_update_*; read by mveit_advance
; via mveit_rotate_self_block.
;
; Elite's full semantics (which we do NOT yet implement) decrement bits 0..6
; once per frame, except when the value is $7F (all bits 0..6 set), where
; the rotation continues forever with no damping. A future commit will add
; that decrement so AI ships ease out of turns instead of holding rate
; until tactics overwrites them.
;---------------------------------------------------------------------------------------
cb_a_self_alpha:     .byte 0            ; roll  counter (sign+mag, INWK+29 shape)
cb_a_self_beta:      .byte 0            ; pitch counter (sign+mag, INWK+30 shape)
cb_b_self_alpha:     .byte 0
cb_b_self_beta:      .byte 0


;---------------------------------------------------------------------------------------
; Per-ship blueprint pointer. Each ship picks any blueprint we've loaded
; from SHIPS.bin; setup_blueprint_state then derives vertex/edge/face
; addresses and counts at render time from the blueprint header bytes.
;---------------------------------------------------------------------------------------
cb_a_blueprint_ptr:  .word 0
cb_b_blueprint_ptr:  .word 0


;---------------------------------------------------------------------------------------
; Per-ship camera-space position (high byte + sign per axis), snapshotted
; right after each compute_target_camera_position call in _ac_render. The
; radar reads these so dots rotate with the player's view, matching Elite's
; SCAN which consumes camera-frame INWK rather than world-frame coordinates.
;---------------------------------------------------------------------------------------
cb_a_cam_x_hi:       .byte 0
cb_a_cam_x_sgn:      .byte 0
cb_a_cam_y_hi:       .byte 0
cb_a_cam_y_sgn:      .byte 0
cb_a_cam_z_hi:       .byte 0
cb_a_cam_z_sgn:      .byte 0
cb_b_cam_x_hi:       .byte 0
cb_b_cam_x_sgn:      .byte 0
cb_b_cam_y_hi:       .byte 0
cb_b_cam_y_sgn:      .byte 0
cb_b_cam_z_hi:       .byte 0
cb_b_cam_z_sgn:      .byte 0


;---------------------------------------------------------------------------------------
; Per-ship cached scanner-dot state. scanner_update writes here when it
; redraws the dot, so the next frame's undraw pass knows where the ship
; previously was without re-running scanner_compute_dot_pos.
;---------------------------------------------------------------------------------------
cb_a_scan_x:        .byte 0
cb_a_scan_dot_y:    .byte 0
cb_a_scan_base_y:   .byte 0
cb_a_scan_visible:  .byte 0
cb_b_scan_x:        .byte 0
cb_b_scan_dot_y:    .byte 0
cb_b_scan_base_y:   .byte 0
cb_b_scan_visible:  .byte 0


;---------------------------------------------------------------------------------------
; Per-ship pointer LUTs. Indexed by slot (0 = cobra A, 1 = cobra B). Used by
; tactics_update and mveit_advance_one (and any other slot-driven routine)
; to address either cobra through one shared body. Adding a third ship is
; just adding a row to each table; the algorithms don't change.
;---------------------------------------------------------------------------------------
ship_orient_lo:  .byte <cb_a_nosev,      <cb_b_nosev
ship_orient_hi:  .byte >cb_a_nosev,      >cb_b_nosev
ship_pos_lo:     .byte <cb_a_wx_lo,      <cb_b_wx_lo
ship_pos_hi:     .byte >cb_a_wx_lo,      >cb_b_wx_lo
ship_self_lo:    .byte <cb_a_self_alpha, <cb_b_self_alpha
ship_self_hi:    .byte >cb_a_self_alpha, >cb_b_self_alpha
ship_speed_lo:   .byte <cb_a_speed,      <cb_b_speed
ship_speed_hi:   .byte >cb_a_speed,      >cb_b_speed
ship_respawn_lo: .byte <respawn_cobra_a, <respawn_cobra_b
ship_respawn_hi: .byte >respawn_cobra_a, >respawn_cobra_b
