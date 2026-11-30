#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

#
# The harness itself: run_test's per-test time limit (TX-012).
#
# A test that has finished must leave nothing of its watchdog behind. It
# once left the watchdog's `sleep "$limit"` running, which held the test
# file's output open for the whole limit, so every file read through a
# pipe -- as run_tests.sh and the mutation checks read them -- took a
# minute longer than its tests, and each of test_mutations.sh's checks
# took a minute however quick its test was. And a test that hangs must
# still be stopped at its limit and reported as timed out.
#
# Each test writes a small test file of its own and runs it the way
# run_tests.sh does. That file sources $TX_TEST_HELPER when it is set, so
# test_mutations.sh can run these tests against a copy of the helper with
# the old watchdog put back.

# The helper is deliberately not declared with `# shellcheck source=`:
# following it makes every test function below look unreachable, since
# run_test invokes them by name.
# The small test files' bodies are single-quoted on purpose: they are
# written out to run later, not expanded here, which is SC2016's warning.
# shellcheck disable=SC2016

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.bash"

HELPER="${TX_TEST_HELPER:-$REPO_ROOT/tests/test_helper.bash}"

# inner_file LINE... -- $TEST_TMPDIR/inner.sh, a test file of its own that
# sources the helper under test, runs LINE... and reports. Prints its path.
# It forgets TX_TEST_ONLY and TX_ONLY: they name tests of *this* file (the
# mutation checks pick one that way), and would skip every test in it.
inner_file() {
    {
        printf 'unset TX_TEST_ONLY TX_ONLY\n'
        printf 'source %q\n' "$HELPER"
        printf '%s\n' "$@"
        printf 'report_tests\n'
    } > "$TEST_TMPDIR/inner.sh"
    printf '%s\n' "$TEST_TMPDIR/inner.sh"
}

# sleep_shim LIMIT -- $TEST_TMPDIR/shim/sleep, a `sleep` that becomes the
# real one, pid and all, after adding its pid to $TEST_TMPDIR/sleeps when it
# was asked for LIMIT seconds -- the watchdog's sleep, not the test's own --
# so a test can tell whether a sleep the watchdog started is still alive.
# Put the directory on PATH for the one command that should use it.
sleep_shim() {
    local real
    real="$(command -v sleep)"
    mkdir -p "$TEST_TMPDIR/shim"
    {
        printf '#!/usr/bin/env bash\n'
        printf '[ "${1:-}" != %q ] || echo "$$" >> %q\n' "$1" "$TEST_TMPDIR/sleeps"
        printf 'exec %q "$@"\n' "$real"
    } > "$TEST_TMPDIR/shim/sleep"
    chmod +x "$TEST_TMPDIR/shim/sleep"
}

# Two tests that take half a second each: long enough that the watchdog has
# certainly started its sleep before the test ends. (A test that ends at
# once can stop the watchdog before it starts one, which proves nothing.)
QUICK=('quick() { sleep 0.5; }' 'run_test "quick 1" quick' 'run_test "quick 2" quick')

# A quick file, read through a pipe as run_tests.sh reads every file, comes
# back as soon as its test is done, not when the limit would have run out.
t_a_quick_file_through_a_pipe_returns_at_once() {
    local f out rc start took
    f="$(inner_file "${QUICK[@]}")"
    start=$SECONDS
    out="$(TX_TEST_TIMEOUT=12 bash "$f" 2>&1)"
    rc=$?
    took=$((SECONDS - start))
    assert_status 0 "$rc" "the quick file passes"
    assert_contains "$out" "PASS  quick 2"
    # The tests take a second between them; twelve is the limit. Anywhere
    # near the limit means the pipe was held open by the watchdog.
    [ "$took" -lt 6 ] || fail "a quick file read through a pipe took ${took}s with a 12s limit: its watchdog held the output open"
}

# still_alive -- the pids in $TEST_TMPDIR/sleeps still running, if any,
# after a few seconds' grace. The watchdog reaps its sleep before it exits,
# so none should be; the grace keeps a loaded runner from flaking. Any left
# are killed, so a failed check leaves nothing behind either.
still_alive() {
    local i p alive=""
    [ -f "$TEST_TMPDIR/sleeps" ] || return 0
    for i in 1 2 3 4 5 6 7 8; do
        alive=""
        while IFS= read -r p; do
            kill -0 "$p" 2>/dev/null && alive="$alive $p"
        done < "$TEST_TMPDIR/sleeps"
        [ -z "$alive" ] && break
        sleep 0.5
    done
    for p in $alive; do kill "$p" 2>/dev/null; done
    printf '%s' "$alive"
}

# Once a file is done, no sleep its watchdogs started is still running.
# The file's output goes to a file here, so nothing waits on it.
t_a_finished_test_leaves_no_sleep_running() {
    local f alive
    sleep_shim 12
    f="$(inner_file "${QUICK[@]}")"
    PATH="$TEST_TMPDIR/shim:$PATH" TX_TEST_TIMEOUT=12 \
        bash "$f" > "$TEST_TMPDIR/inner.out" 2>&1
    assert_status 0 "$?" "the quick file passes"
    assert_file_exists "$TEST_TMPDIR/sleeps" "the watchdog started a sleep"
    alive="$(still_alive)"
    [ -z "$alive" ] || fail "a sleep the watchdog started outlived its test:$alive"
}

# The same for tests that end at once. Their watchdog is told to stop
# while it is still starting its sleep, before it knows the sleep's pid; a
# watchdog that only killed the pid it knew left a sleep behind for about
# four tests in ten here, so fifty of them all but always show it.
t_tests_that_end_at_once_leave_no_sleep() {
    local f alive
    sleep_shim 12
    f="$(inner_file 'instant() { :; }' \
                    'for i in $(seq 50); do run_test "instant $i" instant; done')"
    PATH="$TEST_TMPDIR/shim:$PATH" TX_TEST_TIMEOUT=12 \
        bash "$f" > "$TEST_TMPDIR/inner.out" 2>&1
    assert_status 0 "$?" "fifty instant tests pass"
    alive="$(still_alive)"
    [ -z "$alive" ] || fail "sleeps the watchdog started outlived their tests:$alive"
}

# A test that never ends is still stopped at its limit, and the report
# says it timed out rather than that it failed.
t_a_hung_test_is_stopped_at_its_limit() {
    local f out rc start took
    f="$(inner_file 'hangs() { while :; do sleep 1; done; }' \
                    'run_test "hangs" hangs')"
    start=$SECONDS
    out="$(TX_TEST_TIMEOUT=2 bash "$f" 2>&1)"
    rc=$?
    took=$((SECONDS - start))
    assert_status 1 "$rc" "a file with a hung test fails"
    assert_contains "$out" "FAIL  hangs (timed out after 2s)"
    [ "$took" -lt 12 ] || fail "a test hung past its 2s limit took ${took}s to stop"
}

# One that ignores TERM is killed two seconds later.
t_a_test_that_ignores_term_is_killed() {
    local f out rc start took
    f="$(inner_file "stubborn() { trap '' TERM; while :; do sleep 1; done; }" \
                    'run_test "stubborn" stubborn')"
    start=$SECONDS
    out="$(TX_TEST_TIMEOUT=2 bash "$f" 2>&1)"
    rc=$?
    took=$((SECONDS - start))
    assert_status 1 "$rc" "a file with a stubborn test fails"
    assert_contains "$out" "FAIL  stubborn (timed out after 2s)"
    [ "$took" -lt 12 ] || fail "a test that ignores TERM took ${took}s to stop"
}

echo "harness"
run_test "a quick file through a pipe returns" t_a_quick_file_through_a_pipe_returns_at_once
run_test "a finished test leaves no sleep"     t_a_finished_test_leaves_no_sleep_running
run_test "instant tests leave no sleep"        t_tests_that_end_at_once_leave_no_sleep
run_test "a hung test stops at its limit"      t_a_hung_test_is_stopped_at_its_limit
run_test "a test ignoring TERM is killed"      t_a_test_that_ignores_term_is_killed
report_tests
