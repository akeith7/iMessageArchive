"""Encrypted sparse disk image handling (macOS hdiutil)."""
import contextlib
import getpass
import plistlib
import subprocess
from pathlib import Path


def is_image(path):
    return Path(path).suffix in (".sparsebundle", ".sparseimage", ".dmg")


def _passphrase(confirm=False):
    p = getpass.getpass("Archive passphrase: ")
    if confirm and getpass.getpass("Repeat passphrase: ") != p:
        raise SystemExit("Passphrases did not match.")
    if not p:
        raise SystemExit("A passphrase is required.")
    return p


def create(path, size="2t", passphrase=None):
    """Create an AES-256 encrypted APFS sparse bundle. It only uses the space it needs."""
    path = Path(path)
    if path.exists():
        raise SystemExit(f"{path} already exists.")
    passphrase = passphrase or _passphrase(confirm=True)
    subprocess.run(
        ["hdiutil", "create", "-type", "SPARSEBUNDLE", "-fs", "APFS", "-size", size,
         "-encryption", "AES-256", "-stdinpass", "-volname", "iMessageArchive", str(path)],
        input=passphrase.encode(), check=True)


@contextlib.contextmanager
def mounted(path, passphrase=None):
    """Mount the image, yield the mount point, and detach afterwards."""
    passphrase = passphrase or _passphrase()
    out = subprocess.run(
        ["hdiutil", "attach", "-stdinpass", "-nobrowse", "-plist", str(path)],
        input=passphrase.encode(), check=True, capture_output=True).stdout
    points = [e["mount-point"] for e in plistlib.loads(out)["system-entities"] if "mount-point" in e]
    if not points:
        raise SystemExit("The image attached but no volume was mounted.")
    try:
        yield Path(points[0])
    finally:
        subprocess.run(["hdiutil", "detach", points[0]], check=False)


@contextlib.contextmanager
def open_archive(path, passphrase=None):
    """Yield the archive root for either an encrypted image or a plain folder."""
    if is_image(path):
        with mounted(path, passphrase) as root:
            yield root
    else:
        Path(path).mkdir(parents=True, exist_ok=True)
        yield Path(path)
