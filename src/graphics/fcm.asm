screen_mode:
        .byte $00        ; 40 columns in the current game build

ssm_mode: .byte 0

;=======================================================================================
; set_screen_mode - minimal Mega Elite screen setup.
;
; The upstream m65-fcm helper supported text, bitmap, NCM, and 80-column modes.
; Mega Elite only enters MODE_BITMAP40 during startup and MODE_BASIC on exit,
; so the unused branches are not linked into the game build.
;=======================================================================================
set_screen_mode:
        sta ssm_mode
        cmp #0
        bne _ssm_fcm_init
        jmp restore_default_screen

_ssm_fcm_init:
        ; Enable MEGA65 VIC-IV registers
        lda #$47
        sta VIC4_KEY
        lda #$53
        sta VIC4_KEY

        ; Disable hot registers
        lda #$80
        trb $D05D

        ; Enable SEAM mode
        lda #%00000101
        sta VIC4_CTRL

        jsr _ssm_screen_off

        lda ssm_mode
        cmp #MODE_BITMAP40
        beq _ssm_bitmap40
        jmp restore_default_screen

;---------------------------------------------------------------------------------------
; Bitmap 40-column mode (320x200)
;---------------------------------------------------------------------------------------
_ssm_bitmap40:
        lda #40
        sta screen_mode

        lda VIC3_CTRL
        and #%01111111          ; clear H640
        ora #%00100000          ; set ATTR
        sta VIC3_CTRL

        lda #80
        sta VIC4_LINESTPLSB
        lda #0
        sta VIC4_LINESTPMSB

        lda #40
        sta VIC4_CHRCOUNT

        lda #25
        sta VIC4_DISPROWS

        lda #$50
        sta VIC4_TEXTXPOS
        lda #0
        sta VIC4_TEXTXPOS+1
        lda #$69
        sta VIC4_TEXTYPOS

        jsr _ssm_setup_pointers
        jsr clear_color_ram
        jsr init_bitmap
        lda #$00
        jsr clear_bitmap
        jmp _ssm_screen_on

;---------------------------------------------------------------------------------------
; Setup screen/color/char pointers.
;---------------------------------------------------------------------------------------
_ssm_setup_pointers:
        ; Screen RAM pointer
        lda #<SCREEN_RAM
        sta VIC4_SCRNPTRLSB
        lda #>SCREEN_RAM
        sta VIC4_SCRNPTRMSB
        lda #`SCREEN_RAM
        sta VIC4_SCRBPTRBNK
        lda #$00
        sta VIC4_SCRNPTRMB

        ; Color RAM pointer
        lda #$00
        sta VIC4_COLPTRLSB
        sta VIC4_COLPTRMSB
        sta VIC4_COLPTRBNK
        sta VIC4_COLPTRMB

        ; CHARPTR = $2D800 (ROM charset for PETSCII)
        lda #$00
        sta VIC4_CHARPTRLSB
        lda #$d8
        sta VIC4_CHARPTRMSB
        lda #$02
        sta VIC4_CHARPTRBNK
        lda #$00
        sta VIC4_CHARPTRMB
        rts

;---------------------------------------------------------------------------------------
; Enable/disable display.
;---------------------------------------------------------------------------------------
_ssm_screen_on:
        lda $D011
        ora #%00010000          ; set DEN
        sta $D011
        jmp shadow_video_regs

_ssm_screen_off:
        lda $D011
        and #%11101111          ; clear DEN
        sta $D011
        rts

;---------------------------------------------------------------------------------------
; shadow_video_regs - Mirror key VIC-IV state into normal RAM for hardware monitor use.
;
; $16800-$16817 mirrors $D054-$D06B. Extra one-off state follows:
;   $16818 = $D07B (display rows)
;   $16819 = $D031 (VIC-III control)
;   $1681A = $D011 (VIC-II control 1)
;   $1681B = $D016 (VIC-II control 2)
;---------------------------------------------------------------------------------------
shadow_video_regs:
        lda #<VIC_DEBUG_SHADOW
        sta PTR
        lda #>VIC_DEBUG_SHADOW
        sta PTR+1
        lda #`VIC_DEBUG_SHADOW
        sta PTR+2
        lda #0
        sta PTR+3
        ldx #0
_svr_loop:
        lda VIC4_CTRL,x                 ; $D054..$D06B
        ldz #0
        sta [PTR],z
        inc PTR
        bne _svr_next
        inc PTR+1
        bne _svr_next
        inc PTR+2
_svr_next:
        inx
        cpx #$18
        bne _svr_loop

        lda VIC4_DISPROWS
        ldz #0
        sta [PTR],z
        lda VIC3_CTRL
        ldz #1
        sta [PTR],z
        lda $D011
        ldz #2
        sta [PTR],z
        lda $D016
        ldz #3
        sta [PTR],z
        rts

;---------------------------------------------------------------------------------------
; restore_default_screen - returning to BASIC.
;---------------------------------------------------------------------------------------
restore_default_screen:
        ; Enable VIC-IV
        lda #$47
        sta VIC4_KEY
        lda #$53
        sta VIC4_KEY

        ; Re-enable hot registers before disabling FCM/SEAM
        lda #$80
        tsb $D05D

        lda #$00
        sta VIC4_CTRL

        ; Restore VIC3_CTRL - clear ATTR, set H640
        lda VIC3_CTRL
        ora #%10000000
        and #%11011111
        sta VIC3_CTRL

        ; Restore LINESTEP
        lda #80
        sta VIC4_LINESTPLSB
        lda #0
        sta VIC4_LINESTPMSB

        ; Restore CHRCOUNT
        lda #80
        sta VIC4_CHRCOUNT

        ; Restore screen pointer to $0800
        lda #$00
        sta VIC4_SCRNPTRLSB
        lda #$08
        sta VIC4_SCRNPTRMSB
        lda #$00
        sta VIC4_SCRBPTRBNK
        sta VIC4_SCRNPTRMB

        ; Restore CHARPTR to ROM charset ($2D000)
        lda #$00
        sta VIC4_CHARPTRLSB
        lda #$D0
        sta VIC4_CHARPTRMSB
        lda #$02
        sta VIC4_CHARPTRBNK
        lda #$00
        sta VIC4_CHARPTRMB

        ; Restore DISPROWS
        lda #25
        sta VIC4_DISPROWS

        ; Restore text position
        lda #$50
        sta VIC4_TEXTXPOS
        lda #0
        sta VIC4_TEXTXPOS+1
        lda #$68
        sta VIC4_TEXTYPOS

        ; DMA: Reset color RAM
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, $FF
        .byte $00
        .byte $03
        .word 5632
        .byte $05, $00
        .byte $00
        .word $0000
        .byte $08
        .byte $00
        .word $0000

        jsr restore_default_palette

        ; CINT + clear screen
        jsr $FF81
        jsr $FF84

        lda #$06
        sta BORDERCOL
        sta BACKCOL
        rts

;---------------------------------------------------------------------------------------
; restore_default_palette - Restore default C64/MEGA65 16-color palette.
;---------------------------------------------------------------------------------------
restore_default_palette:
        ldx #0
_ssm_rp_loop:
        lda _ssm_rp_defaults,x
        sta $D100,x             ; red
        lda _ssm_rp_defaults+16,x
        sta $D200,x             ; green
        lda _ssm_rp_defaults+32,x
        sta $D300,x             ; blue
        inx
        cpx #16
        bne _ssm_rp_loop
        rts

_ssm_rp_defaults:
        ; Red channel
        .byte $00,$0F,$0F,$00,$0F,$00,$00,$0F
        .byte $0F,$0A,$0F,$05,$08,$09,$09,$0B
        ; Green channel
        .byte $00,$0F,$00,$0F,$00,$0F,$00,$0F
        .byte $06,$04,$07,$05,$08,$0F,$09,$0B
        ; Blue channel
        .byte $00,$0F,$00,$0F,$0F,$00,$0F,$00
        .byte $00,$00,$07,$05,$08,$09,$0F,$0B
