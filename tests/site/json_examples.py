"""Check the JSON readers can copy from the homepage and generated docs."""
import json
from html.parser import HTMLParser
from pathlib import Path


class Examples(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.path = path
        self.json_file = False
        self.code = None
        self.count = 0

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "figure":
            self.json_file = attrs.get("aria-label", "").endswith(".json")
        if tag == "code" and (self.json_file or "language-json" in attrs.get("class", "").split()):
            self.line = self.getpos()[0]
            self.code = []

    def handle_data(self, text):
        if self.code is not None:
            self.code.append(text)

    def handle_endtag(self, tag):
        if tag == "figure":
            self.json_file = False
        if tag == "code" and self.code is not None:
            text = "".join(self.code).rstrip("\n")
            self.code = None
            where = f"{self.path}:{self.line}"
            try:
                value = json.loads(text)
            except json.JSONDecodeError as exc:
                raise SystemExit(f"{where}: invalid JSON example: {exc}") from exc
            if text != json.dumps(value, indent=2, ensure_ascii=False):
                raise SystemExit(f"{where}: format JSON with two spaces and one field per line")
            self.count += 1


if __name__ == "__main__":
    total = 0
    for path in sorted(Path("docs").rglob("index.html")):
        parser = Examples(path)
        parser.feed(path.read_text(encoding="utf-8"))
        parser.close()
        if parser.count == 0 and path == Path("docs/index.html"):
            raise SystemExit(f"{path}: no JSON file examples found")
        total += parser.count
    print(f"Checked {total} JSON examples")
