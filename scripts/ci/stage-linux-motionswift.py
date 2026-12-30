"""Stage the native npm payload, including license notices and FFmpeg sources."""
import base64
import hashlib
import os
from pathlib import Path
import subprocess
import sys

VERSION = "1.5.0"
# dist.integrity for @motionswift/cli-linux-{cpu} at this exact version.
SHA512 = {
    "arm64": "IaC7zSBoCyp8NrHyEvHHQhUF7SWvOZwAlbFrrPE/zhQHfQ3FFDLp0Qz3W21oNnvbft5V33cK5elBW6iPRcEV0Q==",
    "x64": "Wi8juJnuYc84srkEGOPuNRvBfwPfnU7n2pyU/fVOjd5bTRrdWjdNfPpxfwzhdHKsdsNCgZfg7AuHcGnUyiaCNA==",
}

arch, stage = sys.argv[1:]
cpu = {"amd64": "x64", "arm64": "arm64"}[arch]
package = f"cli-linux-{cpu}"
name = f"{package}-{VERSION}.tgz"
if "MOTIONSWIFT_ARCHIVES" in os.environ:
    archive = Path(os.environ["MOTIONSWIFT_ARCHIVES"]) / name
else:
    archive = Path(stage) / name
    subprocess.run(["curl", "-fsSL", "--retry", "3", "--proto", "=https",
                    f"https://registry.npmjs.org/@motionswift/{package}/-/{name}", "-o", archive], check=True)
if hashlib.sha512(archive.read_bytes()).digest() != base64.b64decode(SHA512[cpu]):
    sys.exit(f"Integrity check failed for {name}")
dest = Path(stage) / "MotionSwift"
dest.mkdir()
subprocess.run(["tar", "-xzf", archive, "--strip-components=1", "-C", dest], check=True)
for tool in ("motionswift", "helpers/ffmpeg", "helpers/ffprobe"):
    if not os.access(dest / "payload" / tool, os.X_OK):
        sys.exit(f"Missing executable {tool} in {name}")
