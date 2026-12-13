// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title A local variable or parameter declared storage
/// @notice It is another name for a place in storage: nothing is copied, a
///         write through it lands in storage, and it sees every later write.
///         Assigning to one of its members copies into storage as any other
///         write to storage does.

struct Pos { uint amount; address owner; }
struct Bag { uint id; uint[] items; }
struct Outer { uint id; Pos inner; }

/// Asks for something a storage reference cannot do.
contract Misuse {
    Pos p1;
    function assignMemoryToReference() public { Pos memory m = Pos(5, address(0x5)); Pos storage q = p1; q = m; }
}

contract Describe_CopyStorageReferences {
    uint[] a1; uint[] a2;
    Pos p1; Pos p2;
    Bag g1;
    Outer o1; Outer o2;
    Pos[] ps1;
    mapping(uint => Pos) mp;
    mapping(uint => uint[]) ma;
    mapping(uint => mapping(uint => uint)) grid;

    // Every test starts from empty storage.
    function beforeEach() public {
        delete a1; delete a2; delete p1; delete p2; delete g1; delete o1; delete o2; delete ps1;
        delete mp[3]; delete mp[7]; delete mp[9]; delete ma[7]; delete grid[1][2];
    }

    function setFirst(uint[] storage xs, uint v) internal { xs[0] = v; }
    function setAmount(Pos storage p, uint v) internal { p.amount = v; }
    function append(uint[] storage xs, uint v) internal { xs.push(v); }
    function entry(uint id) internal returns (Pos storage) { return mp[id]; }

    // Arrays.

    function it_writes_through_to_an_array() public {
        a1.push(1); a1.push(2);
        uint[] storage p = a1;
        p[0] = 9;
        require(a1[0] == 9, "write lost");
    }

    function it_pushes_through_to_an_array() public {
        uint[] storage p = a1;
        p.push(3);
        require(a1.length == 1, "length");
        require(a1[0] == 3, "element");
    }

    function it_sees_later_writes_to_an_array() public {
        a1.push(1);
        uint[] storage p = a1;
        a1[0] = 9;
        a1.push(2);
        require(p[0] == 9, "element");
        require(p.length == 2, "length");
    }

    function it_names_an_array_entry_of_a_mapping_that_was_never_written() public {
        uint[] storage p = ma[7];
        p.push(4);
        require(ma[7].length == 1, "length");
        require(ma[7][0] == 4, "element");
    }

    function it_writes_through_an_array_parameter() public {
        a1.push(1);
        setFirst(a1, 9);
        append(a1, 2);
        require(a1[0] == 9, "write lost");
        require(a1.length == 2, "push lost");
    }

    function it_names_the_array_inside_a_struct() public {
        uint[] storage items = g1.items;
        items.push(4);
        require(g1.items.length == 1, "length");
        require(g1.items[0] == 4, "element");
    }

    function it_moves_to_another_array_without_copying() public {
        a1.push(1);
        a2.push(2);
        uint[] storage p = a1;
        p = a2;
        p[0] = 9;
        require(a2[0] == 9, "write lost");
        require(a1[0] == 1, "first array changed");
        require(a1.length == 1 && a2.length == 1, "an array was copied");
    }

    // Structs.

    function it_writes_through_to_a_struct() public {
        p1 = Pos(5, address(0x5));
        Pos storage q = p1;
        q.amount = 9;
        require(p1.amount == 9, "write lost");
        require(p1.owner == address(0x5), "owner");
    }

    function it_sees_later_writes_to_a_struct() public {
        p1 = Pos(5, address(0x5));
        Pos storage q = p1;
        p1.amount = 9;
        require(q.amount == 9, "stale");
    }

    function it_names_a_struct_entry_of_a_mapping_that_was_never_written() public {
        Pos storage q = mp[7];
        require(q.amount == 0, "unset amount");
        q.amount = 4;
        require(mp[7].amount == 4, "write lost");
    }

    function it_names_a_struct_element_of_an_array() public {
        ps1.push(Pos(1, address(0x1)));
        Pos storage q = ps1[0];
        q.amount = 9;
        require(ps1[0].amount == 9, "write lost");
    }

    function it_names_the_struct_inside_a_struct() public {
        Pos storage inner = o1.inner;
        inner.amount = 4;
        require(o1.inner.amount == 4, "write lost");
    }

    function it_writes_through_a_struct_parameter() public {
        p1 = Pos(5, address(0x5));
        setAmount(p1, 9);
        require(p1.amount == 9, "write lost");
    }

    function it_writes_through_a_struct_a_function_returns() public {
        Pos storage q = entry(3);
        q.amount = 4;
        require(mp[3].amount == 4, "write lost");
    }

    function it_moves_to_another_struct_without_copying() public {
        p1 = Pos(1, address(0x1));
        p2 = Pos(2, address(0x2));
        Pos storage q = p1;
        q = p2;
        q.amount = 9;
        require(p2.amount == 9, "write lost");
        require(p1.amount == 1, "first struct changed");
    }

    function it_names_an_inner_mapping() public {
        mapping(uint => uint) storage row = grid[1];
        row[2] = 5;
        require(grid[1][2] == 5, "write lost");
    }

    // Assigning to a member copies.

    function it_copies_a_struct_assigned_to_a_member() public {
        o1.inner = Pos(5, address(0x5));
        Outer storage o = o2;
        o.inner = o1.inner;
        o1.inner.amount = 9;
        require(o2.inner.amount == 5, "not copied");
    }

    function it_copies_a_memory_struct_assigned_through_a_reference() public {
        Pos memory m = Pos(5, address(0x5));
        Pos storage q = mp[9];
        q.amount = m.amount;
        q.owner = m.owner;
        m.amount = 9;
        require(mp[9].amount == 5, "amount");
        require(mp[9].owner == address(0x5), "owner");
    }

    function it_binds_a_reference_declared_without_a_value() public {
        p1 = Pos(1, address(0x1));
        Pos storage s;
        s = p1;
        s.amount = 5;
        require(p1.amount == 5, "write went to a copy");
    }

    // What a storage reference cannot do.

    function it_refuses_a_memory_struct_assigned_to_a_reference() public {
        Misuse misuse = new Misuse();
        bool done = true;
        try misuse.assignMemoryToReference() { } catch { done = false; }
        require(!done, "accepted");
    }
}
