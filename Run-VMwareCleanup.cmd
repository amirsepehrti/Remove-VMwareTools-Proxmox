@echo off
title VMware Tools Cleanup (ESXi to Proxmox)

rem ------------------------------------------------------------------
rem  Double-click launcher for Remove-VMwareTools-Proxmox.ps1
rem  - Auto-requests Administrator rights (UAC prompt)
rem  - Bypasses PowerShell execution policy
rem  - Keeps the window open so the report can be read
rem  Keep this .cmd in the SAME folder as the .ps1 file.
rem ------------------------------------------------------------------

rem --- Self-elevate to Administrator if not already ---
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

cd /d "%~dp0"

if not exist "%~dp0Remove-VMwareTools-Proxmox.ps1" (
    echo.
    echo ERROR: Remove-VMwareTools-Proxmox.ps1 was not found next to this file.
    echo Make sure both files are in the same folder.
    echo.
    pause
    exit /b 1
)

cls
echo ============================================================
echo   VMware Tools cleanup for a VM migrated to Proxmox
echo ============================================================
echo.
echo This removes leftover VMware Tools services, drivers,
echo registry entries and files from this machine.
echo.
echo Drivers that are still in use by your current disk or
echo network are PROTECTED and will NOT be touched, so Windows
echo keeps working normally.
echo.
echo A log file and a report will be saved to the C:\ drive.
echo.
echo ============================================================
echo.

choice /c YN /n /m "Continue? Press [Y] for Yes or [N] for No: "
if errorlevel 2 (
    echo.
    echo Cancelled. Nothing was changed.
    echo.
    pause
    exit /b
)

echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Remove-VMwareTools-Proxmox.ps1" -Force -NoPause

echo.
echo ============================================================
echo   FINISHED. Please REBOOT this virtual machine now.
echo ============================================================
echo.
pause
