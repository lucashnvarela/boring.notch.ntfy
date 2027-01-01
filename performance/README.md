# Boring Notch performance lab

This macOS toolkit measures a separate Release build against a disposable loopback ntfy server. It never needs a personal ntfy URL, account or topic. The fork and the upstream revision it was based on can be measured with the same collector.

## Quick start

Run from the repository root with Xcode selected, Python 3.10+, Git, Go 1.26+ and the macOS command line tools installed. The initial builds need network access for dependencies. Measurements run in a logged-in desktop session.

```sh
./performance/scripts/server.sh
./performance/scripts/build.sh
./performance/scripts/profile.sh idle ntfy-idle ntfy-multi --duration 65
./performance/scripts/profile.sh ntfy-burst ntfy-heavy ntfy-large ntfy-reads ntfy-recovery
python3 performance/scripts/report.py performance/results/20* --out performance/results/comparison
```

Open `performance/results/comparison/report.html` for the interactive comparison. The same directory contains Markdown and JSON. Pass individual completed session directories instead of the glob to select runs. Use `--repeat 3` on the profile command for a stronger comparison. Alternate scenario order across batches and keep power source, display settings, music playback and other background activity constant.

## What runs

- `server.sh` builds the server from the pinned ntfy v2.41.0 source. The official macOS CLI does not include the server. No globally installed service, Docker, Firebase, billing or Web Push is needed.
- `build.sh [revision]` archives a committed revision into a private work area. It ignores uncommitted changes. Set `SPM_CACHE` to an existing Xcode SourcePackages directory to reuse package checkouts. Build logs and the compiled app stay under `.local/`.
- `prepare.py` modifies only that archive. The profiling identifier is `theboringteam.boringnotch.profiling`. It isolates preferences, helper identifiers, shelf and Keychain names, disables onboarding and automatic updates, and routes encrypted history to a fresh temporary directory with an in-memory key. The app is unsigned for local development. Measurements exclude normal Keychain lookup costs for the history key.
- `profile.sh` runs each scenario in a fresh process. For Ntfy workloads, `stress.py` provisions an authenticated server bound to a dynamic port on 127.0.0.1. Only a temporary user can publish or subscribe to benchmark topics. Server data, authentication configuration and local app history are cleaned up after each run. Profiling-only preferences can remain between runs. The runner manages only its own child processes.
- The runner waits for launch and initial history catch-up on every topic, then warms up for four seconds. The collector samples the app PID once per second. The server and Python process contribute host contention but are excluded from app counters. Avoid other activity during a run.
- `report.py` uses only Python's standard library. The HTML has no remote dependencies. Raw data and reports are ignored by Git. Inspect traces before sharing them since system diagnostics can contain local paths and process metadata.

## Workloads

| Scenario | Default duration | Stimulus |
| --- | ---: | --- |
| idle | 300 s | Ntfy disabled |
| ntfy-idle | 300 s | One idle topic |
| ntfy-multi | 300 s | Twenty idle topics |
| ntfy-normal | 300 s | Five messages, one per minute |
| ntfy-frequent | 75 s | 60 messages at 1/s |
| ntfy-burst | 25 s | 100 messages at 10/s |
| ntfy-heavy | 25 s | 500 messages at 50/s on four topics |
| ntfy-large | 25 s | 100 messages with 3,900-byte bodies |
| ntfy-four | 25 s | Same four-topic workload as ntfy-reads without reads |
| ntfy-reads | 25 s | 100 messages, then the app marks all four topics read |
| ntfy-recovery | 35 s | Restart server, then publish 50 messages |
| ntfy-recovery-experiment | 35 s | Repeat the same restart with ENOTCONN retry enabled only in the temporary build |
| ntfy-silent | 25 s | Burst with visible previews and topic sound disabled |
| ntfy-previews | 25 s | Burst with visible previews and normal notification sound |
| ntfy-sustained | 320 s | 3,000 messages over five minutes |
| media, interaction | 120 s | Operator-driven playback or notch interaction as specified in the scenario |

Messages rotate through five priorities. Every fourth message has a loopback URL and a view action. Synthetic actions are never invoked. Previews are disabled except in ntfy-silent and ntfy-previews. The read workload uses the same manager action as the inbox without simulating mouse input. Keep bulk-read batches within the 50-message retention limit per topic. Recovery publishes against the restarted server, so individual messages may arrive through history or live delivery.

The runner returns a nonzero exit code for a delivery mismatch and preserves evidence. Multiple requested scenarios continue after a mismatch. Compare `ntfy-recovery` and `ntfy-recovery-experiment` separately. The experimental switch affects only the WebSocket failure decision in the disposable copy. `connections.json` records the failure domain, code and retry decision. `restart.json` records the server restart window.

## Reading the evidence

- `metadata.json` identifies the compiled source revision, hardware, software, power and scenario. `collection.json` records collector status and CPU time.
- `resources.csv` holds CPU as a percentage of one logical core, RSS, physical footprint in decimal MB, threads and physical I/O counters relative to the first sample. The initial CPU sample is blank. Physical writes can lag logical writes.
- `published.csv` records request times, server IDs and rejections. `events.csv` records app insertions and observed clear events. `workload.json` matches distinct IDs within the observation window. Latency starts immediately before the loopback HTTP request and ends after inbox insertion, including app processing and transport but excluding SwiftUI presentation and durable disk flush. Per-event markers add some overhead. A clear count measures returned events only.
- `network.csv` is separate raw process-level nettop output. Empty or absent samples cannot be interpreted as zero bytes. Some macOS versions do not attribute loopback traffic consistently.
- Compare means over identical observation windows. Burst scenarios include post-load idle time. Use the timeline to inspect peaks. A short memory slope cannot establish a leak.

For deeper profiling, run a separate pass such as `./performance/scripts/profile.sh ntfy-burst --trace "Time Profiler"`. Check available templates with `xcrun xctrace list templates`. Instruments may require developer permissions. Trace overhead and startup delay make these diagnostic sessions unsuitable for direct comparisons against untraced baselines. Open the saved `profile.trace` in Instruments to inspect call trees. For Time Profiler recordings, run `python3 performance/scripts/trace.py SESSION_DIRECTORY` before generating the report to include sample counts for common stacks. Counts overlap and are not percentages of elapsed time. The profiling-only mark-all threshold is read once at startup. The environment lookup counter helps identify measurement overhead from earlier versions of this hook.

For an upstream baseline, use the revision integrated into this fork. The separate build directory preserves the fork executable. The archive adapter checks expected source layout and stops on incompatible versions.

```sh
BENCH_UPSTREAM=1 ./performance/scripts/build.sh b7611bb
BENCH_UPSTREAM=1 ./performance/scripts/profile.sh idle --duration 65
```

See the [source review](REVIEW.md) for profiling hypotheses and matched workloads.

## Process energy on macOS

Power Profiler does not support macOS targets. Standard sessions use the Darwin `RUSAGE_INFO_V6` process energy counter when available and fall back to v2 for resource collection on older systems. The collector subtracts the starting counter and converts nanojoules to millijoules. The report divides this change by the measured duration for average milliwatts. Unsupported counters stay blank. Do not equate this estimate to battery discharge, display power or system-wide energy.

For matched workloads run `./performance/scripts/profile.sh idle ntfy-multi --duration 65` and `./performance/scripts/profile.sh ntfy-burst ntfy-silent ntfy-previews`. Compare untraced runs under the same power conditions. Rotate the order across repeats.

Rebuild the disposable app before comparing previews. Both preview workloads use three-second previews and set the topic sound preference in the profiling bundle. Compare ntfy-silent with ntfy-burst for the cost of preview handling and presentation, then ntfy-previews with ntfy-silent for the incremental sound cost. Check that the preview counts match before comparing.

The runner records `preview_batches` and `sound_requests` in `workload.json` at the point where the app requests presentation. These counters cannot verify that a frame appeared or a sound was audible. The runner reports a mismatch if the requested preview mode was missing or incorrect.
