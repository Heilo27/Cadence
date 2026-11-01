#!/bin/zsh
# Builds the PauseLab macOS CLI from the app's real speech sources. Usage: Tools/PauseLab/build.sh <out-binary>
set -e
cd "$(dirname "$0")/../.."
OUT=${1:-/tmp/pauselab}
STUB=$(mktemp -d)/stub.swift
echo 'import Foundation
extension URL { static var appSupportDirectory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("pauselab-support") } }' > $STUB
swiftc -O -swift-version 5 -o "$OUT" \
  Tools/PauseLab/main.swift $STUB \
  Cadence/App/Log.swift Cadence/EPUB/EPUBDocument.swift Cadence/EPUB/Tokenizer.swift Cadence/EPUB/HTMLText.swift \
  Cadence/Speech/SentenceChunker.swift Cadence/Speech/SentenceBoundary.swift Cadence/Speech/PauseShaper.swift Cadence/Speech/ProsodyGuard.swift Cadence/Speech/ProsodyBaker.swift \
  Cadence/Speech/ProsodyStore.swift Cadence/Speech/SpeechTuning.swift Cadence/Speech/SpeechEngine.swift \
  Cadence/Speech/QuoteScanner.swift Cadence/Speech/ProsodyContext.swift
echo "built $OUT"
