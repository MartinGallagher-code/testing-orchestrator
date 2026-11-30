#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

#
# The harness itself (TX-012): run_test's per-test time limit, and the
# parts --shard and -j split the suite into.
#
# A test that has finished must leave nothing of its watchdog behind. It
# once left the watchdog's `sleep "$limit"` running, which held the test
# file's output open for the whole limit, so every file read through a
# pipe -- as run_tests.sh and the mutation checks read them -- took a
# minute longer than its tests, and each of test_mutations.sh's checks
# took a minute however quick its test was. And a test that hangs must
# still be stopped at its limit and reported as timed out.
#
# The parts must run every test exactly once between them, and a -j run
# must still fail, and show all of a failing file's output, when one does.
#
# Each test writes small test files of its own and runs them the way
# run_tests.sh does. They source $TX_TEST_HELPER when it is set, and
# $TX_TEST_RUNNER stands in for run_tests.sh, so test_mutations.sh can run
# these tests against copies of either with a fix taken back out.

# The helper is deliberately not declared with `# shellcheck source=`:
# following it makes every test function below look unreachable, since
# run_test invokes them by name.
# The small test files' bodies are single-quoted on purpose: they are
# written out to run later, not expanded here, which is SC2016's warning.
# shellcheck disable=SC2016

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.bash"

HELPER="${TX_TEST_HELPER:-$REPO_ROOT/tests/test_helper.bash}"
RUNNER="${TX_TEST_RUNNER:-$REPO_ROOT/tests/run_tests.sh}"

# inner_as NAME LINE... -- $TEST_TMPDIR/NAME.sh, a test file of its own that
# sources the helper under test, runs LINE... and reports. Prints its path.
# It forgets TX_TEST_ONLY and TX_ONLY: they name tests of *this* file (the
# mutation checks pick one that way), and would skip every test in it.
inner_as() {
    local f="$TEST_TMPDIR/$1.sh"; shift
    {
        printf 'unset TX_TEST_ONLY TX_ONLY\n'
        printf 'source %q\n' "$HELPER"
        printf '%s\n' "$@"
        printf 'report_tests\n'
    } > "$f"
    printf '%s\n' "$f"
}

# inner_file LINE... -- the same, as $TEST_TMPDIR/inner.sh.
inner_file() {
    inner_as inner "$@"
}

# passes OUTPUT -- the labels OUTPUT reports as passed, one a line, sorted.
passes() {
    printf '%s\n' "$1" | sed -n 's/^    PASS  //p' | sort
}

# sleep_shim -- $TEST_TMPDIR/shim/sleep, a `sleep` that adds its pid to
# $TEST_TMPDIR/sleeps and then becomes the real one, pid and all, so a test
# can tell whether any sleep started during a run is still alive. (A test's
# own sleeps end with it; any still running are the watchdog's.) Put the
# directory on PATH for the one command that should use it.
sleep_shim() {
    local real
    real="$(command -v sleep)"
    mkdir -p "$TEST_TMPDIR/shim"
    {
        printf '#!/usr/bin/env bash\n'
        printf 'echo "$$" >> %q\n' "$TEST_TMPDIR/sleeps"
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
    sleep_shim
    f="$(inner_file "${QUICK[@]}")"
    PATH="$TEST_TMPDIR/shim:$PATH" TX_TEST_TIMEOUT=12 \
        bash "$f" > "$TEST_TMPDIR/inner.out" 2>&1
    assert_status 0 "$?" "the quick file passes"
    alive="$(still_alive)"
    [ -z "$alive" ] || fail "a sleep the watchdog started outlived its test:$alive"
}

# The same for tests that end at once, and they end in seconds between
# them. Their watchdog is told to stop while it is still starting: a
# watchdog that only killed the sleep whose pid it knew left one behind for
# about two tests in five on a four-CPU machine, and under bash 5.1 the
# TERM itself is now and then lost, which once cost the whole limit.
t_tests_that_end_at_once_leave_no_sleep() {
    local f alive start took
    sleep_shim
    f="$(inner_file 'instant() { :; }' \
                    'for i in $(seq 50); do run_test "instant $i" instant; done')"
    start=$SECONDS
    PATH="$TEST_TMPDIR/shim:$PATH" TX_TEST_TIMEOUT=12 \
        bash "$f" > "$TEST_TMPDIR/inner.out" 2>&1
    assert_status 0 "$?" "fifty instant tests pass"
    took=$((SECONDS - start))
    [ "$took" -lt 30 ] || fail "fifty instant tests took ${took}s: a watchdog waited out its 12s limit"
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

# ---- the parts of a run ------------------------------------------------------

# Seven tests, so that three parts are uneven.
SEVEN=('ok() { :; }')
for n in 1 2 3 4 5 6 7; do SEVEN+=("run_test \"test $n\" ok"); done

# The three parts of a file run each of its tests once: none twice, and
# none left out.
t_the_parts_of_a_file_run_each_test_once() {
    local f i out all=""
    f="$(inner_file "${SEVEN[@]}")"
    for i in 1 2 3; do
        out="$(TX_TEST_SHARD="$i/3" bash "$f" 2>&1)"
        assert_status 0 "$?" "part $i of 3 passes"
        assert_contains "$out" "ran:    $(( i == 1 ? 3 : 2 ))" "part $i runs its share"
        all="$all$(passes "$out")
"
    done
    assert_eq "$(printf 'test %d\n' 1 2 3 4 5 6 7)" \
        "$(printf '%s' "$all" | sort)" "the parts between them, each test once"
    out="$(TX_TEST_SHARD=4/3 bash "$f" 2>&1)"
    assert_status 2 "$?" "there is no part 4 of 3"
    assert_contains "$out" "want I/N, with I from 1 to N"
}

# A part is a share of this file's tests. A test that runs another test
# file inside itself, as every mutation check does, runs all of that one.
t_a_part_does_not_reach_into_a_test() {
    local f out
    f="$(inner_file 'nested() { [ -z "${TX_TEST_SHARD:-}" ]; }' \
                    'run_test "nested" nested')"
    out="$(TX_TEST_SHARD=1/1 bash "$f" 2>&1)"
    assert_status 0 "$?" "a test sees no TX_TEST_SHARD"
    assert_contains "$out" "PASS  nested"
}

# -j runs every test of every file once, and reports each file once, in
# the order given, with its counts added up across the parts.
t_jobs_run_every_test_once() {
    local a b out
    a="$(inner_as alpha "${SEVEN[@]}")"
    b="$(inner_as beta 'ok() { :; }' 'run_test "beta 1" ok' 'run_test "beta 2" ok')"
    out="$(TX_TEST_JOBS_UNISOLATED=1 bash "$RUNNER" -j 3 "$a" "$b" 2>&1)"
    assert_status 0 "$?" "a -j run of passing files passes"
    assert_eq "$(printf '%s\n' 'beta 1' 'beta 2'; printf 'test %d\n' 1 2 3 4 5 6 7)" \
        "$(passes "$out")" "every test once"
    assert_eq "==> alpha.sh|==> beta.sh" \
        "$(printf '%s\n' "$out" | grep '^==> ' | paste -sd'|' -)" "each file once, in order"
    assert_contains "$out" "  ran:    7
  passed: 7
  failed: 0"
    assert_contains "$out" "Test files passed: 2"
}

# A file that fails in one part fails the whole -j run, and the output of
# the part it failed in is shown whole.
t_jobs_show_a_failure_whole() {
    local a b out
    a="$(inner_as alpha 'ok() { :; }' \
        'bad() { echo "the first line of why" >&2; echo "the last line of why" >&2; false; }' \
        'run_test "fine" ok' 'run_test "broken" bad' 'run_test "fine too" ok')"
    b="$(inner_as beta 'ok() { :; }' 'run_test "beta" ok')"
    out="$(TX_TEST_JOBS_UNISOLATED=1 bash "$RUNNER" -j 2 "$a" "$b" 2>&1)"
    assert_status 1 "$?" "a -j run with a failing file fails"
    assert_contains "$out" "    FAIL  broken"
    assert_contains "$out" "--- full output, part 2 of 2 ---"
    assert_contains "$out" "the first line of why
the last line of why
    FAIL  broken (rc=1)" "the failing part's output, in one piece"
    assert_contains "$out" "Test files failed: 1
  alpha.sh"
}

echo "harness"
run_test "a quick file through a pipe returns" t_a_quick_file_through_a_pipe_returns_at_once
run_test "a finished test leaves no sleep"     t_a_finished_test_leaves_no_sleep_running
run_test "instant tests leave no sleep"        t_tests_that_end_at_once_leave_no_sleep
run_test "a hung test stops at its limit"      t_a_hung_test_is_stopped_at_its_limit
run_test "a test ignoring TERM is killed"      t_a_test_that_ignores_term_is_killed
run_test "the parts run each test once"        t_the_parts_of_a_file_run_each_test_once
run_test "a part does not reach into a test"   t_a_part_does_not_reach_into_a_test
run_test "-j runs every test once"             t_jobs_run_every_test_once
run_test "-j shows a failure whole"            t_jobs_show_a_failure_whole
report_tests
