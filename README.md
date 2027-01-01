# Pomodorough for Apple Platforms

<p align="center">
  <img src="running-timer.png" alt="Pomodorough running a focus timer on iPhone" width="320">
</p>

<p align="center">
  Native SwiftUI timer for iPhone, iPad, and Mac with durable offline operation and cross-device synchronization.
</p>

<p align="center">
  <a href="https://pomodorough.egigoka.me">Web app</a> |
  <a href="https://github.com/Pomodoro-Everywhere/pomodorough-server">Server</a> |
  <a href="https://pomodorough.egigoka.me/openapi.yaml">API specification</a>
</p>

Pomodorough brings the project's transit-inspired control-board design to
Apple platforms. Timer actions, tasks, duration preferences, and history remain
usable without an account or network connection. Signing in adds authenticated,
local-first synchronization with the Pomodorough service.

## Highlights

- Native SwiftUI application for iOS, iPadOS, and macOS
- Railway clock interface with adaptive compact and wide layouts
- Liquid Glass controls on current systems and material fallbacks on older ones
- Focus, short-break, and long-break routes from 1 to 180 minutes
- Optional automatic breaks and a long break every fourth completed focus run
- Durable local timer commands, task operations, and duration changes
- Per-focus task assignment with deterministic identities and daily totals
- Google Sign-In with nonce-bound exchange and Keychain token storage
- Server-Sent Event revision hints with periodic synchronization fallback
- AlarmKit completion alerts with local-notification fallback
- VoiceOver labels, Dynamic Type, native controls, and stable list identity

## Platform support

| Target | Minimum version | Interface |
| --- | --- | --- |
| iPhone and iPad | iOS/iPadOS 18 | Adaptive SwiftUI application |
| Mac | macOS 15 | Native SwiftUI application |

The project uses Swift 6 with complete strict-concurrency checking.

On Mac, the menu bar shows the current phase icon and a live countdown. Choose
Current timer, Total Pomodoro time, or Both from the menu or the Settings inspector.
The choice is saved on this Mac. The total (Σ) includes today's completed focus
sessions plus elapsed time in the current focus session; breaks are excluded.
The menu also provides start/pause/resume, Open Pomodorough, and Quit actions.
Closing the main window leaves the menu bar available while the app is running.

Timers appear in the Dynamic Island (compact, minimal, and expanded) and on the
Lock Screen with phase colors, a countdown, progress, and paused/completed states.
Tap the activity to open the Timer tab. On iOS 26+, the widget renders AlarmKit's
native countdown; timers without a native alarm use an ActivityKit fallback,
including on iOS 18. Live Activities must be enabled in system settings.
The fallback updates from canonical timer changes and uses system-rendered dates
while the app is suspended; an expired fallback shows completion until the app
can dismiss it. It does not start the next session in the background.

For device QA, start each phase, leave the app, expand the island, and inspect the
Lock Screen. Pause/resume in the app and check the remaining time; cancel and
verify dismissal. Also check a three-hour timer, a long task title, and opening
the activity while another app tab is selected. Repeat with AlarmKit permission
denied to exercise the fallback.

## Architecture

| File | Responsibility |
| --- | --- |
| `Sources/AppModel.swift` | Application state, optimistic replay, authentication, and synchronization |
| `Sources/APIClient.swift` | JSON API, token refresh, and revision stream transport |
| `Sources/Models.swift` | Wire contracts, local models, and deterministic reducers |
| `Sources/SharedCore.swift` | Serialized WasmKit host for the pinned shared-core WebAssembly module |
| [`Sources/Views/`](Sources/Views/) | Adaptive timer, pattern, task, history, and account interfaces |
| `Tests/` | Reducer, persistence, API-contract, migration, and integration coverage |

Every local action is persisted before it appears in the interface. The app
replays pending operations over the most recent canonical server snapshot,
removing them only after exact acknowledgement. Hybrid logical clocks preserve
ordering when multiple devices work offline.

## Requirements

- Xcode 26.6 or newer
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- An Apple development team for physical-device installation

Install XcodeGen with Homebrew:

```sh
brew install xcodegen
```

## Getting started

Generate the Xcode project and open it:

```sh
xcodegen generate
open Pomodorough.xcodeproj
```

Available shared schemes:

| Scheme | Purpose |
| --- | --- |
| `Pomodorough-iOS` | iPhone and iPad application plus unit, integration, and accessibility UI tests |
| `Pomodorough-macOS` | Native Mac application plus unit/integration tests |
| `Pomodorough-macOS-Commands` | Mac menu command and shortcut tests that run without an app host |
| `Pomodorough-watchOS` | Apple Watch application plus layout unit tests and accessibility UI tests |

The generated project is checked in for convenience. Run `xcodegen generate`
after changing `project.yml`.

## Build and test

```sh
xcodebuild -project Pomodorough.xcodeproj \
  -scheme Pomodorough-iOS \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  build

xcodebuild -project Pomodorough.xcodeproj \
  -scheme Pomodorough-iOS \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  test

xcodebuild -project Pomodorough.xcodeproj \
  -scheme Pomodorough-macOS \
  -configuration Debug \
  build

xcodebuild -project Pomodorough.xcodeproj \
  -scheme Pomodorough-macOS \
  -destination 'platform=macOS' \
  test
```

Routine CI runs on the fleet Mac via `fleet-run` instead of automatic GitHub Actions runs (keep `.github/workflows/ci.yml` on `workflow_dispatch` as a manual fallback):

```sh
python3 scripts/fleet_ci.py --mode fast
python3 scripts/fleet_ci.py --mode full
```

`fast` also runs the iOS UI tests when the branch changes the interface (views,
other SwiftUI sources of the app, interface text, images or the UI tests
themselves), and when it cannot read `main` to find out. `full` always runs
them.

## Configuration

Production API and Google OAuth values are defined in `project.yml`:

| Setting | Purpose |
| --- | --- |
| `GOOGLE_CLIENT_ID` | Google OAuth client accepted by the backend |
| `GOOGLE_REVERSED_CLIENT_ID` | Callback URL scheme used by Google Sign-In |
| `PRODUCT_BUNDLE_IDENTIFIER` | Platform-specific application identity |
| `DEVELOPMENT_TEAM` | Physical-device signing team |

The API base URL is defined by the app's API client. Any replacement Google
client ID must also be accepted by the server's `GOOGLE_NATIVE_CLIENT_IDS`.

## Offline and sync behavior

No account is required for the timer, tasks, history, or preferences. After
sign-in, pending operations synchronize immediately when possible and remain
queued during network loss. SSE revision events prompt low-latency pulls for
changes made by another client; HTTP synchronization remains authoritative.

## Shared experience contract

Navigation, timer-state language, account safety, completion guarantees,
accessibility, and localization semantics are defined in the
[cross-client experience contract](https://github.com/Pomodoro-Everywhere/pomodorough-server/blob/master/docs/client-experience-contract.md).

## Pomodorough projects

- [Server (Web/PWA + sync)](https://github.com/Pomodoro-Everywhere/pomodorough-server)
- [Apple (this project)](https://github.com/Pomodoro-Everywhere/pomodorough-apple)
- [Android](https://github.com/Pomodoro-Everywhere/pomodorough-android)
- [Desktop](https://github.com/Pomodoro-Everywhere/pomodorough-desktop)

## Third-party licenses

Iroh native dependency notices ship in the application bundle and are recorded
in [Resources/IROH_THIRD_PARTY_LICENSES.md](Resources/IROH_THIRD_PARTY_LICENSES.md).
