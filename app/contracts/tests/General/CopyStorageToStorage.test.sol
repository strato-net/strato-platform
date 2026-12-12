// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Assigning one place in storage to another
/// @notice The assignment makes an independent copy of the whole array or
///         struct, whatever it holds. A source that holds nothing leaves the
///         destination holding nothing.

struct Pos { uint amount; address owner; }
struct Bag { uint id; uint[] items; }
struct Outer { uint id; Pos inner; }
struct Fixed { uint id; uint[3] slots; }

contract Describe_CopyStorageToStorage {
    uint[] a1; uint[] a2;
    Pos p1; Pos p2;
    Bag g1; Bag g2;
    Outer o1; Outer o2;
    Pos[] ps1; Pos[] ps2;
    uint[][] nn1; uint[][] nn2;
    mapping(uint => Pos) mp;
    mapping(uint => uint[]) ma;
    mapping(uint => Bag) mg;
    uint[3] f1; uint[3] f2;
    mapping(uint => Fixed) mf;

    // Every test starts from empty storage.
    function beforeEach() public {
        delete a1; delete a2; delete p1; delete p2; delete g1; delete g2; delete o1; delete o2;
        delete ps1; delete ps2; delete nn1; delete nn2;
        delete mp[1]; delete mp[2]; delete ma[1]; delete ma[2]; delete mg[1]; delete mg[2];
        delete f1; delete f2; delete mf[1]; delete mf[2];
    }

    // Arrays.

    function it_copies_an_array() public {
        a1.push(1); a1.push(2);
        a2 = a1;
        require(a2.length == 2, "length");
        require(a2[0] == 1 && a2[1] == 2, "elements");
    }

    function it_keeps_a_copied_array_apart_from_its_source() public {
        a1.push(1); a1.push(2);
        a2 = a1;
        a1[0] = 9;
        a2[1] = 8;
        require(a2[0] == 1, "copy followed source");
        require(a1[1] == 2, "source followed copy");
    }

    function it_copies_a_shorter_array_over_a_longer_one() public {
        a2.push(1); a2.push(2); a2.push(3);
        a1.push(7);
        a2 = a1;
        require(a2.length == 1, "length");
        require(a2[0] == 7, "element");
        a2.push(0);
        a2.push(0);
        require(a2[1] == 0 && a2[2] == 0, "old elements came back");
    }

    function it_copies_an_empty_array_over_a_full_one() public {
        a2.push(1); a2.push(2);
        a2 = a1;
        require(a2.length == 0, "length");
    }

    function it_copies_an_array_entry_of_a_mapping() public {
        ma[1].push(3); ma[1].push(4);
        ma[2] = ma[1];
        ma[1][0] = 9;
        require(ma[2].length == 2, "length");
        require(ma[2][0] == 3 && ma[2][1] == 4, "elements");
    }

    function it_copies_an_array_of_arrays() public {
        uint[] memory row = new uint[](2);
        row[0] = 1; row[1] = 2;
        nn1.push(row);
        nn2 = nn1;
        nn1[0][1] = 9;
        require(nn2.length == 1, "length");
        require(nn2[0].length == 2, "inner length");
        require(nn2[0][1] == 2, "element");
    }

    // Structs.

    function it_copies_a_struct() public {
        p1 = Pos(5, address(0x5));
        p2 = p1;
        require(p2.amount == 5, "amount");
        require(p2.owner == address(0x5), "owner");
    }

    function it_keeps_a_copied_struct_apart_from_its_source() public {
        p1 = Pos(5, address(0x5));
        p2 = p1;
        p1.amount = 9;
        p2.owner = address(0x8);
        require(p2.amount == 5, "copy followed source");
        require(p1.owner == address(0x5), "source followed copy");
    }

    function it_copies_a_struct_over_an_existing_one() public {
        p2 = Pos(7, address(0x7));
        p1 = Pos(5, address(0x5));
        p2 = p1;
        require(p2.amount == 5, "amount");
        require(p2.owner == address(0x5), "owner");
    }

    function it_copies_an_unset_struct_over_an_existing_one() public {
        p2 = Pos(7, address(0x7));
        p2 = mp[99];
        require(p2.amount == 0, "amount");
        require(p2.owner == address(0), "owner");
    }

    function it_copies_a_struct_with_an_unset_field_over_an_existing_one() public {
        p2 = Pos(7, address(0x7));
        p1.amount = 5;
        p2 = p1;
        require(p2.amount == 5, "amount");
        require(p2.owner == address(0), "owner");
    }

    function it_copies_a_struct_entry_of_a_mapping() public {
        mp[1] = Pos(5, address(0x5));
        mp[2] = mp[1];
        mp[1].amount = 9;
        require(mp[2].amount == 5, "amount");
        require(mp[2].owner == address(0x5), "owner");
    }

    function it_copies_a_struct_element_of_an_array() public {
        ps1.push(Pos(1, address(0x1)));
        ps1.push(Pos(2, address(0x2)));
        ps1[0] = ps1[1];
        ps1[1].amount = 9;
        require(ps1[0].amount == 2, "amount");
        require(ps1[0].owner == address(0x2), "owner");
    }

    function it_copies_a_struct_holding_an_array() public {
        g1.id = 1;
        g1.items.push(4); g1.items.push(5);
        g2 = g1;
        g1.items[1] = 8;
        require(g2.id == 1, "id");
        require(g2.items.length == 2, "length");
        require(g2.items[0] == 4 && g2.items[1] == 5, "elements");
    }

    function it_copies_a_struct_holding_an_empty_array_over_a_full_one() public {
        mg[2].id = 7;
        mg[2].items.push(4); mg[2].items.push(5);
        mg[1].id = 1;
        mg[2] = mg[1];
        require(mg[2].id == 1, "id");
        require(mg[2].items.length == 0, "length");
    }

    function it_copies_a_struct_holding_a_struct() public {
        o1.id = 1;
        o1.inner = Pos(5, address(0x5));
        o2 = o1;
        o1.inner.amount = 9;
        require(o2.id == 1, "id");
        require(o2.inner.amount == 5, "inner amount");
        require(o2.inner.owner == address(0x5), "inner owner");
    }

    function it_copies_an_inner_struct() public {
        o1.inner = Pos(5, address(0x5));
        o2.inner = o1.inner;
        o1.inner.amount = 9;
        require(o2.inner.amount == 5, "inner amount");
    }

    function it_copies_an_array_of_structs() public {
        ps1.push(Pos(1, address(0x1)));
        ps1.push(Pos(2, address(0x2)));
        ps2 = ps1;
        ps1[1].amount = 9;
        require(ps2.length == 2, "length");
        require(ps2[0].amount == 1 && ps2[1].amount == 2, "amounts");
        require(ps2[1].owner == address(0x2), "owner");
    }

    // Arrays of a fixed size.

    function it_copies_an_array_of_fixed_size() public {
        f1[0] = 1; f1[2] = 3;
        f2[1] = 7;
        f2 = f1;
        f1[0] = 9;
        require(f2[0] == 1 && f2[1] == 0 && f2[2] == 3, "elements");
    }

    function it_copies_a_struct_holding_an_array_of_fixed_size() public {
        mf[1].id = 1; mf[1].slots[2] = 5;
        mf[2].slots[0] = 8;
        mf[2] = mf[1];
        require(mf[2].id == 1, "id");
        require(mf[2].slots[2] == 5, "copied element");
        require(mf[2].slots[0] == 0, "old element");
    }

    function it_copies_an_array_of_fixed_size_into_memory() public {
        f1[0] = 1; f1[2] = 3;
        uint[3] memory m = f1;
        f1[0] = 9;
        require(m.length == 3, "length");
        require(m[0] == 1 && m[2] == 3, "elements");
    }
}
