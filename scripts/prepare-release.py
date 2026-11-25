"""Build and verify Debrief release assets from one committed app tree."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
from email.utils import format_datetime
import gzip
import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import tarfile
import tempfile
import unicodedata
import urllib.request
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
ZIP_DATE = (2000, 1, 1, 0, 0, 0)
RENDERERS = ("diff", "markdown", "build-counts")
VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+")
PRIVATE_NAME = re.compile(r"(?:\.git|\.DS_Store|__MACOSX|LocalData|node_modules|\.env(?:\..*)?|\._.*)", re.I)
REPOSITORY = "https://github.com/gionatan7/debrief"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
FRAMEWORK = "Debrief.app/Contents/Frameworks/Sparkle.framework"
UPDATE_SETTINGS = {
    "SUFeedURL": REPOSITORY + "/releases/latest/download/appcast.xml",
    "SURequireSignedFeed": True,
    "SUVerifyUpdateBeforeExtraction": True,
    "SUSignedFeedFailureExpirationInterval": 0,
    "SUEnableAutomaticChecks": False,
    "SUAutomaticallyUpdate": False,
    "SUAllowsAutomaticUpdates": False,
    "SUEnableSystemProfiling": False,
}


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def checked_path(name: str, seen: set[str], *, root: str | None = None) -> PurePosixPath:
    path = PurePosixPath(name)
    key = unicodedata.normalize("NFC", name).casefold()
    if (not path.parts or name != path.as_posix() or path.is_absolute() or ".." in path.parts
            or "\\" in name or any(ord(char) < 32 or ord(char) == 127 for char in name)
            or any(PRIVATE_NAME.fullmatch(part) for part in path.parts)
            or key in seen or (root is not None and path.parts[0] != root)):
        raise ValueError("Unexpected, private, or duplicate archive path.")
    seen.add(key)
    return path


def extract_tar(source: Path, destination: Path, root: str | None = None) -> None:
    with tarfile.open(source, "r:*") as archive:
        members = archive.getmembers()
        seen: set[str] = set()
        for member in members:
            checked_path(member.name, seen, root=root)
            if not (member.isfile() or member.isdir()):
                raise ValueError("Source archive contains a link or special file.")
            if root and (member.uid or member.gid or member.uname or member.gname or member.mtime):
                raise ValueError("Source archive contains local ownership or timestamp metadata.")
        if not members:
            raise ValueError("Source archive is empty.")
        archive.extractall(destination, members, filter="data")


def get_sources(pins: dict, cache: Path) -> dict[str, Path]:
    cache.mkdir(parents=True, exist_ok=True)
    result = {}
    for name, pin in pins.items():
        digest, url = pin["sha256"], pin["url"]
        if not re.fullmatch(r"[0-9a-f]{64}", digest) or not re.fullmatch(
            r"https://(?:codeload\.github\.com/[^/]+/[^/]+/tar\.gz/[0-9a-f]{40}"
            r"|code\.haverbeke\.berlin/[^/]+/[^/]+/archive/[0-9a-f]{40}\.tar\.gz)", url
        ):
            raise ValueError(f"Invalid upstream source pin for {name}.")
        cached = cache / (digest + ".tar.gz")
        if not cached.exists():
            with tempfile.NamedTemporaryFile(dir=cache, prefix="download-") as temp:
                with urllib.request.urlopen(url, timeout=45) as response:
                    remaining = 40 * 1024 * 1024
                    while chunk := response.read(128 * 1024):
                        remaining -= len(chunk)
                        if remaining < 0:
                            raise ValueError(f"Upstream source exceeds the size limit for {name}.")
                        temp.write(chunk)
                temp.flush()
                if sha256(Path(temp.name)) != digest:
                    raise ValueError(f"Upstream source checksum mismatch for {name}.")
                # Publish the complete download at its content-addressed name.
                try:
                    os.link(temp.name, cached)
                except FileExistsError:
                    pass
        if sha256(cached) != digest:
            raise ValueError(f"Cached upstream source checksum mismatch for {name}.")
        result[name] = cached
    return result


def make_source_archive(work: Path, sources: dict[str, Path], archive: Path, prefix: str) -> None:
    with archive.open("xb") as target, gzip.GzipFile(
        filename="", mode="wb", fileobj=target, compresslevel=3, mtime=0
    ) as compressed:
        with tarfile.open(fileobj=compressed, mode="w|", format=tarfile.USTAR_FORMAT) as output:
            entries = [(f"{prefix}/{path.relative_to(work).as_posix()}", path)
                       for path in sorted(work.rglob("*")) if path.is_file()]
            entries.extend((f"{prefix}/vendor-source/{name}-{src.name}", src)
                           for name, src in sources.items())
            for name, source in entries:
                info = tarfile.TarInfo(name)
                info.size = source.stat().st_size
                info.mode = 0o755 if os.access(source, os.X_OK) else 0o644
                with source.open("rb") as stream:
                    output.addfile(info, stream)


def check_renderer_sources(project: Path, pins: dict, bundle: Path) -> None:
    used = set()
    for renderer in RENDERERS:
        data = json.loads((project / f"build/web-{renderer}.json").read_text())
        for output in data["outputs"].values():
            for source in output["inputs"]:
                if match := re.match(r"node_modules/((?:@[^/]+/)?[^/]+)/", source):
                    used.add(match[1])
    installed = {
        name: json.loads((project / "node_modules" / name / "package.json").read_text())["version"]
        for name in used
    }
    if installed != {name: pin["version"] for name, pin in pins.items()}:
        raise ValueError("Renderer packages differ from the pinned corresponding sources.")
    notices = (bundle / "Contents/Resources/ThirdPartyLicenses.txt").read_text()
    if any(f"{name} {version}\n\n" not in notices for name, version in installed.items()):
        raise ValueError("Third-party notices are missing a bundled renderer dependency.")
    if "typescript" in installed and "TypeScript third-party notices\n\n" not in notices:
        raise ValueError("The TypeScript third-party notices are missing.")


def make_app_zip(bundle: Path, target: Path) -> None:
    with zipfile.ZipFile(target, "x", compression=zipfile.ZIP_DEFLATED) as archive:
        for file in sorted(bundle.rglob("*")):
            mode = file.lstat().st_mode
            if stat.S_ISDIR(mode):
                continue
            name = file.relative_to(bundle.parent).as_posix()
            info = zipfile.ZipInfo(name, ZIP_DATE)
            info.compress_type = zipfile.ZIP_DEFLATED
            if stat.S_ISLNK(mode):
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                archive.writestr(info, os.readlink(file))
                continue
            if not stat.S_ISREG(mode):
                raise ValueError("Unexpected filesystem entry in the app bundle.")
            info.external_attr = (stat.S_IFREG | (0o755 if os.access(file, os.X_OK) else 0o644)) << 16
            with file.open("rb") as source, archive.open(info, "w") as destination:
                shutil.copyfileobj(source, destination)


def inspect_app_zip(source: Path, destination: Path, sparkle_links: dict[str, str]) -> Path:
    links = {PurePosixPath(FRAMEWORK) / name: target for name, target in sparkle_links.items()}
    found_links = set()
    with zipfile.ZipFile(source) as archive, source.open("rb") as raw:
        entries = archive.infolist()
        seen: set[str] = set()
        if not entries or archive.comment:
            raise ValueError("The app ZIP is empty or has an archive comment.")
        for entry in entries:
            path = checked_path(entry.filename, seen, root="Debrief.app")
            mode = entry.external_attr >> 16
            raw.seek(entry.header_offset)
            signature, *fields = struct.unpack("<4s5H3L2H", raw.read(30))
            _, flags, compression, time, date, crc, compressed_size, size, name_length, extra_length = fields
            local_name = raw.read(name_length)
            if (len(path.parts) < 2 or any(parent in links for parent in path.parents)
                    or entry.extra or entry.comment
                    or signature != b"PK\x03\x04" or extra_length or (time, date) != (0, (20 << 9) | (1 << 5) | 1)
                    or (flags, compression, crc, compressed_size, size)
                    != (entry.flag_bits, entry.compress_type, entry.CRC, entry.compress_size, entry.file_size)
                    or local_name.decode("utf8" if entry.flag_bits & 0x800 else "cp437") != entry.filename
                    or entry.date_time != ZIP_DATE or entry.flag_bits & 1):
                raise ValueError("The app ZIP contains unexpected entries or metadata.")
            if path in links:
                expected = links[path].encode()
                if mode != stat.S_IFLNK | 0o777 or entry.file_size != len(expected) or archive.read(entry) != expected:
                    raise ValueError("Invalid Sparkle framework symbolic link.")
                found_links.add(path)
                continue
            if mode not in (stat.S_IFREG | 0o644, stat.S_IFREG | 0o755):
                raise ValueError("Unexpected app ZIP entry type or permissions.")
            target = destination / path
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(entry) as stream, target.open("xb") as output:
                shutil.copyfileobj(stream, output)
            target.chmod(0o755 if mode & 0o111 else 0o644)
        if found_links != links.keys():
            raise ValueError("The app ZIP is missing Sparkle framework symbolic links.")
        for path, target in links.items():
            (destination / path).symlink_to(target)
        if any(not (destination / path).exists() for path in links):
            raise ValueError("The app ZIP contains a broken Sparkle framework link.")
    return destination / "Debrief.app"


def check_bundle(bundle: Path, project: Path, info: dict, bun: str) -> None:
    contents = bundle / "Contents"
    resources = contents / "Resources"
    actual = plistlib.loads((contents / "Info.plist").read_bytes())
    for key in ("CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion", "CFBundleIdentifier"):
        if actual[key] != info[key]:
            raise ValueError(f"App metadata mismatch for {key}.")
    for key, expected in UPDATE_SETTINGS.items():
        if actual[key] != info[key] or actual[key] != expected or type(actual[key]) is not type(expected):
            raise ValueError(f"Insecure or unexpected updater setting: {key}.")
    if not re.fullmatch(r"[A-Za-z0-9+/]{43}=", actual["SUPublicEDKey"]) or actual["SUPublicEDKey"] != info["SUPublicEDKey"]:
        raise ValueError("The app does not use the expected Sparkle verification key.")
    if (resources / "LICENSE").read_bytes() != (project / "LICENSE").read_bytes():
        raise ValueError("The packaged Debrief license is missing or incorrect.")
    if (resources / "Sparkle-LICENSE.txt").read_bytes() != (project / "Resources/Sparkle-LICENSE.txt").read_bytes():
        raise ValueError("The Sparkle license is missing or incorrect.")
    framework = contents / "Frameworks/Sparkle.framework"
    dependencies = run("otool", "-L", contents / "MacOS/Debrief", capture_output=True, text=True).stdout
    if "@rpath/Sparkle.framework/Versions/B/Sparkle" not in dependencies or not (framework / "Sparkle").is_file():
        raise ValueError("The app does not link to its embedded Sparkle framework.")
    renderers = resources / "Debrief_Debrief.bundle/Contents/Resources/Resources"
    if (renderers / "Cobalt2-LICENSE.txt").read_bytes() != (
        project / "Sources/Debrief/Resources/Cobalt2-LICENSE.txt"
    ).read_bytes():
        raise ValueError("The Cobalt2 license is missing or incorrect.")
    required = ["Assets.car", "ThirdPartyLicenses.txt", "Skills/debrief/SKILL.md",
                "Skills/debrief/references/review-contract.md", "Skills/debrief/references/evidence.md"]
    required.extend((renderers / f"{name}.js").relative_to(resources).as_posix() for name in RENDERERS)
    for name in required:
        if (resources / name).stat().st_size == 0:
            raise ValueError(f"Missing required bundle content: {name}.")
    run(bun, "scripts/check-public.ts", "--bundle", bundle, "--local-identities", cwd=project)
    for name in ("Debrief", "debrief-cli"):
        executable = contents / "MacOS" / name
        architecture = run("xcrun", "lipo", "-archs", executable, capture_output=True, text=True).stdout.strip()
        load_commands = run("xcrun", "vtool", "-show-build", executable, capture_output=True, text=True).stdout
        versions = re.findall(r"^\s*minos\s+(\d+(?:\.\d+)+)$", load_commands, re.M)
        if architecture != "arm64" or versions != [info["LSMinimumSystemVersion"]]:
            raise ValueError(f"Unexpected architecture or Mach-O minimum OS for {name}.")
    run("codesign", "--verify", "--strict", contents / "MacOS/debrief-cli")
    run("codesign", "--verify", "--deep", "--strict", bundle)


def sign_appcast(project: Path, bundle: Path, archive: Path, output: Path) -> None:
    info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    if not re.fullmatch(r"[1-9][0-9]*", build):
        raise ValueError("Sparkle requires a monotonically increasing app build number.")
    tools = project / "build/swift/artifacts/sparkle/Sparkle/bin"
    account = ("--account", info["CFBundleIdentifier"])
    public_key = run(tools / "generate_keys", *account, "-p", capture_output=True, text=True).stdout.strip()
    if public_key != info["SUPublicEDKey"]:
        raise ValueError("The Debrief Keychain signing key does not match the archived app.")
    signer = (tools / "sign_update", *account)
    signature = run(*signer, "-p", archive, capture_output=True, text=True).stdout.strip()
    if not re.fullmatch(r"[A-Za-z0-9+/]{86}==", signature):
        raise ValueError("Sparkle did not produce an EdDSA archive signature.")
    run(*signer, "--verify", archive, signature, capture_output=True)
    ET.register_namespace("sparkle", SPARKLE_NS)
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Debrief updates"
    ET.SubElement(channel, "link").text = REPOSITORY + "/releases"
    item = ET.SubElement(channel, "item")
    release_url = REPOSITORY + f"/releases/tag/v{version}"
    for key, value in (
        ("title", f"Debrief {version}"),
        ("pubDate", format_datetime(datetime.now(timezone.utc), usegmt=True)),
        ("link", release_url),
        ("description", f'<a href="{release_url}">Read the release notes</a>.'),
        ("{" + SPARKLE_NS + "}version", build),
        ("{" + SPARKLE_NS + "}shortVersionString", version),
        ("{" + SPARKLE_NS + "}minimumSystemVersion", info["LSMinimumSystemVersion"]),
        ("{" + SPARKLE_NS + "}hardwareRequirements", "arm64"),
    ):
        ET.SubElement(item, key).text = value
    ET.SubElement(item, "enclosure", {
        "url": REPOSITORY + f"/releases/download/v{version}/{archive.name}",
        "type": "application/octet-stream",
        "length": str(archive.stat().st_size),
        "{" + SPARKLE_NS + "}edSignature": signature,
        "{" + SPARKLE_NS + "}os": "macos",
    })
    with output.open("xb") as file:
        ET.ElementTree(rss).write(file, encoding="utf-8", xml_declaration=True)
    run(*signer, output, capture_output=True)
    run(*signer, "--verify", output, capture_output=True)


def prepare(ref: str) -> None:
    commit = run("git", "rev-parse", "--verify", "--end-of-options", ref + "^{commit}",
                 cwd=ROOT, capture_output=True, text=True).stdout.strip()
    info = plistlib.loads(run("git", "show", commit + ":Resources/Info.plist",
                              cwd=ROOT, capture_output=True).stdout)
    version = info["CFBundleShortVersionString"]
    if not VERSION.fullmatch(version) or (ref.startswith("v") and ref != "v" + version):
        raise ValueError("The selected ref and release version do not match.")
    output = ROOT / "build/release-candidate"
    output.mkdir(parents=True, exist_ok=True)
    final = output / ("v" + version)
    lock = output / ("v" + version + ".lock")
    lock.mkdir()
    try:
        if final.exists() or final.is_symlink():
            raise ValueError("A candidate for this version already exists.")
        with tempfile.TemporaryDirectory(dir=output, prefix="staging-") as temporary:
            stage = Path(temporary)
            snapshot = stage / "snapshot"
            snapshot.mkdir()
            export = stage / "commit.tar"
            run("git", "archive", "--output", export, commit, cwd=ROOT)
            extract_tar(export, snapshot)
            bun = shutil.which(os.environ.get("BUN_BIN", "bun"))
            if bun is None:
                raise ValueError("Bun was not found.")
            run(bun, "scripts/check-public.ts", "--source", snapshot, "--local-identities", cwd=snapshot)
            pins = json.loads((snapshot / "scripts/release-sources.json").read_text())
            sparkle = json.loads((snapshot / "scripts/sparkle.json").read_text())
            resolved = json.loads((snapshot / "Package.resolved").read_text())["pins"]
            source_pin = sparkle["source"]
            if len(resolved) != 1 or resolved[0]["identity"] != "sparkle" or (
                resolved[0]["state"] != {"version": sparkle["version"], "revision": source_pin["url"].rsplit("/", 1)[1]}
            ):
                raise ValueError("Sparkle's SwiftPM pin and corresponding source differ.")
            cache = Path(os.environ.get("DEBRIEF_SOURCE_CACHE_DIR", output / "source-cache")).resolve()
            sources = get_sources({**pins, f'Sparkle-{sparkle["version"]}': source_pin}, cache)
            files = stage / "assets"
            files.mkdir()
            prefix = f"Debrief-{version}-source"
            source_archive = files / f"{prefix}.tar.gz"
            make_source_archive(snapshot, sources, source_archive, prefix)

            extract_tar(source_archive, stage, prefix)
            project = stage / prefix
            env = {**os.environ, "BUN_BIN": bun, "DEBRIEF_BUN_CACHE_DIR": os.environ.get(
                "DEBRIEF_BUN_CACHE_DIR", str(ROOT / "build/bun-cache")
            )}
            run("bash", "scripts/build.sh", "package", cwd=project, env=env)
            bundle = project / "build/Debrief.app"
            check_renderer_sources(project, pins, bundle)
            run(bun, "scripts/check-public.ts", "--bundle", bundle, "--local-identities", cwd=project)
            app_archive = files / f"Debrief-{version}-macos-arm64.zip"
            make_app_zip(bundle, app_archive)
            extracted = inspect_app_zip(app_archive, stage / "extracted", sparkle["links"])
            check_bundle(extracted, project, info, bun)
            sign_appcast(project, extracted, app_archive, files / "appcast.xml")

            for archive in (app_archive, source_archive):
                checksum = archive.with_name(archive.name + ".sha256")
                checksum.write_text(f"{sha256(archive)}  {archive.name}\n")
                run("shasum", "-a", "256", "-c", checksum.name, cwd=files)
            files.rename(final)
    finally:
        lock.rmdir()
    print(f"Prepared v{version} from {commit}: {final.relative_to(ROOT)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ref", help="Committed Git ref to package (normally the matching release tag)")
    args = parser.parse_args()
    try:
        prepare(args.ref)
    except (OSError, KeyError, ValueError, struct.error, subprocess.CalledProcessError,
            tarfile.TarError, zipfile.BadZipFile) as error:
        parser.exit(1, f"Release preparation failed: {error}\n")
