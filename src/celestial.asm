;=======================================================================================
; celestial.asm - simple planet/world-object rendering.
;
; The flight model follows upstream Elite's MVEIT/PLUT split: live object
; positions stay in the front flight frame and are mutated each frame by player
; roll, pitch, and forward speed. F1/F3/F5/F7 are render-time PLUT transforms,
; so view changes do not permanently rotate the universe.
;=======================================================================================

PLANET_INIT_X       = 0
PLANET_INIT_Y       = 0
PLANET_INIT_Z       = 11200
; Upstream PLANET projects the body radius from numerator (0 96 0), so the
; original 24-bit universe can keep the body far away while still visible.
; This first-pass 16-bit object keeps that same feel by scaling the body up
; with the launch distance: a large planet fills the forward view but still
; takes several seconds to pass because it is physically far away.
PLANET_WORLD_RADIUS = 3072
PLANET_MIN_RADIUS   = 3
PLANET_MAX_RADIUS   = 128
PLANET_HIDE_RADIUS  = 160
PLANET_COLOR        = $0d
PLANET_ALT_GAUGE_W  = 50

; Upstream TT110/NWSPS spawn the station directly behind the player by setting
; z_sign=$80 and z_hi=1 before launch. In our sign-magnitude position layout
; that is simply z = -256, so looking rear immediately after launch shows a
; large station receding behind us.
STATION_INIT_Z      = 256
STATION_COLOR       = $0d
STATION_TIDY_PHASE  = 2
STATION_ROLL_MAG    = $7f
STATION_ROLL_SIGN   = $80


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
        jsr planet_update_instruments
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
        jmp station_update
_pu_active:
        ; MV40 uses the same interleaved MVEIT Part 5 position rotation as
        ; ships. planet_x_lo..planet_z_sgn are laid out as the same contiguous
        ; 9-byte x/y/z block, so point cur_pos_ptr at it and share the exact
        ; routine instead of keeping a subtly divergent planet copy.
        lda #<planet_x_lo
        sta cur_pos_ptr
        lda #>planet_x_lo
        sta cur_pos_ptr+1
        jsr mveit_rotate_position_block

        ; Player speed is applied in the persistent front flight frame, exactly
        ; like upstream MV45. F3/F5/F7 views are render-time PLUT transforms.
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
        jsr planet_update_instruments
        jmp station_update


;---------------------------------------------------------------------------------------
; station_init - seed the Coriolis station directly behind the player, matching
; upstream TT110's "z_sign=$80, z_hi=1" launch setup.
;---------------------------------------------------------------------------------------
station_init:
        lda #1
        sta station_active

        lda #0
        sta station_x_lo
        sta station_x_hi
        sta station_x_sgn
        sta station_y_lo
        sta station_y_hi
        sta station_y_sgn
        sta station_z_lo
        lda #>STATION_INIT_Z
        sta station_z_hi
        lda #$80
        sta station_z_sgn
        lda #0
        sta station_scan_visible

        lda #<station_nosev
        sta cur_orient_ptr
        lda #>station_nosev
        sta cur_orient_ptr+1
        lda #0
        jsr set_orientation_from_yaw
        rts


;---------------------------------------------------------------------------------------
; station_update - update the launch station with the same MVEIT position path
; as ships/planets. The station is behind us in the persistent front frame, so
; z -= speed moves it farther behind as we leave the bay.
;---------------------------------------------------------------------------------------
station_update:
        lda station_active
        bne _su_active
        rts
_su_active:
        ; The station is not yet a FRIN/K% slot, so it does not pass through
        ; mveit_advance_one. Mirror the important orient pieces here: periodic
        ; TIDY before rotation, then player-frame orientation rotation, then
        ; the station's own constant spin. Without this, the position lives in
        ; the updated flight frame while the station axes slowly drift/skew,
        ; which shows up as a folded Coriolis when it recedes.
        lda #<station_nosev
        sta cur_orient_ptr
        sta orient_vec_ptr
        lda #>station_nosev
        sta cur_orient_ptr+1
        sta orient_vec_ptr+1

        .if ENABLE_TIDY != 0
            lda mcnt
            eor #STATION_TIDY_PHASE
            and #TIDY_MASK
            bne _su_skip_tidy
            jsr tidy_ship
        .endif
_su_skip_tidy:

        lda #<station_x_lo
        sta cur_pos_ptr
        lda #>station_x_lo
        sta cur_pos_ptr+1
        jsr mveit_rotate_position_block

        lda station_z_lo
        sta ca_base_lo
        lda station_z_hi
        sta ca_base_hi
        lda station_z_sgn
        sta ca_base_sgn
        lda player_speed
        sta ca_delta_mag
        lda #$80
        sta ca_delta_sgn
        jsr camera_axis_add
        lda ca_out_lo
        sta station_z_lo
        lda ca_out_hi
        sta station_z_hi
        lda ca_out_sgn
        sta station_z_sgn

        ; Match MVEIT Step 4 for normal ships: the universe rotates around
        ; the player, so the station's orientation basis must rotate with its
        ; position before we add the station's own spin.
        jsr mveit_rotate_orient_block

        ; NWSPS gives stations a permanent anti-clockwise roll counter
        ; (INWK+29 = $FF). Our MVS5 wrapper only gates on non-zero magnitude,
        ; but keep $7f here to document the upstream "no damping" shape.
        lda #STATION_ROLL_MAG
        sta mveit_alpha_mag
        lda #STATION_ROLL_SIGN
        sta mveit_alpha_sgn
        lda #0
        sta mveit_beta_mag
        sta mveit_beta_sgn
        jmp mveit_rotate_self_block


;---------------------------------------------------------------------------------------
; planet_update_instruments - feed the classic non-scanner planet instruments.
;
; Upstream Elite does not put planets/suns on the flight scanner (WPSHPS skips
; negative FRIN slots), but COMPAS points at the planet until the station safe
; zone takes over, and ALTIT drives the AL gauge as the player approaches the
; surface. We keep that shape here: copy the planet's current camera-frame
; vector into the shared compass target and derive a conservative first-pass
; altitude-bar width from the dominant high byte.
;
; TODO: replace the dominant-axis approximation with the original squared
; distance / planet-radius test when planet crash/docking safety is wired.
;---------------------------------------------------------------------------------------
planet_update_instruments:
        lda planet_active
        bne _pui_active
        lda #0
        sta compass_target_x_hi
        sta compass_target_x_sgn
        sta compass_target_y_hi
        sta compass_target_y_sgn
        sta compass_target_z_hi
        sta compass_target_z_sgn
        lda #PLANET_ALT_GAUGE_W
        sta planet_altitude_width
        rts

_pui_active:
        lda planet_x_hi
        sta compass_target_x_hi
        lda planet_x_sgn
        sta compass_target_x_sgn
        lda planet_y_hi
        sta compass_target_y_hi
        lda planet_y_sgn
        sta compass_target_y_sgn
        lda planet_z_hi
        sta compass_target_z_hi
        lda planet_z_sgn
        sta compass_target_z_sgn

        ; max_hi = max(|x|, |y|, |z|). Sign-magnitude stores the magnitude
        ; in the hi byte, so the sign bytes are irrelevant here.
        lda planet_x_hi
        cmp planet_y_hi
        bcs _pui_have_xy
        lda planet_y_hi
_pui_have_xy:
        cmp planet_z_hi
        bcs _pui_have_max
        lda planet_z_hi
_pui_have_max:
        ; Treat the planet radius as the zero-altitude floor. Each high-byte
        ; step above the surface is two dashboard pixels, saturated at the
        ; 50px gauge width.
        sec
        sbc #>PLANET_WORLD_RADIUS
        bcs _pui_above_surface
        lda #0
_pui_above_surface:
        asl
        bcc _pui_check_width
        lda #PLANET_ALT_GAUGE_W
        bra _pui_store_alt
_pui_check_width:
        cmp #PLANET_ALT_GAUGE_W+1
        bcc _pui_store_alt
        lda #PLANET_ALT_GAUGE_W
_pui_store_alt:
        sta planet_altitude_width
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
        jsr apply_view_to_tgt_position
        jsr compute_target_camera_position
        lda cobra_off_screen
        beq _rpl_project
        rts

_rpl_project:
        ; Do not apply the original far-distance planet cutoff here. The C64
        ; planet path uses a wider universe scale; with this first-pass 16-bit
        ; body, the old high-byte cutoff makes the planet pop out abruptly when
        ; it recedes in rear view. Let projection shrink it to PLANET_MIN_RADIUS
        ; and let viewport clipping decide whether it is visible.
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

        ; Let a planet slide partly out of the viewport while it is modestly
        ; sized, but reject large near-pass projections before they turn into
        ; the "giant arc wraps back over the cockpit" artifact. This is the
        ; same practical contract as upstream CIRCLE/CHKON: the planet may be
        ; huge, but once it no longer has a stable screen-space projection, we
        ; stop rendering it instead of clipping a near-plane explosion.
        jsr planet_circle_visible_in_viewport
        bcs _rpl_visible
        rts
_rpl_visible:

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


;---------------------------------------------------------------------------------------
; render_station - draw the launch station through the same PLUT/render path as
; ships. Front view culls it while it is behind us; rear view turns it into an
; in-front object, so it appears large and recedes as expected.
;---------------------------------------------------------------------------------------
render_station:
        lda station_active
        bne _rst_active
        rts
_rst_active:
        lda station_x_lo
        sta tgt_wx_lo
        lda station_x_hi
        sta tgt_wx_hi
        lda station_x_sgn
        sta tgt_wx_sgn
        lda station_y_lo
        sta tgt_wy_lo
        lda station_y_hi
        sta tgt_wy_hi
        lda station_y_sgn
        sta tgt_wy_sgn
        lda station_z_lo
        sta tgt_wz_lo
        lda station_z_hi
        sta tgt_wz_hi
        lda station_z_sgn
        sta tgt_wz_sgn

        lda #<station_nosev
        sta cur_orient_ptr
        lda #>station_nosev
        sta cur_orient_ptr+1

        jsr apply_view_to_tgt_and_orient
        jsr compute_target_camera_position
        lda cobra_off_screen
        beq _rst_draw
        rts
_rst_draw:
        lda #<station_blueprint
        sta cur_blueprint_ptr
        lda #>station_blueprint
        sta cur_blueprint_ptr+1
        lda #STATION_COLOR
        sta cb_color
        jmp draw_cobra_at


;---------------------------------------------------------------------------------------
; planet_circle_visible_in_viewport - C=1 if the projected planet circle should
; be drawn, C=0 if it is fully outside the flight viewport or too close/large.
; draw_circle doubles horizontal offsets in 80-column mode, so use the same
; aspect-corrected x radius for the left/right checks.
;---------------------------------------------------------------------------------------
planet_circle_visible_in_viewport:
        lda planet_screen_r
        cmp #PLANET_HIDE_RADIUS+1
        bcs _pcfv_no

        ; Large planets need their centre inside the viewport. This prevents a
        ; big clipped limb from reappearing on the opposite side as z approaches
        ; the behind-camera transition. Smaller distant planets can still slide
        ; partially out of view via the overlap tests below.
        cmp #64
        bcc _pcfv_small_or_medium
        lda planet_screen_y
        cmp #COBRA_VP_TOP
        bcc _pcfv_no
        cmp #COBRA_VP_BOT
        bcs _pcfv_no
        lda planet_screen_x_hi
        bmi _pcfv_no
        cmp #COBRA_VP_RIGHT_HI
        bcc _pcfv_small_or_medium
        bne _pcfv_no
        lda planet_screen_x_lo
        cmp #COBRA_VP_RIGHT_LO
        bcs _pcfv_no
_pcfv_small_or_medium:

        ; Reject if bottom edge is above the viewport: y + r < top.
        clc
        lda planet_screen_y
        adc planet_screen_r
        bcs _pcfv_y_overlaps
        cmp #COBRA_VP_TOP
        bcc _pcfv_no
_pcfv_y_overlaps:

        ; Reject if top edge is below the viewport: y - r >= bottom.
        sec
        lda planet_screen_y
        sbc planet_screen_r
        bcc _pcfv_y_ok                  ; negative top still overlaps
        cmp #COBRA_VP_BOT
        bcs _pcfv_no
_pcfv_y_ok:

        ; xrad = r, doubled in 80-column mode to match draw_circle.
        lda planet_screen_r
        sta planet_tmp_lo
        lda #0
        sta planet_tmp_hi
        lda screen_mode
        cmp #80
        bne _pcfv_xrad_ready
        asl planet_tmp_lo
        rol planet_tmp_hi
_pcfv_xrad_ready:

        ; Reject if right edge is left of the viewport: x + xrad < 0.
        clc
        lda planet_screen_x_lo
        adc planet_tmp_lo
        sta planet_tmp_sgn              ; scratch low byte of right edge
        lda planet_screen_x_hi
        adc planet_tmp_hi
        bmi _pcfv_no

        ; Reject if left edge is right of the viewport: x - xrad >= 320.
        sec
        lda planet_screen_x_lo
        sbc planet_tmp_lo
        sta planet_tmp_sgn              ; scratch low byte of left edge
        lda planet_screen_x_hi
        sbc planet_tmp_hi
        bmi _pcfv_yes                   ; negative left still overlaps
        cmp #COBRA_VP_RIGHT_HI
        bcc _pcfv_yes
        bne _pcfv_no
        lda planet_tmp_sgn
        cmp #COBRA_VP_RIGHT_LO
        bcs _pcfv_no
_pcfv_yes:
        sec
        rts
_pcfv_no:
        clc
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
planet_altitude_width: .byte PLANET_ALT_GAUGE_W

station_active:      .byte 0
station_x_lo:        .byte 0
station_x_hi:        .byte 0
station_x_sgn:       .byte 0
station_y_lo:        .byte 0
station_y_hi:        .byte 0
station_y_sgn:       .byte 0
station_z_lo:        .byte 0
station_z_hi:        .byte 0
station_z_sgn:       .byte 0
station_nosev:       .fill 18, 0
station_scan_x:      .byte 0
station_scan_dot_y:  .byte 0
station_scan_base_y: .byte 0
station_scan_visible: .byte 0

; Current compass target. Planet owns this until station/safe-zone support is
; added, at which point station code should overwrite it while SSPR is active.
compass_target_x_hi:  .byte 0
compass_target_x_sgn: .byte 0
compass_target_y_hi:  .byte 0
compass_target_y_sgn: .byte 0
compass_target_z_hi:  .byte 0
compass_target_z_sgn: .byte 0
