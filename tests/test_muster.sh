#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Martin J. Gallagher

#
# --muster: draw the work from a binnacle muster pool a wave at a time,
# check each lot back in, until the pool has nothing left to hand out.
# What has to hold is that the pool decides which items and in what order,
# that an item that ran is checked in done and one nothing reached is put
# back, and that a second worker's held items are left strictly alone.
#
# testing-orchestrator does not depend on binnacle, and CI has no `muster` on
# it, so a small faithful double stands in -- the same idea as the fake
# ssh/scp shims. It implements only the contract tx uses (take/done/
# release/status, leases, the ticket's lease header), which is exactly
# what makes it a useful test: it is the pool's side of the conversation.

# shellcheck disable=SC2016
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test_helper.bash"

# A muster test double on PATH. A CSV pool with a lease, and just the
# verbs tx calls. Not binnacle's muster -- the real thing expands ranges,
# reports STUCK items and much else -- but the same wire contract.
install_fake_muster() {
    cat > "$FAKE_BIN/muster" <<'PYEOF'
#!/usr/bin/env python3
import csv, os, sys, time, argparse, random

FIELDS = ["item", "state", "holder", "lease_id", "taken_ts",
          "expires_ts", "done_ts", "attempts", "note"]

def refuse(msg):
    # muster's die(): one line on stderr and exit 2, which tx reads as
    # "nothing was leased" and stops on.
    sys.stderr.write("muster: %s\n" % msg)
    sys.exit(2)

def dur(text):
    # binnacle's parse_duration, rule for rule: '90', '45m', '1h30m',
    # '1.5h'; anything else, or a total of zero, is refused (TX-011).
    units = {"s": 1, "m": 60, "h": 3600, "d": 86400}
    s = str(text).strip().lower()
    if not s:
        refuse("empty duration")
    total, num, seen = 0.0, "", False
    try:
        for ch in s:
            if ch.isdigit() or ch == ".":
                num += ch
            elif ch in units and num:
                total += float(num) * units[ch]
                num, seen = "", True
            else:
                refuse("bad duration: %s" % text)
        if num:
            total += float(num)
            seen = True
    except ValueError:
        refuse("bad duration: %s" % text)
    if not seen:
        refuse("bad duration: %s" % text)
    if total <= 0:
        refuse("duration must be more than zero: %s" % text)
    return total

def read_pool(path):
    if not os.path.exists(path):
        return []
    with open(path, newline="") as fh:
        return [dict(r) for r in csv.DictReader(fh)]

def write_pool(path, rows):
    tmp = path + ".tmp"
    with open(tmp, "w", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=FIELDS)
        w.writeheader()
        for r in rows:
            w.writerow(dict((k, r.get(k, "")) for k in FIELDS))
    os.rename(tmp, path)

def expire(rows, now):
    # An expired lease is not a lease: worked out from the timestamps as
    # the pool is opened, exactly as the real muster does.
    for r in rows:
        if r["state"] == "held" and r["expires_ts"] and \
                float(r["expires_ts"]) <= now:
            r["state"] = "available"
            r["holder"] = r["lease_id"] = r["taken_ts"] = ""
            r["expires_ts"] = ""

def names_in(text):
    out = []
    for line in text.splitlines():
        line = line.split("#", 1)[0]
        for tok in line.replace(",", " ").split():
            out.append(tok)
    return out

def ticket_items(path):
    lease, items = "", []
    with open(path) as fh:
        for line in fh:
            line = line.rstrip("\n")
            if line.startswith("#"):
                parts = line.split()
                if len(parts) >= 3 and parts[1] == "lease":
                    lease = parts[2]
            elif line.strip():
                items.extend(line.split())
    return items, lease

def main():
    # Subparsers, like the real muster: a positional count can then follow
    # the --pool/--quiet flags tx puts first, which a single flat parser
    # rejects as an unrecognized argument.
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="verb")

    def common(p):
        p.add_argument("--pool", default="muster.csv")
        p.add_argument("--quiet", action="store_true")
        p.add_argument("--as", dest="holder", default="")
        return p

    p = common(sub.add_parser("add"))
    p.add_argument("count", nargs="?")
    p = common(sub.add_parser("take"))
    p.add_argument("count", nargs="?")
    p.add_argument("--lease", default="1h")
    p.add_argument("-o", "--output")
    p.add_argument("--item", action="append", default=[])
    for v in ("done", "release"):
        p = common(sub.add_parser(v))
        p.add_argument("count", nargs="?")      # the ticket path
        p.add_argument("--item", action="append", default=[])
    p = common(sub.add_parser("list"))
    p.add_argument("--state", default="any")
    p = common(sub.add_parser("status"))
    p.add_argument("--csv", action="store_true")
    a = ap.parse_args()
    for attr, default in (("lease", "1h"), ("output", None), ("item", []),
                          ("state", "any"), ("csv", False), ("count", None)):
        if not hasattr(a, attr):
            setattr(a, attr, default)
    rows = read_pool(a.pool)
    now = time.time()
    holder = a.holder or "tester@box:1"

    if a.verb == "add":
        have = set(r["item"] for r in rows)
        for name in names_in(a.count or ""):
            if name not in have:
                rows.append({"item": name, "state": "available",
                             "attempts": "0"})
                have.add(name)
        write_pool(a.pool, rows)
        return 0

    expire(rows, now)
    by = dict((r["item"], r) for r in rows)

    if a.verb == "take":
        lease_id = "L%06x" % random.randrange(1 << 24)
        exp = now + dur(a.lease)
        taken = []
        if a.item:
            for name in names_in(" ".join(a.item)):
                r = by.get(name)
                if r and r["state"] == "available":
                    taken.append(r)
        else:
            want = int(a.count) if a.count else 1
            for r in rows:
                if len(taken) >= want:
                    break
                if r["state"] == "available":
                    taken.append(r)
        for r in taken:
            r.update(state="held", holder=holder, lease_id=lease_id,
                     taken_ts="%d" % now, expires_ts="%d" % exp,
                     attempts="%d" % (int(r.get("attempts") or 0) + 1))
        write_pool(a.pool, rows)
        lines = ["# muster ticket (test double) -- %d item(s)" % len(taken),
                 "# lease %s expires %d" % (lease_id, exp)]
        lines += [r["item"] for r in taken]
        text = "\n".join(lines) + "\n"
        if a.output:
            with open(a.output, "w") as fh:
                fh.write(text)
        else:
            sys.stdout.write(text)
        return 0

    if a.verb in ("done", "release"):
        items, lease = (names_in(" ".join(a.item)), "") if a.item \
            else ticket_items(a.count)
        findings = 0
        for name in items:
            r = by.get(name)
            if r is None:
                sys.stderr.write("  UNKNOWN   %s not in the pool\n" % name)
                findings += 1
                continue
            mine = (not lease) or r["lease_id"] == lease
            if a.verb == "done":
                if not mine and r["state"] == "held":
                    sys.stderr.write("  CONFLICT  %s held by %s\n"
                                     % (name, r["holder"]))
                    findings += 1
                r.update(state="done", done_ts="%d" % now, lease_id="",
                         expires_ts="")
            else:
                if r["state"] == "done":
                    continue
                if not mine and r["state"] == "held":
                    sys.stderr.write("  CONFLICT  %s held by %s -- left "
                                     "alone\n" % (name, r["holder"]))
                    findings += 1
                    continue
                r.update(state="available", holder="", lease_id="",
                         taken_ts="", expires_ts="")
        write_pool(a.pool, rows)
        return 1 if findings else 0

    if a.verb == "list":
        w = csv.DictWriter(sys.stdout, fieldnames=FIELDS, lineterminator="\n")
        w.writeheader()
        for r in rows:
            if a.state in ("any", r["state"]):
                w.writerow(dict((k, r.get(k, "")) for k in FIELDS))
        return 0

    if a.verb == "status":
        total = len(rows)
        done = sum(1 for r in rows if r["state"] == "done")
        held = sum(1 for r in rows if r["state"] == "held")
        avail = total - done - held
        if a.csv:
            sys.stdout.write("pool,total,done,held,available,done_pct,stuck\n")
            pct = "%.2f" % (100.0 * done / total) if total else ""
            sys.stdout.write("%s,%d,%d,%d,%d,%s,0\n"
                             % (os.path.basename(a.pool), total, done, held,
                                avail, pct))
        else:
            pct = int(round(100.0 * done / total)) if total else 0
            sys.stdout.write("  PROGRESS   %d of %d done (%d%%), %d held, "
                             "%d available\n" % (done, total, pct, held, avail))
        return 0

    sys.stderr.write("fake muster: unknown verb %s\n" % a.verb)
    return 2

sys.exit(main())
PYEOF
    chmod +x "$FAKE_BIN/muster"
}

# A plan whose job records that it ran, over NAME... Echoes the plan path.
sweep_plan() {
    plan_for --run 'echo "$TX_HOST" > "$TX_OUT/who"' --tag pool \
             --timeout 30 -- "$@"
}

# A pool file at $TEST_TMPDIR/pool.csv holding the named items.
make_pool() {
    muster add "$*" --pool "$TEST_TMPDIR/pool.csv" > /dev/null
    echo "$TEST_TMPDIR/pool.csv"
}

# ---- the pool is drawn down, once each ------------------------------------

t_every_pool_item_is_run_and_checked_in_done() {
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b c d e)"
    plan="$(sweep_plan a b c d e)"
    run_tx run --plan "$plan" --muster "$pool" --batch 2 --start-in 1 \
        --no-skew-check -d results --quiet
    assert_status 0 "$RUN_RC"
    for h in a b c d e; do
        assert_file_exists "results/pool~$h~out~who" "$h was never run"
    done
    # muster's own last word: everything done.
    assert_eq "pool.csv,5,5,0,0,100.00,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
}

t_a_pool_bigger_than_the_batch_takes_several_waves() {
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b c d e f g)"
    plan="$(sweep_plan a b c d e f g)"
    run_tx run --plan "$plan" --muster "$pool" --batch 3 --start-in 1 \
        --no-skew-check -d results --quiet
    assert_status 0 "$RUN_RC"
    assert_eq "7" "$(find results -name 'pool~*~out~who' | wc -l | tr -d ' ')"
    # Three waves (3+3+1), and one directory for the lot.
    assert_contains "$RUN_OUT" "wave 3"
    assert_contains "$RUN_OUT" "in 3 waves"
}

t_a_batch_bigger_than_the_pool_is_one_wave() {
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b)"
    plan="$(sweep_plan a b)"
    run_tx run --plan "$plan" --muster "$pool" --batch 50 --start-in 1 \
        --no-skew-check -d results --quiet
    assert_status 0 "$RUN_RC"
    assert_eq "2" "$(find results -name 'pool~*~out~who' | wc -l | tr -d ' ')"
}

# ---- the pool decides the work; the plan is the address book --------------

t_pool_items_the_plan_does_not_name_are_still_run() {
    # The point of a pool over --batch: the work is not the plan's host
    # list. An item the plan does not name is reached at its own address.
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b c d e)"
    plan="$(sweep_plan a b)"          # the plan names only two of the five
    run_tx run --plan "$plan" --muster "$pool" --batch 2 --start-in 1 \
        --no-skew-check -d results --quiet
    assert_status 0 "$RUN_RC"
    assert_eq "5" "$(find results -name 'pool~*~out~who' | wc -l | tr -d ' ')"
    assert_file_exists "results/pool~e~out~who" "an unnamed pool item was dropped"
    assert_eq "pool.csv,5,5,0,0,100.00,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
}

# ---- checking back in: done if it ran, back if it did not -----------------

t_an_item_that_ran_is_done_and_the_report_agrees() {
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b c)"
    plan="$(sweep_plan a b c)"
    run_tx run --plan "$plan" --muster "$pool" --batch 3 --start-in 1 \
        --no-skew-check -d results --quiet
    assert_status 0 "$RUN_RC"
    assert_contains "$RUN_OUT" "checking 3 item(s) back in as done"
    assert_eq "3" "$(muster list --pool "$pool" --state "done" | tail -n +2 | wc -l | tr -d ' ')"
}

t_items_nothing_reached_go_back_not_done() {
    # --no-deploy leaves no agent to arm, so no wave can start and nothing
    # runs. Those items must return to the pool for another worker, not be
    # reported done -- a benchmark that never happened is not a pass.
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b c)"
    plan="$(sweep_plan a b c)"
    run_tx run --plan "$plan" --muster "$pool" --batch 2 --start-in 1 \
        --no-skew-check --no-deploy -d results --quiet
    assert_status 1 "$RUN_RC" "nothing ran, so it is worth an exit code"
    assert_contains "$RUN_OUT" "putting 3 item(s) back"
    # Back to available, none done, and the attempt is recorded.
    assert_eq "pool.csv,3,0,0,3,0.00,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
    assert_contains "$(muster list --pool "$pool")" "a,available"
}

t_a_wave_that_cannot_be_cleaned_is_counted() {
    # The clean after a wave used to be fire-and-forget. A host it left as
    # it was is worth an exit code now -- and changes nothing about the
    # check-in: the item ran, so it is done.
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b)"
    plan="$(sweep_plan a b)"
    mkdir -p "$FAKE_ROOT/a$TX_REMOTE_DIR"
    echo mine > "$FAKE_ROOT/a$TX_REMOTE_DIR/notes.txt"
    run_tx run --plan "$plan" --muster "$pool" --batch 1 --start-in 1 \
        --no-skew-check -d results --clean --quiet
    assert_status 1 "$RUN_RC" "a wave that could not be cleaned is worth an exit code"
    assert_contains "$RUN_OUT" "REFUSED"
    assert_eq "pool.csv,2,2,0,0,100.00,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
    assert_no_file "$FAKE_ROOT/b$TX_REMOTE_DIR" "b should be cleaned"
}

# ---- a shared pool: another worker's items are left alone -----------------

t_items_another_worker_holds_are_left_alone() {
    # The whole reason the pool is worth more than a longer --batch: many
    # workers draw from it and never collide. If somebody else holds two
    # of the four, tx runs the other two and does not touch theirs.
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b c d)"
    plan="$(sweep_plan a b c d)"
    # Another worker leases a and b under a long lease and never finishes.
    muster take --item a,b --pool "$pool" --as other@box:9 --lease 2h \
        -o "$TEST_TMPDIR/theirs.txt" > /dev/null
    run_tx run --plan "$plan" --muster "$pool" --batch 10 --start-in 1 \
        --no-skew-check -d results --quiet
    assert_status 0 "$RUN_RC"
    # tx ran exactly the two it could take.
    assert_eq "2" "$(find results -name 'pool~*~out~who' | wc -l | tr -d ' ')"
    assert_file_exists "results/pool~c~out~who"
    assert_file_exists "results/pool~d~out~who"
    assert_no_file "results/pool~a~out~who" "tx ran an item another worker held"
    # a and b are still held by the other worker; only c and d are done.
    assert_eq "pool.csv,4,2,2,0,50.00,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
}

t_an_empty_pool_runs_nothing() {
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool)"               # add nothing
    : > "$pool"                       # a pool with not even a header
    muster add "" --pool "$pool" > /dev/null 2>&1 || true
    plan="$(sweep_plan a b)"
    run_tx run --plan "$plan" --muster "$pool" --batch 2 --start-in 1 \
        --no-skew-check -d results --quiet
    assert_status 0 "$RUN_RC"
    assert_contains "$RUN_OUT" "nothing"
    assert_eq "0" "$(find results -name 'pool~*~out~who' 2>/dev/null | wc -l | tr -d ' ')"
}

t_the_pools_own_status_is_printed_at_the_end() {
    # tx does not paraphrase how much is left -- that is muster's number,
    # and a second opinion from a tool that has only seen what it was
    # handed would be a worse one. So it prints the pool's own page.
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b c)"
    plan="$(sweep_plan a b c)"
    run_tx run --plan "$plan" --muster "$pool" --batch 3 --start-in 1 \
        --no-skew-check -d results --quiet
    assert_contains "$RUN_OUT" "PROGRESS"
    assert_contains "$RUN_OUT" "3 of 3 done"
}

# ---- a lease that lapses mid-sweep (TX-009) --------------------------------

t_a_lapsed_lease_does_not_end_the_sweep() {
    # TX-004's adversarial pass, suspect 3. down1 cannot start, so it is
    # held to be put back at the end. Its 1s lease lapses while a runs,
    # and the next take hands it straight back: tx held it rather than run
    # it twice, found nothing fresh in that take, and ended the sweep with
    # b to f still available and never run. A take that hands back only
    # what this sweep has already seen is not an empty pool.
    install_fake_ssh
    install_fake_muster
    host_down down1
    pool="$(make_pool down1 a b c d e f)"
    plan="$(sweep_plan down1 a b c d e f)"
    run_tx run --plan "$plan" --muster "$pool" --batch 1 --lease 1s \
        --start-in 1 --no-skew-check -d results --quiet
    assert_status 1 "$RUN_RC" "down1's wave did not start, which is worth an exit code"
    for h in a b c d e f; do
        assert_file_exists "results/pool~$h~out~who" "$h was left in the pool, never run"
    done
    assert_contains "$RUN_OUT" "came back with a lapsed lease"
    # Every reachable item done, and down1 back in the pile for somebody
    # else: nothing left held.
    assert_eq "pool.csv,7,6,0,1,85.71,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
    assert_contains "$(muster list --pool "$pool")" "down1,available"
}

t_a_lapsed_item_is_released_once_under_its_own_lease() {
    # The same sweep's check-in. down1 was held twice, under two leases,
    # and was put back twice: "putting 2 item(s) back" for one item, and
    # the release under the first lease drew a CONFLICT naming tx's own
    # second one. It is one item, released once, under the lease it is
    # held by now.
    #
    # The timing is the test. The double truncates a lease to whole
    # seconds, so a 2s lease lasts between 1s and 2s. a's wave, armed 3s
    # ahead, always outlasts down1's first lease; and with nothing after
    # a, the sweep ends a fraction of a second after taking down1 back,
    # inside its new lease. Released under the old one, it would draw the
    # CONFLICT -- with a 1s lease the new one could lapse first, and the
    # old release then went through and hid the bug.
    install_fake_ssh
    install_fake_muster
    host_down down1
    pool="$(make_pool down1 a)"
    plan="$(sweep_plan down1 a)"
    run_tx run --plan "$plan" --muster "$pool" --batch 1 --lease 2s \
        --start-in 3 --no-skew-check -d results --quiet
    assert_contains "$RUN_OUT" "came back with a lapsed lease"
    assert_contains "$RUN_OUT" "putting 1 item(s) back"
    assert_not_contains "$RUN_OUT" "CONFLICT"
    assert_eq "pool.csv,2,1,0,1,50.00,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
}

t_an_item_still_running_stays_left_to_its_lease() {
    # A wave that stops waiting with a host still working leaves its item
    # to its lease: putting it back would hand a running host to the next
    # worker. When that lease lapses and the pool hands the item back, tx
    # holds it under the new lease and leaves it to that one the same
    # way, rather than putting it back at the end with what never ran.
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool slow a b)"
    plan="$(plan_for --run '[ "$TX_HOST" = slow ] && sleep 8; echo "$TX_HOST" > "$TX_OUT/who"' \
            --tag pool --timeout 30 -- slow a b)"
    # The wait is cut to 4s, so slow is still working when it runs out.
    RUN_OUT="$(python3 - "$(dirname "$TX")" run --plan "$plan" \
        --muster "$pool" --batch 1 --lease 1s --start-in 1 \
        --no-skew-check -d results --quiet 2>&1 <<'PY'
import sys, time
sys.path.insert(0, sys.argv[1])
import tx
tx._wait_deadline = lambda args, plan: time.time() + 4
sys.exit(tx.main(sys.argv[2:]))
PY
)"
    RUN_RC=$?
    assert_status 1 "$RUN_RC" "a wave whose wait ran out is worth an exit code"
    assert_contains "$RUN_OUT" "leaving 1 item(s) still running to their lease"
    assert_contains "$RUN_OUT" "came back with a lapsed lease"
    assert_file_exists "results/pool~a~out~who" "a was never run"
    assert_file_exists "results/pool~b~out~who" "b was never run"
    assert_not_contains "$RUN_OUT" "putting" \
        "an item still running was put back for the next worker"
}

t_a_pool_item_taken_by_name_can_start_with_a_dash() {
    # After a take that hands back only lapsed items, the next is taken by
    # name. An item that starts with '-' is never run, but it is still
    # taken, and as a separate argument muster read it as an option and
    # stopped the sweep. It is taken as --item=NAME, refused and put back.
    install_fake_ssh
    install_fake_muster
    host_down down1
    printf '%s\n' 'item,state,holder,lease_id,taken_ts,expires_ts,done_ts,attempts,note' \
        'down1,available,,,,,,0,' 'a,available,,,,,,0,' \
        '-oProxyCommand=true,available,,,,,,0,' 'b,available,,,,,,0,' \
        > "$TEST_TMPDIR/pool.csv"
    plan="$(sweep_plan down1 a b)"
    run_tx run --plan "$plan" --muster "$TEST_TMPDIR/pool.csv" --batch 1 \
        --lease 1s --start-in 1 --no-skew-check -d results --quiet
    assert_status 1 "$RUN_RC"
    assert_not_contains "$RUN_OUT" "could not be read or written"
    assert_contains "$RUN_OUT" "not running pool item '-oProxyCommand=true'"
    assert_file_exists "results/pool~b~out~who" "b was never run"
    pool="$(muster list --pool "$TEST_TMPDIR/pool.csv")"
    assert_contains "$pool" "a,done"
    assert_contains "$pool" "b,done"
}

# ---- a --lease shorter than a wave (TX-011) --------------------------------
#
# sweep_plan's job has a 30s timeout and no setup or teardown, so with
# --batch 2 and --start-in 1 one wave can take 1.03s of arming, the 30s
# timeout and the minute tx waits on top: 91.03s, printed as 1m31s. The
# smallest whole-minute lease that covers it is 2m, and the default tx sets
# is twice the wave and five minutes more: 482s.

# The sweep's own account: its waves, what it checked in or put back, its
# totals and the pool's last word. Timings, byte counts and the clock
# differ between any two runs, so they are not part of it.
sweep_summary() {
    printf '%s\n' "$1" | grep -e '=== wave' -e 'back in as done' \
        -e 'putting' -e 'hosts finished:' -e 'covered' -e '^\[tx\] every' \
        -e 'nothing available' -e 'PROGRESS'
}

t_a_short_lease_warns_once_and_changes_nothing() {
    install_fake_ssh
    install_fake_muster
    # The same sweep twice, over two pools: once with no --lease, once
    # with one far shorter than a wave (but long enough not to lapse
    # under a job that only echoes).
    muster add "a b c d e" --pool "$TEST_TMPDIR/plain.csv" > /dev/null
    muster add "a b c d e" --pool "$TEST_TMPDIR/short.csv" > /dev/null
    plan="$(sweep_plan a b c d e)"
    run_tx run --plan "$plan" --muster "$TEST_TMPDIR/plain.csv" --batch 2 \
        --start-in 1 --no-skew-check -d plain --quiet
    local plain_rc="$RUN_RC" plain_out="$RUN_OUT"
    run_tx run --plan "$plan" --muster "$TEST_TMPDIR/short.csv" --batch 2 \
        --lease 45s --start-in 1 --no-skew-check -d short --quiet
    # Warned once, over three waves, and before the first of them.
    assert_eq "1" "$(printf '%s\n' "$RUN_OUT" | grep -c 'WARNING: --lease')" \
        "a short lease should be warned about exactly once"
    assert_eq "WARNING" "$(printf '%s\n' "$RUN_OUT" \
        | grep -o -m1 -e 'WARNING' -e '=== wave 1')" \
        "the warning should come before the first wave"
    assert_contains "$RUN_OUT" "--lease 45s is shorter than one wave can take (1m31s)"
    assert_contains "$RUN_OUT" "Give --lease 2m or more"
    assert_contains "$RUN_OUT" "twice the wave and five minutes more (482s)"
    assert_contains "$RUN_OUT" "in 3 waves"
    # And nothing else differs: the exit status, the items done, what was
    # collected, and the sweep's own account of it.
    assert_status "$plain_rc" "$RUN_RC" "the warning changed the exit status"
    assert_eq "$(muster status --pool "$TEST_TMPDIR/plain.csv" --csv | tail -1 | cut -d, -f2-)" \
        "$(muster status --pool "$TEST_TMPDIR/short.csv" --csv | tail -1 | cut -d, -f2-)" \
        "the warning changed what the pool records as done"
    assert_eq "$(cd plain && find . -name 'pool~*' | sort)" \
        "$(cd short && find . -name 'pool~*' | sort)" \
        "the warning changed what was collected"
    assert_eq "$(sweep_summary "$plain_out")" "$(sweep_summary "$RUN_OUT")" \
        "the warning changed what the sweep did"
    assert_contains "$(sweep_summary "$RUN_OUT")" "5 of 5 hosts finished: 5 passed"
}

t_a_long_enough_lease_or_none_does_not_warn() {
    install_fake_ssh
    install_fake_muster
    plan="$(sweep_plan a b)"
    # 2m covers 1m31s; 1h30m is muster's two-unit form, read the same way.
    for lease in 2m 1h30m 91.04; do
        muster add "a b" --pool "$TEST_TMPDIR/$lease.csv" > /dev/null
        run_tx run --plan "$plan" --muster "$TEST_TMPDIR/$lease.csv" \
            --batch 2 --lease "$lease" --start-in 1 --no-skew-check \
            -d "r$lease" --quiet
        assert_status 0 "$RUN_RC"
        assert_not_contains "$RUN_OUT" "WARNING" "--lease $lease covers the wave"
        assert_eq "pool.csv,2,2,0,0,100.00,0" \
            "$(muster status --pool "$TEST_TMPDIR/$lease.csv" --csv | tail -1 \
               | sed "s/^$lease.csv/pool.csv/")"
    done
    muster add "a b" --pool "$TEST_TMPDIR/none.csv" > /dev/null
    run_tx run --plan "$plan" --muster "$TEST_TMPDIR/none.csv" --batch 2 \
        --start-in 1 --no-skew-check -d none --quiet
    assert_status 0 "$RUN_RC"
    assert_not_contains "$RUN_OUT" "WARNING" "tx's own lease always covers the wave"
}

t_the_lease_reader_reads_what_muster_reads() {
    # Each form muster's parse_duration accepts, and the ones it refuses
    # (None), with what binnacle's muster (447f55f) makes of them. Where
    # binnacle is installed, every one is also put to the real thing.
    # Then the boundary: a lease exactly the length of the wave is enough,
    # and a hair less is not.
    out="$(python3 - "$(dirname "$TX")" <<'PY'
import argparse, collections, sys
sys.path.insert(0, sys.argv[1])
import tx
cases = [("90", 90), ("45m", 2700), ("2h", 7200), ("1h30m", 5400),
         ("1.5h", 5400), ("1d", 86400), ("30s", 30), (" 2H ", 7200),
         ("1h1h", 7200), (".5m", 30), ("5.", 5), ("1h30", 3630),
         ("0", None), ("0s", None), ("", None), ("  ", None), ("h", None),
         ("5x", None), ("1.2.3h", None), (".", None), ("-5", None),
         ("1 h", None), ("1e3", None), ("inf", None), ("1hm", None),
         ("m5", None)]
bad = []
for text, want in cases:
    got = tx.lease_seconds(text)
    if got != want:
        bad.append("%r: tx reads %r, muster %r" % (text, got, want))
try:
    from binnacle import muster
except ImportError:
    muster = None
if muster is not None:
    import contextlib, io
    for text, _want in cases:
        try:
            with contextlib.redirect_stderr(io.StringIO()):
                real = muster.parse_duration(text)
        except SystemExit:
            real = None
        if tx.lease_seconds(text) != real:
            bad.append("%r: tx reads %r, binnacle's muster %r"
                       % (text, tx.lease_seconds(text), real))
Plan = collections.namedtuple("Plan", "setup teardown timeout")
plan = Plan(setup="make", teardown="", timeout=30.0)
args = argparse.Namespace(batch=2, start_in=1.0, lease="")
wave = tx._muster_wave_bound(args, plan)
for lease, warns in (("%rs" % wave, False), ("%rs" % (wave - 0.001), True),
                     ("", False), ("5x", False), ("0", False)):
    args.lease = lease
    if bool(tx.muster_lease_warning(args, plan)) != warns:
        bad.append("--lease %r against a %rs wave: warned %s"
                   % (lease, wave, not warns))
print("\n".join(bad) or "ok")
PY
)"
    assert_eq "ok" "$out"
}

t_a_lease_tx_cannot_read_is_left_to_muster() {
    # tx does not second-guess a lease it cannot read: no warning, and
    # muster's own refusal is what stops the sweep, before anything runs.
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b)"
    plan="$(sweep_plan a b)"
    run_tx run --plan "$plan" --muster "$pool" --batch 2 --lease 5x \
        --start-in 1 --no-skew-check -d results --quiet
    assert_status 2 "$RUN_RC" "muster refusing the lease stops the sweep"
    assert_not_contains "$RUN_OUT" "WARNING"
    assert_contains "$RUN_OUT" "bad duration: 5x"
    assert_eq "pool.csv,2,0,0,2,0.00,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
    assert_no_file "results/pool~a~out~who" "a ran under a lease muster refused"
}

# ---- what --stop-on-fail counts as a failed wave (TX-007) --------------------

t_stop_on_fail_stops_taking_after_a_failed_job() {
    # A job that ran and failed is still checked in done -- it is a
    # measurement -- but its wave failed, so no more is taken from the pool.
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b c)"
    plan="$(plan_for --run 'exit 3' --tag pool --timeout 30 -- a b c)"
    run_tx run --plan "$plan" --muster "$pool" --batch 1 --start-in 1 \
        --no-skew-check -d results --stop-on-fail --quiet
    assert_status 1 "$RUN_RC"
    assert_contains "$RUN_OUT" "--stop-on-fail: wave 1 failed (1 exited non-zero)"
    assert_contains "$RUN_OUT" "not taking any more from the pool"
    assert_not_contains "$RUN_OUT" "=== wave 2" "the sweep should have stopped"
    # a ran, so it is done; b and c were never taken, and wait in the pool.
    assert_eq "pool.csv,3,1,0,2,33.33,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
}

t_stop_on_fail_goes_on_past_a_failed_teardown_in_a_pool() {
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b c)"
    plan="$(plan_for --run 'echo "$TX_HOST" > "$TX_OUT/who"' \
            --teardown 'exit 5' --tag pool --timeout 30 -- a b c)"
    run_tx run --plan "$plan" --muster "$pool" --batch 1 --start-in 1 \
        --no-skew-check -d results --stop-on-fail --quiet
    assert_status 0 "$RUN_RC"
    assert_not_contains "$RUN_OUT" "--stop-on-fail:"
    assert_eq "pool.csv,3,3,0,0,100.00,0" \
        "$(muster status --pool "$pool" --csv | tail -1)"
}

# ---- the flag's own guardrails --------------------------------------------

t_muster_needs_a_batch_size() {
    install_fake_muster
    run_tx run --muster pool.csv --start-in 1
    assert_status 2 "$RUN_RC"
    assert_contains "$RUN_OUT" "needs --batch"
}

t_muster_and_resume_do_not_go_together() {
    run_tx run --muster pool.csv --batch 3 --resume
    assert_status 2 "$RUN_RC"
    assert_contains "$RUN_OUT" "do not go together"
}

t_a_lease_muster_refuses_is_named_as_refused() {
    # muster refusing the argument is not a pool it could not read or
    # write, which is what tx used to say. muster's own words come first,
    # then tx's line names the verb, the exit and what was left undone.
    install_fake_ssh
    install_fake_muster
    pool="$(make_pool a b)"
    plan="$(sweep_plan a b)"
    run_tx run --plan "$plan" --muster "$pool" --batch 1 --lease=-5m \
        --start-in 1 --no-skew-check -d results --quiet
    assert_status 2 "$RUN_RC"
    assert_contains "$RUN_OUT" "bad duration: -5m"
    assert_contains "$RUN_OUT" "muster refused the take (exit 2; what it said is above): nothing was leased and nothing was run"
    assert_not_contains "$RUN_OUT" "could not be read or written"
    assert_eq "0" "$(find results -name 'pool~*~out~who' 2>/dev/null | wc -l | tr -d ' ')" \
        "nothing ran"
}

t_a_lease_without_a_pool_is_refused() {
    run_tx run --lease 2h
    assert_status 2 "$RUN_RC"
    assert_contains "$RUN_OUT" "without --muster"
}

echo "muster"
run_test "every pool item is run and done"     t_every_pool_item_is_run_and_checked_in_done
run_test "a pool bigger than the batch"        t_a_pool_bigger_than_the_batch_takes_several_waves
run_test "a batch bigger than the pool"        t_a_batch_bigger_than_the_pool_is_one_wave
run_test "the pool decides the work"           t_pool_items_the_plan_does_not_name_are_still_run
run_test "an item that ran is done"            t_an_item_that_ran_is_done_and_the_report_agrees
run_test "items nothing reached go back"       t_items_nothing_reached_go_back_not_done
run_test "an uncleaned wave is counted"        t_a_wave_that_cannot_be_cleaned_is_counted
run_test "another worker's items are left"     t_items_another_worker_holds_are_left_alone
run_test "an empty pool runs nothing"          t_an_empty_pool_runs_nothing
run_test "the pool's own status is printed"    t_the_pools_own_status_is_printed_at_the_end
run_test "a lapsed lease does not end it"      t_a_lapsed_lease_does_not_end_the_sweep
run_test "a lapsed item is released once"      t_a_lapsed_item_is_released_once_under_its_own_lease
run_test "a running item stays left"           t_an_item_still_running_stays_left_to_its_lease
run_test "an item by name can start with -"    t_a_pool_item_taken_by_name_can_start_with_a_dash
run_test "a short lease warns once"           t_a_short_lease_warns_once_and_changes_nothing
run_test "a long enough lease does not warn"  t_a_long_enough_lease_or_none_does_not_warn
run_test "the lease reads as muster reads it" t_the_lease_reader_reads_what_muster_reads
run_test "an unreadable lease is muster's"    t_a_lease_tx_cannot_read_is_left_to_muster
run_test "stop-on-fail: a failed job"          t_stop_on_fail_stops_taking_after_a_failed_job
run_test "stop-on-fail: not a teardown"        t_stop_on_fail_goes_on_past_a_failed_teardown_in_a_pool
run_test "muster needs a batch size"           t_muster_needs_a_batch_size
run_test "muster and resume are exclusive"     t_muster_and_resume_do_not_go_together
run_test "a lease without a pool is refused"   t_a_lease_without_a_pool_is_refused
run_test "a lease muster refuses is named"     t_a_lease_muster_refuses_is_named_as_refused
report_tests
