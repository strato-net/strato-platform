import "../../concrete/Proxy/Proxy.sol";
import "../../concrete/Admin/AdminRegistry.sol";
import "../../concrete/Admin/FeeCollector.sol";
import "../../concrete/Lending/PriceOracle.sol";
import "../../concrete/Metals/MetalForge.sol";
import "../../concrete/Pools/DirectMintPSM.sol";
import "../../concrete/Pools/Pool.sol";
import "../../concrete/Pools/PoolFactory.sol";
import "../../concrete/Pools/PoolV3.sol";
import "../../concrete/Pools/PoolV3Factory.sol";
import "../../concrete/Pools/StablePool.sol";
import "../../concrete/Router/TokenRouter.sol";
import "../../concrete/Savings/SaveUSDSTVault.sol";
import "../../concrete/Tokens/Token.sol";
import "../../concrete/Tokens/TokenFactory.sol";
import "../../concrete/YieldVault/YieldVault.sol";

contract OneWayPoolFactory is PoolFactory {
    constructor(address initialOwner) PoolFactory(initialOwner) {}

    function clearPair(address tokenIn, address tokenOut) public {
        pools[tokenIn][tokenOut] = address(0);
    }
}

contract OneWayPoolV3Factory is PoolV3Factory {
    constructor(address initialOwner) PoolV3Factory(initialOwner) {}

    function clearPair(address tokenIn, address tokenOut, uint256 fee) public {
        pools[tokenIn][tokenOut][fee] = address(0);
    }
}

contract RouterRescueCaller {
    function rescue(TokenRouter router, address token, address recipient, uint256 amount) public {
        router.rescueTokens(token, recipient, amount);
    }
}

contract RouterPauseCaller {
    function setPaused(TokenRouter router, bool isPaused) public {
        router.setPaused(isPaused);
    }
}

contract ReentrantRescueToken {
    TokenRouter router;
    bool public blocked;
    bool attempted;
    constructor(TokenRouter target) { router = target; }
    function rescue() public { router.rescueTokens(address(this), address(0x1234), 1); }
    function transfer(address recipient, uint256 amount) public returns (bool) {
        if (!attempted) {
            attempted = true;
            try router.rescueTokens(address(this), recipient, amount) {} catch { blocked = true; }
        }
        return true;
    }
}

contract Describe_TokenRouter {
    using RouterTypes for *;

    uint256 constant BIG = 1000000e18;
    uint256 constant Q96 = 79228162514264337593543950336;

    TokenFactory tokenFactory;
    AdminRegistry adminRegistry;
    FeeCollector feeCollector;
    OneWayPoolFactory poolFactory;
    TokenRouter router;
    DirectMintPSM psm;
    MetalForge forge;
    SaveUSDSTVault saveVault;
    PriceOracle oracle;
    OneWayPoolV3Factory v3Factory;
    Pool v2Pool;
    StablePool stablePool;
    PoolV3 v3Pool;
    YieldVault yieldVault;
    Token payToken;
    Token usdst;
    Token gold;
    Token tokenA;
    Token tokenB;
    Token stableA;
    Token stableB;
    Token v3A;
    Token v3B;

    function beforeEach() {
        adminRegistry = AdminRegistry(address(new Proxy(address(new AdminRegistry()), address(this))));
        adminRegistry.initialize([address(this)]);
        Ownable(address(adminRegistry)).transferOwnership(address(adminRegistry));
        tokenFactory = new TokenFactory(address(adminRegistry));
        feeCollector = new FeeCollector(address(this));
        poolFactory = new OneWayPoolFactory(address(this));
        poolFactory.initialize(
            address(tokenFactory),
            address(adminRegistry),
            address(feeCollector)
        );
        adminRegistry.castVoteOnIssue(
            address(adminRegistry),
            "addWhitelist",
            address(tokenFactory),
            "createTokenWithInitialOwner",
            address(poolFactory)
        );
        payToken = _createToken("Pay Token", "PAY");
        usdst = _createToken("USDST", "USDST");
        gold = _createToken("Gold", "GOLD");
        tokenA = _createToken("Token A", "TKA");
        tokenB = _createToken("Token B", "TKB");
        stableA = _createToken("Stable A", "STA");
        stableB = _createToken("Stable B", "STB");
        v3A = _createToken("V3 A", "V3A");
        v3B = _createToken("V3 B", "V3B");

        v3Factory = new OneWayPoolV3Factory(address(this));
        v3Factory.initialize(
            address(tokenFactory),
            address(feeCollector)
        );

        psm = new DirectMintPSM(address(this));
        psm.initialize(
            address(usdst),
            address(feeCollector),
            [address(payToken)]
        );
        adminRegistry.castVoteOnIssue(
            address(adminRegistry),
            "addWhitelist",
            address(usdst),
            "mint",
            address(psm)
        );

        oracle = new PriceOracle(address(this));
        oracle.initialize();
        oracle.setAssetPrice(address(gold), 100e18);
        forge = new MetalForge(address(this));
        forge.initialize(
            address(oracle),
            address(0xdead),
            address(feeCollector),
            address(usdst)
        );
        forge.setMetalConfig(address(gold), true, BIG, 0);
        forge.setPayToken(address(usdst), true);
        adminRegistry.castVoteOnIssue(
            address(adminRegistry),
            "addWhitelist",
            address(gold),
            "mint",
            address(forge)
        );

        saveVault = new SaveUSDSTVault(address(this));
        saveVault.initialize(
            address(usdst),
            "Save USDST",
            "saveUSDST"
        );

        router = new TokenRouter(address(this));
        router.initialize(
            address(poolFactory),
            address(v3Factory),
            address(psm),
            address(forge),
            address(saveVault)
        );
        yieldVault = new YieldVault(address(this));
        yieldVault.initialize(
            address(usdst),
            "USDST Yield Vault",
            "yvUSDST"
        );
        router.setYieldVault(address(yieldVault), true);
    }

    function _createToken(
        string name,
        string symbol
    ) internal returns (Token token) {
        (bool executed, variadic ret) = adminRegistry.castVoteOnIssue(
            address(tokenFactory),
            "createToken",
            name,
            name,
            [],
            [],
            [],
            symbol,
            0,
            18
        );
        token = Token(address(ret));
        adminRegistry.castVoteOnIssue(address(token), "setStatus", 2);
        adminRegistry.castVoteOnIssue(address(token), "mint", address(this), BIG);
    }

    function _step(
        RouteAction action,
        address target,
        address tokenIn,
        address tokenOut,
        uint256 minAmountOut
    ) internal returns (RouteStep step) {
        step.action = action;
        step.target = target;
        step.tokenIn = tokenIn;
        step.tokenOut = tokenOut;
        step.minAmountOut = minAmountOut;
    }

    function _swapStep(
        RouteAction action,
        address target,
        address tokenIn,
        address tokenOut,
        uint256 parameter1,
        uint256 parameter2,
        bool direction
    ) internal returns (RouteStep step) {
        step.action = action;
        step.target = target;
        step.tokenIn = tokenIn;
        step.tokenOut = tokenOut;
        step.minAmountOut = 1;
        step.parameter1 = parameter1;
        step.parameter2 = parameter2;
        step.direction = direction;
    }

    function _authorizePoolToken(Token lpToken, address pool) internal {
        lpToken.transferOwnership(address(adminRegistry));
        adminRegistry.castVoteOnIssue(
            address(adminRegistry),
            "addWhitelist",
            address(lpToken),
            "mint",
            pool
        );
        adminRegistry.castVoteOnIssue(
            address(adminRegistry),
            "addWhitelist",
            address(lpToken),
            "burn",
            pool
        );
    }

    function _createV2Pool() internal {
        v2Pool = Pool(
            poolFactory.createPool(address(tokenA), address(tokenB))
        );
        _authorizePoolToken(v2Pool.lpToken(), address(v2Pool));
        Token(address(tokenA)).approve(address(v2Pool), BIG);
        Token(address(tokenB)).approve(address(v2Pool), BIG);
        v2Pool.addLiquidity(10000e18, 10000e18, block.timestamp + 3600);
    }

    function _createStablePool() internal {
        fastForward(100);
        stablePool = StablePool(
            poolFactory.createStablePool(address(stableA), address(stableB))
        );
        _authorizePoolToken(stablePool.lpToken(), address(stablePool));
        Token(address(stableA)).approve(address(stablePool), BIG);
        Token(address(stableB)).approve(address(stablePool), BIG);
        stablePool.addLiquidityGeneral(
            [10000e18, 10000e18],
            10000e18,
            address(this)
        );
    }

    function _createV3Pool() internal {
        v3Pool = PoolV3(
            v3Factory.createPoolV3(
                address(v3A),
                address(v3B),
                3000,
                Q96
            )
        );
        Token(address(v3A)).approve(address(v3Pool), BIG);
        Token(address(v3B)).approve(address(v3Pool), BIG);
        v3Pool.mint(
            address(this),
            -600,
            600,
            1000e18,
            BIG,
            BIG,
            block.timestamp + 3600
        );
    }

    function it_only_rescues_stranded_tokens_for_the_owner_while_paused() {
        tokenA.transfer(address(router), 100);
        bool reverted = false;
        try router.rescueTokens(address(tokenA), address(this), 100) {} catch { reverted = true; }
        require(reverted, "Active router must not allow rescue");
        router.setPaused(true);
        RouterRescueCaller caller = new RouterRescueCaller();
        reverted = false;
        try caller.rescue(router, address(tokenA), address(this), 100) {} catch { reverted = true; }
        require(reverted, "Only owner may rescue");
        reverted = false;
        try router.rescueTokens(address(tokenA), address(0), 100) {} catch { reverted = true; }
        require(reverted, "Rescue must reject zero recipient");
        uint256 before = tokenA.balanceOf(address(this));
        router.rescueTokens(address(tokenA), address(this), 100);
        require(tokenA.balanceOf(address(router)) == 0, "Rescue must transfer stranded tokens");
        require(tokenA.balanceOf(address(this)) == before + 100, "Rescue recipient must receive tokens");
    }

    function it_lets_the_guardian_pause_but_only_the_owner_unpause() {
        RouterPauseCaller guardian = new RouterPauseCaller();
        RouterPauseCaller stranger = new RouterPauseCaller();
        bool reverted = false;
        try router.setGuardian(address(0)) {} catch { reverted = true; }
        require(reverted, "Guardian must not be zero");
        reverted = false;
        try guardian.setPaused(router, true) {} catch { reverted = true; }
        require(reverted, "Pause must need the guardian role");

        router.setGuardian(address(guardian));
        reverted = false;
        try stranger.setPaused(router, true) {} catch { reverted = true; }
        require(reverted, "A stranger must not pause");
        guardian.setPaused(router, true);
        require(router.paused(), "Guardian must be able to pause");

        reverted = false;
        try guardian.setPaused(router, false) {} catch { reverted = true; }
        require(reverted && router.paused(), "Guardian must not unpause");
        router.setPaused(false);
        require(!router.paused(), "Owner must be able to unpause");
        router.setPaused(true);
        require(router.paused(), "Owner must still be able to pause");
    }

    function it_pauses_and_unpauses_through_the_admin_registry_owner() {
        RouterPauseCaller guardian = new RouterPauseCaller();
        router.setGuardian(address(guardian));
        router.transferOwnership(address(adminRegistry));

        bool reverted = false;
        try router.setPaused(true) {} catch { reverted = true; }
        require(reverted, "A registry admin must not pause directly");

        adminRegistry.castVoteOnIssue(address(router), "setPaused", true);
        require(router.paused(), "Registry must be able to pause");
        adminRegistry.castVoteOnIssue(address(router), "setPaused", false);
        require(!router.paused(), "Registry must be able to unpause");
        adminRegistry.castVoteOnIssue(address(router), "setPaused", true);
        require(router.paused(), "Registry must be able to pause a second time");
        adminRegistry.castVoteOnIssue(address(router), "setPaused", false);

        guardian.setPaused(router, true);
        require(router.paused(), "Guardian must pause a registry-owned router");
        reverted = false;
        try guardian.setPaused(router, false) {} catch { reverted = true; }
        require(reverted && router.paused(), "Guardian must not unpause a registry-owned router");
        adminRegistry.castVoteOnIssue(address(router), "setPaused", false);
        require(!router.paused(), "Registry must unpause after a guardian pause");
        adminRegistry.castVoteOnIssue(address(router), "setGuardian", address(this));
        require(router.guardian() == address(this), "Registry must be able to rotate the guardian");
    }

    function it_blocks_rescue_reentrancy_even_when_the_token_is_the_owner() {
        router.setPaused(true);
        ReentrantRescueToken token = new ReentrantRescueToken(router);
        router.transferOwnership(address(token));
        token.rescue();
        require(token.blocked(), "Rescue must block reentrant owner calls");
    }

    function it_routes_through_v2_pool() {
        _createV2Pool();
        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _swapStep(
            RouteAction.SWAP_V2,
            address(v2Pool),
            address(tokenA),
            address(tokenB),
            0,
            0,
            true
        );

        Token(address(tokenA)).approve(address(router), 100e18);
        uint256 amountOut = router.executeRoute(
            address(tokenA),
            address(tokenB),
            100e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        );
        require(amountOut > 0, "No V2 output");
    }

    function it_routes_v2_when_only_the_reverse_factory_pair_exists() {
        _createV2Pool();
        poolFactory.clearPair(
            address(tokenB),
            address(tokenA)
        );

        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _swapStep(
            RouteAction.SWAP_V2,
            address(v2Pool),
            address(tokenB),
            address(tokenA),
            0,
            0,
            false
        );

        Token(address(tokenB)).approve(address(router), 100e18);
        uint256 amountOut = router.executeRoute(
            address(tokenB),
            address(tokenA),
            100e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        );
        require(amountOut > 0, "No reverse-pair V2 output");
    }

    function it_routes_registered_v2_pool_missing_from_pair_mapping_and_rejects_wrong_index() {
        _createStablePool();
        _createV2Pool();
        poolFactory.clearPair(address(tokenA), address(tokenB));
        poolFactory.clearPair(address(tokenB), address(tokenA));

        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _swapStep(
            RouteAction.SWAP_V2,
            address(v2Pool),
            address(tokenA),
            address(tokenB),
            0,
            0,
            true
        );
        Token(address(tokenA)).approve(address(router), 100e18);
        uint256 beforeBalance = tokenA.balanceOf(address(this));
        bool reverted = false;
        try router.executeRoute(address(tokenA), address(tokenB), 100e18, address(this), steps, block.timestamp + 300, 1) {
        } catch {
            reverted = true;
        }
        require(reverted, "Wrong factory index must reject the pool");
        require(tokenA.balanceOf(address(this)) == beforeBalance, "Rejected route must preserve input");

        RouteStep registeredStep;
        registeredStep.action = RouteAction.SWAP_V2;
        registeredStep.target = address(v2Pool);
        registeredStep.tokenIn = address(tokenA);
        registeredStep.tokenOut = address(tokenB);
        registeredStep.minAmountOut = 1;
        registeredStep.direction = true;
        registeredStep.factoryPoolIndex = 1;
        RouteStep[] registeredSteps = new RouteStep[](1);
        registeredSteps[0] = registeredStep;
        uint256 amountOut = router.executeRoute(address(tokenA), address(tokenB), 100e18, address(this), registeredSteps, block.timestamp + 300, 1);
        require(amountOut > 0, "Registered V2 pool must remain routable");
    }

    function it_uses_caller_action_ordinals_when_step_enum_is_empty() {
        _createV2Pool();
        RouteStepData[] steps = new RouteStepData[](1);
        steps[0] = RouterTypes.toStepData(
            _swapStep(
                RouteAction.SWAP_V2,
                address(v2Pool),
                address(tokenA),
                address(tokenB),
                0,
                0,
                true
            )
        );

        Token(address(tokenA)).approve(address(router), 100e18);
        uint256 amountOut = router.executeRouteWithActions(
            address(tokenA),
            address(tokenB),
            100e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        );
        require(amountOut > 0, "No ordinal-action V2 output");
    }

    function it_routes_through_stable_pool() {
        _createStablePool();
        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _swapStep(
            RouteAction.SWAP_STABLE,
            address(stablePool),
            address(stableA),
            address(stableB),
            0,
            1,
            false
        );

        Token(address(stableA)).approve(address(router), 100e18);
        uint256 amountOut = router.executeRoute(
            address(stableA),
            address(stableB),
            100e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        );
        require(amountOut > 0, "No stable output");
    }

    function it_routes_stable_when_only_the_reverse_factory_pair_exists() {
        _createStablePool();
        poolFactory.clearPair(address(stableA), address(stableB));

        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _swapStep(
            RouteAction.SWAP_STABLE,
            address(stablePool),
            address(stableA),
            address(stableB),
            0,
            1,
            false
        );

        Token(address(stableA)).approve(address(router), 100e18);
        uint256 amountOut = router.executeRoute(
            address(stableA),
            address(stableB),
            100e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        );
        require(amountOut > 0, "No reverse-pair stable output");
    }

    function it_routes_through_v3_pool() {
        _createV3Pool();
        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _swapStep(
            RouteAction.SWAP_V3,
            address(v3Pool),
            address(v3A),
            address(v3B),
            4295128740,
            0,
            true
        );

        Token(address(v3A)).approve(address(router), 10e18);
        uint256 amountOut = router.executeRoute(
            address(v3A),
            address(v3B),
            10e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        );
        require(amountOut > 0, "No V3 output");
    }

    function it_routes_v3_when_only_the_reverse_factory_pair_exists() {
        _createV3Pool();
        v3Factory.clearPair(address(v3A), address(v3B), 3000);

        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _swapStep(
            RouteAction.SWAP_V3,
            address(v3Pool),
            address(v3A),
            address(v3B),
            4295128740,
            0,
            true
        );

        Token(address(v3A)).approve(address(router), 10e18);
        uint256 amountOut = router.executeRoute(
            address(v3A),
            address(v3B),
            10e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        );
        require(amountOut > 0, "No reverse-pair V3 output");
    }

    function it_routes_into_an_approved_yield_vault() {
        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _step(
            RouteAction.YIELD_VAULT_DEPOSIT,
            address(yieldVault),
            address(usdst),
            address(yieldVault),
            50e18 - 1000
        );

        Token(address(usdst)).approve(address(router), 50e18);
        uint256 amountOut = router.executeRoute(
            address(usdst),
            address(yieldVault),
            50e18,
            address(this),
            steps,
            block.timestamp + 300,
            50e18 - 1000
        );
        // The first deposit into the vault locks 1,000 shares.
        require(amountOut == 50e18 - 1000, "Unexpected yield vault output");
    }

    function it_routes_into_save_usdst() {
        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _step(
            RouteAction.SAVE,
            address(saveVault),
            address(usdst),
            address(saveVault),
            100e18
        );

        Token(address(usdst)).approve(address(router), 100e18);
        uint256 amountOut = router.executeRoute(
            address(usdst),
            address(saveVault),
            100e18,
            address(this),
            steps,
            block.timestamp + 300,
            100e18
        );

        require(amountOut == 100e18, "Unexpected save output");
        require(
            saveVault.balanceOf(address(this)) == 100e18,
            "Save shares not delivered"
        );
        require(
            Token(address(usdst)).balanceOf(address(router)) == 0,
            "Input stranded"
        );
    }

    function it_routes_through_psm_and_forge() {
        RouteStep[] steps = new RouteStep[](2);
        steps[0] = _step(
            RouteAction.PSM_MINT,
            address(psm),
            address(payToken),
            address(usdst),
            100e18
        );
        steps[1] = _step(
            RouteAction.FORGE,
            address(forge),
            address(usdst),
            address(gold),
            1e18
        );

        Token(address(payToken)).approve(address(router), 100e18);
        uint256 amountOut = router.executeRoute(
            address(payToken),
            address(gold),
            100e18,
            address(this),
            steps,
            block.timestamp + 300,
            1e18
        );

        require(amountOut == 1e18, "Unexpected forge output");
        require(
            Token(address(gold)).balanceOf(address(router)) == 0,
            "Output stranded"
        );
    }

    function it_rolls_back_when_final_minimum_is_not_met() {
        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _step(
            RouteAction.SAVE,
            address(saveVault),
            address(usdst),
            address(saveVault),
            1
        );

        uint256 beforeBalance = Token(address(usdst)).balanceOf(address(this));
        Token(address(usdst)).approve(address(router), 100e18);
        bool reverted = false;
        try router.executeRoute(
            address(usdst),
            address(saveVault),
            100e18,
            address(this),
            steps,
            block.timestamp + 300,
            101e18
        ) {
        } catch {
            reverted = true;
        }

        require(reverted, "Final slippage should revert");
        require(
            Token(address(usdst)).balanceOf(address(this)) == beforeBalance,
            "Input should roll back"
        );
        require(
            saveVault.balanceOf(address(this)) == 0,
            "Shares should roll back"
        );
    }

    function it_rejects_an_unapproved_yield_vault_and_a_wrong_save_target() {
        router.setYieldVault(address(yieldVault), false);
        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _step(
            RouteAction.YIELD_VAULT_DEPOSIT,
            address(yieldVault),
            address(usdst),
            address(yieldVault),
            1
        );
        uint256 beforeBalance = Token(address(usdst)).balanceOf(address(this));
        Token(address(usdst)).approve(address(router), 50e18);
        bool reverted = false;
        try router.executeRoute(
            address(usdst),
            address(yieldVault),
            50e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        ) {
        } catch {
            reverted = true;
        }
        require(reverted, "Unapproved yield vault should revert");

        steps[0] = _step(
            RouteAction.SAVE,
            address(yieldVault),
            address(usdst),
            address(yieldVault),
            1
        );
        reverted = false;
        try router.executeRoute(
            address(usdst),
            address(yieldVault),
            50e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        ) {
        } catch {
            reverted = true;
        }
        require(reverted, "Save step to another vault should revert");
        require(
            Token(address(usdst)).balanceOf(address(this)) == beforeBalance,
            "Input should not move"
        );
    }

    function it_rejects_a_route_step_with_the_wrong_target() {
        RouteStep[] steps = new RouteStep[](1);
        steps[0] = _step(
            RouteAction.PSM_MINT,
            address(forge),
            address(payToken),
            address(usdst),
            1
        );

        uint256 beforeBalance = Token(address(payToken)).balanceOf(address(this));
        Token(address(payToken)).approve(address(router), 100e18);
        bool reverted = false;
        try router.executeRoute(
            address(payToken),
            address(usdst),
            100e18,
            address(this),
            steps,
            block.timestamp + 300,
            1
        ) {
        } catch {
            reverted = true;
        }

        require(reverted, "Invalid target should revert");
        require(
            Token(address(payToken)).balanceOf(address(this)) == beforeBalance,
            "Input should not move"
        );
    }
}
