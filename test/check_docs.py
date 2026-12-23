#!/usr/bin/env python3
"""Check command inventories and v2 safety classifications in the docs."""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SAFETY = re.compile(
    r"^\*\*Safety:\*\* (?:Read-only|Sensitive|Potentially disruptive|Destructive)"
    r"(?=$|[\s/(,])",
    re.MULTILINE,
)
HEADING = re.compile(r"^## `dalmatian ([^`]+)`(.*)$", re.MULTILINE)
NEXT_SECTION = re.compile(r"^## (?!#)", re.MULTILINE)


def prose(text):
    lines = []
    fence = None
    for line in text.splitlines(keepends=True):
        marker = re.match(r"^ {0,3}(`{3,}|~{3,})", line)
        if marker:
            token = marker.group(1)
            if fence is None:
                fence = token
            elif token[0] == fence[0] and len(token) >= len(fence):
                fence = None
            lines.append("\n")
        else:
            lines.append(line if fence is None else "\n")
    return "".join(lines)


def commands(root, version):
    for path in sorted((root / "bin").glob(f"*/{version}/*")):
        family = path.parent.parent.name
        if family in {"custom", "tmp"} or path.name.startswith("."):
            continue
        if path.is_file() or path.is_symlink():
            yield family, path


def family_entries(text, family):
    if family == "configure-commands":
        pattern = r"^- \*\*Top-level:\*\* (.*)$"
    else:
        pattern = rf"^- \*\*`{re.escape(family)}`:\*\* (.*)$"
    match = re.search(pattern, text, re.MULTILINE)
    return set(re.findall(r"`([^`]+)`", match.group(1))) if match else set()


def index_entries(text, family):
    if family == "configure-commands":
        pattern = r"^- \*\*\[Top-level configure commands\]\([^)]+\)\*\* .*$"
    else:
        pattern = rf"^- \*\*\[`dalmatian {re.escape(family)}`\]\([^)]+\)\*\* .*$"
    match = re.search(pattern, text, re.MULTILINE)
    if not match:
        return set()
    return set(re.findall(r"`([^`]+)`", match.group(0).split("**", 2)[-1]))


def check(root):
    errors = []
    index = prose((root / "docs/usage.md").read_text())
    legacy = prose((root / "docs/usage-v1-legacy.md").read_text())
    sections = {}

    for doc in sorted((root / "docs/usage").glob("*.md")):
        text = prose(doc.read_text())
        headings = list(HEADING.finditer(text))
        for heading in headings:
            next_section = NEXT_SECTION.search(text, heading.end())
            end = next_section.start() if next_section else len(text)
            command = heading.group(1)
            sections[(doc.name, command)] = heading.group(2)
            if not SAFETY.search(text[heading.end():end]):
                errors.append(f"{doc}: dalmatian {command} has no valid safety classification")

    for family, path in commands(root, "v2"):
        command = path.name
        if command not in index_entries(index, family):
            errors.append(f"docs/usage.md: missing {family} {command} in family index")
        doc = "configure.md" if family == "configure-commands" else f"{family}.md"
        prefix = "" if family == "configure-commands" else f"{family} "
        name = f"{prefix}{command}"
        if (doc, name) in sections:
            continue
        if path.is_symlink():
            target = f"{prefix}{path.resolve().name}"
            suffix = sections.get((doc, target), "")
            if f"`dalmatian {name}`" in suffix:
                continue
        errors.append(f"docs/usage/{doc}: missing section for dalmatian {name}")

    for family, path in commands(root, "v1"):
        if path.name not in family_entries(legacy, family):
            errors.append(f"docs/usage-v1-legacy.md: missing {family} {path.name} in family list")

    return errors


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT
    errors = check(root)
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print("Documentation contracts passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
