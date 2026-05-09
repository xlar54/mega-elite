@echo off
del target\*.d81 2>nul
del target\*.lst 2>nul
del target\*.lbl 2>nul
del target\mega-elite 2>nul
del target\OVL* 2>nul

.\64tass.exe --cbm-prg -a src\main.asm -l target\main.lbl -L target\main.lst -o target\mega-elite
if errorlevel 1 exit /b 1

.\64tass.exe --cbm-prg -a src\overlays\ovl_test.asm -o target\OVLTEST
if errorlevel 1 exit /b 1

.\64tass.exe --cbm-prg -a src\overlays\ovl_docked.asm -l target\ovl_docked.lbl -L target\ovl_docked.lst -o target\OVLDOCK
if errorlevel 1 exit /b 1

cd target
..\c1541.exe -format "mega-elite,01" d81 mega-elite.d81
..\c1541.exe -attach mega-elite.d81 -write mega-elite mega-elite
..\c1541.exe -attach mega-elite.d81 -write OVLTEST OVLTEST
..\c1541.exe -attach mega-elite.d81 -write OVLDOCK OVLDOCK
cd ..
C:\Emulation\Mega65\xmega65.exe -8 C:\Users\scott\repos\mega-elite\target\mega-elite.d81 -hdosvirt true -autoload true
