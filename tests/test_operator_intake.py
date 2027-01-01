#!/usr/bin/env python3
"""The Depot operator's rights over intake: what the bootstrap passes to Helm, and when it runs.

  python3 tests/test_operator_intake.py     needs terraform and bash; no cloud, no IgniteIQ

Script: the real depot_v2_bootstrap.sh up to the relay, with gcloud, kubectl, helm and curl
replaced by stubs that record the call. Module: real applies in sequence, through `terraform test`
with the Google provider mocked, in a copy whose scripts only record that they ran.
"""
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor

ROOT = pathlib.Path(__file__).resolve().parent.parent
OLD_DIGEST = "sha256:" + "0" * 64
NEW_DIGEST = "sha256:" + "1" * 64


def stub(path, body):
    path.write_text("#!/usr/bin/env bash\n" + body)
    path.chmod(0o755)


class Script(unittest.TestCase):
    STUBS = {
        "gcloud": 'case "$*" in *"versions access"*) echo stub-value ;; esac\n',
        "kubectl": 'case "$*" in\n'
        '  *port-forward*) echo "Forwarding from 127.0.0.1:1 -> 8080"; exec sleep 60 ;;\n'
        '  *"get svc"*) echo 10.0.0.9 ;;\n'
        "esac\n",
        "curl": 'case "$*" in\n'
        '  *GetToken*) echo \'{"accessToken":"t"}\' ;;\n'
        '  *ListConnections*) echo \'{"connections":[{"name":"bigquery"}]}\' ;;\n'
        "esac\n",
        "helm": 'printf "%s\\n" "helm $*" >>"$CALLS"\ncase "$1" in list) echo "[]" ;; esac\n',
    }

    def helm_upgrades(self, **extra):
        """{release: its `helm upgrade` arguments} for one run of the script."""
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir, calls = pathlib.Path(tmp, "bin"), pathlib.Path(tmp, "calls")
            bin_dir.mkdir()
            for name, body in self.STUBS.items():
                stub(bin_dir / name, body)
            env = {
                "PATH": f"{bin_dir}:{os.environ['PATH']}", "HOME": tmp, "CALLS": str(calls),
                "PROVISIONING_TOKEN": "t", "TFVARS_FILE": "absent", "SKIP_RELAY": "1",
                "PROJECT_ID": "acme-data", "REGION": "us-central1", "SLUG": "acme", "NAMESPACE": "depot-v2",
                "DEPOT_SA": "depot-sa@acme-data.iam.gserviceaccount.com", "IMAGE_REPO": "registry/repo",
                "SQL_PRIVATE_IP": "10.0.0.3", "SQL_ROOT_SECRET": "sql", "SECRET_PREFIX": "depot-v2-acme", "BQ_LOCATION": "US",
                "CHART_OCI_REF": "oci://registry/repo/depot-ingest-v2", "CHART_VERSION": "0.11.0",
                "OPERATOR_NAMESPACE": "depot-operator", "OPERATOR_CHART_OCI_REF": "oci://registry/repo/depot-operator",
                "OPERATOR_CHART_VERSION": "0.2.0", "OPERATOR_IMAGE_DIGEST": NEW_DIGEST, "PLATFORM_URL": "http://127.0.0.1:1",
                **extra,
            }
            r = subprocess.run(["bash", str(ROOT / "scripts/depot_v2_bootstrap.sh")], env=env, stdin=subprocess.DEVNULL,
                               capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            # The two values files are temporary: their names differ on every run.
            text = re.sub(r" -f \S+", " -f FILE", calls.read_text())
            return {line.split()[3]: line.split() for line in text.splitlines() if line.startswith("helm upgrade")}

    def test_intake_enabled_is_always_sent_and_follows_the_store(self):
        for given, want in (({"INTAKE_ENABLED": "false"}, "false"), ({"INTAKE_ENABLED": "true"}, "true"), ({}, "false")):
            with self.subTest(given=given):
                args = self.helm_upgrades(**given)["depot-operator"]
                self.assertEqual([a for a in args if a.startswith("intake.")], [f"intake.enabled={want}"])

    def test_the_store_changes_nothing_else_helm_is_told(self):
        off, on = self.helm_upgrades(INTAKE_ENABLED="false"), self.helm_upgrades(INTAKE_ENABLED="true")
        self.assertEqual(sorted(off), ["depot-operator", "depot-v2"])
        self.assertEqual(off["depot-v2"], on["depot-v2"], "the engine's upgrade depends on the store")
        self.assertIn("--reset-then-reuse-values", on["depot-v2"], "a re-run would drop the tenant's own values")
        self.assertEqual([(a, b) for a, b in zip(off["depot-operator"], on["depot-operator"], strict=True) if a != b],
                         [("intake.enabled=false", "intake.enabled=true")])


HEADER = """
mock_provider "google" {
  mock_data "google_project" {
    defaults = { number = "123456789012" }
  }
  mock_data "google_storage_project_service_account" {
    defaults = { email_address = "gcs@acme-data.iam.gserviceaccount.com" }
  }
%(accounts)s
}
mock_provider "google-beta" {}
mock_provider "random" {}
mock_provider "time" {}

variables {
  project_id             = "acme-data"
  region                 = "us-central1"
  slug                   = "acme"
  servicetitan_tenant_id = "1"
  igniteiq_org_id        = "org"
  provisioning_token     = "unused"
  callback_base_url      = "http://127.0.0.1:1"
  igniteiq_platform_sa   = "a@example-project.iam.gserviceaccount.com"
  igniteiq_forge_sas     = ["b@example-project.iam.gserviceaccount.com"]
  igniteiq_vault_sas     = ["c@example-project.iam.gserviceaccount.com"]
  igniteiq_publisher_sa  = "d@example-project.iam.gserviceaccount.com"
  igniteiq_auditor_sa    = "e@example-project.iam.gserviceaccount.com"
}
"""


def run_block(name, **variables):
    body = "".join(f"    {k} = {v}\n" for k, v in variables.items())
    return f'run "{name}" {{\n  variables {{\n{body}  }}\n}}\n'


def quoted(value):
    return f'"{value}"'


class Module(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.tmp = pathlib.Path(tmp.name)
        cls.base = cls.tmp / "base"
        (cls.base / "scripts").mkdir(parents=True)
        for tf in ROOT.glob("*.tf"):
            shutil.copy(tf, cls.base)
        for extra in ("contracts", "roles"):
            shutil.copytree(ROOT / extra, cls.base / extra)
        r = subprocess.run(["terraform", "init", "-backend=false", "-input=false", "-no-color"], cwd=cls.base,
                           capture_output=True, text=True, timeout=600)
        assert r.returncode == 0, r.stdout + r.stderr

        # Each scenario is its own directory and state, and most of its time is waiting: run them together.
        old = {"depot_operator_chart_version": quoted("0.1.0"), "depot_operator_image_digest": quoted(OLD_DIGEST)}
        version = {**old, "depot_operator_chart_version": quoted("0.2.0")}
        both = {**version, "depot_operator_image_digest": quoted(NEW_DIGEST)}
        store = {**both, "intake_store": "true"}
        scenarios = {
            "sequence": ([("installed", old), ("reapply", old), ("version", version), ("digest", both),
                          ("unrelated", {**both, "intake_store_tier": quoted("db-custom-2-7680"), "sql_tier": quoted("db-custom-2-7680"),
                                         "intake_upload_origins": '["https://studio.example.com"]'}),
                          ("store_on", store), ("store_reapply", store)], False),
            "store_from_the_start": ([("defaults", {"intake_store": "true"})], False),
            # With the protection the module really has: Terraform must refuse, before any script runs.
            "store_off": ([("on", {"intake_store": "true"}), ("off", {"intake_store": "false"})], True),
        }
        with ThreadPoolExecutor() as pool:
            cls.results = dict(zip(scenarios, pool.map(lambda item: cls.apply(item[0], *item[1]), scenarios.items())))

    @classmethod
    def apply(cls, name, runs, protected):
        """(exit code, output, [script|version|digest|intake] for these two scripts, in the order they ran)."""
        work, bin_dir, log = cls.tmp / name, cls.tmp / f"{name}-bin", cls.tmp / f"{name}-log"
        shutil.copytree(cls.base, work, symlinks=True)
        bin_dir.mkdir()
        log.touch()
        if not protected:  # terraform test destroys what it made
            for tf in work.glob("*.tf"):
                tf.write_text(re.sub(r"(prevent_destroy\s*=\s*)true", r"\1false", tf.read_text()))
        for script in (ROOT / "scripts").glob("*.sh"):
            stub(work / "scripts" / script.name,
                 f'echo "{script.stem}|$OPERATOR_CHART_VERSION|$OPERATOR_IMAGE_DIGEST|${{INTAKE_ENABLED:-}}" >>"{log}"\n')
        for tool in ("gcloud", "kubectl", "helm", "curl"):
            stub(bin_dir / tool, "exit 0\n")
        accounts = "".join(
            f"""
  override_resource {{
    target = google_service_account.{resource}
    values = {{
      email = "{account}@acme-data.iam.gserviceaccount.com"
      name  = "projects/acme-data/serviceAccounts/{account}@acme-data.iam.gserviceaccount.com"
    }}
  }}"""
            for resource, account in (("depot", "depot-sa"), ("intake_worker", "intake-worker"), ("intake_migrate", "intake-migrate"),
                                       ("intake_scanner", "intake-scanner"), ("intake_signatures", "intake-signatures"))
        )
        (work / "operator.tftest.hcl").write_text(HEADER % {"accounts": accounts} + "".join(run_block(n, **v) for n, v in runs))
        env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "TF_IN_AUTOMATION": "1"}
        r = subprocess.run(["terraform", "test", "-no-color"], cwd=work, env=env, capture_output=True, text=True, timeout=600)
        ran = [line for line in log.read_text().splitlines() if line.startswith(("connector_push|", "depot_v2_bootstrap|"))]
        return r.returncode, r.stdout + r.stderr, ran

    def test_the_bootstrap_runs_on_version_digest_and_store_and_on_nothing_else(self):
        code, output, ran = self.results["sequence"]
        self.assertEqual(code, 0, output[-6000:])
        self.assertEqual(ran, [
            f"connector_push|0.1.0|{OLD_DIGEST}|",
            f"depot_v2_bootstrap|0.1.0|{OLD_DIGEST}|false",
            f"connector_push|0.2.0|{OLD_DIGEST}|",
            f"depot_v2_bootstrap|0.2.0|{OLD_DIGEST}|false",
            f"connector_push|0.2.0|{NEW_DIGEST}|",
            f"depot_v2_bootstrap|0.2.0|{NEW_DIGEST}|false",
            f"depot_v2_bootstrap|0.2.0|{NEW_DIGEST}|true",
        ])

    def test_one_apply_is_enough_with_the_store_on_from_the_start(self):
        code, output, ran = self.results["store_from_the_start"]
        self.assertEqual(code, 0, output[-6000:])
        self.assertEqual([line.split("|")[0] for line in ran], ["connector_push", "depot_v2_bootstrap"])
        _, version, digest, intake = ran[1].split("|")
        self.assertEqual(intake, "true")
        self.assertGreaterEqual(tuple(map(int, version.split("."))), (0, 2, 0), "the default operator chart cannot manage intake")
        self.assertRegex(digest, r"^sha256:[0-9a-f]{64}$")

    def test_turning_the_store_off_is_refused_before_the_operator_loses_its_rights(self):
        code, output, ran = self.results["store_off"]
        self.assertNotEqual(code, 0)
        self.assertRegex(output, r'run "on"\.\.\. pass')
        self.assertRegex(output, r'run "off"\.\.\. fail')
        self.assertIn("Instance cannot be destroyed", output)
        self.assertEqual([line.split("|")[0] for line in ran], ["connector_push", "depot_v2_bootstrap"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
