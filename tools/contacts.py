#!/usr/bin/env python3
"""Contact management tool for Teams AI Agent."""

import argparse
import json
import os
import sys
from pathlib import Path

try:
    import yaml
    from rapidfuzz import fuzz, process
except ImportError:
    print("ERROR: Install dependencies: pip install pyyaml rapidfuzz", file=sys.stderr)
    sys.exit(1)


CONTACTS_FILE = Path("config/contacts.yaml")


def load_contacts():
    """Load contacts from YAML file."""
    if not CONTACTS_FILE.exists():
        return []
    
    with open(CONTACTS_FILE) as f:
        data = yaml.safe_load(f)
    
    return data.get("contacts", [])


def list_contacts():
    """List all approved contacts."""
    contacts = load_contacts()
    
    if not contacts:
        print("No contacts configured. See config/contacts.yaml")
        return
    
    print(f"{'Name':<20} {'Teams Display Name':<25} {'Allowed Actions':<20}")
    print("-" * 70)
    
    for c in contacts:
        name = c.get("name", "")
        display = c.get("teams_display_name", "")
        actions = ", ".join(c.get("allowed_actions", []))
        print(f"{name:<20} {display:<25} {actions:<20}")


def find_contact(query):
    """Find a contact by name (fuzzy search)."""
    contacts = load_contacts()
    
    if not contacts:
        return None
    
    names = [c.get("name", "") for c in contacts]
    matches = process.extract(
        query,
        names,
        scorer=fuzz.token_set_ratio,
        limit=3
    )
    
    if matches and matches[0][1] >= 60:
        for c in contacts:
            if c.get("name") == matches[0][0]:
                return c
    
    return None


def validate_contact(name, action):
    """Validate that a contact exists and is allowed to perform an action."""
    contacts = load_contacts()
    
    # Find contact
    contact = None
    for c in contacts:
        if c.get("name", "").lower() == name.lower():
            contact = c
            break
    
    if not contact:
        return {"allowed": False, "reason": "contact not found"}
    
    allowed_actions = contact.get("allowed_actions", [])
    
    if action not in allowed_actions:
        return {
            "allowed": False,
            "reason": f"action '{action}' not allowed for {name}",
            "contact": contact.get("name"),
            "allowed_actions": allowed_actions
        }
    
    return {
        "allowed": True,
        "contact": contact.get("name"),
        "teams_display_name": contact.get("teams_display_name"),
        "action": action
    }


def main():
    parser = argparse.ArgumentParser(description="Manage approved contacts")
    parser.add_argument("--list", action="store_true", help="List all contacts")
    parser.add_argument("--find", metavar="NAME", help="Find contact by name")
    parser.add_argument("--validate", metavar="NAME", help="Validate contact exists")
    parser.add_argument("--action", choices=["call", "message"], help="Action to validate")
    
    args = parser.parse_args()
    
    try:
        if args.list:
            list_contacts()
            sys.exit(0)
        
        elif args.find:
            result = find_contact(args.find)
            if result:
                print(json.dumps(result, indent=2))
                sys.exit(0)
            else:
                print(json.dumps({"found": False}))
                sys.exit(1)
        
        elif args.validate:
            if not args.action:
                print("ERROR: --action required with --validate", file=sys.stderr)
                sys.exit(1)
            
            result = validate_contact(args.validate, args.action)
            print(json.dumps(result, indent=2))
            sys.exit(0 if result.get("allowed") else 1)
        
        else:
            # Default: show all contacts
            list_contacts()
            sys.exit(0)
    
    except Exception as e:
        print(json.dumps({"status": "error", "error": str(e)}), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()