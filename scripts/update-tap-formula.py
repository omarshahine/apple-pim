#!/usr/bin/env python3
"""Update exactly the top-level source URL/checksum pair, preserving nested stanzas."""
import re
import sys
from pathlib import Path


def update(text, url, checksum, version):
    if not re.fullmatch(r"[0-9a-f]{64}", checksum):
        raise ValueError("invalid checksum")
    pair = re.compile(r'^  url "([^"\n]+)"\n  sha256 "([0-9a-f]{64})"$', re.M)
    matches = list(pair.finditer(text))
    if len(matches) != 1:
        raise ValueError("expected exactly one formula-level source URL/checksum pair")
    current = re.search(r"apple-pim-clis-(\d+\.\d+\.\d+)-universal", matches[0][1])
    candidate = tuple(map(int, version.split(".")))
    if len(candidate) != 3:
        raise ValueError("invalid version")
    if current and tuple(map(int, current[1].split("."))) > candidate:
        return text  # A concurrent newer release already won.
    result = pair.sub(lambda _: f'  url "{url}"\n  sha256 "{checksum}"', text)
    verified = pair.search(result)
    if not verified or verified[1] != url or verified[2] != checksum:
        raise ValueError("source pair verification failed")
    return result


if __name__ == "__main__":
    path, url, checksum, version = sys.argv[1:]
    formula = Path(path)
    formula.write_text(update(formula.read_text(), url, checksum, version))
