#!/bin/sh
set -eu
cd "$(dirname "$0")/desktop_client"
if ! command -v flutter >/dev/null 2>&1; then
  downloaded_flutter="$HOME/Downloads/flutter/bin"
  if [ -x "$downloaded_flutter/flutter" ]; then
    PATH="$downloaded_flutter:$PATH"
    export PATH
  else
    echo "Flutter SDK is required. Install it from https://docs.flutter.dev/get-started/install and add flutter/bin to PATH." >&2
    exit 1
  fi
fi
if [ ! -d macos ] || [ ! -d windows ] || [ ! -d linux ]; then
  flutter create --platforms=macos,windows,linux .
fi
flutter pub get
flutter run -d linux
