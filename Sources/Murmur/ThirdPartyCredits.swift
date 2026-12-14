import Foundation

/// Credits shown in Sona's About panel. The full notices are in
/// docs/THIRD-PARTY-MAC.md. The Parakeet model is CC BY 4.0, which asks for
/// credit, a link to the license and a note of any changes. The models are not
/// covered by Sona's own license.
enum ThirdPartyCredits {
    static let modelLicenseURL = "https://creativecommons.org/licenses/by/4.0/"

    static let text = """
    On Macs with 32 GB of memory or more, speech recognition uses Cohere \
    Transcribe 2.0 by Cohere Labs \
    (https://huggingface.co/CohereLabs/cohere-transcribe-2.0), Apache License 2.0, \
    in the 8-bit copy published by Handy's maker \
    (https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf). It runs \
    through transcribe.cpp (https://github.com/handy-computer/transcribe.cpp), \
    MIT License, the engine of the Handy dictation app.

    Other Macs, and any Mac while that model downloads, use Parakeet Ultra by moondream \
    (https://huggingface.co/moondream/parakeet-ultra), a post-training of NVIDIA's \
    parakeet-tdt-0.6b-v3. Sona downloads a converted copy: FluidInference's Core ML \
    conversion (https://huggingface.co/FluidInference/parakeet-ultra-coreml), with \
    an int8 encoder. Sona itself does not change either model. Parakeet Ultra is licensed \
    under CC BY 4.0 (\(modelLicenseURL)), not under Sona's license.

    Parakeet runs through FluidAudio by FluidInference \
    (https://github.com/FluidInference/FluidAudio), Apache License 2.0.

    Apple's on-device speech recognition is the backup engine.

    Sona's own license does not cover third-party code or models; their \
    notices and rights are unchanged.
    """
}
