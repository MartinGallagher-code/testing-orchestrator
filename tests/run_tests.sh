#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

#
# Top-level test runner. Discovers every `test_*.sh` next to it and runs
# each as its own bash subprocess, so a fatal error in one file cannot
# take down the rest of the suite.
#
# Usage:
#   tests/run_tests.sh                  # everything
#   tests/run_tests.sh test_plan.sh     # one file
#   tests/run_tests.sh -v               # show each file's full output
#   tests/run_tests.sh --shard 2/3      # the 2nd of every 3 tests in each file
#   tests/run_tests.sh -j 4             # all of it as 4 parts at once
#
# --shard I/N runs one part of N: every file, but only the Ith of every N
# tests in it, so the N parts between them run every test exactly once.
# CI runs the parts as separate jobs.
#
# -j N runs all N parts at once on this machine, each in a pid namespace
# of its own (`unshare`: Linux, as root), and prints the results file by
# file as a single run would. The namespace is not optional: the old code
# the mutation checks put back kills every tx agent on the machine by name,
# which in a shared process table would be the other parts' too. So where
# `unshare` cannot make one, -j stops and says so, and the suite runs as
# one part. (TX_TEST_JOBS_UNISOLATED=1 runs the parts unisolated anyway:
# only for test files that start no agents, as test_harness.sh's do.)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TX="$REPO_ROOT/testing_orchestrator/tx.py"
export REPO_ROOT TX

if [ ! -f "$TX" ]; then
    echo "ERROR: $TX not found" >&2
    exit 2
fi

usage_error() {
    echo "run_tests.sh: $1" >&2
    echo "usage: run_tests.sh [-v] [-j N | --shard I/N] [test_file.sh ...]" >&2
    exit 2
}

# --part DIR I FILE... -- what each part of a -j run does, inside its own
# namespace: run every file, leaving each one's output and status in DIR.
if [ "${1:-}" = "--part" ]; then
    dir="$2" i="$3"; shift 3
    for f in "$@"; do
        name="$(basename "$f")"
        bash "$f" > "$dir/$name.$i.out" 2>&1
        echo "$?" > "$dir/$name.$i.rc"
    done
    exit 0
fi

VERBOSE=0
JOBS=1
SHARD=""
files=()
while [ $# -gt 0 ]; do
    case "$1" in
        -v|--verbose) VERBOSE=1 ;;
        -j|--jobs)
            [ $# -ge 2 ] || usage_error "$1 needs a number"
            JOBS="$2"; shift ;;
        -j*) JOBS="${1#-j}" ;;
        --jobs=*) JOBS="${1#--jobs=}" ;;
        --shard)
            [ $# -ge 2 ] || usage_error "--shard needs I/N"
            SHARD="$2"; shift ;;
        --shard=*) SHARD="${1#--shard=}" ;;
        -*) usage_error "unknown option $1" ;;
        *) files+=("$1") ;;
    esac
    shift
done

case "$JOBS" in
    ''|*[!0-9]*|0*) usage_error "-j wants a whole number of parts, 1 or more" ;;
esac
if [ -n "$SHARD" ]; then
    shard_re='^[1-9][0-9]*/[1-9][0-9]*$'
    if ! [[ $SHARD =~ $shard_re ]] || [ "${SHARD%/*}" -gt "${SHARD#*/}" ]; then
        usage_error "--shard wants I/N, with I from 1 to N"
    fi
    [ "$JOBS" -eq 1 ] || usage_error "-j and --shard do not go together"
fi

if [ ${#files[@]} -eq 0 ]; then
    while IFS= read -r f; do
        files+=("$f")
    done < <(find "$SCRIPT_DIR" -maxdepth 1 -name 'test_*.sh' -type f | sort)
fi

if [ ${#files[@]} -eq 0 ]; then
    echo "No test_*.sh files found in $SCRIPT_DIR" >&2
    exit 2
fi
for k in "${!files[@]}"; do
    [ -f "${files[$k]}" ] || files[k]="$SCRIPT_DIR/${files[$k]}"
done

isolate=()
how=""
if [ "$JOBS" -gt 1 ]; then
    # --kill-child (util-linux 2.32 on): a part stopped takes everything
    # in its namespace with it.
    if unshare --pid --fork --mount-proc --kill-child true > /dev/null 2>&1; then
        isolate=(unshare --pid --fork --mount-proc --kill-child)
        how="each in its own pid namespace"
    elif unshare --pid --fork --mount-proc true > /dev/null 2>&1; then
        isolate=(unshare --pid --fork --mount-proc)
        how="each in its own pid namespace"
    elif [ "${TX_TEST_JOBS_UNISOLATED:-0}" = 1 ]; then
        how="not isolated (TX_TEST_JOBS_UNISOLATED=1)"
    else
        echo "run_tests.sh: -j needs \`unshare --pid --fork --mount-proc\`" \
             "(Linux, as root), and it is not available here." >&2
        echo "  Each part needs a process table of its own: the mutation" \
             "checks kill tx agents by name. Run without -j." >&2
        exit 2
    fi
fi

echo "tx test suite"
echo "  tool:       $TX"
echo "  python:     $(python3 -V 2>&1)"
echo "  test files: ${#files[@]}"
echo "  time limit: ${TX_TEST_TIMEOUT:-60}s per test (TX_TEST_TIMEOUT=0 to disable)"
if [ -n "$SHARD" ]; then
    echo "  part:       ${SHARD%/*} of ${SHARD#*/} (test ${SHARD%/*} of every ${SHARD#*/} in each file)"
fi
if [ "$JOBS" -gt 1 ]; then
    echo "  parts:      $JOBS at once, $how"
fi
echo

file_pass=0
file_fail=0
failed_files=()

# record NAME RC -- count a file as passed or failed.
record() {
    if [ "$2" -eq 0 ]; then
        file_pass=$((file_pass + 1))
    else
        file_fail=$((file_fail + 1))
        failed_files+=("$1")
    fi
}

# count WORD FILE -- the number on a file's report line ("  ran:    3"),
# or 0 when there is none.
count() {
    local n
    n="$(sed -n "s/^  $1: *\\([0-9][0-9]*\\)\$/\\1/p" "$2" | tail -n 1)"
    echo "${n:-0}"
}

if [ "$JOBS" -eq 1 ]; then
    if [ -n "$SHARD" ]; then
        export TX_TEST_SHARD="$SHARD"
    fi
    for f in "${files[@]}"; do
        name="$(basename "$f")"
        echo "==> $name"
        if [ "$VERBOSE" -eq 1 ]; then
            bash "$f"
            rc=$?
        else
            out=$(bash "$f" 2>&1)
            rc=$?
            printf '%s\n' "$out" | sed -n '/^    \(PASS\|FAIL\)/p; /^  ran:/,/^  failed:/p'
            if [ "$rc" -ne 0 ]; then
                echo "--- full output ---"
                printf '%s\n' "$out"
                echo "--- end ---"
            fi
        fi
        record "$name" "$rc"
        echo
    done
else
    work="$(mktemp -d "${TMPDIR:-/tmp}/tx-parts-XXXXXX")"
    pids=()
    trap 'rm -rf "$work"' EXIT
    # A background job ignores ctrl-c, so a run stopped stops its parts.
    trap 'kill ${pids[@]+"${pids[@]}"} 2>/dev/null; exit 130' INT TERM
    for i in $(seq 1 "$JOBS"); do
        # ${isolate[@]+...}: an empty array is "unbound" to bash 3.2's set -u.
        TX_TEST_SHARD="$i/$JOBS" ${isolate[@]+"${isolate[@]}"} \
            bash "$SCRIPT_DIR/run_tests.sh" --part "$work" "$i" "${files[@]}" &
        pids+=($!)
    done
    for p in "${pids[@]}"; do
        wait "$p"
    done
    # Each file once, in order, as a single run prints it: every part's
    # PASS and FAIL lines, the counts added up, and the whole output of any
    # part that failed, in one piece.
    for f in "${files[@]}"; do
        name="$(basename "$f")"
        echo "==> $name"
        rc=0 ran=0 passed=0 failed=0
        for i in $(seq 1 "$JOBS"); do
            o="$work/$name.$i.out"
            [ -f "$o" ] || : > "$o"
            r="$(cat "$work/$name.$i.rc" 2>/dev/null)"
            # A part that left no status never finished the file.
            case "$r" in ''|*[!0-9]*) r=2; echo 2 > "$work/$name.$i.rc" ;; esac
            [ "$r" -eq 0 ] || rc=1
            if [ "$VERBOSE" -eq 1 ]; then
                echo "--- part $i of $JOBS ---"
                cat "$o"
            else
                sed -n '/^    \(PASS\|FAIL\)/p' "$o"
            fi
            ran=$((ran + $(count ran "$o")))
            passed=$((passed + $(count passed "$o")))
            failed=$((failed + $(count failed "$o")))
        done
        if [ "$VERBOSE" -eq 0 ]; then
            printf '  ran:    %d\n  passed: %d\n  failed: %d\n' "$ran" "$passed" "$failed"
            for i in $(seq 1 "$JOBS"); do
                [ "$(cat "$work/$name.$i.rc")" = 0 ] && continue
                echo "--- full output, part $i of $JOBS ---"
                cat "$work/$name.$i.out"
                echo "--- end ---"
            done
        fi
        record "$name" "$rc"
        echo
    done
fi

echo "========================================"
echo "Test files run:    ${#files[@]}"
echo "Test files passed: $file_pass"
echo "Test files failed: $file_fail"
if [ "$file_fail" -ne 0 ]; then
    printf '  %s\n' "${failed_files[@]}"
    exit 1
fi
exit 0
