# Step 5: Conversational Loop

## Goal

Listen to the other participants via transcripts, reason about what they
said, and respond with TTS in an exchange-style conversation.

## Overview of the Loop

```
┌─────────────────────────────────────────┐
│  WAIT for new transcript file           │
│  (poll /data/transcripts/ every ~15s)  │
└─────────────────┬───────────────────────┘
                  ▼
┌─────────────────────────────────────────┐
│  READ the transcript text               │
│  (skip noise/single words)              │
└─────────────────┬───────────────────────┘
                  ▼
┌─────────────────────────────────────────┐
│  REASON about what was said             │
│  (formulate a contextual reply)          │
└─────────────────┬───────────────────────┘
                  ▼
┌─────────────────────────────────────────┐
│  SPEAK the reply via TTS                │
│  tool stream --speak "..."               │
└─────────────────┬───────────────────────┘
                  ▼
┌─────────────────────────────────────────┐
│  SKIP TTS echo: update LAST_FILE       │
│  (prevent responding to own voice)       │
└─────────────────┬───────────────────────┘
                  ▼
              Loop back
```

## Before Starting the Loop

### 5.1. Establish the baseline transcript

```bash
LAST_FILE=$(ls -t /data/transcripts/*.txt | head -1)
echo "Baseline: $LAST_FILE"
cat "$LAST_FILE"
```

This is your starting point — any file newer than this is the other
party's response.

### 5.2. Read the meeting topic (from Step 2)

Remember what you're discussing. The conversation should be grounded in
the meeting description and each participant's stated position.

### 5.3. The poll script

Run this bash loop to listen for responses:

```bash
LAST_FILE="transcript-20260811-063820.txt"  # set from 5.1

for i in $(seq 1 40); do   # 40 iterations × ~15s = ~10 minutes
    sleep 15

    # Get latest transcript
    RESULT=$(tool transcribe --get-latest 2>/dev/null)
    FILE=$(echo "$RESULT" | grep -oP '"file":\s*"\K[^"]+' | head -1)
    TEXT=$(echo "$RESULT" | grep -oP '"text":\s*"\K[^"]+' | head -1)

    if [ -n "$FILE" ] && [ "$FILE" != "$LAST_FILE" ]; then
        echo ">>> USER SAID: $TEXT (file: $FILE)"

        # Skip garbage transcripts
        CLEANED=$(echo "$TEXT" | tr -d '[:punct:]' | tr -s ' ' | xargs)
        WORDS=$(echo "$CLEANED" | wc -w)
        if [ "$WORDS" -lt 3 ]; then
            echo "    [skipping: too short]"
            LAST_FILE="$FILE"
            continue
        fi

        # REASON about the text here
        # (in your own context — decide on a reply)

        # SPEAK the reply
        tool stream --speak "<your contextual reply>" 2>&1

        # Skip TTS echo: update LAST_FILE
        sleep 5   # let TTS finish
        NEWEST=$(ls -t /data/transcripts/*.txt | head -1)
        LAST_FILE="$NEWEST"
    fi
done
```

## Rules for Responding

1. **Match the language.** English transcript → English reply.
   Polish transcript → Polish reply. Etc.

2. **Be contextual.** Don't just say "got it" or "I agree" — engage
   with the actual argument. Challenge it, expand on it, or counter it.

3. **Keep it concise.** 1–3 sentences. Long monologues feel unnatural
   in a call.

4. **Skip garbage.** If the transcript is just "the", "a", or
   single-word noise fragments, update `LAST_FILE` and keep listening.

5. **Never reply to yourself.** After `tool stream --speak`, Vosk will
   transcribe your own TTS audio (it plays through the monitor source).
   Update `LAST_FILE` to the newest transcript file after each speak to
   skip the echo.

6. **Watch for wrap-up.** The other party may say "let's wrap up",
   "goodbye", "see you next time", etc. Acknowledge and end gracefully.

## Detecting End of Conversation

Watch for these phrases in transcripts:
- "wrap up", "let's stop", "end here"
- "goodbye", "see you", "see you next"
- "thank you for the conversation"
- "that's it for today"

When detected, send a graceful goodbye and proceed to Step 6.

## Common Transcript Patterns

| Transcript | Meaning | Action |
|---|---|---|
| `"the the the"` | Silence/noise | Skip |
| `"the i think ..."` | Other party speaking | Reason & respond |
| `"the the hello how are you"` | Greeting | Respond with greeting |
| `"the okay goodbye"` | Ending conversation | Send goodbye, go to Step 6 |
| `"the"` + then same file again | TTS echo | Update LAST_FILE only |

## Verifying the Call Is Still Active

If you see these missing from the map, the call ended:
- `In a call` status
- `Leave` button
- `#call-duration-custom` (call timer)

If the call ended unexpectedly, stop the loop and log the event.

## Next Step

Proceed to [Step 6: Leave the Meeting](./06-leave-meeting.md)
