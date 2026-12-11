// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @title Arrays and structs passed between contracts
/// @notice What one contract gives another, as an argument or a return
///         value, is always an independent copy taken from the giver. The
///         receiver never reaches the giver's storage or memory through it,
///         and nothing in it is read from the receiver's own storage.

struct Pos { uint amount; address owner; }
struct Bag { uint id; uint[] items; }

interface Ledgers { function allLedgers() external returns (uint[] memory); }

contract Remote {
    uint[] public kept;
    uint[] public empty;
    Pos public pos;
    Bag bag;
    mapping(address => uint) public debt;
    uint public threshold = 2;
    uint public seen;

    function keep(uint x, uint y) public { kept.push(x); kept.push(y); }
    function setKept(uint i, uint v) public { kept[i] = v; }
    function setPos(uint amount, address owner) public { pos = Pos(amount, owner); }
    function fillBag(uint id, uint item) public { bag.id = id; bag.items.push(item); }

    function changeArray(uint[] memory xs) public returns (uint) { xs[0] = 99; seen = xs.length; return xs[0]; }
    function changeStruct(Pos memory p) public returns (uint) { p.amount = 99; return p.amount; }
    function sum(uint[] memory xs) public returns (uint total) { for (uint i = 0; i < xs.length; i++) { total += xs[i]; } }
    function amountOf(Pos memory p) public returns (uint) { return p.amount; }
    function itemOf(Bag memory b, uint i) public returns (uint) { return b.items[i]; }
    function echo(uint x) public returns (uint) { return x; }

    function array() public returns (uint[] memory) { return kept; }
    function emptyArray() public returns (uint[] memory) { return empty; }
    function position() public returns (Pos memory) { return pos; }
    function wholeBag() public returns (Bag memory) { return bag; }
    function arrayAndNumber() public returns (uint[] memory, uint) { return (kept, threshold); }
    function emptyArrayAndNumber() public returns (uint[] memory, uint) { return (empty, threshold); }
    function numbers(address u) public returns (uint, uint) { return (5, debt[u]); }
    function built(address u) public returns (Pos memory) { return Pos(debt[u], u); }
    mapping(address => uint[]) members;
    mapping(uint => address) public ownerOf;
    mapping(uint => uint)[] ledgers;
    function addMember(address a, uint v) public { members[a].push(v); }
    function setOwnerOf(uint id, address a) public { ownerOf[id] = a; }
    function growLedgers() public { ledgers.length = 2; }
    function wrapped(address a) public returns (Bag memory) { return Bag(1, members[a]); }
    function firstOf(address[] who) public returns (address) { return who[0]; }
    function lengthOf(address[] who) public returns (uint) { return who.length; }
    function overwriteFirst(address[] who, address a) public { who[0] = a; }
    function allLedgers() public returns (mapping(uint => uint)[] memory) { return ledgers; }

    function listed(address u) public returns (uint[] memory) {
        uint[] memory out = new uint[](2);
        out[0] = 5;
        out[1] = debt[u];
        return out;
    }
}

contract Describe_CopyBetweenContracts {
    // Named as the other contract names its own storage, and holding
    // something else.
    uint[] kept;
    uint[] empty;
    Pos pos;
    mapping(address => uint) debt;
    uint threshold = 7;

    mapping(address => uint[]) members;
    address[] ownerOf;

    uint[] a1;
    Pos p1;
    Bag g1;
    mapping(uint => uint) number;
    Remote remote;

    function beforeEach() public {
        remote = new Remote();
        delete kept; delete empty; delete a1; delete p1; delete g1;
        delete members[address(0x7)]; delete ownerOf;
        kept.push(666);
        empty.push(666);
        pos = Pos(666, address(0x666));
    }

    // Arguments.

    function it_gives_a_copy_of_a_memory_array() public {
        uint[] memory m = new uint[](2);
        m[0] = 1; m[1] = 2;
        require(remote.sum(m) == 3, "received");
        remote.changeArray(m);
        require(m[0] == 1, "caller changed");
    }

    function it_gives_a_copy_of_a_storage_array() public {
        a1.push(1); a1.push(2);
        require(remote.sum(a1) == 3, "received");
        remote.changeArray(a1);
        require(a1[0] == 1, "caller changed");
    }

    function it_gives_an_empty_storage_array_as_empty() public {
        remote.keep(1, 2);
        require(remote.sum(a1) == 0, "received");
    }

    function it_gives_a_copy_of_a_memory_struct() public {
        Pos memory m = Pos(5, address(0x5));
        require(remote.amountOf(m) == 5, "received");
        remote.changeStruct(m);
        require(m.amount == 5, "caller changed");
    }

    function it_gives_a_copy_of_a_storage_struct() public {
        p1 = Pos(5, address(0x5));
        require(remote.amountOf(p1) == 5, "received");
        remote.changeStruct(p1);
        require(p1.amount == 5, "caller changed");
    }

    function it_gives_an_unset_storage_struct_as_zeros() public {
        remote.setPos(9, address(0x9));
        require(remote.amountOf(p1) == 0, "received");
    }

    function it_gives_a_storage_struct_holding_an_array() public {
        g1.id = 1;
        g1.items.push(4); g1.items.push(5);
        require(remote.itemOf(g1, 1) == 5, "received");
    }

    function it_gives_an_unset_number_as_zero() public {
        require(remote.echo(number[1]) == 0, "received");
    }

    function it_gives_the_number_read_before_the_slot_changed() public {
        uint n = number[2];
        number[2] = 9;
        require(remote.echo(n) == 0, "received");
    }

    // Return values.

    function it_receives_a_copy_of_an_array() public {
        remote.keep(1, 2);
        uint[] memory r = remote.array();
        remote.setKept(0, 9);
        r[1] = 7;
        require(r.length == 2, "length");
        require(r[0] == 1, "followed the other contract");
        require(remote.kept(1) == 2, "other contract changed");
        require(kept[0] == 666, "own storage changed");
    }

    function it_receives_an_empty_array_as_empty() public {
        uint[] memory r = remote.emptyArray();
        require(r.length == 0, "length");
    }

    function it_receives_a_copy_of_a_struct() public {
        remote.setPos(5, address(0x5));
        Pos memory r = remote.position();
        remote.setPos(9, address(0x9));
        require(r.amount == 5, "amount");
        require(r.owner == address(0x5), "owner");
    }

    function it_receives_an_unset_struct_as_zeros() public {
        Pos memory r = remote.position();
        require(r.amount == 0, "amount");
        require(r.owner == address(0), "owner");
    }

    function it_receives_a_struct_holding_an_array() public {
        remote.fillBag(1, 4);
        Bag memory r = remote.wholeBag();
        require(r.id == 1, "id");
        require(r.items.length == 1, "length");
        require(r.items[0] == 4, "element");
    }

    function it_receives_an_array_inside_a_tuple() public {
        remote.keep(1, 2);
        (uint[] memory r, uint t) = remote.arrayAndNumber();
        require(t == 2, "number");
        require(r.length == 2, "length");
        require(r[0] == 1 && r[1] == 2, "elements");
    }

    function it_leaves_its_own_storage_alone_when_it_writes_to_a_received_array() public {
        remote.keep(1, 2);
        (uint[] memory r, uint t) = remote.arrayAndNumber();
        r[0] = 7;
        require(kept[0] == 666, "own storage changed");
        require(remote.kept(0) == 1, "other contract changed");
    }

    function it_receives_an_empty_array_inside_a_tuple() public {
        (uint[] memory r, uint t) = remote.emptyArrayAndNumber();
        require(r.length == 0, "length");
        require(t == 2, "number");
    }

    function it_receives_an_unset_number_inside_a_tuple() public {
        debt[address(0x40)] = 777;
        (uint a, uint b) = remote.numbers(address(0x40));
        require(a == 5, "first");
        require(b == 0, "second");
    }

    function it_receives_an_unset_number_inside_a_struct() public {
        debt[address(0x41)] = 777;
        Pos memory r = remote.built(address(0x41));
        require(r.amount == 0, "amount");
        require(r.owner == address(0x41), "owner");
    }

    function it_receives_an_unset_number_inside_an_array() public {
        debt[address(0x42)] = 777;
        uint[] memory r = remote.listed(address(0x42));
        require(r[0] == 5, "first");
        require(r[1] == 0, "second");
    }

    // Nothing that names a place in storage crosses, in either direction.

    function it_receives_an_array_put_into_a_struct_from_the_giver() public {
        members[address(0x7)].push(100); members[address(0x7)].push(200);
        remote.addMember(address(0x7), 6);
        Bag memory r = remote.wrapped(address(0x7));
        require(r.items.length == 1, "length");
        require(r.items[0] == 6, "element");
    }

    function it_leaves_its_own_storage_alone_when_it_writes_to_an_array_received_in_a_struct() public {
        members[address(0x7)].push(100); members[address(0x7)].push(200);
        remote.addMember(address(0x7), 6);
        Bag memory r = remote.wrapped(address(0x7));
        r.items[0] = 9;
        require(members[address(0x7)].length == 2, "own length");
        require(members[address(0x7)][0] == 100, "own element");
    }

    function it_gives_its_own_array_whatever_the_receiver_stores_under_that_name() public {
        ownerOf.push(address(0x5)); ownerOf.push(address(0x6));
        remote.setOwnerOf(0, address(0xAAA));
        require(remote.lengthOf(ownerOf) == 2, "length");
        require(remote.firstOf(ownerOf) == address(0x5), "element");
    }

    function it_leaves_the_receivers_storage_alone_when_the_receiver_writes_to_an_argument() public {
        ownerOf.push(address(0x5));
        remote.setOwnerOf(0, address(0xAAA));
        remote.overwriteFirst(ownerOf, address(0xBAD));
        require(remote.ownerOf(0) == address(0xAAA), "receiver storage changed");
        require(ownerOf[0] == address(0x5), "giver storage changed");
    }

    function it_refuses_to_return_an_array_of_mappings() public {
        remote.growLedgers();
        bool returned = true;
        try Ledgers(address(remote)).allLedgers() returns (uint[] memory out) { } catch { returned = false; }
        require(!returned, "returned");
    }
}
