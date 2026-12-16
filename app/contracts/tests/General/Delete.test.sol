// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title delete
/// @notice delete assigns the initial value of the type: zero for a value, a
///         struct with every member reset, an array of length zero. It
///         reaches into structs and arrays, and leaves mappings alone.

enum Kind { None, Some }
struct Pos { uint amount; address owner; }
struct Bag { uint id; uint[] items; }
struct Outer { uint id; Pos inner; }
struct Book { uint id; mapping(uint => uint) pages; }
struct Fixed { uint id; uint[3] slots; }

contract Describe_Delete {
    uint n;
    bool flag;
    address account;
    string text;
    Kind kind;
    uint[] a1;
    Pos p1;
    Bag g1;
    Outer o1;
    Book book;
    Pos[] ps1;
    uint[][] nn1;
    mapping(uint => uint) number;
    mapping(uint => Pos) mp;
    mapping(uint => uint[]) ma;
    mapping(uint => Bag) mg;
    uint[3] f1;
    mapping(uint => Fixed) mf;

    // Every test starts from empty storage.
    function beforeEach() public {
        delete a1; delete p1; delete g1; delete o1; delete ps1; delete nn1;
        delete mp[1]; delete ma[1]; delete mg[1]; delete f1; delete mf[1];
    }

    // Values.

    function it_resets_a_number() public {
        n = 5;
        delete n;
        require(n == 0, "number");
    }

    function it_resets_values_of_each_kind() public {
        flag = true; account = address(0x5); text = "five"; kind = Kind.Some;
        delete flag; delete account; delete text; delete kind;
        require(!flag, "flag");
        require(account == address(0), "address");
        require(text == "", "string");
        require(kind == Kind.None, "enum");
    }

    function it_resets_an_entry_of_a_mapping() public {
        number[1] = 5;
        delete number[1];
        require(number[1] == 0, "entry");
    }

    function it_resets_one_field_of_a_struct() public {
        p1 = Pos(5, address(0x5));
        delete p1.amount;
        require(p1.amount == 0, "amount");
        require(p1.owner == address(0x5), "owner");
    }

    // Structs.

    function it_resets_every_field_of_a_struct() public {
        p1 = Pos(5, address(0x5));
        delete p1;
        require(p1.amount == 0, "amount");
        require(p1.owner == address(0), "owner");
    }

    function it_resets_a_struct_entry_of_a_mapping() public {
        mp[1] = Pos(5, address(0x5));
        delete mp[1];
        require(mp[1].amount == 0, "amount");
        require(mp[1].owner == address(0), "owner");
    }

    function it_resets_a_struct_element_of_an_array() public {
        ps1.push(Pos(1, address(0x1)));
        ps1.push(Pos(2, address(0x2)));
        delete ps1[0];
        require(ps1.length == 2, "length");
        require(ps1[0].amount == 0 && ps1[0].owner == address(0), "element");
        require(ps1[1].amount == 2, "other element");
    }

    function it_empties_the_array_inside_a_struct() public {
        g1.id = 1;
        g1.items.push(4); g1.items.push(5);
        delete g1;
        require(g1.id == 0, "id");
        require(g1.items.length == 0, "length");
        g1.items.push(0);
        require(g1.items[0] == 0, "old element came back");
    }

    function it_empties_the_array_inside_a_struct_entry_of_a_mapping() public {
        mg[1].id = 1;
        mg[1].items.push(4);
        delete mg[1];
        require(mg[1].id == 0, "id");
        require(mg[1].items.length == 0, "length");
    }

    function it_resets_the_struct_inside_a_struct() public {
        o1.id = 1;
        o1.inner = Pos(5, address(0x5));
        delete o1;
        require(o1.id == 0, "id");
        require(o1.inner.amount == 0, "inner amount");
        require(o1.inner.owner == address(0), "inner owner");
    }

    function it_leaves_the_mapping_inside_a_struct() public {
        book.id = 1;
        book.pages[3] = 7;
        delete book;
        require(book.id == 0, "id");
        require(book.pages[3] == 7, "mapping entry");
    }

    // Arrays.

    function it_empties_an_array() public {
        a1.push(1); a1.push(2);
        delete a1;
        require(a1.length == 0, "length");
        a1.push(0);
        require(a1[0] == 0, "old element came back");
    }

    function it_resets_one_element_and_keeps_the_length() public {
        a1.push(1); a1.push(2);
        delete a1[0];
        require(a1.length == 2, "length");
        require(a1[0] == 0, "element");
        require(a1[1] == 2, "other element");
    }

    function it_empties_an_array_entry_of_a_mapping() public {
        ma[1].push(3); ma[1].push(4);
        delete ma[1];
        require(ma[1].length == 0, "length");
    }

    function it_empties_an_array_of_structs() public {
        ps1.push(Pos(1, address(0x1)));
        delete ps1;
        require(ps1.length == 0, "length");
        ps1.push(Pos(0, address(0)));
        require(ps1[0].amount == 0, "old element came back");
    }

    function it_empties_a_row_of_an_array_of_arrays() public {
        uint[] memory row = new uint[](2);
        row[1] = 2;
        nn1.push(row);
        delete nn1[0];
        require(nn1.length == 1, "length");
        require(nn1[0].length == 0, "row length");
    }

    // Memory.

    function it_resets_a_local_number() public {
        uint x = 5;
        delete x;
        require(x == 0, "number");
    }

    function it_resets_a_memory_struct() public {
        Pos memory m = Pos(5, address(0x5));
        delete m;
        require(m.amount == 0, "amount");
        require(m.owner == address(0), "owner");
    }

    function it_gives_a_memory_variable_a_new_empty_array() public {
        uint[] memory m1 = new uint[](2);
        m1[0] = 5;
        uint[] memory m2 = m1;
        delete m1;
        require(m1.length == 0, "length");
        require(m2.length == 2 && m2[0] == 5, "the array it referred to was changed");
    }

    function it_resets_an_element_of_a_memory_array() public {
        uint[] memory m = new uint[](2);
        m[0] = 5; m[1] = 6;
        delete m[0];
        require(m[0] == 0, "element");
        require(m[1] == 6, "other element");
    }

    // Arrays of a fixed size keep their length.

    function it_resets_every_element_of_an_array_of_fixed_size() public {
        f1[0] = 1; f1[2] = 3;
        delete f1;
        require(f1[0] == 0 && f1[2] == 0, "elements");
    }

    function it_resets_an_array_of_fixed_size_inside_a_struct() public {
        mf[1].id = 1; mf[1].slots[1] = 9;
        delete mf[1];
        require(mf[1].id == 0, "id");
        require(mf[1].slots[1] == 0, "element");
    }

    // An array made shorter loses what is cut off.

    function it_clears_the_elements_cut_off_when_an_array_is_made_shorter() public {
        a1.push(1); a1.push(2); a1.push(3);
        a1.length = 1;
        a1.length = 3;
        require(a1[0] == 1, "kept element");
        require(a1[1] == 0 && a1[2] == 0, "cut elements came back");
    }

    function it_clears_a_struct_cut_off_when_an_array_is_made_shorter() public {
        ps1.push(Pos(1, address(0x1)));
        ps1.push(Pos(2, address(0x2)));
        ps1.length -= 1;
        ps1.length += 1;
        require(ps1[1].amount == 0 && ps1[1].owner == address(0), "cut struct came back");
    }

    // What cannot be deleted: source that asks for it does not compile.

    function compiles(string src) internal returns (bool) {
        try { create("A", src); } catch { return false; }
        return true;
    }

    function it_refuses_delete_of_a_mapping() public {
        require(!compiles("contract A { mapping(uint => uint) m; function f() public { delete m; } }"), "compiled");
    }

    function it_refuses_delete_of_a_mapping_inside_a_mapping() public {
        require(!compiles("contract A { mapping(uint => mapping(uint => uint)) m; function f() public { delete m[1]; } }"), "compiled");
    }

    function it_refuses_delete_of_a_storage_reference_to_a_struct() public {
        require(!compiles("struct P { uint n; } contract A { P p; function f() public { P storage q = p; delete q; } }"), "compiled");
    }

    function it_refuses_delete_of_a_storage_reference_to_an_array() public {
        require(!compiles("contract A { uint[] a; function f() public { uint[] storage q = a; delete q; } }"), "compiled");
    }

    function it_refuses_delete_of_a_struct_variable_declared_without_a_location() public {
        require(!compiles("struct P { uint n; } contract A { P p; function f() public { P q = p; delete q; } }"), "compiled");
    }

    function it_compiles_delete_of_a_number_variable() public {
        require(compiles("contract A { function f() public { uint n = 5; delete n; } }"), "refused");
    }

    function it_refuses_delete_of_a_storage_parameter() public {
        require(!compiles("contract A { uint[] a; function g(uint[] storage q) internal { delete q; } function f() public { g(a); } }"), "compiled");
    }

    function it_compiles_delete_of_what_a_storage_reference_holds() public {
        require(compiles("struct P { uint n; } contract A { P p; function f() public { P storage q = p; delete q.n; delete p; } }"), "refused");
    }
}
