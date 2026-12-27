#!/usr/bin/env python3
"""A service that mounts files from this repository carries a fingerprint of them as a label.

`docker compose up -d` recreates a container only when its definition changes, so without the
label a `git pull` that changes a mounted script leaves the old one running.

  scripts/config-revision.py          fail if a fingerprint is out of date
  scripts/config-revision.py --write  update them
"""
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
os.chdir(REPO)


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def fingerprints():
    """{service: fingerprint} for every service that mounts tracked files."""
    config = json.loads(run("docker", "compose", "--env-file", ".env.sample", "--profile", "*", "config", "--format", "json"))
    tracked = run("git", "ls-files").splitlines()
    found = {}
    for name, service in config["services"].items():
        sources = [os.path.relpath(v["source"]) for v in service.get("volumes", []) if v.get("type") == "bind"]
        files = sorted(f for f in tracked if any(f == s or f.startswith(s + "/") for s in sources))
        if files:
            digest = hashlib.sha256()
            for f in files:
                digest.update(f.encode() + b"\0" + Path(f).read_bytes() + b"\0")
            found[name] = digest.hexdigest()[:12]
    return found


def main():
    path = Path("docker-compose.yml")
    before = after = path.read_text()
    for service, print_ in fingerprints().items():
        block = re.search(rf"^  {re.escape(service)}:\n(?:(?:    .*)?\n)+", after, re.M)
        text = block[0]
        if "wesense.files:" in text:
            text = re.sub(r'wesense\.files: "[0-9a-f]*"', f'wesense.files: "{print_}"', text)
        else:
            text = re.sub(r"^(    container_name: .*\n)", rf'\1    labels:\n      wesense.files: "{print_}"\n', text, count=1, flags=re.M)
            if "wesense.files:" not in text:
                sys.exit(f"config-revision: {service} has no container_name to put its label after")
        after = after[:block.start()] + text + after[block.end():]
    if after == before:
        return
    if "--write" not in sys.argv:
        sys.exit("config-revision: mounted files have changed. Run: scripts/config-revision.py --write")
    path.write_text(after)


main()
