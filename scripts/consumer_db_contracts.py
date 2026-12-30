"""Fetch and validate the explicitly pinned consumer DB contracts."""

from __future__ import annotations

import json
import os
import re
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from typing import Any

from db_contract import ContractError, validate_contract


@dataclass(frozen=True)
class ConsumerContract:
    app_id: str
    repository: str
    path: str
    commit: str


CONTRACTS = (
    ConsumerContract(
        "price-memo",
        "nakakonakako/price-memo",
        "db-contracts/price-memo.json",
        "7620cc8e43ef1defeaa0700d6ad0d509097ae52d",
    ),
    ConsumerContract(
        "receipt-manager",
        "nakakonakako/receipt-manager",
        "db-contracts/receipt-manager.json",
        "2c6803cdd7dbc31d441c822df23027f2ddc3f6ce",
    ),
)
SHA = re.compile(r"^[0-9a-f]{40}$")
GITHUB_API = "https://api.github.com"
# Requests without a token share a small hourly limit per IP address, which
# GitHub-hosted runners exhaust. GH_TOKEN moves them to the job's own limit.
REQUEST_TIMEOUT_SECONDS = 10
RETRY_DELAYS_SECONDS = (2, 6)
RETRYABLE_STATUS = frozenset({403, 408, 429, 500, 502, 503, 504})


class ContractFetchError(RuntimeError):
    """A pinned contract could not be safely fetched and validated."""


def _failure_reason(exc: OSError) -> str:
    """Describe a failure without response bodies, headers, or exception text."""
    if isinstance(exc, urllib.error.HTTPError):
        limited = exc.headers is not None and exc.headers.get("x-ratelimit-remaining") == "0"
        return f"HTTP {exc.code}, API rate limit reached" if limited else f"HTTP {exc.code}"
    return "network error"


def _request(url: str, accept: str = "application/vnd.github+json") -> bytes:
    if not url.startswith(f"{GITHUB_API}/"):
        raise ContractFetchError("pinned contract source is not the GitHub API")
    request = urllib.request.Request(
        url,
        headers={"Accept": accept, "User-Agent": "shared-supabase-db-contract-check"},
    )
    token = os.environ.get("GH_TOKEN", "")
    if token:
        # Unredirected: never forward the token to another host.
        request.add_unredirected_header("Authorization", f"Bearer {token}")

    attempts = len(RETRY_DELAYS_SECONDS) + 1
    for attempt in range(1, attempts + 1):
        try:
            with urllib.request.urlopen(request, timeout=REQUEST_TIMEOUT_SECONDS) as response:
                return response.read(1_000_001)
        except OSError as exc:  # includes URLError, HTTPError, and TimeoutError
            retryable = not isinstance(exc, urllib.error.HTTPError) or exc.code in RETRYABLE_STATUS
            if not retryable or attempt == attempts:
                reason = f"{_failure_reason(exc)}, attempt {attempt} of {attempts}"
                raise ContractFetchError(f"pinned contract source could not be fetched: {reason}") from exc
            time.sleep(RETRY_DELAYS_SECONDS[attempt - 1])
    raise AssertionError("unreachable")


def fetch_contract(spec: ConsumerContract) -> dict[str, Any]:
    if not SHA.fullmatch(spec.commit):
        raise ContractFetchError("pinned contract revision is not a full 40-character commit SHA")

    commit_url = f"{GITHUB_API}/repos/{spec.repository}/commits/{spec.commit}"
    try:
        commit_data = json.loads(_request(commit_url))
    except (json.JSONDecodeError, UnicodeDecodeError) as exc:
        raise ContractFetchError("pinned contract revision response is invalid") from exc
    if not isinstance(commit_data, dict) or commit_data.get("sha") != spec.commit:
        raise ContractFetchError("pinned contract revision did not match the requested commit SHA")

    contents_url = f"{GITHUB_API}/repos/{spec.repository}/contents/{spec.path}?ref={spec.commit}"
    payload = _request(contents_url, accept="application/vnd.github.raw+json")
    if len(payload) > 1_000_000:
        raise ContractFetchError("pinned contract exceeds the allowed size")
    try:
        data = json.loads(payload)
    except (json.JSONDecodeError, UnicodeDecodeError) as exc:
        raise ContractFetchError("pinned contract is not valid UTF-8 JSON") from exc
    try:
        contract = validate_contract(data)
    except ContractError as exc:
        raise ContractFetchError("pinned contract format is unsupported or invalid") from exc
    if contract["app_id"] != spec.app_id:
        raise ContractFetchError("pinned contract app_id does not match its repository")
    return contract


def fetch_all_contracts() -> list[tuple[ConsumerContract, dict[str, Any]]]:
    """Fetch both contracts before returning, so callers can connect only after validation."""
    return [(spec, fetch_contract(spec)) for spec in CONTRACTS]


def contract_for_revision(app_id: str, commit: str) -> ConsumerContract:
    """Resolve an app-owned contract path at the exact deployment revision."""
    matches = [spec for spec in CONTRACTS if spec.app_id == app_id]
    if len(matches) != 1:
        raise ContractFetchError("unsupported application id")
    if not SHA.fullmatch(commit):
        raise ContractFetchError("deployment revision is not a full 40-character commit SHA")
    pinned = matches[0]
    return ConsumerContract(pinned.app_id, pinned.repository, pinned.path, commit)
