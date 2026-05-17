;=======================================================================================
; ships.asm - per-ship persistent state and spawn routines for the cobras.
;
; A ship's core live state now physically lives in the Elite-shaped K_PCT slot
; table from inwk.asm. The cb_a_* / cb_b_* names below are legacy aliases into
; K_PCT[0] / K_PCT[1], while the slot LUTs cover all NOSH entries so encounter
; traffic can use more of the original local bubble.
;
;   * world-relative position (lo/hi/sgn per axis)
;   * orientation block (nosev/roofv/sidev, 16-bit sign-mag per component)
;   * forward speed (8-bit unsigned)
;   * self-rotation rates (alpha/beta, sign-magnitude)
;   * missile/AI/energy/NEWB metadata from the original INWK tail
;
; Non-INWK metadata still lives in this file for now:
;
;   * blueprint pointer (which ship from SHIPS.bin)
;   * cargo contents for scoopable canister/alloy slots
;   * cached camera-frame position (snapshotted by render, read by radar)
;   * cached scanner dot position (snapshotted by render, read by undraw)
;   * per-slot death-flash timer (kept outside INWK+31 so missile metadata can
;     use the original tail byte)
;
; spawn_ship / respawn_ship form the current active-slot lifecycle:
;
;   * spawn_ship marks FRIN[X] with a ship type and initialises type-specific
;     metadata (blueprint, speed, self-rotation, HP, missiles, AI defaults).
;   * respawn_ship renews an already-active slot at the far end of the
;     spawn-distance window (COBRA_Z_MAX), yawed to face roughly toward the
;     camera, with fallback HP/death state reset.
;   * despawn_ship clears FRIN[X] and the radar cache for a slot.
;
; The LUTs cover all K% slots. Live traffic uses the low dynamic slots; the
; planet/sun keeps a negative high slot while the station now uses the other
; high slot as an ordinary Coriolis/Dodo ship entry. FRIN is treated as a
; slot-indexed table, not a packed zero-terminated list, so holes from
; despawned ships do not hide later ships.
;=======================================================================================

SHIP_LUT_COUNT       = NOSH             ; all K% slots have metadata LUT rows
CELESTIAL_PLANET_SLOT  = 11             ; high reserved K% slot for planet/sun
CELESTIAL_STATION_SLOT = 12             ; high reserved K% slot for station
DYNAMIC_SHIP_SLOT_COUNT = CELESTIAL_PLANET_SLOT ; low slots available to traffic
SHIP_TYPE_NONE             = 0
SHIP_TYPE_MISSILE          = 1
SHIP_TYPE_CORIOLIS         = 2
SHIP_TYPE_ESCAPE_POD       = 3
SHIP_TYPE_ALLOY            = 4          ; upstream #PLT
SHIP_TYPE_CARGO            = 5          ; upstream #OIL
SHIP_TYPE_BOULDER          = 6
SHIP_TYPE_ASTEROID         = 7
SHIP_TYPE_SPLINTER         = 8
SHIP_TYPE_SHUTTLE          = 9
SHIP_TYPE_TRANSPORTER      = 10
SHIP_TYPE_COBRA            = 11         ; upstream CYL / Cobra Mk III
SHIP_TYPE_PYTHON           = 12
SHIP_TYPE_BOA              = 13
SHIP_TYPE_ANACONDA         = 14
SHIP_TYPE_ROCK_HERMIT      = 15
SHIP_TYPE_VIPER            = 16         ; upstream COPS
SHIP_TYPE_SIDEWINDER       = 17
SHIP_TYPE_MAMBA            = 18
SHIP_TYPE_KRAIT            = 19
SHIP_TYPE_ADDER            = 20
SHIP_TYPE_GECKO            = 21
SHIP_TYPE_COBRA_MK1        = 22
SHIP_TYPE_WORM             = 23
SHIP_TYPE_COBRA_PIRATE     = 24
SHIP_TYPE_ASP_MK2          = 25
SHIP_TYPE_PYTHON_PIRATE    = 26
SHIP_TYPE_FER_DE_LANCE     = 27
SHIP_TYPE_MORAY            = 28
SHIP_TYPE_THARGOID         = 29
SHIP_TYPE_THARGON          = 30
SHIP_TYPE_CONSTRICTOR      = 31
SHIP_TYPE_COUGAR           = 32
SHIP_TYPE_DODO             = 33
SHIP_TYPE_PLANET     = $80             ; negative FRIN type: celestial, no scanner
SHIP_AI_DEFAULT_HOSTILE = %11000000    ; AI on + minimum original aggression
SHIP_AI_DEFAULT_THARGOID = $ff         ; fearless/aggressive special handling

;---------------------------------------------------------------------------------------
; Spawn constants. Dynamic ships spawn mirrored across world-x by slot so the
; chase AI has non-trivial geometry -- without an off-centre start, the dot
; products of orient vs (-pos) collapse to zero and ships do not pick up useful
; AI rotation. Slots spawn at the same |x| (= 800) and z (= COBRA_Z_MAX); only
; the x sign and initial yaw differ through the per-slot LUTs at the bottom of
; this file.
;---------------------------------------------------------------------------------------
SPAWN_X_LO       = <800
SPAWN_X_HI       = >800
COBRA_A_X_SGN    = $80                  ; cobra A: bit 7 = negative -> left of player
COBRA_B_X_SGN    = $00                  ; cobra B: positive -> right of player
COBRA_A_INIT_YAW = 224                  ; ~315 deg, mirror of B's 32 deg yaw
COBRA_B_INIT_YAW = 32                   ; ~ 45 deg, gentle yaw away from forward


;---------------------------------------------------------------------------------------
; find_free_ship_slot - find a free LUT-backed ship slot.
;
; Returns: C set and X = free slot, or C clear if all supported slots are active.
;---------------------------------------------------------------------------------------
find_free_ship_slot:
        ldx #0
_ffss_loop:
        lda FRIN,x
        beq _ffss_found
        inx
        cpx #DYNAMIC_SHIP_SLOT_COUNT
        bcc _ffss_loop
        clc
        rts
_ffss_found:
        sec
        rts


;---------------------------------------------------------------------------------------
; clear_all_ship_slots - deactivate every LUT-backed slot and preserve a zero
; sentinel at FRIN+NOSH for any future literal FRIN walkers.
;---------------------------------------------------------------------------------------
clear_all_ship_slots:
        ldx #0
_cass_loop:
        jsr despawn_ship
        inx
        cpx #SHIP_LUT_COUNT
        bcc _cass_loop
        lda #0
        sta FRIN+SHIP_LUT_COUNT
        rts


;---------------------------------------------------------------------------------------
; spawn_ship - activate and initialise slot X as ship type A.
;
; Inputs:  X = slot index (0..SHIP_LUT_COUNT-1), A = SHIP_TYPE_*
; Normal encounter/security callers allocate 0..DYNAMIC_SHIP_SLOT_COUNT-1;
; death/debris code can still address all LUT-backed slots directly.
; Outputs: FRIN[X] = type, slot persistent state initialised.
;---------------------------------------------------------------------------------------
spawn_ship:
        sta ss_type
        stx ss_slot

        ; Mark active before respawn_ship so the slot is visible to all FRIN
        ; walkers as soon as initialisation returns.
        sta FRIN,x

        jsr respawn_ship

        ; Type-specific blueprint pointer.
        ldy ss_type
        lda ship_type_blueprint_lo,y
        sta ss_bp_lo
        lda ship_type_blueprint_hi,y
        sta ss_bp_hi

        ldx ss_slot
        lda ship_blueprint_lo,x
        sta cur_self_ptr
        lda ship_blueprint_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda ss_bp_lo
        sta (cur_self_ptr),y
        iny
        lda ss_bp_hi
        sta (cur_self_ptr),y

        ; Cache original blueprint metadata per slot. Header byte $0e is the
        ; max energy/HP, $0f is max speed, and $13 carries weapon metadata
        ; with the low three bits holding the ship's default missile count.
        ldx ss_slot
        jsr load_slot_blueprint_to_cache
        ldy #$0e
        lda blueprint_cache,y
        sta ss_energy
        ldx ss_slot
        sta ship_energy_max,x
        ; MVEIT uses this when applying INWK+28 acceleration, matching Elite's
        ; per-blueprint max-speed clamp without reading bank 1 every frame.
        ldy #$0f
        lda blueprint_cache,y
        ldx ss_slot
        sta ship_speed_max,x
        ldy #$13
        lda blueprint_cache,y
        sta ss_weapon
        and #$07
        sta ss_missiles
        lda ss_weapon
        and #%00111000
        lsr a
        lsr a
        lsr a
        sta ss_laser_power

        ; Store blueprint-backed HP and missile metadata into the original
        ; INWK tail. The death flash uses ship_death_timer instead.
        ldx ss_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #INWK_ENERGY
        lda ss_energy
        sta (cur_pos_ptr),y
        ldy #INWK_EXPL
        lda ss_missiles
        sta (cur_pos_ptr),y
        ldy ss_type
        lda ship_type_ai,y
        sta ss_ai
        ldy #INWK_AI
        lda ss_ai
        sta (cur_pos_ptr),y
        ldx ss_slot
        lda ss_laser_power
        sta ship_laser_power,x

        ; Type-specific default speed.
        ldx ss_slot
        lda ship_speed_lo,x
        sta cur_self_ptr
        lda ship_speed_hi,x
        sta cur_self_ptr+1
        ldy ss_type
        lda ship_type_speed,y
        ldy #0
        sta (cur_self_ptr),y

        ; Type-specific initial self-rotation counters.
        ldy ss_type
        lda ship_type_self_alpha,y
        sta ss_alpha
        lda ship_type_self_beta,y
        sta ss_beta
        ldx ss_slot
        lda ship_self_lo,x
        sta cur_self_ptr
        lda ship_self_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda ss_alpha
        sta (cur_self_ptr),y
        iny
        lda ss_beta
        sta (cur_self_ptr),y

        ; Original E% defaults: trader / hunter / hostile / pirate /
        ; innocent / cop / escape-pod role bits start on the spawned type.
        ldy ss_type
        lda ship_type_newb,y
        sta ss_newb
        ldx ss_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #INWK_NEWB
        lda ss_newb
        sta (cur_pos_ptr),y

        ; Clear any stale scanner cache from a previous occupant.
        ldx ss_slot
        jsr clear_ship_scan_cache
        rts


;---------------------------------------------------------------------------------------
; despawn_ship - deactivate slot X and clear its scan cache.
;---------------------------------------------------------------------------------------
despawn_ship:
        lda #0
        sta FRIN,x
        sta ship_speed_max,x
        sta ship_energy_max,x
        sta ship_laser_power,x
        sta ship_death_timer,x
        sta ship_cargo_type,x
        sta ship_fire_visible,x
        sta ship_fire_x_lo,x
        jsr clear_ship_scan_cache
        rts


;---------------------------------------------------------------------------------------
; clear_ship_scan_cache - zero slot X's four-byte scanner cache.
;---------------------------------------------------------------------------------------
clear_ship_scan_cache:
        stx css_slot
        lda ship_scan_lo,x
        sta cur_self_ptr
        lda ship_scan_hi,x
        sta cur_self_ptr+1
        ldy #3
        lda #0
_css_loop:
        sta (cur_self_ptr),y
        dey
        bpl _css_loop
        ldx css_slot
        rts


;---------------------------------------------------------------------------------------
; respawn_ship - reset slot X's persistent state to just-spawned values:
;   wx     = (800, ship_init_x_sgn[X])
;   wy     = 0
;   zdist  = COBRA_Z_MAX, z_sgn = 0   (in front of player)
;   orient = set_orientation_from_yaw(ship_init_yaw[X])
; Also resets the INWK-tail gameplay fields that belong to this ship:
; acceleration, missile/flag byte, AI flags, energy/HP, and NEWB flags. Inputs:
; X = ship slot index (0 = cobra A, 1 = cobra B).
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

        ldy #INWK_ACCEL
        lda #0
        sta (cur_pos_ptr),y

        ; Reset per-slot gameplay metadata that now lives in K% / INWK.
        ldx rs_slot
        lda ship_expl_lo,x
        sta cur_self_ptr
        lda ship_expl_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda #0
        sta (cur_self_ptr),y            ; INWK+31 missiles / flags
        iny
        sta (cur_self_ptr),y            ; INWK+32 AI/aggression flags
        ldy #4
        lda #COBRA_HP_MAX
        sta (cur_self_ptr),y            ; INWK+35 energy / HP
        iny
        lda #0
        sta (cur_self_ptr),y            ; INWK+36 NEWB flags
        ldx rs_slot
        sta ship_death_timer,x
        sta ship_cargo_type,x
        rts

;---------------------------------------------------------------------------------------
; respawn_ship_keep_behavior - move an existing live ship back into the spawn window
; without clearing its current missile/AI/energy/NEWB state.
;
; mveit_advance_one uses this when a ship has gone beyond the rear scanner range. The
; normal spawn_ship path intentionally clears the tail metadata before a caller marks the
; new ship friendly/hostile, but a recycled hostile should not become inert after one pass.
;---------------------------------------------------------------------------------------
respawn_ship_keep_behavior:
        stx rskb_slot

        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_EXPL
        lda (cur_pos_ptr),y
        sta rskb_expl
        ldy #INWK_AI
        lda (cur_pos_ptr),y
        sta rskb_ai
        ldy #INWK_ENERGY
        lda (cur_pos_ptr),y
        sta rskb_energy
        ldy #INWK_NEWB
        lda (cur_pos_ptr),y
        sta rskb_newb

        jsr respawn_ship

        ldx rskb_slot
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1

        ldy #INWK_EXPL
        lda rskb_expl
        sta (cur_pos_ptr),y
        ldy #INWK_AI
        lda rskb_ai
        sta (cur_pos_ptr),y
        ldy #INWK_ENERGY
        lda rskb_energy
        sta (cur_pos_ptr),y
        ldy #INWK_NEWB
        lda rskb_newb
        sta (cur_pos_ptr),y
        rts

rs_slot: .byte 0
ss_slot: .byte 0
ss_type: .byte 0
ss_bp_lo: .byte 0
ss_bp_hi: .byte 0
ss_alpha: .byte 0
ss_beta: .byte 0
ss_newb: .byte 0
ss_ai: .byte 0
ss_energy: .byte 0
ss_weapon: .byte 0
ss_missiles: .byte 0
ss_laser_power: .byte 0
css_slot: .byte 0
rskb_slot:  .byte 0
rskb_expl:  .byte 0
rskb_ai:    .byte 0
rskb_energy:.byte 0
rskb_newb:  .byte 0


;---------------------------------------------------------------------------------------
; Per-ship world-relative position. These names are aliases into K_PCT slots,
; not separate storage. Layout matches INWK_X_LO..INWK_Z_SGN exactly:
; wx_lo/hi/sgn, wy_lo/hi/sgn, z_lo/hi/sgn.
;---------------------------------------------------------------------------------------
SHIP_SLOT_A          = K_PCT + 0 * NI
SHIP_SLOT_B          = K_PCT + 1 * NI

cb_a_wx_lo           = SHIP_SLOT_A + INWK_X_LO
cb_a_wx_hi           = SHIP_SLOT_A + INWK_X_HI
cb_a_wx_sgn          = SHIP_SLOT_A + INWK_X_SGN
cb_a_wy_lo           = SHIP_SLOT_A + INWK_Y_LO
cb_a_wy_hi           = SHIP_SLOT_A + INWK_Y_HI
cb_a_wy_sgn          = SHIP_SLOT_A + INWK_Y_SGN
cb_a_zdist           = SHIP_SLOT_A + INWK_Z_LO
cb_a_z_sgn           = SHIP_SLOT_A + INWK_Z_SGN

cb_b_wx_lo           = SHIP_SLOT_B + INWK_X_LO
cb_b_wx_hi           = SHIP_SLOT_B + INWK_X_HI
cb_b_wx_sgn          = SHIP_SLOT_B + INWK_X_SGN
cb_b_wy_lo           = SHIP_SLOT_B + INWK_Y_LO
cb_b_wy_hi           = SHIP_SLOT_B + INWK_Y_HI
cb_b_wy_sgn          = SHIP_SLOT_B + INWK_Y_SGN
cb_b_zdist           = SHIP_SLOT_B + INWK_Z_LO
cb_b_z_sgn           = SHIP_SLOT_B + INWK_Z_SGN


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
cb_a_nosev           = SHIP_SLOT_A + INWK_NOSEV_X_LO
cb_a_roofv           = SHIP_SLOT_A + INWK_ROOFV_X_LO
cb_a_sidev           = SHIP_SLOT_A + INWK_SIDEV_X_LO

cb_b_nosev           = SHIP_SLOT_B + INWK_NOSEV_X_LO
cb_b_roofv           = SHIP_SLOT_B + INWK_ROOFV_X_LO
cb_b_sidev           = SHIP_SLOT_B + INWK_SIDEV_X_LO


;---------------------------------------------------------------------------------------
; Per-ship forward speed (8-bit unsigned). Each frame, ship.position +=
; ship.nosev * ship.speed (in world frame), giving each cobra independent
; motion along its own facing. See compute_ship_velocity.
;---------------------------------------------------------------------------------------
cb_a_speed           = SHIP_SLOT_A + INWK_SPEED
cb_b_speed           = SHIP_SLOT_B + INWK_SPEED


;---------------------------------------------------------------------------------------
; Per-ship self-rotation counters. Match Elite's INWK byte 29 (roll/alpha)
; and byte 30 (pitch/beta): a single byte per axis with bit 7 = sign and
; bits 0..6 = duration counter. Zero means "no self-rotation". Set by
; tactics_update; read by mveit_advance_one Step 5 (which decrements per
; the upstream Part 8 rule -- mag -- 1 each frame unless mag == $7F, the
; no-damping marker -- before invoking mveit_rotate_self_block).
;---------------------------------------------------------------------------------------
cb_a_self_alpha      = SHIP_SLOT_A + INWK_ALPHA ; roll  counter (sign+mag)
cb_a_self_beta       = SHIP_SLOT_A + INWK_BETA  ; pitch counter (sign+mag)
cb_b_self_alpha      = SHIP_SLOT_B + INWK_ALPHA
cb_b_self_beta       = SHIP_SLOT_B + INWK_BETA


;---------------------------------------------------------------------------------------
; Per-ship gameplay metadata from the tail of Elite's INWK block.
; These are slot-local fields rather than single globals. cb_hp and
; cb_death_flash remain legacy aliases to slot 0 for older setup/title code;
; in-game laser targeting, damage, and explosion rendering use the LUTs below.
;---------------------------------------------------------------------------------------
cb_a_expl            = SHIP_SLOT_A + INWK_EXPL
cb_a_ai              = SHIP_SLOT_A + INWK_AI
cb_a_energy          = SHIP_SLOT_A + INWK_ENERGY
cb_a_newb            = SHIP_SLOT_A + INWK_NEWB

cb_b_expl            = SHIP_SLOT_B + INWK_EXPL
cb_b_ai              = SHIP_SLOT_B + INWK_AI
cb_b_energy          = SHIP_SLOT_B + INWK_ENERGY
cb_b_newb            = SHIP_SLOT_B + INWK_NEWB

cb_death_flash       = cb_a_expl        ; legacy slot-0 explosion alias
cb_hp                = cb_a_energy      ; legacy slot-0 HP/energy alias


;---------------------------------------------------------------------------------------
; Per-ship blueprint pointer. Each ship picks any blueprint we've loaded
; from SHIPS.bin; setup_blueprint_state then derives vertex/edge/face
; addresses and counts at render time from the blueprint header bytes.
;---------------------------------------------------------------------------------------
cb_a_blueprint_ptr:  .word 0
cb_b_blueprint_ptr:  .word 0
cb_c_blueprint_ptr:  .word 0
cb_d_blueprint_ptr:  .word 0
cb_e_blueprint_ptr:  .word 0
cb_f_blueprint_ptr:  .word 0
cb_g_blueprint_ptr:  .word 0
cb_h_blueprint_ptr:  .word 0
cb_i_blueprint_ptr:  .word 0
cb_j_blueprint_ptr:  .word 0
cb_k_blueprint_ptr:  .word 0
cb_l_blueprint_ptr:  .word 0
cb_m_blueprint_ptr:  .word 0


;---------------------------------------------------------------------------------------
; Per-ship camera-space position (high byte + sign per axis), snapshotted
; right after each compute_target_camera_position call in _ac_render. The
; compass reads these directly. The scanner first maps them back out of the
; selected F1/F3/F5/F7 camera view, so radar markers do not move just because
; the pilot changes view.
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
cb_c_cam_x_hi:       .byte 0
cb_c_cam_x_sgn:      .byte 0
cb_c_cam_y_hi:       .byte 0
cb_c_cam_y_sgn:      .byte 0
cb_c_cam_z_hi:       .byte 0
cb_c_cam_z_sgn:      .byte 0
cb_d_cam_x_hi:       .byte 0
cb_d_cam_x_sgn:      .byte 0
cb_d_cam_y_hi:       .byte 0
cb_d_cam_y_sgn:      .byte 0
cb_d_cam_z_hi:       .byte 0
cb_d_cam_z_sgn:      .byte 0
cb_e_cam_x_hi:       .byte 0
cb_e_cam_x_sgn:      .byte 0
cb_e_cam_y_hi:       .byte 0
cb_e_cam_y_sgn:      .byte 0
cb_e_cam_z_hi:       .byte 0
cb_e_cam_z_sgn:      .byte 0
cb_f_cam_x_hi:       .byte 0
cb_f_cam_x_sgn:      .byte 0
cb_f_cam_y_hi:       .byte 0
cb_f_cam_y_sgn:      .byte 0
cb_f_cam_z_hi:       .byte 0
cb_f_cam_z_sgn:      .byte 0
cb_g_cam_x_hi:       .byte 0
cb_g_cam_x_sgn:      .byte 0
cb_g_cam_y_hi:       .byte 0
cb_g_cam_y_sgn:      .byte 0
cb_g_cam_z_hi:       .byte 0
cb_g_cam_z_sgn:      .byte 0
cb_h_cam_x_hi:       .byte 0
cb_h_cam_x_sgn:      .byte 0
cb_h_cam_y_hi:       .byte 0
cb_h_cam_y_sgn:      .byte 0
cb_h_cam_z_hi:       .byte 0
cb_h_cam_z_sgn:      .byte 0
cb_i_cam_x_hi:       .byte 0
cb_i_cam_x_sgn:      .byte 0
cb_i_cam_y_hi:       .byte 0
cb_i_cam_y_sgn:      .byte 0
cb_i_cam_z_hi:       .byte 0
cb_i_cam_z_sgn:      .byte 0
cb_j_cam_x_hi:       .byte 0
cb_j_cam_x_sgn:      .byte 0
cb_j_cam_y_hi:       .byte 0
cb_j_cam_y_sgn:      .byte 0
cb_j_cam_z_hi:       .byte 0
cb_j_cam_z_sgn:      .byte 0
cb_k_cam_x_hi:       .byte 0
cb_k_cam_x_sgn:      .byte 0
cb_k_cam_y_hi:       .byte 0
cb_k_cam_y_sgn:      .byte 0
cb_k_cam_z_hi:       .byte 0
cb_k_cam_z_sgn:      .byte 0
cb_l_cam_x_hi:       .byte 0
cb_l_cam_x_sgn:      .byte 0
cb_l_cam_y_hi:       .byte 0
cb_l_cam_y_sgn:      .byte 0
cb_l_cam_z_hi:       .byte 0
cb_l_cam_z_sgn:      .byte 0
cb_m_cam_x_hi:       .byte 0
cb_m_cam_x_sgn:      .byte 0
cb_m_cam_y_hi:       .byte 0
cb_m_cam_y_sgn:      .byte 0
cb_m_cam_z_hi:       .byte 0
cb_m_cam_z_sgn:      .byte 0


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
cb_c_scan_x:        .byte 0
cb_c_scan_dot_y:    .byte 0
cb_c_scan_base_y:   .byte 0
cb_c_scan_visible:  .byte 0
cb_d_scan_x:        .byte 0
cb_d_scan_dot_y:    .byte 0
cb_d_scan_base_y:   .byte 0
cb_d_scan_visible:  .byte 0
cb_e_scan_x:        .byte 0
cb_e_scan_dot_y:    .byte 0
cb_e_scan_base_y:   .byte 0
cb_e_scan_visible:  .byte 0
cb_f_scan_x:        .byte 0
cb_f_scan_dot_y:    .byte 0
cb_f_scan_base_y:   .byte 0
cb_f_scan_visible:  .byte 0
cb_g_scan_x:        .byte 0
cb_g_scan_dot_y:    .byte 0
cb_g_scan_base_y:   .byte 0
cb_g_scan_visible:  .byte 0
cb_h_scan_x:        .byte 0
cb_h_scan_dot_y:    .byte 0
cb_h_scan_base_y:   .byte 0
cb_h_scan_visible:  .byte 0
cb_i_scan_x:        .byte 0
cb_i_scan_dot_y:    .byte 0
cb_i_scan_base_y:   .byte 0
cb_i_scan_visible:  .byte 0
cb_j_scan_x:        .byte 0
cb_j_scan_dot_y:    .byte 0
cb_j_scan_base_y:   .byte 0
cb_j_scan_visible:  .byte 0
cb_k_scan_x:        .byte 0
cb_k_scan_dot_y:    .byte 0
cb_k_scan_base_y:   .byte 0
cb_k_scan_visible:  .byte 0
cb_l_scan_x:        .byte 0
cb_l_scan_dot_y:    .byte 0
cb_l_scan_base_y:   .byte 0
cb_l_scan_visible:  .byte 0
cb_m_scan_x:        .byte 0
cb_m_scan_dot_y:    .byte 0
cb_m_scan_base_y:   .byte 0
cb_m_scan_visible:  .byte 0


;---------------------------------------------------------------------------------------
; Per-ship pointer LUTs. Indexed by K% slot. Slot 11 is normally occupied by
; the planet/sun negative FRIN marker and skipped by ship walkers; slot 12 is
; the station's generic Coriolis/Dodo ship entry. The death scene reuses the
; first five dynamic slots as ordinary debris slots while the celestials are
; inactive, matching Elite's "spawn five objects then run M%" death-screen shape.
;---------------------------------------------------------------------------------------
ship_orient_lo:  .byte <(K_PCT + 0*NI + INWK_NOSEV_X_LO), <(K_PCT + 1*NI + INWK_NOSEV_X_LO), <(K_PCT + 2*NI + INWK_NOSEV_X_LO), <(K_PCT + 3*NI + INWK_NOSEV_X_LO)
                 .byte <(K_PCT + 4*NI + INWK_NOSEV_X_LO), <(K_PCT + 5*NI + INWK_NOSEV_X_LO), <(K_PCT + 6*NI + INWK_NOSEV_X_LO), <(K_PCT + 7*NI + INWK_NOSEV_X_LO)
                 .byte <(K_PCT + 8*NI + INWK_NOSEV_X_LO), <(K_PCT + 9*NI + INWK_NOSEV_X_LO), <(K_PCT + 10*NI + INWK_NOSEV_X_LO), <(K_PCT + 11*NI + INWK_NOSEV_X_LO)
                 .byte <(K_PCT + 12*NI + INWK_NOSEV_X_LO)
ship_orient_hi:  .byte >(K_PCT + 0*NI + INWK_NOSEV_X_LO), >(K_PCT + 1*NI + INWK_NOSEV_X_LO), >(K_PCT + 2*NI + INWK_NOSEV_X_LO), >(K_PCT + 3*NI + INWK_NOSEV_X_LO)
                 .byte >(K_PCT + 4*NI + INWK_NOSEV_X_LO), >(K_PCT + 5*NI + INWK_NOSEV_X_LO), >(K_PCT + 6*NI + INWK_NOSEV_X_LO), >(K_PCT + 7*NI + INWK_NOSEV_X_LO)
                 .byte >(K_PCT + 8*NI + INWK_NOSEV_X_LO), >(K_PCT + 9*NI + INWK_NOSEV_X_LO), >(K_PCT + 10*NI + INWK_NOSEV_X_LO), >(K_PCT + 11*NI + INWK_NOSEV_X_LO)
                 .byte >(K_PCT + 12*NI + INWK_NOSEV_X_LO)
ship_pos_lo:     .byte <(K_PCT + 0*NI + INWK_X_LO), <(K_PCT + 1*NI + INWK_X_LO), <(K_PCT + 2*NI + INWK_X_LO), <(K_PCT + 3*NI + INWK_X_LO)
                 .byte <(K_PCT + 4*NI + INWK_X_LO), <(K_PCT + 5*NI + INWK_X_LO), <(K_PCT + 6*NI + INWK_X_LO), <(K_PCT + 7*NI + INWK_X_LO)
                 .byte <(K_PCT + 8*NI + INWK_X_LO), <(K_PCT + 9*NI + INWK_X_LO), <(K_PCT + 10*NI + INWK_X_LO), <(K_PCT + 11*NI + INWK_X_LO)
                 .byte <(K_PCT + 12*NI + INWK_X_LO)
ship_pos_hi:     .byte >(K_PCT + 0*NI + INWK_X_LO), >(K_PCT + 1*NI + INWK_X_LO), >(K_PCT + 2*NI + INWK_X_LO), >(K_PCT + 3*NI + INWK_X_LO)
                 .byte >(K_PCT + 4*NI + INWK_X_LO), >(K_PCT + 5*NI + INWK_X_LO), >(K_PCT + 6*NI + INWK_X_LO), >(K_PCT + 7*NI + INWK_X_LO)
                 .byte >(K_PCT + 8*NI + INWK_X_LO), >(K_PCT + 9*NI + INWK_X_LO), >(K_PCT + 10*NI + INWK_X_LO), >(K_PCT + 11*NI + INWK_X_LO)
                 .byte >(K_PCT + 12*NI + INWK_X_LO)
ship_self_lo:    .byte <(K_PCT + 0*NI + INWK_ALPHA), <(K_PCT + 1*NI + INWK_ALPHA), <(K_PCT + 2*NI + INWK_ALPHA), <(K_PCT + 3*NI + INWK_ALPHA)
                 .byte <(K_PCT + 4*NI + INWK_ALPHA), <(K_PCT + 5*NI + INWK_ALPHA), <(K_PCT + 6*NI + INWK_ALPHA), <(K_PCT + 7*NI + INWK_ALPHA)
                 .byte <(K_PCT + 8*NI + INWK_ALPHA), <(K_PCT + 9*NI + INWK_ALPHA), <(K_PCT + 10*NI + INWK_ALPHA), <(K_PCT + 11*NI + INWK_ALPHA)
                 .byte <(K_PCT + 12*NI + INWK_ALPHA)
ship_self_hi:    .byte >(K_PCT + 0*NI + INWK_ALPHA), >(K_PCT + 1*NI + INWK_ALPHA), >(K_PCT + 2*NI + INWK_ALPHA), >(K_PCT + 3*NI + INWK_ALPHA)
                 .byte >(K_PCT + 4*NI + INWK_ALPHA), >(K_PCT + 5*NI + INWK_ALPHA), >(K_PCT + 6*NI + INWK_ALPHA), >(K_PCT + 7*NI + INWK_ALPHA)
                 .byte >(K_PCT + 8*NI + INWK_ALPHA), >(K_PCT + 9*NI + INWK_ALPHA), >(K_PCT + 10*NI + INWK_ALPHA), >(K_PCT + 11*NI + INWK_ALPHA)
                 .byte >(K_PCT + 12*NI + INWK_ALPHA)
ship_speed_lo:   .byte <(K_PCT + 0*NI + INWK_SPEED), <(K_PCT + 1*NI + INWK_SPEED), <(K_PCT + 2*NI + INWK_SPEED), <(K_PCT + 3*NI + INWK_SPEED)
                 .byte <(K_PCT + 4*NI + INWK_SPEED), <(K_PCT + 5*NI + INWK_SPEED), <(K_PCT + 6*NI + INWK_SPEED), <(K_PCT + 7*NI + INWK_SPEED)
                 .byte <(K_PCT + 8*NI + INWK_SPEED), <(K_PCT + 9*NI + INWK_SPEED), <(K_PCT + 10*NI + INWK_SPEED), <(K_PCT + 11*NI + INWK_SPEED)
                 .byte <(K_PCT + 12*NI + INWK_SPEED)
ship_speed_hi:   .byte >(K_PCT + 0*NI + INWK_SPEED), >(K_PCT + 1*NI + INWK_SPEED), >(K_PCT + 2*NI + INWK_SPEED), >(K_PCT + 3*NI + INWK_SPEED)
                 .byte >(K_PCT + 4*NI + INWK_SPEED), >(K_PCT + 5*NI + INWK_SPEED), >(K_PCT + 6*NI + INWK_SPEED), >(K_PCT + 7*NI + INWK_SPEED)
                 .byte >(K_PCT + 8*NI + INWK_SPEED), >(K_PCT + 9*NI + INWK_SPEED), >(K_PCT + 10*NI + INWK_SPEED), >(K_PCT + 11*NI + INWK_SPEED)
                 .byte >(K_PCT + 12*NI + INWK_SPEED)
ship_expl_lo:    .byte <(K_PCT + 0*NI + INWK_EXPL), <(K_PCT + 1*NI + INWK_EXPL), <(K_PCT + 2*NI + INWK_EXPL), <(K_PCT + 3*NI + INWK_EXPL)
                 .byte <(K_PCT + 4*NI + INWK_EXPL), <(K_PCT + 5*NI + INWK_EXPL), <(K_PCT + 6*NI + INWK_EXPL), <(K_PCT + 7*NI + INWK_EXPL)
                 .byte <(K_PCT + 8*NI + INWK_EXPL), <(K_PCT + 9*NI + INWK_EXPL), <(K_PCT + 10*NI + INWK_EXPL), <(K_PCT + 11*NI + INWK_EXPL)
                 .byte <(K_PCT + 12*NI + INWK_EXPL)
ship_expl_hi:    .byte >(K_PCT + 0*NI + INWK_EXPL), >(K_PCT + 1*NI + INWK_EXPL), >(K_PCT + 2*NI + INWK_EXPL), >(K_PCT + 3*NI + INWK_EXPL)
                 .byte >(K_PCT + 4*NI + INWK_EXPL), >(K_PCT + 5*NI + INWK_EXPL), >(K_PCT + 6*NI + INWK_EXPL), >(K_PCT + 7*NI + INWK_EXPL)
                 .byte >(K_PCT + 8*NI + INWK_EXPL), >(K_PCT + 9*NI + INWK_EXPL), >(K_PCT + 10*NI + INWK_EXPL), >(K_PCT + 11*NI + INWK_EXPL)
                 .byte >(K_PCT + 12*NI + INWK_EXPL)
ship_energy_lo:  .byte <(K_PCT + 0*NI + INWK_ENERGY), <(K_PCT + 1*NI + INWK_ENERGY), <(K_PCT + 2*NI + INWK_ENERGY), <(K_PCT + 3*NI + INWK_ENERGY)
                 .byte <(K_PCT + 4*NI + INWK_ENERGY), <(K_PCT + 5*NI + INWK_ENERGY), <(K_PCT + 6*NI + INWK_ENERGY), <(K_PCT + 7*NI + INWK_ENERGY)
                 .byte <(K_PCT + 8*NI + INWK_ENERGY), <(K_PCT + 9*NI + INWK_ENERGY), <(K_PCT + 10*NI + INWK_ENERGY), <(K_PCT + 11*NI + INWK_ENERGY)
                 .byte <(K_PCT + 12*NI + INWK_ENERGY)
ship_energy_hi:  .byte >(K_PCT + 0*NI + INWK_ENERGY), >(K_PCT + 1*NI + INWK_ENERGY), >(K_PCT + 2*NI + INWK_ENERGY), >(K_PCT + 3*NI + INWK_ENERGY)
                 .byte >(K_PCT + 4*NI + INWK_ENERGY), >(K_PCT + 5*NI + INWK_ENERGY), >(K_PCT + 6*NI + INWK_ENERGY), >(K_PCT + 7*NI + INWK_ENERGY)
                 .byte >(K_PCT + 8*NI + INWK_ENERGY), >(K_PCT + 9*NI + INWK_ENERGY), >(K_PCT + 10*NI + INWK_ENERGY), >(K_PCT + 11*NI + INWK_ENERGY)
                 .byte >(K_PCT + 12*NI + INWK_ENERGY)
ship_init_x_sgn: .byte COBRA_A_X_SGN, COBRA_B_X_SGN, COBRA_A_X_SGN, COBRA_B_X_SGN
                 .byte COBRA_A_X_SGN, COBRA_B_X_SGN, COBRA_A_X_SGN, COBRA_B_X_SGN
                 .byte COBRA_A_X_SGN, COBRA_B_X_SGN, COBRA_A_X_SGN, COBRA_B_X_SGN
                 .byte COBRA_A_X_SGN
ship_init_yaw:   .byte COBRA_A_INIT_YAW, COBRA_B_INIT_YAW, COBRA_A_INIT_YAW, COBRA_B_INIT_YAW
                 .byte COBRA_A_INIT_YAW, COBRA_B_INIT_YAW, COBRA_A_INIT_YAW, COBRA_B_INIT_YAW
                 .byte COBRA_A_INIT_YAW, COBRA_B_INIT_YAW, COBRA_A_INIT_YAW, COBRA_B_INIT_YAW
                 .byte COBRA_A_INIT_YAW
ship_blueprint_lo: .byte <cb_a_blueprint_ptr, <cb_b_blueprint_ptr, <cb_c_blueprint_ptr, <cb_d_blueprint_ptr
                  .byte <cb_e_blueprint_ptr, <cb_f_blueprint_ptr, <cb_g_blueprint_ptr, <cb_h_blueprint_ptr
                  .byte <cb_i_blueprint_ptr, <cb_j_blueprint_ptr, <cb_k_blueprint_ptr, <cb_l_blueprint_ptr
                  .byte <cb_m_blueprint_ptr
ship_blueprint_hi: .byte >cb_a_blueprint_ptr, >cb_b_blueprint_ptr, >cb_c_blueprint_ptr, >cb_d_blueprint_ptr
                  .byte >cb_e_blueprint_ptr, >cb_f_blueprint_ptr, >cb_g_blueprint_ptr, >cb_h_blueprint_ptr
                  .byte >cb_i_blueprint_ptr, >cb_j_blueprint_ptr, >cb_k_blueprint_ptr, >cb_l_blueprint_ptr
                  .byte >cb_m_blueprint_ptr
ship_cam_dest_lo:  .byte <cb_a_cam_x_hi, <cb_b_cam_x_hi, <cb_c_cam_x_hi, <cb_d_cam_x_hi
                  .byte <cb_e_cam_x_hi, <cb_f_cam_x_hi, <cb_g_cam_x_hi, <cb_h_cam_x_hi
                  .byte <cb_i_cam_x_hi, <cb_j_cam_x_hi, <cb_k_cam_x_hi, <cb_l_cam_x_hi
                  .byte <cb_m_cam_x_hi
ship_cam_dest_hi:  .byte >cb_a_cam_x_hi, >cb_b_cam_x_hi, >cb_c_cam_x_hi, >cb_d_cam_x_hi
                  .byte >cb_e_cam_x_hi, >cb_f_cam_x_hi, >cb_g_cam_x_hi, >cb_h_cam_x_hi
                  .byte >cb_i_cam_x_hi, >cb_j_cam_x_hi, >cb_k_cam_x_hi, >cb_l_cam_x_hi
                  .byte >cb_m_cam_x_hi
ship_scan_lo:      .byte <cb_a_scan_x, <cb_b_scan_x, <cb_c_scan_x, <cb_d_scan_x
                  .byte <cb_e_scan_x, <cb_f_scan_x, <cb_g_scan_x, <cb_h_scan_x
                  .byte <cb_i_scan_x, <cb_j_scan_x, <cb_k_scan_x, <cb_l_scan_x
                  .byte <cb_m_scan_x
ship_scan_hi:      .byte >cb_a_scan_x, >cb_b_scan_x, >cb_c_scan_x, >cb_d_scan_x
                  .byte >cb_e_scan_x, >cb_f_scan_x, >cb_g_scan_x, >cb_h_scan_x
                  .byte >cb_i_scan_x, >cb_j_scan_x, >cb_k_scan_x, >cb_l_scan_x
                  .byte >cb_m_scan_x

; Per-slot enemy-laser visible counter. tactics_update writes
; ENEMY_FIRE_VIS_FRAMES here when this slot fires; the per-ship render in
; animate_cobra decrements it and draws a red line from the ship's projected
; centre to a per-slot bottom-edge impact point while the counter is non-zero.
ship_fire_visible: .fill SHIP_LUT_COUNT, 0
ship_fire_x_lo:    .fill SHIP_LUT_COUNT, 0 ; impact-point x (low byte) along ENEMY_FIRE_IMPACT_Y
ship_speed_max:    .fill SHIP_LUT_COUNT, 0 ; cached blueprint header byte $0f
ship_energy_max:   .fill SHIP_LUT_COUNT, 0 ; cached blueprint header byte $0e
ship_laser_power:  .fill SHIP_LUT_COUNT, 0 ; cached blueprint header byte $13 bits 3..5
ship_death_timer:  .fill SHIP_LUT_COUNT, 0 ; viewport death-flash lifetime
ship_cargo_type:   .fill SHIP_LUT_COUNT, 0 ; commodity index carried by cargo/alloy objects


;---------------------------------------------------------------------------------------
; Ship-type defaults. FRIN stores these type ids; spawn_ship maps them to the
; per-slot blueprint pointer and initial movement defaults.
;---------------------------------------------------------------------------------------
ship_type_blueprint_lo:
        .byte 0
        .byte <missile_blueprint, <station_blueprint, <escape_pod_blueprint, <alloy_blueprint
        .byte <cargo_blueprint, <boulder_blueprint, <asteroid_blueprint, <splinter_blueprint
        .byte <shuttle_blueprint, <transporter_blueprint, <cobra_blueprint, <python_blueprint
        .byte <boa_blueprint, <anaconda_blueprint, <rock_hermit_blueprint, <viper_blueprint
        .byte <sidewinder_blueprint, <mamba_blueprint, <krait_blueprint, <adder_blueprint
        .byte <gecko_blueprint, <cobra_mk1_blueprint, <worm_blueprint, <cobra_pirate_blueprint
        .byte <asp_mk2_blueprint, <python_pirate_blueprint, <fer_de_lance_blueprint, <moray_blueprint
        .byte <thargoid_blueprint, <thargon_blueprint, <constrictor_blueprint, <cougar_blueprint
        .byte <dodo_blueprint
ship_type_blueprint_hi:
        .byte 0
        .byte >missile_blueprint, >station_blueprint, >escape_pod_blueprint, >alloy_blueprint
        .byte >cargo_blueprint, >boulder_blueprint, >asteroid_blueprint, >splinter_blueprint
        .byte >shuttle_blueprint, >transporter_blueprint, >cobra_blueprint, >python_blueprint
        .byte >boa_blueprint, >anaconda_blueprint, >rock_hermit_blueprint, >viper_blueprint
        .byte >sidewinder_blueprint, >mamba_blueprint, >krait_blueprint, >adder_blueprint
        .byte >gecko_blueprint, >cobra_mk1_blueprint, >worm_blueprint, >cobra_pirate_blueprint
        .byte >asp_mk2_blueprint, >python_pirate_blueprint, >fer_de_lance_blueprint, >moray_blueprint
        .byte >thargoid_blueprint, >thargon_blueprint, >constrictor_blueprint, >cougar_blueprint
        .byte >dodo_blueprint
ship_type_speed:
        .byte 0, 32, 0, 8, 6, 6, 4, 4, 6, 2, 2, 2, 2, 2, 2, 0, 2
        .byte 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 0
ship_type_self_alpha:
        .byte 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2
        .byte 2, 2, 2, 2, 2, 2, 2, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0
ship_type_self_beta:
        .byte 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1
        .byte 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0

; Default INWK+32 AI flags by type. Spawn-context helpers still override or
; clear these for police/traders/passive cargo; this table gives directly
; spawned hostile/hunter types active behaviour instead of inert hulls.
ship_type_ai:
        .byte 0                         ; 0 none
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 1 Missile
        .byte 0                         ; 2 Coriolis station
        .byte 0                         ; 3 Escape pod
        .byte 0                         ; 4 Alloy plate
        .byte 0                         ; 5 Cargo canister
        .byte 0                         ; 6 Boulder
        .byte 0                         ; 7 Asteroid
        .byte 0                         ; 8 Splinter
        .byte 0                         ; 9 Shuttle
        .byte 0                         ; 10 Transporter
        .byte 0                         ; 11 Cobra Mk III
        .byte 0                         ; 12 Python
        .byte 0                         ; 13 Boa
        .byte 0                         ; 14 Anaconda
        .byte 0                         ; 15 Rock hermit
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 16 Viper
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 17 Sidewinder
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 18 Mamba
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 19 Krait
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 20 Adder
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 21 Gecko
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 22 Cobra Mk I
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 23 Worm
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 24 Cobra Mk III pirate
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 25 Asp Mk II
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 26 Python pirate
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 27 Fer-de-Lance
        .byte SHIP_AI_DEFAULT_HOSTILE   ; 28 Moray
        .byte SHIP_AI_DEFAULT_THARGOID  ; 29 Thargoid
        .byte SHIP_AI_DEFAULT_THARGOID  ; 30 Thargon
        .byte SHIP_AI_DEFAULT_THARGOID  ; 31 Constrictor
        .byte 0                         ; 32 Cougar
        .byte 0                         ; 33 Dodo station

; Original E% default NEWB flags, indexed by this port's FRIN type ids.
ship_type_newb:
        .byte 0                         ; 0 none
        .byte %00000000                 ; 1 Missile
        .byte %00000000                 ; 2 Coriolis station
        .byte %00000001                 ; 3 Escape pod: trader
        .byte %00000000                 ; 4 Alloy plate
        .byte %00000000                 ; 5 Cargo canister
        .byte %00000000                 ; 6 Boulder
        .byte %00000000                 ; 7 Asteroid
        .byte %00000000                 ; 8 Splinter
        .byte %00100001                 ; 9 Shuttle: trader, innocent
        .byte %01100001                 ; 10 Transporter: trader, innocent, cop
        .byte %10100000                 ; 11 Cobra Mk III: innocent, escape pod
        .byte %10100000                 ; 12 Python: innocent, escape pod
        .byte %10100000                 ; 13 Boa: innocent, escape pod
        .byte %10100001                 ; 14 Anaconda: trader, innocent, escape pod
        .byte %10100001                 ; 15 Rock hermit: trader, innocent, escape pod
        .byte %11000010                 ; 16 Viper: hunter, cop, escape pod
        .byte %00001100                 ; 17 Sidewinder: hostile, pirate
        .byte %10001100                 ; 18 Mamba: hostile, pirate, escape pod
        .byte %10001100                 ; 19 Krait: hostile, pirate, escape pod
        .byte %10001100                 ; 20 Adder: hostile, pirate, escape pod
        .byte %00001100                 ; 21 Gecko: hostile, pirate
        .byte %10001100                 ; 22 Cobra Mk I: hostile, pirate, escape pod
        .byte %00000101                 ; 23 Worm: trader, hostile
        .byte %10001100                 ; 24 Cobra Mk III pirate: hostile, pirate, escape pod
        .byte %10001100                 ; 25 Asp Mk II: hostile, pirate, escape pod
        .byte %10001100                 ; 26 Python pirate: hostile, pirate, escape pod
        .byte %10000010                 ; 27 Fer-de-Lance: hunter, escape pod
        .byte %00001100                 ; 28 Moray: hostile, pirate
        .byte %00001100                 ; 29 Thargoid: hostile, pirate
        .byte %00000100                 ; 30 Thargon: hostile
        .byte %00000100                 ; 31 Constrictor: hostile
        .byte %00100000                 ; 32 Cougar: innocent
        .byte %00000000                 ; 33 Dodo station
