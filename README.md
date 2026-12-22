# Christmas

A 48-hour experiment in teaching a Mac to understand movement in a room, recognise deliberate commands and decide when to help.

| Demonstration | Question |
| --- | --- |
| Ghost Shield | Can we anticipate someone reaching the desk without hiding the screen for every passer-by? |
| Office activity | Can we count crossings and predict how busy the room will be without identifying people? |
| Hands-free control | Can gaze, gestures and speech work together to select a Mac action? |
| Room control | Can a deliberate signal across the room control a light or change a work status? |

Start with synthetic scenarios. Compare simple rules and trained models on separate, staged sessions. Keep footage, model files and experiment records out of Git. Label simulated, replayed and live results separately.

## Native Mac app

Christmas builds directly on [Skyfall 0.2.1](https://github.com/PycKamil/skyfall/tree/1f2d7fa4563021cb454b54c18806ede73a92650c). The original [license](LICENSE), [notices](THIRD_PARTY_NOTICES.md) and [upstream guide](SKYFALL.md) are included. The release automation in the upstream guide targets Skyfall. Use the steps here for Christmas.

On an Apple silicon Mac with macOS 27 and Swift 6.4, run these commands from this repository.

```sh
bash scripts/fetch_runtime.sh
bash scripts/build_app.sh --release
open build/Christmas.app
```

The camera and assistant start off. Click a card, or start the camera, show an open hand, point at a card and pinch until the checkmark appears. Release between gestures. Enable Pinch to open/run to act on pinches across all pages. Clicks always act directly. Stop camera to reset the switch.

Swipe an upright open hand sideways across the centre or use the tabs.

| Page | Controls |
| --- | --- |
| Apps | Calculator, Clock, Dictionary and Chess |
| Work | Finder, Notes, Safari and Calendar |
| Audio | Volume down, volume up, mute and play/pause. Uses system media keys and requires Accessibility. |
| Desk | 25-minute focus or 5-minute break countdown, hand overlay, manual Ghost Shield and GS-01 synthetic walk replay (Walks A/B/C velocity vs distance baseline) with policy receipts. |
| Office | Anonymous floor tracker replay, doorway crossing count (pauses ignored, re-entry tracked separately from unique people), occupancy, meeting-room unknown-coverage indicator, 15-minute bins with rolling median/MAD + persistence vs lagged regression comparison, and local 5-second spoken briefing. |
| Room | Cross-room torso-normalized pose filter replay (ordinary stretch ignored, cropped/group rejected, deliberate hold triggers once), local arming with expiry and auto-disarm, and simulated light/status adapters alongside live local presets. |

Run deterministic synthetic replay checks across all four scenes without live capture:

```sh
bash scripts/verify_replay.sh
```

Shift-Command-Escape, the Stop button and the menu bar Stop automation item work independently of the Skyfall assistant. Stopping automation halts camera, replays, briefings and armed presets while preserving any active Ghost Shield veil until owner restoration.

With the camera running, hold an open hand steady for about 0.7 seconds while the launched app is frontmost to return. A floating indicator shows progress and includes a camera stop button. Background gestures pause in unrelated apps. Close or minimize Christmas to stop capture.

Start assistant opens the separate local model and permissions setup. With the assistant and pinch actions enabled in Safari launched from Work, extend your index and middle fingers, curl the others and move up/down to scroll or left/right for next/previous tab. Lower your hand between strokes. Preview proposes assistant actions. Live mode can operate the Mac. Shift-Command-Escape stops the assistant. Direct launcher, audio and Desk controls work independently of Live mode.

Ghost Shield places opaque panels on connected displays and stops the camera. It does not lock the Mac. Restore by clicking Restore displays or using the Christmas menu. Automatic approach prediction remains a separate experiment.

## Stage 01 · First walks

Open [Ghost Shield](experiments/ghost-shield.html) locally. Play each synthetic walk, then change the path height or warning window. The first speed estimate uses one second of motion. The rule projects a straight horizontal path at that speed. No cameras or system controls are used. Record your prediction in [the worksheet](experiments/first-walks.html).
