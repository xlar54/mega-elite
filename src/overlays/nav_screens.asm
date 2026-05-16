;=======================================================================================
; OVLNAV screens: Galactic Chart, Short Range Chart, System Data, Chart Distance.
;
; Keys 4, 5, 6 plus the D distance display on the chart. The galactic chart
; renders the full 256-system map; the local chart zooms on the current
; system's fuel circle; system data formats the hyperspace-target dossier.
; All four routines share draw_docked_frame / draw_docked_box and the u16
; decimal helper from dock_helpers.asm.
;=======================================================================================


GAL_CHART_LEFT       = 18
GAL_CHART_RIGHT      = 301
GAL_CHART_TOP        = 11
GAL_CHART_BOTTOM     = 188
GAL_CHART_HEADER_Y   = 31
GAL_CHART_PLOT_TOP   = GAL_CHART_HEADER_Y + 1
GAL_CHART_PLOT_BOT   = GAL_CHART_PLOT_TOP + 128
GAL_CHART_X_OFFSET   = GAL_CHART_LEFT
GAL_CHART_INFO_NAME_ROW = 21
GAL_CHART_INFO_DIST_ROW = 22

LOCAL_CHART_CX = 104
LOCAL_CHART_CY = 102                    ; keep 7.0LY circle under our title divider
LOCAL_CHART_LABEL_TOP_ROW = 4
LOCAL_CHART_LABEL_BOTTOM_ROW = 21
LOCAL_CHART_SYSTEM_X_RANGE = 20
LOCAL_CHART_SYSTEM_Y_RANGE = 38
LOCAL_CHART_CURSOR_X_POS = 38
LOCAL_CHART_CURSOR_X_NEG = 230
LOCAL_CHART_CURSOR_Y_POS = 38
LOCAL_CHART_CURSOR_Y_NEG = 220

;---------------------------------------------------------------------------------------
; Key 4: Galactic Chart
;---------------------------------------------------------------------------------------
draw_galactic_chart:
        lda #0
        sta cb_visible_page
        sta cb_draw_page
        lda #`CHAR_DATA
        sta bitmap_draw_bank
        jsr init_bitmap
        lda #0
        jsr clear_bitmap

        DD_HLINE GAL_CHART_LEFT, GAL_CHART_RIGHT, GAL_CHART_TOP, DASH_FRAME_COL
        DD_HLINE GAL_CHART_LEFT, GAL_CHART_RIGHT, GAL_CHART_BOTTOM, DASH_FRAME_COL
        DD_VLINE GAL_CHART_LEFT, GAL_CHART_TOP, GAL_CHART_BOTTOM, DASH_FRAME_COL
        DD_VLINE GAL_CHART_RIGHT, GAL_CHART_TOP, GAL_CHART_BOTTOM, DASH_FRAME_COL

        DD_HLINE GAL_CHART_LEFT, GAL_CHART_RIGHT, GAL_CHART_HEADER_Y, $01
        DD_HLINE GAL_CHART_LEFT, GAL_CHART_RIGHT, GAL_CHART_PLOT_BOT, $01

        DRAWSTR gal_chart_title, 2, 9, $01

        jsr galaxy_select_hyperspace_nearest_cursor
        jsr gal_chart_draw_systems
        jsr gal_chart_draw_current
        jsr gal_chart_draw_selected
        rts

gal_chart_draw_systems:
        jsr galaxy_copy_seed0_to_selected
        lda #0
        sta gal_chart_counter

_gcds_loop:
        lda gal_selected_seed+3          ; x = s1_hi
        clc
        adc #GAL_CHART_X_OFFSET
        sta plot_x
        lda #0
        adc #0
        sta plot_x+1

        lda gal_selected_seed+1          ; y = plot top + s0_hi/2
        lsr a
        clc
        adc #GAL_CHART_PLOT_TOP
        sta plot_y

        jsr gal_chart_plot_star

        jsr galaxy_twist4_selected
        inc gal_chart_counter
        bne _gcds_loop
        rts

gal_chart_plot_star:
        lda #$01
        sta plot_col
        jsr plot_pixel

        ; Most systems in the original appear as short horizontal dashes.
        ; Use stable seed bits to leave some as single pixels.
        lda gal_selected_seed+4
        and #%01010000
        cmp #%01010000
        beq _gcps_done

        inc plot_x
        bne +
        inc plot_x+1
+
        jsr plot_pixel
_gcps_done:
        rts

gal_chart_draw_current:
        lda current_system_x
        jsr gal_chart_coord_x_to_line
        sta gal_chart_cx
        stx gal_chart_cx+1

        lda current_system_y
        jsr gal_chart_coord_y_to_screen
        sta gal_chart_cy

        lda commander_fuel_tenths
        lsr a
        lsr a
        sta gal_chart_radius
        jsr gal_chart_draw_fuel_circle

        lda #7
        sta gal_chart_cross_size
        lda #$03                       ; current-system cross: cyan
        sta gal_chart_cross_col
        jmp gal_chart_draw_cross

gal_chart_draw_selected:
        lda chart_cursor_x
        jsr gal_chart_coord_x_to_line
        sta gal_chart_cx
        stx gal_chart_cx+1

        lda chart_cursor_y
        jsr gal_chart_coord_y_to_screen
        sta gal_chart_cy

        lda #4
        sta gal_chart_cross_size
        lda #DASH_FRAME_COL            ; selected-system cross: yellow
        sta gal_chart_cross_col
        jmp gal_chart_draw_cross

;---------------------------------------------------------------------------------------
; Chart distance (D key while on galactic chart): cursor-system + distance line.
;---------------------------------------------------------------------------------------
draw_chart_distance:
        jsr galaxy_select_hyperspace_nearest_cursor

        DRAWSTR hyperspace_system_name, GAL_CHART_INFO_NAME_ROW, 3, $01
        DRAWSTR gal_chart_distance_label, GAL_CHART_INFO_DIST_ROW, 3, $01
        DRAWSTR gal_chart_distance_field_blank, GAL_CHART_INFO_DIST_ROW, 12, $01

        lda hyperspace_distance_lo
        sta gal_chart_tenths_lo
        lda hyperspace_distance_hi
        sta gal_chart_tenths_hi
        lda #GAL_CHART_INFO_DIST_ROW
        sta gal_chart_price_row
        lda #13
        sta gal_chart_price_col
        jsr gal_chart_draw_tenths

        DRAWSTR status_light_years_suffix, GAL_CHART_INFO_DIST_ROW, 19, $01
        rts

gal_chart_draw_fuel_circle:
        lda gal_chart_cx
        sta circ_cx
        lda gal_chart_cx+1
        sta circ_cx+1
        lda gal_chart_cy
        sta circ_cy
        lda gal_chart_radius
        sta circ_r
        lda #$01
        sta circ_col
        clc
        jmp draw_circle

gal_chart_draw_cross:
        ; horizontal stroke
        sec
        lda gal_chart_cx
        sbc gal_chart_cross_size
        sta line_x0
        lda gal_chart_cx+1
        sbc #0
        sta line_x0+1

        clc
        lda gal_chart_cx
        adc gal_chart_cross_size
        sta line_x1
        lda gal_chart_cx+1
        adc #0
        sta line_x1+1

        lda gal_chart_cy
        sta line_y0
        sta line_y1
        lda gal_chart_cross_col
        sta line_col
        jsr draw_line

        ; vertical stroke
        lda gal_chart_cx
        sta line_x0
        sta line_x1
        lda gal_chart_cx+1
        sta line_x0+1
        sta line_x1+1

        sec
        lda gal_chart_cy
        sbc gal_chart_cross_size
        sta line_y0

        clc
        lda gal_chart_cy
        adc gal_chart_cross_size
        cmp #GAL_CHART_PLOT_BOT
        bcc +
        lda #GAL_CHART_PLOT_BOT - 1
+
        sta line_y1
        lda gal_chart_cross_col
        sta line_col
        jmp draw_line

gal_chart_coord_x_to_line:
        clc
        adc #GAL_CHART_X_OFFSET
        tax
        lda #0
        adc #0
        pha
        txa
        plx
        rts

gal_chart_coord_y_to_screen:
        lsr a
        clc
        adc #GAL_CHART_PLOT_TOP
        rts

gal_chart_draw_tenths:
        lda #0
        sta gal_chart_integer_lo
        sta gal_chart_integer_hi

_gcdt_div_loop:
        lda gal_chart_tenths_lo
        sec
        sbc #10
        sta gal_chart_tenths_tmp_lo
        lda gal_chart_tenths_hi
        sbc #0
        bcc _gcdt_have_digits
        sta gal_chart_tenths_hi
        lda gal_chart_tenths_tmp_lo
        sta gal_chart_tenths_lo
        inc gal_chart_integer_lo
        bne _gcdt_div_loop
        inc gal_chart_integer_hi
        jmp _gcdt_div_loop

_gcdt_have_digits:
        lda gal_chart_integer_lo
        sta data_u16_value_lo
        lda gal_chart_integer_hi
        sta data_u16_value_hi
        lda gal_chart_price_row
        sta data_u16_row
        lda gal_chart_price_col
        sta data_u16_col
        jsr data_draw_u16_decimal

        lda #'.'
        ldx gal_chart_price_row
        ldy data_u16_col
        ldz #$01
        jsr draw_petscii
        inc data_u16_col

        lda gal_chart_tenths_lo
        clc
        adc #'0'
        ldx gal_chart_price_row
        ldy data_u16_col
        ldz #$01
        jmp draw_petscii

;---------------------------------------------------------------------------------------
; Key 5: Short Range Chart
;---------------------------------------------------------------------------------------
draw_local_chart:
        jsr draw_docked_frame
        DRAWSTR local_chart_title, 2, 8, $01

        ; TT126 uses (104,90) with the original row-19 title divider. Our
        ; docked frame's divider is lower, so bias Y by the same amount to
        ; keep a full 7.0LY circle below the title bar.
        lda #LOCAL_CHART_CX
        sta gal_chart_cx
        lda #0
        sta gal_chart_cx+1
        lda #LOCAL_CHART_CY
        sta gal_chart_cy
        lda commander_fuel_tenths
        sta gal_chart_radius
        jsr gal_chart_draw_fuel_circle

        lda #16
        sta gal_chart_cross_size
        lda #$03                       ; current-system cross on local chart: cyan
        sta gal_chart_cross_col
        jsr gal_chart_draw_cross

        jsr local_chart_draw_systems
        jsr local_chart_draw_cursor
        rts

local_chart_draw_cursor:
        ; Upstream TT105: draw the selected-system crosshair only when its
        ; galactic QQ9/QQ10 position is inside the local chart window. Do not
        ; clamp it to screen margins; outside the local window it is invisible.
        lda chart_cursor_x
        sec
        sbc current_system_x
        cmp #LOCAL_CHART_CURSOR_X_POS
        bcc _lcd_x_visible
        cmp #LOCAL_CHART_CURSOR_X_NEG
        bcc _lcd_hidden
_lcd_x_visible:
        asl a
        asl a
        clc
        adc #LOCAL_CHART_CX
        sta gal_chart_cx
        lda #0
        sta gal_chart_cx+1

        lda chart_cursor_y
        sec
        sbc current_system_y
        cmp #LOCAL_CHART_CURSOR_Y_POS
        bcc _lcd_y_visible
        cmp #LOCAL_CHART_CURSOR_Y_NEG
        bcc _lcd_hidden
_lcd_y_visible:
        asl a
        clc
        adc #LOCAL_CHART_CY
        sta gal_chart_cy

        lda #8
        sta gal_chart_cross_size
        lda #DASH_FRAME_COL            ; selected-system cross on local chart: yellow
        sta gal_chart_cross_col
        jmp local_chart_draw_cross
_lcd_hidden:
        rts

local_chart_draw_systems:
        lda #0
        ldx #24
_lcds_clear_rows:
        sta local_label_rows,x
        dex
        bpl _lcds_clear_rows

        jsr galaxy_copy_seed0_to_selected
        lda #0
        sta local_chart_counter

_lcds_loop:
        jsr local_chart_consider_system
        jsr galaxy_twist4_selected
        inc local_chart_counter
        bne _lcds_loop
        rts

local_chart_consider_system:
        lda gal_selected_seed+3
        sec
        sbc current_system_x
        sta local_dx
        bcs _lccs_x_abs_ready
        eor #$FF
        clc
        adc #1
_lccs_x_abs_ready:
        cmp #LOCAL_CHART_SYSTEM_X_RANGE
        bcs _lccs_done

        lda gal_selected_seed+1
        sec
        sbc current_system_y
        sta local_dy
        bcs _lccs_y_abs_ready
        eor #$FF
        clc
        adc #1
_lccs_y_abs_ready:
        cmp #LOCAL_CHART_SYSTEM_Y_RANGE
        bcs _lccs_done

        ; Screen position: x = 104 + signed_dx*4, y = 102 + signed_dy*2.
        lda local_dx
        asl a
        asl a
        clc
        adc #LOCAL_CHART_CX
        sta local_screen_x

        lda local_dy
        asl a
        clc
        adc #LOCAL_CHART_CY
        sta local_screen_y

        jsr local_chart_maybe_label
        bcs _lccs_done
        jmp local_chart_draw_body
_lccs_done:
        rts

local_chart_draw_body:
        lda local_screen_x
        sta circ_cx
        lda #0
        sta circ_cx+1
        lda local_screen_y
        sta circ_cy

        ; Upstream TT23 derives a small body radius from seed bits and carry,
        ; giving visible filled circles of roughly 2-4 pixels. Use two stable
        ; seed bits and clamp the high case to 4.
        lda gal_selected_seed+5
        and #3
        clc
        adc #2
        cmp #5
        bcc +
        lda #4
+
        sta circ_r
        lda #$01
        sta circ_col
        sec
        jmp draw_circle

local_chart_maybe_label:
        ; TT23 label placement: try the system's own text row, then the row
        ; below, then the row above. Our title divider maps the upstream row-3
        ; cutoff to row 4, so labels stay below the title bar. If there is no
        ; free row, we still plot the system body without a label.
        lda local_screen_y
        lsr a
        lsr a
        lsr a
        tay

        sty local_label_row
        lda local_label_rows,y
        beq _lcml_use_row

        iny
        lda local_label_rows,y
        beq _lcml_use_row

        ldy local_label_row
        dey
        lda local_label_rows,y
        bne _lcml_no_label

_lcml_use_row:
        cpy #LOCAL_CHART_LABEL_TOP_ROW
        bcc _lcml_skip_system
        cpy #LOCAL_CHART_LABEL_BOTTOM_ROW
        bcs _lcml_skip_system

        lda #$FF
        sta local_label_rows,y
        sty local_label_row

        lda #<local_chart_name_buf
        sta GAL_NAME_ZP
        lda #>local_chart_name_buf
        sta GAL_NAME_ZP+1
        jsr galaxy_build_selected_name

        lda local_screen_x
        lsr a
        lsr a
        lsr a
        clc
        adc #1
        sta str_col
        lda local_label_row
        sta str_row
        lda #<local_chart_name_buf
        sta str_ptr
        lda #>local_chart_name_buf
        sta str_ptr+1
        lda #$01
        sta str_color
        jsr draw_petscii_string

_lcml_no_label:
        clc
        rts

_lcml_skip_system:
        sec
        rts

local_chart_draw_cross:
        ; TT15 on the Short-range Chart uses zero indent and does not clamp to
        ; the long-chart bottom line, so the cursor can reach the full local
        ; chart window.
        sec
        lda gal_chart_cx
        sbc gal_chart_cross_size
        sta line_x0
        lda gal_chart_cx+1
        sbc #0
        sta line_x0+1

        clc
        lda gal_chart_cx
        adc gal_chart_cross_size
        sta line_x1
        lda gal_chart_cx+1
        adc #0
        sta line_x1+1

        lda gal_chart_cy
        sta line_y0
        sta line_y1
        lda gal_chart_cross_col
        sta line_col
        jsr draw_line

        lda gal_chart_cx
        sta line_x0
        sta line_x1
        lda gal_chart_cx+1
        sta line_x0+1
        sta line_x1+1

        sec
        lda gal_chart_cy
        sbc gal_chart_cross_size
        bcs +
        lda #0
+
        sta line_y0

        clc
        lda gal_chart_cy
        adc gal_chart_cross_size
        bcc +
        lda #199
+
        cmp #200
        bcc +
        lda #199
+
        sta line_y1
        lda gal_chart_cross_col
        sta line_col
        jmp draw_line

;---------------------------------------------------------------------------------------
; Key 6: System Data
;---------------------------------------------------------------------------------------
draw_system_data_screen:
        jsr galaxy_select_hyperspace_nearest_cursor
        jsr draw_docked_frame
        DRAWSTR data_title_prefix, 2, 11, $01
        DRAWSTR hyperspace_system_name, 2, 19, $01
        DRAWSTR data_economy_label,       5,  3, $01
        jsr draw_data_economy
        DRAWSTR data_government_label,    7,  3, $01
        jsr draw_data_government
        DRAWSTR data_tech_label,          9,  3, $01
        jsr draw_data_tech
        DRAWSTR data_population_label,   11,  3, $01
        jsr draw_data_population
        jsr draw_data_species
        DRAWSTR data_productivity_label, 15,  3, $01
        jsr draw_data_productivity
        DRAWSTR data_radius_label,       17,  3, $01
        jsr draw_data_radius
        jmp draw_data_description

draw_data_economy:
        ldx hyperspace_economy
        cpx #8
        bcc +
        ldx #0
+
        lda data_economy_lo,x
        sta str_ptr
        lda data_economy_hi,x
        sta str_ptr+1
        lda #5
        sta str_row
        lda #11
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

draw_data_government:
        ldx hyperspace_government
        cpx #8
        bcc +
        ldx #0
+
        lda data_government_lo,x
        sta str_ptr
        lda data_government_hi,x
        sta str_ptr+1
        lda #7
        sta str_row
        lda #14
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

draw_data_tech:
        lda hyperspace_tech_level
        clc
        adc #1                         ; Elite stores tech level as 0..14, displays 1..15.
        sta data_u16_value_lo
        lda #0
        sta data_u16_value_hi
        lda #9
        sta data_u16_row
        lda #15
        sta data_u16_col
        jmp data_draw_u16_decimal

draw_data_population:
        lda hyperspace_population
        ldx #0
_ddp_tens:
        cmp #10
        bcc _ddp_have_digits
        sec
        sbc #10
        inx
        jmp _ddp_tens
_ddp_have_digits:
        sta data_pop_remainder
        txa
        clc
        adc #'0'
        ldx #11
        ldy #14
        ldz #$01
        jsr draw_petscii

        lda #'.'
        ldx #11
        ldy #15
        ldz #$01
        jsr draw_petscii

        lda data_pop_remainder
        clc
        adc #'0'
        ldx #11
        ldy #16
        ldz #$01
        jsr draw_petscii

        DRAWSTR data_billion_suffix, 11, 18, $01
        rts

draw_data_species:
        lda hyperspace_system_seed+4
        bmi _dds_alien
        DRAWSTR data_species_human, 13, 3, $01
        rts
_dds_alien:
        lda hyperspace_system_seed+5
        lsr a
        lsr a
        and #7
        tax
        lda data_species_alien_lo,x
        sta str_ptr
        lda data_species_alien_hi,x
        sta str_ptr+1
        lda #13
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string

draw_data_productivity:
        lda hyperspace_productivity_lo
        sta data_u16_value_lo
        lda hyperspace_productivity_hi
        sta data_u16_value_hi
        lda #15
        sta data_u16_row
        lda #24
        sta data_u16_col
        jsr data_draw_u16_decimal
        lda #<data_m_cr_suffix
        ldx #>data_m_cr_suffix
        jmp data_draw_suffix_at_cursor

draw_data_radius:
        lda hyperspace_radius_lo
        sta data_u16_value_lo
        lda hyperspace_radius_hi
        sta data_u16_value_hi
        lda #17
        sta data_u16_row
        lda #20
        sta data_u16_col
        jsr data_draw_u16_decimal
        lda #<data_km_suffix
        ldx #>data_km_suffix
        jmp data_draw_suffix_at_cursor

draw_data_description:
        lda hyperspace_system_index
        cmp #7                          ; Lave keeps its familiar canonical text.
        bne _ddd_generated
        DRAWSTR data_desc_1, 19, 3, $01
        DRAWSTR data_desc_2, 20, 3, $01
        DRAWSTR data_desc_3, 21, 3, $01
        rts

_ddd_generated:
        DRAWSTR data_desc_generic_1, 19, 3, $01

        lda hyperspace_system_seed+1
        eor hyperspace_system_seed+3
        and #7
        tax
        lda data_desc_feature_lo,x
        sta str_ptr
        lda data_desc_feature_hi,x
        sta str_ptr+1
        lda #20
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string

        lda hyperspace_system_seed+2
        eor hyperspace_system_seed+5
        and #7
        tax
        lda data_desc_tail_lo,x
        sta str_ptr
        lda data_desc_tail_hi,x
        sta str_ptr+1
        lda #21
        sta str_row
        lda #3
        sta str_col
        lda #$01
        sta str_color
        jsr draw_petscii_string
        rts

data_draw_suffix_at_cursor:
        sta str_ptr
        stx str_ptr+1
        lda data_u16_row
        sta str_row
        lda data_u16_col
        sta str_col
        lda #$01
        sta str_color
        jmp draw_petscii_string



;---------------------------------------------------------------------------------------
; NAV state (galactic chart + local chart + system data).
;---------------------------------------------------------------------------------------
gal_chart_counter:     .byte 0
gal_chart_cx:          .word 0
gal_chart_cy:          .byte 0
gal_chart_cross_size:  .byte 0
gal_chart_cross_col:   .byte $01
gal_chart_radius:      .byte 0
gal_chart_tenths_lo:   .byte 0
gal_chart_tenths_hi:   .byte 0
gal_chart_tenths_tmp_lo:.byte 0
gal_chart_integer_lo:  .byte 0
gal_chart_integer_hi:  .byte 0
gal_chart_price_row:   .byte 0
gal_chart_price_col:   .byte 0

local_chart_name_buf: .fill SYSTEM_NAME_BYTES, 0
local_label_rows: .fill 25, 0
local_chart_counter:.byte 0
local_dx:          .byte 0
local_dy:          .byte 0
local_screen_x:    .byte 0
local_screen_y:    .byte 0
local_label_row:   .byte 0

data_pop_remainder:  .byte 0

data_economy_lo:   .byte <data_ec_0, <data_ec_1, <data_ec_2, <data_ec_3
                   .byte <data_ec_4, <data_ec_5, <data_ec_6, <data_ec_7
data_economy_hi:   .byte >data_ec_0, >data_ec_1, >data_ec_2, >data_ec_3
                   .byte >data_ec_4, >data_ec_5, >data_ec_6, >data_ec_7
data_government_lo:.byte <data_gov_0, <data_gov_1, <data_gov_2, <data_gov_3
                   .byte <data_gov_4, <data_gov_5, <data_gov_6, <data_gov_7
data_government_hi:.byte >data_gov_0, >data_gov_1, >data_gov_2, >data_gov_3
                   .byte >data_gov_4, >data_gov_5, >data_gov_6, >data_gov_7
data_species_alien_lo:
                   .byte <data_species_alien_0, <data_species_alien_1
                   .byte <data_species_alien_2, <data_species_alien_3
                   .byte <data_species_alien_4, <data_species_alien_5
                   .byte <data_species_alien_6, <data_species_alien_7
data_species_alien_hi:
                   .byte >data_species_alien_0, >data_species_alien_1
                   .byte >data_species_alien_2, >data_species_alien_3
                   .byte >data_species_alien_4, >data_species_alien_5
                   .byte >data_species_alien_6, >data_species_alien_7
data_desc_feature_lo:
                   .byte <data_desc_feature_0, <data_desc_feature_1
                   .byte <data_desc_feature_2, <data_desc_feature_3
                   .byte <data_desc_feature_4, <data_desc_feature_5
                   .byte <data_desc_feature_6, <data_desc_feature_7
data_desc_feature_hi:
                   .byte >data_desc_feature_0, >data_desc_feature_1
                   .byte >data_desc_feature_2, >data_desc_feature_3
                   .byte >data_desc_feature_4, >data_desc_feature_5
                   .byte >data_desc_feature_6, >data_desc_feature_7
data_desc_tail_lo:
                   .byte <data_desc_tail_0, <data_desc_tail_1
                   .byte <data_desc_tail_2, <data_desc_tail_3
                   .byte <data_desc_tail_4, <data_desc_tail_5
                   .byte <data_desc_tail_6, <data_desc_tail_7
data_desc_tail_hi:
                   .byte >data_desc_tail_0, >data_desc_tail_1
                   .byte >data_desc_tail_2, >data_desc_tail_3
                   .byte >data_desc_tail_4, >data_desc_tail_5
                   .byte >data_desc_tail_6, >data_desc_tail_7
