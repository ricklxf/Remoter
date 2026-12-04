@echo off
chcp 65001 > nul

REM Pull + Build in one go
REM Usage: double-click to update and rebuild Remoter-WinClient without running two scripts

echo ===== Update Remoter-WinClient (pull + build) =====
echo.

cd /d "%~dp0"

echo [1/2] Pulling latest changes...
git pull
if errorlevel 1 (
    echo       ERROR: git pull failed
    set /p "_=Press Enter to exit..." & ver >nul
    exit /b 1
)
echo       OK: Pull complete
echo.

echo [2/2] Building...
echo.
call "%~dp0build.bat"
