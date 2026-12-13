// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Functions that share a name
/// @notice A call runs the function whose parameters match the arguments,
///         chosen among the ones the caller may reach: from another
///         contract, the public and external ones.

contract Ledger {
    mapping(address => uint) public balanceOf;
    uint public last;

    constructor() { balanceOf[msg.sender] = 1000; }

    function move(address to, uint value) public returns (bool) { move(msg.sender, to, value); return true; }
    function move(address from, address to, uint value) private { balanceOf[from] -= value; balanceOf[to] += value; }

    function shift(address to, uint value) public returns (bool) { shift(msg.sender, to, value); return true; }
    function shift(address from, address to, uint value) internal { balanceOf[from] -= value; balanceOf[to] += value; }

    function hidden(address from, uint value) private { balanceOf[from] -= value; }
    function hidden(uint value) public { last = value; }

    function note(address a, uint n) public returns (uint) { last = 2; return 2; }
    function note(uint n) public returns (uint) { last = 1; return 1; }
    function note(string s) public returns (string) { last = 3; return s; }
}

contract Outsider {
    function callByName(address ledger, string name, address from, uint value) public {
        ledger.call(name, from, address(this), value);
    }
    function moveDirectly(Ledger ledger, address from, uint value) public {
        ledger.move(from, address(this), value);
    }
}

contract Describe_Overloads {
    Ledger ledger;
    Outsider outsider;

    function beforeEach() public {
        ledger = new Ledger();
        outsider = new Outsider();
    }

    function refusedByName(string name) internal returns (bool) {
        try outsider.callByName(address(ledger), name, address(this), 300) { return false; } catch { return true; }
    }

    // What another contract may not reach.

    function it_refuses_a_private_overload_called_by_name() public {
        require(refusedByName("move"), "called");
        require(ledger.balanceOf(address(this)) == 1000, "balance");
    }

    function it_refuses_a_private_overload_called_by_signature() public {
        require(refusedByName("move(address,address,uint)"), "called");
        require(ledger.balanceOf(address(this)) == 1000, "balance");
    }

    function it_refuses_an_internal_overload_called_by_name() public {
        require(refusedByName("shift"), "called");
        require(ledger.balanceOf(address(this)) == 1000, "balance");
    }

    function it_refuses_a_private_overload_called_directly() public {
        bool called = true;
        try outsider.moveDirectly(ledger, address(this), 300) { } catch { called = false; }
        require(!called, "called");
        require(ledger.balanceOf(address(this)) == 1000, "balance");
    }

    // What it may.

    function it_runs_the_public_overload_called_by_name() public {
        address(ledger).call("move", address(outsider), 300);
        require(ledger.balanceOf(address(outsider)) == 300, "received");
        require(ledger.balanceOf(address(this)) == 700, "sent");
    }

    function it_runs_the_public_overload_called_directly() public {
        ledger.move(address(outsider), 100);
        require(ledger.balanceOf(address(outsider)) == 100, "received");
    }

    function it_runs_a_public_overload_declared_after_a_private_one() public {
        address(ledger).call("hidden", 7);
        require(ledger.last() == 7, string(ledger.last()));
    }

    // A direct call picks by its arguments.

    function it_runs_the_first_declared_overload_when_it_matches() public {
        require(ledger.note(address(0x5), 7) == 2, "returned");
        require(ledger.last() == 2, string(ledger.last()));
    }

    function it_runs_a_later_overload_when_it_matches() public {
        require(ledger.note(7) == 1, "returned");
        require(ledger.last() == 1, string(ledger.last()));
    }

    function it_returns_what_the_matching_overload_returns() public {
        require(ledger.note("text") == "text", "returned");
        require(ledger.last() == 3, string(ledger.last()));
    }

    function it_picks_the_same_overload_by_name() public {
        address(ledger).call("note", 7);
        require(ledger.last() == 1, string(ledger.last()));
    }
}
