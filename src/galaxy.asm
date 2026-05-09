;=======================================================================================
; Galaxy seed / system generation
;
; Upstream Elite does not store a 256-system table. It stores a 6-byte galaxy
; seed (QQ21), copies it to a working selected-system seed (QQ15), then twists
; that seed four times per system (TT20 -> TT54). System data and names are
; derived from the selected seed on demand.
;
; This file ports the first reusable slice of that model:
;   - galaxy 0's original seed
;   - TT54/TT20-style seed twisting
;   - cpl-style system-name generation into local buffers
;   - TT24-style economy/government/tech/population/productivity basics
;
; The chart and hyperspace screens can now build on the same routines instead
; of using screen literals.
;=======================================================================================

GAL_NAME_ZP = $FA                         ; 2-byte zero-page pointer, shared with text
GAL_CURSOR_STEP_X = 4
GAL_CURSOR_STEP_Y = 8

galaxy_init_defaults:
        jsr galaxy_generate_current_system
        lda current_system_x
        sta chart_cursor_x
        lda current_system_y
        sta chart_cursor_y
        jmp galaxy_select_hyperspace_nearest_cursor

;---------------------------------------------------------------------------------------
; Chart cursor movement (QQ9/QQ10 equivalent)
; Cursor coordinates are galaxy-space bytes. The galactic chart plots X at 1:1
; and Y at /2, so the Y step is twice the X step for roughly square on-screen
; cursor movement.
;---------------------------------------------------------------------------------------
galaxy_cursor_left:
        sec
        lda chart_cursor_x
        sbc #GAL_CURSOR_STEP_X
        bcs _gcl_store
        lda #0
_gcl_store:
        sta chart_cursor_x
        jmp galaxy_select_hyperspace_nearest_cursor

galaxy_cursor_right:
        clc
        lda chart_cursor_x
        adc #GAL_CURSOR_STEP_X
        bcc _gcr_store
        lda #$FF
_gcr_store:
        sta chart_cursor_x
        jmp galaxy_select_hyperspace_nearest_cursor

galaxy_cursor_up:
        sec
        lda chart_cursor_y
        sbc #GAL_CURSOR_STEP_Y
        bcs _gcu_store
        lda #0
_gcu_store:
        sta chart_cursor_y
        jmp galaxy_select_hyperspace_nearest_cursor

galaxy_cursor_down:
        clc
        lda chart_cursor_y
        adc #GAL_CURSOR_STEP_Y
        bcc _gcd_store
        lda #$FF
_gcd_store:
        sta chart_cursor_y
        jmp galaxy_select_hyperspace_nearest_cursor

galaxy_cursor_recall_current:
        lda current_system_x
        sta chart_cursor_x
        lda current_system_y
        sta chart_cursor_y
        jmp galaxy_select_hyperspace_nearest_cursor

;---------------------------------------------------------------------------------------
; galaxy_generate_current_system / galaxy_generate_hyperspace_system
; Generate the system record named by current_system_index / hyperspace_system_index.
;---------------------------------------------------------------------------------------
galaxy_generate_current_system:
        lda current_system_index
        jsr galaxy_select_system_by_index
        jsr galaxy_copy_selected_seed_to_current

        lda gal_selected_x
        sta current_system_x
        lda gal_selected_y
        sta current_system_y

        lda gal_selected_economy
        sta current_economy
        lda gal_selected_government
        sta current_government
        lda gal_selected_tech_level
        sta current_tech_level
        lda gal_selected_population
        sta current_population
        lda gal_selected_productivity_lo
        sta current_productivity_lo
        lda gal_selected_productivity_hi
        sta current_productivity_hi
        lda gal_selected_radius_lo
        sta current_radius_lo
        lda gal_selected_radius_hi
        sta current_radius_hi

        lda #<current_system_name
        sta GAL_NAME_ZP
        lda #>current_system_name
        sta GAL_NAME_ZP+1
        jmp galaxy_build_selected_name

galaxy_generate_hyperspace_system:
        lda hyperspace_system_index
        jsr galaxy_select_system_by_index
        jsr galaxy_copy_selected_seed_to_hyperspace

        lda gal_selected_x
        sta hyperspace_system_x
        lda gal_selected_y
        sta hyperspace_system_y

        lda gal_selected_economy
        sta hyperspace_economy
        lda gal_selected_government
        sta hyperspace_government
        lda gal_selected_tech_level
        sta hyperspace_tech_level
        lda gal_selected_population
        sta hyperspace_population
        lda gal_selected_productivity_lo
        sta hyperspace_productivity_lo
        lda gal_selected_productivity_hi
        sta hyperspace_productivity_hi
        lda gal_selected_radius_lo
        sta hyperspace_radius_lo
        lda gal_selected_radius_hi
        sta hyperspace_radius_hi

        lda #<hyperspace_system_name
        sta GAL_NAME_ZP
        lda #>hyperspace_system_name
        sta GAL_NAME_ZP+1
        jmp galaxy_build_selected_name

;---------------------------------------------------------------------------------------
; galaxy_select_hyperspace_nearest_cursor
; TT111-shaped selection step. Given chart_cursor_x/y (QQ9/QQ10 equivalent),
; find the nearest generated system, copy it into the hyperspace/selected state,
; regenerate the name/data, and compute current->selected distance in QQ8-style
; units (distance * 4).
;---------------------------------------------------------------------------------------
galaxy_select_hyperspace_nearest_cursor:
        jsr galaxy_find_nearest_to_cursor

        lda gal_nearest_index
        sta hyperspace_system_index
        jsr galaxy_copy_selected_seed_to_hyperspace

        lda gal_selected_x
        sta hyperspace_system_x
        lda gal_selected_y
        sta hyperspace_system_y

        lda gal_selected_economy
        sta hyperspace_economy
        lda gal_selected_government
        sta hyperspace_government
        lda gal_selected_tech_level
        sta hyperspace_tech_level
        lda gal_selected_population
        sta hyperspace_population
        lda gal_selected_productivity_lo
        sta hyperspace_productivity_lo
        lda gal_selected_productivity_hi
        sta hyperspace_productivity_hi
        lda gal_selected_radius_lo
        sta hyperspace_radius_lo
        lda gal_selected_radius_hi
        sta hyperspace_radius_hi

        jsr galaxy_compute_hyperspace_distance

        lda #<hyperspace_system_name
        sta GAL_NAME_ZP
        lda #>hyperspace_system_name
        sta GAL_NAME_ZP+1
        jmp galaxy_build_selected_name

galaxy_copy_selected_seed_to_current:
        ldx #5
_gcstc_loop:
        lda gal_selected_seed,x
        sta current_system_seed,x
        dex
        bpl _gcstc_loop
        rts

galaxy_copy_selected_seed_to_hyperspace:
        ldx #5
_gcsth_loop:
        lda gal_selected_seed,x
        sta hyperspace_system_seed,x
        dex
        bpl _gcsth_loop
        rts

;---------------------------------------------------------------------------------------
; galaxy_commit_hyperspace_system
; Make the currently selected hyperspace target the present system. This is the
; first-pass equivalent of upstream hyp1+3 / TT111's seed commit: copy the
; already-generated target record into the current-system fields, then callers
; can recall the cursor to the new current position and recompute QQ8.
;---------------------------------------------------------------------------------------
galaxy_commit_hyperspace_system:
        lda hyperspace_system_index
        sta current_system_index
        lda hyperspace_system_x
        sta current_system_x
        lda hyperspace_system_y
        sta current_system_y

        lda hyperspace_economy
        sta current_economy
        lda hyperspace_government
        sta current_government
        lda hyperspace_tech_level
        sta current_tech_level
        lda hyperspace_population
        sta current_population
        lda hyperspace_productivity_lo
        sta current_productivity_lo
        lda hyperspace_productivity_hi
        sta current_productivity_hi
        lda hyperspace_radius_lo
        sta current_radius_lo
        lda hyperspace_radius_hi
        sta current_radius_hi

        ldx #5
_gchs_seed_loop:
        lda hyperspace_system_seed,x
        sta current_system_seed,x
        dex
        bpl _gchs_seed_loop

        ldx #SYSTEM_NAME_BYTES-1
_gchs_name_loop:
        lda hyperspace_system_name,x
        sta current_system_name,x
        dex
        bpl _gchs_name_loop
        rts

;---------------------------------------------------------------------------------------
; galaxy_select_system_by_index
; Input : A = system index in the current galaxy (0..255)
; Output: gal_selected_seed = seed for that system; gal_selected_* fields updated.
;---------------------------------------------------------------------------------------
galaxy_select_system_by_index:
        sta gal_index_counter
        jsr galaxy_copy_seed0_to_selected

        lda gal_index_counter
        beq _gss_fields
_gss_loop:
        jsr galaxy_twist4_selected
        dec gal_index_counter
        bne _gss_loop

_gss_fields:
        jmp galaxy_compute_selected_fields

;---------------------------------------------------------------------------------------
; galaxy_find_nearest_to_cursor
; Port of the search half of upstream TT111. It scans all 256 generated systems
; and keeps the candidate with the smallest rough metric:
;   |system_x - cursor_x| / 2 + |system_y - cursor_y| / 2
; Output: gal_selected_seed/fields = nearest system, gal_nearest_index = index.
;---------------------------------------------------------------------------------------
galaxy_find_nearest_to_cursor:
        jsr galaxy_copy_seed0_to_selected

        lda #$7F
        sta gal_nearest_metric
        lda #0
        sta gal_scan_index

_gfn_loop:
        lda gal_selected_seed+3          ; x = s1_hi
        sec
        sbc chart_cursor_x
        bcs _gfn_x_abs
        eor #$FF
        adc #1
_gfn_x_abs:
        lsr a
        sta gal_dx_half

        lda gal_selected_seed+1          ; y = s0_hi
        sec
        sbc chart_cursor_y
        bcs _gfn_y_abs
        eor #$FF
        adc #1
_gfn_y_abs:
        lsr a
        clc
        adc gal_dx_half

        cmp gal_nearest_metric
        bcs _gfn_next

        sta gal_nearest_metric
        lda gal_scan_index
        sta gal_nearest_index

        ldx #5
_gfn_copy_best:
        lda gal_selected_seed,x
        sta gal_nearest_seed,x
        dex
        bpl _gfn_copy_best

_gfn_next:
        jsr galaxy_twist4_selected
        inc gal_scan_index
        bne _gfn_loop

        ldx #5
_gfn_restore_best:
        lda gal_nearest_seed,x
        sta gal_selected_seed,x
        dex
        bpl _gfn_restore_best

        jmp galaxy_compute_selected_fields

galaxy_copy_seed0_to_selected:
        ldx #5
_gcs_loop:
        lda galaxy_seed0,x
        sta gal_selected_seed,x
        dex
        bpl _gcs_loop
        rts

; TT20: four twists, i.e. advance from one system to the next.
galaxy_twist4_selected:
        jsr galaxy_twist_selected
        jsr galaxy_twist_selected
        jsr galaxy_twist_selected
        jmp galaxy_twist_selected

; TT54 on gal_selected_seed:
;   s0' = s1, s1' = s2, s2' = s0 + s1 + s2
galaxy_twist_selected:
        lda gal_selected_seed
        clc
        adc gal_selected_seed+2
        tax

        lda gal_selected_seed+1
        adc gal_selected_seed+3
        tay

        lda gal_selected_seed+2
        sta gal_selected_seed
        lda gal_selected_seed+3
        sta gal_selected_seed+1

        lda gal_selected_seed+4
        sta gal_selected_seed+2
        lda gal_selected_seed+5
        sta gal_selected_seed+3

        clc
        txa
        adc gal_selected_seed+2
        sta gal_selected_seed+4

        tya
        adc gal_selected_seed+3
        sta gal_selected_seed+5
        rts

;---------------------------------------------------------------------------------------
; galaxy_compute_selected_fields
; TT24-style system data from gal_selected_seed.
;---------------------------------------------------------------------------------------
galaxy_compute_selected_fields:
        lda gal_selected_seed+3          ; x = s1_hi
        sta gal_selected_x
        lda gal_selected_seed+1          ; y = s0_hi
        sta gal_selected_y

        lda gal_selected_seed+1
        and #%00000111
        sta gal_selected_economy

        lda gal_selected_seed+2
        lsr a
        lsr a
        lsr a
        and #%00000111
        sta gal_selected_government

        lsr a                            ; government 0/1 cannot be rich
        bne _gcf_tech
        lda gal_selected_economy
        ora #%00000010
        sta gal_selected_economy

_gcf_tech:
        lda gal_selected_economy
        eor #%00000111
        clc
        sta gal_selected_tech_level

        lda gal_selected_seed+3
        and #%00000011
        adc gal_selected_tech_level
        sta gal_selected_tech_level

        lda gal_selected_government
        lsr a
        adc gal_selected_tech_level
        sta gal_selected_tech_level

        asl a
        asl a
        adc gal_selected_economy
        adc gal_selected_government
        adc #1
        sta gal_selected_population

        lda gal_selected_economy
        eor #%00000111
        clc
        adc #3
        sta em_P
        lda gal_selected_government
        clc
        adc #4
        sta em_Q
        jsr elite_multu                  ; em_P = (flipped economy + 3) * (gov + 4)

        lda gal_selected_population
        sta em_Q
        jsr elite_multu                  ; (A em_P) = previous * population
        sta gal_selected_productivity_hi
        lda em_P
        sta gal_selected_productivity_lo

        asl gal_selected_productivity_lo ; productivity *= 8
        rol gal_selected_productivity_hi
        asl gal_selected_productivity_lo
        rol gal_selected_productivity_hi
        asl gal_selected_productivity_lo
        rol gal_selected_productivity_hi

        lda gal_selected_seed+3          ; radius = ((s2_hi & 15) + 11) * 256 + s1_hi
        sta gal_selected_radius_lo
        lda gal_selected_seed+5
        and #%00001111
        clc
        adc #11
        sta gal_selected_radius_hi
        rts

;---------------------------------------------------------------------------------------
; galaxy_compute_hyperspace_distance
; Upstream TT111 distance tail: sqrt(dx^2 + (dy/2)^2) * 4, stored like QQ8.
;---------------------------------------------------------------------------------------
galaxy_compute_hyperspace_distance:
        lda gal_selected_x
        sec
        sbc current_system_x
        bcs _gchd_x_abs
        eor #$FF
        adc #1
_gchd_x_abs:
        jsr elite_squa2                  ; (A em_P) = dx^2
        sta gal_dist_hi
        lda em_P
        sta gal_dist_lo

        lda gal_selected_y
        sec
        sbc current_system_y
        bcs _gchd_y_abs
        eor #$FF
        adc #1
_gchd_y_abs:
        lsr a
        jsr elite_squa2                  ; (A em_P) = (dy/2)^2

        pha
        lda em_P
        clc
        adc gal_dist_lo
        sta em_Q

        pla
        adc gal_dist_hi
        bcc +
        lda #$FF
+
        sta em_R
        jsr elite_ll5                    ; em_Q = sqrt(em_R em_Q)

        lda em_Q                         ; QQ8 = distance * 4
        asl a
        ldx #0
        stx hyperspace_distance_hi
        rol hyperspace_distance_hi
        asl a
        rol hyperspace_distance_hi
        sta hyperspace_distance_lo
        rts

;---------------------------------------------------------------------------------------
; galaxy_build_selected_name
; cpl-style name generation. GAL_NAME_ZP points at a SYSTEM_NAME_BYTES buffer.
;---------------------------------------------------------------------------------------
galaxy_build_selected_name:
        ldy #0
        lda #0
_gbn_clear:
        sta (GAL_NAME_ZP),y
        iny
        cpy #SYSTEM_NAME_BYTES
        bne _gbn_clear

        ldx #5
_gbn_copy:
        lda gal_selected_seed,x
        sta gal_name_seed,x
        dex
        bpl _gbn_copy

        lda #3                          ; bit 6 clear -> 3 two-letter tokens
        sta gal_name_count
        lda gal_name_seed
        and #%01000000
        beq +
        inc gal_name_count              ; bit 6 set -> 4 tokens
+
        lda #0
        sta gal_name_pos

_gbn_loop:
        lda gal_name_seed+5
        and #%00011111
        beq _gbn_skip_pair

        asl a
        tax
        lda gal_name_pairs,x
        jsr galaxy_append_name_char
        lda gal_name_pairs+1,x
        jsr galaxy_append_name_char

_gbn_skip_pair:
        jsr galaxy_twist_name_seed
        dec gal_name_count
        bne _gbn_loop
        rts

galaxy_append_name_char:
        cmp #$3f                         ; '?' marks a suppressed second char
        beq _ganc_done

        ldy gal_name_pos
        cpy #SYSTEM_NAME_BYTES-1
        bcs _ganc_done

        cpy #0
        beq _ganc_store                  ; first letter stays upper case
        cmp #$41
        bcc _ganc_store
        cmp #$5b
        bcs _ganc_store
        ora #$20                         ; later letters use sentence case

_ganc_store:
        sta (GAL_NAME_ZP),y
        inc gal_name_pos
_ganc_done:
        rts

galaxy_twist_name_seed:
        lda gal_name_seed
        clc
        adc gal_name_seed+2
        tax

        lda gal_name_seed+1
        adc gal_name_seed+3
        tay

        lda gal_name_seed+2
        sta gal_name_seed
        lda gal_name_seed+3
        sta gal_name_seed+1

        lda gal_name_seed+4
        sta gal_name_seed+2
        lda gal_name_seed+5
        sta gal_name_seed+3

        clc
        txa
        adc gal_name_seed+2
        sta gal_name_seed+4

        tya
        adc gal_name_seed+3
        sta gal_name_seed+5
        rts

; Galaxy 0, system 0 (Tibedied), copied from upstream QQ21 defaults.
galaxy_seed0:
        .byte $4a, $5a, $48, $02, $53, $b7

gal_name_pairs:
        .text "ALLEXEGEZACEBISOUSESARMAINDIREA?ERATENBERALAVETIEDORQUANTEISRION"

gal_selected_seed:            .fill 6, 0
gal_name_seed:                .fill 6, 0
gal_nearest_seed:             .fill 6, 0
gal_index_counter:            .byte 0
gal_scan_index:               .byte 0
gal_nearest_index:            .byte 0
gal_nearest_metric:           .byte 0
gal_dx_half:                  .byte 0
gal_name_count:               .byte 0
gal_name_pos:                 .byte 0
gal_dist_lo:                  .byte 0
gal_dist_hi:                  .byte 0

gal_selected_x:               .byte 0
gal_selected_y:               .byte 0
gal_selected_economy:         .byte 0
gal_selected_government:      .byte 0
gal_selected_tech_level:      .byte 0
gal_selected_population:      .byte 0
gal_selected_productivity_lo: .byte 0
gal_selected_productivity_hi: .byte 0
gal_selected_radius_lo:       .byte 0
gal_selected_radius_hi:       .byte 0
