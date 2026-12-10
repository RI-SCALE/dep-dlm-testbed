#!/usr/bin/env python3
"""Unattended Rucio access with an EGI Check-in client-credentials token.

EGI Check-in dev issues no refresh token for client credentials, so a new
token is fetched before the current one expires. The token is written where
the Rucio Python client looks for its OIDC token, so the client never starts
an interactive login.

Needs: rucio-clients==39.0.0, requests; rucio.cfg pointing at the Rucio server.
Env (required): OIDC_CLIENT_ID, OIDC_CLIENT_SECRET.
Env (optional): RUCIO_ACCOUNT, OIDC_TOKEN_URL, OIDC_SCOPE,
                OIDC_RESOURCE (requested audience, if the server checks one).
"""

import base64
import getpass
import json
import os
import time
from pathlib import Path

import requests
from rucio.client import Client

TOKEN_URL = os.environ.get(
    "OIDC_TOKEN_URL",
    "https://aai-dev.egi.eu/auth/realms/egi/protocol/openid-connect/token",
)
SCOPE = os.environ.get("OIDC_SCOPE", "openid profile eduperson_entitlement")
RESOURCE = os.environ.get("OIDC_RESOURCE")  # optional: requested audience
ACCOUNT = os.environ.get("RUCIO_ACCOUNT", "cmip6-team")
MARGIN_SECONDS = 120  # fetch a new token this long before expiry


def fetch_token() -> str:
    data = {"grant_type": "client_credentials", "scope": SCOPE}
    if RESOURCE:
        data["resource"] = RESOURCE
    response = requests.post(
        TOKEN_URL,
        data=data,
        auth=(os.environ["OIDC_CLIENT_ID"], os.environ["OIDC_CLIENT_SECRET"]),
        timeout=10,
    )
    response.raise_for_status()
    return response.json()["access_token"]


def token_exp(token: str) -> int:
    payload = token.split(".")[1]
    payload += "=" * (-len(payload) % 4)
    return int(json.loads(base64.urlsafe_b64decode(payload))["exp"])


def token_dir(account: str) -> Path:
    # Where the Rucio client caches tokens (default vo "def")
    return Path(f"/tmp/{getpass.getuser()}/.rucio_{account}")


def install_token(token: str, account: str) -> None:
    directory = token_dir(account)
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    files = {
        f"auth_token_for_account_{account}": token,
        f"auth_token_exp_for_account_{account}": str(token_exp(token)),
    }
    for name, content in files.items():
        path = directory / name
        path.write_text(content)
        path.chmod(0o600)


_client, _valid_until = None, 0.0


def rucio_client() -> Client:
    """A Rucio client with a valid token; call it again before each batch."""
    global _client, _valid_until
    if _client is None or time.time() >= _valid_until:
        token = fetch_token()
        install_token(token, ACCOUNT)
        _client = Client(account=ACCOUNT, auth_type="oidc")
        _valid_until = token_exp(token) - MARGIN_SECONDS
    return _client


if __name__ == "__main__":
    print(rucio_client().whoami()["account"])
    # Example: register a file with metadata
    # rucio_client().add_replicas(rse="ENES_CMCC", files=[{
    #     "scope": "cmip6-ri-scale", "name": "example.nc",
    #     "bytes": 1234, "adler32": "0a1b2c3d", "pfn": "https://…/example.nc",
    #     "meta": {"experiment_id": "ssp245"}}])
