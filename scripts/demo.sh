#!/bin/bash
# Demo mode for screenshots: made-up temperatures, power and processes; nothing real is paused or changed.
# Builds a debug copy ("Paella Demo", its own settings) and opens it beside the real app.
#
#   scripts/demo.sh [calm|limiting|hot|game] [en|es|…] [system|light|dark]
#
# Defaults: limiting, the system language, the system appearance. The menu also opens in a floating
# panel (so it can be captured without the menu bar); quit it from its menu.
set -euo pipefail
cd "$(dirname "$0")/.."
SCENARIO="${1:-limiting}"
LANG_CODE="${2:-}"
LOOK="${3:-system}"
APP="dist/Paella Demo.app"

CONFIG=debug BUNDLE_ID=com.guzman.Paella.demo APP="$APP" VERSION="${VERSION:-demo}" scripts/bundle.sh >/dev/null
pkill -f "$APP/Contents/MacOS/Paella" 2>/dev/null && sleep 0.5 || true

ARGS=(-appearance "$LOOK")
# Language, and number format to match (°C and 12.8 W in English, 12,8 W in Spanish).
if [ -n "$LANG_CODE" ]; then
  case "$LANG_CODE" in en) LOCALE=en_GB ;; es) LOCALE=es_ES ;; pt-BR) LOCALE=pt_BR ;; zh-Hans) LOCALE=zh_CN ;; *) LOCALE="${LANG_CODE}_$(echo "$LANG_CODE" | tr a-z A-Z)" ;; esac
  ARGS+=(-AppleLanguages "($LANG_CODE)" -AppleLocale "$LOCALE")
fi
open -n "$APP" --env PAELLA_DEMO="$SCENARIO" --args "${ARGS[@]}"
echo "Paella Demo: $SCENARIO ${LANG_CODE:-(system language)} $LOOK"
