// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Arguments and variables of modifiers
/// @notice Each use of a modifier checks its own argument, and what a
///         modifier declares stays inside the modifier.

contract Guarded {
    mapping(address => bool) public blocked;
    mapping(uint => address) public ownerOf;
    mapping(uint => bool) public locked;
    address public owner;
    uint public total;

    constructor() { owner = msg.sender; }

    modifier notBlocked(address account) { require(!blocked[account], "blocked"); _; }
    modifier onlyOwnerOf(uint id) { require(ownerOf[id] == msg.sender, "not owner"); _; }
    modifier notLocked(uint id) { require(!locked[id], "locked"); _; }
    modifier atMost(uint amount) { require(amount <= 3, "too much"); _; }
    modifier withLocal() { address owner = address(0x9); require(owner != address(0), "local"); _; }
    modifier counted(uint n) { total += n; _; total += n; }

    function setBlocked(address a) public { blocked[a] = true; }
    function setOwnerOf(uint id, address a) public { ownerOf[id] = a; }
    function setLocked(uint id) public { locked[id] = true; }

    function send(address to) public notBlocked(msg.sender) notBlocked(to) returns (bool) { return true; }
    function move(uint from, uint to) public onlyOwnerOf(from) notLocked(to) returns (bool) { return true; }
    function pay(uint amount) public atMost(3) returns (uint) { return amount; }
    function setOwner(address a) public withLocal { owner = a; }
    function readOwner() public withLocal returns (address) { return owner; }
    function count() public counted(1) counted(10) { total += 100; }
}

contract Describe_ModifierArguments {
    Guarded g;

    function beforeEach() public { g = new Guarded(); }

    function it_checks_the_first_use_of_a_modifier_used_twice() public {
        g.setBlocked(address(this));
        bool sent = true;
        try g.send(address(0x5)) { } catch { sent = false; }
        require(!sent, "blocked sender passed");
    }

    function it_checks_the_second_use_of_a_modifier_used_twice() public {
        g.setBlocked(address(0x5));
        bool sent = true;
        try g.send(address(0x5)) { } catch { sent = false; }
        require(!sent, "blocked recipient passed");
    }

    function it_passes_when_neither_use_fails() public {
        require(g.send(address(0x5)), "send");
    }

    function it_keeps_arguments_of_modifiers_whose_parameters_share_a_name() public {
        g.setOwnerOf(2, address(this));
        bool moved = true;
        try g.move(1, 2) { } catch { moved = false; }
        require(!moved, "moved a token it does not own");
    }

    function it_checks_the_second_modifier_with_its_own_argument() public {
        g.setOwnerOf(1, address(this));
        g.setLocked(2);
        bool moved = true;
        try g.move(1, 2) { } catch { moved = false; }
        require(!moved, "moved to a locked token");
    }

    function it_leaves_a_function_parameter_with_the_same_name_alone() public {
        require(g.pay(7) == 7, string(g.pay(7)));
    }

    function it_writes_the_state_variable_a_modifier_local_is_named_after() public {
        g.setOwner(address(0x7));
        require(g.owner() == address(0x7), "owner");
    }

    function it_reads_the_state_variable_a_modifier_local_is_named_after() public {
        require(g.readOwner() == address(this), "owner");
    }

    function it_runs_each_use_before_and_after_the_body() public {
        g.count();
        require(g.total() == 122, string(g.total()));
    }
}
