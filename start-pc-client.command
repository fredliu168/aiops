#!/bin/zsh
set -e
cd "$(dirname "$0")/desktop_client"
if [ -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
if ! command -v flutter >/dev/null 2>&1; then
  downloaded_flutter="$HOME/Downloads/flutter/bin"
  if [ -x "$downloaded_flutter/flutter" ]; then
    export PATH="$downloaded_flutter:$PATH"
  else
    echo "Flutter SDK is required. Install it from https://docs.flutter.dev/get-started/install and add flutter/bin to PATH."
    read -r "?Press Return to close..."
    exit 1
  fi
fi
if [ ! -d macos ] || [ ! -d windows ] || [ ! -d linux ]; then
  flutter create --platforms=macos,windows,linux .
fi
flutter pub get
flutter run -d macos
