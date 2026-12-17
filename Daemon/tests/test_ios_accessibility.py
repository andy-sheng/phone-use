import asyncio
import io
import json
import unittest
from unittest.mock import AsyncMock, patch

from pymobiledevice3.services.accessibilityaudit import Direction, deserialize_object

from devicehubd.ios_accessibility import CHECKS, accessibility_test
from devicehubd.ios_ui import wrapped
from devicehubd.protocol import RpcError
from devicehubd.worker import Worker


def item(handle, identifier=None):
    return wrapped("AXAuditElement_v1", {
        "PlatformElementValue_v1": handle, "AccessibilityIdentifier_v1": identifier,
    })


def focus(handle, identifier=None):
    action = wrapped("AXAuditElementAttribute_v1", {
        "PerformsActionValue_v1": True, "HumanReadableNameValue_v1": "Activate",
        "AttributeNameValue_v1": "private selector",
    })
    prop = wrapped("AXAuditElementAttribute_v1", {
        "PerformsActionValue_v1": False, "HumanReadableNameValue_v1": "private property",
    })
    return deserialize_object(wrapped("AXAuditInspectorFocus_v1", {
        "ElementValue_v1": item(handle, identifier),
        "CaptionTextValue_v1": "private caption", "SpokenDescriptionValue_v1": "private speech",
        "InspectorSectionsValue_v1": [wrapped("AXAuditInspectorSection_v1", {
            "ElementAttributesValue_v1": [prop, action, action],
        })],
    }))


def issue(code, **fields):
    return deserialize_object(wrapped("AXAuditIssue_v1", {"IssueClassificationValue_v1": code, **fields}))


class AccessibilityTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.factory = self.enterContext(patch("devicehubd.ios_accessibility.AccessibilityAudit"))
        self.audit = self.factory.return_value.__aenter__.return_value = AsyncMock()
        self.lock = asyncio.Lock()
        self.audit.supported_audits_types.return_value = list(CHECKS.values())
        self.audit.run_audit.return_value = []
        self.audit._invoke.side_effect = lambda name, *args, **kwargs: (
            item([b"first", b"last"][args[0]]) if name == "deviceFetchSpecialElement:" else None)
        self.audit.element_attribute.side_effect = lambda handle, name: {
            "_AXHumanReadableRoleDescription": "密码输入框" if handle == b"last" else "Button",
            "Label": "private password" if handle == b"last" else "Save",
            "Traits": 256, "TraitsHumanReadable": ["Button", "Disabled"],
            "Hint": "Save changes", "UserInputLabels": ["Save", "Finish"],
        }.get(name)

    async def inspect(self, **params):
        return await accessibility_test(None, self.lock, "inspectAccessibility", params)

    async def run_checks(self, **params):
        return await accessibility_test(None, self.lock, "auditAccessibility", params)

    async def test_order_attributes_privacy_and_cleanup(self):
        self.audit.move_focus_and_wait.side_effect = [focus(b"first", "save"), focus(b"last")]
        result = await self.inspect()
        self.assertEqual([c.args[0] for c in self.audit.move_focus_and_wait.await_args_list],
                         [Direction.First, Direction.Next])
        self.assertFalse(result["truncated"])
        self.assertEqual(result["stop_reason"], "end")
        first, last = result["elements"]
        self.assertEqual(first, {"id": "save", "label": "Save", "role": "Button", "hint": "Save changes",
                                 "enabled": False, "traits": ["Button", "Disabled"],
                                 "user_input_labels": ["Save", "Finish"], "actions": ["Activate"]})
        self.assertTrue(last["redacted"])
        self.assertNotIn("actions", last)
        self.audit.perform_press.assert_not_awaited()
        self.assertNotIn("private", json.dumps(result))
        self.assertNotIn("Value", [c.args[1] for c in self.audit.element_attribute.await_args_list])
        self.assertNotIn("Label", [c.args[1] for c in self.audit.element_attribute.await_args_list
                                   if c.args[0] == b"last"])
        self.assertEqual(self.audit._invoke.await_args_list[-1].args, ("devicePerformFinalCleanup",))
        self.factory.return_value.__aexit__.assert_awaited_once()
        self.assertFalse(self.lock.locked())

    async def test_reverse_and_already_focused_boundary(self):
        self.audit.move_focus_and_wait.side_effect = [TimeoutError(), focus(b"first")]
        result = await self.inspect(direction="backward")
        self.assertEqual([c.args[0] for c in self.audit.move_focus_and_wait.await_args_list],
                         [Direction.Last, Direction.Previous])
        self.assertTrue(result["elements"][0]["redacted"])
        self.assertFalse(result["truncated"])

    async def test_incomplete_walks_are_bounded_and_explicit(self):
        for events, limit, reason in [([focus(b"first")], 1, "limit"),
                                      ([focus(b"first"), focus(b"first")], 3, "repeated_element"),
                                      ([focus(b"first"), TimeoutError()], 2, "focus_timeout")]:
            self.audit.move_focus_and_wait.side_effect = events
            result = await self.inspect(limit=limit)
            self.assertTrue(result["truncated"])
            self.assertEqual(result["stop_reason"], reason)
            self.assertEqual(len(result["elements"]), 1)

    async def test_missing_focus_is_an_error_and_releases_channel(self):
        self.audit.move_focus_and_wait.side_effect = TimeoutError()
        self.audit._invoke.side_effect = None
        self.audit._invoke.return_value = None
        with self.assertRaisesRegex(RpcError, "No inspectable"):
            await self.inspect()
        self.assertEqual(self.audit._invoke.await_args_list[-1].args, ("devicePerformFinalCleanup",))
        self.factory.return_value.__aexit__.assert_awaited_once()

    async def test_cancellation_cleans_up_and_never_reuses_settings(self):
        self.audit.move_focus_and_wait.side_effect = asyncio.CancelledError()
        with self.assertRaises(asyncio.CancelledError):
            await self.inspect()
        self.assertFalse(self.lock.locked())
        self.assertEqual(self.audit._invoke.await_args_list[-1].args, ("devicePerformFinalCleanup",))
        self.factory.return_value.__aexit__.assert_awaited_once()

    async def test_audit_uses_native_test_name_and_reports_unknown_codes(self):
        self.audit.run_audit.return_value = [
            issue(1000, auditTestTypeValue_v1="testTypeSufficientElementDescription",
                  AuditElementValue_v1=item(b"raw", "avatar"), IsDuplicateValue_v1=False,
                  ElementLongDescExtraInfo_v1=["private"], MLGeneratedDescriptionValue_v1="private"),
            issue(12, ElementRectValue_v1="{{0,0},{44,44}}", ForegroundColorValue_v1="#cccccc", FontSizeValue_v1=14),
            issue(9001),
        ]
        result = await self.run_checks()
        self.audit.run_audit.assert_awaited_once_with(["testTypeContrast", "testTypeHitRegion",
                                                       "testTypeSufficientElementDescription"])
        self.audit.move_focus_and_wait.assert_not_awaited()
        self.assertEqual(result["counts"], {"description": 1, "contrast": 1, "9001": 1})
        self.assertEqual(result["issue_count"], 3)
        self.assertFalse(result["truncated"])
        self.assertEqual(result["issues"][0]["id"], "avatar")
        self.assertEqual(result["issues"][1]["foreground_color"], "#cccccc")
        self.assertEqual(result["issues"][1]["rect"], "{{0,0},{44,44}}")
        self.assertNotIn("private", json.dumps(result))

    async def test_supported_subset_explicit_selection_and_issue_limit(self):
        self.audit.supported_audits_types.return_value = ["testTypeContrast", "testTypeDynamicText"]
        with self.assertRaisesRegex(RpcError, "unavailable"):
            await self.run_checks(checks=["hit_region", "contrast"])
        self.audit.run_audit.assert_not_awaited()
        result = await self.run_checks()
        self.assertEqual(result["checks"], ["contrast"])
        self.assertEqual(result["available_checks"], ["contrast", "dynamic_text"])
        self.assertEqual(result["issue_count"], 0)
        self.audit.run_audit.return_value = [issue(3001)] * 101
        result = await self.run_checks(checks=["dynamic_text"])
        self.audit.run_audit.assert_awaited_with(["testTypeDynamicText"])
        self.assertTrue(result["truncated"])
        self.assertEqual(result["counts"], {"dynamic_text": 101})
        self.assertEqual(len(result["issues"]), 100)

    async def test_timeout_and_malformed_data_never_report_zero_issues(self):
        self.audit.run_audit.side_effect = [TimeoutError(), None, [{}], [issue(None)]]
        for _ in range(4):
            with self.assertRaises(RpcError):
                await self.run_checks()
            self.assertFalse(self.lock.locked())

    async def test_invalid_params_never_connect(self):
        for params in [{"limit": True}, {"limit": 51}, {"direction": "next"}, {"selector": "save"}]:
            with self.assertRaises(RpcError):
                await self.inspect(**params)
        for checks in [None, [], "contrast", ["contrast", "contrast"], ["unsupported"], [[]]]:
            with self.assertRaises(RpcError):
                await self.run_checks(checks=checks)
        self.factory.assert_not_called()

    async def test_worker_routes_both_commands_without_using_settings_channel(self):
        out = io.BytesIO()
        worker = Worker("test", "usb", out)
        worker._rsd = object()
        worker._audit = settings = object()
        self.audit.move_focus_and_wait.return_value = focus(b"first")
        await worker.handle({"id": 1, "method": "inspectAccessibility", "params": {"limit": 1}})
        await worker.handle({"id": 2, "method": "auditAccessibility", "params": {"checks": ["contrast"]}})
        inspection, report = [json.loads(line)["result"] for line in out.getvalue().splitlines()]
        self.assertEqual(len(inspection["elements"]), 1)
        self.assertEqual(report["checks"], ["contrast"])
        self.assertIs(worker._audit, settings)


class AccessibilityEnrichmentAndSessionTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.factory = self.enterContext(patch("devicehubd.ios_accessibility.AccessibilityAudit"))
        self.audit = self.factory.return_value.__aenter__.return_value = AsyncMock()
        self.audit._event_queue = asyncio.Queue()
        self.lock = asyncio.Lock()
        self.audit.supported_audits_types.return_value = list(CHECKS.values())
        self.audit.run_audit.return_value = []

    async def test_audit_enriches_descriptions_fix_suggestions_frames_contrast_and_whitelisted_sizes(self):
        self.audit.run_audit.return_value = [
            issue(13, auditTestTypeValue_v1="testTypeContrast",
                  ElementRectValue_v1="{{16, 80}, {120, 24}}",
                  ForegroundColorValue_v1="#cccccc", BackgroundColorValue_v1="#ffffff", FontSizeValue_v1=14),
            issue(100, auditTestTypeValue_v1="testTypeHitRegion",
                  AuditElementValue_v1=item(b"btn", "close_btn"),
                  ElementRectValue_v1="{{8, 44}, {24, 24}}"),
            issue(3002, auditTestTypeValue_v1="testTypeDynamicText",
                  ElementLongDescExtraInfo_v1=[
                      "UICTContentSizeCategoryAccessibilityXL",
                      "UICTContentSizeCategoryAccessibilityXXXL",
                      "private_secret_text",
                  ]),
            issue(9999),
        ]
        result = await accessibility_test(None, self.lock, "auditAccessibility", {"checks": ["contrast", "hit_region", "dynamic_text"]})
        self.assertEqual(result["severity_counts"], {"error": 2, "warning": 1})
        first, second, third, fourth = result["issues"]
        self.assertEqual(first["index"], 1)
        self.assertEqual(first["code_name"], "contrastAAFail")
        self.assertEqual(first["severity"], "error")
        self.assertIn("Contrast", first["title"])
        self.assertTrue(first["description"])
        self.assertTrue(first["fix_suggestion"])
        self.assertEqual(first["frame"], {"x": 16.0, "y": 80.0, "width": 120.0, "height": 24.0})
        self.assertAlmostEqual(first["contrast_ratio"], 1.61, places=2)
        self.assertEqual(second["index"], 2)
        self.assertEqual(second["code_name"], "hitRegionTooSmall")
        self.assertEqual(second["frame"], {"x": 8.0, "y": 44.0, "width": 24.0, "height": 24.0})
        self.assertIn("44", second["fix_suggestion"])
        self.assertEqual(third["unsupported_font_sizes"], [
            "UICTContentSizeCategoryAccessibilityXL",
            "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        self.assertNotIn("private_secret_text", json.dumps(result))
        self.assertEqual(fourth["index"], 4)
        self.assertNotIn("title", fourth)

    async def test_inspect_opt_in_value_spoken_and_advertised_frame(self):
        frame_attr = wrapped("AXAuditElementAttribute_v1", {
            "PerformsActionValue_v1": False, "AttributeNameValue_v1": "Frame",
            "HumanReadableNameValue_v1": "Frame",
        })
        act_attr = wrapped("AXAuditElementAttribute_v1", {
            "PerformsActionValue_v1": True, "AttributeNameValue_v1": "AXAction-2010",
            "HumanReadableNameValue_v1": "Activate",
        })
        focused = deserialize_object(wrapped("AXAuditInspectorFocus_v1", {
            "ElementValue_v1": item(b"el1", "slider"),
            "SpokenDescriptionValue_v1": "Volume, 50%, Adjustable",
            "InspectorSectionsValue_v1": [wrapped("AXAuditInspectorSection_v1", {
                "ElementAttributesValue_v1": [frame_attr, act_attr],
            })],
        }))
        secure_focused = deserialize_object(wrapped("AXAuditInspectorFocus_v1", {
            "ElementValue_v1": item(b"sec", "pwd"),
            "SpokenDescriptionValue_v1": "Password, secret123, Secure Text Field",
            "InspectorSectionsValue_v1": [],
        }))
        self.audit._invoke.side_effect = lambda name, *args, **kwargs: (
            item([b"el1", b"sec"][args[0]]) if name == "deviceFetchSpecialElement:" else None
        )
        self.audit.move_focus_and_wait.side_effect = [focused, secure_focused]
        self.audit.element_attribute.side_effect = lambda handle, name: {
            b"el1": {
                "_AXHumanReadableRoleDescription": "Slider",
                "Traits": 4096, "TraitsHumanReadable": ["Adjustable"],
                "Label": "Volume", "Value": "50%", "Hint": "Swipe up or down",
                "UserInputLabels": ["Volume"], "Frame": "{{20, 100}, {300, 32}}",
            },
            b"sec": {
                "_AXHumanReadableRoleDescription": "Secure Text Field",
                "Traits": 0, "TraitsHumanReadable": ["Secure Text Field"],
                "Label": "secret123", "Value": "secret123",
            },
        }[handle].get(name)

        result = await accessibility_test(None, self.lock, "inspectAccessibility", {
            "limit": 5, "include_value": True, "include_spoken": True,
        })
        self.assertTrue(result["frame_available"])
        el1, sec = result["elements"]
        self.assertEqual(el1["value"], "50%")
        self.assertEqual(el1["spoken_description"], "Volume, 50%, Adjustable")
        self.assertEqual(el1["frame"], {"x": 20.0, "y": 100.0, "width": 300.0, "height": 32.0})
        self.assertTrue(sec["redacted"])
        self.assertNotIn("secret123", json.dumps(result))
        self.assertNotIn("value", sec)
        self.assertNotIn("spoken_description", sec)

    async def test_persistent_navigation_point_inspection_and_perform_action(self):
        from bpylist2 import archiver
        from devicehubd.ios_accessibility import AccessibilityInspectorSession, NSValuePoint

        def make_focus_raw(handle, identifier, spoken, actions):
            attrs = [
                wrapped("AXAuditElementAttribute_v1", {
                    "PerformsActionValue_v1": True,
                    "HumanReadableNameValue_v1": disp,
                    "AttributeNameValue_v1": raw,
                })
                for disp, raw in actions
            ]
            return wrapped("AXAuditInspectorFocus_v1", {
                "ElementValue_v1": item(handle, identifier),
                "SpokenDescriptionValue_v1": spoken,
                "InspectorSectionsValue_v1": [wrapped("AXAuditInspectorSection_v1", {
                    "ElementAttributesValue_v1": attrs,
                })],
            })

        elements = {
            b"e1": {
                "_AXHumanReadableRoleDescription": "Button",
                "Traits": 1, "TraitsHumanReadable": ["Button"],
                "Label": "Back", "Value": None, "Hint": None, "UserInputLabels": ["Back"],
                "ElementClassName": "UIButton", "ElementViewControllerClassName": "ChatVC",
            },
            b"e2": {
                "_AXHumanReadableRoleDescription": "Button",
                "Traits": 1, "TraitsHumanReadable": ["Button"],
                "Label": "Send", "Value": None, "Hint": "Sends message", "UserInputLabels": ["Send"],
                "ElementClassName": "UIButton", "ElementViewControllerClassName": "ChatVC",
            },
        }
        self.audit.element_attribute.side_effect = lambda h, name: elements[h].get(name)

        async def move_focus(direction):
            if direction in (Direction.First, Direction.Previous):
                await self.audit._event_queue.put((
                    "hostInspectorCurrentElementChanged:",
                    [make_focus_raw(b"e1", "back_btn", "Back, Button", [("Activate", "AXAction-2010")])],
                ))
            else:
                await self.audit._event_queue.put((
                    "hostInspectorCurrentElementChanged:",
                    [make_focus_raw(b"e2", "send_btn", "Send, Button, Sends message", [
                        ("Activate", "AXAction-2010"),
                        ("Delete", "AXCustomAction-delete-1"),
                    ])],
                ))

        self.audit.move_focus.side_effect = move_focus
        invocations = []

        async def invoke(selector, *args, **kwargs):
            invocations.append((selector, args))
            if selector == "deviceFetchSpecialElement:":
                return item([b"e1", b"e2"][args[0]])
            if selector == "deviceFetchElementAtNormalizedDeviceCoordinate:":
                pt = args[0]
                self.assertIsInstance(pt, NSValuePoint)
                blob = archiver.archive(pt)
                self.assertIn(b"NS.pointval", blob)
                return item(b"e2", "send_btn")
            if selector == "deviceInspectorFocusOnElement:":
                await self.audit._event_queue.put((
                    "hostInspectorCurrentElementChanged:",
                    [make_focus_raw(b"e2", "send_btn", "Send, Button, Sends message", [
                        ("Activate", "AXAction-2010"),
                        ("Delete", "AXCustomAction-delete-1"),
                    ])],
                ))
                return None
            if selector == "deviceElement:performAction:withValue:":
                await self.audit._event_queue.put((
                    "hostInspectorNotificationReceived:",
                    [wrapped("passthrough", {
                        "notification": "UIAccessibilityAnnouncementNotification",
                        "label": "Message sent",
                    })],
                ))
                return None
            return None

        self.audit._invoke.side_effect = invoke
        session = AccessibilityInspectorSession(None, self.lock, idle_timeout=60)

        # 1. Start at first
        r1 = await session.navigate({"action": "first", "highlight": True})
        self.assertTrue(r1["session_active"])
        self.assertEqual(r1["element"]["label"], "Back")
        self.assertEqual(r1["at_boundary"], "first")
        self.assertTrue(r1["highlighted"])
        self.assertTrue(r1["element"]["developer_attributes_allowed"])
        self.assertEqual(r1["element"]["class_name"], "UIButton")

        # 2. Next
        r2 = await session.navigate({"action": "next", "highlight": True})
        self.assertEqual(r2["element"]["label"], "Send")
        self.assertEqual(r2["at_boundary"], "last")
        self.assertTrue(r2["moved"])
        self.assertFalse(r2["repeated"])

        # 3. Current (no focus move)
        r_cur = await session.navigate({"action": "current", "highlight": True})
        self.assertEqual(r_cur["element"]["label"], "Send")
        self.assertEqual(r_cur["step_index"], 2)

        # 4. Previous
        r_prev = await session.navigate({"action": "previous"})
        self.assertEqual(r_prev["element"]["label"], "Back")
        self.assertTrue(r_prev["repeated"])

        # 5. Point inspection
        r_pt = await session.navigate({"action": "point", "x": 0.9, "y": 0.95, "highlight": True})
        self.assertEqual(r_pt["element"]["label"], "Send")
        self.assertEqual(r_pt["normalized_point"], {"x": 0.9, "y": 0.95})

        # 6. Perform custom action by human-readable name & capture announcement
        r_act = await session.navigate({"action": "perform_action", "element_action": "Delete", "settle_seconds": 0.05})
        self.assertEqual(r_act["performed_action"], "Delete")
        self.assertEqual(r_act["native_action"], "AXCustomAction-delete-1")
        self.assertEqual(len(r_act["announcements"]), 1)
        self.assertEqual(r_act["announcements"][0]["label"], "Message sent")

        # 7. Stop cleans up visuals and channel
        r_stop = await session.navigate({"action": "stop"})
        self.assertFalse(r_stop["session_active"])
        self.assertTrue(r_stop["stopped"])
        self.assertFalse(session.active)
        self.factory.return_value.__aexit__.assert_awaited_once()

    async def test_perform_action_rejects_non_debug_app_honestly(self):
        from devicehubd.ios_accessibility import AccessibilityInspectorSession

        self.audit.element_attribute.side_effect = lambda h, name: {
            "_AXHumanReadableRoleDescription": "Button",
            "Traits": 1, "TraitsHumanReadable": ["Button"],
            "Label": "Send", "UserInputLabels": [],
            # ElementClassName returns None for non-debug apps
        }.get(name)

        async def move_focus(direction):
            await self.audit._event_queue.put((
                "hostInspectorCurrentElementChanged:",
                [wrapped("AXAuditInspectorFocus_v1", {
                    "ElementValue_v1": item(b"e1", "send"),
                    "SpokenDescriptionValue_v1": "Send, Button",
                    "InspectorSectionsValue_v1": [wrapped("AXAuditInspectorSection_v1", {
                        "ElementAttributesValue_v1": [wrapped("AXAuditElementAttribute_v1", {
                            "PerformsActionValue_v1": True,
                            "HumanReadableNameValue_v1": "Activate",
                            "AttributeNameValue_v1": "AXAction-2010",
                        })],
                    })],
                })],
            ))

        self.audit.move_focus.side_effect = move_focus
        self.audit._invoke.side_effect = lambda name, *args, **kwargs: (
            item(b"e1", "send") if name == "deviceFetchSpecialElement:" else None
        )
        session = AccessibilityInspectorSession(None, self.lock, idle_timeout=60)
        try:
            res = await session.navigate({"action": "first"})
            self.assertFalse(res["element"]["developer_attributes_allowed"])
            with self.assertRaisesRegex(RpcError, "development-signed"):
                await session.navigate({"action": "perform_action", "element_action": "Activate"})
            self.assertTrue(session.active)
        finally:
            await session.close()

    async def test_observe_events_captures_voiceover_focus_and_announcements(self):
        from devicehubd.ios_accessibility import AccessibilityInspectorSession

        self.audit.element_attribute.side_effect = lambda h, name: {
            "_AXHumanReadableRoleDescription": "Button",
            "Traits": 1, "TraitsHumanReadable": ["Button"],
            "Label": "Compose", "Value": None, "Hint": "Double tap to compose",
            "UserInputLabels": ["Compose"],
        }.get(name)
        session = AccessibilityInspectorSession(None, self.lock, idle_timeout=60)
        try:
            prep = await session.observe_events({"action": "prepare"})
            self.assertTrue(prep["ready"])
            await self.audit._event_queue.put((
                "hostInspectorCurrentElementChanged:",
                [wrapped("AXAuditInspectorFocus_v1", {
                    "ElementValue_v1": item(b"vo1", "compose_btn"),
                    "SpokenDescriptionValue_v1": "Compose, Button, Double tap to compose",
                    "InspectorSectionsValue_v1": [],
                })],
            ))
            await self.audit._event_queue.put((
                "hostInspectorNotificationReceived:",
                [wrapped("passthrough", {
                    "notification": "UIAccessibilityAnnouncementNotification",
                    "label": "Compose window opened",
                })],
            ))
            collected = await session.observe_events({"action": "collect", "wait_seconds": 0.05})
            self.assertTrue(collected["focus_changed"])
            self.assertEqual(collected["element"]["label"], "Compose")
            self.assertEqual(collected["spoken_description"], "Compose, Button, Double tap to compose")
            self.assertEqual(len(collected["announcements"]), 1)
            self.assertEqual(collected["announcements"][0]["label"], "Compose window opened")
        finally:
            await session.close()

    async def test_worker_closes_persistent_inspector_before_audit_and_keeps_settings(self):
        out = io.BytesIO()
        worker = Worker("test", "usb", out)
        worker._rsd = object()
        worker._audit = settings = object()

        self.audit.element_attribute.side_effect = lambda h, name: {
            "_AXHumanReadableRoleDescription": "Button",
            "Traits": 1, "TraitsHumanReadable": ["Button"], "Label": "Save",
        }.get(name)

        async def move_focus(direction):
            await self.audit._event_queue.put((
                "hostInspectorCurrentElementChanged:",
                [wrapped("AXAuditInspectorFocus_v1", {
                    "ElementValue_v1": item(b"e1", "save"),
                    "SpokenDescriptionValue_v1": "Save, Button",
                    "InspectorSectionsValue_v1": [],
                })],
            ))

        self.audit.move_focus.side_effect = move_focus
        self.audit._invoke.side_effect = lambda name, *args, **kwargs: (
            item(b"e1", "save") if name == "deviceFetchSpecialElement:" else None
        )

        await worker.handle({"id": 1, "method": "navigateAccessibility", "params": {"action": "first"}})
        self.assertIsNotNone(worker._a11y_inspector)
        self.assertTrue(worker._a11y_inspector.active)
        await worker.handle({"id": 2, "method": "auditAccessibility", "params": {"checks": ["contrast"]}})
        self.assertFalse(worker._a11y_inspector.active)
        self.assertIs(worker._audit, settings)
        replies = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual(replies[0]["result"]["element"]["label"], "Save")
        self.assertEqual(replies[1]["result"]["checks"], ["contrast"])

