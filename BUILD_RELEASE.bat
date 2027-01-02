@echo off
setlocal EnableExtensions EnableDelayedExpansion
cd /d "%~dp0"
set "ROOT=%CD%"
set "SRC=%ROOT%\source"
set "STAGE=%ROOT%\release_stage"
set "OUT=%ROOT%\output"
set "DIST=%ROOT%\_dist"
set "BUILD=%ROOT%\_build"

echo ================================================================
echo OMNIFLY REV36 - CLEAN RELEASE BUILDER
echo ================================================================
py -3.12 -c "import struct,sys;sys.exit(struct.calcsize('P')==4)" >nul 2>nul || (echo [HATA] 64-bit Python 3.12 gerekli.& pause & exit /b 1)

rem Pinned versions in a private environment, so every build matches the license list.
set "VENV=%ROOT%\_venv362"
set "PY=%VENV%\Scripts\python.exe"
if not exist "%PY%" py -3.12 -m venv "%VENV%"
if not exist "%PY%" goto :fail
"%PY%" -m pip install --only-binary=:all: -r "%ROOT%\requirements.txt"
if errorlevel 1 goto :fail

call :cleanwork
if not exist "%OUT%" mkdir "%OUT%"
mkdir "%DIST%" "%BUILD%"

echo [1/5] OmniFlyBridge runtime
"%PY%" -m PyInstaller --noconfirm --clean --onedir --windowed --name DroneBridge --collect-all pygame --exclude-module PyInstaller --exclude-module pygame.__pyinstaller --exclude-module pygame.examples --exclude-module pygame.tests --exclude-module pygame.docs --exclude-module setuptools --exclude-module pkg_resources --exclude-module packaging --exclude-module altgraph --exclude-module pefile --exclude-module ordlookup --exclude-module win32ctypes --exclude-module tkinter --exclude-module unittest --exclude-module email --exclude-module html --exclude-module pydoc --distpath "%DIST%" --workpath "%BUILD%\bridge" --specpath "%BUILD%" "%SRC%\omnifly_bridge_rev35.py"
if errorlevel 1 goto :fail

echo [2/5] PanoramaWorker runtime
"%PY%" -m PyInstaller --noconfirm --clean --onedir --windowed --name PanoramaWorker --collect-all PIL --collect-all pi_heif --hidden-import pillow_avif --exclude-module tkinter --exclude-module unittest --exclude-module pydoc --distpath "%DIST%" --workpath "%BUILD%\pano" --specpath "%BUILD%" "%SRC%\omnifly_panorama_worker_rev35.py"
if errorlevel 1 goto :fail

echo [3/5] RBZ staging
mkdir "%STAGE%" "%STAGE%\omnifly" "%STAGE%\omnifly\bin" "%STAGE%\omnifly\drone_flight_rig_icons"
copy /y "%ROOT%\package\omnifly.rb" "%STAGE%\omnifly.rb" >nul
copy /y "%SRC%\omnifly_rev35.rb" "%STAGE%\omnifly\omnifly_rev35.rb" >nul
copy /y "%SRC%\omnifly_performance.rb" "%STAGE%\omnifly\omnifly_performance.rb" >nul
if errorlevel 1 goto :fail
copy /y "%SRC%\omnifly_guard.rb" "%STAGE%\omnifly\omnifly_guard.rb" >nul
if errorlevel 1 goto :fail
xcopy /e /i /y "%DIST%\DroneBridge" "%STAGE%\omnifly\bin\DroneBridge" >nul
xcopy /e /i /y "%DIST%\PanoramaWorker" "%STAGE%\omnifly\bin\PanoramaWorker" >nul
copy /y "%SRC%\omnifly_icons\*.svg" "%STAGE%\omnifly\drone_flight_rig_icons\" >nul
copy /y "%SRC%\omnifly_icons\omnifly.png" "%STAGE%\omnifly\drone_flight_rig_icons\omnifly.png" >nul

rem Rev36 onedir paths: tiny launch shims keep Ruby paths stable.
>"%STAGE%\omnifly\bin\DroneBridge.cmd" echo @start "" /b "%%~dp0DroneBridge\DroneBridge.exe"
>"%STAGE%\omnifly\bin\PanoramaWorker.cmd" echo @"%%~dp0PanoramaWorker\PanoramaWorker.exe" %%*

rem License files and LGPL sources go into the package. The extension does not run them.
rem The unused pygame font (GPL) is removed from the gamepad helper.
for /r "%STAGE%\omnifly\bin\DroneBridge" %%F in (freesansbold.ttf) do if exist "%%F" del /q "%%F"
copy /y "%ROOT%\LICENSE" "%STAGE%\omnifly\LICENSE.txt" >nul
if errorlevel 1 goto :fail
copy /y "%ROOT%\LICENSE.tr.md" "%STAGE%\omnifly\LICENSE.tr.md" >nul
if errorlevel 1 goto :fail
copy /y "%ROOT%\THIRD_PARTY_LICENSES.md" "%STAGE%\omnifly\THIRD_PARTY_LICENSES.md" >nul
if errorlevel 1 goto :fail
xcopy /e /i /y "%ROOT%\licenses" "%STAGE%\omnifly\licenses" >nul
if errorlevel 1 goto :fail
mkdir "%STAGE%\omnifly\licenses\source"
copy /y "%SRC%\omnifly_panorama_worker_rev35.py" "%STAGE%\omnifly\licenses\source\" >nul
if errorlevel 1 goto :fail
copy /y "%SRC%\omnifly_bridge_rev35.py" "%STAGE%\omnifly\licenses\source\" >nul
if errorlevel 1 goto :fail
xcopy /e /i /y "%ROOT%\third_party_sources" "%STAGE%\omnifly\licenses\source\third_party" >nul
if errorlevel 1 goto :fail
"%PY%" -c "import sys,shutil,os;shutil.copy(os.path.join(sys.base_prefix,'LICENSE.txt'),sys.argv[1])" "%STAGE%\omnifly\licenses\python\LICENSE-Windows.txt"
copy /y "%ROOT%\BUILD_RELEASE.bat" "%STAGE%\omnifly\licenses\source\" >nul
copy /y "%ROOT%\requirements.txt" "%STAGE%\omnifly\licenses\source\" >nul
"%PY%" -c "import sys,importlib.metadata as m;print('python=='+sys.version.split()[0]);[print(n+'=='+m.version(n)) for n in ('pyinstaller','pillow','pi-heif','numpy','pygame','pillow-avif-plugin')]" > "%STAGE%\omnifly\licenses\BUILD_VERSIONS.txt"

echo [4/5] RBZ
del /q "%OUT%\OmniFly_Rev36.zip" "%OUT%\OmniFly_Rev36.rbz" 2>nul
powershell -NoProfile -Command "Compress-Archive -Path '%STAGE%\omnifly.rb','%STAGE%\omnifly' -DestinationPath '%OUT%\OmniFly_Rev36.zip' -Force"
if errorlevel 1 goto :fail
ren "%OUT%\OmniFly_Rev36.zip" "OmniFly_Rev36.rbz"

echo [5/5] User package
del /q "%OUT%\OmniFly_Rev36_USER_PACKAGE.zip" 2>nul
powershell -NoProfile -Command "Compress-Archive -Path '%OUT%\OmniFly_Rev36.rbz','%ROOT%\README_USER.txt','%ROOT%\MANIFEST.json','%ROOT%\omnifly_warehouse_icon.png' -DestinationPath '%OUT%\OmniFly_Rev36_USER_PACKAGE.zip' -Force"
if errorlevel 1 goto :fail

rem No dead build/stage directories are left behind.
call :cleanwork
echo BASARILI: output\OmniFly_Rev36.rbz
pause
exit /b 0

:cleanwork
for %%D in ("%DIST%" "%BUILD%" "%STAGE%") do if exist "%%~D" rmdir /s /q "%%~D"
exit /b 0

:fail
echo [HATA] Build basarisiz. Gecici build klasorleri temizleniyor...
call :cleanwork
pause
exit /b 1
