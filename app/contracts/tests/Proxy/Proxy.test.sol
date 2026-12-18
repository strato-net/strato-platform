import "../../concrete/BaseCodeCollection.sol";
import "../../abstract/ERC20/IERC20.sol";
import "../../concrete/Tokens/Token.sol";

contract User {
    function do(address a, string f, variadic args) public returns (variadic) {
        variadic result = address(a).call(f, args);
        return result;
    }
}

contract OldMemberVars {
    constructor(){}

    uint public favoriteNumber;

    function initialize() public {
        favoriteNumber = 42;
    }
}

contract NewMemberVars {
    constructor(){}

    uint public favoriteNumber;

    function doMath() public returns (uint) {
        return favoriteNumber + 1;
    }
}

contract NowAFunction {
    constructor(){}

    function favoriteNumber() public returns (uint) {
        return 21;
    }
}

contract Describe_BadDebt_Basic {

    constructor() {
    }

    Mercata m;

    User user1;
    User user2;

    Token USDST;

    function require_equal(uint observed, uint expected, string memory message) public {
        require(observed == expected, message + " Got: " + string(observed) + ", expected: " + string(expected));
    }

    function beforeAll() public {
        m = new Mercata();
        require(address(m) != address(0), "Mercata address is 0");

        user1 = new User();
        user2 = new User();
        require(address(user1) != address(0), "User1 address is 0");
        require(address(user2) != address(0), "User2 address is 0");

        (bool executed, variadic ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken", "USDST", "USDST Token", [], [], [], "USDST", 0, 18);
        USDST = Token(address(ret));
        require(address(USDST) != address(0), "USDST address is 0");
    }

    function beforeEach() public {
    }

    function it_proxy_aa_can_deploy_Mercata() public {
        require(address(m) != address(0), "address is 0");
    }

    function it_proxy_can_deploy_proxy() public {
        address feeCollectorImpl = address(new FeeCollector(this));
        require(address(feeCollectorImpl) != address(0), "FeeCollector address is 0");
        FeeCollector feeCollector = FeeCollector(address(new Proxy(feeCollectorImpl, this)));

        m.adminRegistry().castVoteOnIssue(address(USDST), "mint", address(feeCollector), 100e18);
        // Ensure the functions may be called through the proxy
        feeCollector.withdrawToken(address(USDST), address(user1), 100e18);
        require(ERC20(USDST).balanceOf(address(user1)) == 100e18, "User1 should have 100 USDST");

        // Cleanup
        m.adminRegistry().castVoteOnIssue(address(USDST), "burn", address(user1), 100e18);
        require(ERC20(USDST).balanceOf(address(user1)) == 0, "User1 should have 0 USDST");
    }

    function it_proxy_can_transfer_ownership() public {
        address feeCollectorImpl = address(new FeeCollector(this));
        require(address(feeCollectorImpl) != address(0), "FeeCollector address is 0");
        FeeCollector feeCollector = FeeCollector(address(new Proxy(feeCollectorImpl, this)));
        Ownable(feeCollector).transferOwnership(address(user1));

        m.adminRegistry().castVoteOnIssue(address(USDST), "mint", address(feeCollector), 100e18);
        // Ensure that ownership was successfully transferred
        user1.do(address(feeCollector), "withdrawToken", address(USDST), address(user1), 100e18);
        require(ERC20(USDST).balanceOf(address(user1)) == 100e18, "User1 should have 100 USDST");

        // Cleanup
        m.adminRegistry().castVoteOnIssue(address(USDST), "burn", address(user1), 100e18);
        require(ERC20(USDST).balanceOf(address(user1)) == 0, "User1 should have 0 USDST");
    }

    function it_proxy_can_non_proxy_transfer_ownership() public {
        FeeCollector feeCollector = new FeeCollector(this);
        Ownable(feeCollector).transferOwnership(address(user1));
        require(Ownable(feeCollector).owner() == address(user1), "Owner is not user1");

        m.adminRegistry().castVoteOnIssue(address(USDST), "mint", address(feeCollector), 100e18);
        // Ensure that ownership was successfully transferred
        user1.do(address(feeCollector), "withdrawToken", address(USDST), address(user1), 100e18);
        require(ERC20(USDST).balanceOf(address(user1)) == 100e18, "User1 should have 100 USDST");

        // Cleanup
        m.adminRegistry().castVoteOnIssue(address(USDST), "burn", address(user1), 100e18);
        require(ERC20(USDST).balanceOf(address(user1)) == 0, "User1 should have 0 USDST");
    }

    function it_proxy_ignores_impl_owner_if_proxied() public {
        address feeCollectorImpl = address(new FeeCollector(this)); // "this" is impl owner; should be ignored
        require(address(feeCollectorImpl) != address(0), "FeeCollector address is 0");
        FeeCollector feeCollector = FeeCollector(address(new Proxy(feeCollectorImpl, address(user1))));

        try Ownable(feeCollector).transferOwnership(address(user2))
            { revert("Ownership transfer should fail"); } catch {}

        m.adminRegistry().castVoteOnIssue(address(USDST), "mint", address(feeCollector), 100e18);
        try feeCollector.withdrawToken(address(USDST), address(user1), 100e18)
            { revert("Withdrawal should fail"); } catch {}
        require(ERC20(USDST).balanceOf(address(user1)) == 0, "User1 should have 0 USDST");

        // Cleanup
        m.adminRegistry().castVoteOnIssue(address(USDST), "burn", address(feeCollector), 100e18);
        require(ERC20(USDST).balanceOf(address(feeCollector)) == 0, "FeeCollector should have 0 USDST");
    }

    function it_proxy_can_upgrade_proxy() public {
        address adminRegistryImpl = address(new AdminRegistry());
        AdminRegistry adminRegistry = AdminRegistry(address(new Proxy(adminRegistryImpl, this)));
        adminRegistry.initialize([this]);

        // Ensure that new logic contract keeps old storage values (related to onlyOnce modifier)
        Proxy(address(adminRegistry)).setLogicContract(address(new AdminRegistry()));
        try adminRegistry.initialize([this])
            { revert("AdminRegistry can be re-initialized"); } catch {}
    }

    function it_proxy_can_access_boolean_member_var() public {
                // Test that admins array access should be possible for fresh proxied AdminRegistry
        AdminRegistry fresh_proxied_admin_registry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), this)));
        fresh_proxied_admin_registry.initialize([this]);
        require(fresh_proxied_admin_registry.initialized(), "AdminRegistry should be initialized");

        // Test that admins array access should be possible for mercata's AdminRegistry
        require(m.adminRegistry().initialized(), "AdminRegistry should be initialized");
    }

    function it_proxy_can_access_admins_array() public {
        // Test that admins array access should be possible for fresh proxied AdminRegistry
        AdminRegistry fresh_proxied_admin_registry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), this)));
        fresh_proxied_admin_registry.initialize([this]);
        require(fresh_proxied_admin_registry.admins(0) == this, "First admin should be this");

        // Test that admins array access should be possible for mercata's AdminRegistry
        require(m.adminRegistry().admins(0) == this, "First admin should be this");
    }

    function it_proxy_can_become_what_it_is_not() public {
        address feeCollectorImpl = address(new FeeCollector(this));
        require(address(feeCollectorImpl) != address(0), "FeeCollector implementation address is 0");
        FeeCollector feeCollector = FeeCollector(address(new Proxy(feeCollectorImpl, this)));
        require(address(feeCollector) != address(0), "FeeCollector proxy address is 0");
        require(address(feeCollector) != address(feeCollectorImpl), "FeeCollector proxy address should not be the same as the implementation address");
        Ownable(feeCollector).transferOwnership(address(user1));

        m.adminRegistry().castVoteOnIssue(address(USDST), "mint", address(feeCollector), 200e18);
        user1.do(address(feeCollector), "withdrawToken", address(USDST), address(user1), 100e18);
        require(ERC20(USDST).balanceOf(address(user1)) == 100e18, "User1 should have 100 USDST");

        // Upgrade to a different implementation
        user1.do(address(feeCollector), "setLogicContract", address(new AdminRegistry()));

        // Ensure that old implementation functions are not callable
        try feeCollector.withdrawToken(address(USDST), address(user1), 100e18)
            { revert("Old implementation functions should not be callable"); } catch {}
        require(ERC20(USDST).balanceOf(address(user1)) == 100e18, "User1 should not have gained any USDST");

        // Can treat feeCollector as an AdminRegistry now (initialized by its owner)
        user1.do(address(feeCollector), "initialize", [address(this)]);

        // Note: Succeeds so far, then fails for the same reason as the previous test

        // Can get public member vars on our newly upgraded feeCollector
        bool my_initialized = AdminRegistry(address(feeCollector)).initialized();
        require(my_initialized, "AdminRegistry should be initialized");
        require(AdminRegistry(address(feeCollector)).admins(0) == this, "First admin should be this");

        // Cleanup
        m.adminRegistry().castVoteOnIssue(address(USDST), "burn", address(user1), 100e18);
        m.adminRegistry().castVoteOnIssue(address(USDST), "burn", address(feeCollector), 100e18);
        require(ERC20(USDST).balanceOf(address(user1)) == 0, "User1 should have 0 USDST");
        require(ERC20(USDST).balanceOf(address(feeCollector)) == 0, "FeeCollector should have 0 USDST");
    }

    function it_proxy_can_access_old_member_vars() public {
        address oldMemberVarsImpl = address(new OldMemberVars());
        OldMemberVars oldMemberVars = OldMemberVars(address(new Proxy(oldMemberVarsImpl, this)));
        oldMemberVars.initialize();
        require(oldMemberVars.favoriteNumber() == 42, "oldMemberVars not initialized");

        address newMemberVarsImpl = address(new NewMemberVars());
        Proxy(address(oldMemberVars)).setLogicContract(address(newMemberVarsImpl));
        require_equal(NewMemberVars(address(oldMemberVars)).doMath(), 43, "old state var not preserved");
    }

    function it_proxy_cannot_morph_funcs_to_vars() public {
        address nowAFunctionImpl = address(new NowAFunction());
        NowAFunction nowAFunction = NowAFunction(address(new Proxy(nowAFunctionImpl, this)));
        require_equal(nowAFunction.favoriteNumber(), 21, "nowAFunction not initialized");

        address newMemberVarsImpl = address(new NewMemberVars());
        Proxy(address(nowAFunction)).setLogicContract(address(newMemberVarsImpl));
        require_equal(NewMemberVars(address(nowAFunction)).doMath(), 1, "function might be taken as integer");
    }

    // The end state of a sunset (StablePool sunset, step 5): no logic contract and
    // no owner. Every delegated call fails and nobody can repoint or reclaim it.
    function it_proxy_is_dead_after_zero_logic_and_renounce() public {
        OldMemberVars dead = OldMemberVars(address(new Proxy(address(new OldMemberVars()), this)));
        dead.initialize();
        require_equal(dead.favoriteNumber(), 42, "proxy should work before the sunset");

        Proxy(address(dead)).setLogicContract(address(0));
        Ownable(address(dead)).renounceOwnership();
        require(Ownable(address(dead)).owner() == address(0), "proxy should have no owner");

        bool ok = false;
        try { dead.favoriteNumber(); ok = true; } catch { ok = false; }
        require(!ok, "reads through a proxy without logic should fail");
        ok = false;
        try { dead.initialize(); ok = true; } catch { ok = false; }
        require(!ok, "writes through a proxy without logic should fail");
        ok = false;
        try { Proxy(address(dead)).setLogicContract(address(new OldMemberVars())); ok = true; } catch { ok = false; }
        require(!ok, "a proxy without owner cannot be repointed");
        ok = false;
        try { user1.do(address(dead), "setLogicContract", address(new OldMemberVars())); ok = true; } catch { ok = false; }
        require(!ok, "nobody else can repoint it either");
        ok = false;
        try { Ownable(address(dead)).transferOwnership(address(user1)); ok = true; } catch { ok = false; }
        require(!ok, "a renounced proxy cannot be reclaimed");
        require(Ownable(address(dead)).owner() == address(0), "still no owner");
    }
}

