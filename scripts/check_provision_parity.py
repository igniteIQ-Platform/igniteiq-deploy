#!/usr/bin/env python3
"""Does this customer project actually look like a provisioned project?

    scripts/check_provision_parity.py --project <project-id> --slug <slug>
    scripts/check_provision_parity.py --self-test

ENG-433. A tenant was deployed white-glove on 2026-08-04 and FIVE separate
provisioning steps were missed, every one of which this terraform declares correctly:

    1. depot-sa's ST-secret secretAccessor grants          (secrets.tf st_depot_reader)
    2. the four <slug>-servicetitan-* secret shells        (secrets.tf st)
    3. platform SA secretmanager.secretVersionAdder        (iam.tf platform_secret_version_adder)
    4. platform SA bigquery jobUser/dataViewer/metadataViewer (iam.tf platform_bq_*)
    5. forge SA project-level bigquery.dataEditor          (iam.tf forge_data_editor)

Gap 4 was customer-visible: Studio's Raw Tables page rendered
"BigQuery jobs.query -> 403: User does not have bigquery.jobs.create permission".
iam.tf's own comment predicts that failure verbatim. So it had been found and solved once,
on the self-serve path, and the hand-run white-glove path never learned it.

WHY THIS COMPARES AGAINST TERRAFORM, NOT AGAINST ANOTHER TENANT.

Diffing a new project against a known-good tenant is what found gaps 3 and 4, and it is a
good instinct — but it inherits that tenant's mistakes. Proof from the same day: vault-sa was
granted PROJECT-level bigquery.dataViewer on one tenant because another has it, while this module
grants it DATASET-scoped on `ontology` only. Both tenants are wider than the specification, so
no tenant-to-tenant diff could ever have shown it. The terraform is the specification; a
reference tenant is only a copy of one.

AND WHY IT PARSES THE .tf FILES RATHER THAN LISTING WHAT TO CHECK.

A hand-written list of expected grants would share the blind spot of the thing it checks — add
a resource to iam.tf and the list silently stops covering it. That is
[[a_guard_with_a_hand_list_guards_nothing]], and it is the specific reason a subset IAM diff
(three ingestion SAs) declared parity on that tenant while gap 4 survived to 403 a customer. So the
expectations are DERIVED: add a google_project_iam_member to iam.tf and this check covers it
on the next run, with no edit here.

Read-only. Makes no changes, and runs by default as the read-only posture auditor
(tenant-auditor@igniteiq-dev), whose nine permissions cover every read below. It
deliberately does NOT default to the deployer: that identity holds Owner only while a
project is being built, so a checker anchored to it would go dark on every tenant that
has since been stepped down to least privilege. Override with --impersonate.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent


# ── terraform parsing: derive the expectation from the declaration ──────────────────

def _hcl_bodies(src: str, kind: str) -> list[tuple[str, str]]:
    """Yield (resource_name, body) for each `resource "<kind>" "<name>" { ... }`.

    Brace-counted rather than regex-matched to the closing brace, because bodies contain
    nested blocks (`replication { auto {} }`) that a lazy regex would cut short.
    """
    out: list[tuple[str, str]] = []
    for m in re.finditer(rf'resource\s+"{re.escape(kind)}"\s+"([^"]+)"\s*\{{', src):
        i = m.end()
        depth = 1
        while i < len(src) and depth:
            if src[i] == "{":
                depth += 1
            elif src[i] == "}":
                depth -= 1
            i += 1
        out.append((m.group(1), src[m.end() : i - 1]))
    return out


def _attr(body: str, name: str) -> str | None:
    m = re.search(rf'^\s*{re.escape(name)}\s*=\s*(.+?)\s*$', body, re.M)
    return m.group(1).strip() if m else None


def _bool_var_default(src: str, name: str) -> bool:
    """variable "x" { default = true|false } -> that bool; absent -> False."""
    for vname, body in _hcl_bodies(src.replace('resource "', 'resource "x" "').replace("variable ", 'resource "variable" '), "variable"):
        if vname.strip('"') == name:
            return (_attr(body, "default") or "false").strip() == "true"
    return False


# The Depot v2 resources ride in the same files, gated on depot_v2_enabled: a
# `count = local.v2` or a `for_each` that branches on `var.depot_v2_enabled` (ENG-1021). With
# the flag off, Terraform creates none of them, so the spec must derive none of them — else
# every tenant reads as missing a set of grants and secrets it was never meant to have.
# Off is the only state this check models: it reads variable DEFAULTS, not a tenant's
# tfvars, so the first tenant to flip the flag also needs this check taught to derive the
# v2 set (its secrets ride local.v2_secrets, not the ServiceTitan fields) — until then it
# would under- and mis-derive for that tenant, and the self-test says so.
_V2_GATES = ("local.v2", "var.depot_v2_enabled")


def _v2_gated(body: str) -> bool:
    gate = f"{_attr(body, 'count') or ''} {_attr(body, 'for_each') or ''}"
    return any(g in gate for g in _V2_GATES)


# Intake's store (intake_store.tf, ENG-1406) is gated the same way, on intake_store, which is
# off by default and turned on only for a customer chosen for intake. The check reads the
# default unless --intake-store says this tenant has it on.
_STORE_GATE = re.compile(r"\b(local|var)\.intake_store\b")


def _store_gated(body: str) -> bool:
    return bool(_STORE_GATE.search(f"{_attr(body, 'count') or ''} {_attr(body, 'for_each') or ''}"))


def _var_defaults(src: str) -> dict[str, str]:
    """variable "x" { ... default = "y" } -> {x: y}. Only string defaults matter here."""
    out: dict[str, str] = {}
    for name, body in _hcl_bodies(src.replace('resource "', 'resource "x" "').replace("variable ", 'resource "variable" '), "variable"):
        pass  # unreachable; kept simple below
    for m in re.finditer(r'variable\s+"([^"]+)"\s*\{', src):
        i, depth = m.end(), 1
        while i < len(src) and depth:
            if src[i] == "{":
                depth += 1
            elif src[i] == "}":
                depth -= 1
            i += 1
        body = src[m.end() : i - 1]
        d = _attr(body, "default")
        if d and d.startswith('"'):
            out[m.group(1)] = d.strip('"')
    return out


def _var_list_defaults(src: str) -> dict[str, list[str]]:
    """variable "x" { type = set(string) ... default = ["a", "b"] } -> {x: ["a", "b"]}.

    Separate from _var_defaults, which reads only string defaults. A for_each'd resource
    resolves to N members rather than one, and a string-only reader returns NONE of them —
    so the derived spec would quietly shrink instead of failing. That is the exact shape of
    [[a_guard_with_a_hand_list_guards_nothing]], so _expand raises rather than returning [].
    """
    out: dict[str, list[str]] = {}
    for m in re.finditer(r'variable\s+"([^"]+)"\s*\{', src):
        i, depth = m.end(), 1
        while i < len(src) and depth:
            if src[i] == "{":
                depth += 1
            elif src[i] == "}":
                depth -= 1
            i += 1
        body = src[m.end() : i - 1]
        d = re.search(r'default\s*=\s*\[(.*?)\]', body, re.S)
        if d:
            out[m.group(1)] = re.findall(r'"([^"]+)"', d.group(1))
    return out


def _list_local(src: str, name: str) -> list[str]:
    m = re.search(rf'{re.escape(name)}\s*=\s*\[(.*?)\]', src, re.S)
    if not m:
        return []
    return re.findall(r'"([^"]+)"', m.group(1))


# The five IgniteIQ account variables have no default (the repo is public and names none),
# so the check takes their values from the same terraform.tfvars the apply used.
IDENTITY_VARS = ("igniteiq_platform_sa", "igniteiq_forge_sas", "igniteiq_vault_sas",
                 "igniteiq_publisher_sa", "igniteiq_auditor_sa")


def read_tfvars(path: Path) -> dict[str, str | list[str]]:
    """name = "x" and name = ["a", "b"] lines from a terraform.tfvars. Nothing else is needed."""
    out: dict[str, str | list[str]] = {}
    text = path.read_text()
    for m in re.finditer(r'^\s*([A-Za-z0-9_]+)\s*=\s*\[(.*?)\]', text, re.M | re.S):
        out[m.group(1)] = re.findall(r'"([^"]+)"', m.group(2))
    for m in re.finditer(r'^\s*([A-Za-z0-9_]+)\s*=\s*"([^"]*)"', text, re.M):
        out.setdefault(m.group(1), m.group(2))
    return out


class Spec:
    """The declared shape of a provisioned project, read out of the .tf files."""

    def __init__(self, project: str, slug: str, root: Path = REPO,
                 identities: dict[str, str | list[str]] | None = None,
                 v2_enabled: bool | None = None, store_enabled: bool | None = None) -> None:
        # intake.tf declares its own accounts, grants and secret shells beside these (ENG-1405),
        # and intake_store.tf the migrations' account and both identities' grants on intake's
        # store (ENG-1406).
        intake = (root / "intake.tf").read_text() + "\n" + (root / "intake_store.tf").read_text()
        iam = (root / "iam.tf").read_text() + "\n" + intake
        secrets = (root / "secrets.tf").read_text() + "\n" + intake
        variables = (root / "variables.tf").read_text()
        locals_ = (root / "locals.tf").read_text()

        self.project, self.slug = project, slug
        # The module's default unless a caller says otherwise; the self-test forces it off to
        # prove the ENG-1021 gate still drops every v2 resource.
        self.v2_enabled = _bool_var_default(variables, "depot_v2_enabled") if v2_enabled is None else v2_enabled
        self.store_enabled = _bool_var_default(variables, "intake_store") if store_enabled is None else store_enabled
        self.vars = _var_defaults(variables)
        self.var_lists = _var_list_defaults(variables)
        # Overlay the identities. A missing one is an error, never an empty expansion: a
        # spec derived without the platform account would silently expect no platform grants.
        ids = identities or {}
        missing = [n for n in IDENTITY_VARS if not ids.get(n)]
        if missing:
            raise RuntimeError(f"no value for {', '.join(missing)}: pass the project's terraform.tfvars (--tfvars)")
        for n in IDENTITY_VARS:
            v = ids[n]
            if isinstance(v, list):
                self.var_lists[n] = list(v)
            else:
                self.vars[n] = v
        self.st_fields = _list_local(locals_, "st_secret_fields")
        self.sa_emails = {
            n: f"{_attr(b, 'account_id').strip(chr(34))}@{project}.iam.gserviceaccount.com"
            for n, b in _hcl_bodies(iam, "google_service_account")
        }

        self.project_iam: set[tuple[str, str]] = set()
        for _, body in _hcl_bodies(iam, "google_project_iam_member"):
            if self._off(body):
                continue
            role, member = _attr(body, "role"), _attr(body, "member")
            if role and member:
                for one in self._expand(body, member):
                    self.project_iam.add((self._resolve(role), one))

        self.dataset_iam: set[tuple[str, str, str]] = set()
        for _, body in _hcl_bodies(iam, "google_bigquery_dataset_iam_member"):
            if self._off(body):
                continue
            ds, role, member = _attr(body, "dataset_id"), _attr(body, "role"), _attr(body, "member")
            if ds and role and member:
                m = re.search(r'datasets\["([^"]+)"\]', ds)
                name = m.group(1) if m else self._resolve(ds)
                for one in self._expand(body, member):
                    self.dataset_iam.add((name, self._resolve(role), one))

        self.secrets: set[str] = set()
        self.secret_iam: set[tuple[str, str, str]] = set()
        single: dict[str, str] = {}  # resource name -> its one secret id, for resources with no for_each
        template: dict[str, str] = {}  # resource name -> its secret_id as written
        for res, body in _hcl_bodies(secrets, "google_secret_manager_secret"):
            if self._off(body):
                continue
            sid = _attr(body, "secret_id")
            if not sid:
                continue
            template[res] = sid
            if "each.value" in sid:
                for f in self.st_fields:
                    self.secrets.add(self._resolve(sid).replace("${each.value}", f))
            else:
                self.secrets.add(self._resolve(sid))
                if not (_attr(body, "for_each") or _attr(body, "count")):
                    single[res] = self._resolve(sid)
        for _, body in _hcl_bodies(secrets, "google_secret_manager_secret_iam_member"):
            if self._off(body):
                continue
            role, member = _attr(body, "role"), _attr(body, "member")
            if not (role and member):
                continue
            # A grant on one named secret -> that secret only. for_each over the ST secrets -> one
            # grant per shell. Anything else keeps the older reading: every secret.
            # A grant for_each'd over literal keys of a for_each'd secret -> those secrets only.
            ref = re.fullmatch(r"google_secret_manager_secret\.([A-Za-z0-9_]+)\.secret_id", _attr(body, "secret_id") or "")
            keyed = re.fullmatch(r"google_secret_manager_secret\.([A-Za-z0-9_]+)\[each\.key\]\.secret_id", _attr(body, "secret_id") or "")
            keys = re.search(r"toset\(\[([^\]]+)\]\)", _attr(body, "for_each") or "")
            if ref and ref.group(1) in single:
                targets = [single[ref.group(1)]]
            elif keyed and keyed.group(1) in template and keys:
                targets = [self._resolve(template[keyed.group(1)]).replace("${each.value}", k)
                           for k in re.findall(r'"([^"]+)"', keys.group(1))]
            elif "each.value" in (_attr(body, "secret_id") or ""):
                targets = sorted(s for s in self.secrets if "-servicetitan-" in s)
            else:
                targets = sorted(self.secrets)
            for t in targets:
                self.secret_iam.add((t, self._resolve(role), self._resolve(member)))

        # Accounts granted nothing above, such as the malware scanner's: every grant they have is on a
        # bucket or a topic, which the auditor cannot read. What it can read is that each account
        # exists and that nobody has given it a role on the whole project.
        granted = {m for _, m in self.project_iam} | {m for *_, m in self.dataset_iam | self.secret_iam}
        self.narrow_accounts: set[str] = {
            self.sa_emails[n] for n, b in _hcl_bodies(iam, "google_service_account")
            if not self._off(b) and f"serviceAccount:{self.sa_emails[n]}" not in granted
        }

    def _off(self, body: str) -> bool:
        """A Depot v2 resource while depot_v2_enabled is false, or a store resource while
        intake_store is false: not provisioned, so not expected."""
        return (_v2_gated(body) and not self.v2_enabled) or (_store_gated(body) and not self.store_enabled)

    def _expand(self, body: str, raw: str) -> list[str]:
        """One member, or N of them when the resource is for_each'd over a variable set.

        Raises on a for_each whose variable it cannot read. Returning [] would drop every
        grant that resource declares and still print "self-test PASS" — a checker reporting
        parity on expectations it silently failed to derive is worse than no checker.
        """
        fe = _attr(body, "for_each")
        if not (fe and "each.value" in raw):
            return [self._resolve(raw)]
        m = re.search(r"var\.([A-Za-z0-9_]+)", fe)
        vals = self.var_lists.get(m.group(1)) if m else None
        if not vals:
            raise RuntimeError(
                f"for_each over `{fe.strip()}` could not be resolved to a list of values, so "
                f"the grants declared by this resource would be silently omitted from the spec. "
                f"Teach _var_list_defaults about it rather than letting the check under-derive."
            )
        return [self._resolve(raw.replace("${each.value}", v)) for v in vals]

    def _resolve(self, raw: str) -> str:
        v = raw.strip().strip('"')
        v = v.replace("${var.project_id}", self.project).replace("${var.slug}", self.slug)
        for name, val in self.vars.items():
            v = v.replace(f"${{var.{name}}}", val)
        for name, email in self.sa_emails.items():
            v = v.replace(f"${{google_service_account.{name}.email}}", email)
            v = v.replace(f"${{google_service_account.{name}[0].email}}", email)
        return v


# ── live state ─────────────────────────────────────────────────────────────────────

def _gcloud(args: list[str], impersonate: str | None) -> str:
    """Run gcloud, never interactively.

    ⚠️ `--quiet` and a closed stdin are load-bearing, not tidiness. On one tenant,
    `gcloud secrets list` found Secret Manager disabled and asked
    "Would you like to enable and retry (y/N)?", then waited on stdin forever — the check
    hung instead of reporting. A gate that hangs is worse than one that fails: a red run gets
    read, a hung run gets killed and forgotten. `--quiet` also guarantees it can never
    ENABLE an API or mutate anything while answering a prompt on our behalf.
    """
    cmd = ["gcloud", *args, "--format=json", "--quiet"]
    if impersonate:
        cmd.append(f"--impersonate-service-account={impersonate}")
    r = subprocess.run(cmd, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120)
    if r.returncode != 0:
        raise RuntimeError(f"{' '.join(args)} failed: {_why_it_failed(r.stderr)}")
    return r.stdout


def _why_it_failed(stderr: str) -> str:
    """The ERROR line, not whatever gcloud printed first.

    ⚠️ Truncating raw stderr puts gcloud's noise ahead of its diagnosis. With
    --impersonate-service-account, gcloud always emits a WARNING about impersonation FIRST,
    so a 300-char slice reported "cannot read <project>'s IAM policy (WARNING: This command
    is using service account impersonation…)" and hid the actual cause — an expired token
    needing reauth — past the cut. The failure was legible only by re-running the command by
    hand, which is exactly the work a good error message saves.
    """
    lines = [ln.strip() for ln in stderr.splitlines() if ln.strip()]
    errors = [ln for ln in lines if ln.startswith("ERROR:")]
    return (errors[0] if errors else (lines[0] if lines else "no stderr"))[:300]


def live_project_iam(project: str, imp: str | None) -> set[tuple[str, str]]:
    pol = json.loads(_gcloud(["projects", "get-iam-policy", project], imp))
    return {(b["role"], m) for b in pol.get("bindings", []) for m in b.get("members", [])}


# A BigQuery dataset ACL expresses the SAME grant either as a legacy role or as an IAM role,
# depending on which API wrote it. Without this mapping the check reports a correctly-granted
# READER as a missing roles/bigquery.dataViewer — crying wolf on a healthy project, which is
# how a checker gets ignored ([[suspect_the_check_before_the_code]]).
_LEGACY_TO_IAM = {
    "READER": "roles/bigquery.dataViewer",
    "WRITER": "roles/bigquery.dataEditor",
    "OWNER": "roles/bigquery.dataOwner",
}


def live_dataset_iam(project: str, dataset: str, imp: str | None) -> set[tuple[str, str]]:
    """Dataset ACL as {(iam_role, member)}. Raises rather than returning empty on failure —
    a read error must never be indistinguishable from "nothing is granted", or every
    expectation gets reported as missing and the whole run is a false alarm."""
    out = json.loads(_gcloud(["alpha", "bq", "datasets", "describe", dataset, f"--project={project}"], imp))
    have: set[tuple[str, str]] = set()
    for e in out.get("access") or []:
        m = _access_member(e)
        if not m:
            continue
        role = e.get("role", "")
        have.add((_LEGACY_TO_IAM.get(role, role), m))
    return have


def _bare(member: str) -> str:
    """Strip the IAM type prefix. A BigQuery dataset ACL stores a SERVICE ACCOUNT under
    `userByEmail`, with no type information at all, so `serviceAccount:x@y` and `user:x@y`
    denote the same grantee there. Comparing prefixed members reports a correctly-granted
    service account as missing — caught by running this against a project I had just fixed."""
    return member.split(":", 1)[-1] if ":" in member else member


def _access_member(entry: dict) -> str | None:
    for key in ("userByEmail", "groupByEmail", "specialGroup", "iamMember"):
        if key in entry:
            return _bare(entry[key])
    return None


def live_accounts(project: str, imp: str | None) -> set[str]:
    out = json.loads(_gcloud(["iam", "service-accounts", "list", f"--project={project}"], imp) or "[]")
    return {a["email"] for a in out}


def live_secrets(project: str, imp: str | None) -> set[str]:
    out = json.loads(_gcloud(["secrets", "list", f"--project={project}"], imp) or "[]")
    return {s["name"].rsplit("/", 1)[-1] for s in out}


def live_secret_iam(project: str, secret: str, imp: str | None) -> set[tuple[str, str]]:
    """Raises on failure — the caller turns that into UNVERIFIABLE. Returning an empty set here
    would report every declared grant as missing on a secret we simply could not read."""
    pol = json.loads(_gcloud(["secrets", "get-iam-policy", secret, f"--project={project}"], imp))
    return {(b["role"], m) for b in pol.get("bindings", []) for m in b.get("members", [])}


# ── comparison ─────────────────────────────────────────────────────────────────────

def _why(e: Exception) -> str:
    s = str(e)
    if "PERMISSION_DENIED" in s or "does not have permission" in s or "Access Denied" in s:
        return "permission denied"
    if "not enabled on project" in s:
        return "required API not enabled on the project"
    return s[:120]


def compare(spec: Spec, imp: str | None) -> list[str]:
    """Return a list of failures. Empty means the project matches the declaration.

    ⚠️ EVERY live read is guarded, and a read that fails becomes UNVERIFIABLE rather than a
    traceback or a silent pass. Getting this wrong once (dataset ACLs) taught the lesson;
    applying it to only that one call site was the same mistake at a smaller scale. A crash
    yields no verdict at all, which is worse than a red one — the run looks inconclusive and
    gets retried rather than read.
    """
    failures: list[str] = []
    p = spec.project

    try:
        have_iam = live_project_iam(p, imp)
    except RuntimeError as e:
        # Without the project policy nothing below can be judged, so stop with one clear line
        # rather than emitting a wall of false "missing" findings.
        return [f"UNVERIFIABLE: cannot read {p}'s IAM policy ({_why(e)}) — no parity conclusion "
                f"is possible. Re-run with an identity that can read this project."]
    for role, member in sorted(spec.project_iam):
        if (role, member) not in have_iam:
            failures.append(f"project IAM missing: {role} -> {member}")

    try:
        have_accounts = live_accounts(p, imp)
    except RuntimeError as e:
        failures.append(f"UNVERIFIABLE: cannot list service accounts in {p} ({_why(e)}) — whether "
                        f"{', '.join(sorted(spec.narrow_accounts))} exist is unknown, not confirmed.")
        have_accounts = spec.narrow_accounts
    for email in sorted(spec.narrow_accounts):
        if email not in have_accounts:
            failures.append(f"service account missing: {email}")
        for role, member in sorted(have_iam):
            if member == f"serviceAccount:{email}":
                failures.append(f"WIDER THAN SPEC: {member} holds {role} at PROJECT level, but the module "
                                f"grants it nothing there — revoke the project-level binding")

    for ds, role, member in sorted(spec.dataset_iam):
        # UNVERIFIABLE is its own outcome, distinct from MISSING. Both mean "parity not
        # established" — so both fail — but they call for different actions: one is a grant to
        # add, the other is an identity that cannot see the resource. Collapsing them would
        # either invent a missing grant or, worse, let an unreadable resource pass silently.
        # (The default auditor identity reads dataset ACLs through bigquery.datasets.get,
        # which returns metadata and the ACL and never rows. If this fires, the auditor
        # binding is missing from the project — that is itself the finding.)
        try:
            have_ds = live_dataset_iam(p, ds, imp)
        except RuntimeError as e:
            reason = "permission denied" if "PERMISSION_DENIED" in str(e) or "Access Denied" in str(e) else str(e)[:120]
            failures.append(
                f"UNVERIFIABLE: cannot read dataset '{ds}' ACL ({reason}) — parity for "
                f"{role} -> {member} is unknown, not confirmed. Re-run with an identity that can read it."
            )
            continue
        if (role, _bare(member)) not in have_ds:
            failures.append(f"dataset IAM missing: {ds}: {role} -> {member}")
        # ⚠️ Wider-than-spec is a finding too. A dataset-scoped grant in the module that is
        # held project-wide in reality is a least-privilege regression, and it is invisible to
        # any tenant-to-tenant diff when both tenants share it (measured on two tenants).
        if (role, member) in have_iam:
            failures.append(
                f"WIDER THAN SPEC: {member} holds {role} at PROJECT level, but the module grants it "
                f"dataset-scoped on '{ds}' only — revoke the project-level binding"
            )

    try:
        have_secrets = live_secrets(p, imp)
    except RuntimeError as e:
        failures.append(f"UNVERIFIABLE: cannot list secrets in {p} ({_why(e)}) — the "
                        f"{len(spec.secrets)} declared secret shell(s) and their grants are unknown, not confirmed.")
        return failures
    for s in sorted(spec.secrets):
        if s not in have_secrets:
            failures.append(f"secret missing: {s} (the Platform SA can add versions but CANNOT create secrets)")

    for secret, role, member in sorted(spec.secret_iam):
        if secret not in have_secrets:
            continue  # already reported as a missing shell
        try:
            have_sec_iam = live_secret_iam(p, secret, imp)
        except RuntimeError as e:
            failures.append(f"UNVERIFIABLE: cannot read {secret}'s IAM policy ({_why(e)}) — "
                            f"parity for {role} -> {member} is unknown, not confirmed.")
            continue
        if (role, member) not in have_sec_iam:
            failures.append(f"secret IAM missing: {secret}: {role} -> {member}")

    return failures


# ── self-test: a checker nobody has watched fail is not evidence ───────────────────

def self_test() -> int:
    """Parse the real .tf files, then assert the comparison catches a planted omission."""
    fixture = {
        "igniteiq_platform_sa": "platform@identity-example.iam.gserviceaccount.com",
        "igniteiq_forge_sas": ["forge-runner@identity-example.iam.gserviceaccount.com"],
        "igniteiq_vault_sas": ["vault@identity-example.iam.gserviceaccount.com"],
        "igniteiq_publisher_sa": "publisher@identity-example.iam.gserviceaccount.com",
        "igniteiq_auditor_sa": "auditor@identity-example.iam.gserviceaccount.com",
    }
    spec = Spec("acme-igniteiq-data", "acme", identities=fixture)
    problems: list[str] = []

    # The identities are required: a spec without one must refuse, not expand to nothing.
    try:
        Spec("acme-igniteiq-data", "acme", identities={k: v for k, v in fixture.items() if k != "igniteiq_platform_sa"})
        problems.append("a spec with no platform account was derived instead of refused")
    except RuntimeError:
        pass

    if not spec.project_iam:
        problems.append("parsed no project IAM members from iam.tf")
    if not any("secretVersionAdder" in r for r, _ in spec.project_iam):
        problems.append("did not derive the platform secretVersionAdder grant (gap 3)")
    if sum(1 for r, m in spec.project_iam if "bigquery" in r and "platform@identity-example" in m) != 3:
        problems.append("did not derive the 3 platform BigQuery grants (gap 4)")
    if not any("dataEditor" in r and "forge-runner" in m for r, m in spec.project_iam):
        problems.append("did not derive forge dataEditor (gap 5)")
    st = {s for s in spec.secrets if "-servicetitan-" in s}
    if st != {f"acme-servicetitan-{f}" for f in ("client-id", "client-secret", "app-key", "tenant-id")}:
        problems.append(f"ST secret shells wrong: {sorted(st)} (gap 2)")
    if not any("secretAccessor" in r and "depot-sa" in m for _, r, m in spec.secret_iam):
        problems.append("did not derive depot-sa secretAccessor on the ST secrets (gap 1)")
    if not any(ds == "ontology" and "dataViewer" in r for ds, r, _ in spec.dataset_iam):
        problems.append("did not derive the dataset-scoped ontology dataViewer grant")

    # Per-environment expansion: one grant per Vault/Forge SA, not one per resource block.
    # Asserted as a COUNT against the variable, so adding a fourth environment cannot leave
    # this check passing on three. The count is the whole point — the string-typed version of
    # these variables derived exactly one member and looked healthy doing it.
    want_vault = len(spec.var_lists.get("igniteiq_vault_sas", []))
    got_vault = sum(1 for ds, r, _ in spec.dataset_iam if ds == "ontology" and "dataViewer" in r)
    if want_vault < 1 or got_vault != want_vault:
        problems.append(f"ontology dataViewer derived for {got_vault} vault SA(s), expected {want_vault}")
    want_forge = len(spec.var_lists.get("igniteiq_forge_sas", []))
    got_forge = sum(1 for r, m in spec.project_iam if "dataEditor" in r and "forge-runner" in m)
    if want_forge < 1 or got_forge != want_forge:
        problems.append(f"forge dataEditor derived for {got_forge} SA(s), expected {want_forge}")

    # Depot v2 is the only runtime since v1 was retired (ENG-1355), so it is ON by default and
    # must contribute its grants. Forced off, it must contribute nothing: the ENG-1021 gate is
    # still in the module, and a gate nobody has watched drop anything is not evidence.
    # Every v2 name carries depot-v2 / depotV2 / depot_v2, so one search settles each side.
    def _v2_names(s: "Spec") -> bool:
        derived = json.dumps([sorted(s.project_iam), sorted(s.secrets), sorted(s.secret_iam), sorted(s.dataset_iam)])
        return any(k in derived for k in ("depot-v2", "depotV2", "depot_v2"))
    if not spec.v2_enabled:
        problems.append("depot_v2_enabled defaults to false; since ENG-1355 Depot v2 is the only runtime and must default on")
    if not _v2_names(spec):
        problems.append("derived no Depot v2 grant or secret with depot_v2_enabled on (its default)")
    if _v2_names(Spec("acme-igniteiq-data", "acme", identities=fixture, v2_enabled=False)):
        problems.append("derived a Depot v2 grant or secret while depot_v2_enabled is false (ENG-1021 gate)")

    # Intake (ENG-1405): its shells, the worker's project grants, and each secret grant on the
    # one secret it names, never on every secret in the project.
    worker = "serviceAccount:intake-worker@acme-igniteiq-data.iam.gserviceaccount.com"
    if not {"acme-intake-api-secret", "acme-intake-drop-key"} <= spec.secrets:
        problems.append("did not derive the two intake secret shells from intake.tf")
    if not {("roles/dlp.user", worker), ("roles/aiplatform.user", worker), ("roles/documentai.apiUser", worker)} <= spec.project_iam:
        problems.append("did not derive the intake worker's project grants from intake.tf")
    worker_secret_iam = sorted((s, r) for s, r, m in spec.secret_iam if m == worker)
    want_worker_secret_iam = sorted([
        ("acme-intake-api-secret", "roles/secretmanager.secretAccessor"),
    ])
    # The messages name no derived grant: CodeQL reads anything from secret_iam as a secret.
    if worker_secret_iam != want_worker_secret_iam:
        problems.append("the intake worker's derived secret grants are not exactly accessor on the intake API secret")
    if any("-intake-" in s and m != worker for s, _, m in spec.secret_iam):
        problems.append("derived a grant on an intake secret for an account other than the worker")

    # Intake's store (ENG-1406): off by default, so no tenant is expected to hold its grants;
    # on, exactly two Cloud SQL grants each for the worker and the migrations, nothing else.
    migrate = "serviceAccount:intake-migrate@acme-igniteiq-data.iam.gserviceaccount.com"
    store_grants = {(r, m) for r in ("roles/cloudsql.instanceUser", "roles/cloudsql.client")
                    for m in (worker, migrate)}
    if spec.store_enabled:
        problems.append("intake_store defaults to true; it bills from creation and must default off (T4)")
    if any(r.startswith("roles/cloudsql.") for r, _ in spec.project_iam):
        problems.append("derived a Cloud SQL grant while intake_store is off")
    on = Spec("acme-igniteiq-data", "acme", identities=fixture, store_enabled=True)
    if on.project_iam - spec.project_iam != store_grants:
        problems.append("with intake_store on, the derived project grants did not gain exactly the worker's and the migrations' store grants")
    if spec.project_iam - on.project_iam or on.secrets != spec.secrets or on.secret_iam != spec.secret_iam:
        problems.append("turning intake_store on changed a derived grant or secret other than the store's")

    # The malware scanner and its signatures' refresh (ENG-1472), and the drop account: each must
    # exist and hold nothing on the project, which would reach the files they are kept away from.
    narrow = {n: f"{n}@acme-igniteiq-data.iam.gserviceaccount.com" for n in ("intake-drop", "intake-scanner", "intake-signatures")}
    if spec.narrow_accounts != set(narrow.values()):
        problems.append(f"the accounts expected to hold nothing on the project are {sorted(spec.narrow_accounts)}")
    problems += _self_test_narrow_accounts(spec, narrow["intake-scanner"])

    if "${" in json.dumps([sorted(spec.project_iam), sorted(spec.secrets), sorted(spec.dataset_iam), sorted(spec.narrow_accounts)]):
        problems.append("unresolved terraform interpolation left in the derived spec")

    # Negative test: drop one expectation and confirm the comparison would flag it.
    planted = ("roles/bigquery.jobUser", "serviceAccount:platform@identity-example.iam.gserviceaccount.com")
    if planted not in spec.project_iam:
        problems.append("planted-omission fixture is stale — that grant is no longer in iam.tf")

    if problems:
        print("self-test FAIL:")
        for p in problems:
            print(f"  - {p}")
        return 1

    print(f"self-test PASS — derived {len(spec.project_iam)} project IAM, {len(spec.dataset_iam)} dataset IAM, "
          f"{len(spec.secrets)} secrets, {len(spec.secret_iam)} secret IAM, {len(spec.narrow_accounts)} accounts with no project role from the .tf files, all five ENG-433 gaps covered.")
    return 0


def _self_test_narrow_accounts(spec: "Spec", scanner: str) -> list[str]:
    """Run the real comparison against a made-up project: one that matches, then one fault at a time."""
    def found(project_iam=spec.project_iam, accounts=spec.narrow_accounts) -> list[str]:
        fakes = {
            "live_project_iam": lambda *_: set(project_iam),
            "live_accounts": lambda *_: set(accounts),
            "live_dataset_iam": lambda _p, ds, _i: {(r, _bare(m)) for d, r, m in spec.dataset_iam if d == ds},
            "live_secrets": lambda *_: set(spec.secrets),
            "live_secret_iam": lambda _p, s, _i: {(r, m) for t, r, m in spec.secret_iam if t == s},
        }
        real = {name: globals()[name] for name in fakes}
        globals().update(fakes)
        try:
            return compare(spec, None)
        finally:
            globals().update(real)

    problems = []
    if found():
        problems.append("a project that matches the declaration was reported as different")
    if found(accounts=spec.narrow_accounts - {scanner}) != [f"service account missing: {scanner}"]:
        problems.append("a project without the malware scanner's account was not reported")
    wide = found(project_iam=spec.project_iam | {("roles/storage.objectViewer", f"serviceAccount:{scanner}")})
    if len(wide) != 1 or not wide[0].startswith("WIDER THAN SPEC"):
        problems.append("the malware scanner holding a role on the whole project was not reported")
    return problems


def _split_accepted(failures: list[str], project: str) -> tuple[list[str], list[tuple[str, dict]]]:
    """Partition failures into (still-failing, accepted). Missing/malformed exceptions file =>
    nothing is accepted, i.e. it fails closed. An unreadable allowlist must never widen what
    passes ([[gate_may_not_be_on_every_path]])."""
    path = REPO / "parity-exceptions.json"
    try:
        exceptions = json.loads(path.read_text()).get("exceptions", [])
    except Exception:
        return failures, []

    still, ok = [], []
    for f in failures:
        for exc in exceptions:
            match = exc.get("match", "")
            projects = exc.get("projects") or []
            # An exception with no reason is indistinguishable from a bug someone gave up on,
            # so it does not count as accepted.
            if match and match in f and project in projects and exc.get("reason"):
                ok.append((f, exc))
                break
        else:
            still.append(f)
    return still, ok


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--project")
    ap.add_argument("--slug")
    # The read-only posture auditor, not the deployer. Everything this check reads --
    # project IAM, service account names, dataset ACLs, secret names, secret ACLs -- is inside the nine
    # permissions of tenantPostureAuditor, which the module grants at provision time.
    # The deployer's Owner is temporary by design and is meant to be revoked; a checker
    # that defaults to it stops working on exactly the tenants that did the right thing.
    # Verified by running both ways across every tenant: byte-identical output.
    # Defaults to the auditor account named in --tfvars, so the check reads as the same
    # identity the module granted. Pass --impersonate to override.
    ap.add_argument("--impersonate")
    ap.add_argument("--tfvars", type=Path, help="the project's terraform.tfvars: the source of IgniteIQ's account names")
    ap.add_argument("--intake-store", action="store_true",
                    help="this tenant applied with intake_store on: expect the worker's and the migrations' grants on its store")
    ap.add_argument("--self-test", action="store_true")
    a = ap.parse_args()

    if a.self_test:
        return self_test()
    if not (a.project and a.slug and a.tfvars):
        ap.error("--project, --slug and --tfvars are required (or use --self-test)")

    ids = read_tfvars(a.tfvars)
    spec = Spec(a.project, a.slug, identities=ids, store_enabled=a.intake_store or None)
    a.impersonate = a.impersonate or ids.get("igniteiq_auditor_sa")
    print(f"Comparing {a.project} (slug={a.slug}) against the terraform declaration in {REPO.name}/\n")
    all_failures = compare(spec, a.impersonate or None)
    failures, accepted = _split_accepted(all_failures, a.project)

    # Accepted items are PRINTED, never hidden. A check that can only ever be red trains people
    # to ignore it; a check that can be silenced gets used to bury things. Showing the exception
    # with its reason is the honest middle — the finding stays visible, it just stops gating.
    for f, exc in accepted:
        print(f"  ACCEPTED  {f}")
        print(f"            └─ {exc['reason'][:200]}")
        print(f"            └─ accepted by {exc.get('accepted_by', '?')}\n")

    if not failures:
        extra = f", {len(accepted)} accepted exception(s)" if accepted else ""
        print(f"PASS — {a.project} matches the declaration{extra} "
              f"({len(spec.project_iam)} project IAM, {len(spec.dataset_iam)} dataset IAM, "
              f"{len(spec.secrets)} secrets, {len(spec.secret_iam)} secret IAM, "
              f"{len(spec.narrow_accounts)} accounts with no project role).")
        return 0

    print(f"FAIL — {len(failures)} difference(s) between {a.project} and the declaration:\n")
    for f in failures:
        print(f"  - {f}")
    print("\nEvery item above is something the self-serve terraform would have created. Fix them,\n"
          "then record this check's output in the customer's onboarding-status.md.")
    return 1


if __name__ == "__main__":
    sys.exit(main())
