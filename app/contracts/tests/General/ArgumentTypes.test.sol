// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title The types of arguments
/// @notice A value that has a type never changes type. What arrives without
///         one, a literal as a transaction sends it, takes the type the
///         function declares for it, in a struct or an array as anywhere
///         else, and is refused when it cannot be of that type.

enum Kind { None, Some, Other }
struct Pay { address to; uint amount; }
struct Rec { Kind kind; uint amount; }
struct Outer { uint id; Pay inner; }

contract Other { }

contract Target {
    mapping(address => bool) public blocked;
    function blockIt(address a) public { blocked[a] = true; }

    function takeInt(uint n) public returns (uint) { return n; }
    function takeAddress(address a) public returns (bool) { return blocked[a] && a == address(0x5); }
    function takeBool(bool b) public returns (bool) { return b; }
    function takeString(string s) public returns (string) { return s; }
    function takeEnum(Kind k) public returns (bool) { return k == Kind.Some; }
    function takeContract(Other o) public returns (bool) { return address(o) == address(0x5); }
    function takePay(Pay p) public returns (bool) { return blocked[p.to] && p.to == address(0x5); }
    function takeRec(Rec r) public returns (bool) { return r.kind == Kind.Some; }
    function takeOuter(Outer o) public returns (bool) { return blocked[o.inner.to] && o.inner.to == address(0x5); }
    function takeAddresses(address[] xs) public returns (bool) { return blocked[xs[0]] && xs[0] == address(0x5); }
    function takePays(Pay[] ps) public returns (bool) { return blocked[ps[0].to] && ps[0].to == address(0x5); }
}

/// The same functions as a caller that sends other kinds of value sees them.
interface Loose {
    struct Pay { uint to; uint amount; }
    struct Rec { uint kind; uint amount; }
    struct Outer { uint id; Pay inner; }
    function takeInt(address n) external returns (uint);
    function takeAddress(uint a) external returns (bool);
    function takeBool(uint b) external returns (bool);
    function takeString(uint s) external returns (string);
    function takeEnum(uint k) external returns (bool);
    function takeContract(uint o) external returns (bool);
    function takePay(Pay p) external returns (bool);
    function takeRec(Rec r) external returns (bool);
    function takeOuter(Outer o) external returns (bool);
    function takeAddresses(uint[] xs) external returns (bool);
    function takePays(Pay[] ps) external returns (bool);
}

interface Looser {
    struct Pay { string to; uint amount; }
    function takeInt(bool n) external returns (uint);
    function takeAddress(string a) external returns (bool);
    function takePay(Pay p) external returns (bool);
    function takeEnum(address k) external returns (bool);
}

interface Loosest {
    function takePay(uint p) external returns (bool);
    function takeRec(address r) external returns (bool);
}

contract Describe_ArgumentTypes {
    Target t;
    Loose loose;
    Looser looser;
    Loosest loosest;

    function beforeAll() public {
        t = new Target();
        t.blockIt(address(0x5));
        loose = Loose(address(t));
        looser = Looser(address(t));
        loosest = Loosest(address(t));
    }

    // A number takes the declared type.

    function it_reads_a_number_as_the_declared_address() public {
        require(loose.takeAddress(5), "not the address");
    }

    function it_reads_a_number_as_the_declared_enum() public {
        require(loose.takeEnum(1), "not the enum value");
    }

    function it_reads_a_number_as_the_declared_contract() public {
        require(loose.takeContract(5), "not the contract");
    }

    function it_reads_a_number_in_a_struct_as_the_declared_address() public {
        require(loose.takePay(Loose.Pay(5, 1)), "not the address");
    }

    function it_reads_a_number_in_a_struct_as_the_declared_enum() public {
        require(loose.takeRec(Loose.Rec(1, 1)), "not the enum value");
    }

    function it_reads_a_number_in_a_struct_in_a_struct_as_the_declared_address() public {
        require(loose.takeOuter(Loose.Outer(1, Loose.Pay(5, 1))), "not the address");
    }

    function it_reads_numbers_in_an_array_as_the_declared_addresses() public {
        uint[] memory xs = new uint[](1);
        xs[0] = 5;
        require(loose.takeAddresses(xs), "not the address");
    }

    function it_reads_a_number_in_a_struct_in_an_array_as_the_declared_address() public {
        Loose.Pay[] memory ps = new Loose.Pay[](1);
        ps[0] = Loose.Pay(5, 1);
        require(loose.takePays(ps), "not the address");
    }

    // What cannot be of the declared type is refused.

    function it_refuses_a_number_no_member_of_the_enum_has() public {
        bool taken = true;
        try loose.takeEnum(7) returns (bool r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_a_number_in_a_struct_no_member_of_the_enum_has() public {
        bool taken = true;
        try loose.takeRec(Loose.Rec(7, 1)) returns (bool r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_a_number_too_large_for_an_address() public {
        bool taken = true;
        try loose.takeAddress(2 ** 160) returns (bool r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_an_address_for_a_number() public {
        bool taken = true;
        try loose.takeInt(address(0x5)) returns (uint r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_a_number_for_a_bool() public {
        bool taken = true;
        try loose.takeBool(1) returns (bool r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_a_number_for_a_string() public {
        bool taken = true;
        try loose.takeString(5) returns (string r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_a_bool_for_a_number() public {
        bool taken = true;
        try looser.takeInt(true) returns (uint r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_a_string_for_an_address() public {
        bool taken = true;
        try looser.takeAddress("5") returns (bool r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_a_string_in_a_struct_for_an_address() public {
        bool taken = true;
        try looser.takePay(Looser.Pay("5", 1)) returns (bool r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_an_address_for_an_enum() public {
        bool taken = true;
        try looser.takeEnum(address(0x1)) returns (bool r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_a_number_for_a_struct() public {
        bool taken = true;
        try loosest.takePay(5) returns (bool r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    function it_refuses_an_address_for_a_struct() public {
        bool taken = true;
        try loosest.takeRec(address(0x5)) returns (bool r) { } catch { taken = false; }
        require(!taken, "taken");
    }

    // Values of the declared type pass as they are.

    function it_takes_values_of_the_declared_types() public {
        require(t.takeInt(5) == 5, "number");
        require(t.takeAddress(address(0x5)), "address");
        require(t.takeBool(true), "bool");
        require(t.takeString("five") == "five", "string");
        require(t.takeEnum(Kind.Some), "enum");
        require(t.takeContract(Other(address(0x5))), "contract");
        require(t.takePay(Pay(address(0x5), 1)), "struct");
        require(t.takeRec(Rec(Kind.Some, 1)), "struct holding an enum");
        require(t.takeOuter(Outer(1, Pay(address(0x5), 1))), "struct holding a struct");
    }
}
