#!/bin/sh
# Runs the unit tests, and the integration test when KOREADER_BASE is set.
set -e
cd "$(dirname "$0")"
luajit spec/run.lua readwisebooks.koplugin
if [ -n "$KOREADER_BASE" ]; then
    luajit spec/integration/run.lua readwisebooks.koplugin "$KOREADER_BASE"
else
    echo "(integration test skipped: set KOREADER_BASE=/path/to/koreader-base)"
fi
