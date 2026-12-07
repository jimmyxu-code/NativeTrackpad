#!/bin/zsh
ROOT="${0:A:h}"
APP="/Applications/触控板手势.app"
if [[ -d "$APP" ]]; then
  exec open "$APP"
fi
exec open "$ROOT/TrackpadGestures.app"
