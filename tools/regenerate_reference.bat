@echo off
rem ----------------------------------------------------------------------------------
rem regenerate_reference.bat - DEVELOPER TOOL, NOT PART OF THE NORMAL BUILD.
rem
rem Regenerates the converted Elite reference under src/generated/ and produces
rem the per-section binaries under target/ (SPRITE.bin, COMLOD.unprot.bin,
rem LODATA.bin, IANTOK.bin, WORDS.bin, SHIPS.bin, ELTA.bin..ELTK.bin).
rem
rem Run this only when:
rem   * temp_c64_elite/ has changed (e.g. fresh upstream pull), OR
rem   * tools/preprocess.py has changed, OR
rem   * you want fresh per-section binaries to .binary into main.asm.
rem
rem The normal build.bat does NOT depend on these outputs.
rem ----------------------------------------------------------------------------------

cd /d "%~dp0\.."

echo.
echo [1/4] Running BeebAsm -> 64tass preprocessor...
python tools\preprocess.py
if errorlevel 1 exit /b 1

echo.
echo [2/4] Assembling each Elite section to its raw binary...
.\64tass.exe --case-sensitive --nostart -o target\sprite.bin -l target\sprite.lbl src\generated\elite-sprites.asm
if errorlevel 1 exit /b 1
.\64tass.exe --case-sensitive --nostart -o target\loader.bin -l target\loader.lbl src\generated\elite-loader.asm
if errorlevel 1 exit /b 1
.\64tass.exe --case-sensitive --nostart -o target\data.bin -l target\data.lbl -L target\data.lst src\generated\elite-data.asm
if errorlevel 1 exit /b 1
.\64tass.exe --case-sensitive --nostart -o target\source.bin -l target\source.lbl -L target\source.lst src\generated\elite-source.asm
if errorlevel 1 exit /b 1

echo.
echo [3/4] Splitting source.bin / data.bin into per-section binaries...
python tools\split_binaries.py
if errorlevel 1 echo (split-verification warnings; continuing)

echo.
echo [4/4] Done. Per-section binaries are in target/, converted source in src/generated/.
echo Cherry-pick from there into src/main.asm or new src/*.asm files as needed.
