// SPDX-License-Identifier: Apache-2.0
//
// Test-chain implementation of the NVNM anchor precompile interface.
//
// Mirrors `src/dgml_chain/abi/anchoring.json` function-for-function so the
// Python client (`dgml_chain.anchor`, `dgml_core.staking`, and the
// `dgml chain|registry|stake|prove` CLI) runs unmodified against a local
// Anvil node or any public EVM chain. Configured per chain via
// `dgml chain add ... --anchor-address <deployed address>`.
//
// Storage is insertion-ordered arrays with O(n) scan filters — deliberate:
// this is a test/porting rig, not a production index. Production chains
// should use a purpose-built registry contract (or the NVNM precompile).
pragma solidity ^0.8.24;

contract AnchorRegistry {
    // ---- types (field order pinned to the ABI) ----------------------------

    struct Record {
        string uri;
        string checksum;
        string checksumAlgo;
        string metadata;
        string timestamp;
        string status;
        uint64 recordId;
        uint64 index;
        bool isLatest;
        uint64 registryId;
    }

    struct Registry {
        uint64 id;
        string name;
        string description;
        string creator;
        string createdAt;
        string metadata;
    }

    struct PaginationInput {
        bytes key;
        uint64 offset;
        uint64 limit;
        bool countTotal;
        bool reverse;
    }

    struct PaginationOutput {
        bytes nextKey;
        uint64 total;
    }

    // ---- state --------------------------------------------------------------

    Registry[] private _registries;
    Record[] private _records;

    // registryId => keccak(checksum) => account => keccak(role) => granted.
    // Empty checksum is the registry-wide scope; the creator implicitly holds
    // every role and is checked before this map.
    mapping(uint64 => mapping(bytes32 => mapping(address => mapping(bytes32 => bool)))) private _roles;

    event RegistryAdded(uint64 indexed registryId, string name, address creator);
    event RecordAdded(uint64 indexed registryId, uint64 indexed recordId, string checksum, uint64 revision);
    event RecordStatusUpdated(uint64 indexed registryId, uint64 indexed recordId, uint64 index, string status);
    event RoleChanged(uint64 indexed registryId, string checksum, address account, string role, bool granted);

    // ---- writes -------------------------------------------------------------

    function addRegistry(
        string calldata name,
        string calldata description,
        string calldata metadata
    ) external returns (uint64 registryId) {
        require(bytes(name).length > 0, "registry name required");
        for (uint256 i = 0; i < _registries.length; i++) {
            require(
                keccak256(bytes(_registries[i].name)) != keccak256(bytes(name)),
                "registry name already exists"
            );
        }
        registryId = uint64(_registries.length) + 1;
        _registries.push(
            Registry({
                id: registryId,
                name: name,
                description: description,
                creator: _toHexString(msg.sender),
                createdAt: _toString(uint64(block.timestamp)),
                metadata: metadata
            })
        );
        emit RegistryAdded(registryId, name, msg.sender);
    }

    /// @notice Append an anchored record. Server-assigned fields (recordId,
    /// index, timestamp, isLatest) overwrite whatever the caller sends, and
    /// an empty status defaults to "Active" — same contract as the precompile.
    function addRecord(Record calldata record) external returns (uint64 recordId) {
        require(_registryExists(record.registryId), "unknown registry");
        require(bytes(record.checksum).length > 0, "checksum required");
        require(_canWrite(record.registryId, record.checksum), "no role on registry");

        uint64 revision = 1;
        for (uint256 i = 0; i < _records.length; i++) {
            Record storage r = _records[i];
            if (
                r.registryId == record.registryId &&
                keccak256(bytes(r.checksum)) == keccak256(bytes(record.checksum)) &&
                keccak256(bytes(r.uri)) == keccak256(bytes(record.uri))
            ) {
                r.isLatest = false;
                if (r.index >= revision) {
                    revision = r.index + 1;
                }
            }
        }

        recordId = uint64(_records.length) + 1;
        _records.push(
            Record({
                uri: record.uri,
                checksum: record.checksum,
                checksumAlgo: record.checksumAlgo,
                metadata: record.metadata,
                timestamp: _toString(uint64(block.timestamp)),
                status: bytes(record.status).length == 0 ? "Active" : record.status,
                recordId: recordId,
                index: revision,
                isLatest: true,
                registryId: record.registryId
            })
        );
        emit RecordAdded(record.registryId, recordId, record.checksum, revision);
    }

    function updateRecordStatus(
        uint64 registryId,
        uint64 recordId,
        uint64 index,
        string calldata status
    ) external {
        for (uint256 i = 0; i < _records.length; i++) {
            Record storage r = _records[i];
            if (r.registryId == registryId && r.recordId == recordId && (index == 0 || r.index == index)) {
                require(_canWrite(registryId, r.checksum), "no role on registry");
                r.status = status;
                emit RecordStatusUpdated(registryId, recordId, r.index, status);
                return;
            }
        }
        revert("record not found");
    }

    /// @notice Grant `role` to `account` for (registryId, checksum). Only the
    /// registry creator may manage roles. Empty checksum grants registry-wide.
    function grantRole(
        uint64 registryId,
        string calldata checksum,
        address account,
        string calldata role
    ) external {
        require(_isCreator(registryId), "only registry creator");
        _roles[registryId][keccak256(bytes(checksum))][account][keccak256(bytes(role))] = true;
        emit RoleChanged(registryId, checksum, account, role, true);
    }

    function revokeRole(
        uint64 registryId,
        string calldata checksum,
        address account,
        string calldata role
    ) external {
        require(_isCreator(registryId), "only registry creator");
        _roles[registryId][keccak256(bytes(checksum))][account][keccak256(bytes(role))] = false;
        emit RoleChanged(registryId, checksum, account, role, false);
    }

    // ---- views --------------------------------------------------------------

    /// @notice Filter records by checksum / recordId / index (0 or "" = any)
    /// and page. `limit` 0 returns everything (the client's default call).
    function records(
        uint64 registryId,
        string calldata checksum,
        uint64 recordId,
        uint64 index,
        PaginationInput calldata pagination
    ) external view returns (Record[] memory out, PaginationOutput memory page) {
        uint256 total = _records.length;
        uint64[] memory hits = new uint64[](total);
        uint256 n = 0;
        for (uint256 i = 0; i < total; i++) {
            Record storage r = _records[i];
            if (r.registryId != registryId) continue;
            if (bytes(checksum).length != 0 && keccak256(bytes(r.checksum)) != keccak256(bytes(checksum))) continue;
            if (recordId != 0 && r.recordId != recordId) continue;
            if (index != 0 && r.index != index) continue;
            hits[n++] = uint64(i);
        }

        (uint256 start, uint256 end) = _window(n, pagination);
        out = new Record[](end - start);
        for (uint256 i = start; i < end; i++) {
            out[i - start] = _records[hits[i]];
        }
        page = _page(n, end, pagination);
    }

    /// @notice List registries (registryId 0 = all), paged. The client walks
    /// `nextKey` to exhaustion to resolve names, so pagination must terminate.
    function registries(
        uint64 registryId,
        PaginationInput calldata pagination
    ) external view returns (Registry[] memory out, PaginationOutput memory page) {
        uint256 total = _registries.length;
        uint64[] memory hits = new uint64[](total);
        uint256 n = 0;
        for (uint256 i = 0; i < total; i++) {
            if (registryId != 0 && _registries[i].id != registryId) continue;
            hits[n++] = uint64(i);
        }

        (uint256 start, uint256 end) = _window(n, pagination);
        out = new Registry[](end - start);
        for (uint256 i = start; i < end; i++) {
            out[i - start] = _registries[hits[i]];
        }
        page = _page(n, end, pagination);
    }

    // ---- internal -----------------------------------------------------------

    function _registryExists(uint64 registryId) private view returns (bool) {
        for (uint256 i = 0; i < _registries.length; i++) {
            if (_registries[i].id == registryId) return true;
        }
        return false;
    }

    function _creatorAddr(uint64 registryId) private view returns (address) {
        for (uint256 i = 0; i < _registries.length; i++) {
            if (_registries[i].id == registryId) {
                return _fromHexString(_registries[i].creator);
            }
        }
        return address(0);
    }

    function _isCreator(uint64 registryId) private view returns (bool) {
        return msg.sender == _creatorAddr(registryId);
    }

    function _canWrite(uint64 registryId, string memory checksum) private view returns (bool) {
        if (_isCreator(registryId)) return true;
        bytes32 ck = keccak256(bytes(checksum));
        mapping(address => mapping(bytes32 => bool)) storage byRole = _roles[registryId][ck];
        return byRole[msg.sender][keccak256("editor")] || byRole[msg.sender][keccak256("admin")];
    }

    /// Select a window over the first `n` hits honoring key/offset/limit/reverse.
    /// The key is the decimal hit-position cursor (opaque to the client).
    function _window(
        uint256 n,
        PaginationInput calldata p
    ) private pure returns (uint256 start, uint256 end) {
        uint256 count = p.limit == 0 ? n : _min(n, uint256(p.limit));
        uint256 cursor;
        if (p.key.length != 0) {
            cursor = _atoi(p.key);
        }
        cursor = _min(n, cursor + uint256(p.offset));
        if (p.reverse) {
            // Walk backwards from cursor toward 0 over at most `count` hits.
            end = cursor == 0 ? n : cursor;
            start = _min(end, end > count ? end - count : 0);
        } else {
            start = _min(n, cursor);
            end = _min(start + count, n);
        }
    }

    function _page(uint256 n, uint256 end, PaginationInput calldata p) private pure returns (PaginationOutput memory) {
        bytes memory nextKey;
        if (p.limit != 0 && end < n) {
            nextKey = bytes(_toString(uint64(end)));
        }
        return PaginationOutput({nextKey: nextKey, total: p.countTotal ? uint64(n) : uint64(end)});
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    function _atoi(bytes memory data) private pure returns (uint256 value) {
        for (uint256 i = 0; i < data.length; i++) {
            uint8 c = uint8(data[i]);
            require(c >= 48 && c <= 57, "malformed pagination key");
            value = value * 10 + (c - 48);
        }
    }

    function _toString(uint64 value) private pure returns (string memory) {
        if (value == 0) return "0";
        uint256 len;
        uint64 v = value;
        while (v != 0) {
            v /= 10;
            len++;
        }
        bytes memory buf = new bytes(len);
        while (value != 0) {
            buf[--len] = bytes1(uint8(48 + (value % 10)));
            value /= 10;
        }
        return string(buf);
    }

    function _toHexString(address a) private pure returns (string memory) {
        bytes memory hexChars = "0123456789abcdef";
        bytes memory out = new bytes(42);
        out[0] = "0";
        out[1] = "x";
        uint160 v = uint160(a);
        for (uint256 i = 0; i < 20; i++) {
            out[2 + i * 2] = hexChars[uint8(v >> (152 - i * 8) & 0xff) / 16];
            out[3 + i * 2] = hexChars[uint8(v >> (152 - i * 8) & 0xff) % 16];
        }
        return string(out);
    }

    function _fromHexString(string memory s) private pure returns (address) {
        bytes memory b = bytes(s);
        if (b.length != 42 || b[0] != "0" || (b[1] != "x" && b[1] != "X")) return address(0);
        uint160 v = 0;
        for (uint256 i = 2; i < 42; i++) {
            uint8 c = uint8(b[i]);
            uint8 digit;
            if (c >= 48 && c <= 57) digit = c - 48;
            else if (c >= 97 && c <= 102) digit = c - 87;
            else if (c >= 65 && c <= 70) digit = c - 55;
            else return address(0);
            v = v * 16 + digit;
        }
        return address(v);
    }
}
