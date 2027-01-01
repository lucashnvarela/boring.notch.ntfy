# Performance review guide

These observations come from reading the fork at `42824f0`. Use them to choose profiling scenarios. They do not establish which code accounts for a measured spike.

## Background work

- [AnimatedFace.swift](../boringNotch/components/AnimatedFace.swift) creates a repeating timer on appearance without retaining a cancellation handle. Repeated presentation can leave several timers on the run loop. Record repeated appearances followed by a quiet interval. Check whether callbacks persist after the view disappears.
- [MusicVisualizer.swift](../boringNotch/components/Music/MusicVisualizer.swift) invalidates its timer when playback stops. The view adapter lacks a teardown hook for removal during playback. A weak view reference avoids retaining the view, but the timer can still fire. Compare the same playing track with the visualizer mounted, removed and remounted.
- [NotchHomeView.swift](../boringNotch/components/Notch/NotchHomeView.swift) passes a nil minimum interval to the playback timeline at zero playback rate. Inspect paused playback in SwiftUI Instruments to check whether the slider still updates. If it does, pause scheduling explicitly.

## Ntfy workloads

- [NtfyWebSocketClient.swift](../boringNotch/managers/NtfyWebSocketClient.swift) has a 30-second heartbeat per socket. Use multiple full periods with one and twenty idle subscriptions. Check wakeups and traffic before considering shared scheduling.
- [NtfyStateViewModel.swift](../boringNotch/components/Ntfy/ViewModels/NtfyStateViewModel.swift) builds snapshots of all topics during persistence. [NtfyHistory.swift](../boringNotch/managers/NtfyHistory.swift) coalesces disk writes on a background queue, but snapshot construction precedes that coalescing. Compare a burst with a longer sustained load in Time Profiler. Separate main-thread snapshot construction from background JSON encoding, encryption and file replacement.
- [NtfyTopic.swift](../boringNotch/components/Ntfy/Models/NtfyTopic.swift) bounds retained messages at 50 per topic and keeps 512 recent event IDs and sequence timestamps. Use the sustained run to look for retained memory after those structures fill. Inspect allocations and the pending read queue separately.
- [NtfyReadSync.swift](../boringNotch/managers/NtfyReadSync.swift) sends a request per read operation. Compare the read workload against the same message count, size, rate and topic count without reads. Inspect the cost of processing returned clear events as well as dispatching requests.

## Interpreting a change

Run the same scenarios on both revisions with the same power source and display configuration. Compare medians across repetitions, check the per-run range, and inspect unusual intervals before attributing their cost. Use separate traces to locate a cause. Repeat the workload after any change and confirm that the delivery count and read behavior have not regressed.
