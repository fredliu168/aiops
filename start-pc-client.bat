@echo off
setlocal
cd /d "%~dp0desktop_client"
where flutter >nul 2>nul
if errorlevel 1 (
  echo Flutter SDK is required. Install it from https://docs.flutter.dev/get-started/install and add flutter\bin to PATH.
  pause
  exit /b 1
)
if exist windows\runner\main.cpp goto launch
call flutter create --platforms=windows .
if errorlevel 1 exit /b 1
:launch
call flutter pub get
if errorlevel 1 exit /b 1
call flutter run -d windows --no-pub
exit /b %errorlevel%
