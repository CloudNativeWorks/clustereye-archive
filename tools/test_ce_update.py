import gzip
import hashlib
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest

TOOL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ce_update.py")


def sha(data):
    return hashlib.sha256(data).hexdigest()


class Env(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.cwd = self._tmp.name
        self.write("updates/releases.json", "[]")
        for rel, body in {
            "deploy/standalone/upgrade.sh": "#!/bin/bash\n",
            "deploy/standalone/UPGRADE.md": "u\n",
            "deploy/standalone/lib/common.sh": "c\n",
            "deploy/standalone/lib/sub/extra.sh": "e\n",
            "deploy/standalone/templates/nginx.conf": "n\n",
        }.items():
            self.write(rel, body)

    def write(self, rel, data):
        path = os.path.join(self.cwd, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data if isinstance(data, bytes) else data.encode())
        return path

    def mirror(self, api=None, ui=None):
        if api:
            binary = ("api-binary-" + api).encode()
            gz = gzip.compress(binary, mtime=0)
            d = "downloads/api/v%s/" % api
            self.write(d + "clustereye-api.gz", gz)
            self.write(d + "clustereye-api.gz.sha256", sha(gz) + "  clustereye-api.gz\n")
            self.write(d + "clustereye-api.sha256", sha(binary) + "  clustereye-api\n")
        if ui:
            tgz = ("ui-tarball-" + ui).encode()
            d = "downloads/ui/v%s/" % ui
            self.write(d + "clustereye.tar.gz", tgz)
            self.write(d + "clustereye.tar.gz.sha256", sha(tgz) + "  clustereye.tar.gz\n")

    def run_tool(self, *args):
        return subprocess.run([sys.executable, TOOL] + list(args), cwd=self.cwd,
                              capture_output=True, text=True)

    def add(self, api, ui, floor="1.6.0", notes="a | b", date="2026-12-01", mirror=True, extra=()):
        if mirror:
            self.mirror(api, ui)
        return self.run_tool("add-release", "--api", api, "--ui", ui,
                             "--rollback-floor", floor, "--notes", notes, "--date", date,
                             *extra)

    def history(self):
        with open(os.path.join(self.cwd, "updates/releases.json")) as f:
            return json.load(f)

    def stage(self):
        return os.path.join(self.cwd, "updates/.stage")

    def stage_files(self):
        out = set()
        for root, _, files in os.walk(self.stage()):
            for n in files:
                out.add(os.path.relpath(os.path.join(root, n), self.stage()))
        return out


class AddRelease(Env):
    def test_add_release_prepends_and_splits_notes(self):
        self.assertEqual(self.add("1.6.81", "1.6.90").returncode, 0)
        r = self.add("1.6.82", "1.6.91", notes="Faster login | New Oracle page")
        self.assertEqual(r.returncode, 0, r.stderr)
        h = self.history()
        self.assertEqual(len(h), 2)
        self.assertEqual(h[0], {"api_version": "1.6.82", "ui_version": "1.6.91",
                                "date": "2026-12-01", "rollback_floor_api": "1.6.0",
                                "notes": ["Faster login", "New Oracle page"]})

    def scripts(self):
        root = os.path.join(self.cwd, "updates/scripts")
        return sorted(os.path.relpath(os.path.join(d, n), root)
                      for d, _, files in os.walk(root) for n in files)

    def test_add_release_copies_the_scripts_and_replaces_the_old_ones(self):
        self.write("deploy/standalone/install.sh", "not in the package\n")
        self.assertEqual(self.add("1.6.81", "1.6.90").returncode, 0)
        os.remove(os.path.join(self.cwd, "deploy/standalone/lib/sub/extra.sh"))
        self.write("deploy/standalone/upgrade.sh", "#!/bin/bash\necho new\n")
        self.assertEqual(self.add("1.6.82", "1.6.91").returncode, 0)
        self.assertEqual(self.scripts(), ["UPGRADE.md", "lib/common.sh", "templates/nginx.conf", "upgrade.sh"])
        with open(os.path.join(self.cwd, "updates/scripts/upgrade.sh")) as f:
            self.assertEqual(f.read(), "#!/bin/bash\necho new\n")

    def test_refused_or_checked_release_leaves_the_scripts(self):
        self.assertEqual(self.add("1.6.82", "1.6.91").returncode, 0)
        self.write("deploy/standalone/upgrade.sh", "later\n")
        self.assertNotEqual(self.add("1.6.82", "1.6.91").returncode, 0)
        self.assertEqual(self.add("1.6.83", "1.6.91", extra=["--check-only"]).returncode, 0)
        with open(os.path.join(self.cwd, "updates/scripts/upgrade.sh")) as f:
            self.assertEqual(f.read(), "#!/bin/bash\n")

    def test_add_release_needs_every_script_path_and_no_links(self):
        root = os.path.join(self.cwd, "deploy/standalone")
        for gone in ("upgrade.sh", "UPGRADE.md", "lib", "templates"):
            path = os.path.join(root, gone)
            os.rename(path, path + ".away")
            self.assertNotEqual(self.add("1.6.82", "1.6.91").returncode, 0, gone)
            os.symlink(path + ".away", path)
            self.assertNotEqual(self.add("1.6.82", "1.6.91").returncode, 0, gone + " as a link")
            os.remove(path)
            os.rename(path + ".away", path)
        os.symlink("/etc/hosts", os.path.join(root, "lib/link.sh"))
        self.assertNotEqual(self.add("1.6.82", "1.6.91").returncode, 0)
        self.assertEqual((self.history(), self.scripts()), ([], []))

    def test_add_release_refuses_impossible_dates(self):
        for d in ("2026-13-45", "2026-02-30", "2026-1-1"):
            self.assertNotEqual(self.add("1.6.82", "1.6.91", date=d).returncode, 0, d)
        self.assertEqual(self.history(), [])

    def test_check_only_validates_and_writes_nothing(self):
        self.assertEqual(self.add("1.6.82", "1.6.91", extra=["--check-only"]).returncode, 0)
        self.assertEqual(self.history(), [])
        self.assertNotEqual(self.add("1.6.82", "1.6.91", floor="1.6.83",
                                     extra=["--check-only"]).returncode, 0)
        self.assertNotEqual(self.add("1.6.83", "1.6.91", mirror=False,
                                     extra=["--check-only"]).returncode, 0)
        self.assertEqual(self.add("1.6.82", "1.6.91").returncode, 0)
        self.assertNotEqual(self.add("1.6.82", "1.6.91", extra=["--check-only"]).returncode, 0)
        self.assertEqual(len(self.history()), 1)

    def test_add_release_requires_mirrored_files(self):
        self.mirror(None, "1.6.91")
        r = self.add("1.6.82", "1.6.91", mirror=False)
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.history(), [])

    def test_add_release_refuses_older_or_same_pair(self):
        self.assertEqual(self.add("1.6.82", "1.6.91").returncode, 0)
        before = self.history()
        for api, ui in [("1.6.81", "1.6.92"), ("1.6.83", "1.6.90"), ("1.6.82", "1.6.91")]:
            self.assertNotEqual(self.add(api, ui).returncode, 0, (api, ui))
        self.assertEqual(self.history(), before)

    def test_version_compare_is_numeric(self):
        self.assertEqual(self.add("1.6.9", "1.6.9").returncode, 0)
        self.assertEqual(self.add("1.6.10", "1.6.10").returncode, 0)

    def test_add_release_refuses_floor_above_api(self):
        r = self.add("1.6.82", "1.6.91", floor="1.6.83")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.history(), [])


class Build(Env):
    def release(self, api="1.6.82", ui="1.6.91", **kw):
        self.assertEqual(self.add(api, ui, **kw).returncode, 0)

    def test_build_rejects_bad_sidecar(self):
        self.release()
        self.write("downloads/ui/v1.6.91/clustereye.tar.gz", "tampered")
        r = self.run_tool("build", "--out", "updates")
        self.assertNotEqual(r.returncode, 0)

    def test_build_rejects_bad_binary_sidecar(self):
        self.release()
        self.write("downloads/api/v1.6.82/clustereye-api.sha256", "0" * 64 + "  clustereye-api\n")
        self.assertNotEqual(self.run_tool("build", "--out", "updates").returncode, 0)

    def test_sums_cover_every_file(self):
        self.release(notes="x | y")
        r = self.run_tool("build", "--out", "updates")
        self.assertEqual(r.returncode, 0, r.stderr)
        files = self.stage_files()
        self.assertEqual(files, {
            "manifest.json", "SHA256SUMS", "api/clustereye-api.gz", "ui/clustereye.tar.gz",
            "upgrade.sh", "UPGRADE.md", "lib/common.sh", "lib/sub/extra.sh", "templates/nginx.conf"})
        with open(os.path.join(self.stage(), "SHA256SUMS")) as f:
            lines = [l.rstrip("\n") for l in f if l.strip()]
        names = {l.split("  ", 1)[1] for l in lines}
        self.assertEqual(names, files - {"manifest.json", "SHA256SUMS"})
        for l in lines:
            h, n = l.split("  ", 1)
            with open(os.path.join(self.stage(), n), "rb") as fh:
                self.assertEqual(h, sha(fh.read()))
        with open(os.path.join(self.stage(), "SHA256SUMS"), "rb") as f:
            want = sha(f.read())
        with open(os.path.join(self.stage(), "manifest.json")) as f:
            text = f.read()
        m = json.loads(text)
        self.assertEqual(m["files_sha256"], want)
        self.assertEqual(m["format"], 1)
        self.assertEqual((m["api_version"], m["ui_version"], m["rollback_floor_api"]),
                         ("1.6.82", "1.6.91", "1.6.0"))
        self.assertIn('\n  "api_version": "1.6.82",\n', text)

    def test_notes_cannot_fake_a_manifest_line(self):
        self.release(notes='a\n  "api_version": "9.9.9",\n | b')
        self.assertEqual(self.run_tool("build", "--out", "updates").returncode, 0)
        with open(os.path.join(self.stage(), "manifest.json")) as f:
            lines = [l for l in f.read().split("\n") if l.startswith('  "api_version"')]
        self.assertEqual(lines, ['  "api_version": "1.6.82",'])

    def package(self):
        for step in ("build", "pack"):
            if step == "pack":
                self.write("updates/.stage/manifest.json.asc", "sig")
            r = self.run_tool(step, "--out", "updates")
            self.assertEqual(r.returncode, 0, r.stderr)
        with open(os.path.join(self.cwd, "updates/clustereye-api1.6.82-ui1.6.91.ceupdate"), "rb") as f:
            package = f.read()
        with open(os.path.join(self.cwd, "updates/latest.json"), "rb") as f:
            return package, f.read()

    def test_published_package_does_not_change_with_deploy_standalone(self):
        self.release()
        before = self.package()
        self.write("deploy/standalone/upgrade.sh", "#!/bin/bash\necho changed\n")
        self.write("deploy/standalone/lib/new.sh", "new\n")
        os.remove(os.path.join(self.cwd, "deploy/standalone/UPGRADE.md"))
        self.assertEqual(self.package(), before)
        self.assertNotIn("lib/new.sh", self.stage_files())

    def test_build_needs_every_script_path(self):
        self.release()
        for gone in ("upgrade.sh", "UPGRADE.md", "lib", "templates"):
            path = os.path.join(self.cwd, "updates/scripts", gone)
            os.rename(path, path + ".away")
            self.assertNotEqual(self.run_tool("build", "--out", "updates").returncode, 0, gone)
            self.assertNotIn("manifest.json", self.stage_files())
            os.rename(path + ".away", path)

    def test_build_replaces_old_stage(self):
        self.release()
        self.write("updates/.stage/leftover", "x")
        self.assertEqual(self.run_tool("build", "--out", "updates").returncode, 0)
        self.assertNotIn("leftover", self.stage_files())

    def test_empty_history_is_a_noop(self):
        for cmd in ("build", "pack"):
            r = self.run_tool(cmd, "--out", "updates")
            self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(os.listdir(os.path.join(self.cwd, "updates"))), ["releases.json"])


class Pack(Env):
    def built(self):
        self.assertEqual(self.add("1.6.82", "1.6.91").returncode, 0)
        self.assertEqual(self.run_tool("build", "--out", "updates").returncode, 0)

    def test_pack_refuses_without_signature(self):
        self.built()
        r = self.run_tool("pack", "--out", "updates")
        self.assertNotEqual(r.returncode, 0)
        self.assertFalse(os.path.exists(os.path.join(self.cwd, "updates/latest.json")))
        self.assertEqual([n for n in os.listdir(os.path.join(self.cwd, "updates"))
                          if n.endswith(".ceupdate")], [])

    def test_pack_refuses_empty_signature(self):
        self.built()
        self.write("updates/.stage/manifest.json.asc", "")
        self.assertNotEqual(self.run_tool("pack", "--out", "updates").returncode, 0)
        self.assertFalse(os.path.exists(os.path.join(self.cwd, "updates/latest.json")))

    def test_pack_names_and_feed(self):
        self.built()
        self.write("updates/.stage/manifest.json.asc", "sig")
        r = self.run_tool("pack", "--out", "updates")
        self.assertEqual(r.returncode, 0, r.stderr)
        pkg = os.path.join(self.cwd, "updates/clustereye-api1.6.82-ui1.6.91.ceupdate")
        self.assertTrue(os.path.isfile(pkg))
        with open(pkg, "rb") as f:
            data = f.read()
        with open(os.path.join(self.cwd, "updates/latest.json")) as f:
            feed = json.load(f)
        self.assertEqual(feed["format"], 1)
        self.assertEqual(feed["package"], {
            "url": "https://archive.clustereye.com/updates/clustereye-api1.6.82-ui1.6.91.ceupdate",
            "size": len(data), "sha256": sha(data),
            "api_version": "1.6.82", "ui_version": "1.6.91"})
        self.assertEqual(feed["releases"],
                         self.history())
        with tarfile.open(pkg) as t:
            members = t.getmembers()
            names = {m.name for m in members}
            for m in members:
                self.assertTrue(m.isreg(), m.name)
                self.assertFalse(m.name.startswith("/") or ".." in m.name.split("/"), m.name)
                self.assertEqual((m.uid, m.gid), (0, 0))
                self.assertEqual(m.mode, 0o755 if m.name == "upgrade.sh" else 0o644, m.name)
        self.assertIn("manifest.json.asc", names)
        self.assertIn("SHA256SUMS", names)
        self.assertIn("lib/sub/extra.sh", names)

    def test_download_page_stays_and_is_not_in_the_package(self):
        page = self.write("updates/index.html", "page\n")
        self.built()
        self.write("updates/.stage/manifest.json.asc", "sig")
        self.assertEqual(self.run_tool("pack", "--out", "updates").returncode, 0)
        with open(page) as f:
            self.assertEqual(f.read(), "page\n")
        with tarfile.open(os.path.join(self.cwd, "updates/clustereye-api1.6.82-ui1.6.91.ceupdate")) as t:
            self.assertEqual([n for n in t.getnames() if n.endswith(".html")], [])

    def test_pack_is_reproducible(self):
        self.built()
        self.write("updates/.stage/manifest.json.asc", "sig")
        self.assertEqual(self.run_tool("pack", "--out", "updates").returncode, 0)
        pkg = os.path.join(self.cwd, "updates/clustereye-api1.6.82-ui1.6.91.ceupdate")
        with open(pkg, "rb") as f:
            first = f.read()
        self.assertEqual(self.run_tool("pack", "--out", "updates").returncode, 0)
        with open(pkg, "rb") as f:
            self.assertEqual(first, f.read())


if __name__ == "__main__":
    unittest.main()
