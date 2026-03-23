#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Parse GitHub event payload ──────────────────────────────────────
EVENT=$(cat "$GITHUB_EVENT_PATH")
COMMENT_BODY=$(echo "$EVENT" | jq -r '.comment.body')
COMMENT_AUTHOR=$(echo "$EVENT" | jq -r '.comment.user.login')
ISSUE_NUMBER=$(echo "$EVENT" | jq -r '.issue.number')
REPO="$GITHUB_REPOSITORY"

# ── Guard: ignore bot comments ─────────────────────────────────────
if [[ "$COMMENT_AUTHOR" == "github-actions[bot]" ]]; then
  echo "Ignoring bot comment"
  exit 0
fi

# ── Guard: must be a PR, not an issue ──────────────────────────────
HAS_PR=$(echo "$EVENT" | jq -r '.issue.pull_request // empty')
if [[ -z "$HAS_PR" ]]; then
  echo "Not a pull request, skipping"
  gh api "repos/${REPO}/issues/${ISSUE_NUMBER}/comments" \
    -f body="The /quiz command only works on pull requests, not issues."
  exit 0
fi

# ── Helper: post a comment on the PR ───────────────────────────────
post_comment() {
  local body="$1"
  gh api "repos/${REPO}/issues/${ISSUE_NUMBER}/comments" \
    -f body="$body"
}

# ── Helper: call Anthropic API ─────────────────────────────────────
call_claude() {
  local system_prompt="$1"
  local user_message="$2"

  local payload
  payload=$(jq -n \
    --arg model "$QUIZ_MODEL" \
    --arg system "$system_prompt" \
    --arg user "$user_message" \
    '{
      model: $model,
      max_tokens: 4096,
      system: $system,
      messages: [{role: "user", content: $user}]
    }')

  local response
  response=$(curl -s -w "\n%{http_code}" \
    https://api.anthropic.com/v1/messages \
    -H "x-api-key: ${ANTHROPIC_API_KEY}" \
    -H "anthropic-version: 2023-06-01" \
    -H "content-type: application/json" \
    -d "$payload")

  local http_code
  http_code=$(echo "$response" | tail -1)
  local body
  body=$(echo "$response" | sed '$d')

  if [[ "$http_code" -ne 200 ]]; then
    local error_msg
    error_msg=$(echo "$body" | jq -r '.error.message // "Unknown API error"')
    post_comment "## Quiz Error

Failed to call AI model (HTTP $http_code): $error_msg

Please try again with \`/quiz\`."
    exit 1
  fi

  # Extract text content from response
  echo "$body" | jq -r '.content[0].text'
}

# ── Phase routing ──────────────────────────────────────────────────
if [[ "$COMMENT_BODY" == "/quiz-answer"* ]]; then
  PHASE="grade"
elif [[ "$COMMENT_BODY" == "/quiz"* ]]; then
  PHASE="generate"
else
  echo "Comment does not match /quiz or /quiz-answer, skipping"
  exit 0
fi

# ── Fetch PR diff ──────────────────────────────────────────────────
fetch_diff() {
  local diff
  diff=$(gh pr diff "$ISSUE_NUMBER" --repo "$REPO")

  if [[ -z "$diff" ]]; then
    post_comment "## Quiz Error

This PR has no changes to quiz on."
    exit 0
  fi

  # Truncate at last complete file boundary before 50k chars
  if [[ ${#diff} -gt 50000 ]]; then
    local truncated
    truncated=$(echo "$diff" | head -c 50000)
    local last_boundary
    last_boundary=$(echo "$truncated" | grep -n "^diff --git" | tail -1 | cut -d: -f1)
    local boundary_count
    boundary_count=$(echo "$truncated" | grep -c "^diff --git" || true)
    if [[ "$boundary_count" -gt 1 ]]; then
      diff=$(echo "$diff" | head -n "$((last_boundary - 1))")
    else
      # Single file over 50k — just hard-truncate
      diff="$truncated"
    fi
    diff="$diff

NOTE: This diff was truncated because it is very large. Focus your questions on the included changes."
  fi

  echo "$diff"
}

# ── Phase 1: Generate questions ────────────────────────────────────
if [[ "$PHASE" == "generate" ]]; then
  echo "Phase 1: Generating quiz questions..."

  DIFF=$(fetch_diff)
  SYSTEM_PROMPT=$(cat "$SCRIPT_DIR/prompts/generate.txt")

  RESPONSE=$(call_claude "$SYSTEM_PROMPT" "$DIFF")

  # Validate JSON
  if ! echo "$RESPONSE" | jq empty 2>/dev/null; then
    post_comment "## Quiz Error

Failed to parse AI response. Please try again with \`/quiz\`."
    exit 1
  fi

  # Format questions as markdown
  QUESTIONS_MD=$(echo "$RESPONSE" | jq -r '.[] | "\(.id). \(.question)"')

  COMMENT="<!-- vibecode-quiz -->
## PR Quiz

I've reviewed your changes. Please answer these 10 questions to verify your understanding.

Reply with \`/quiz-answer\` followed by your numbered answers (e.g., \`1. Your answer\`).

${QUESTIONS_MD}"

  post_comment "$COMMENT"
  echo "Quiz questions posted successfully."
  exit 0
fi

# ── Phase 2: Grade answers ─────────────────────────────────────────
if [[ "$PHASE" == "grade" ]]; then
  echo "Phase 2: Grading answers..."

  # Find the most recent quiz comment (--paginate + jq -s to merge pages)
  QUIZ_COMMENT=$(gh api "repos/${REPO}/issues/${ISSUE_NUMBER}/comments" --paginate \
    | jq -s '[.[][] | select(.body | contains("<!-- vibecode-quiz -->"))] | last // empty')

  if [[ -z "$QUIZ_COMMENT" || "$QUIZ_COMMENT" == "null" ]]; then
    post_comment "## Quiz Error

No quiz found on this PR. Start one with \`/quiz\`."
    exit 1
  fi

  QUIZ_QUESTIONS=$(echo "$QUIZ_COMMENT" | jq -r '.body')

  # Extract the answers (everything after /quiz-answer)
  ANSWERS=$(echo "$COMMENT_BODY" | sed 's|^/quiz-answer||' | sed 's/^[[:space:]]*//')

  if [[ -z "$ANSWERS" ]]; then
    post_comment "## Quiz Error

No answers provided. Reply with \`/quiz-answer\` followed by your numbered answers."
    exit 1
  fi

  DIFF=$(fetch_diff)
  SYSTEM_PROMPT=$(cat "$SCRIPT_DIR/prompts/grade.txt")

  USER_MESSAGE="## PR Diff
${DIFF}

## Questions Asked
${QUIZ_QUESTIONS}

## Developer's Answers
${ANSWERS}"

  RESPONSE=$(call_claude "$SYSTEM_PROMPT" "$USER_MESSAGE")

  # Validate JSON
  if ! echo "$RESPONSE" | jq empty 2>/dev/null; then
    post_comment "## Quiz Error

Failed to parse grading response. Please try again with \`/quiz-answer\`."
    exit 1
  fi

  # Calculate score
  TOTAL=$(echo "$RESPONSE" | jq '[.[].score] | add')
  PASSING_SCORE="${QUIZ_PASSING_SCORE:-7}"

  if [[ "$TOTAL" -ge "$PASSING_SCORE" ]]; then
    STATUS="PASSED"
    STATUS_EMOJI="✅"
    CHECK_STATE="success"
  else
    STATUS="FAILED"
    STATUS_EMOJI="❌"
    CHECK_STATE="failure"
  fi

  # Build results table
  RESULTS_TABLE="| # | Score | Feedback |
|---|-------|----------|
"
  while IFS= read -r row; do
    id=$(echo "$row" | jq -r '.id')
    score=$(echo "$row" | jq -r '.score')
    explanation=$(echo "$row" | jq -r '.explanation')
    if [[ "$score" -eq 1 ]]; then
      score_display="pass"
    else
      score_display="fail"
    fi
    RESULTS_TABLE="${RESULTS_TABLE}| ${id} | ${score_display} | ${explanation} |
"
  done < <(echo "$RESPONSE" | jq -c '.[]')

  RESULT_COMMENT="## Quiz Results: ${TOTAL}/10 ${STATUS_EMOJI}

${RESULTS_TABLE}
Status: ${STATUS} (${TOTAL}/10, minimum: ${PASSING_SCORE}/10)"

  post_comment "$RESULT_COMMENT"

  # Set commit status on PR HEAD
  HEAD_SHA=$(gh api "repos/${REPO}/pulls/${ISSUE_NUMBER}" --jq '.head.sha')

  gh api "repos/${REPO}/statuses/${HEAD_SHA}" \
    -f state="$CHECK_STATE" \
    -f description="Score: ${TOTAL}/10 (minimum: ${PASSING_SCORE}/10)" \
    -f context="pr-quiz/score"

  echo "Quiz graded: ${TOTAL}/10 — ${STATUS}"
  exit 0
fi
