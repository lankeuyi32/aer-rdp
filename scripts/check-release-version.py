import re
import subprocess
import sys
from pathlib import Path


def git(*args):
    return subprocess.check_output(["git", *args], text=True, encoding="utf-8").strip()


def version(manifest):
    match = re.search(r"^version:\s*(\d+\.\d+\.\d+)\+([1-9]\d*)\s*$", manifest, re.M)
    if not match:
        raise SystemExit("Expected version: X.Y.Z+BUILD in pubspec.yaml")
    return match[1], int(match[2])


def check(tag):
    current, build = version(Path("pubspec.yaml").read_text(encoding="utf-8"))
    if tag != f"v{current}":
        raise SystemExit(f"Expected tag v{current}, got {tag}")
    for previous in git("tag", "--list", "v*").splitlines():
        if previous == tag or not re.fullmatch(r"v\d+\.\d+\.\d+", previous):
            continue
        _, old_build = version(git("show", f"refs/tags/{previous}:pubspec.yaml"))
        if build <= old_build:
            raise SystemExit(f"Build {build} must exceed {old_build} from {previous}")


if __name__ == "__main__":
    check(sys.argv[1])
