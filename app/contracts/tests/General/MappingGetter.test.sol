// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Public mapping getters called from another contract
/// @notice A public mapping's getter reads the entry its arguments name, for
///         every key type an index accepts inside the contract: a set key
///         reads its value, an unset key reads the value type's default.

contract Holder {
    struct Entry { uint amount; address owner; }

    mapping(bytes32 => uint8) public record counts;
    mapping(bytes32 => uint256) public record wide;
    mapping(uint256 => uint8) public record byNumber;
    mapping(bytes32 => mapping(address => uint)) public record votes;
    mapping(bytes32 => Entry) public record entries;
    mapping(address => uint) public record balances;
    mapping(string => uint) public record named;
    mapping(bool => uint) public record flagged;
    uint[] public record list;

    function digest(uint256 n) external returns (bytes32) {
        return keccak256(abi.encode(n));
    }

    function bump(bytes32 key) external {
        counts[key] = counts[key] + 1;
    }

    function setWide(bytes32 key, uint256 v) external { wide[key] = v; }
    function vote(bytes32 key, address who, uint v) external { votes[key][who] = v; }
    function setEntry(bytes32 key, uint amount, address owner) external { entries[key] = Entry(amount, owner); }
    function setBalance(address who, uint v) external { balances[who] = v; }
    function setNamed(string name, uint v) external { named[name] = v; }
    function setFlagged(bool b, uint v) external { flagged[b] = v; }
    function push(uint v) external { list.push(v); }
}

contract Describe_MappingGetter {
    Holder holder;

    function beforeEach() {
        holder = new Holder();
    }

    function it_reads_a_set_bytes32_key() {
        bytes32 key = holder.digest(1);
        holder.bump(key);
        require(holder.counts(key) == 1, "set key");
    }

    function it_reads_an_unset_uint_key() {
        require(holder.byNumber(5) == 0, "unset uint key");
    }

    function it_reads_an_unset_bytes32_key_literal() {
        require(holder.wide(bytes32(0)) == 0, "unset literal key");
    }

    function it_reads_an_unset_bytes32_key_from_a_call() {
        bytes32 key = holder.digest(2);
        require(holder.counts(key) == 0, "unset key");
    }

    function it_reads_a_set_bytes32_key_with_a_uint256_value() {
        bytes32 key = holder.digest(3);
        holder.setWide(key, 1e30);
        require(holder.wide(key) == 1e30, "set wide key");
        require(holder.wide(holder.digest(4)) == 0, "other wide key");
    }

    function it_reads_only_the_entry_of_its_key() {
        bytes32 one = holder.digest(5);
        bytes32 two = holder.digest(6);
        holder.bump(one);
        holder.bump(one);
        holder.bump(two);
        require(holder.counts(one) == 2, "first key");
        require(holder.counts(two) == 1, "second key");
    }

    function it_reads_a_nested_bytes32_then_address_mapping() {
        bytes32 key = holder.digest(7);
        holder.vote(key, address(0xBEEF), 3);
        require(holder.votes(key, address(0xBEEF)) == 3, "set nested entry");
        require(holder.votes(key, address(0xCAFE)) == 0, "unset inner key");
        require(holder.votes(holder.digest(8), address(0xBEEF)) == 0, "unset outer key");
    }

    function it_reads_a_struct_under_a_bytes32_key() {
        bytes32 key = holder.digest(9);
        holder.setEntry(key, 42, address(0xBEEF));
        (uint amount, address owner) = holder.entries(key);
        require(amount == 42, "struct amount");
        require(owner == address(0xBEEF), "struct owner");
        (uint unsetAmount, address unsetOwner) = holder.entries(holder.digest(10));
        require(unsetAmount == 0, "unset struct amount");
        require(unsetOwner == address(0), "unset struct owner");
    }

    function it_still_reads_address_string_bool_and_uint_keys() {
        holder.setBalance(address(0xBEEF), 11);
        holder.setNamed("alice", 12);
        holder.setFlagged(true, 13);
        require(holder.balances(address(0xBEEF)) == 11, "address key");
        require(holder.balances(address(0xCAFE)) == 0, "unset address key");
        require(holder.named("alice") == 12, "string key");
        require(holder.named("bob") == 0, "unset string key");
        require(holder.flagged(true) == 13, "bool key");
        require(holder.flagged(false) == 0, "unset bool key");
        require(holder.byNumber(5) == 0, "unset uint key");
    }

    function it_still_reads_an_array_element() {
        holder.push(7);
        holder.push(9);
        require(holder.list(0) == 7, "first element");
        require(holder.list(1) == 9, "second element");
    }
}
