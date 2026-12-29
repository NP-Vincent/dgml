# AnchorRegistry — test-chain stand-in for the NVNM anchor precompile

`AnchorRegistry.sol` implements the interface in
[`src/dgml_chain/abi/anchoring.json`](../src/dgml_chain/abi/anchoring.json)
so `dgml chain add --anchor-address <deployed>` / `registry create` /
`stake` / `prove` can run against a local Anvil node or any public EVM
chain instead of NVNM. The Python client is unchanged — selectors and
tuple layouts are pinned to the same ABI JSON.

This is a **test and porting rig**, not a production registry: views and
revision lookups scan insertion-ordered arrays (O(n)), and timestamps are
decimal seconds as strings. It is deliberately dependency-free Solidity
(no OpenZeppelin) so the license allow-list stays untouched.

## Build

```bash
cd packages/dgml-chain/contracts
forge build            # artifact: out/AnchorRegistry/AnchorRegistry.json
# or without foundry:
solc --bin --optimize -o out AnchorRegistry.sol
```

## Run the rig (Anvil)

```bash
anvil --host 0.0.0.0 --port 8545          # chain id 31337, instant mining
export DGML_ANVIL_RPC=http://<host>:8545
export DGML_ANCHOR_TEST_KEY=<key of a prefunded anvil account>

# deploy
forge create --rpc-url "$DGML_ANVIL_RPC" --private-key "$DGML_ANCHOR_TEST_KEY" \
  contracts/AnchorRegistry.sol:AnchorRegistry   # run from this directory
```

Then either the pytest gate below, or point the CLI at it:

```bash
dgml chain add --name anvil --rpc-url "$DGML_ANVIL_RPC" \
  --chain-id 31337 --anchor-address <deployed>
```

## Integration test

`tests/test_anchor_registry_e2e.py` skips unless `DGML_ANVIL_RPC`,
`DGML_ANCHOR_TEST_KEY` and `DGML_ANCHOR_BYTECODE` (hex file, no `0x`) are
all set — CI and normal dev runs are unaffected:

```bash
DGML_ANVIL_RPC=... DGML_ANCHOR_TEST_KEY=... DGML_ANCHOR_BYTECODE=out/bin \
  uv run pytest packages/dgml-chain/tests/test_anchor_registry_e2e.py
```

It exercises the real client paths: calldata encoding, `AnchorContract`
view decoding, registry-name resolution across the 100-row pagination
boundary, record revision chains, role gating, and revert behaviour.

## Semantics notes (where NVNM docs are silent)

- Record `index` starts at 1; `0` in a query is the "any revision" sentinel
  the client already sends. `recordId` is globally monotonic.
- A re-`addRecord` with the same `(registryId, uri, checksum)` appends a
  revision and flips `isLatest`; other fields are server-assigned as on
  the precompile (empty status → `"Active"`).
- Only the registry creator may `grantRole`/`revokeRole`; `addRecord`
  accepts the creator or an account holding `editor`/`admin` on the
  registry-wide scope (empty checksum) or the record's exact checksum.
- Registry names are unique; duplicates revert (the quickstart documents
  this precompile behaviour and `dgml registry create` relies on it).
- `pagination.limit == 0` returns everything — the client's default
  `records()` call must never be silently truncated.
