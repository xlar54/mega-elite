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
; respawn_ship resets one ship's persistent state to a just-spawned
; configuration: positioned offset from the player at the far end of the
; spawn-distance window (COBRA_Z_MAX), yawed to face roughly toward the
; camera, with zero velocity and rotation. Called at game start and again
; whenever a ship has been killed and the death-flash window has expired.
;=======================================================================================

;---------------------------------------------------------------------------------------
; Spawn constants. The two cobras spawn mirrored across world-x so the
; chase AI has non-trivial geometry to act on from frame 1 -- without an
; off-centre start, the dot products of orient vs (-pos) all collapse to
; zero and neither ship picks up any AI rotation. Both ships spawn at the
; same |x| (= 800) and the same z (= COBRA_Z_MAX); only the x sign and
; the initial yaw differ, fed to respawn_ship through the per-slot LUTs
; ship_init_x_sgn and ship_init_yaw at the bottom of this file.
;---------------------------------------------------------------------------------------
SPAWN_X_LO       = <800
SPAWN_X_HI       = >800
COBRA_A_X_SGN    = $80                  ; cobra A: bit 7 = negative -> left of player
COBRA_B_X_SGN    = $00                  ; cobra B: positive -> right of player
COBRA_A_INIT_YAW = 224                  ; ~315 deg, mirror of B's 32 deg yaw
COBRA_B_INIT_YAW = 32                   ; ~ 45 deg, gentle yaw away from forward

; Cobra B's initial-spawn distance (game start only). After death, B respawns
; at COBRA_Z_MAX via respawn_ship; this is just for the visible-from-frame-1
; setup that puts B mid-distance off the right while A is far ahead.
COBRA_B_INIT_Z   = 3500


;---------------------------------------------------------------------------------------
; respawn_ship - reset slot X's persistent state to just-spawned values:
;   wx     = (800, ship_init_x_sgn[X])
;   wy     = 0
;   zdist  = COBRA_Z_MAX, z_sgn = 0   (in front of player)
;   orient = set_orientation_from_yaw(ship_init_yaw[X])
; All other per-ship fields keep their existing values (caller is expected
; to have already cleared them via game-init or the previous death-flash
; sequence). Inputs:  X = ship slot index (0 = cobra A, 1 = cobra B).
;---------------------------------------------------------------------------------------
respawn_ship:
        stx rs_slot

        ; Stage per-ship pointers from the LUTs.
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1

        ; wx = (SPAWN_X_LO, SPAWN_X_HI, ship_init_x_sgn[X])
        ldy #0
        lda #SPAWN_X_LO
        sta (cur_pos_ptr),y
        iny
        lda #SPAWN_X_HI
        sta (cur_pos_ptr),y
        iny
        lda ship_init_x_sgn,x
        sta (cur_pos_ptr),y

        ; wy = (0, 0, 0)
        ldy #3
        lda #0
        sta (cur_pos_ptr),y
        iny
        sta (cur_pos_ptr),y
        iny
        sta (cur_pos_ptr),y

        ; zdist = COBRA_Z_MAX, z_sgn = 0 (positive -> in front of player)
        ldy #6
        lda #<COBRA_Z_MAX
        sta (cur_pos_ptr),y
        iny
        lda #>COBRA_Z_MAX
        sta (cur_pos_ptr),y
        iny
        lda #0
        sta (cur_pos_ptr),y

        ; orient = identity rotated by ship_init_yaw[X]
        ldx rs_slot
        lda ship_init_yaw,x
        jsr set_orientation_from_yaw
        rts

rs_slot: .byte 0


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
;
; Stored in upstream Elite's 16-bit signed-magnitude format: each vector
; takes 6 bytes -- (x_lo, x_hi, y_lo, y_hi, z_lo, z_hi) -- with bit 7 of
; each hi byte the sign and the lower 15 bits the magnitude. ORIENT_ONE_HI
; ($60 = 96) represents +1.0 in this scale; $E000 = -1.0. The lo byte
; carries the precision that lets MVS4/MVS5's Minsky-form rotations
; accumulate cleanly across many frames.
;
; cur_orient_ptr (zero page) addresses the active ship's 18-byte block
; (nosev first, roofv at +6, sidev at +12). set_orientation_from_yaw
; writes here; compute_effective_orientation unpacks the hi bytes for the
; renderer's matrix-vector multiply.
;---------------------------------------------------------------------------------------
cb_a_nosev:          .fill 6, 0
cb_a_roofv:          .fill 6, 0
cb_a_sidev:          .fill 6, 0

cb_b_nosev:          .fill 6, 0
cb_b_roofv:          .fill 6, 0
cb_b_sidev:          .fill 6, 0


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
ship_init_x_sgn: .byte COBRA_A_X_SGN,    COBRA_B_X_SGN
ship_init_yaw:   .byte COBRA_A_INIT_YAW, COBRA_B_INIT_YAW
ship_blueprint_lo: .byte <cb_a_blueprint_ptr, <cb_b_blueprint_ptr
ship_blueprint_hi: .byte >cb_a_blueprint_ptr, >cb_b_blueprint_ptr
ship_cam_dest_lo:  .byte <cb_a_cam_x_hi,      <cb_b_cam_x_hi
ship_cam_dest_hi:  .byte >cb_a_cam_x_hi,      >cb_b_cam_x_hi
ship_scan_lo:      .byte <cb_a_scan_x,        <cb_b_scan_x
ship_scan_hi:      .byte >cb_a_scan_x,        >cb_b_scan_x
