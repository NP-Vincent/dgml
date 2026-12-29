# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Live-chain E2E for AnchorRegistry.sol against an Anvil (or any EVM) RPC.

Skips unless the rig is provided via environment:

- ``DGML_ANVIL_RPC``           JSON-RPC URL (e.g. http://127.0.0.1:8545)
- ``DGML_ANCHOR_TEST_KEY``     private key of a funded sender account
- ``DGML_ANCHOR_BYTECODE``     path to a raw-hex bytecode file for
  AnchorRegistry (``contracts/out/AnchorRegistry/AnchorRegistry.json`` ->
  ``.bytecode`` without the 0x). Ignored when ``DGML_ANCHOR_ADDRESS`` is set.
- ``DGML_ANCHOR_ADDRESS``      optional: use an already-deployed contract
- ``DGML_ANCHOR_TEST_KEY2``    optional: second funded account for role tests

Exercises the production client surface end to end: ``EvmRpc`` HTTP,
``build_unsigned_tx`` fee/nonce logic, ABI calldata from ``anchor.py``, and
``AnchorContract`` view decoding (including the >100-row registry walk the
staking layer depends on for name resolution).
"""

from __future__ import annotations

import os
import time
from typing import Any

import pytest

pytest.importorskip("eth_account")

from dgml_chain.anchor import (
    AnchorContract,
    _encode_call,
    encode_add_record,
    encode_add_registry,
    encode_grant_role,
)
from dgml_chain.rpc import EvmRpc
from dgml_chain.signer import _eth_account_tx
from dgml_chain.tx import build_unsigned_tx
from eth_account import Account
from eth_utils.address import to_checksum_address

RPC_URL = os.environ.get("DGML_ANVIL_RPC", "")
TEST_KEY = os.environ.get("DGML_ANCHOR_TEST_KEY", "")
TEST_KEY2 = os.environ.get("DGML_ANCHOR_TEST_KEY2", "")
BYTECODE_FILE = os.environ.get("DGML_ANCHOR_BYTECODE", "")
DEPLOYED = os.environ.get("DGML_ANCHOR_ADDRESS", "")

pytestmark = pytest.mark.skipif(
    not (RPC_URL and TEST_KEY and (DEPLOYED or BYTECODE_FILE)),
    reason="live-chain rig not configured (set DGML_ANVIL_RPC/DGML_ANCHOR_TEST_KEY/"
    "DGML_ANCHOR_BYTECODE or DGML_ANCHOR_ADDRESS)",
)


_UNSET: Any = object()


class Rig:
    """Sender + contract over the real JSON-RPC client and tx builder."""

    def __init__(self) -> None:
        self.rpc = EvmRpc(RPC_URL)
        self.acct = Account.from_key(TEST_KEY)
        self.chain_id = self.rpc.chain_id()
        self.address = to_checksum_address(DEPLOYED or self._deploy())
        self.anchor = AnchorContract(self.rpc, self.address)

    def _deploy(self) -> str:
        bytecode = open(BYTECODE_FILE, encoding="ascii").read().strip()
        if not bytecode.startswith("0x"):
            bytecode = "0x" + bytecode
        return str(self.send(bytecode, to=None)["contractAddress"])

    def send(self, data: str, to: Any = _UNSET, key: str = TEST_KEY) -> dict[str, Any]:
        # Default target is the anchor contract; to=None means a creation tx.
        target: str | None = self.address if to is _UNSET else to
        from_address = Account.from_key(key).address
        # to=None is a creation transaction; build_unsigned_tx is typed for
        # anchor writes (always to the contract) but passes None through fine.
        unsigned = build_unsigned_tx(
            self.rpc,
            from_address=from_address,
            to=target,  # type: ignore[arg-type]
            data=data,
            chain_id=self.chain_id,
        )
        signed = Account.from_key(key).sign_transaction(_eth_account_tx(unsigned))
        raw = getattr(signed, "raw_transaction", None) or signed.rawTransaction
        tx_hash = self.rpc.send_raw_transaction("0x" + bytes(raw).hex())
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            receipt = self.rpc.get_transaction_receipt(tx_hash)
            if receipt is not None:
                assert receipt.get("status") == "0x1", f"tx reverted: {tx_hash}"
                return receipt
            time.sleep(0.2)
        raise AssertionError(f"tx not mined: {tx_hash}")


@pytest.fixture(scope="module")
def rig() -> Rig:
    return Rig()


def test_registry_create_resolve_and_walk(rig: Rig) -> None:
    name = "dgml-e2e-registry"
    rig.send(encode_add_registry(name, "e2e", "{}"))
    rid = rig.anchor.resolve_registry_id(name)
    assert rid is not None
    assert rig.anchor.resolve_registry_id("never-created") is None

    # >100 registries forces AnchorContract.get_registries to follow
    # pagination nextKey past one client page (_PAGE_LIMIT=100).
    filler = 100
    for i in range(filler):
        rig.send(encode_add_registry(f"dgml-e2e-fill-{i}", "", ""))
    assert rig.anchor.resolve_registry_id(f"dgml-e2e-fill-{filler - 1}") is not None
    assert len(rig.anchor.get_registries()) >= filler + 1


def test_record_lifecycle(rig: Rig) -> None:
    rid = rig.anchor.resolve_registry_id("dgml-e2e-registry")
    assert rid is not None
    root = "cd" * 32
    uri = "dgmlx://e2efile/e2edocset"
    rig.send(
        encode_add_record(
            registry_id=rid, uri=uri, checksum=root, checksum_algo="sha256", metadata="{}"
        )
    )
    recs = rig.anchor.get_records(rid, checksum=root)
    assert len(recs) == 1
    first = recs[0]
    assert first["status"] == "Active"
    assert first["index"] == 1 and first["is_latest"] is True
    assert first["timestamp"] and first["record_id"] > 0

    # Same uri+checksum again -> revision 2 is the only latest.
    rig.send(
        encode_add_record(
            registry_id=rid, uri=uri, checksum=root, checksum_algo="sha256", metadata='{"v":2}'
        )
    )
    recs = rig.anchor.get_records(rid, checksum=root)
    assert len(recs) == 2
    latest = [r for r in recs if r["is_latest"]]
    assert len(latest) == 1 and latest[0]["index"] == 2

    rig.send(_encode_call("updateRecordStatus", [rid, latest[0]["record_id"], 0, "Superseded"]))
    recs = rig.anchor.get_records(rid, checksum=root)
    updated = [r for r in recs if r["index"] == 2]
    assert updated[0]["status"] == "Superseded"

    # Node-level record with a fragment URI must round-trip unchanged.
    node_uri = "dgmlx://e2efile/e2edocset#7"
    rig.send(
        encode_add_record(
            registry_id=rid, uri=node_uri, checksum="ab" * 32, checksum_algo="sha256", metadata="{}"
        )
    )
    assert rig.anchor.get_records(rid, checksum="ab" * 32)[0]["uri"] == node_uri


def _send_expect_receipt(rig: Rig, data: str, key: str) -> dict[str, Any]:
    """Sign + broadcast directly (fixed gas), bypassing build_unsigned_tx:
    eth_estimateGas raises with the revert reason on calls that are meant to
    revert, so negative-path tests must not pre-estimate. Anvil surfaces the
    revert as ``execution reverted: <reason>`` from estimateGas — good
    enough for humans; this helper proves the on-chain receipt instead."""
    acct = Account.from_key(key)
    nonce = rig.rpc.get_transaction_count(acct.address, "pending")
    signed = acct.sign_transaction(
        {
            "chainId": rig.chain_id,
            "nonce": nonce,
            "gas": 500_000,
            "to": to_checksum_address(rig.address),
            "value": 0,
            "data": data,
            "type": 2,
            "maxFeePerGas": 2 * 10**9,
            "maxPriorityFeePerGas": 10**9,
        }
    )
    raw = getattr(signed, "raw_transaction", None) or signed.rawTransaction
    tx_hash = rig.rpc.send_raw_transaction("0x" + bytes(raw).hex())
    return _wait(rig.rpc, tx_hash)


def test_role_gating(rig: Rig) -> None:
    if not TEST_KEY2:
        pytest.skip("DGML_ANCHOR_TEST_KEY2 not set")
    rid = rig.anchor.resolve_registry_id("dgml-e2e-registry")
    assert rid is not None
    acct2 = Account.from_key(TEST_KEY2).address
    root = "ee" * 32
    data = encode_add_record(
        registry_id=rid, uri="dgmlx://other/x", checksum=root, checksum_algo="sha256", metadata="{}"
    )

    # Without a role the write reverts on-chain.
    assert _send_expect_receipt(rig, data, TEST_KEY2)["status"] == "0x0"

    rig.send(encode_grant_role(rid, root, acct2, "editor"))
    rig.send(data, key=TEST_KEY2)
    assert rig.anchor.get_records(rid, checksum=root)[0]["uri"] == "dgmlx://other/x"


def test_duplicate_registry_reverts(rig: Rig) -> None:
    receipt = _send_expect_receipt(
        rig, encode_add_registry("dgml-e2e-registry", "dupe", "{}"), TEST_KEY
    )
    assert receipt["status"] == "0x0"


def _wait(rpc: EvmRpc, tx_hash: str) -> dict[str, Any]:
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        receipt = rpc.get_transaction_receipt(tx_hash)
        if receipt is not None:
            return receipt
        time.sleep(0.2)
    raise AssertionError(f"tx not mined: {tx_hash}")
