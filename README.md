# vibecode-questions

**Do you actually understand your PR?**

A GitHub Action that quizzes developers on their own pull requests. In the age of AI agents writing code, this is a simple gate to ensure humans still understand what's being merged.

## The Problem

AI coding agents are shipping more code than ever. Developers review and merge PRs they didn't write — and sometimes don't fully understand. This creates a growing gap between what's in the codebase and what the team actually knows. When something breaks, nobody knows why, because nobody truly understood the change in the first place.

## The Solution

When someone comments `/quiz` on a PR, an AI agent:

1. Reads the diff
2. Generates 10 questions — a mix of **"do you understand this code?"** and **"have you thought about this?"**
3. Posts them as a PR comment
4. Waits for the developer to answer (via `/quiz-answer`)
5. Grades the answers and posts the results
6. Sets a commit status check (pass/fail)

**Minimum score to merge: 7/10** (configurable).

Teams can make this a required check — no understanding, no merge.

## Quick Setup

1. Add your `ANTHROPIC_API_KEY` to your repo's secrets
2. Create `.github/workflows/quiz.yml`:

```yaml
name: PR Quiz
on:
  issue_comment:
    types: [created]

permissions:
  contents: read
  pull-requests: write
  statuses: write

jobs:
  quiz:
    if: |
      contains(github.event.comment.body, '/quiz') ||
      contains(github.event.comment.body, '/quiz-answer')
    runs-on: ubuntu-latest
    steps:
      - uses: your-org/vibecode-questions@v1
        with:
          anthropic-api-key: ${{ secrets.ANTHROPIC_API_KEY }}
```

3. That's it.

## Usage

On any PR:

```
/quiz
```

The bot posts 10 questions. You reply:

```
/quiz-answer
1. It returns null when the input is empty
2. The retry was increased because of timeout issues in production
3. ...
```

The bot grades you and posts results.

## Options

| Input | Default | Description |
|-------|---------|-------------|
| `anthropic-api-key` | *(required)* | Your Anthropic API key |
| `model` | `claude-sonnet-4-6-20250514` | Claude model to use |
| `passing-score` | `7` | Minimum score out of 10 |

## Why This Exists

This project is built for the era where AI agents code faster than humans can review. The question isn't whether AI can write code — it's whether anyone on the team understands what was written. If you can't answer 7 out of 10 questions about your own PR, maybe it shouldn't be merged yet.

## License

MIT
