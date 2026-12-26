"""Authorize the revision before giving a staging VM its lane's Vault token."""
import http.client
import json
import re
import ssl
from pathlib import Path
from urllib.parse import urlsplit


ROLES = {
    "ios-e2e-staging": "mobile-staging-e2e",
    "android-e2e-staging": "mobile-staging-e2e",
    "android-deploy-staging": "mobile-staging-android",
    "ios-deploy-staging": "mobile-staging-ios",
    "deploy-staging": "mobile-staging-ios",
}
REPOSITORY = "cgholdings/mobile-app"
ISSUER = "mobile-staging-agent"
ENROLLMENT = Path(__file__).parent / "secrets" / ISSUER / "enrollment.json"


class AuthorizationError(Exception):
    """Safe to report to the dispatcher."""


def _request(host, path, *, headers=None, data=None, ca=None):
    conn = http.client.HTTPSConnection(host, context=ssl.create_default_context(cafile=ca), timeout=20)
    try:
        if data is None:
            conn.request("GET", path, headers=headers or {})
        else:
            conn.request("POST", path, json.dumps(data), {"Content-Type": "application/json", **(headers or {})})
        response = conn.getresponse()
        if response.status != 200:
            raise AuthorizationError(f"Staging authorization failed for {host} (HTTP {response.status})")
        return json.load(response)
    finally:
        conn.close()


def _authorized(job, role):
    sha, pr = job["ref"], job["staging_pr"]
    if job["repo"] != f"https://github.com/{REPOSITORY}" or not re.fullmatch("[0-9a-f]{40}", sha):
        return False
    if not job.get("github_token") or bool(job.get("match_token")) != (role == "mobile-staging-ios"):
        return False
    github = {"Authorization": f"Bearer {job['github_token']}", "User-Agent": "mobile-build-agent"}
    if pr == "":
        ref = _request("api.github.com", f"/repos/{REPOSITORY}/git/ref/heads/main", headers=github)
        if ref["object"]["sha"] != sha:
            raise AuthorizationError("Staging revision differs from current main. Check the latest build.")
        return True
    if role != "mobile-staging-e2e" or not re.fullmatch("[1-9][0-9]*", pr):
        return False
    pull = _request("api.github.com", f"/repos/{REPOSITORY}/pulls/{pr}", headers=github)
    return (pull["state"] == "open" and pull["base"]["ref"] == "main"
            and pull["head"]["repo"]["full_name"] == REPOSITORY and pull["head"]["sha"] == sha
            and "e2e:merge" in {label["name"] for label in pull["labels"]})


def _login(host, ca, role, role_id, secret_id, max_ttl):
    auth = _request(host, "/v1/auth/approle/login", ca=ca, data={
        "role_id": role_id, "secret_id": secret_id,
    })["auth"]
    if not auth["client_token"] or set(auth["policies"]) - {"default"} != {role} or not 0 < auth["lease_duration"] <= max_ttl:
        raise AuthorizationError(f"Unexpected Vault policy or lease for {role}")
    return auth["client_token"]


def vault_token(job, address, ca):
    role = ROLES[job["make_target"]]
    if not _authorized(job, role):
        raise AuthorizationError("Unapproved staging repository, lane or revision")
    url = urlsplit(address)
    if url.scheme != "https" or url.path not in ("", "/") or url.username or url.query or url.fragment:
        raise AuthorizationError("Staging Vault requires an HTTPS origin")
    try:
        enrollment = json.loads(ENROLLMENT.read_text())
    except (OSError, ValueError):
        raise AuthorizationError("Staging Vault enrollment unavailable") from None

    host = url.netloc
    issuer = _login(host, ca, ISSUER, enrollment["role_id"], enrollment["secret_id"], 60)
    headers = {"X-Vault-Token": issuer}
    path = f"/v1/auth/approle/role/{role}"
    role_id = _request(host, path + "/role-id", headers=headers, ca=ca)["data"]["role_id"]
    issued = _request(host, path + "/secret-id", headers=headers, ca=ca, data={})["data"]
    if issued["secret_id_num_uses"] != 1 or not 0 < issued["secret_id_ttl"] <= 60:
        raise AuthorizationError("Expected a single-use staging credential")
    return _login(host, ca, role, role_id, issued["secret_id"], 3600)
