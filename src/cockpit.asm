;=======================================================================================
; cockpit.asm - cockpit chrome: dashboard, scanner, compass, gauges, plus the
; player's combat overlays (lasers, crosshair, hit detection, explosion).
;
; The cockpit is a static frame painted once at game start (draw_dashboard +
; setup_cockpit_chrome in main.asm), with three classes of dynamic overlay
; that update each frame inside the flight loop:
;
;   * Player combat: draw_lasers and draw_crosshair render the player ship's
;     pulse beams + reticle to the bitmap; select_laser_target walks FRIN and
;     runs the bounding-sphere test against each active ship's camera-frame
;     centre. draw_explosion paints a 12-particle ring on a downed ship.
;
;   * Bars + gauges: redraw_sp_bar (speed), redraw_al_bar (altitude), and
;     redraw_rl_bar / redraw_dc_bar (roll, dive/climb) repaint live indicators
;     on the dashboard. These all
;     use the framework set up by draw_rl_bar_base / draw_dc_bar_base which
;     paint the static notched-line backgrounds once.
;
;   * Radar + compass: scanner_update walks the active ships and updates the
;     radar-blob positions; draw_compass redraws the off-screen indicator.
;     These run inside the flight loop alongside the bitmap rebuild so the
;     radar tracks alongside the visible ship.
;
; The cockpit also hosts the double-buffer infrastructure (cockpit_double_
; buffer_setup, cockpit_select_back_buffer, cockpit_flip_buffers, cockpit_
; retarget_view) that swaps between two screen-RAM pages so the next frame
; can be composed off-screen while the current one is on display.
;=======================================================================================

; Pulse laser: SPACE held + cooldown == 0 fires both laser lines for a couple of
; frames. The hit test follows Elite's HITCH: a shot connects when the line of
; fire passes through the cobra's bounding sphere -- i.e. when the cobra's
; apparent (x_lo, y_lo) in camera-frame coords satisfies
; (x_lo^2 + y_lo^2) <= COBRA_TGT_AREA, with x_hi and y_hi both zero. The target
; area constant lives in the cobra's blueprint at offset +1..+2 ($41 $23 -> 9025
; -> bounding radius ~95). Each target has INWK+35 energy before its per-slot
; death flash renders a particle ring, then despawns from the active bubble.
COBRA_TGT_AREA_LO  = $41
COBRA_TGT_AREA_HI  = $23
COBRA_HP_MAX       = 8
FIRE_COOLDOWN      = 8
FIRE_FLASH_FRAMES  = 2
DEATH_FLASH_FRAMES = 30                 ; ~0.6 sec for the expanding particle ring
LASER_COLOR        = $02                ; red
COBRA_DEATH_COLOR  = $02                ; red, used while HP-flash is active

; Laser endpoints. Elite draws each pulse laser as a paired beam that starts
; inboard of the viewport corners and converges near the crosshair.
LASER_L_OUT_X   = 38
LASER_L_IN_X    = 58
LASER_R_IN_X    = 261
LASER_R_OUT_X   = 281
LASER_BOTTOM_Y  = COBRA_VP_BOT - 1      ; just inside the viewport
LASER_L_OUT_TIP_X = COBRA_CX
LASER_L_IN_TIP_X  = COBRA_CX
LASER_R_IN_TIP_X  = COBRA_CX
LASER_R_OUT_TIP_X = COBRA_CX
LASER_TIP_Y     = COBRA_CY


;---------------------------------------------------------------------------------------
; check_laser_hit - return C=1 if the cobra's centre is inside the laser's
; line-of-fire bounding sphere this frame, C=0 otherwise. Mirrors Elite's HITCH
; algorithm: target_cx_hi != 0 OR target_cy_hi != 0 -> miss; else compare
; (target_cx_lo^2 + target_cy_lo^2) vs the cobra's targetable_area constant.
;
; For pitch-only camera (V1), target_cx is always zero, so this reduces to
; testing target_cy_lo^2 against COBRA_TGT_AREA. Adding camera roll/yaw later
; composes target_cx and the full sum-of-squares form takes over naturally.
check_laser_hit:
        lda cobra_off_screen
        bne _hit_miss

        ; Off-axis miss: high byte of either world offset non-zero -> too far
        ; from the line of fire to bother squaring. Both axes matter now that
        ; camera roll mixes cx and cy in compute_target_camera_position.
        lda target_cx_world_hi
        bne _hit_miss
        lda target_cy_world_hi
        bne _hit_miss

        ; cy^2 -> hit_sq_*
        lda target_cy_world_lo
        sta MULTINA
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        lda MULTOUT
        sta hit_sq_lo
        lda MULTOUT+1
        sta hit_sq_hi

        ; cx^2 + cy^2 -> hit_sq_*
        lda target_cx_world_lo
        sta MULTINA
        sta MULTINB
        lda #0
        sta MULTINA+1
        sta MULTINA+2
        sta MULTINA+3
        sta MULTINB+1
        sta MULTINB+2
        sta MULTINB+3
        clc
        lda MULTOUT
        adc hit_sq_lo
        sta hit_sq_lo
        lda MULTOUT+1
        adc hit_sq_hi
        sta hit_sq_hi
        bcs _hit_miss                   ; sum overflowed 16 bits -> way off-axis

        ; Compare 16-bit squared distance vs targetable_area.
        lda hit_sq_hi
        cmp #COBRA_TGT_AREA_HI
        bcc _hit_yes
        bne _hit_miss
        lda hit_sq_lo
        cmp #COBRA_TGT_AREA_LO
        bcc _hit_yes
_hit_miss:
        clc
        rts
_hit_yes:
        sec
        rts

hit_sq_lo: .byte 0
hit_sq_hi: .byte 0


;---------------------------------------------------------------------------------------
; select_laser_target - choose the nearest active ship intersected by the
; player's laser line.
;
; Returns: C set on hit, C clear on miss.
;          X = hit slot and laser_target_slot = hit slot on success.
;
; The old combat path depended on render order: B was drawn first, A last,
; leaving target_c* holding slot 0 for check_laser_hit. This routine makes
; target selection explicit. It walks FRIN, skips exploding slots, stages
; each slot's position through compute_target_camera_position, runs the same
; HITCH-style sphere check, and keeps the nearest positive-z hit.
;---------------------------------------------------------------------------------------
select_laser_target:
        lda #$FF
        sta laser_target_slot
        sta laser_best_z_lo
        sta laser_best_z_hi

        ldx #0
_slt_loop:
        lda FRIN,x
        beq _slt_next_slot
        bmi _slt_skip_celestial
        cpx #CELESTIAL_STATION_SLOT
        beq _slt_next_slot
        stx laser_scan_slot

        ; Skip ships already in their death flash.
        lda ship_death_timer,x
        bne _slt_next

        ; Stage this slot's position into tgt_w* for the shared camera helper.
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #0
_slt_pos_copy:
        lda (cur_pos_ptr),y
        sta tgt_wx_lo,y
        iny
        cpy #9
        bne _slt_pos_copy

        jsr compute_target_camera_position
        jsr check_laser_hit
        bcc _slt_next

        ; Keep the nearest hit. check_laser_hit already rejected behind/near
        ; ships, so unsigned z magnitude comparison is enough here.
        lda target_cz_world_hi
        cmp laser_best_z_hi
        bcc _slt_accept
        bne _slt_next
        lda target_cz_world_lo
        cmp laser_best_z_lo
        bcs _slt_next

_slt_accept:
        lda laser_scan_slot
        sta laser_target_slot
        lda target_cz_world_lo
        sta laser_best_z_lo
        lda target_cz_world_hi
        sta laser_best_z_hi

_slt_next:
        ldx laser_scan_slot
_slt_skip_celestial:
_slt_next_slot:
        inx
        cpx #SHIP_LUT_COUNT
        bcc _slt_loop

_slt_done:
        lda laser_target_slot
        bmi _slt_miss
        tax
        sec
        rts
_slt_miss:
        clc
        rts

laser_target_slot: .byte $FF
laser_scan_slot:   .byte 0
laser_best_z_lo:   .byte $FF
laser_best_z_hi:   .byte $FF


;---------------------------------------------------------------------------------------
; draw_lasers - if cb_fire_flash > 0, overlay paired red laser lines from
; inboard viewport-bottom points up to the crosshair area. No-op otherwise.
; Drawn after the cobra so the lasers visually cross over the ship body.
;---------------------------------------------------------------------------------------
draw_lasers:
        lda cb_fire_flash
        beq _dl_done

        ; Left laser outer beam.
        lda #<LASER_L_OUT_X
        sta line_x0
        lda #>LASER_L_OUT_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_L_OUT_TIP_X
        sta line_x1
        lda #>LASER_L_OUT_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line

        ; Left laser inner beam.
        lda #<LASER_L_IN_X
        sta line_x0
        lda #>LASER_L_IN_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_L_IN_TIP_X
        sta line_x1
        lda #>LASER_L_IN_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line

        ; Right laser inner beam.
        lda #<LASER_R_IN_X
        sta line_x0
        lda #>LASER_R_IN_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_R_IN_TIP_X
        sta line_x1
        lda #>LASER_R_IN_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line

        ; Right laser outer beam.
        lda #<LASER_R_OUT_X
        sta line_x0
        lda #>LASER_R_OUT_X
        sta line_x0+1
        lda #LASER_BOTTOM_Y
        sta line_y0
        lda #<LASER_R_OUT_TIP_X
        sta line_x1
        lda #>LASER_R_OUT_TIP_X
        sta line_x1+1
        lda #LASER_TIP_Y
        sta line_y1
        lda #LASER_COLOR
        sta line_col
        jsr draw_line
_dl_done:
        rts


;---------------------------------------------------------------------------------------
; draw_enemy_laser - if slot X has a non-zero fire-visible counter, draw a
; red line from the ship's projected centre to a lower-middle impact point.
; Called from animate_cobra's per-ship render loop immediately after
; render_one_ship, so target_c[xyz]_world and cur_orient_ptr still describe
; THIS slot.
;
; Projection reuses project_rotated with rx = ry = rz = 0 (= ship centre) and
; cb_idx = ENEMY_FIRE_VIS_SLOT. This runs after the ship edge walk, so it can
; safely reuse vertex scratch. project_rotated marks the slot invalid if the
; ship is behind the camera or too close to the near plane, in which case the
; line is skipped entirely.
;
; The cockpit-viewport plot clip set up earlier in animate_cobra keeps the line
; from bleeding over the dashboard chrome.
;---------------------------------------------------------------------------------------
draw_enemy_laser:
        stx del_slot
        lda ship_fire_visible,x
        beq _del_done
        dec ship_fire_visible,x

        lda #ENEMY_FIRE_VIS_SLOT
        sta cb_idx
        lda #0
        sta rx_mag
        sta rx_sgn
        sta ry_mag
        sta ry_sgn
        sta rz_mag
        sta rz_sgn
        jsr project_rotated

        lda vertex_screen_valid + ENEMY_FIRE_VIS_SLOT
        beq _del_done

        lda vertex_screen_x_lo + ENEMY_FIRE_VIS_SLOT
        sta line_x0
        lda vertex_screen_x_hi + ENEMY_FIRE_VIS_SLOT
        sta line_x0+1
        lda vertex_screen_y + ENEMY_FIRE_VIS_SLOT
        sta line_y0

        ; Impact endpoint: x in a lower-middle band of the cockpit window.
        ; Hits and misses both avoid the viewport corners; the tactics code
        ; decides separately whether this visible shot damages the player.
        ldx del_slot
        lda ship_fire_x_lo,x
        sta line_x1
        lda #0
        sta line_x1+1
        lda #ENEMY_FIRE_IMPACT_Y
        sta line_y1

        lda #ENEMY_FIRE_VIS_COLOR
        sta line_col

        ; draw_cobra_at re-enables the cockpit viewport clip during its edge
        ; walk and clears it on exit, so by the time we get here the clip is
        ; OFF. Re-enable it for this single line so the laser cannot bleed
        ; into the dashboard chrome below/around the viewport.
        lda #1
        sta plot_clip_enabled
        lda #0
        sta plot_clip_left_hi
        sta plot_clip_left_lo
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo
        jsr draw_line
        lda #0
        sta plot_clip_enabled
_del_done:
        ldx del_slot
        rts

del_slot: .byte 0


;---------------------------------------------------------------------------------------
; draw_crosshair - render the yellow "+" reticle at the cockpit centre
; (COBRA_CX, COBRA_CY). Four short bars with a small gap in the middle, like
; Elite's classic targeting reticle. Drawn every frame after the cobras and
; before the lasers, so laser fire correctly converges on it.
;---------------------------------------------------------------------------------------
draw_crosshair:
        ; Constants (avoid the DD_HLINE/DD_VLINE macros -- they're defined
        ; later in the file). Each arm is 8 pixels with a 4-pixel gap from
        ; centre.
        lda #COCKPIT_BORDER_COL
        sta line_col

        ; Left arm: (148, CY) -> (155, CY)
        lda #148
        sta line_x0
        lda #0
        sta line_x0+1
        lda #155
        sta line_x1
        lda #0
        sta line_x1+1
        lda #COBRA_CY
        sta line_y0
        sta line_y1
        jsr draw_line

        ; Right arm: (165, CY) -> (172, CY)
        lda #165
        sta line_x0
        lda #0
        sta line_x0+1
        lda #172
        sta line_x1
        lda #0
        sta line_x1+1
        lda #COBRA_CY
        sta line_y0
        sta line_y1
        jsr draw_line

        ; Top arm: (CX, 58) -> (CX, 65)
        lda #<COBRA_CX
        sta line_x0
        sta line_x1
        lda #>COBRA_CX
        sta line_x0+1
        sta line_x1+1
        lda #58
        sta line_y0
        lda #65
        sta line_y1
        jsr draw_line

        ; Bottom arm: (CX, 75) -> (CX, 82)
        lda #<COBRA_CX
        sta line_x0
        sta line_x1
        lda #>COBRA_CX
        sta line_x0+1
        sta line_x1+1
        lda #75
        sta line_y0
        lda #82
        sta line_y1
        jmp draw_line


;---------------------------------------------------------------------------------------
; draw_explosion - Elite-style expanding particle cloud, drawn while
; explosion_timer > 0. Replaces the per-frame "render the cobra in red" flash
; with a ring of dots that scales outward from the ship's projected centre.
;
; Each particle sits at a fixed angle around a circle (the expl_d[xy]_*
; tables); its distance from centre is the current radius. Radius grows
; from 0 at the moment of death (timer = DEATH_FLASH_FRAMES) to
; (DEATH_FLASH_FRAMES * EXPLOSION_RADIUS_SCALE) at flash end. Same particles
; replotted each frame at growing distances -> smooth radial expansion.
;
; Inputs: target_c[xyz]_world = exploding ship centre, explosion_timer = its
; per-slot death timer. No-op if timer is 0 or the centre is not projectable.
;---------------------------------------------------------------------------------------

N_EXPLOSION_PARTICLES   = 12
EXPLOSION_RADIUS_SCALE  = 2

draw_explosion:
        lda explosion_timer
        beq _de_done

        ; Project the ship centre by asking project_rotated to project a zero
        ; local vector relative to the already-staged target centre.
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
        beq _de_done
        lda vertex_screen_x_lo
        sta explosion_cx_lo
        lda vertex_screen_x_hi
        sta explosion_cx_hi
        lda vertex_screen_y
        sta explosion_cy

        ; draw_cobra_at clears the plot clip before returning. Explosions can
        ; be drawn after any live ship in the FRIN walk, so own the cockpit
        ; viewport clip here to keep particles out of the dashboard/scanner.
        lda #1
        sta plot_clip_enabled
        lda #0
        sta plot_clip_left_hi
        sta plot_clip_left_lo
        lda #COBRA_VP_TOP
        sta plot_clip_top
        lda #COBRA_VP_BOT
        sta plot_clip_bot
        lda #COBRA_VP_RIGHT_HI
        sta plot_clip_right_hi
        lda #COBRA_VP_RIGHT_LO
        sta plot_clip_right_lo

        ; radius = (DEATH_FLASH_FRAMES - explosion_timer) * EXPLOSION_RADIUS_SCALE
        ; (Grows from 0 at start of explosion to ~60 at the end.)
        sec
        lda #DEATH_FLASH_FRAMES
        sbc explosion_timer
        asl                             ; *2 = EXPLOSION_RADIUS_SCALE
        sta explosion_radius

        ldx #N_EXPLOSION_PARTICLES - 1
_de_loop:
        stx _de_idx

        ; --- compute |dx| = expl_dx_mag[X] * radius / 256, then *2 to undo
        ;     /256 -> /128 (so unit table values 127 map to ~radius pixels) ---
        lda expl_dx_mag,x
        sta em_Q
        lda explosion_radius
        jsr elite_fmltu
        asl
        sta _de_dx_mag

        ldx _de_idx
        lda expl_dx_sgn,x
        sta _de_dx_sgn

        ; --- compute |dy| similarly ---
        lda expl_dy_mag,x
        sta em_Q
        lda explosion_radius
        jsr elite_fmltu
        asl
        sta _de_dy_mag

        ldx _de_idx
        lda expl_dy_sgn,x
        sta _de_dy_sgn

        ; --- screen_x = explosion_cx + signed dx (16-bit, plot_x is word) ---
        bit _de_dx_sgn
        bmi _de_dx_neg
        clc
        lda explosion_cx_lo
        adc _de_dx_mag
        sta plot_x
        lda explosion_cx_hi
        adc #0
        sta plot_x+1
        bra _de_dx_set
_de_dx_neg:
        sec
        lda explosion_cx_lo
        sbc _de_dx_mag
        sta plot_x
        lda explosion_cx_hi
        sbc #0
        sta plot_x+1
_de_dx_set:

        ; --- screen_y = explosion_cy + signed dy (8-bit, plot_y is byte) ---
        bit _de_dy_sgn
        bmi _de_dy_neg
        clc
        lda explosion_cy
        adc _de_dy_mag
        sta plot_y
        bra _de_dy_set
_de_dy_neg:
        sec
        lda explosion_cy
        sbc _de_dy_mag
        sta plot_y
_de_dy_set:

        ; Plot in red
        lda #COBRA_DEATH_COLOR
        sta plot_col
        jsr plot_pixel

        ldx _de_idx
        dex
        bpl _de_loop

        lda #0
        sta plot_clip_enabled
_de_done:
        rts


; Particle direction tables: 12 unit vectors at 30deg intervals around the
; circle. mag = |cos|/|sin| * 127, sgn byte = $00 positive / $80 negative.
; Index 0 = +x, increasing clockwise (or counter, depending on screen y axis).
expl_dx_mag: .byte 127, 110,  63,   0,  63, 110, 127, 110,  63,   0,  63, 110
expl_dx_sgn: .byte $00, $00, $00, $00, $80, $80, $80, $80, $80, $00, $00, $00
expl_dy_mag: .byte   0,  63, 110, 127, 110,  63,   0,  63, 110, 127, 110,  63
expl_dy_sgn: .byte $00, $00, $00, $00, $00, $00, $00, $80, $80, $80, $80, $80

explosion_radius: .byte 0
explosion_timer:  .byte 0
explosion_cx_lo:  .byte 0
explosion_cx_hi:  .byte 0
explosion_cy:     .byte 0
_de_idx:          .byte 0
_de_dx_mag:       .byte 0
_de_dx_sgn:       .byte 0
_de_dy_mag:       .byte 0
_de_dy_sgn:       .byte 0








;---------------------------------------------------------------------------------------
; redraw_sp_bar - keep the dashboard's SP gauge in sync with player_speed.
; The dashboard pixels survive the partial clear, so we have to actively erase
; the bar before drawing the new width. Two filled rects: black at dashboard
; gauge width, then yellow/red scaled from SPEED_MAX to the same 50px span as
; the large right-panel bars.
;---------------------------------------------------------------------------------------
redraw_sp_bar:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase: black filled rect at max width
        lda #<DASH_RBAR_X
        sta rect_x
        lda #>DASH_RBAR_X
        sta rect_x+1
        lda #DASH_RBAR_Y0
        sta rect_y
        lda #DASH_GAUGE_W
        sta rect_w
        lda #$00
        sta rect_w+1
        lda #DASH_BAR_H
        sta rect_h
        lda #$00                        ; black
        sta rect_col
        sec                             ; filled
        jsr draw_rect

        ; Draw fill: yellow speed bar, width = player_speed * 50 / 40.
        ; Since SPEED_MAX is 40, this is exactly speed + speed/4.
        lda player_speed
        lsr
        lsr
        clc
        adc player_speed
        ; Saturate defensively in case SPEED_MAX changes later.
        cmp #DASH_GAUGE_W+1
        bcc _rsb_width_ok
        lda #DASH_GAUGE_W
_rsb_width_ok:
        sta rect_w
        lda #$00
        sta rect_w+1
        lda player_speed
        cmp #SPEED_MAX
        bcc _rsb_yellow
        lda #DASH_SP_FULL_COL
        bra _rsb_have_col
_rsb_yellow:
        lda #DASH_SP_COL
_rsb_have_col:
        sta rect_col
        sec
        jsr draw_rect
        pla
        sta bitmap_draw_bank
        rts


;---------------------------------------------------------------------------------------
; redraw_fs_bar / redraw_as_bar / redraw_ct_bar - repaint one left gauge.
;
; Most left-panel bars are normally part of the static dashboard, unlike
; SP/RL/DC/AL which are refreshed every flight frame. Damage and sun heat can
; change dash_left_levels[] mid-flight, so erase and redraw only the changed row.
;---------------------------------------------------------------------------------------
redraw_fs_bar:
        ldx #0
        bra redraw_shield_bar

redraw_as_bar:
        ldx #1
        bra redraw_shield_bar

redraw_ct_bar:
        ldx #3

redraw_shield_bar:
        stx rsb_shield_idx
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase the shield bar at max width.
        ldx rsb_shield_idx
        txa
        asl
        asl
        asl
        clc
        adc #DASH_BAR_Y0
        sta rect_y
        lda #DASH_LBAR_X
        sta rect_x
        lda #0
        sta rect_x+1
        lda #DASH_GAUGE_W
        sta rect_w
        lda #0
        sta rect_w+1
        lda #DASH_BAR_H
        sta rect_h
        lda #$00
        sta rect_col
        sec
        jsr draw_rect

        ; Draw current shield fill.
        ldx rsb_shield_idx
        lda dash_left_levels,x
        cmp #DASH_GAUGE_W+1
        bcc _rfs_width_ok
        lda #DASH_GAUGE_W
_rfs_width_ok:
        sta rect_w
        lda #0
        sta rect_w+1
        ldx rsb_shield_idx
        lda dash_left_colors,x
        sta rect_col
        sec
        jsr draw_rect

        pla
        sta bitmap_draw_bank
        rts

rsb_shield_idx: .byte 0


;---------------------------------------------------------------------------------------
; redraw_energy_bars - repaint the four energy banks after OOPS-style damage.
;
; Original Elite stores ENERGY as one 0..255 value and the dashboard draws it
; across four banks. This port stores the visible bank widths directly in
; dash_right_levels[3..6], so damage that spills past the shields repaints
; those four rows only.
;---------------------------------------------------------------------------------------
redraw_energy_bars:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ldx #3                          ; right rows 3..6 are energy banks 1..4
_reb_loop:
        stx dd_idx
        txa
        asl
        asl
        asl
        clc
        adc #DASH_RBAR_Y0
        sta rect_y

        lda #<DASH_RBAR_X
        sta rect_x
        lda #>DASH_RBAR_X
        sta rect_x+1
        lda #DASH_GAUGE_W
        sta rect_w
        lda #0
        sta rect_w+1
        lda #DASH_BAR_H
        sta rect_h
        lda #$00
        sta rect_col
        sec
        jsr draw_rect

        ldx dd_idx
        lda dash_right_levels,x
        cmp #DASH_GAUGE_W+1
        bcc _reb_width_ok
        lda #DASH_GAUGE_W
_reb_width_ok:
        sta rect_w
        lda #0
        sta rect_w+1
        lda #DASH_E_COL
        sta rect_col
        sec
        jsr draw_rect

        ldx dd_idx
        inx
        cpx #7
        bne _reb_loop

        pla
        sta bitmap_draw_bank
        rts


;---------------------------------------------------------------------------------------
; redraw_al_bar - keep the dashboard's AL gauge in sync with planet altitude.
;
; Upstream Elite updates ALTIT from the planet distance and feeds it through
; the normal dashboard indicator code. The first-pass planet implementation
; stores an already scaled 0..50 pixel width in planet_altitude_width, so this
; mirrors redraw_sp_bar but targets the left-panel AL row.
;---------------------------------------------------------------------------------------
redraw_al_bar:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase the AL bar at max width.
        lda #DASH_LBAR_X
        sta rect_x
        lda #0
        sta rect_x+1
        lda #(DASH_BAR_Y0 + (DASH_BAR_DY * 5))
        sta rect_y
        lda #DASH_GAUGE_W
        sta rect_w
        lda #0
        sta rect_w+1
        lda #DASH_BAR_H
        sta rect_h
        lda #$00
        sta rect_col
        sec
        jsr draw_rect

        ; Draw current altitude fill.
        lda planet_altitude_width
        cmp #DASH_GAUGE_W+1
        bcc _rab_width_ok
        lda #DASH_GAUGE_W
_rab_width_ok:
        sta rect_w
        lda #0
        sta rect_w+1
        lda #DASH_AL_COL
        sta rect_col
        sec
        jsr draw_rect

        pla
        sta bitmap_draw_bank
        rts


;---------------------------------------------------------------------------------------
; redraw_missile_indicators - four missile status blocks under the AL gauge.
;
; Empty blocks are black; carried missiles are green. When the player arms the
; targeting sequencer, the first carried block becomes amber/yellow, then red
; once a target is locked and ready for M.
;---------------------------------------------------------------------------------------
redraw_missile_indicators:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ldx #0
_rmi_loop:
        stx missile_dash_idx

        txa
        cmp commander_missiles
        bcc _rmi_carried
        lda #$00
        bra _rmi_color_ready

_rmi_carried:
        lda missile_dash_idx
        bne _rmi_green
        lda missile_state
        cmp #2                          ; locked and ready to fire
        beq _rmi_red
        cmp #1                          ; armed / targeting
        beq _rmi_amber
_rmi_green:
        lda #DASH_MISSILE_GREEN
        bra _rmi_color_ready
_rmi_amber:
        lda #DASH_MISSILE_AMBER
        bra _rmi_color_ready
_rmi_red:
        lda #DASH_MISSILE_RED

_rmi_color_ready:
        sta rect_col
        ldx missile_dash_idx
        lda missile_dash_x,x
        sta rect_x
        lda #0
        sta rect_x+1
        lda #DASH_MSL_Y
        sta rect_y
        lda #DASH_MSL_W
        sta rect_w
        lda #0
        sta rect_w+1
        lda #DASH_MSL_H
        sta rect_h
        sec
        jsr draw_rect

        ldx missile_dash_idx
        inx
        cpx #4
        bne _rmi_loop

        pla
        sta bitmap_draw_bank
        rts

missile_dash_idx: .byte 0
missile_dash_x:   .byte DASH_MSL_X, DASH_MSL_X+DASH_MSL_DX
                  .byte DASH_MSL_X+(DASH_MSL_DX*2), DASH_MSL_X+(DASH_MSL_DX*3)


;---------------------------------------------------------------------------------------
; draw_rl_bar_base - static roll-rate gauge rails.
; redraw_rl_bar    - live roll-rate marker only.
;
; cb_roll_rate is signed -31..+31, matching Elite's effective ALP1 range.
; Compress that range back to the 17 marker slots across the 50px gauge:
; left roll puts the 2px marker at the left edge, no roll centres it, right
; roll puts it at the right edge.
;---------------------------------------------------------------------------------------
draw_rl_bar_base:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase the RL gauge band.
        lda #<DASH_RBAR_X
        sta rect_x
        lda #>DASH_RBAR_X
        sta rect_x+1
        lda #DASH_RL_TOP
        sta rect_y
        lda #DASH_GAUGE_W
        sta rect_w
        lda #0
        sta rect_w+1
        lda #(DASH_RL_BOTTOM - DASH_RL_TOP + 1)
        sta rect_h
        lda #$00
        sta rect_col
        sec
        jsr draw_rect

        ; Top rail.
        lda #<DASH_RBAR_X
        sta line_x0
        lda #>DASH_RBAR_X
        sta line_x0+1
        lda #<(DASH_RBAR_X + DASH_GAUGE_W - 1)
        sta line_x1
        lda #>(DASH_RBAR_X + DASH_GAUGE_W - 1)
        sta line_x1+1
        lda #DASH_RL_TOP
        sta line_y0
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        ; Bottom rail with Elite-style notches.
        lda #DASH_RBAR_X
        sta dnl_xbase
        lda #DASH_RL_BOTTOM
        sta dnl_y
        jsr draw_notched_line

        pla
        sta bitmap_draw_bank
        rts

redraw_rl_bar:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase previous 2px-wide moving marker without touching the static
        ; top rail or lower notched rail.
        lda #$00
        sta line_col
        lda rl_prev_marker_x_lo
        sta line_x0
        sta line_x1
        lda rl_prev_marker_x_hi
        sta line_x0+1
        sta line_x1+1
        lda #DASH_RL_MARK_TOP
        sta line_y0
        lda #DASH_RL_MARK_BOTTOM
        sta line_y1
        jsr draw_line
        clc
        lda rl_prev_marker_x_lo
        adc #1
        sta line_x0
        sta line_x1
        lda rl_prev_marker_x_hi
        adc #0
        sta line_x0+1
        sta line_x1+1
        lda #DASH_RL_MARK_TOP
        sta line_y0
        lda #DASH_RL_MARK_BOTTOM
        sta line_y1
        jsr draw_line

        ; Draw current marker. Convert signed -31..+31 to the shared
        ; marker index 0..16, rounded in groups of four alpha units.
        lda cb_roll_rate
        beq _rrb_center
        bmi _rrb_negative
        clc
        adc #2
        lsr
        lsr
        clc
        adc #8
        tax
        bra _rrb_have_index
_rrb_negative:
        eor #$FF
        clc
        adc #1
        clc
        adc #2
        lsr
        lsr
        sta cb_tmp
        lda #8
        sec
        sbc cb_tmp
        tax
        bra _rrb_have_index
_rrb_center:
        ldx #8
_rrb_have_index:
        lda rl_marker_x_lo_tbl,x
        sta rl_marker_x_lo
        sta rl_prev_marker_x_lo
        sta line_x0
        sta line_x1
        lda rl_marker_x_hi_tbl,x
        sta rl_marker_x_hi
        sta rl_prev_marker_x_hi
        sta line_x0+1
        sta line_x1+1
        lda #DASH_RL_MARK_TOP
        sta line_y0
        lda #DASH_RL_MARK_BOTTOM
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        clc
        lda rl_marker_x_lo
        adc #1
        sta line_x0
        sta line_x1
        lda rl_marker_x_hi
        adc #0
        sta line_x0+1
        sta line_x1+1
        lda #DASH_RL_MARK_TOP
        sta line_y0
        lda #DASH_RL_MARK_BOTTOM
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        pla
        sta bitmap_draw_bank
        rts


;---------------------------------------------------------------------------------------
; draw_dc_bar_base - static pitch-rate gauge rails.
; redraw_dc_bar    - live pitch-rate marker only.
;
; cb_pitch_rate_hi is the signed beta used by MVEIT. Negative beta is the
; S/dive side of the control and moves the marker left; positive beta is the
; X/pull-up side and moves it right.
;---------------------------------------------------------------------------------------
draw_dc_bar_base:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase the DC gauge band.
        lda #<DASH_RBAR_X
        sta rect_x
        lda #>DASH_RBAR_X
        sta rect_x+1
        lda #DASH_DC_TOP
        sta rect_y
        lda #DASH_GAUGE_W
        sta rect_w
        lda #0
        sta rect_w+1
        lda #(DASH_DC_BOTTOM - DASH_DC_TOP + 1)
        sta rect_h
        lda #$00
        sta rect_col
        sec
        jsr draw_rect

        ; Top rail.
        lda #<DASH_RBAR_X
        sta line_x0
        lda #>DASH_RBAR_X
        sta line_x0+1
        lda #<(DASH_RBAR_X + DASH_GAUGE_W - 1)
        sta line_x1
        lda #>(DASH_RBAR_X + DASH_GAUGE_W - 1)
        sta line_x1+1
        lda #DASH_DC_TOP
        sta line_y0
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        ; Bottom rail with Elite-style notches.
        lda #DASH_RBAR_X
        sta dnl_xbase
        lda #DASH_DC_BOTTOM
        sta dnl_y
        jsr draw_notched_line

        pla
        sta bitmap_draw_bank
        rts

redraw_dc_bar:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Erase previous 2px marker, preserving the static rails.
        lda #$00
        sta line_col
        lda dc_prev_marker_x_lo
        sta line_x0
        sta line_x1
        lda dc_prev_marker_x_hi
        sta line_x0+1
        sta line_x1+1
        lda #DASH_DC_MARK_TOP
        sta line_y0
        lda #DASH_DC_MARK_BOTTOM
        sta line_y1
        jsr draw_line
        clc
        lda dc_prev_marker_x_lo
        adc #1
        sta line_x0
        sta line_x1
        lda dc_prev_marker_x_hi
        adc #0
        sta line_x0+1
        sta line_x1+1
        lda #DASH_DC_MARK_TOP
        sta line_y0
        lda #DASH_DC_MARK_BOTTOM
        sta line_y1
        jsr draw_line

        ; Map beta high byte to the same 17 marker positions as RL.
        lda cb_pitch_rate_hi
        bmi _rdc_negative
        cmp #13
        bcc _rdc_pos_ok
        lda #12
_rdc_pos_ok:
        tax
        lda dc_pitch_pos_idx_tbl,x
        bra _rdc_have_idx

_rdc_negative:
        eor #$FF
        clc
        adc #1
        cmp #14
        bcc _rdc_neg_ok
        lda #13
_rdc_neg_ok:
        tax
        lda dc_pitch_neg_idx_tbl,x

_rdc_have_idx:
        tax
        lda rl_marker_x_lo_tbl,x
        sta rl_marker_x_lo
        sta dc_prev_marker_x_lo
        sta line_x0
        sta line_x1
        lda rl_marker_x_hi_tbl,x
        sta rl_marker_x_hi
        sta dc_prev_marker_x_hi
        sta line_x0+1
        sta line_x1+1
        lda #DASH_DC_MARK_TOP
        sta line_y0
        lda #DASH_DC_MARK_BOTTOM
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        clc
        lda rl_marker_x_lo
        adc #1
        sta line_x0
        sta line_x1
        lda rl_marker_x_hi
        adc #0
        sta line_x0+1
        sta line_x1+1
        lda #DASH_DC_MARK_TOP
        sta line_y0
        lda #DASH_DC_MARK_BOTTOM
        sta line_y1
        lda #DASH_RC_COL
        sta line_col
        jsr draw_line

        pla
        sta bitmap_draw_bank
        rts

dc_pitch_pos_idx_tbl:
        .byte 8, 9, 9, 10, 11, 11, 12, 13, 13, 14, 15, 15, 16
dc_pitch_neg_idx_tbl:
        .byte 8, 7, 7, 6, 6, 5, 4, 4, 3, 2, 2, 1, 1, 0

rl_marker_x_lo_tbl:
        .byte <(DASH_RBAR_X+0),  <(DASH_RBAR_X+3),  <(DASH_RBAR_X+6)
        .byte <(DASH_RBAR_X+9),  <(DASH_RBAR_X+12), <(DASH_RBAR_X+15)
        .byte <(DASH_RBAR_X+18), <(DASH_RBAR_X+21), <(DASH_RBAR_X+24)
        .byte <(DASH_RBAR_X+27), <(DASH_RBAR_X+30), <(DASH_RBAR_X+33)
        .byte <(DASH_RBAR_X+36), <(DASH_RBAR_X+39), <(DASH_RBAR_X+42)
        .byte <(DASH_RBAR_X+45), <(DASH_RBAR_X+48)
rl_marker_x_hi_tbl:
        .byte >(DASH_RBAR_X+0),  >(DASH_RBAR_X+3),  >(DASH_RBAR_X+6)
        .byte >(DASH_RBAR_X+9),  >(DASH_RBAR_X+12), >(DASH_RBAR_X+15)
        .byte >(DASH_RBAR_X+18), >(DASH_RBAR_X+21), >(DASH_RBAR_X+24)
        .byte >(DASH_RBAR_X+27), >(DASH_RBAR_X+30), >(DASH_RBAR_X+33)
        .byte >(DASH_RBAR_X+36), >(DASH_RBAR_X+39), >(DASH_RBAR_X+42)
        .byte >(DASH_RBAR_X+45), >(DASH_RBAR_X+48)
rl_marker_x_lo: .byte 0
rl_marker_x_hi: .byte 0
rl_prev_marker_x_lo: .byte <(DASH_RBAR_X+24)
rl_prev_marker_x_hi: .byte >(DASH_RBAR_X+24)
dc_prev_marker_x_lo: .byte <(DASH_RBAR_X+24)
dc_prev_marker_x_hi: .byte >(DASH_RBAR_X+24)


;---------------------------------------------------------------------------------------
; cockpit_double_buffer_setup - clone the one-time bitmap contents to page 1.
;
; The screen map stays permanently at SCREEN_RAM. Page flipping retargets only
; the first 17 rows' bitmap screen-code high bytes between CHAR_DATA ($1000)
; and CHAR_DATA_ALT ($1400), so PETSCII labels and dashboard rows never move.
;---------------------------------------------------------------------------------------
cockpit_double_buffer_setup:
        ; Copy the initial bitmap contents to page 1.
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, $00
        .byte $00
        .byte $00                       ; copy
        .word 64000
        .word $0000                     ; source addr = CHAR_DATA low 16
        .byte `CHAR_DATA
        .word $0000                     ; dest addr = CHAR_DATA_ALT low 16
        .byte `CHAR_DATA_ALT
        .byte $00
        .word $0000
        rts


;---------------------------------------------------------------------------------------
; cockpit_select_back_buffer / cockpit_flip_buffers
; Draw into the page that is not currently visible, then flip the VIC screen
; pointer to the completed page during the next off-screen period.
;---------------------------------------------------------------------------------------
cockpit_select_back_buffer:
        lda cb_visible_page
        eor #1
        sta cb_draw_page
        beq _csbb_page0
        lda #`CHAR_DATA_ALT
        sta bitmap_draw_bank
        rts
_csbb_page0:
        lda #`CHAR_DATA
        sta bitmap_draw_bank
        rts

cockpit_flip_buffers:
        lda cb_draw_page
        sta cb_visible_page
        jsr cockpit_retarget_view
        rts

cockpit_retarget_view:
        lda #<(SCREEN_RAM + 1)
        sta PTR
        lda #>(SCREEN_RAM + 1)
        sta PTR+1
        lda #`SCREEN_RAM
        sta PTR+2
        lda #0
        sta PTR+3
        lda #<(17*40)
        sta cdb_count
        lda #>(17*40)
        sta cdb_count+1

_crv_loop:
        ldz #0
        lda [PTR],z
        cmp #>CHAR_CODE_BASE
        bcc _crv_next                  ; PETSCII/text cell, not a bitmap cell
        and #$03
        ldx cb_visible_page
        beq _crv_page0
        ora #>CHAR_CODE_BASE_ALT
        bra _crv_store
_crv_page0:
        ora #>CHAR_CODE_BASE
_crv_store:
        sta [PTR],z

_crv_next:
        clc
        lda PTR
        adc #2
        sta PTR
        lda PTR+1
        adc #0
        sta PTR+1
        lda PTR+2
        adc #0
        sta PTR+2

        lda cdb_count
        bne _crv_dec
        dec cdb_count+1
_crv_dec:
        dec cdb_count
        lda cdb_count
        ora cdb_count+1
        bne _crv_loop
        rts


;---------------------------------------------------------------------------------------
; clear_bitmap_viewport - DMA-fill only the upper 17 char rows of the bitmap
; ($40000..$40000+43519). Char rows 17..24 hold the dashboard, which we leave
; untouched so its pixels persist across frames and don't flicker.
;
; Modeled on m65-fcm clear_bitmap; the only delta is the byte count (43520 vs
; 64000) and the operation is 40-col only.
;---------------------------------------------------------------------------------------
clear_bitmap_viewport:
        sta _cbv_val
        lda bitmap_draw_bank
        sta _cbv_dest_bank
        lda #$00
        sta $D707
        .byte $80, $00                  ; source MB = $00
        .byte $81, $00                  ; dest MB = $00
        .byte $00                       ; end of options
        .byte $03                       ; fill
        .word 17*40*64                  ; 43520 bytes = 17 char rows
_cbv_val:
        .byte $00, $00                  ; fill value (self-modified above)
        .byte $00                       ; src bank
        .word $0000                     ; src addr
_cbv_dest_bank:
        .byte $04                       ; dest bank ($40000 or hidden page)
        .byte $00                       ; cmd high
        .word $0000                     ; modulo
        rts


;=======================================================================================
; Dashboard / cockpit HUD
;
; Layout (320x200, 40-col bitmap):
;   y =   0..  16   title text region (rendered once via DRAWSTR in main)
;   y =  18..138    viewport (the rotating Cobra lives here, CY=82)
;   y = 140..198    instrument panel
;       x = 0..78   left gauges:  FS, AS, FU, CT, LT, AL
;       x = 80..238 scanner area
;       x = 240..319 right gauges: SP, RL, DC, E1, E2, E3
;
; Labels live in screen RAM (set up once by dashboard_setup_labels) so they survive
; clear_bitmap. Bars / scanner / frame lines are pixel data and get repainted every
; frame inside animate_cobra after the ship is drawn.
;=======================================================================================

; Macros for the frame lines. Each line is one draw_line call with the four
; line_x0/y0/x1/y1 + line_col stores spelled out.
DD_HLINE .macro x0, x1, y, color
        lda #<\x0
        sta line_x0
        lda #>\x0
        sta line_x0+1
        lda #\y
        sta line_y0
        lda #<\x1
        sta line_x1
        lda #>\x1
        sta line_x1+1
        lda #\y
        sta line_y1
        lda #\color
        sta line_col
        jsr draw_line
.endm

DD_VLINE .macro x, y0, y1, color
        lda #<\x
        sta line_x0
        lda #>\x
        sta line_x0+1
        lda #\y0
        sta line_y0
        lda #<\x
        sta line_x1
        lda #>\x
        sta line_x1+1
        lda #\y1
        sta line_y1
        lda #\color
        sta line_col
        jsr draw_line
.endm


DASH_TOP        = 140
DASH_BOTTOM     = 198
DASH_LDIV       = 80                    ; x of left/centre divider
DASH_RDIV       = 240                   ; x of centre/right divider
DASH_FRAME_COL  = $07                   ; yellow, matching the cockpit rim
DASH_BAR_COL    = $0d                   ; light green (notched dividers)
DASH_LLBL_COL   = $03                   ; cyan (left panel labels)
DASH_LBL_COL    = $01                   ; white (right panel labels)
DASH_SHIELD_COL = $04                   ; purple FS/AS shield bars
DASH_FUEL_COL   = $09                   ; brown FU/CT/LT bars
DASH_AL_COL     = $0d                   ; light green altitude bar
DASH_SP_COL     = $07                   ; yellow speed bar below max
DASH_SP_FULL_COL = $02                  ; red speed bar at full speed
DASH_RC_COL     = $0d                   ; green roll/climb tick bars
DASH_E_COL      = $04                   ; purple energy banks 1..4
DASH_SCAN_COL   = $09                   ; maroon/brown scanner oval
COCKPIT_BORDER_COL = $07                ; yellow, matching the C64 cockpit rim
DASH_MISSILE_GREEN = $0d                ; carried but untargeted missile
DASH_MISSILE_AMBER = $07                ; targeted / seeking lock
DASH_MISSILE_RED   = $02                ; locked and ready to fire

; Bars: 6 (left) at rows 18..23, 7 (right) at rows 18..24, 8px spacing
; starting at y=146 (centered in those label rows). Each bar 4px tall.
DASH_BAR_Y0     = 146
DASH_BAR_DY     = 8
DASH_BAR_H      = 4
DASH_GAUGE_W    = 50                    ; full-width gauge bar length
DASH_RBAR_Y0    = DASH_BAR_Y0
DASH_RL_TOP     = DASH_RBAR_Y0 + DASH_BAR_DY - 3
DASH_RL_BOTTOM  = DASH_RBAR_Y0 + DASH_BAR_DY + DASH_BAR_H + 1
DASH_RL_MARK_TOP    = DASH_RL_TOP + 1
DASH_RL_MARK_BOTTOM = DASH_RL_BOTTOM - 3
DASH_DC_TOP     = DASH_RBAR_Y0 + (DASH_BAR_DY * 2) - 3
DASH_DC_BOTTOM  = DASH_RBAR_Y0 + (DASH_BAR_DY * 2) + DASH_BAR_H + 1
DASH_DC_MARK_TOP    = DASH_DC_TOP + 1
DASH_DC_MARK_BOTTOM = DASH_DC_BOTTOM - 3
; Left bars start AFTER the 2-char col-1/2 label; right bars start at the
; near edge of the right panel and end JUST BEFORE the col-37 label.
DASH_LBAR_X     = 24                    ; col 3 -- past the 2-char left label
DASH_RBAR_X     = 244                   ; col 30 -- 4px past DASH_RDIV
DASH_MSL_X      = 34                    ; four missile status blocks under AL
DASH_MSL_Y      = 193
DASH_MSL_W      = 8
DASH_MSL_H      = 5
DASH_MSL_DX     = 11


;---------------------------------------------------------------------------------------
; dashboard_setup_labels - call once, before animate_cobra. Walks dash_label_table
; (4 bytes per entry: ptr_lo, ptr_hi, row, col) and renders each via the
; mapped-safe string wrapper. Labels go into screen RAM so they outlive
; clear_bitmap.
;
; The first 6 entries are the left panel, the next 7 are the right panel,
; and the final entry is the scanner title.
;---------------------------------------------------------------------------------------
dashboard_setup_labels:
        ldx #0
_dsl_loop:
        lda dash_label_table,x
        sta str_ptr
        lda dash_label_table+1,x
        sta str_ptr+1
        lda dash_label_table+2,x
        sta str_row
        lda dash_label_table+3,x
        sta str_col
        ; FS, AS (entries 0..1) -> white shield labels; FU..AL (2..5) ->
        ; cyan; right panel (6..12) -> white; scanner title -> cyan.
        cpx #4*13
        beq _dsl_scanner_title
        cpx #4*2
        bcc _dsl_white
        cpx #4*6
        bcs _dsl_white
        lda #DASH_LLBL_COL
        bra _dsl_have_color
_dsl_scanner_title:
        lda #DASH_LLBL_COL
        bra _dsl_have_color
_dsl_white:
        lda #DASH_LBL_COL
_dsl_have_color:
        sta str_color
        stx _dsl_idx
        jsr draw_petscii_string
        ldx _dsl_idx
        txa
        clc
        adc #4
        tax
        cpx #4*14                       ; 6 left + 7 right + scanner title
        bne _dsl_loop
        DRAWSTR missile_arrow_lbl, 24, 1, DASH_MISSILE_RED
        rts

_dsl_idx: .byte 0


;---------------------------------------------------------------------------------------
; draw_dashboard - paint the entire instrument panel onto bitmap. Called every frame
; from animate_cobra, after draw_cobra_at, so bars overdraw any ship pixels that
; bled into the panel area.
;---------------------------------------------------------------------------------------
draw_dashboard:
        jsr draw_cockpit_border
        jsr _dd_frame
        jsr _dd_bars_left
        jsr _dd_bars_right
        jsr _dd_dividers
        jsr draw_rl_bar_base
        jsr draw_dc_bar_base
        jsr redraw_rl_bar
        jsr redraw_dc_bar
        jsr redraw_al_bar
        jsr redraw_missile_indicators
        jsr draw_scanner_background
        jsr draw_compass
        rts


_dd_frame:
        ; --- top separator y = DASH_TOP ---
        DD_HLINE 0, 319, DASH_TOP, DASH_FRAME_COL
        ; --- bottom edge y = DASH_BOTTOM ---
        DD_HLINE 0, 319, DASH_BOTTOM, DASH_FRAME_COL
        ; --- left/centre divider ---
        DD_VLINE DASH_LDIV, DASH_TOP, DASH_BOTTOM, DASH_FRAME_COL
        ; --- centre/right divider ---
        DD_VLINE DASH_RDIV, DASH_TOP, DASH_BOTTOM, DASH_FRAME_COL
        rts


_dd_bars_left:
        ldx #0
_ddl_loop:
        stx dd_idx
        ; rect_y = DASH_BAR_Y0 + idx*DASH_BAR_DY
        txa
        asl
        asl
        asl                             ; *8 = DASH_BAR_DY
        clc
        adc #DASH_BAR_Y0
        sta rect_y

        lda #DASH_LBAR_X
        sta rect_x
        lda #0
        sta rect_x+1

        lda dash_left_levels,x
        sta rect_w
        lda #0
        sta rect_w+1

        lda #DASH_BAR_H
        sta rect_h
        lda dash_left_colors,x          ; per-slot colour (purple / brown / green)
        sta rect_col
        sec                             ; filled rect
        jsr draw_rect

        ldx dd_idx
        inx
        cpx #6
        bne _ddl_loop
        rts


_dd_bars_right:
        ldx #0
_ddr_loop:
        stx dd_idx
        txa
        asl
        asl
        asl
        clc
        adc #DASH_RBAR_Y0               ; right panel sits one row higher
        sta rect_y

        lda #<DASH_RBAR_X
        sta rect_x
        lda #>DASH_RBAR_X
        sta rect_x+1

        lda dash_right_levels,x
        sta rect_w
        lda #0
        sta rect_w+1

        lda #DASH_BAR_H
        sta rect_h
        lda dash_right_colors,x         ; per-slot colour (yellow / green / purple)
        sta rect_col
        sec
        jsr draw_rect

        ldx dd_idx
        inx
        cpx #7                          ; SP, RL, DC, 1, 2, 3, 4
        bne _ddr_loop
        rts


;---------------------------------------------------------------------------------------
; _dd_dividers - green inter-gauge separators on both panels.
;
; Left panel (rows 18..23: FS, AS, FU, CT, LT, AL): plain lines under FS
; and AS (the shield gauges, where the original Elite has no tick marks),
; notched lines under FU, CT, LT, AL. Dividers run at y = 151, 159, 167,
; 175, 183, 191.
;
; Right panel: notched divider at y=167 under SP/RL/DC (boundary between
; the navigation gauges and the energy banks), plus plain horizontal lines
; at y = 175, 183, 191 between banks 1, 2, 3. (No line under bank 4 -- the
; cockpit rim at y=199 closes the panel.)
;
; Each notched divider = 50 px horizontal stroke + 7 vertical tick marks
; (2 px tall, every 8 px) popping up above the stroke.
;---------------------------------------------------------------------------------------
_dd_dividers:
        ; Left panel: plain lines under FS (y=151) and AS (y=159), notched
        ; under FU/CT/LT/AL (y=167..191). Use the stack to save X across the
        ; JSR -- draw_notched_line uses dnl_idx as its own inner-loop
        ; counter, so we can't share that scratch.
        DD_HLINE DASH_LBAR_X, DASH_LBAR_X+49, 151, DASH_BAR_COL
        DD_HLINE DASH_LBAR_X, DASH_LBAR_X+49, 159, DASH_BAR_COL

        lda #DASH_LBAR_X
        sta dnl_xbase
        ldx #2                          ; start at FU (skip FS, AS)
_dd_left_loop:
        txa
        asl
        asl
        asl                             ; idx * 8
        clc
        adc #(DASH_BAR_Y0 + DASH_BAR_H + 1)  ; FS row offset = 151
        sta dnl_y
        phx
        jsr draw_notched_line
        plx
        inx
        cpx #6
        bne _dd_left_loop

        ; Right panel: one notched line at y=167, three plain at 175/183/191.
        lda #DASH_RBAR_X
        sta dnl_xbase
        lda #167
        sta dnl_y
        jsr draw_notched_line
        DD_HLINE DASH_RBAR_X, DASH_RBAR_X+49, 175, DASH_BAR_COL
        DD_HLINE DASH_RBAR_X, DASH_RBAR_X+49, 183, DASH_BAR_COL
        DD_HLINE DASH_RBAR_X, DASH_RBAR_X+49, 191, DASH_BAR_COL
        rts


;---------------------------------------------------------------------------------------
; draw_notched_line - 50px horizontal line at (dnl_xbase, dnl_y) plus seven
; 2px-tall tick marks popping up above it every 8 pixels. Used by both the
; left and right panel dividers.
;---------------------------------------------------------------------------------------
draw_notched_line:
        ; Horizontal stroke from xbase to xbase+49 at y. xbase reaches 244
        ; on the right panel, so xbase+49 = 293 overflows a byte -- carry
        ; from the adc has to land in the high byte, otherwise the line
        ; wraps around and draws across the scanner.
        lda dnl_xbase
        sta line_x0
        lda #0
        sta line_x0+1
        clc
        lda dnl_xbase
        adc #49
        sta line_x1
        lda #0
        adc #0
        sta line_x1+1
        lda dnl_y
        sta line_y0
        sta line_y1
        lda #DASH_BAR_COL
        sta line_col
        jsr draw_line

        ; Seven tick marks: vertical line from y-2 to y at x = xbase + idx*8.
        ldx #0
_dnl_loop:
        stx dnl_idx
        txa
        asl
        asl
        asl                             ; idx * 8
        clc
        adc dnl_xbase
        sta line_x0
        sta line_x1
        lda #0
        adc #0                          ; propagate carry into high byte
        sta line_x0+1
        sta line_x1+1
        sec
        lda dnl_y
        sbc #2
        sta line_y0
        lda dnl_y
        sta line_y1
        lda #DASH_BAR_COL
        sta line_col
        jsr draw_line
        ldx dnl_idx
        inx
        cpx #7
        bne _dnl_loop
        rts

dnl_xbase: .byte 0
dnl_y:     .byte 0
dnl_idx:   .byte 0


draw_scanner_background:
        ; Incremental scanner baseline: one 1px-wide maroon oval. The ELITE
        ; label is screen-RAM text and is drawn once by dashboard_setup_labels.
        lda #<160
        sta elip_cx
        lda #>160
        sta elip_cx+1
        lda #169
        sta elip_cy
        lda #66
        sta elip_rx
        lda #22
        sta elip_ry
        lda #DASH_SCAN_COL
        sta elip_col
        clc
        jsr draw_ellipse

        ; Horizontal range lines: centre line plus halfway splits for the
        ; upper and lower halves. All use 2px-on / 2px-off dots.
        lda #DASH_SCAN_COL
        sta line_col
        lda #96
        sta scan_dash_x0
        lda #225
        sta scan_dash_x1
        lda #170
        sta scan_dash_y
        jsr scanner_dotted_hline

        lda #108
        sta scan_dash_x0
        lda #213
        sta scan_dash_x1
        lda #158
        sta scan_dash_y
        jsr scanner_dotted_hline

        lda #108
        sta scan_dash_x0
        lda #213
        sta scan_dash_x1
        lda #182
        sta scan_dash_y
        jsr scanner_dotted_hline

        lda #160
        sta scan_dash_vx
        lda #148
        sta scan_dash_y0
        lda #190
        sta scan_dash_y1
        jsr scanner_dotted_vline

        jsr scanner_draw_side_slices
        jsr scanner_draw_forward_lines

        ; "Me" indicator at scanner centre: two pixels left/right and two up.
        DD_HLINE 158, 162, 170, DASH_FRAME_COL
        DD_VLINE 160, 168, 170, DASH_FRAME_COL
        rts


scanner_dotted_hline:
        lda scan_dash_x0
        sta scan_dash_x
_sdh_loop:
        lda scan_dash_x
        cmp scan_dash_x1
        bcs _sdh_done
        sta line_x0
        lda #0
        sta line_x0+1
        clc
        lda scan_dash_x
        adc #1
        sta line_x1
        lda #0
        adc #0
        sta line_x1+1
        lda scan_dash_y
        sta line_y0
        sta line_y1
        jsr draw_line
        clc
        lda scan_dash_x
        adc #4
        sta scan_dash_x
        bra _sdh_loop
_sdh_done:
        rts


scanner_dotted_vline:
        lda scan_dash_y0
        sta scan_dash_ycur
_sdv_loop:
        lda scan_dash_ycur
        cmp scan_dash_y1
        bcs _sdv_done
        lda scan_dash_vx
        sta line_x0
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda scan_dash_ycur
        sta line_y0
        clc
        adc #1
        sta line_y1
        jsr draw_line
        clc
        lda scan_dash_ycur
        adc #4
        sta scan_dash_ycur
        bra _sdv_loop
_sdv_done:
        rts


scanner_draw_side_slices:
        ldx #0
_sdsl_loop:
        lda scanner_side_slice_pts,x
        cmp #$ff
        beq _sdsl_done
        sta line_x0
        lda #0
        sta line_x0+1
        inx
        lda scanner_side_slice_pts,x
        sta line_y0
        inx
        stx scan_dash_idx

        clc
        lda line_x0
        adc #1
        sta line_x1
        lda #0
        adc #0
        sta line_x1+1
        lda line_y0
        sta line_y1
        jsr draw_line

        ldx scan_dash_idx
        bra _sdsl_loop
_sdsl_done:
        rts


scanner_draw_forward_lines:
        lda #DASH_BAR_COL
        sta line_col
        ldx #0
_sdfl_loop:
        lda scanner_forward_line_pts,x
        cmp #$ff
        beq _sdfl_done
        sta line_x0
        lda #0
        sta line_x0+1
        inx
        lda scanner_forward_line_pts,x
        sta line_y0
        inx
        stx scan_dash_idx

        clc
        lda line_x0
        adc #1
        sta line_x1
        lda #0
        adc #0
        sta line_x1+1
        lda line_y0
        sta line_y1
        jsr draw_line

        ldx scan_dash_idx
        bra _sdfl_loop
_sdfl_done:
        lda #DASH_SCAN_COL
        sta line_col
        rts

scan_dash_x0: .byte 0
scan_dash_x1: .byte 0
scan_dash_y:  .byte 0
scan_dash_x:  .byte 0
scan_dash_vx:   .byte 0
scan_dash_y0:   .byte 0
scan_dash_y1:   .byte 0
scan_dash_ycur: .byte 0
scan_dash_idx:  .byte 0


;---------------------------------------------------------------------------------------
; Compass: yellow ring at the top of the centre panel (above the scanner)
; with a small dot whose offset from centre points at the active target.
;
; Ported from Elite's COMPAS / SP2 / DOT routines:
;   * dot_x = COMPASS_CX + cam_x_hi / 2     (truncated to fit inside ring)
;   * dot_y = COMPASS_CY - cam_y_hi / 2     (screen y inverted vs camera y)
;   * yellow 2x2 dot when cobra is in front (cam_z_sgn = 0)
;   * green  2x1 dot when cobra is behind   (cam_z_sgn bit 7 set)
;
; Drawn each frame from scanner_update so the ring stays clean even when
; the dot's bounding rect nicks its inner edge -- same idea as the per-frame
; draw_scanner_background that repairs the radar oval.
;---------------------------------------------------------------------------------------
; Compass tucks into the upper-right corner of the centre panel like the
; C64 dashboard. Right edge sits 1px inside the yellow centre/right divider
; at DASH_RDIV=240, so the ring is "right against" the rim.
COMPASS_CX = 229
COMPASS_CY = 151
COMPASS_R  = 10
COMPASS_HATCH_COL = $06                 ; blue compass graticule
STATION_SAFE_S_COL = $0e                ; purple/lavender station-safe-zone S

draw_compass:
        ; --- Erase last frame's dot (2x2 black) ---
        ; The ring's outline gets repainted right after this; only the
        ; INTERIOR pixels of the previous dot survive a ring redraw, so we
        ; have to clear them explicitly or the dot leaves a yellow trail
        ; whenever it moves.
        lda #$00
        sta line_col
        lda dco_prev_dot_x
        sta line_x0
        clc
        adc #1
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda dco_prev_dot_y
        sta line_y0
        sta line_y1
        jsr draw_line
        lda dco_prev_dot_y
        clc
        adc #1
        sta line_y0
        sta line_y1
        lda dco_prev_dot_x
        sta line_x0
        clc
        adc #1
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        jsr draw_line

        lda dco_prev_station_s
        beq _dco_skip_station_s_erase
        jsr draw_compass_clear_station_s
_dco_skip_station_s_erase:

        ; --- Yellow ring (always redrawn so the moving dot can't erode it) ---
        lda #<COMPASS_CX
        sta elip_cx
        lda #>COMPASS_CX
        sta elip_cx+1
        lda #COMPASS_CY
        sta elip_cy
        lda #COMPASS_R
        sta elip_rx
        sta elip_ry
        lda #DASH_FRAME_COL
        sta elip_col
        clc
        jsr draw_ellipse
        jsr draw_compass_hatch

        ; --- Dot offset from the planet/station compass target ---
        ; First clamp each axis into a small signed-screen offset, then clamp
        ; the combined vector to the circular ring. The old per-axis-only
        ; clamp let diagonal targets land at (+/-8,+/-8), which puts the
        ; 2x2 dot outside a radius-10 compass.
        lda compass_target_x_hi
        cmp #17
        bcc _dco_x_clamp_done
        lda #16
_dco_x_clamp_done:
        lsr
        sta dco_dx

        lda compass_target_y_hi
        cmp #17
        bcc _dco_y_clamp_done
        lda #16
_dco_y_clamp_done:
        lsr
        sta dco_dy

_dco_circle_clamp:
        ldx dco_dx
        lda dco_sq_plus1,x
        ldx dco_dy
        clc
        adc dco_sq_plus1,x              ; (dx+1)^2 + (dy+1)^2
        cmp #82                         ; keep <= 81, a 1px margin inside ring
        bcc _dco_offsets_ok
        lda dco_dx
        cmp dco_dy
        bcc _dco_dec_y
        lda dco_dx
        beq _dco_offsets_ok             ; defensive; should not happen
        dec dco_dx
        bra _dco_circle_clamp
_dco_dec_y:
        lda dco_dy
        beq _dco_offsets_ok
        dec dco_dy
        bra _dco_circle_clamp

_dco_offsets_ok:
        bit compass_target_x_sgn
        bmi _dco_x_neg
        clc
        lda #COMPASS_CX
        adc dco_dx
        sta dco_dot_x
        bra _dco_y

_dco_x_neg:
        sec
        lda #COMPASS_CX
        sbc dco_dx
        sta dco_dot_x

_dco_y:
        ; cam_y positive (target above us) -> dot above compass centre,
        ; which is a smaller screen y. cam_y negative -> dot below centre.
        bit compass_target_y_sgn
        bmi _dco_y_neg
        sec
        lda #COMPASS_CY
        sbc dco_dy
        sta dco_dot_y
        bra _dco_pick_colour

_dco_y_neg:
        clc
        lda #COMPASS_CY
        adc dco_dy
        sta dco_dot_y

_dco_pick_colour:
        ; Yellow when the target is in front of us, green when behind.
        bit compass_target_z_sgn
        bmi _dco_green
        lda #DASH_FRAME_COL              ; yellow
        bra _dco_draw_top
_dco_green:
        lda #DASH_BAR_COL                ; light green

_dco_draw_top:
        sta line_col
        ; Top row of the dot (always drawn).
        lda dco_dot_x
        sta line_x0
        clc
        adc #1
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda dco_dot_y
        sta line_y0
        sta line_y1
        jsr draw_line

        ; Second row only for the yellow (in-front) dot.
        bit compass_target_z_sgn
        bmi _dco_done
        lda dco_dot_y
        clc
        adc #1
        sta line_y0
        sta line_y1
        lda dco_dot_x
        sta line_x0
        clc
        adc #1
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        jsr draw_line
_dco_done:
        ; Remember this frame's position so the next frame can erase it.
        lda dco_dot_x
        sta dco_prev_dot_x
        lda dco_dot_y
        sta dco_prev_dot_y
        jsr draw_compass_station_s
        lda compass_target_is_station
        sta dco_prev_station_s
        rts


;---------------------------------------------------------------------------------------
; draw_compass_hatch - C64-style blue compass graticule.
;---------------------------------------------------------------------------------------
draw_compass_hatch:
        lda #COMPASS_HATCH_COL
        sta line_col

        ; central vertical
        lda #COMPASS_CX
        sta line_x0
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda #144
        sta line_y0
        lda #158
        sta line_y1
        jsr draw_line

        ; horizontal hatch bars
        lda #224
        sta line_x0
        lda #234
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda #146
        sta line_y0
        sta line_y1
        jsr draw_line
        lda #150
        sta line_y0
        sta line_y1
        jsr draw_line
        lda #154
        sta line_y0
        sta line_y1
        jsr draw_line
        lda #158
        sta line_y0
        sta line_y1
        jsr draw_line
        rts


;---------------------------------------------------------------------------------------
; draw_compass_station_s - station-safe-zone cue below the compass.
;
; Upstream COMPAS switches from planet to station once SSPR is active. The
; target dot already switches colour/position via compass_target_*. C64 Elite
; also shows a purple S below the compass when the station safe-zone flag is
; active, so draw a chunky line-glyph in the same dashboard corner.
;---------------------------------------------------------------------------------------
draw_compass_station_s:
        lda compass_target_is_station
        beq dcss_done
        lda #STATION_SAFE_S_COL
        bra dcss_draw

draw_compass_clear_station_s:
        lda #$00
dcss_draw:
        sta line_col

        ; top bar, 1px high. Keep the original lower-left anchor but make
        ; the marker roughly half the previous width/height.
        lda #230
        sta line_x0
        lda #237
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda #184
        sta line_y0
        sta line_y1
        jsr draw_line

        ; upper-left vertical
        lda #230
        sta line_x0
        sta line_x1
        lda #185
        sta line_y0
        lda #187
        sta line_y1
        jsr draw_line

        ; middle bar
        lda #230
        sta line_x0
        lda #237
        sta line_x1
        lda #187
        sta line_y0
        sta line_y1
        jsr draw_line

        ; lower-right vertical
        lda #237
        sta line_x0
        sta line_x1
        lda #188
        sta line_y0
        lda #190
        sta line_y1
        jsr draw_line

        ; bottom bar
        lda #230
        sta line_x0
        lda #237
        sta line_x1
        lda #191
        sta line_y0
        sta line_y1
        jsr draw_line
dcss_done:
        rts

dco_dx:        .byte 0
dco_dy:        .byte 0
dco_dot_x:     .byte 0
dco_dot_y:     .byte 0
; Initialised to compass centre so the very first erase paints harmlessly
; over the spot where the new dot is about to land.
dco_prev_dot_x: .byte COMPASS_CX
dco_prev_dot_y: .byte COMPASS_CY
dco_prev_station_s: .byte 0
dco_sq_plus1:
        .byte 1, 4, 9, 16, 25, 36, 49, 64, 81

scanner_side_slice_pts:
        ; Full perspective side slices, mirrored. Each side is a straight
        ; diagonal at the 8/4 o'clock angle from the top arc to the main oval.
        ; Dashes are every other scanline for a one-row gap.
        .byte 138,150, 136,152, 135,154, 133,156, 132,158
        .byte 130,160, 129,162, 127,164, 126,166, 124,168
        .byte 123,170, 121,172, 120,174, 118,176, 117,178
        .byte 115,180, 114,182, 112,184
        .byte 182,150, 184,152, 185,154, 187,156, 188,158
        .byte 190,160, 191,162, 193,164, 194,166, 196,168
        .byte 197,170, 199,172, 200,174, 202,176, 203,178
        .byte 205,180, 206,182, 208,184
        .byte $ff

scanner_forward_line_pts:
        ; Forward radar wedge: green dotted sight lines from scanner centre
        ; to the top endpoints of the 8/4 o'clock perspective slices.
        .byte 160,170, 158,168, 156,166, 153,164, 151,162
        .byte 149,160, 147,158, 144,156, 142,154, 140,152, 138,150
        .byte 160,170, 162,168, 164,166, 167,164, 169,162
        .byte 171,160, 173,158, 176,156, 178,154, 180,152, 182,150
        .byte $ff

dd_idx: .byte 0


;---------------------------------------------------------------------------------------
; Scanner / radar
;
; Each frame, plot every visible ship as a vertical "stick + dot" on the
; scanner. Mirrors Elite's SCAN routine, retargeted to our 140x52 scanner
; centred at (160, 170):
;
;   x_dot   = 160 + signed_x_hi              (signed_x_hi = world_x_hi with sign byte)
;   base_y  = 170 - z_hi/4                   (z is always positive in our setup)
;   stick_h = -signed_y_hi / 2               (above player -> stick goes up)
;   dot_y   = clamp(base_y + stick_h, SCAN_TOP, SCAN_BOTTOM)
;
; SCANNER_RANGE_SHIFT (declared with the flight tunables) controls range:
; 0 = original Elite range (reject at |axis_hi| >= $40), 1 = double range.
; With the doubled range, plotting at exactly half scale bunches nearby ships
; too tightly around scanner centre, so x/y/z have separate display scaling:
; lateral contacts spread wider, and front/back distance uses more of the
; oval's vertical radius. To keep the dashboard from accumulating stale dots,
; we remember each ship's last drawn position and erase it before drawing this
; frame's. After undraws, the crosshair is re-stroked because undrawing might
; have nicked it where last frame's stick crossed.
;
; The scanner draws on CHAR_DATA bank (the dashboard is shared between both
; double-buffer pages -- see cockpit_retarget_view, which only flips rows
; 0..16). bitmap_draw_bank is saved and restored by scanner_update.
;---------------------------------------------------------------------------------------

SCAN_X_CENTER   = 160
SCAN_Y_CENTER   = 170
SCAN_TOP        = 148
SCAN_BOTTOM     = 192
SCAN_X_RADIUS   = 62
SCAN_Z_RADIUS   = 21
SCAN_MARKER_MIN_Y = DASH_TOP + 2        ; 4x2 marker top row stays below top bar
SCAN_SCACOL_GREEN = $0d                 ; missile/station, original scanner green
SCAN_SCACOL_BLUE  = $06                 ; pods/alloys/cargo/Worm
SCAN_SCACOL_RED   = $02                 ; boulder/asteroid/splinter/rock hermit
SCAN_SCACOL_CYAN  = $03                 ; most ships
SCAN_SCACOL_MAG   = $04                 ; Python/Boa/Anaconda family
SCAN_SCACOL_WHITE = $01                 ; Thargoid


;---------------------------------------------------------------------------------------
; scanner_update - update active ships' radar dots+sticks once per frame.
; Called from _ac_render after redraw_sp_bar; reads each slot's camera-frame
; snapshot via the ship_cam_dest_* LUTs.
;---------------------------------------------------------------------------------------
scanner_update:
        lda bitmap_draw_bank
        pha
        lda #`CHAR_DATA
        sta bitmap_draw_bank

        ; Disable per-pixel viewport clipping; the scanner sits below it.
        lda #0
        sta plot_clip_enabled

        ; --- Erase last frame's positions for every cached slot ---
        ldx #0
_su_undraw_loop:
        jsr _su_undraw_one
        inx
        cpx #SHIP_LUT_COUNT
        bcc _su_undraw_loop
_su_undraw_done:
        ; Repair the scanner oval where last frame's sticks may have nicked
        ; it. Cheap enough to do every frame and avoids per-stick column
        ; bookkeeping.
        jsr draw_scanner_background
        jsr draw_compass

        ; --- Recompute and redraw every active slot ---
        ldx #0
_su_redraw_loop:
        lda FRIN,x
        beq _su_redraw_skip_celestial
        bmi _su_redraw_skip_celestial
        stx su_slot
        lda ship_death_timer,x
        beq _su_redraw_live

        ; Exploding ships remain active for the viewport death flash, but the
        ; scanner should drop their contact immediately. The undraw pass above
        ; has already erased the previous stick, so just mark the cache
        ; invisible and skip the redraw.
        ldx su_slot
        lda ship_scan_lo,x
        sta cur_self_ptr
        lda ship_scan_hi,x
        sta cur_self_ptr+1
        ldy #3
        lda #0
        sta (cur_self_ptr),y
        bra _su_redraw_skip_celestial

_su_redraw_live:
        ldx su_slot
        jsr _su_redraw_one
_su_redraw_skip_celestial:
        inx
        cpx #SHIP_LUT_COUNT
        bcc _su_redraw_loop
_su_redraw_done:
        pla
        sta bitmap_draw_bank
        rts


;---------------------------------------------------------------------------------------
; _su_undraw_one - if slot X's cached scan was visible last frame, redraw
; its stick in black to erase it. Reads the cb_*_scan_* cache through the
; ship_scan_lo/hi LUT so adding more ships is just adding LUT rows.
;---------------------------------------------------------------------------------------
_su_undraw_one:
        stx su_slot
        lda ship_scan_lo,x
        sta cur_self_ptr                ; reuse cur_self_ptr as scan-cache pointer
        lda ship_scan_hi,x
        sta cur_self_ptr+1

        ldy #3                          ; scan_visible
        lda (cur_self_ptr),y
        beq _su_uo_done

        ldy #0
        lda (cur_self_ptr),y
        sta sc_dot_x
        iny
        lda (cur_self_ptr),y
        sta sc_dot_y
        iny
        lda (cur_self_ptr),y
        sta sc_base_y
        lda #0                          ; black -- erase
        sta sc_color
        jsr scanner_draw_stick

        ldx su_slot
        lda ship_scan_lo,x
        sta cur_self_ptr
        lda ship_scan_hi,x
        sta cur_self_ptr+1
        ldy #3
        lda #0
        sta (cur_self_ptr),y
_su_uo_done:
        ldx su_slot
        rts


;---------------------------------------------------------------------------------------
; _su_redraw_one - recompute slot X's radar dot from this frame's
; cb_*_cam_* snapshot, draw the stick, and update the scan cache.
;
; The render snapshot is in the current view's camera frame. The scanner is
; an all-around ship instrument, so changing F1/F3/F5/F7 views must not move
; the radar markers. scanner_unrotate_view maps the current-view x/z axes back
; to the front-view frame before scanner_compute_dot_pos consumes them.
; Uses signed z so ships behind the player position to the lower half of the
; radar instead of vanishing.
;---------------------------------------------------------------------------------------
_su_redraw_one:
        stx su_slot

        ; Read this slot's 6-byte cam-frame snapshot via cur_self_ptr.
        lda ship_cam_dest_lo,x
        sta cur_self_ptr
        lda ship_cam_dest_hi,x
        sta cur_self_ptr+1

        ldy #0
        lda (cur_self_ptr),y
        sta sc_x_hi
        iny
        lda (cur_self_ptr),y
        sta sc_x_sgn
        iny
        lda (cur_self_ptr),y
        sta sc_y_hi
        iny
        lda (cur_self_ptr),y
        sta sc_y_sgn
        iny
        lda (cur_self_ptr),y
        sta sc_z_hi
        iny
        lda (cur_self_ptr),y
        sta sc_z_sgn

        jsr scanner_unrotate_view
        jsr scanner_compute_dot_pos

        ; Re-aim cur_self_ptr at the scan cache for the writeback.
        ldx su_slot
        lda ship_scan_lo,x
        sta cur_self_ptr
        lda ship_scan_hi,x
        sta cur_self_ptr+1

        lda sc_visible
        beq _su_ro_invisible

        ldx su_slot
        lda FRIN,x
        tax
        lda scanner_scacol,x
        beq _su_ro_invisible
        sta sc_color
        jsr scanner_draw_stick

        ldy #0
        lda sc_dot_x
        sta (cur_self_ptr),y
        iny
        lda sc_dot_y
        sta (cur_self_ptr),y
        iny
        lda sc_base_y
        sta (cur_self_ptr),y
        iny
        lda #1
        sta (cur_self_ptr),y
        ldx su_slot
        rts

_su_ro_invisible:
        lda #0
        ldy #3
        sta (cur_self_ptr),y
        ldx su_slot
        rts


su_slot: .byte 0


; Original scacol-style logical scanner colours, indexed by this port's
; SHIP_TYPE_* ids. This is intentionally type-based, not hostility-based: a
; pirate Cobra and a trader Cobra share the same scanner colour.
scanner_scacol:
        .byte 0                         ; 0 none
        .byte SCAN_SCACOL_GREEN         ; 1 missile
        .byte SCAN_SCACOL_GREEN         ; 2 Coriolis station
        .byte SCAN_SCACOL_BLUE          ; 3 escape pod
        .byte SCAN_SCACOL_BLUE          ; 4 alloy plate
        .byte SCAN_SCACOL_BLUE          ; 5 cargo canister
        .byte SCAN_SCACOL_RED           ; 6 boulder
        .byte SCAN_SCACOL_RED           ; 7 asteroid
        .byte SCAN_SCACOL_RED           ; 8 splinter
        .byte SCAN_SCACOL_CYAN          ; 9 shuttle
        .byte SCAN_SCACOL_CYAN          ; 10 transporter
        .byte SCAN_SCACOL_CYAN          ; 11 Cobra Mk III
        .byte SCAN_SCACOL_MAG           ; 12 Python
        .byte SCAN_SCACOL_MAG           ; 13 Boa
        .byte SCAN_SCACOL_MAG           ; 14 Anaconda
        .byte SCAN_SCACOL_RED           ; 15 rock hermit
        .byte SCAN_SCACOL_CYAN          ; 16 Viper
        .byte SCAN_SCACOL_CYAN          ; 17 Sidewinder
        .byte SCAN_SCACOL_CYAN          ; 18 Mamba
        .byte SCAN_SCACOL_CYAN          ; 19 Krait
        .byte SCAN_SCACOL_CYAN          ; 20 Adder
        .byte SCAN_SCACOL_CYAN          ; 21 Gecko
        .byte SCAN_SCACOL_CYAN          ; 22 Cobra Mk I
        .byte SCAN_SCACOL_BLUE          ; 23 Worm
        .byte SCAN_SCACOL_CYAN          ; 24 Cobra Mk III pirate
        .byte SCAN_SCACOL_CYAN          ; 25 Asp Mk II
        .byte SCAN_SCACOL_MAG           ; 26 Python pirate
        .byte SCAN_SCACOL_CYAN          ; 27 Fer-de-Lance
        .byte SCAN_SCACOL_CYAN          ; 28 Moray
        .byte SCAN_SCACOL_WHITE         ; 29 Thargoid
        .byte SCAN_SCACOL_CYAN          ; 30 Thargon
        .byte SCAN_SCACOL_CYAN          ; 31 Constrictor
        .byte 0                         ; 32 Cougar
        .byte SCAN_SCACOL_GREEN         ; 33 Dodo station


;---------------------------------------------------------------------------------------
; scanner_unrotate_view - convert sc_x/sc_z from the current camera view back
; to the scanner's view-neutral front frame.
;
; render_one_ship snapshots each ship after the active PLUT view transform:
;   right view step: (x, y, z) -> (-z, y, x)
;
; That is correct for rendering, but the scanner dish should not swing around
; just because the pilot pressed F3/F5/F7. Undo the render-time 90-degree view
; transform on the high-byte/sign pair used by the radar. Y is unchanged.
;
; cb_current_view:
;   0 front: no-op
;   1 right: front x =  z, front z = -x
;   2 rear:  front x = -x, front z = -z
;   3 left:  front x = -z, front z =  x
;---------------------------------------------------------------------------------------
scanner_unrotate_view:
        lda cb_current_view
        beq _suv_done
        cmp #1
        beq _suv_right
        cmp #2
        beq _suv_rear

        ; Left view: front x = -current z, front z = current x.
        lda sc_x_hi
        sta sc_tmp_hi
        lda sc_x_sgn
        sta sc_tmp_sgn
        lda sc_z_hi
        sta sc_x_hi
        lda sc_z_sgn
        eor #$80
        sta sc_x_sgn
        lda sc_tmp_hi
        sta sc_z_hi
        lda sc_tmp_sgn
        sta sc_z_sgn
        rts

_suv_right:
        ; Right view: front x = current z, front z = -current x.
        lda sc_x_hi
        sta sc_tmp_hi
        lda sc_x_sgn
        sta sc_tmp_sgn
        lda sc_z_hi
        sta sc_x_hi
        lda sc_z_sgn
        sta sc_x_sgn
        lda sc_tmp_hi
        sta sc_z_hi
        lda sc_tmp_sgn
        eor #$80
        sta sc_z_sgn
        rts

_suv_rear:
        ; Rear view: front x = -current x, front z = -current z.
        lda sc_x_sgn
        eor #$80
        sta sc_x_sgn
        lda sc_z_sgn
        eor #$80
        sta sc_z_sgn
_suv_done:
        rts


;---------------------------------------------------------------------------------------
; scanner_compute_dot_pos - given a ship's high-byte scanner-frame position
; (sc_x_hi/sgn, sc_y_hi/sgn, sc_z_hi/sgn), produce screen coordinates for
; the radar dot and stick base. Sets sc_visible = 1 if the ship fits in
; the scanner's range, else 0.
;
; Z is signed: positive (in front) places the dot above SCAN_Y_CENTER,
; negative (behind) places it below. Matches upstream Elite's SCAN, which
; positions a behind-camera ship on the lower half of the radar rather
; than rejecting it. Without this, ships that mveit_advance_one's pitch
; rotation moves through the camera plane vanish from the radar instead
; of wrapping around to behind.
;---------------------------------------------------------------------------------------
scanner_compute_dot_pos:
        ; Reject if any |hi| is outside the configured scanner range.
        lda sc_x_hi
        ora sc_y_hi
        ora sc_z_hi
        and #SCANNER_RANGE_REJECT_MASK
        beq _scdp_in_range
_scdp_invisible:
        lda #0
        sta sc_visible
        rts
_scdp_in_range:

        ; x_dot = SCAN_X_CENTER +/- scaled(|x_hi|)
        lda sc_x_hi
        jsr scanner_scale_x_hi
        sta cb_tmp
        sta sc_x_plot
        bit sc_x_sgn
        bmi _scdp_x_neg
        clc
        lda #SCAN_X_CENTER
        adc cb_tmp
        bra _scdp_x_set
_scdp_x_neg:
        sec
        lda #SCAN_X_CENTER
        sbc cb_tmp
_scdp_x_set:
        sta sc_dot_x

        ; base_y = SCAN_Y_CENTER -/+ scaled_z depending on z_sgn.
        ;   positive z (in front of camera) -> dot toward top of radar
        ;   negative z (behind camera)      -> dot toward bottom of radar
        lda sc_z_hi
        jsr scanner_scale_z_hi
        sta cb_tmp
        bit sc_z_sgn
        bmi _scdp_z_behind
        sec
        lda #SCAN_Y_CENTER
        sbc cb_tmp
        bra _scdp_z_set
_scdp_z_behind:
        clc
        lda #SCAN_Y_CENTER
        adc cb_tmp
_scdp_z_set:
        sta sc_base_y

        ; stick_h_mag = scaled(|y_hi|)/2; sign is FLIPPED from sc_y_sgn (so
        ; positive world y gives a negative stick that drives the dot upward
        ; on screen).
        lda sc_y_hi
        jsr scanner_scale_y_hi
        sta cb_tmp                      ; |stick_h|

        bit sc_y_sgn
        bpl _scdp_dot_up                ; y_sgn positive -> dot goes UP
        ; y_sgn negative (ship below player) -> dot goes DOWN (base_y + |stick|)
        clc
        lda sc_base_y
        adc cb_tmp
        bra _scdp_dot_clamp
_scdp_dot_up:
        sec
        lda sc_base_y
        sbc cb_tmp

_scdp_dot_clamp:
        ; Clamp to the scanner panel rather than the oval. The base-point
        ; rejection below decides whether the contact is in the dish; the
        ; endpoint marker may rise above the oval, but its top row
        ; (sc_dot_y - 1) must stay below the yellow dashboard separator.
        cmp #SCAN_MARKER_MIN_Y
        bcs _scdp_check_max
        lda #SCAN_MARKER_MIN_Y
_scdp_check_max:
        cmp #SCAN_BOTTOM+1
        bcc _scdp_dot_set
        lda #SCAN_BOTTOM
_scdp_dot_set:
        sta sc_dot_y
        jsr scanner_reject_dot_outside_oval
        bcs _scdp_invisible
        lda #1
        sta sc_visible
        rts


;---------------------------------------------------------------------------------------
; scanner_scale_x_hi - display spread for scanner x. Original range uses the
; upstream-style high byte directly; doubled range uses raw*2 plus a small
; raw/4 boost, clamped to the scanner oval's horizontal radius, so side
; contacts don't sit on top of the centre indicator without hugging the rim.
;---------------------------------------------------------------------------------------
scanner_scale_x_hi:
        .if SCANNER_RANGE_SHIFT = 0
            cmp #SCAN_X_RADIUS+1
            bcc _ssx_done
            lda #SCAN_X_RADIUS
            rts
        .endif

        sta sc_scale_src
        asl                             ; raw * 2
        sta sc_scale_out
        lda sc_scale_src
        lsr
        lsr                             ; raw / 4
        clc
        adc sc_scale_out                ; raw * 2.25
        bcs _ssx_clamp
        cmp #SCAN_X_RADIUS+1
        bcc _ssx_done
_ssx_clamp:
        lda #SCAN_X_RADIUS
_ssx_done:
        rts


;---------------------------------------------------------------------------------------
; scanner_scale_z_hi - display spread for scanner front/back distance. Original
; range uses z_hi/4 like upstream Elite. Doubled range uses the raw high byte,
; clamped to the scanner oval's vertical radius, so distant visible ships move
; away from the centre indicator instead of looking parked on top of the player.
;---------------------------------------------------------------------------------------
scanner_scale_z_hi:
        .if SCANNER_RANGE_SHIFT = 0
            lsr
            lsr
            rts
        .endif

        cmp #SCAN_Z_RADIUS+1
        bcc _ssz_done
        lda #SCAN_Z_RADIUS
_ssz_done:
        rts


;---------------------------------------------------------------------------------------
; scanner_scale_y_hi - display height for the scanner stick. Keep this less
; aggressive than x/z so the contact sticks don't immediately clamp to the
; top/bottom of the scanner.
;---------------------------------------------------------------------------------------
scanner_scale_y_hi:
        lsr
        rts


;---------------------------------------------------------------------------------------
; scanner_reject_dot_outside_oval - final visible-dish test for the contact
; base. The range test above is a cube like upstream Elite, but our drawn
; scanner is an oval. The endpoint marker and vertical stick are allowed to
; extend above the oval inside the scanner panel; the ship is hidden only when
; the base of the stick falls outside the oval-ish display area.
;
; Returns: C clear = base fits, C set = hide contact.
;---------------------------------------------------------------------------------------
scanner_reject_dot_outside_oval:
        ; sc_y_from_center = abs(sc_base_y - SCAN_Y_CENTER). Test the
        ; contact's ground point on the scanner plane, not the raised/lowered
        ; endpoint, so tall contacts can rise to the panel's yellow top bar.
        lda sc_base_y
        cmp #SCAN_Y_CENTER
        bcs _srdo_y_below
        sec
        lda #SCAN_Y_CENTER
        sbc sc_base_y
        bra _srdo_y_done
_srdo_y_below:
        sec
        sbc #SCAN_Y_CENTER
_srdo_y_done:
        sta sc_y_from_center

        ; Approximate the oval side wall with a simple taper:
        ; allowed_x = SCAN_X_RADIUS - 2*abs(y-centre).
        asl
        sta cb_tmp
        sec
        lda #SCAN_X_RADIUS
        sbc cb_tmp
        bcc _srdo_reject
        sta sc_x_limit

        ; The endpoint marker may overhang the oval, but the contact base
        ; should still fit. On the right half, include the stick's second
        ; pixel in the away-from-centre check. On the left half, sc_x_plot
        ; already measures the outside edge of the 2px stick.
        lda sc_x_plot
        bit sc_x_sgn
        bmi _srdo_compare
        clc
        adc #1
        bcs _srdo_reject
_srdo_compare:
        cmp sc_x_limit
        beq _srdo_accept
        bcc _srdo_accept
_srdo_reject:
        sec
        rts
_srdo_accept:
        clc
        rts


;---------------------------------------------------------------------------------------
; scanner_draw_stick - draw a 2px-wide vertical line from sc_base_y to
; sc_dot_y at column sc_dot_x, plus a 4x2 endpoint marker, all in sc_color.
; The marker extends right/up from the endpoint so it stays inside the
; scanner box.
; Pass sc_color = 0 to erase.
;---------------------------------------------------------------------------------------
scanner_draw_stick:
        ; --- vertical stick (2 columns from base_y to dot_y) ---
        lda sc_dot_x
        sta line_x0
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda sc_dot_y
        sta line_y0
        lda sc_base_y
        sta line_y1
        lda sc_color
        sta line_col
        jsr draw_line

        lda sc_dot_x
        clc
        adc #1
        sta line_x0
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda sc_dot_y
        sta line_y0
        lda sc_base_y
        sta line_y1
        lda sc_color
        sta line_col
        jsr draw_line

        ; --- 4x2 endpoint marker, extending right/up from (sc_dot_x, sc_dot_y) ---
        ; Bottom row: sc_dot_x .. sc_dot_x+3 at sc_dot_y.
        lda sc_dot_x
        sta line_x0
        clc
        adc #3
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda sc_dot_y
        sta line_y0
        sta line_y1
        lda sc_color
        sta line_col
        jsr draw_line

        ; Top row: sc_dot_x .. sc_dot_x+3 at sc_dot_y-1.
        lda sc_dot_x
        sta line_x0
        clc
        adc #3
        sta line_x1
        lda #0
        sta line_x0+1
        sta line_x1+1
        lda sc_dot_y
        sec
        sbc #1
        sta line_y0
        sta line_y1
        lda sc_color
        sta line_col
        jmp draw_line


sc_x_hi:    .byte 0
sc_x_sgn:   .byte 0
sc_y_hi:    .byte 0
sc_y_sgn:   .byte 0
sc_z_hi:    .byte 0
sc_z_sgn:   .byte 0
sc_dot_x:   .byte 0
sc_dot_y:   .byte 0
sc_base_y:  .byte 0
sc_visible: .byte 0
sc_color:   .byte 0
sc_tmp_hi:  .byte 0
sc_tmp_sgn: .byte 0
sc_scale_src: .byte 0
sc_scale_out: .byte 0
sc_x_plot:  .byte 0
sc_y_from_center: .byte 0
sc_x_limit: .byte 0



;---------------------------------------------------------------------------------------
; draw_cockpit_border - draw the classic yellow rim on the current bitmap page.
; The upper view is double-buffered and cleared every frame, so animate_cobra calls
; this once per frame after the ship/stars have been rendered.
;---------------------------------------------------------------------------------------
draw_cockpit_border:
        DD_HLINE 0, 319, 0, COCKPIT_BORDER_COL
        DD_HLINE 0, 319, 199, COCKPIT_BORDER_COL
        DD_VLINE 0, 0, 199, COCKPIT_BORDER_COL
        DD_VLINE 319, 0, 199, COCKPIT_BORDER_COL
        rts


; Resettable gauge fill levels (px width 0..50). Station bumps and other
; damage mutate FS/energy in place, so a new Commander path must restore
; these before setup_cockpit_chrome draws the title/dashboard.
reset_dashboard_state:
        ldx #0
_rds_left_loop:
        lda dash_left_defaults,x
        sta dash_left_levels,x
        inx
        cpx #6
        bne _rds_left_loop

        ldx #0
_rds_right_loop:
        lda dash_right_defaults,x
        sta dash_right_levels,x
        inx
        cpx #7
        bne _rds_right_loop

        lda #PLANET_ALT_GAUGE_W
        sta planet_altitude_width
        rts

; Static gauge fill defaults. FS/AS healthy, FU mid, CT/LT cool, AL full
; when no planet is active. Right panel: SP starts at 0 (overwritten by
; redraw_sp_bar each in-game frame), RL/DC are zero-centred indicators,
; energy banks 1..4 full.
dash_left_defaults: .byte 50, 50, 36,  7,  8, PLANET_ALT_GAUGE_W ; FS AS FU CT LT AL
dash_right_defaults:.byte  0,  0,  0, 50, 50, 50, 50  ; SP RL DC 1 2 3 4
dash_left_levels:   .byte 50, 50, 36,  7,  8, PLANET_ALT_GAUGE_W ; FS AS FU CT LT AL
dash_right_levels:  .byte  0,  0,  0, 50, 50, 50, 50  ; SP RL DC 1 2 3 4

; Per-slot colour: left panel is purple shields / brown fuel-temp /
; green altitude. Right panel is yellow speed / green roll-climb /
; purple energy banks.
dash_left_colors:   .byte DASH_SHIELD_COL, DASH_SHIELD_COL, DASH_FUEL_COL, DASH_FUEL_COL, DASH_FUEL_COL, DASH_AL_COL
dash_right_colors:  .byte DASH_SP_COL, DASH_RC_COL, DASH_RC_COL, DASH_E_COL, DASH_E_COL, DASH_E_COL, DASH_E_COL


DASH_RLBL_COL   = 37                    ; right-panel label column (x = 296)

dash_label_table:
        ; left column at col 1 (x=8)
        .word fs_lbl
        .byte 18, 1
        .word as_lbl
        .byte 19, 1
        .word fu_lbl
        .byte 20, 1
        .word ct_lbl
        .byte 21, 1
        .word lt_lbl
        .byte 22, 1
        .word al_lbl
        .byte 23, 1
        ; right column at col 37 (x=296) -- labels sit AFTER the bars,
        ; pushed close to the rim like Elite's right-side dashboard. Rows
        ; 18..24 leave the dashboard divider clear at the top; the 7th
        ; bank "4" rides the bottom border.
        .word sp_lbl
        .byte 18, DASH_RLBL_COL
        .word rl_lbl
        .byte 19, DASH_RLBL_COL
        .word dc_lbl
        .byte 20, DASH_RLBL_COL
        .word e1_lbl
        .byte 21, DASH_RLBL_COL
        .word e2_lbl
        .byte 22, DASH_RLBL_COL
        .word e3_lbl
        .byte 23, DASH_RLBL_COL
        .word e4_lbl
        .byte 24, DASH_RLBL_COL
        ; scanner title centred under the dish
        .word elite_dash_lbl
        .byte 24, 18
