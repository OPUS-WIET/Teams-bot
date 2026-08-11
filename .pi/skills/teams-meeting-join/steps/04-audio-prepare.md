# Step 4: Audio Prepare — THE CRITICAL STEP

## ⚠️ Read This Before Doing Anything Else

This step is the single most important step in the entire skill.
Get it wrong and `tool stream --speak` will always return
`no audio senders found` for the rest of the session.

## Why This Step Is Critical

Teams creates its `RTCPeerConnection` the moment you click "Join now".
The `RTCPeerConnection` carries your microphone audio to the other
participants.

The `--prepare` command installs a JavaScript init script that:
1. Overrides `window.RTCPeerConnection` with a tracking wrapper
2. Every time Teams calls `new RTCPeerConnection(...)`, the wrapper
   captures a reference to the real connection
3. It stores all captured connections in `window.__teamsPeerConnections`
4. `window.__teamsSpeak(b64Audio)` then replaces the audio sender's track
   with a TTS-generated one for the duration of your speech

If the init script is installed **AFTER** Teams creates its
`RTCPeerConnection` instances, `__teamsPeerConnections` is empty.
`window.__teamsSpeak` finds zero connections to inject audio into.
Result: `no audio senders found`. There is **no recovery** except
leaving the meeting and rejoining with the correct sequence.

## The Correct Sequence

```
Step 3: At prejoin page (Join now visible)
Step 4: Run  tool stream --prepare --no-reload
        → Init script installed on the prejoin page
        → Page NOT reloaded
Step 5: Immediately click "Join now"  ← peer connections created WITH init script
```

The init script must be running BEFORE Teams creates the peer connections.
Clicking "Join now" triggers that creation.

## ⚠️ The --no-reload Flag Is Mandatory

The `--prepare` command has two modes:

| Command | What it does | When to use |
|---|---|---|
| `tool stream --prepare` (default) | Installs init script + reloads page to main Teams URL | When NOT on a meeting prejoin page |
| `tool stream --prepare --no-reload` | Installs init script, NO reload | **When on the prejoin page** |

If you use the default (with reload) while on the prejoin page:
1. `ctx.add_init_script()` registers the script in the browser context
2. `page.evaluate()` installs it on the prejoin page
3. `page.reload()` reloads to the main Teams URL — prejoin state is lost
4. You navigate back to the meeting → a NEW prejoin page loads without the script
5. You click Join → peer connections created → `__teamsPeerConnections` is empty

Always use `--no-reload` when you are already on the prejoin page.

## Procedure

### 4.1. Verify prejoin is still visible

```bash
tool map --scan 2>&1 | grep -E '"label"' | grep -E 'Join now'
```

If the prejoin is gone (redirected or timed out), go back to Step 3.

### 4.2. Run --prepare --no-reload

```bash
source env.bash
tool stream --prepare --no-reload 2>&1
```

Expected output:
```json
{
  "status": "ok",
  "action": "prepare",
  "reload": false,
  "url": "https://teams.live.com/v2/",
  "message": "Init script installed. No reload — ready to click call/meeting button."
}
```

### 4.3. Verify the init script is installed

```python
import sys; sys.path.insert(0, 'tools')
from _cdp import connect

with connect() as (pw, browser, ctx, page):
    r = page.evaluate('''() => {
        return {
            hasSpeak: typeof window.__teamsSpeak,
            hasPeers: typeof window.__teamsPeerConnections,
            hasAudioInjector: typeof window.__teamsAudioInjectorInstalled,
        };
    }''')
    print(r)
```

Expected result:
```python
{'hasSpeak': 'function', 'hasPeers': 'object', 'hasAudioInjector': 'boolean'}
```

`hasSpeak: 'function'` means the init script is installed and running.

### 4.4. ⚠️ Do NOT navigate away from this page

No `tool browser --url`, no `tool capture`, no `tool map`. Nothing that
might cause a navigation or page change. You have one job left:
click "Join now".

### 4.5. Click Join now

Using the coordinates from Step 3:

```bash
tool click --x 1429 --y 772
# Or by selector:
tool click --locator '#prejoin-join-button'
```

### 4.6. Verify the call connected

```bash
sleep 6
tool map --scan 2>&1 | grep -E '"label"' | grep -E 'In a call|Leave|Chat|Mute mic'
```

You should see:
- `Your profile, status In a call` (in the top nav bar)
- `Leave` button
- `Mute mic` button
- `Chat` button

If the status is "Available" or "Busy" instead of "In a call", the call
did not connect. Try again from Step 3.

## Next Step

Proceed to [Step 5: Conversational Loop](./05-conversational-loop.md)
