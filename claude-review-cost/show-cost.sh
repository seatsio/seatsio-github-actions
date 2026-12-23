#!/usr/bin/env bash
# Prints what a Claude Code run cost, per model and per agent, and adds it to the summary of the workflow run.
# Usage: show-cost.sh <execution file of anthropics/claude-code-action>
# It never fails: a missing cost should not fail the run it reports on.
execution_file=${1:-}
agents_file=$(mktemp)

jq -r '
  def usd: . * 100 | round / 100;
  map(select(.type == "result")) | last // empty
  | "Cost: $\(.total_cost_usd | usd), turns: \(.num_turns), time: \(.duration_ms / 60000 | floor) min",
    "",
    "| Model | Cost | Input | Cache write | Cache read | Output |",
    "|---|---|---|---|---|---|",
    (.modelUsage // {} | to_entries | sort_by(-.value.costUSD)[]
      | "| \(.key) | $\(.value.costUSD | usd) | \(.value.inputTokens) | \(.value.cacheCreationInputTokens) | \(.value.cacheReadInputTokens) | \(.value.outputTokens) |")
' "$execution_file" | tee -a "$GITHUB_STEP_SUMMARY" || true

# Claude Code keeps one transcript per agent, with its tokens but not its cost. So this splits the cost of each
# model over its agents by their tokens, weighed by the price of each kind of token compared to an input token.
find "$HOME/.claude/projects" -name '*.jsonl' | while read -r transcript; do
  meta="${transcript%.jsonl}.meta.json"
  name="main session"
  # Only the agent that runs the review skill itself has no description.
  if [ -f "$meta" ]; then name=$(jq -r '.description // "review coordinator"' "$meta"); fi
  # A message has one line per content block, each with the usage of the whole message.
  jq -cnR --arg name "$name" '
    [inputs | fromjson? | select(.type == "assistant") | .message]
    | group_by(.id) | map(last) | group_by(.model)[]
    | {
        name: $name,
        model: .[0].model,
        input: (map(.usage.input_tokens) | add),
        write: (map(.usage.cache_creation_input_tokens) | add),
        read: (map(.usage.cache_read_input_tokens) | add),
        output: (map(.usage.output_tokens) | add)
      }' "$transcript"
done > "$agents_file" || true

jq -r --slurpfile agents "$agents_file" '
  def usd: . * 100 | round / 100;
  def weight: .input + 1.25 * .write + 0.05 * .read + 5 * .output;
  (map(select(.type == "result")) | last | .modelUsage // {}) as $models
  | [
      $models | to_entries[] | .key as $model | .value as $total
      | ({input: $total.inputTokens, write: $total.cacheCreationInputTokens, read: $total.cacheReadInputTokens, output: $total.outputTokens} | weight) as $weight
      | select($weight > 0)
      | [$agents[] | select(.model == $model) | . + {cost: ($total.costUSD * weight / $weight)}] as $found
      | $found[], {name: "(not in a transcript)", model: $model, cost: ($total.costUSD - ($found | map(.cost) | add // 0))}
    ]
  | map(select(.write or (.cost | fabs) >= 0.01))
  | select(any(.write))
  | "",
    "| Agent | Model | Cost | Cache write | Cache read | Output |",
    "|---|---|---|---|---|---|",
    (sort_by(-.cost)[]
      | "| \(.name | gsub("[|\n]"; " ")) | \(.model) | $\(.cost | usd) | \(.write // "") | \(.read // "") | \(.output // "") |")
' "$execution_file" | tee -a "$GITHUB_STEP_SUMMARY" || true
