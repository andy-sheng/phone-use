import importlib.util
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).parents[1] / "check-localization.py"
spec = importlib.util.spec_from_file_location("check_localization", SCRIPT)
localization = importlib.util.module_from_spec(spec)
spec.loader.exec_module(localization)


class LocalizationTests(unittest.TestCase):
    def test_every_text_has_its_translation(self):
        self.assertEqual(localization.check(), [])

    def check(self, source, table):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tables = root / "Module/Resources/zh-Hans.lproj"
            tables.mkdir(parents=True)
            (root / "Module/View.swift").write_text(source, encoding="utf-8")
            (tables / "Localizable.strings").write_text(table, encoding="utf-8")
            return localization.check_swift(root, "Module", "Module/Resources")

    def test_text_with_interpolations_and_nested_text_is_found(self):
        source = r'''Text(L("\(name) paused at \(Int(progress * 100))%")) // 注释
Text(L("Battery \(charging ? L("charging") : "–")"))
Text(L("100% done"))'''
        table = '''"%@ paused at %lld%%" = "%1$@ 已暂停 %2$lld%%";
"Battery %@" = "电池 %@";
"charging" = "充电中";
"100% done" = "全部完成";
'''
        self.assertEqual(self.check(source, table), [])

    def test_gaps_are_reported(self):
        problems = self.check('Text(L("Save"))\nText("保存")\nText(L("Open \\(name)"))',
                              '"Open %@" = "打开";\n"Unused" = "没有用到";\n')
        self.assertEqual(len(problems), 4)
        self.assertIn("View.swift:1: no Chinese", problems[0])
        self.assertIn("View.swift:2: write the text in English", problems[1])
        self.assertIn("nothing uses this text: Unused", problems[2])
        self.assertIn("the placeholders differ: Open %@", problems[3])

    def test_english_that_a_view_shows_untranslated_is_reported(self):
        problems = self.check('Label(failed ? L("Retry") : "View Screen", systemImage: "display")\n'
                              'Text(state == "Shutting Down" ? "\\(millis) ms" : "Android")\nlog("Not shown")',
                              '"Retry" = "重试";\n')
        self.assertEqual(len(problems), 1)
        self.assertIn("View.swift:1", problems[0])
        self.assertIn("View Screen", problems[0])


if __name__ == "__main__":
    unittest.main()
