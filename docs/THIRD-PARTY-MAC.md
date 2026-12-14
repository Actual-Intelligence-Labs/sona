# Mac speech engines: third-party code and models

Verified against the primary project pages on 2026-11-04 (Parakeet, FluidAudio) and 2026-12-14 (Cohere, transcribe.cpp).

| Component | Pin and role | Primary source |
| --- | --- | --- |
| transcribe.cpp | 0.6.0, the engine library of the Handy dictation app, as its release's own prebuilt `TranscribeCpp.xcframework.zip` (SHA-256 `f28118bb9223a5165319fff039af5ba0c8d645b55840ea9644c7d9ca88363ccd`, fixed in `Package.swift`); runs Cohere on the GPU. MIT License. It contains ggml (MIT), miniz (MIT) and Silero VAD support (MIT) | https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0 |
| Cohere Transcribe 2.0 (GGUF) | handy-computer/cohere-transcribe-2.0-gguf at commit `c5ee570b152bafdede71a08da15a10526d889209`, one file, `cohere-transcribe-2.0-Q8_0.gguf`, 2,352,361,856 bytes, size and SHA-256 fixed in `Sources/Murmur/ParakeetModelStore.swift`; Apache License 2.0 | https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf/tree/c5ee570b152bafdede71a08da15a10526d889209 |
| Cohere Transcribe 2.0 (original) | CohereLabs/cohere-transcribe-2.0; Apache License 2.0 | https://huggingface.co/CohereLabs/cohere-transcribe-2.0 |
| FluidAudio | 0.18.2 (commit `e396cf780c4abf8e395087467c0585d3b0d17f68`), Swift package that runs Parakeet on Core ML; Apache License 2.0. Built with traits off, so its text-to-speech, speaker diarization and prebuilt NeMo text-normalization parts are not compiled or linked | https://github.com/FluidInference/FluidAudio/tree/v0.18.2 and https://www.apache.org/licenses/LICENSE-2.0 |
| fastcluster | C++ clustering code FluidAudio always compiles in (its FastClusterWrapper target); BSD 2-clause, copyright Daniel Müllner and Google Inc. | https://github.com/FluidInference/FluidAudio/blob/v0.18.2/ThirdPartyLicenses/fastcluster-LICENSE.md |
| Parakeet Ultra (Core ML) | FluidInference/parakeet-ultra-coreml at commit `95eaa59a39d4394f047a4dc5cce480388a60d1b6`, 20 files, 632,314,500 bytes, each file's size and SHA-256 fixed in `Sources/Murmur/ParakeetModelStore.swift`; CC BY 4.0 | https://huggingface.co/FluidInference/parakeet-ultra-coreml/tree/95eaa59a39d4394f047a4dc5cce480388a60d1b6 |
| Parakeet Ultra (original) | moondream/parakeet-ultra, a post-training of NVIDIA's parakeet-tdt-0.6b-v3; CC BY 4.0 | https://huggingface.co/moondream/parakeet-ultra and https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3 |
| Apple Speech framework | SpeechAnalyzer and SpeechTranscriber, macOS 26; the backup engine. Part of macOS, not redistributed | https://developer.apple.com/documentation/speech |

## Model credits

On Macs with 32 GB of memory or more, speech recognition uses Cohere Transcribe 2.0 by Cohere Labs, in the 8-bit GGUF conversion published by Handy's maker. Sona does not modify that copy. The model is licensed under the Apache License 2.0: https://www.apache.org/licenses/LICENSE-2.0

Other Macs, and any Mac while that model downloads, use Parakeet Ultra (CC BY 4.0) by moondream, a post-training of NVIDIA's parakeet-tdt-0.6b-v3. Sona uses a converted copy: FluidInference's Core ML conversion, with an int8 encoder (conversion recipe: https://github.com/FluidInference/mobius). Sona does not modify that copy either. Parakeet Ultra is licensed under Creative Commons Attribution 4.0 International: https://creativecommons.org/licenses/by/4.0/

The models are not part of Sona and are not covered by Sona's license. They are not shipped in the app or this repository. On first launch on a Mac set to English (other languages use Apple's engine and never download one), Sona downloads what that Mac uses once from Hugging Face, from the pinned commits above, checks every file's size and SHA-256, and keeps it in `~/Library/Application Support/Sona/Models/<model>/<commit>/`. The About Sona panel in the menu bar shows the same credits.

The app bundle carries transcribe.cpp's license and its parts' as `TRANSCRIBE-CPP-LICENSES.txt`, FluidAudio's as `FLUIDAUDIO-LICENSE.txt`, fastcluster's as `FASTCLUSTER-LICENSE.txt` and this file as `THIRD-PARTY-MAC.md`.

Sona's application source and original assets are governed by the repository `LICENSE`. This is separate from the third-party licenses above; those notices and rights are unchanged.
