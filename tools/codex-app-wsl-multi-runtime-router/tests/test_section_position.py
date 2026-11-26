#!/usr/bin/env python3
"""Exercise native list passthrough and section pagination without real profiles."""
from __future__ import annotations

import copy
import importlib.util
import sys
import unittest
from pathlib import Path
from unittest import mock

ROUTER_PATH = Path(__file__).resolve().parents[1] / "scripts" / "runtime" / "codex-desktop-router.py"
SPEC = importlib.util.spec_from_file_location("section_router_test", ROUTER_PATH)
router = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = router
SPEC.loader.exec_module(router)


def item(thread_id):
    # Both time and ID order disagree with the fixture's section order.
    value = int(thread_id[-1])
    return {"id": thread_id, "createdAt": value, "updatedAt": value, "recencyAt": value}


def page(ids, cursor=None):
    return {"result": {"data": [item(value) for value in ids], "nextCursor": cursor}}


class FakeUpstream:
    def __init__(self, pages=None):
        self.pages = pages or {}
        self.calls = []
        self.sent = []
        self.policy_checks = 0

    def request_sync_with_timeout(self, method, params, timeout):
        self.calls.append((method, copy.deepcopy(params), timeout))
        response = self.pages[(params.get("sortDirection") or "desc", params.get("cursor"))]
        if isinstance(response, Exception):
            raise response
        return copy.deepcopy(response)

    def ensure_policy_current(self):
        self.policy_checks += 1

    def send(self, message):
        self.sent.append(copy.deepcopy(message))


class SectionPositionTests(unittest.TestCase):
    def setUp(self):
        for name in ("thread_map", "list_cursors", "client_pending", "internal_waits"):
            getattr(router, name).clear()
        self.responses = []
        self.upstreams = {
            "A": FakeUpstream({
                ("asc", None): page(["a3"], "a-next"),
                ("asc", "a-next"): page([], "a-last"),
                ("asc", "a-last"): page(["a1"]),
                ("desc", None): page(["a1"], "a-next"),
                ("desc", "a-next"): page(["a3"]),
            }),
            "B": FakeUpstream({
                ("asc", None): page(["b2"], "b-next"),
                ("asc", "b-next"): page(["b1"]),
                ("desc", None): page(["b1"], "b-next"),
                ("desc", "b-next"): page(["b2"]),
            }),
        }
        self.patch("known_project_profiles", return_value=[("B", "/B"), ("A", "/A")])
        self.patch("history_profiles_for_cwd", side_effect=lambda cwd: [("B", "/B")] if cwd == "/B" else [("A", "/A")])
        self.patch("require_existing_profile")
        self.patch("get_upstream", side_effect=lambda profile, root, args: self.upstreams[profile])
        self.patch("save_thread_map")
        self.patch("log")
        self.patch("write_stdout", side_effect=lambda message: self.responses.append(copy.deepcopy(message)))
        self.params = {"sortKey": "section_position", "sectionId": "section-fixture", "sortDirection": "asc"}

    def patch(self, name, **kwargs):
        patcher = mock.patch.object(router, name, **kwargs)
        value = patcher.start()
        self.addCleanup(patcher.stop)
        return value

    def request(self, **params):
        router.forward_client_message({"id": len(self.responses), "method": "thread/list", "params": params}, [])
        return self.responses[-1]["result"]

    def collect(self, params, limit):
        result = self.request(**params, limit=limit)
        ids = [entry["id"] for entry in result["data"]]
        for _ in range(10):
            if result["nextCursor"] is None:
                return ids
            result = self.request(**params, limit=limit, cursor=result["nextCursor"])
            ids.extend(entry["id"] for entry in result["data"])
        self.fail("Pagination did not terminate")

    def test_native_order_and_block_order_across_page_sizes(self):
        with mock.patch.object(router, "thread_sort_value", side_effect=AssertionError("Time sorting used")):
            for direction, expected in [("asc", ["a3", "a1", "b2", "b1"]), ("desc", ["b1", "b2", "a1", "a3"])]:
                for limit in (1, 2, 3, 4, 10):
                    with self.subTest(direction=direction, limit=limit):
                        self.assertEqual(self.collect({**self.params, "sortDirection": direction}, limit), expected)
        self.assertEqual(router.thread_map, {"a1": "A", "a3": "A", "b1": "B", "b2": "B"})

    def test_single_source_aggregation_preserves_native_order(self):
        with mock.patch.object(router, "known_project_profiles", return_value=[("A", "/A")]):
            self.assertEqual(self.collect(self.params, 1), ["a3", "a1"])

    def test_replay_and_changed_page_size(self):
        first = self.request(**self.params, limit=1)
        cursor = first["nextCursor"]
        second = self.request(**self.params, limit=1, cursor=cursor)
        replay = self.request(**self.params, limit=1, cursor=cursor)
        self.assertEqual(second["data"], replay["data"])
        self.assertEqual(second["nextCursor"] is None, replay["nextCursor"] is None)
        changed = self.request(**self.params, limit=3, cursor=cursor)
        self.assertEqual([entry["id"] for entry in changed["data"]], ["a1", "b2", "b1"])
        self.assertIsNone(changed["nextCursor"])

    def test_empty_sources_and_trailing_empty_page(self):
        self.upstreams["A"].pages = {("asc", None): page(["a1"], "end"), ("asc", "end"): page([])}
        self.upstreams["B"].pages = {("asc", None): page([])}
        first = self.request(**self.params, limit=1)
        self.assertIsNotNone(first["nextCursor"])
        last = self.request(**self.params, limit=1, cursor=first["nextCursor"])
        self.assertEqual(last["data"], [])
        self.assertIsNone(last["nextCursor"])
        self.upstreams["A"].pages = {("asc", None): page([])}
        self.assertEqual(self.collect(self.params, 1), [])

    def test_required_section_filter_before_fetch_even_without_sources(self):
        for profiles in ([], [("A", "/A")]):
            for value in (None, "", 1, [], False):
                params = {**self.params, "sectionId": value}
                with self.subTest(profiles=profiles, value=value), mock.patch.object(router, "known_project_profiles", return_value=profiles):
                    with self.assertRaisesRegex(RuntimeError, "non-empty sectionId"):
                        self.request(**params)
        with self.assertRaisesRegex(RuntimeError, "non-empty sectionId"):
            self.request(sortKey="section_position")
        self.assertTrue(all(not upstream.calls for upstream in self.upstreams.values()))

    def test_filter_forwarding_and_cursor_binding(self):
        params = {**self.params, "sourceKinds": ["appServer"], "modelProviders": [], "useStateDbOnly": True, "searchTerm": "fixture"}
        cursor = self.request(**params, limit=1)["nextCursor"]
        for upstream in self.upstreams.values():
            method, forwarded, timeout = upstream.calls[0]
            self.assertEqual(method, "thread/list")
            self.assertEqual(forwarded, {**params, "limit": router.LIST_PAGE_SIZE, "cursor": None})
            self.assertGreater(timeout, 0)
        for key, value in [("sectionId", "other"), ("cwd", None), ("sortDirection", "desc"), ("sourceKinds", []), ("useStateDbOnly", False)]:
            with self.subTest(key=key), self.assertRaisesRegex(RuntimeError, "does not match"):
                self.request(**{**params, key: value}, cursor=cursor)

    def test_upstream_error_is_not_partial_success(self):
        self.upstreams["B"].pages[("asc", None)] = {"error": {"code": -32600, "message": "unsupported section"}}
        with self.assertRaisesRegex(RuntimeError, "unsupported section"):
            self.request(**self.params)
        self.assertEqual(self.responses, [])

    def test_timeout_and_repeated_cursor_fail(self):
        self.upstreams["A"].pages[("asc", None)] = RuntimeError("request timeout")
        with self.assertRaisesRegex(RuntimeError, "timeout"):
            self.request(**self.params)
        self.upstreams["A"].pages = {("asc", None): page([], "repeat"), ("asc", "repeat"): page([], "repeat")}
        with self.assertRaisesRegex(RuntimeError, "repeated cursor"):
            self.request(**self.params)
        with mock.patch.object(router, "LIST_TIMEOUT_SECS", 0), self.assertRaisesRegex(RuntimeError, "deadline"):
            self.request(**self.params)

    def test_unknown_sort_and_invalid_r1_fail(self):
        with self.assertRaisesRegex(RuntimeError, "unsupported.*sortKey"):
            self.request(sortKey="unknown")
        with self.assertRaisesRegex(RuntimeError, "invalid or expired"):
            self.request(**self.params, cwd="/A", cursor="r1.missing")
        self.assertEqual(self.upstreams["A"].sent, [])

    def test_direct_request_and_full_response_are_unchanged(self):
        for cwd in ("/A", ["/A"]):
            with self.subTest(cwd=cwd):
                message = {"id": "direct", "method": "thread/list", "params": {**self.params, "cwd": cwd, "cursor": "native-cursor", "limit": router.LIST_MAX_LIMIT + 1}}
                before = copy.deepcopy(message)
                with mock.patch.object(router, "handle_thread_list", side_effect=AssertionError("Aggregated direct request")):
                    router.forward_client_message(message, [])
                self.assertEqual(self.upstreams["A"].sent[-1], before)
                self.assertEqual(message, before)
                response = {"id": "direct", "result": {"data": [item("a3")], "nextCursor": "native-next", "backwardsCursor": "native-prev", "readStates": {"a3": "unread"}, "futureField": True}}
                router.handle_upstream_message("A", response)
                self.assertEqual(self.responses[-1], response)
                self.assertEqual(router.thread_map["a3"], "A")
                self.assertNotIn(router.id_key("direct"), router.client_pending)
                with mock.patch.object(router, "profile_map_project_root", return_value="/A"):
                    self.assertEqual(router.route_for_message({"method": "thread/read", "params": {"threadId": "a3"}}), ("A", "/A"))
        self.assertEqual(router.list_cursors, {})
        self.assertEqual(self.upstreams["A"].calls, [])
        self.assertEqual(self.upstreams["B"].sent, [])
        self.assertEqual(self.upstreams["A"].policy_checks, 2)

    def test_alias_first_page_and_native_continuation_keep_native_fields(self):
        root = "/mnt/e/work/MyProject"
        legacy = "/mnt/e/work/myproject"
        self.patch("DESKTOP_ENTRY", new="wsl-login")
        self.patch("profile_map", new={"A": {"projectRoot": root}})
        with mock.patch.object(router.os.path, "samefile", return_value=True), mock.patch.object(
            router.os, "listdir", return_value=["MyProject"]
        ):
            for cwd in (legacy, [root]):
                for cursor in (None, "native-next"):
                    params = {"cwd": cwd, "limit": 1}
                    if cursor:
                        params["cursor"] = cursor
                    message = {"id": 9, "method": "thread/list", "params": params}
                    router.forward_client_message(message, [])
                    self.assertEqual(self.upstreams["A"].sent[-1], message)
                    result = {"data": [{"id": "old", "cwd": legacy + "/src"}],
                              "nextCursor": "native-next" if cursor is None else None,
                              "backwardsCursor": "native-prev", "readStates": {"old": "unread"},
                              "futureField": 42}
                    expected = dict(result, data=[{"id": "old", "cwd": root + "/src"}])
                    router.handle_upstream_message("A", {"id": 9, "result": result})
                    self.assertEqual(self.responses[-1]["result"], expected)
                    self.assertEqual(router.thread_map["old"], "A")

    def test_one_workspace_with_two_history_profiles_still_aggregates(self):
        message = {"id": 5, "method": "thread/list", "params": {"cwd": "/A"}}
        with mock.patch.object(router, "history_profiles_for_cwd", return_value=[("A", "/A"), ("B", "/a")]), mock.patch.object(router, "handle_thread_list") as aggregate:
            router.forward_client_message(message, [])
            aggregate.assert_called_once_with(message, [])

    def test_direct_recency_error_is_not_retried(self):
        message = {"id": 50, "method": "thread/list", "params": {"cwd": "/A", "sortKey": "recency_at"}}
        router.forward_client_message(message, [])
        response = {"id": 50, "error": {"code": -32600, "message": "unknown variant `recency_at`"}}
        router.handle_upstream_message("A", response)
        self.assertEqual(self.responses[-1], response)
        self.assertEqual(self.upstreams["A"].sent, [message])
        self.assertEqual(router.thread_map, {})

    def test_direct_does_not_validate_sort_or_section(self):
        message = {"id": 51, "method": "thread/list", "params": {"cwd": "/A", "sortKey": "future-sort"}}
        router.forward_client_message(message, [])
        self.assertEqual(self.upstreams["A"].sent, [message])
        message["params"]["sortKey"] = "section_position"
        router.forward_client_message(message, [])
        self.assertEqual(self.upstreams["A"].sent[-1], message)

    def test_unscoped_multi_cwd_and_r1_use_aggregation(self):
        with mock.patch.object(router, "handle_thread_list") as aggregate:
            for params in ({}, {"cwd": None}, {"cwd": ""}, {"cwd": []}, {"cwd": [""]}, {"cwd": ["/A", "/B"]}, {"cwd": "/A", "cursor": "r1.token"}):
                message = {"id": 1, "method": "thread/list", "params": params}
                router.forward_client_message(message, [])
                aggregate.assert_called_with(message, [])
        self.assertEqual(self.upstreams["A"].sent, [])

    def test_valid_single_project_r1_continues_aggregation(self):
        params = {**self.params, "cwd": "/A", "limit": 1}
        router.handle_thread_list({"id": 60, "params": params}, [])
        cursor = self.responses[-1]["result"]["nextCursor"]
        second = self.request(**params, cursor=cursor)
        self.assertEqual([entry["id"] for entry in second["data"]], ["a1"])
        self.assertEqual(self.upstreams["A"].sent, [])


if __name__ == "__main__":
    unittest.main()
