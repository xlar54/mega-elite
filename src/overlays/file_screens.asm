;=======================================================================================
; Commander file menu.
;
; The disk format follows the C64 shape: a PRG-style 77-byte commander data
; block with the original CHECK / CHECK2 / CHK^$A9 trailer. The filename is the
; commander name (up to 16 chars on MEGA65 disk), not part of the saved block.
;=======================================================================================

FILE_STAGE_ADDR = OVERLAY_STAGE_ADDR
FILE_LOAD_RAW_ADDR = FILE_STAGE_ADDR - 2
FILE_BLOCK_LAST = 76
FILE_BLOCK_SIZE = 77
FILE_STAGE_END  = FILE_STAGE_ADDR + FILE_BLOCK_SIZE
FILE_CHECK_LAST = 73

FILE_COL_TEXT = $01
FILE_COL_OK   = $0d
FILE_COL_ERR  = $02


;---------------------------------------------------------------------------------------
; @ key: load/save menu while docked.
;---------------------------------------------------------------------------------------
draw_file_menu:
        jsr file_draw_menu_frame
_dfm_loop:
        jsr file_wait_key
        cmp #$0d
        beq _dfm_exit
        cmp #' '
        beq _dfm_exit
        cmp #$14
        beq _dfm_exit
        cmp #'1'
        beq _dfm_load
        cmp #'2'
        beq _dfm_save
        cmp #'3'
        beq _dfm_save_new
        bra _dfm_loop

_dfm_load:
        jsr file_prompt_name
        bcc _dfm_redraw
        jsr file_load_named
        bcc _dfm_load_bad
        jsr file_copy_name_to_commander
        DRAWSTR file_loaded_text, 20, 11, FILE_COL_OK
        jsr file_wait_key
        lda #VIEW_STATUS
        sta qq11
        jmp show_status_screen
_dfm_load_bad:
        DRAWSTR file_error_text, 20, 13, FILE_COL_ERR
        jsr file_wait_key
_dfm_redraw:
        jsr file_draw_menu_frame
        bra _dfm_loop

_dfm_save:
        jsr file_copy_commander_to_name
        jsr file_save_named
        bcc _dfm_save_bad
        DRAWSTR file_saved_text, 20, 11, FILE_COL_OK
        jsr file_wait_key
        lda #VIEW_STATUS
        sta qq11
        jmp show_status_screen
_dfm_save_bad:
        DRAWSTR file_error_text, 20, 13, FILE_COL_ERR
        jsr file_wait_key
        jsr file_draw_menu_frame
        bra _dfm_loop

_dfm_save_new:
        jsr file_prompt_name
        bcc _dfm_redraw
        jsr file_save_named
        bcc _dfm_save_bad
        jsr file_copy_name_to_commander
        DRAWSTR file_saved_text, 20, 11, FILE_COL_OK
        jsr file_wait_key
        lda #VIEW_STATUS
        sta qq11
        jmp show_status_screen

_dfm_exit:
        lda #VIEW_STATUS
        sta qq11
        jmp show_status_screen


;---------------------------------------------------------------------------------------
; Title-screen Y path: prompt for a commander, then return to main entry flow.
;---------------------------------------------------------------------------------------
draw_title_load_commander:
        jsr file_prompt_name
        bcc _dtlc_done
        jsr file_load_named
        bcc _dtlc_bad
        jsr file_copy_name_to_commander
        DRAWSTR file_loaded_text, 20, 11, FILE_COL_OK
        jsr file_wait_key
        rts
_dtlc_bad:
        DRAWSTR file_error_text, 20, 13, FILE_COL_ERR
        jsr file_wait_key
_dtlc_done:
        rts


file_draw_menu_frame:
        jsr draw_docked_frame
        DRAWSTR file_menu_title,   2, 14, FILE_COL_TEXT
        DRAWSTR file_menu_load,    6,  6, FILE_COL_TEXT
        DRAWSTR file_menu_save,    8,  6, FILE_COL_TEXT
        DRAWSTR file_menu_save_as,10,  6, FILE_COL_TEXT
        DRAWSTR file_menu_exit,   12,  6, FILE_COL_TEXT
        DRAWSTR file_current_text,16,  6, FILE_COL_TEXT
        lda #<commander_name
        sta str_ptr
        lda #>commander_name
        sta str_ptr+1
        lda #16
        sta str_row
        lda #15
        sta str_col
        lda #FILE_COL_OK
        sta str_color
        jmp draw_petscii_string


file_prompt_name:
        jsr draw_docked_frame
        DRAWSTR file_prompt_title, 2, 12, FILE_COL_TEXT
        DRAWSTR file_name_prompt,  8,  5, FILE_COL_TEXT
        DRAWSTR file_name_hint,   13,  5, FILE_COL_TEXT
        jsr file_clear_name_buffer
        jsr file_flush_key
_fpn_loop:
        jsr file_draw_name_input
        jsr file_wait_key
        cmp #$0d
        beq _fpn_enter
        cmp #$14
        beq _fpn_back
        cmp #$08
        beq _fpn_back
        jsr file_normalize_name_char
        bcc _fpn_loop
        ldx file_name_len
        cpx #COMMANDER_NAME_MAX
        bcs _fpn_loop
        sta file_name_buffer,x
        inx
        stx file_name_len
        lda #0
        sta file_name_buffer,x
        bra _fpn_loop
_fpn_back:
        ldx file_name_len
        beq _fpn_cancel
        dex
        stx file_name_len
        lda #0
        sta file_name_buffer,x
        bra _fpn_loop
_fpn_enter:
        lda file_name_len
        beq _fpn_cancel
        sec
        rts
_fpn_cancel:
        clc
        rts


file_draw_name_input:
        DRAWSTR file_name_blank, 10, 5, FILE_COL_TEXT
        lda #<file_name_buffer
        sta str_ptr
        lda #>file_name_buffer
        sta str_ptr+1
        lda #10
        sta str_row
        lda #5
        sta str_col
        lda #FILE_COL_OK
        sta str_color
        jmp draw_petscii_string


file_normalize_name_char:
        cmp #'a'                         ; ASCII lowercase from $D610.
        bcc _fnnc_ascii_upper
        cmp #('z' + 1)
        bcs _fnnc_ascii_upper
        and #$1f
        ora #$c0                         ; Store/display PETSCII uppercase.
        sec
        rts
_fnnc_ascii_upper:
        cmp #'A'
        bcc _fnnc_petscii_upper
        cmp #('Z' + 1)
        bcs _fnnc_petscii_upper
        ora #$80                         ; ASCII uppercase -> PETSCII uppercase.
        sec
        rts
_fnnc_petscii_upper:
        cmp #$c1                         ; PETSCII uppercase A-Z.
        bcc _fnnc_petscii_lower
        cmp #$db
        bcs _fnnc_petscii_lower
        sec
        rts
_fnnc_petscii_lower:
        cmp #$e1                         ; PETSCII lowercase A-Z on some keymaps.
        bcc _fnnc_digit
        cmp #$fb
        bcs _fnnc_digit
        and #$df
        ora #$c0
        sec
        rts
_fnnc_digit:
        cmp #'0'
        bcc _fnnc_space
        cmp #('9' + 1)
        bcs _fnnc_space
        sec
        rts
_fnnc_space:
        cmp #' '
        beq _fnnc_ok
        cmp #'-'
        beq _fnnc_ok
        clc
        rts
_fnnc_ok:
        sec
        rts


file_flush_key:
        lda #0
        sta $D610
        rts


file_wait_key:
        jsr wait_vblank
        lda #$ff
        sta $DC00
        lda $D610
        bne _fwk_queue_key
        jsr file_scan_matrix_alpha
        bcc file_wait_key
        sta file_last_key
        jsr file_wait_matrix_alpha_release
        lda file_last_key
        rts
_fwk_queue_key:
        sta file_last_key
        lda #0
        sta $D610
        lda file_last_key
        rts


file_wait_matrix_alpha_release:
        jsr wait_vblank
        jsr file_scan_matrix_alpha
        bcs file_wait_matrix_alpha_release
        rts


file_scan_matrix_alpha:
        lda #$ff
        sta $DC02                       ; PRA drives keyboard rows.
        lda #$00
        sta $DC03                       ; PRB reads keyboard columns.

        lda #$fd                        ; row 1: W A Z S E
        sta $DC00
        lda $DC01
        sta file_matrix_row
        and #$04
        beq _fsma_a
        lda file_matrix_row
        and #$02
        beq _fsma_w
        lda file_matrix_row
        and #$10
        beq _fsma_z
        lda file_matrix_row
        and #$20
        beq _fsma_s
        lda file_matrix_row
        and #$40
        beq _fsma_e

        lda #$fb                        ; row 2: R D C F T X
        sta $DC00
        lda $DC01
        sta file_matrix_row
        and #$04
        beq _fsma_d
        lda file_matrix_row
        and #$02
        beq _fsma_r
        lda file_matrix_row
        and #$10
        beq _fsma_c
        lda file_matrix_row
        and #$20
        beq _fsma_f
        lda file_matrix_row
        and #$40
        beq _fsma_t
        lda file_matrix_row
        and #$80
        beq _fsma_x

        lda #$f7                        ; row 3: Y G B H U V
        sta $DC00
        lda $DC01
        sta file_matrix_row
        and #$04
        beq _fsma_g
        lda file_matrix_row
        and #$02
        beq _fsma_y
        lda file_matrix_row
        and #$10
        beq _fsma_b
        lda file_matrix_row
        and #$20
        beq _fsma_h
        lda file_matrix_row
        and #$40
        beq _fsma_u
        lda file_matrix_row
        and #$80
        beq _fsma_v

        lda #$ef                        ; row 4: I J M K O N
        sta $DC00
        lda $DC01
        sta file_matrix_row
        and #$04
        beq _fsma_j
        lda file_matrix_row
        and #$02
        beq _fsma_i
        lda file_matrix_row
        and #$10
        beq _fsma_m
        lda file_matrix_row
        and #$20
        beq _fsma_k
        lda file_matrix_row
        and #$40
        beq _fsma_o
        lda file_matrix_row
        and #$80
        beq _fsma_n

        lda #$df                        ; row 5: P L
        sta $DC00
        lda $DC01
        sta file_matrix_row
        and #$04
        beq _fsma_l
        lda file_matrix_row
        and #$02
        beq _fsma_p

        lda #$7f                        ; row 7: Q
        sta $DC00
        lda $DC01
        and #$40
        beq _fsma_q

        lda #$ff
        sta $DC00
        clc
        rts

_fsma_a:
        lda #$c1
        bra _fsma_hit
_fsma_b:
        lda #$c2
        bra _fsma_hit
_fsma_c:
        lda #$c3
        bra _fsma_hit
_fsma_d:
        lda #$c4
        bra _fsma_hit
_fsma_e:
        lda #$c5
        bra _fsma_hit
_fsma_f:
        lda #$c6
        bra _fsma_hit
_fsma_g:
        lda #$c7
        bra _fsma_hit
_fsma_h:
        lda #$c8
        bra _fsma_hit
_fsma_i:
        lda #$c9
        bra _fsma_hit
_fsma_j:
        lda #$ca
        bra _fsma_hit
_fsma_k:
        lda #$cb
        bra _fsma_hit
_fsma_l:
        lda #$cc
        bra _fsma_hit
_fsma_m:
        lda #$cd
        bra _fsma_hit
_fsma_n:
        lda #$ce
        bra _fsma_hit
_fsma_o:
        lda #$cf
        bra _fsma_hit
_fsma_p:
        lda #$d0
        bra _fsma_hit
_fsma_q:
        lda #$d1
        bra _fsma_hit
_fsma_r:
        lda #$d2
        bra _fsma_hit
_fsma_s:
        lda #$d3
        bra _fsma_hit
_fsma_t:
        lda #$d4
        bra _fsma_hit
_fsma_u:
        lda #$d5
        bra _fsma_hit
_fsma_v:
        lda #$d6
        bra _fsma_hit
_fsma_w:
        lda #$d7
        bra _fsma_hit
_fsma_x:
        lda #$d8
        bra _fsma_hit
_fsma_y:
        lda #$d9
        bra _fsma_hit
_fsma_z:
        lda #$da
_fsma_hit:
        pha
        lda #$ff
        sta $DC00
        pla
        sec
        rts


file_clear_name_buffer:
        lda #0
        sta file_name_len
        ldx #COMMANDER_NAME_MAX
_fcnb_loop:
        sta file_name_buffer,x
        dex
        bpl _fcnb_loop
        rts


file_copy_commander_to_name:
        jsr file_clear_name_buffer
        ldx #0
_fcctn_loop:
        lda commander_name,x
        beq _fcctn_done
        sta file_name_buffer,x
        inx
        cpx #COMMANDER_NAME_MAX
        bcc _fcctn_loop
_fcctn_done:
        stx file_name_len
        lda #0
        sta file_name_buffer,x
        rts


file_copy_name_to_commander:
        lda #0
        ldx #COMMANDER_NAME_MAX
_fcntc_clear:
        sta commander_name,x
        dex
        bpl _fcntc_clear
        ldx #0
_fcntc_loop:
        cpx file_name_len
        bcs _fcntc_done
        lda file_name_buffer,x
        sta commander_name,x
        inx
        bra _fcntc_loop
_fcntc_done:
        rts


file_copy_load_name_to_low:
        lda file_name_len
        sta FILEIO_NAME_LEN
        ldx #0
_fclntl_loop:
        cpx file_name_len
        bcs _fclntl_done
        lda file_name_buffer,x
        sta FILEIO_NAME_BUFFER,x
        inx
        bra _fclntl_loop
_fclntl_done:
        lda #0
        sta FILEIO_NAME_BUFFER,x
        rts


file_copy_save_name_to_low:
        lda file_io_name_len
        sta FILEIO_NAME_LEN
        ldx #0
_fcsntl_loop:
        cpx file_io_name_len
        bcs _fcsntl_done
        lda file_save_name_buffer,x
        sta FILEIO_NAME_BUFFER,x
        inx
        bra _fcsntl_loop
_fcsntl_done:
        lda #0
        sta FILEIO_NAME_BUFFER,x
        rts


;---------------------------------------------------------------------------------------
; Save/load wrappers.
; Returns C set on success, clear on failure.
;---------------------------------------------------------------------------------------
file_save_named:
        lsr commander_save_count
        jsr file_pack_commander
        jsr file_build_save_name
        jsr file_copy_save_name_to_low
        lda #FILEIO_OP_SAVE
        sta FILEIO_OP
        jsr fileio_call_low_service
        lda FILEIO_STATUS
        cmp #FILEIO_STATUS_OK
        bne _fsn_bad
        sec
        rts
_fsn_bad:
        clc
        rts


file_load_named:
        jsr file_clear_stage
        jsr file_copy_load_name_to_low
        lda #FILEIO_OP_LOAD
        sta FILEIO_OP
        jsr fileio_call_low_service
        lda FILEIO_STATUS
        cmp #FILEIO_STATUS_OK
        bne _fln_bad
        jsr file_validate_block
        bcc _fln_bad
        jsr file_unpack_commander
        sec
        rts
_fln_bad:
        clc
        rts


file_build_save_name:
        lda #'@'
        sta file_save_name_buffer
        lda #':'
        sta file_save_name_buffer+1
        ldx #0
_fbsn_loop:
        cpx file_name_len
        bcs _fbsn_done
        lda file_name_buffer,x
        sta file_save_name_buffer+2,x
        inx
        bra _fbsn_loop
_fbsn_done:
        txa
        clc
        adc #2
        sta file_io_name_len
        rts


;---------------------------------------------------------------------------------------
; Commander block pack/unpack.
;---------------------------------------------------------------------------------------
file_clear_stage:
        lda #0
        ldx #FILE_BLOCK_LAST
_fcs_loop:
        sta FILE_STAGE_ADDR,x
        dex
        bpl _fcs_loop
        rts


file_pack_commander:
        jsr file_clear_stage
        lda current_system_x
        sta FILE_STAGE_ADDR+1
        lda current_system_y
        sta FILE_STAGE_ADDR+2
        ldx #5
_fpc_seed:
        lda galaxy_seed0,x
        sta FILE_STAGE_ADDR+3,x
        dex
        bpl _fpc_seed
        lda commander_cash_tenths
        sta FILE_STAGE_ADDR+9
        lda commander_cash_tenths+1
        sta FILE_STAGE_ADDR+10
        lda commander_fuel_tenths
        sta FILE_STAGE_ADDR+13
        lda current_galaxy
        sta FILE_STAGE_ADDR+15
        lda #1
        sta FILE_STAGE_ADDR+16
        lda commander_equipment_flags
        and #EQUIP_EXTRA_PULSE
        beq +
        lda #1
        sta FILE_STAGE_ADDR+17
+
        lda commander_equipment_flags
        and #EQUIP_EXTRA_BEAM
        beq +
        lda #2
        sta FILE_STAGE_ADDR+18
+
        lda commander_cargo_capacity
        sta FILE_STAGE_ADDR+22
        ldx #COMMANDER_CARGO_SLOTS-1
_fpc_cargo:
        lda commander_cargo,x
        sta FILE_STAGE_ADDR+23,x
        dex
        bpl _fpc_cargo
        lda commander_equipment_flags
        and #EQUIP_ECM
        beq +
        lda #1
        sta FILE_STAGE_ADDR+40
+
        lda commander_equipment_flags
        and #EQUIP_FUEL_SCOOPS
        beq +
        lda #1
        sta FILE_STAGE_ADDR+41
+
        lda commander_missiles
        sta FILE_STAGE_ADDR+51
        lda commander_legal_record
        sta FILE_STAGE_ADDR+52
        lda commander_kill_count
        sta FILE_STAGE_ADDR+71
        lda commander_kill_count+1
        sta FILE_STAGE_ADDR+72
        lda commander_save_count
        sta FILE_STAGE_ADDR+73
        jsr file_calc_check2
        sta FILE_STAGE_ADDR+75
        jsr file_calc_check
        sta FILE_STAGE_ADDR+76
        eor #$a9
        sta FILE_STAGE_ADDR+74
        rts


file_validate_block:
        lda FILE_STAGE_ADDR
        bmi _fvb_bad
        jsr file_calc_check
        cmp FILE_STAGE_ADDR+76
        bne _fvb_bad
        eor #$a9
        cmp FILE_STAGE_ADDR+74
        bne _fvb_bad
        jsr file_calc_check2
        cmp FILE_STAGE_ADDR+75
        bne _fvb_bad
        sec
        rts
_fvb_bad:
        clc
        rts


file_unpack_commander:
        lda FILE_STAGE_ADDR+1
        sta current_system_x
        sta chart_cursor_x
        lda FILE_STAGE_ADDR+2
        sta current_system_y
        sta chart_cursor_y
        lda FILE_STAGE_ADDR+15
        and #7
        sta current_galaxy
        jsr galaxy_find_nearest_to_cursor
        lda gal_nearest_index
        sta current_system_index
        jsr galaxy_generate_current_system
        jsr galaxy_cursor_recall_current

        lda FILE_STAGE_ADDR+9
        sta commander_cash_tenths
        lda FILE_STAGE_ADDR+10
        sta commander_cash_tenths+1
        lda FILE_STAGE_ADDR+13
        cmp #71
        bcc +
        lda #70
+
        sta commander_fuel_tenths
        lda FILE_STAGE_ADDR+22
        cmp #COMMANDER_CARGO_LARGE_CAPACITY
        bcc _fuc_default_hold
        lda #COMMANDER_CARGO_LARGE_CAPACITY
        bra _fuc_hold_ready
_fuc_default_hold:
        lda #COMMANDER_CARGO_DEFAULT_CAPACITY
_fuc_hold_ready:
        sta commander_cargo_capacity
        lda #0
        ldx #COMMANDER_CARGO_SLOTS-1
_fuc_clear_cargo:
        sta commander_cargo,x
        dex
        bpl _fuc_clear_cargo
        ldx #COMMANDER_CARGO_SLOTS-1
_fuc_cargo:
        lda FILE_STAGE_ADDR+23,x
        sta commander_cargo,x
        dex
        bpl _fuc_cargo
        lda FILE_STAGE_ADDR+51
        cmp #5
        bcc +
        lda #4
+
        sta commander_missiles
        lda FILE_STAGE_ADDR+52
        sta commander_legal_record
        jsr legal_sync_visible_status
        lda FILE_STAGE_ADDR+71
        sta commander_kill_count
        lda FILE_STAGE_ADDR+72
        sta commander_kill_count+1
        lda FILE_STAGE_ADDR+73
        sta commander_save_count
        jsr file_unpack_equipment
        jsr file_update_rating_from_kills
        lda #COND_DOCKED
        sta commander_condition
        lda #$ff
        sta qq12
        lda #VIEW_STATUS
        sta qq11
        rts


file_unpack_equipment:
        lda #EQUIP_FRONT_PULSE
        sta file_equipment_tmp
        lda commander_cargo_capacity
        cmp #COMMANDER_CARGO_LARGE_CAPACITY
        bcc +
        lda file_equipment_tmp
        ora #EQUIP_LARGE_CARGO
        sta file_equipment_tmp
+
        lda FILE_STAGE_ADDR+40
        beq +
        lda file_equipment_tmp
        ora #EQUIP_ECM
        sta file_equipment_tmp
+
        lda FILE_STAGE_ADDR+41
        beq +
        lda file_equipment_tmp
        ora #EQUIP_FUEL_SCOOPS
        sta file_equipment_tmp
+
        lda FILE_STAGE_ADDR+17
        beq +
        lda file_equipment_tmp
        ora #EQUIP_EXTRA_PULSE
        sta file_equipment_tmp
+
        lda FILE_STAGE_ADDR+18
        beq +
        lda file_equipment_tmp
        ora #EQUIP_EXTRA_BEAM
        sta file_equipment_tmp
+
        lda file_equipment_tmp
        sta commander_equipment_flags
        rts


file_update_rating_from_kills:
        lda commander_kill_count+1
        cmp #>6400
        bcc _fur_deadly
        bne _fur_elite
        lda commander_kill_count
        cmp #<6400
        bcc _fur_deadly
_fur_elite:
        lda #RATING_ELITE
        bra _fur_store
_fur_deadly:
        lda commander_kill_count+1
        cmp #>2560
        bcc _fur_dangerous
        bne _fur_deadly_set
        lda commander_kill_count
        cmp #<2560
        bcc _fur_dangerous
_fur_deadly_set:
        lda #RATING_DEADLY
        bra _fur_store
_fur_dangerous:
        lda commander_kill_count+1
        cmp #>512
        bcc _fur_competent
        bne _fur_dangerous_set
        lda commander_kill_count
        cmp #<512
        bcc _fur_competent
_fur_dangerous_set:
        lda #RATING_DANGEROUS
        bra _fur_store
_fur_competent:
        lda commander_kill_count+1
        bne _fur_competent_set
        lda commander_kill_count
        cmp #128
        bcc _fur_above
_fur_competent_set:
        lda #RATING_COMPETENT
        bra _fur_store
_fur_above:
        lda commander_kill_count
        cmp #64
        bcc _fur_average
        lda #RATING_ABOVE_AVERAGE
        bra _fur_store
_fur_average:
        lda commander_kill_count
        cmp #32
        bcc _fur_poor
        lda #RATING_AVERAGE
        bra _fur_store
_fur_poor:
        lda commander_kill_count
        cmp #16
        bcc _fur_mostly
        lda #RATING_POOR
        bra _fur_store
_fur_mostly:
        lda commander_kill_count
        cmp #8
        bcc _fur_harmless
        lda #RATING_MOSTLY_HARMLESS
        bra _fur_store
_fur_harmless:
        lda #RATING_HARMLESS
_fur_store:
        sta commander_rating
        rts


file_calc_check:
        ldx #FILE_CHECK_LAST
        clc
        txa
_fcc_loop:
        adc FILE_STAGE_ADDR-1,x
        eor FILE_STAGE_ADDR,x
        dex
        bne _fcc_loop
        rts


file_calc_check2:
        ldx #FILE_CHECK_LAST
        clc
        txa
_fcc2_loop:
        stx file_check_tmp
        eor file_check_tmp
        ror a
        adc FILE_STAGE_ADDR-1,x
        eor FILE_STAGE_ADDR,x
        dex
        bne _fcc2_loop
        rts


file_menu_title:      .text "DISK ACCESS", $00
file_menu_load:       .text "1 LOAD COMMANDER", $00
file_menu_save:       .text "2 SAVE COMMANDER", $00
file_menu_save_as:    .text "3 SAVE NEW COMMANDER", $00
file_menu_exit:       .text "RETURN EXIT", $00
file_current_text:    .text "Current:", $00
file_prompt_title:    .text "COMMANDER FILE", $00
file_name_prompt:     .text "Commander Name:", $00
file_name_hint:       .text "RETURN empty cancels", $00
file_loaded_text:     .text "COMMANDER LOADED", $00
file_saved_text:      .text "COMMANDER SAVED", $00
file_error_text:      .text "DISK ERROR", $00
file_name_blank:      .text "                ", $00

file_last_key:        .byte 0
file_matrix_row:      .byte 0
file_check_tmp:       .byte 0
file_equipment_tmp:   .byte 0
file_name_len:        .byte 0
file_io_name_len:     .byte 0
file_name_buffer:     .fill COMMANDER_NAME_MAX + 1, 0
file_save_name_buffer:.fill COMMANDER_NAME_MAX + 3, 0
