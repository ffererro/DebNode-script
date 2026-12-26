#!/usr/bin/env python3
"""Set this fork's GitHub owner/repository/ref in the shell scripts."""
from pathlib import Path
import argparse
import re

parser = argparse.ArgumentParser()
parser.add_argument("--owner", required=True, help="GitHub username or organization")
parser.add_argument("--repo", required=True, help="repository name")
parser.add_argument("--branch", default="main", help="branch or immutable tag (default: main)")
args = parser.parse_args()
for label, value in [("owner", args.owner), ("repo", args.repo), ("branch", args.branch)]:
    if not re.fullmatch(r"[A-Za-z0-9._-]+", value):
        parser.error(f"invalid {label}: {value!r}")
root = Path(__file__).resolve().parents[1]
files = [root/"m.sh", root/"stage/install.sh", root/"stage/update.sh",
         root/"stage/waf.sh", root/"stage/mask.sh", root/"stage/cascade.sh",
         root/"lib/firewall.sh"]
replacements = {"__GITHUB_OWNER__": args.owner, "__GITHUB_REPO__": args.repo,
                "__GITHUB_REF__": args.branch}
remaining = []
for path in files:
    text = path.read_text(encoding="utf-8")
    for key, value in replacements.items():
        text = text.replace(key, value)
    path.write_text(text, encoding="utf-8")
    print(path.relative_to(root))
for path in files:
    content=path.read_text(encoding="utf-8")
    remaining.extend(key for key in replacements if key in content)
if remaining:
    raise SystemExit("some placeholders remain: " + ", ".join(sorted(set(remaining))))
