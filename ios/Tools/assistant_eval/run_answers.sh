#!/usr/bin/env bash
# Scores the pilot assistant on this Mac: the app's own source files, Apple's on-device model, and a
# question set with the rule each answer should rest on. Needs the corpus (pull_corpus.sh).
#     bash ios/Tools/assistant_eval/run_answers.sh [questions.json] [passages, 0 = retrieval only]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
app="$here/../../ATCTranscribe/Core"
questions="${1:-$here/../../ATCTranscribeTests/Assistant/holdout_questions.json}"
bin="$(mktemp -d)/answers"
xcrun swiftc -O -suppress-warnings -o "$bin" \
    "$app/FARAIM.swift" "$app/AIMText.swift" "$app/Assistant/ReferenceIndex.swift" "$app/Assistant/ReferenceIndexStore.swift" \
    "$app/Assistant/PilotAssistant.swift" "$app/Assistant/AppleAnswerEngine.swift" "$here/answers/stubs.swift" "$here/answers/main.swift"
"$bin" "$here/corpus" "$questions" "${2:-3}" ${3:-}
