"""Check the Linux renderer contract against the macOS rules in this tree."""

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class PreviewTests(unittest.TestCase):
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
        native = (ROOT / "src/apprt/gtk/embodied/rules.c").read_text()
        formats, mapping = {}, {}
        for kind, language, keys in re.findall(r'\{([A-Z]+),\s*(NULL|"\w+"),\s*"([^"]+)"\}', native):
            for key in keys.split():
                self.assertNotIn(key, formats)
                formats[key] = kind.lower()
                if kind == "CODE":
                    mapping[key] = json.loads(language)
        self.assertEqual(mapping, languages)
        self.assertEqual(formats, expected)


if __name__ == "__main__":
    unittest.main()
