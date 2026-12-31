"""Run Xcode with temporary approval for SwiftTerm's build-info generator."""

import json
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


# SwiftTerm 1.99.8 via RxAgentSDK. Review the plugin and generator before
# updating this fingerprint. Never implicitly trust a new Package.resolved pin.
PLUGIN = {
    "packageIdentity": "swiftterm",
    "targetName": "SwiftTermBuildInfoPlugin",
    "fingerprint": "4f6daccd1c63da27deac354d112472d3299627a1",
}


def replace_file(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        temp.write(data)
    Path(temp.name).replace(path)


def main():
    command = ["xcodebuild", *sys.argv[1:]]
    path = Path.home() / "Library/org.swift.swiftpm/security/plugins.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    original = path.read_bytes() if path.exists() else None
    plugins = json.loads(original) if original is not None else []
    if not isinstance(plugins, list):
        sys.exit(f"Unexpected SwiftPM plugin approval format in {path}")
    if PLUGIN in plugins:
        return subprocess.call(command)

    approved = json.dumps([*plugins, PLUGIN]).encode()
    try:
        replace_file(path, approved)
        return subprocess.call(command)
    finally:
        # Preserve unrelated changes made during the build on a shared runner.
        if path.exists() and path.read_bytes() == approved:
            if original is None:
                path.unlink()
            else:
                replace_file(path, original)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda sig, frame: sys.exit(128 + sig))
    sys.exit(main())
