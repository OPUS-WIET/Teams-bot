# Teams AI Agent — documentation

This directory holds the project's narrative documentation. It's
distinct from three other sources of truth:

| Source | What it is |
|---|---|
| `README.md` (project root) | Quick-start, tool inventory, high-level overview |
| `.pi/skills/*/SKILL.md` | Step-by-step protocols loaded on demand by the LLM agent |
| `docs/` (this directory) | Narrative: how the system works, worked examples, what to do when stuck |

If you're a new operator: start with [`tutorials/01-login-and-call.md`](tutorials/01-login-and-call.md).
If you're a new agent: start with [`agent-onboarding.md`](agent-onboarding.md).
If something's broken: [`troubleshooting.md`](troubleshooting.md).

## Contents

### Architecture and design

- [`architecture.md`](architecture.md) — what the system is, in one diagram and one page
- [`audio-pipeline.md`](audio-pipeline.md) — how the agent speaks and listens in a call
- [`dev-notes.md`](dev-notes.md) — surprises, dead ends, things-that-didn't-work

### Tutorials

- [`tutorials/01-login-and-call.md`](tutorials/01-login-and-call.md) — first end-to-end run, ~2 min
- [`tutorials/02-hold-a-conversation.md`](tutorials/02-hold-a-conversation.md) — listen → think → respond loop, ~10 min
- [`tutorials/03-join-community-meeting.md`](tutorials/03-join-community-meeting.md) — join a community meeting via the Events tab, ~3 min

### Operations

- [`troubleshooting.md`](troubleshooting.md) — symptoms → fixes
- [`agent-onboarding.md`](agent-onboarding.md) — first-read for the LLM agent

### Historical

- [`teams-login-procedure.md`](teams-login-procedure.md) — older reproduction guide (kept for reference; some bits are stale)

## Conventions used in this directory

- Commands are shown as run from the project root (`/home/kacper/Teams-bot`).
- When a command needs `env.bash` sourced, it's shown inline (`source env.bash && tool ...`).
- Coordinates are page pixels in the fixed 1920×1080 viewport.
- Times are local to the host unless explicitly noted.
- "Inside the container" = `docker exec teams-agent bash ...`.
- "From the host" = the project root with `env.bash` sourced.
