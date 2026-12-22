"""Local Train preview only. Return index tip in image pixels or (-1, -1)."""
from hashlib import sha256
from pathlib import Path
import struct
import sys

import mediapipe as mp
import numpy as np

task = Path("hand_landmarker.task")
if sha256(task.read_bytes()).hexdigest() != "fbc2a30080c3c557093b5ddfc334698132eb341044ccee322ccf8bcf3607cde1":
    raise ValueError("Unexpected hand landmarker")
vision = mp.tasks.vision
options = vision.HandLandmarkerOptions(
    base_options=mp.tasks.BaseOptions(model_asset_path=str(task)),
    running_mode=vision.RunningMode.VIDEO, num_hands=2)
size = 640 * 480 * 4
with vision.HandLandmarker.create_from_options(options) as detector:
    while header := sys.stdin.buffer.read(8):
        timestamp, = struct.unpack("<Q", header)
        raw = sys.stdin.buffer.read(size)
        if len(raw) != size:
            break
        rgba = np.frombuffer(raw, np.uint8).reshape(480, 640, 4)
        image = mp.Image(image_format=mp.ImageFormat.SRGBA, data=rgba)
        hands = detector.detect_for_video(image, timestamp).hand_landmarks
        point = (-1, -1)
        if len(hands) == 1:
            tip = hands[0][8]
            if 0 <= tip.x <= 1 and 0 <= tip.y <= 1:
                point = (round(tip.x * 640), round(tip.y * 480))
        sys.stdout.buffer.write(struct.pack("<hh", *point))
        sys.stdout.buffer.flush()
