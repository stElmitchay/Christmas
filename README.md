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

Air Control uses Apple Vision hand landmarks directly in Swift. It runs without Python, network access or a presentation classifier. Use one hand at desk distance. On the launcher, point until a card highlights, then touch thumb to index finger. In other apps the same gesture works like a physical mouse.

| Action | Movement |
| --- | --- |
| Move | Point with your index finger, keeping thumb apart. Your fingertip maps directly to the main display. |
| Click or activate a window | Point, pinch thumb and index together, then separate. An inactive window may consume the first click. |
| Drag | Hold the pinch and move your hand. Release to drop. |
| Right-click | After pointing, touch thumb to middle fingertip with index extended. |
| Scroll | Keep index and middle fingers close together and upright, curl the others, then move up/down or sideways. Keep thumb clear. |
| Change desktop | Raise three fingers, curl the little finger and swipe horizontally. Alternatively pinch the floating bar’s chevrons. macOS Control–Arrow shortcuts must be enabled. |
| Mission Control / App Exposé | Swipe three fingers up / down outside Christmas. |
| Return to Christmas | Hold a spread palm steady for about 0.7 seconds. |

System-wide clicks and scrolling require macOS Accessibility permission for Christmas (choose **Check access** to request access from macOS, or quit and reopen Christmas if already allowed). Press **Shift-Command-Escape** or click **Stop** at any time to halt camera and Air Control independently.

In Christmas, swipe three fingers horizontally to change pages or use the tabs. Train is preview-only.

| Page | Controls |
| --- | --- |
| Apps | Calculator, Clock, Dictionary and Chess |
| Work | Finder, Notes, Safari and Calendar |
| Audio | Volume down, volume up, mute and play/pause. Uses system media keys and requires Accessibility. |
| Desk | 25-minute focus or 5-minute break countdown, hand overlay, manual Ghost Shield and GS-01 synthetic walk replay (Walks A/B/C velocity vs distance baseline) with policy receipts. |
| Office | Live anonymous crossing counts, camera selection, optional floor mapping and spoken session summary. Synthetic replay includes a separate traffic forecast. |
| Room | Cross-room torso-normalized pose filter replay (ordinary stretch ignored, cropped/group rejected, deliberate hold triggers once), local arming with expiry and auto-disarm, and simulated light/status adapters alongside live local presets. |

### Live Office

With the desk camera running, open **Office**. Choose **Use desk camera** for the existing mirrored feed or select a second camera. Set the known starting occupancy, then choose **Start live**. The room session uses video only. The normal desk safety controls remain active.

1. Use **Camera preview** to position the orange doorway line. Walking right to left counts as entering by default. Choose **Enter to right** to reverse. Changes to the line or direction reset the session counts.
2. For a staged walk, keep the entire person visible and pause for half a second on each side of the line. The counter uses temporary tracks and counts visits. A returning person can count again. Overlapping people, cropped legs and gaps can cause missed or incorrect counts.
3. Optionally choose **Map floor** and tap the far left, far right, near right and near left corners of a 6 × 4 metre rectangle. This starts a new count. The desk and meeting zones are fixed demo regions. With no reliable floor view the meeting indicator reads unknown.
4. **Across tabs** keeps this session active when switching tabs. It defaults off, resets on stop and never carries an unfinished mapping across tabs. The header shows **Stop office feed** while running. Leaving Office normally stops the feed.
5. **Stop feed** ends the room session. Minimizing or closing the window, pausing the desk camera, Ghost Shield and emergency stop also end it. The latest counts and up to five crossing times stay in memory. The room monitor does not save video, use face matching or upload frames.

The header combines fresh desk, hand, room and office observations in memory. After one second of continuous calibrated tracking, it flags a possible approach within two seconds while the operator is present. The reference desk occupies the near left 1.2 × 1.2 m corner (near right with reversed entry). A track can belong to the operator. The estimate assumes straight-line motion, expires after 400 ms and is advisory by default. Replay pauses live advice.

Hover over an approach status to see why it appeared. After half a second of continuous prediction, the status changes to **Continuing approach**. For up to two seconds, Christmas remembers whether the same track reached the desk zone or its projected path changed. Losing a track clears its history immediately. These timings are provisional and operate entirely in memory.

Apple Vision supplies full-body boxes. A native motion-based baseline associates the bottom centres, expires tracks after 750 ms and confirms stable doorway sides over 300 ms. Live speech reads session counts only. Replay uses synthetic tracks and synthetic history.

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

## Hand diagnostics

Click the waveform beside Christmas to see delivered frames per second, detected tips per second, milliseconds from camera callback to routing, pinch ratios and the most recent command. These timings exclude sensor and display latency. A posted event does not confirm that the target accepted it.

On **Train**, adjust Pinch (default 0.19 of palm length) while looking at the Index and Middle readings. Increase slightly for missed pinches, decrease for accidental ones. The release threshold is 0.115 higher. The slider and desk distance settings apply for the current session. Recording suspends actions. Stop, loss of tracking and the privacy veil release held input.

**Compare trackers** is optional and uses the local environment from `bash scripts/setup_maestro.sh`. Keep the app in `build/Christmas.app`. With Air Control enabled and one pointing hand held still, the comparison samples 90 matched frames after warm-up. It reports tip detections and RMS distance from each tracker’s mean fingertip in pixels. Movement affects both numbers. Vision includes desk filtering. The local MediaPipe worker receives frames in memory only during comparison. It cannot control the cursor. No video is stored.

### Archived gesture experiments

The historical Maestro, TCN and geometry experiments are separate from live control. The original replay checks include historical baselines. They do not establish live hand-control accuracy.

[Maestro](https://github.com/ntsrigaud/Maestro), I-Cheng Chang, Eder Jorvin Guerrero, Khishig Tuguldur, Neil Taison Rigaud and Sley Hortès, *Maestro: A Lightweight Hand Gesture Recognition System for Touchless Presentation Control*. Code under Apache 2.0. The [pretrained weights](https://huggingface.co/ntsrigaud/maestro-lstm-hybrid) have a separate [research-use license](https://github.com/ntsrigaud/Maestro/blob/main/MODEL_LICENSE.md). Use for non-commercial evaluation and personal experiments only. Setup retains the upstream notices. Training datasets include LD-ConGR (Liu et al., CVPR 2022), Jester (Materzynska et al., ICCVW 2019) and IPN Hand (Benitez-Garcia et al., ICPR 2020, CC BY 4.0).

### Ghost Shield approach benchmark

Run `.build/maestro/env/bin/python -I experiments/train_approach.py` from the checkout with the existing CPU PyTorch and NumPy environment. Open `report.html` inside the printed run directory. It contains all 150 synthetic development walks, an interactive timeline and the first alert from each method. The script also saves model weights, walk records and metrics locally.

The 400 training walks use seed 42 and development uses seed 43. Paths include direct and diagonal entries, passers-by, stops and turns. Positions contain noise and occasional gaps. All methods receive the same visible decision frames after one second. Distance uses 2.5 m, straight-line projection uses a three-second horizon and the GRU alerts at probability 0.5. These are fixed experiment settings. The Swift demo uses its own two-second horizon. Neither the real camera nor the veil is connected to this benchmark. A two-second prediction lead is an upper bound on visible warning time.

### Offline command intent experiment

Use Python 3.13, torch 2.12.1, transformers 5.8.1 and safetensors 0.8.0.
From the repository root, download the Apache-2.0 Google BERT checkpoint and run locally.

```sh
hf download google/bert_uncased_L-2_H-128_A-2 config.json vocab.txt model.safetensors --revision 30b0a37ccaaa32f332884b96992754e246e48c5f --local-dir runs/bert
python3 experiments/train_intent.py
```

The script compares phrase rules, nearest word and character n-grams and fine-tuned BERT on synthetic transcripts. Each run saves weights, tokenizer and development errors to runs/intent_synthetic_*/. The 28 development phrases informed training choices. Reserve separate staged speech sessions for evaluation. Predictions never execute actions.

### Context reasoning

Select **Private work** while the desk camera runs to mark the session as sensitive. Stopping the desk camera resets the switch. Christmas does not inspect the screen to set it. Choose **Why?** to freeze the current recommendation and read its evidence and limitations.

With a mapped office feed and an occupied desk, a new approach normally prompts observation. During private work, half a second of continued approach, an estimated arrival within one second, or a recent desk crossing prompts a privacy recommendation. Multiple faces also prompt a privacy check. Conflicting hand and room cues lead to an uncertain recommendation. Existing controllers independently enforce device permissions, arming, stop and shield behavior.

For a staged walk only, map the Office floor, turn on **Private work**, then explicitly enable **Auto shield**. A sustained live approach predicted within two seconds can now cover the displays once. Calibration changes, ending the Office feed or switching off private work disarm this feature. There is no guaranteed warning time. The camera can mistake your own path for an approach. The screen cover is a privacy aid, not an OS lock.

Run `python3 experiments/train_fusion.py` from the repository root for the offline synthetic comparison. It models a narrower question of whether a private desk entry will occur in the next two seconds. The baseline requires a positive screen cue and sufficient approach probability. Logistic regression also receives simulated gaze, voice, gesture and missingness. The simulated gaze cue derives from projected motion, so it provides no independent evidence about actual gaze.

Five session-grouped folds produce training probabilities across 20 sessions. Eight separate development sessions compare thresholds and omit each source in turn. The threshold sweep followed inspection of the initial result. Reports and weights stay in `runs/fusion_synthetic_*/`. Real-world performance remains unknown. The app never loads these weights.

### Christmas planner

With the desk camera active, open **Plan**. The planner pauses Air Control input while open. Choose a tool manually, leave the field blank for a context suggestion, or use **Start assistant** before entering a typed request. Starting the assistant uses Skyfall's existing voice settings. The planner itself uses local text selection with the installed Gemma model.

**Choose a goal** offers a private meeting, private focus or office update. Christmas skips completed steps, checks the remaining tools and proposes up to three actions. The meeting goal marks the session private, sets a simulated meeting status and starts a 25-minute focus timer. It never enables Auto shield. An office update needs an existing live feed and Private work off.

Try “start a focus timer then open room controls”. Separate up to three distinct requests with **then**. Other examples include “how busy is the office”, “train my gestures”, “show office camera” and “hide my screen”. For manual planning, choose a tool and use **Add another step**. Ghost Shield must come last because it stops capture.

Review the whole plan before choosing **Confirm step**. Every tool must be available up front. A missing match or unavailable step rejects the entire proposal. Selection expires after 90 seconds, including model warm-up. Each step requires a separate confirmation within 15 seconds. Christmas checks the selected tab, timer state or veil after the action. For speech, it verifies that the live briefing was dispatched, not whether anyone heard it.

Editing the initial request, closing the panel, stopping or canceling discards pending actions. Completed actions remain in effect. Late model responses are ignored.

The model can decline a valid paraphrase or misunderstand a request. Common English negatives are filtered, but this cannot detect every negation. Only the listed tools can be selected. The planner never submits free text for desktop execution. A live briefing requires recent Office frames and private work off. Tab changes are unavailable if they would close a running Office feed. Camera availability, concurrent requests and current tool restrictions are checked again on confirmation.

### Visual inspection

Use only synthetic content on a staged desktop. The main display is divided into nine cells numbered left to right from the top. The target is the desktop behind Christmas. Air Control pauses while Inspect is open.

1. With one operator in view, choose **Inspect → Synthetic error** to analyze a generated example without reading the desktop.
2. For live use, start the assistant with the local Parakeet microphone active. Open **Inspect**, grant Screen Recording access if needed, then optionally calibrate by following nine orange dots. Head and pupil estimates are advisory. Closing Inspect clears the calibration.
3. Choose **Enable one live selection**. Point with an open hand and pinch. Within eight seconds say “Explain this”, “Find the error” or “Check privacy”. Use the existing hold-to-talk shortcut if enabled. Confirm the numbered cell with the trackpad. Releasing or changing the selection does not grant capture permission.
4. Apple Vision reads the cell locally. Some sensitive keywords suppress further processing. The keyword filter can miss secrets. Gemma can use a private temporary JPEG, removed after inference returns. A crash may leave a temporary file. Results are displayed as text only. Closing the panel discards pending results.

### Demo performance

Open the waveform diagnostics to see recent desk and Office delivery rates, p95 callback-to-UI processing age and gaps over 100 ms and 200 ms respectively. Gaps are not driver drop counts. Office detection targets approximately 15 Hz, falling to 8 Hz under serious thermal pressure. Each feed allows at most one delivery waiting on the UI.

From the repository root run the following synthetic benchmark for decision processing only.

```sh
mkdir -p .build
src=swift/Sources/SkyfallApp
swiftc -O "$src"/{ChristmasPolicy,CrossRoomControl,OfficeIntelligence,WorldState,ContextReasoner}.swift experiments/profile_context.swift -o .build/profile-context
.build/profile-context
```
