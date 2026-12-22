# Christmas

A 48-hour experiment in teaching a Mac to understand movement in a room, recognise deliberate commands and decide when to help.

| Demonstration | Question |
| --- | --- |
| Ghost Shield | Can we anticipate someone reaching the desk without hiding the screen for every passer-by? |
| Office activity | Can we count crossings and predict how busy the room will be without identifying people? |
| Hands-free control | Can gaze, gestures and speech work together to select a Mac action? |
| Room control | Can a deliberate signal across the room control a light or change a work status? |

Start with synthetic scenarios. Compare simple rules and trained models on separate, staged sessions. Keep footage, model files and experiment records out of Git. Label simulated, replayed and live results separately.

## Stage 01 · First walks

Open [Ghost Shield](experiments/ghost-shield.html) locally. Play each synthetic walk, then change the path height or warning window. The first speed estimate uses one second of motion. The rule projects a straight horizontal path at that speed. No cameras or system controls are used. Record your prediction in [the worksheet](experiments/first-walks.html).

## Design references

- [JARVIS demo](https://x.com/nisshp27/status/2133300937062322190) — explore a mirrored workspace with app icons on both sides, glanceable cards and a single focused app.
- [Freefall](https://github.com/walidboulanouar/freefall/tree/67d375713405aab12cea4bc5eadab121d822af71) — first candidate for executing approved Mac actions through MCP.
- [Skyfall](https://github.com/PycKamil/skyfall) — compare on-device action proposals and memory use against Freefall before enabling either.

Neither integration is active. Keep screen protection and the emergency stop independent of computer control.
