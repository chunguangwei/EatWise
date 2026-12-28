#!/usr/bin/env bash
# Run from any directory. Keep Flutter builds and tests serialized.
set -euo pipefail
cd "$(dirname "$0")/../.."
export PATH="$PWD/.tooling/flutter/bin:$PATH"
cd eatwise_app
export TZ=UTC
dart format --output=none --set-exit-if-changed lib/features/record test/features/record
dart analyze --fatal-infos --fatal-warnings
flutter test --no-pub --test-randomize-ordering-seed="${RECORD_SEED:-170}" test/features/record
flutter test --no-pub
