#!/bin/bash
# Run ClipKeep's logic tests (tests.swift). CI runs this before
# building the app; a failure here fails the whole run.
#
# The test runner is built from a copy of main.swift with the
# app entry stripped (everything from the "// MARK: - Main"
# line to the end of the file), so tests.swift's @main is the
# only entry point. An earlier version relied on a -D flag +
# #if guard to compile the entry out; CI's compiler kept
# seeing the entry anyway, so the strip is mechanical now.
#
# On failure the first compiler errors / failed checks are
# also emitted as GitHub Actions ::error:: annotations, so
# the cause is visible in the check summary (and via the
# check-runs annotations API) without opening the job log.
cd "$(dirname "$0")"

sed '/^\/\/ MARK: - Main/,$d' main.swift > .tests-main.swift
LOG="$(mktemp)"
trap 'rm -f .tests-main.swift clipkeep-tests "$LOG"' EXIT

# Emit up to 10 lines matching $1 from the log as annotations.
annotate() {
    grep -E "$1" "$LOG" | head -n 10 | while IFS= read -r line; do
        esc="$(printf '%s' "$line" | cut -c1-500 | sed 's/%/%25/g')"
        echo "::error::$esc"
    done
}

if ! swiftc -parse-as-library -O -o clipkeep-tests .tests-main.swift tests.swift \
    -framework Cocoa -framework Carbon -framework ApplicationServices \
    -framework Vision -framework UniformTypeIdentifiers -framework ImageIO \
    -framework AuthenticationServices -framework Security \
    -framework Network -framework CoreImage >"$LOG" 2>&1; then
    cat "$LOG"
    annotate 'error:'
    exit 1
fi
cat "$LOG"

if ! ./clipkeep-tests >"$LOG" 2>&1; then
    cat "$LOG"
    annotate '^(FAIL:|  expected:|  actual:)'
    exit 1
fi
cat "$LOG"
