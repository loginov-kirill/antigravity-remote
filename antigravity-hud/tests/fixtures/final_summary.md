Done. Here is what changed.

```swift
TL;DR: fenced decoy, a code block must never win the summary
let tldr = "decoy"
```

> **TL;DR:** Shipped the offline queue, 1,240 pending writes now drain in ~9s in `~/Projects/demo/Queue.swift`, 47/47 tests ok

- The queue retries three times before parking a write.
- Nothing else on the phone changed.

> **От тебя:** Open the app once on Wi-Fi so the first drain runs.
