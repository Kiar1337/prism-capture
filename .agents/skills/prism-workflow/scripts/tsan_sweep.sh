#!/usr/bin/env bash
# Runs the test suite under Thread Sanitizer for the weekly soak.
#
# Xcode 27.3's sanitizer can crash by itself: its mach_vm_deallocate wrapper releases memory before
# clearing its own bookkeeping, so a malloc on another thread can hit unmapped bookkeeping
# (SEGV in __tsan::MetaMap). Only that exact crash is retried, at most twice. Race reports, test
# failures and every other error fail at once. Remove the retry once Xcode fixes the order.
set -uo pipefail

MAX_ATTEMPTS=3
LOG="tsan-output.log"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

is_sanitizer_crash() {
    grep -q "ERROR: ThreadSanitizer: SEGV" "$1" \
        && grep -Eq '^ *#0 __tsan::MetaMap::' "$1" \
        && ! grep -Eq 'WARNING: ThreadSanitizer|✘' "$1"
}

start=$SECONDS
status="FAIL"
attempt=1
while :; do
    swift test --sanitize=thread --scratch-path .build-tsan 2>&1 | tee "$LOG"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -eq 0 ] && ! grep -q "WARNING: ThreadSanitizer" "$LOG"; then
        status="PASS"
        break
    fi
    if [ "$attempt" -ge "$MAX_ATTEMPTS" ] || ! is_sanitizer_crash "$LOG"; then
        break
    fi
    cp "$LOG" "tsan-output-crash-${attempt}.log"
    echo "==> Thread Sanitizer itself crashed (attempt $attempt of $MAX_ATTEMPTS); retrying."
    attempt=$((attempt + 1))
done

{
    echo ""
    echo "**Thread Sanitizer:** $status ($((SECONDS - start))s, $((attempt - 1)) retries after sanitizer crashes)"
} >> "$SUMMARY"
echo "Thread Sanitizer: $status, attempts: $attempt"
[ "$status" = "PASS" ]
