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

The workspace opens with the camera and assistant off. Click a card or start the camera, show one open hand and move your index fingertip over a card. Pinch until the card shows a checkmark. The card stays targeted through small movements and brief tracking gaps. Open your fingers before selecting again. By default a pinch selects. Turn on **Pinch to open** to launch Calculator, Clock, Dictionary or Chess directly. Clicking a card always opens it. Return focus to Christmas before the next pinch. Stopping the camera turns off pinch launching. The [spatial interface reference](https://x.com/nisshp27/status/2133300937062322190) inspired this layout.

Start assistant launches setup for local models and permissions. Christmas keeps its own settings and model directory. The four local launcher cards are independent of assistant settings. Preview mode proposes assistant actions. Live mode can operate the Mac. Stop with Shift-Command-Escape when the assistant is running. Close or minimize the workspace to stop camera capture. Return via the sparkle menu.

## Stage 01 · First walks

Open [Ghost Shield](experiments/ghost-shield.html) locally. Play each synthetic walk, then change the path height or warning window. The first speed estimate uses one second of motion. The rule projects a straight horizontal path at that speed. No cameras or system controls are used. Record your prediction in [the worksheet](experiments/first-walks.html).
