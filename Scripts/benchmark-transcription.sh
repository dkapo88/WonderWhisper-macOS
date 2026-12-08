#!/usr/bin/env bash
set -euo pipefail

# Repeatable runner for WonderWhisper's transcription backend benchmark harness.
# Reads provider API keys from the current environment only (never Keychain, never printed).
#
# Examples:
#   ./Scripts/benchmark-transcription.sh --routes offline
#   op run --environment ekrs6b4jvp6idclxssf5yvw5ra -- ./Scripts/benchmark-transcription.sh --routes all --runs 3

ROUTES="all"
RUNS="3"
OUT_DIR="/tmp/ww-transcription-bench"
ENABLE_MODELS="1"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --routes)
      ROUTES="$2"
      shift 2
      ;;
    --runs)
      RUNS="$2"
      shift 2
      ;;
    --out)
      OUT_DIR="$2"
      shift 2
      ;;
    --no-models)
      ENABLE_MODELS="0"
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--routes all|offline,soniox-dictation,groq,xai-batch,cohere,cohere-nano,xai-streaming,openrouter,parakeet-local,qwen-local,cohere-nano-local,meeting-soniox,meeting-grok,meeting-parakeet,meeting-soniox-async] [--runs N] [--out DIR] [--no-models]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

mkdir -p "$OUT_DIR"

export TEST_RUNNER_WW_TRANSCRIPTION_BENCH="1"
export TEST_RUNNER_WW_TRANSCRIPTION_BENCH_ROUTES="$ROUTES"
export TEST_RUNNER_WW_TRANSCRIPTION_BENCH_RUNS="$RUNS"
export TEST_RUNNER_WW_TRANSCRIPTION_BENCH_OUT="$OUT_DIR"
export TEST_RUNNER_WW_RUN_MODEL_TESTS="$ENABLE_MODELS"

# Forward any provider API keys present in the caller's environment without printing them.
for key in SONIOX_API_KEY GROQ_API_KEY XAI_API_KEY OPENROUTER_API_KEY COHERE_API_KEY; do
  if [[ -n "${!key:-}" ]]; then
    export "TEST_RUNNER_${key}=${!key}"
  fi
done

echo "Running transcription backend benchmark (routes=${ROUTES}, runs=${RUNS}, out=${OUT_DIR})..."
xcodebuild \
  -project "WonderWhisper.xcodeproj" \
  -scheme "WonderWhisper" \
  -destination 'platform=macOS' \
  -skipPackagePluginValidation \
  test \
  -only-testing:WonderWhisperTests/TranscriptionBackendBenchmarkTests

if [[ -f "${OUT_DIR}/report.md" ]]; then
  echo ""
  echo "=== Benchmark Report (${OUT_DIR}/report.md) ==="
  cat "${OUT_DIR}/report.md"
fi
