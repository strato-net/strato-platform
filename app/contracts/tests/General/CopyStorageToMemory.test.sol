// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Reading an array or struct from storage into memory
/// @notice Memory receives an independent copy of everything the array or
///         struct holds. Afterwards neither follows a change to the other.

struct Pos { uint amount; address owner; }
struct Bag { uint id; uint[] items; }
struct Outer { uint id; Pos inner; }

contract Describe_CopyStorageToMemory {
    uint[] a1; uint[] none;
    Pos p1;
    Bag g1;
    Outer o1;
    Pos[] ps1;
    mapping(uint => Pos) mp;
    mapping(uint => uint[]) ma;

    // Every test starts from empty storage.
    function beforeEach() public {
        delete a1; delete none; delete p1; delete g1; delete o1; delete ps1;
        delete mp[50]; delete mp[51]; delete mp[60]; delete mp[61]; delete ma[1];
    }

    function loadArray() internal returns (uint[] memory) { return a1; }
    function loadStruct() internal returns (Pos memory) { return p1; }
    function setFirst(uint[] memory xs, uint v) internal { xs[0] = v; }
    function setAmount(Pos memory p, uint v) internal { p.amount = v; }
    function firstOf(uint[] memory xs) internal returns (uint) { return xs[0]; }
    function arrayAndNumber() internal returns (uint[] memory, uint) { return (a1, 5); }
    function structAndNumber() internal returns (Pos memory, uint) { return (p1, 5); }

    // Arrays.

    function it_copies_an_array_into_a_new_variable() public {
        a1.push(1); a1.push(2);
        uint[] memory m = a1;
        require(m.length == 2, "length");
        require(m[0] == 1 && m[1] == 2, "elements");
    }

    function it_keeps_storage_when_the_memory_array_is_written() public {
        a1.push(1); a1.push(2);
        uint[] memory m = a1;
        m[0] = 9;
        require(a1[0] == 1, "storage changed");
    }

    function it_keeps_the_memory_array_when_storage_is_written() public {
        a1.push(1); a1.push(2);
        uint[] memory m = a1;
        a1[1] = 8;
        a1.push(3);
        require(m[1] == 2, "element followed storage");
        require(m.length == 2, "length followed storage");
    }

    function it_copies_an_array_into_an_existing_variable() public {
        a1.push(1); a1.push(2);
        uint[] memory m = new uint[](5);
        m = a1;
        a1[0] = 9;
        require(m.length == 2, "length");
        require(m[0] == 1, "element");
    }

    function it_copies_an_empty_array() public {
        uint[] memory m = none;
        none.push(4);
        require(m.length == 0, "length");
    }

    function it_copies_an_array_entry_of_a_mapping() public {
        ma[1].push(3);
        uint[] memory m = ma[1];
        ma[1][0] = 9;
        require(m.length == 1, "length");
        require(m[0] == 3, "element");
    }

    function it_copies_an_array_returned_by_a_function() public {
        a1.push(1);
        uint[] memory m = loadArray();
        a1[0] = 9;
        require(m[0] == 1, "followed storage");
        m[0] = 7;
        require(a1[0] == 9, "storage changed");
    }

    function it_copies_an_array_given_to_a_memory_parameter() public {
        a1.push(1);
        setFirst(a1, 9);
        require(a1[0] == 1, "storage changed");
        require(firstOf(a1) == 1, "value");
    }

    // Structs.

    function it_copies_a_struct_into_a_new_variable() public {
        p1 = Pos(5, address(0x5));
        Pos memory m = p1;
        require(m.amount == 5, "amount");
        require(m.owner == address(0x5), "owner");
    }

    function it_keeps_storage_when_the_memory_struct_is_written() public {
        p1 = Pos(5, address(0x5));
        Pos memory m = p1;
        m.amount = 9;
        require(p1.amount == 5, "storage changed");
    }

    function it_keeps_the_memory_struct_when_storage_is_written() public {
        p1 = Pos(5, address(0x5));
        Pos memory m = p1;
        p1.amount = 7;
        require(m.amount == 5, "followed storage");
    }

    function it_copies_an_unset_struct() public {
        Pos memory m = mp[50];
        mp[50].amount = 7;
        require(m.amount == 0, "amount");
        require(m.owner == address(0), "owner");
    }

    function it_copies_a_struct_with_an_unset_field() public {
        mp[51].amount = 5;
        Pos memory m = mp[51];
        mp[51].owner = address(0x7);
        require(m.amount == 5, "amount");
        require(m.owner == address(0), "owner");
    }

    function it_copies_a_struct_returned_by_a_function() public {
        p1 = Pos(5, address(0x5));
        Pos memory m = loadStruct();
        p1.amount = 9;
        require(m.amount == 5, "followed storage");
    }

    function it_copies_a_struct_given_to_a_memory_parameter() public {
        p1 = Pos(5, address(0x5));
        setAmount(p1, 9);
        require(p1.amount == 5, "storage changed");
    }

    function it_copies_a_struct_holding_an_array() public {
        g1.id = 1;
        g1.items.push(4); g1.items.push(5);
        Bag memory m = g1;
        g1.items[0] = 8;
        m.items[1] = 9;
        require(m.id == 1, "id");
        require(m.items.length == 2, "length");
        require(m.items[0] == 4, "followed storage");
        require(g1.items[1] == 5, "storage changed");
    }

    function it_copies_a_struct_holding_a_struct() public {
        o1.id = 1;
        o1.inner = Pos(5, address(0x5));
        Outer memory m = o1;
        o1.inner.amount = 9;
        require(m.id == 1, "id");
        require(m.inner.amount == 5, "inner followed storage");
    }

    function it_copies_an_array_of_structs() public {
        ps1.push(Pos(1, address(0x1)));
        ps1.push(Pos(2, address(0x2)));
        Pos[] memory m = ps1;
        ps1[1].amount = 9;
        require(m.length == 2, "length");
        require(m[1].amount == 2, "followed storage");
    }

    function it_copies_a_struct_element_of_an_array() public {
        ps1.push(Pos(1, address(0x1)));
        Pos memory m = ps1[0];
        ps1[0].amount = 9;
        m.owner = address(0x8);
        require(m.amount == 1, "followed storage");
        require(ps1[0].owner == address(0x1), "storage changed");
    }

    // Every way into memory copies.

    function it_copies_an_array_declared_from_a_tuple() public {
        a1.push(1); a1.push(2);
        (uint[] memory r, uint n) = arrayAndNumber();
        r[0] = 9;
        a1[1] = 8;
        require(n == 5, "number");
        require(a1[0] == 1, "storage changed");
        require(r[1] == 2, "followed storage");
    }

    function it_copies_a_struct_declared_from_a_tuple() public {
        p1 = Pos(5, address(0x5));
        (Pos memory r, uint n) = structAndNumber();
        r.amount = 9;
        require(p1.amount == 5, "storage changed");
    }

    function it_copies_an_array_put_into_a_new_struct() public {
        a1.push(4); a1.push(5);
        Bag memory b = Bag(1, a1);
        a1[0] = 8;
        b.items[1] = 9;
        require(b.items.length == 2, "length");
        require(b.items[0] == 4, "followed storage");
        require(a1[1] == 5, "storage changed");
    }

    function it_copies_a_struct_put_into_a_new_struct() public {
        p1 = Pos(5, address(0x5));
        Outer memory o = Outer(1, p1);
        p1.amount = 9;
        require(o.inner.amount == 5, "followed storage");
    }

    function it_copies_a_struct_assigned_to_an_element_of_a_memory_array() public {
        mp[60] = Pos(5, address(0x5));
        Pos[] memory out = new Pos[](1);
        out[0] = mp[60];
        mp[60].amount = 50;
        out[0].owner = address(0x8);
        require(out[0].amount == 5, "followed storage");
        require(mp[60].owner == address(0x5), "storage changed");
    }

    function it_copies_an_array_assigned_to_a_field_of_a_memory_struct() public {
        a1.push(4);
        Bag memory b;
        b.items = a1;
        a1[0] = 8;
        require(b.items[0] == 4, "followed storage");
    }

    function it_copies_what_a_function_returns_before_it_is_passed_on() public {
        a1.push(1);
        setFirst(loadArray(), 9);
        require(a1[0] == 1, "storage changed");
    }

    function it_encodes_an_array_in_storage_by_its_contents() public {
        a1.push(1); a1.push(2);
        none.push(1); none.push(3);
        uint[] memory m = a1;
        require(keccak256(abi.encode(a1)) != keccak256(abi.encode(none)), "two arrays encode alike");
        require(keccak256(abi.encode(a1)) == keccak256(abi.encode(m)), "storage and its copy encode differently");
    }

    modifier thenChange() { _; p1.amount = 9; }

    function loadThenChange() internal thenChange returns (Pos memory) { return p1; }

    function it_returns_what_storage_held_before_the_rest_of_a_modifier_ran() public {
        p1 = Pos(5, address(0x5));
        Pos memory m = loadThenChange();
        require(m.amount == 5, "copy taken after the modifier");
        require(p1.amount == 9, "modifier did not run");
    }

    function it_hashes_a_struct_in_storage_by_its_contents() public {
        p1 = Pos(5, address(0x5));
        mp[61] = Pos(6, address(0x5));
        Pos memory m = p1;
        require(keccak256(p1) != keccak256(mp[61]), "two structs hash alike");
        require(keccak256(p1) == keccak256(m), "storage and its copy hash differently");
    }
}
