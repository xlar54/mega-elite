;=======================================================================================
; Galactic Chart (key 4)
;
; First visible chart pass, following upstream TT22's shape:
;   - full-screen yellow border
;   - title band "GALACTIC CHART   1"
;   - 256 generated systems plotted from the galaxy seed
;   - current-system crosshairs + fuel range circle
;   - selected-system crosshairs from TT111-style cursor nearest lookup
;
; Cursor movement, labels, distance key, and local-chart zoom land in later
; slices. This pass is intentionally static but generated.
;=======================================================================================

GAL_CHART_LEFT       = 18
GAL_CHART_RIGHT      = 301
GAL_CHART_TOP        = 11
GAL_CHART_BOTTOM     = 188
GAL_CHART_HEADER_Y   = 31
GAL_CHART_PLOT_TOP   = GAL_CHART_HEADER_Y + 1
GAL_CHART_PLOT_BOT   = GAL_CHART_PLOT_TOP + 128
GAL_CHART_X_OFFSET   = GAL_CHART_LEFT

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
        jmp gal_chart_draw_cross

draw_chart_distance:
        jsr galaxy_select_hyperspace_nearest_cursor

        DRAWSTR hyperspace_system_name, 20, 3, $01
        DRAWSTR gal_chart_distance_label, 21, 3, $01

        lda hyperspace_distance_lo
        sta market_tenths_lo
        lda hyperspace_distance_hi
        sta market_tenths_hi
        lda #21
        sta market_price_row
        lda #13
        sta market_price_col
        jsr market_draw_tenths

        DRAWSTR status_light_years_suffix, 21, 19, $01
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
        lda #0
        sta circ_grad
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
        lda #$01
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
        lda #$01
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

gal_chart_title:       .text "GALACTIC CHART   1", $00
gal_chart_distance_label:.text "Distance:", $00

gal_chart_counter:     .byte 0
gal_chart_cx:          .word 0
gal_chart_cy:          .byte 0
gal_chart_cross_size:  .byte 0
gal_chart_radius:      .byte 0
