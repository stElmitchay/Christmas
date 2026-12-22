"""Offline Maestro evaluation. Fixed-size frames enter via stdin, two-byte results leave via stdout."""
from collections import deque
from hashlib import sha256
from pathlib import Path
import struct
import sys

import mediapipe as mp
import numpy as np
import torch

ROOT = Path.cwd()
LABELS = ["fist", "swiping_left", "swiping_right", "swiping_up", "swiping_down",
          "zooming_in_full_hand", "zooming_out_full_hand", "point_one", "point_two", "unknown"]
HEADER = struct.Struct("<Qff")
UNKNOWN = (9, 0)


def verify(name, digest):
    path = ROOT / name
    if sha256(path.read_bytes()).hexdigest() != digest:
        raise ValueError("Unexpected Maestro dependency")
    return path


verify("feature_engineering.py", "9cd258abe5b77ecc8a8e57012342ec55a1d8bda2a2cc7dcd217984012faa66d6")
verify("two_stream_attn_lstm.py", "b9b05833dc2ce15aed8d4fbc452a3f250f75f7ab292060b195cd5379fe3daca5")
sys.path.append(str(ROOT))
from feature_engineering import LandmarkFeatureTransformer, LandmarkPacket
from two_stream_attn_lstm import EnhancedTwoStreamLSTM


def load_model():
    torch.set_num_threads(1)
    path = verify("model.pt", "45217c070c2f546373937c102f1c8d82b570416fdf6606d0942d3bbff742e489")
    checkpoint = torch.load(path, map_location="cpu", weights_only=True)
    schema = checkpoint["feature_schema"]
    if checkpoint["class_labels"] != LABELS or schema["window_length"] != 16 or schema["feature_dim"] != 147:
        raise ValueError("Unexpected model schema")
    config = checkpoint["model_config"].copy()
    config.pop("model_name")
    model = EnhancedTwoStreamLSTM(**config)
    model.load_state_dict(checkpoint["model_state_dict"], strict=True)
    return model.eval()


class Window:
    def __init__(self, model):
        self.model = model
        self.reset()

    def reset(self):
        self.frames = deque(maxlen=16)
        self.transform = LandmarkFeatureTransformer(wrist_trajectory_window=16)
        self.previous = 0

    @torch.inference_mode()
    def predict(self, points, time):
        if time - self.previous > 150:
            self.reset()
        self.previous = time
        features = self.transform.transform(LandmarkPacket(points, time, True))
        if not features.valid or not np.isfinite(features.vector).all():
            self.reset()
            return UNKNOWN
        self.frames.append(features.vector)
        if len(self.frames) < 16:
            return UNKNOWN
        tensor = torch.from_numpy(np.stack(self.frames)).float().unsqueeze(0)
        scores = self.model(tensor).softmax(-1)[0]
        label = int(scores.argmax())
        return label, round(100 * scores[label].item())


def respond(result):
    sys.stdout.buffer.write(bytes(result))
    sys.stdout.buffer.flush()


def main():
    window = Window(load_model())
    task = verify("hand_landmarker.task", "fbc2a30080c3c557093b5ddfc334698132eb341044ccee322ccf8bcf3607cde1")
    vision = mp.tasks.vision
    options = vision.HandLandmarkerOptions(
        base_options=mp.tasks.BaseOptions(model_asset_path=str(task)),
        running_mode=vision.RunningMode.VIDEO, num_hands=2)
    with vision.HandLandmarker.create_from_options(options) as detector:
        respond((255, 1))
        last = 0
        while header := sys.stdin.buffer.read(HEADER.size):
            time, x, y = HEADER.unpack(header)
            if time <= last or not (0 <= x <= 1 and 0 <= y <= 1):
                raise ValueError("Invalid timestamp or wrist")
            last = time
            raw = sys.stdin.buffer.read(640 * 480 * 4)
            if len(raw) != 640 * 480 * 4:
                return
            pixels = np.frombuffer(raw, np.uint8).reshape(480, 640, 4)
            image = mp.Image(image_format=mp.ImageFormat.SRGBA, data=pixels)
            hands = detector.detect_for_video(image, time).hand_landmarks
            if len(hands) != 1 or np.hypot(hands[0][0].x - x, hands[0][0].y - y) > 0.13:
                window.reset()
                respond(UNKNOWN)
                continue
            respond(window.predict([[p.x, p.y, p.z] for p in hands[0]], time))


if __name__ == "__main__":
    main()
