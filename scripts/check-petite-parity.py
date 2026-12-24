"""Compare declared Petite commands with client source references, without network access."""
import argparse
from pathlib import Path
import re
import sys

def known_actions(server):
    text = (server / "core/src/suite/commands.rs").read_text(encoding="utf-8")
    block = text.split("const ACTIONS:", 1)[1].split("];", 1)[0]
    names = re.findall(r'"([^"]+)"', block)
    if not names or len(names) != len(set(names)):
        raise ValueError("Missing or duplicated suite actions")
    return names

def literals(files):
    names = set()
    for source in files:
        text = source.read_text(encoding="utf-8")
        names.update(re.findall(r"""["']([a-z_]+\.[a-z_]+)["']""", text))
    return names

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", required=True, type=Path)
    parser.add_argument("--suite", type=Path, default=Path(__file__).resolve().parents[2])
    args = parser.parse_args()
    ios = Path(__file__).resolve().parents[1]
    actions = known_actions(args.server)
    clients = {
        "Qt desktop": literals([args.suite / "src/desktop/src/suite_commands.cpp"]),
        "Web": literals((args.suite / "src/web/src").glob("petite*.ts")),
        "iOS UI": literals((ios / "App").glob("Petite*.swift")),
        "iOS Core": literals((ios / "Core").glob("Petite*.swift")),
        "iOS tests": literals([ios / "Tests/PetiteCommands.swift"]),
    }
    print("Petite action references (static only)")
    print("action", *clients.keys(), sep="\t")
    for name in actions:
        print(name, *["yes" if name in values else "MISSING" for values in clients.values()],sep="\t")
    failed = False
    for label, names in clients.items():
        missing = set(actions) - names
        print(f"{label}: {len(actions) - len(missing)}/{len(actions)}")
        failed |= bool(missing)
    return int(failed)

if __name__ == "__main__":
    sys.exit(main())
