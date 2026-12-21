"""Build SpeakerEmbedding.mlpackage for VisionClaude's on-device voice ID.

Model: WeSpeaker ResNet34-LM trained on VoxCeleb (CC BY 4.0),
https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM

The Core ML model takes raw 16 kHz mono audio in [-1, 1] and returns a 256-d speaker embedding.
Kaldi-style fbank features (25 ms Hamming frames, 10 ms hop, DC removal, pre-emphasis 0.97,
512-pt power spectrum, 80 mel bins, log, per-utterance mean normalisation) are built into the
model as fixed convolutions and matrix products, so the iPhone needs no DSP code of its own.

  uv venv --python 3.11 .venv && uv pip install --python .venv/bin/python \
      torch==2.5.1 torchaudio==2.5.1 coremltools onnx onnx2torch numpy huggingface_hub
  .venv/bin/python convert_speaker_model.py --out ../ClaudeVision/SpeakerEmbedding.mlpackage
"""
import argparse
import math

import coremltools as ct
import numpy as np
import onnx
import torch
import torch.nn as nn
import torchaudio
from huggingface_hub import hf_hub_download
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.frontend.torch.ops import _get_inputs
from coremltools.converters.mil.frontend.torch.torch_op_registry import register_torch_op
from onnx2torch import convert

SR = 16000
FRAME, HOP, NFFT, MELS = 400, 160, 512, 80


@register_torch_op(override=False)
def prod(context, node):
    """The model's stats pooling takes the product of a 1-element shape (the frame count)."""
    x = _get_inputs(context, node)[0]
    context.add(mb.reduce_prod(x=x, keep_dims=False, name=node.name))


class Fbank(nn.Module):
    """Kaldi fbank (torchaudio.compliance.kaldi.fbank, window_type='hamming', dither=0) + CMN, as tensor ops."""

    def __init__(self):
        super().__init__()
        n = torch.arange(FRAME, dtype=torch.float64)
        window = 0.54 - 0.46 * torch.cos(2 * math.pi * n / (FRAME - 1))
        dc = torch.eye(FRAME, dtype=torch.float64) - 1.0 / FRAME              # remove DC offset
        pre = torch.eye(FRAME, dtype=torch.float64)                           # pre-emphasis 0.97
        pre[torch.arange(1, FRAME), torch.arange(0, FRAME - 1)] = -0.97
        pre[0, 0] = 1 - 0.97
        frame_op = window[:, None] * (pre @ dc)                               # 400 x 400
        k = torch.arange(NFFT // 2 + 1, dtype=torch.float64)[:, None]
        ang = 2 * math.pi * k * n[None, :] / NFFT                             # zero padding to 512 is implicit
        real = torch.cos(ang) @ frame_op
        imag = -torch.sin(ang) @ frame_op
        self.real = nn.Conv1d(1, NFFT // 2 + 1, FRAME, stride=HOP, bias=False)
        self.imag = nn.Conv1d(1, NFFT // 2 + 1, FRAME, stride=HOP, bias=False)
        self.real.weight.data = real.float()[:, None, :]
        self.imag.weight.data = imag.float()[:, None, :]
        mel, _ = torchaudio.compliance.kaldi.get_mel_banks(MELS, NFFT, float(SR), 20.0, 0.0, 100.0, -500.0, 1.0)
        mel = torch.nn.functional.pad(mel, (0, 1))                            # 80 x 257
        self.register_buffer("mel", mel.float())
        self.eps = float(torch.finfo(torch.float32).eps)

    def forward(self, wav):                       # wav: [1, N] in [-1, 1]
        x = (wav * 32768.0).unsqueeze(1)          # Kaldi works on 16-bit sample values
        power = self.real(x) ** 2 + self.imag(x) ** 2      # [1, 257, T]
        mel = torch.matmul(self.mel, power)                # [1, 80, T]
        logmel = torch.log(torch.clamp(mel, min=self.eps))
        logmel = logmel - logmel.mean(dim=2, keepdim=True) # CMN
        return logmel.transpose(1, 2)                      # [1, T, 80]


class SpeakerEmbedding(nn.Module):
    def __init__(self, resnet):
        super().__init__()
        self.fbank = Fbank()
        self.resnet = resnet

    def forward(self, audio):
        emb = self.resnet(self.fbank(audio))
        return emb / torch.linalg.vector_norm(emb, dim=1, keepdim=True)


def reference_fbank(wav):
    f = torchaudio.compliance.kaldi.fbank(wav * 32768.0, num_mel_bins=MELS, frame_length=25, frame_shift=10,
                                          dither=0.0, sample_frequency=SR, window_type="hamming", use_energy=False)
    return f - f.mean(dim=0, keepdim=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="SpeakerEmbedding.mlpackage")
    args = ap.parse_args()

    path = hf_hub_download("Wespeaker/wespeaker-voxceleb-resnet34-LM", "voxceleb_resnet34_LM.onnx")
    resnet = convert(onnx.load(path)).eval()
    model = SpeakerEmbedding(resnet).eval()

    torch.manual_seed(0)
    wav = torch.randn(1, SR * 3) * 0.1
    ours = model.fbank(wav)[0]
    ref = reference_fbank(wav)
    print(f"fbank max abs diff vs torchaudio kaldi: {(ours - ref).abs().max().item():.2e}")

    traced = torch.jit.trace(model, wav)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="audio", shape=(1, ct.RangeDim(lower_bound=8000, upper_bound=SR * 20, default=SR * 3)))],
        outputs=[ct.TensorType(name="embedding")],
        compute_precision=ct.precision.FLOAT32,   # fbank energies overflow float16
        minimum_deployment_target=ct.target.iOS16,
        convert_to="mlprogram",
    )
    # Store weights as float16 (half the size); math still runs in float32.
    mlmodel = ct.optimize.coreml.linear_quantize_weights(
        mlmodel, ct.optimize.coreml.OptimizationConfig(
            global_config=ct.optimize.coreml.OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8", weight_threshold=4096)))
    mlmodel.short_description = "Speaker embedding (WeSpeaker ResNet34-LM, VoxCeleb, CC BY 4.0) from raw 16 kHz audio"
    mlmodel.author = "WeSpeaker (model), VisionClaude (conversion)"
    mlmodel.license = "CC BY 4.0"
    mlmodel.save(args.out)

    with torch.no_grad():
        want = model(wav).numpy()
    got = mlmodel.predict({"audio": wav.numpy().astype(np.float32)})["embedding"]
    print(f"Core ML vs PyTorch cosine: {float((want * got).sum() / np.linalg.norm(got)):.5f}")
    print(f"saved {args.out}")


if __name__ == "__main__":
    main()
