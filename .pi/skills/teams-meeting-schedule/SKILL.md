---
name: teams-meeting-schedule
description: "Autonomously execute scheduled MS Teams meetings defined in `docs/scenarios/general_schedule.md` and detailed scenario files (`docs/scenarios/01-*.md` to `08-*.md`). Covers joining via Calendar UI, adopting dynamic LLM roles, tracking time triggers for camera/microphone usage, and emitting UTC audit logs for PCAP labeling."
---

# Teams Meeting Schedule & Execution Protocol

## 30-Second Summary

- Schedule master index lives at `docs/scenarios/general_schedule.md`.
- Active scenario files live at `docs/scenarios/01-pary-architektura.md` through `docs/scenarios/08-town-hall.md`.
- You will receive your identity (e.g., `User 1` / `U1`) in the task context at session start.
- Check system time (`date +%H:%M`) and load the active scenario block.
- Join meetings **strictly via the Teams Calendar UI** (DOM click-based, matching topic/pair labels).
- Execute a **Listen $\rightarrow$ Think $\rightarrow$ Speak** loop using transcripts (`tool transcribe --get-latest`) and TTS (`tool stream --speak`).
- Inject camera feed at assigned windows via `python3 tools/video_stream.py --inject-video /data/fake-video.webm`.
- Audit every A/V action (`tool audit --event media_used`) with exact UTC timestamps for PCAP labeling.

---

## 1. Pre-flight & Scenario Parsing

1. **Confirm CDP Connection:**
```bash
tool browser --check

```

2. **Check System Time & Map Scenario:**
```bash
date +%H:%M

```


Map the current time to the corresponding scenario file:
* `08:00 - 09:00` $\rightarrow$ `docs/scenarios/01-pary-architektura.md`
* `09:00 - 10:00` $\rightarrow$ `docs/scenarios/02-tria-frontend-backend.md`
* `10:00 - 11:00` $\rightarrow$ `docs/scenarios/03-kwartety-devops.md`
* `11:00 - 12:00` $\rightarrow$ `docs/scenarios/04-mieszane-pary.md`
* `12:00 - 13:00` $\rightarrow$ `docs/scenarios/05-integracja-praca-hybrydowa.md`
* `13:00 - 14:00` $\rightarrow$ `docs/scenarios/06-oktawy.md`
* `14:00 - 15:00` $\rightarrow$ `docs/scenarios/07-tria-narzedzia.md`
* `15:00 - 16:00` $\rightarrow$ `docs/scenarios/08-town-hall.md`


3. **Read Scenario & Find Your Identity Assignment:**
Read the active scenario file and locate the section corresponding to your assigned identity (e.g., `User 1`).
*Example from `01-pary-architektura.md`:*
* **Meeting Topic/Title:** "Struktura kodu" (Para 1)
* **Stance/Role:** "Stoi za monolitem."
* **Camera Window:** `08:15 – 08:45`

---

## 2. Calendar UI Join Workflow

Always navigate and join via the Teams Calendar tab:

```bash
# Step 1: Open Calendar Tab
tool click --locator '[aria-label*="Calendar" i]'
sleep 3

# Step 2: Capture screen and locate event by topic/pair name
tool capture -o captures/sched_cal_view.png
tool map --find "Struktura kodu" --first

# Step 3: Click event box and join
tool click --x <X> --y <Y>
sleep 2
tool click --locator 'button:has-text("Join now")'
sleep 5

```

---

## 3. Time-Bound A/V Control & PCAP Audit Logging

Continuously monitor `date +%H:%M` during the meeting loop:

| Trigger | Action | Executable Command |
| --- | --- | --- |
| **Meeting Start** | Join via Calendar UI | Follow Section 2 |
| **Cam Window Start** | Start Video Stream | `python3 tools/video_stream.py --inject-video /data/fake-video.webm` |
| **Cam Window End** | Stop Video Stream | Auto-handled on video playback completion |
| **Meeting End** | Hang Up | `tool click --locator '#hangup-button'` |

### Mandatory Audit Logging (for PCAP Alignment)

Emit an audit log entry immediately before or after invoking media tools:

```bash
tool audit --event media_used --detail "bot=User1 meeting=01-pary media=camera status=start"
tool audit --event media_used --detail "bot=User1 meeting=01-pary media=microphone status=tts_speak"

```

---

## 4. Dynamic Discussion Loop (Listen -> Think -> Speak)

Once joined, adapt to your assigned stance from the scenario file:

1. **Listen:** Get the latest transcript:
```bash
tool transcribe --get-latest

```


2. **Think:** Reason internally in your context using your assigned stance (e.g., defending monolithic architecture against arguments made by User 2).
3. **Speak:** Synthesize and inject a short (1–3 sentences) contextual reply:
```bash
tool stream --speak "Monolit zapewnia wyższą spójność danych i prostsze środowisko deweloperskie."
tool audit --event media_used --detail "bot=User1 meeting=01-pary media=microphone status=tts_speak"

```



### Discussion Moderation Rules (If assigned as Moderator)

* **Keep Order:** If another user speaks for too long or strays off-topic, intervene using TTS (`tool stream --speak`).
* **Timekeeping:** Announce remaining time when approaching the scenario end window (e.g., "5 minutes remaining").
* **Guide Agenda:** Pass the floor to specific users according to the scenario flow (e.g., "User 2, what is your view on this?").
* **Summarize:** Provide brief summaries before concluding the session or moving to the next section.

---

## 5. Execution Example (08:00 - 09:00 Block / User 1)

```bash
# 1. Parse active scenario file
cat docs/scenarios/01-pary-architektura.md
# Context: I am User 1. Topic: "Struktura kodu", Stance: Pro-Monolith, Cam: 08:15-08:45

# 2. Open Calendar and Join
tool click --locator '[aria-label*="Calendar" i]'
sleep 3
tool map --find "Struktura kodu" --first
tool click --x 450 --y 320
sleep 2
tool click --locator 'button:has-text("Join now")'
sleep 5

# 3. Discussion Loop (around 08:05)
LAST_TXT=$(tool transcribe --get-latest | jq -r .text)
# User 2 said: "Moduły pozwalają na niezależne wdrażanie."
tool stream --speak "Monolit eliminuje narzut sieciowy i wywołania RPC między usługami."
tool audit --event media_used --detail "bot=User1 meeting=01-pary media=microphone status=tts_speak"

# 4. Check time -> 08:15 (Camera Window Start)
python3 tools/video_stream.py --inject-video /data/fake-video.webm
tool audit --event media_used --detail "bot=User1 meeting=01-pary media=camera status=start"

# 5. Check time -> 09:00 (Meeting End)
tool click --locator '#hangup-button'
tool audit --event meeting_end --detail "bot=User1 meeting=01-pary"

```

---

## 6. Hard Rules

1. **Strict Calendar Joining:** Never use direct URLs to join meetings. Always use the Teams Calendar UI.
2. **Strict Time Limits:** Always leave the meeting (`#hangup-button`) when the hour block ends.
3. **Mandatory PCAP Auditing:** Every camera injection and TTS speech invocation MUST emit a `tool audit` line with precise UTC details.
4. **No Static Script Files:** Speech responses must be generated dynamically based on incoming transcripts and your assigned role stance.