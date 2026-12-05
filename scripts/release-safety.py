#!/usr/bin/env python3
"""Select upgrade predecessors and publish monotonically increasing tap versions."""
import argparse
import json
import re
import subprocess
from pathlib import Path


def version(value):
    match = re.fullmatch(r"v?([0-9]+)\.([0-9]+)\.([0-9]+)", value)
    if not match:
        raise ValueError(f"Invalid stable version: {value}")
    return tuple(map(int, match.groups()))


def run(*args, cwd=None):
    return subprocess.check_output(args, cwd=cwd, text=True)


def previous_release(repository, candidate):
    target = version(candidate)
    eligible = []
    page = 1
    while True:
        releases = json.loads(run("gh", "api", f"repos/{repository}/releases?per_page=100&page={page}"))
        for release in releases:
            tag = release["tag_name"]
            if release["draft"] or release["prerelease"] or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
                continue
            if version(tag) < target:
                eligible.append(tag)
        if len(releases) < 100:
            return max(eligible, key=version) if eligible else ""
        page += 1


def push_cask(tap, candidate_path, candidate, attempts=3):
    payload = Path(candidate_path).read_text()
    for _ in range(attempts):
        run("git", "fetch", "origin", "main", cwd=tap)
        try:
            current = run("git", "show", "origin/main:Casks/spotmoji.rb", cwd=tap)
        except subprocess.CalledProcessError as error:
            raise RuntimeError("Cannot read Casks/spotmoji.rb on origin/main; verify the tap contains the cask") from error
        match = re.search(r"^\s*version \"([^\"]+)\"", current, re.MULTILINE)
        if not match:
            raise ValueError("Cannot determine current cask version")
        current_version = match.group(1)
        if version(candidate) < version(current_version):
            print(f"Skipping cask {candidate}: tap already contains newer version {current_version}")
            return False
        if payload == current:
            return False
        run("git", "switch", "--detach", "origin/main", cwd=tap)
        Path(tap, "Casks/spotmoji.rb").write_text(payload)
        run("git", "add", "--", "Casks/spotmoji.rb", cwd=tap)
        run("git", "commit", "-m", f"spotmoji {candidate}", cwd=tap)
        try:
            run("git", "push", "origin", "HEAD:main", cwd=tap)
            return True
        except subprocess.CalledProcessError:
            # A competing publisher may have advanced main. Fetch and compare again.
            continue
    raise RuntimeError("Tap push failed after bounded retries")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    previous = commands.add_parser("previous")
    previous.add_argument("repository")
    previous.add_argument("candidate")
    push = commands.add_parser("push-cask")
    push.add_argument("tap")
    push.add_argument("candidate_path")
    push.add_argument("candidate")
    args = parser.parse_args()
    if args.command == "previous":
        print(previous_release(args.repository, args.candidate))
    else:
        push_cask(args.tap, args.candidate_path, args.candidate)
