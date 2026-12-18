// ============================================================================
//  StablePool sunset: refundAllFor / finalizeSunset, the factory unlisting and
//  the dead-end proxy state the sunset leaves behind.
//
//  Pools are created through the Mercata PoolFactory, so the layout matches
//  prod: pool and LP token proxies owned by the AdminRegistry, the pool
//  whitelisted for LP mint/burn, every owner call a registry vote (this test
//  contract is the sole admin, so each vote executes inline).
//
//  Separate file because it must not share a collection with a stand-in
//  contract declaring feeCollector() (see StablePoolMigration.test.sol).
//
//  Run:  cd app/contracts/tests/Pool && solid-vm-cli test StablePoolSunset.test.sol
// ============================================================================

import "../../concrete/BaseCodeCollection.sol";

contract User {
    function do(address a, string f, variadic args) public returns (variadic) {
        return address(a).call(f, args);
    }
}

contract Describe_StablePool_Sunset {

    Mercata m;
    AdminRegistry reg;
    string[] emptyArray;

    User alice;
    User bob;
    User nobody;
    User treasury;

    StablePool pool;
    Token lp;
    address[] coinList;
    bool rebasing;

    uint constant MAX_UINT = 115792089237316195423570985008687907853269984665640564039457584007913129639935;
    uint constant MINIMUM_LIQUIDITY = 1000;

    function beforeAll() {
        m = new Mercata();
        reg = m.adminRegistry();
        emptyArray = new string[](0);
        alice = new User();
        bob = new User();
        nobody = new User();
        treasury = new User();
    }

    // ---------------------------------------------------------------- helpers

    function newToken(string sym) internal returns (address) {
        (bool executed, variadic ret) = reg.castVoteOnIssue(address(m.tokenFactory()), "createToken",
            sym, "sunset test token", emptyArray, emptyArray, emptyArray, sym, 0, 18
        );
        address t = address(ret);
        reg.castVoteOnIssue(t, "setStatus", 2); // ACTIVE
        reg.castVoteOnIssue(t, "mint", address(this), 1000000000e18);
        reg.castVoteOnIssue(t, "mint", address(alice), 1000000000e18);
        reg.castVoteOnIssue(t, "mint", address(bob), 1000000000e18);
        return t;
    }

    function adopt(address poolAddr, address[] _coins, bool _rebasing) internal {
        pool = StablePool(poolAddr);
        lp = pool.lpToken();
        coinList = _coins;
        rebasing = _rebasing;
        reg.castVoteOnIssue(address(reg), "addWhitelist", address(lp), "mint", poolAddr);
        reg.castVoteOnIssue(address(reg), "addWhitelist", address(lp), "burn", poolAddr);
        for (uint i = 0; i < _coins.length; i++) {
            ERC20(_coins[i]).approve(poolAddr, MAX_UINT);
            alice.do(_coins[i], "approve", poolAddr, MAX_UINT);
            bob.do(_coins[i], "approve", poolAddr, MAX_UINT);
        }
    }

    function twoCoinPool(string tag) internal {
        address t0 = newToken(tag + "A");
        address t1 = newToken(tag + "B");
        fastForward(100);
        (bool executed, variadic ret) = reg.castVoteOnIssue(address(m.poolFactory()), "createStablePool", t0, t1);
        adopt(address(ret), [t0, t1], false);
    }

    /// 3 coins, coin 0 rebasing (assetType 2), so the pool reads live balances.
    function threeCoinRebasingPool(string tag) internal {
        address t0 = newToken(tag + "A");
        address t1 = newToken(tag + "B");
        address t2 = newToken(tag + "C");
        fastForward(100);
        (bool executed, variadic ret) = reg.castVoteOnIssue(address(m.poolFactory()), "createMultiTokenStablePool",
            [t0, t1, t2],
            [uint(1e18), uint(1e18), uint(1e18)],
            [uint(2), uint(1), uint(1)],
            [address(0), address(0), address(0)]
        );
        adopt(address(ret), [t0, t1, t2], true);
    }

    /// What _balances() reports for coin i: the reserve owed to LPs.
    function reserve(uint i) internal returns (uint) {
        address c = coinList[i];
        uint held = rebasing ? ERC20(c).balanceOf(address(pool)) : pool.tokenBalances(c);
        return held - pool.adminBalances(c);
    }

    /// Refund each entry of `holders` should receive, flattened as
    /// [holder 0 coin 0, holder 0 coin 1, ..., holder 1 coin 0, ...], computed
    /// independently of the pool: pro-rata over the reserve, applied in order.
    function expectedRefunds(address[] holders) internal returns (uint[]) {
        uint n = coinList.length;
        uint[] res = new uint[](holders.length * n);
        uint[] reserves = new uint[](n);
        for (uint i = 0; i < n; i++) {
            reserves[i] = reserve(i);
        }
        uint supply = lp.totalSupply();
        for (uint h = 0; h < holders.length; h++) {
            address who = holders[h];
            uint bal = 0;
            if (who != address(0) && who != address(0xdead) && !seenBefore(holders, h)) {
                bal = lp.balanceOf(who);
            }
            for (uint k = 0; k < n; k++) {
                uint amt = bal == 0 ? 0 : (reserves[k] * bal) / supply;
                res[h * n + k] = amt;
                reserves[k] -= amt;
            }
            supply -= bal;
        }
        return res;
    }

    function seenBefore(address[] holders, uint h) internal returns (bool) {
        for (uint j = 0; j < h; j++) {
            if (holders[j] == holders[h]) {
                return true;
            }
        }
        return false;
    }

    function coinBalances(address[] holders) internal returns (uint[]) {
        uint n = coinList.length;
        uint[] res = new uint[](holders.length * n);
        for (uint h = 0; h < holders.length; h++) {
            for (uint k = 0; k < n; k++) {
                res[h * n + k] = ERC20(coinList[k]).balanceOf(holders[h]);
            }
        }
        return res;
    }

    /// Every distinct holder received exactly the sum of its expected entries
    /// (duplicates expect 0), and nothing more left the pool than the reserve.
    function checkRefunds(address[] holders, uint[] expected, uint[] before, uint[] reservesBefore) internal {
        uint n = coinList.length;
        for (uint h = 0; h < holders.length; h++) {
            if (seenBefore(holders, h)) {
                continue;
            }
            for (uint k = 0; k < n; k++) {
                uint want = 0;
                for (uint j = h; j < holders.length; j++) {
                    if (holders[j] == holders[h]) {
                        want += expected[j * n + k];
                    }
                }
                uint got = ERC20(coinList[k]).balanceOf(holders[h]) - before[h * n + k];
                require(got == want, "refund of holder " + string(h) + " coin " + string(k) + ": expected " + string(want) + " got " + string(got));
            }
        }
        for (uint i = 0; i < n; i++) {
            uint paid = 0;
            for (uint p = 0; p < holders.length; p++) {
                paid += expected[p * n + i];
            }
            require(paid <= reservesBefore[i], "payouts exceed the reserve of coin " + string(i));
            require(reserve(i) == reservesBefore[i] - paid, "reserve of coin " + string(i) + " fell by exactly the payouts");
        }
    }

    function reserves() internal returns (uint[]) {
        uint[] res = new uint[](coinList.length);
        for (uint i = 0; i < coinList.length; i++) {
            res[i] = reserve(i);
        }
        return res;
    }

    function refund(address[] holders) internal {
        uint[] expected = expectedRefunds(holders);
        uint[] before = coinBalances(holders);
        uint[] reservesBefore = reserves();
        reg.castVoteOnIssue(address(pool), "refundAllFor", holders);
        checkRefunds(holders, expected, before, reservesBefore);
        for (uint h = 0; h < holders.length; h++) {
            if (holders[h] != address(0xdead)) {
                require(lp.balanceOf(holders[h]) == 0, "holder " + string(h) + " still holds LP");
            }
        }
    }

    function generateAdminFees() internal {
        pool.exchange(0, 1, 5000e18, 1, address(0));
        pool.exchange(1, 0, 3000e18, 1, address(0));
        require(pool.adminBalances(coinList[0]) > 0 && pool.adminBalances(coinList[1]) > 0, "setup: admin fees accrued");
    }

    function listedInFactory(address p) internal returns (bool) {
        PoolFactory f = m.poolFactory();
        for (uint i = 0; i < 1000; i++) {
            address a = address(0);
            bool ok = true;
            try {
                a = f.allPools(i);
            } catch {
                ok = false;
            }
            if (!ok || a == address(0)) {
                return false;
            }
            if (a == p) {
                return true;
            }
        }
        return false;
    }

    // ------------------------------------------------------------------ tests

    function it_refunds_each_holder_their_pro_rata_share() {
        twoCoinPool("SUNA");
        pool.addLiquidityGeneral([uint(100000e18), uint(100000e18)], 1, address(0));
        alice.do(address(pool), "addLiquidityGeneral", [uint(50000e18), uint(30000e18)], uint(1), address(alice));
        bob.do(address(pool), "addLiquidityGeneral", [uint(10000e18), uint(20000e18)], uint(1), address(bob));
        generateAdminFees();
        reg.castVoteOnIssue(address(pool), "setPaused", true);

        uint adminFee0 = pool.adminBalances(coinList[0]);
        uint adminFee1 = pool.adminBalances(coinList[1]);
        uint aliceLp = lp.balanceOf(address(alice));
        uint bobLp = lp.balanceOf(address(bob));
        uint ownLp = lp.balanceOf(address(this));
        uint supply0 = lp.totalSupply();
        require(aliceLp > 0 && bobLp > 0 && ownLp > 0, "setup: three LP holders");

        // a non-holder, a duplicate and the locked share are all skipped
        address[] holders = [address(alice), address(nobody), address(bob), address(alice), address(0xdead), address(this)];
        uint[] expected = expectedRefunds(holders);
        require(expected[0] > 0 && expected[1] > 0, "alice is owed both coins");
        require(expected[6] == 0 && expected[7] == 0, "the duplicate is owed nothing");
        refund(holders);

        require(supply0 - lp.totalSupply() == aliceLp + bobLp + ownLp, "burned exactly the holders' LP");
        require(lp.totalSupply() == MINIMUM_LIQUIDITY, "only the locked share is left");
        require(lp.balanceOf(address(0xdead)) == MINIMUM_LIQUIDITY, "the locked share is untouched");
        require(ERC20(coinList[0]).balanceOf(address(nobody)) == 0, "a non-holder is paid nothing");
        require(pool.adminBalances(coinList[0]) == adminFee0, "admin fees are not swept by refunds (coin 0)");
        require(pool.adminBalances(coinList[1]) == adminFee1, "admin fees are not swept by refunds (coin 1)");
        require(pool.isPaused() && !pool.isDisabled(), "still paused, not yet disabled");
    }

    function it_finalize_waits_for_every_holder_then_locks_the_pool() {
        twoCoinPool("SUNB");
        pool.addLiquidityGeneral([uint(100000e18), uint(100000e18)], 1, address(0));
        alice.do(address(pool), "addLiquidityGeneral", [uint(40000e18), uint(40000e18)], uint(1), address(alice));
        generateAdminFees();
        reg.castVoteOnIssue(address(pool), "setPaused", true);

        refund([address(alice)]);

        bool finalized = false;
        try {
            reg.castVoteOnIssue(address(pool), "finalizeSunset", address(treasury));
            finalized = true;
        } catch {
            finalized = false;
        }
        require(!finalized, "finalize must wait while an LP holder remains");

        refund([address(this)]);

        finalized = false;
        try {
            reg.castVoteOnIssue(address(pool), "finalizeSunset", address(0));
            finalized = true;
        } catch {
            finalized = false;
        }
        require(!finalized, "finalize rejects the zero receiver");

        uint held0 = ERC20(coinList[0]).balanceOf(address(pool));
        uint held1 = ERC20(coinList[1]).balanceOf(address(pool));
        require(held0 > pool.adminBalances(coinList[0]), "setup: residue beyond admin fees (locked share)");
        reg.castVoteOnIssue(address(pool), "finalizeSunset", address(treasury));

        require(ERC20(coinList[0]).balanceOf(address(treasury)) == held0, "receiver got all of coin 0");
        require(ERC20(coinList[1]).balanceOf(address(treasury)) == held1, "receiver got all of coin 1");
        require(ERC20(coinList[0]).balanceOf(address(pool)) == 0, "pool holds no coin 0");
        require(ERC20(coinList[1]).balanceOf(address(pool)) == 0, "pool holds no coin 1");
        require(pool.tokenBalances(coinList[0]) == 0 && pool.tokenBalances(coinList[1]) == 0, "ledger zeroed");
        require(pool.adminBalances(coinList[0]) == 0 && pool.adminBalances(coinList[1]) == 0, "admin ledger zeroed");
        require(pool.tokenABalance() == 0 && pool.tokenBBalance() == 0, "tokenA/B balances zeroed");
        require(pool.isPaused() && pool.isDisabled(), "paused and disabled");

        // nothing works on the sunset pool any more
        bool ok = false;
        try { pool.exchange(0, 1, 1e18, 1, address(0)); ok = true; } catch { ok = false; }
        require(!ok, "swaps revert");
        ok = false;
        try { pool.addLiquidityGeneral([uint(1e18), uint(1e18)], 1, address(0)); ok = true; } catch { ok = false; }
        require(!ok, "deposits revert");
        ok = false;
        try { pool.removeLiquidityGeneral(1, [uint(0), uint(0)], address(0), false); ok = true; } catch { ok = false; }
        require(!ok, "removeLiquidityGeneral reverts");
        ok = false;
        try { reg.castVoteOnIssue(address(pool), "migrateAllTokens", address(treasury)); ok = true; } catch { ok = false; }
        require(!ok, "migrateAllTokens reverts");
        ok = false;
        try { reg.castVoteOnIssue(address(pool), "refundAllFor", [address(this)]); ok = true; } catch { ok = false; }
        require(!ok, "refundAllFor reverts once sunset");
        ok = false;
        try { reg.castVoteOnIssue(address(pool), "finalizeSunset", address(treasury)); ok = true; } catch { ok = false; }
        require(!ok, "finalizeSunset cannot be replayed");
        ok = false;
        try { reg.castVoteOnIssue(address(pool), "setPaused", false); ok = true; } catch { ok = false; }
        require(!ok, "cannot unpause a disabled pool");
    }

    function it_refuses_live_or_disabled_pools_and_non_owners() {
        twoCoinPool("SUNC");
        pool.addLiquidityGeneral([uint(100000e18), uint(100000e18)], 1, address(0));
        alice.do(address(pool), "addLiquidityGeneral", [uint(10000e18), uint(10000e18)], uint(1), address(alice));
        uint aliceLp = lp.balanceOf(address(alice));

        bool ok = false;
        try { reg.castVoteOnIssue(address(pool), "refundAllFor", [address(alice)]); ok = true; } catch { ok = false; }
        require(!ok, "refundAllFor reverts on a live pool");
        ok = false;
        try { reg.castVoteOnIssue(address(pool), "finalizeSunset", address(treasury)); ok = true; } catch { ok = false; }
        require(!ok, "finalizeSunset reverts on a live pool");
        ok = false;
        try { reg.castVoteOnIssue(address(m.poolFactory()), "removeStablePools", [address(pool)]); ok = true; } catch { ok = false; }
        require(!ok, "the factory will not unlist a live pool");

        reg.castVoteOnIssue(address(pool), "setPaused", true);

        ok = false;
        try { nobody.do(address(pool), "refundAllFor", [address(alice)]); ok = true; } catch { ok = false; }
        require(!ok, "refundAllFor is owner only");
        ok = false;
        try { nobody.do(address(pool), "finalizeSunset", address(nobody)); ok = true; } catch { ok = false; }
        require(!ok, "finalizeSunset is owner only");
        ok = false;
        try { pool.refundAllFor([address(alice)]); ok = true; } catch { ok = false; }
        require(!ok, "an admin calling directly is not the owner");
        ok = false;
        try { nobody.do(address(reg), "castVoteOnIssue", address(pool), "refundAllFor", [address(alice)]); ok = true; } catch { ok = false; }
        require(!ok, "a non-admin cannot vote it through");
        require(lp.balanceOf(address(alice)) == aliceLp, "nothing was burned");

        reg.castVoteOnIssue(address(pool), "setDisabled", true);
        ok = false;
        try { reg.castVoteOnIssue(address(pool), "refundAllFor", [address(alice)]); ok = true; } catch { ok = false; }
        require(!ok, "refundAllFor reverts on a disabled pool");
        ok = false;
        try { reg.castVoteOnIssue(address(pool), "finalizeSunset", address(treasury)); ok = true; } catch { ok = false; }
        require(!ok, "finalizeSunset reverts on a disabled pool");
        require(lp.balanceOf(address(alice)) == aliceLp, "still nothing burned");
    }

    function it_refunds_a_multi_coin_rebasing_pool() {
        threeCoinRebasingPool("SUND");
        pool.addLiquidityGeneral([uint(100000e18), uint(100000e18), uint(100000e18)], 1, address(0));
        alice.do(address(pool), "addLiquidityGeneral", [uint(20000e18), uint(30000e18), uint(10000e18)], uint(1), address(alice));
        bob.do(address(pool), "addLiquidityGeneral", [uint(5000e18), uint(5000e18), uint(5000e18)], uint(1), address(bob));
        generateAdminFees();
        // a 1% positive rebase of coin 0 belongs to the LPs
        ERC20(coinList[0]).transfer(address(pool), 1000e18);
        reg.castVoteOnIssue(address(pool), "setPaused", true);

        uint r0 = reserve(0);
        require(r0 > pool.tokenBalances(coinList[0]) - pool.adminBalances(coinList[0]), "setup: the rebase is outside the ledger");

        refund([address(bob), address(alice)]);
        refund([address(this)]);
        require(lp.totalSupply() == MINIMUM_LIQUIDITY, "only the locked share is left");

        reg.castVoteOnIssue(address(pool), "finalizeSunset", address(treasury));
        for (uint i = 0; i < 3; i++) {
            require(ERC20(coinList[i]).balanceOf(address(pool)) == 0, "pool emptied, coin " + string(i));
            require(ERC20(coinList[i]).balanceOf(address(treasury)) > 0, "residue at the receiver, coin " + string(i));
        }
        require(pool.isDisabled(), "disabled");
    }

    function it_sunsets_end_to_end_and_leaves_the_proxies_unusable() {
        twoCoinPool("SUNE");
        address t0 = coinList[0];
        address t1 = coinList[1];
        pool.addLiquidityGeneral([uint(100000e18), uint(100000e18)], 1, address(0));
        alice.do(address(pool), "addLiquidityGeneral", [uint(25000e18), uint(25000e18)], uint(1), address(alice));
        generateAdminFees();
        require(m.poolFactory().pools(t0, t1) == address(pool), "setup: factory lists the pool");
        require(listedInFactory(address(pool)), "setup: pool in allPools");

        // 1-3: pause, refund, finalize to the fee collector (the script's default)
        reg.castVoteOnIssue(address(pool), "setPaused", true);
        refund([address(alice), address(this)]);
        address collector = address(m.feeCollector());
        uint collected0 = ERC20(t0).balanceOf(collector);
        uint held0 = ERC20(t0).balanceOf(address(pool));
        reg.castVoteOnIssue(address(pool), "finalizeSunset", collector);
        require(ERC20(t0).balanceOf(collector) - collected0 == held0, "residue at the fee collector");

        // 4: pause the LP token; holder transfers revert
        address lpAddr = address(lp);
        reg.castVoteOnIssue(lpAddr, "pause");
        require(lp.paused(), "LP token paused");
        bool ok = false;
        try { alice.do(lpAddr, "transfer", address(bob), uint(0)); ok = true; } catch { ok = false; }
        require(!ok, "LP transfers revert while paused");
        require(lp.totalSupply() == lp.balanceOf(address(0xdead)), "LP supply is the locked share only");
        require(lp.totalSupply() == MINIMUM_LIQUIDITY, "LP supply is 1000");

        // 4b: unlist from the factory (reads the pool, so before the logic goes)
        reg.castVoteOnIssue(address(m.poolFactory()), "removeStablePools", [address(pool)]);
        require(m.poolFactory().pools(t0, t1) == address(0), "pair unlisted (A-B)");
        require(m.poolFactory().pools(t1, t0) == address(0), "pair unlisted (B-A)");
        require(!listedInFactory(address(pool)), "pool removed from allPools");
        reg.castVoteOnIssue(address(m.poolFactory()), "removeStablePools", [address(pool)]); // repeatable

        // 5: no logic, no owner
        address poolAddr = address(pool);
        reg.castVoteOnIssue(poolAddr, "setLogicContract", address(0));
        reg.castVoteOnIssue(lpAddr, "setLogicContract", address(0));
        reg.castVoteOnIssue(poolAddr, "renounceOwnership");
        reg.castVoteOnIssue(lpAddr, "renounceOwnership");

        require(Ownable(poolAddr).owner() == address(0), "pool proxy has no owner");
        require(Ownable(lpAddr).owner() == address(0), "LP proxy has no owner");

        ok = false;
        try { StablePool(poolAddr).getNumCoins(); ok = true; } catch { ok = false; }
        require(!ok, "pool reads revert");
        ok = false;
        try { StablePool(poolAddr).exchange(0, 1, 1e18, 1, address(0)); ok = true; } catch { ok = false; }
        require(!ok, "pool swaps revert");
        ok = false;
        try { ERC20(lpAddr).transfer(address(bob), 0); ok = true; } catch { ok = false; }
        require(!ok, "LP calls revert");
        ok = false;
        try { reg.castVoteOnIssue(poolAddr, "setLogicContract", address(this)); ok = true; } catch { ok = false; }
        require(!ok, "the registry can no longer repoint the pool");
        ok = false;
        try { Proxy(poolAddr).setLogicContract(address(this)); ok = true; } catch { ok = false; }
        require(!ok, "nobody can repoint the pool");
        ok = false;
        try { reg.castVoteOnIssue(lpAddr, "transferOwnership", address(this)); ok = true; } catch { ok = false; }
        require(!ok, "nobody can take the LP proxy back");
    }
}
