#!/usr/bin/env python3
"""Structured audit logger for Teams AI Agent."""

import argparse
import json
import os
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

try:
    import structlog
except ImportError:
    print("ERROR: structlog not installed. Run: pip install structlog", file=sys.stderr)
    sys.exit(1)


LOG_DIR = Path("logs")
LOG_FILE = LOG_DIR / "audit.jsonl"
AGENT_ID = os.environ.get("AGENT_ID", "unknown")


def setup_logger():
    """Configure structlog for JSONL output."""
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    
    structlog.configure(
        processors=[
            structlog.processors.TimeStamper(fmt="iso"),
            structlog.processors.JSONRenderer()
        ],
        wrapper_class=structlog.BoundLogger,
        context_class=dict,
        logger_factory=structlog.PrintLoggerFactory(file=open(LOG_FILE, "a")),
        cache_logger_on_first_use=True,
    )
    
    return structlog.get_logger()


def log_tool_call(tool, params=None, status="ok", error=None, duration_ms=None, iteration=None, task=None):
    """Log a tool invocation."""
    logger = setup_logger()
    
    entry = {
        "event": "tool_call" if status == "ok" else "tool_error",
        "tool": tool,
        "level": "info" if status == "ok" else "error",
        "agent_id": AGENT_ID,
    }
    
    if params:
        entry["params"] = params
    
    if status != "ok" and error:
        entry["error"] = error
    
    if duration_ms is not None:
        entry["duration_ms"] = duration_ms
    
    if iteration is not None:
        entry["iteration"] = iteration
    
    if task:
        entry["task"] = task
    
    logger.info("tool_call", **entry)


def log_event(event, detail=None, **extra):
    """Log a lifecycle event."""
    logger = setup_logger()
    
    entry = {
        "event": event,
        "agent_id": AGENT_ID,
        "level": "info",
    }
    
    if detail:
        entry["detail"] = detail
    
    entry.update(extra)
    
    logger.info(event, **entry)


def read_tail(n=20):
    """Read the last N entries from the audit log."""
    if not LOG_FILE.exists():
        return []
    
    with open(LOG_FILE) as f:
        lines = f.readlines()
    
    entries = []
    for line in lines[-n:]:
        try:
            entries.append(json.loads(line))
        except:
            continue
    
    return entries


def main():
    parser = argparse.ArgumentParser(description="Audit logger for Teams AI Agent")
    parser.add_argument("--tool", help="Tool name being logged")
    parser.add_argument("--params", help="JSON string of tool parameters")
    parser.add_argument("--status", choices=["ok", "error", "timeout"], default="ok")
    parser.add_argument("--error", help="Error message if status != ok")
    parser.add_argument("--duration-ms", type=float, help="Execution time in ms")
    parser.add_argument("--event", help="Lifecycle event (task_start, task_end, agent_start, agent_stop)")
    parser.add_argument("--detail", help="Event detail message")
    parser.add_argument("--iterations", type=int, help="Number of iterations (for task_end)")
    parser.add_argument("--tail", type=int, help="Show last N log entries")
    
    args = parser.parse_args()
    
    try:
        params = None
        if args.params:
            params = json.loads(args.params)
        
        if args.tool:
            log_tool_call(
                tool=args.tool,
                params=params,
                status=args.status,
                error=args.error,
                duration_ms=args.duration_ms
            )
        elif args.event:
            log_event(
                event=args.event,
                detail=args.detail,
                iterations=args.iterations
            )
        elif args.tail:
            entries = read_tail(args.tail)
            for entry in entries:
                print(json.dumps(entry))
        else:
            print("ERROR: Specify --tool or --event", file=sys.stderr)
            sys.exit(1)
        
        sys.exit(0)
    
    except Exception as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()