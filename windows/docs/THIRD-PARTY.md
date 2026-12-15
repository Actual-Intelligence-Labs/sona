# Windows dependencies and source evidence

Verified against primary project/package documentation on 2026-09-05; English engine rows replaced 2026-12-15.

| Component | Pin and role | Primary source |
| --- | --- | --- |
| .NET 8 / WPF | Self-contained desktop runtime and native windows | https://learn.microsoft.com/en-us/dotnet/desktop/wpf/ |
| NAudio.Wasapi / NAudio.Core | 2.4.0, capture and sample conversion; MIT | https://www.nuget.org/packages/NAudio.Wasapi/2.4.0 and https://github.com/naudio/NAudio |
| Whisper.net | 1.9.1, local inference bindings; MIT | https://www.nuget.org/packages/Whisper.net/1.9.1 and https://github.com/sandrohanea/whisper.net |
| Whisper.net.Runtime / NoAvx | 1.9.1, bundled native CPU inference; MIT | https://github.com/sandrohanea/whisper.net/blob/main/readme.md |
| Whisper multilingual base model | ggml-base.bin, 147951465 bytes, SHA256 `60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe` | https://huggingface.co/ggerganov/whisper.cpp/tree/5359861c739e955e79d9a303bcbc70fb988958b1 |
| Whisper English-only base model | ggml-base.en.bin, 147964211 bytes, SHA256 `a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002` (Git LFS metadata, read 2026-11-04) | https://huggingface.co/ggerganov/whisper.cpp/blob/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base.en.bin |
| transcribe.cpp | 0.6.0, the engine library of the Handy dictation app, as its release's own Windows build `transcribe-native-0.6.0-windows-x86_64-cpu-vulkan.tar.gz` (SHA256 `d30604227513b5b6545544940806379b5d4e2349efd47265d4db6611cdab453f`), which `build.ps1` downloads and checks; runs Cohere for English on the processor. MIT. It contains ggml (MIT), miniz (MIT) and Silero VAD support (MIT) (`licenses/transcribe.cpp.txt`) | https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0 |
| Cohere Transcribe 2.0 nano (English engine) | Model by Cohere Labs, Apache License 2.0. Sona downloads the 8-bit GGUF copy published by Handy's maker, at commit `e964315c3683c5c767418452ccce0819f455ac11`: `cohere-transcribe-2.0-nano-Q8_0.gguf`, 527797280 bytes, SHA256 `2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89` (Git LFS metadata, read 2026-12-15) (`licenses/Cohere-model.txt`) | https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano and https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/tree/e964315c3683c5c767418452ccce0819f455ac11 |
| Node.js | v24.20.0, private installer runtime, SHA256 checked; Node license included with install | https://nodejs.org/dist/v24.20.0/SHASUMS256.txt |
| Microsoft VC++ redistributable | Official signed x64 runtime installer, needed by Whisper's and transcribe.cpp's Windows libraries | https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist |
| JFK test fixture | Public presidential speech excerpt distributed in official whisper.cpp samples; no commercial music or voice model | https://github.com/ggml-org/whisper.cpp/blob/master/samples/jfk.wav |

NAudio 3.x requires a newer .NET target, so the compatible 2.4.0 line is deliberate. transcribe.cpp's libraries sit in their own `transcribe` folder beside `Sona.exe`, not inside the single-file bundle and apart from Whisper's. They include one build per processor generation, and the engine picks the best one the PC can run. The release's graphics card part (`ggml-vulkan.dll`) is left out. Whisper's current Windows runtime documents Windows 11 or Server 2022 and VC++2022. The NoAVX package provides a fallback for CPUs without the normal AVX/AVX2/FMA/F16C instruction set. GPU-specific runtimes are not included.

The supplied application mark is reused from `Resources/SonaAppIcon.png`. ICO packaging resamples the same raster at standard Windows sizes without recoloring, cropping, redraw, or image generation. `assets/provenance.json` records its source hash. Sound cues are Sona's original portable assets from `Resources/Sounds`, not Apple's sound files.

Microsoft references for insertion and privacy:

- https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-registerhotkey
- https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput
- https://learn.microsoft.com/en-us/dotnet/core/deploying/single-file/overview
- https://support.microsoft.com/en-us/windows/privacy/turn-on-app-permissions-for-your-microphone-in-windows

Sona's application source and original assets are governed by the repository `LICENSE`, shipped as `SONA-LICENSE.txt`. This is separate from the third-party licenses above; those notices and rights are unchanged.
