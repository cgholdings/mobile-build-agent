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


class AuthorizationError(Exception):
    """Safe to report to the dispatcher."""


def _request(host, path, *, token=None, login=None, ca=None):
    conn = http.client.HTTPSConnection(host, context=ssl.create_default_context(cafile=ca), timeout=20)
    try:
        if login is None:
            conn.request("GET", path, headers={"Authorization": f"Bearer {token}", "User-Agent": "mobile-build-agent"})
        else:
            conn.request("POST", path, json.dumps(login), {"Content-Type": "application/json"})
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
    if pr == "":
        ref = _request("api.github.com", f"/repos/{REPOSITORY}/git/ref/heads/main", token=job["github_token"])
        return ref["object"]["sha"] == sha
    if role != "mobile-staging-e2e" or not re.fullmatch("[1-9][0-9]*", pr):
        return False
    pull = _request("api.github.com", f"/repos/{REPOSITORY}/pulls/{pr}", token=job["github_token"])
    return (pull["state"] == "open" and pull["base"]["ref"] == "main"
            and pull["head"]["repo"]["full_name"] == REPOSITORY and pull["head"]["sha"] == sha
            and "e2e:merge" in {label["name"] for label in pull["labels"]})


def vault_token(job, address, ca):
    role = ROLES[job["make_target"]]
    if not _authorized(job, role):
        raise AuthorizationError("Unapproved staging repository, lane or revision")
    url = urlsplit(address)
    if url.scheme != "https" or url.path not in ("", "/") or url.username or url.query or url.fragment:
        raise AuthorizationError("Staging Vault requires an HTTPS origin")
    folder = Path(__file__).parent / "secrets" / role
    try:
        login = {key: (folder / key).read_text().strip() for key in ("role_id", "secret_id")}
    except OSError:
        raise AuthorizationError(f"Staging Vault enrollment unavailable for {role}") from None
    try:
        auth = _request(url.netloc, "/v1/auth/approle/login", login=login, ca=ca)["auth"]
    except AuthorizationError as exc:
        raise AuthorizationError(f"{role} login rejected: {exc}") from None
    if not auth["client_token"] or set(auth["policies"]) - {"default"} != {role} or not 0 < auth["lease_duration"] <= 3600:
        raise AuthorizationError("Unexpected staging Vault policy or lease")
    return auth["client_token"]
