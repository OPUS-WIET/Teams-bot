# Tutorial 1 — login and place a call

Goal: log in to Microsoft Teams in the headless Chromium running
inside the container, then place an audio call to a contact that's
on the allowlist, and speak "Hello".

Time: 2-3 minutes if you're already logged in (cookies persisted),
5-10 minutes including the login flow.

## Prerequisites

- Docker installed, container image built (`teams-agent:latest`)
- `$TEAMS_EMAIL` and `$TEAMS_PASSWORD` set in the environment
  (or in a `.env` file in the project root)
- The contact you want to call is in `config/contacts.yaml` with
  `allowed_actions: [call]`

## Step 1 — start the container

```bash
cd /path/to/Teams-bot
docker compose up -d
```

Wait a few seconds, then verify:

```bash
docker compose ps
# NAME          IMAGE                STATUS
# teams-agent   teams-agent:latest   Up 5 seconds

curl -s --max-time 3 http://localhost:9222/json/version
# {
#    "Browser": "Chrome/131.0.6778.33",
#    "Protocol-Version": "1.3",
#    ...
# }
```

If `curl` times out, give it another 5 seconds. If it still times
out after a minute, the entrypoint is stuck — read
`docker compose logs entrypoint` and see `docs/troubleshooting.md`.

## Step 2 — verify from the host

```bash
cd /path/to/Teams-bot
source env.bash                       # sets CDP_URL and puts `tool` on PATH
tool browser --check
# {
#   "status": "ok",
#   "cdp_url": "http://localhost:9222",
#   "browser": "Chrome/131.0.6778.33",
#   "protocol": "1.3"
# }
```

## Step 3 — check whether you're already logged in

```bash
tool browser --url https://teams.live.com/v2/
sleep 4
tool capture -o captures/tutorial-01-landing.png
```

Now read the PNG. You're looking for one of two things:

- **Top-right shows a colored circle with your initials** (e.g. "US"
  for User1 Surname) — you're already logged in. Skip to Step 5.
- **Center of the page says "Sign in"** with a button — you need
  to log in. Continue to Step 4.

## Step 4 — log in (only if Step 3 showed the sign-in page)

```bash
# Make sure creds are in the environment
echo "TEAMS_EMAIL is set: ${TEAMS_EMAIL:+yes}"
echo "TEAMS_PASSWORD is set: ${TEAMS_PASSWORD:+yes}"

tool login
```

The `tool login` command will print a series of JSON status objects
as it drives the Microsoft login flow. It will pause for human
input on any 2FA prompt (which is by design — the agent does not
handle 2FA).

After `tool login` finishes, you should see the Teams home page:

```bash
tool capture -o captures/tutorial-01-after-login.png
# Read the PNG — top-right should have your avatar, not a Sign in link
```

## Step 5 — find the contact and validate the allowlist

```bash
tool contacts --list
# Name                 Teams Display Name        Allowed Actions
# ----------------------------------------------------------------------
# Jan Kowalski         Jan Kowalski              call, message
# Anna Nowak           Anna N.                   message
# Bot Agent 02         TeamsBot02                call, message
# User2 Surname        User2 Surname             call, message
```

Pick a contact. **Always** validate before placing the call:

```bash
tool contacts --validate "User2 Surname" --action call
# {
#   "allowed": true,
#   "contact": "User2 Surname",
#   "teams_display_name": "User2 Surname",
#   "action": "call"
# }
```

If `allowed` is `false`, stop here. Read the `reason` field and
either add the contact to `config/contacts.yaml` (and ask the user
to confirm) or pick a different contact.

## Step 6 — open the contact's chat

The chat list is in the left sidebar. The contact "User2 Surname"
sits under "Chats". Click it:

```bash
tool click --x 248 --y 314
sleep 2
tool capture -o captures/tutorial-01-contact-open.png
```

You should see the chat with User2 open in the main panel.

If your viewport positions are different (different sidebar width
or zoom level), use a selector instead:

```bash
tool click --locator '#menur13'    # the User2 Surname tree item
```

## Step 7 — start the audio call

The audio call button is in the top-right of the chat header:

```bash
tool click --locator '[data-tid="chat-call-audio-button"]'
sleep 5
tool capture -o captures/tutorial-01-calling.png
```

The page should now show either:

- A "Calling..." screen with a Leave button (if the contact hasn't
  picked up yet), or
- The call in progress with timer, mute/leave controls, and the
  remote party's avatar tile.

If you see a popup asking for camera/microphone permission, click
"Allow" — it shouldn't happen because the Chromium flags include
`--use-fake-ui-for-media-stream` which auto-accepts, but if it
does, click the visible "Allow" button.

## Step 8 — speak "Hello"

```bash
tool stream --speak "Hello"
# {
#   "status": "ok",
#   "action": "inject_audio_via_js",
#   "file": "/home/kacper/Teams-bot/data/teams-tts-XXXXXX.wav",
#   "duration_s": 1.2,
#   "audio_duration_s": 0.89,
#   "played_ms": 873,
#   "senders_replaced": 1,
#   "text": "Hello",
#   "tts": { ... }
# }
```

The important field is `senders_replaced: 1`. If it's `0`, the
peer connection didn't have an audio sender (i.e. the call isn't
actually connected yet). Wait a few more seconds and retry.

If the response is `js_error: no audio senders found`, the audio
injector isn't installed. Reload the page (which re-fires the
context's init script) and try again:

```bash
tool browser --url https://teams.live.com/v2/
sleep 4
# re-open the contact and re-call
```

## Step 9 — hang up

```bash
tool click --locator '#hangup-button'
sleep 2
tool capture -o captures/tutorial-01-after-hangup.png
```

You should be back at the chat view, with no call controls.

## Step 10 — audit

```bash
tool audit --event task_end --detail "Tutorial 1: called User2, said Hello" --iterations 8
```

## What you should have learned

- The container is one service, one long-running Chromium. You
  never relaunch it.
- `tool browser --check` is your first sanity check.
- `tool contacts --validate` is mandatory before any outgoing
  action.
- The audio call is two clicks: open the chat, click the
  audio-call button.
- `tool stream --speak` injects TTS into the call. `senders_replaced:
  1` means it worked.
- The audio injector init script is installed on the browser
  context (persists across page loads in the same session) and is
  re-fired by `tool browser --url`.

## Where to go next

- **Tutorial 2** — [`02-hold-a-conversation.md`](02-hold-a-conversation.md)
  walks through the listen-respond loop, which is what you do
  *after* the call is connected and "Hello" has been spoken.
- **Troubleshooting** — [`../troubleshooting.md`](../troubleshooting.md)
  if any step failed.

## Files created by this tutorial

```
captures/tutorial-01-landing.png
captures/tutorial-01-after-login.png     (if you logged in)
captures/tutorial-01-contact-open.png
captures/tutorial-01-calling.png
captures/tutorial-01-after-hangup.png
data/teams-tts-XXXXXX.wav                (TTS file, deleted after speak by default)
```
