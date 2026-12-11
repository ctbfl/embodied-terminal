"""File and formula recognition shared by local and SSH previews."""

import json
import os
import re
import tempfile
from pathlib import Path
from urllib.parse import unquote, urlsplit

from .session import valid_path

LANGUAGES = {
    "bash": "sh bash zsh",
    "c": "c h",
    "cpp": "cc cpp cxx c++ hh hpp hxx",
    "python": "py pyw",
    "applescript": "applescript",
    "awk": "awk",
    "clojure": "clj cljs",
    "csharp": "cs",
    "css": "css",
    "dart": "dart",
    "diff": "diff patch",
    "elixir": "ex exs",
    "erlang": "erl",
    "fortran": "f f90",
    "go": "go",
    "graphql": "graphql gql",
    "haskell": "hs",
    "ini": "ini toml",
    "java": "java",
    "javascript": "js mjs cjs jsx",
    "json": "json jsonc",
    "julia": "jl",
    "kotlin": "kt kts",
    "latex": "tex sty",
    "less": "less",
    "lua": "lua",
    "nix": "nix",
    "objectivec": "mm",
    "ocaml": "ml mli",
    "perl": "pl pm",
    "php": "php",
    "protobuf": "proto",
    "r": "r",
    "ruby": "rb",
    "rust": "rs",
    "scala": "scala sbt",
    "scss": "scss",
    "sql": "sql",
    "swift": "swift",
    "typescript": "ts tsx mts cts",
    "xml": "xml html htm xhtml",
    "yaml": "yaml yml",
}
LANGUAGE = {ext: lang for lang, group in LANGUAGES.items() for ext in group.split()}
FORMATS = {
    "image": "png jpg jpeg gif webp heic tif tiff bmp",
    "video": "mp4 mov m4v",
    "audio": "mp3 wav m4a aiff",
    "pdf": "pdf",
    "markdown": "md markdown",
    "text": "conf csv log mdx svelte txt vue zig",
    "code": " ".join(LANGUAGE),
}
DEFAULTS = {ext: kind for kind, group in FORMATS.items() for ext in group.split()}
NAMES = {"readme", "makefile", "dockerfile", "license", "changelog", ".gitignore"}
UNSAFE = set("action app appimage applescript class inetloc mobileconfig mpkg scpt terminal tool bat cmd com command desktop dll exe jar lnk msi pkg ps1 run scr url webloc workflow".split())
MIB = 1024 * 1024
LIMIT = {"code": MIB, "text": MIB, "markdown": 4 * MIB, "image": 100 * MIB,
         "audio": 100 * MIB, "pdf": 100 * MIB, "video": None}


def extension(text):
    key = text.strip().lower().removeprefix(".")
    if not re.fullmatch(r"[a-z0-9][a-z0-9+_-]{0,31}", key):
        raise ValueError("Enter an extension of up to 32 letters, digits, +, - or _.")
    return key


def choices(key):
    default = DEFAULTS.get(key, "text")
    if default == "markdown":
        return ["text", "markdown"]
    if default == "code":
        return ["hidden", "text", "code"]
    return ["hidden", default]


class Rules:
    def __init__(self, path):
        self.path = path
        self.automatic = True
        self.stored = {}
        if path.is_file():
            prefs = json.loads(path.read_text())
            self.automatic = prefs.get("automatic", True) is True
            for key, kind in prefs.get("formats", {}).items():
                if key == extension(key) and kind in choices(key):
                    self.stored[key] = kind

    def change(self, key, value):
        automatic = self.automatic
        stored = self.stored.copy()
        if key is None:
            automatic = value
        elif key == extension(key) and value in choices(key):
            stored[key] = value
        else:
            raise ValueError("Unsupported file type or renderer")
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=self.path.parent) as stage:
            pending = Path(stage) / "preferences"
            pending.write_text(json.dumps({"automatic": automatic, "formats": stored}))
            os.replace(pending, self.path)
        self.automatic, self.stored = automatic, stored

    def renderer(self, path):
        name = Path(path).name.lower()
        if name in NAMES:
            return "text"
        key = Path(name).suffix[1:]
        return self.stored.get(key, DEFAULTS.get(key, "hidden"))


def formula(text):
    text = text.strip()
    if len(text) > 32768:
        return None
    if text.startswith("\\[") and text.endswith("\\]"):
        body = text[2:-2].strip()
        if body and "\\[" not in body and "\\]" not in body:
            return body
    for mark in ("$$", "$"):
        if len(text) > 2 * len(mark) and text.startswith(mark) and text.endswith(mark):
            body = text[len(mark):-len(mark)]
            if mark == "$" and (body != body.strip() or "\n" in body):
                return None
            if body.strip() and re.fullmatch(r"(?:[^$\\]|\\.)+", body, re.S):
                return body.strip()


def file_url(value, link=False):
    if not valid_path(value) or not value.lower().startswith("file:/"):
        return None
    if "?" in value.partition("#")[0] or ("#" in value and not link):
        return None
    try:
        url = urlsplit(value)
        if url.netloc.lower() not in ("", "localhost") or not url.path.startswith("/"):
            return None
        raw = re.sub(r":[0-9]+(?::[0-9]+)?$", "", url.path) if link else url.path
        if re.search(r"%(?![a-fA-F0-9]{2})", raw):
            return None
        path = unquote(raw, errors="strict")
    except ValueError:
        return None
    if link and Path(path).suffix.lower()[1:] in UNSAFE:
        return None
    if valid_path(path) and not path.endswith("/"):
        return path


def selection(text):
    """Return a path and whether its URL explicitly selected the local machine."""
    text = text.strip()
    if text.startswith("```") and text.endswith("```") and "\n" in text:
        text = text.partition("\n")[2][:-3].strip()
    if len(text) > 1 and text[0] in "'\"`" and text[0] == text[-1]:
        text = text[1:-1]
    if text.lower().startswith("file:"):
        return file_url(text), True
    if (valid_path(text) and not text.endswith("/") and not re.match(r"^[^/\s]+:", text)
            and (not text.startswith("~") or text.startswith("~/"))):
        return text, False
    return None, False
