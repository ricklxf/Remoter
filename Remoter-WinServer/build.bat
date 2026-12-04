@echo off
setlocal EnableExtensions
chcp 65001 > nul
:build_start
REM Remoter-WinServer Build Script
REM Usage: Compile Remoter-WinServer project with UI
echo ===== Remoter-WinServer Build Script =====
echo.

REM AppVersion.cs is synced at commit time (pre-commit hook, alongside
REM package.json) - not rewritten here, so a build between commits doesn't
REM touch a tracked file and fight with `git pull`.

REM Kill running process before build
echo [1/7] Stopping running process...
taskkill /F /IM RemoterWin.exe > nul 2>&1
if errorlevel 1 (
    echo       OK: No running process found
) else (
    echo       OK: Old process killed
    timeout /t 2 > nul
)
echo.

REM Check .NET SDK
echo [2/7] Checking .NET SDK...
dotnet --version > nul 2>&1
if errorlevel 1 (
    echo       ERROR: .NET SDK not found, please install .NET 8 SDK
    echo       Download: https://dotnet.microsoft.com/download/dotnet/8.0
    set /p "_=Press Enter to exit..." & ver >nul
    exit /b 1
)
for /f "tokens=*" %%i in ('dotnet --version') do set "DOTNET_VERSION=%%i"
echo       OK: .NET SDK %DOTNET_VERSION% found
echo.

REM Restore NuGet packages
echo [3/7] Restoring NuGet packages...
dotnet restore
if errorlevel 1 (
    echo       ERROR: NuGet restore failed
    set /p "_=Press Enter to exit..." & ver >nul
    exit /b 1
)
echo       OK: NuGet packages restored
echo.

REM Build project (Release)
echo [4/7] Building project (Release)...
dotnet build -c Release
if errorlevel 1 (
    echo       ERROR: Build failed
    set /p "_=Press Enter to exit..." & ver >nul
    exit /b 1
)
echo       OK: Build successful
echo.

REM Build the web client from source first - Remoter-Server/public is
REM gitignored (never committed), so a bare `git pull` never updates it;
REM without rebuilding here, this step below would silently copy whatever
REM stale bundle happened to be sitting there from some earlier manual build.
echo [5/7] Building web client...
set "clientDir=%~dp0..\Remoter-Client"
if exist "%clientDir%\node_modules" (
    pushd "%clientDir%"
    call npm run build:web
    popd
) else (
    echo       WARN: Remoter-Client\node_modules not found, skipping ^(run npm install first^)
)
echo.

REM Copy web directory to output - pulls from Remoter-Server/public, the
REM single source of truth produced by `npm run build:web` in Remoter-Client.
echo [6/7] Copying web directory...
set "outputDir=%~dp0bin\Release\net8.0-windows"
set "webSource=%~dp0..\Remoter-Server\public"
set "webDest=%outputDir%\web"

if not exist "%webSource%" (
    echo       WARN: web build not found at %webSource%
    echo       Run "npm run build:web" in Remoter-Client first
    echo       Skipping web copy
    goto :build_complete
)

if exist "%webDest%" rmdir /S /Q "%webDest%" > nul 2>&1
mkdir "%webDest%" > nul 2>&1
xcopy /E /I /Y "%webSource%" "%webDest%" > nul 2>&1
if errorlevel 1 (
    echo       ERROR: Failed to copy web directory
    set /p "_=Press Enter to exit..." & ver >nul
    exit /b 1
)
echo       OK: Web directory copied to %webDest%
echo.

REM Publish self-contained version (for distribution)
echo [7/7] Publishing self-contained version...
dotnet publish -c Release -r win-x64 --self-contained true -p:PublishSingleFile=false -o publish
if errorlevel 1 (
    echo       WARN: Publish failed, but build succeeded
) else (
    echo       OK: Self-contained version published to publish\ directory
    echo           You can distribute the publish\ directory without .NET Runtime
)
echo.

:build_complete
REM Start the freshly built exe (old instance was already killed in step [1/7])
echo Starting new build...
set "exePath=%outputDir%\RemoterWin.exe"
if exist "%exePath%" (
    start "" "%exePath%"
    timeout /t 2 > nul
    tasklist /FI "IMAGENAME eq RemoterWin.exe" 2>nul | find /I "RemoterWin.exe" > nul
    if not errorlevel 1 (
        echo       OK: Program started successfully
    ) else (
        echo       WARN: Build succeeded but process did not stay running - check %LOCALAPPDATA%\Remoter\logs\remoter.log
    )
) else (
    echo       WARN: Executable not found at %exePath%, skipping auto-start
)
echo.

REM Show output path
echo ===== Build successful! =====
echo.
echo Output path: %outputDir%
echo Executable: RemoterWin.exe
echo.
echo Self-contained package: %~dp0publish\
echo   (Can run without .NET Runtime installed)
echo.
set /p "_=Press Enter to exit..." & ver >nul
