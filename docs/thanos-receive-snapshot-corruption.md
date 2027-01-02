# Thanos Receive: full disk after a memory snapshot

Written 2027-01-02, for Thanos v0.42.5 (Prometheus TSDB v0.309.1).

`thanos-receive-ingestor-default-1` filled its 35 GiB volume on 2026-12-31 and
did not start again. The cause is `--tsdb.memory-snapshot-on-shutdown`. This flag
can make the TSDB use one series number for two different series. After the next
crash, compaction fails each time, the write-ahead log (WAL) is never truncated,
and the disk fills.

## What happens

The WAL stores the labels of a series one time, with a number (the "ref"). After
that, it stores only the ref with each sample.

1. **Clean stop.** Thanos compacts the head into blocks. Then it writes a
   snapshot of the head, which is almost empty. In tenant `ext`, it had 984
   series, and the highest ref was 902540.
2. **Start.** The TSDB loads the snapshot and skips the older checkpoint and WAL
   segments. It does not read the refs in the skipped data. New series get refs
   from 902541, but the skipped data already uses them.
3. **Next checkpoint.** It keeps series records by ref only. The ref is in use, so
   it keeps the old and the new series.
4. **Crash.** A clean stop would write a newer snapshot and hide the problem. A
   crash does not, so the next start replays the checkpoint with both series. The
   second series replaces the first, but the index has the ref two times.
5. **Compaction fails** with `out-of-order series added with label set ...`. It
   fails again at each attempt, so the WAL grows until the disk is full.

The bytes on the disk are correct. The records contradict each other.

## Timeline (UTC)

| Time | Event |
|---|---|
| 2026-12-29 | Clean restart of all ingestors. ingestor-1 starts from a snapshot. |
| 2026-12-30 00:55 | `vmubtkube-a22` runs out of memory. The kernel kills ingestor-1, which used 3.2 GiB with a request of 1 GiB. |
| from 2026-12-30 | Each compaction fails. |
| 2026-12-31 11:55 | The volume is full. The pod goes into `CrashLoopBackOff`. |

ingestor-3 had the same failure for a short time after an out-of-memory kill on
2026-12-26.

## Evidence

- The checkpoints of ingestor-1 had 7,172 refs with two series in `ext`, and
  32,555 in `vmubtkube-a`. The two label sets in each compaction error belong to
  one of these refs.
- A test with the Thanos v0.42.5 TSDB, synthetic data and `SIGKILL` gave the same
  error in 10 of 10 compactions with the flag. Without the flag, it gave none.
- The test also failed with the out-of-order window set to 0, so out-of-order
  ingestion is not the cause.
- Thanos v0.43.0-rc.0 fails in the same way.

## Upstream

The defect is in the Prometheus TSDB. We found no Thanos issue with this cause.
All of these were open on 2027-01-02, unless the table says something else:

| Link | Content |
|---|---|
| [prometheus#20150](https://github.com/prometheus/prometheus/pull/20150) | Fix for this cause: do not use refs again from WAL data that the snapshot start skipped |
| [prometheus#20049](https://github.com/prometheus/prometheus/pull/20049) | Fix for the replay: keep the first series if two have one ref |
| [prometheus#18547](https://github.com/prometheus/prometheus/issues/18547) | Wrong query results because two series in the WAL have one ref (Cortex) |
| [prometheus#20776](https://github.com/prometheus/prometheus/issues/20776) | A start after a crash loads a snapshot that is older than the checkpoint, and loses samples |
| [prometheus#20202](https://github.com/prometheus/prometheus/issues/20202) | Proposal to remove the snapshot feature in Prometheus 4 |
| [thanos#8960](https://github.com/thanos-io/thanos/issues/8960) | Same effect (the disk grows after compaction fails), but a different error |
| [thanos#7455](https://github.com/thanos-io/thanos/issues/7455) | Same compaction error. Closed, attributed to out-of-order ingestion |

## Remove the flag

Without the flag, the TSDB always reads the full WAL, so this cause is gone.

**Cost:** a slower start. In tenant `vmubtkube-a`, the replay took 0.1 to 2.3
seconds from a snapshot. It took 162 and 219 seconds after the two crashes, when
the WAL was read. The startup probe permits 15 minutes. During a restart, the
replication factor of 3 covers one missing ingestor, so restart one at a time.

**Not prevented:** the out-of-memory kills, and a disk that fills because
compaction fails for a different reason.

**Do not only remove the flag and roll out.** The data on the volumes can already
have refs with two series. In the tests, the first start without the flag lost 300
of 800 series from the index, or compaction failed again. Each ingestor must start
one time with an empty data directory:

1. Remove the flag, and set `updateStrategy: OnDelete` so that the merge does not
   restart the pods. This also needs the Argo CD sync option `Replace=true` on the
   StatefulSet, because server-side apply cannot remove the default `rollingUpdate`.
2. For one ingestor at a time, make sure that its finished blocks are uploaded.
   Set the reclaim policy of its volume to `Retain`. Then delete the claim and the
   pod.
3. Before the next one, make sure that the pod is ready, receives samples and has
   uploaded a block.
4. Set `updateStrategy` back to `RollingUpdate` and remove `Replace=true`. Delete the old volumes when you do
   not need them.

Until this is complete, do not restart or evict a healthy ingestor.

## Find it early

- The log of an ingestor has `compaction failed` with `out-of-order series added`,
  or `Overlapping m-map chunks on duplicate series records` at the start.
- `prometheus_tsdb_wal_storage_size_bytes` grows for more than a few hours. The
  normal value is about 2.5 GB in tenant `vmubtkube-a`.
- `ThanosReceiveNoUpload` came 33 hours late, because a small tenant still
  uploaded blocks.
