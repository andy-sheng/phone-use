import asyncio
import plistlib
import tempfile
import unittest
from unittest.mock import AsyncMock, MagicMock, patch

from devicehubd.ios_ui import IOSUI, attribute, element, field, selector_from, token, wrapped
from devicehubd.ios_keyboard import read_pasteboard, stage_pasteboard, text_keys, type_keys, write_pasteboard
from devicehubd.protocol import RpcError
from devicehubd.worker import Worker
from devicehubd.supervisor import Supervisor, WORKER_UI_METHODS


def node(handle, label="Save", role="Button", identifier=None, ignored=False):
    data = element(handle)
    data["Value"]["Value"]["AccessibilityIdentifier_v1"] = {"ObjectType": "passthrough", "Value": identifier}
    return wrapped("AXAuditNode_v1", {"AuditElementValue_v1": data,
                   "HumanReadableDescriptionValue_v1": label + " " + role,
                   "HumanReadableRoleDescriptionValue_v1": role, "IsIgnoredValue_v1": ignored})


class FakeAudit:
    def __init__(self, tree):
        self.tree, self.calls = tree, []

    async def _invoke(self, name, *args, **kwargs):
        self.calls.append((name, args, kwargs))
        if name == "deviceFetchSpecialElement:":
            return element(b"root")
        if name == "deviceElement:valueForAttribute:":
            if field(args[1], "AttributeNameValue_v1") == "Traits":
                return 0
            return self.tree.get(token(args[0]), [])

    async def set_app_monitoring_enabled(self, value):
        pass

    async def set_show_visuals(self, value):
        pass


class HierarchyTests(unittest.IsolatedAsyncioTestCase):
    async def test_nested_tree_keeps_root_alias_and_never_moves_focus_or_fabricates_geometry(self):
        audit = FakeAudit({b"root": [node(b"root", "Back", identifier="BackButton"), node(b"field", "Password", "SecureTextField")],
                           b"field": [node(b"child", "Nested")]})
        tree, handles = await IOSUI(audit).fetch()
        self.assertEqual(len(tree["elements"]), 3)
        self.assertEqual(tree["elements"][0]["id"], "BackButton")
        self.assertEqual(tree["elements"][1]["label"], "[secure text field]")
        self.assertEqual(tree["coordinateSpace"], "unavailable")
        self.assertNotIn("frame", tree["elements"][0])
        self.assertNotIn("value", tree["elements"][1])
        self.assertIsNone(tree["elements"][0]["enabled"])
        self.assertFalse(tree["truncated"])
        self.assertFalse(any("Move" in name for name, _, _ in audit.calls))

    async def test_activate_uses_live_token_correctly_nested_and_single_delivery(self):
        audit = FakeAudit({b"root": [node(b"save", identifier="save")]})
        await IOSUI(audit).activate({"id": "save"})
        name, args, kwargs = audit.calls[-1]
        self.assertEqual(name, "deviceElement:performAction:withValue:")
        self.assertEqual(args[0]["Value"]["Value"]["PlatformElementValue_v1"]["Value"], b"save")
        self.assertEqual(field(args[1], "AttributeNameValue_v1"), "AXAction-2010")
        self.assertFalse(kwargs["expects_reply"])
        self.assertEqual(sum(name == "deviceFetchSpecialElement:" for name, _, _ in audit.calls), 1)

    async def test_missing_ambiguous_ignored_truncated_and_non_text_targets_never_activate(self):
        for children, selector, limit, text in [
            ([node(b"a")], {"id": "missing"}, 500, False),
            ([node(b"a"), node(b"b")], {"label": "Save"}, 500, False),
            ([node(b"a", ignored=True)], {"label": "Save"}, 500, False),
            ([node(b"a"), node(b"b", "Other")], {"label": "Save"}, 1, False),
            ([node(b"a")], {"label": "Save"}, 500, True),
        ]:
            audit = FakeAudit({b"root": children})
            with self.assertRaises(RpcError):
                await IOSUI(audit, limit=limit).activate(selector, text_target=text)
            self.assertFalse(any("performAction" in name for name, _, _ in audit.calls))

    async def test_disabled_traits_refuse_activation(self):
        audit = FakeAudit({b"root": [node(b"a")]})
        invoke = audit._invoke
        async def disabled(name, *args, **kwargs):
            if name == "deviceElement:valueForAttribute:" and field(args[1], "AttributeNameValue_v1") == "Traits":
                return {"ObjectType": "passthrough", "Value": 256}
            return await invoke(name, *args, **kwargs)
        audit._invoke = disabled
        with self.assertRaisesRegex(RpcError, "disabled"):
            await IOSUI(audit).activate({"label": "Save"})
        self.assertFalse(any("performAction" in name for name, _, _ in audit.calls))

    async def test_empty_or_locked_hierarchy_is_a_capability_error(self):
        audit = FakeAudit({})
        with self.assertRaisesRegex(RpcError, "get-task-allow"):
            await IOSUI(audit).fetch()
        audit._invoke = AsyncMock(return_value=None)
        with self.assertRaisesRegex(RpcError, "get-task-allow"):
            await IOSUI(audit).fetch()

    async def test_transport_failure_does_not_replay_activation(self):
        audit = FakeAudit({b"root": [node(b"a")]})
        invoke = audit._invoke
        async def failed(name, *args, **kwargs):
            if "performAction" in name:
                audit.calls.append((name, args, kwargs))
                raise ConnectionError("dropped")
            return await invoke(name, *args, **kwargs)
        audit._invoke = failed
        with self.assertRaisesRegex(RpcError, "may have been sent"):
            await IOSUI(audit).activate({"label": "Save"})
        self.assertEqual(sum("performAction" in name for name, _, _ in audit.calls), 1)

    def test_selector_validation(self):
        for value in [None, {}, {"label": ""}, {"id": "a", "label": "b"}, {"label": 1}, {"label": "a", "unknown": "b"}, "bad"]:
            with self.assertRaises(RpcError):
                selector_from(value)
        self.assertEqual(selector_from('{"id":"save"}'), {"id": "save"})

    async def test_cleanup_attempts_all_selectors_after_failure(self):
        audit = MagicMock()
        audit._invoke = AsyncMock(side_effect=[ConnectionError(), None, None])
        await IOSUI(audit).finish()
        self.assertEqual(audit._invoke.await_count, 3)


class WorkerTests(unittest.IsolatedAsyncioTestCase):
    def worker(self):
        worker = Worker.__new__(Worker)
        worker._rsd = MagicMock(product_version="27.0")
        worker._audit_lock = asyncio.Lock()
        worker.start_mirror = AsyncMock()
        return worker

    async def test_worker_closes_inspector_on_failure_without_touching_settings_channel(self):
        worker = self.worker()
        worker._audit = sentinel = object()
        audit = MagicMock()
        audit.__aenter__ = AsyncMock()
        audit.close = AsyncMock()
        inspector = MagicMock()
        inspector.prepare = AsyncMock()
        inspector.fetch = AsyncMock(side_effect=RpcError("uiHierarchyUnavailable", "locked"))
        inspector.finish = AsyncMock()
        with patch("devicehubd.worker.AccessibilityAudit", return_value=audit), patch("devicehubd.worker.IOSUI", return_value=inspector):
            with self.assertRaises(RpcError):
                await worker.ui_command("describeUI", {})
        inspector.finish.assert_awaited_once()
        audit.close.assert_awaited_once()
        self.assertIs(worker._audit, sentinel)
        self.assertFalse(worker._audit_lock.locked())

    async def test_cancelled_lock_wait_cannot_later_activate(self):
        worker = self.worker()
        await worker._audit_lock.acquire()
        with patch("devicehubd.worker.AccessibilityAudit") as factory:
            task = asyncio.create_task(worker.ui_command("activateUI", {"selector": '{"id":"save"}'}))
            await asyncio.sleep(0)
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
            worker._audit_lock.release()
            factory.assert_not_called()

    async def test_invalid_or_unsupported_text_rejects_before_pasteboard_focus_or_mirror(self):
        worker = self.worker()
        with patch("devicehubd.worker.AccessibilityAudit") as factory, patch("devicehubd.worker.stage_pasteboard") as stage:
            for params in [{"text": "a中文"}, {"text": "a" * 501}, {"text": ""}, {"clipboard": "ok", "text": "中"},
                           {"clipboard": ""}, {"clipboard": "a\x00"}, {"clipboard": "a" * 10_001}]:
                with self.assertRaises(RpcError):
                    await worker.ui_command("typeText", {**params, "selector": '{"id":"field"}'})
            factory.assert_not_called()
            stage.assert_not_awaited()
            worker.start_mirror.assert_not_awaited()

    async def test_keyboard_before_ios_27_needs_no_media_stream(self):
        worker = self.worker()
        worker._rsd.product_version = "26.5"
        with patch("devicehubd.worker.AccessibilityAudit") as audit, patch("devicehubd.worker.type_keys") as send:
            await worker.ui_command("typeText", {"text": "hi"})
            await worker.ui_command("keyboardInput", {"keys": '[{"code":4,"shift":false}]'})
        self.assertEqual([call.args for call in send.await_args_list], [(worker.rsd, [(11, False), (12, False)]),
                                                                         (worker.rsd, [(4, False)])])
        worker.start_mirror.assert_not_awaited()
        audit.assert_not_called()

    async def test_clipboard_is_staged_before_focus_then_pasted_with_only_the_trailing_keys(self):
        worker = self.worker()
        worker._mirror_started = 0
        order = []
        worker.start_mirror = AsyncMock(side_effect=lambda: order.append(("mirror",)))
        audit = MagicMock(__aenter__=AsyncMock(), close=AsyncMock())
        inspector = MagicMock(prepare=AsyncMock(), finish=AsyncMock(),
                              activate=AsyncMock(side_effect=lambda selector, text_target: order.append(("focus", selector))))
        stage = AsyncMock(side_effect=lambda rsd, text: order.append(("stage", text)))
        send = AsyncMock(side_effect=lambda rsd, keys, paste: order.append(("keys", keys, paste)))
        with patch("devicehubd.worker.AccessibilityAudit", return_value=audit), \
                patch("devicehubd.worker.IOSUI", return_value=inspector), \
                patch("devicehubd.worker.stage_pasteboard", stage), patch("devicehubd.worker.type_keys", send):
            await worker.ui_command("typeText", {"clipboard": "你好 👩🏽‍💻\nok", "text": "\n", "selector": '{"id":"field"}'})
            await worker.ui_command("typeText", {"clipboard": "hi"})
        self.assertEqual(order, [("stage", "你好 👩🏽‍💻\nok"), ("focus", {"id": "field"}), ("mirror",), ("keys", [(40, False)], True),
                                 ("stage", "hi"), ("mirror",), ("keys", [], True)])

    async def test_pasteboard_failure_sends_nothing_and_focuses_nothing(self):
        worker = self.worker()
        stage = AsyncMock(side_effect=RpcError("pasteboardUnavailable", "No input was sent"))
        with patch("devicehubd.worker.AccessibilityAudit") as audit, patch("devicehubd.worker.type_keys") as send, \
                patch("devicehubd.worker.stage_pasteboard", stage):
            with self.assertRaises(RpcError) as raised:
                await worker.ui_command("typeText", {"clipboard": "你好", "selector": '{"id":"field"}'})
        self.assertEqual(raised.exception.code, "pasteboardUnavailable")
        audit.assert_not_called()
        send.assert_not_awaited()
        worker.start_mirror.assert_not_awaited()
        self.assertFalse(worker._audit_lock.locked())

    async def test_preview_keyboard_bypasses_inspector_and_validates_entire_batch(self):
        worker = self.worker()
        worker._mirror_started = 0
        with patch("devicehubd.worker.AccessibilityAudit") as audit, patch("devicehubd.worker.type_keys") as send:
            await worker.ui_command("keyboardInput", {"keys": '[{"code":4,"shift":true},{"code":42,"shift":false}]'})
            send.assert_awaited_once_with(worker.rsd, [(4, True), (42, False)], paste=False)
            worker.start_mirror.reset_mock()
            for invalid in ['[{"code":4,"shift":false},{"code":224,"shift":false}]', '[]', '{}', 'bad']:
                with self.assertRaises(RpcError):
                    await worker.ui_command("keyboardInput", {"keys": invalid})
            worker.start_mirror.assert_not_awaited()
            audit.assert_not_called()
            self.assertEqual(send.await_count, 1)

    async def test_supervisor_routes_only_ios_and_preserves_selector(self):
        supervisor = Supervisor.__new__(Supervisor)
        worker = MagicMock()
        worker.call = AsyncMock(return_value={})
        supervisor._ios_record = MagicMock()
        supervisor._worker = AsyncMock(return_value=worker)
        for method in WORKER_UI_METHODS:
            await supervisor.dispatch(method, {"udid": "U", "selector": '{"id":"save"}'}, MagicMock())
            supervisor._ios_record.assert_called_with("U")
            worker.call.assert_awaited_with(method, {"selector": '{"id":"save"}'}, timeout=40)


class PasteboardTests(unittest.IsolatedAsyncioTestCase):
    def pasteboard(self, staged, **overrides):
        uti = "public.utf8-plain-text"
        pasteboard = MagicMock(connect=AsyncMock(), set_text=AsyncMock(), close=AsyncMock(), get=AsyncMock(
            return_value={"pasteboard": {"items": [{"types": [uti], "data": {uti: {"data": staged.encode()}}}]}}))
        for name, value in overrides.items():
            setattr(pasteboard, name, value)
        return pasteboard

    async def test_text_is_set_then_read_back_through_its_primary_type_only(self):
        text = "你好 👩🏽‍💻\n"
        pasteboard = self.pasteboard(text)
        with patch("devicehubd.ios_keyboard.PasteboardService", return_value=pasteboard):
            await stage_pasteboard(object(), text)
        pasteboard.set_text.assert_awaited_once_with(text)
        # Loading every representation can stall for a minute on another app's promised types.
        self.assertEqual(pasteboard.get.await_args.kwargs, {"data_policy": {"promiseSecondary": {}}})
        pasteboard.close.assert_awaited_once()

    async def test_missing_slow_or_different_pasteboard_fails_before_any_input(self):
        async def hang(**_):
            await asyncio.sleep(10)
        for pasteboard in [self.pasteboard("someone else's copy"),
                           self.pasteboard("hi", connect=AsyncMock(side_effect=KeyError("com.apple.coredevice.pasteboardservice"))),
                           self.pasteboard("hi", get=AsyncMock(side_effect=hang))]:
            with patch("devicehubd.ios_keyboard.PasteboardService", return_value=pasteboard), \
                    patch("devicehubd.ios_keyboard.PASTEBOARD_TIMEOUT", 0.05):
                with self.assertRaisesRegex(RpcError, "No input was sent") as raised:
                    await stage_pasteboard(object(), "hi")
            self.assertEqual(raised.exception.code, "pasteboardUnavailable")
            pasteboard.close.assert_awaited_once()


    async def test_pasteboard_text_is_read_through_its_primary_type_only(self):
        pasteboard = self.pasteboard("复制自 iPhone")
        with patch("devicehubd.ios_keyboard.PasteboardService", return_value=pasteboard):
            self.assertEqual(await read_pasteboard(object()),
                             {"items": [{"text": "复制自 iPhone", "types": ["public.utf8-plain-text"]}]})
        pasteboard.set_text.assert_not_awaited()
        self.assertEqual(pasteboard.get.await_args.kwargs, {"data_policy": {"promiseSecondary": {}}})
        pasteboard.close.assert_awaited_once()

    async def test_pasteboard_without_text_reads_empty_and_failures_name_the_pasteboard(self):
        empty = self.pasteboard("", get=AsyncMock(return_value={"pasteboard": {"items": []}}))
        with patch("devicehubd.ios_keyboard.PasteboardService", return_value=empty):
            self.assertEqual(await read_pasteboard(object()), {"items": []})
        missing = self.pasteboard("hi", connect=AsyncMock(side_effect=KeyError("com.apple.coredevice.pasteboardservice")))
        with patch("devicehubd.ios_keyboard.PasteboardService", return_value=missing):
            with self.assertRaises(RpcError) as raised:
                await read_pasteboard(object())
        self.assertEqual(raised.exception.code, "pasteboardUnavailable")
        missing.close.assert_awaited_once()

    async def test_a_clipboard_the_device_refuses_to_share_is_not_reported_as_empty(self):
        refused = self.pasteboard("", get=AsyncMock(return_value={"error": {"userInfo": {
            "NSLocalizedDescription": "The pasteboard contains type 'com.apple.is-remote-clipboard'"}}}))
        with patch("devicehubd.ios_keyboard.PasteboardService", return_value=refused):
            with self.assertRaisesRegex(RpcError, "Universal Clipboard") as raised:
                await read_pasteboard(object())
        self.assertEqual(raised.exception.code, "pasteboardRefused")

    async def test_written_content_is_read_back_and_a_dropped_image_is_an_error(self):
        with tempfile.NamedTemporaryFile() as file:
            plistlib.dump([{"text": "说明", "types": []}, {"text": "", "types": [], "image": {"type": "public.png", "bytes": 2, "data": b"\x89P"}}],
                          file, fmt=plistlib.FMT_BINARY)
            file.flush()
            pasteboard = self.pasteboard("")
            pasteboard.set = AsyncMock()
            pasteboard.get = AsyncMock(side_effect=lambda **_: {"pasteboard": {"items": pasteboard.set.await_args.args[0]}})
            with patch("devicehubd.ios_keyboard.PasteboardService", return_value=pasteboard):
                await write_pasteboard(object(), file.name)
                items = pasteboard.set.await_args.args[0]
                self.assertEqual([item["types"][0] for item in items], ["public.utf8-plain-text", "public.png"])
                self.assertEqual(items[1]["data"]["public.png"]["data"], b"\x89P")
                self.assertEqual(pasteboard.get.await_args.kwargs, {"data_policy": {"promiseSecondary": {}}})
                # iOS 26.5 answers like this for content over 1 MiB, although it accepted it.
                pasteboard.get = AsyncMock(return_value={"pasteboard": {"items": [items[0], {"types": ["public.png"], "data": {"public.png": {}}}]}})
                for reply in (pasteboard.get, AsyncMock(return_value={"error": {}})):
                    pasteboard.get = reply
                    with self.assertRaisesRegex(RpcError, "does not hold what was sent"):
                        await write_pasteboard(object(), file.name)
        self.assertEqual(pasteboard.close.await_count, 3)


class KeyboardTests(unittest.IsolatedAsyncioTestCase):
    def keyboard(self, **overrides):
        keyboard = MagicMock()
        keyboard.connect = AsyncMock()
        keyboard.create_keyboard_service = AsyncMock(return_value=123)
        keyboard.send_keyboard = AsyncMock()
        keyboard.close = AsyncMock()
        for name, value in overrides.items():
            setattr(keyboard, name, value)
        return keyboard

    async def test_paste_holds_command_before_v_and_releases_before_trailing_keys(self):
        keyboard = self.keyboard()
        with patch("devicehubd.ios_keyboard.UniversalHIDServiceService", return_value=keyboard):
            await type_keys(object(), text_keys("\n"), paste=True)
        self.assertEqual([call.args[1] for call in keyboard.send_keyboard.await_args_list],
                         [[227], [227, 25], [], [40], [], []])

    async def test_keyboard_that_cannot_attach_reports_that_nothing_was_sent(self):
        keyboard = self.keyboard(create_keyboard_service=AsyncMock(side_effect=ConnectionError("unsupported")))
        with patch("devicehubd.ios_keyboard.UniversalHIDServiceService", return_value=keyboard):
            with self.assertRaisesRegex(RpcError, "No input was sent") as raised:
                await type_keys(object(), text_keys("a"), paste=True)
        self.assertEqual(raised.exception.code, "keyboardUnavailable")
        keyboard.send_keyboard.assert_not_awaited()
        keyboard.close.assert_awaited_once()

    async def test_failed_keyboard_report_releases_and_closes_without_replaying(self):
        keyboard = MagicMock()
        keyboard.connect = AsyncMock()
        keyboard.create_keyboard_service = AsyncMock(return_value=123)
        keyboard.send_keyboard = AsyncMock(side_effect=[ConnectionError("dropped"), None])
        keyboard.close = AsyncMock()
        with patch("devicehubd.ios_keyboard.UniversalHIDServiceService", return_value=keyboard):
            with self.assertRaisesRegex(RpcError, "partial"):
                await type_keys(object(), text_keys("Ab"))
        self.assertEqual(keyboard.send_keyboard.await_count, 2)
        self.assertEqual(keyboard.send_keyboard.await_args_list[0].args, (123, [225, 4]))
        self.assertEqual(keyboard.send_keyboard.await_args_list[1].args, (123, []))
        keyboard.close.assert_awaited_once()

class LivePhysicalUITests(unittest.IsolatedAsyncioTestCase):
    async def test_live_physical_hierarchy(self):
        import io
        import os
        udid = os.environ.get("PHONEUSE_PHYSICAL_UDID")
        if not udid:
            self.skipTest("Set PHONEUSE_PHYSICAL_UDID with an unlocked development-signed foreground app")
        worker = Worker(udid, os.environ.get("PHONEUSE_PHYSICAL_CONNECTION", "network"), io.BytesIO())
        try:
            await asyncio.wait_for(worker.start(), 45)
            tree = await worker.ui_command("describeUI", {})
            self.assertGreater(len(tree["elements"]), 0)
            self.assertEqual(tree["coordinateSpace"], "unavailable")
            self.assertFalse(any("frame" in row for row in tree["elements"]))
            # Do not write private screen labels or values to test logs.
            print(f"Physical hierarchy read: {len(tree['elements'])} elements, truncated={tree['truncated']}")
        finally:
            await worker.close()
