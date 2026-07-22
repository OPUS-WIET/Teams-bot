# Tutorial 3 — join a community meeting

Goal: navigate to a Microsoft Teams community, open its Events tab,
and join a scheduled meeting — all via the headless browser driven by
CDP.

Time: 2–4 minutes (if already logged in).

## Prerequisites

- Docker installed, container image built (`teams-agent:latest`)
- `$TEAMS_EMAIL` and `$TEAMS_PASSWORD` set in the environment
  (or in a `.env` file in the project root)
- The community and meeting must exist in Teams. This tutorial uses
  "Dummy Office" and "Meeting 1" as examples — substitute your own
  community name and meeting title.

## Step 1 — verify the container and browser

```bash
cd /path/to/Teams-bot
docker compose ps
# NAME          IMAGE                STATUS
# teams-agent   teams-agent:latest   Up X minutes

source env.bash                        # sets CDP_URL=http://localhost:9222
tool browser --check
# {
#   "status": "ok",
#   "cdp_url": "http://localhost:9222",
#   "browser": "Chrome/131.0.6778.33",
#   "protocol": "1.3"
# }
```

If the browser is unreachable, restart the container:

```bash
docker compose restart teams-agent
sleep 5
tool browser --check
```

## Step 2 — navigate to Teams

```bash
tool browser --url https://teams.live.com/v2/
sleep 4
tool capture -o captures/tutorial-03-teams-home.png
```

Read the PNG. You should see the Teams sidebar with tabs: Chat, Meet,
People, **Communities**, Calendar, Activity.

If you see a "Sign in" screen instead, run `tool login` and wait
for it to complete before continuing.

## Step 3 — open the Communities section

Look at the left sidebar. Click **Communities**:

```bash
tool click --locator '[aria-label="Communities"]'
# or by coordinates (y varies with sidebar height):
# tool click --x 34 --y 202
sleep 3
tool capture -o captures/tutorial-03-communities-open.png
```

You should now see the community list in the main panel. Look for
your community name (e.g. "DODummy Office").

## Step 4 — open the community

Find your community in the list and click it:

```bash
# Option A — by aria-label (may not always resolve):
tool click --locator '[aria-label="DODummy Office"]'

# Option B — by scanning for the element and clicking by coordinates:
tool map --find "Dummy Office" --first
# returns {match: {center: [311, 195]}}
tool click --x 311 --y 195
sleep 3
tool capture -o captures/tutorial-03-community-open.png
```

You should now be inside the community. The main panel shows the
community's tabs: **Posts**, Files, Photos, **Events**.

## Step 5 — open the Events tab

Click **Events**:

```bash
tool click --locator '[data-tid="communities-open-events-button"]'
# coordinates (visible in screenshot): x=1753, y=357
sleep 3
tool capture -o captures/tutorial-03-events-open.png
```

You should now see a list of scheduled events. Look for the meeting
you want to join. Each event shows its title, date/time, and a
**Join** button.

## Step 6 — join the meeting

Find the meeting in the list and click **Join**:

```bash
# By data-tid (the Join button):
tool click --locator '[data-tid="calv2-join-button"]'

# If there are multiple meetings, be more specific:
# tool click --locator '[aria-label*="Meeting 1"]'

sleep 3
tool capture -o captures/tutorial-03-pre-join-lobby.png
```

You should now see the **pre-join lobby** — a settings panel where
you can choose:
- Camera on/off
- Microphone on/off
- Audio source (Computer audio / Phone audio / Don't use audio)
- A **Join now** button at the bottom

## Step 7 — join from the lobby

Review the settings (camera and mic are off by default — this is
fine for a silent join). Click **Join now**:

```bash
tool click --locator 'button:has-text("Join now")'
# coordinates: x=1429, y=771
sleep 5
tool capture -o captures/tutorial-03-in-meeting.png
```

## Step 8 — verify you are in the meeting

Read the screenshot. The following signs confirm a successful join:

| Sign | Where to look |
|---|---|
| User status changed to **"In a call"** | Top-right profile area |
| Call timer showing `--:--` | Top-center of the meeting view |
| Meeting controls: Record, Chat, People, Leave | Bottom toolbar |
| **Leave** button visible | Bottom-right |

If the pre-join lobby is still showing, wait another 5 seconds and
capture again. Some meetings have a waiting room that the organiser
must admit.

If you see an error ("Couldn't start the meeting" or similar), the
meeting may not be starting yet, or the organiser has disabled
joining. Wait a minute and retry Step 7.

## Step 9 — leave when done

```bash
tool click --locator 'button:has-text("Leave")'
# or: tool click --locator '[aria-label="Leave"]'
sleep 2
tool capture -o captures/tutorial-03-after-leave.png
```

You should be back at the community Events view or the Teams home
page. Your status should revert from "In a call" to "Available".

## Step 10 — audit

```bash
tool audit --event task_end \
  --detail "Tutorial 3: joined Meeting 1 in Dummy Office community via Events tab" \
  --iterations 7
```

## What you should have learned

- The community section is accessed via the **Communities** tab in
  the left sidebar, not a separate URL.
- Each community has its own **Events** sub-tab; meetings are listed
  there.
- The join flow is: Communities → click community → Events tab →
  Join button → Join now (pre-join lobby) → **in meeting**.
- There are two "Join" clicks: one on the event card, one in the
  pre-join lobby. Both are necessary.
- The user status badge ("In a call") is a reliable signal that the
  join succeeded, even before the meeting UI fully renders.

## Where to go next

- **Tutorial 2** — [`02-hold-a-conversation.md`](02-hold-a-conversation.md)
  covers the listen → think → respond loop for an active call.
- **Troubleshooting** — [`../troubleshooting.md`](../troubleshooting.md)
  if any step failed.

## Files created by this tutorial

```
captures/tutorial-03-teams-home.png
captures/tutorial-03-communities-open.png
captures/tutorial-03-community-open.png
captures/tutorial-03-events-open.png
captures/tutorial-03-pre-join-lobby.png
captures/tutorial-03-in-meeting.png
captures/tutorial-03-after-leave.png
```
