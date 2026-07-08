"""Tests for the /admin/* Origin/Host guard (admin_guard_middleware).

Covers the CWE-352 (CSRF via simple CORS request) and CWE-346 (DNS rebinding)
surfaces: a malicious web page reachable from anywhere on the internet must
not be able to hit /admin/evict or /admin/qwen/cache_clear.

TestClient is instantiated without the `with` context manager, so the app's
lifespan (executor/lock/background loops) never starts. That's fine here —
rejected requests never reach the endpoint body, and the one allowed request
we exercise (/admin/memory) doesn't touch app.state.
"""

from __future__ import annotations

from fastapi.testclient import TestClient

from engine.server import ADMIN_GUARD_ALLOWED_HOSTS, _admin_guard_reject_reason, app

client = TestClient(app, base_url="http://127.0.0.1")


def test_remote_origin_rejected_on_evict():
    r = client.post("/admin/evict", headers={"origin": "https://evil.com"})
    assert r.status_code == 403


def test_remote_origin_rejected_on_qwen_cache_clear():
    r = client.post("/admin/qwen/cache_clear", headers={"origin": "https://evil.com"})
    assert r.status_code == 403


def test_remote_origin_rejected_on_memory():
    r = client.get("/admin/memory", headers={"origin": "https://evil.com"})
    assert r.status_code == 403


def test_remote_origin_rejected_on_qwen_status():
    r = client.get("/admin/qwen/status", headers={"origin": "https://evil.com"})
    assert r.status_code == 403


def test_rebinding_host_rejected_on_evict():
    r = client.post("/admin/evict", headers={"host": "evil.com"})
    assert r.status_code == 403


def test_rebinding_host_rejected_on_qwen_cache_clear():
    r = client.post("/admin/qwen/cache_clear", headers={"host": "evil.com"})
    assert r.status_code == 403


def test_no_origin_allowed_on_memory():
    # Read-only admin endpoint, no app.state dependency — safe pass-through probe.
    r = client.get("/admin/memory")
    assert r.status_code != 403


def test_no_origin_allowed_on_qwen_status():
    r = client.get("/admin/qwen/status")
    assert r.status_code != 403


def test_localhost_origin_allowed_on_qwen_status():
    r = client.get("/admin/qwen/status", headers={"origin": "http://localhost"})
    assert r.status_code != 403


def test_non_admin_path_unaffected_by_remote_origin():
    r = client.get("/v1/health", headers={"origin": "https://evil.com"})
    assert r.status_code == 200


def test_non_admin_path_unaffected_by_rebinding_host():
    r = client.get("/v1/health", headers={"host": "evil.com"})
    assert r.status_code == 200


# --- pure decision-table tests (no TestClient / no app needed) ---


def test_decision_allowlist_hosts_are_exactly_localhost_variants():
    assert ADMIN_GUARD_ALLOWED_HOSTS == {"localhost", "127.0.0.1", "::1"}


def test_decision_localhost_host_no_origin_allows():
    assert _admin_guard_reject_reason("localhost:8766", None) is None


def test_decision_ipv4_host_no_origin_allows():
    assert _admin_guard_reject_reason("127.0.0.1:8766", None) is None


def test_decision_bracketed_ipv6_host_no_origin_allows():
    assert _admin_guard_reject_reason("[::1]:8766", None) is None


def test_decision_localhost_host_localhost_origin_allows():
    assert _admin_guard_reject_reason("localhost:8766", "http://localhost:8766") is None


def test_decision_bad_host_rejects_even_with_good_origin():
    reason = _admin_guard_reject_reason("evil.com", "http://localhost")
    assert reason is not None and "Host" in reason


def test_decision_good_host_bad_origin_rejects():
    reason = _admin_guard_reject_reason("127.0.0.1", "https://evil.com")
    assert reason is not None and "Origin" in reason


def test_decision_missing_host_header_rejects():
    assert _admin_guard_reject_reason(None, None) is not None


def test_decision_bad_host_and_bad_origin_rejects_on_host_first():
    reason = _admin_guard_reject_reason("evil.com", "https://evil.com")
    assert reason is not None and "Host" in reason
