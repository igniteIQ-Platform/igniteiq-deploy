#!/usr/bin/env python3
"""Intake's registration step (bootstrap.tf, scripts/intake_register.sh), with no cloud and no IgniteIQ.

  python3 tests/test_intake_registration.py     needs terraform, bash and curl

Script: the real script and the real curl, against a local server that answers as each kind of
platform does. Module: real applies in sequence, through `terraform test` with the Google provider
mocked, in a copy whose scripts only record that they ran. gcloud, kubectl and helm are replaced
by stubs that record the call, so nothing here can reach a project.
"""
import http.server
import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import threading
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "intake_register.sh"
TOKEN = "test-token-not-a-secret"
REPORT = {"orgId": "org", "engine": "INTAKE", "intake": {"bucket": "acme-data-intake", "store": None}}


def stub(directory, name, body):
    path = pathlib.Path(directory) / name
    path.write_text("#!/usr/bin/env bash\n" + body)
    path.chmod(0o755)


class Platform:
    """Answers infra-ready with each of `answers` in turn, the last one for ever."""

    OK = (200, {"ok": True, "engine": "INTAKE", "registration": "created"})
    # A platform from before intake refuses the engine, before it reads or writes anything.
    BEFORE_INTAKE = (400, {"error": {"code": "BAD_REQUEST", "message": "engine must be V1 or V2"}})

    def __init__(self, *answers):
        self.answers, self.seen = list(answers), []
        platform = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                platform.seen.append((self.path, self.headers["Authorization"], json.loads(body)))
                code, answer = platform.answers.pop(0) if len(platform.answers) > 1 else platform.answers[0]
                self.send_response(code)
                self.end_headers()
                self.wfile.write(json.dumps(answer).encode())

            def log_message(self, *_):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"

    def __enter__(self):
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *_):
        self.server.shutdown()
        self.server.server_close()


class Script(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.bin = pathlib.Path(self.tmp.name, "bin")
        self.bin.mkdir()
        self.calls = pathlib.Path(self.tmp.name, "calls")
        for tool in ("gcloud", "kubectl", "helm"):
            stub(self.bin, tool, f'echo "{tool} $*" >> "{self.calls}"\nexit 1\n')

    def run_script(self, url, store_on, token=TOKEN):
        env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "CALLBACK_BASE_URL": url,
            "TFVARS_FILE": str(pathlib.Path(self.tmp.name, "absent.tfvars")),
            "INTAKE_REPORT": json.dumps(REPORT),
            "STORE_ON": str(int(store_on)),
            "RETRY_WAIT_S": "0",
        }
        if token:
            env["PROVISIONING_TOKEN"] = token
        # No stdin, as under Terraform and the unattended runner.
        r = subprocess.run(["bash", str(SCRIPT)], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
        self.assertNotIn(TOKEN, r.stdout + r.stderr, "the token was printed")
        self.assertFalse(self.calls.exists(), "the script touched the project: " + (self.calls.read_text() if self.calls.exists() else ""))
        return r

    def test_reports_once_with_the_token_and_exactly_what_terraform_built(self):
        with Platform(Platform.OK) as p:
            self.assertEqual(self.run_script(p.url, store_on=False).returncode, 0)
        self.assertEqual(p.seen, [("/api/onboarding/infra-ready", f"Bearer {TOKEN}", REPORT)])

    def test_a_platform_that_does_not_know_intake_never_fails_the_apply(self):
        for store_on in (False, True):
            with self.subTest(store_on=store_on), Platform(Platform.BEFORE_INTAKE) as p:
                r = self.run_script(p.url, store_on)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(len(p.seen), 1)
                self.assertEqual("-replace=null_resource.intake_registration" in r.stdout, store_on)

    def test_a_report_that_is_lost_fails_the_apply_only_with_the_store_on(self):
        expired = (401, {"error": {"message": "token expired"}})
        for answer, tries in ((expired, 1), ((422, {"error": {"code": "INVALID_INTAKE"}}), 1), ((503, {}), 3)):
            for store_on in (False, True):
                with self.subTest(answer=answer[0], store_on=store_on), Platform(answer) as p:
                    r = self.run_script(p.url, store_on)
                    self.assertEqual(r.returncode, int(store_on), r.stdout + r.stderr)
                    self.assertEqual(len(p.seen), tries)
                    self.assertIn(f"HTTP {answer[0]}", r.stdout + r.stderr)

    def test_no_token_or_no_answer_fails_the_apply_only_with_the_store_on(self):
        for store_on in (False, True):
            with self.subTest(store_on=store_on):
                self.assertEqual(self.run_script("http://127.0.0.1:1", store_on).returncode, int(store_on))
                self.assertEqual(self.run_script("http://127.0.0.1:1", store_on, token=None).returncode, int(store_on))

    def test_a_platform_that_recovers_is_reported_to(self):
        with Platform((503, {}), Platform.OK) as p:
            self.assertEqual(self.run_script(p.url, store_on=True).returncode, 0)
        self.assertEqual(len(p.seen), 2)


PROVIDERS = """
mock_provider "google" {
  mock_data "google_project" {
    defaults = { number = "123456789012" }
  }
  mock_data "google_storage_project_service_account" {
    defaults = { email_address = "gcs@acme-data.iam.gserviceaccount.com" }
  }
%(accounts)s
  override_resource {
    target = google_sql_database_instance.intake_store
    values = { connection_name = "acme-data:us-central1:intake-sql" }
  }
  override_resource {
    target = google_pubsub_subscription.intake_arrivals_worker
    values = { id = "projects/acme-data/subscriptions/intake-arrivals-worker" }
  }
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

# Rollout, the same apply again, the store turned on, a Depot chart upgrade.
SEQUENCE = """
run "rollout" {}

run "reapply" {
  assert {
    condition     = output.depot_run == run.rollout.depot_run && output.intake_run == run.rollout.intake_run
    error_message = "a re-apply with nothing changed ran a step again"
  }
}

# Depot's bootstrap runs again here, on purpose: only it gives the operator its rights in intake's
# namespace. Intake is reported after it, once.
run "store_on" {
  variables {
    intake_store = true
  }
  assert {
    condition     = output.depot_run != run.rollout.depot_run
    error_message = "turning intake_store on did not run Depot's bootstrap"
  }
  assert {
    condition     = output.intake_run != run.rollout.intake_run
    error_message = "turning intake_store on did not report the store"
  }
}

run "store_reapply" {
  variables {
    intake_store = true
  }
  assert {
    condition     = output.depot_run == run.store_on.depot_run && output.intake_run == run.store_on.intake_run
    error_message = "a re-apply with the store on ran a step again"
  }
}

run "depot_upgrade" {
  variables {
    intake_store           = true
    depot_v2_chart_version = "99.0.0"
  }
  assert {
    condition     = output.depot_run != run.store_on.depot_run && output.intake_run != run.store_on.intake_run
    error_message = "Depot's bootstrap ran without reporting intake again"
  }
}
"""

# The store turned on with an expired provisioning token: Depot's bootstrap does its work and then
# fails at its own registration. The run is expected to fail; the test reads what ran.
EXPIRED = """
run "rollout" {}

run "store_on_expired_token" {
  variables {
    intake_store = true
  }
}
"""

# The state that failure leaves: the store and its grants exist, Depot's step must run again
# (Terraform taints it), and intake's report still holds no store. A targeted apply builds that
# state (the log shows it ran neither step), and `replace` stands in for the taint. Then the retry.
RETRY = """
run "rollout" {}

run "store_made_steps_not" {
  variables {
    intake_store = true
  }
  plan_options {
    target = [
      null_resource.intake_store_migrate_roles,
      google_service_account_iam_member.intake_migrate_wi,
      google_project_iam_member.intake_worker_store_user,
      google_project_iam_member.intake_worker_store_client,
      google_project_iam_member.intake_migrate_store_user,
      google_project_iam_member.intake_migrate_store_client,
    ]
  }
}

run "retry" {
  variables {
    intake_store = true
  }
  plan_options {
    replace = [null_resource.depot_v2_bootstrap]
  }
  assert {
    condition     = output.depot_run != run.rollout.depot_run && output.intake_run != run.rollout.intake_run
    error_message = "the retry did not run Depot's bootstrap and report the store"
  }
}
"""

TEST_OUTPUTS = """
output "depot_run" { value = null_resource.depot_v2_bootstrap[0].id }
output "intake_run" { value = null_resource.intake_registration.id }
"""

INFRASTRUCTURE = {
    "bucket": "acme-data-intake",
    "subscription": "projects/acme-data/subscriptions/intake-arrivals-worker",
    "workerServiceAccount": "intake-worker@acme-data.iam.gserviceaccount.com",
    "workerImageRepository": "us-central1-docker.pkg.dev/acme-data/depot-connectors/intake-worker",
    "signatures": {
        "mirrorPath": "acme-data-intake-signatures/clamav",
        "scannerServiceAccount": "intake-scanner@acme-data.iam.gserviceaccount.com",
        "refreshServiceAccount": "intake-signatures@acme-data.iam.gserviceaccount.com",
    },
}
STORE = {
    "connectionName": "acme-data:us-central1:intake-sql",
    "database": "intake",
    "workerUser": "intake-worker@acme-data.iam",
    "migrateUser": "intake-migrate@acme-data.iam",
    "migrateServiceAccount": "intake-migrate@acme-data.iam.gserviceaccount.com",
}
WITHOUT = ("0", {"orgId": "org", "engine": "INTAKE", "intake": {**INFRASTRUCTURE, "store": None}})
WITH = ("1", {"orgId": "org", "engine": "INTAKE", "intake": {**INFRASTRUCTURE, "store": STORE}})
DEPOT = "depot_v2_bootstrap"


class Module(unittest.TestCase):
    """Each scenario applies a fresh copy. The log is every bootstrap step in the order it ran."""

    def apply(self, scenario, expired_token=False):
        with tempfile.TemporaryDirectory() as tmp:
            work, bin_dir, log = pathlib.Path(tmp, "module"), pathlib.Path(tmp, "bin"), pathlib.Path(tmp, "log")
            (work / "scripts").mkdir(parents=True)
            bin_dir.mkdir()
            log.touch()
            for tf in ROOT.glob("*.tf"):
                # terraform test destroys what it made. The protection itself is not under test.
                text = re.sub(r"(prevent_destroy\s*=\s*)true", r"\1false", tf.read_text())
                (work / tf.name).write_text(text)
            for extra in ("contracts", "roles"):
                shutil.copytree(ROOT / extra, work / extra)
            for script in (ROOT / "scripts").glob("*.sh"):
                stub(work / "scripts", script.name, f'echo "{script.stem}|${{STORE_ON:-}}|${{INTAKE_REPORT:-}}" >> "{log}"\n')
            if expired_token:
                # depot_v2_bootstrap.sh checks only that a token is there. It upgrades Depot and the
                # operator, updates the relay, and only then does infra-ready refuse the token.
                stub(work / "scripts", "depot_v2_bootstrap.sh",
                     f'echo "{DEPOT}||" >> "{log}"\n'
                     'if [[ "${INTAKE_ENABLED:-}" == true ]]; then echo "infra-ready returned HTTP 401" >&2; exit 1; fi\n')
            for tool in ("gcloud", "kubectl", "helm", "curl"):
                stub(bin_dir, tool, "exit 0\n")
            accounts = "".join(
                f"""
  override_resource {{
    target = google_service_account.{resource}
    values = {{
      email = "{name}@acme-data.iam.gserviceaccount.com"
      name  = "projects/acme-data/serviceAccounts/{name}@acme-data.iam.gserviceaccount.com"
    }}
  }}"""
                for resource, name in (("depot", "depot-sa"), ("intake_worker", "intake-worker"), ("intake_migrate", "intake-migrate"),
                                       ("intake_scanner", "intake-scanner"), ("intake_signatures", "intake-signatures"))
            )
            (work / "outputs_for_test.tf").write_text(TEST_OUTPUTS)
            (work / "scenario.tftest.hcl").write_text(PROVIDERS % {"accounts": accounts} + scenario)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "TF_IN_AUTOMATION": "1"}
            r = subprocess.run(["terraform", "init", "-backend=false", "-input=false", "-no-color"],
                               cwd=work, env=env, capture_output=True, text=True, timeout=600)
            self.assertEqual(r.returncode, 0, r.stdout[-4000:] + r.stderr[-4000:])
            r = subprocess.run(["terraform", "test", "-no-color"], cwd=work, env=env, capture_output=True, text=True, timeout=600)
            ran = [line.split("|", 2) for line in log.read_text().splitlines()]
            steps = [(name, on, json.loads(report) if report else None) for name, on, report in ran
                     if name in (DEPOT, "intake_register")]
            return r, [(DEPOT,) if name == DEPOT else (name, on, report) for name, on, report in steps]

    def assertPassed(self, r):
        self.assertEqual(r.returncode, 0, f"terraform test:\n{r.stdout[-6000:]}\n{r.stderr[-6000:]}")

    def test_what_each_apply_runs_and_reports(self):
        r, steps = self.apply(SEQUENCE)
        self.assertPassed(r)
        self.assertEqual(steps, [
            (DEPOT,), ("intake_register", *WITHOUT),  # rollout; then nothing on the re-apply
            (DEPOT,), ("intake_register", *WITH),     # store on: the bootstrap, then the store, once
            (DEPOT,), ("intake_register", *WITH),     # nothing on the re-apply; the upgrade reports again
        ])

    def test_an_expired_token_on_store_on_stops_before_intake_is_reported(self):
        r, steps = self.apply(EXPIRED, expired_token=True)
        self.assertNotEqual(r.returncode, 0, "the apply with an expired token passed")
        self.assertIn('run "store_on_expired_token"... fail', r.stdout)
        self.assertIn("infra-ready returned HTTP 401", r.stdout + r.stderr)
        self.assertEqual(steps, [(DEPOT,), ("intake_register", *WITHOUT), (DEPOT,)])

    def test_applying_again_after_that_reports_the_store(self):
        r, steps = self.apply(RETRY)
        self.assertPassed(r)
        self.assertEqual(steps, [(DEPOT,), ("intake_register", *WITHOUT), (DEPOT,), ("intake_register", *WITH)])


if __name__ == "__main__":
    unittest.main(verbosity=2)
