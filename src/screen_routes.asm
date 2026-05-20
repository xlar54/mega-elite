;=======================================================================================
; Screen route wrappers + boot-time overlay manager.
;
; All non-flight screens live in overlay PRGs that share a single 4 KB CPU
; window at OVL_WINDOW_BASE. Each overlay caches in its own Attic slot. show_*
; helpers DMA the overlay into the window before tail-calling its entry slot.
;
; Overlays in play:
;   OVLNAV    galactic chart + local chart + system data (key 4, 5, 6, chart D)
;   OVLTRADE  market + inventory + buy + sell            (keys 7, 9, 1, 2)
;   OVLEQUIP  equip ship                                 (key 3)
;   OVLSTAT   commander status                            (key 8)
;   OVLTITLE  attract/title loop                          (boot + death restart)
;   OVLFX     death, launch/dock tunnel, hyperspace tunnel
;   OVLFILE   commander save/load menu                     (key @ + title Y)
;
; Bank-1 data PRGs loaded by boot_load_overlays:
;   THEME.BIN  title music (read by 32-bit indirect from $15000)
;   BLUEPRNT   ship blueprint table (staged high in bank 1, then DMAed to $12000)
; Bank-0 low-memory PRGs loaded by boot_load_overlays:
;   LOWGFX     graphics helpers linked at $1400 and called via normal JSRs
;   LOWFILE    temporary KERNAL file-I/O service linked at $1000
;=======================================================================================

KERNAL_SETBNK      = $FF6B
KERNAL_SETLFS      = $FFBA
KERNAL_SETNAM      = $FFBD
KERNAL_LOAD        = $FFD5
KERNAL_SAVE        = $FFD8

OVERLAY_STAGE_ADDR = $0800              ; chip RAM staging buffer used during boot
OVERLAY_SIZE_MAX   = $2000              ; 8 KB reserved per overlay file

; Attic slots: 8 KB stride, megabyte $80, bank 0.
ATTIC_OVL_MB        = $80
ATTIC_OVLNAV_BANK   = $00
ATTIC_OVLNAV_ADDR   = $0000             ; Attic[$80_00_0000]
ATTIC_OVLSTAT_BANK  = $00
ATTIC_OVLSTAT_ADDR  = $2000             ; Attic[$80_00_2000]
ATTIC_OVLTITLE_BANK = $00
ATTIC_OVLTITLE_ADDR = $4000             ; Attic[$80_00_4000]
ATTIC_OVLTRADE_BANK = $00
ATTIC_OVLTRADE_ADDR = $6000             ; Attic[$80_00_6000]
ATTIC_OVLEQUIP_BANK = $00
ATTIC_OVLEQUIP_ADDR = $8000             ; Attic[$80_00_8000]
ATTIC_OVLFX_BANK    = $00
ATTIC_OVLFX_ADDR    = $A000             ; Attic[$80_00_A000]
ATTIC_OVLFILE_BANK  = $00
ATTIC_OVLFILE_ADDR  = $C000             ; Attic[$80_00_C000]
ATTIC_LOWFILE_BANK  = $00
ATTIC_LOWFILE_ADDR  = $E000             ; Attic[$80_00_E000]

LOWFILE_BASE        = $1000
LOWFILE_WINDOW_SIZE = $0400             ; $1000-$13FF

FILEIO_OP_NONE      = 0
FILEIO_OP_SAVE      = 1
FILEIO_OP_LOAD      = 2
FILEIO_STATUS_OK    = 0
FILEIO_STATUS_ERR   = 1
FILEIO_OP           = $06C0
FILEIO_STATUS       = $06C1
FILEIO_NAME_LEN     = $06C2
FILEIO_BOOT_01      = $06C3
FILEIO_BOOT_D030    = $06C4
FILEIO_NAME_BUFFER  = $06D0

; Shared overlay window. Every overlay is linked at OVL_WINDOW_BASE and
; assembled with a size guard that fails if it crosses OVL_WINDOW_BASE +
; OVL_WINDOW_SIZE - 1 (= $BFFF).
OVL_WINDOW_BASE    = $B000
OVL_WINDOW_SIZE    = $1000              ; 4096 bytes = OVL_WINDOW_BASE..$BFFF

; Entry offsets into each overlay's JMP table. Each entry is 3 bytes.
OVLNAV_EP_GALACTIC_CHART = 0
OVLNAV_EP_LOCAL_CHART    = 3
OVLNAV_EP_SYSTEM_DATA    = 6
OVLNAV_EP_CHART_DISTANCE = 9

OVLTRADE_EP_MARKET       = 0
OVLTRADE_EP_INVENTORY    = 3
OVLTRADE_EP_BUY          = 6
OVLTRADE_EP_SELL         = 9
OVLEQUIP_EP_EQUIP        = 0
OVLFX_EP_DEATH           = 0
OVLFX_EP_LAUNCH_TUNNEL   = 3
OVLFX_EP_DOCK_TUNNEL     = 6
OVLFX_EP_HYPER_TUNNEL    = 9
OVLFILE_EP_MENU          = 0
OVLFILE_EP_TITLE_LOAD    = 3

; Resident aliases for the draw_* labels. Code that JSR/JMPs into a docked
; screen resolves through here to the overlay's entry-table slot.
draw_galactic_chart     = OVL_WINDOW_BASE + OVLNAV_EP_GALACTIC_CHART
draw_local_chart        = OVL_WINDOW_BASE + OVLNAV_EP_LOCAL_CHART
draw_system_data_screen = OVL_WINDOW_BASE + OVLNAV_EP_SYSTEM_DATA
draw_chart_distance     = OVL_WINDOW_BASE + OVLNAV_EP_CHART_DISTANCE
draw_market_screen      = OVL_WINDOW_BASE + OVLTRADE_EP_MARKET
draw_inventory_screen   = OVL_WINDOW_BASE + OVLTRADE_EP_INVENTORY
draw_buy_screen         = OVL_WINDOW_BASE + OVLTRADE_EP_BUY
draw_sell_screen        = OVL_WINDOW_BASE + OVLTRADE_EP_SELL
draw_equip_screen       = OVL_WINDOW_BASE + OVLEQUIP_EP_EQUIP

; Title music data lives in chip-RAM bank 1 at $5000 (physical $0001_5000).
; The 45GS02 player reads via 32-bit indirect through a 4-byte ZP pointer.
TITLE_MUSIC_BANK   = $01
TITLE_MUSIC_ADDR   = $5000

; Ship blueprints in bank 1 starting at $2000. See render.asm for the
; per-blueprint offsets and the blueprint_cache buffer.
SHIP_BLUEPRINTS_BANK = $01
SHIP_BLUEPRINTS_ADDR = $2000
SHIP_BLUEPRINTS_SIZE = $202D            ; body bytes: bank-1 $2000-$402C
SHIP_BLUEPRINTS_STAGE_ADDR = $D000      ; header/body land at bank-1 $D000-$F02E


;---------------------------------------------------------------------------------------
; show_* routines -- ensure the right overlay is paged in, then tail-call
; its entry slot in the window.
;---------------------------------------------------------------------------------------
show_status_screen:
        jsr update_commander_condition
        jsr ensure_ovlstat_loaded
        jmp OVL_WINDOW_BASE

show_title_screen:
        jsr ensure_ovltitle_loaded
        jmp OVL_WINDOW_BASE

show_galactic_chart:
        jsr ensure_ovlnav_loaded
        jmp OVL_WINDOW_BASE + OVLNAV_EP_GALACTIC_CHART

show_local_chart:
        jsr ensure_ovlnav_loaded
        jmp OVL_WINDOW_BASE + OVLNAV_EP_LOCAL_CHART

show_system_data_screen:
        jsr ensure_ovlnav_loaded
        jmp OVL_WINDOW_BASE + OVLNAV_EP_SYSTEM_DATA

show_market_screen:
        jsr ensure_ovltrade_loaded
        jmp OVL_WINDOW_BASE + OVLTRADE_EP_MARKET

show_inventory_screen:
        jsr ensure_ovltrade_loaded
        jmp OVL_WINDOW_BASE + OVLTRADE_EP_INVENTORY

show_buy_screen:
        jsr ensure_ovltrade_loaded
        jmp OVL_WINDOW_BASE + OVLTRADE_EP_BUY

show_sell_screen:
        jsr ensure_ovltrade_loaded
        jmp OVL_WINDOW_BASE + OVLTRADE_EP_SELL

show_equip_screen:
        jsr ensure_ovlequip_loaded
        jmp OVL_WINDOW_BASE + OVLEQUIP_EP_EQUIP

show_file_screen:
        lda ovlfile_loaded
        beq _sfs_unavailable
        jsr ensure_ovlfile_loaded
        jmp OVL_WINDOW_BASE + OVLFILE_EP_MENU
_sfs_unavailable:
        rts

show_title_load_commander_screen:
        lda ovlfile_loaded
        beq _stlcs_unavailable
        jsr ensure_ovlfile_loaded
        jmp OVL_WINDOW_BASE + OVLFILE_EP_TITLE_LOAD
_stlcs_unavailable:
        rts

player_death_sequence:
        jsr ensure_ovlfx_loaded
        jmp OVL_WINDOW_BASE + OVLFX_EP_DEATH

launch_tunnel_animation:
        jsr ensure_ovlfx_loaded
        jmp OVL_WINDOW_BASE + OVLFX_EP_LAUNCH_TUNNEL

dock_tunnel_animation:
        jsr ensure_ovlfx_loaded
        jmp OVL_WINDOW_BASE + OVLFX_EP_DOCK_TUNNEL

hyperspace_tunnel_animation:
        jsr ensure_ovlfx_loaded
        jmp OVL_WINDOW_BASE + OVLFX_EP_HYPER_TUNNEL


;---------------------------------------------------------------------------------------
; setup_runtime_map - install the game's permanent MAP state.
;
; The MEGA65 boot map maps blocks $8000, $A000 and $E000 to ROM at $30000+,
; so KERNAL/HYPPO LOAD calls in boot_load_overlays work normally. After the
; boot loader runs we want $8000-$BFFF visible as bank 0 RAM (our resident
; code extends past $8000 and the overlay window lives at OVL_WINDOW_BASE) but $E000
; must still expose KERNAL for the BASIC-restore path on quit.
;
; MAPH=$83: only bit 7 set, keeps block 7 ($E000-$FFFF) mapped to $3E000;
; blocks 4/5/6 unmap to bank 0 RAM ($C000-$DFFF still shows ROMC000 / I/O
; via the legacy banking that takes over for unmapped MAPH blocks).
; MAPL stays cleared so the resident PRG at $2001+ is visible.
;---------------------------------------------------------------------------------------
setup_runtime_map:
        sei
        lda #$00
        tax
        ldy #$00
        ldz #$83
        map
        eom
        rts


;---------------------------------------------------------------------------------------
; fileio_call_low_service - run the commander KERNAL LOAD/SAVE trampoline.
;
; OVLFILE prepares FILEIO_OP / FILEIO_NAME_* and the $0800 commander stage,
; then calls here. We page LOWFILE into $1000-$13FF, let it install a
; boot-style KERNAL/DOS MAP and call KERNAL from below $2000, then return to
; the overlay with LOWGFX left untouched.
;---------------------------------------------------------------------------------------
fileio_call_low_service:
        lda boot_cpu_port_01
        sta FILEIO_BOOT_01
        lda boot_d030
        sta FILEIO_BOOT_D030

        ; Page LOWFILE into $1000-$13FF and execute it. LOWFILE restores the
        ; runtime MAP before returning, so the resident image is visible again.
        lda #$00
        sta $D707
        .byte $80, ATTIC_OVL_MB
        .byte $81, $00
        .byte $00
        .byte $00
        .word LOWFILE_WINDOW_SIZE
        .word ATTIC_LOWFILE_ADDR
        .byte ATTIC_LOWFILE_BANK
        .word LOWFILE_BASE
        .byte $00
        .byte $00
        .word $0000

        jsr LOWFILE_BASE
        rts


;---------------------------------------------------------------------------------------
; ensure_*_loaded - DMA the overlay from its Attic slot into OVL_WINDOW_BASE.
;
; Every show_* call refreshes the window unconditionally; ~4 KB DMA at MEGA65
; 40 MHz / F018B is microseconds.
;---------------------------------------------------------------------------------------
ensure_ovlnav_loaded:
        lda #$00
        sta $D707
        .byte $80, ATTIC_OVL_MB
        .byte $81, $00
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word ATTIC_OVLNAV_ADDR
        .byte ATTIC_OVLNAV_BANK
        .word OVL_WINDOW_BASE
        .byte $00
        .byte $00
        .word $0000
        rts

ensure_ovltrade_loaded:
        lda #$00
        sta $D707
        .byte $80, ATTIC_OVL_MB
        .byte $81, $00
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word ATTIC_OVLTRADE_ADDR
        .byte ATTIC_OVLTRADE_BANK
        .word OVL_WINDOW_BASE
        .byte $00
        .byte $00
        .word $0000
        rts

ensure_ovlequip_loaded:
        lda #$00
        sta $D707
        .byte $80, ATTIC_OVL_MB
        .byte $81, $00
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word ATTIC_OVLEQUIP_ADDR
        .byte ATTIC_OVLEQUIP_BANK
        .word OVL_WINDOW_BASE
        .byte $00
        .byte $00
        .word $0000
        rts

ensure_ovlstat_loaded:
        lda #$00
        sta $D707
        .byte $80, ATTIC_OVL_MB
        .byte $81, $00
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word ATTIC_OVLSTAT_ADDR
        .byte ATTIC_OVLSTAT_BANK
        .word OVL_WINDOW_BASE
        .byte $00
        .byte $00
        .word $0000
        rts

ensure_ovltitle_loaded:
        lda #$00
        sta $D707
        .byte $80, ATTIC_OVL_MB
        .byte $81, $00
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word ATTIC_OVLTITLE_ADDR
        .byte ATTIC_OVLTITLE_BANK
        .word OVL_WINDOW_BASE
        .byte $00
        .byte $00
        .word $0000
        rts

ensure_ovlfx_loaded:
        lda #$00
        sta $D707
        .byte $80, ATTIC_OVL_MB
        .byte $81, $00
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word ATTIC_OVLFX_ADDR
        .byte ATTIC_OVLFX_BANK
        .word OVL_WINDOW_BASE
        .byte $00
        .byte $00
        .word $0000
        rts

ensure_ovlfile_loaded:
        lda #$00
        sta $D707
        .byte $80, ATTIC_OVL_MB
        .byte $81, $00
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word ATTIC_OVLFILE_ADDR
        .byte ATTIC_OVLFILE_BANK
        .word OVL_WINDOW_BASE
        .byte $00
        .byte $00
        .word $0000
        rts


;---------------------------------------------------------------------------------------
; boot_load_overlays - boot-time disk loader.
;
; Called once from main_entry, BEFORE `sei` and before any custom MAP, while
; the default MEGA65 native boot map is in effect (BASIC65 / DOS at $2000-$BFFF,
; KERNAL at $E000-$FFFF) so KERNAL/HYPPO LOAD works normally.
;
; For each overlay we KERNAL-LOAD direct to OVL_WINDOW_BASE (via SETBNK A=0
; which directs KERNAL writes to bank 0 physical RAM regardless of the CPU's
; current MAP), then F018B DMA-copy the body (skipping the 2-byte PRG header)
; into that overlay's Attic slot. Each subsequent overlay's load overwrites
; the previous one's bytes in the window, but the Attic copies persist.
; THEME.BIN is small enough to stage at $0800 and DMA into bank 1. BLUEPRNT is
; staged high in bank 1, then its body is DMA-copied to $2000 so the PRG header
; never lands in the MEGA65/C65 reserved $10000-$11FFF physical range.
; LOWGFX is loaded last through the $0800 staging buffer and DMA-copied to
; $1400, after all KERNAL/HYPPO LOAD calls that might use low RAM as scratch.
; Boot files are mandatory, so LOAD carry retries the current file instead of
; silently continuing with an empty Attic slot or missing LOWGFX.
;---------------------------------------------------------------------------------------
boot_load_overlays:
        ; --- OVLNAV ---
_blo_load_ovlnav:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #ovlnav_name_end - ovlnav_name
        ldx #<ovlnav_name
        ldy #>ovlnav_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVL_WINDOW_BASE
        ldy #>OVL_WINDOW_BASE
        jsr KERNAL_LOAD
        bcs _blo_load_ovlnav
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, ATTIC_OVL_MB
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word OVL_WINDOW_BASE + 2
        .byte $00
        .word ATTIC_OVLNAV_ADDR
        .byte ATTIC_OVLNAV_BANK
        .byte $00
        .word $0000
_blo_skip_ovlnav:

        ; --- OVLTRADE ---
_blo_load_ovltrade:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #ovltrade_name_end - ovltrade_name
        ldx #<ovltrade_name
        ldy #>ovltrade_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVL_WINDOW_BASE
        ldy #>OVL_WINDOW_BASE
        jsr KERNAL_LOAD
        bcs _blo_load_ovltrade
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, ATTIC_OVL_MB
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word OVL_WINDOW_BASE + 2
        .byte $00
        .word ATTIC_OVLTRADE_ADDR
        .byte ATTIC_OVLTRADE_BANK
        .byte $00
        .word $0000
_blo_skip_ovltrade:

        ; --- OVLEQUIP ---
_blo_load_ovlequip:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #ovlequip_name_end - ovlequip_name
        ldx #<ovlequip_name
        ldy #>ovlequip_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVL_WINDOW_BASE
        ldy #>OVL_WINDOW_BASE
        jsr KERNAL_LOAD
        bcs _blo_load_ovlequip
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, ATTIC_OVL_MB
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word OVL_WINDOW_BASE + 2
        .byte $00
        .word ATTIC_OVLEQUIP_ADDR
        .byte ATTIC_OVLEQUIP_BANK
        .byte $00
        .word $0000
_blo_skip_ovlequip:

        ; --- OVLSTAT ---
_blo_load_ovlstat:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #ovlstat_name_end - ovlstat_name
        ldx #<ovlstat_name
        ldy #>ovlstat_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVL_WINDOW_BASE
        ldy #>OVL_WINDOW_BASE
        jsr KERNAL_LOAD
        bcs _blo_load_ovlstat
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, ATTIC_OVL_MB
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word OVL_WINDOW_BASE + 2
        .byte $00
        .word ATTIC_OVLSTAT_ADDR
        .byte ATTIC_OVLSTAT_BANK
        .byte $00
        .word $0000
_blo_skip_ovlstat:

        ; --- OVLTITLE ---
_blo_load_ovltitle:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #ovltitle_name_end - ovltitle_name
        ldx #<ovltitle_name
        ldy #>ovltitle_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVL_WINDOW_BASE
        ldy #>OVL_WINDOW_BASE
        jsr KERNAL_LOAD
        bcs _blo_load_ovltitle
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, ATTIC_OVL_MB
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word OVL_WINDOW_BASE + 2
        .byte $00
        .word ATTIC_OVLTITLE_ADDR
        .byte ATTIC_OVLTITLE_BANK
        .byte $00
        .word $0000
_blo_skip_ovltitle:

        ; --- OVLFX ---
_blo_load_ovlfx:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #ovlfx_name_end - ovlfx_name
        ldx #<ovlfx_name
        ldy #>ovlfx_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVL_WINDOW_BASE
        ldy #>OVL_WINDOW_BASE
        jsr KERNAL_LOAD
        bcs _blo_load_ovlfx
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, ATTIC_OVL_MB
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word OVL_WINDOW_BASE + 2
        .byte $00
        .word ATTIC_OVLFX_ADDR
        .byte ATTIC_OVLFX_BANK
        .byte $00
        .word $0000
_blo_skip_ovlfx:

        ; --- OVLFILE ---
_blo_load_ovlfile:
        lda #0
        sta ovlfile_loaded
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #ovlfile_name_end - ovlfile_name
        ldx #<ovlfile_name
        ldy #>ovlfile_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVL_WINDOW_BASE
        ldy #>OVL_WINDOW_BASE
        jsr KERNAL_LOAD
        bcs _blo_load_ovlfile
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, ATTIC_OVL_MB
        .byte $00
        .byte $00
        .word OVL_WINDOW_SIZE
        .word OVL_WINDOW_BASE + 2
        .byte $00
        .word ATTIC_OVLFILE_ADDR
        .byte ATTIC_OVLFILE_BANK
        .byte $00
        .word $0000
        lda #1
        sta ovlfile_loaded
_blo_skip_ovlfile:

        ; --- BLUEPRNT (ship blueprint data) -> bank 1 $2000 ---
_blo_load_blueprnt:
        lda #SHIP_BLUEPRINTS_BANK
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #blueprnt_name_end - blueprnt_name
        ldx #<blueprnt_name
        ldy #>blueprnt_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<SHIP_BLUEPRINTS_STAGE_ADDR
        ldy #>SHIP_BLUEPRINTS_STAGE_ADDR
        jsr KERNAL_LOAD
        bcs _blo_load_blueprnt
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, $00
        .byte $00
        .byte $00
        .word SHIP_BLUEPRINTS_SIZE
        .word SHIP_BLUEPRINTS_STAGE_ADDR + 2
        .byte SHIP_BLUEPRINTS_BANK
        .word SHIP_BLUEPRINTS_ADDR
        .byte SHIP_BLUEPRINTS_BANK
        .byte $00
        .word $0000
_blo_skip_blueprnt:

        ; --- THEME.BIN (title music) -> bank 1 $5000 ---
_blo_load_theme:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #theme_name_end - theme_name
        ldx #<theme_name
        ldy #>theme_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVERLAY_STAGE_ADDR
        ldy #>OVERLAY_STAGE_ADDR
        jsr KERNAL_LOAD
        bcs _blo_load_theme
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, $00
        .byte $00
        .byte $00
        .word $1000
        .word OVERLAY_STAGE_ADDR + 2
        .byte $00
        .word TITLE_MUSIC_ADDR
        .byte TITLE_MUSIC_BANK
        .byte $00
        .word $0000
_blo_skip_theme:

        ; --- LOWFILE (temporary file-I/O service) -> Attic lowfile slot ---
_blo_load_lowfile:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #lowfile_name_end - lowfile_name
        ldx #<lowfile_name
        ldy #>lowfile_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVERLAY_STAGE_ADDR
        ldy #>OVERLAY_STAGE_ADDR
        jsr KERNAL_LOAD
        bcs _blo_load_lowfile
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, ATTIC_OVL_MB
        .byte $00
        .byte $00
        .word LOWFILE_WINDOW_SIZE
        .word OVERLAY_STAGE_ADDR + 2
        .byte $00
        .word ATTIC_LOWFILE_ADDR
        .byte ATTIC_LOWFILE_BANK
        .byte $00
        .word $0000
_blo_skip_lowfile:

        ; --- LOWGFX (bank-0 low-memory graphics helpers) -> $1400 ---
_blo_load_lowgfx:
        lda #$00
        ldx #$00
        jsr KERNAL_SETBNK
        lda #0
        ldx #$08
        ldy #0
        jsr KERNAL_SETLFS
        lda #lowgfx_name_end - lowgfx_name
        ldx #<lowgfx_name
        ldy #>lowgfx_name
        jsr KERNAL_SETNAM
        lda #$40
        ldx #<OVERLAY_STAGE_ADDR
        ldy #>OVERLAY_STAGE_ADDR
        jsr KERNAL_LOAD
        bcs _blo_load_lowgfx
        lda #$00
        sta $D707
        .byte $80, $00
        .byte $81, $00
        .byte $00
        .byte $00
        .word LOWGFX_BODY_SIZE
        .word OVERLAY_STAGE_ADDR + 2
        .byte $00
        .word LOWGFX_BASE
        .byte $00
        .byte $00
        .word $0000

_blo_done:
        rts


ovlnav_name:    .text "ovlnav"
ovlnav_name_end:
ovltrade_name:  .text "ovltrade"
ovltrade_name_end:
ovlequip_name:  .text "ovlequip"
ovlequip_name_end:
ovlstat_name:   .text "ovlstat"
ovlstat_name_end:
ovltitle_name:  .text "ovltitle"
ovltitle_name_end:
ovlfx_name:     .text "ovlfx"
ovlfx_name_end:
ovlfile_name:   .text "ovlfile"
ovlfile_name_end:
lowfile_name:   .text "lowfile"
lowfile_name_end:
lowgfx_name:    .text "lowgfx"
lowgfx_name_end:
blueprnt_name:  .text "blueprnt"
blueprnt_name_end:
theme_name:     .text "theme.bin"
theme_name_end:

ovlfile_loaded:
        .byte 0
boot_cpu_port_01:
        .byte 0
boot_d030:
        .byte 0
