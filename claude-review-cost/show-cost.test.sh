#!/usr/bin/env bash
# Tests show-cost.sh on made-up transcripts.
# shellcheck disable=SC2016 # The dollar signs in the expected lines are amounts.
set -uo pipefail

script="$(cd "$(dirname "$0")" && pwd)/show-cost.sh"
failures=0

# Starts each test with an empty home folder and an empty summary.
set_up() {
  HOME=$(mktemp -d)
  GITHUB_STEP_SUMMARY="$HOME/summary.md"
  export HOME GITHUB_STEP_SUMMARY
  session="$HOME/.claude/projects/repo/session"
  mkdir -p "$session/subagents"
  execution_file="$HOME/execution.json"
}

# message <id> <model> <input> <cache write> <cache read> <output>
message() {
  jq -cn --arg id "$1" --arg model "$2" --argjson input "$3" --argjson write "$4" --argjson read "$5" --argjson output "$6" \
    '{type: "assistant", message: {id: $id, model: $model, usage: {input_tokens: $input, cache_creation_input_tokens: $write, cache_read_input_tokens: $read, output_tokens: $output}}}'
}

# result <modelUsage>
result() {
  jq -n --argjson models "$1" '[{type: "system"}, {type: "result", total_cost_usd: 28.5, num_turns: 3, duration_ms: 125000, modelUsage: $models}]' > "$execution_file"
}

run() { output=$("$script" "$execution_file" 2>/dev/null); exit_code=$?; }

fail() { echo "FAIL: $1"; echo "$output"; failures=$((failures + 1)); }

expect_line() { grep -qxF -- "$2" <<<"$output" || fail "$1: no line '$2'"; }

expect_no_text() { if grep -qF -- "$2" <<<"$output"; then fail "$1: has '$2'"; fi; }

expect_success() { [ "$exit_code" = 0 ] || fail "$1: exit code $exit_code"; }

opus='{"opus": {"costUSD": 28.5, "inputTokens": 100, "cacheCreationInputTokens": 1000, "cacheReadInputTokens": 10000, "outputTokens": 200}}'

test_splits_the_cost_over_the_agents() {
  set_up
  result "$opus"
  message m1 opus 40 400 4000 80 > "$session/subagents/agent-a.jsonl"
  echo '{"agentType": "general-purpose"}' > "$session/subagents/agent-a.meta.json"
  message m2 opus 50 500 5000 100 > "$session/subagents/agent-b.jsonl"
  echo '{"description": "tests"}' > "$session/subagents/agent-b.meta.json"
  message m3 opus 10 100 1000 20 > "$session.jsonl"
  run
  expect_success "split"
  expect_line "split" 'Cost: $28.5, turns: 3, time: 2 min'
  expect_line "split" '| opus | $28.5 | 100 | 1000 | 10000 | 200 |'
  expect_line "split" '| review coordinator | opus | $11.4 | 400 | 4000 | 80 |'
  expect_line "split" '| tests | opus | $14.25 | 500 | 5000 | 100 |'
  expect_line "split" '| main session | opus | $2.85 | 100 | 1000 | 20 |'
  expect_no_text "split" '(not in a transcript)'
  [ "$output" = "$(cat "$GITHUB_STEP_SUMMARY")" ] || fail "split: the summary differs from the log"
}

test_weighs_each_kind_of_token_by_its_price() {
  set_up
  result '{"opus": {"costUSD": 7.3, "inputTokens": 1000, "cacheCreationInputTokens": 1000, "cacheReadInputTokens": 1000, "outputTokens": 1000}}'
  local kind
  for kind in "input 1000 0 0 0" "write 0 1000 0 0" "read 0 0 1000 0" "output 0 0 0 1000"; do
    # shellcheck disable=SC2086
    set -- $kind
    message m1 opus "$2" "$3" "$4" "$5" > "$session/subagents/agent-$1.jsonl"
    echo "{\"description\": \"$1\"}" > "$session/subagents/agent-$1.meta.json"
  done
  run
  expect_line "weigh" '| input | opus | $1 | 0 | 0 | 0 |'
  expect_line "weigh" '| write | opus | $1.25 | 1000 | 0 | 0 |'
  expect_line "weigh" '| read | opus | $0.05 | 0 | 1000 | 0 |'
  expect_line "weigh" '| output | opus | $5 | 0 | 0 | 1000 |'
}

test_counts_a_message_on_several_lines_once() {
  set_up
  result "$opus"
  { message m1 opus 50 500 5000 100; message m1 opus 50 500 5000 100; message m2 opus 50 500 5000 100; } > "$session.jsonl"
  run
  expect_line "several lines" '| main session | opus | $28.5 | 1000 | 10000 | 200 |'
}

test_shows_the_cost_without_a_transcript() {
  set_up
  result "$(jq -c '. + {sonnet: {costUSD: 1, inputTokens: 1000, cacheCreationInputTokens: 0, cacheReadInputTokens: 0, outputTokens: 0}}' <<<"$opus")"
  message m1 opus 50 500 5000 100 > "$session.jsonl"
  run
  expect_line "no transcript" '| main session | opus | $14.25 | 500 | 5000 | 100 |'
  expect_line "no transcript" '| (not in a transcript) | opus | $14.25 |  |  |  |'
  expect_line "no transcript" '| (not in a transcript) | sonnet | $1 |  |  |  |'
}

test_skips_lines_that_are_not_json() {
  set_up
  result "$opus"
  { echo 'not json'; message m1 opus 100 1000 10000 200; } > "$session.jsonl"
  run
  expect_line "not JSON" '| main session | opus | $28.5 | 1000 | 10000 | 200 |'
}

test_never_fails() {
  set_up
  result "$opus"
  run
  expect_success "no transcripts"
  expect_line "no transcripts" '| opus | $28.5 | 100 | 1000 | 10000 | 200 |'
  expect_no_text "no transcripts" '| Agent |'

  echo '{"type": "assistant", "message": {"id": "m1", "model": "opus"}}' > "$session.jsonl"
  run
  expect_success "unknown transcript format"
  expect_line "unknown transcript format" '| opus | $28.5 | 100 | 1000 | 10000 | 200 |'

  echo '[]' > "$execution_file"
  run
  expect_success "no result"

  execution_file=""
  run
  expect_success "no execution file"
}

for test in $(compgen -A function test_); do "$test"; done
if [ "$failures" -gt 0 ]; then echo "$failures failed"; exit 1; fi
echo "All tests passed"
