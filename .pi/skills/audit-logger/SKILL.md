---
name: audit-logger
description: Records every tool invocation to a structured JSON log file
  (logs/audit.jsonl). Each entry captures timestamp, tool name, parameters,
  result status, and duration. Call this after EVERY tool execution.
---

# Audit Logger

## Log a tool call

    python tools/audit_logger.py \
      --tool clicker \
      --params '{"x": 142, "y": 87, "button": "left"}' \
      --status ok \
      --duration_ms 123

## Log a tool failure

    python tools/audit_logger.py \
      --tool ui-parser \
      --params '{"image": "/tmp/screen.png"}' \
      --status error \
      --error "OmniParser model not loaded" \
      --duration_ms 50

## Log a lifecycle event

    python tools/audit_logger.py --event task_start --detail "Send message to Jan Kowalski"
    python tools/audit_logger.py --event task_end   --detail "completed" --iterations 7
    python tools/audit_logger.py --event agent_start
    python tools/audit_logger.py --event agent_stop

## View recent log entries

    python tools/audit_logger.py --tail 20

## Output format (JSONL)

Each line in logs/audit.jsonl is a self-contained JSON object:

    {
      "timestamp": "2026-06-02T11:05:34.123Z",
      "level": "info",
      "event": "tool_call",
      "tool": "clicker",
      "params": {"x": 142, "y": 87, "button": "left"},
      "status": "ok",
      "duration_ms": 123,
      "agent_id": "agent_laptop_01",
      "iteration": 4,
      "task": "Send message to Jan Kowalski"
    }

Fields:
- timestamp:    ISO 8601 UTC
- event:        tool_call | tool_error | task_start | task_end | agent_start | agent_stop
- tool:         name of the tool called
- params:       all input parameters passed to the tool
- status:       ok | error | timeout
- duration_ms:  wall-clock time of the tool execution
- agent_id:     from config/agent.yaml
- iteration:    current loop iteration number
- task:         current task description

## Technology

Uses structlog with JSON renderer for structured, machine-readable output.
Log output is append-only. Log rotation (daily, max 30 days) is configured
via logrotate or a startup flag.

## Integration with ELK / Graylog

The JSONL format is directly ingestible by Filebeat → Elasticsearch,
Logstash, or Graylog GELF. No transformation needed.
