"""Check the Linux renderer contract against the macOS rules in this tree."""

import json
import re
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "src/apprt/gtk"))

from embodied import rules
from embodied.document import render


class PreviewTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.path = Path(root.name) / "settings.json"
        self.rules = rules.Rules(self.path)

    def test_mac_formats(self):
        swift = (ROOT / "macos/Sources/Features/MediaPreview/FilePreviewRules.swift").read_text()
        expected = {}
        languages = {}
        for name, values in re.findall(r'\("(\w+)", (\[[^\]]*\])\)', swift):
            for key in json.loads(values):
                languages[key] = name
                expected[key] = "code"
        for kind, values in re.findall(r'defaultRenderer: \.(\w+), renderers: [^)]*\), (\[[^\]]*\])', swift):
            for key in json.loads(values.replace(",\n", "\n")):
                expected[key] = kind
        self.assertEqual(rules.LANGUAGE, languages)
        self.assertEqual(rules.DEFAULTS, expected)
        for key, kind in expected.items():
            self.assertEqual(self.rules.renderer(f"test.{key.upper()}"), kind)
            for choice in rules.choices(key):
                self.rules.change(key, choice)
                self.assertEqual(rules.Rules(self.path).renderer(f"test.{key}"), choice)
        for name in rules.NAMES:
            self.assertEqual(self.rules.renderer(name.upper()), "text")

    def test_choices(self):
        self.rules.change(None, False)
        self.assertFalse(rules.Rules(self.path).automatic)
        self.assertEqual(rules.extension(" .AbC  "), "abc")
        self.assertEqual(self.rules.renderer("data.abc"), "hidden")
        self.rules.change("abc", "text")
        self.assertEqual(rules.Rules(self.path).renderer("data.abc"), "text")
        for key in ("..abc", "", "x/y", "x y", "+", "x" * 33):
            self.assertRaises(ValueError, rules.extension, key)
        self.assertRaises(ValueError, self.rules.change, "png", "code")

    def test_paths(self):
        for value in ("a.txt", "/sp ace/中文.md", "~/quote's [2].png", "../file.mp4"):
            for variant in (value, f'"{value}"', f"`{value}`", f"```text\n{value}\n```"):
                self.assertEqual(rules.selection(variant), (value, False))
        for value in ("x\ny", "x\0", "user@machine:/x", "robot:log.txt", "user@host:dir/x.png", "~another/a.txt", "file://host/a", "x" * 4097):
            self.assertIsNone(rules.selection(value)[0])
        self.assertEqual(rules.selection("file:///a%20b.md"), ("/a b.md", True))
        self.assertEqual(rules.file_url("file://localhost/a%20b.md:25:2#L3", True), "/a b.md")
        self.assertEqual(rules.file_url("file:///a.md%3A25", True), "/a.md:25")
        for value in ("https://example.com", "file://user@localhost/a", "file:///a?query", "file:///x%0A",
                      "file:///a.desktop", "file:///a%FF", "file:///a%E2%80%AEb.png"):
            self.assertIsNone(rules.file_url(value, True))

    def test_formula(self):
        for value in ("$$a+b$$", r"\[a+b\]", "$a+b$"):
            self.assertEqual(rules.formula(value), "a+b")
        for value in ("$x $", "$5 and $10", "$", "$$$x$$$", "$a$ $b$", r"\$x$", "$a\nb$"):
            self.assertIsNone(rules.formula(value))

    def test_markdown(self):
        body = render("markdown", """# Title
[example](https://example.com) [bad](javascript:bad)
<script>alert(1)</script> ![image](https://example.com/leak)
`$code$` **Test** $x+y$ and $5 and $10

| A | B |
| :- | -: |
| 1 | |

```python
print("x")
```
""", "test.md").split("<body>")[1]
        for fragment in ("<h1>Title", '<a href="https://example.com"', '<span class="math">$x+y$',
                         '<td align="right"></td>', '<code class="language-python">', "<code>$code$"):
            self.assertIn(fragment, body)
        for fragment in ("<script>alert", "javascript:", "example.com/leak", "<img"):
            self.assertNotIn(fragment, body)
        self.assertEqual(body.count('class="math"'), 1)


if __name__ == "__main__":
    unittest.main()
