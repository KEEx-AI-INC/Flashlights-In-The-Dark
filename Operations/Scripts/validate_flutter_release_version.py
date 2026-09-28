#!/usr/bin/env python3
"""Read-only archive guard: versioning is an explicit release operation."""
import argparse
import re
from pathlib import Path


def validate(pubspec: str, config: str) -> str:
    match = re.search(r"^version:\s*([\d.]+)\+(\d+)\s*$", pubspec, re.MULTILINE)
    if not match:
        raise ValueError("pubspec requires an explicit version+build")
    settings = dict(re.findall(r"^(FLUTTER_BUILD_NAME|FLUTTER_BUILD_NUMBER)=(.+)$", config, re.MULTILINE))
    if settings.get("FLUTTER_BUILD_NAME") != match[1] or settings.get("FLUTTER_BUILD_NUMBER") != match[2]:
        raise ValueError("Generated iOS version differs from pubspec; regenerate Flutter build settings before archiving")
    return match[0].strip()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pubspec", type=Path, required=True)
    parser.add_argument("--generated-xcconfig", type=Path, required=True)
    args = parser.parse_args()
    print(validate(args.pubspec.read_text(), args.generated_xcconfig.read_text()))
