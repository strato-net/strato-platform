// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title A variable keeps its type
/// @notice Source that assigns a variable to one of another type, or compares
///         the two, does not compile. A conversion has to be written out.

contract Describe_VariableTypes {
    function compiles(string body) internal returns (bool) {
        string src = "enum Kind { None, Some } contract Oracle { } contract A { uint n; uint m; address a; bool b; string s; Kind k; Oracle o; mapping(address => Oracle) oracles; function f() public { ";
        try { create("A", src + body + " } }"); } catch { return false; }
        return true;
    }

    // Assignment.

    function it_refuses_a_number_assigned_to_an_address() public {
        require(!compiles("a = n;"), "compiled");
    }

    function it_refuses_an_address_assigned_to_a_number() public {
        require(!compiles("n = a;"), "compiled");
    }

    function it_refuses_a_number_assigned_to_a_bool() public {
        require(!compiles("b = n;"), "compiled");
    }

    function it_refuses_a_number_assigned_to_a_string() public {
        require(!compiles("s = n;"), "compiled");
    }

    function it_refuses_a_string_assigned_to_a_number() public {
        require(!compiles("n = s;"), "compiled");
    }

    function it_refuses_a_number_assigned_to_an_enum() public {
        require(!compiles("k = n;"), "compiled");
    }

    function it_refuses_an_address_assigned_to_a_contract() public {
        require(!compiles("o = a;"), "compiled");
    }

    function it_refuses_an_address_assigned_to_a_contract_in_a_mapping() public {
        require(!compiles("oracles[a] = a;"), "compiled");
    }

    function it_refuses_a_local_declared_from_a_variable_of_another_type() public {
        require(!compiles("address x = n;"), "compiled");
    }

    // Comparison.

    function it_refuses_an_address_compared_with_a_number() public {
        require(!compiles("b = (a == n);"), "compiled");
    }

    function it_refuses_a_string_unequal_to_a_number() public {
        require(!compiles("b = (s != n);"), "compiled");
    }

    // What is written correctly compiles.

    function it_compiles_variables_of_one_type() public {
        require(compiles("n = m; b = (n == m); uint x = n;"), "refused");
    }

    function it_compiles_a_conversion_written_out() public {
        require(compiles("a = address(n); o = Oracle(a); oracles[a] = Oracle(a); b = (address(o) == a);"), "refused");
    }
}
