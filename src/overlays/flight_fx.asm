;=======================================================================================
; Flight-only blocking effects moved out of resident RAM.
;
; These routines run while the shared overlay window is already owned by the
; live flight path. They may call resident render/cockpit/audio helpers, but
; they do not return to another docked overlay without that screen being
; reloaded through its show_* wrapper.
;=======================================================================================


;---------------------------------------------------------------------------------------
; ovlfx_hyperspace_tunnel_animation - compact star-streak tunnel.
;---------------------------------------------------------------------------------------
ovlfx_hyperspace_tunnel_animation:
        jsr engine_stop
        jsr setup_cockpit_chrome

        lda #4
        jsr audio_play

        jsr hyperspace_init_streaks

        lda #0
        sta hyp_tunnel_frame
_hta_loop:
        jsr cockpit_select_back_buffer

        lda #0
        jsr clear_bitmap_viewport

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

        jsr hyperspace_draw_streaks

        lda #0
        sta plot_clip_enabled
        jsr draw_cockpit_border
        jsr redraw_sp_bar
        jsr redraw_rl_bar
        jsr redraw_dc_bar
        jsr redraw_al_bar
        jsr audio_update_frame
        jsr wait_vblank
        jsr cockpit_flip_buffers

        inc hyp_tunnel_frame
        lda hyp_tunnel_frame
        cmp #HYPERSPACE_TUNNEL_FRAMES
        bcc _hta_loop
        rts


hyperspace_init_streaks:
        lda encounter_seed
        eor hyperspace_system_index
        eor hyp_jump_distance_lo
        bne _his_seed_ok
        lda #$5a
_his_seed_ok:
        sta hyp_streak_seed

        ldx #0
_his_loop:
        stx hyp_streak_slot
        jsr hyperspace_respawn_streak
        jsr hyperspace_random
        and #$0f
        ldx hyp_streak_slot
        sta hyp_streak_age,x
        inx
        cpx #HYPERSPACE_STREAK_COUNT
        bcc _his_loop
        rts


hyperspace_draw_streaks:
        ldx #0
_hds_loop:
        stx hyp_streak_slot

        lda hyp_streak_age,x
        clc
        adc hyp_streak_speed,x
        sta hyp_streak_age,x
        cmp #HYPERSPACE_STREAK_MAX_AGE
        bcc _hds_draw
        jsr hyperspace_respawn_streak

_hds_draw:
        jsr hyperspace_draw_one_streak
        ldx hyp_streak_slot
        inx
        cpx #HYPERSPACE_STREAK_COUNT
        bcc _hds_loop
        rts


hyperspace_respawn_streak:
        jsr hyperspace_random
        and #$1f
        cmp #HYPERSPACE_STREAK_COUNT
        bcc _hrs_dir_ok
        sec
        sbc #8
_hrs_dir_ok:
        ldx hyp_streak_slot
        sta hyp_streak_dir,x

        jsr hyperspace_random
        and #$03
        ldx hyp_streak_slot
        sta hyp_streak_age,x

        jsr hyperspace_random
        and #$03
        bne _hrs_speed_ok
        lda #1
_hrs_speed_ok:
        ldx hyp_streak_slot
        sta hyp_streak_speed,x
        rts


hyperspace_draw_one_streak:
        ldx hyp_streak_slot
        lda hyp_streak_dir,x
        sta hyp_streak_dir_tmp
        lda hyp_streak_age,x
        lsr
        and #$07
        sta hyp_streak_head_stage
        tax
        lda hyp_streak_stage_offset,x
        clc
        adc hyp_streak_dir_tmp
        tax

        lda hyp_streak_x_lo,x
        sta line_x1
        lda hyp_streak_x_hi,x
        sta line_x1+1
        lda hyp_streak_y,x
        sta line_y1

        lda hyp_streak_head_stage
        cmp #2
        bcc _hdos_tail_center
        sec
        sbc #2
        tax
        lda hyp_streak_stage_offset,x
        clc
        adc hyp_streak_dir_tmp
        tax
        lda hyp_streak_x_lo,x
        sta line_x0
        lda hyp_streak_x_hi,x
        sta line_x0+1
        lda hyp_streak_y,x
        sta line_y0
        bra _hdos_tail_ready

_hdos_tail_center:
        lda #160
        sta line_x0
        lda #0
        sta line_x0+1
        lda #82
        sta line_y0

_hdos_tail_ready:
        lda #$01
        sta line_col
        jmp draw_line


hyperspace_random:
        lda hyp_streak_seed
        asl
        bcc _hr_no_eor
        eor #$1d
_hr_no_eor:
        sta hyp_streak_seed
        rts


hyp_streak_stage_offset:
        .byte 0, 24, 48, 72, 96, 120, 144, 168

hyp_streak_x_lo:
        .byte $a0,$a4,$a8,$ab,$ae,$b0,$b1,$b0,$ae,$ab,$a8,$a4,$a0,$9c,$98,$95,$92,$90,$8f,$90,$92,$95,$98,$9c
        .byte $a0,$a8,$af,$b6,$bc,$c1,$c2,$c1,$bc,$b6,$af,$a8,$a0,$98,$91,$8a,$84,$7f,$7e,$7f,$84,$8a,$91,$98
        .byte $a0,$ab,$b6,$c1,$ca,$d2,$d3,$d2,$ca,$c1,$b6,$ab,$a0,$95,$8a,$7f,$76,$6e,$6d,$6e,$76,$7f,$8a,$95
        .byte $a0,$af,$be,$cc,$d8,$e2,$e4,$e2,$d8,$cc,$be,$af,$a0,$91,$82,$74,$68,$5e,$5c,$5e,$68,$74,$82,$91
        .byte $a0,$b3,$c6,$d7,$e6,$f2,$f5,$f2,$e6,$d7,$c6,$b3,$a0,$8d,$7a,$69,$5a,$4e,$4b,$4e,$5a,$69,$7a,$8d
        .byte $a0,$b6,$cd,$e2,$f4,$03,$06,$03,$f4,$e2,$cd,$b6,$a0,$8a,$73,$5e,$4c,$3d,$3a,$3d,$4c,$5e,$73,$8a
        .byte $a0,$ba,$d4,$ed,$02,$14,$17,$14,$02,$ed,$d4,$ba,$a0,$86,$6c,$53,$3e,$2c,$29,$2c,$3e,$53,$6c,$86
        .byte $a0,$be,$dc,$f8,$10,$24,$28,$24,$10,$f8,$dc,$be,$a0,$82,$64,$48,$30,$1c,$18,$1c,$30,$48,$64,$82

hyp_streak_x_hi:
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$00,$01,$01,$01,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$01,$01,$01,$01,$01,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00
        .byte $00,$00,$00,$00,$01,$01,$01,$01,$01,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00,$00

hyp_streak_y:
        .byte $4a,$4a,$4a,$4b,$4d,$50,$52,$54,$57,$58,$59,$59,$59,$59,$59,$58,$57,$54,$52,$50,$4d,$4b,$4a,$4a
        .byte $42,$42,$42,$44,$48,$4d,$52,$57,$5c,$5f,$60,$60,$60,$60,$60,$5f,$5c,$57,$52,$4d,$48,$44,$42,$42
        .byte $3a,$3a,$3b,$3e,$43,$4a,$52,$5a,$61,$66,$66,$66,$66,$66,$66,$66,$61,$5a,$52,$4a,$43,$3e,$3b,$3a
        .byte $32,$32,$33,$37,$3e,$48,$52,$5c,$66,$6c,$6d,$6d,$6d,$6d,$6d,$6c,$66,$5c,$52,$48,$3e,$37,$33,$32
        .byte $2a,$2a,$2b,$30,$39,$46,$52,$5e,$6b,$72,$74,$74,$74,$74,$74,$72,$6b,$5e,$52,$46,$39,$30,$2b,$2a
        .byte $22,$22,$24,$2a,$34,$43,$52,$61,$70,$79,$7a,$7a,$7a,$7a,$7a,$79,$70,$61,$52,$43,$34,$2a,$24,$22
        .byte $1a,$1a,$1c,$23,$2f,$40,$52,$64,$75,$80,$81,$81,$81,$81,$81,$80,$75,$64,$52,$40,$2f,$23,$1c,$1a
        .byte $12,$12,$14,$1c,$2a,$3e,$52,$66,$7a,$86,$88,$88,$88,$88,$88,$86,$7a,$66,$52,$3e,$2a,$1c,$14,$12


;---------------------------------------------------------------------------------------
; ovlfx_launch_tunnel_animation / ovlfx_dock_tunnel_animation.
;---------------------------------------------------------------------------------------
ovlfx_launch_tunnel_animation:
        lda #1
        sta launch_tunnel_show_stars
        lda #0
        sta launch_tunnel_start_frame
        lda #LAUNCH_TUNNEL_FRAMES
        sta launch_tunnel_end_frame
        bra launch_tunnel_animation_core


ovlfx_dock_tunnel_animation:
        lda #0
        sta launch_tunnel_show_stars
        lda #DOCK_TUNNEL_START_FRAME
        sta launch_tunnel_start_frame
        lda #DOCK_TUNNEL_END_FRAME
        sta launch_tunnel_end_frame

launch_tunnel_animation_core:
        lda launch_tunnel_start_frame
        sta launch_tunnel_frame
_lta_loop:
        jsr cockpit_select_back_buffer

        lda #0
        jsr clear_bitmap_viewport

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

        jsr launch_tunnel_draw_frame
        lda launch_tunnel_show_stars
        beq _lta_skip_static_stars
        jsr launch_tunnel_plot_static_stars
_lta_skip_static_stars:
        jsr launch_tunnel_set_viewport_clip
        jsr launch_tunnel_draw_frame
        jsr draw_crosshair

        lda #0
        sta plot_clip_enabled
        jsr draw_cockpit_border
        jsr redraw_sp_bar
        jsr audio_update_frame
        jsr engine_update
        jsr wait_vblank
        jsr cockpit_flip_buffers

        jsr lt_advance_progress
        lda launch_tunnel_frame
        cmp launch_tunnel_end_frame
        bcc _lta_loop
        rts


launch_tunnel_set_viewport_clip:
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
        rts


launch_tunnel_set_inner_clip:
        lda #1
        sta plot_clip_enabled
        lda lt_left_hi
        sta plot_clip_left_hi
        lda lt_left_lo
        sta plot_clip_left_lo
        lda lt_top
        sta plot_clip_top
        lda lt_bottom
        cmp #COBRA_VP_BOT-1
        bcc _ltsic_inc_bot
        lda #COBRA_VP_BOT
        bra _ltsic_store_bot
_ltsic_inc_bot:
        clc
        adc #1
_ltsic_store_bot:
        sta plot_clip_bot
        lda lt_right_hi
        sta plot_clip_right_hi
        lda lt_right_lo
        cmp #COBRA_VP_RIGHT_LO-1
        bcc _ltsic_inc_right
        lda #COBRA_VP_RIGHT_LO
        bra _ltsic_store_right
_ltsic_inc_right:
        clc
        adc #1
_ltsic_store_right:
        sta plot_clip_right_lo
        rts


launch_tunnel_plot_static_stars:
        jsr launch_tunnel_set_inner_clip

        lda player_speed
        sta lt_saved_speed
        lda #0
        sta player_speed
        sta planet_occludes_stars

        jsr update_and_plot_stars

        lda lt_saved_speed
        sta player_speed
        rts


lt_advance_progress:
        lda launch_tunnel_frame
        cmp #64
        bcs _ltap_fast
        cmp #32
        bcs _ltap_medium
        lda #3
        bra _ltap_add
_ltap_medium:
        lda #5
        bra _ltap_add
_ltap_fast:
        lda #7
_ltap_add:
        clc
        adc launch_tunnel_frame
        sta launch_tunnel_frame
        rts


launch_tunnel_draw_frame:
        lda launch_tunnel_frame
        asl
        sta lt_xexp
        lda launch_tunnel_frame
        lsr
        sta lt_yexp

        lda #74
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #246
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #28
        sta lt_base_top
        lda #124
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jsr lt_save_prev

        lda #98
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #222
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #38
        sta lt_base_top
        lda #114
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jsr lt_draw_connectors_to_prev
        jsr lt_save_prev

        lda #122
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #198
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #48
        sta lt_base_top
        lda #104
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jsr lt_draw_connectors_to_prev
        jsr lt_save_prev

        lda #138
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #182
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #56
        sta lt_base_top
        lda #96
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jsr lt_draw_connectors_to_prev
        jsr lt_save_prev

        lda #150
        sta lt_base_left_lo
        lda #0
        sta lt_base_left_hi
        lda #170
        sta lt_base_right_lo
        lda #0
        sta lt_base_right_hi
        lda #64
        sta lt_base_top
        lda #88
        sta lt_base_bottom
        jsr lt_compute_box
        jsr lt_draw_rect
        jmp lt_draw_connectors_to_prev


lt_compute_box:
        sec
        lda lt_base_left_lo
        sbc lt_xexp
        sta lt_left_lo
        lda lt_base_left_hi
        sbc #0
        bpl _lt_left_ok
        lda #0
        sta lt_left_lo
        sta lt_left_hi
        bra _lt_right
_lt_left_ok:
        sta lt_left_hi

_lt_right:
        clc
        lda lt_base_right_lo
        adc lt_xexp
        sta lt_right_lo
        lda lt_base_right_hi
        adc #0
        sta lt_right_hi
        beq _lt_right_ok
        cmp #COBRA_VP_RIGHT_HI
        bne _lt_right_clamp
        lda lt_right_lo
        cmp #COBRA_VP_RIGHT_LO
        bcc _lt_top
_lt_right_clamp:
        lda #COBRA_VP_RIGHT_LO-1
        sta lt_right_lo
        lda #COBRA_VP_RIGHT_HI
        sta lt_right_hi
        bra _lt_top
_lt_right_ok:

_lt_top:
        sec
        lda lt_base_top
        sbc lt_yexp
        bcc _lt_top_clamp
        cmp #COBRA_VP_TOP
        bcs _lt_top_ok
_lt_top_clamp:
        lda #COBRA_VP_TOP
_lt_top_ok:
        sta lt_top

        clc
        lda lt_base_bottom
        adc lt_yexp
        bcs _lt_bottom_clamp
        cmp #COBRA_VP_BOT
        bcc _lt_bottom_ok
_lt_bottom_clamp:
        lda #COBRA_VP_BOT-1
_lt_bottom_ok:
        sta lt_bottom
        rts


lt_draw_rect:
        lda lt_left_lo
        sta line_x0
        lda lt_left_hi
        sta line_x0+1
        lda lt_right_lo
        sta line_x1
        lda lt_right_hi
        sta line_x1+1
        lda lt_top
        sta line_y0
        sta line_y1
        jsr lt_draw_line

        lda lt_bottom
        sta line_y0
        sta line_y1
        jsr lt_draw_line

        lda lt_left_lo
        sta line_x0
        sta line_x1
        lda lt_left_hi
        sta line_x0+1
        sta line_x1+1
        lda lt_top
        sta line_y0
        lda lt_bottom
        sta line_y1
        jsr lt_draw_line

        lda lt_right_lo
        sta line_x0
        sta line_x1
        lda lt_right_hi
        sta line_x0+1
        sta line_x1+1
        lda lt_top
        sta line_y0
        lda lt_bottom
        sta line_y1
        jmp lt_draw_line


lt_draw_connectors_to_prev:
        lda lt_left_lo
        sta line_x0
        lda lt_left_hi
        sta line_x0+1
        lda lt_top
        sta line_y0
        lda lt_prev_left_lo
        sta line_x1
        lda lt_prev_left_hi
        sta line_x1+1
        lda lt_prev_top
        sta line_y1
        jsr lt_draw_line

        lda lt_right_lo
        sta line_x0
        lda lt_right_hi
        sta line_x0+1
        lda lt_top
        sta line_y0
        lda lt_prev_right_lo
        sta line_x1
        lda lt_prev_right_hi
        sta line_x1+1
        lda lt_prev_top
        sta line_y1
        jsr lt_draw_line

        lda lt_left_lo
        sta line_x0
        lda lt_left_hi
        sta line_x0+1
        lda lt_bottom
        sta line_y0
        lda lt_prev_left_lo
        sta line_x1
        lda lt_prev_left_hi
        sta line_x1+1
        lda lt_prev_bottom
        sta line_y1
        jsr lt_draw_line

        lda lt_right_lo
        sta line_x0
        lda lt_right_hi
        sta line_x0+1
        lda lt_bottom
        sta line_y0
        lda lt_prev_right_lo
        sta line_x1
        lda lt_prev_right_hi
        sta line_x1+1
        lda lt_prev_bottom
        sta line_y1
        jmp lt_draw_line


lt_save_prev:
        lda lt_left_lo
        sta lt_prev_left_lo
        lda lt_left_hi
        sta lt_prev_left_hi
        lda lt_right_lo
        sta lt_prev_right_lo
        lda lt_right_hi
        sta lt_prev_right_hi
        lda lt_top
        sta lt_prev_top
        lda lt_bottom
        sta lt_prev_bottom
        rts


lt_draw_line:
        lda #STATION_COLOR
        sta line_col
        jmp draw_line


;---------------------------------------------------------------------------------------
; ovlfx_player_death_sequence - upstream-shaped DEATH flow.
;---------------------------------------------------------------------------------------
ovlfx_player_death_sequence:
        jsr engine_stop
        lda #3
        jsr audio_play

        lda #VIEW_DEATH
        sta qq11
        lda #0
        sta qq12
        sta cb_current_view
        sta hyp_countdown

        lda #0
        sta cb_visible_page
        sta cb_draw_page
        lda #`CHAR_DATA
        sta bitmap_draw_bank
        jsr init_bitmap
        lda #0
        jsr clear_bitmap

        DRAWSTR death_game_over_text, 12, 15, $01
        jsr death_setup_scene
        lda #DEATH_ANIM_FRAMES
        sta death_timer

_pds_loop:
        jsr mveit_advance
        lda #0
        jsr clear_bitmap
        jsr death_set_full_clip
        jsr update_and_plot_stars

        ldx #0
_pds_render_loop:
        lda FRIN,x
        beq _pds_render_done
        stx ac_xsav
        lda #$01
        sta cb_color
        jsr render_one_ship
        ldx ac_xsav
        inx
        bra _pds_render_loop
_pds_render_done:
        jsr audio_update_frame
        jsr wait_vblank
        dec death_timer
        bne _pds_loop

        lda #0
        sta $D610
        sta $D610
        sta $D610
_pds_wait_key:
        jsr audio_update_frame
        jsr wait_vblank
        lda $D610
        beq _pds_wait_key
        lda #0
        sta $D610
        sta plot_clip_enabled
        sta qq12
        lda #GAME_EXIT_TITLE
        sta game_exit_reason
        rts


death_set_full_clip:
        lda #1
        sta plot_clip_enabled
        lda #0
        sta plot_clip_top
        lda #200
        sta plot_clip_bot
        lda #>320
        sta plot_clip_right_hi
        lda #<320
        sta plot_clip_right_lo
        rts


death_setup_scene:
        lda #0
        sta player_speed
        sta cb_roll_rate
        sta cb_pitch_rate
        sta cb_pitch_rate_hi
        sta cb_fire_cd
        sta cb_fire_flash
        sta planet_active
        sta sun_active
        sta station_active
        sta station_safe_zone
        sta station_hostile
        sta compass_target_is_station
        sta planet_occludes_stars
        sta enemy_kill_pending
        sta enemy_laser_rear_hit
        sta damage_border_flash
        sta flight_message_timer
        sta flight_message_visible
        sta missile_state
        sta ecm_timer
        sta mcnt
        lda #MISSILE_NO_TARGET
        sta missile_target_slot

        jsr clear_all_ship_slots

        ldx #0
_dss_loop:
        stx death_idx
        jsr death_setup_debris_slot
        ldx death_idx
        inx
        cpx #DEATH_DEBRIS_COUNT
        bcc _dss_loop

        lda #0
        sta FRIN+DEATH_DEBRIS_COUNT
        jsr init_stars
        rts


death_setup_debris_slot:
        stx death_idx

        lda death_debris_type,x
        sta death_type
        sta FRIN,x
        tay
        lda ship_type_blueprint_lo,y
        sta death_bp_lo
        lda ship_type_blueprint_hi,y
        sta death_bp_hi

        ldx death_idx
        lda ship_blueprint_lo,x
        sta cur_self_ptr
        lda ship_blueprint_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda death_bp_lo
        sta (cur_self_ptr),y
        iny
        lda death_bp_hi
        sta (cur_self_ptr),y

        ldx death_idx
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        ldy #0
        lda death_debris_x_lo,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_x_hi,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_x_sgn,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_y_lo,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_y_hi,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_y_sgn,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_z_lo,x
        sta (cur_pos_ptr),y
        iny
        lda death_debris_z_hi,x
        sta (cur_pos_ptr),y
        iny
        lda #0
        sta (cur_pos_ptr),y

        ldx death_idx
        lda ship_orient_lo,x
        sta cur_orient_ptr
        lda ship_orient_hi,x
        sta cur_orient_ptr+1
        lda death_debris_yaw,x
        jsr set_orientation_from_yaw

        ldx death_idx
        lda ship_speed_lo,x
        sta cur_self_ptr
        lda ship_speed_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda death_debris_speed,x
        sta (cur_self_ptr),y

        ldx death_idx
        lda ship_self_lo,x
        sta cur_self_ptr
        lda ship_self_hi,x
        sta cur_self_ptr+1
        ldy #0
        lda death_debris_alpha,x
        sta (cur_self_ptr),y
        iny
        lda death_debris_beta,x
        sta (cur_self_ptr),y

        ldx death_idx
        lda ship_pos_lo,x
        sta cur_pos_ptr
        lda ship_pos_hi,x
        sta cur_pos_ptr+1
        lda #0
        ldy #INWK_ACCEL
        sta (cur_pos_ptr),y
        ldy #INWK_EXPL
        sta (cur_pos_ptr),y
        ldy #INWK_AI
        sta (cur_pos_ptr),y
        ldy #INWK_HEAP_LO
        sta (cur_pos_ptr),y
        ldy #INWK_HEAP_HI
        sta (cur_pos_ptr),y
        ldy #INWK_NEWB
        sta (cur_pos_ptr),y
        lda #1
        ldy #INWK_ENERGY
        sta (cur_pos_ptr),y

        ldx death_idx
        lda #0
        sta ship_death_timer,x
        sta ship_energy_max,x
        sta ship_laser_power,x
        jsr clear_ship_scan_cache
        rts


death_debris_type:    .byte SHIP_TYPE_CARGO, SHIP_TYPE_ALLOY, SHIP_TYPE_CARGO, SHIP_TYPE_ALLOY, SHIP_TYPE_CARGO
death_debris_x_lo:    .byte <56, <38, <18, <44, <24
death_debris_x_hi:    .byte >56, >38, >18, >44, >24
death_debris_x_sgn:   .byte $80, $00, $00, $80, $00
death_debris_y_lo:    .byte <28, <46, <12, <36, <58
death_debris_y_hi:    .byte >28, >46, >12, >36, >58
death_debris_y_sgn:   .byte $80, $00, $80, $00, $80
death_debris_z_lo:    .byte <520, <650, <780, <900, <1040
death_debris_z_hi:    .byte >520, >650, >780, >900, >1040
death_debris_yaw:     .byte 0, 48, 96, 176, 224
death_debris_speed:   .byte 6, 6, 6, 6, 6
death_debris_alpha:   .byte $8b, $09, $86, $0d, $88
death_debris_beta:    .byte $05, $84, $07, $82, $04
