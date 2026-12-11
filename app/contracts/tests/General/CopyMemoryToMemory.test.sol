// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Assigning an array or struct in memory to another memory variable
/// @notice Nothing is copied: both names refer to one array or struct, and a
///         write through either is seen through the other. Giving a name a
///         new array or struct leaves the other name with the old one.

struct Pos { uint amount; address owner; }
struct Bag { uint id; uint[] items; }
struct Outer { uint id; Pos inner; }

contract Describe_CopyMemoryToMemory {
    function setFirst(uint[] memory xs, uint v) internal { xs[0] = v; }
    function setAmount(Pos memory p, uint v) internal { p.amount = v; }
    function same(uint[] memory xs) internal returns (uint[] memory) { return xs; }
    function sameStruct(Pos memory p) internal returns (Pos memory) { return p; }
    function replace(uint[] memory xs) internal { xs = new uint[](1); xs[0] = 7; }
    function both(uint[] memory xs, Pos memory p) internal returns (uint[] memory, Pos memory) { return (xs, p); }

    // Arrays.

    function it_shares_an_array_between_two_variables() public {
        uint[] memory m1 = new uint[](2);
        uint[] memory m2 = m1;
        m2[0] = 9;
        m1[1] = 8;
        require(m1[0] == 9, "write through the second name");
        require(m2[1] == 8, "write through the first name");
    }

    function it_shares_an_array_assigned_to_an_existing_variable() public {
        uint[] memory m1 = new uint[](2);
        uint[] memory m2 = new uint[](5);
        m2 = m1;
        m2[0] = 9;
        require(m2.length == 2, "length");
        require(m1[0] == 9, "not shared");
    }

    function it_shares_an_array_with_a_function_it_is_given_to() public {
        uint[] memory m = new uint[](1);
        setFirst(m, 9);
        require(m[0] == 9, "not shared");
    }

    function it_shares_an_array_a_function_returns() public {
        uint[] memory m = new uint[](1);
        uint[] memory r = same(m);
        r[0] = 9;
        require(m[0] == 9, "not shared");
    }

    function it_leaves_the_other_name_alone_when_one_is_given_a_new_array() public {
        uint[] memory m1 = new uint[](2);
        m1[0] = 1;
        uint[] memory m2 = m1;
        m2 = new uint[](3);
        m2[0] = 9;
        require(m1.length == 2, "length");
        require(m1[0] == 1, "element");
    }

    function it_leaves_the_caller_alone_when_a_function_replaces_its_parameter() public {
        uint[] memory m = new uint[](2);
        m[0] = 1;
        replace(m);
        require(m.length == 2, "length");
        require(m[0] == 1, "element");
    }

    function it_shares_an_array_of_arrays_row() public {
        uint[][] memory grid = new uint[][](2);
        grid[0] = new uint[](2);
        uint[] memory row = grid[0];
        row[1] = 9;
        require(grid[0][1] == 9, "not shared");
    }

    // Structs.

    function it_shares_a_struct_between_two_variables() public {
        Pos memory m1 = Pos(5, address(0x5));
        Pos memory m2 = m1;
        m2.amount = 9;
        m1.owner = address(0x8);
        require(m1.amount == 9, "write through the second name");
        require(m2.owner == address(0x8), "write through the first name");
    }

    function it_shares_a_struct_of_zeros_between_two_variables() public {
        Pos memory m1;
        Pos memory m2 = m1;
        m2.amount = 9;
        require(m1.amount == 9, "not shared");
    }

    function it_shares_a_struct_with_a_function_it_is_given_to() public {
        Pos memory m = Pos(5, address(0x5));
        setAmount(m, 9);
        require(m.amount == 9, "not shared");
    }

    function it_shares_a_struct_a_function_returns() public {
        Pos memory m = Pos(5, address(0x5));
        Pos memory r = sameStruct(m);
        r.amount = 9;
        require(m.amount == 9, "not shared");
    }

    function it_shares_the_array_inside_a_struct() public {
        Bag memory b1;
        b1.items = new uint[](1);
        Bag memory b2 = b1;
        b2.items[0] = 9;
        require(b1.items[0] == 9, "not shared");
    }

    function it_shares_an_array_put_into_a_struct() public {
        uint[] memory items = new uint[](1);
        Bag memory b;
        b.items = items;
        items[0] = 9;
        require(b.items[0] == 9, "not shared");
    }

    function it_shares_the_struct_inside_a_struct() public {
        Outer memory o;
        o.inner = Pos(5, address(0x5));
        Pos memory inner = o.inner;
        inner.amount = 9;
        require(o.inner.amount == 9, "not shared");
    }

    function it_shares_a_struct_element_of_an_array() public {
        Pos[] memory ps = new Pos[](1);
        ps[0] = Pos(5, address(0x5));
        Pos memory first = ps[0];
        first.amount = 9;
        require(ps[0].amount == 9, "not shared");
    }

    function it_leaves_the_other_name_alone_when_one_is_given_a_new_struct() public {
        Pos memory m1 = Pos(5, address(0x5));
        Pos memory m2 = m1;
        m2 = Pos(9, address(0x9));
        require(m1.amount == 5, "amount");
    }

    // The values inside are still copied as values.

    function it_copies_a_number_out_of_a_memory_array() public {
        uint[] memory m = new uint[](1);
        m[0] = 5;
        uint n = m[0];
        m[0] = 9;
        require(n == 5, "number followed the array");
    }

    function it_copies_a_number_out_of_a_memory_struct() public {
        Pos memory m = Pos(5, address(0x5));
        uint n = m.amount;
        m.amount = 9;
        require(n == 5, "number followed the struct");
    }

    function it_shares_an_array_and_a_struct_returned_in_a_tuple() public {
        uint[] memory xs = new uint[](2);
        Pos memory p = Pos(5, address(0x5));
        (uint[] memory zs, Pos memory q) = both(xs, p);
        zs[1] = 6;
        q.amount = 9;
        require(xs[1] == 6, "array not shared");
        require(p.amount == 9, "struct not shared");
    }
}
