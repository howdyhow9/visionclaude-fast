# Voice ID model

`ClaudeVision/SpeakerEmbedding.mlpackage` is the on-device speaker model behind Voice ID
("only respond to my voice"). It runs entirely on the iPhone; voiceprints never leave it.

- **Model:** WeSpeaker ResNet34-LM trained on VoxCeleb, by the WeSpeaker project:
  https://huggingface.co/Wespeaker/wespeaker-voxceleb-resnet34-LM
- **Licence:** CC BY 4.0 (https://creativecommons.org/licenses/by/4.0/). Converted to Core ML with
  fbank feature extraction built in and int8 weights; otherwise unchanged.
- **Rebuild:** see the header of `convert_speaker_model.py`.

Input: 16 kHz mono audio in [-1, 1], 0.5–20 s. Output: a 256-d L2-normalised embedding.
Voice ID compares it with the enrolled voiceprint by cosine similarity
(Relaxed 0.35 / Normal 0.45 / Strict 0.55, a little lower for clips under 1.5 s).
