#!/usr/bin/env python3
"""Checks that the interface text has a Simplified Chinese translation everywhere.

Swift text is `L("English")` with the English as the key of `zh-Hans.lproj/Localizable.strings`;
Android text is in `values/strings.xml` and `values-b+zh+Hans/strings.xml`. This finds text that
has no translation, text a view shows without `L`, translations that nothing uses, and
placeholders that differ. With no arguments it checks the repository.
"""
from __future__ import annotations

import pathlib
import re
import sys
import xml.etree.ElementTree as ElementTree

ROOT = pathlib.Path(__file__).resolve().parent.parent
# Sources whose text is in the tables of the folder on the right.
SWIFT = {
    "Sources/PhoneUseRemote": "Sources/PhoneUseRemote/Resources",
    "Sources/PhoneUseKit": "Sources/PhoneUseKit/Resources",
    "Sources/PhoneUseUI": "Sources/PhoneUseUI/Resources",
    "Sources/PhoneUseApp": "Sources/PhoneUseApp/Resources",
    "Mobile/iOS": "Mobile/iOS",
}
ANDROID = "Mobile/Android/app/src/main"
# Reads the Chinese and Japanese lock screens of devices, which is not interface text.
NOT_INTERFACE = {"PasscodeKeypad.swift"}
# Views and modifiers that show their text, and the names that read the same in every language.
SHOWS_TEXT = re.compile(r"\b(?:Text|Label|Button|Toggle|Picker|Section|Menu|TextField|SecureField|LabeledContent|"
                        r"ContentUnavailableView|help|alert|confirmationDialog|navigationTitle|accessibility(?:Label|Hint|Value))\(")
WORDS = re.compile(r"[A-Z][a-z]+|(?:… )?[A-Za-z]+ [A-Za-z]")
NAMES = {"Android", "Android ", "Bundle ID", "Chrome DevTools", "WebKit", "PhoneUse"}
HAN = re.compile(r"[\u4e00-\u9fff]")
SPECIFIER = re.compile(r"%(?:(\d+)\$)?(\.\d+)?(lld|llu|lf|ld|lu|@|[dufs])")


class Literal:
    """A string literal; `pattern` is a regular expression for its key, with its interpolations open."""

    def __init__(self, line: int, localized: bool):
        self.line, self.localized = line, localized
        self.text, self.pattern, self.interpolated = "", "", False


def swift_literals(source: str) -> list[Literal]:
    """Every string literal, including those inside interpolations. Raw and multi-line ones hold no interface text."""
    found: list[Literal] = []

    def code(index: int, nested: bool) -> int:
        depth = 0
        while index < len(source):
            if source.startswith("//", index):
                index = source.find("\n", index)
                if index < 0:
                    return len(source)
            elif source.startswith("/*", index):
                index = source.index("*/", index) + 2
            elif source.startswith('#"', index):
                index = source.index('"#', index + 2) + 2
            elif source.startswith('"""', index):
                index = source.index('"""', index + 3) + 3
            elif source[index] == '"':
                index = literal(index)
            else:
                if nested and source[index] == "(":
                    depth += 1
                elif nested and source[index] == ")":
                    if depth == 0:
                        return index
                    depth -= 1
                index += 1
        return index

    def literal(index: int) -> int:
        item = Literal(source.count("\n", 0, index) + 1, re.search(r"(?<!\w)L\($", source[max(0, index - 3):index]) is not None)
        found.append(item)
        parts: list[str | None] = [""]
        index += 1
        while source[index] != '"':
            if source.startswith("\\(", index):
                parts += [None, ""]
                index = code(index + 2, True) + 1
            elif source.startswith("\\u{", index):
                end = source.index("}", index)
                parts[-1] += chr(int(source[index + 3:end], 16))
                index = end + 1
            elif source[index] == "\\":
                parts[-1] += {"n": "\n", "t": "\t", "0": "\0"}.get(source[index + 1], source[index + 1])
                index += 2
            else:
                parts[-1] += source[index]
                index += 1
        item.interpolated = len(parts) > 1
        item.text = "…".join(part for part in parts if part is not None)
        # A key with interpolations is a format, where a percent sign is doubled.
        item.pattern = "".join(SPECIFIER.pattern.replace("(", "(?:").replace("(?:?:", "(?:") if part is None
                               else re.escape(part.replace("%", "%%") if item.interpolated else part) for part in parts)
        return index + 1

    code(0, False)
    return found


def strings_table(path: pathlib.Path) -> dict[str, str]:
    """A `.strings` file with one entry to a line."""
    def plain(text: str) -> str:
        return re.sub(r"\\(.)", lambda match: {"n": "\n", "t": "\t"}.get(match[1], match[1]), text)

    entries = re.findall(r'^"((?:[^"\\]|\\.)*)" = "((?:[^"\\]|\\.)*)";$', path.read_text(encoding="utf-8"), re.M)
    return {plain(key): plain(value) for key, value in entries}


def arguments(text: str) -> list[tuple[int, str]]:
    """The arguments a format uses, as their positions and types."""
    used, following = [], 0
    for position, _, kind in SPECIFIER.findall(text.replace("%%", "")):
        following += 0 if position else 1
        used.append((int(position) if position else following, kind))
    return sorted(set(used))


def check_swift(root: pathlib.Path, sources: str, tables: str) -> list[str]:
    problems = []
    translations = strings_table(root / tables / "zh-Hans.lproj/Localizable.strings")
    unused = set(translations)
    for path in sorted((root / sources).rglob("*.swift")):
        if path.name in NOT_INTERFACE:
            continue
        source = path.read_text(encoding="utf-8")
        lines = source.splitlines()
        for item in swift_literals(source):
            place = f"{path.relative_to(root)}:{item.line}"
            if HAN.search(item.text):
                problems.append(f"{place}: write the text in English and translate it in {tables}/zh-Hans.lproj: {item.text}")
            elif (not item.localized and WORDS.match(item.text) and item.text not in NAMES
                  and SHOWS_TEXT.search(lines[item.line - 1]) and f'== "{item.text}"' not in lines[item.line - 1]):
                problems.append(f"{place}: write L(\"…\") around the text: {item.text}")
            elif item.localized:
                keys = [item.text] if not item.interpolated else [key for key in translations if re.fullmatch(item.pattern, key)]
                if not keys or keys[0] not in translations:
                    problems.append(f"{place}: no Chinese in {tables}/zh-Hans.lproj/Localizable.strings: {item.text}")
                unused.difference_update(keys)
    problems += [f"{tables}/zh-Hans.lproj/Localizable.strings: nothing uses this text: {key}" for key in sorted(unused)]
    problems += [f"{table.relative_to(root)}: the placeholders differ: {key}"
                 for table in sorted((root / tables / "zh-Hans.lproj").glob("*.strings"))
                 for key, value in strings_table(table).items() if arguments(key) != arguments(value)]
    return problems


def check_android(root: pathlib.Path, module: str) -> list[str]:
    def entries(folder: str) -> dict[str, list[tuple[int, str]]]:
        resources = ElementTree.parse(root / module / "res" / folder / "strings.xml").getroot()
        return {entry.get("name"): arguments((entry.findall("item")[-1] if entry.tag == "plurals" else entry).text or "")
                for entry in resources if entry.get("translatable") != "false"}

    english, chinese = entries("values"), entries("values-b+zh+Hans")
    problems = [f"{module}/res: {name} is only in one of the two languages" for name in sorted(english.keys() ^ chinese.keys())]
    problems += [f"{module}/res: the placeholders of {name} differ" for name in sorted(english.keys() & chinese.keys())
                 if english[name] != chinese[name]]
    for path in sorted((root / module).rglob("*.kt")):
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if HAN.search(re.sub(r"^\s*(//|/?\*).*|\s//.*", "", line)):
                problems.append(f"{path.relative_to(root)}:{number}: put the text in res/values*/strings.xml")
    return problems


def check(root: pathlib.Path = ROOT) -> list[str]:
    problems = [problem for sources, tables in SWIFT.items() for problem in check_swift(root, sources, tables)]
    return problems + check_android(root, ANDROID)


if __name__ == "__main__":
    found = check()
    print("\n".join(found) if found else "Every text has its translation.")
    sys.exit(1 if found else 0)
