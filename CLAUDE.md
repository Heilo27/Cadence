# Cadence
iOS/iPadOS EPUB reader with on-device text-to-speech, per-word highlight, and a Foundation Models prosody-enrichment pass. iOS 26+, universal.
Stack: Swift 6, SwiftUI, SwiftData, AVFoundation (Apple TTS), FoundationModels, XcodeGen (`project.yml`)
Rules:
- Never hand-edit Cadence.xcodeproj (`xcodegen generate`). Info.plist is source-controlled and NOT regenerated; keep its document-types and audio-background keys.
- `ProsodyGuard` is safety-critical: the model may only insert allowed SSML and every word must survive, else the original is spoken. Never weaken without adding tests.
- Apple `AVSpeechSynthesizer` is the default engine. HD (Pocket TTS via FluidAudio 0.18.0) is an opt-in engine, default OFF, with Apple fallback and a crash sentinel; Kokoro is retired (NaN-duration crash). Details in DEV-NOTES.
- Foundation Models absent or failing must degrade to plain Apple TTS, never crash or block.
- Device installs need `xcodebuild -destination id=<UDID> -allowProvisioningUpdates` then `xcrun devicectl device install app`.
Docs: docs/DEV-NOTES.md (build, architecture, voice strategy, playback, device install).
