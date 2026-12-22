#!/usr/bin/env python3

from pathlib import Path
import re
import sys


PACKAGE_TABLE = re.compile(r"\s*\[package\]\s*(?:#.*)?$")
TABLE = re.compile(r"\s*\[")
VERSION = re.compile(r'\s*version\s*=\s*"([^"]+)"\s*(?:#.*)?$')


def package_version(manifest_path: Path) -> str:
	in_package_table = False
	versions = []
	for line in manifest_path.read_text().splitlines():
		if PACKAGE_TABLE.fullmatch(line):
			in_package_table = True
			continue
		if TABLE.match(line):
			in_package_table = False
			continue
		if in_package_table and (match := VERSION.fullmatch(line)):
			versions.append(match.group(1))
	if len(versions) != 1:
		raise SystemExit(f"expected one package version in {manifest_path}, found {len(versions)}")
	return versions[0]


def main() -> None:
	if len(sys.argv) != 2:
		raise SystemExit(f"usage: {sys.argv[0]} RELEASE_TAG")

	manifest_path = Path(__file__).parent.parent / "Cargo.toml"
	actual = package_version(manifest_path)
	expected = sys.argv[1]
	if actual != expected:
		raise SystemExit(
			f"release tag {expected} does not match package version {actual}"
		)


if __name__ == "__main__":
	main()
