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

Maestro is the only live hand gesture recogniser. Run `bash scripts/setup_maestro.sh` before launch. With Air Control enabled, point at a card until highlighted, then make a fist to open it. In other apps use these controls.

- **Point** to move the cursor, then **make a fist** to press. Relax to release, or hold and move to drag.
- **Two fingers** move vertically to scroll.
- **Point then zoom in** to right-click. **Zoom out** brings Christmas back.
- **Swipe** left or right for desktops, up for Mission Control or down for App Exposé.

System-wide clicks and scrolling require macOS Accessibility permission for Christmas (click **Enable Mac Control** in the top banner if prompted). Press **Shift-Command-Escape** or click **Stop** at any time to halt camera and Air Control independently.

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

Air Control can continue in the background when Christmas is minimized. Use Stop to end capture. The assistant has its own Preview and Live settings.

Start assistant opens the separate local model and permissions setup.

Ghost Shield places opaque panels on connected displays and stops the camera. It does not lock the Mac. Restore by clicking Restore displays or using the Christmas menu. Automatic approach prediction remains a separate experiment.

## Stage 01 · First walks

Open [Ghost Shield](experiments/ghost-shield.html) locally. Play each synthetic walk, then change the path height or warning window. The first speed estimate uses one second of motion. The rule projects a straight horizontal path at that speed. No cameras or system controls are used. Record your prediction in [the worksheet](experiments/first-walks.html).

### Maestro runtime

Keep the development app at `build/Christmas.app` alongside the checkout. The environment and weights live in `.build/maestro`. A local Python process reads mirrored frames over a pipe, extracts MediaPipe landmarks and scores 16-frame sequences on CPU. The worker does not save or upload frames. Pausing capture or disabling Air Control stops it.

Use **Train** to preview labels without triggering actions, or **Restart Maestro** to retry after a worker failure. There is no fallback engine. The old TCN and geometry baseline run only in offline experiments. Replay checks cover those historical baselines and do not measure live Maestro accuracy.

[Maestro](https://github.com/ntsrigaud/Maestro), I-Cheng Chang, Eder Jorvin Guerrero, Khishig Tuguldur, Neil Taison Rigaud and Sley Hortès, *Maestro: A Lightweight Hand Gesture Recognition System for Touchless Presentation Control*. Code under Apache 2.0. The [pretrained weights](https://huggingface.co/ntsrigaud/maestro-lstm-hybrid) have a separate [research-use license](https://github.com/ntsrigaud/Maestro/blob/main/MODEL_LICENSE.md). Use for non-commercial evaluation and personal experiments only. Setup retains the upstream notices. Training datasets include LD-ConGR (Liu et al., CVPR 2022), Jester (Materzynska et al., ICCVW 2019) and IPN Hand (Benitez-Garcia et al., ICPR 2020, CC BY 4.0).

### Ghost Shield approach benchmark

Run `.build/maestro/env/bin/python -I experiments/train_approach.py` from the checkout with the existing CPU PyTorch and NumPy environment. Open `report.html` inside the printed run directory. It contains all 150 synthetic development walks, an interactive timeline and the first alert from each method. The script also saves model weights, walk records and metrics locally.

The 400 training walks use seed 42 and development uses seed 43. Paths include direct and diagonal entries, passers-by, stops and turns. Positions contain noise and occasional gaps. All methods receive the same visible decision frames after one second. Distance uses 2.5 m, straight-line projection uses a three-second horizon and the GRU alerts at probability 0.5. These are fixed experiment settings. The Swift demo uses its own two-second horizon. Neither the real camera nor the veil is connected to this benchmark. A two-second prediction lead is an upper bound on visible warning time.
