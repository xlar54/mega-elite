@echo off
del target\*.d81 2>nul
del target\*.lst 2>nul
del target\*.lbl 2>nul
del target\mega-elite 2>nul
del target\lowgfx 2>nul
del target\lowfile 2>nul
del target\OVL* 2>nul

.\64tass.exe --cbm-prg -a src\lowgfx.asm -l target\lowgfx.lbl -L target\lowgfx.lst -o target\lowgfx
if errorlevel 1 exit /b 1

.\64tass.exe --cbm-prg -a src\lowfile.asm -l target\lowfile.lbl -L target\lowfile.lst -o target\lowfile
if errorlevel 1 exit /b 1

powershell -NoProfile -ExecutionPolicy Bypass -Command "$keep='^(LOWGFX_BASE|LOWGFX_BODY_SIZE|STR_ZP|screen_mode|ssm_mode|set_screen_mode|restore_default_screen|restore_default_palette|draw_petscii|draw_petscii_string|str_ptr|str_row|str_col|str_color|init_bitmap|clear_bitmap|clear_color_ram|plot_x|plot_y|plot_col|bitmap_draw_bank|plot_clip_enabled|plot_clip_left_hi|plot_clip_left_lo|plot_clip_top|plot_clip_bot|plot_clip_right_hi|plot_clip_right_lo|plot_pixel|line_x0|line_y0|line_x1|line_y1|line_col|draw_line|fill_hline|rect_x|rect_y|rect_w|rect_h|rect_col|draw_rect|circ_cx|circ_cy|circ_r|circ_col|draw_circle|elip_cx|elip_cy|elip_rx|elip_ry|elip_col|draw_ellipse)\s*='; Get-Content target\lowgfx.lbl | Where-Object { $_ -match $keep } | Set-Content target\lowgfx_imports.lbl"
if errorlevel 1 exit /b 1

.\64tass.exe --cbm-prg -a src\main.asm -l target\main.lbl -L target\main.lst -o target\mega-elite
if errorlevel 1 exit /b 1

rem Each overlay imports the just-built resident labels, filtered to strip the
rem labels that overlays re-define (resident draw_* aliases and section flags).
rem The same skip-list works for every overlay -- OVLNAV/OVLTRADE re-define the
rem draw_* labels they implement; OVLSTAT re-defines draw_status_screen.
powershell -NoProfile -ExecutionPolicy Bypass -Command "$skip='^(GALACTIC_CHART_CODE|GALACTIC_CHART_DATA|STATUS_SCREEN_CODE|DOCKED_SCREENS_CODE|DOCKED_SCREENS_DATA|draw_status_screen|draw_galactic_chart|draw_local_chart|draw_system_data_screen|draw_market_screen|draw_inventory_screen|draw_buy_screen|draw_sell_screen|draw_equip_screen|draw_chart_distance)\s*='; Get-Content target\main.lbl | Where-Object { $_ -notmatch $skip } | Set-Content target\ovl_nav_imports.lbl"
if errorlevel 1 exit /b 1
.\64tass.exe --cbm-prg -a src\overlays\ovl_nav.asm -l target\ovlnav.lbl -L target\ovlnav.lst -o target\ovlnav
if errorlevel 1 exit /b 1

copy /Y target\ovl_nav_imports.lbl target\ovl_trade_imports.lbl > nul
if errorlevel 1 exit /b 1
.\64tass.exe --cbm-prg -a src\overlays\ovl_trade.asm -l target\ovltrade.lbl -L target\ovltrade.lst -o target\ovltrade
if errorlevel 1 exit /b 1

copy /Y target\ovl_nav_imports.lbl target\ovl_equip_imports.lbl > nul
if errorlevel 1 exit /b 1
.\64tass.exe --cbm-prg -a src\overlays\ovl_equip.asm -l target\ovlequip.lbl -L target\ovlequip.lst -o target\ovlequip
if errorlevel 1 exit /b 1

copy /Y target\ovl_nav_imports.lbl target\ovl_status_imports.lbl > nul
if errorlevel 1 exit /b 1
.\64tass.exe --cbm-prg -a src\overlays\ovl_status.asm -l target\ovlstat.lbl -L target\ovlstat.lst -o target\ovlstat
if errorlevel 1 exit /b 1

copy /Y target\ovl_nav_imports.lbl target\ovl_title_imports.lbl > nul
if errorlevel 1 exit /b 1
.\64tass.exe --cbm-prg -a src\overlays\ovl_title.asm -l target\ovltitle.lbl -L target\ovltitle.lst -o target\ovltitle
if errorlevel 1 exit /b 1

copy /Y target\ovl_nav_imports.lbl target\ovl_fx_imports.lbl > nul
if errorlevel 1 exit /b 1
.\64tass.exe --cbm-prg -a src\overlays\ovl_fx.asm -l target\ovlfx.lbl -L target\ovlfx.lst -o target\ovlfx
if errorlevel 1 exit /b 1

copy /Y target\ovl_nav_imports.lbl target\ovl_file_imports.lbl > nul
if errorlevel 1 exit /b 1
.\64tass.exe --cbm-prg -a src\overlays\ovl_file.asm -l target\ovlfile.lbl -L target\ovlfile.lst -o target\ovlfile
if errorlevel 1 exit /b 1

rem Bank-1 data PRGs (loaded once at boot into MEGA65 bank 1 RAM, not into
rem the overlay window).
rem
rem Ship blueprint data: concatenated SHIPS.bin slices linked at $0000.
rem boot_load_overlays loads into staging then DMA-copies (skipping the PRG
rem header) into bank 1 at $2000.
.\64tass.exe --cbm-prg -a src\bank1\ship_blueprints.asm -L target\blueprnt.lst -o target\blueprnt
if errorlevel 1 exit /b 1

rem Title music data PRG: boot_load_overlays loads to staging at $0800 and
rem DMA-copies the body (skipping the 2-byte PRG header) into bank 1 at $1000.
.\64tass.exe --cbm-prg -a src\bank1\title_theme.asm -L target\theme.lst -o target\theme
if errorlevel 1 exit /b 1

cd target
..\c1541.exe -format "mega-elite,01" d81 mega-elite.d81
..\c1541.exe -attach mega-elite.d81 -write mega-elite mega-elite
..\c1541.exe -attach mega-elite.d81 -write lowgfx lowgfx
..\c1541.exe -attach mega-elite.d81 -write lowfile lowfile
..\c1541.exe -attach mega-elite.d81 -write ovlnav ovlnav
..\c1541.exe -attach mega-elite.d81 -write ovltrade ovltrade
..\c1541.exe -attach mega-elite.d81 -write ovlequip ovlequip
..\c1541.exe -attach mega-elite.d81 -write ovlstat ovlstat
..\c1541.exe -attach mega-elite.d81 -write ovltitle ovltitle
..\c1541.exe -attach mega-elite.d81 -write ovlfx ovlfx
..\c1541.exe -attach mega-elite.d81 -write ovlfile ovlfile
..\c1541.exe -attach mega-elite.d81 -write blueprnt blueprnt
..\c1541.exe -attach mega-elite.d81 -write theme theme.bin
cd ..
