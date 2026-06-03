---
name: contacts
description: Loads and queries the approved contact list from config/contacts.yaml.
  The agent may ONLY initiate calls or messages to contacts on this list.
  Use before any outgoing communication action.
---

# Contacts

## List all approved contacts

    python tools/contacts.py --list

Prints the contacts table:

    name              teams_display_name      notes
    ─────────────────────────────────────────────────────
    Jan Kowalski      Jan Kowalski            test contact
    Anna Nowak        Anna N.                 project lead
    Bot Agent 02      TeamsBot02              peer agent

## Find a contact by name (fuzzy search)

    python tools/contacts.py --find "Jan Kow"

Returns:
    {
      "name": "Jan Kowalski",
      "teams_display_name": "Jan Kowalski",
      "notes": "test contact",
      "allowed_actions": ["call", "message"]
    }

If no match found, returns null. Do NOT proceed with the action.

## Validate before calling or messaging

    python tools/contacts.py --validate "Jan Kowalski" --action call

Returns { "allowed": true } or { "allowed": false, "reason": "not in contact list" }.

Always run this check before initiating any outgoing call or message.

## contacts.yaml format

    contacts:
      - name: Jan Kowalski
        teams_display_name: Jan Kowalski
        notes: test contact
        allowed_actions:
          - call
          - message

      - name: Anna Nowak
        teams_display_name: Anna N.
        notes: project lead
        allowed_actions:
          - message

      - name: Bot Agent 02
        teams_display_name: TeamsBot02
        notes: peer agent on server-02
        allowed_actions:
          - call
          - message

## Audit Log

    python tools/audit_logger.py --tool contacts --params '{"action": "validate", "contact": "Jan Kowalski", "result": "allowed"}'
