# Exercise 8: The Crash Report, Live

## Example Run (Baseline)

In the example (5 s watermark, `append` output mode):
- **On-call engineer:** served (`p50 = 9.0 s`, `p95 = 13.3 s`, limit is `<= 20 s`).
- **Operations team:** NOT served (`87.8 %` correct, limit is `>= 99 %`, with `49` missing rows and `31` wrong counts).

Why: 5 % of the log records arrive up to 30 s late. Because the example only waits 5 s before closing an interval, Spark drops records that arrive more than 5 s late, causing missing problems and counts that are too low.

---

## 1. Architecture Decision

### Chosen Architecture: B (Alert early, correct later)

```python
def start_query():
    records = read_stream().withWatermark("event_time", "30 seconds")
    return write_alerts(crash_report(records), mode="update")
```

### Why Architecture B

- **Serves both teams with one simple stream:**
  - **On-call engineer (`<= 20 s` at p95):** Because output mode is `update`, Spark emits an alert in the very next micro-batch as soon as a user has more than 2 severe crashes. It does not wait for the 30 s watermark. In our check, `p50` was `0.0 s` and `p95` was `15.1 s`.
  - **Operations team (`>= 99 %` correct):** Because the watermark is `30 seconds`, Spark keeps each 10-second interval open long enough to include late records (up to 30 s late) and emits updated counts. In our check, `100.0 %` (`643` of `643`) of the rows were correct.
- **Why not A (Wait):** Using `append` with a 30 s watermark makes every alert wait more than 30 s after the interval ends, which fails the 20 s on-call requirement.
- **Why not C (Lambda):** Running both a fast stream and a separate batch job over the lake adds extra code, extra operations, and lets the stream alerts and the batch report disagree.

### Trade-offs and Costs

- **Who waits:** The on-call engineer does not wait for the watermark. The operations team gets the final, complete count only after the 30 s late-record window passes.
- **What every reader of `crash_alerts` must do:** `crash_alerts` is an update stream, not a list of final one-time rows. Every consumer must handle multiple messages for the same key (`interval + user_id`):
  - Alerting consumers (like `pager`) must deduplicate by key so they only notify once.
  - Reporting consumers (like `ops_view`) must overwrite/upsert by key so they keep the latest count.
- **Agreement between alerts and report:** Both teams read from the same `crash_alerts` topic, so there is only one source of truth and no separate batch pipeline that can diverge. The only difference is timing: the on-call engineer sees the initial count when first paged (for example `3`), while the operations view shows the final count (for example `4`) after later crashes arrive.

---

## 2. How the Query Runs in Spark

Spark Structured Streaming executes the query as a loop of **micro-batches**:
1. Read new records from Kafka (`logs`) since the last committed offset.
2. Filter severe crashes and update the `(10s interval, user_id) -> crash_count` counts in **state**.
3. Advance the **watermark** (`max(event_time) - 30 s`) and drop expired intervals from state.
4. Write all rows whose count changed and is `> 2` (`update` mode) to `crash_alerts` via `foreachBatch`.
5. Commit the processed offsets and state to the **checkpoint**.

### Evidence from the Spark UI

#### Query Runs and Restart (`ui-runs.png`)

![Spark UI Completed Streaming Queries](ui-runs.png)

- The top two rows show our Architecture B check: the first run (`Run ID: fe15baec-18b1-4ef9-ade1-3e6f47664647`) stopped with status `FAILED` after the simulated crash at `Latest Batch: 25` (micro-batch 26 threw `SimulatedStop` right after writing to Kafka and before checkpoint commit).
- The second run (`Run ID: 81ae40fd-6855-4582-9779-0b9500a0af48`) ran to `FINISHED` up to `Latest Batch: 84`.
- Both runs share the exact same query **ID** (`0d8fe790-de03-4536-929a-4d9accd11f2a`), while each start gets a new **Run ID**.
- **What the restart reused:** From the checkpoint, Spark reused the query ID, the last committed Kafka offsets (through batch 25), and the saved aggregation state for all open intervals. It then re-processed uncommitted batch 26 and continued without losing state.

#### Alert Delay and Watermark (`ui-delay.png`)

![Spark UI Batch Duration and Global Watermark Gap](ui-delay.png)

- **Batch Duration:** Averages about `1.45 s` (most micro-batches finish in `1.2 s` to `1.8 s`, max `2.44 s`).
- **Global Watermark Gap:** Stays steady around `31.8 s` (almost all batches between `30 s` and `35 s`), matching the `30 seconds` watermark plus roughly one micro-batch duration.
- **Why alert delay is what it is:** Because `update` mode emits rows immediately instead of waiting for the 31.8 s watermark gap, most problems are paged within 1 to 2 seconds of their 3rd crash, which is often before or right when the 10-second interval ends (`p50 = 0.0 s`). Only problems whose 3rd crash itself arrived late have a longer delay, resulting in `p95 = 15.1 s` (still well under `20 s`).

#### State Size and Dropped Late Rows (`ui-state.png`)

![Spark UI State Rows and Late Rows Dropped](ui-state.png)

- **Aggregated Number Of Total State Rows:** Oscillates in a sawtooth pattern between `1,986` and `2,896` rows (average `2,322` rows). Each peak drops by about `600` rows every 10 seconds as Spark evicts intervals older than the 30 s watermark, keeping roughly 3 to 4 open 10-second intervals in memory at any time.
- **Aggregated Number Of Late Rows Dropped By Watermark:** Flat at `0` for the entire run. Because records are at most 30 s late and the watermark gap is about 31.8 s, the query loses zero late records.

### Comparison to Exercise 7

Spark's checkpoint behaves like **Architecture A (State file)** from Exercise 7:
- In each micro-batch, Spark writes the results to Kafka first (`foreachBatch`), and only records the new offsets in the checkpoint *after* the write finishes.
- If a crash happens between writing to Kafka and updating the checkpoint (what `crash_point` simulates), the checkpoint still points to the previous batch. On restart, Spark processes and writes that micro-batch again.
- This gives **at-least-once** delivery: no records are lost, but a crash can produce duplicate (repeat) messages in `crash_alerts`.

---

## 3. The Pager

In our check, `crash_alerts` received `806` messages for the evaluated intervals, and `pager` turned them into `643` pages by ignoring:
- **`19` repeats:** Messages written a second time after the simulated crash and restart, because micro-batch 26 had been written to Kafka before the checkpoint was updated.
- **`144` updates:** New messages for an already-paged `(interval, user_id)` key with a higher `crash_count`, emitted by `update` mode whenever more severe crashes arrived for that same user and interval (either later in the 10-second interval or as late records within the 30 s watermark).

**Without `if key not in paged:`:** The on-call engineer would be paged `806` times instead of `643` times (`163` extra pages for problems they were already notified about): once again for every count increase (3 -> 4 -> 5) and once again for every alert replayed after a crash and restart.

---

## 4. Output of `check_all`

```text
    1 s  query started; writing 2,000 live records/s into `logs`
         watch it in the Spark UI (http://localhost:4040 -> Structured Streaming) and the topic crash_alerts in Kafka UI
   44 s  the query stopped right after writing alerts (simulated crash)
   46 s  query restarted from its checkpoint
  131 s  260,000 records written (13,014 late); waiting until the query has processed them

THE CHECK: 260,000 log records in 130 s, 13,014 of them late (by up to 30 s);
           your query was stopped once and restarted from its checkpoint.
THE TRUTH: 643 problems (a user with more than 2 severe crashes in one 10-second interval) in 8 intervals,
           counted over every record written, late ones included.

ON-CALL ENGINEER: a page at most 20 s after the interval ends, for 95 % of the problems
  delay of the page after the interval ends             p50 0.0 s | p95 15.1 s        MET
  problems paged                                        643 of 643 (100.0 %)
  messages in crash_alerts -> pages                     806 -> 643
    ignored: repeats (written again after the restart)  19
    ignored: updates (a new count, same problem)        144

OPERATIONS TEAM: a correct report, at least 99 % of the rows right, late records included
  rows correct (right problem, right count)             643 of 643 (100.0 %)          MET
    missing: a problem not in the report                0
    wrong count                                         0
    extra: in the report, but not a problem             0
  read from                                             ops_view(messages)

RESULT: on-call engineer served (p95 15.1 s, needs <= 20 s) | operations team served (100.0 % correct, needs >= 99 %)
```
