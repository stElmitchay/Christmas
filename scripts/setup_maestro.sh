#!/bin/bash
# Personal evaluation only. See SKYFALL.md and README.md for the separate licenses.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/maestro
cd .build/maestro
source_url=https://raw.githubusercontent.com/ntsrigaud/Maestro/b2b0972f1133f41d0436c7576890ca848b629831
fetch() {
    if [[ ! -f "$2" ]]; then
        curl --proto '=https' --proto-redir '=https' --retry 2 -fsSL "$1" -o "$2.part"
        mv "$2.part" "$2"
    fi
    if [[ -n "${3:-}" ]]; then
        echo "$3  $2" | shasum -a 256 -c -
    fi
}
for notice in LICENSE CITATION.cff MODEL_LICENSE.md; do
    fetch "$source_url/$notice" "$notice"
done
fetch "$source_url/src/maestro/pipeline/feature_engineering.py" feature_engineering.py 9cd258abe5b77ecc8a8e57012342ec55a1d8bda2a2cc7dcd217984012faa66d6
fetch "$source_url/src/maestro/infrastructure/model/two_stream_attn_lstm.py" two_stream_attn_lstm.py b9b05833dc2ce15aed8d4fbc452a3f250f75f7ab292060b195cd5379fe3daca5
fetch https://huggingface.co/ntsrigaud/maestro-lstm-hybrid/resolve/dd3ba9d17fb32424addd9985bd0706ceb2fb4e47/two_stream_attn_finetune_hybrid_10class_finetune_20260606T150031Z_inference.pt model.pt 45217c070c2f546373937c102f1c8d82b570416fdf6606d0942d3bbff742e489
fetch https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task hand_landmarker.task fbc2a30080c3c557093b5ddfc334698132eb341044ccee322ccf8bcf3607cde1
# Use the upstream feature transform unchanged with only its two record types.
mkdir -p maestro/domain
cat > maestro/domain/entities.py <<'PY'
from collections import namedtuple
FeatureFrame = namedtuple('FeatureFrame', 'vector timestamp_ms valid')
LandmarkPacket = namedtuple('LandmarkPacket', 'landmarks timestamp_ms valid')
PY
if [[ ! -x env/bin/python ]]; then python3 -m venv --system-site-packages env; fi
env/bin/python -m pip install --disable-pip-version-check --only-binary=:all: mediapipe==1.5.0 torch==2.12.1 numpy==2.2.6
