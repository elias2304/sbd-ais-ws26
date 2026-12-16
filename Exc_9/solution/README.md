# Exercise 9: The Dashboard, on Demand

## Example Run (Baseline)

In the example (one raw table `logs`, no indexes, queries run on demand):
- **Fast:** NOT MET (`crash report`: `p50 5,000 ms | p95 5,000 ms`, `2,093 ms` alone; `error rate`: `p50 5,000 ms | p95 5,000 ms`, `106 ms` alone; screens stopped after `8 s` because queries piled up).
- **Scales:** NOT MET (`crash report`: `2,039,997` records touched; `error rate`: `2,000,000` records touched; limit is `<= 1,000,000`).
- **Fresh:** MET (`p50 0.0 s | p95 0.1 s`).
- **Correct:** MET (`100.0 %` on both panels).
- **New questions:** MET (`28 ms` and `1,206 ms`).

Where each panel spends its work in the example:
- **Crash report** is a **finding** problem: it scans `2,033,197` values in the filter (`REGEXP_LIKE` on `content` and `severity IN`) just to find `6,800` matching rows.
- **Error rate** is a **counting** problem: it has no `WHERE` clause (`0` values scanned in filter) and reads and counts all `2,000,000` rows every time.

---

## 1. Design Decision

### Chosen Design: Rollup Table (`logs_rollup`) + Raw Table (`logs`)

We keep the plain `logs` table for ad-hoc new questions and add a second realtime table `logs_rollup` on the same Kafka topic `logs` that pre-aggregates records at **write time**:

```python
schema = copy.deepcopy(SCHEMA)
logs = realtime_table(schema)

rollup_schema = copy.deepcopy(ROLLUP_SCHEMA)
logs_rollup = realtime_table(rollup_schema, "interval_start")
logs_rollup["ingestionConfig"] = ROLLUP_INGESTION
logs_rollup["tableIndexConfig"]["noDictionaryColumns"] = ["records"]

TABLES = [(schema, logs), (rollup_schema, logs_rollup)]
```

- **Crash report:** Work happens at **write time** in `logs_rollup` using ingestion transforms (`interval_start = round("timestamp", 10000)` and `crash_user = user_id` for severe crashes, else `''`) and ingestion-time aggregation (`COUNT(*)` stored as `records` with `noDictionaryColumns: ["records"]`). At query time, Pinot only filters `crash_user != ''` and runs `SUM(records)` over a few thousand pre-aggregated rows (`p95 = 29 ms`, `20,148` records touched).
- **Error rate:** Work also happens at **write time** in `logs_rollup`. Millions of raw records collapse into one row per `(interval_start, status, crash_user)`. At query time, Pinot runs `SUM(records)` grouped by `(interval_start, status)` (`p95 = 17 ms`, `10,182` records touched).
- **New questions:** Answered directly from the unchanged raw `logs` table (`17 ms` and `1,491 ms`, both well under `5 s`).

### Rejected Alternative: Indexes Only on `logs` (Architecture A)

We rejected adding inverted and text indexes (`INVERTED_INDEX` + `TEXT_INDEX`) on `logs` without pre-aggregation:
- Indexes only speed up **finding** rows, so they would fix `crash_report`, but `error_rate` has no `WHERE` filter and still has to read and count every single record (`2,000,000+` rows).
- As a result, `error_rate` would still fail **Scales** (`> 1,000,000` records touched) and would consume CPU under 50 refreshing screens.

(Compared to a star-tree index on `logs`, `logs_rollup` also rolls up records immediately in consuming segments, whereas a star-tree is only built once a segment is sealed.)

### Costs and Trade-offs

- **Storage and ingestion:** Pinot reads the Kafka topic `logs` twice (once for `logs`, once for `logs_rollup`). After the check, `logs` stores `2,240,000` raw rows (`428 MB` of sealed segments), while `logs_rollup` stores only `14,007` pre-aggregated rows (none sealed yet, because each of the 4 partitions has well under `100,000` rows).
- **Adding a new panel next month (for example, crashes of any severity):** Because `logs_rollup` bakes the severe-crash rule (`High` or `Critical`) into `crash_user` at write time, it cannot answer crashes of *any* severity. We would have to either change the `crash_user` transform (or add a `severity` dimension) and recreate `logs_rollup` to re-read the topic, create another rollup table, or add a text index on `logs` so the new panel can query the raw records directly.

---

## 2. Inside Pinot

### Query Work Comparison (`ui-stats.png`)

![Pinot Query Console Stats](ui-stats.png)

Comparing the panel that gained the most (`crash_report`) on the `2,240,000`-record log:
- **Example (`logs`):** `timeUsedMs = 2,412 ms`, `numDocsScanned = 14,858`, `numEntriesScannedInFilter = 2,312,497` (`2,327,355` records touched), `totalDocs = 2,240,000`.
- **Our design (`logs_rollup`, shown above):** `timeUsedMs = 20 ms`, `numDocsScanned = 13,707`, `numEntriesScannedInFilter = 14,007` (`27,714` records touched), `totalDocs = 14,007`.

Our `crash_report` query touches **~84x fewer records** (~165x fewer filter scans) and runs **~120x faster**. (`error_rate` also dropped from `2,240,000` docs scanned to `14,007`, about **160x less work**.)

### Execution Plan (`ui-plan.png`)

![Pinot Explain Plan](ui-plan.png)

Reading the plan from the bottom up:
1. `FILTER_FULL_SCAN(operator:NOT_EQ, predicate:crash_user != '')` scans the 4 segments of `logs_rollup`.
2. `DOC_ID_SET` -> `PROJECT(records, crash_user, interval_start)` -> `GROUP_BY(groupKeys:interval_start, crash_user, aggregations:sum(records))`.
3. `COMBINE_GROUP_BY` merges segment results, and `BROKER_REDUCE(havingFilter:sum(records) > '2', limit:100000)` applies the `HAVING` filter and `LIMIT`.

The query still uses `FILTER_FULL_SCAN`, not an index operator. The speedup comes from scanning the pre-aggregated `logs_rollup` table (`14,007` rows) instead of the raw `logs` table (`2,240,000` rows).

### Kafka Offsets in Segments (`ui-segment.png`)

![Pinot Segment Metadata](ui-segment.png)

- **Where Pinot remembers its position:** In each segment's metadata (`segment.realtime.startOffset: "0"` and `segment.realtime.endOffset: "100000"` in sealed segment `logs__0__0__20261215T0747Z`). Pinot does not use a Kafka consumer group; after a restart it resumes after the last sealed segment and re-reads the uncommitted consuming segment.
- **Exercise 7 architecture:** This matches **Architecture B (offsets stored in the data/lake itself)**. The data segment and its Kafka offset range are sealed together as one unit, so offsets cannot drift out of sync with the stored data.

### Late Records Without a Watermark

- **Why no watermark is needed:** Pinot computes panels on demand (**pull**) over all records ingested so far. When a late record arrives (up to 30 s late), Pinot simply adds it to its `interval_start` bucket in `logs_rollup` (and `logs`), and the next query automatically includes it.
- **Cost compared with Exercise 8:** In Exercise 8 (streaming **push**), Spark computes each alert once and pushes it, at the cost of maintaining open window state and waiting for a watermark to finalize intervals. In Pinot (**pull**), there is no watermark or window state to manage, but every refresh of every dashboard screen re-executes the SQL query (costing query CPU), and intervals are never pushed or formally finalized.

---

## 3. Output of `check_all`

```text
tables logs, logs_rollup created; Pinot reads the topic `logs` (2,120,000 records) into them
  ...   1 s  records read: logs: 34,101, logs_rollup: starting
  ...  16 s  records read: logs: 400,000, logs_rollup: 627,535
  ...  31 s  records read: logs: 797,723, logs_rollup: 1,507,764
  ...  47 s  records read: logs: 1,149,692, logs_rollup: 2,120,000
  ...  62 s  records read: logs: 1,727,750, logs_rollup: 2,120,000
  ... all of the topic read after 73 s
   78 s  writing 2,000 live records/s into `logs` for 60 s; from 5 s on, 50 screens refresh the dashboard every 5 s (10 refreshes/s, both panels)
  128 s  450 dashboard refreshes done; waiting for the last answers
  138 s  120,000 live records written (6,018 late); waiting until Pinot has read them

THE CHECK: Pinot read the topic (2,120,000 records before the check) into logs, logs_rollup in 73 s;
           then 120,000 live records in 60 s, 6,018 of them late (by up to 30 s),
           while 50 screens refreshed the dashboard every 5 s (10 refreshes/s, both panels).
THE TRUTH: counted over every live record written, late ones included, in 5 complete 10-second intervals:
           141 problems (crash report) and 15 rows (error rate).

FAST: each panel answers in at most 100 ms (p95), at 10 refreshes/s
  crash report: time per answer, 50 screens refreshing      p50 16 ms | p95 29 ms             MET
    time per answer alone (one query, nothing else running) 25 ms
  error rate: time per answer, 50 screens refreshing        p50 10 ms | p95 17 ms             MET
    time per answer alone (one query, nothing else running) 11 ms

SCALES: each panel touches at most 1,000,000 records per query (scanned to find the rows + read),
        so that it stays fast when the log grows
  crash report: records touched per query                   20,148                            MET
    values scanned to find the rows (filter)                10,182
    records read (the rows found)                           9,966
    values read to count them (aggregate)                   29,898
  error rate: records touched per query                     10,182                            MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           10,182
    values read to count them (aggregate)                   30,546

FRESH: a record counts on the dashboard at most 5 s after it was written (p95)
  delay until a live record counts (error rate)             p50 0.0 s | p95 0.0 s             MET

CORRECT: at least 99 % of the rows of each panel right, late records included
  crash report: rows right                                  141 of 141 (100.0 %)              MET
  error rate: rows right                                    15 of 15 (100.0 %)                MET

NEW QUESTIONS: answered from the table `logs` within 5 s, without changing any table
  what happened to one user? (their last 20 failures)       17 ms                             MET
  which IP addresses caused the most vulnerability alerts?  1,491 ms                          MET

COST: what the tables store
  logs: rows                                                2,240,000
  logs: size of its sealed segments                         428 MB
  logs_rollup: rows                                         14,007
  logs_rollup: size of its sealed segments                  none sealed yet

RESULT: fast | scales | fresh | correct | new questions answered
```
