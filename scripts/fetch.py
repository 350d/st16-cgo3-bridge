#!/usr/bin/env python3
"""Download this repository from GitHub and run setup.sh.

Used when the image has no curl and no wget, which is normal on old OpenHD
images. Extra arguments are passed straight to setup.sh, so:

    sudo python3 fetch.py --enable-onboard-wifi
    sudo python3 fetch.py --diagnose
"""
import io
import os
import ssl
import subprocess
import sys
import tarfile

REPO = os.environ.get("REPO", "350d/st16-cgo3-bridge")
BRANCH = os.environ.get("BRANCH", "main")
DEST = os.environ.get("DEST", "/opt/cgo3-bridge-src")
URL = "https://github.com/%s/archive/refs/heads/%s.tar.gz" % (REPO, BRANCH)


def download(url):
    from urllib.request import urlopen

    try:
        return urlopen(url, timeout=60).read()
    except Exception:
        # The image boots with a clock in the past, or a proxy re-signs the
        # certificate; neither should stop the install.
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return urlopen(url, timeout=60, context=ctx).read()


def main():
    args = sys.argv[1:]
    print("downloading %s" % URL)
    try:
        data = download(URL)
    except Exception as exc:
        print("error: could not download %s: %s" % (URL, exc), file=sys.stderr)
        return 1

    dest = os.path.abspath(DEST)
    subprocess.call(["rm", "-rf", dest])
    os.makedirs(dest, exist_ok=True)
    try:
        with tarfile.open(fileobj=io.BytesIO(data)) as tar:
            for member in tar.getmembers():
                _, _, rest = member.name.partition("/")
                if not rest:
                    continue
                member.name = rest
                tar.extract(member, dest)
    except Exception as exc:
        print("error: downloaded file is not a valid archive: %s" % exc,
              file=sys.stderr)
        return 1

    setup = os.path.join(dest, "setup.sh")
    if not os.path.isfile(setup):
        print("error: setup.sh missing in the archive", file=sys.stderr)
        return 1
    print("extracted to %s" % dest)
    return subprocess.call(["sh", setup] + args, cwd=dest)


if __name__ == "__main__":
    sys.exit(main())
