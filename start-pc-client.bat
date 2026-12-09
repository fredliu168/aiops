@echo off
setlocal
cd /d "%~dp0desktop_client"
where flutter >nul 2>nul
if errorlevel 1 (
  echo Flutter SDK is required. Install it from https://docs.flutter.dev/get-started/install and add flutter\bin to PATH.
  pause
  exit /b 1
)
if not exist macos goto generate
if not exist windows goto generate
if not exist linux goto generate
goto launch
:generate
flutter create --platforms=macos,windows,linux .
if errorlevel 1 exit /b 1
:launch
flutter pub get
if errorlevel 1 exit /b 1
flutter run -d windows
