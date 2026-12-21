#!/usr/bin/env python3
"""Customer update packages: release history, package builder and feed.

A customer release is one API version plus one UI version, published together
as a single signed file, clustereye-api<API>-ui<UI>.ceupdate, that an operator
carries to a closed network and hands to upgrade.sh. updates/releases.json is
the newest-first history of those releases.

Steps, run in this order by the publish and deploy workflows:

  add-release  record a release (both components must be mirrored already) and
               copy its scripts (upgrade.sh, UPGRADE.md, lib/, templates/) from
               deploy/standalone to updates/scripts/. Commit both together
  build        write the unpacked package to <out>/.stage/ (manifest.json,
               SHA256SUMS, payloads, and the scripts in updates/scripts/, never
               those in deploy/standalone, so a published package cannot change
               when deploy/standalone changes later)
  (the workflow then gpg detach-signs <out>/.stage/manifest.json into
   manifest.json.asc)
  pack         tar the signed stage into the .ceupdate and write <out>/latest.json

manifest.json is read by bash with grep, so every scalar sits on its own
top-level line; release notes are one JSON string, so a newline in a note is
escaped and cannot fake such a line.

Usage:
  ce_update.py add-release --api X --ui Y --rollback-floor Z --notes "a | b"
                             [--date YYYY-MM-DD] [--check-only]
  ce_update.py build --out updates/
  ce_update.py pack  --out updates/

All paths are relative to the current directory. With an empty history, build
and pack do nothing.
"""
import argparse
import datetime
import gzip
import hashlib
import json
import os
import re
import shutil
import sys
import tarfile

HISTORY = "updates/releases.json"
DOWNLOADS = "downloads"
STANDALONE = "deploy/standalone"
SCRIPTS = "updates/scripts"   # those of the newest release
FEED_BASE = "https://archive.clustereye.com/updates/"
VER = re.compile(r"^\d+\.\d+\.\d+$")
DATE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
SCRIPT_PATHS = ("upgrade.sh", "UPGRADE.md", "lib", "templates")
UNSIGNED = ("manifest.json", "manifest.json.asc", "SHA256SUMS")


def die(msg):
    sys.exit("ce_update: " + msg)


def vkey(version):
    return tuple(int(p) for p in version.split("."))


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def read_history():
    try:
        with open(HISTORY) as f:
            return json.load(f)
    except FileNotFoundError:
        return []


def api_dir(version):
    return "%s/api/v%s" % (DOWNLOADS, version)


def ui_dir(version):
    return "%s/ui/v%s" % (DOWNLOADS, version)


def sidecar_sum(path):
    """First field of a .sha256 sidecar, or die if missing or malformed."""
    try:
        with open(path) as f:
            field = f.read().split()[0]
    except (FileNotFoundError, IndexError):
        die("missing or empty checksum file " + path)
    if not re.fullmatch(r"[0-9a-f]{64}", field):
        die("malformed checksum in " + path)
    return field


def check_mirrored(api, ui):
    needed = [api_dir(api) + "/clustereye-api.gz", api_dir(api) + "/clustereye-api.gz.sha256",
              api_dir(api) + "/clustereye-api.sha256",
              ui_dir(ui) + "/clustereye.tar.gz", ui_dir(ui) + "/clustereye.tar.gz.sha256"]
    for p in needed:
        if not os.path.isfile(p):
            die("not mirrored yet: " + p)


def script_files(root):
    """The files of SCRIPT_PATHS under <root>, or die when a part is missing."""
    found = []
    for p in SCRIPT_PATHS:
        top = os.path.join(root, p)
        files = [p] if os.path.isfile(top) else [os.path.join(p, n) for n in list_tree(top)]
        if not files:
            die("%s is missing" % top)
        found += files
    for name in found:
        # Also a link to a folder on the way, which list_tree lists as a folder.
        path = os.path.join(root, name)
        if os.path.realpath(path) != os.path.join(os.path.realpath(root), name):
            die("%s is a link" % path)
    return found


def copy_scripts(src, dst):
    for name in script_files(src):
        target = os.path.join(dst, name)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copyfile(os.path.join(src, name), target)


def cmd_add_release(a):
    for name, v in (("--api", a.api), ("--ui", a.ui), ("--rollback-floor", a.rollback_floor)):
        if not VER.match(v):
            die("%s must look like 1.6.82 (no leading v), got %r" % (name, v))
    if vkey(a.rollback_floor) > vkey(a.api):
        die("rollback floor %s is above api %s" % (a.rollback_floor, a.api))
    date = a.date or datetime.date.today().isoformat()
    try:
        if not DATE.match(date):
            raise ValueError(date)
        datetime.date.fromisoformat(date)
    except ValueError:
        die("--date must be a real date as YYYY-MM-DD, got %r" % date)
    check_mirrored(a.api, a.ui)
    history = read_history()
    if history:
        top = history[0]
        old_api, old_ui = vkey(top["api_version"]), vkey(top["ui_version"])
        new_api, new_ui = vkey(a.api), vkey(a.ui)
        if new_api < old_api or new_ui < old_ui:
            die("a component is older than the newest release (%s / %s)"
                % (top["api_version"], top["ui_version"]))
        if new_api == old_api and new_ui == old_ui:
            die("this pair is already the newest release")
    notes = [n.strip() for n in a.notes.split("|") if n.strip()]
    script_files(STANDALONE)
    if a.check_only:
        return
    shutil.rmtree(SCRIPTS, ignore_errors=True)
    copy_scripts(STANDALONE, SCRIPTS)
    history.insert(0, {"api_version": a.api, "ui_version": a.ui, "date": date,
                       "rollback_floor_api": a.rollback_floor, "notes": notes})
    os.makedirs(os.path.dirname(HISTORY), exist_ok=True)
    with open(HISTORY, "w") as f:
        json.dump(history, f, indent=2)
        f.write("\n")


def copy_checked(src, dst, expected):
    if sha256_file(src) != expected:
        die("%s does not match its checksum" % src)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copyfile(src, dst)


def check_binary_sum(gz_path, expected):
    h = hashlib.sha256()
    with gzip.open(gz_path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    if h.hexdigest() != expected:
        die("%s does not decompress to the checksummed binary" % gz_path)


def list_tree(root):
    out = []
    for dirpath, _, files in os.walk(root):
        for name in files:
            out.append(os.path.relpath(os.path.join(dirpath, name), root))
    return sorted(out)


def cmd_build(a):
    history = read_history()
    if not history:
        return
    rel = history[0]
    api, ui = rel["api_version"], rel["ui_version"]
    check_mirrored(api, ui)
    stage = os.path.join(a.out, ".stage")
    shutil.rmtree(stage, ignore_errors=True)
    os.makedirs(stage)

    gz = api_dir(api) + "/clustereye-api.gz"
    copy_checked(gz, stage + "/api/clustereye-api.gz", sidecar_sum(gz + ".sha256"))
    check_binary_sum(gz, sidecar_sum(api_dir(api) + "/clustereye-api.sha256"))
    tgz = ui_dir(ui) + "/clustereye.tar.gz"
    copy_checked(tgz, stage + "/ui/clustereye.tar.gz", sidecar_sum(tgz + ".sha256"))

    copy_scripts(SCRIPTS, stage)

    sums = [(sha256_file(os.path.join(stage, n)), n)
            for n in list_tree(stage) if n not in UNSIGNED]
    with open(stage + "/SHA256SUMS", "w") as f:
        for digest, name in sums:
            f.write("%s  %s\n" % (digest, name))
    manifest = {
        "format": 1,
        "api_version": api,
        "ui_version": ui,
        "rollback_floor_api": rel["rollback_floor_api"],
        "date": rel["date"],
        "notes": " | ".join(rel["notes"]),
        "files_sha256": sha256_file(stage + "/SHA256SUMS"),
    }
    with open(stage + "/manifest.json", "w") as f:
        json.dump(manifest, f, indent=2)
        f.write("\n")


def cmd_pack(a):
    history = read_history()
    if not history:
        return
    rel = history[0]
    stage = os.path.join(a.out, ".stage")
    for need in ("manifest.json", "manifest.json.asc", "SHA256SUMS"):
        if not os.path.isfile(os.path.join(stage, need)):
            die("%s missing from %s (run build, then sign)" % (need, stage))
    if os.path.getsize(os.path.join(stage, "manifest.json.asc")) == 0:
        die("manifest.json.asc is empty")
    with open(os.path.join(stage, "manifest.json")) as f:
        m = json.load(f)
    if (m["api_version"], m["ui_version"]) != (rel["api_version"], rel["ui_version"]):
        die("staged manifest is not the newest release; run build again")

    name = "clustereye-api%s-ui%s.ceupdate" % (m["api_version"], m["ui_version"])
    path = os.path.join(a.out, name)
    mtime = int(datetime.datetime.strptime(rel["date"], "%Y-%m-%d")
                .replace(tzinfo=datetime.timezone.utc).timestamp())
    tmp = path + ".part"
    with tarfile.open(tmp, "w", format=tarfile.PAX_FORMAT) as tar:
        for member in list_tree(stage):
            full = os.path.join(stage, member)
            info = tarfile.TarInfo(member)
            info.size = os.path.getsize(full)
            info.mtime = mtime
            info.uid = info.gid = 0
            info.uname = info.gname = "root"
            info.mode = 0o755 if member == "upgrade.sh" else 0o644
            with open(full, "rb") as fh:
                tar.addfile(info, fh)
    os.replace(tmp, path)
    feed = {"format": 1,
            "package": {"url": FEED_BASE + name, "size": os.path.getsize(path),
                        "sha256": sha256_file(path),
                        "api_version": m["api_version"], "ui_version": m["ui_version"]},
            "releases": history}
    with open(os.path.join(a.out, "latest.json"), "w") as f:
        json.dump(feed, f, indent=2)
        f.write("\n")


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("add-release")
    s.add_argument("--api", required=True)
    s.add_argument("--ui", required=True)
    s.add_argument("--rollback-floor", required=True)
    s.add_argument("--notes", required=True)
    s.add_argument("--date")
    s.add_argument("--check-only", action="store_true",
                   help="run every check, write nothing")
    s.set_defaults(fn=cmd_add_release)
    for name, fn in (("build", cmd_build), ("pack", cmd_pack)):
        s = sub.add_parser(name)
        s.add_argument("--out", required=True)
        s.set_defaults(fn=fn)
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
