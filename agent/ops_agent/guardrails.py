"""Guardrails and audit logging.

Every tool call goes through here. The LLM can *ask* for anything, but code decides what
actually happens: namespace allow-list, autonomy level, and a per-incident action budget.
"""
import json
import os
import re
import threading
import time

ALLOWED_NAMESPACES = set(os.environ.get("ALLOWED_NAMESPACES", "shop").split(","))
# auto    = L3: low-risk remediation runs automatically, reported afterwards
# suggest = L1: the agent investigates and proposes, but write actions are refused
AUTONOMY = os.environ.get("AUTONOMY", "auto")
MAX_ACTIONS_PER_INCIDENT = int(os.environ.get("MAX_ACTIONS_PER_INCIDENT", "2"))

_SECRET_NAME = re.compile(r"(SECRET|TOKEN|PASSWORD|PASSWD|API_?KEY|CREDENTIAL)", re.I)


# Strands runs tool calls concurrently: serialize audit lines and the action-budget check.
_LOCK = threading.Lock()


class GuardrailError(Exception):
    pass


class IncidentContext:
    """Tracks the incident currently being handled (one at a time)."""

    def __init__(self):
        self.incident_id = None
        self.actions_taken = []

    def start(self, incident_id):
        self.incident_id = incident_id
        self.actions_taken = []


CTX = IncidentContext()


def audit(event, **fields):
    """One JSON line per event on stdout -> kubectl logs / CloudWatch."""
    rec = {"ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "audit": event,
           "incident": CTX.incident_id, **fields}
    line = json.dumps(rec, ensure_ascii=False, default=str)
    with _LOCK:
        print(line, flush=True)


def check_namespace(namespace):
    if namespace not in ALLOWED_NAMESPACES:
        audit("denied", reason="namespace not allowed", namespace=namespace)
        raise GuardrailError(f"namespace '{namespace}' is not in the allow-list {sorted(ALLOWED_NAMESPACES)}")


def check_write_action(action, namespace, target):
    check_namespace(namespace)
    if AUTONOMY != "auto":
        audit("denied", reason="autonomy=suggest", action=action, target=target)
        raise GuardrailError(f"write actions are disabled (AUTONOMY={AUTONOMY}). Recommend '{action}' to a human instead.")
    with _LOCK:
        exhausted = len(CTX.actions_taken) >= MAX_ACTIONS_PER_INCIDENT
        if not exhausted:
            CTX.actions_taken.append(f"{action} {namespace}/{target}")
    if exhausted:
        audit("denied", reason="action budget exhausted", action=action, target=target)
        raise GuardrailError(f"action budget of {MAX_ACTIONS_PER_INCIDENT} per incident is exhausted; escalate to a human.")


def redact_env(env_list):
    out = []
    for e in env_list or []:
        val = e.value if e.value is not None else ("<from secret/configmap>" if e.value_from else "")
        if _SECRET_NAME.search(e.name):
            val = "<redacted>"
        out.append(f"{e.name}={val}")
    return out
