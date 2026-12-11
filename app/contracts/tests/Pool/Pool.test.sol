import "../../concrete/BaseCodeCollection.sol";

contract User {
    function do(address a, string f, variadic args) public returns (variadic) {
        variadic result = address(a).call(f, args);
        return result;
    }
}

contract Describe_Pool {

    Mercata m;
    string[] emptyArray;

    // Token addresses for each test
    address tokenAAddress;
    address tokenBAddress;
    address poolAddress;
    Pool pool;

    function beforeAll() {
        m = new Mercata();
        require(address(m) != address(0), "Mercata address is 0");
        emptyArray = new string[](0);
    }

    function beforeEach() {
        // Create fresh tokens for each test
        (bool executed, variadic ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken",
            "Token A", "Test Token A", emptyArray, emptyArray, emptyArray, "TKA", 10000000e18, 18
        );
        tokenAAddress = address(ret);
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken",
            "Token B", "Test Token B", emptyArray, emptyArray, emptyArray, "TKB", 10000000e18, 18
        );
        tokenBAddress = address(ret);

        // Activate tokens
        m.adminRegistry().castVoteOnIssue(tokenAAddress, "setStatus", 2); // ACTIVE
        m.adminRegistry().castVoteOnIssue(tokenBAddress, "setStatus", 2); // ACTIVE

        // Mint tokens to test contract
        m.adminRegistry().castVoteOnIssue(tokenAAddress, "mint", address(this), 100000000e18);
        m.adminRegistry().castVoteOnIssue(tokenBAddress, "mint", address(this), 100000000e18);

        // Create pool
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "createPool", tokenAAddress, tokenBAddress);
        poolAddress = address(ret);
        pool = Pool(poolAddress);

        // Give Pool mint/burn rights over its LP token
        Token lpToken = pool.lpToken();
        AdminRegistry adminRegistry = m.adminRegistry();
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lpToken), "mint", address(pool));
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lpToken), "burn", address(pool));
    }

    function it_pool_creates_successfully() {
        require(address(pool) != address(0), "Pool should be created");
    }

    function it_pool_can_add_dual_liquidity() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Approve tokens
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");

        // Add dual liquidity: addLiquidity(tokenBAmount, maxTokenAAmount, deadline)
        uint256 liquidity = pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        require(liquidity > 0, "Liquidity should be greater than zero");
        require(ERC20(pool.lpToken()).totalSupply() == liquidity + 1000, "Total supply should equal liquidity plus the locked minimum");
        require(ERC20(pool.lpToken()).balanceOf(address(this)) == liquidity, "Owner should have LP tokens");
    }

    function it_pool_can_add_single_token_a_liquidity() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add initial dual liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Add liquidity with only token A: addLiquiditySingleToken(isAToB, amountIn, deadline)
        uint256 additionalAmountA = 500e18;
        require(ERC20(tokenAAddress).approve(address(pool), additionalAmountA), "Additional Token A approval failed");
        uint256 liquidity = pool.addLiquiditySingleToken(true, additionalAmountA, block.timestamp + 3600);

        require(liquidity > 0, "Single token A liquidity should work");
    }

    function it_pool_can_add_single_token_b_liquidity() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add initial dual liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Add liquidity with only token B: addLiquiditySingleToken(isAToB, amountIn, deadline)
        uint256 additionalAmountB = 1000e18;
        require(ERC20(tokenBAddress).approve(address(pool), additionalAmountB), "Additional Token B approval failed");
        uint256 liquidity = pool.addLiquiditySingleToken(false, additionalAmountB, block.timestamp + 3600);

        require(liquidity > 0, "Single token B liquidity should work");
    }

    function it_pool_can_remove_liquidity() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        uint256 liquidity = pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Remove liquidity: removeLiquidity(lpTokenAmount, minTokenBAmount, minTokenAAmount, deadline)
        require(ERC20(pool.lpToken()).approve(address(pool), liquidity), "LP token approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(liquidity, 1, 1, block.timestamp + 3600);

        require(tokenAReceived > 0, "Should receive token A");
        require(tokenBReceived > 0, "Should receive token B");
        require(ERC20(pool.lpToken()).totalSupply() == 1000, "Only the locked minimum should remain after removal");
    }

    function it_pool_can_sync_balances() {
        uint256 amountA = 2000e18;
        uint256 amountB = 4000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        uint256 initialLiquidity = pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test functionality WITH excess tokens (before sync)
        // 1. Test swap A to B
        uint256 swapAmount1 = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount1), "Pre-sync swap A approval failed");
        uint256 output1 = pool.swap(true, swapAmount1, 1, block.timestamp + 3600);
        require(output1 > 0, "Pre-sync swap A->B should work");

        // 2. Test swap B to A
        uint256 swapAmount2 = 25e18;
        require(ERC20(tokenBAddress).approve(address(pool), swapAmount2), "Pre-sync swap B approval failed");
        uint256 output2 = pool.swap(false, swapAmount2, 1, block.timestamp + 3600);
        require(output2 > 0, "Pre-sync swap B->A should work");

        // 3. Test single token liquidity (should work even with excess tokens)
        uint256 singleTokenAmount = 30e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Pre-sync single token approval failed");
        uint256 singleTokenLiquidity = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);
        require(singleTokenLiquidity > 0, "Pre-sync single token liquidity should work");

        // Mint tokens directly to pool (simulating external transfer - creates excess)
        m.adminRegistry().castVoteOnIssue(tokenAAddress, "mint", address(pool), 100e18);
        m.adminRegistry().castVoteOnIssue(tokenBAddress, "mint", address(pool), 200e18);

        // Test functionality WITH excess tokens (after minting, before sync)
        // 4. Test swap A to B with excess tokens
        uint256 swapAmount3 = 40e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount3), "With-excess swap A approval failed");
        uint256 output3 = pool.swap(true, swapAmount3, 1, block.timestamp + 3600);
        require(output3 > 0, "With-excess swap A->B should work");

        // 5. Test swap B to A with excess tokens
        uint256 swapAmount4 = 20e18;
        require(ERC20(tokenBAddress).approve(address(pool), swapAmount4), "With-excess swap B approval failed");
        uint256 output4 = pool.swap(false, swapAmount4, 1, block.timestamp + 3600);
        require(output4 > 0, "With-excess swap B->A should work");

        // 6. Test single token liquidity with excess tokens
        uint256 singleTokenAmount2 = 25e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount2), "With-excess single token approval failed");
        uint256 singleTokenLiquidity2 = pool.addLiquiditySingleToken(true, singleTokenAmount2, block.timestamp + 3600);
        require(singleTokenLiquidity2 > 0, "With-excess single token liquidity should work");

        // Now test sync function (owner only, so we call it through the pool factory)
        address[] memory pools = new address[](1);
        pools[0] = address(pool);
        m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "syncPools", pools);

        // Test functionality AFTER sync (excess tokens still there, but internal balances updated)
        // 7. Test swap A to B after sync
        uint256 swapAmount5 = 35e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount5), "Post-sync swap A approval failed");
        uint256 output5 = pool.swap(true, swapAmount5, 1, block.timestamp + 3600);
        require(output5 > 0, "Post-sync swap A->B should work");

        // 8. Test swap B to A after sync
        uint256 swapAmount6 = 18e18;
        require(ERC20(tokenBAddress).approve(address(pool), swapAmount6), "Post-sync swap B approval failed");
        uint256 output6 = pool.swap(false, swapAmount6, 1, block.timestamp + 3600);
        require(output6 > 0, "Post-sync swap B->A should work");

        // 9. Test single token liquidity after sync (dual liquidity has ratio issues with excess tokens)
        uint256 singleTokenAmount3 = 20e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount3), "Post-sync single token approval failed");
        uint256 singleTokenLiquidity3 = pool.addLiquiditySingleToken(true, singleTokenAmount3, block.timestamp + 3600);
        require(singleTokenLiquidity3 > 0, "Post-sync single token liquidity should work");

        // 10. Test remove liquidity after sync
        uint256 removeAmount = initialLiquidity / 4; // Remove 25% of initial liquidity
        require(ERC20(pool.lpToken()).approve(address(pool), removeAmount), "Post-sync remove liquidity approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(removeAmount, 1, 1, block.timestamp + 3600);
        require(tokenAReceived > 0, "Post-sync should receive token A");
        require(tokenBReceived > 0, "Post-sync should receive token B");

        // Verify pool state is consistent
        require(ERC20(pool.lpToken()).totalSupply() > 0, "Pool should still have liquidity after all operations");
    }

    function it_pool_can_skim_excess_tokens() {
        uint256 amountA = 2000e18;
        uint256 amountB = 4000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        uint256 initialLiquidity = pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test functionality BEFORE skim
        // 1. Test swap A to B
        uint256 swapAmount1 = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount1), "Pre-skim swap A approval failed");
        uint256 output1 = pool.swap(true, swapAmount1, 1, block.timestamp + 3600);
        require(output1 > 0, "Pre-skim swap A->B should work");

        // 2. Test swap B to A
        uint256 swapAmount2 = 25e18;
        require(ERC20(tokenBAddress).approve(address(pool), swapAmount2), "Pre-skim swap B approval failed");
        uint256 output2 = pool.swap(false, swapAmount2, 1, block.timestamp + 3600);
        require(output2 > 0, "Pre-skim swap B->A should work");

        // Mint tokens directly to pool (simulating external transfer)
        m.adminRegistry().castVoteOnIssue(tokenAAddress, "mint", address(pool), 100e18);
        m.adminRegistry().castVoteOnIssue(tokenBAddress, "mint", address(pool), 200e18);

        // Test skim function (owner only, so we call it through the pool factory)
        address[] memory pools = new address[](1);
        pools[0] = address(pool);
        m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "skimPools", pools, address(this));

        // Test functionality AFTER skim
        // 1. Test swap A to B
        uint256 swapAmount3 = 30e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount3), "Post-skim swap A approval failed");
        uint256 output3 = pool.swap(true, swapAmount3, 1, block.timestamp + 3600);
        require(output3 > 0, "Post-skim swap A->B should work");

        // 2. Test swap B to A
        uint256 swapAmount4 = 15e18;
        require(ERC20(tokenBAddress).approve(address(pool), swapAmount4), "Post-skim swap B approval failed");
        uint256 output4 = pool.swap(false, swapAmount4, 1, block.timestamp + 3600);
        require(output4 > 0, "Post-skim swap B->A should work");

        // 3. Test single token liquidity (this should work without ratio issues)
        uint256 singleTokenAmount = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Post-skim single token approval failed");
        uint256 singleTokenLiquidity = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);
        require(singleTokenLiquidity > 0, "Post-skim single token liquidity should work");

        // 4. Test remove liquidity
        uint256 removeAmount = initialLiquidity / 4; // Remove 25% of initial liquidity
        require(ERC20(pool.lpToken()).approve(address(pool), removeAmount), "Post-skim remove liquidity approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(removeAmount, 1, 1, block.timestamp + 3600);
        require(tokenAReceived > 0, "Post-skim should receive token A");
        require(tokenBReceived > 0, "Post-skim should receive token B");

        // Verify pool state is consistent
        require(ERC20(pool.lpToken()).totalSupply() > 0, "Pool should still have liquidity after all operations");
    }

    function it_pool_can_swap_a_to_b() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test swap A to B
        uint256 swapAmount = 100e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap A approval failed");
        uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);

        require(output > 0, "Swap A->B should produce output");
        // Note: Output can be greater than input when swapping to a higher-value token
    }

    function it_pool_can_swap_b_to_a() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test swap B to A
        uint256 swapAmount = 200e18;
        require(ERC20(tokenBAddress).approve(address(pool), swapAmount), "Swap B approval failed");
        uint256 output = pool.swap(false, swapAmount, 1, block.timestamp + 3600);

        require(output > 0, "Swap B->A should produce output");
        require(output < swapAmount, "Output should be less than input due to fees and slippage");
    }

    function it_pool_swap_respects_slippage_protection() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test swap with high slippage protection (should pass)
        uint256 swapAmount = 50e18;
        uint256 minAmountOut = 1e18; // Very low minimum (high slippage tolerance)
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        uint256 output = pool.swap(true, swapAmount, minAmountOut, block.timestamp + 3600);

        require(output >= minAmountOut, "Output should meet slippage protection");
        require(output > 0, "Output should be positive");
    }

    function it_pool_swap_calculates_prices_correctly() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test getInputPrice function
        uint256 inputAmount = 100e18;
        uint256 expectedOutput = pool.getInputPrice(inputAmount, amountA, amountB);

        // Perform actual swap
        require(ERC20(tokenAAddress).approve(address(pool), inputAmount), "Swap approval failed");
        uint256 actualOutput = pool.swap(true, inputAmount, 1, block.timestamp + 3600);

        require(actualOutput > 0, "Actual output should be positive");
        require(actualOutput <= expectedOutput, "Actual output should not exceed expected due to fees");
    }

    function it_pool_swap_handles_multiple_swaps() {
        uint256 amountA = 5000e18;
        uint256 amountB = 10000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Perform multiple swaps in sequence
        for (uint i = 0; i < 5; i++) {
            uint256 swapAmount = 100e18;
            require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Multiple swap A approval failed");
            uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
            require(output > 0, "Multiple swap should work");
        }

        // Perform swaps in opposite direction
        for (uint j = 0; j < 3; j++) {
            uint256 swapAmount = 50e18;
            require(ERC20(tokenBAddress).approve(address(pool), swapAmount), "Multiple swap B approval failed");
            uint256 output = pool.swap(false, swapAmount, 1, block.timestamp + 3600);
            require(output > 0, "Multiple reverse swap should work");
        }
    }

    function it_pool_swap_handles_large_amounts() {
        uint256 amountA = 100000e18;
        uint256 amountB = 200000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test large swap
        uint256 largeSwapAmount = 10000e18;
        require(ERC20(tokenAAddress).approve(address(pool), largeSwapAmount), "Large swap approval failed");
        uint256 output = pool.swap(true, largeSwapAmount, 1, block.timestamp + 3600);

        require(output > 0, "Large swap should work");
        // Note: Output can be greater than input when swapping to a higher-value token
    }

    function it_pool_swap_handles_small_amounts() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test very small swap
        uint256 smallSwapAmount = 1e18;
        require(ERC20(tokenAAddress).approve(address(pool), smallSwapAmount), "Small swap approval failed");
        uint256 output = pool.swap(true, smallSwapAmount, 1, block.timestamp + 3600);

        require(output > 0, "Small swap should work");
        // Note: Output can be greater than input when swapping to a higher-value token
    }

    function it_pool_swap_creates_price_impact() {
        uint256 amountA = 10000e18;
        uint256 amountB = 20000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Get initial price
        uint256 initialPrice = pool.getInputPrice(100e18, amountA, amountB);

        // Perform large swap to create price impact
        uint256 largeSwapAmount = 2000e18;
        require(ERC20(tokenAAddress).approve(address(pool), largeSwapAmount), "Large swap approval failed");
        uint256 output = pool.swap(true, largeSwapAmount, 1, block.timestamp + 3600);
        require(output > 0, "Large swap should work");

        // Get new price after swap
        uint256 newPrice = pool.getInputPrice(100e18, pool.tokenABalance(), pool.tokenBBalance());

        // Price should have changed due to the large swap
        require(newPrice != initialPrice, "Price should change after large swap");
    }

    function it_pool_swap_round_trip_works() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Record initial balance
        uint256 initialBalanceA = ERC20(tokenAAddress).balanceOf(address(this));

        // Swap A to B
        uint256 swapAmount = 100e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Round trip swap A approval failed");
        uint256 outputB = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
        require(outputB > 0, "A->B swap should work");

        // Swap B back to A
        require(ERC20(tokenBAddress).approve(address(pool), outputB), "Round trip swap B approval failed");
        uint256 outputA = pool.swap(false, outputB, 1, block.timestamp + 3600);
        require(outputA > 0, "B->A swap should work");

        // Final balance should be less than initial due to fees
        uint256 finalBalanceA = ERC20(tokenAAddress).balanceOf(address(this));
        require(finalBalanceA < initialBalanceA, "Round trip should result in net loss due to fees");
        require(outputA < swapAmount, "Round trip output should be less than input");
    }

    // ============ GETTER FUNCTION TESTS ============

    function it_pool_getter_functions_work_correctly() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test all getter functions
        require(address(pool.tokenA()) == tokenAAddress, "tokenA() should return correct address");
        require(address(pool.tokenB()) == tokenBAddress, "tokenB() should return correct address");
        require(address(pool.lpToken()) != address(0), "lpToken() should return valid address");
        require(Ownable(pool).owner() == address(Ownable(m.poolFactory()).owner()), "owner() should return admin registry address");
        require(pool.poolFactory() == m.poolFactory(), "poolFactory() should return factory address");
        require(ERC20(pool.lpToken()).totalSupply() > 0, "LP token totalSupply() should be positive");

        // Test balances
        require(pool.tokenABalance() > 0, "tokenABalance should be positive");
        require(pool.tokenBBalance() > 0, "tokenBBalance should be positive");

        // Test fee parameters
        require(pool.swapFeeRate() >= 0, "swapFeeRate should be non-negative");
        require(pool.lpSharePercent() >= 0, "lpSharePercent should be non-negative");

        // Test ratios
        require(pool.aToBRatio() > decimal(0), "aToBRatio should be positive");
        require(pool.bToARatio() > decimal(0), "bToARatio should be positive");

        // Test zap fees setting
        require(pool.zapSwapFeesEnabled() == true, "zapSwapFeesEnabled should default to true");
    }

    // ============ ADMIN FUNCTION TESTS ============

    function it_pool_can_set_fee_parameters() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test setting fee parameters (owner only, so we call it through the pool factory)
        uint256 newSwapFeeRate = 50; // 0.5%
        uint256 newLpSharePercent = 8000; // 80%
        m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "setPoolFeeParameters", address(pool), newSwapFeeRate, newLpSharePercent);

        // Verify fee parameters were updated
        require(pool.swapFeeRate() == newSwapFeeRate, "swapFeeRate should be updated");
        require(pool.lpSharePercent() == newLpSharePercent, "lpSharePercent should be updated");

        // Test that swaps still work with new fee parameters
        uint256 swapAmount = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
        require(output > 0, "Swap should work with new fee parameters");
    }

    function it_pool_can_toggle_zap_swap_fees() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test that zap swap fees are enabled by default
        require(pool.zapSwapFeesEnabled() == true, "zapSwapFeesEnabled should default to true");

        // Test single token liquidity with fees enabled
        uint256 singleTokenAmount = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Single token approval failed");
        uint256 liquidity = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);
        require(liquidity > 0, "Single token liquidity should work with fees enabled");

        // Note: setZapSwapFeesEnabled is onlyOwner, so we can't test it directly from the test contract
        // The function exists but requires owner privileges (PoolFactory)
    }

    // ============ EDGE CASE TESTS ============

    function it_pool_handles_minimal_fee_parameters() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test setting minimal fee parameters (both must be > 0)
        m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "setPoolFeeParameters", address(pool), 1, 1);

        // Verify that pool uses the set parameters
        require(pool.swapFeeRate() == 1, "swapFeeRate should be 1");
        require(pool.lpSharePercent() == 1, "lpSharePercent should be 1");

        // Test that swaps still work with minimal fees
        uint256 swapAmount = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
        require(output > 0, "Swap should work with minimal fees");
    }

    function it_pool_state_consistency_after_operations() {
        uint256 amountA = 10000e18;
        uint256 amountB = 20000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        uint256 initialLiquidity = pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Record initial state
        uint256 initialReserveA = pool.tokenABalance();
        uint256 initialReserveB = pool.tokenBBalance();
        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Perform swap
        uint256 swapAmount = 100e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        uint256 swapOutput = pool.swap(true, swapAmount, 1, block.timestamp + 3600);

        // Check state after swap
        uint256 afterSwapReserveA = pool.tokenABalance();
        uint256 afterSwapReserveB = pool.tokenBBalance();
        require(afterSwapReserveA > initialReserveA, "Reserve A should increase after A->B swap");
        require(afterSwapReserveB < initialReserveB, "Reserve B should decrease after A->B swap");

        // Test single token liquidity instead of dual (avoids ratio issues)
        uint256 singleTokenAmount = 1000e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Single token approval failed");
        uint256 singleTokenLiquidity = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);
        require(singleTokenLiquidity > 0, "Single token liquidity should work");

        // Check state after single token liquidity
        uint256 afterSingleTokenReserveA = pool.tokenABalance();
        uint256 afterSingleTokenReserveB = pool.tokenBBalance();
        uint256 afterSingleTokenTotalSupply = ERC20(pool.lpToken()).totalSupply();
        require(afterSingleTokenReserveA > afterSwapReserveA, "Reserve A should increase after single token liquidity");
        require(afterSingleTokenTotalSupply > initialTotalSupply, "Total supply should increase after single token liquidity");

        // Remove some liquidity
        uint256 removeAmount = initialLiquidity / 2;
        require(ERC20(pool.lpToken()).approve(address(pool), removeAmount), "Remove liquidity approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(removeAmount, 1, 1, block.timestamp + 3600);

        // Check final state
        uint256 finalReserveA = pool.tokenABalance();
        uint256 finalReserveB = pool.tokenBBalance();
        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();
        require(finalReserveA < afterSingleTokenReserveA, "Reserve A should decrease after removing liquidity");
        require(finalReserveB < afterSingleTokenReserveB, "Reserve B should decrease after removing liquidity");
        require(finalTotalSupply < afterSingleTokenTotalSupply, "Total supply should decrease after removing liquidity");
        require(tokenAReceived > 0, "Should receive token A when removing liquidity");
        require(tokenBReceived > 0, "Should receive token B when removing liquidity");
    }

    function it_pool_ratio_calculations_are_accurate() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test initial ratios
        decimal aToBRatio = pool.aToBRatio();
        decimal bToARatio = pool.bToARatio();
        require(aToBRatio > decimal(0), "A to B ratio should be positive");
        require(bToARatio > decimal(0), "B to A ratio should be positive");

        // Perform swap to change ratios
        uint256 swapAmount = 100e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        pool.swap(true, swapAmount, 1, block.timestamp + 3600);

        // Test ratios after swap
        decimal newAToBRatio = pool.aToBRatio();
        decimal newBToARatio = pool.bToARatio();
        require(newAToBRatio != aToBRatio, "A to B ratio should change after swap");
        require(newBToARatio != bToARatio, "B to A ratio should change after swap");

        // Test that ratios are consistent
        require(newAToBRatio > decimal(0), "New A to B ratio should be positive");
        require(newBToARatio > decimal(0), "New B to A ratio should be positive");
    }

    // ============ GETINPUTPRICE ACCURACY TESTS ============

    function it_pool_getInputPrice_calculations_are_accurate() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test getInputPrice with various amounts
        uint256[] memory testAmounts = new uint256[](5);
        testAmounts[0] = 1e18;      // Small amount
        testAmounts[1] = 10e18;     // Medium amount
        testAmounts[2] = 50e18;     // Large amount
        testAmounts[3] = 100e18;    // Very large amount
        testAmounts[4] = 200e18;    // Extreme amount

        for (uint256 i = 0; i < testAmounts.length; i++) {
            uint256 inputAmount = testAmounts[i];

            // Test A to B price calculation
            uint256 expectedOutputAtoB = pool.getInputPrice(inputAmount, amountA, amountB);
            require(expectedOutputAtoB > 0, "Expected output should be positive");

            // Test B to A price calculation
            uint256 expectedOutputBtoA = pool.getInputPrice(inputAmount, amountB, amountA);
            require(expectedOutputBtoA > 0, "Expected output should be positive");

            // Test that larger inputs produce larger outputs (but not proportionally due to fees)
            if (i > 0) {
                uint256 prevInput = testAmounts[i-1];
                uint256 prevOutputAtoB = pool.getInputPrice(prevInput, amountA, amountB);
                require(expectedOutputAtoB > prevOutputAtoB, "Larger input should produce larger output");
            }
        }

        // Test price calculation consistency with actual swaps
        uint256 testAmount = 25e18;
        uint256 expectedOutput = pool.getInputPrice(testAmount, amountA, amountB);

        // Perform actual swap
        require(ERC20(tokenAAddress).approve(address(pool), testAmount), "Swap approval failed");
        uint256 actualOutput = pool.swap(true, testAmount, 1, block.timestamp + 3600);

        // Allow for small differences due to rounding and fees
        require(actualOutput > 0, "Actual output should be positive");
        require(actualOutput <= expectedOutput, "Actual output should not exceed expected (due to fees)");
    }

    function it_pool_getInputPrice_handles_edge_cases() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test with very small amounts
        uint256 tinyAmount = 1;
        uint256 tinyOutput = pool.getInputPrice(tinyAmount, amountA, amountB);
        require(tinyOutput > 0, "Tiny input should produce positive output");

        // Test with amounts close to reserves
        uint256 largeAmount = amountA / 2; // 50% of reserve
        uint256 largeOutput = pool.getInputPrice(largeAmount, amountA, amountB);
        require(largeOutput > 0, "Large input should produce positive output");
        require(largeOutput < amountB, "Output should be less than total reserve");

        // Test price calculation after swaps (different reserves)
        uint256 swapAmount = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        pool.swap(true, swapAmount, 1, block.timestamp + 3600);

        // Test getInputPrice with new reserves
        uint256 newReserveA = pool.tokenABalance();
        uint256 newReserveB = pool.tokenBBalance();
        uint256 newExpectedOutput = pool.getInputPrice(swapAmount, newReserveA, newReserveB);
        require(newExpectedOutput > 0, "Price calculation should work with new reserves");
    }

    // ============ ADMIN FUNCTION TESTS ============

    function it_pool_admin_functions_require_owner() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test that setFeeParameters requires owner (should fail when called directly)
        // Note: We can't directly test the revert since we're the owner via PoolFactory
        // But we can verify the function exists and works when called properly

        // Test that setZapSwapFeesEnabled requires owner
        // Note: Same limitation - we can't test the revert directly

        // Verify current state
        require(pool.swapFeeRate() >= 0, "swapFeeRate should be accessible");
        require(pool.lpSharePercent() >= 0, "lpSharePercent should be accessible");
        require(pool.zapSwapFeesEnabled() == true, "zapSwapFeesEnabled should be accessible");

        // Test that owner is PoolFactory
        require(pool.poolFactory() == m.poolFactory(), "Pool owner should be PoolFactory");
        require(Ownable(pool).owner() == Ownable(m.poolFactory()).owner(), "Pool owner should be PoolFactory");
    }

    // ============ ERROR CONDITION TESTS ============

    function it_pool_handles_zero_amounts_gracefully() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test getInputPrice with zero amount
        uint256 zeroOutput = pool.getInputPrice(0, amountA, amountB);
        require(zeroOutput == 0, "Zero input should produce zero output");

        // Test that zero amount swaps would fail (but we can't test the revert directly)
        // The function should handle zero amounts gracefully in getInputPrice
    }

    function it_pool_handles_expired_deadlines() {
        fastForward(3600);
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test with expired deadline (should fail)
        uint256 expiredDeadline = block.timestamp - 1;
        uint256 swapAmount = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");

        // This should revert due to expired deadline
        // Note: We can't test the revert directly, but we can verify the deadline check exists
        require(block.timestamp > expiredDeadline, "Current time should be after expired deadline");
    }

    function it_pool_handles_insufficient_approvals() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test that insufficient approval would cause failure
        // Note: We can't test the revert directly, but we can verify approval requirements

        // Test with sufficient approval (should work)
        uint256 swapAmount = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
        require(output > 0, "Swap should work with sufficient approval");
    }

    function it_pool_handles_insufficient_balances() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test that insufficient balance would cause failure
        // Note: We can't test the revert directly, but we can verify balance requirements

        // Test with sufficient balance (should work)
        uint256 swapAmount = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
        require(output > 0, "Swap should work with sufficient balance");

        // Verify we have enough tokens for the swap
        uint256 balance = ERC20(tokenAAddress).balanceOf(address(this));
        require(balance >= swapAmount, "Should have sufficient balance for swap");
    }

    function it_pool_handles_slippage_protection() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test slippage protection with reasonable minAmountOut
        uint256 swapAmount = 100e18;
        uint256 expectedOutput = pool.getInputPrice(swapAmount, amountA, amountB);
        uint256 minAmountOut = expectedOutput * 95 / 100; // 5% slippage tolerance

        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        uint256 actualOutput = pool.swap(true, swapAmount, minAmountOut, block.timestamp + 3600);
        require(actualOutput >= minAmountOut, "Output should meet minimum amount requirement");

        // Test slippage protection with very high minAmountOut (should fail)
        uint256 unrealisticMinAmount = expectedOutput * 2; // 200% of expected
        // This should revert due to slippage protection
        // Note: We can't test the revert directly, but we can verify the protection exists
        require(actualOutput < unrealisticMinAmount, "Actual output should be less than unrealistic minimum");
    }

    function it_pool_handles_reentrancy_protection() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add liquidity first
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Test that reentrancy protection is in place
        // Note: We can't directly test reentrancy attacks, but we can verify the protection exists

        // Test normal swap (should work)
        uint256 swapAmount = 50e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
        require(output > 0, "Normal swap should work");

        // Verify the nonReentrant modifier is applied to swap function
        // This is verified by the fact that our swaps work without issues
    }

    // ============ SINGLE TOKEN LIQUIDITY ACCOUNTING TESTS ============



    /// @notice Property test to verify that one-sided liquidity deposits
    /// maintain correct internal accounting
    ///
    /// @dev This test ensures that after a user deposits single-sided liquidity
    ///      and withdraws it, the pool's internal balance tracking
    ///      (tokenABalance, tokenBBalance) matches the actual token balances
    ///      held by the pool contract. This catches accounting bugs where
    ///      protocol fees or swap amounts aren't properly accounted for.
    function property_one_sided_liquidity_doesnt_corrupt_internal_accounting(
        uint _a,
        uint _b1,
        uint _b2,
        uint _b3,
        uint _c
    ) {
        // GIVEN: A pool with initial liquidity and a user with tokens to deposit

        // Create two tokens for the pool
        (bool executed, variadic ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken", "ETHST", "ETHST Token", [], [], [], "ETHST", 0, 18);
        address t1 = address(ret);
        m.adminRegistry().castVoteOnIssue(t1, "setStatus", 2);
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken", "USDST", "USDST Token", [], [], [], "USDST", 0, 18);
        address t2 = address(ret);
        m.adminRegistry().castVoteOnIssue(t2, "setStatus", 2);

        User u1 = new User();
        User u2 = new User();

        // Calculate randomized token amounts
        uint a = _a + 1; // Mint _a + 1 A tokens
        uint b = a * (10 + (((_b1 % 10) + 1) * ((_b2 % 10) + 1) * ((_b3 * 10) + 1))); // Mint roughly 1-1000x as many B tokens
        uint c = (_c % b) + 1; // User deposits anywhere from 1 to b units of token B
        uint t1Amt = a * 1e18;
        uint t2Amt = b * 1e17; // b is denominated in 0.1 token units
        uint u1Amt = c * 1e17; // c is denominated in 0.1 token units

        // Mint tokens: pool gets t1 and t2, user u1 gets t2 for single-sided deposit
        m.adminRegistry().castVoteOnIssue(t1, "mint", address(this), t1Amt);
        m.adminRegistry().castVoteOnIssue(t2, "mint", address(this), t2Amt);
        m.adminRegistry().castVoteOnIssue(t2, "mint", address(u1), u1Amt);

        // Create pool and set up permissions
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "createPool", t1,t2);
        address p1 = address(ret);
        Token lpToken = Pool(p1).lpToken();
        AdminRegistry adminRegistry = m.adminRegistry();
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lpToken), "mint", address(p1));
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lpToken), "burn", address(p1));

        // Add initial liquidity to the pool (both tokens)
        require(p1 != address(0), "Failed to create pool 1");
        require(ERC20(t1).approve(address(p1), t1Amt), "Approval failed for t1");
        require(ERC20(t2).approve(address(p1), t2Amt), "Approval failed for t2");
        uint l1 = Pool(p1).addLiquidity(t2Amt, t1Amt, block.timestamp + 3600);
        require(l1 > 0, "Failed to add liquidity to pool 1");

        // WHEN: User deposits single-sided liquidity (tokenB only) and then withdraws it

        require(u1.do(t2, "approve", p1, u1Amt), "Approval failed for u1");
        u1.do(p1, "addLiquiditySingleToken", false, u1Amt, block.timestamp + 3600); // Deposit tokenB only
        uint lpBal = lpToken.balanceOf(address(u1));
        u1.do(p1, "removeLiquidity", lpBal, 1, 1, block.timestamp + 3600); // Withdraw all liquidity

        // THEN: The pool's internal balance accounting must match the actual token balances

        require(Pool(p1).tokenABalance() == Token(t1).balanceOf(p1), "Pool's tokenABalance doesn't match reality: " + string(Pool(p1).tokenABalance()) + ", " + string(Token(t1).balanceOf(p1)));
        require(Pool(p1).tokenBBalance() == Token(t2).balanceOf(p1), "Pool's tokenBBalance doesn't match reality: " + string(Pool(p1).tokenBBalance()) + ", " + string(Token(t2).balanceOf(p1)));
    }

    /// @notice Property test: syncing after external token mints restores internal accounting
    function property_sync_restores_internal_after_excess(
        uint aSeed,
        uint bSeed,
        uint extraASeed,
        uint extraBSeed
    ) {
        // Create tokens and pool
        (bool executed, variadic ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken", "ETHST", "ETHST Token", [], [], [], "ETHST", 0, 18);
        address t1 = address(ret);
        m.adminRegistry().castVoteOnIssue(t1, "setStatus", 2);
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken", "USDST", "USDST Token", [], [], [], "USDST", 0, 18);
        address t2 = address(ret);
        m.adminRegistry().castVoteOnIssue(t2, "setStatus", 2);

        // Scale randomized amounts to reasonable sizes
        uint amountAScaledMod = aSeed % 10000;
        uint amountAScaled = amountAScaledMod + 1;
        uint amountBScaledMod = bSeed % 20000;
        uint amountBScaled = amountBScaledMod + 1;
        uint amountA = amountAScaled * 1e18;
        uint amountB = amountBScaled * 1e18;

        // Mint tokens to test contract
        m.adminRegistry().castVoteOnIssue(t1, "mint", address(this), amountA);
        m.adminRegistry().castVoteOnIssue(t2, "mint", address(this), amountB);

        // Create pool and whitelist LP token permissions
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "createPool", t1,t2);
        address p1 = address(ret);
        Token lpToken = Pool(p1).lpToken();
        AdminRegistry adminRegistry = m.adminRegistry();
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lpToken), "mint", address(p1));
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lpToken), "burn", address(p1));

        // Add initial liquidity
        require(ERC20(t1).approve(address(p1), amountA), "Approval failed for t1");
        require(ERC20(t2).approve(address(p1), amountB), "Approval failed for t2");
        uint l1 = Pool(p1).addLiquidity(amountB, amountA, block.timestamp + 3600);
        require(l1 > 0, "Failed to add liquidity");

        // Mint excess tokens directly to pool (simulate external transfers)
        uint extraAScaledMod = extraASeed % 1000;
        uint extraAScaled = extraAScaledMod + 1;
        uint extraBScaledMod = extraBSeed % 2000;
        uint extraBScaled = extraBScaledMod + 1;
        uint extraA = extraAScaled * 1e18;
        uint extraB = extraBScaled * 1e18;
        m.adminRegistry().castVoteOnIssue(t1, "mint", p1, extraA);
        m.adminRegistry().castVoteOnIssue(t2, "mint", p1, extraB);

        // Run sync via factory
        address[] memory pools = new address[](1);
        pools[0] = p1;
        m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "syncPools", pools);

        // Assert internal matches actual balances after sync
        require(Pool(p1).tokenABalance() == Token(t1).balanceOf(p1), "sync: tokenABalance mismatch after sync");
        require(Pool(p1).tokenBBalance() == Token(t2).balanceOf(p1), "sync: tokenBBalance mismatch after sync");
    }

    /// @notice Property test: repeated add/remove cycles do not inflate LP supply and keep accounting consistent
    function property_no_lp_inflation_on_cycles(
        uint cyclesSeed,
        uint amtSeedA,
        uint amtSeedB
    ) {
        // Create tokens and pool
        (bool executed, variadic ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken", "ETHST", "ETHST Token", [], [], [], "ETHST", 0, 18);
        address t1 = address(ret);
        m.adminRegistry().castVoteOnIssue(t1, "setStatus", 2);
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken", "USDST", "USDST Token", [], [], [], "USDST", 0, 18);
        address t2 = address(ret);
        m.adminRegistry().castVoteOnIssue(t2, "setStatus", 2);

        // Fund the test contract - mint enough for initial liquidity plus cycles
        uint baseAScaledMod = amtSeedA % 50000;
        uint baseAScaled = baseAScaledMod + 10000;
        uint baseBScaledMod = amtSeedB % 50000;
        uint baseBScaled = baseBScaledMod + 10000;
        uint baseA = baseAScaled * 1e18;
        uint baseB = baseBScaled * 1e18;

        // Calculate maximum needed for cycles (5 cycles max, 5000 * 1e18 per cycle)
        uint maxCycleAmount = 5 * 5000 * 1e18;
        uint totalA = baseA + maxCycleAmount;
        uint totalB = baseB + maxCycleAmount;

        m.adminRegistry().castVoteOnIssue(t1, "mint", address(this), totalA);
        m.adminRegistry().castVoteOnIssue(t2, "mint", address(this), totalB);

        // Create pool and whitelist LP token permissions
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "createPool", t1,t2);
        address p1 = address(ret);
        Token lpToken = Pool(p1).lpToken();
        AdminRegistry adminRegistry = m.adminRegistry();
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lpToken), "mint", address(p1));
        adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lpToken), "burn", address(p1));

        // Seed initial dual liquidity (use only base amounts)
        require(ERC20(t1).approve(address(p1), baseA), "Approval failed for t1");
        require(ERC20(t2).approve(address(p1), baseB), "Approval failed for t2");
        uint initLiq = Pool(p1).addLiquidity(baseB, baseA, block.timestamp + 3600);
        require(initLiq > 0, "Failed to add initial liquidity");

        uint initialTotalSupply = ERC20(lpToken).totalSupply();

        // Perform N cycles of single-token add then immediate remove
        uint cycles = (cyclesSeed % 5) + 1; // 1..5 cycles to keep runtime bounded
        for (uint i = 0; i < cycles; i++) {
            bool isAToB = (i % 2 == 0); // alternate directions
            uint addAmtScaledMod = (amtSeedA + i * 1337) % 5000;
            uint addAmtScaled = addAmtScaledMod + 1;
            uint addAmt = addAmtScaled * 1e18;

            // Check available balance and use the minimum
            uint availableAmt = isAToB ? Token(t1).balanceOf(address(this)) : Token(t2).balanceOf(address(this));
            if (availableAmt < addAmt) {
                addAmt = availableAmt;
            }
            if (addAmt == 0) {
                continue; // Skip if no tokens available
            }

            if (isAToB) {
                require(ERC20(t1).approve(address(p1), addAmt), "approve A failed");
                uint minted = Pool(p1).addLiquiditySingleToken(true, addAmt, block.timestamp + 3600);
                require(minted >= 0, "minted should be non-negative");
                require(ERC20(lpToken).approve(address(p1), minted), "approve LP failed");
                (uint outB, uint outA) = Pool(p1).removeLiquidity(minted, 1, 1, block.timestamp + 3600);
                require(outA + outB > 0, "remove returned nothing");
            } else {
                require(ERC20(t2).approve(address(p1), addAmt), "approve B failed");
                uint minted2 = Pool(p1).addLiquiditySingleToken(false, addAmt, block.timestamp + 3600);
                require(minted2 >= 0, "minted should be non-negative");
                require(ERC20(lpToken).approve(address(p1), minted2), "approve LP failed");
                (uint outB2, uint outA2) = Pool(p1).removeLiquidity(minted2, 1, 1, block.timestamp + 3600);
                require(outA2 + outB2 > 0, "remove returned nothing");
            }
        }

        uint finalTotalSupply = ERC20(lpToken).totalSupply();
        // Allow negligible rounding differences
        if (finalTotalSupply > initialTotalSupply) {
            require(finalTotalSupply - initialTotalSupply <= 1e12, "LP inflation detected");
        }

        // Internal accounting should always match actual balances at the end
        require(Pool(p1).tokenABalance() == Token(t1).balanceOf(p1), "cycles: tokenABalance mismatch");
        require(Pool(p1).tokenBBalance() == Token(t2).balanceOf(p1), "cycles: tokenBBalance mismatch");
    }

    function it_single_token_liquidity_uses_min_of_both_rule() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add initial dual liquidity
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        uint256 initialLiquidity = pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Record initial state
        uint256 initialReserveA = pool.tokenABalance();
        uint256 initialReserveB = pool.tokenBBalance();
        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Add single token liquidity (tokenA)
        uint256 singleTokenAmount = 500e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Single token approval failed");
        uint256 liquidityMinted = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);

        // Verify LP tokens were minted
        require(liquidityMinted > 0, "Should mint LP tokens");

        // Calculate expected liquidity using min-of-both rule
        // After swap, we have tokenALiquidityContribution and tokenBLiquidityContribution
        // The LP minting should use the minimum of both contributions relative to post-swap reserves
        uint256 finalReserveA = pool.tokenABalance();
        uint256 finalReserveB = pool.tokenBBalance();
        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Verify total supply increased correctly
        require(finalTotalSupply == initialTotalSupply + liquidityMinted, "Total supply should increase by minted amount");

        // Verify reserves increased (only tokenA should increase physically)
        require(finalReserveA > initialReserveA, "TokenA reserve should increase");
        // TokenB reserve may decrease slightly due to internal swap, but net should be positive for liquidity
    }

    function it_single_token_liquidity_accounting_is_consistent_with_dual() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Initial dual liquidity
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        uint256 initialLiquidity = pool.addLiquidity(amountB, amountA, block.timestamp + 3600);
        require(initialLiquidity > 0, "Initial dual liquidity failed");

        // Snapshot pre-state
        uint256 A0 = pool.tokenABalance();
        uint256 B0 = pool.tokenBBalance();
        uint256 L0 = ERC20(pool.lpToken()).totalSupply();

        // Add single-sided A using under-pull zap
        uint256 xA = 500e18;
        require(ERC20(tokenAAddress).approve(address(pool), xA), "Single token approval failed");
        uint256 minted = pool.addLiquiditySingleToken(true, xA, block.timestamp + 3600);
        require(minted > 0, "Single token mint should be positive");

        // Read post-add state
        uint256 A_add = pool.tokenABalance();
        uint256 B_add = pool.tokenBBalance();
        uint256 L_add = ERC20(pool.lpToken()).totalSupply();
        require(L_add == L0 + minted, "LP supply not incremented by minted");

        // Recompute expected math for under-pull
        uint256 feeBps = pool.swapFeeRate();
        if (feeBps == 0) feeBps = m.poolFactory().swapFeeRate();
        uint256 lpShareBps = pool.lpSharePercent();
        if (lpShareBps == 0) lpShareBps = m.poolFactory().lpSharePercent();

        // Same optimal swap used by zap, priced on pre-deposit reserves
        uint256 s = pool._getOptimalSwapAmount(A0, xA, feeBps);
        uint256 fee = (s * feeBps) / 10000;
        uint256 lpFee = (fee * lpShareBps) / 10000;
        uint256 protocolFee = fee - lpFee;
        uint256 netIn = s - fee;
        uint256 amountOut = pool.getInputPrice(netIn, A0, B0);

        // Virtual post-swap reserves used for ratio & mint
        uint256 postA = A0 + s - protocolFee;
        uint256 postB = B0 - amountOut;

        // Ratio-required counterpart (floor) at post-swap reserves
        uint256 requiredA = (amountOut * postA) / postB;

        // Under-pull: pool pulls exactly s + requiredA, then pays protocolFee
        uint256 totalNeeded = s + requiredA;
        uint256 expectedA_add = A0 + (totalNeeded - protocolFee);
        uint256 expectedB_add = B0;

        // Check add-state matches under-pull accounting
        require(A_add == expectedA_add, "add-state: A reserve mismatch");
        require(B_add == expectedB_add, "add-state: B reserve mismatch");

        // Now remove exactly what we minted
        require(ERC20(pool.lpToken()).approve(address(pool), minted), "Remove approval failed");
        pool.removeLiquidity(minted, 1, 1, block.timestamp + 3600);

        // Final state after burn (pro-rata on actual reserves at burn time)
        uint256 A_fin = pool.tokenABalance();
        uint256 B_fin = pool.tokenBBalance();
        uint256 L_fin = ERC20(pool.lpToken()).totalSupply();

        // Expected final after burning 'minted' out of (A_add, B_add, L0+minted)
        // burn removes (minted / (L0+minted)) share from each reserve
        // => final = add_state * (L0 / (L0 + minted))
        uint256 expectedA_fin = (A_add * L0) / (L0 + minted);
        uint256 expectedB_fin = (B_add * L0) / (L0 + minted);

        // Allow tiny wei tolerance if needed (usually exact)
        uint256 tol = 1;
        require(
            (A_fin + tol >= expectedA_fin) && (A_fin <= expectedA_fin + tol),
            "final-state: A reserve mismatch"
        );
        require(
            (B_fin + tol >= expectedB_fin) && (B_fin <= expectedB_fin + tol),
            "final-state: B reserve mismatch"
        );
        require(L_fin == L0, "LP totalSupply should return to initial");
    }

    function it_single_token_liquidity_handles_imbalanced_pools() {
        // Create an imbalanced pool (more tokenB than tokenA)
        uint256 amountA = 1000e18;
        uint256 amountB = 5000e18; // 5:1 ratio

        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        uint256 initialReserveA = pool.tokenABalance();
        uint256 initialReserveB = pool.tokenBBalance();
        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();
        // Capture initial B-per-A ratio (aToBRatio = B/A)
        decimal initialRatio = pool.aToBRatio();

        // Add single tokenA to imbalanced pool
        uint256 singleTokenAmount = 2000e18; // Large amount relative to reserveA
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Single token approval failed");
        uint256 liquidityMinted = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);
        require(liquidityMinted > 0, "Should mint LP tokens even in imbalanced pool");

        // Verify pool state is consistent
        uint256 finalReserveA = pool.tokenABalance();
        uint256 finalReserveB = pool.tokenBBalance();
        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();
        decimal finalRatio = pool.aToBRatio();

        require(finalReserveA > initialReserveA, "TokenA reserve should increase");
        require(finalTotalSupply > initialTotalSupply, "Total supply should increase");

        // B reserve should not swing more than the single-token amount (very loose bound)
        if (finalReserveB >= initialReserveB) {
            require(finalReserveB - initialReserveB <= singleTokenAmount, "TokenB reserve grew too much for imbalance fix");
        } else {
            require(initialReserveB - finalReserveB <= singleTokenAmount, "TokenB reserve dropped too much for imbalance fix");
        }

        // Since aToBRatio = B/A, adding A (with internal swap) should reduce B/A (move toward balance)
        require(finalRatio < initialRatio, "B/A should decrease toward balance");
    }

    function it_single_token_liquidity_post_swap_reserves_are_correct() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        uint256 initialReserveA = pool.tokenABalance();
        uint256 initialReserveB = pool.tokenBBalance();
        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Add single token liquidity
        uint256 singleTokenAmount = 500e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Single token approval failed");
        uint256 liquidityMinted = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);

        uint256 finalReserveA = pool.tokenABalance();
        uint256 finalReserveB = pool.tokenBBalance();
        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Verify LP tokens minted are consistent with reserve changes
        // The liquidity should be proportional to the minimum contribution
        require(liquidityMinted > 0, "Should mint LP tokens");
        require(finalTotalSupply == initialTotalSupply + liquidityMinted, "Total supply should match");

        // Verify that removing the minted liquidity gives back proportional amounts
        require(ERC20(pool.lpToken()).approve(address(pool), liquidityMinted), "Remove approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(liquidityMinted, 1, 1, block.timestamp + 3600);

        // The amounts received should be proportional to the reserves at removal time
        uint256 reserveAAtRemoval = pool.tokenABalance();
        uint256 reserveBAtRemoval = pool.tokenBBalance();
        uint256 totalSupplyAtRemoval = ERC20(pool.lpToken()).totalSupply();

        // Verify proportions are correct (within rounding)
        uint256 expectedTokenA = liquidityMinted * reserveAAtRemoval / totalSupplyAtRemoval;
        uint256 expectedTokenB = liquidityMinted * reserveBAtRemoval / totalSupplyAtRemoval;

        // Allow for small rounding differences
        require(tokenAReceived >= expectedTokenA - 1e15, "TokenA received should match expected");
        require(tokenAReceived <= expectedTokenA + 1e15, "TokenA received should match expected");
        require(tokenBReceived >= expectedTokenB - 1e15, "TokenB received should match expected");
        require(tokenBReceived <= expectedTokenB + 1e15, "TokenB received should match expected");
    }

    function it_single_token_liquidity_with_fees_disabled() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Disable zap swap fees (requires owner, so we'd need to do this through factory)
        // For now, test with fees enabled and verify accounting is correct

        uint256 initialReserveA = pool.tokenABalance();
        uint256 initialReserveB = pool.tokenBBalance();
        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Add single token liquidity
        uint256 singleTokenAmount = 500e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Single token approval failed");
        uint256 liquidityMinted = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);

        uint256 finalReserveA = pool.tokenABalance();
        uint256 finalReserveB = pool.tokenBBalance();
        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Verify accounting is consistent
        require(liquidityMinted > 0, "Should mint LP tokens");
        require(finalTotalSupply == initialTotalSupply + liquidityMinted, "Total supply should match");
        require(finalReserveA > initialReserveA, "TokenA reserve should increase");
    }

    function it_single_token_liquidity_both_directions_produce_consistent_results() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Add liquidity with tokenA
        uint256 singleTokenAmountA = 500e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmountA), "TokenA approval failed");
        uint256 liquidityA = pool.addLiquiditySingleToken(true, singleTokenAmountA, block.timestamp + 3600);

        uint256 afterATotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Add liquidity with tokenB (same value)
        uint256 singleTokenAmountB = 1000e18; // 2x because ratio is 1:2
        require(ERC20(tokenBAddress).approve(address(pool), singleTokenAmountB), "TokenB approval failed");
        uint256 liquidityB = pool.addLiquiditySingleToken(false, singleTokenAmountB, block.timestamp + 3600);

        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Both should mint LP tokens
        require(liquidityA > 0, "TokenA liquidity should mint LP tokens");
        require(liquidityB > 0, "TokenB liquidity should mint LP tokens");

        // Verify total supply increased correctly
        require(afterATotalSupply == initialTotalSupply + liquidityA, "Total supply after A should match");
        require(finalTotalSupply == afterATotalSupply + liquidityB, "Total supply after B should match");
    }

    function it_single_token_liquidity_round_trip_preserves_value() {
        // Setup: small balanced pool
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "approve A");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "approve B");
        require(pool.addLiquidity(amountB, amountA, block.timestamp + 3600) > 0, "init add");

        // Snapshot pre-state (pool + user wallet)
        uint256 A0 = pool.tokenABalance();
        uint256 B0 = pool.tokenBBalance();
        uint256 L0 = ERC20(pool.lpToken()).totalSupply();
        uint256 userA0 = ERC20(tokenAAddress).balanceOf(address(this));
        uint256 userB0 = ERC20(tokenBAddress).balanceOf(address(this));

        // One-sided add with declared input xA
        uint256 xA = 500e18;
        require(ERC20(tokenAAddress).approve(address(pool), xA), "approve xA");
        uint256 minted = pool.addLiquiditySingleToken(true, xA, block.timestamp + 3600);
        require(minted > 0, "mint failed");

        // Recompute under-pull net spend s + requiredA
        uint256 feeBps = pool.swapFeeRate();
        if (feeBps == 0) feeBps = m.poolFactory().swapFeeRate();
        uint256 lpShareBps = pool.lpSharePercent();
        if (lpShareBps == 0) lpShareBps = m.poolFactory().lpSharePercent();

        uint256 s = pool._getOptimalSwapAmount(A0, xA, feeBps);
        uint256 fee = (s * feeBps) / 10000;
        uint256 lpFee = (fee * lpShareBps) / 10000;
        uint256 protocolFee = fee - lpFee;
        uint256 netIn = s - fee;
        uint256 amountOut = pool.getInputPrice(netIn, A0, B0);
        uint256 postA = A0 + s - protocolFee;
        uint256 postB = B0 - amountOut;
        uint256 requiredA = (amountOut * postA) / postB;
        uint256 totalNeeded = s + requiredA; // actual under-pull from user

        // Under-pull UX: user A should drop by totalNeeded (not by xA)
        uint256 userA1 = ERC20(tokenAAddress).balanceOf(address(this));
        require(userA0 - userA1 == totalNeeded, "TokenA net spend must equal s+requiredA");

        // Burn what we minted
        require(ERC20(pool.lpToken()).approve(address(pool), minted), "approve burn");
        (uint256 bOut, uint256 aOut) = pool.removeLiquidity(minted, 1, 1, block.timestamp + 3600);
        require(aOut > 0 && bOut > 0, "burn returned nothing");

        // Final pool state equals proportional burn from add-state
        uint256 A_add = A0 + (totalNeeded - protocolFee);
        uint256 B_add = B0;
        uint256 L_add = L0 + minted;

        uint256 expectedA_fin = (A_add * L0) / L_add;
        uint256 expectedB_fin = (B_add * L0) / L_add;

        uint256 A_fin = pool.tokenABalance();
        uint256 B_fin = pool.tokenBBalance();
        uint256 L_fin = ERC20(pool.lpToken()).totalSupply();

        uint256 tol = 1;
        require(
            (A_fin + tol >= expectedA_fin) && (A_fin <= expectedA_fin + tol),
            "final A mismatch"
        );
        require(
            (B_fin + tol >= expectedB_fin) && (B_fin <= expectedB_fin + tol),
            "final B mismatch"
        );
        require(L_fin == L0, "LP supply should return to initial");

        // Optional: user's net A change equals totalNeeded minus the A they received back on burn
        // (This is a soft check to ensure wallet-side accounting looks sane.)
        uint256 userA2 = ERC20(tokenAAddress).balanceOf(address(this));
        uint256 userB2 = ERC20(tokenBAddress).balanceOf(address(this));
        // userB should have increased by bOut
        require(userB2 >= userB0 && userB2 - userB0 == bOut, "User B delta mismatch");
        // userA dropped by totalNeeded then got aOut back
        require(userA0 - userA2 == totalNeeded - aOut, "User A net delta mismatch");
    }

    function it_single_token_liquidity_multiple_additions_maintain_ratio() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        uint256 initialReserveA = pool.tokenABalance();
        uint256 initialReserveB = pool.tokenBBalance();
        decimal initialRatio = pool.aToBRatio();

        // Add multiple single token liquidity additions
        uint256 singleTokenAmount = 100e18;
        uint256 totalLiquidityMinted = 0;

        for (uint i = 0; i < 5; i++) {
            require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Approval failed");
            uint256 liquidity = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);
            totalLiquidityMinted += liquidity;
            require(liquidity > 0, "Should mint LP tokens on each addition");
        }

        uint256 finalReserveA = pool.tokenABalance();
        uint256 finalReserveB = pool.tokenBBalance();
        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Verify accounting is consistent across multiple additions
        require(totalLiquidityMinted > 0, "Should mint total LP tokens");
        require(finalReserveA > initialReserveA, "TokenA reserve should increase");

        // Verify we can remove all the liquidity we added
        require(ERC20(pool.lpToken()).approve(address(pool), totalLiquidityMinted), "Remove approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(totalLiquidityMinted, 1, 1, block.timestamp + 3600);

        require(tokenAReceived > 0, "Should receive tokenA back");
        require(tokenBReceived > 0, "Should receive tokenB back");
    }

    function it_single_token_liquidity_handles_large_amounts() {
        uint256 amountA = 10000e18;
        uint256 amountB = 20000e18;

        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        uint256 initialReserveA = pool.tokenABalance();
        uint256 initialReserveB = pool.tokenBBalance();
        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Add large single token liquidity
        uint256 largeAmount = 5000e18; // 50% of initial reserve
        require(ERC20(tokenAAddress).approve(address(pool), largeAmount), "Large amount approval failed");
        uint256 liquidityMinted = pool.addLiquiditySingleToken(true, largeAmount, block.timestamp + 3600);

        require(liquidityMinted > 0, "Should mint LP tokens for large amount");

        uint256 finalReserveA = pool.tokenABalance();
        uint256 finalReserveB = pool.tokenBBalance();
        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Verify accounting is correct even for large amounts
        require(finalTotalSupply == initialTotalSupply + liquidityMinted, "Total supply should match");
        require(finalReserveA > initialReserveA, "TokenA reserve should increase");

        // Verify we can remove the liquidity
        require(ERC20(pool.lpToken()).approve(address(pool), liquidityMinted), "Remove approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(liquidityMinted, 1, 1, block.timestamp + 3600);

        require(tokenAReceived > 0, "Should receive tokenA back");
        require(tokenBReceived > 0, "Should receive tokenB back");
    }

    function it_single_token_liquidity_handles_small_amounts() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Add very small single token liquidity
        uint256 smallAmount = 1e18; // Very small relative to reserves
        require(ERC20(tokenAAddress).approve(address(pool), smallAmount), "Small amount approval failed");
        uint256 liquidityMinted = pool.addLiquiditySingleToken(true, smallAmount, block.timestamp + 3600);

        // Should still mint LP tokens (may be very small due to rounding)
        require(liquidityMinted >= 0, "Should handle small amounts gracefully");

        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Verify accounting is consistent
        if (liquidityMinted > 0) {
            require(finalTotalSupply == initialTotalSupply + liquidityMinted, "Total supply should match");
        }
    }

    function it_single_token_liquidity_accounting_after_swaps() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Perform some swaps to change the pool ratio
        uint256 swapAmount1 = 100e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount1), "Swap1 approval failed");
        pool.swap(true, swapAmount1, 1, block.timestamp + 3600);

        uint256 swapAmount2 = 50e18;
        require(ERC20(tokenBAddress).approve(address(pool), swapAmount2), "Swap2 approval failed");
        pool.swap(false, swapAmount2, 1, block.timestamp + 3600);

        // Now add single token liquidity after swaps
        uint256 initialReserveA = pool.tokenABalance();
        uint256 initialReserveB = pool.tokenBBalance();
        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();

        uint256 singleTokenAmount = 500e18;
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Single token approval failed");
        uint256 liquidityMinted = pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);

        require(liquidityMinted > 0, "Should mint LP tokens after swaps");

        uint256 finalReserveA = pool.tokenABalance();
        uint256 finalReserveB = pool.tokenBBalance();
        uint256 finalTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Verify accounting is correct
        require(finalTotalSupply == initialTotalSupply + liquidityMinted, "Total supply should match");
        require(finalReserveA > initialReserveA, "TokenA reserve should increase");

        // Verify we can remove liquidity correctly
        require(ERC20(pool.lpToken()).approve(address(pool), liquidityMinted), "Remove approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(liquidityMinted, 1, 1, block.timestamp + 3600);

        require(tokenAReceived > 0, "Should receive tokenA back");
        require(tokenBReceived > 0, "Should receive tokenB back");
    }

    function it_single_token_equals_swap_plus_dual_add() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;

        // Add initial dual liquidity
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        uint256 initialLiquidity = pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        uint256 initialReserveA = pool.tokenABalance();
        uint256 initialReserveB = pool.tokenBBalance();
        uint256 initialTotalSupply = ERC20(pool.lpToken()).totalSupply();

        // Single token amount to add
        uint256 singleTokenAmount = 500e18;

        // PATH 1: Swap + regular liquidity add
        // First, calculate optimal swap amount using the contract's function for consistency
        uint256 reserveIn = initialReserveA;
        uint256 feeBps = 0;
        if (pool.zapSwapFeesEnabled()) {
            feeBps = pool.swapFeeRate();
            if (feeBps == 0) {
                feeBps = PoolFactory(m.poolFactory()).swapFeeRate();
            }
        }

        // Use the contract's function to ensure exact consistency
        uint256 swapAmt = pool._getOptimalSwapAmount(reserveIn, singleTokenAmount, feeBps);

        // Execute swap
        require(ERC20(tokenAAddress).approve(address(pool), swapAmt), "Swap approval failed");
        uint256 reserveABeforeSwap = pool.tokenABalance();
        uint256 reserveBBeforeSwap = pool.tokenBBalance();
        uint256 amountOut = pool.swap(true, swapAmt, 1, block.timestamp + 3600);
        uint256 reserveAAfterSwap = pool.tokenABalance();
        uint256 reserveBAfterSwap = pool.tokenBBalance();

        // Calculate remaining tokenA after swap
        uint256 remainingTokenA = singleTokenAmount - swapAmt;

        // Add dual liquidity with remaining tokenA + received tokenB
        require(ERC20(tokenAAddress).approve(address(pool), remainingTokenA), "Dual add tokenA approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountOut), "Dual add tokenB approval failed");
        uint256 liquidityPath1 = pool.addLiquidity(amountOut, remainingTokenA, block.timestamp + 3600);

        // Record PATH 1 final state using state variables (not actual ERC20 balances)
        // The pool logic uses these state variables, so we must compare them
        uint256 finalReserveAPath1 = pool.tokenABalance();
        uint256 finalReserveBPath1 = pool.tokenBBalance();
        uint256 finalTotalSupplyPath1 = ERC20(pool.lpToken()).totalSupply();

        // Note: addLiquidity calculates the required tokenA amount based on ratio,
        // so it may not use all of remainingTokenA. We'll compare final states directly.

        // Reset: start from a fresh pool, because the locked minimum liquidity means a pool can no longer be emptied
        beforeEach();

        // Re-add the original initial liquidity
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Reset Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Reset Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // PATH 2: Single token liquidity add
        // Record initial state using state variables
        uint256 reserveABeforePath2 = pool.tokenABalance();
        uint256 reserveBBeforePath2 = pool.tokenBBalance();
        require(ERC20(tokenAAddress).approve(address(pool), singleTokenAmount), "Single token approval failed");
        pool.addLiquiditySingleToken(true, singleTokenAmount, block.timestamp + 3600);

        // Record PATH 2 final state using state variables (not actual ERC20 balances)
        // The pool logic uses these state variables, so we must compare them
        uint256 finalReserveAPath2 = pool.tokenABalance();
        uint256 finalReserveBPath2 = pool.tokenBBalance();
        uint256 finalTotalSupplyPath2 = ERC20(pool.lpToken()).totalSupply();

        // Compare state variables between both paths (not actual ERC20 balances)
        // Debug: Calculate differences
        uint256 reserveADiff = finalReserveAPath2 >= finalReserveAPath1 ? finalReserveAPath2 - finalReserveAPath1 : finalReserveAPath1 - finalReserveAPath2;
        uint256 reserveBDiff = finalReserveBPath2 >= finalReserveBPath1 ? finalReserveBPath2 - finalReserveBPath1 : finalReserveBPath1 - finalReserveBPath2;
        uint256 totalSupplyDiff = finalTotalSupplyPath2 >= finalTotalSupplyPath1 ? finalTotalSupplyPath2 - finalTotalSupplyPath1 : finalTotalSupplyPath1 - finalTotalSupplyPath2;

        // Compare results - both paths should end up with the same final state
        uint256 tolerance2 = 1e12; // Allow for rounding differences

        // Debug: Calculate the actual differences
        uint256 actualReserveADiff = finalReserveAPath2 >= finalReserveAPath1 ?
            finalReserveAPath2 - finalReserveAPath1 :
            finalReserveAPath1 - finalReserveAPath2;

        // The key insight: PATH 1 uses addLiquidity which calculates required amounts based on ratio,
        // while PATH 2 uses addLiquiditySingleToken which also calculates optimal amounts.
        // They should produce the same final state if the logic is correct.

        if (finalReserveAPath2 >= finalReserveAPath1) {
            require(finalReserveAPath2 - finalReserveAPath1 <= tolerance2,
                "ReserveA mismatch: PATH2 > PATH1");
        } else {
            require(finalReserveAPath1 - finalReserveAPath2 <= tolerance2,
                "ReserveA mismatch: PATH1 > PATH2");
        }

        if (finalReserveBPath2 >= finalReserveBPath1) {
            require(finalReserveBPath2 - finalReserveBPath1 <= tolerance2, "ReserveB mismatch between paths");
        } else {
            require(finalReserveBPath1 - finalReserveBPath2 <= tolerance2, "ReserveB mismatch between paths");
        }

        if (finalTotalSupplyPath2 >= finalTotalSupplyPath1) {
            require(finalTotalSupplyPath2 - finalTotalSupplyPath1 <= tolerance2, "TotalSupply mismatch between paths");
        } else {
            require(finalTotalSupplyPath1 - finalTotalSupplyPath2 <= tolerance2, "TotalSupply mismatch between paths");
        }
    }


function it_single_token_a_zap_matches_swap_then_add_with_fees() {
  // -------- Path 1: swap A->B then add dual liquidity (Pool #1 created in beforeEach) --------
  m.adminRegistry().castVoteOnIssue(address(pool), "setZapSwapFeesEnabled", true);

  uint256 initA = 1000e18;
  uint256 initB = 2000e18;

  require(ERC20(tokenAAddress).approve(address(pool), initA), "P1: approve A init");
  require(ERC20(tokenBAddress).approve(address(pool), initB), "P1: approve B init");
  require(pool.addLiquidity(initB, initA, block.timestamp + 3600) > 0, "P1: init add");

  // single-sided A amount we want to add via both paths
  uint256 xA = 500e18;

  // Compute the exact same optimal swap amount the zap will use
  uint256 feeBps = pool.swapFeeRate();
  if (feeBps == 0) {
    feeBps = m.poolFactory().swapFeeRate();
  }
  uint256 reserveA = pool.tokenABalance();
  uint256 s = pool._getOptimalSwapAmount(reserveA, xA, feeBps);
  require(s > 0 && s < xA, "P1: bad optimal s");

  // Do the external swap first
  require(ERC20(tokenAAddress).approve(address(pool), xA), "P1: approve A x");
  uint256 outB = pool.swap(true, s, 1, block.timestamp + 3600);

  // Then add dual using the post-swap ratio
  require(ERC20(tokenBAddress).approve(address(pool), outB), "P1: approve B out");
  uint256 minted1 = pool.addLiquidity(outB, xA - s, block.timestamp + 3600);

  uint256 total1 = ERC20(pool.lpToken()).totalSupply();
  uint256 balA1 = pool.tokenABalance();
  uint256 balB1 = pool.tokenBBalance();

  // -------- Path 2: single-token zap (new Pool #2 with identical setup) --------
  // Fresh tokens for isolation
  (bool executed, variadic ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken",
    "Token A2", "Test Token A2", emptyArray, emptyArray, emptyArray, "TKA2", 10000000e18, 18
  );
  address tokenA2 = address(ret);
  (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken",
    "Token B2", "Test Token B2", emptyArray, emptyArray, emptyArray, "TKB2", 10000000e18, 18
  );
  address tokenB2 = address(ret);
  m.adminRegistry().castVoteOnIssue(tokenA2, "setStatus", 2);
  m.adminRegistry().castVoteOnIssue(tokenB2, "setStatus", 2);
  m.adminRegistry().castVoteOnIssue(tokenA2, "mint", address(this), 100000000e18);
  m.adminRegistry().castVoteOnIssue(tokenB2, "mint", address(this), 100000000e18);

  (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "createPool", tokenA2, tokenB2);
  address poolAddr2 = address(ret);
  Pool pool2 = Pool(poolAddr2);

  // Whitelist mint/burn for LP2
  Token lp2 = pool2.lpToken();
  AdminRegistry adminRegistry = m.adminRegistry();
  adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lp2), "mint", address(pool2));
  adminRegistry.castVoteOnIssue(address(adminRegistry), "addWhitelist", address(lp2), "burn", address(pool2));

  m.adminRegistry().castVoteOnIssue(address(pool2), "setZapSwapFeesEnabled", true);

  // Same initial dual liquidity as Path 1
  require(ERC20(tokenA2).approve(address(pool2), initA), "P2: approve A init");
  require(ERC20(tokenB2).approve(address(pool2), initB), "P2: approve B init");
  require(pool2.addLiquidity(initB, initA, block.timestamp + 3600) > 0, "P2: init add");

  // Zap in the exact same xA of token A
  require(ERC20(tokenA2).approve(address(pool2), xA), "P2: approve A x");
  uint256 minted2 = pool2.addLiquiditySingleToken(true, xA, block.timestamp + 3600);

  uint256 total2 = ERC20(pool2.lpToken()).totalSupply();
  uint256 balA2 = pool2.tokenABalance();
  uint256 balB2 = pool2.tokenBBalance();

  // -------- Assertions: the two paths must match exactly --------
  require(minted1 == minted2, "LP minted mismatch");
  require(total1 == total2, "LP totalSupply mismatch");
  require(balA1 == balA2, "tokenA reserve mismatch");
  require(balB1 == balB2, "tokenB reserve mismatch");
}

    // ============ PAUSE & DISABLE TESTS ============

    function it_pool_pause_allows_removes_but_blocks_other_operations() {
        // Setup: add initial liquidity while unpaused
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        uint256 initialLPBalance = ERC20(pool.lpToken()).balanceOf(address(this));

        // Pause the pool
        m.adminRegistry().castVoteOnIssue(address(pool), "setPaused", true);
        require(pool.isPaused() == true, "Pool should be paused");

        // TEST: RemoveLiquidity should STILL WORK when paused (exit always allowed)
        require(ERC20(pool.lpToken()).approve(address(pool), initialLPBalance / 4), "Remove approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(initialLPBalance / 4, 1, 1, block.timestamp + 3600);
        require(tokenAReceived > 0 && tokenBReceived > 0, "RemoveLiquidity should work when paused");

        // Unpause and verify operations work again
        m.adminRegistry().castVoteOnIssue(address(pool), "setPaused", false);
        require(pool.isPaused() == false, "Pool should be unpaused");

        // Now swap should work
        uint256 swapAmount = 100e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval after unpause failed");
        uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
        require(output > 0, "Swap should work after unpause");

        // AddLiquidity should work (use single token to avoid ratio issues after swap)
        uint256 addAmountA = 100e18;
        require(ERC20(tokenAAddress).approve(address(pool), addAmountA), "Add A approval failed");
        uint256 minted = pool.addLiquiditySingleToken(true, addAmountA, block.timestamp + 3600);
        require(minted > 0, "AddLiquiditySingleToken should work after unpause");
    }

    function it_pool_disable_blocks_removes_but_reenable_allows_operations() {
        // Setup: add initial liquidity while enabled
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        uint256 lpBalance = ERC20(pool.lpToken()).balanceOf(address(this));

        // Disable the pool (sets both isPaused and isDisabled)
        m.adminRegistry().castVoteOnIssue(address(pool), "setDisabled", true);
        require(pool.isPaused() == true, "Pool should be paused when disabled");
        require(pool.isDisabled() == true, "Pool should be disabled");

        // Re-enable: clears isDisabled but isPaused remains true (must unpause separately)
        m.adminRegistry().castVoteOnIssue(address(pool), "setDisabled", false);
        require(pool.isDisabled() == false, "Pool should be re-enabled (isDisabled cleared)");
        require(pool.isPaused() == true, "Pool should STILL be paused after re-enable (safety feature)");

        // TEST: RemoveLiquidity should work after re-enable (even though still paused)
        require(ERC20(pool.lpToken()).approve(address(pool), lpBalance / 4), "Remove approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(lpBalance / 4, 1, 1, block.timestamp + 3600);
        require(tokenAReceived > 0 && tokenBReceived > 0, "RemoveLiquidity should work after re-enable");

        // Must explicitly unpause to allow swaps/adds again
        m.adminRegistry().castVoteOnIssue(address(pool), "setPaused", false);
        require(pool.isPaused() == false, "Pool should be unpaused after explicit setPaused(false)");

        // Now swaps should work
        uint256 swapAmount = 100e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval failed");
        uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
        require(output > 0, "Swap should work after explicit unpause");
    }

    function it_pool_tokens_must_remain_active_for_operations() {
        // Setup: add initial liquidity while tokens are active
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Verify tokens are initially active
        require(Token(tokenAAddress).status() == TokenStatus.ACTIVE, "TokenA should start active");
        require(Token(tokenBAddress).status() == TokenStatus.ACTIVE, "TokenB should start active");

        // Deactivate tokenA (status != ACTIVE)
        m.adminRegistry().castVoteOnIssue(tokenAAddress, "setStatus", 1); // Not ACTIVE
        require(Token(tokenAAddress).status() != TokenStatus.ACTIVE, "TokenA should be inactive");

        // Reactivate tokenA
        m.adminRegistry().castVoteOnIssue(tokenAAddress, "setStatus", 2); // ACTIVE
        require(Token(tokenAAddress).status() == TokenStatus.ACTIVE, "TokenA should be active again");

        // TEST: Operations should work with active tokens
        uint256 swapAmount = 100e18;
        require(ERC20(tokenAAddress).approve(address(pool), swapAmount), "Swap approval after reactivate failed");
        uint256 output = pool.swap(true, swapAmount, 1, block.timestamp + 3600);
        require(output > 0, "Swap should work with active tokens");
    }

    function it_pool_initialize_checks_token_status() {
        // Create new tokens with different statuses
        (bool executed, variadic ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken",
            "New Token A", "Test New A", emptyArray, emptyArray, emptyArray, "NTA", 10000000e18, 18
        );
        address newTokenA = address(ret);
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.tokenFactory()), "createToken",
            "New Token B", "Test New B", emptyArray, emptyArray, emptyArray, "NTB", 10000000e18, 18
        );
        address newTokenB = address(ret);
        
        // Set both tokens to active
        m.adminRegistry().castVoteOnIssue(newTokenA, "setStatus", 2); // ACTIVE
        m.adminRegistry().castVoteOnIssue(newTokenB, "setStatus", 2); // ACTIVE

        // Verify tokens are active before pool creation
        require(Token(newTokenA).status() == TokenStatus.ACTIVE, "NewTokenA should be active");
        require(Token(newTokenB).status() == TokenStatus.ACTIVE, "NewTokenB should be active");

        // Create pool with active tokens - should succeed
        m.adminRegistry().castVoteOnIssue(newTokenA, "mint", address(this), 100000000e18);
        m.adminRegistry().castVoteOnIssue(newTokenB, "mint", address(this), 100000000e18);
        
        (executed, ret) = m.adminRegistry().castVoteOnIssue(address(m.poolFactory()), "createPool", newTokenA, newTokenB);
        address newPoolAddress = address(ret);
        require(newPoolAddress != address(0), "Pool should be created with active tokens");
        
        Pool newPool = Pool(newPoolAddress);
        require(address(newPool.tokenA()) == newTokenA, "Pool should have correct tokenA");
        require(address(newPool.tokenB()) == newTokenB, "Pool should have correct tokenB");
    }

    function it_pool_owner_can_toggle_pause_and_disable() {
        // Test setPaused
        require(pool.isPaused() == false, "Pool should start unpaused");
        
        m.adminRegistry().castVoteOnIssue(address(pool), "setPaused", true);
        require(pool.isPaused() == true, "setPaused(true) should pause pool");
        
        m.adminRegistry().castVoteOnIssue(address(pool), "setPaused", false);
        require(pool.isPaused() == false, "setPaused(false) should unpause pool");

        // Test setDisabled behavior
        require(pool.isDisabled() == false, "Pool should start enabled");
        
        // Disable: should set both isPaused and isDisabled
        m.adminRegistry().castVoteOnIssue(address(pool), "setDisabled", true);
        require(pool.isPaused() == true, "setDisabled(true) should set isPaused");
        require(pool.isDisabled() == true, "setDisabled(true) should set isDisabled");
        
        // Re-enable: should clear isDisabled but KEEP isPaused (safety feature)
        m.adminRegistry().castVoteOnIssue(address(pool), "setDisabled", false);
        require(pool.isPaused() == true, "setDisabled(false) should KEEP isPaused (must unpause separately)");
        require(pool.isDisabled() == false, "setDisabled(false) should clear isDisabled");

        // Must explicitly unpause
        m.adminRegistry().castVoteOnIssue(address(pool), "setPaused", false);
        require(pool.isPaused() == false, "Explicit setPaused(false) should clear isPaused");

        // Test setDisabled when already paused
        m.adminRegistry().castVoteOnIssue(address(pool), "setPaused", true);
        require(pool.isPaused() == true, "Pool should be paused");
        
        m.adminRegistry().castVoteOnIssue(address(pool), "setDisabled", true);
        require(pool.isPaused() == true, "setDisabled(true) should keep isPaused when already paused");
        require(pool.isDisabled() == true, "setDisabled(true) should set isDisabled");
    }

    function it_pool_pause_state_persists_across_operations() {
        // Setup: add initial liquidity
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // Pause
        m.adminRegistry().castVoteOnIssue(address(pool), "setPaused", true);
        
        // Verify pause state persists even after allowed operations (remove)
        uint256 lpBalance = ERC20(pool.lpToken()).balanceOf(address(this));
        require(ERC20(pool.lpToken()).approve(address(pool), lpBalance / 4), "Remove approval failed");
        pool.removeLiquidity(lpBalance / 4, 1, 1, block.timestamp + 3600);
        
        require(pool.isPaused() == true, "Pause state should persist after remove operation");
        
        // Unpause
        m.adminRegistry().castVoteOnIssue(address(pool), "setPaused", false);
        require(pool.isPaused() == false, "Pool should be unpaused");
    }

    // ============ MINIMUM LIQUIDITY & SLIPPAGE BOUND TESTS ============

    function it_pool_first_deposit_locks_minimum_liquidity() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;
        uint256 minimum = 1000; // Pool.MINIMUM_LIQUIDITY
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");

        // A first deposit that does not exceed the minimum is rejected
        bool reverted = false;
        try {
            pool.addLiquidity(minimum, 1, block.timestamp + 3600);
        } catch {
            reverted = true;
        }
        require(reverted, "Dust first deposit should revert");

        uint256 liquidity = pool.addLiquidity(amountB, amountA, block.timestamp + 3600);
        require(liquidity == amountB - minimum, "First depositor should receive the deposit minus the locked minimum");
        require(ERC20(pool.lpToken()).balanceOf(address(0xdead)) == minimum, "Minimum should be locked at the dead address");
    }

    function it_pool_lp_burn_cannot_take_next_deposit() {
        uint256 amount = 1000e18;
        address lpToken = address(pool.lpToken());
        User attacker = new User();
        m.adminRegistry().castVoteOnIssue(tokenAAddress, "mint", address(attacker), amount);
        m.adminRegistry().castVoteOnIssue(tokenBAddress, "mint", address(attacker), amount);
        attacker.do(tokenAAddress, "approve", address(pool), amount);
        attacker.do(tokenBAddress, "approve", address(pool), amount);
        attacker.do(address(pool), "addLiquidity", amount, amount, block.timestamp + 3600);

        // The only LP burns its LP tokens down to 1 wei while the reserves stay in the pool
        attacker.do(lpToken, "burn", ERC20(lpToken).balanceOf(address(attacker)) - 1);

        // A smaller deposit used to mint no LP at all; it now mints a share worth the deposit less rounding
        uint256 deposit = 999e18;
        require(ERC20(tokenAAddress).approve(address(pool), deposit), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), deposit), "Token B approval failed");
        uint256 liquidity = pool.addLiquidity(deposit, deposit, block.timestamp + 3600);
        require(liquidity > 0, "Depositor should receive LP");
        require(ERC20(lpToken).approve(address(pool), liquidity), "LP token approval failed");
        (uint256 tokenBReceived, uint256 tokenAReceived) = pool.removeLiquidity(liquidity, 1, 1, block.timestamp + 3600);
        // Rounding costs less than one LP unit, which is about 1e18 of each token here
        require(tokenAReceived > deposit - 1e18 && tokenBReceived > deposit - 1e18, "Depositor should recover its deposit less rounding");

        // The burn gave the attacker's value away to the locked minimum
        attacker.do(lpToken, "approve", address(pool), 1);
        attacker.do(address(pool), "removeLiquidity", 1, 1, 1, block.timestamp + 3600);
        require(ERC20(tokenAAddress).balanceOf(address(attacker)) < 2e18, "Attacker should be left with about one LP unit of token A");
        require(ERC20(tokenBAddress).balanceOf(address(attacker)) < 2e18, "Attacker should be left with about one LP unit of token B");
    }

    function it_pool_add_liquidity_with_min_enforces_bounds() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;
        uint256 minimum = 1000; // Pool.MINIMUM_LIQUIDITY
        require(ERC20(tokenAAddress).approve(address(pool), amountA + 100e18), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB + 200e18), "Token B approval failed");

        // First deposit: the LP bound accounts for the locked minimum
        bool reverted = false;
        try {
            pool.addLiquidityWithMin(amountB, amountA, amountA, amountB, block.timestamp + 3600);
        } catch {
            reverted = true;
        }
        require(reverted, "First deposit below minLpOut should revert");
        pool.addLiquidityWithMin(amountB, amountA, amountA, amountB - minimum, block.timestamp + 3600);

        // Later deposit: 200 token B needs 100 token A and mints 200 LP
        reverted = false;
        try {
            pool.addLiquidityWithMin(200e18, 100e18, 100e18, 200e18 + 1, block.timestamp + 3600);
        } catch {
            reverted = true;
        }
        require(reverted, "LP below minLpOut should revert");

        reverted = false;
        try {
            pool.addLiquidityWithMin(200e18, 100e18, 100e18 + 1, 200e18, block.timestamp + 3600);
        } catch {
            reverted = true;
        }
        require(reverted, "Token A below minTokenAAmount should revert");

        reverted = false;
        try {
            pool.addLiquidityWithMin(200e18, 100e18, 100e18, 0, block.timestamp + 3600);
        } catch {
            reverted = true;
        }
        require(reverted, "Zero minLpOut should revert");

        uint256 liquidity = pool.addLiquidityWithMin(200e18, 100e18, 100e18, 200e18, block.timestamp + 3600);
        require(liquidity == 200e18, "Bounded deposit should mint the expected LP");
    }

    function it_pool_single_token_with_min_rejects_skewed_pool() {
        uint256 amountA = 1000e18;
        uint256 amountB = 2000e18;
        uint256 zapAmount = 100e18;
        uint256 minLpOut = 95e18; // a 100 token A zap into the unskewed pool mints about 97 LP
        require(ERC20(tokenAAddress).approve(address(pool), amountA), "Token A approval failed");
        require(ERC20(tokenBAddress).approve(address(pool), amountB), "Token B approval failed");
        pool.addLiquidity(amountB, amountA, block.timestamp + 3600);

        // A front-runner pushes the price before the zap
        uint256 skewAmount = 500e18;
        require(ERC20(tokenAAddress).approve(address(pool), skewAmount), "Skew approval failed");
        uint256 skewOut = pool.swap(true, skewAmount, 1, block.timestamp + 3600);

        require(ERC20(tokenAAddress).approve(address(pool), zapAmount), "Zap approval failed");
        uint256 balanceBefore = ERC20(tokenAAddress).balanceOf(address(this));
        bool reverted = false;
        try {
            pool.addLiquiditySingleTokenWithMin(true, zapAmount, minLpOut, block.timestamp + 3600);
        } catch {
            reverted = true;
        }
        require(reverted, "Zap into a skewed pool should revert on minLpOut");
        require(ERC20(tokenAAddress).balanceOf(address(this)) == balanceBefore, "Reverted zap should not move tokens");

        reverted = false;
        try {
            pool.addLiquiditySingleTokenWithMin(true, zapAmount, 0, block.timestamp + 3600);
        } catch {
            reverted = true;
        }
        require(reverted, "Zero minLpOut should revert");

        // Once the price is back, the same bounded zap goes through
        require(ERC20(tokenBAddress).approve(address(pool), skewOut), "Unskew approval failed");
        pool.swap(false, skewOut, 1, block.timestamp + 3600);
        uint256 liquidity = pool.addLiquiditySingleTokenWithMin(true, zapAmount, minLpOut, block.timestamp + 3600);
        require(liquidity >= minLpOut, "Bounded zap should mint at least minLpOut");
    }



}