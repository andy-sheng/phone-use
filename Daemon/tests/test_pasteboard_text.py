import base64
import plistlib
import unittest
from unittest.mock import patch

from devicehubd.pasteboard_text import IMAGE_LIMIT, clipboard_contents, html_text, pasteboard_items, primary_data, refusal
from devicehubd.supervisor import WORKER_READ_LIMIT


def item(*types, **data):
    """A copy offering ``types``; only the first carries its data, as ``promiseSecondary`` returns it."""
    return {"types": list(types), "data": {uti: {"data": data["primary"]} if index == 0 else {"isPromised": True}
                                           for index, uti in enumerate(types)}}


class PasteboardTextTests(unittest.TestCase):
    def read(self, *items):
        return clipboard_contents({"pasteboard": {"items": list(items)}})["items"]

    def test_a_rich_copy_is_read_from_its_html_when_the_plain_text_is_only_promised(self):
        types = ["public.html", "public.utf8-plain-text", "com.apple.flat-rtfd", "public.rtf"]
        copy = item(*types, primary="<meta charset='utf-8'><p>Hi <b>你好</b></p>".encode())
        self.assertEqual(self.read(copy), [{"text": "Hi 你好", "types": types}])

    def test_links_and_content_without_text(self):
        self.assertEqual(self.read(item("public.url", primary=b"https://example.com/a?b=1"))[0]["text"], "https://example.com/a?b=1")
        for archived, expected in [(["https://example.com/a", "", {}], "https://example.com/a"),
                                   (["b?c=1", "https://example.com/a/", {}], "https://example.com/a/b?c=1"),
                                   ({"other": 1}, "")]:
            data = plistlib.dumps(archived, fmt=plistlib.FMT_BINARY)
            self.assertEqual(self.read(item("public.url", primary=data))[0]["text"], expected)
        self.assertEqual(self.read(item("public.url", primary=b"bplist00\xd4\x01"))[0]["text"], "")
        self.assertEqual(self.read(item("com.example.shape", primary=b"\x01")), [{"text": "", "types": ["com.example.shape"]}])
        self.assertEqual(self.read(), [])

    def test_every_item_is_returned_in_order_with_its_image(self):
        self.assertEqual(self.read(item("public.jpeg", "public.png", primary=b"\xff\xd8"), item("public.html", primary=b"<i>one</i>"),
                                   item("public.utf8-plain-text", primary=b"two")),
                         [{"text": "", "types": ["public.jpeg", "public.png"],
                           "image": {"type": "public.jpeg", "bytes": 2, "data": base64.b64encode(b"\xff\xd8").decode()}},
                          {"text": "one", "types": ["public.html"]}, {"text": "two", "types": ["public.utf8-plain-text"]}])

    def test_images_past_the_limit_are_described_without_their_data(self):
        with patch("devicehubd.pasteboard_text.IMAGE_LIMIT", 10):
            images = [entry["image"] for entry in self.read(*(item("public.png", primary=b"x" * size) for size in (6, 5, 4)))]
        self.assertEqual([(image["bytes"], "data" in image) for image in images], [(6, True), (5, False), (4, True)])
        self.assertLess(IMAGE_LIMIT * 4 / 3, WORKER_READ_LIMIT, "a reply has to fit in one line")

    def test_an_image_the_device_keeps_back_is_still_an_image(self):
        kept = {"types": ["public.png", "public.url"], "data": {"public.png": {}, "public.url": {}}}
        self.assertEqual(self.read(kept), [{"text": "", "types": ["public.png", "public.url"], "image": {"type": "public.png"}}])

    def test_a_refusal_is_told_from_an_empty_clipboard(self):
        def reply(reason):
            return {"error": {"domain": "com.apple.dt.CoreDeviceError", "code": 26003, "userInfo": reason}}
        remote = reply({"NSLocalizedDescription": "The pasteboard contains type 'com.apple.is-remote-clipboard' indicating …"})
        self.assertIn("Universal Clipboard", refusal(remote))
        self.assertIn("(confidential)", refusal(reply({"NSLocalizedDescription": "confidential"})))
        self.assertIn("26003", refusal(reply(None)))
        self.assertIsNone(refusal({"pasteboard": {"items": []}}))

    def test_what_is_written_reads_back_as_the_same_items(self):
        contents = [{"text": "你好"}, {"text": "", "image": {"type": "public.png", "bytes": 1, "data": b"\x01"}},
                    {"text": "caption", "image": {"type": "public.jpeg", "data": b"\xff"}}]
        items = pasteboard_items(contents)
        self.assertEqual(primary_data(items), [("public.utf8-plain-text", "你好".encode()), ("public.png", b"\x01"), ("public.jpeg", b"\xff")])
        self.assertEqual([(entry["text"], entry.get("image", {}).get("type")) for entry in self.read(*items)],
                         [("你好", None), ("", "public.png"), ("caption", "public.jpeg")])

    def test_html_keeps_lines_and_drops_what_a_page_does_not_show(self):
        for source, expected in [
            ("<div>a</div><div><br></div><div>b</div>", "a\n\nb"),
            ("<p>one\n  two </p>\n<p>three</p>", "one two\nthree"),
            ("a<br>b&nbsp;&amp;&#x4f60;", "a\nb &你"),
            ("<head><style>p{color:red}</style><title>T</title></head><body>x<script>y()</script></body>", "x"),
            ("<table><tr> <td>1</td> <td>2</td></tr><tr><td>3</td></tr></table>", "1\t2\n3"),
            ("<pre>if a:\n    b\n</pre>", "if a:\n    b"),
            ('<span style="white-space: pre-wrap">a\n  b</span> c', "a\n  b c"),
            ("<ul><li>x</li><li>y</li></ul></div>z", "x\ny\nz"),
            ("<img src='a.png'>", None), ("", None),
        ]:
            with self.subTest(source=source):
                self.assertEqual(html_text(source.encode()), expected)
        self.assertEqual(html_text("<b>宽</b>".encode("utf-16")), "宽")
        self.assertIsNone(html_text(b"\xff\xfe\xfd"))


if __name__ == "__main__":
    unittest.main()
