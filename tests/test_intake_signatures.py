#!/usr/bin/env python3
"""What the malware scanner and its signature refresh may reach (intake.tf), with no cloud.

  python3 tests/test_intake_signatures.py     needs terraform and bash

One real apply through `terraform test`, with the Google provider mocked and everything switched on.
It reads every grant in the whole module as Terraform evaluated it, so a grant added in any file, in
a loop or through a local, is seen.
"""
import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

from test_intake_registration import PROVIDERS, ROOT, stub

MIRROR, FILES = "acme-data-intake-signatures", "acme-data-intake"
ACCOUNTS = {
    "depot": "depot-sa", "intake_worker": "intake-worker", "intake_migrate": "intake-migrate", "intake_drop": "intake-drop",
    "intake_scanner": "intake-scanner", "intake_signatures": "intake-signatures",
}


def email(account):
    return f"{account}@acme-data.iam.gserviceaccount.com"


def kubernetes(account):
    return f"serviceAccount:acme-data.svc.id.goog[intake/{account}]"


class Signatures(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as tmp:
            work, bin_dir = pathlib.Path(tmp, "module"), pathlib.Path(tmp, "bin")
            (work / "scripts").mkdir(parents=True)
            bin_dir.mkdir()
            for tf in ROOT.glob("*.tf"):  # terraform test destroys what it made
                (work / tf.name).write_text(re.sub(r"(prevent_destroy\s*=\s*)true", r"\1false", tf.read_text()))
            for extra in ("contracts", "roles"):
                shutil.copytree(ROOT / extra, work / extra)
            for script in (ROOT / "scripts").glob("*.sh"):
                stub(work / "scripts", script.name, "exit 0\n")
            for tool in ("gcloud", "kubectl", "helm", "curl"):
                stub(bin_dir, tool, "exit 0\n")
            accounts = "".join(
                f'\n  override_resource {{\n    target = google_service_account.{resource}\n    values = {{\n'
                f'      email = "{email(account)}"\n      name  = "projects/acme-data/serviceAccounts/{email(account)}"\n    }}\n  }}'
                for resource, account in ACCOUNTS.items())
            (work / "scenario.tftest.hcl").write_text(
                PROVIDERS % {"accounts": accounts} + 'run "everything_on" {\n  variables {\n    intake_store = true\n  }\n}\n')
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "TF_IN_AUTOMATION": "1"}
            r = subprocess.run(["terraform", "init", "-backend=false", "-input=false", "-no-color"], cwd=work, env=env,
                               capture_output=True, text=True, timeout=600)
            assert r.returncode == 0, r.stdout[-4000:] + r.stderr[-4000:]
            r = subprocess.run(["terraform", "test", "-json", "-verbose"], cwd=work, env=env, capture_output=True, text=True, timeout=600)
            assert r.returncode == 0, r.stdout[-6000:] + r.stderr[-4000:]
        [state] = [m["test_state"] for m in map(json.loads, r.stdout.splitlines()) if m["type"] == "test_state"]
        cls.resources = [x for x in state["root_module"]["resources"] if x["mode"] == "managed"]
        cls.grants = [x for x in cls.resources if "_iam_" in x["type"] and "custom_role" not in x["type"]]

    def naming(self, text):
        """Every grant that names `text` anywhere, as (type, what it is on, role, who)."""
        return sorted((g["type"], v.get("bucket") or v.get("service_account_id") or "", v["role"], v.get("member") or str(v.get("members")))
                      for g in self.grants for v in [g["values"]] if text in json.dumps(v))

    def expected(self, account, role):
        return sorted([
            ("google_storage_bucket_iam_member", MIRROR, role, f"serviceAccount:{email(account)}"),
            ("google_service_account_iam_member", f"projects/acme-data/serviceAccounts/{email(account)}",
             "roles/iam.workloadIdentityUser", kubernetes(account)),
        ])

    def test_the_scanner_can_only_read_the_mirror(self):
        self.assertEqual(self.naming(email("intake-scanner")), self.expected("intake-scanner", "roles/storage.objectViewer"))

    def test_the_refresh_can_only_write_the_mirror(self):
        self.assertEqual(self.naming(email("intake-signatures")), self.expected("intake-signatures", "roles/storage.objectUser"))

    def test_their_kubernetes_accounts_can_act_as_nothing_else(self):
        for account in ("intake-scanner", "intake-signatures"):
            with self.subTest(account=account):
                self.assertEqual([g[1] for g in self.naming(f"[intake/{account}]")], [f"projects/acme-data/serviceAccounts/{email(account)}"])

    def test_each_bucket_is_reached_by_its_own_accounts_alone(self):
        on = {bucket: sorted((g["values"]["role"], g["values"]["member"].split(":")[1].split("@")[0])
                             for g in self.grants if g["values"].get("bucket") == bucket) for bucket in (FILES, MIRROR)}
        self.assertEqual(on[FILES], [("roles/storage.objectAdmin", "intake-worker"), ("roles/storage.objectCreator", "intake-drop")])
        self.assertEqual(on[MIRROR], [("roles/storage.objectUser", "intake-signatures"), ("roles/storage.objectViewer", "intake-scanner")])

    def test_no_grant_of_the_module_is_to_everyone(self):
        self.assertEqual(self.naming("allUsers") + self.naming("allAuthenticatedUsers"), [])

    def test_intake_is_reported_only_after_both_accounts_can_work(self):
        [report] = [x for x in self.resources if x["address"] == "null_resource.intake_registration"]
        waits = set(report["depends_on"])
        for grant in self.grants:
            if "intake_scanner" in grant["address"] or "intake_signatures" in grant["address"]:
                with self.subTest(grant=grant["address"]):
                    self.assertIn(grant["address"], waits)

    def test_the_mirror_is_private_and_keeps_no_deleted_copies(self):
        [bucket] = [x["values"] for x in self.resources if x["type"] == "google_storage_bucket" and x["values"]["name"] == MIRROR]
        self.assertTrue(bucket["uniform_bucket_level_access"])
        self.assertEqual(bucket["public_access_prevention"], "enforced")
        self.assertEqual(bucket["soft_delete_policy"][0]["retention_duration_seconds"], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
