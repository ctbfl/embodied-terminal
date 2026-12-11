"""Make an offline, selectable document from untrusted terminal content."""

import html
import re
from html.parser import HTMLParser
from pathlib import Path
from xml.etree import ElementTree

import markdown
from markdown.inlinepatterns import InlineProcessor
from markdown.util import AtomicString

from .rules import LANGUAGE, formula

MATH = r"(?<!\\)(?:\\\[.*?\\\]|\$\$(?:\\.|[^\\$])+\$\$|(?<!\$)\$(?![\s$])(?:\\.|[^\n$\\])+(?<!\s)\$(?![\d$]))"


class Math(InlineProcessor):
    def handleMatch(self, match, data):
        value = match.group()
        if not formula(value):
            return None, None, None
        element = ElementTree.Element("span", {"class": "math"})
        element.text = AtomicString(value)
        return element, match.start(), match.end()


class Sanitize(HTMLParser):
    """Reconstruct only presentational markup, never source HTML attributes."""
    tags = set("h1 h2 h3 h4 h5 h6 p b i strong em ol ul li hr br blockquote del "
               "pre code table thead tbody tr td th span a".split())

    def __init__(self):
        super().__init__()
        self.parts = []

    def handle_starttag(self, tag, attrs):
        if tag not in self.tags:
            return
        values = dict(attrs)
        attr = ""
        if tag == "a":
            url = values.get("href") or ""
            if re.fullmatch(r"https?://[^\s]+", url, re.I) and url.isprintable():
                attr = f' href="{html.escape(url)}"'
        elif tag in ("th", "td"):
            match = re.fullmatch(r"text-align:\s*(left|center|right);?", values.get("style") or "")
            if match:
                attr = f' align="{match[1]}"'
        elif tag in ("span", "code"):
            name = values.get("class") or ""
            if re.fullmatch(r"math|language-[a-zA-Z0-9+#_.-]{1,32}", name):
                attr = f' class="{name}"'
        self.parts.append(f"<{tag}{attr}>")

    def handle_endtag(self, tag):
        if tag in self.tags and tag not in ("hr", "br"):
            self.parts.append(f"</{tag}>")

    def handle_data(self, value):
        self.parts.append(html.escape(value))


def render(kind, text, name):
    if kind == "formula":
        body = '<main class="math">' + html.escape(text) + "</main>"
    elif kind == "markdown":
        parser = markdown.Markdown(extensions=["fenced_code", "tables", "sane_lists"])
        parser.inlinePatterns.register(Math(MATH), "formula", 185)
        # Prevent raw HTML from becoming Markdown placeholders.
        parser.preprocessors.deregister("html_block")
        parser.inlinePatterns.deregister("html")
        clean = Sanitize()
        clean.feed(parser.convert(text))
        clean.close()
        body = "".join(clean.parts)
    else:
        language = LANGUAGE.get(Path(name).suffix[1:].lower()) if kind == "code" else None
        attr = f' class="language-{language}"' if language else ""
        body = f'<pre id="source"><code{attr}>' + html.escape(text) + "</code></pre>"
    return TEMPLATE.replace("<!-- content -->", body)


TEMPLATE = """<!doctype html><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; font-src 'self'; base-uri 'none'; form-action 'none'">
<link rel="stylesheet" href="katex.min.css">
<style>
:root {color-scheme: light dark; --accent:#175398; --key:#8539a5; --literal:#166543}
@media(prefers-color-scheme: dark){
 :root {--accent:#8ac4ff; --key:#e6aaff; --literal:#8cd99c}
}
body {font:15px/1.55 system-ui; margin:16px; overflow-wrap:anywhere}
main {display:grid; align-items:center; min-height:80vh}
main .katex {font-size:1.7em}
pre,code {font:14px/1.55 monospace; font-variant-ligatures:none; tab-size:4}
pre,blockquote,th,code {background:rgba(120,130,145,.10)}
pre {overflow:auto; border-radius:8px; padding:10px}
pre code,#source {background:none; padding:0; margin:0}
#source {white-space:pre-wrap; overflow-wrap:anywhere}
blockquote {margin:0; border-left:3px solid var(--accent); padding:.1em 1em}
table {display:block; border-collapse:collapse; max-width:100%; overflow:auto}
th,td {border:1px solid #82828270; padding:5px 10px; min-width:3em}
a,.hljs-title,.hljs-built_in,.hljs-number,.hljs-attr {color:var(--accent)}
.hljs-keyword,.hljs-type,.hljs-literal,.hljs-meta {color:var(--key)}
.hljs-comment {opacity:.7; font-style:italic}
.hljs-string,.hljs-addition,.hljs-regexp {color:var(--literal)}
.lines {counter-reset:line}
.lines .line {display:inline-block; box-sizing:border-box; width:100%; padding-left:5em; position:relative; min-height:1.55em}
.lines .line:before {counter-increment:line; content:counter(line); position:absolute;
  left:0; width:3.7em; text-align:right; opacity:.55; user-select:none}
</style>
<script src="highlight.min.js"></script>
<script src="katex.min.js"></script>
<body><!-- content --><script src="document.js"></script></body>"""
