@echo off
rem Shared launcher. Do not run directly: use start-whpx.bat or start-tcg.bat.
rem Usage: launch.bat whpx^|tcg [noaudio]
rem This file is ASCII only; Chinese messages live in msg\*.txt (UTF-8).
setlocal
chcp 65001 >nul
pushd "%~dp0"

set "MODE=%~1"
if "%MODE%"=="" set "MODE=tcg"
if not defined QEMU_MEMORY set "QEMU_MEMORY=4096"
if not defined QEMU_CPUS set "QEMU_CPUS=4"
if not defined QEMU_DISPLAY set "QEMU_DISPLAY=sdl"

rem 1) QEMU_EXE  2) PATH  3) default install directories
if defined QEMU_EXE goto check_exe
for %%I in (qemu-system-x86_64.exe) do set "QEMU_EXE=%%~$PATH:I"
if defined QEMU_EXE goto check_exe
if exist "%ProgramFiles%\qemu\qemu-system-x86_64.exe" set "QEMU_EXE=%ProgramFiles%\qemu\qemu-system-x86_64.exe"
if defined QEMU_EXE goto check_exe
if exist "%ProgramW6432%\qemu\qemu-system-x86_64.exe" set "QEMU_EXE=%ProgramW6432%\qemu\qemu-system-x86_64.exe"
if not defined QEMU_EXE goto no_qemu
:check_exe
if not exist "%QEMU_EXE%" goto no_qemu

if not exist "profile-disk.img" goto missing
if not exist "OVMF_CODE_4M.fd" goto missing
if not exist "cacerts.esl" goto missing
if not exist "OVMF_VARS_4M.fd" copy /y "OVMF_VARS_4M.template.fd" "OVMF_VARS_4M.fd" >nul
if not exist "OVMF_VARS_4M.fd" goto missing
attrib -r "OVMF_VARS_4M.fd" >nul
attrib -r "profile-disk.img" >nul

set "ACCEL=tcg,thread=multi"
if /i "%MODE%"=="whpx" set "ACCEL=whpx,kernel-irqchip=off"
if defined QEMU_ACCEL_ARGS set "ACCEL=%QEMU_ACCEL_ARGS%"

set "AUDIO=dsound"
if /i "%~2"=="noaudio" set "AUDIO=none"

type "msg\starting.txt"
echo QEMU : "%QEMU_EXE%"
echo ACCEL: %ACCEL%   AUDIO: %AUDIO%

"%QEMU_EXE%" -name "UEFI BROWSER" -machine q35 -accel %ACCEL% ^
 -m %QEMU_MEMORY% -smp %QEMU_CPUS% ^
 -drive if=pflash,format=raw,readonly=on,file=OVMF_CODE_4M.fd ^
 -drive if=pflash,format=raw,file=OVMF_VARS_4M.fd ^
 -drive format=raw,file=profile-disk.img ^
 -device virtio-mouse-pci -device virtio-rng-pci ^
 -netdev user,id=network -device virtio-net-pci,netdev=network,romfile= ^
 -fw_cfg name=etc/edk2/https/cacerts,file=cacerts.esl ^
 -audiodev %AUDIO%,id=audio -device AC97,audiodev=audio ^
 -display %QEMU_DISPLAY% -serial file:serial.log -no-reboot
set "CODE=%ERRORLEVEL%"
if "%CODE%"=="0" goto done
echo.
echo QEMU exit code: %CODE%
type "msg\failed.txt"
pause
goto done

:no_qemu
type "msg\no-qemu.txt"
pause
set "CODE=1"
goto done

:missing
type "msg\missing.txt"
pause
set "CODE=1"

:done
popd
exit /b %CODE%
