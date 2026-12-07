// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Writing an array or struct from memory into storage
/// @notice Storage receives an independent copy of everything the array or
///         struct holds, replacing what was there. Afterwards neither follows
///         a change to the other.

struct Pos { uint amount; address owner; }
struct Bag { uint id; uint[] items; }
struct Outer { uint id; Pos inner; }

contract Describe_CopyMemoryToStorage {
    uint[] a1;
    Pos p1;
    Bag g1;
    Outer o1;
    Pos[] ps1;
    uint[][] nn1;
    mapping(uint => Pos) mp;
    mapping(uint => uint[]) ma;

    // Every test starts from empty storage.
    function beforeEach() public {
        delete a1; delete p1; delete g1; delete o1; delete ps1; delete nn1;
        delete mp[1]; delete ma[1];
    }

    // Arrays.

    function it_copies_an_array() public {
        uint[] memory m = new uint[](2);
        m[0] = 1; m[1] = 2;
        a1 = m;
        require(a1.length == 2, "length");
        require(a1[0] == 1 && a1[1] == 2, "elements");
    }

    function it_keeps_storage_when_the_memory_array_is_written_later() public {
        uint[] memory m = new uint[](2);
        m[0] = 1;
        a1 = m;
        m[0] = 9;
        require(a1[0] == 1, "storage followed memory");
    }

    function it_keeps_the_memory_array_when_storage_is_written_later() public {
        uint[] memory m = new uint[](2);
        m[0] = 1;
        a1 = m;
        a1[0] = 9;
        require(m[0] == 1, "memory followed storage");
    }

    function it_copies_a_shorter_array_over_a_longer_one() public {
        a1.push(1); a1.push(2); a1.push(3);
        uint[] memory m = new uint[](1);
        m[0] = 7;
        a1 = m;
        require(a1.length == 1, "length");
        require(a1[0] == 7, "element");
        a1.push(0);
        require(a1[1] == 0, "old element came back");
    }

    function it_copies_an_empty_array_over_a_full_one() public {
        a1.push(1); a1.push(2);
        uint[] memory m = new uint[](0);
        a1 = m;
        require(a1.length == 0, "length");
    }

    function it_copies_an_array_of_zeros_over_a_full_one() public {
        a1.push(1); a1.push(2);
        uint[] memory m = new uint[](2);
        a1 = m;
        require(a1.length == 2, "length");
        require(a1[0] == 0 && a1[1] == 0, "elements");
    }

    function it_copies_an_array_into_an_entry_of_a_mapping() public {
        uint[] memory m = new uint[](1);
        m[0] = 3;
        ma[1] = m;
        m[0] = 9;
        require(ma[1].length == 1, "length");
        require(ma[1][0] == 3, "element");
    }

    function it_pushes_a_copy_of_an_array() public {
        uint[] memory row = new uint[](2);
        row[1] = 2;
        nn1.push(row);
        row[1] = 9;
        require(nn1[0].length == 2, "length");
        require(nn1[0][1] == 2, "element");
    }

    // Structs.

    function it_copies_a_struct() public {
        Pos memory m = Pos(5, address(0x5));
        p1 = m;
        require(p1.amount == 5, "amount");
        require(p1.owner == address(0x5), "owner");
    }

    function it_keeps_storage_when_the_memory_struct_is_written_later() public {
        Pos memory m = Pos(5, address(0x5));
        p1 = m;
        m.amount = 9;
        require(p1.amount == 5, "storage followed memory");
    }

    function it_keeps_the_memory_struct_when_storage_is_written_later() public {
        Pos memory m = Pos(5, address(0x5));
        p1 = m;
        p1.amount = 9;
        require(m.amount == 5, "memory followed storage");
    }

    function it_copies_a_struct_of_zeros_over_an_existing_one() public {
        p1 = Pos(7, address(0x7));
        Pos memory m;
        p1 = m;
        require(p1.amount == 0, "amount");
        require(p1.owner == address(0), "owner");
    }

    function it_copies_a_struct_built_in_place() public {
        p1 = Pos(7, address(0x7));
        p1 = Pos(0, address(0));
        require(p1.amount == 0, "amount");
        require(p1.owner == address(0), "owner");
    }

    function it_copies_a_struct_into_an_entry_of_a_mapping() public {
        Pos memory m = Pos(5, address(0x5));
        mp[1] = m;
        m.amount = 9;
        require(mp[1].amount == 5, "amount");
    }

    function it_pushes_a_copy_of_a_struct() public {
        Pos memory m = Pos(5, address(0x5));
        ps1.push(m);
        m.amount = 9;
        require(ps1[0].amount == 5, "storage followed memory");
    }

    function it_copies_a_struct_holding_an_array() public {
        Bag memory m;
        m.id = 1;
        m.items = new uint[](2);
        m.items[1] = 5;
        g1 = m;
        m.items[1] = 9;
        require(g1.id == 1, "id");
        require(g1.items.length == 2, "length");
        require(g1.items[1] == 5, "storage followed memory");
    }

    function it_copies_a_struct_holding_an_empty_array_over_a_full_one() public {
        g1.id = 7;
        g1.items.push(4); g1.items.push(5);
        Bag memory m;
        m.id = 1;
        g1 = m;
        require(g1.id == 1, "id");
        require(g1.items.length == 0, "length");
    }

    function it_copies_a_struct_holding_a_struct() public {
        Outer memory m;
        m.id = 1;
        m.inner = Pos(5, address(0x5));
        o1 = m;
        m.inner.amount = 9;
        require(o1.id == 1, "id");
        require(o1.inner.amount == 5, "storage followed memory");
    }

    function it_copies_an_array_of_structs() public {
        Pos[] memory m = new Pos[](2);
        m[0] = Pos(1, address(0x1));
        m[1] = Pos(2, address(0x2));
        ps1 = m;
        m[1].amount = 9;
        require(ps1.length == 2, "length");
        require(ps1[1].amount == 2, "storage followed memory");
    }
}
