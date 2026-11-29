#!/bin/zsh
set -e
cd "$(dirname "$0")/../.."
OUT=${1:-/tmp/alignerbench}
STUB=$(mktemp -d)/stub.swift
echo 'import Foundation
extension URL { static var appSupportDirectory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("alignerbench-support") } }' > $STUB
swiftc -O -swift-version 5 -o "$OUT" \
  Tools/AlignerBench/main.swift Tools/AlignerBench/LegacyAligner.swift $STUB \
  Cadence/App/Log.swift Cadence/Speech/HD/HDProtocols.swift Cadence/Speech/HD/WordTimingAligner.swift Cadence/Speech/SentenceBoundary.swift Cadence/EPUB/HTMLText.swift Cadence/EPUB/HTMLEntities.swift Cadence/EPUB/HTMLEntityTable.swift \
  Cadence/Speech/HD/SpeechAnalyzerWordAligner.swift
echo "built $OUT"
