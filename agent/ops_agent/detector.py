"""Deterministic anomaly detector.

Detection is cheap, fast rule-based code; the LLM is only invoked once something is wrong.
(In production you would usually let Prometheus/Alertmanager do this and POST a webhook.)
"""
import time

from .k8s_tools import apps, core

BAD_WAITING = {"CrashLoopBackOff", "ImagePullBackOff", "ErrImagePull", "CreateContainerConfigError",
               "CreateContainerError", "InvalidImageName"}
BAD_TERMINATED = {"OOMKilled", "Error"}


def _deployment_of(pod):
    """pod -> ReplicaSet -> Deployment name (None for bare pods)."""
    for o in pod.metadata.owner_references or []:
        if o.kind == "ReplicaSet":
            rs = apps.read_namespaced_replica_set(o.name, pod.metadata.namespace)
            for ro in rs.metadata.owner_references or []:
                if ro.kind == "Deployment":
                    return ro.name
    return None


def scan(namespace):
    """Return {deployment: [symptom, ...]} for unhealthy deployments in the namespace."""
    found = {}
    for p in core.list_namespaced_pod(namespace).items:
        symptoms = []
        for cs in p.status.container_statuses or []:
            w = cs.state.waiting
            if w and w.reason in BAD_WAITING:
                symptoms.append(f"pod {p.metadata.name} container {cs.name} waiting: {w.reason}")
            last = cs.last_state.terminated if cs.last_state else None
            if last and last.reason in BAD_TERMINATED and cs.restart_count >= 2:
                symptoms.append(f"pod {p.metadata.name} container {cs.name} restarted {cs.restart_count}x, "
                                f"last exit: {last.reason} (code {last.exit_code})")
        if symptoms:
            dep = _deployment_of(p) or f"pod/{p.metadata.name}"
            found.setdefault(dep, []).extend(symptoms)
    return found


class Debouncer:
    """Fire an incident only if a deployment stays unhealthy for `confirm` scans in a row,
    and not again for the same deployment within `cooldown` seconds."""

    def __init__(self, confirm=2, cooldown=600):
        self.confirm, self.cooldown = confirm, cooldown
        self.streak, self.last_fired = {}, {}

    def update(self, findings):
        ready = {}
        for dep in list(self.streak):
            if dep not in findings:
                del self.streak[dep]
        for dep, symptoms in findings.items():
            self.streak[dep] = self.streak.get(dep, 0) + 1
            if self.streak[dep] >= self.confirm and time.time() - self.last_fired.get(dep, 0) > self.cooldown:
                self.last_fired[dep] = time.time()
                ready[dep] = symptoms
        return ready
