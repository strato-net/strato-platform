// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Copying inside a library function
/// @notice A library function given a place in the calling contract's
///         storage follows the same rules there as the contract itself.

struct Pos { uint amount; address owner; }
struct Account { uint balance; uint[] history; Pos pos; }

library Accounts {
    function credit(Account storage a, uint amount) internal returns (uint before) {
        before = a.balance;
        a.balance = before + amount;
    }
    function close(mapping(uint => Account) storage all, uint id) internal { delete all[id]; }
    function clearHistory(Account storage a) internal { delete a.history; }
    function copyHistory(Account storage a, Account storage b) internal { a.history = b.history; }
    function copyPos(Account storage a, Account storage b) internal { a.pos = b.pos; }
    function copyAccount(mapping(uint => Account) storage all, uint to, uint from) internal { all[to] = all[from]; }
    function snapshot(Account storage a) internal returns (Account memory) { Account memory copy = a; return copy; }
    function lastBalance(Account storage a) internal returns (uint) { uint held = a.balance; a.balance = 99; return held; }
}

contract Describe_CopyInLibraries {
    using Accounts for Account;
    mapping(uint => Account) accounts;

    function fill(uint id) internal {
        accounts[id].balance = 5;
        accounts[id].history.push(1); accounts[id].history.push(2);
        accounts[id].pos = Pos(7, address(0x7));
    }

    function it_returns_the_value_read_before_the_slot_changed() public {
        require(Accounts.credit(accounts[1], 5) == 0, "first");
        require(Accounts.credit(accounts[1], 5) == 5, "second");
        require(accounts[1].balance == 10, "balance");
    }

    function it_keeps_an_unset_local_when_the_slot_changes() public {
        require(Accounts.lastBalance(accounts[2]) == 0, "held");
        require(accounts[2].balance == 99, "written");
    }

    function it_clears_a_whole_struct() public {
        fill(3);
        Accounts.close(accounts, 3);
        require(accounts[3].balance == 0, "balance");
        require(accounts[3].history.length == 0, "history");
        require(accounts[3].pos.amount == 0, "pos");
    }

    function it_clears_an_array() public {
        fill(4);
        Accounts.clearHistory(accounts[4]);
        require(accounts[4].history.length == 0, "history");
        require(accounts[4].balance == 5, "balance");
    }

    function it_copies_an_array_between_places() public {
        fill(5);
        Accounts.copyHistory(accounts[6], accounts[5]);
        accounts[5].history[0] = 9;
        require(accounts[6].history.length == 2, "length");
        require(accounts[6].history[0] == 1 && accounts[6].history[1] == 2, "elements");
    }

    function it_copies_a_struct_between_places() public {
        fill(7);
        Accounts.copyPos(accounts[8], accounts[7]);
        accounts[7].pos.amount = 9;
        require(accounts[8].pos.amount == 7, "amount");
        require(accounts[8].pos.owner == address(0x7), "owner");
    }

    function it_copies_a_struct_entry_of_a_mapping() public {
        fill(9);
        Accounts.copyAccount(accounts, 10, 9);
        require(accounts[10].balance == 5, "balance");
        require(accounts[10].history.length == 2, "history");
        require(accounts[10].pos.amount == 7, "pos");
    }

    function it_copies_a_struct_into_memory() public {
        fill(11);
        Account memory copy = Accounts.snapshot(accounts[11]);
        accounts[11].balance = 9;
        accounts[11].history[0] = 9;
        require(copy.balance == 5, "balance followed storage");
        require(copy.history[0] == 1, "history followed storage");
    }
}
