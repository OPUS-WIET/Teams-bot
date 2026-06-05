---
name: contacts
description: "Loads and queries the approved contact list from config/contacts.yaml. The agent may ONLY initiate calls or messages to contacts on this list. Use before any outgoing communication action."
---

# Contacts

## List all approved contacts

    tool contacts --list

Prints the contacts table:

```
Name                 Teams Display Name        Allowed Actions     
----------------------------------------------------------------------
Jan Kowalski         Jan Kowalski              call, message       
Anna Nowak           Anna N.                   message             
```

## Find a contact by name (fuzzy search)

    tool contacts --find "Jan Kow"

Returns:
    {
      "name": "Jan Kowalski",
      "teams_display_name": "Jan Kowalski",
      "allowed_actions": ["call", "message"]
    }

If no match found, returns null. Do NOT proceed with the action.

## Validate before calling or messaging

    tool contacts --validate "Jan Kowalski" --action call

Returns { "allowed": true } or { "allowed": false, "reason": "..." }.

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

## Safety Rules

- NEVER initiate calls to contacts not in this list
- NEVER send messages to contacts not in this list
- ALWAYS validate contact and action before proceeding

## Workflow

    tool contacts --validate "Jan Kowalski" --action call
    # If allowed: proceed with call automation
    # If not allowed: report error and stop

## Audit Log

    tool audit --tool contacts --params '{"action": "validate", "contact": "Jan Kowalski", "result": "allowed"}'
