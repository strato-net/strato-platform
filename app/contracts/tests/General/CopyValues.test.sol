// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Copying a value
/// @notice A number, bool, address, string or enum is always copied as a
///         value. What is read from storage is the value held there, or the
///         zero of the type if nothing was ever stored; either way the copy
///         does not change when the place it was read from does.

enum Kind { None, Some }
struct Pair { uint a; uint b; }
struct Entry { uint amount; Kind kind; address account; }

contract ValueSink {
    uint public number;
    address public account;
    function takeNumber(uint x) public { number = x; }
    function takeAccount(address x) public { account = x; }
}

contract Describe_CopyValues {
    mapping(uint => uint) number;
    mapping(uint => bool) flag;
    mapping(uint => address) account;
    mapping(uint => string) text;
    mapping(uint => Kind) kind;
    mapping(uint => Pair) pairs;
    mapping(uint => Entry) entries;
    mapping(address => uint) byAccount;
    uint[] list;
    uint plain;

    uint outNumber;
    bool outFlag;
    address outAccount;
    string outText;
    Kind outKind;

    ValueSink sink;

    function beforeAll() public { sink = new ValueSink(); }

    function next(uint id) internal returns (uint current) { current = number[id]; number[id] = current + 1; }
    function same(uint x) internal returns (uint) { return x; }
    function store(uint x) internal { outNumber = x; }

    // A value that was stored.

    function it_stores_a_number_read_from_storage() public {
        number[1] = 5;
        outNumber = number[1];
        require(outNumber == 5, "number");
    }

    function it_stores_a_flag_read_from_storage() public {
        flag[1] = true;
        outFlag = flag[1];
        require(outFlag, "flag");
    }

    function it_stores_an_address_read_from_storage() public {
        account[1] = address(0x5);
        outAccount = account[1];
        require(outAccount == address(0x5), "address");
    }

    function it_stores_a_string_read_from_storage() public {
        text[1] = "five";
        outText = text[1];
        require(outText == "five", "string");
    }

    function it_stores_an_enum_read_from_storage() public {
        kind[1] = Kind.Some;
        outKind = kind[1];
        require(outKind == Kind.Some, "enum");
    }

    function it_keeps_a_local_when_the_slot_changes() public {
        number[2] = 5;
        uint n = number[2];
        number[2] = 9;
        uint copy = n;
        require(n == 5, "local");
        require(copy == 5, "copy of the local");
    }

    function it_returns_the_value_read_before_the_slot_changed() public {
        number[3] = 5;
        require(next(3) == 5, "first");
        require(next(3) == 6, "second");
    }

    function it_passes_on_the_value_read_before_the_slot_changed() public {
        number[4] = 5;
        uint n = number[4];
        number[4] = 9;
        sink.takeNumber(n);
        require(sink.number() == 5, "passed on");
    }

    function it_keeps_a_field_of_a_memory_struct_when_the_slot_changes() public {
        number[5] = 5;
        Pair memory p = Pair(1, number[5]);
        number[5] = 9;
        require(p.b == 5, "field");
    }

    function it_keeps_an_element_of_a_memory_array_when_the_slot_changes() public {
        number[6] = 5;
        uint[] memory a = new uint[](1);
        a[0] = number[6];
        number[6] = 9;
        require(a[0] == 5, "element");
    }

    function it_copies_a_state_variable_to_another() public {
        plain = 5;
        outNumber = plain;
        plain = 9;
        require(outNumber == 5, "copy");
    }

    // A value that was never stored: the zero of its type.

    function it_stores_an_unset_number() public {
        outNumber = 5;
        outNumber = number[10];
        require(outNumber == 0, "number");
    }

    function it_stores_an_unset_flag() public {
        outFlag = true;
        outFlag = flag[10];
        require(!outFlag, "flag");
    }

    function it_stores_an_unset_address() public {
        outAccount = address(0x7);
        outAccount = account[10];
        require(outAccount == address(0), "address");
    }

    function it_stores_an_unset_string() public {
        outText = "before";
        outText = text[10];
        require(outText == "", "string");
    }

    function it_stores_an_unset_enum() public {
        outKind = Kind.Some;
        outKind = kind[10];
        require(outKind == Kind.None, "enum");
    }

    function it_stores_a_number_that_was_set_back_to_zero() public {
        number[11] = 5;
        number[11] = 0;
        outNumber = 7;
        outNumber = number[11];
        require(outNumber == 0, "number");
    }

    function it_copies_an_unset_entry_of_a_mapping_over_another() public {
        number[12] = 4;
        number[12] = number[13];
        require(number[12] == 0, "entry");
    }

    function it_stores_an_unset_number_held_in_a_local() public {
        outNumber = 5;
        uint n = number[14];
        outNumber = n;
        require(outNumber == 0, "number");
    }

    function it_stores_an_unset_number_passed_to_a_function() public {
        outNumber = 5;
        store(number[15]);
        require(outNumber == 0, "number");
    }

    function it_stores_an_unset_number_returned_by_a_function() public {
        outNumber = 5;
        outNumber = same(number[16]);
        require(outNumber == 0, "number");
    }

    function it_stores_an_unset_number_chosen_by_a_condition() public {
        outNumber = 5;
        outNumber = true ? number[17] : 7;
        require(outNumber == 0, "number");
    }

    function it_stores_an_unset_number_as_a_struct_field() public {
        pairs[1] = Pair(1, 2);
        pairs[1].b = number[18];
        require(pairs[1].b == 0, "field");
    }

    function it_builds_a_struct_from_unset_values() public {
        entries[1] = Entry(9, Kind.Some, address(0x7));
        entries[1] = Entry(number[19], kind[19], account[19]);
        require(entries[1].amount == 0, "amount");
        require(entries[1].kind == Kind.None, "kind");
        require(entries[1].account == address(0), "account");
    }

    function it_pushes_an_unset_number() public {
        list.push(number[20]);
        number[20] = 9;
        require(list[list.length - 1] == 0, "element");
    }

    function it_keeps_an_unset_local_when_the_slot_changes() public {
        uint n = number[21];
        number[21] = 9;
        uint copy = n;
        require(n == 0, "local");
        require(copy == 0, "copy of the local");
    }

    function it_returns_the_unset_value_read_before_the_slot_changed() public {
        require(next(22) == 0, "first");
        require(next(22) == 1, "second");
    }

    function it_passes_on_the_unset_value_read_before_the_slot_changed() public {
        uint n = number[23];
        number[23] = 9;
        sink.takeNumber(n);
        require(sink.number() == 0, "passed on");
    }

    function it_passes_on_the_unset_address_read_before_the_slot_changed() public {
        address a = account[24];
        account[24] = address(0x5);
        sink.takeAccount(a);
        require(sink.account() == address(0), "passed on");
    }

    function it_keeps_an_unset_field_of_a_memory_struct_when_the_slot_changes() public {
        Pair memory p = Pair(1, number[25]);
        number[25] = 9;
        require(p.b == 0, "field");
    }

    function it_keeps_an_unset_element_of_a_memory_array_when_the_slot_changes() public {
        uint[] memory a = new uint[](1);
        a[0] = number[26];
        number[26] = 9;
        require(a[0] == 0, "element");
    }

    function it_uses_an_unset_address_as_the_zero_address_key() public {
        byAccount[address(0)] = 3;
        require(byAccount[account[27]] == 3, "key");
    }

    function it_compares_and_adds_unset_values() public {
        require(number[28] == 0, "equal");
        require(!(number[28] > 0), "greater");
        require(number[28] + 2 == 2, "add");
        require(!flag[28], "not");
        require(account[28] == address(0), "address");
        number[28] += 4;
        require(number[28] == 4, "add in place");
    }
}
