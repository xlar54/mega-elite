;=======================================================================================
; celestial.asm - simple planet/world-object rendering.
;
; The flight model currently matches upstream Elite's MVEIT shape: object
; positions live in the player's current camera frame and are mutated each
; frame by player roll, pitch, and forward speed. The planet follows that
; same model instead of using a separate modern camera transform, so it
; responds to F1/F3/F5/F7, pitch, roll, and throttle exactly like the ship
; slots do.
;=======================================================================================

PLANET_INIT_X       = 1400
PLANET_INIT_Y       = 300
PLANET_INIT_Z       = 6400
PLANET_WORLD_RADIUS = 512
PLANET_MIN_RADIUS   = 3
PLANET_MAX_RADIUS   = 128
PLANET_COLOR        = $0d


;---------------------------------------------------------------------------------------
; planet_init - seed the demo planet at a stable in-front camera-frame point.
;---------------------------------------------------------------------------------------
planet_init:
        lda #1
        sta planet_active

        lda #<PLANET_INIT_X
        sta planet_x_lo
        lda #>PLANET_INIT_X
        sta planet_x_hi
        lda #0
        sta planet_x_sgn

        lda #<PLANET_INIT_Y
        sta planet_y_lo
        lda #>PLANET_INIT_Y
        sta planet_y_hi
        lda #0
        sta planet_y_sgn

        lda #<PLANET_INIT_Z
        sta planet_z_lo
        lda #>PLANET_INIT_Z
        sta planet_z_hi
        lda #0
        sta planet_z_sgn
        rts


;---------------------------------------------------------------------------------------
; planet_update - mutate the planet's camera-frame position by the player's
; current roll/pitch/throttle.
;
; This mirrors upstream Elite's planet/sun path in MVEIT (MV40 -> MV45),
; rather than the ship path:
;
;   K2 = y - alpha * x
;   z  = z + beta  * K2
;   y  = K2 - beta * z
;   x  = x + alpha * y
;   z  = z - player_speed
;
; rotate_pos_pair_inplace implements:
;   a = a - b * theta
;   b = b + a_new * theta
;
; so MV40 maps to:
;   rotate (y, x) by +alpha
;   rotate (z, y) by -beta
;
; Uses:
;   mveit_alpha_mag/sgn, mveit_beta_mag/sgn  (prepared by mveit_advance)
;   player_speed
;---------------------------------------------------------------------------------------
planet_update:
        lda planet_active
        bne _pu_active
        rts
_pu_active:
        ; MV40 roll: K2 = y - alpha*x; x = x + alpha*K2.
        ; That is rotate_pos_pair_inplace(a=y, b=x, theta=alpha).
        lda mveit_alpha_mag
        beq _pu_skip_alpha
        sta rot_theta_mag
        lda mveit_alpha_sgn
        sta rot_theta_sgn
        lda #<planet_y_lo
        sta pos_a_ptr
        lda #>planet_y_lo
        sta pos_a_ptr+1
        lda #<planet_x_lo
        sta pos_b_ptr
        lda #>planet_x_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace
_pu_skip_alpha:

        ; MV40 pitch: z = z + beta*y; y = y - beta*z_new.
        ; That is rotate_pos_pair_inplace(a=z, b=y, theta=-beta).
        lda mveit_beta_mag
        beq _pu_skip_beta
        sta rot_theta_mag
        lda mveit_beta_sgn
        eor #$80
        sta rot_theta_sgn
        lda #<planet_z_lo
        sta pos_a_ptr
        lda #>planet_z_lo
        sta pos_a_ptr+1
        lda #<planet_y_lo
        sta pos_b_ptr
        lda #>planet_y_lo
        sta pos_b_ptr+1
        jsr rotate_pos_pair_inplace
_pu_skip_beta:

        ; Player forward speed brings front-facing world objects toward us.
        lda planet_z_lo
        sta ca_base_lo
        lda planet_z_hi
        sta ca_base_hi
        lda planet_z_sgn
        sta ca_base_sgn
        lda player_speed
        sta ca_delta_mag
        lda #$80
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta planet_z_lo
        lda ca_out_hi
        sta planet_z_hi
        lda ca_out_sgn
        sta planet_z_sgn
        rts


;---------------------------------------------------------------------------------------
; rotate_planet_90cw_step - one F1/F3/F5/F7 right-view step:
;   (x,y,z) -> (-z,y,x)
; Same transform as rotate_all_ships_90cw_step.
;---------------------------------------------------------------------------------------
rotate_planet_90cw_step:
        lda planet_active
        bne _rp90_active
        rts
_rp90_active:
        lda planet_x_lo
        sta planet_tmp_lo
        lda planet_x_hi
        sta planet_tmp_hi
        lda planet_x_sgn
        sta planet_tmp_sgn

        lda planet_z_lo
        sta planet_x_lo
        lda planet_z_hi
        sta planet_x_hi
        lda planet_z_sgn
        eor #$80
        sta planet_x_sgn

        lda planet_tmp_lo
        sta planet_z_lo
        lda planet_tmp_hi
        sta planet_z_hi
        lda planet_tmp_sgn
        sta planet_z_sgn
        rts


;---------------------------------------------------------------------------------------
; render_planet - project the planet centre and draw a clipped, distance-scaled
; circle in the flight viewport. Called after stars and before ships.
;---------------------------------------------------------------------------------------
render_planet:
        lda planet_active
        bne _rpl_active
        rts
_rpl_active:
        lda planet_x_lo
        sta tgt_wx_lo
        lda planet_x_hi
        sta tgt_wx_hi
        lda planet_x_sgn
        sta tgt_wx_sgn
        lda planet_y_lo
        sta tgt_wy_lo
        lda planet_y_hi
        sta tgt_wy_hi
        lda planet_y_sgn
        sta tgt_wy_sgn
        lda planet_z_lo
        sta tgt_wz_lo
        lda planet_z_hi
        sta tgt_wz_hi
        lda planet_z_sgn
        sta tgt_wz_sgn
        jsr compute_target_camera_position
        lda cobra_off_screen
        beq _rpl_project
        rts

_rpl_project:
        lda #0
        sta rx_mag
        sta rx_sgn
        sta ry_mag
        sta ry_sgn
        sta rz_mag
        sta rz_sgn
        sta cb_idx
        jsr project_rotated
        lda vertex_screen_valid
        bne _rpl_radius
        rts

_rpl_radius:
        lda vertex_screen_x_lo
        sta planet_screen_x_lo
        lda vertex_screen_x_hi
        sta planet_screen_x_hi
        lda vertex_screen_y
        sta planet_screen_y

        ; radius = PLANET_WORLD_RADIUS * 256 / z
        lda #0
        sta MULTINA
        sta MULTINA+3
        lda #<PLANET_WORLD_RADIUS
        sta MULTINA+1
        lda #>PLANET_WORLD_RADIUS
        sta MULTINA+2
        lda target_cz_world_lo
        sta MULTINB
        lda target_cz_world_hi
        sta MULTINB+1
        lda #0
        sta MULTINB+2
        sta MULTINB+3
_rpl_div_wait:
        bit DIVBUSY
        bmi _rpl_div_wait
        lda DIVOUT+5
        bne _rpl_radius_max
        lda DIVOUT+4
        cmp #PLANET_MIN_RADIUS
        bcs _rpl_radius_min_ok
        lda #PLANET_MIN_RADIUS
_rpl_radius_min_ok:
        cmp #PLANET_MAX_RADIUS
        bcc _rpl_radius_store
_rpl_radius_max:
        lda #PLANET_MAX_RADIUS
_rpl_radius_store:
        sta planet_screen_r

        ; Clip planet pixels to the cockpit viewport. draw_circle plots via
        ; plot_pixel, so the normal bitmap clip gate is enough here.
        lda #1
        sta plot_clip_enabled
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo

        lda planet_screen_x_lo
        sta circ_cx
        lda planet_screen_x_hi
        sta circ_cx+1
        lda planet_screen_y
        sta circ_cy
        lda planet_screen_r
        sta circ_r
        lda #PLANET_COLOR
        sta circ_col
        lda #0
        sta circ_grad
        clc                             ; outline for the first planet slice
        jsr draw_circle

        lda #0
        sta plot_clip_enabled
        rts


planet_active:       .byte 0
planet_x_lo:         .byte 0
planet_x_hi:         .byte 0
planet_x_sgn:        .byte 0
planet_y_lo:         .byte 0
planet_y_hi:         .byte 0
planet_y_sgn:        .byte 0
planet_z_lo:         .byte 0
planet_z_hi:         .byte 0
planet_z_sgn:        .byte 0
planet_tmp_lo:       .byte 0
planet_tmp_hi:       .byte 0
planet_tmp_sgn:      .byte 0
planet_screen_x_lo:  .byte 0
planet_screen_x_hi:  .byte 0
planet_screen_y:     .byte 0
planet_screen_r:     .byte 0
